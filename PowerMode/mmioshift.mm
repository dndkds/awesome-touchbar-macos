#include <IOKit/IOKitLib.h>
#include <CoreFoundation/CoreFoundation.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <errno.h>
#include <math.h>
#include <sys/sysctl.h>
#include "MMIOShiftShared.h"
#include "ThermalActuator.h"

static io_connect_t openService(const char *name) {
    CFMutableDictionaryRef matching = IOServiceMatching(name);
    if (!matching) return IO_OBJECT_NULL;

    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, matching);
    if (service == IO_OBJECT_NULL) {
        fprintf(stderr, "Error: IOKit service %s is unavailable.\n", name);
        return IO_OBJECT_NULL;
    }

    io_connect_t conn = IO_OBJECT_NULL;
    kern_return_t kr = IOServiceOpen(service, mach_task_self(), 0, &conn);
    IOObjectRelease(service);
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "Error: IOServiceOpen failed (0x%x). Run with sudo.\n", kr);
        return IO_OBJECT_NULL;
    }
    return conn;
}

static bool doMMIO(io_connect_t conn, uint64_t addr, uint32_t size, bool write, uint64_t *val) {
    MMIORequest inReq = {addr, write ? *val : 0ULL, size, write ? 1U : 0U};
    MMIORequest outReq = {};
    size_t outSize = sizeof(outReq);

    kern_return_t kr = IOConnectCallStructMethod(conn, kMMIOSelectorRW, &inReq, sizeof(inReq), &outReq, &outSize);
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "Error: MMIO %s at 0x%llx failed (0x%x)\n", write ? "write" : "read", addr, kr);
        return false;
    }
    if (!write) *val = outReq.value;
    return true;
}

static void printPLInfo(uint64_t raw) {
    uint32_t pl1Raw = (uint32_t)(raw & 0x7FFFULL);
    bool pl1En = (raw >> 15) & 1ULL;
    bool pl1Clamp = (raw >> 16) & 1ULL;
    uint32_t pl2Raw = (uint32_t)((raw >> 32) & 0x7FFFULL);
    bool pl2En = (raw >> 47) & 1ULL;
    bool pl2Clamp = (raw >> 48) & 1ULL;
    bool locked = (raw >> 63) & 1ULL;

    printf("MMIO 0x%llX = 0x%016llX\n", MMIO_PKG_PWR_LIM, raw);
    printf("  PL1: %.2f W (raw=0x%x, enable=%d, clamp=%d)\n", pl1Raw * 0.125, pl1Raw, pl1En, pl1Clamp);
    printf("  PL2: %.2f W (raw=0x%x, enable=%d, clamp=%d)\n", pl2Raw * 0.125, pl2Raw, pl2En, pl2Clamp);
    printf("  LOCK (bit 63): %s\n", locked ? "YES (locked until reboot)" : "NO (unlocked)");
}

static bool parseLimitField(const char *text, uint64_t *field) {
    if (*text < '0' || *text > '9') return false;
    char *end = nullptr;
    errno = 0;
    unsigned long value = strtoul(text, &end, 10);
    if (errno || *end || value > 0xFFFFUL) return false;
    *field = value;
    return true;
}

static bool setLimitFields(io_connect_t conn, uint64_t pl1, uint64_t pl2, uint64_t *verified) {
    constexpr uint64_t fieldMask = 0xFFFFULL | (0xFFFFULL << 32);
    uint64_t value = 0;
    if (!doMMIO(conn, MMIO_PKG_PWR_LIM, 8, false, &value)) return false;
    uint64_t fields = pl1 | (pl2 << 32);
    if ((value & fieldMask) != fields) {
        if (value >> 63) {
            fprintf(stderr, "MMIO package power limits are locked.\n");
            return false;
        }
        value = (value & ~fieldMask) | fields;
        if (!doMMIO(conn, MMIO_PKG_PWR_LIM, 8, true, &value)) return false;
    }
    if (!doMMIO(conn, MMIO_PKG_PWR_LIM, 8, false, verified)) return false;
    if ((*verified & fieldMask) != fields) {
        fprintf(stderr, "MMIO power limits differ from the requested values.\n");
        return false;
    }
    return true;
}

// VoltageShift 1.24 user-client ABI. The helper accesses IA32_MISC_ENABLE only.
struct VoltageShiftRequest {
    uint32_t action;
    uint32_t registerNumber;
    uint64_t value;
};

static bool accessTurboRegister(io_connect_t conn, bool write, uint64_t *value) {
    constexpr uint32_t miscEnable = 0x1A0;
    uint32_t selector = write ? 1 : 0;
    VoltageShiftRequest request = {selector, miscEnable, write ? *value : 0};
    VoltageShiftRequest response = {};
    size_t size = sizeof(response);
    kern_return_t result = IOConnectCallStructMethod(conn, selector, &request, sizeof(request), &response, &size);
    if (result != KERN_SUCCESS || size != sizeof(response)) {
        fprintf(stderr, "VoltageShift Turbo register %s failed (0x%x).\n", write ? "write" : "read", result);
        return false;
    }
    if (!write) *value = response.value;
    return true;
}

struct ThermalDevice {
    io_connect_t mmio;
    io_connect_t msr;

    bool setLimits(uint64_t pl1, uint64_t pl2) {
        uint64_t verified = 0;
        return mmio != IO_OBJECT_NULL && setLimitFields(mmio, pl1, pl2, &verified);
    }

    bool setTurbo(bool enabled) {
        if (msr == IO_OBJECT_NULL) return false;
        constexpr uint64_t disabled = 1ULL << 38;
        uint64_t value = 0;
        if (!accessTurboRegister(msr, false, &value)) return false;
        uint64_t desired = enabled ? value & ~disabled : value | disabled;
        if (desired != value && !accessTurboRegister(msr, true, &desired)) return false;
        if (!accessTurboRegister(msr, false, &value)) return false;
        return (value & disabled) == (desired & disabled);
    }
};

static bool supportedThermalPlatform() {
    char value[128];
    auto read = [&](const char *name) {
        size_t length = sizeof(value);
        return sysctlbyname(name, value, &length, nullptr, 0) == 0 &&
               length > 0 && length <= sizeof(value) && value[length - 1] == '\0';
    };
    return read("hw.model") && strcmp(value, "MacBookPro16,3") == 0 &&
           read("machdep.cpu.brand_string") && strstr(value, " i5-8257U ") != nullptr &&
           read("kern.osproductversion") && strcmp(value, "13.7.8") == 0;
}

static int thermalCommand(const char *pl1Text, const char *pl2Text, const char *turboText) {
    uint64_t pl1 = 0, pl2 = 0;
    if (!parseLimitField(pl1Text, &pl1) || !parseLimitField(pl2Text, &pl2) ||
        (strcmp(turboText, "0") != 0 && strcmp(turboText, "1") != 0) ||
        pl1 < 8 || pl1 > 35 || pl2 < pl1 || pl2 > 45) {
        fprintf(stderr, "Invalid thermal limits.\n");
        return 64;
    }
    if (!supportedThermalPlatform()) {
        fprintf(stderr, "Thermal control is unavailable on this platform.\n");
        return 69;
    }
    ThermalDevice device = {openService(MMIO_SERVICE_NAME), openService("VoltageShiftAnVMSR")};
    ThermalApplyResult result = applyThermalLimits(device, {(unsigned)pl1, (unsigned)pl2, *turboText == '1'});
    if (device.mmio != IO_OBJECT_NULL) IOServiceClose(device.mmio);
    if (device.msr != IO_OBJECT_NULL) IOServiceClose(device.msr);
    switch (result) {
        case ThermalApplyResult::applied: puts("applied"); return 0;
        case ThermalApplyResult::recovered: fprintf(stderr, "Thermal write failed; safe limits restored.\n"); return 1;
        case ThermalApplyResult::recoveryFailed: fprintf(stderr, "Thermal write and safe recovery failed.\n"); return 2;
        case ThermalApplyResult::rejected: return 64;
    }
    return 2;
}

static int turboCommand(const char *desired) {
    io_connect_t conn = openService("VoltageShiftAnVMSR");
    if (conn == IO_OBJECT_NULL) return 1;

    constexpr uint64_t turboDisabled = 1ULL << 38;
    uint64_t value = 0;
    bool ok = accessTurboRegister(conn, false, &value);
    if (ok && desired) {
        uint64_t target = *desired == '1' ? value & ~turboDisabled : value | turboDisabled;
        if (target != value) {
            ok = accessTurboRegister(conn, true, &target) &&
                 accessTurboRegister(conn, false, &value);
        }
        if (ok && ((value & turboDisabled) != (target & turboDisabled))) {
            fprintf(stderr, "Turbo state differs from the requested value.\n");
            ok = false;
        }
    }
    if (ok) printf("%d\n", (value & turboDisabled) == 0);
    IOServiceClose(conn);
    return ok ? 0 : 1;
}

static void usage(const char *prog) {
    printf("Usage:\n");
    printf("  sudo %s turbo [0|1]\n", prog);
    printf("  sudo %s plinfo\n", prog);
    printf("  sudo %s limits\n", prog);
    printf("  sudo %s setlimits <PL1_field> <PL2_field>\n", prog);
    printf("  sudo %s setpl <PL1_W> <PL2_W>\n", prog);
    printf("  sudo %s thermal <PL1_W> <PL2_W> <0|1>\n", prog);
    printf("  sudo %s read <hex_addr>\n", prog);
    printf("  sudo %s read32 <hex_addr>\n", prog);
    printf("  sudo %s write <hex_addr> <hex_val>\n", prog);
    printf("  sudo %s write32 <hex_addr> <hex_val>\n", prog);
}

int main(int argc, const char *argv[]) {
    if (argc < 2) {
        usage(argv[0]);
        return 1;
    }

    const char *cmd = argv[1];
    if (strcmp(cmd, "thermal") == 0) {
        if (argc == 5) return thermalCommand(argv[2], argv[3], argv[4]);
        usage(argv[0]);
        return 64;
    }
    if (strcmp(cmd, "turbo") == 0) {
        if (argc == 2) return turboCommand(nullptr);
        if (argc == 3 && (strcmp(argv[2], "0") == 0 || strcmp(argv[2], "1") == 0)) {
            return turboCommand(argv[2]);
        }
        usage(argv[0]);
        return 1;
    }

    io_connect_t conn = openService(MMIO_SERVICE_NAME);
    if (conn == IO_OBJECT_NULL) return 1;
    int rc = 0;

    if (strcmp(cmd, "plinfo") == 0) {
        uint64_t val = 0;
        if (doMMIO(conn, MMIO_PKG_PWR_LIM, 8, false, &val)) {
            printPLInfo(val);
        } else {
            rc = 1;
        }
    } else if (strcmp(cmd, "limits") == 0 && argc == 2) {
        uint64_t value = 0;
        if (doMMIO(conn, MMIO_PKG_PWR_LIM, 8, false, &value)) {
            printf("%llu %llu %llu\n", value & 0xFFFFULL, (value >> 32) & 0xFFFFULL, value >> 63);
        } else {
            rc = 1;
        }
    } else if (strcmp(cmd, "setlimits") == 0 && argc == 4) {
        uint64_t pl1 = 0, pl2 = 0, verified = 0;
        if (!parseLimitField(argv[2], &pl1) || !parseLimitField(argv[3], &pl2)) {
            fprintf(stderr, "Invalid MMIO power limit fields.\n");
            rc = 1;
        } else if (!setLimitFields(conn, pl1, pl2, &verified)) {
            rc = 1;
        }
    } else if (strcmp(cmd, "setpl") == 0 && argc == 4) {
        char *pl1End = nullptr, *pl2End = nullptr;
        double pl1 = strtod(argv[2], &pl1End);
        double pl2 = strtod(argv[3], &pl2End);
        if (*pl1End || *pl2End || !isfinite(pl1) || !isfinite(pl2) ||
            pl1 < 0.125 || pl2 < 0.125 || pl1 > 200 || pl2 > 200) {
            fprintf(stderr, "Invalid power values (must be 0.125..200 W).\n");
            rc = 1;
        } else {
            uint64_t verified = 0;
            uint64_t pl1Field = (uint64_t)(pl1 / 0.125) | (1ULL << 15);
            uint64_t pl2Field = (uint64_t)(pl2 / 0.125) | (1ULL << 15);
            if (setLimitFields(conn, pl1Field, pl2Field, &verified)) {
                printPLInfo(verified);
            } else {
                rc = 1;
            }
        }
    } else if (strcmp(cmd, "read") == 0 && argc == 3) {
        uint64_t addr = strtoull(argv[2], nullptr, 16);
        uint64_t val = 0;
        if (doMMIO(conn, addr, 8, false, &val)) {
            printf("0x%llX: 0x%016llX\n", addr, val);
        } else {
            rc = 1;
        }
    } else if (strcmp(cmd, "read32") == 0 && argc == 3) {
        uint64_t addr = strtoull(argv[2], nullptr, 16);
        uint64_t val = 0;
        if (doMMIO(conn, addr, 4, false, &val)) {
            printf("0x%llX: 0x%08llX\n", addr, val & 0xFFFFFFFFULL);
        } else {
            rc = 1;
        }
    } else if (strcmp(cmd, "write") == 0 && argc == 4) {
        uint64_t addr = strtoull(argv[2], nullptr, 16);
        uint64_t val = strtoull(argv[3], nullptr, 16);
        if (doMMIO(conn, addr, 8, true, &val)) {
            printf("Wrote 0x%016llX to 0x%llX\n", val, addr);
        } else {
            rc = 1;
        }
    } else if (strcmp(cmd, "write32") == 0 && argc == 4) {
        uint64_t addr = strtoull(argv[2], nullptr, 16);
        uint64_t val = strtoull(argv[3], nullptr, 16);
        if (doMMIO(conn, addr, 4, true, &val)) {
            printf("Wrote 0x%08llX to 0x%llX\n", val & 0xFFFFFFFFULL, addr);
        } else {
            rc = 1;
        }
    } else {
        usage(argv[0]);
        rc = 1;
    }

    IOServiceClose(conn);
    return rc;
}
