#!/usr/bin/env python3
"""Regenerate small k6 v1.6.1 fixtures using a private loopback HTTP server."""

import argparse
import http.server
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import tempfile
import threading
import time

VERSION = "1.6.1"
DEST = Path(__file__).resolve().parents[1] / "test" / "fixtures" / "k6"

IMPORTS = """
import http from 'k6/http';
import { check, sleep } from 'k6';
import { Trend } from 'k6/metrics';
const latency = new Trend('custom_latency', true);
"""
SCENARIO = """
export default function () {
  const res = http.get(__ENV.BASE_URL + '/fixture', {tags: {name: 'fixture'}});
  check(res, {'fixture status': r => r.status === STATUS});
  latency.add(12.5, {name: 'fixture'});
  SLEEP
}
"""
SUMMARY = """
export function handleSummary(data) {
  return {'custom.json': JSON.stringify({metrics: Object.keys(data.metrics).sort()})};
}
"""


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.server.requests.set()
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"fixture")

    def log_message(self, *_):
        pass


def captures(k6, root, server, name, status=200, mode="normal"):
    work = root / name
    work.mkdir()
    source = work / "test.js"
    raw = work / "sample output.ndjson"
    options = "vus: 1, iterations: 1"
    if mode == "threshold":
        options += ", thresholds: {checks: ['rate==1'], 'http_req_duration{name:fixture}': ['p(95)<60000']}"
    if mode == "interrupt":
        options = "vus: 1, duration: '30s'"
    js = IMPORTS + "export const options = {" + options + "};\n"
    js += SCENARIO.replace("STATUS", str(status)).replace(
        "SLEEP", "sleep(5);" if mode == "interrupt" else ""
    )
    if mode == "custom":
        js += SUMMARY
    source.write_text("export default function ({" if mode == "malformed" else js)
    env = {k: v for k, v in os.environ.items() if not k.startswith("K6_")}
    env["BASE_URL"] = f"http://127.0.0.1:{server.server_port}"
    server.requests.clear()
    with subprocess.Popen(
        [k6, "run", "--quiet", "--no-color", "--out", f"json={raw}", str(source)],
        cwd=work, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
    ) as proc:
        try:
            if mode == "interrupt":
                if not server.requests.wait(5):
                    raise RuntimeError("interruption fixture never received its request")
                time.sleep(1.2)
                proc.send_signal(signal.SIGTERM)
            stdout, stderr = proc.communicate(timeout=10)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.communicate()

    records = [json.loads(line) for line in raw.read_text().splitlines()] if raw.exists() else []
    print(
        f"{name}: exit={proc.returncode}, records={len(records)}, "
        f"stdout={bool(stdout)}, stderr={bool(stderr)}, custom_summary={(work / 'custom.json').exists()}"
    )
    if records:
        # Keep the actual wire records and order. Replace loopback port and the
        # calendar date. Timing values and exact fractional precision are retained.
        output = []
        for record in records:
            line = json.dumps(record, ensure_ascii=False, separators=(",", ":"))
            line = line.replace(env["BASE_URL"], "http://127.0.0.1:4000")
            line = re.sub(r'("time":")\d{4}-\d{2}-\d{2}T', r'\g<1>2026-01-01T', line)
            output.append(line)
        (DEST / f"{name}.ndjson").write_text("\n".join(output) + "\n")

    assert proc.returncode == {
        "threshold": 99, "malformed": 107, "interrupt": 105
    }.get(mode, 0), (name, proc.returncode, stderr)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--k6", default="k6")
    args = parser.parse_args()
    version = subprocess.check_output([args.k6, "version"], text=True).strip()
    if not version.startswith(f"k6 v{VERSION} "):
        parser.error(f"expected k6 v{VERSION}, got {version}")
    DEST.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as temp, http.server.ThreadingHTTPServer(
        ("127.0.0.1", 0), Handler
    ) as server:
        server.requests = threading.Event()
        thread = threading.Thread(target=server.serve_forever)
        thread.start()
        try:
            root = Path(temp)
            captures(args.k6, root, server, "success")
            captures(args.k6, root, server, "check_failed", status=201)
            captures(args.k6, root, server, "threshold_failed", status=201, mode="threshold")
            captures(args.k6, root, server, "malformed", mode="malformed")
            captures(args.k6, root, server, "custom_summary", mode="custom")
            captures(args.k6, root, server, "interrupted", mode="interrupt")
        finally:
            server.shutdown()
            thread.join()


if __name__ == "__main__":
    main()
