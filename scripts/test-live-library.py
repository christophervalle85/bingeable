"""Run the Library UI tests on two fresh simulators with local Firebase emulators.

Build the Debug scheme with xcodebuild build-for-testing, then pass its .xctestrun
from Build/Products, writer UDID, reader UDID and a new results directory.
Override the firebase.json ports with TEST_RUNNER_LIBRARY_SYNC_AUTH_PORT and
TEST_RUNNER_LIBRARY_SYNC_FIRESTORE_PORT if needed.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
from pathlib import Path
import subprocess
from threading import Event, Thread
from uuid import uuid4


class CheckpointHandler(BaseHTTPRequestHandler):
    def do_POST(self):
        checkpoint = self.server.checkpoints.get(self.path)
        if checkpoint is None:
            self.send_error(404)
            return
        checkpoint.set()
        print(f"{datetime.now().isoformat(timespec='milliseconds')} {self.path}", flush=True)
        self.send_response(204)
        self.end_headers()

    def do_GET(self):
        checkpoint = self.server.checkpoints.get(self.path)
        if checkpoint is None:
            self.send_error(404)
        elif checkpoint.wait(timeout=180):
            self.send_response(204)
            self.end_headers()
        else:
            self.send_error(408)

    def log_message(self, *args):
        pass


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("xctestrun", type=Path)
    parser.add_argument("writer", help="UDID of a fresh writer simulator")
    parser.add_argument("reader", help="UDID of a different fresh reader simulator")
    parser.add_argument("results", type=Path)
    args = parser.parse_args()
    if args.writer == args.reader or not args.xctestrun.is_file():
        parser.error("Provide a built .xctestrun file and two distinct simulator UDIDs.")
    args.results.mkdir(parents=True, exist_ok=False)

    with ThreadingHTTPServer(("127.0.0.1", 0), CheckpointHandler) as server:
        names = ("registered", "reader-ready", "writer-saved", "reader-saw-save", "reader-saw-move")
        server.checkpoints = {f"/{name}": Event() for name in names}
        Thread(target=server.serve_forever, daemon=True).start()
        environment = os.environ.copy()
        environment["TEST_RUNNER_LIBRARY_SYNC_EMAIL"] = f"library-{uuid4().hex[:12]}@example.test"
        environment.setdefault("TEST_RUNNER_LIBRARY_SYNC_AUTH_PORT", "9099")
        environment.setdefault("TEST_RUNNER_LIBRARY_SYNC_FIRESTORE_PORT", "8080")
        environment["TEST_RUNNER_LIBRARY_SYNC_PEER_PORT"] = str(server.server_port)

        def run(role, udid, method):
            with (args.results / f"{role}.log").open("w") as log:
                result = subprocess.run([
                    "xcodebuild", "test-without-building", "-xctestrun", str(args.xctestrun),
                    "-destination", f"platform=iOS Simulator,id={udid}", "-parallel-testing-enabled", "NO",
                    "-only-testing:bingeableUITests/LibraryDeviceSyncUITests/" + method,
                    "-resultBundlePath", str(args.results / f"{role}.xcresult"),
                ], env=environment, stdout=log, stderr=subprocess.STDOUT)
            print(f"{role} exited {result.returncode}, see {log.name}", flush=True)
            return result.returncode

        try:
            with ThreadPoolExecutor(max_workers=2) as pool:
                writer = pool.submit(run, "writer", args.writer, "testWriterSavesGuestLocallyAndAccountToLibrary")
                reader = pool.submit(run, "reader", args.reader, "testReaderSeesOnlyTheAccountSave")
                codes = [writer.result(), reader.result()]
        finally:
            server.shutdown()
        # Opt-in UI tests skip when the test-runner environment is missing.
        return int(any(codes) or not all(step.is_set() for step in server.checkpoints.values()))


if __name__ == "__main__":
    raise SystemExit(main())
