# Thermal validation notes

Target observed: MacBookPro16,3, i5-8257U, macOS 13.7.8. The installed Power Mode helper reported hardware `max` during observation. No power limits were changed in this experiment.

A short read-only sampling run used two CPU-load processes and polled the existing SMC reader every 250 ms. The load was stopped as soon as any reported sensor reached 74 °C, a sensor was missing, or sampling stalled. A 12-second timeout also bounded the run. The SMC temperature values repeated across several polls and appeared to update roughly once per second; this is an observation, not a guaranteed update rate. Fan speed updated more often.

Immediately before stopping, the largest reported sensor value rose from 72.72 °C to 78.00 °C in one update. `TC0F` read 75.36 °C and `TC1C` read 78.00 °C in the final sample. The 74 °C stop threshold therefore did not prevent a measured overshoot. This short run does not establish sensor accuracy, worst-case heating, sustained performance, or compliance with 88 °C.

`ThermalPolicy.swift` is an experimental policy. Its 76/79/82 °C thresholds and rate projection are initial estimates, not calibrated safety limits. The controller was subsequently installed for live evaluation, as described below. Further work must verify sensor identity and behavior under controlled sustained CPU and mixed loads.

`mmioshift thermal` provides a bounded, read-back-verified write primitive and attempts 8/12 W with Turbo disabled if an operation fails. The root-only internal `apply_mode.sh thermal` operation serializes it with profile switching and requires a protected active-session marker. Hardware `max` creates a session only after both controller and watchdog heartbeats are fresh, starting from 8/12 W with Turbo disabled. This path was tested with simulated system commands and subsequently exercised on the target machine. The existing sudoers rule does not grant access to either internal operation.

`Controller/main.swift` contains separate controller and watchdog roles. Each writes a heartbeat, checks the other process, and requests a conservative fallback if its peer disappears. Sensor failures also request fallback. The helper requires a matching session token for both ordinary and fallback writes, preventing delayed requests from changing a later session. Lifecycle tests run both roles against a fake helper and sensor, including killing either process. The launchd jobs were installed for the live checks below. Simultaneous process failure, a stalled kernel call, reboot and sleep have not been verified; software polling cannot guarantee a hard thermal ceiling.

`Monitor/main.swift` connects this policy to read-only SMC sampling. The control measurement is the maximum of `TCXC`, `TC0E`, `TC0F`, `TC1C` and `TC2C`; all five must be valid. This selection is specific to the observed machine and is not proof that these keys capture the true hottest CPU junction. An SMC call returning successfully does not establish how fresh the underlying hardware value is. The monitor prints proposed limits only; it cannot change the hardware.

To build and run the observation tool from the project directory without replacing the app or helper:

```sh
clang -c -O2 -fobjc-arc -I Sources/ObjCBridge/include Sources/ObjCBridge/DFRBridge.m -o /tmp/atb-thermal-bridge.o
swiftc -O -import-objc-header Sources/ObjCBridge/include/DFRBridge.h PowerMode/ThermalPolicy.swift PowerMode/Monitor/main.swift /tmp/atb-thermal-bridge.o -framework AppKit -framework IOKit -o /tmp/atb-thermal-monitor
/tmp/atb-thermal-monitor 30
```

## Bounded CPU benchmark

`Benchmark/measure.py` runs up to four instances of the integer workload in `Benchmark/cpu_work.c`, sampling the five required sensors at 250 ms intervals. It refuses to start at 68 °C or above by default and terminates the workload on a failed or missing sample, a sampling timeout, or the selected stop threshold (74 °C by default, configurable up to 87 °C). Due to sensor caching and thermal inertia, actual peaks can exceed the stop threshold; this is not a hardware safety limit. Compare rates only for the same binary and workload. The report includes the last full minute for each worker when available, so the initial power ramp does not dominate the comparison.

Pass `--trace /path/to/new-file.jsonl` to save individual sensor readings and fan RPM when available. The command refuses to overwrite an existing trace.

For a mixed CPU/GPU run, build `Benchmark/gpu_work.swift` with `swiftc -O PowerMode/Benchmark/gpu_work.swift -framework Metal -o /tmp/atb-gpu-work` and pass `--gpu-worker /tmp/atb-gpu-work`. CPU operations/s and GPU threads/s are reported separately and are only comparable with the same corresponding workloads. The same sensor guard stops both processes. `--start-below` defaults to 68 °C; use a value below `--stop-at` when recording a short check at a warmer starting point.

`system_profiler` reports an Intel Iris Plus Graphics 645 with Metal 3 support. In this execution environment `MTLCreateSystemDefaultDevice()` returned `nil`, while `MTLCopyAllDevices()` returned the GPU. `gpu_work.swift` now chooses the first enumerated device when the default lookup is nil. A 20.05-second mixed run with one CPU worker and Metal completed at a peak of 75.55 °C, reporting 136,296,817 CPU operations/s and 157,084,958 GPU threads/s, with no Metal error. Its sensor trace is in `/tmp/atb-mixed.CYrG8b/cpu-gpu-20s.jsonl`. A follow-up 60-second run did not start because the temperature rose to 78 °C before its first qualifying sample. Longer sustained mixed-load evidence remains outstanding.

```sh
clang -O2 -Wall -Wextra -Werror PowerMode/Benchmark/cpu_work.c -o /tmp/atb-cpu-work
clang -O2 -fobjc-arc -I Sources/ObjCBridge/include PowerMode/temperature_probe.m -framework AppKit -framework IOKit -o /tmp/atb-temperature-probe
python3 PowerMode/Benchmark/measure.py --probe /tmp/atb-temperature-probe --worker /tmp/atb-cpu-work --workers 1 --seconds 6
```

One preliminary run on the then-installed fixed-limit hardware `max` profile completed with one worker in 6.08 seconds, a sampled peak of 68.46 °C and 397,344,689 workload operations per second. It is a short baseline only: background load, cooling and startup conditions were not controlled, and the proposed controller was not active. Repeated sustained CPU and mixed CPU/GPU measurements remain necessary.

## First live controller checks

After explicit authorization, the new helper and both launchd services were installed and hardware `max` was activated. The controller increased the read-back limits from the initial 8/12 W to 12/16 W with Turbo enabled. Suspending the controller for seven seconds caused the watchdog to leave the helper in the expected partial state; actual register read-back showed 8/12 W and Turbo disabled. The controller was resumed and `max` was reactivated successfully. Killing the controller also caused launchd to restart it, but that run alone did not demonstrate watchdog intervention.

With two worker processes and a 74 °C stop threshold, the benchmark stopped after 16.39 s at a sampled peak of 74.0 °C, reporting 726,960,487 operations/s. A subsequent run with an 80 °C stop threshold completed 45.07 s, peaked at 74.95 °C and reported 645,526,650 operations/s. The controller was still ramping during these runs; they are not steady-state measurements and should not be compared directly to the short fixed-limit baseline. No mixed CPU/GPU, sleep/wake, simultaneous service failure or long-run calibration has yet been performed. At that point the app bundle had not yet been replaced.

A four-worker run with an 80 °C stop threshold ended after 78.17 s when the sampled maximum reached 81 °C; the measured rate was 1,152,523,047 operations/s. During the run, one read-back showed 14/14 W with Turbo enabled. The helper still reported `max` after stopping. This run demonstrates an overshoot of the benchmark's stop threshold and does not establish a sustained operating point or a maximum-performance result.

After the live checks, the user authorized replacing and restarting the app. The earlier app bundle was preserved under `~/Library/Application Support/AwesomeTouchBar/Backups/`, and the updated bundle was launched from `/Applications`. Following an update to retry short status-lock contention, two `controller` errors occurred during ten rapid status requests; both services remained running and subsequent tests at one-second intervals (10 requests) and 0.4-second intervals (12 requests) returned `max`. The cause of those two transient results has not been established.

A later 30-request diagnostic run at 0.3-second intervals did not reproduce the transient status error. A planned 180-second, two-worker run stopped after 73.99 s at a sampled maximum of 81 °C (80 °C stop threshold); it reported 633,284,307 operations/s. A separate `powermetrics` interval during this run showed CPU die temperature 67.84 °C and estimated package power 12.94 W; another snapshot showed PL1/PL2 of 18/22 W with Turbo enabled. These isolated snapshots do not establish peak die temperature or steady-state performance.

A later four-worker run completed 120.07 s with a sampled maximum of 79.08 °C and a mean maximum-sensor reading of 77.08 °C during its final 30 s. It reported 1,155,778,020 operations/s for the full run. The sensor trace is `measurements/2026-12-05-cpu-4x-120s.jsonl`; it contains 460 samples. The maximum increase in the reported control temperature between consecutive samples was 2.03 °C in this run. The helper reported `max` afterwards. This result is evidence for this workload and cooling condition only; it is not a comparison proving maximum performance, a measurement of every CPU junction, or a hard 88 °C guarantee.

## Mixed-load regression

A 300.04 s run with four CPU workers and Metal reached 79.95 °C and reported 298,878,989 CPU operations/s and 115,365,394 GPU threads/s. This run did not record CPU frequency. A subsequent run with frequency recording reproduced a prolonged 0.6–0.7 GHz reading under load and ended in `partial`. The system log shows the controller exceeded its 1.5 s helper deadline at 23:06:47, then requested safe limits. The benchmark was stopped manually and Eco was applied to clear the partial state. The lower temperature during this failure does not count towards Max validation.

The internal thermal write now relies on the native actuator's register read-back and skips the full profile reads around each write. Profile transitions and status still perform those reads.

With the lighter write path, a 180.01 s mixed run stayed in `max` for all 35 status checks, peaked at 79.92 °C, and reported 286,695,556 CPU operations/s and 109,872,357 GPU threads/s. Frequency still fell to 0.46 GHz after the first minute. The log showed a separate policy issue: gradual reductions ran every second near 79 °C and drove the package limit down to 8/8 W even with Turbo enabled.

With a four-second wait between ordinary reductions, the next run completed 180.06 s, peaked at 79.86 °C, and stayed in `max` for all 35 status checks. It reported 291,873,591 CPU operations/s and 109,142,245 GPU threads/s. After the first minute the minimum and median frequency samples were 0.77 and 1.18 GHz, up from 0.46 and 1.01 GHz. The initial temperatures differed (68.99 versus 62.64 °C), and the background load was uncontrolled, so these runs do not establish a throughput gain or the optimal setting. The log still showed ordinary reductions down to 10/12 W. Raw traces on the test host are under `/tmp/atb-fast-path.YFWGDH` and `/tmp/atb-reduction-hold.u8STPW`.

The next controller revision trimmed once on entry into the 79–80 °C band and waited for further heating before trimming again. A four-minute mixed run completed at 81.00 °C peak with a test stop threshold of 82 °C. Its final minute averaged 454,366,606 CPU operations/s and 128,307,623 GPU threads/s. The run started warm with an active Max session, and the fan was around 7,200 RPM. Raw traces are under `/tmp/atb-band-steady.ABpMUU`. The wider-band candidate moves ordinary trimming to 81–82 °C and immediate fallback to 84 °C measured or 86 °C projected. The policy tests cover retaining power at 80 °C, stable temperature inside the band, repeated heating and emergency response.

The wider-band run stopped at 110.71 s when a sensor reached 83.00 °C, crossing the 82 °C benchmark stop threshold. Its last full minute reported 493,356,632 CPU operations/s and 155,365,912 GPU threads/s. The shorter duration and different start and fan conditions prevent a steady-state comparison with the four-minute run. Raw traces are under `/tmp/atb-warm-steady.EW16bc`.

The next revision adds a faster ramp below 72 °C when the temperature rises by at most 0.5 °C/s. It raises package limits by up to 2 W after three continuous qualifying seconds and returns to the ordinary ramp at 18 W sustained. The wider-band reduction and fallback thresholds remain in use.

Under the mixed workload the controller went from 8 to 18 W sustained in 15.85 s, compared with 52.52 s in the preceding wider-band run. These are elapsed times between verified register writes in the controller log. The faster-ramp run started at 70.38 °C and stopped at 75.78 s on the configured 82 °C benchmark limit. Its final full minute reported 512,770,557 CPU operations/s and 166,537,161 GPU threads/s. The run demonstrates faster ramp-up with no measured cross of 88 °C, but does not establish a sustained operating point. Raw traces are under `/tmp/atb-fast-warm-run.OxLZiY`.

With four CPU workers and no GPU load, the fast-ramp policy reached the 82 °C stop threshold at 63.51 s from 67.44 °C. Removing extra PL2 headroom at 80 °C measured or 82 °C projected kept PL1 and Turbo available. The next CPU-only run started at 67.71 °C and reached the same stop threshold after 205.35 s. Its final minute delivered 1,204,322,433 operations/s, compared with 1,210,528,548 before the change. Its final-minute CPU frequency samples ranged from 2.77 to 3.19 GHz with a median of 2.98 GHz, and all 40 status checks returned `max`. Traces are under `/tmp/atb-cpu-cold.oTLgbv` and `/tmp/atb-cpu-burst.bf5ddo`. This is a comparable pair of runs, with uncontrolled background load.

The following mixed run stopped after `partial` appeared near 66 °C. The log shows another 1.5 s helper timeout. Thermal requests now perform the platform check inside the writer using `sysctlbyname`, before opening the drivers. Profile switching keeps its own platform check. This removes launches of the platform-probing tools from writes and emergency requests without widening the hardware allowlist.

After installing the native writer, the first mixed run reached the 83 °C stop threshold at 70.88 s, with a measured peak of 83.04 °C. All 14 profile checks returned `max`. The fan rose from around 1200 to 1784 RPM. In samples after the first ten seconds, CPU frequency ranged from 0.49 to 0.73 GHz, with a 0.57 GHz median. The final full minute delivered 197,829,601 CPU operations/s and 99,516,052 GPU threads/s. The run did not reproduce the helper timeout, but confirms that low CPU frequency can coexist with an active session under mixed load. It is not directly comparable to the prior runs with a fan near 7200 RPM. Trace: `/tmp/atb-native-mixed.dK8AP7`.

A second run with the same writer and a fan initially at 3013 RPM was stopped manually after 90.38 s to shorten verification. It peaked at 82.16 °C and all 18 profile checks returned `max`. After the first minute, CPU frequency ranged from 0.98 to 1.30 GHz with a 1.225 GHz median. The fan reached 6849 RPM. The final full minute delivered 317,221,857 CPU operations/s and 97,999,691 GPU threads/s. Starting temperature, fan speed and active package limits differed from the first run, so the results do not isolate the effect of fan speed. Trace: `/tmp/atb-native-warm.Y4OBzU`.

A longer mixed baseline started at 72.00 °C in an already active Max session. The controller reached 25/29 W and stepped down as temperatures approached the old upper band. The run was stopped manually at 201.22 s. It peaked at 82.71 °C and all 39 profile checks returned `max`. In the final full minute, temperature median was 79.98 °C, fan speed median 7216 RPM, CPU frequency median 1.41 GHz, and throughput 517,852,725 CPU operations/s and 164,658,304 GPU threads/s. The reported SMC fan maximum was 7200 RPM. Trace: `/tmp/atb-native-sustained.WlA4r9`.

The next candidate keeps the burst cap once measured temperature reaches 80 °C or its projection reaches 82 °C, including on an increase tick. It trims sustained power around 85–86 °C and uses immediate fallback at 87.5 °C measured or 88 °C projected. These are control thresholds, not a guarantee of the measured peak. The test runner accepts an independent stop threshold as high as 87 °C for this comparison.

## Installed version held for use

The candidate above was installed and completed a 200.02 s mixed run with four CPU workers and Metal. It peaked at 86.00 °C across 760 temperature samples. All 39 status checks returned hardware `max`. Over the final full minute the workloads reported 522,280,644 CPU operations/s and 173,572,694 GPU threads/s, and the median control temperature was 76.28 °C. These measurements do not show sustained operation at 88 °C. A brief core sensor spike to 86 °C triggered the projected-temperature fallback to 8/12 W during the run.

The working tree was aligned with that installed policy. The later change to the response to a single temperature spike was not installed. The installed controller's SHA-256 matched the tested payload (`274b9a97f56b10925589275960ab659a941d2e14284d56ffe9fa027990fcf07c`). The temperature and runtime traces are `measurements/2026-12-06-mixed-200s-temperature.jsonl` and `measurements/2026-12-06-mixed-200s-runtime.jsonl`.

## CPU speed-limit calibration

`pmset -g therm` showed that macOS was independently reducing `CPU_Speed_Limit` to 30 % during mixed load. This matches the 0.5–0.7 GHz readings on the Touch Bar: the PL was not the only limiter. `Benchmark/measure.py` now records this limit and can wait for a clean start (`--require-speed-limit`). A temporary root `powermetrics` loop written during the preceding session supplied the system average frequency through `--ghz-file`.

A 300 s mixed run with the former 35 W cap peaked at 80.54 °C, but the OS limit fell to 25–35 %; the run averaged 278,985,499 CPU operations/s and 114,820,960 GPU threads/s. A separate 60 s CPU-only run at 24 W kept the limit at 100 % and reported 511,731,085 CPU operations/s. The 35 W cap was therefore counterproductive under sustained mixed load.

The calibrated policy now:

- caps PL1/PL2 at 22/26 W and ramps with the same fast/ordinary steps;
- keeps a proactive 79–81 °C band when a speed limit is available: trim at 81 °C measured, ramp only below 79 °C measured or 81 °C projected;
- reads `pmset -g therm` every two seconds; below 90 % it trims 4 W (6 W below 70 %) with an 8 s cooldown, and it does not ramp below 95 %;
- retains the 87.5 °C measured / 88 °C projected emergency fallback to 8/12 W with Turbo disabled.

Final validation on 2026-12-06:

- Mixed CPU + Metal, 300.08 s, four CPU workers: peak **82.02 °C**, minimum OS speed limit **87 %**, final 87 %, last full minute **479,036,817 CPU operations/s** and **142,760,955 GPU threads/s**. The median system average frequency was 1.40 GHz. Trace: `measurements/2026-12-06-mixed-300s-guard-020503.jsonl`.
- CPU-only, 300.02 s, four workers: peak **83.00 °C**, minimum/final OS speed limit **87 %**, last full minute **920,487,604 CPU operations/s**; median system average frequency **2.87 GHz** (min 1.40, max 3.34). Trace: `measurements/2026-12-06-cpu-300s-guard-021142.jsonl`.
- The preceding 22 W run without the proactive band dipped to 82 % and averaged 449,637,409 CPU operations/s (`measurements/2026-12-06-mixed-300s-cap22-015513.jsonl`). The guard kept the OS limit at 87–100 % and raised the final minute to 479 million operations/s.
- Mixed CPU + Metal, 600.10 s soak: peak **83.27 °C**, minimum OS speed limit **74 %**, final 79 %, last full minute **301,203,154 CPU operations/s** and **128,978,172 GPU threads/s**. The fan started near 1200 RPM after an Eco cooldown and reached 7200 RPM only after about three minutes; the later steady state is board/power limited rather than a controller fallback. The controller remained in `max` for the whole run. Trace: `measurements/2026-12-06-mixed-600s-soak2-023807.jsonl`.

The first 600 s attempt ended at 02:22:51 with a false sensor/timing fallback: one helper write exceeded the former 1.5 s deadline, the controller passed an elapsed time above the policy's 2 s validation bound, and the helper left a pending marker that made the status `partial`. The controller now allows 3 s for a helper operation and clamps the policy tick to 2 s instead of treating a slow tick as a sensor failure. A successful `thermal-failsafe` or `thermal-recover` also clears the pending marker after the safe limits are verified and the session is closed. The second 600 s run completed without a fallback and returned to `ok`.

The installed controller's SHA-256 is `c4868c5c8976dfd8a0823a1bee4ba563db95d12051f3b84903f6bdeee659d7a2`, matching the built payload. The `pmset` value is the last macOS notification and can lag the actual state; the 81 °C band is calibrated to this machine's observed governor threshold. Sleep/wake, reboot and simultaneous controller/watchdog failure were not re-run during this calibration. The 88 °C ceiling remains software-enforced and is not a hardware guarantee.
