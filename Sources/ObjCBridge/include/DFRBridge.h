#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN

// MARK: - DFRFoundation (Touch Bar System Modal)
void ATBPresentSystemModalTouchBar(NSTouchBar *touchBar, NSString * _Nullable identifier);
void ATBDismissSystemModalTouchBar(NSTouchBar *touchBar);
void ATBSetSystemModalShowsCloseBox(BOOL show);

// MARK: - MediaRemote (Now Playing)
typedef NS_ENUM(uint32_t, ATBMediaCommand) {
    ATBMediaCommandPlay = 0,
    ATBMediaCommandPause = 1,
    ATBMediaCommandTogglePlayPause = 2,
    ATBMediaCommandStop = 3,
    ATBMediaCommandNextTrack = 4,
    ATBMediaCommandPreviousTrack = 5,
    ATBMediaCommandSeekForward = 8,
    ATBMediaCommandSeekBackward = 10
};

void ATBRegisterForNowPlayingNotifications(void);
void ATBGetNowPlayingInfo(void (^completion)(NSDictionary * _Nullable info));
void ATBSendMediaCommand(ATBMediaCommand command);
void ATBSetElapsedTime(double elapsedSeconds);

// MARK: - Display & Keyboard Brightness
float ATBGetDisplayBrightness(void);
void ATBSetDisplayBrightness(float brightness);
BOOL ATBIsAutoBrightnessEnabled(void);
void ATBSetAutoBrightnessEnabled(BOOL enabled);

float ATBGetKeyboardBrightness(void);
void ATBSetKeyboardBrightness(float brightness);

// MARK: - AppleSMC (Temperature & Fan)
double ATBReadCPUTemp(void);
int ATBReadFanRPM(void);
double ATBReadSystemPowerWatts(void);

NS_ASSUME_NONNULL_END
