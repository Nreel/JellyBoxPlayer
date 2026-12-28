"""Run the protocol suite and optionally the Dart client against disposable data."""

import os
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

import uvicorn

HERE = Path(__file__).resolve().parent


def run() -> None:
    with tempfile.TemporaryDirectory() as directory, socket.socket() as sock:
        os.environ["CONTINUITY_DB"] = str(Path(directory) / "test.db")
        import main

        sock.bind(("127.0.0.1", 0))
        url = f"http://127.0.0.1:{sock.getsockname()[1]}"
        config = uvicorn.Config(main.app, log_level="error", ws="websockets-sansio")
        server = uvicorn.Server(config)
        thread = threading.Thread(target=server.run, kwargs={"sockets": [sock]}, daemon=True)
        thread.start()
        try:
            deadline = time.monotonic() + 10
            while not server.started:
                if not thread.is_alive() or time.monotonic() >= deadline:
                    raise RuntimeError("Test server failed to start")
                time.sleep(0.02)
            subprocess.run([sys.executable, "test_protocol.py", url], cwd=HERE, check=True)
            if "--dart" in sys.argv:
                main.store.create_user("testuser", "test-password", "Test", False)
                subprocess.run(
                    [shutil.which("dart") or "dart", "test", "test/jellybox_cloud", "-r", "expanded"],
                    cwd=HERE.parent / "packages" / "optional_features",
                    env={**os.environ, "JB_TEST_URL": url},
                    check=True,
                )
        finally:
            server.should_exit = True
            thread.join(5)
            main.store.close()


if __name__ == "__main__":
    run()
