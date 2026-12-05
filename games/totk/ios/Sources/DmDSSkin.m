// Bespoke iPhone Duo DS-mode controller deck renderer.
// Renders static deck artwork + recessed wells once per layout resize into a native-scale CGImage,
// and pre-renders idle/pressed button sprites so input updates only swap layer.contents (<0.05 ms).
#import "DmDSSkin.h"
#import <CoreText/CoreText.h>
#include <math.h>
#include <string.h>

typedef struct {
    CGFloat r, g, b, a;
} DmRGBA;

static inline DmRGBA rgba(uint32_t hex, CGFloat a) {
    return (DmRGBA){ ((hex >> 16) & 0xFF) / 255.0, ((hex >> 8) & 0xFF) / 255.0, (hex & 0xFF) / 255.0, a };
}
static inline UIColor *uiColor(DmRGBA c) {
    return [UIColor colorWithRed:c.r green:c.g blue:c.b alpha:c.a];
}

typedef struct {
    DmRGBA wellDark, wellRim;
    DmRGBA capTop, capMid, capBot;
    DmRGBA capPressedTop, capPressedBot;
    DmRGBA capBorder;
    DmRGBA labelA, labelB, labelX, labelY, labelDefault, labelPressed;
    BOOL usePressedLabelColor;
    BOOL hasFaceRings;
    DmRGBA ringA, ringB, ringX, ringY;
    BOOL hasFaceGlow;
    DmRGBA glowA, glowB, glowX, glowY;
    DmRGBA pressGlow;
    DmRGBA dpadTop, dpadBot, dpadArrowIdle, dpadArrowOn;
    DmRGBA stickWellTop, stickWellBot, stickRing;
    DmRGBA knobTop, knobBot, knobAccent;
    DmRGBA pillTop, pillBot, pillText;
    DmRGBA gearBg, gearFg;
    BOOL octagonalGate;
    BOOL compassTicks;
    int compassTickCount;
    DmRGBA compassTickColor;
    BOOL lightGlossCap;
} DmThemePalette;

static DmThemePalette themePalette(DmDSSkinTheme theme) {
    DmThemePalette p;
    memset(&p, 0, sizeof(p));
    switch (theme) {
        case DmDSSkinThemeOdyssey:
            p.wellDark = rgba(0x3E0307, 0.66);
            p.wellRim = rgba(0xFFD2D2, 0.34);
            p.capTop = rgba(0xFFFFFF, 1.0);
            p.capMid = rgba(0xF4F2ED, 1.0);
            p.capBot = rgba(0xDBD6CD, 1.0);
            p.capPressedTop = rgba(0xE5E1D8, 1.0);
            p.capPressedBot = rgba(0xC8C2B8, 1.0);
            p.capBorder = rgba(0xFFFFFF, 0.90);
            p.labelA = rgba(0xC8161D, 1.0);
            p.labelB = rgba(0xC68C00, 1.0);
            p.labelX = rgba(0x1D5FD1, 1.0);
            p.labelY = rgba(0x1A8D48, 1.0);
            p.labelDefault = rgba(0x33363F, 1.0);
            p.labelPressed = rgba(0x1C1E24, 1.0);
            p.pressGlow = rgba(0xFFFFFF, 0.38);
            p.dpadTop = rgba(0xF9F8F4, 1.0);
            p.dpadBot = rgba(0xDCD8CF, 1.0);
            p.dpadArrowIdle = rgba(0x000000, 0.20);
            p.dpadArrowOn = rgba(0xC8161D, 1.0);
            p.stickWellTop = rgba(0x331A1E, 1.0);
            p.stickWellBot = rgba(0x181519, 1.0);
            p.stickRing = rgba(0xFFD2D2, 0.32);
            p.knobTop = rgba(0x525763, 1.0);
            p.knobBot = rgba(0x24272F, 1.0);
            p.knobAccent = rgba(0xFFFFFF, 0.26);
            p.pillTop = rgba(0xF5F3ED, 1.0);
            p.pillBot = rgba(0xDAD5CC, 1.0);
            p.pillText = rgba(0x3A3D45, 1.0);
            p.gearBg = rgba(0xF4F2EC, 1.0);
            p.gearFg = rgba(0x4A4E58, 1.0);
            p.lightGlossCap = YES;
            break;

        case DmDSSkinThemeTotK:
            p.wellDark = rgba(0x08080C, 0.82);
            p.wellRim = rgba(0xDAB044, 0.58);
            p.capTop = rgba(0x3C3C48, 1.0);
            p.capMid = rgba(0x292933, 1.0);
            p.capBot = rgba(0x1A1A22, 1.0);
            p.capPressedTop = rgba(0x1E3C46, 1.0);
            p.capPressedBot = rgba(0x12272F, 1.0);
            p.capBorder = rgba(0xE0B442, 0.88);
            p.labelA = p.labelB = p.labelX = p.labelY = rgba(0xF5E2AA, 1.0);
            p.labelDefault = rgba(0xE8CF8A, 1.0);
            p.labelPressed = rgba(0x70F4FF, 1.0);
            p.usePressedLabelColor = YES;
            p.pressGlow = rgba(0x48E5FF, 0.75);
            p.dpadTop = rgba(0x3D3E4A, 1.0);
            p.dpadBot = rgba(0x1E1F28, 1.0);
            p.dpadArrowIdle = rgba(0xFFFFFF, 0.28);
            p.dpadArrowOn = rgba(0x64EEFF, 1.0);
            p.stickWellTop = rgba(0x1B1C24, 1.0);
            p.stickWellBot = rgba(0x0F1016, 1.0);
            p.stickRing = rgba(0xE0B442, 0.78);
            p.knobTop = rgba(0x4A4B58, 1.0);
            p.knobBot = rgba(0x20212A, 1.0);
            p.knobAccent = rgba(0xE0B442, 0.72);
            p.pillTop = rgba(0x353642, 1.0);
            p.pillBot = rgba(0x1C1D25, 1.0);
            p.pillText = rgba(0xEFE0A8, 1.0);
            p.gearBg = rgba(0x2B2C36, 1.0);
            p.gearFg = rgba(0x64EEFF, 1.0);
            p.compassTicks = YES;
            p.compassTickCount = 8;
            p.compassTickColor = rgba(0xE0B442, 0.50);
            break;

        case DmDSSkinThemeSmash:
            p.wellDark = rgba(0x06070A, 0.84);
            p.wellRim = rgba(0xFFFFFF, 0.22);
            p.capTop = rgba(0x3B404E, 1.0);
            p.capMid = rgba(0x262A34, 1.0);
            p.capBot = rgba(0x171A21, 1.0);
            p.capPressedTop = rgba(0x2E2327, 1.0);
            p.capPressedBot = rgba(0x181419, 1.0);
            p.capBorder = rgba(0xFFFFFF, 0.34);
            p.hasFaceRings = YES;
            p.ringA = rgba(0x30E39D, 1.0);
            p.ringB = rgba(0xFF4B3D, 1.0);
            p.ringX = rgba(0xC4CCD9, 1.0);
            p.ringY = rgba(0xC4CCD9, 1.0);
            p.labelA = rgba(0x66F5BE, 1.0);
            p.labelB = rgba(0xFF7568, 1.0);
            p.labelX = rgba(0xECF0F7, 1.0);
            p.labelY = rgba(0xECF0F7, 1.0);
            p.labelDefault = rgba(0xE0E5F0, 1.0);
            p.labelPressed = rgba(0xFFFFFF, 1.0);
            p.usePressedLabelColor = YES;
            p.pressGlow = rgba(0xFF522A, 0.72);
            p.dpadTop = rgba(0x3B404E, 1.0);
            p.dpadBot = rgba(0x1C1F27, 1.0);
            p.dpadArrowIdle = rgba(0xFFFFFF, 0.28);
            p.dpadArrowOn = rgba(0xFF5533, 1.0);
            p.stickWellTop = rgba(0x1A1D24, 1.0);
            p.stickWellBot = rgba(0x0B0D11, 1.0);
            p.stickRing = rgba(0xDCE4F0, 0.58);
            p.knobTop = rgba(0x525868, 1.0);
            p.knobBot = rgba(0x22262F, 1.0);
            p.knobAccent = rgba(0xFFFFFF, 0.35);
            p.pillTop = rgba(0x353A48, 1.0);
            p.pillBot = rgba(0x1B1F27, 1.0);
            p.pillText = rgba(0xE2E7F2, 1.0);
            p.gearBg = rgba(0x2C303B, 1.0);
            p.gearFg = rgba(0xF2F5FA, 1.0);
            p.octagonalGate = YES;
            break;

        case DmDSSkinThemeOoT:
        default:
            p.wellDark = rgba(0x050706, 0.88);
            p.wellRim = rgba(0xE8C66C, 0.68);
            p.capTop = rgba(0x2D3033, 1.0);
            p.capMid = rgba(0x1C1E21, 1.0);
            p.capBot = rgba(0x0E1012, 1.0);
            p.capPressedTop = rgba(0x24302B, 1.0);
            p.capPressedBot = rgba(0x101815, 1.0);
            p.capBorder = rgba(0xE8C66C, 0.90);
            p.hasFaceGlow = YES;
            p.glowA = rgba(0x42A8FF, 0.82);
            p.glowB = rgba(0x35E88A, 0.82);
            p.glowX = rgba(0xF2D06C, 0.82);
            p.glowY = rgba(0xF2D06C, 0.82);
            p.labelA = p.labelB = p.labelX = p.labelY = rgba(0xF5DA88, 1.0);
            p.labelDefault = rgba(0xE8C872, 1.0);
            p.labelPressed = rgba(0xFFF7D6, 1.0);
            p.usePressedLabelColor = YES;
            p.pressGlow = rgba(0xECCC76, 0.72);
            p.dpadTop = rgba(0xE2BE62, 1.0);
            p.dpadBot = rgba(0x987222, 1.0);
            p.dpadArrowIdle = rgba(0x372408, 0.48);
            p.dpadArrowOn = rgba(0xFFF6C8, 1.0);
            p.stickWellTop = rgba(0x1A1C1F, 1.0);
            p.stickWellBot = rgba(0x090B0C, 1.0);
            p.stickRing = rgba(0xE8C66C, 0.82);
            p.knobTop = rgba(0x45484E, 1.0);
            p.knobBot = rgba(0x1E2024, 1.0);
            p.knobAccent = rgba(0xEECE78, 0.78);
            p.pillTop = rgba(0x26292C, 1.0);
            p.pillBot = rgba(0x121416, 1.0);
            p.pillText = rgba(0xF0D27E, 1.0);
            p.gearBg = rgba(0x1F2225, 1.0);
            p.gearFg = rgba(0xF0D07A, 1.0);
            p.compassTicks = YES;
            p.compassTickCount = 16;
            p.compassTickColor = rgba(0xE8C66C, 0.55);
            break;
    }
    return p;
}

// ---- CoreGraphics Helpers ----
static void fillLinearGradient(CGContextRef ctx, CGPoint a, CGPoint b, const DmRGBA *colors, const CGFloat *locs, size_t n) {
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGFloat *comps = (CGFloat *)malloc(sizeof(CGFloat) * 4 * n);
    for (size_t i = 0; i < n; i++) {
        comps[i * 4 + 0] = colors[i].r;
        comps[i * 4 + 1] = colors[i].g;
        comps[i * 4 + 2] = colors[i].b;
        comps[i * 4 + 3] = colors[i].a;
    }
    CGGradientRef g = CGGradientCreateWithColorComponents(cs, comps, locs, n);
    CGContextDrawLinearGradient(ctx, g, a, b, kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
    CGGradientRelease(g);
    free(comps);
    CGColorSpaceRelease(cs);
}

static void fillRadialGradient(CGContextRef ctx, CGPoint c0, CGFloat r0, CGPoint c1, CGFloat r1, const DmRGBA *colors, const CGFloat *locs, size_t n) {
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGFloat *comps = (CGFloat *)malloc(sizeof(CGFloat) * 4 * n);
    for (size_t i = 0; i < n; i++) {
        comps[i * 4 + 0] = colors[i].r;
        comps[i * 4 + 1] = colors[i].g;
        comps[i * 4 + 2] = colors[i].b;
        comps[i * 4 + 3] = colors[i].a;
    }
    CGGradientRef g = CGGradientCreateWithColorComponents(cs, comps, locs, n);
    CGContextDrawRadialGradient(ctx, g, c0, r0, c1, r1, kCGGradientDrawsBeforeStartLocation | kCGGradientDrawsAfterEndLocation);
    CGGradientRelease(g);
    free(comps);
    CGColorSpaceRelease(cs);
}

static CGPathRef createDropPath(CGPoint c, CGFloat r, CGFloat tipAngle, CGFloat round) {
    CGFloat d = r * 1.45;
    CGFloat th = acos(r / d);
    CGPoint tip = CGPointMake(c.x + d * cos(tipAngle), c.y + d * sin(tipAngle));
    CGPoint p1 = CGPointMake(c.x + r * cos(tipAngle + th), c.y + r * sin(tipAngle + th));
    CGPoint p2 = CGPointMake(c.x + r * cos(tipAngle - th), c.y + r * sin(tipAngle - th));
    CGMutablePathRef p = CGPathCreateMutable();
    CGPathMoveToPoint(p, NULL, p2.x, p2.y);
    CGPathAddArcToPoint(p, NULL, tip.x, tip.y, p1.x, p1.y, round);
    CGPathAddArc(p, NULL, c.x, c.y, r, tipAngle + th, tipAngle - th + 2.0 * M_PI, false);
    CGPathCloseSubpath(p);
    return p;
}

static CGPathRef createDpadCrossPath(CGPoint c, CGFloat R, CGFloat armW, CGFloat rCorner) {
    CGFloat a = armW, b = R;
    const CGPoint pts[12] = {
        {-a, -b}, {a, -b}, {a, -a}, {b, -a}, {b, a}, {a, a},
        {a, b}, {-a, b}, {-a, a}, {-b, a}, {-b, -a}, {-a, -a}
    };
    CGMutablePathRef p = CGPathCreateMutable();
    for (int i = 0; i < 12; i++) {
        CGPoint prev = pts[(i + 11) % 12];
        CGPoint curr = pts[i];
        CGPoint next = pts[(i + 1) % 12];
        BOOL isOuter = (fabs(curr.x) >= b - 0.01 || fabs(curr.y) >= b - 0.01);
        CGFloat rad = isOuter ? rCorner : rCorner * 0.45;
        if (i == 0) CGPathMoveToPoint(p, NULL, c.x + (prev.x + curr.x) * 0.5, c.y + (prev.y + curr.y) * 0.5);
        CGPathAddArcToPoint(p, NULL, c.x + curr.x, c.y + curr.y, c.x + next.x, c.y + next.y, rad);
    }
    CGPathCloseSubpath(p);
    return p;
}

static CGPathRef createOctagonPath(CGPoint c, CGFloat R) {
    CGMutablePathRef p = CGPathCreateMutable();
    for (int i = 0; i < 8; i++) {
        CGFloat a = (i * M_PI / 4.0) + (M_PI / 8.0);
        CGFloat x = c.x + cos(a) * R, y = c.y + sin(a) * R;
        if (i == 0) CGPathMoveToPoint(p, NULL, x, y);
        else CGPathAddLineToPoint(p, NULL, x, y);
    }
    CGPathCloseSubpath(p);
    return p;
}

static void drawCenteredText(NSString *text, CGPoint center, CGFloat fontSize, UIColor *color) {
    if (!text.length) return;
    UIFont *font = [UIFont systemFontOfSize:fontSize weight:UIFontWeightBold];
    NSDictionary *attrs = @{ NSFontAttributeName: font, NSForegroundColorAttributeName: color };
    CGSize sz = [text sizeWithAttributes:attrs];
    [text drawAtPoint:CGPointMake(center.x - sz.width * 0.5, center.y - sz.height * 0.5) withAttributes:attrs];
}

static void drawGearGlyph(CGContextRef ctx, CGPoint c, CGFloat r, UIColor *fg, UIColor *hole) {
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, c.x, c.y);
    CGContextSetFillColorWithColor(ctx, fg.CGColor);
    const int teeth = 8;
    CGFloat ro = r * 0.96, ri = r * 0.68;
    CGContextBeginPath(ctx);
    for (int i = 0; i < teeth; i++) {
        CGFloat a0 = ((CGFloat)i / teeth) * 2.0 * M_PI;
        CGFloat a1 = a0 + 0.20, a2 = a0 + 0.36, a3 = a0 + 0.56;
        if (i == 0) CGContextMoveToPoint(ctx, cos(a0) * ri, sin(a0) * ri);
        else CGContextAddLineToPoint(ctx, cos(a0) * ri, sin(a0) * ri);
        CGContextAddLineToPoint(ctx, cos(a1) * ro, sin(a1) * ro);
        CGContextAddLineToPoint(ctx, cos(a2) * ro, sin(a2) * ro);
        CGContextAddLineToPoint(ctx, cos(a3) * ri, sin(a3) * ri);
    }
    CGContextClosePath(ctx);
    CGContextFillPath(ctx);
    CGContextSetFillColorWithColor(ctx, hole.CGColor);
    CGContextFillEllipseInRect(ctx, CGRectMake(-r * 0.34, -r * 0.34, r * 0.68, r * 0.68));
    CGContextRestoreGState(ctx);
}

static UIImage *loadBundleImage(NSString *name) {
    NSString *path = [[NSBundle mainBundle] pathForResource:name.stringByDeletingPathExtension ofType:name.pathExtension];
    if (!path) path = [[NSBundle mainBundle] pathForResource:name.stringByDeletingPathExtension ofType:name.pathExtension inDirectory:@"ds_skin"];
    return path ? [UIImage imageWithContentsOfFile:path] : nil;
}

static void drawImageCover(UIImage *img, CGRect rect) {
    if (!img || img.size.width <= 0 || img.size.height <= 0) return;
    CGFloat ir = img.size.width / img.size.height;
    CGFloat tr = rect.size.width / rect.size.height;
    CGRect dst = rect;
    if (ir > tr) {
        CGFloat w = rect.size.height * ir;
        dst = CGRectMake(CGRectGetMidX(rect) - w * 0.5, rect.origin.y, w, rect.size.height);
    } else {
        CGFloat h = rect.size.width / ir;
        dst = CGRectMake(rect.origin.x, CGRectGetMidY(rect) - h * 0.5, rect.size.width, h);
    }
    [img drawInRect:dst];
}

static BOOL geomNearlyEqual(DmDSSkinGeometry a, DmDSSkinGeometry b) {
    return fabs(a.unit - b.unit) < 0.001 &&
           CGRectEqualToRect(a.deckRect, b.deckRect) &&
           CGRectEqualToRect(a.controlsRect, b.controlsRect) &&
           CGPointEqualToPoint(a.faceCenter, b.faceCenter) &&
           fabs(a.faceR - b.faceR) < 0.01 &&
           CGPointEqualToPoint(a.stickCenter, b.stickCenter) &&
           CGPointEqualToPoint(a.dpadCenter, b.dpadCenter) &&
           a.showFull == b.showFull &&
           a.hideControls == b.hideControls &&
           a.showGear == b.showGear;
}

// Button slot indices (0..11 = A..MINUS, 12 = GEAR)
enum { SKIN_BTN_COUNT = 13, SKIN_BTN_GEAR = 12 };

@implementation DmDSSkin {
    DmDSSkinTheme _theme;
    DmThemePalette _pal;
    DmDSSkinGeometry _geom;
    BOOL _hasGeom;
    CGFloat _scale;

    CALayer *_rootLayer;
    CALayer *_backdropLayer;
    CALayer *_controlsLayer;
    CALayer *_btnLayer[SKIN_BTN_COUNT];
    UIImage *_btnIdle[SKIN_BTN_COUNT];
    UIImage *_btnDown[SKIN_BTN_COUNT];

    CALayer *_dpadLayer;
    UIImage *_dpadImg[5]; // 0=neutral, 1=up, 2=right, 3=down, 4=left

    CAShapeLayer *_stickStemLayer;
    CALayer *_stickKnobLayer;
    UIImage *_stickKnobIdle;
    UIImage *_stickKnobHeld;

    // Cached official bundle artwork
    UIImage *_artOdysseyEarth;
    UIImage *_artOdysseyMoon;
    UIImage *_artTotkEye;
    UIImage *_artSmashSymbol;
    UIImage *_artSmashDockL;
    UIImage *_artSmashDockR;
    UIImage *_artOotTapestry;

    uint64_t _lastButtons;
    int _lastDpadState;
    BOOL _lastStickHeld;
    BOOL _lastGearActive;
    BOOL _stateInitialized;
}

- (instancetype)initWithTheme:(DmDSSkinTheme)theme {
    if ((self = [super init])) {
        _theme = theme;
        _pal = themePalette(theme);
        _rootLayer = [CALayer layer];
        _rootLayer.hidden = YES;

        _backdropLayer = [CALayer layer];
        [_rootLayer addSublayer:_backdropLayer];

        _controlsLayer = [CALayer layer];
        [_rootLayer addSublayer:_controlsLayer];

        // Stick stem + knob
        _stickStemLayer = [CAShapeLayer layer];
        _stickStemLayer.strokeColor = [UIColor colorWithWhite:0 alpha:0.52].CGColor;
        _stickStemLayer.lineCap = kCALineCapRound;
        _stickStemLayer.fillColor = nil;
        [_controlsLayer addSublayer:_stickStemLayer];

        _stickKnobLayer = [CALayer layer];
        [_controlsLayer addSublayer:_stickKnobLayer];

        // D-pad layer
        _dpadLayer = [CALayer layer];
        [_controlsLayer addSublayer:_dpadLayer];

        // 12 buttons + gear (gear sits in rootLayer so it remains visible even when physical controller hides controls!)
        for (int i = 0; i < SKIN_BTN_COUNT; i++) {
            _btnLayer[i] = [CALayer layer];
            if (i == SKIN_BTN_GEAR) [_rootLayer addSublayer:_btnLayer[i]];
            else [_controlsLayer addSublayer:_btnLayer[i]];
        }

        // Load official artwork bundled for this game
        if (theme == DmDSSkinThemeOdyssey) {
            _artOdysseyEarth = loadBundleImage(@"ds_odyssey_earth.png");
            _artOdysseyMoon = loadBundleImage(@"ds_odyssey_moon.png");
        } else if (theme == DmDSSkinThemeTotK) {
            _artTotkEye = loadBundleImage(@"ds_totk_eye.png");
        } else if (theme == DmDSSkinThemeSmash) {
            _artSmashSymbol = loadBundleImage(@"ds_smash_symbol.png");
            _artSmashDockL = loadBundleImage(@"ds_smash_dock_left.png");
            _artSmashDockR = loadBundleImage(@"ds_smash_dock_right.png");
        } else if (theme == DmDSSkinThemeOoT) {
            _artOotTapestry = loadBundleImage(@"ds_oot_tapestry.jpg");
        }
    }
    return self;
}

- (void)attachToLayer:(CALayer *)parentLayer {
    if (_rootLayer.superlayer != parentLayer) {
        [parentLayer insertSublayer:_rootLayer atIndex:0];
    }
}

- (CGPoint)facePoint:(int)b {
    CGPoint c = _geom.faceCenter;
    CGFloat g = _geom.faceGap;
    switch (b) {
        case DM_DS_BIT_A: return CGPointMake(c.x + g, c.y);
        case DM_DS_BIT_B: return CGPointMake(c.x, c.y + g);
        case DM_DS_BIT_X: return CGPointMake(c.x, c.y - g);
        default:          return CGPointMake(c.x - g, c.y);
    }
}

- (void)configureActive:(BOOL)active geometry:(DmDSSkinGeometry)geometry scale:(CGFloat)scale {
    if (!(scale > 0)) scale = 3.0;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _active = active;
    _rootLayer.hidden = !active;
    if (!active || CGRectIsEmpty(geometry.deckRect) || geometry.unit <= 0) {
        [CATransaction commit];
        return;
    }

    BOOL changed = !_hasGeom || !geomNearlyEqual(_geom, geometry) || fabs(_scale - scale) > 0.01;
    _geom = geometry;
    _scale = scale;
    _hasGeom = YES;

    if (changed) {
        [self rebuildAllAssets];
        _stateInitialized = NO;
    }
    _controlsLayer.hidden = _geom.hideControls;
    _btnLayer[SKIN_BTN_GEAR].hidden = !_geom.showGear;
    [CATransaction commit];
}

// ---- Pre-render static backdrop (deck artwork + edge seam + static button wells + stick dish) ----
- (UIImage *)renderBackdropImage {
    CGRect deck = _geom.deckRect;
    CGRect ctrl = _geom.controlsRect;
    CGFloat w = deck.size.width, h = deck.size.height;
    CGFloat u = _geom.unit;
    CGFloat ox = deck.origin.x, oy = deck.origin.y;
    CGFloat cx = w * 0.5;
    // Open center hero Y in deck-local coordinates
    CGFloat heroY = (ctrl.origin.y - oy) + ctrl.size.height * 0.37;
    CGFloat ctrlTopLocal = ctrl.origin.y - oy;

    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = _scale;
    fmt.opaque = YES;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(w, h) format:fmt];

    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *rc) {
        CGContextRef ctx = rc.CGContext;
        CGRect full = CGRectMake(0, 0, w, h);

        // 1. Theme background + official artwork
        if (_theme == DmDSSkinThemeOdyssey) {
            const DmRGBA cols[4] = { rgba(0xD81822, 1), rgba(0xC4121B, 1), rgba(0xA00C13, 1), rgba(0x7C080E, 1) };
            const CGFloat locs[4] = { 0.0, 0.32, 0.76, 1.0 };
            fillLinearGradient(ctx, CGPointMake(0, 0), CGPointMake(0, h), cols, locs, 4);

            // Clear-coat curved gloss reflection
            CGContextSaveGState(ctx);
            CGContextMoveToPoint(ctx, 0, 0);
            CGContextAddLineToPoint(ctx, w, 0);
            CGContextAddLineToPoint(ctx, w, h * 0.42);
            CGContextAddQuadCurveToPoint(ctx, cx, h * 0.58, 0, h * 0.38);
            CGContextClosePath(ctx);
            CGContextClip(ctx);
            const DmRGBA gCols[4] = { rgba(0xFFFFFF, 0.26), rgba(0xFFFFFF, 0.10), rgba(0xFFFFFF, 0.025), rgba(0xFFFFFF, 0.0) };
            const CGFloat gLocs[4] = { 0.0, 0.18, 0.72, 1.0 };
            fillLinearGradient(ctx, CGPointMake(0, 0), CGPointMake(0, h * 0.56), gCols, gLocs, 4);
            CGContextRestoreGState(ctx);

            // Official Mario Wiki Earth Globe (soft-light under clear-coat) + twin Power Moons (no Cappy)
            if (_artOdysseyEarth) {
                CGFloat es = 192.0 * u;
                [_artOdysseyEarth drawInRect:CGRectMake(cx - es * 0.5, heroY + 8.0 * u - es * 0.5, es, es)
                                   blendMode:kCGBlendModeSoftLight alpha:0.52];
            }
            if (_artOdysseyMoon) {
                CGFloat ms = 30.0 * u;
                [_artOdysseyMoon drawInRect:CGRectMake(cx - 154.0 * u, heroY - 10.0 * u, ms, ms)
                                  blendMode:kCGBlendModeNormal alpha:0.22];
                [_artOdysseyMoon drawInRect:CGRectMake(cx + 124.0 * u, heroY - 10.0 * u, ms, ms)
                                  blendMode:kCGBlendModeNormal alpha:0.22];
            }

            // Speaker micro-dots flanking top-center pill cluster
            CGFloat sxList[2] = { cx - 146.0 * u, cx + 118.0 * u };
            for (int si = 0; si < 2; si++) {
                for (int r = 0; r < 2; r++) {
                    for (int c = 0; c < 4; c++) {
                        CGFloat dx = sxList[si] + c * 8.0 * u;
                        CGFloat dy = ctrlTopLocal + (19.0 + r * 8.0) * u;
                        CGContextSetFillColorWithColor(ctx, uiColor(rgba(0x370306, 0.52)).CGColor);
                        CGContextFillEllipseInRect(ctx, CGRectMake(dx - 1.8 * u, dy - 1.8 * u, 3.6 * u, 3.6 * u));
                        CGContextSetFillColorWithColor(ctx, uiColor(rgba(0xFFBEBE, 0.22)).CGColor);
                        CGContextFillEllipseInRect(ctx, CGRectMake(dx - 1.4 * u, dy + 1.0 * u - 1.4 * u, 2.8 * u, 2.8 * u));
                    }
                }
            }

        } else if (_theme == DmDSSkinThemeTotK) {
            // Clean Purah Pad charcoal-slate deck (no busy left/right grip bars)
            const DmRGBA cols[3] = { rgba(0x3C3A45, 1), rgba(0x34323C, 1), rgba(0x26252E, 1) };
            const CGFloat locs[3] = { 0.0, 0.5, 1.0 };
            fillLinearGradient(ctx, CGPointMake(0, 0), CGPointMake(0, h), cols, locs, 3);

            const DmRGBA vCols[3] = { rgba(0x48E5FF, 0.06), rgba(0x121218, 0.08), rgba(0x0A0A10, 0.44) };
            const CGFloat vLocs[3] = { 0.0, 0.65, 1.0 };
            fillRadialGradient(ctx, CGPointMake(cx, heroY + 12.0 * u), 24.0 * u,
                               CGPointMake(cx, h * 0.5), MAX(w, h) * 0.64, vCols, vLocs, 3);

            if (_artTotkEye) {
                CGFloat ew = 204.0 * u;
                CGFloat eh = ew * (_artTotkEye.size.height / MAX(1.0, _artTotkEye.size.width));
                CGPoint ec = CGPointMake(cx, heroY + 10.0 * u);
                const DmRGBA gCols[3] = { rgba(0x48E5FF, 0.32), rgba(0x48E5FF, 0.09), rgba(0x48E5FF, 0.0) };
                const CGFloat gLocs[3] = { 0.0, 0.55, 1.0 };
                fillRadialGradient(ctx, ec, 8.0 * u, ec, 148.0 * u, gCols, gLocs, 3);

                CGContextSaveGState(ctx);
                CGContextSetShadowWithColor(ctx, CGSizeZero, 16.0 * u, uiColor(rgba(0x40E0FF, 0.88)).CGColor);
                [_artTotkEye drawInRect:CGRectMake(ec.x - ew * 0.5, ec.y - eh * 0.5, ew, eh)
                              blendMode:kCGBlendModeNormal alpha:0.94];
                CGContextRestoreGState(ctx);
            }

        } else if (_theme == DmDSSkinThemeSmash) {
            // Smoked Pro Controller charcoal + feathered Original-8 fighter flanks + ONE bold official Smash Ball
            const DmRGBA cols[3] = { rgba(0x2B2F3A, 1), rgba(0x20232C, 1), rgba(0x14171E, 1) };
            const CGFloat locs[3] = { 0.0, 0.48, 1.0 };
            fillLinearGradient(ctx, CGPointMake(0, 0), CGPointMake(0, h), cols, locs, 3);

            if (_artSmashDockL) {
                [_artSmashDockL drawInRect:CGRectMake(0, 0, w * 0.35, h) blendMode:kCGBlendModeNormal alpha:0.22];
            }
            if (_artSmashDockR) {
                [_artSmashDockR drawInRect:CGRectMake(w * 0.65, 0, w * 0.35, h) blendMode:kCGBlendModeNormal alpha:0.22];
            }

            const DmRGBA vCols[2] = { rgba(0x14161C, 0.06), rgba(0x0A0C10, 0.52) };
            const CGFloat vLocs[2] = { 0.0, 1.0 };
            fillRadialGradient(ctx, CGPointMake(cx, heroY + 20.0 * u), 40.0 * u,
                               CGPointMake(cx, h * 0.5), MAX(w, h) * 0.64, vCols, vLocs, 2);

            if (_artSmashSymbol) {
                CGFloat s = MIN(w, h) * 0.72;
                CGPoint sc = CGPointMake(cx + 8.0 * u, ctrlTopLocal + ctrl.size.height * 0.44);
                CGContextSaveGState(ctx);
                CGContextSetShadowWithColor(ctx, CGSizeZero, 16.0 * u, uiColor(rgba(0x000000, 0.38)).CGColor);
                [_artSmashSymbol drawInRect:CGRectMake(sc.x - s * 0.5, sc.y - s * 0.5, s, s)
                                  blendMode:kCGBlendModeNormal alpha:0.28];
                CGContextRestoreGState(ctx);
            }

        } else {
            // Ocarina of Time: pure edge-to-edge Switch 2 Remake woven Hyrule Tapestry (no gold perimeter outline)
            CGContextSetFillColorWithColor(ctx, uiColor(rgba(0x12211B, 1.0)).CGColor);
            CGContextFillRect(ctx, full);
            if (_artOotTapestry) {
                drawImageCover(_artOotTapestry, full);
            }
            const DmRGBA vCols[3] = { rgba(0x0A100C, 0.04), rgba(0x0A100C, 0.28), rgba(0x060B08, 0.68) };
            const CGFloat vLocs[3] = { 0.0, 0.62, 1.0 };
            fillRadialGradient(ctx, CGPointMake(cx, heroY + 24.0 * u), 95.0 * u,
                               CGPointMake(cx, h * 0.5), MAX(w, h) * 0.65, vCols, vLocs, 3);
        }

        // 2. Clean 1px seam + subtle 10pt cast shadow directly beneath the top game viewport (no middle hinge bar!)
        const DmRGBA castCols[2] = { rgba(0x000000, 0.42), rgba(0x000000, 0.0) };
        const CGFloat castLocs[2] = { 0.0, 1.0 };
        fillLinearGradient(ctx, CGPointMake(0, 0), CGPointMake(0, 10.0), castCols, castLocs, 2);
        CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:0 alpha:0.65].CGColor);
        CGContextFillRect(ctx, CGRectMake(0, 0, w, 1.0));

        // 3. Static gear well
        if (_geom.showGear) {
            CGPoint gc = CGPointMake(CGRectGetMidX(_geom.gearRect) - ox, CGRectGetMidY(_geom.gearRect) - oy);
            CGFloat gr = 17.0 * u;
            CGContextSetFillColorWithColor(ctx, uiColor(_pal.wellDark).CGColor);
            CGContextFillEllipseInRect(ctx, CGRectMake(gc.x - gr - 2.5, gc.y + 1.0 - gr - 2.5, (gr + 2.5) * 2, (gr + 2.5) * 2));
        }

        if (_geom.hideControls) return;

        // 4. Recessed circular wells for ABXY & L3/R3
        void (^drawCircleWell)(CGPoint, CGFloat) = ^(CGPoint pt, CGFloat r) {
            CGPoint p = CGPointMake(pt.x - ox, pt.y - oy);
            CGFloat wr = r + 3.2;
            CGContextSetFillColorWithColor(ctx, uiColor(_pal.wellDark).CGColor);
            CGContextFillEllipseInRect(ctx, CGRectMake(p.x - wr, p.y + 1.5 - wr, wr * 2, wr * 2));
            CGContextSetStrokeColorWithColor(ctx, uiColor(_pal.wellRim).CGColor);
            CGContextSetLineWidth(ctx, 1.1);
            CGContextBeginPath(ctx);
            CGContextAddArc(ctx, p.x, p.y + 0.5, wr, 0.15 * M_PI, 0.85 * M_PI, false);
            CGContextStrokePath(ctx);
        };

        for (int b = DM_DS_BIT_A; b <= DM_DS_BIT_Y; b++) {
            drawCircleWell([self facePoint:b], _geom.faceR);
        }
        if (_geom.showFull) {
            drawCircleWell(_geom.l3Center, _geom.l3R);
            drawCircleWell(_geom.r3Center, _geom.r3R);
        }

        // 5. Recessed teardrop wells for ZL / L / ZR / R
        const struct { CGPoint c; CGFloat r; CGFloat ang; } drops[4] = {
            { _geom.zlCenter, _geom.zlR, -3.0 * M_PI_4 },
            { _geom.lCenter,  _geom.lR,  -3.0 * M_PI_4 },
            { _geom.zrCenter, _geom.zrR, -M_PI_4 },
            { _geom.rCenter,  _geom.rR,  -M_PI_4 },
        };
        for (int i = 0; i < 4; i++) {
            CGPoint p = CGPointMake(drops[i].c.x - ox, drops[i].c.y - oy + 1.5);
            CGPathRef dp = createDropPath(p, drops[i].r + 3.0, drops[i].ang, 5.0 * u);
            CGContextSetFillColorWithColor(ctx, uiColor(_pal.wellDark).CGColor);
            CGContextAddPath(ctx, dp);
            CGContextFillPath(ctx);
            CGPathRelease(dp);
        }

        // 6. Recessed pill wells for − / +
        CGRect pills[2] = { _geom.minusRect, _geom.plusRect };
        for (int i = 0; i < 2; i++) {
            CGRect r = CGRectOffset(pills[i], -ox, -oy);
            CGRect wr = CGRectMake(r.origin.x - 2.5, r.origin.y - 1.5, r.size.width + 5.0, r.size.height + 4.0);
            CGPathRef rp = CGPathCreateWithRoundedRect(wr, wr.size.height * 0.5, wr.size.height * 0.5, NULL);
            CGContextSetFillColorWithColor(ctx, uiColor(_pal.wellDark).CGColor);
            CGContextAddPath(ctx, rp);
            CGContextFillPath(ctx);
            CGPathRelease(rp);
        }

        // 7. Tight cross-shaped D-pad cutout well (NO circular outline!)
        if (_geom.showFull) {
            CGPoint dp = CGPointMake(_geom.dpadCenter.x - ox, _geom.dpadCenter.y - oy + 1.2);
            CGPathRef wp = createDpadCrossPath(dp, _geom.dpadR + 3.2, _geom.dpadArmW * 0.96 + 3.2, 7.5 * u);
            CGContextSetFillColorWithColor(ctx, uiColor(_pal.wellDark).CGColor);
            CGContextAddPath(ctx, wp);
            CGContextFillPath(ctx);
            CGPathRelease(wp);
        }

        // 8. Left stick concave dish (octagonal gate on Smash, compass ticks on TotK/OoT)
        CGPoint sc = CGPointMake(_geom.stickCenter.x - ox, _geom.stickCenter.y - oy);
        CGFloat sr = _geom.stickRingR;
        const DmRGBA dishCols[3] = { _pal.stickWellBot, _pal.stickWellTop, rgba(0x000000, 0.68) };
        const CGFloat dishLocs[3] = { 0.0, 0.78, 1.0 };

        CGContextSaveGState(ctx);
        if (_pal.octagonalGate) {
            CGPathRef oct = createOctagonPath(sc, sr);
            CGContextAddPath(ctx, oct);
            CGContextClip(ctx);
            fillRadialGradient(ctx, CGPointMake(sc.x, sc.y + 6.0), sr * 0.15, sc, sr, dishCols, dishLocs, 3);
            CGContextRestoreGState(ctx);

            CGContextSetStrokeColorWithColor(ctx, uiColor(_pal.stickRing).CGColor);
            CGContextSetLineWidth(ctx, 2.2);
            CGContextAddPath(ctx, oct);
            CGContextStrokePath(ctx);
            CGPathRelease(oct);

            CGPathRef octIn = createOctagonPath(sc, sr - 5.0);
            CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:1 alpha:0.12].CGColor);
            CGContextSetLineWidth(ctx, 1.0);
            CGContextAddPath(ctx, octIn);
            CGContextStrokePath(ctx);
            CGPathRelease(octIn);
        } else {
            CGContextAddEllipseInRect(ctx, CGRectMake(sc.x - sr, sc.y - sr, sr * 2, sr * 2));
            CGContextClip(ctx);
            fillRadialGradient(ctx, CGPointMake(sc.x, sc.y + 6.0), sr * 0.15, sc, sr, dishCols, dishLocs, 3);
            CGContextRestoreGState(ctx);

            CGContextSetStrokeColorWithColor(ctx, uiColor(_pal.stickRing).CGColor);
            CGContextSetLineWidth(ctx, 1.9);
            CGContextStrokeEllipseInRect(ctx, CGRectMake(sc.x - sr, sc.y - sr, sr * 2, sr * 2));

            if (_pal.compassTicks && _pal.compassTickCount > 0) {
                CGContextSetStrokeColorWithColor(ctx, uiColor(_pal.compassTickColor).CGColor);
                CGContextSetLineWidth(ctx, 1.3);
                for (int i = 0; i < _pal.compassTickCount; i++) {
                    CGFloat a = (i * 2.0 * M_PI) / _pal.compassTickCount;
                    CGFloat len = (i % 2 == 0) ? 7.5 : 4.0;
                    CGContextMoveToPoint(ctx, sc.x + cos(a) * (sr - len - 2.0), sc.y + sin(a) * (sr - len - 2.0));
                    CGContextAddLineToPoint(ctx, sc.x + cos(a) * (sr - 2.0), sc.y + sin(a) * (sr - 2.0));
                }
                CGContextStrokePath(ctx);
            }
        }
    }];
}

// ---- Pre-render individual physical button sprites ----
- (UIImage *)renderCircleButton:(int)bit radius:(CGFloat)r label:(NSString *)labelText fontSize:(CGFloat)fs down:(BOOL)down {
    CGFloat pad = 14.0;
    CGSize sz = CGSizeMake((r + pad) * 2.0, (r + pad) * 2.0);
    CGPoint c = CGPointMake(sz.width * 0.5, sz.height * 0.5);
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = _scale;
    fmt.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:sz format:fmt];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *rc) {
        CGContextRef ctx = rc.CGContext;
        if (down) {
            DmRGBA gc = _pal.pressGlow;
            if (_pal.hasFaceGlow) {
                if (bit == DM_DS_BIT_A) gc = _pal.glowA;
                else if (bit == DM_DS_BIT_B) gc = _pal.glowB;
                else if (bit == DM_DS_BIT_X) gc = _pal.glowX;
                else if (bit == DM_DS_BIT_Y) gc = _pal.glowY;
            }
            DmRGBA cols[2] = { gc, (DmRGBA){gc.r, gc.g, gc.b, 0} };
            CGFloat locs[2] = { 0.0, 1.0 };
            fillRadialGradient(ctx, c, r * 0.4, c, r + 11.0, cols, locs, 2);
        }

        CGFloat dy = down ? 1.8 : 0.0;
        CGPoint cc = CGPointMake(c.x, c.y + dy);

        // Elevation shadow + domed gradient fill
        CGContextSaveGState(ctx);
        CGContextSetShadowWithColor(ctx, CGSizeMake(0, down ? 1.0 : 4.5), down ? 2.0 : 7.0, [UIColor colorWithWhite:0 alpha:0.58].CGColor);
        CGContextSetFillColorWithColor(ctx, uiColor(down ? _pal.capPressedTop : _pal.capMid).CGColor);
        CGContextFillEllipseInRect(ctx, CGRectMake(cc.x - r, cc.y - r, r * 2, r * 2));
        CGContextRestoreGState(ctx);

        CGContextSaveGState(ctx);
        CGContextAddEllipseInRect(ctx, CGRectMake(cc.x - r, cc.y - r, r * 2, r * 2));
        CGContextClip(ctx);
        if (down) {
            DmRGBA cols[2] = { _pal.capPressedTop, _pal.capPressedBot };
            CGFloat locs[2] = { 0.0, 1.0 };
            fillLinearGradient(ctx, CGPointMake(cc.x, cc.y - r), CGPointMake(cc.x, cc.y + r), cols, locs, 2);
        } else {
            DmRGBA cols[3] = { _pal.capTop, _pal.capMid, _pal.capBot };
            CGFloat locs[3] = { 0.0, 0.55, 1.0 };
            fillLinearGradient(ctx, CGPointMake(cc.x, cc.y - r), CGPointMake(cc.x, cc.y + r), cols, locs, 3);
        }
        // Top specular crescent
        CGContextSaveGState(ctx);
        CGRect spRect = CGRectMake(cc.x - r * 0.72, cc.y - r * 0.34 - r * 0.42, r * 1.44, r * 0.84);
        CGContextAddEllipseInRect(ctx, spRect);
        CGContextClip(ctx);
        DmRGBA sCols[2] = { rgba(0xFFFFFF, _pal.lightGlossCap ? 0.88 : 0.28), rgba(0xFFFFFF, 0.0) };
        CGFloat sLocs[2] = { 0.0, 1.0 };
        fillLinearGradient(ctx, CGPointMake(cc.x, cc.y - r), CGPointMake(cc.x, cc.y), sCols, sLocs, 2);
        CGContextRestoreGState(ctx);
        CGContextRestoreGState(ctx);

        // Bezel ring (or Smash GameCube-nod face collar)
        DmRGBA stroke = _pal.capBorder;
        CGFloat lw = 1.3;
        if (_pal.hasFaceRings && bit >= DM_DS_BIT_A && bit <= DM_DS_BIT_Y) {
            stroke = (bit == DM_DS_BIT_A) ? _pal.ringA : (bit == DM_DS_BIT_B) ? _pal.ringB : (bit == DM_DS_BIT_X) ? _pal.ringX : _pal.ringY;
            lw = 2.2;
        }
        CGContextSetStrokeColorWithColor(ctx, uiColor(stroke).CGColor);
        CGContextSetLineWidth(ctx, lw);
        CGContextStrokeEllipseInRect(ctx, CGRectMake(cc.x - (r - 0.8), cc.y - (r - 0.8), (r - 0.8) * 2, (r - 0.8) * 2));

        // Legend
        DmRGBA fg = _pal.labelDefault;
        if (down && _pal.usePressedLabelColor) fg = _pal.labelPressed;
        else if (bit == DM_DS_BIT_A) fg = _pal.labelA;
        else if (bit == DM_DS_BIT_B) fg = _pal.labelB;
        else if (bit == DM_DS_BIT_X) fg = _pal.labelX;
        else if (bit == DM_DS_BIT_Y) fg = _pal.labelY;
        drawCenteredText(labelText, CGPointMake(cc.x, cc.y + 0.5), fs, uiColor(fg));
    }];
}

- (UIImage *)renderDropButton:(CGFloat)r right:(BOOL)right label:(NSString *)labelText fontSize:(CGFloat)fs down:(BOOL)down {
    CGFloat u = _geom.unit;
    CGFloat pad = r * 0.65 + 12.0;
    CGSize sz = CGSizeMake((r + pad) * 2.0, (r + pad) * 2.0);
    CGPoint c = CGPointMake(sz.width * 0.5, sz.height * 0.5);
    CGFloat angle = right ? -M_PI_4 : -3.0 * M_PI_4;
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = _scale;
    fmt.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:sz format:fmt];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *rc) {
        CGContextRef ctx = rc.CGContext;
        if (down) {
            DmRGBA gc = _pal.pressGlow;
            DmRGBA cols[2] = { gc, (DmRGBA){gc.r, gc.g, gc.b, 0} };
            CGFloat locs[2] = { 0.0, 1.0 };
            fillRadialGradient(ctx, c, r * 0.2, c, r + 12.0, cols, locs, 2);
        }
        CGFloat dy = down ? 1.8 : 0.0;
        CGPoint cc = CGPointMake(c.x, c.y + dy);
        CGPathRef dp = createDropPath(cc, r, angle, 4.0 * u);

        CGContextSaveGState(ctx);
        CGContextSetShadowWithColor(ctx, CGSizeMake(0, down ? 1.0 : 3.5), down ? 2.0 : 6.0, [UIColor colorWithWhite:0 alpha:0.52].CGColor);
        CGContextSetFillColorWithColor(ctx, uiColor(down ? _pal.capPressedTop : _pal.capMid).CGColor);
        CGContextAddPath(ctx, dp);
        CGContextFillPath(ctx);
        CGContextRestoreGState(ctx);

        CGContextSaveGState(ctx);
        CGContextAddPath(ctx, dp);
        CGContextClip(ctx);
        if (down) {
            DmRGBA cols[2] = { _pal.capPressedTop, _pal.capPressedBot };
            CGFloat locs[2] = { 0.0, 1.0 };
            fillLinearGradient(ctx, CGPointMake(cc.x, cc.y - r), CGPointMake(cc.x, cc.y + r), cols, locs, 2);
        } else {
            DmRGBA cols[3] = { _pal.capTop, _pal.capMid, _pal.capBot };
            CGFloat locs[3] = { 0.0, 0.55, 1.0 };
            fillLinearGradient(ctx, CGPointMake(cc.x, cc.y - r), CGPointMake(cc.x, cc.y + r), cols, locs, 3);
        }
        CGContextSetFillColorWithColor(ctx, [UIColor colorWithWhite:1 alpha:_pal.lightGlossCap ? 0.52 : 0.16].CGColor);
        CGContextFillEllipseInRect(ctx, CGRectMake(cc.x - r * 0.56, cc.y - r * 0.32 - r * 0.28, r * 1.12, r * 0.56));
        CGContextRestoreGState(ctx);

        CGContextSetStrokeColorWithColor(ctx, uiColor(_pal.capBorder).CGColor);
        CGContextSetLineWidth(ctx, 1.25);
        CGContextAddPath(ctx, dp);
        CGContextStrokePath(ctx);
        CGPathRelease(dp);

        DmRGBA fg = (down && _pal.usePressedLabelColor) ? _pal.labelPressed : _pal.labelDefault;
        drawCenteredText(labelText, CGPointMake(cc.x, cc.y + 0.5), fs, uiColor(fg));
    }];
}

- (UIImage *)renderPillButton:(CGSize)pillSz label:(NSString *)labelText fontSize:(CGFloat)fs down:(BOOL)down {
    CGFloat pad = 10.0;
    CGSize sz = CGSizeMake(pillSz.width + pad * 2.0, pillSz.height + pad * 2.0);
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = _scale;
    fmt.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:sz format:fmt];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *rc) {
        CGContextRef ctx = rc.CGContext;
        CGFloat dy = down ? 1.2 : 0.0;
        CGRect r = CGRectMake(pad, pad + dy, pillSz.width, pillSz.height);
        CGPathRef rp = CGPathCreateWithRoundedRect(r, r.size.height * 0.5, r.size.height * 0.5, NULL);

        CGContextSaveGState(ctx);
        CGContextSetShadowWithColor(ctx, CGSizeMake(0, down ? 0.5 : 2.5), down ? 1.5 : 4.0, [UIColor colorWithWhite:0 alpha:0.48].CGColor);
        CGContextSetFillColorWithColor(ctx, uiColor(down ? _pal.capPressedTop : _pal.pillTop).CGColor);
        CGContextAddPath(ctx, rp);
        CGContextFillPath(ctx);
        CGContextRestoreGState(ctx);

        CGContextSaveGState(ctx);
        CGContextAddPath(ctx, rp);
        CGContextClip(ctx);
        DmRGBA cols[2] = { down ? _pal.capPressedTop : _pal.pillTop, down ? _pal.capPressedBot : _pal.pillBot };
        CGFloat locs[2] = { 0.0, 1.0 };
        fillLinearGradient(ctx, CGPointMake(0, r.origin.y), CGPointMake(0, CGRectGetMaxY(r)), cols, locs, 2);
        CGContextRestoreGState(ctx);

        CGContextSetStrokeColorWithColor(ctx, uiColor(_pal.capBorder).CGColor);
        CGContextSetLineWidth(ctx, 1.15);
        CGContextAddPath(ctx, rp);
        CGContextStrokePath(ctx);
        CGPathRelease(rp);

        DmRGBA fg = (down && _pal.usePressedLabelColor) ? _pal.labelPressed : _pal.pillText;
        drawCenteredText(labelText, CGPointMake(CGRectGetMidX(r), CGRectGetMidY(r)), fs, uiColor(fg));
    }];
}

- (UIImage *)renderGearButton:(CGFloat)r down:(BOOL)down {
    CGFloat pad = 8.0;
    CGSize sz = CGSizeMake((r + pad) * 2.0, (r + pad) * 2.0);
    CGPoint c = CGPointMake(sz.width * 0.5, sz.height * 0.5);
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = _scale;
    fmt.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:sz format:fmt];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *rc) {
        CGContextRef ctx = rc.CGContext;
        CGFloat dy = down ? 1.2 : 0.0;
        CGPoint cc = CGPointMake(c.x, c.y + dy);
        CGContextSetFillColorWithColor(ctx, uiColor(down ? _pal.capPressedTop : _pal.gearBg).CGColor);
        CGContextFillEllipseInRect(ctx, CGRectMake(cc.x - r, cc.y - r, r * 2, r * 2));
        CGContextSetStrokeColorWithColor(ctx, uiColor(_pal.capBorder).CGColor);
        CGContextSetLineWidth(ctx, 1.2);
        CGContextStrokeEllipseInRect(ctx, CGRectMake(cc.x - r, cc.y - r, r * 2, r * 2));
        drawGearGlyph(ctx, cc, r * 0.56, uiColor(_pal.gearFg), uiColor(down ? _pal.capPressedTop : _pal.gearBg));
    }];
}

- (UIImage *)renderDpadState:(int)dirState {
    // dirState: 0=neutral, 1=up, 2=right, 3=down, 4=left
    CGFloat R = _geom.dpadR, armW = _geom.dpadArmW, u = _geom.unit;
    CGFloat pad = 12.0;
    CGSize sz = CGSizeMake((R + pad) * 2.0, (R + pad) * 2.0);
    CGPoint c = CGPointMake(sz.width * 0.5, sz.height * 0.5);
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = _scale;
    fmt.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:sz format:fmt];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *rc) {
        CGContextRef ctx = rc.CGContext;
        CGFloat ox = (dirState == 2) ? 1.5 : (dirState == 4) ? -1.5 : 0.0;
        CGFloat oy = (dirState == 3) ? 1.5 : (dirState == 1) ? -1.5 : 0.0;
        CGPoint cc = CGPointMake(c.x + ox, c.y + oy);
        CGPathRef cp = createDpadCrossPath(cc, R, armW * 0.96, 6.0 * u);

        // Contact shadow
        CGContextSaveGState(ctx);
        CGContextSetShadowWithColor(ctx, CGSizeMake(0, 3.2), 5.0, [UIColor colorWithWhite:0 alpha:0.52].CGColor);
        CGContextSetFillColorWithColor(ctx, uiColor(_pal.dpadTop).CGColor);
        CGContextAddPath(ctx, cp);
        CGContextFillPath(ctx);
        CGContextRestoreGState(ctx);

        // Gradient body + subtle top-edge chamfer sheen (clipped to cross, NO ugly outline!)
        CGContextSaveGState(ctx);
        CGContextAddPath(ctx, cp);
        CGContextClip(ctx);
        DmRGBA cols[2] = { _pal.dpadTop, _pal.dpadBot };
        CGFloat locs[2] = { 0.0, 1.0 };
        fillLinearGradient(ctx, CGPointMake(cc.x, cc.y - R), CGPointMake(cc.x, cc.y + R), cols, locs, 2);

        DmRGBA shCols[2] = { rgba(0xFFFFFF, _pal.lightGlossCap ? 0.65 : 0.22), rgba(0xFFFFFF, 0.0) };
        fillLinearGradient(ctx, CGPointMake(cc.x, cc.y - R), CGPointMake(cc.x, cc.y - R + 14.0), shCols, locs, 2);
        CGContextRestoreGState(ctx);
        CGPathRelease(cp);

        // Concave center pivot dimple
        CGContextSaveGState(ctx);
        CGFloat pr = armW * 0.52;
        CGContextAddEllipseInRect(ctx, CGRectMake(cc.x - pr, cc.y - pr, pr * 2, pr * 2));
        CGContextClip(ctx);
        DmRGBA pCols[2] = { rgba(0x000000, 0.24), rgba(0xFFFFFF, 0.06) };
        fillRadialGradient(ctx, CGPointMake(cc.x, cc.y + 2.0), 1.0, cc, pr * 1.1, pCols, locs, 2);
        CGContextRestoreGState(ctx);

        // Directional triangles
        const struct { int state; CGFloat dx, dy, ang; } dirs[4] = {
            { 1, 0, -R * 0.66, 0 },
            { 2, R * 0.66, 0, M_PI_2 },
            { 3, 0, R * 0.66, M_PI },
            { 4, -R * 0.66, 0, -M_PI_2 },
        };
        for (int i = 0; i < 4; i++) {
            CGContextSaveGState(ctx);
            CGContextTranslateCTM(ctx, cc.x + dirs[i].dx, cc.y + dirs[i].dy);
            CGContextRotateCTM(ctx, dirs[i].ang);
            DmRGBA col = (dirState == dirs[i].state) ? _pal.dpadArrowOn : _pal.dpadArrowIdle;
            CGContextSetFillColorWithColor(ctx, uiColor(col).CGColor);
            CGContextBeginPath(ctx);
            CGContextMoveToPoint(ctx, 0, -6.5 * u);
            CGContextAddLineToPoint(ctx, 5.5 * u, 4.0 * u);
            CGContextAddLineToPoint(ctx, -5.5 * u, 4.0 * u);
            CGContextClosePath(ctx);
            CGContextFillPath(ctx);
            CGContextRestoreGState(ctx);
        }
    }];
}

- (UIImage *)renderStickKnobHeld:(BOOL)held {
    CGFloat kr = _geom.stickKnobR;
    CGFloat pad = 16.0;
    CGSize sz = CGSizeMake((kr + pad) * 2.0, (kr + pad) * 2.0);
    CGPoint c = CGPointMake(sz.width * 0.5, sz.height * 0.5);
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = _scale;
    fmt.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:sz format:fmt];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *rc) {
        CGContextRef ctx = rc.CGContext;
        CGContextSaveGState(ctx);
        CGContextSetShadowWithColor(ctx, CGSizeMake(0, 5.0), held ? 12.0 : 9.0, [UIColor colorWithWhite:0 alpha:0.70].CGColor);
        CGContextSetFillColorWithColor(ctx, uiColor(_pal.knobBot).CGColor);
        CGContextFillEllipseInRect(ctx, CGRectMake(c.x - kr, c.y - kr, kr * 2, kr * 2));
        CGContextRestoreGState(ctx);

        CGContextSaveGState(ctx);
        CGContextAddEllipseInRect(ctx, CGRectMake(c.x - kr, c.y - kr, kr * 2, kr * 2));
        CGContextClip(ctx);
        DmRGBA cols[2] = { _pal.knobTop, _pal.knobBot };
        CGFloat locs[2] = { 0.0, 1.0 };
        fillRadialGradient(ctx, CGPointMake(c.x - kr * 0.25, c.y - kr * 0.30), kr * 0.1, c, kr, cols, locs, 2);
        CGContextRestoreGState(ctx);

        CGContextSetStrokeColorWithColor(ctx, uiColor(_pal.knobAccent).CGColor);
        CGContextSetLineWidth(ctx, 1.6);
        CGContextStrokeEllipseInRect(ctx, CGRectMake(c.x - (kr - 1.5), c.y - (kr - 1.5), (kr - 1.5) * 2, (kr - 1.5) * 2));

        // Concave inner rubber dish
        CGFloat ir = kr * 0.66;
        CGContextSaveGState(ctx);
        CGContextAddEllipseInRect(ctx, CGRectMake(c.x - ir, c.y - ir, ir * 2, ir * 2));
        CGContextClip(ctx);
        DmRGBA dCols[3] = { rgba(0x000000, 0.34), rgba(0xFFFFFF, 0.05), rgba(0xFFFFFF, 0.16) };
        CGFloat dLocs[3] = { 0.0, 0.75, 1.0 };
        fillRadialGradient(ctx, CGPointMake(c.x + 2.0, c.y + 3.0), 2.0, c, ir, dCols, dLocs, 3);
        CGContextRestoreGState(ctx);

        CGContextSetStrokeColorWithColor(ctx, uiColor(held ? _pal.pressGlow : rgba(0xFFFFFF, 0.16)).CGColor);
        CGContextSetLineWidth(ctx, 1.15);
        CGContextStrokeEllipseInRect(ctx, CGRectMake(c.x - ir, c.y - ir, ir * 2, ir * 2));
    }];
}

- (void)placeSpriteLayer:(CALayer *)layer image:(UIImage *)img center:(CGPoint)c {
    layer.bounds = CGRectMake(0, 0, img.size.width, img.size.height);
    layer.position = c;
    layer.contentsScale = _scale;
    layer.contents = (__bridge id)img.CGImage;
}

- (void)rebuildAllAssets {
    CGFloat u = _geom.unit;
    UIImage *backdrop = [self renderBackdropImage];
    _backdropLayer.frame = _geom.deckRect;
    _backdropLayer.contentsScale = _scale;
    _backdropLayer.contents = (__bridge id)backdrop.CGImage;

    // Face buttons (enlarged ABXY)
    static NSString *const faceLabels[4] = { @"A", @"B", @"X", @"Y" };
    for (int b = DM_DS_BIT_A; b <= DM_DS_BIT_Y; b++) {
        _btnIdle[b] = [self renderCircleButton:b radius:_geom.faceR label:faceLabels[b] fontSize:22.0 * u down:NO];
        _btnDown[b] = [self renderCircleButton:b radius:_geom.faceR label:faceLabels[b] fontSize:22.0 * u down:YES];
        [self placeSpriteLayer:_btnLayer[b] image:_btnIdle[b] center:[self facePoint:b]];
        _btnLayer[b].hidden = NO;
    }

    // L3 / R3
    _btnIdle[DM_DS_BIT_LS] = [self renderCircleButton:DM_DS_BIT_LS radius:_geom.l3R label:@"L3" fontSize:12.5 * u down:NO];
    _btnDown[DM_DS_BIT_LS] = [self renderCircleButton:DM_DS_BIT_LS radius:_geom.l3R label:@"L3" fontSize:12.5 * u down:YES];
    [self placeSpriteLayer:_btnLayer[DM_DS_BIT_LS] image:_btnIdle[DM_DS_BIT_LS] center:_geom.l3Center];
    _btnLayer[DM_DS_BIT_LS].hidden = !_geom.showFull;

    _btnIdle[DM_DS_BIT_RS] = [self renderCircleButton:DM_DS_BIT_RS radius:_geom.r3R label:@"R3" fontSize:12.5 * u down:NO];
    _btnDown[DM_DS_BIT_RS] = [self renderCircleButton:DM_DS_BIT_RS radius:_geom.r3R label:@"R3" fontSize:12.5 * u down:YES];
    [self placeSpriteLayer:_btnLayer[DM_DS_BIT_RS] image:_btnIdle[DM_DS_BIT_RS] center:_geom.r3Center];
    _btnLayer[DM_DS_BIT_RS].hidden = !_geom.showFull;

    // Shoulders ZL / L / ZR / R
    _btnIdle[DM_DS_BIT_ZL] = [self renderDropButton:_geom.zlR right:NO label:@"ZL" fontSize:15.5 * u down:NO];
    _btnDown[DM_DS_BIT_ZL] = [self renderDropButton:_geom.zlR right:NO label:@"ZL" fontSize:15.5 * u down:YES];
    [self placeSpriteLayer:_btnLayer[DM_DS_BIT_ZL] image:_btnIdle[DM_DS_BIT_ZL] center:_geom.zlCenter];

    _btnIdle[DM_DS_BIT_L] = [self renderDropButton:_geom.lR right:NO label:@"L" fontSize:15.5 * u down:NO];
    _btnDown[DM_DS_BIT_L] = [self renderDropButton:_geom.lR right:NO label:@"L" fontSize:15.5 * u down:YES];
    [self placeSpriteLayer:_btnLayer[DM_DS_BIT_L] image:_btnIdle[DM_DS_BIT_L] center:_geom.lCenter];

    _btnIdle[DM_DS_BIT_ZR] = [self renderDropButton:_geom.zrR right:YES label:@"ZR" fontSize:15.5 * u down:NO];
    _btnDown[DM_DS_BIT_ZR] = [self renderDropButton:_geom.zrR right:YES label:@"ZR" fontSize:15.5 * u down:YES];
    [self placeSpriteLayer:_btnLayer[DM_DS_BIT_ZR] image:_btnIdle[DM_DS_BIT_ZR] center:_geom.zrCenter];

    _btnIdle[DM_DS_BIT_R] = [self renderDropButton:_geom.rR right:YES label:@"R" fontSize:15.5 * u down:NO];
    _btnDown[DM_DS_BIT_R] = [self renderDropButton:_geom.rR right:YES label:@"R" fontSize:15.5 * u down:YES];
    [self placeSpriteLayer:_btnLayer[DM_DS_BIT_R] image:_btnIdle[DM_DS_BIT_R] center:_geom.rCenter];

    // Pills − / +
    _btnIdle[DM_DS_BIT_MINUS] = [self renderPillButton:_geom.minusRect.size label:@"−" fontSize:17.5 * u down:NO];
    _btnDown[DM_DS_BIT_MINUS] = [self renderPillButton:_geom.minusRect.size label:@"−" fontSize:17.5 * u down:YES];
    [self placeSpriteLayer:_btnLayer[DM_DS_BIT_MINUS] image:_btnIdle[DM_DS_BIT_MINUS] center:CGPointMake(CGRectGetMidX(_geom.minusRect), CGRectGetMidY(_geom.minusRect))];

    _btnIdle[DM_DS_BIT_PLUS] = [self renderPillButton:_geom.plusRect.size label:@"+" fontSize:17.5 * u down:NO];
    _btnDown[DM_DS_BIT_PLUS] = [self renderPillButton:_geom.plusRect.size label:@"+" fontSize:17.5 * u down:YES];
    [self placeSpriteLayer:_btnLayer[DM_DS_BIT_PLUS] image:_btnIdle[DM_DS_BIT_PLUS] center:CGPointMake(CGRectGetMidX(_geom.plusRect), CGRectGetMidY(_geom.plusRect))];

    // Gear button
    _btnIdle[SKIN_BTN_GEAR] = [self renderGearButton:17.0 * u down:NO];
    _btnDown[SKIN_BTN_GEAR] = [self renderGearButton:17.0 * u down:YES];
    [self placeSpriteLayer:_btnLayer[SKIN_BTN_GEAR] image:_btnIdle[SKIN_BTN_GEAR] center:CGPointMake(CGRectGetMidX(_geom.gearRect), CGRectGetMidY(_geom.gearRect))];

    // D-pad (5 cached directional sprites)
    for (int s = 0; s < 5; s++) _dpadImg[s] = [self renderDpadState:s];
    [self placeSpriteLayer:_dpadLayer image:_dpadImg[0] center:_geom.dpadCenter];
    _dpadLayer.hidden = !_geom.showFull;

    // Left stick knob + stem
    _stickKnobIdle = [self renderStickKnobHeld:NO];
    _stickKnobHeld = [self renderStickKnobHeld:YES];
    [self placeSpriteLayer:_stickKnobLayer image:_stickKnobIdle center:_geom.stickCenter];
    _stickStemLayer.lineWidth = _geom.stickKnobR * 0.48;
    _stickStemLayer.path = NULL;
}

- (void)updateButtons:(uint64_t)buttons stickOffset:(CGPoint)stickOffset stickHeld:(BOOL)stickHeld gearActive:(BOOL)gearActive {
    if (!_active || !_hasGeom) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];

    for (int b = 0; b < 12; b++) {
        BOOL down = ((buttons >> b) & 1) != 0;
        BOOL prev = ((_lastButtons >> b) & 1) != 0;
        if (!_stateInitialized || down != prev) {
            UIImage *img = down ? _btnDown[b] : _btnIdle[b];
            if (img) _btnLayer[b].contents = (__bridge id)img.CGImage;
        }
    }

    if (!_stateInitialized || gearActive != _lastGearActive) {
        UIImage *img = gearActive ? _btnDown[SKIN_BTN_GEAR] : _btnIdle[SKIN_BTN_GEAR];
        if (img) _btnLayer[SKIN_BTN_GEAR].contents = (__bridge id)img.CGImage;
    }

    int dpadState = 0;
    if ((buttons >> DM_DS_BIT_UP) & 1) dpadState = 1;
    else if ((buttons >> DM_DS_BIT_RIGHT) & 1) dpadState = 2;
    else if ((buttons >> DM_DS_BIT_DOWN) & 1) dpadState = 3;
    else if ((buttons >> DM_DS_BIT_LEFT) & 1) dpadState = 4;
    if (!_stateInitialized || dpadState != _lastDpadState) {
        UIImage *img = _dpadImg[dpadState];
        if (img) _dpadLayer.contents = (__bridge id)img.CGImage;
    }

    CGPoint kx = CGPointMake(_geom.stickCenter.x + stickOffset.x, _geom.stickCenter.y + stickOffset.y);
    _stickKnobLayer.position = kx;
    if (!_stateInitialized || stickHeld != _lastStickHeld) {
        UIImage *img = stickHeld ? _stickKnobHeld : _stickKnobIdle;
        if (img) _stickKnobLayer.contents = (__bridge id)img.CGImage;
    }
    if (hypot(stickOffset.x, stickOffset.y) > 1.5) {
        CGMutablePathRef sp = CGPathCreateMutable();
        CGPathMoveToPoint(sp, NULL, _geom.stickCenter.x, _geom.stickCenter.y);
        CGPathAddLineToPoint(sp, NULL, kx.x, kx.y);
        _stickStemLayer.path = sp;
        CGPathRelease(sp);
    } else {
        _stickStemLayer.path = NULL;
    }

    _lastButtons = buttons;
    _lastDpadState = dpadState;
    _lastStickHeld = stickHeld;
    _lastGearActive = gearActive;
    _stateInitialized = YES;
    [CATransaction commit];
}

@end
