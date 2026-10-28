#!/usr/bin/env python3
"""Run actual Lua Client HTTP contracts against a fresh loopback-only mock."""
import importlib.util
import os
from pathlib import Path
import subprocess
import threading
import time

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("mock_esj", ROOT / "tools/mock_esj.py")
MOCK = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MOCK)
runtime = Path(os.environ["KOREADER_DIR"]).resolve()
profile = ROOT / ".work" / ("protocol-%d-%d" % (int(time.time()), os.getpid()))
profile.mkdir(parents=True)
server = MOCK.serve(port=0)
thread = threading.Thread(target=server.serve_forever, daemon=True)
thread.start()
environment = dict(os.environ, ESJ_SOURCE_DIR=str(ROOT), ESJ_EVIDENCE_DIR=str(profile),
                   ESJ_TEST_ORIGIN="http://127.0.0.1:%d" % server.server_address[1],
                   KO_HOME=str(profile), SDL_VIDEODRIVER="dummy")
try:
    process = subprocess.run([str(runtime / "luajit"), str(ROOT / "spec/contract/protocol_client.lua")],
                             cwd=runtime, env=environment, text=True, stdout=subprocess.PIPE,
                             stderr=subprocess.STDOUT, timeout=60)
    (profile / "protocol.log").write_text(process.stdout, encoding="utf-8")
    print(process.stdout)
    print("Evidence:", profile)
    completed = "PASS L2 protocol client:" in process.stdout
    raise SystemExit(process.returncode if process.returncode else (0 if completed else 1))
finally:
    server.shutdown()
    server.server_close()
    thread.join(timeout=3)
