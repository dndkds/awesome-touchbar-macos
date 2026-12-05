#!/usr/bin/env python3
"""Exercise the helper in an isolated directory with fake system commands."""
import json
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import threading
import time

SOURCE = Path(__file__).resolve().parents[1] / "apply_mode.sh"

with tempfile.TemporaryDirectory(prefix="atb-helper-test-") as directory:
    root = Path(directory)
    bindir, state = root / "bin", root / "state"
    bindir.mkdir()
    state.mkdir()
    model = root / "device.json"
    model.write_text(json.dumps({"pl1": 33048, "pl2": 33128, "turbo": 1, "low": 0}))
    log = root / "writes"
    fail = root / "fail-readback"

    def executable(path, text):
        path.write_text(text)
        path.chmod(0o755)

    executable(bindir / "sysctl", "#!/bin/bash\ncase \"$*\" in *hw.model*) echo MacBookPro16,3;; *) echo 'Intel(R) Core(TM) i5-8257U CPU';; esac\n")
    executable(bindir / "sw_vers", "#!/bin/bash\necho 13.7.8\n")
    fake = f'''#!/usr/bin/python3
import json, pathlib, sys
state = pathlib.Path({str(model)!r})
log = pathlib.Path({str(log)!r})
fail = pathlib.Path({str(fail)!r})
d = json.loads(state.read_text())
a = sys.argv[1:]
if pathlib.Path(sys.argv[0]).name == 'pmset':
    if a[:2] == ['-g', 'custom']:
        print('Battery Power:\\n lowpowermode', d['low'], '\\nAC Power:\\n lowpowermode', d['low'])
    else:
        d['low'] = int(a[-1]); state.write_text(json.dumps(d))
elif a == ['limits']:
    print(d['pl1'], d['pl2'], 0)
elif a == ['turbo']:
    print(d['turbo'])
else:
    with log.open('a') as f: f.write(' '.join(a) + '\\n')
    if a[0] == 'thermal':
        d['pl1'], d['pl2'], d['turbo'] = 32768 + int(a[1])*8, 32768 + int(a[2])*8, int(a[3])
        if fail.exists() and a[1:] != ['8', '12', '0']:
            d['pl1'], d['pl2'], d['turbo'] = 32832, 32864, 0
            state.write_text(json.dumps(d))
            sys.exit(1)
    elif a[0] == 'setlimits': d['pl1'], d['pl2'] = int(a[1]), int(a[2])
    elif a[0] == 'turbo': d['turbo'] = int(a[1])
    state.write_text(json.dumps(d))
'''
    executable(bindir / "pmset", fake)
    executable(root / "mmioshift", fake)
    helper = SOURCE.read_text().replace('export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C',
                                       f'export PATH={shlex.quote(str(bindir))}:/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C')
    helper = helper.replace('if [[ $EUID != 0 ]]; then', 'if false; then')
    helper = helper.replace('state_dir=/Library/PrivilegedHelperTools/com.arthur.AwesomeTouchBar.PowerMode/state',
                            f'state_dir={shlex.quote(str(state))}')
    executable(root / "apply_mode.sh", helper)

    def run(*args, expected=0, contains=""):
        result = subprocess.run([str(root / "apply_mode.sh"), *args], text=True, capture_output=True)
        assert result.returncode == expected, (args, result.stdout, result.stderr, result.returncode)
        assert contains in result.stdout, (args, result.stdout, result.stderr)
        return result

    run("thermal", "session1", "20", "30", "1", expected=1, contains="inactive")
    assert not log.exists()
    subprocess.run(["/usr/bin/shlock", "-f", str(state / "lock"), "-p", str(os.getpid())], check=True)
    release = threading.Timer(0.2, lambda: (state / "lock").unlink())
    release.start()
    try:
        run("status", contains="\tok\thardware\t")
    finally:
        release.join()
    (state / "thermal.active").write_text("session1\n")
    subprocess.run(["/usr/bin/shlock", "-f", str(state / "lock"), "-p", str(os.getpid())], check=True)
    try:
        run("thermal", "session1", "20", "30", "1", expected=1, contains="\tbusy\t")
        assert not log.exists()
    finally:
        (state / "lock").unlink()
    run("thermal", "old-session", "20", "30", "1", expected=1, contains="inactive")
    run("thermal", "session1", "20", "30", "1", contains="\tok\thardware\tmax\t")
    assert json.loads(model.read_text()) == {"pl1": 32928, "pl2": 33008, "turbo": 1, "low": 0}
    before = log.read_text()
    run("thermal", "session1", "36", "45", "1", expected=64)
    assert log.read_text() == before

    fail.touch()
    run("thermal", "session1", "25", "30", "1", expected=1, contains="\tpartial\t")
    d = json.loads(model.read_text())
    assert (d["pl1"], d["pl2"], d["turbo"]) == (32832, 32864, 0)
    assert (state / "pending.hardware").exists()
    before = log.read_text()
    run("thermal", "session1", "20", "30", "1", expected=1, contains="inactive")
    assert log.read_text() == before
    fail.unlink()
    run("apply", "eco", contains="\tok\thardware\teco\t")
    assert not (state / "thermal.active").exists()
    assert not (state / "pending.hardware").exists()
    run("thermal", "session1", "20", "30", "1", expected=1, contains="inactive")
    (state / "thermal.active").write_text("session2\n")
    run("thermal", "session2", "25", "30", "1", contains="\tok\thardware\tmax\t")
    run("thermal-failsafe", "session1", contains="\tok\t")
    assert (state / "thermal.active").exists()
    run("thermal-failsafe", "session2", contains="\tok\t")
    d = json.loads(model.read_text())
    assert (d["pl1"], d["pl2"], d["turbo"]) == (32832, 32864, 0)
    assert not (state / "thermal.active").exists()
    assert not (state / "pending.hardware").exists()
    run("thermal-failsafe", "session2", contains="\tok\t")
    (state / "thermal.active").write_text("")
    run("thermal-recover", contains="\tok\t")
    assert not (state / "thermal.active").exists()
    run("apply", "eco", contains="\tok\thardware\teco\t")
    run("apply", "max", expected=1, contains="controller")
    heartbeats = [state / f"thermal.{role}" for role in ("controller", "watchdog")]
    for path in heartbeats:
        path.write_text(f"{os.getpid()}\n")
    stop_heartbeats = threading.Event()

    def refresh_heartbeats():
        while not stop_heartbeats.wait(0.5):
            for path in heartbeats:
                os.utime(path, None)

    heartbeat_thread = threading.Thread(target=refresh_heartbeats)
    heartbeat_thread.start()
    try:
        run("apply", "max", contains="\tok\thardware\tmax\t")
        session = (state / "thermal.active").read_text().strip()
        d = json.loads(model.read_text())
        assert (d["pl1"], d["pl2"], d["turbo"], d["low"]) == (32832, 32864, 0, 0)
        platform_probe = bindir / "sw_vers"
        saved_platform_probe = platform_probe.read_text()
        platform_probe.write_text("#!/bin/bash\nexit 88\n")
        try:
            run("thermal", session, "25", "30", "1", contains="\tok\thardware\tmax\t")
        finally:
            platform_probe.write_text(saved_platform_probe)
        run("status", contains="\tok\thardware\tmax\t")
    finally:
        stop_heartbeats.set()
        heartbeat_thread.join()
    (state / "thermal.watchdog").unlink()
    run("status", expected=1, contains="controller")
    run("apply", "eco", contains="\tok\thardware\teco\t")
    assert not (state / "thermal.active").exists()
    if len(sys.argv) > 1:
        sensor = root / "sensor"
        sensor.write_text("70\n")
        environment = dict(os.environ, ATB_TEST_STATE=str(state), ATB_TEST_SENSOR=str(sensor),
                           ATB_TEST_HELPER=str(root / "apply_mode.sh"))
        for role in ("controller", "watchdog"):
            (state / f"thermal.{role}").unlink(missing_ok=True)
        processes = []
        try:
            for role in ("controller", "watchdog"):
                processes.append(subprocess.Popen([sys.argv[1], role], env=environment,
                                                 stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))
            deadline = time.monotonic() + 8
            while time.monotonic() < deadline and not all((state / f"thermal.{r}").exists() for r in ("controller", "watchdog")):
                time.sleep(0.05)
            run("apply", "max", contains="\tok\thardware\tmax\t")
            deadline = time.monotonic() + 8
            while time.monotonic() < deadline:
                d = json.loads(model.read_text())
                if d["turbo"] == 1: break
                time.sleep(0.1)
            else: raise AssertionError("controller did not increase limits")
            processes[1].kill()
            processes[1].wait(timeout=3)
            deadline = time.monotonic() + 8
            while time.monotonic() < deadline and (state / "thermal.active").exists():
                time.sleep(0.1)
            assert not (state / "thermal.active").exists(), "watchdog failure was not handled"
            d = json.loads(model.read_text())
            assert (d["pl1"], d["pl2"], d["turbo"]) == (32832, 32864, 0)
            assert (state / "pending.hardware").exists()
        finally:
            for process in processes:
                if process.poll() is None: process.terminate()
            for process in processes:
                if process.poll() is None: process.wait(timeout=3)
    print("helper thermal integration scenarios passed")
