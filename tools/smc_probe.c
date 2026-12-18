// smc_probe — перечисление и чтение/запись ключей AppleSMC.
//
// Структура запроса совпадает с ATBSMCKeyData в Sources/ObjCBridge/DFRBridge.m,
// поэтому протокол здесь уже проверен на этом железе.
//
// Сборка:
//   clang -O2 -framework IOKit -framework CoreFoundation tools/smc_probe.c -o tools/smc-probe
//
// Использование:
//   smc-probe list [подстрока]     — все ключи (или содержащие подстроку)
//   smc-probe info <KEY>           — тип и размер ключа
//   smc-probe read <KEY>           — значение
//   smc-probe write <KEY> <hex..>  — запись байт (нужен root)

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>

#include <ctype.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CMD_READ_KEY 5
#define CMD_WRITE_KEY 6
#define CMD_KEY_FROM_INDEX 8
#define CMD_KEY_INFO 9
#define CMD_KEY_COUNT 7
#define CMD_KEY_COUNT_ALT 17
#define SELECTOR 2

typedef struct {
    char major, minor, build, reserved[1];
    UInt16 release;
} SMCVersion;

typedef struct {
    UInt16 version;
    UInt16 length;
    UInt32 cpuPLimit, gpuPLimit, memPLimit;
} SMCPLimitData;

typedef struct {
    UInt32 dataSize;
    UInt32 dataType;
    char dataAttributes;
} SMCKeyInfoData;

typedef struct {
    UInt32 key;
    SMCVersion vers;
    SMCPLimitData pLimitData;
    SMCKeyInfoData keyInfo;
    char result;
    char status;
    char data8;
    UInt32 data32;
    UInt8 bytes[32];
} SMCKeyData;

static io_connect_t conn = 0;

static int key_read(const char *key, uint8_t *buf, uint32_t *size, uint32_t *type);

static UInt32 fourcc(const char *s) {
    return ((UInt32)(unsigned char)s[0] << 24) | ((UInt32)(unsigned char)s[1] << 16) |
           ((UInt32)(unsigned char)s[2] << 8) | (UInt32)(unsigned char)s[3];
}

static void unfourcc(UInt32 v, char *out) {
    out[0] = (char)((v >> 24) & 0xFF);
    out[1] = (char)((v >> 16) & 0xFF);
    out[2] = (char)((v >> 8) & 0xFF);
    out[3] = (char)(v & 0xFF);
    out[4] = 0;
}

static int call(SMCKeyData *in, SMCKeyData *out) {
    size_t size = sizeof(SMCKeyData);
    memset(out, 0, sizeof(*out));
    kern_return_t kr = IOConnectCallStructMethod(conn, SELECTOR, in, sizeof(*in), out, &size);
    if (kr != kIOReturnSuccess || size != sizeof(SMCKeyData)) return -1;
    return out->result;
}

static int open_io(void) {
    io_service_t service =
        IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
    if (!service) return -1;
    kern_return_t kr = IOServiceOpen(service, mach_task_self_, 0, &conn);
    IOObjectRelease(service);
    return kr == KERN_SUCCESS ? 0 : -1;
}

static uint32_t key_count(void) {
    // На T2 команда количества ключей не отвечает, но есть ключ "#KEY" (ui32).
    uint8_t buf[32];
    uint32_t size = 0, type = 0;
    if (key_read("#KEY", buf, &size, &type) == 0 && size >= 4) {
        return ((uint32_t)buf[0] << 24) | ((uint32_t)buf[1] << 16) |
               ((uint32_t)buf[2] << 8) | buf[3];
    }
    return 0;
}

static int key_by_index(uint32_t index, char *name) {
    SMCKeyData in, out;
    memset(&in, 0, sizeof(in));
    in.key = CFSwapInt32HostToBig(index);
    in.data8 = CMD_KEY_FROM_INDEX;
    if (call(&in, &out) != 0) return -1;
    unfourcc(out.key, name);
    for (int i = 0; i < 4; ++i) {
        if (!isprint((unsigned char)name[i])) return -1;
    }
    return 0;
}

static int key_info(const char *key, uint32_t *size, uint32_t *type) {
    SMCKeyData in, out;
    memset(&in, 0, sizeof(in));
    in.key = fourcc(key);
    in.data8 = CMD_KEY_INFO;
    if (call(&in, &out) != 0) return -1;
    *size = out.keyInfo.dataSize;
    *type = out.keyInfo.dataType;
    return 0;
}

static int key_attrs(const char *key, uint32_t *size, uint32_t *type, uint8_t *attrs) {
    SMCKeyData in, out;
    memset(&in, 0, sizeof(in));
    in.key = fourcc(key);
    in.data8 = CMD_KEY_INFO;
    if (call(&in, &out) != 0) return -1;
    *size = out.keyInfo.dataSize;
    *type = out.keyInfo.dataType;
    *attrs = (uint8_t)out.keyInfo.dataAttributes;
    return 0;
}

static int key_read(const char *key, uint8_t *buf, uint32_t *size, uint32_t *type) {
    if (key_info(key, size, type) != 0) return -1;
    if (*size > 32) return -1;
    SMCKeyData in, out;
    memset(&in, 0, sizeof(in));
    in.key = fourcc(key);
    in.keyInfo.dataSize = *size;
    in.data8 = CMD_READ_KEY;
    if (call(&in, &out) != 0) return -1;
    memcpy(buf, out.bytes, *size);
    return 0;
}

static int key_write(const char *key, const uint8_t *buf, uint32_t size) {
    uint32_t knownSize = 0, type = 0;
    if (key_info(key, &knownSize, &type) != 0) return -1;
    if (size != knownSize) {
        fprintf(stderr, "размер %u, ключ ждёт %u\n", size, knownSize);
        return -1;
    }
    SMCKeyData in, out;
    memset(&in, 0, sizeof(in));
    in.key = fourcc(key);
    in.keyInfo.dataSize = knownSize;
    in.data8 = CMD_WRITE_KEY;
    memcpy(in.bytes, buf, size);
    int result = call(&in, &out);
    if (result != 0) {
        fprintf(stderr, "запись отклонена, result=%d (нужен root?)\n", result);
        return -1;
    }
    return 0;
}

static void print_value(const char *key, const uint8_t *buf, uint32_t size, uint32_t type) {
    char t[5] = {0};
    unfourcc(type, t);
    printf("%-5s  type=%-5s size=%u  bytes=", key, t, size);
    for (uint32_t i = 0; i < size; ++i) printf("%02X ", buf[i]);
    if (strcmp(t, "sp78") == 0 && size >= 2) {
        int16_t raw = (int16_t)((buf[0] << 8) | buf[1]);
        printf(" = %.2f", (double)raw / 256.0);
    } else if (strcmp(t, "flt ") == 0 && size >= 4) {
        float f = 0;
        memcpy(&f, buf, 4);
        printf(" = %.3f", f);
    } else if (size <= 4) {
        uint32_t v = 0;
        for (uint32_t i = 0; i < size; ++i) v = (v << 8) | buf[i];
        printf(" = %u", v);
    }
    int printable = size > 0;
    for (uint32_t i = 0; i < size; ++i)
        if (!isprint(buf[i])) printable = 0;
    if (printable) printf("  ascii=\"%.*s\"", (int)size, (const char *)buf);
    printf("\n");
}

int main(int argc, const char *argv[]) {
    if (argc < 2) {
        fprintf(stderr,
                "Usage:\n  smc-probe list [substr]\n  smc-probe info <KEY>\n"
                "  smc-probe read <KEY>\n  smc-probe write <KEY> <hexbytes>\n");
        return 1;
    }
    if (open_io() != 0) {
        fprintf(stderr, "AppleSMC недоступен\n");
        return 1;
    }
    const char *cmd = argv[1];

    if (strcmp(cmd, "dbg") == 0) {
        uint32_t index = argc > 2 ? (uint32_t)strtoul(argv[2], NULL, 10) : 0;
        struct Variant { const char *where; int slot; } variants[] = {
            {"in.key", 0}, {"in.bytes[0..3]", 1}, {"in.keyInfo.dataSize", 2},
        };
        for (int v = 0; v < 3; ++v) {
            SMCKeyData in, out;
            memset(&in, 0, sizeof(in));
            memset(&out, 0, sizeof(out));
            if (variants[v].slot == 0) in.key = CFSwapInt32HostToBig(index);
            if (variants[v].slot == 1) {
                in.bytes[0] = (index >> 24) & 0xFF; in.bytes[1] = (index >> 16) & 0xFF;
                in.bytes[2] = (index >> 8) & 0xFF;  in.bytes[3] = index & 0xFF;
            }
            if (variants[v].slot == 2) in.keyInfo.dataSize = index;
            in.data8 = CMD_KEY_FROM_INDEX;
            int r = call(&in, &out);
            char asKey[5] = {0}, asBytes[5] = {0};
            unfourcc(out.key, asKey);
            memcpy(asBytes, out.bytes, 4);
            printf("%-20s kr/result=%d out.key=\"%s\" out.bytes=\"%s\" dataSize=%u dataType=%u data32=%u\n",
                   variants[v].where, r, asKey, asBytes, out.keyInfo.dataSize,
                   out.keyInfo.dataType, out.data32);
        }
        return 0;
    }

    if (strcmp(cmd, "flags") == 0 && argc > 2) {
        // Калибровка: сравниваем флавы ключей, которые fanctl пишет (F0Md, F0Tg),
        // с теми, что отказаны (CPPL, TC0F) — так видно, какой бит значит "записываемый".
        FILE *f = fopen(argv[2], "r");
        if (!f) {
            fprintf(stderr, "не могу открыть %s\n", argv[2]);
            return 1;
        }
        char name[16];
        while (fscanf(f, "%15s", name) == 1) {
            uint32_t size = 0, type = 0;
            uint8_t attrs = 0;
            if (key_attrs(name, &size, &type, &attrs) != 0) continue;
            char t[5] = {0};
            unfourcc(type, t);
            printf("%s %s 0x%02x %u\n", name, t, attrs, size);
        }
        fclose(f);
        return 0;
    }

    if (strcmp(cmd, "scan") == 0) {
        // Полный перебор пространства имён: AppleSMC на T2 не отдаёт
        // kSMCGetKeyFromIndex, поэтому ключи находим грубым перебором.
        static const char set[] = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ";
        const size_t n = sizeof(set) - 1;
        char key[5] = {0, 0, 0, 0, 0};
        long probed = 0, found = 0;
        for (size_t a = 0; a < n; ++a)
        for (size_t b = 0; b < n; ++b)
        for (size_t c = 0; c < n; ++c)
        for (size_t d = 0; d < n; ++d) {
            key[0] = set[a]; key[1] = set[b]; key[2] = set[c]; key[3] = set[d];
            uint32_t size = 0, type = 0;
            ++probed;
            if (key_info(key, &size, &type) != 0 || size == 0) continue;
            uint8_t buf[32];
            uint32_t rsize = 0, rtype = 0;
            char name[5] = {0};
            memcpy(name, key, 4);
            if (key_read(name, buf, &rsize, &rtype) == 0) {
                print_value(name, buf, rsize, rtype);
            } else {
                char t[5] = {0};
                unfourcc(type, t);
                printf("%s   type=%-5s size=%u  (нечитаем)\n", name, t, size);
            }
            ++found;
            if ((probed % 200000) == 0) fprintf(stderr, "проверено %ld, найдено %ld\n", probed, found);
        }
        fprintf(stderr, "итого: проверено %ld, найдено %ld\n", probed, found);
        return 0;
    }

    if (strcmp(cmd, "list") == 0) {
        const char *filter = argc > 2 ? argv[2] : NULL;
        uint32_t count = key_count();
        if (count == 0) {
            fprintf(stderr, "не удалось получить число ключей\n");
            return 1;
        }
        fprintf(stderr, "ключей: %u\n", count);
        for (uint32_t i = 0; i < count; ++i) {
            char name[5];
            if (key_by_index(i, name) != 0) continue;
            if (filter && !strstr(name, filter)) continue;
            uint8_t buf[32];
            uint32_t size = 0, type = 0;
            if (key_read(name, buf, &size, &type) == 0) {
                print_value(name, buf, size, type);
            } else {
                printf("%-5s  (нечитаем)\n", name);
            }
        }
        return 0;
    }

    if (argc < 3) {
        fprintf(stderr, "нужен имя ключа\n");
        return 1;
    }
    char *key = (char *)argv[2];

    if (strcmp(cmd, "info") == 0) {
        uint32_t size = 0, type = 0;
        if (key_info(key, &size, &type) != 0) {
            printf("%s — нет такого ключа\n", key);
            return 1;
        }
        char t[5] = {0};
        unfourcc(type, t);
        printf("%s: type=%s size=%u\n", key, t, size);
        return 0;
    }

    if (strcmp(cmd, "read") == 0) {
        uint8_t buf[32];
        uint32_t size = 0, type = 0;
        if (key_read(key, buf, &size, &type) != 0) {
            printf("%s — не читается\n", key);
            return 1;
        }
        print_value(key, buf, size, type);
        return 0;
    }

    if (strcmp(cmd, "write") == 0) {
        if (argc < 4) {
            fprintf(stderr, "smc-probe write <KEY> <hexbytes>\n");
            return 1;
        }
        const char *hex = argv[3];
        size_t len = strlen(hex);
        uint8_t buf[32];
        uint32_t size = 0;
        for (size_t i = 0; i + 1 < len && size < sizeof(buf); i += 2) {
            char pair[3] = {hex[i], hex[i + 1], 0};
            buf[size++] = (uint8_t)strtoul(pair, NULL, 16);
        }
        if (key_write(key, buf, size) != 0) return 1;
        printf("записано\n");
        return 0;
    }

    fprintf(stderr, "неизвестная команда\n");
    return 1;
}
