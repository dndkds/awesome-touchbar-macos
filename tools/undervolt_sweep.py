#!/usr/bin/env python3
"""Андервольт CPU/Cache и замер выигрыша на MacBookPro16,3.

Запуск:
    sudo python3 tools/undervolt_sweep.py

Что делает:
  1. возвращает MMIO PACKAGE_POWER_LIMIT в исходное состояние (лимиты выключены);
  2. грузит VoltageShift.kext из /tmp (права root:wheel, репозиторий не трогает);
  3. читает текущие смещения через OC Mailbox;
  4. baseline -> ступени из ATB_UV_STEPS (по умолчанию "-50 -75"), на каждой:
     остывание до 60 C, 20 с прогрев, 60 с замер;
  5. оставляет лучшую по герцам ступень и пишет /tmp/atb-uv-report.json.

Перебор напряжения может привести к зависанию или панике ядра — это цена
андервольта. Перезагрузку скрипт не делает и не требует.
"""

import json
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import tune_sweep as base  # noqa: E402

ROOT = base.ROOT
TOOL = os.path.join(ROOT, "tools", "atb-uv")
MMIO = os.path.join(ROOT, "MMIOShift", "mmioshift")
VS_KEXT = os.path.join(ROOT, "TurboBoostOff", "VoltageShift.kext")
STAGE_DIR = "/tmp/atb-uv"
REPORT = "/tmp/atb-uv-report.json"

MMIO_STOCK_RAW = "0x0000000000010000"   # то, что было до всех опытов
COOLDOWN_TARGET = 60.0
COOLDOWN_TIMEOUT = 180
WARMUP_S = 20


def uv(*args):
    res = base.run([TOOL] + [str(a) for a in args])
    return res.returncode, ((res.stdout or "") + (res.stderr or "")).strip()


def ensure_kext():
    if "com.sicreative.VoltageShift" in (base.run(["kmutil", "showloaded"]).stdout or ""):
        base.log("[ok] VoltageShift.kext загружен")
        return
    import shutil
    stage = os.path.join(STAGE_DIR, "VoltageShift.kext")
    os.makedirs(STAGE_DIR, exist_ok=True)
    if os.path.exists(stage):
        shutil.rmtree(stage)
    shutil.copytree(VS_KEXT, stage, symlinks=True)
    base.run(["chown", "-R", "0:0", stage])
    base.run(["chmod", "-R", "755", stage])
    base.run(["xattr", "-cr", stage])
    base.log("[..] загружаю VoltageShift.kext из " + stage)
    res = base.run(["kmutil", "load", "-p", stage])
    if "com.sicreative.VoltageShift" not in (base.run(["kmutil", "showloaded"]).stdout or ""):
        base.die("VoltageShift.kext не загрузился:\n"
                 f"    {((res.stdout or '') + (res.stderr or '')).strip()[:600]}")
    base.log("[ok] VoltageShift.kext загружен")


def cooldown():
    started = time.time()
    while time.time() - started < COOLDOWN_TIMEOUT:
        temp = base.read_temp()
        if temp is not None and temp <= COOLDOWN_TARGET:
            base.log(f"[..] остыл до {temp:.1f} C")
            return
        time.sleep(5)
    base.log("[!] не дождался остывания, продолжаю как есть")


def measure_step(label):
    cooldown()
    load = base.start_load(8)
    try:
        time.sleep(WARMUP_S)
        row = base.measure(base.MEASURE_S)
    finally:
        base.stop_load(load)
    row["step"] = label
    base.log(f"   {row['step']:>10}: {row['ghz_avg']} GHz · {row['power_w_avg']} W · "
             f"{row['temp_max']} C · limit {row['speed_limit']}")
    return row


def main():
    if os.geteuid() != 0:
        base.die("нужен root: sudo python3 tools/undervolt_sweep.py")
    if not os.path.exists(TOOL):
        base.die(f"нет {TOOL} — собери: clang++ -std=c++17 -O2 -framework IOKit "
                 f"-framework CoreFoundation tools/atb_uv.cpp -o tools/atb-uv")
    if not base.on_ac():
        base.die("нужно питание от сети")

    steps = [-50, -75]
    raw_steps = os.environ.get("ATB_UV_STEPS", "").strip()
    if raw_steps:
        steps = [int(x) for x in raw_steps.split()]

    # 1. MMIO обратно в исходное состояние: лимиты выключены.
    base.log(f"[..] MMIO PACKAGE_POWER_LIMIT -> {MMIO_STOCK_RAW}")
    base.run([MMIO, "write", "0xFED159A0", MMIO_STOCK_RAW])
    base.log(base.run([MMIO, "plinfo"]).stdout.strip())

    # 2. Kext и текущее состояние.
    ensure_kext()
    rc, out = uv("read")
    base.log("[..] смещения до старта:\n" + out)

    results = []
    best = None
    applied = False
    try:
        results.append(measure_step("stock"))

        for mv in steps:
            base.log(f"\n== {mv} mV ==")
            rc, out = uv("offset", mv, mv)
            if rc != 0:
                base.log(out)
                base.die("OC Mailbox не принял смещение — вероятно OC_Locked в прошивке. "
                         "Андервольт на этой машине недоступен, ничего не изменено.")
            applied = True
            base.log(out)
            results.append(measure_step(f"{mv} mV"))

        def score(row):
            return row["ghz_avg"] if row["ghz_avg"] is not None else -1

        best = max(results, key=score)
        if score(best) <= score(results[0]):
            best = results[0]
    finally:
        if best is not None:
            if best["step"] == "stock":
                uv("clear")
                base.log("\n[ok] смещения сброшены в 0 mV (андервольт не дал выигрыша)")
            else:
                mv = int(best["step"].split()[0])
                uv("offset", mv, mv)
                base.log(f"\n[ok] оставлен андервольт {mv} mV")
        elif applied:
            uv("clear")
            base.log("\n[..] аварийный сброс смещений в 0 mV")

        report = {
            "steps": steps,
            "temp_limit": base.TEMP_LIMIT,
            "results": results,
            "best": best,
        }
        with open(REPORT, "w") as fh:
            json.dump(report, fh, ensure_ascii=False, indent=2)

        base.log("\n=== ИТОГ ===")
        for row in results:
            base.log(f"{row['step']:>10}: {row['ghz_avg']} GHz · {row['power_w_avg']} W · "
                     f"{row['temp_max']} C")
        base.log(f"Отчёт: {REPORT}")


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        print("\n[!] прервано", file=sys.stderr)
        sys.exit(130)
