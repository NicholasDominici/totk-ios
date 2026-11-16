#import <UIKit/UIKit.h>
#include "dm_split_layout.h"

/* On-screen controller for iPhone/iPad, laid out like a Switch controller. It reports its state to the runtime through
   runtime_touch_pad_set (runtime/gamepad.m), which merges it with any physical controller. */
@interface TOTKTouchPad : UIView
@property(nonatomic,copy) BOOL (^settingsRequested)(void);
@property(nonatomic,getter=isSuspended) BOOL suspended;
- (void)reloadPreferences;
- (void)invalidateDisplayGeometry;
/* Picture/controls arrangement from the root controller (dm_split_layout.h). In the
   overlay the controls cover the whole view; in the split every control and the gear
   sit in the lower controls rectangle. A changed arrangement releases held touches. */
- (void)arrange:(dm_split_layout)layout;
@end
