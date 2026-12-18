// turbo_bins — читаем фьюзные таблицы турбо через CPUID из пользовательского
// режима. CPUID непривилегированная инструкция: в отличие от RDMSR она не может
// вызвать #GP и уронить ядро. Именно поэтому лимиты я теперь читаю здесь,
// а не из MSR 0x1AD.
//
// Сборка: clang -O2 tools/turbo_bins.c -o tools/turbo-bins

#include <stdint.h>
#include <stdio.h>

static void cpuid(uint32_t leaf, uint32_t sub, uint32_t *a, uint32_t *b, uint32_t *c, uint32_t *d) {
    __asm__ volatile("cpuid"
                     : "=a"(*a), "=b"(*b), "=c"(*c), "=d"(*d)
                     : "a"(leaf), "c"(sub));
}

static uint32_t max_leaf(void) {
    uint32_t a, b, c, d;
    cpuid(0, 0, &a, &b, &c, &d);
    return a;
}

int main(void) {
    uint32_t a, b, c, d;
    uint32_t top = max_leaf();
    printf("max CPUID leaf = 0x%x\n", top);

    if (top >= 0x16) {
        cpuid(0x16, 0, &a, &b, &c, &d);
        printf("leaf 0x16: nominal=%u MHz, max=%u MHz, bus=%u kHz\n",
               a & 0xffff, b & 0xffff, c & 0xffff);
    } else {
        printf("leaf 0x16 нет\n");
    }

    if (top >= 0x14) {
        cpuid(0x14, 0, &a, &b, &c, &d);
        uint32_t n = a & 0x1f;
        printf("leaf 0x14 subleaf 0: записей в таблице = %u%s\n", n,
               n == 0 ? "  (таблица недоступна из CPUID)" : "");
        if (n > 0) {
            cpuid(0x14, 1, &a, &b, &c, &d);
            static const int mhz = 100;
            uint32_t bins[6] = {a & 0xff, (a >> 8) & 0xff, (a >> 16) & 0xff,
                                (a >> 24) & 0xff, b & 0xff, (b >> 8) & 0xff};
            for (int i = 0; i < 6 && (uint32_t)i < n; ++i) {
                printf("  %d активных ядер: ratio %u = %.1f GHz\n",
                       i + 1, bins[i], bins[i] * mhz / 1000.0);
            }
        }
    } else {
        printf("leaf 0x14 нет\n");
    }

    if (top >= 0x1a) {
        cpuid(0x1a, 0, &a, &b, &c, &d);
        printf("leaf 0x1a: eax=0x%x  info=%u  uncore ratio=%u\n", a, a & 0x1f, (a >> 8) & 0x1f);
    }

    cpuid(1, 0, &a, &b, &c, &d);
    printf("family/model/stepping: %u/%u/%u\n", ((a >> 8) & 0xf) + ((a >> 20) & 0xff),
           ((a >> 4) & 0xf) + ((a >> 12) & 0xf0), a & 0xf);
    return 0;
}
