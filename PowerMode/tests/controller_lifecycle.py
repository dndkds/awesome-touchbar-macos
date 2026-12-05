#!/usr/bin/env python3
"""Exercise the two controller processes without access to hardware."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

binary = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(prefix="atb-controller-test-") as directory:
    root = Path(directory)
    state = root / "state"
    state.mkdir()
    sensor = root / "sensor"
    sensor.write_text("70\n")
    log = root / "log"
    helper = root / "helper"
    helper.write_text(f'''#!/usr/bin/python3
from pathlib import Path
import sys
state = Path({str(state)!r})
log = Path({str(log)!r})
a = sys.argv[1:]
active = state / 'thermal.active'
with log.open('a') as f: f.write(' '.join(a) + '\\n')
if a[0] == 'thermal' and (state / 'busy').exists():
    print('ATB_POWER_MODE\\tbusy\\tnone\\tunknown\\tbusy')
    sys.exit(1)
if a[0] == 'thermal-failsafe' and active.exists() and active.read_text().strip() == a[1]:
    active.unlink()
if a[0] == 'thermal-recover' and active.exists(): active.unlink()
''')
    helper.chmod(0o755)
    env = dict(os.environ, ATB_TEST_STATE=str(state), ATB_TEST_SENSOR=str(sensor), ATB_TEST_HELPER=str(helper))
    processes = []

    def start(role):
        process = subprocess.Popen([str(binary), role], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        processes.append(process)
        return process

    def wait_for(predicate, description, timeout=9):
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            if predicate(): return
            time.sleep(0.05)
        raise AssertionError(description + ": " + (log.read_text() if log.exists() else "no log"))

    def contents():
        return log.read_text() if log.exists() else ""

    try:
        controller, watchdog = start("controller"), start("watchdog")
        wait_for(lambda: (state / "thermal.controller").exists() and (state / "thermal.watchdog").exists(), "heartbeats")
        (state / "thermal.active").write_text("first\n")
        wait_for(lambda: "thermal first 8 12 0" in contents(), "initial safe limits")
        (state / "busy").touch()
        time.sleep(2)
        assert contents().splitlines().count("thermal first 8 12 0") == 1, "unchanged limits were rewritten"
        assert "thermal-failsafe first" not in contents(), "lock contention ended the session"
        (state / "busy").unlink()
        controller.kill()
        controller.wait(timeout=3)
        wait_for(lambda: "thermal-failsafe first" in contents() and not (state / "thermal.active").exists(), "dead controller")

        controller = start("controller")
        wait_for(lambda: (state / "thermal.controller").read_text().strip() == str(controller.pid), "new controller heartbeat")
        (state / "thermal.active").write_text("second\n")
        wait_for(lambda: "thermal second 8 12 0" in contents(), "second session")
        watchdog.kill()
        watchdog.wait(timeout=3)
        wait_for(lambda: "thermal-failsafe second" in contents() and not (state / "thermal.active").exists(), "dead watchdog")

        watchdog = start("watchdog")
        wait_for(lambda: (state / "thermal.watchdog").read_text().strip() == str(watchdog.pid), "new watchdog heartbeat")
        sensor.write_text("invalid\n")
        (state / "thermal.active").write_text("third\n")
        wait_for(lambda: "thermal-failsafe third" in contents() and not (state / "thermal.active").exists(), "sensor failure")
        (state / "thermal.active").write_text("\n")
        wait_for(lambda: "thermal-recover" in contents() and not (state / "thermal.active").exists(), "corrupt session")
        print("controller lifecycle scenarios passed")
    finally:
        for process in processes:
            if process.poll() is None: process.terminate()
        for process in processes:
            if process.poll() is None: process.wait(timeout=3)
