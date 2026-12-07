/* Minimal floating Save States bottom-strip overlay over the live game (iOS, iPadOS & iPhone Duo).
 * Supports both touch and full gamepad navigation:
 *   - Touch: tap screenshot to resume, tap + to save, press-and-hold for Overwrite/Delete, tap game above to dismiss.
 *   - Gamepad: ZL+ZR+Minus toggles strip; D-pad/Left Stick navigates; A resumes/saves; hold A or X/Y for Overwrite/Delete; B dismisses.
 */
#import <UIKit/UIKit.h>

@interface TOTKSaveStatesOverlayController : UIViewController
@property (nonatomic) BOOL openedByGamepad;
@property (nonatomic, copy) void (^onDismiss)(void);
- (void)presentInParentViewController:(UIViewController *)parent;
- (void)dismissOverlay;
@end
