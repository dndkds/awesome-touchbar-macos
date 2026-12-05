#pragma once

#include <stdint.h>

struct ThermalLimits {
    unsigned sustained;
    unsigned burst;
    bool turbo;
};

enum class ThermalApplyResult { applied, rejected, recovered, recoveryFailed };

// Device methods must return false on failed I/O or failed read-back.
template <typename Device>
ThermalApplyResult applyThermalLimits(Device &device, ThermalLimits target) {
    if (target.sustained < 8 || target.sustained > 35 ||
        target.burst < target.sustained || target.burst > 45) {
        return ThermalApplyResult::rejected;
    }
    const uint64_t enabled = 1ULL << 15;
    auto apply = [&](ThermalLimits value) {
        // Disable Turbo before reducing limits; enable it only after the new
        // limits have been written and verified by the device.
        if (!value.turbo && !device.setTurbo(false)) return false;
        if (!device.setLimits(enabled | value.sustained * 8ULL,
                              enabled | value.burst * 8ULL)) return false;
        if (value.turbo && !device.setTurbo(true)) return false;
        return true;
    };
    if (apply(target)) return ThermalApplyResult::applied;

    // Both actions are attempted even when one fails.
    bool turboSafe = device.setTurbo(false);
    bool limitsSafe = device.setLimits(enabled | 8ULL * 8, enabled | 12ULL * 8);
    return turboSafe && limitsSafe ? ThermalApplyResult::recovered : ThermalApplyResult::recoveryFailed;
}
