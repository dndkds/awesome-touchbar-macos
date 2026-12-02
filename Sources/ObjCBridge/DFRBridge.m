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

// MARK: - MediaRemote

static void *MRHandle(void) {
    static void *handle = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        handle = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY);
    });
    return handle;
}

void ATBRegisterForNowPlayingNotifications(void) {
    void *h = MRHandle();
    if (!h) return;
    typedef void (*Fn)(dispatch_queue_t);
    Fn fn = (Fn)dlsym(h, "MRMediaRemoteRegisterForNowPlayingNotifications");
    if (fn) {
        fn(dispatch_get_main_queue());
    }
}

void ATBGetNowPlayingInfo(void (^completion)(NSDictionary * _Nullable info)) {
    void *h = MRHandle();
    if (!h) {
        if (completion) completion(nil);
        return;
    }
    typedef void (*Fn)(dispatch_queue_t, void (^)(CFDictionaryRef));
    Fn fn = (Fn)dlsym(h, "MRMediaRemoteGetNowPlayingInfo");
    if (fn) {
        fn(dispatch_get_main_queue(), ^(CFDictionaryRef info) {
            if (completion) {
                completion((__bridge NSDictionary *)info);
            }
        });
    } else {
        if (completion) completion(nil);
    }
}

void ATBSendMediaCommand(ATBMediaCommand command) {
    void *h = MRHandle();
    if (!h) return;
    typedef BOOL (*Fn)(uint32_t, CFDictionaryRef);
    Fn fn = (Fn)dlsym(h, "MRMediaRemoteSendCommand");
    if (fn) {
        fn((uint32_t)command, NULL);
    }
}

void ATBSetElapsedTime(double elapsedSeconds) {
    void *h = MRHandle();
    if (!h) return;
    typedef void (*Fn)(double);
    Fn fn = (Fn)dlsym(h, "MRMediaRemoteSetElapsedTime");
    if (fn) {
        fn(elapsedSeconds);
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

    if (IOConnectCallStructMethod(conn, 2, &input, sizeof(input), &output, &outSize) != kIOReturnSuccess) {
        return NO;
    }

    UInt32 dataSize = output.keyInfo.dataSize;
    UInt32 dataType = output.keyInfo.dataType;
    if (dataSize == 0) return NO;

    memset(&input, 0, sizeof(input));
    input.key = ATBFourCC(keyStr);
    input.keyInfo.dataSize = dataSize;
    input.data8 = 5; // kSMCReadKey

    if (IOConnectCallStructMethod(conn, 2, &input, sizeof(input), &output, &outSize) != kIOReturnSuccess) {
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
    }
    return NO;
}

double ATBReadCPUTemp(void) {
    const char *keys[] = {"TCXC", "TC0E", "TC0P", "TC0D", "TC0F", "TC0H", "TC1C", "TC2C"};
    for (size_t i = 0; i < sizeof(keys)/sizeof(keys[0]); i++) {
        double val = 0;
        if (ATBReadSMCKey(keys[i], &val) && val > 10.0 && val < 120.0) {
            return val;
        }
    }
    return 0.0;
}

int ATBReadFanRPM(void) {
    double val = 0;
    if (ATBReadSMCKey("F0Ac", &val)) {
        return (int)llround(val);
    }
    return 0;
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
