#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <time.h>

int main(void) {
    uint64_t value = 0x123456789abcdefULL, operations = 0;
    struct timespec start, now;
    if (clock_gettime(CLOCK_MONOTONIC, &start) != 0) return 1;
    time_t last = 0;
    for (;;) {
        for (int i = 0; i < 100000; ++i) {
            value ^= value >> 12;
            value ^= value << 25;
            value ^= value >> 27;
            value *= 0x2545F4914F6CDD1DULL;
        }
        operations += 100000;
        if (clock_gettime(CLOCK_MONOTONIC, &now) != 0) return 1;
        time_t elapsed = now.tv_sec - start.tv_sec;
        if (elapsed > last) {
            printf("%ld,%.6f,%" PRIu64 ",%" PRIu64 "\n", (long)elapsed,
                   (double)(now.tv_sec - start.tv_sec) + (now.tv_nsec - start.tv_nsec) / 1e9,
                   operations, value);
            fflush(stdout);
            last = elapsed;
        }
    }
}
