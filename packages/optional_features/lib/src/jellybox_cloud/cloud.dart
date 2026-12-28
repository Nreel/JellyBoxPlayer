import 'dart:async';
import 'dart:convert';

import 'package:meta/meta.dart';
import 'package:optional_features/src/jellybox_cloud/host.dart';
import 'package:optional_features/src/jellybox_cloud/models.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

const defaultContinuityUrl = 'http://localhost:8003';

/// Bare hosts use the Compose port. Explicit HTTPS/WSS URLs keep TLS and
/// standard reverse proxy ports. A non-root path identifies the socket.
String normalizeContinuityUrl(String raw) {
  final value = raw.trim();
  final bare = !value.contains('://');
  final uri = Uri.parse(bare ? 'http://$value' : value);
  if (!['http', 'https', 'ws', 'wss'].contains(uri.scheme) ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      uri.host.contains('%') ||
      uri.port > 65535) {
    throw const FormatException('Invalid Continuity server address.');
  }
  return uri
      .replace(
        scheme: ['https', 'wss'].contains(uri.scheme) ? 'https' : 'http',
        port: bare && !uri.hasPort && !value.endsWith(':80') ? 8003 : null,
      )
      .toString();
}

@immutable
class RemoteSession {
  const RemoteSession({
    required this.doc,
    required this.ageMs,
    required this.receivedAt,
  });

  final SessionDoc doc;
  final int ageMs;
  final DateTime receivedAt;

  Duration positionAt(DateTime now) {
    final base = Duration(milliseconds: doc.trackPositionMs);
    if (!doc.playing) return base;
    return base + now.difference(receivedAt);
  }
}

@immutable
class CloudState {
  const CloudState({
    this.status = ConductorStatus.off,
    this.devices = const [],
    this.remote,
    this.account,
    this.busy = false,
    this.lastHandoffMs,
    this.error,
    this.handingOffTo,
  });

  final ConductorStatus status;
  final List<ConductorDevice> devices;
  final RemoteSession? remote;
  final ContinuityAccount? account;
  final bool busy;
  final int? lastHandoffMs;
  final String? error;
  final String? handingOffTo;

  bool get signedIn => account != null;

  bool get isConnected =>
      status == ConductorStatus.listening ||
      status == ConductorStatus.rendering;

  List<ConductorDevice> get targets => devices.where((d) => !d.isSelf).toList();

  ConductorDevice? get remoteRenderer {
    for (final device in devices) {
      if (device.isRenderer && device.isOnline && !device.isSelf) return device;
    }
    return null;
  }

  CloudState copyWith({
    ConductorStatus? status,
    List<ConductorDevice>? devices,
    RemoteSession? remote,
    bool clearRemote = false,
    ContinuityAccount? account,
    bool clearAccount = false,
    bool? busy,
    int? lastHandoffMs,
    String? error,
    bool clearError = false,
    String? handingOffTo,
    bool clearHandingOffTo = false,
  }) {
    return CloudState(
      status: status ?? this.status,
      devices: devices ?? this.devices,
      remote: clearRemote ? null : (remote ?? this.remote),
      account: clearAccount ? null : (account ?? this.account),
      busy: busy ?? this.busy,
      lastHandoffMs: lastHandoffMs ?? this.lastHandoffMs,
      error: clearError ? null : (error ?? this.error),
      handingOffTo: clearHandingOffTo
          ? null
          : (handingOffTo ?? this.handingOffTo),
    );
  }
}

class JellyboxCloud<S> {
  JellyboxCloud({required CloudHost<S> host}) : _host = host;

  static const accountStorageKey = 'continuity_account';

  static const _handoffTimeout = Duration(seconds: 15);
  // Reconnection backs off exponentially: a server that is restarting, or an
  // account whose token was revoked, must not be hammered every few seconds.
  static const _reconnectBaseDelay = Duration(seconds: 5);
  static const _reconnectMaxDelay = Duration(seconds: 30);
  // Playback ticks arrive several times a second and only move the position;
  // peers need the newest doc, so publishes are folded into one per interval.
  static const _publishMinInterval = Duration(milliseconds: 250);

  final CloudHost<S> _host;
  final _stateController = StreamController<CloudState>.broadcast();
  CloudState _state = const CloudState();
  WebSocketChannel? _channel;
  StreamSubscription<CloudPlayback?>? _playbackSubscription;
  Completer<bool>? _signInCompleter;
  Timer? _reconnectTimer;
  Timer? _handoffTimer;
  Duration _reconnectDelay = _reconnectBaseDelay;
  Timer? _publishTimer;
  CloudPlayback? _pendingPublish;
  String? _lastPublishSig;
  DateTime? _lastPublishAt;
  ContinuityAccount? _account;
  String? _identity;
  bool _disposed = false;
  int _generation = 0;
  Completer<bool>? _transfer;
  Timer? _connectionTimer;
  Future<void> _actions = Future<void>.value();
  String? _incoming;
  bool _awaitingConfirmation = false;

  /// Set while this device applies a remote command. The host then drives local
  /// playback, which must not be forwarded back to the cloud.
  bool _applyingRemote = false;

  /// Whether this build implements continuity at all. The app hides every
  /// continuity entry point when it is false, so it stays true regardless of
  /// whether the server is reachable right now.
  bool get available => true;
  CloudState get state => _state;
  Stream<CloudState> get states => _stateController.stream;
  bool get observing => _state.isConnected;

  /// True when another device is the elected renderer for our library. The app
  /// forwards playback intents to the cloud only while this holds.
  bool get hasRemoteRenderer {
    if (_applyingRemote || !_state.isConnected) return false;
    if (_rendersHere) return false;
    final remote = _state.remote;
    if (remote == null || remote.doc.isEmpty) return false;
    if (_state.remoteRenderer == null) return false;
    final mine = _host.backendRef;
    final theirs = remote.doc.backendRef;
    return mine != null &&
        mine == theirs &&
        (sameBackend(_state.remoteRenderer!) ?? false);
  }

  /// True when the server elected this device as the renderer.
  bool get _rendersHere => _state.status == ConductorStatus.rendering;

  /// True when another connected device is the elected renderer.
  bool get _hasOtherRenderer => !_rendersHere && _state.remoteRenderer != null;

  /// Whether this device should publish its playback state. The first device to
  /// report playing becomes the renderer; a device that merely watches another
  /// renderer must stay silent so it cannot overwrite the queue.
  bool get _shouldPublish =>
      _state.isConnected &&
      _channel != null &&
      !_hasOtherRenderer &&
      _host.backendRef != null &&
      _incoming == null &&
      _identity == _sessionIdentity();

  void _setState(CloudState next) {
    _state = next;
    if (!_stateController.isClosed) _stateController.add(next);
  }

  Future<void> start({String? benchUrl}) => reloadAccount();

  Future<void> reloadAccount({String? benchUrl}) async {
    _reset();
    final generation = _generation;
    try {
      final raw = await _host.readSecret(accountStorageKey);
      if (_disposed || generation != _generation || raw == null) return;
      final account = ContinuityAccount.decode(raw);
      if (account == null) return;
      _account = account;
      await _connect(account.serverUrl);
    } on Object {
      if (generation == _generation) {
        _setState(const CloudState(error: 'Cannot read the saved account.'));
      }
    }
  }

  // Only credentials loaded from this profile select the reconnect URL.
  Future<void> refresh({String? benchUrl}) async {
    final account = _account;
    if (account == null || _disposed || _signInCompleter != null) return;
    if (_channel == null || _identity != _sessionIdentity()) {
      _reset(account: account);
      await _connect(account.serverUrl);
    }
  }

  Future<void> networkChanged() => refresh();

  String _sessionIdentity() =>
      '${_host.deviceId}|${_host.deviceName}|${_host.backendRef}';

  Future<void> _connect(
    String address, {
    String? login,
    String? password,
  }) async {
    if (_disposed) return;
    final generation = _generation;
    _identity = _sessionIdentity();
    _setState(
      CloudState(status: ConductorStatus.connecting, account: _account),
    );
    _connectionTimer = Timer(const Duration(seconds: 10), () {
      _drop('Connection timed out.');
    });
    try {
      final uri = Uri.parse(normalizeContinuityUrl(address));
      final socket = WebSocketChannel.connect(
        uri.replace(
          scheme: uri.scheme == 'https' ? 'wss' : 'ws',
          path: uri.path.isEmpty || uri.path == '/' ? '/ws' : uri.path,
        ),
      );
      _channel = socket;
      socket.stream.listen(
        (dynamic message) {
          if (generation == _generation) _onMessage(message, address);
        },
        onDone: () {
          if (generation == _generation) _drop('Disconnected from Continuity.');
        },
        onError: (Object error) {
          if (generation == _generation) _drop('Could not reach Continuity.');
        },
      );
      await socket.ready.timeout(const Duration(seconds: 10));
      if (generation != _generation) return;
      if (login != null) {
        _send({'type': 'signin', 'login': login, 'password': password});
      } else {
        _register();
      }
    } on Object {
      if (generation == _generation) _drop('Could not reach Continuity.');
    }
  }

  void _drop(String message) {
    final account = _account;
    _reset(account: account, error: message);
    if (_disposed || account == null) return;
    _reconnectTimer = Timer(_reconnectDelay, () => unawaited(refresh()));
    _reconnectDelay = Duration(
      milliseconds: (_reconnectDelay.inMilliseconds * 2).clamp(
        _reconnectBaseDelay.inMilliseconds,
        _reconnectMaxDelay.inMilliseconds,
      ),
    );
  }

  void _reset({ContinuityAccount? account, String? error}) {
    _generation++;
    _account = account;
    _identity = null;
    _connectionTimer?.cancel();
    _reconnectTimer?.cancel();
    _publishTimer?.cancel();
    _publishTimer = null;
    _lastPublishSig = null;
    _pendingPublish = null;
    _cancelIncoming();
    _finishTransfer(false);
    _signInCompleter?.complete(false);
    _signInCompleter = null;
    unawaited(_playbackSubscription?.cancel());
    _playbackSubscription = null;
    final socket = _channel;
    _channel = null;
    if (socket != null) unawaited(_close(socket));
    _setState(
      CloudState(
        account: account,
        error: error,
        status: error == null ? ConductorStatus.off : ConductorStatus.error,
      ),
    );
  }

  Future<void> _close(WebSocketChannel socket) async {
    try {
      await socket.sink.close();
    } on Object {
      // A failed handshake may already have closed the sink.
    }
  }

  Future<bool> signIn({
    required String address,
    required String email,
    required String password,
  }) async {
    if (_disposed || _signInCompleter != null || _account != null) return false;
    _reset();
    final String url;
    try {
      url = normalizeContinuityUrl(address);
    } on FormatException {
      _setState(const CloudState(error: 'Enter a valid server address.'));
      return false;
    }
    final result = _signInCompleter = Completer<bool>();
    unawaited(_connect(url, login: email.trim(), password: password));
    return result.future;
  }

  // The server issues one shared app credential. Revocation is an admin action.
  Future<void> signOut({bool revoke = true}) async {
    _reset();
    await _host.deleteSecret(accountStorageKey);
  }

  void forgetAccount() => unawaited(signOut());

  Future<bool> linkDevice({
    required String address,
    required void Function(DeviceLinkStart start) onCode,
  }) async => false;

  void cancelDeviceLink() {}

  Future<String?> approveDevice(String code) async => null;

  Future<void> track(Map<String, Object?> event) async {}

  Future<bool> handoffTo(String deviceId) async {
    if (!_state.isConnected ||
        _transfer != null ||
        !_state.targets.any(
          (d) =>
              d.id == deviceId &&
              d.isOnline &&
              !d.isRenderer &&
              (sameBackend(d) ?? false),
        )) {
      return false;
    }
    if (!_hasOtherRenderer) {
      if (_host.playback == null) return false;
      _sendCurrentState();
    }
    return _requestTransfer(deviceId, {
      'type': 'handoff_request',
      'target_device_id': deviceId,
    });
  }

  Future<bool> claimHere() async {
    if (!hasRemoteRenderer || _transfer != null) return false;
    return _requestTransfer(_host.deviceId, {'type': 'claim'});
  }

  Future<bool> _requestTransfer(String deviceId, Map<String, dynamic> message) {
    final transfer = _transfer = Completer<bool>();
    _setState(
      _state.copyWith(handingOffTo: deviceId, busy: true, clearError: true),
    );
    _handoffTimer = Timer(_handoffTimeout, () {
      _cancelIncoming();
      _finishTransfer(false);
    });
    if (!_send(message)) _finishTransfer(false);
    return transfer.future;
  }

  void _finishTransfer(bool success) {
    final transfer = _transfer;
    if (transfer == null) return;
    _handoffTimer?.cancel();
    _transfer = null;
    _setState(_state.copyWith(clearHandingOffTo: true, busy: false));
    transfer.complete(success);
  }

  bool? sameBackend(ConductorDevice device) {
    final backend = _host.backendRef;
    if (backend == null || device.backend == null) return null;
    return backend == device.backend;
  }

  Future<void> sendCommand(PlayerCommand command, {Object? value}) async {
    _command(command.wire, value);
  }

  /// Asks the renderer to start a queue. Local playback stays local: the app
  /// only calls these while another device owns the session.
  Future<bool> playOnRenderer({
    required List<String> itemIds,
    required int index,
    String? albumId,
    String? sourceId,
    Duration position = Duration.zero,
  }) async => _command(PlayerCommand.play.wire, {
    'positionMs': position.inMilliseconds,
    'itemIds': itemIds,
    'index': index,
    'albumId': albumId,
    'sourceId': sourceId,
  });

  Future<bool> enqueueOnRenderer({
    required List<String> itemIds,
    required bool playNext,
  }) async => _command('enqueue', {
    'itemIds': itemIds,
    'playNext': playNext,
  });

  Future<bool> replaceUpcomingOnRenderer({
    required List<String> itemIds,
    String? albumId,
    String? sourceId,
  }) async => _command('replace_upcoming', {
    'itemIds': itemIds,
    'albumId': albumId,
    'sourceId': sourceId,
  });

  Future<bool> moveOnRenderer(int from, int to) async =>
      _command('move', {'from': from, 'to': to});

  Future<bool> removeOnRenderer(int index) async =>
      _command('remove', {'index': index});

  bool _command(String command, Object? value) {
    if (!hasRemoteRenderer || _identity != _sessionIdentity()) return false;
    return _send({'type': 'command', 'command': command, 'value': value});
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _reset();
    await _stateController.close();
  }

  bool _send(Map<String, dynamic> message) {
    final channel = _channel;
    if (channel == null) return false;
    try {
      channel.sink.add(jsonEncode(message));
      return true;
    } on Object {
      _drop('Could not send to Continuity.');
      return false;
    }
  }

  // Serialize queue edits, but process disconnects and snapshots immediately.
  void _enqueue(Future<void> Function() action) {
    final generation = _generation;
    _actions = _actions.then((_) async {
      if (generation != _generation || _identity != _sessionIdentity()) return;
      _applyingRemote = true;
      try {
        await action();
      } on Object {
        if (generation == _generation) {
          _setState(_state.copyWith(error: 'Could not apply remote playback.'));
        }
      } finally {
        _applyingRemote = false;
      }
    });
  }

  void _onMessage(dynamic message, String address) {
    try {
      final data = jsonDecode(message as String) as Map<String, dynamic>;
      switch (data['type']) {
        case 'signed_in':
          if (_signInCompleter == null || _account != null) return;
          final account = ContinuityAccount.decode(
            jsonEncode({
              ...data['account'] as Map<String, dynamic>,
              'serverUrl': address,
              'socketPath': '/ws',
            }),
          );
          if (account == null) return _drop('Invalid server response.');
          unawaited(_saveAndRegister(account));
        case 'registered':
          if (_account == null) return;
          _connectionTimer?.cancel();
          _reconnectDelay = _reconnectBaseDelay;
          _setState(
            CloudState(account: _account, status: ConductorStatus.listening),
          );
          _signInCompleter?.complete(true);
          _signInCompleter = null;
        case 'state':
        case 'handoff_accepted':
          if (!_state.isConnected) return;
          final accepted = data['type'] == 'handoff_accepted';
          if (accepted && data['active_renderer'] == _host.deviceId) {
            _incoming = null;
            _awaitingConfirmation = false;
          }
          _applySnapshot(data);
          if (accepted) {
            final transfer = _transfer;
            final success = data['active_renderer'] == _state.handingOffTo;
            if (transfer != null) {
              // Release a cast output before the controller switches targets.
              unawaited(
                _actions.then((_) {
                  if (_transfer == transfer) _finishTransfer(success);
                }),
              );
            }
          }
        case 'command':
          if (_rendersHere) _enqueue(() => _handleCommand(data));
        case 'handoff':
          if (!_state.isConnected) return;
          final id = data['handoff_id'] as String? ?? '';
          _incoming = id;
          _enqueue(() => _handleHandoff(data, id));
        case 'handoff_rejected':
          if (data['handoff_id'] == null || data['handoff_id'] == _incoming) {
            _cancelIncoming();
          }
          _finishTransfer(false);
        case 'signed_out':
          if (_account != null) {
            unawaited(_host.deleteSecret(accountStorageKey));
          }
          _reset(error: data['message'] as String? ?? 'Please sign in again.');
        case 'error':
          final error = data['message'] as String? ?? 'Continuity error.';
          if (!_state.isConnected) return _drop(error);
          _cancelIncoming();
          _finishTransfer(false);
          _setState(_state.copyWith(error: error));
      }
    } on Object {
      _drop('Invalid Continuity response.');
    }
  }

  Future<void> _saveAndRegister(ContinuityAccount account) async {
    final generation = _generation;
    try {
      await _host.writeSecret(accountStorageKey, account.encode());
      if (_generation != generation) return;
      _account = account;
      _register();
    } on Object {
      if (_generation == generation) _drop('Cannot save the account.');
    }
  }

  void _register() {
    _identity = _sessionIdentity();
    _send({
      'type': 'register',
      'device_id': _host.deviceId,
      'name': _host.deviceName,
      'platform': _host.platform,
      'backend_ref': _host.backendRef,
      'token': _account!.token,
    });
  }

  void _startObservingPlayback() {
    _playbackSubscription = _host.playbackChanges.listen((playback) {
      if (!_shouldPublish) return;
      if (playback == null || playback.isEmpty) {
        _publishTimer?.cancel();
        _publishTimer = null;
        _pendingPublish = null;
        if (_rendersHere) _send({'type': 'state', 'doc': <String, dynamic>{}});
      } else {
        _publishPlayback(playback);
      }
    });
  }

  Map<String, dynamic> _playbackToDoc(CloudPlayback playback) => {
    'backendRef': _host.backendRef,
    'albumId': playback.albumId,
    'itemIds': playback.itemIds,
    'queuePosition': playback.index,
    'trackPositionMs': playback.position.inMilliseconds,
    'playing': playback.playing,
    'shuffle': playback.shuffle,
    'repeat': playback.repeat,
    'volume': playback.volume,
    'sourceId': playback.sourceId,
  };

  /// Publishes playback state, folding rapid position ticks into one trailing
  /// send. Shape changes (queue, mode, volume) go out immediately.
  void _publishPlayback(CloudPlayback playback) {
    if (!_shouldPublish) return;
    final sig = _publishSignature(playback);
    final now = DateTime.now();
    final since = _lastPublishAt == null
        ? null
        : now.difference(_lastPublishAt!);
    if (sig != _lastPublishSig ||
        since == null ||
        since >= _publishMinInterval) {
      _publishTimer?.cancel();
      _publishTimer = null;
      _pendingPublish = null;
      _lastPublishSig = sig;
      _lastPublishAt = now;
      _send({'type': 'state', 'doc': _playbackToDoc(playback)});
      return;
    }
    _pendingPublish = playback;
    _publishTimer ??= Timer(_publishMinInterval - since, _flushPendingPublish);
  }

  void _flushPendingPublish() {
    _publishTimer = null;
    final playback = _pendingPublish;
    _pendingPublish = null;
    if (playback == null || !_shouldPublish) return;
    _lastPublishSig = _publishSignature(playback);
    _lastPublishAt = DateTime.now();
    _send({'type': 'state', 'doc': _playbackToDoc(playback)});
  }

  /// Everything but the playback position: only a tick may be folded, so a
  /// queue, mode, or volume change never waits for the throttle.
  String _publishSignature(CloudPlayback playback) => [
    _host.backendRef,
    playback.albumId,
    playback.sourceId,
    Object.hashAll(playback.itemIds),
    playback.index,
    playback.playing,
    playback.shuffle,
    playback.repeat,
    playback.volume,
  ].join('|');

  void _sendCurrentState() {
    if (!_shouldPublish) return;
    final playback = _host.playback;
    if (playback == null) return;
    _publishTimer?.cancel();
    _publishTimer = null;
    _pendingPublish = null;
    _lastPublishSig = _publishSignature(playback);
    _lastPublishAt = DateTime.now();
    _send({'type': 'state', 'doc': _playbackToDoc(playback)});
  }

  void _applySnapshot(Map<String, dynamic> data) {
    final doc = _parseDoc(data['doc'] as Map<String, dynamic>? ?? const {});
    final devices = _parseDevices(
      data['devices'] as List<dynamic>? ?? const [],
    );
    final activeRenderer = data['active_renderer'] as String?;
    final isActive = activeRenderer == _host.deviceId;
    final wasActive = _rendersHere;
    _setState(
      _state.copyWith(
        status: isActive
            ? ConductorStatus.rendering
            : ConductorStatus.listening,
        devices: devices,
        remote: doc.isEmpty
            ? null
            : RemoteSession(doc: doc, ageMs: 0, receivedAt: DateTime.now()),
        clearRemote: doc.isEmpty,
        clearError: true,
      ),
    );
    final first = _playbackSubscription == null;
    if (first) _startObservingPlayback();
    if (first || (isActive && !wasActive)) _sendCurrentState();
    if (wasActive && !isActive && activeRenderer != null) {
      _enqueue(() async {
        await _host.pause();
        await _host.releaseOutput();
      });
    }
  }

  SessionDoc _parseDoc(Map<String, dynamic> data) => SessionDoc(
    backendRef: data['backendRef'] as String?,
    albumId: data['albumId'] as String?,
    itemIds: (data['itemIds'] as List<dynamic>? ?? const []).cast<String>(),
    queuePosition: data['queuePosition'] as int? ?? 0,
    trackPositionMs: data['trackPositionMs'] as int? ?? 0,
    playing: data['playing'] as bool? ?? false,
    shuffle: data['shuffle'] as bool? ?? false,
    repeat: data['repeat'] as String? ?? 'off',
    volume: (data['volume'] as num?)?.toDouble() ?? 1,
    sourceId: data['sourceId'] as String?,
  );

  List<ConductorDevice> _parseDevices(List<dynamic> list) => [
    for (final raw in list)
      if (raw is Map<String, dynamic>)
        ConductorDevice(
          id: raw['id'] as String,
          name: raw['name'] as String? ?? raw['id'] as String,
          platform: raw['platform'] as String? ?? 'unknown',
          backend: raw['backend'] as String?,
          isRenderer: raw['isRenderer'] as bool? ?? false,
          isSelf: raw['id'] == _host.deviceId,
          isOnline: raw['isOnline'] as bool? ?? true,
        ),
  ];

  void _cancelIncoming() {
    _incoming = null;
    if (_awaitingConfirmation) {
      _awaitingConfirmation = false;
      unawaited(_host.pause());
    }
  }

  Future<List<S>> _items(List<String> ids) async {
    final generation = _generation;
    final songs = await _host.itemsByIds(ids);
    if (ids.isEmpty ||
        songs.length != ids.length ||
        generation != _generation ||
        _identity != _sessionIdentity()) {
      throw StateError('Queue unavailable');
    }
    return songs;
  }

  Future<void> _handleHandoff(Map<String, dynamic> data, String id) async {
    final generation = _generation;
    bool current() =>
        generation == _generation &&
        id == _incoming &&
        _identity == _sessionIdentity();
    final reply = {'handoff_id': id};
    var started = false;
    try {
      final doc = _parseDoc(data['doc'] as Map<String, dynamic>);
      if (doc.currentItemId == null ||
          doc.backendRef == null ||
          doc.backendRef != _host.backendRef) {
        throw StateError('Invalid queue');
      }
      final songs = await _items(doc.itemIds);
      final album = doc.albumId == null
          ? null
          : await _host.albumById(doc.albumId!);
      if (!current()) return;
      started = true;
      await _host.play(
        songs: songs,
        index: doc.queuePosition,
        album: album,
        sourceId: doc.sourceId,
        position: Duration(milliseconds: doc.trackPositionMs),
        autoPlay: doc.playing,
        shuffle: doc.shuffle,
      );
      if (current()) await _host.setRepeat(doc.repeat);
      if (!current()) {
        if (doc.playing) await _host.pause();
        return;
      }
      _awaitingConfirmation = true;
      _send({'type': 'handoff_accept', ...reply});
    } on Object {
      if (!current()) return;
      _incoming = null;
      _send({'type': 'handoff_reject', ...reply});
      if (started) await _host.pause();
      rethrow;
    }
  }

  Future<void> _handleCommand(Map<String, dynamic> data) async {
    if (!_rendersHere) return;
    final generation = _generation;
    final value = data['value'];
    switch (data['command']) {
      case 'play':
        if (value is Map<String, dynamic>) {
          final ids = (value['itemIds'] as List<dynamic>? ?? const [])
              .cast<String>();
          final songs = await _items(ids);
          final album = value['albumId'] != null
              ? await _host.albumById(value['albumId'] as String)
              : null;
          if (!_rendersHere || generation != _generation) return;
          await _host.playQueue(
            songs: songs,
            index: value['index'] as int? ?? 0,
            album: album,
            sourceId: value['sourceId'] as String?,
            position: Duration(milliseconds: value['positionMs'] as int? ?? 0),
          );
        } else {
          await _host.resume();
        }
      case 'pause':
        await _host.pause();
      case 'next':
        await _host.skipNext();
      case 'previous':
        await _host.skipPrevious();
      case 'seek':
        if (value is num) {
          await _host.seek(Duration(milliseconds: value.toInt()));
        }
      case 'shuffle':
        if (value is bool) await _host.setShuffle(enabled: value);
      case 'repeat':
        if (value is String) await _host.setRepeat(value);
      case 'volume':
        if (value is num) await _host.setVolume(value.toDouble());
      case 'skip_to':
        if (value is num) await _host.skipTo(value.toInt());
      case 'enqueue':
        if (value is Map<String, dynamic>) {
          final ids = (value['itemIds'] as List<dynamic>? ?? const [])
              .cast<String>();
          final songs = await _items(ids);
          await _host.enqueue(
            songs: songs,
            playNext: value['playNext'] as bool? ?? false,
          );
        }
      case 'replace_upcoming':
        if (value is Map<String, dynamic>) {
          final ids = (value['itemIds'] as List<dynamic>? ?? const [])
              .cast<String>();
          final songs = await _items(ids);
          final album = value['albumId'] != null
              ? await _host.albumById(value['albumId'] as String)
              : null;
          if (!_rendersHere || generation != _generation) return;
          await _host.replaceUpcoming(
            songs: songs,
            album: album,
            sourceId: value['sourceId'] as String?,
          );
        }
      case 'move':
        if (value is Map<String, dynamic>) {
          await _host.moveInQueue(
            value['from'] as int? ?? 0,
            value['to'] as int? ?? 0,
          );
        }
      case 'remove':
        if (value is Map<String, dynamic>) {
          await _host.removeFromQueue(value['index'] as int? ?? 0);
        }
    }
  }
}
