#!/usr/bin/env python3
import json
import os
from pathlib import Path
import signal
import subprocess
import tempfile
import time

measure = Path(__file__).resolve().parents[1] / "Benchmark" / "measure.py"
with tempfile.TemporaryDirectory(prefix="atb-benchmark-test-") as directory:
    root = Path(directory)
    probe, worker = root / "probe", root / "worker"
    probe.write_text('''#!/usr/bin/python3
import os, time
print('TCXC,TC0E,TC0F,TC1C,TC2C,control_max,fan_rpm', flush=True)
mode = os.environ['FAKE_TEMPERATURE']
value = 'bad' if mode == 'invalid' else ('75' if mode == 'hot' else '60')
while True:
    print(','.join([value] * 6 + ['2200']), flush=True)
    time.sleep(0.1)
''')
    worker.write_text('''#!/usr/bin/python3
import os, time
step = 10 if os.environ.get('FAKE_LONG_RUN') else 0.1
n = 0
while True:
    n += 1
    print(f'{n},{n * step},{n * 100},0', flush=True)
    time.sleep(0.1)
''')
    probe.chmod(0o755)
    worker.chmod(0o755)
    for mode, expected, code in (("cold", "completed", 0), ("hot", "temperature_limit", 1), ("invalid", "error:", 1)):
        trace = root / (mode + ".jsonl")
        result = subprocess.run(["python3", str(measure), "--probe", str(probe), "--worker", str(worker), "--seconds", "2", "--trace", str(trace)],
                                env=dict(os.environ, FAKE_TEMPERATURE=mode), text=True, capture_output=True, timeout=8)
        assert result.returncode == code, (result.stdout, result.stderr)
        report = json.loads(result.stdout)
        assert report["reason"].startswith(expected), report
        if mode == "cold":
            assert report["operations_per_second"] > 0
            assert report["last_60s_cpu_operations_per_second"] is None
            first = json.loads(trace.read_text().splitlines()[0])
            assert first["TCXC"] == 60 and first["fan_rpm"] == 2200
        else: assert report["workers"] == 0
    result = subprocess.run(["python3", str(measure), "--probe", str(probe), "--worker", str(worker), "--gpu-worker", str(worker), "--seconds", "2"],
                            env=dict(os.environ, FAKE_TEMPERATURE="cold", FAKE_LONG_RUN="1"), text=True, capture_output=True, timeout=8)
    report = json.loads(result.stdout)
    assert result.returncode == 0 and report["operations_per_second"] > 0 and report["gpu_threads_per_second"] > 0, report
    assert report["last_60s_cpu_operations_per_second"] == report["last_60s_gpu_threads_per_second"] == 10, report
    result = subprocess.run(["python3", str(measure), "--probe", str(probe), "--worker", str(worker), "--seconds", "2", "--start-below", "72", "--stop-at", "74"],
                            env=dict(os.environ, FAKE_TEMPERATURE="hot"), text=True, capture_output=True, timeout=8)
    report = json.loads(result.stdout)
    assert result.returncode == 1 and report["reason"] == "temperature_limit" and report["workers"] == 0, report
    trace = root / "interrupted.jsonl"
    command = ["python3", str(measure), "--probe", str(probe), "--worker", str(worker),
               "--seconds", "8", "--trace", str(trace)]
    with subprocess.Popen(command, env=dict(os.environ, FAKE_TEMPERATURE="cold"),
                          text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as run:
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            if trace.exists() and len(trace.read_text().splitlines()) >= 2:
                run.send_signal(signal.SIGINT)
                break
            time.sleep(0.05)
        else:
            run.kill()
            raise AssertionError("benchmark did not start")
        stdout, stderr = run.communicate(timeout=10)
        report = json.loads(stdout)
        assert run.returncode == 130 and report["reason"] == "interrupted", (report, stderr)
        assert report["workers"] == 1 and report["samples"] >= 2, report
    print("benchmark safety scenarios passed")
