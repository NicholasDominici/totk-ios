/* In-game settings presentation; values retain the existing device-local keys. */
#import <UIKit/UIKit.h>
UIViewController *TOTKSettingsPresentation(void (^completion)(void));
UIViewController *TOTKSettingsPresentationWithSaveStates(void (^completion)(void), void (^openSaveStates)(void));
