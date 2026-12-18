#import "DFRBridge.h"
#import <dlfcn.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreGraphics/CoreGraphics.h>

// MARK: - DFRFoundation

static void *DFRHandle(void) {
    static void *handle = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        handle = dlopen("/System/Library/PrivateFrameworks/DFRFoundation.framework/DFRFoundation", RTLD_LAZY);
    });
    return handle;
}

void ATBSetSystemModalShowsCloseBox(BOOL show) {
    void *h = DFRHandle();
    if (!h) return;
    typedef void (*Fn)(BOOL);
    Fn fn = (Fn)dlsym(h, "DFRSystemModalShowsCloseBoxWhenFrontMost");
    if (fn) {
        fn(show);
    }
}

void ATBPresentSystemModalTouchBar(NSTouchBar *touchBar, NSString *identifier) {
    DFRHandle();
    SEL selPlacement = NSSelectorFromString(@"presentSystemModalTouchBar:placement:systemTrayItemIdentifier:");
    if ([NSTouchBar respondsToSelector:selPlacement]) {
        ((void (*)(id, SEL, id, long long, id))objc_msgSend)([NSTouchBar class], selPlacement, touchBar, 1, identifier);
        return;
    }
    SEL sel = NSSelectorFromString(@"presentSystemModalTouchBar:systemTrayItemIdentifier:");
    if ([NSTouchBar respondsToSelector:sel]) {
        ((void (*)(id, SEL, id, id))objc_msgSend)([NSTouchBar class], sel, touchBar, identifier);
    }
}

void ATBDismissSystemModalTouchBar(NSTouchBar *touchBar) {
    DFRHandle();
    SEL sel = NSSelectorFromString(@"dismissSystemModalTouchBar:");
    if ([NSTouchBar respondsToSelector:sel]) {
        ((void (*)(id, SEL, id))objc_msgSend)([NSTouchBar class], sel, touchBar);
    }
}

// MARK: - DisplayServices & CoreBrightness

static void *DSHandle(void) {
    static void *handle = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY);
    });
    return handle;
}

static void *CBHandle(void) {
    static void *handle = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        handle = dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_LAZY);
    });
    return handle;
}

float ATBGetDisplayBrightness(void) {
    void *h = DSHandle();
    if (!h) return 0.5f;
    typedef int (*Fn)(CGDirectDisplayID, float *);
    Fn fn = (Fn)dlsym(h, "DisplayServicesGetBrightness");
    float val = 0.5f;
    if (fn) {
        fn(CGMainDisplayID(), &val);
    }
    return val;
}

void ATBSetDisplayBrightness(float brightness) {
    void *h = DSHandle();
    if (!h) return;
    typedef int (*Fn)(CGDirectDisplayID, float);
    Fn fn = (Fn)dlsym(h, "DisplayServicesSetBrightness");
    if (fn) {
        float clamped = fmaxf(0.0f, fminf(1.0f, brightness));
        fn(CGMainDisplayID(), clamped);
    }
}

BOOL ATBIsAutoBrightnessEnabled(void) {
    CBHandle();
    Class cls = NSClassFromString(@"CBClient");
    if (!cls) return NO;
    id client = [[cls alloc] init];
    SEL sel = NSSelectorFromString(@"isAutoBrightnessEnabled");
    if ([client respondsToSelector:sel]) {
        return ((BOOL (*)(id, SEL))objc_msgSend)(client, sel);
    }
    return NO;
}

void ATBSetAutoBrightnessEnabled(BOOL enabled) {
    CBHandle();
    Class cls = NSClassFromString(@"CBClient");
    if (!cls) return;
    id client = [[cls alloc] init];
    SEL sel = NSSelectorFromString(@"setAutoBrightnessEnabled:");
    if ([client respondsToSelector:sel]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(client, sel, enabled);
    }
}

static id GetKeyboardBrightnessClient(void) {
    CBHandle();
    static id client = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class cls = NSClassFromString(@"KeyboardBrightnessClient");
        if (cls) {
            client = [[cls alloc] init];
        }
    });
    return client;
}

float ATBGetKeyboardBrightness(void) {
    id client = GetKeyboardBrightnessClient();
    if (!client) return 0.0f;
    SEL sel = NSSelectorFromString(@"brightnessForKeyboard:");
    if ([client respondsToSelector:sel]) {
        return ((float (*)(id, SEL, uint64_t))objc_msgSend)(client, sel, 1);
    }
    return 0.0f;
}

void ATBSetKeyboardBrightness(float brightness) {
    id client = GetKeyboardBrightnessClient();
    if (!client) return;
    SEL autoSel = NSSelectorFromString(@"enableAutoBrightness:forKeyboard:");
    if ([client respondsToSelector:autoSel]) {
        ((BOOL (*)(id, SEL, BOOL, uint64_t))objc_msgSend)(client, autoSel, NO, 1);
    }
    SEL sel = NSSelectorFromString(@"setBrightness:forKeyboard:");
    if ([client respondsToSelector:sel]) {
        float clamped = fmaxf(0.0f, fminf(1.0f, brightness));
        ((BOOL (*)(id, SEL, float, uint64_t))objc_msgSend)(client, sel, clamped, 1);
    }
}

// MARK: - AppleSMC

#import <IOKit/IOKitLib.h>

typedef struct {
    char major;
    char minor;
    char build;
    char reserved[1];
    UInt16 release;
} ATBSMCVersion;

typedef struct {
    UInt16 version;
    UInt16 length;
    UInt32 cpuPLimit;
    UInt32 gpuPLimit;
    UInt32 memPLimit;
} ATBSMCPLimitData;

typedef struct {
    UInt32 dataSize;
    UInt32 dataType;
    char dataAttributes;
} ATBSMCKeyInfoData;

typedef struct {
    UInt32 key;
    ATBSMCVersion vers;
    ATBSMCPLimitData pLimitData;
    ATBSMCKeyInfoData keyInfo;
    char result;
    char status;
    char data8;
    UInt32 data32;
    UInt8 bytes[32];
} ATBSMCKeyData;

static UInt32 ATBFourCC(const char *str) {
    return ((UInt32)(unsigned char)str[0] << 24) |
           ((UInt32)(unsigned char)str[1] << 16) |
           ((UInt32)(unsigned char)str[2] << 8)  |
           ((UInt32)(unsigned char)str[3]);
}

static io_connect_t ATBGetSMCConn(void) {
    static io_connect_t conn = 0;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
        if (service) {
            IOServiceOpen(service, mach_task_self(), 0, &conn);
            IOObjectRelease(service);
        }
    });
    return conn;
}

static BOOL ATBReadSMCKey(const char *keyStr, double *outVal) {
    io_connect_t conn = ATBGetSMCConn();
    if (!conn) return NO;

    ATBSMCKeyData input;
    ATBSMCKeyData output;
    memset(&input, 0, sizeof(input));
    memset(&output, 0, sizeof(output));

    input.key = ATBFourCC(keyStr);
    input.data8 = 9; // kSMCGetKeyInfo
    size_t outSize = sizeof(output);

    if (IOConnectCallStructMethod(conn, 2, &input, sizeof(input), &output, &outSize) != kIOReturnSuccess ||
        outSize != sizeof(output) || output.result != 0) {
        return NO;
    }

    UInt32 dataSize = output.keyInfo.dataSize;
    UInt32 dataType = output.keyInfo.dataType;
    if (dataSize == 0 || dataSize > sizeof(output.bytes)) return NO;

    memset(&input, 0, sizeof(input));
    input.key = ATBFourCC(keyStr);
    input.keyInfo.dataSize = dataSize;
    input.data8 = 5; // kSMCReadKey
    memset(&output, 0, sizeof(output));
    outSize = sizeof(output);

    if (IOConnectCallStructMethod(conn, 2, &input, sizeof(input), &output, &outSize) != kIOReturnSuccess ||
        outSize != sizeof(output) || output.result != 0) {
        return NO;
    }

    if (dataType == ATBFourCC("sp78") && dataSize >= 2) {
        int16_t raw = ((int16_t)output.bytes[0] << 8) | output.bytes[1];
        *outVal = (double)raw / 256.0;
        return YES;
    } else if (dataType == ATBFourCC("flt ") && dataSize >= 4) {
        float f = 0;
        memcpy(&f, output.bytes, 4);
        *outVal = (double)f;
        return YES;
    } else if (dataType == ATBFourCC("fpe2") && dataSize >= 2) {
        uint16_t raw = ((uint16_t)output.bytes[0] << 8) | output.bytes[1];
        *outVal = (double)raw / 4.0;
        return YES;
    } else if (dataType == ATBFourCC("ui8 ") && dataSize >= 1) {
        *outVal = (double)output.bytes[0];
        return YES;
    } else if (dataType == ATBFourCC("ui16") && dataSize >= 2) {
        *outVal = (double)(((uint16_t)output.bytes[0] << 8) | output.bytes[1]);
        return YES;
    } else if (dataType == ATBFourCC("ui32") && dataSize >= 4) {
        uint32_t raw = ((uint32_t)output.bytes[0] << 24) | ((uint32_t)output.bytes[1] << 16) |
                       ((uint32_t)output.bytes[2] << 8) | output.bytes[3];
        *outVal = (double)raw;
        return YES;
    } else if (dataType == ATBFourCC("sp87") && dataSize >= 2) {
        int16_t raw = ((int16_t)output.bytes[0] << 8) | output.bytes[1];
        *outVal = (double)raw / 128.0;
        return YES;
    }
    return NO;
}

// Универсальный читатель: -1, если ключ недоступен или не распознан тип.
double ATBReadSMCValue(const char *key) {
    double val = 0;
    if (ATBReadSMCKey(key, &val) && isfinite(val)) return val;
    return -1.0;
}

BOOL ATBReadThermalCPUTemp(double *temperature) {
    // These keys were observed on the only model supported by the hardware
    // backend. A missing key is an error, not permission to use a cooler one.
    if (!temperature) return NO;
    double value = ATBReadCPUTemp();
    if (value <= 0) return NO;
    *temperature = value;
    return YES;
}

static const char *ATBCPUTempKeys[] = {"TCXC", "TC0P", "TC0D", "TC0E", "TC0F", "TC0H",
                                       "TC1C", "TC2C", "TC3C", "TC4C"};

// Hottest valid CPU sensor. The first parseable key is not the die temperature:
// on MacBookPro16,3 TCXC reads several degrees cooler than the die sensor.
double ATBReadCPUTemp(void) {
    double maximum = 0;
    for (size_t i = 0; i < sizeof(ATBCPUTempKeys)/sizeof(ATBCPUTempKeys[0]); i++) {
        double val = 0;
        if (ATBReadSMCKey(ATBCPUTempKeys[i], &val) && isfinite(val) && val > 10.0 && val < 120.0) {
            if (val > maximum) maximum = val;
        }
    }
    return maximum;
}

static const char *ATBBatteryTempKeys[] = {"TB0T", "TB1T", "TB2T"};

double ATBReadBatteryTemp(void) {
    // T2 battery sensors; hottest cell package wins. Values above 80 C are
    // treated as a broken read, same policy as ATBReadCPUTemp.
    double maximum = 0;
    for (size_t i = 0; i < sizeof(ATBBatteryTempKeys)/sizeof(ATBBatteryTempKeys[0]); i++) {
        double val = 0;
        if (ATBReadSMCKey(ATBBatteryTempKeys[i], &val) && isfinite(val) && val > 0.0 && val < 80.0) {
            if (val > maximum) maximum = val;
        }
    }
    return maximum;
}

void ATBPrintCPUTemps(void) {
    for (size_t i = 0; i < sizeof(ATBCPUTempKeys)/sizeof(ATBCPUTempKeys[0]); i++) {
        double val = 0;
        if (ATBReadSMCKey(ATBCPUTempKeys[i], &val) && isfinite(val) && val > 10.0 && val < 120.0) {
            printf("%s = %.2f C\n", ATBCPUTempKeys[i], val);
        } else {
            printf("%s = n/a\n", ATBCPUTempKeys[i]);
        }
    }
    printf("CPU max = %.2f C\n", ATBReadCPUTemp());
    for (size_t i = 0; i < sizeof(ATBBatteryTempKeys)/sizeof(ATBBatteryTempKeys[0]); i++) {
        double val = 0;
        if (ATBReadSMCKey(ATBBatteryTempKeys[i], &val) && isfinite(val) && val > 0.0 && val < 80.0) {
            printf("%s = %.2f C\n", ATBBatteryTempKeys[i], val);
        } else {
            printf("%s = n/a\n", ATBBatteryTempKeys[i]);
        }
    }
    printf("BAT max = %.2f C\n", ATBReadBatteryTemp());
    fflush(stdout);
}

int ATBReadFanRPM(void) {
    double val = 0;
    if (ATBReadSMCKey("F0Ac", &val)) {
        return (int)llround(val);
    }
    return 0;
}

// Диагностика без тачбара: печатает состояние вентилятора и нормализованное
// значение, ровно как его видит модуль.
void ATBPrintFanState(void) {
    double ac = ATBReadSMCValue("F0Ac");
    double mn = ATBReadSMCValue("F0Mn");
    double mx = ATBReadSMCValue("F0Mx");
    double tg = ATBReadSMCValue("F0Tg");
    int mode = ATBReadFanMode();
    double source = (mode == 1 && tg > 0) ? tg : ac;
    double norm = (mx > mn) ? (source - mn) / (mx - mn) : 1.0;
    if (norm < 0) norm = 0;
    if (norm > 1) norm = 1;
    printf("actual=%.0f min=%.0f max=%.0f target=%.0f mode=%d  value=%.0f%%\n",
           ac, mn, mx, tg, mode, norm * 100.0);
    fflush(stdout);
}

// 1 = обороты навязаны (fanctl max), 0 = штатная кривая macOS, -1 = ключ недоступен.
int ATBReadFanMode(void) {
    double val = 0;
    if (!ATBReadSMCKey("F0Md", &val)) return -1;
    return val > 0.5 ? 1 : 0;
}

double ATBReadFanTargetRPM(void) {
    double val = 0;
    if (ATBReadSMCKey("F0Tg", &val)) return val;
    return 0.0;
}

double ATBReadSystemPowerWatts(void) {
    const char *keys[] = {"PSTR", "PCPC", "PC0C", "PDTR"};
    for (size_t i = 0; i < sizeof(keys)/sizeof(keys[0]); i++) {
        double val = 0;
        if (ATBReadSMCKey(keys[i], &val) && val > 0.1 && val < 200.0) {
            return val;
        }
    }
    return 0.0;
}
