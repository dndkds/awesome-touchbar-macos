// Read-only diagnostic for comparing CPU SMC sensors before enabling control.
#import "../Sources/ObjCBridge/DFRBridge.m"
#include <errno.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

int main(int argc, const char *argv[]) {
    char *end = NULL;
    errno = 0;
    long count = argc >= 2 ? strtol(argv[1], &end, 10) : 1;
    if (argc > 3 || errno || (argc >= 2 && (*end || end == argv[1])) || count < 1 || count > 3600) {
        fprintf(stderr, "Usage: temperature_probe [samples: 1..3600] [interval_ms: 100..10000]\n");
        return 64;
    }
    long interval = 1000;
    if (argc == 3) {
        errno = 0;
        interval = strtol(argv[2], &end, 10);
        if (errno || *end || end == argv[2] || interval < 100 || interval > 10000) {
            fprintf(stderr, "Invalid sample interval\n");
            return 64;
        }
    }
    const char *keys[] = {"TCXC", "TC0E", "TC0P", "TC0D", "TC0F", "TC0H", "TC1C", "TC2C"};
    printf("unix_time");
    for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); ++i) printf(",%s", keys[i]);
    printf(",fan_rpm,control_max\n");
    for (long sample = 0; sample < count; ++sample) {
        printf("%lld", (long long)time(NULL));
        for (size_t i = 0; i < sizeof(keys) / sizeof(keys[0]); ++i) {
            double value = 0;
            if (ATBReadSMCKey(keys[i], &value) && isfinite(value) && value > 10 && value < 120)
                printf(",%.2f", value);
            else printf(",");
        }
        int rpm = ATBReadFanRPM();
        if (rpm > 0) printf(",%d", rpm);
        else printf(",");
        double maximum = 0;
        if (ATBReadThermalCPUTemp(&maximum)) printf(",%.2f\n", maximum);
        else printf(",\n");
        fflush(stdout);
        if (sample + 1 < count) usleep((useconds_t)interval * 1000);
    }
    return 0;
}
