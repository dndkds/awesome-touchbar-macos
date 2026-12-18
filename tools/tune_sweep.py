#!/usr/bin/env python3
"""Свип PL1/PL2 на MacBookPro16,3 и поиск колена по устойчивым герцам.

Запуск:
    sudo python3 tools/tune_sweep.py

Что делает:
  1. проверяет AC-питание и загружает MMIOShift.kext (если ещё не загружен);
  2. снимает базовую точку на текущих лимитах;
  3. проходит лестницу PL1 25 -> 30 -> 35 -> 45 Вт (PL2 = PL1 + 10);
  4. на каждой ступени: 30 с прогрев, 60 с замер (powermetrics + max-датчик);
  5. останавливается на температуре > 92 C, на CPU_Speed_Limit < 100
     или когда прирост герц меньше 50 МГц;
  6. оставляет лучшую ступень и пишет /tmp/atb-tune-report.json.

Система не перезагружается. thermald выключается на время свипа и остаётся
выключенным — команда возврата печатается в конце.
"""

import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
MMIO = os.path.join(ROOT, "MMIOShift", "mmioshift")
KEXT = os.path.join(ROOT, "MMIOShift", "MMIOShift.kext")
APP = os.path.join(ROOT, "AwesomeTouchBar.app", "Contents", "MacOS", "AwesomeTouchBar")
THERMALD = "/System/Library/LaunchDaemons/com.apple.thermald.plist"
REPORT = "/tmp/atb-tune-report.json"

TEMP_LIMIT = 92.0
GAIN_FLOOR_GHZ = 0.05          # 50 МГц
STEPS = [(25, 35), (30, 40), (35, 45), (45, 60)]
WARMUP_S = 30
MEASURE_S = 60
STOCK_PL = (15, 25)

POWER_RE = re.compile(r"package power[^:]*:\s*([0-9.]+)\s*W")
FREQ_RE = re.compile(
    r"System Average frequency as fraction of nominal:\s*[0-9.]+%\s*\(([0-9.]+)")
TEMP_RE = re.compile(r"CPU max = ([0-9.]+) C")
SPEED_RE = re.compile(r"CPU_Speed_Limit\s*=\s*(\d+)")


def run(cmd, **kw):
    return subprocess.run(cmd, capture_output=True, text=True, **kw)


def die(msg, code=1):
    print("\n[!] " + msg, file=sys.stderr)
    sys.exit(code)


def log(msg):
    print(msg, flush=True)


def on_ac():
    return "AC Power" in (run(["pmset", "-g", "batt"]).stdout or "")


def kext_loaded():
    return "com.local.MMIOShift" in (run(["kmutil", "showloaded"]).stdout or "")


def ensure_kext():
    if kext_loaded():
        log("[ok] MMIOShift.kext загружен")
        return

    # kmutil требует бандл во владении root:wheel и без записи для группы.
    # Копируем в /tmp, чтобы не менять права в рабочем репозитории.
    stage_dir = "/tmp/atb-tune"
    stage = os.path.join(stage_dir, "MMIOShift.kext")
    os.makedirs(stage_dir, exist_ok=True)
    if os.path.exists(stage):
        shutil.rmtree(stage)
    shutil.copytree(KEXT, stage, symlinks=True)
    run(["chown", "-R", "0:0", stage])
    run(["chmod", "-R", "755", stage])
    run(["xattr", "-cr", stage])

    log("[..] загружаю MMIOShift.kext из " + stage)
    res = run(["kmutil", "load", "-p", stage])
    if kext_loaded():
        log("[ok] MMIOShift.kext загружен")
        return

    sip = run(["csrutil", "status"]).stdout.strip()
    die(
        "не удалось загрузить MMIOShift.kext — дальше пути нет.\n"
        f"    stdout: {res.stdout.strip()}\n"
        f"    stderr: {res.stderr.strip()[:800]}\n"
        f"    SIP: {sip}\n"
        "    Если ошибка снова про ownership/signing — скажи мне, разберёмся.\n"
        "    Перезагрузку сам не делай."
    )


def plinfo():
    res = run([MMIO, "plinfo"])
    return ((res.stdout or "") + (res.stderr or "")).strip()


def set_pl(pl1, pl2):
    res = run([MMIO, "setpl", str(pl1), str(pl2)])
    ok = res.returncode == 0
    detail = ((res.stdout or "") + (res.stderr or "")).strip()
    if not ok:
        log(f"[!] setpl {pl1}/{pl2} rc={res.returncode} {detail}")
    return ok, detail


def read_temp():
    res = run([APP, "--dump-temps"], timeout=15)
    match = TEMP_RE.search(res.stdout or "")
    return float(match.group(1)) if match else None


def speed_limit():
    match = SPEED_RE.search(run(["pmset", "-g", "therm"]).stdout or "")
    return int(match.group(1)) if match else None


def start_load(workers=8):
    return [
        subprocess.Popen(
            ["/usr/bin/yes"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
        )
        for _ in range(workers)
    ]


def stop_load(procs):
    for proc in procs:
        try:
            proc.send_signal(signal.SIGKILL)
        except Exception:
            pass
    for proc in procs:
        try:
            proc.wait(timeout=5)
        except Exception:
            pass
    log(f"[ok] снято {len(procs)} нагрузочных процессов")


def measure(duration_s):
    """Замер под нагрузкой: powermetrics в файл, температуры параллельно."""
    handle = tempfile.NamedTemporaryFile(delete=False, suffix=".pm")
    handle.close()
    temps = []
    try:
        with open(handle.name, "w") as fh:
            proc = subprocess.Popen(
                ["/usr/bin/powermetrics",
                 "--samplers", "cpu_power,gpu_power,thermal",
                 "-i", "1000", "-n", str(duration_s)],
                stdout=fh, stderr=subprocess.STDOUT)
            while proc.poll() is None:
                value = read_temp()
                if value:
                    temps.append(value)
                time.sleep(3)
        with open(handle.name, errors="ignore") as fh:
            data = fh.read()
    finally:
        try:
            os.unlink(handle.name)
        except OSError:
            pass

    powers = [float(x) for x in POWER_RE.findall(data)]
    freqs = [float(x) for x in FREQ_RE.findall(data)]
    return {
        "power_w_avg": round(sum(powers) / len(powers), 2) if powers else None,
        "power_w_max": round(max(powers), 2) if powers else None,
        "ghz_avg": round(sum(freqs) / len(freqs) / 1000.0, 3) if freqs else None,
        "ghz_min": round(min(freqs) / 1000.0, 3) if freqs else None,
        "ghz_max": round(max(freqs) / 1000.0, 3) if freqs else None,
        "temp_max": round(max(temps), 1) if temps else None,
        "temp_avg": round(sum(temps) / len(temps), 1) if temps else None,
        "speed_limit": speed_limit(),
    }


def main():
    if os.geteuid() != 0:
        die("нужен root: sudo python3 tools/tune_sweep.py")
    for path, what in ((MMIO, "mmioshift"), (APP, "AwesomeTouchBar")):
        if not os.path.exists(path):
            die(f"нет {what}: {path}")
    if not os.path.isdir(KEXT):
        die(f"нет kext: {KEXT}")
    if not on_ac():
        die("ноутбук на батарее — замер бессмысленен, включи питание")

    cpu = run(["sysctl", "-n", "machdep.cpu.brand_string"]).stdout.strip()
    log(f"[ok] {cpu}")
    ensure_kext()

    before = plinfo()
    log("[..] PL до старта:\n" + before)

    had_thermald = subprocess.run(
        ["pgrep", "-x", "thermald"], capture_output=True
    ).returncode == 0
    if had_thermald:
        run(["launchctl", "bootout", "system", THERMALD])
        log("[..] thermald выключен на время свипа")

    results = []
    best = None
    load = start_load(8)
    try:
        log("\n== stock ==")
        time.sleep(WARMUP_S)
        row = measure(MEASURE_S)
        row.update({"step": "stock", "pl1": None, "pl2": None})
        results.append(row)
        log(f"   {row['ghz_avg']} GHz · {row['power_w_avg']} W avg · "
            f"{row['temp_max']} °C max · limit {row['speed_limit']}")

        prev_ghz = row["ghz_avg"]

        for pl1, pl2 in STEPS:
            log(f"\n== PL {pl1}/{pl2} ==")
            ok, detail = set_pl(pl1, pl2)
            if not ok and len(results) == 1:
                die(f"setpl не работает: {detail}")
            time.sleep(WARMUP_S)
            row = measure(MEASURE_S)
            row.update({"step": f"{pl1}/{pl2}", "pl1": pl1, "pl2": pl2})
            results.append(row)
            log(f"   {row['ghz_avg']} GHz · {row['power_w_avg']} W avg · "
                f"{row['temp_max']} °C max · limit {row['speed_limit']}")

            stop = []
            if row["temp_max"] and row["temp_max"] > TEMP_LIMIT:
                stop.append(f"температура выше {TEMP_LIMIT:.0f} °C")
            if row["speed_limit"] is not None and row["speed_limit"] < 100:
                stop.append(f"CPU_Speed_Limit {row['speed_limit']}")
            gain = None
            if row["ghz_avg"] is not None and prev_ghz is not None:
                gain = row["ghz_avg"] - prev_ghz
                if gain < GAIN_FLOOR_GHZ:
                    stop.append(f"прирост {gain * 1000:.0f} МГц < 50")
            row["gain_ghz"] = round(gain, 3) if gain is not None else None

            if stop:
                log("   стоп: " + ", ".join(stop))
                best = results[-2]
                break
            best = row
            prev_ghz = row["ghz_avg"]
    finally:
        stop_load(load)
        if best and best.get("pl1"):
            set_pl(best["pl1"], best["pl2"])
            log(f"\n[ok] оставлен режим PL {best['pl1']}/{best['pl2']}")
        else:
            set_pl(*STOCK_PL)
            log(f"\n[..] откат на сток PL {STOCK_PL[0]}/{STOCK_PL[1]}")
        time.sleep(5)
        idle_temp = read_temp()

        report = {
            "cpu": cpu,
            "pl_before": before,
            "thermald_was_running": had_thermald,
            "temp_limit": TEMP_LIMIT,
            "results": results,
            "best": best,
            "idle_temp_after": idle_temp,
        }
        with open(REPORT, "w") as fh:
            json.dump(report, fh, ensure_ascii=False, indent=2)

        log("\n=== ИТОГ ===")
        header = f"{'ступень':>9} | {'ГГц':>6} | {'Вт avg':>7} | {'Вт max':>7} | {'°C max':>6} | {'limit':>5}"
        log(header)
        log("-" * len(header))
        for row in results:
            def fmt(value):
                return "—" if value is None else str(value)
            log(f"{row['step']:>9} | {fmt(row['ghz_avg']):>6} | {fmt(row['power_w_avg']):>7} | "
                f"{fmt(row['power_w_max']):>7} | {fmt(row['temp_max']):>6} | {fmt(row['speed_limit']):>5}")
        if best:
            log(f"\nКолено: PL {best.get('pl1')}/{best.get('pl2')} — "
                f"{best['ghz_avg']} ГГц, {best['power_w_avg']} Вт, {best['temp_max']} °C")
        log(f"Отчёт: {REPORT}")
        if had_thermald:
            log("[!] thermald оставлен выключенным. Вернуть: "
                f"sudo launchctl bootstrap system {THERMALD}")


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        print("\n[!] прервано пользователем", file=sys.stderr)
        sys.exit(130)
