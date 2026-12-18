#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>

namespace {

constexpr uint32_t kReadRegister = 0;
constexpr uint32_t kWriteRegister = 1;
constexpr uint32_t kIa32MiscEnable = 0x1A0;
constexpr uint64_t kTurboDisableBit = 1ULL << 38;
constexpr const char *kServiceName = "VoltageShiftAnVMSR";

struct VoltageShiftRequest {
    uint32_t action;
    uint32_t registerNumber;
    uint64_t value;
};

bool readRegister(io_connect_t connection, uint64_t *value) {
    VoltageShiftRequest request = {kReadRegister, kIa32MiscEnable, 0};
    VoltageShiftRequest response = {};
    size_t responseSize = sizeof(response);
    kern_return_t result = IOConnectCallStructMethod(
        connection, kReadRegister, &request, sizeof(request), &response, &responseSize);
    if (result != KERN_SUCCESS || responseSize != sizeof(response)) {
        fprintf(stderr, "Turbo Boost register read failed (0x%x).\n", result);
        return false;
    }
    *value = response.value;
    return true;
}

bool writeRegister(io_connect_t connection, uint64_t value) {
    VoltageShiftRequest request = {kWriteRegister, kIa32MiscEnable, value};
    VoltageShiftRequest response = {};
    size_t responseSize = sizeof(response);
    kern_return_t result = IOConnectCallStructMethod(
        connection, kWriteRegister, &request, sizeof(request), &response, &responseSize);
    if (result != KERN_SUCCESS || responseSize != sizeof(response)) {
        fprintf(stderr, "Turbo Boost register write failed (0x%x).\n", result);
        return false;
    }
    return true;
}

bool readStringSysctl(const char *name, char *value, size_t capacity) {
    size_t size = capacity;
    return sysctlbyname(name, value, &size, nullptr, 0) == 0 &&
           size > 0 && size <= capacity && value[size - 1] == '\0';
}

bool supportedPlatform() {
    char value[128];
    return readStringSysctl("hw.model", value, sizeof(value)) &&
           strcmp(value, "MacBookPro16,3") == 0 &&
           readStringSysctl("machdep.cpu.brand_string", value, sizeof(value)) &&
           strstr(value, " i5-8257U ") != nullptr &&
           readStringSysctl("kern.osproductversion", value, sizeof(value)) &&
           strcmp(value, "13.7.8") == 0;
}

} // namespace

int main() {
    if (geteuid() != 0) {
        fprintf(stderr, "Turbo Boost control requires root.\n");
        return 77;
    }
    if (!supportedPlatform()) {
        fprintf(stderr, "Turbo Boost control is restricted to MacBookPro16,3 on macOS 13.7.8.\n");
        return 69;
    }

    CFMutableDictionaryRef matching = IOServiceMatching(kServiceName);
    if (!matching) {
        fprintf(stderr, "Cannot create IOKit matching dictionary.\n");
        return 1;
    }
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, matching);
    if (service == IO_OBJECT_NULL) {
        fprintf(stderr, "IOKit service %s is unavailable.\n", kServiceName);
        return 1;
    }

    io_connect_t connection = IO_OBJECT_NULL;
    kern_return_t result = IOServiceOpen(service, mach_task_self(), 0, &connection);
    IOObjectRelease(service);
    if (result != KERN_SUCCESS) {
        fprintf(stderr, "Cannot open %s (0x%x).\n", kServiceName, result);
        return 1;
    }

    uint64_t value = 0;
    bool ok = readRegister(connection, &value);
    if (ok && (value & kTurboDisableBit) == 0) {
        ok = writeRegister(connection, value | kTurboDisableBit) && readRegister(connection, &value);
    }
    if (ok && (value & kTurboDisableBit) == 0) {
        fprintf(stderr, "Turbo Boost remains enabled after the write.\n");
        ok = false;
    }

    IOServiceClose(connection);
    if (!ok) return 1;
    puts("Turbo Boost disabled.");
    return 0;
}
