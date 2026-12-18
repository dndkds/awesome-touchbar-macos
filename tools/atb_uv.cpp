// atb_uv — андервольт через Intel OC Mailbox (MSR 0x150).
//
// Использует VoltageShift.kext (com.sicreative.VoltageShift) как универсальный
// RDMSR/WRMSR-мост: IOUserClient "VoltageShiftAnVMSR", методы 0 = RDMSR, 1 = WRMSR.
//
// Сборка:
//   clang++ -std=c++17 -O2 -framework IOKit -framework CoreFoundation \
//       tools/atb_uv.cpp -o tools/atb-uv
//
// Использование (только root):
//   atb-uv read                        — текущие смещения по всем доменам
//   atb-uv offset <cpu> <cache> [gt]   — применить смещения в мВ (<= 0)
//   atb-uv clear                       — обнулить все смещения
//
// Домены OC Mailbox: 0 CPU, 1 GT, 2 CPU Cache, 3 System Agent, 4 Analog IO,
// 5 Digital IO. Кодировка смещения: мВ * 2, отрицательные — в дополнительном
// коде через 0x1000. Значение пишется в биты 20.., команда в 32.., домен в 40..

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <unistd.h>

namespace {

constexpr const char *kServiceName = "VoltageShiftAnVMSR";
constexpr uint32_t kRdmsr = 0;
constexpr uint32_t kWrmsr = 1;
constexpr uint32_t kMsrOcMailbox = 0x150;
constexpr uint32_t kCmdRead = 0x10;
constexpr uint32_t kCmdWrite = 0x11;
constexpr uint64_t kBusyBit = 1ULL << 63;
constexpr int kDomainCpu = 0;
constexpr int kDomainGt = 1;
constexpr int kDomainCache = 2;
constexpr int kMaxDomain = 5;
constexpr int kMinOffsetMv = -250;

// IA32_PM_CTL1: бит 0 = разрешение на внешний PROCHOT. Пока он равен 1, SMC может
// принудительно снижать частоту; значения профилей взяты из apply_mode.sh этого
// проекта, где они проверены на MacBookPro16,3.
constexpr uint32_t kMsrBdProchot = 0x1FC;
constexpr uint64_t kBdProchotEnable = 1ULL << 0;
constexpr uint32_t kMsrHwpRequest = 0x774;

struct PerfProfile {
    const char *name;
    uint64_t prochot;
    uint64_t hwp;
    int pl1W;   // 0 = не трогать MSR 0x610
    int pl2W;
};

constexpr uint32_t kMsrPkgPowerLimit = 0x610;

constexpr PerfProfile kProfiles[] = {
    // PL1/PL2 здесь намеренно 0 = не трогать: MSR 0x610 на этой машине и так
    // 100/125 Вт, а настоящим ограничителем выступает бюджет CLPC (SMC CPPL).
    {"stock", 0x64005FULL, 0x90232704ULL, 0, 0},
    {"max", 0x64005EULL, 0x00272714ULL, 0, 0},
    {"ultra", 0x64005EULL, 0x00272725ULL, 0, 0},
};

struct Request {
    uint32_t action;
    uint32_t msr;
    uint64_t value;
};

bool msrRead(io_connect_t conn, uint32_t msr, uint64_t *out) {
    Request req = {kRdmsr, msr, 0};
    Request resp = {};
    size_t size = sizeof(resp);
    kern_return_t kr =
        IOConnectCallStructMethod(conn, kRdmsr, &req, sizeof(req), &resp, &size);
    if (kr != KERN_SUCCESS || size != sizeof(resp)) return false;
    *out = resp.value;
    return true;
}

bool msrWrite(io_connect_t conn, uint32_t msr, uint64_t value) {
    Request req = {kWrmsr, msr, value};
    Request resp = {};
    size_t size = sizeof(resp);
    kern_return_t kr =
        IOConnectCallStructMethod(conn, kWrmsr, &req, sizeof(req), &resp, &size);
    return kr == KERN_SUCCESS;
}

// Возвращает код ответа mailbox (0 = успех) или -1 при ошибке доступа.
int mailboxCommand(io_connect_t conn, int domain, uint32_t cmd, uint64_t payload,
                   uint64_t *response) {
    uint64_t value = payload;
    value |= static_cast<uint64_t>(cmd) << 32;
    value |= static_cast<uint64_t>(domain) << 40;
    value |= kBusyBit;

    if (!msrWrite(conn, kMsrOcMailbox, value)) return -1;

    for (int attempt = 0; attempt < 5; ++attempt) {
        uint64_t out = 0;
        if (!msrRead(conn, kMsrOcMailbox, &out)) return -1;
        if (out & kBusyBit) {
            usleep(1000);
            continue;
        }
        if (response) *response = out;
        return static_cast<int>((out >> 32) & 0xFF);
    }
    return -1;
}

int writeOffset(io_connect_t conn, int domain, int offsetMv) {
    if (offsetMv > 0 || offsetMv < kMinOffsetMv) {
        fprintf(stderr, "offset %d мВ вне допустимого диапазона %d..0\n",
                offsetMv, kMinOffsetMv);
        return -1;
    }
    uint64_t raw = offsetMv < 0
                       ? static_cast<uint64_t>(0x1000 + offsetMv * 2)
                       : static_cast<uint64_t>(offsetMv * 2);
    uint64_t response = 0;
    int code = mailboxCommand(conn, domain, kCmdWrite, raw << 20, &response);
    if (code != 0) {
        fprintf(stderr, "домен %d: mailbox вернул %d (OC_Locked?)\n", domain, code);
        return -1;
    }
    return 0;
}

int readOffset(io_connect_t conn, int domain, int *offsetMv) {
    uint64_t response = 0;
    int code = mailboxCommand(conn, domain, kCmdRead, 0, &response);
    if (code != 0) return -1;
    int raw = static_cast<int>((response >> 20) & 0xFFF);
    if (raw > 2047) raw = -(0x1000 - raw);
    *offsetMv = raw / 2;
    return 0;
}

// IA32_PKG_POWER_LIMIT: 0..14 и 32..46 — валенты по 0.125 Вт, 15 и 47 — включение
// лимита, 16 и 48 — clamp. Clamp делает потолок жёстким и отсекает турбо, поэтому
// при выставлении лимита он снимается; окна времени остаются как были.
bool writePowerLimits(io_connect_t conn, double pl1W, double pl2W) {
    uint64_t raw = 0;
    if (!msrRead(conn, kMsrPkgPowerLimit, &raw)) return false;
    if ((raw >> 63) & 1ULL) {
        fprintf(stderr, "MSR 0x610 залочен (bit 63) — запись невозможна до перезагрузки\n");
        return false;
    }
    uint64_t pl1 = static_cast<uint64_t>(pl1W / 0.125) & 0x7FFFULL;
    uint64_t pl2 = static_cast<uint64_t>(pl2W / 0.125) & 0x7FFFULL;
    uint64_t v = raw;
    v &= ~(0x7FFFULL | (1ULL << 15) | (1ULL << 16));
    v |= pl1 | (1ULL << 15);
    v &= ~((0x7FFFULL << 32) | (1ULL << 47) | (1ULL << 48));
    v |= (pl2 << 32) | (1ULL << 47);
    return msrWrite(conn, kMsrPkgPowerLimit, v);
}

void printPowerLimits(io_connect_t conn) {
    uint64_t raw = 0;
    if (!msrRead(conn, kMsrPkgPowerLimit, &raw)) {
        printf("MSR 0x610 — недоступен\n");
        return;
    }
    printf("MSR 0x610 = 0x%016llx | PL1 %.1f W (en=%d clamp=%d) | PL2 %.1f W (en=%d clamp=%d) | lock=%d\n",
           (unsigned long long)raw,
           static_cast<double>(raw & 0x7FFFULL) * 0.125,
           static_cast<int>((raw >> 15) & 1), static_cast<int>((raw >> 16) & 1),
           static_cast<double>((raw >> 32) & 0x7FFFULL) * 0.125,
           static_cast<int>((raw >> 47) & 1), static_cast<int>((raw >> 48) & 1),
           static_cast<int>((raw >> 63) & 1));
}

const char *domainName(int domain) {
    switch (domain) {
        case kDomainCpu: return "CPU";
        case kDomainGt: return "GPU";
        case kDomainCache: return "Cache";
        case 3: return "SA";
        case 4: return "AnalogIO";
        case 5: return "DigitalIO";
        default: return "?";
    }
}

void printOffsets(io_connect_t conn) {
    for (int domain = 0; domain <= kMaxDomain; ++domain) {
        int mv = 0;
        if (readOffset(conn, domain, &mv) == 0) {
            printf("%-9s %+d mV\n", domainName(domain), mv);
        } else {
            printf("%-9s n/a\n", domainName(domain));
        }
    }
}

void usage(const char *prog) {
    printf("Usage:\n"
           "  sudo %s read\n"
           "  sudo %s offset <cpu_mv> <cache_mv> [gt_mv]\n"
           "  sudo %s clear\n"
           "  sudo %s bdprochot <status|on|off>\n"
           "  sudo %s perf <stock|max|ultra>\n"
           "  sudo %s plinfo | power <PL1> <PL2> | plsave | plrestore\n"
           "  sudo %s msr <hex> | msrwrite <hex> <hexval>\n",
           prog, prog, prog, prog, prog, prog, prog);
}

} // namespace

int main(int argc, const char *argv[]) {
    if (geteuid() != 0) {
        fprintf(stderr, "нужен root\n");
        return 77;
    }
    if (argc < 2) {
        usage(argv[0]);
        return 1;
    }

    CFMutableDictionaryRef matching = IOServiceMatching(kServiceName);
    if (!matching) {
        fprintf(stderr, "не удалось создать matching dictionary\n");
        return 1;
    }
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, matching);
    if (service == IO_OBJECT_NULL) {
        fprintf(stderr, "сервис %s недоступен: загрузи VoltageShift.kext\n", kServiceName);
        return 1;
    }
    io_connect_t conn = IO_OBJECT_NULL;
    kern_return_t kr = IOServiceOpen(service, mach_task_self(), 0, &conn);
    IOObjectRelease(service);
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "не удалось открыть %s (0x%x)\n", kServiceName, kr);
        return 1;
    }

    int rc = 0;
    const char *cmd = argv[1];

    if (strcmp(cmd, "read") == 0) {
        printOffsets(conn);
    } else if (strcmp(cmd, "clear") == 0) {
        int codes[3] = {
            writeOffset(conn, kDomainCpu, 0),
            writeOffset(conn, kDomainCache, 0),
            writeOffset(conn, kDomainGt, 0),
        };
        for (int i = 0; i < 3; ++i) {
            if (codes[i] != 0) rc = 1;
        }
        if (rc == 0) printOffsets(conn);
    } else if (strcmp(cmd, "offset") == 0 && argc >= 4) {
        int cpu = atoi(argv[2]);
        int cache = atoi(argv[3]);
        int gt = argc >= 5 ? atoi(argv[4]) : 0;
        if (writeOffset(conn, kDomainCpu, cpu) != 0) rc = 1;
        if (writeOffset(conn, kDomainCache, cache) != 0) rc = 1;
        if (writeOffset(conn, kDomainGt, gt) != 0) rc = 1;
        printOffsets(conn);
    } else if (strcmp(cmd, "bdprochot") == 0 && argc >= 3) {
        uint64_t value = 0;
        if (!msrRead(conn, kMsrBdProchot, &value)) {
            fprintf(stderr, "не удалось прочитать MSR 0x1FC\n");
            rc = 1;
        } else if (strcmp(argv[2], "status") == 0) {
            printf("MSR 0x1FC = 0x%llx — BD PROCHOT %s\n", (unsigned long long)value,
                   (value & kBdProchotEnable) ? "ВКЛЮЧЁН (SMC троттлит)" : "выключен");
        } else {
            bool wantOn = strcmp(argv[2], "on") == 0;
            uint64_t next = wantOn ? (value | kBdProchotEnable) : (value & ~kBdProchotEnable);
            if (!msrWrite(conn, kMsrBdProchot, next)) {
                rc = 1;
            }
            uint64_t verify = 0;
            if (msrRead(conn, kMsrBdProchot, &verify)) {
                printf("MSR 0x1FC: 0x%llx -> 0x%llx, сейчас BD PROCHOT %s\n",
                       (unsigned long long)value, (unsigned long long)verify,
                       (verify & kBdProchotEnable) ? "включён" : "ВЫКЛЮЧЕН");
                if (rc == 0 && ((verify & kBdProchotEnable) != 0) != wantOn) {
                    fprintf(stderr, "регистр не принял значение\n");
                    rc = 1;
                }
            } else {
                rc = 1;
            }
        }
    } else if (strcmp(cmd, "perf") == 0 && argc >= 3) {
        const PerfProfile *profile = nullptr;
        for (const auto &candidate : kProfiles) {
            if (strcmp(candidate.name, argv[2]) == 0) { profile = &candidate; break; }
        }
        if (!profile) {
            fprintf(stderr, "неизвестный профиль: %s\n", argv[2]);
            rc = 1;
        } else {
            bool ok = msrWrite(conn, kMsrBdProchot, profile->prochot) &&
                      msrWrite(conn, kMsrHwpRequest, profile->hwp);
            if (profile->pl1W > 0) {
                ok = writePowerLimits(conn, profile->pl1W, profile->pl2W) && ok;
            } else {
                // stock: вернуть заводские лимиты, иначе межблок снимет только
                // PROCHOT, а задранный PL останется действовать.
                double base1 = 0, base2 = 0;
                FILE *in = fopen("/var/tmp/atb_perf_pl_baseline", "r");
                if (in && fscanf(in, "%lf %lf", &base1, &base2) == 2 && base1 > 0 && base2 > 0) {
                    ok = writePowerLimits(conn, base1, base2) && ok;
                }
                if (in) fclose(in);
            }
            uint64_t prochot = 0, hwp = 0;
            msrRead(conn, kMsrBdProchot, &prochot);
            msrRead(conn, kMsrHwpRequest, &hwp);
            printf("%s: 0x1FC=0x%llx 0x774=0x%llx — BD PROCHOT %s\n", profile->name,
                   (unsigned long long)prochot, (unsigned long long)hwp,
                   (prochot & kBdProchotEnable) ? "включён" : "выключен");
            printPowerLimits(conn);
            rc = ok ? 0 : 1;
        }
    } else if (strcmp(cmd, "plinfo") == 0) {
        printPowerLimits(conn);
    } else if (strcmp(cmd, "power") == 0 && argc >= 4) {
        double pl1 = atof(argv[2]);
        double pl2 = atof(argv[3]);
        if (pl1 <= 0 || pl2 <= 0 || pl1 > 127 || pl2 > 127) {
            fprintf(stderr, "PL должен быть в диапазоне 1..127 Вт\n");
            rc = 1;
        } else {
            rc = writePowerLimits(conn, pl1, pl2) ? 0 : 1;
            printPowerLimits(conn);
        }
    } else if (strcmp(cmd, "plsave") == 0) {
        uint64_t raw = 0;
        if (!msrRead(conn, kMsrPkgPowerLimit, &raw)) {
            rc = 1;
        } else {
            FILE *f = fopen("/var/tmp/atb_perf_pl_baseline", "w");
            if (!f) {
                rc = 1;
            } else {
                fprintf(f, "%.1f %.1f\n", static_cast<double>(raw & 0x7FFFULL) * 0.125,
                        static_cast<double>((raw >> 32) & 0x7FFFULL) * 0.125);
                fclose(f);
                printPowerLimits(conn);
            }
        }
    } else if (strcmp(cmd, "plrestore") == 0) {
        double pl1 = 0, pl2 = 0;
        FILE *f = fopen("/var/tmp/atb_perf_pl_baseline", "r");
        if (!f || fscanf(f, "%lf %lf", &pl1, &pl2) != 2) {
            fprintf(stderr, "базовое значение не сохранено (сначала plsave)\n");
            rc = 1;
        } else {
            fclose(f);
            rc = writePowerLimits(conn, pl1, pl2) ? 0 : 1;
            printPowerLimits(conn);
        }
    } else if (strcmp(cmd, "msr") == 0 && argc >= 3) {
        // RDMSR по неподдерживаемому регистру = #GP в ядре = паника.
        // Сырое чтение оставлено только для регистров, которые мы на этом чипе
        // реально читали и писали без падения.
        static const uint32_t allowed[] = {0x1FC, 0x610, 0x774, 0x1A0};
        uint32_t msr = (uint32_t)strtoul(argv[2], nullptr, 16);
        bool ok = false;
        for (size_t i = 0; i < sizeof(allowed)/sizeof(allowed[0]); ++i) {
            if (allowed[i] == msr) { ok = true; break; }
        }
        if (!ok) {
            fprintf(stderr, "чтение MSR 0x%x запрещено: неподдерживаемый регистр валит ядро\n", msr);
            rc = 1;
        } else {
            uint64_t value = 0;
            if (!msrRead(conn, msr, &value)) rc = 1;
            else printf("MSR %s = 0x%016llx\n", argv[2], (unsigned long long)value);
        }
    } else if (strcmp(cmd, "msrwrite") == 0 && argc >= 4) {
        static const uint32_t allowed[] = {0x1FC, 0x610, 0x774};
        uint32_t msr = (uint32_t)strtoul(argv[2], nullptr, 16);
        bool ok = false;
        for (size_t i = 0; i < sizeof(allowed)/sizeof(allowed[0]); ++i) {
            if (allowed[i] == msr) { ok = true; break; }
        }
        if (!ok) {
            fprintf(stderr, "запись MSR 0x%x запрещена (белый список: 0x1FC, 0x610, 0x774)\n", msr);
            rc = 1;
        } else {
            uint64_t value = strtoull(argv[3], nullptr, 16);
            rc = msrWrite(conn, msr, value) ? 0 : 1;
            if (rc == 0) {
                uint64_t verify = 0;
                msrRead(conn, msr, &verify);
                printf("MSR 0x%x = 0x%llx\n", msr, (unsigned long long)verify);
            }
        }
    } else {
        usage(argv[0]);
        rc = 1;
    }

    IOServiceClose(conn);
    return rc;
}
