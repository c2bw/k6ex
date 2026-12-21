#!/bin/sh
# Exercise only the files shipped in the Hex tarball.
set -eu
root=$(pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mix hex.build -o "$work/package.tar"
mkdir "$work/package"
tar -xf "$work/package.tar" -C "$work" contents.tar.gz metadata.config
K6EX_PACKAGE_VERSION=$(elixir -e '{:ok, fields} = :file.consult(hd(System.argv())); IO.write(Map.fetch!(Map.new(fields), "version"))' "$work/metadata.config")
export K6EX_PACKAGE_VERSION
tar -xzf "$work/contents.tar.gz" -C "$work/package"
cd "$work"
unset MIX_ENV MIX_BUILD_PATH MIX_DEPS_PATH
mkdir plain
cd plain
cat >mix.exs <<'EX'
defmodule Consumer.MixProject do
  use Mix.Project
  def project do
    [app: :consumer, version: "0.1.0", deps: [{:k6ex, path: "../package", runtime: false}]]
  end
end
EX
echo '[import_deps: [:k6ex], inputs: ["load/*.exs"]]' >.formatter.exs
mkdir config
cat >config/config.exs <<'EX'
import Config
config :k6ex, results_dir: "recordings", profiles: [smoke: [vus: 1, duration: "1s"]]
EX
mix deps.get
MIX_ENV=prod mix compile --warnings-as-errors
mix compile --warnings-as-errors
mix run -e 'if Code.ensure_loaded?(Vortex), do: raise("unexpected Vortex dependency")'
mix k6ex.doctor
mix k6ex.gen home
mix format --check-formatted
mix k6ex.validate load/home.exs
mix k6ex.preview load/home.exs --json
python3 - <<'PY'
from http.server import BaseHTTPRequestHandler, HTTPServer
from threading import Thread
import subprocess, json, os
from pathlib import Path

class Home(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.end_headers()

with HTTPServer(("127.0.0.1", 0), Home) as server:
    Thread(target=server.serve_forever, daemon=True).start()
    url = "http://127.0.0.1:%s" % server.server_port
    run = json.loads(subprocess.check_output(["mix", "k6ex.run", "load/home.exs",
        "--base-url", url, "--profile", "smoke", "--json", "--no-progress"]))
    assert run["load_override"]["vus"] == 1 and run["summary"]["requests"]["count"] > 0
    assert run["path"].startswith(str(Path("recordings").resolve()) + "/")
    manifest = json.loads((Path(run["path"]) / "manifest.json").read_text())
    assert manifest["k6ex_version"] == os.environ["K6EX_PACKAGE_VERSION"], manifest["k6ex_version"]
    server.shutdown()
PY
mix k6ex.inspect latest
mix k6ex.report latest --json
cd "$work"
mkdir phoenix
cd phoenix
# Reuse locked source downloads only. Compile into an independent build directory.
cp "$root/mix.lock" .
mkdir deps
for dep in "$root"/deps/*; do
  case "$dep" in
    */vortex) continue ;;
  esac
  cp -R "$dep" deps/
done
cat >mix.exs <<'EX'
defmodule Consumer.MixProject do
  use Mix.Project
  def project do
    [app: :consumer, version: "0.1.0", deps: [
      {:k6ex, path: "../package", runtime: false},
      {:phoenix, "~> 1.8"}, {:phoenix_live_view, "~> 1.1"}, {:bandit, "~> 1.6"}
    ]]
  end
end
EX
mkdir lib test
cp "$root/test/support/phoenix_app.ex" lib/
cp "$root/test/test_helper.exs" "$root/test/phoenix_real_test.exs" test/
K6EX_REAL_K6=1 mix test --warnings-as-errors
