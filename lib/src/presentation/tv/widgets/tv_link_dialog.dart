import 'package:flutter/material.dart';
import 'package:jplayer/src/presentation/widgets/jellybox_cloud_connect_form.dart';

abstract final class TvLinkDialog {
  static Future<bool> show(BuildContext context) async =>
      await showDialog<bool>(
        context: context,
        builder: (context) => const Dialog(
          child: SingleChildScrollView(
            child: SizedBox(width: 440, child: JellyboxCloudConnectForm()),
          ),
        ),
      ) ??
      false;
}
