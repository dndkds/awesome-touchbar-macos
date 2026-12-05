#include "../ThermalActuator.h"
#include <cassert>
#include <string>
#include <vector>

struct FakeDevice {
    std::vector<std::string> calls;
    int failCall = -1;
    bool failAlways = false;
    bool setTurbo(bool enabled) {
        calls.push_back(enabled ? "turbo_on" : "turbo_off");
        return !failAlways && (int)calls.size() != failCall;
    }
    bool setLimits(uint64_t pl1, uint64_t pl2) {
        calls.push_back(std::to_string(pl1) + ":" + std::to_string(pl2));
        return !failAlways && (int)calls.size() != failCall;
    }
};

int main() {
    FakeDevice device;
    assert(applyThermalLimits(device, {35, 45, true}) == ThermalApplyResult::applied);
    assert((device.calls == std::vector<std::string>{"33048:33128", "turbo_on"}));
    device.calls.clear();
    assert(applyThermalLimits(device, {8, 12, false}) == ThermalApplyResult::applied);
    assert((device.calls == std::vector<std::string>{"turbo_off", "32832:32864"}));
    device.calls.clear();
    assert(applyThermalLimits(device, {36, 45, true}) == ThermalApplyResult::rejected);
    assert(applyThermalLimits(device, {20, 19, true}) == ThermalApplyResult::rejected);
    assert(applyThermalLimits(device, {7, 12, false}) == ThermalApplyResult::rejected);
    assert(applyThermalLimits(device, {35, 46, true}) == ThermalApplyResult::rejected);
    assert(device.calls.empty());

    device.failCall = 1;
    assert(applyThermalLimits(device, {20, 30, true}) == ThermalApplyResult::recovered);
    assert((device.calls == std::vector<std::string>{"32928:33008", "turbo_off", "32832:32864"}));
    device.calls.clear();
    device.failCall = 2;
    assert(applyThermalLimits(device, {20, 30, true}) == ThermalApplyResult::recovered);
    assert((device.calls == std::vector<std::string>{"32928:33008", "turbo_on", "turbo_off", "32832:32864"}));
    device.calls.clear();
    device.failCall = 2;
    assert(applyThermalLimits(device, {8, 8, false}) == ThermalApplyResult::recovered);
    assert((device.calls == std::vector<std::string>{"turbo_off", "32832:32832", "turbo_off", "32832:32864"}));
    device.calls.clear();
    device.failAlways = true;
    assert(applyThermalLimits(device, {8, 12, false}) == ThermalApplyResult::recoveryFailed);
    assert((device.calls == std::vector<std::string>{"turbo_off", "turbo_off", "32832:32864"}));
}
