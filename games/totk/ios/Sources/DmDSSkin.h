// Generic data-driven iPhone Duo DS-mode controller deck renderer with on-demand remote skin pack caching.
// Active only when the view is in picture-above-controls split ("DS mode", separated == YES).
// Landscape overlay mode remains untouched.
#pragma once
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#include <stdint.h>

NS_ASSUME_NONNULL_BEGIN

// Unified DS-mode face & thumbstick constants (units scale with layout unit u).
#define DM_DS_FACE_X   96.0
#define DM_DS_PAD_Y    96.0
#define DM_DS_FACE_GAP 54.0
#define DM_DS_FACE_R   31.5

// Canonical button bit indices.
enum {
    DM_DS_BIT_A = 0, DM_DS_BIT_B = 1, DM_DS_BIT_X = 2, DM_DS_BIT_Y = 3,
    DM_DS_BIT_LS = 4, DM_DS_BIT_RS = 5, DM_DS_BIT_L = 6, DM_DS_BIT_R = 7,
    DM_DS_BIT_ZL = 8, DM_DS_BIT_ZR = 9, DM_DS_BIT_PLUS = 10, DM_DS_BIT_MINUS = 11,
    DM_DS_BIT_LEFT = 12, DM_DS_BIT_UP = 13, DM_DS_BIT_RIGHT = 14, DM_DS_BIT_DOWN = 15,
};

typedef struct {
    CGFloat unit;
    CGRect deckRect;       // Lower deck surface: CGRectGetMaxY(picture) -> view bottom (covers fold band seamlessly)
    CGRect controlsRect;   // Interactive controls region (below fold band when half-folded)
    CGPoint faceCenter;
    CGFloat faceGap;
    CGFloat faceR;
    CGPoint stickCenter;
    CGFloat stickRingR;
    CGFloat stickKnobR;
    CGPoint dpadCenter;
    CGFloat dpadR;
    CGFloat dpadArmW;
    CGPoint zlCenter; CGFloat zlR;
    CGPoint lCenter;  CGFloat lR;
    CGPoint zrCenter; CGFloat zrR;
    CGPoint rCenter;  CGFloat rR;
    CGPoint l3Center; CGFloat l3R;
    CGPoint r3Center; CGFloat r3R;
    CGRect minusRect;
    CGRect plusRect;
    CGRect gearRect;
    BOOL showFull;         // YES when D-pad + L3/R3 are active
    BOOL hideControls;     // YES when physical controller is connected (keeps clean deck backdrop visible)
    BOOL showGear;         // YES to draw styled gear button
} DmDSSkinGeometry;

@interface DmDSSkin : NSObject
@property (nonatomic, copy, readonly) NSString *packID;
@property (nonatomic, readonly) CALayer *rootLayer;
@property (nonatomic, readonly) BOOL active;

// Initialize with an opaque pack identifier (e.g. runtime title ID). Renders a neutral hardware deck immediately
// and asynchronously downloads & caches any matching remote skin pack from the configured skin drive.
- (instancetype)initWithPackID:(NSString *)packID NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

// Attach rootLayer below existing wireframe controls in the gamepad view.
- (void)attachToLayer:(CALayer *)parentLayer;

// Activate/deactivate DS-mode skin and rebuild cached Retina deck + button sprites when geometry changes.
- (void)configureActive:(BOOL)active geometry:(DmDSSkinGeometry)geometry scale:(CGFloat)scale;

// Fast per-input visual refresh: swaps pre-rendered sprite CGImages and moves the dynamic stick well + knob (no CG redraws).
- (void)updateButtons:(uint64_t)buttons
    stickCenterOffset:(CGPoint)stickCenterOffset
          stickOffset:(CGPoint)stickOffset
            stickHeld:(BOOL)stickHeld
           gearActive:(BOOL)gearActive;
@end

NS_ASSUME_NONNULL_END
