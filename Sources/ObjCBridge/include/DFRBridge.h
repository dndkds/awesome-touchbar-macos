#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN

// MARK: - DFRFoundation (Touch Bar System Modal)
void ATBPresentSystemModalTouchBar(NSTouchBar *touchBar, NSString * _Nullable identifier);
void ATBDismissSystemModalTouchBar(NSTouchBar *touchBar);
void ATBSetSystemModalShowsCloseBox(BOOL show);

// MARK: - Display & Keyboard Brightness
float ATBGetDisplayBrightness(void);
void ATBSetDisplayBrightness(float brightness);
BOOL ATBIsAutoBrightnessEnabled(void);
void ATBSetAutoBrightnessEnabled(BOOL enabled);

float ATBGetKeyboardBrightness(void);
void ATBSetKeyboardBrightness(float brightness);

// MARK: - AppleSMC (Temperature & Fan)
double ATBReadCPUTemp(void);
void ATBPrintCPUTemps(void);
BOOL ATBReadThermalCPUTemp(double *temperature);
int ATBReadFanRPM(void);
int ATBReadFanMode(void);
double ATBReadFanTargetRPM(void);
double ATBReadBatteryTemp(void);
double ATBReadSMCValue(const char *key);
void ATBPrintFanState(void);
double ATBReadSystemPowerWatts(void);

NS_ASSUME_NONNULL_END
