/* Minimal floating Save States bottom-strip overlay over the live game (iOS, iPadOS & iPhone Duo).
 * Floats along the bottom edge of the live game: tap a screenshot to resume, tap + to save,
 * press and hold a screenshot to overwrite or delete, or tap the live game above to dismiss.
 */
#import <UIKit/UIKit.h>

@interface TOTKSaveStatesOverlayController : UIViewController
@property (nonatomic, copy) void (^onDismiss)(void);
@end
