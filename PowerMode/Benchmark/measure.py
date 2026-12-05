#!/usr/bin/env python3
"""Bounded CPU benchmark monitored by the read-only temperature probe."""
import argparse
import csv
import io
import json
import math
import os
import re
import selectors
import statistics
import subprocess
import sys
import tempfile
import time

parser = argparse.ArgumentParser()
parser.add_argument("--probe", required=True)
parser.add_argument("--worker", required=True)
parser.add_argument("--gpu-worker", help="optional Metal workload executable")
parser.add_argument("--workers", type=int, default=1, choices=range(1, 5))
parser.add_argument("--seconds", type=int, default=12, choices=range(1, 1201))
parser.add_argument("--stop-at", type=int, default=74, choices=range(68, 88), metavar="68..87")
parser.add_argument("--start-below", type=int, default=68, choices=range(64, 80), metavar="64..79")
parser.add_argument("--require-speed-limit", type=int, choices=range(1, 101),
                    help="refuse to start until macOS CPU_Speed_Limit reaches this percentage")
parser.add_argument("--start-timeout", type=int, default=180,
                    help="seconds to wait for the required CPU speed limit before starting")
parser.add_argument("--ghz-file", help="optional file updated by a privileged powermetrics loop")
parser.add_argument("--trace", help="write sensor samples as JSON lines; must not already exist")
args = parser.parse_args()
if args.start_below >= args.stop_at:
    parser.error("--start-below must be lower than --stop-at")


def cpu_speed_limit():
    """Read macOS's own CPU speed limit, which can cap frequency below the PL."""
    try:
        output = subprocess.run(["pmset", "-g", "therm"], capture_output=True,
                                text=True, timeout=1).stdout
    except (OSError, subprocess.SubprocessError):
        return None
    values = re.findall(r"CPU_Speed_Limit\s*=\s*(\d+)", output)
    return int(values[-1]) if values else None


def cpu_ghz(path):
    """Read the latest average CPU frequency from an external root sampler."""
    try:
        if time.time() - os.stat(path).st_mtime > 3: return None
        value = float(open(path, encoding="utf-8").read().strip())
        return value if math.isfinite(value) and 0 < value < 10 else None
    except (OSError, ValueError):
        return None

required = ("TCXC", "TC0E", "TC0F", "TC1C", "TC2C", "control_max")
probe = None
workers = []
files = []
gpu_worker = None
gpu_file = None
gpu_errors = None
peak = None
started = None
finished = None
reason = "probe_failure"
samples = 0
trace = None
speed_limit_samples = []
speed_limit_sample = None
speed_limit_time = 0.0
ghz_samples = []
ghz_sample = None
wait_started = None
try:
    if args.trace: trace = open(args.trace, "x", encoding="utf-8")
    probe = subprocess.Popen([args.probe, str((args.seconds + 10) * 4), "250"], stdout=subprocess.PIPE, bufsize=0)
    selector = selectors.DefaultSelector()
    selector.register(probe.stdout, selectors.EVENT_READ)
    pending = b""
    columns = None
    last_sample = time.monotonic()
    while True:
        now = time.monotonic()
        if started is not None and now - started >= args.seconds:
            reason = "completed"
            break
        if now - last_sample > 1.5:
            reason = "sensor_timeout"
            break
        if not selector.select(0.1): continue
        chunk = os.read(probe.stdout.fileno(), 4096)
        if not chunk:
            reason = "probe_ended"
            break
        pending += chunk
        while b"\n" in pending:
            line, pending = pending.split(b"\n", 1)
            row = next(csv.reader(io.StringIO(line.decode("ascii"))))
            if columns is None:
                columns = row
                if not all(name in columns for name in required): raise ValueError("missing sensor columns")
                continue
            data = dict(zip(columns, row))
            values = [float(data[name]) for name in required]
            if any(not math.isfinite(value) or not 10 < value < 120 for value in values):
                raise ValueError("invalid sensor value")
            last_sample = time.monotonic()
            samples += 1
            hottest = max(values)
            if last_sample - speed_limit_time >= 1 or speed_limit_sample is None:
                speed_limit_time = last_sample
                speed_limit_sample = cpu_speed_limit()
                if speed_limit_sample is not None:
                    speed_limit_samples.append(speed_limit_sample)
                if args.ghz_file:
                    ghz_sample = cpu_ghz(args.ghz_file)
                    if ghz_sample is not None:
                        ghz_samples.append(ghz_sample)
            if trace:
                sample = {"monotonic": last_sample, **dict(zip(required, values))}
                fan_rpm = data.get("fan_rpm", "").strip()
                if fan_rpm.isdecimal():
                    sample["fan_rpm"] = int(fan_rpm)
                if speed_limit_sample is not None:
                    sample["cpu_speed_limit"] = speed_limit_sample
                if ghz_sample is not None:
                    sample["ghz"] = ghz_sample
                trace.write(json.dumps(sample) + "\n")
                trace.flush()
            peak = hottest if peak is None else max(peak, hottest)
            if hottest >= args.stop_at:
                reason = "temperature_limit"
                break
            if started is None:
                if hottest >= args.start_below:
                    reason = "initial_temperature"
                    break
                if args.require_speed_limit is not None and (
                        speed_limit_sample is None or speed_limit_sample < args.require_speed_limit):
                    if wait_started is None:
                        wait_started = time.monotonic()
                    if time.monotonic() - wait_started >= args.start_timeout:
                        reason = "cpu_speed_limit"
                        break
                    continue
                started = time.monotonic()
                for _ in range(args.workers):
                    f = tempfile.TemporaryFile()
                    files.append(f)
                    workers.append(subprocess.Popen([args.worker], stdout=f, stderr=subprocess.DEVNULL))
                if args.gpu_worker:
                    gpu_file = tempfile.TemporaryFile()
                    gpu_errors = tempfile.TemporaryFile()
                    gpu_worker = subprocess.Popen([args.gpu_worker], stdout=gpu_file, stderr=gpu_errors)
            if any(worker.poll() is not None for worker in workers) or (gpu_worker and gpu_worker.poll() is not None):
                reason = "worker_ended"
                break
        if reason in ("temperature_limit", "initial_temperature", "cpu_speed_limit", "worker_ended"): break
except KeyboardInterrupt:
    reason = "interrupted"
except (OSError, ValueError, KeyError, UnicodeError) as error:
    reason = "error: " + str(error)
finally:
    finished = time.monotonic()
    for worker in workers:
        if worker.poll() is None: worker.terminate()
    if gpu_worker is not None and gpu_worker.poll() is None: gpu_worker.terminate()
    for worker in workers:
        try: worker.wait(timeout=2)
        except subprocess.TimeoutExpired:
            worker.kill()
            worker.wait()
    if gpu_worker is not None:
        try: gpu_worker.wait(timeout=2)
        except subprocess.TimeoutExpired:
            gpu_worker.kill()
            gpu_worker.wait()
    if probe is not None and probe.poll() is None:
        probe.terminate()
        try: probe.wait(timeout=2)
        except subprocess.TimeoutExpired:
            probe.kill()
            probe.wait()
    if trace: trace.close()

def rates_for_worker(f):
    f.seek(0)
    records = list(csv.reader(io.TextIOWrapper(f, encoding="ascii")))
    if len(records) < 2:
        return None, None
    last = records[-1]

    def rate_since(first):
        elapsed = float(last[1]) - float(first[1])
        if elapsed > 0: return (int(last[2]) - int(first[2])) / elapsed
        return None

    cutoff = float(last[1]) - 60
    steady_rate = None
    if float(records[0][1]) <= cutoff:
        first_in_window = next(record for record in records if float(record[1]) >= cutoff)
        steady_rate = rate_since(first_in_window)
    return rate_since(records[0]), steady_rate

def total_rate(rates):
    return round(sum(rates)) if rates and all(rate is not None for rate in rates) else None

cpu_rates = [rates_for_worker(f) for f in files]
gpu_rate, gpu_steady = rates_for_worker(gpu_file) if gpu_file else (None, None)
gpu_error = None
if gpu_errors:
    gpu_errors.seek(0)
    gpu_error = gpu_errors.read(2048).decode("utf-8", errors="replace").strip() or None
print(json.dumps({"reason": reason, "workers": len(workers), "samples": samples,
                  "start_below_c": args.start_below,
                  "stop_at_c": args.stop_at,
                  "require_speed_limit": args.require_speed_limit,
                  "min_cpu_speed_limit": min(speed_limit_samples) if speed_limit_samples else None,
                  "last_cpu_speed_limit": speed_limit_samples[-1] if speed_limit_samples else None,
                  "min_ghz": min(ghz_samples) if ghz_samples else None,
                  "median_ghz": round(statistics.median(ghz_samples), 2) if ghz_samples else None,
                  "max_ghz": max(ghz_samples) if ghz_samples else None,
                  "elapsed_s": round(finished - started, 2) if started is not None else 0,
                  "peak_c": peak, "operations_per_second": total_rate([rate for rate, _ in cpu_rates]),
                  "gpu_threads_per_second": total_rate([gpu_rate]),
                  "last_60s_cpu_operations_per_second": total_rate([rate for _, rate in cpu_rates]),
                  "last_60s_gpu_threads_per_second": total_rate([gpu_steady]), "gpu_error": gpu_error}))
sys.exit({"completed": 0, "interrupted": 130}.get(reason, 1))
