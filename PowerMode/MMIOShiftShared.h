#pragma once

#include <stdint.h>

#define MMIO_SERVICE_NAME "MMIOShiftService"
#define MMIO_MCHBAR_MIN   0xFED10000ULL
#define MMIO_MCHBAR_MAX   0xFED17FFFULL
#define MMIO_PKG_PWR_LIM  0xFED159A0ULL

enum {
    kMMIOSelectorRW = 0,
    kMMIOSelectorCount = 1
};

typedef struct __attribute__((packed)) {
    uint64_t addr;
    uint64_t value;
    uint32_t size;   // 4 or 8
    uint32_t write;  // 0 = read, 1 = write
} MMIORequest;
