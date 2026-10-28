#!/usr/bin/env python3
"""Run the actual plugin chain against a synthetic local site, never ESJ live."""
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
profile = ROOT / ".work" / ("roundtrip-%d-%d" % (int(time.time()), os.getpid()))
(profile / "plugins").mkdir(parents=True)
(profile / "plugins/esjzone.koplugin").symlink_to(ROOT, target_is_directory=True)
server = MOCK.serve(port=0)
thread = threading.Thread(target=server.serve_forever, daemon=True)
thread.start()
environment = dict(os.environ, KO_HOME=str(profile), KO_MULTIUSER="1", ESJ_TEST_MODE="1",
                   ESJ_TEST_ORIGIN="http://127.0.0.1:%d" % server.server_address[1],
                   ESJ_SOURCE_DIR=str(ROOT), ESJ_EVIDENCE_DIR=str(profile),
                   EMULATE_READER_W="600", EMULATE_READER_H="800", EMULATE_READER_DPI="167")
try:
    process = subprocess.run(["xvfb-run", "-a", str(runtime / "luajit"), str(ROOT / "spec/koreader/roundtrip.lua")],
                             cwd=runtime, env=environment, text=True, stdout=subprocess.PIPE,
                             stderr=subprocess.STDOUT, timeout=120)
    (profile / "roundtrip.log").write_text(process.stdout, encoding="utf-8")
    print(process.stdout)
    print("Synthetic site history:", MOCK.STATE.history)
    print("Evidence:", profile)
    completed = "PASS L2/L3 mock roundtrip:" in process.stdout
    raise SystemExit(process.returncode if process.returncode else (0 if completed else 1))
finally:
    server.shutdown()
    server.server_close()
    thread.join(timeout=3)
