#include <IOKit/IOKitLib.h>
#include <CoreFoundation/CoreFoundation.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include "MMIOShiftShared.h"

static io_connect_t openService() {
    CFMutableDictionaryRef matching = IOServiceMatching(MMIO_SERVICE_NAME);
    if (!matching) return IO_OBJECT_NULL;

    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, matching);
    if (service == IO_OBJECT_NULL) {
        fprintf(stderr, "Error: %s not found. Load MMIOShift.kext first (sudo kmutil load -p ./MMIOShift.kext).\n", MMIO_SERVICE_NAME);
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
    MMIORequest outReq = {0};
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

static void usage(const char *prog) {
    printf("Usage:\n");
    printf("  sudo %s plinfo\n", prog);
    printf("  sudo %s setpl <PL1_W> <PL2_W>\n", prog);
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

    io_connect_t conn = openService();
    if (conn == IO_OBJECT_NULL) return 1;

    int rc = 0;
    const char *cmd = argv[1];

    if (strcmp(cmd, "plinfo") == 0) {
        uint64_t val = 0;
        if (doMMIO(conn, MMIO_PKG_PWR_LIM, 8, false, &val)) {
            printPLInfo(val);
        } else {
            rc = 1;
        }
    } else if (strcmp(cmd, "setpl") == 0 && argc == 4) {
        double pl1W = atof(argv[2]);
        double pl2W = atof(argv[3]);
        if (pl1W <= 0 || pl2W <= 0 || pl1W > 200 || pl2W > 200) {
            fprintf(stderr, "Invalid power values (must be 1..200 W)\n");
            rc = 1;
        } else {
            uint64_t val = 0;
            if (!doMMIO(conn, MMIO_PKG_PWR_LIM, 8, false, &val)) {
                rc = 1;
            } else if ((val >> 63) & 1ULL) {
                fprintf(stderr, "Error: MMIO PACKAGE_POWER_LIMIT is LOCKED (bit 63 = 1).\n");
                printPLInfo(val);
                rc = 1;
            } else {
                uint64_t pl1Raw = (uint64_t)(pl1W / 0.125) & 0x7FFFULL;
                uint64_t pl2Raw = (uint64_t)(pl2W / 0.125) & 0x7FFFULL;
                val &= ~(0xFFFFULL);
                val |= pl1Raw | (1ULL << 15);
                val &= ~(0xFFFFULL << 32);
                val |= (pl2Raw << 32) | (1ULL << 47);

                if (doMMIO(conn, MMIO_PKG_PWR_LIM, 8, true, &val)) {
                    uint64_t verify = 0;
                    if (doMMIO(conn, MMIO_PKG_PWR_LIM, 8, false, &verify)) {
                        printPLInfo(verify);
                    }
                } else {
                    rc = 1;
                }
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
