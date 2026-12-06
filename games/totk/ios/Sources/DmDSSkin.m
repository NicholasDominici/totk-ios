// Generic data-driven iPhone Duo DS-mode controller deck renderer + remote skin pack cache.
// Renders static deck artwork + recessed wells once per layout resize into a native-scale CGImage,
// and pre-renders idle/pressed button sprites so input updates only swap layer.contents (<0.05 ms).
// Ships with a neutral anodized graphite fallback; optional skin packs are downloaded once on first
// launch from https://skins.venivci.com (or DM_SKIN_BASE_URL), SHA-256 verified, and cached on disk.
#import "DmDSSkin.h"
#import <CommonCrypto/CommonDigest.h>
#import <CoreText/CoreText.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

static NSString *const kDefaultSkinBaseURL = @"https://skins.venivci.com";
static const NSTimeInterval kRevalidateIntervalSec = 7.0 * 86400.0; // Conditional ETag check every 7 days
static const NSTimeInterval kNegativeCacheSec      = 1.0 * 86400.0; // Avoid hammering on 404 packs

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

static DmThemePalette neutralGraphitePalette(void) {
    DmThemePalette p;
    memset(&p, 0, sizeof(p));
    p.wellDark = rgba(0x090A0D, 0.84);
    p.wellRim = rgba(0xFFFFFF, 0.20);
    p.capTop = rgba(0x3A3D47, 1.0);
    p.capMid = rgba(0x282B33, 1.0);
    p.capBot = rgba(0x191B21, 1.0);
    p.capPressedTop = rgba(0x23262E, 1.0);
    p.capPressedBot = rgba(0x13151A, 1.0);
    p.capBorder = rgba(0xFFFFFF, 0.28);
    p.labelA = p.labelB = p.labelX = p.labelY = rgba(0xF2F4F8, 1.0);
    p.labelDefault = rgba(0xDFE3EC, 1.0);
    p.labelPressed = rgba(0xFFFFFF, 1.0);
    p.usePressedLabelColor = YES;
    p.pressGlow = rgba(0xFFFFFF, 0.34);
    p.dpadTop = rgba(0x3A3D47, 1.0);
    p.dpadBot = rgba(0x1D2027, 1.0);
    p.dpadArrowIdle = rgba(0xFFFFFF, 0.26);
    p.dpadArrowOn = rgba(0xFFFFFF, 0.92);
    p.stickWellTop = rgba(0x1A1C22, 1.0);
    p.stickWellBot = rgba(0x0D0F13, 1.0);
    p.stickRing = rgba(0xFFFFFF, 0.32);
    p.knobTop = rgba(0x4E5360, 1.0);
    p.knobBot = rgba(0x22252D, 1.0);
    p.knobAccent = rgba(0xFFFFFF, 0.28);
    p.pillTop = rgba(0x333640, 1.0);
    p.pillBot = rgba(0x1B1D24, 1.0);
    p.pillText = rgba(0xE2E6F0, 1.0);
    p.gearBg = rgba(0x2A2D35, 1.0);
    p.gearFg = rgba(0xEFF2F8, 1.0);
    return p;
}

// ---- JSON Parsing Helpers ----
static BOOL parseColorValue(id val, DmRGBA *out) {
    if (![val isKindOfClass:[NSArray class]]) return NO;
    NSArray *arr = (NSArray *)val;
    if (arr.count < 1 || ![arr[0] isKindOfClass:[NSString class]]) return NO;
    NSString *hexStr = (NSString *)arr[0];
    if ([hexStr hasPrefix:@"#"]) hexStr = [hexStr substringFromIndex:1];
    if (hexStr.length != 6) return NO;
    unsigned int hex = 0;
    if (![[NSScanner scannerWithString:hexStr] scanHexInt:&hex]) return NO;
    CGFloat alpha = (arr.count >= 2 && [arr[1] respondsToSelector:@selector(doubleValue)]) ? [arr[1] doubleValue] : 1.0;
    *out = rgba((uint32_t)hex, MAX(0.0, MIN(1.0, alpha)));
    return YES;
}

static BOOL parseBoolValue(NSDictionary *dict, NSString *key, BOOL fallback) {
    id v = dict[key];
    return [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : fallback;
}

static int parseIntValue(NSDictionary *dict, NSString *key, int fallback) {
    id v = dict[key];
    return [v respondsToSelector:@selector(intValue)] ? [v intValue] : fallback;
}

static CGFloat parseFloatValue(NSDictionary *dict, NSString *key, CGFloat fallback) {
    id v = dict[key];
    return [v respondsToSelector:@selector(doubleValue)] ? (CGFloat)[v doubleValue] : fallback;
}

static DmThemePalette paletteFromDict(NSDictionary *dict) {
    DmThemePalette p = neutralGraphitePalette();
    if (![dict isKindOfClass:[NSDictionary class]]) return p;
    parseColorValue(dict[@"wellDark"], &p.wellDark);
    parseColorValue(dict[@"wellRim"], &p.wellRim);
    parseColorValue(dict[@"capTop"], &p.capTop);
    parseColorValue(dict[@"capMid"], &p.capMid);
    parseColorValue(dict[@"capBot"], &p.capBot);
    parseColorValue(dict[@"capPressedTop"], &p.capPressedTop);
    parseColorValue(dict[@"capPressedBot"], &p.capPressedBot);
    parseColorValue(dict[@"capBorder"], &p.capBorder);
    parseColorValue(dict[@"labelA"], &p.labelA);
    parseColorValue(dict[@"labelB"], &p.labelB);
    parseColorValue(dict[@"labelX"], &p.labelX);
    parseColorValue(dict[@"labelY"], &p.labelY);
    parseColorValue(dict[@"labelDefault"], &p.labelDefault);
    parseColorValue(dict[@"labelPressed"], &p.labelPressed);
    p.usePressedLabelColor = parseBoolValue(dict, @"usePressedLabelColor", p.usePressedLabelColor);
    p.hasFaceRings = parseBoolValue(dict, @"hasFaceRings", p.hasFaceRings);
    parseColorValue(dict[@"ringA"], &p.ringA);
    parseColorValue(dict[@"ringB"], &p.ringB);
    parseColorValue(dict[@"ringX"], &p.ringX);
    parseColorValue(dict[@"ringY"], &p.ringY);
    p.hasFaceGlow = parseBoolValue(dict, @"hasFaceGlow", p.hasFaceGlow);
    parseColorValue(dict[@"glowA"], &p.glowA);
    parseColorValue(dict[@"glowB"], &p.glowB);
    parseColorValue(dict[@"glowX"], &p.glowX);
    parseColorValue(dict[@"glowY"], &p.glowY);
    parseColorValue(dict[@"pressGlow"], &p.pressGlow);
    parseColorValue(dict[@"dpadTop"], &p.dpadTop);
    parseColorValue(dict[@"dpadBot"], &p.dpadBot);
    parseColorValue(dict[@"dpadArrowIdle"], &p.dpadArrowIdle);
    parseColorValue(dict[@"dpadArrowOn"], &p.dpadArrowOn);
    parseColorValue(dict[@"stickWellTop"], &p.stickWellTop);
    parseColorValue(dict[@"stickWellBot"], &p.stickWellBot);
    parseColorValue(dict[@"stickRing"], &p.stickRing);
    parseColorValue(dict[@"knobTop"], &p.knobTop);
    parseColorValue(dict[@"knobBot"], &p.knobBot);
    parseColorValue(dict[@"knobAccent"], &p.knobAccent);
    parseColorValue(dict[@"pillTop"], &p.pillTop);
    parseColorValue(dict[@"pillBot"], &p.pillBot);
    parseColorValue(dict[@"pillText"], &p.pillText);
    parseColorValue(dict[@"gearBg"], &p.gearBg);
    parseColorValue(dict[@"gearFg"], &p.gearFg);
    p.octagonalGate = parseBoolValue(dict, @"octagonalGate", p.octagonalGate);
    p.compassTicks = parseBoolValue(dict, @"compassTicks", p.compassTicks);
    p.compassTickCount = parseIntValue(dict, @"compassTickCount", p.compassTickCount);
    parseColorValue(dict[@"compassTickColor"], &p.compassTickColor);
    p.lightGlossCap = parseBoolValue(dict, @"lightGlossCap", p.lightGlossCap);
    return p;
}

// ---- SHA-256 & Cache Path Helpers ----
static NSString *sha256HexOfData(NSData *data) {
    if (!data) return @"";
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return hex;
}

static NSString *sanitizePackID(NSString *raw) {
    NSMutableString *out = [NSMutableString stringWithCapacity:raw.length];
    for (NSUInteger i = 0; i < raw.length; i++) {
        unichar ch = [raw characterAtIndex:i];
        if ((ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || ch == '-' || ch == '_') {
            [out appendFormat:@"%C", ch];
        }
    }
    return out;
}

static NSString *skinBaseURLString(void) {
    const char *env = getenv("DM_SKIN_BASE_URL");
    if (env && env[0]) {
        NSString *s = [[NSString stringWithUTF8String:env] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        while ([s hasSuffix:@"/"]) s = [s substringToIndex:s.length - 1];
        if (s.length) return s;
    }
    NSString *pref = [[NSUserDefaults standardUserDefaults] stringForKey:@"DmSkinBaseURL"];
    if (pref.length) {
        NSString *s = [pref stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        while ([s hasSuffix:@"/"]) s = [s substringToIndex:s.length - 1];
        if (s.length) return s;
    }
    return kDefaultSkinBaseURL;
}

static BOOL skinRemoteEnabled(void) {
    const char *env = getenv("DM_SKIN_REMOTE");
    if (env && !strcmp(env, "0")) return NO;
    return YES;
}

static NSURL *skinCacheDirectoryForPack(NSString *packID) {
    NSArray<NSURL *> *urls = [[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask];
    NSURL *base = urls.firstObject ?: [NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES];
    NSURL *dir = [[base URLByAppendingPathComponent:@"GamepadSkins" isDirectory:YES]
                        URLByAppendingPathComponent:packID isDirectory:YES];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:dir.path]) {
        [fm createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil];
        [dir setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
    }
    NSURL *assetsDir = [dir URLByAppendingPathComponent:@"assets" isDirectory:YES];
    if (![fm fileExistsAtPath:assetsDir.path]) {
        [fm createDirectoryAtURL:assetsDir withIntermediateDirectories:YES attributes:nil error:nil];
    }
    return dir;
}

static NSURL *resolveAssetURL(NSString *baseStr, NSString *relOrAbs) {
    if (![relOrAbs isKindOfClass:[NSString class]] || !relOrAbs.length) return nil;
    if ([relOrAbs hasPrefix:@"https://"] || [relOrAbs hasPrefix:@"http://"]) {
        return [NSURL URLWithString:relOrAbs];
    }
    if ([relOrAbs hasPrefix:@"/"]) {
        return [NSURL URLWithString:[baseStr stringByAppendingString:relOrAbs]];
    }
    return [NSURL URLWithString:[NSString stringWithFormat:@"%@/%@", baseStr, relOrAbs]];
}

// ---- CoreGraphics Helpers ----
static void fillLinearGradient(CGContextRef ctx, CGPoint a, CGPoint b, const DmRGBA *colors, const CGFloat *locs, size_t n) {
    if (n < 2) return;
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
    if (n < 2) return;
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

static void drawImageCover(UIImage *img, CGRect rect, CGBlendMode blend, CGFloat alpha) {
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
    [img drawInRect:dst blendMode:blend alpha:alpha];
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
    NSString *_packID;
    DmThemePalette _pal;
    NSDictionary *_backdropSpec;
    NSDictionary<NSString *, UIImage *> *_layerImages;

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
    UIImage *_dpadImg[5];

    CALayer *_stickWellLayer;
    UIImage *_stickWellImg;
    CAShapeLayer *_stickStemLayer;
    CALayer *_stickKnobLayer;
    UIImage *_stickKnobIdle;
    UIImage *_stickKnobHeld;

    uint64_t _lastButtons;
    int _lastDpadState;
    BOOL _lastStickHeld;
    BOOL _lastGearActive;
    BOOL _stateInitialized;
}

- (instancetype)initWithPackID:(NSString *)packID {
    if ((self = [super init])) {
        _packID = sanitizePackID(packID ?: @"");
        _pal = neutralGraphitePalette();
        _backdropSpec = nil;
        _layerImages = @{};

        _rootLayer = [CALayer layer];
        _rootLayer.hidden = YES;

        _backdropLayer = [CALayer layer];
        [_rootLayer addSublayer:_backdropLayer];

        _controlsLayer = [CALayer layer];
        [_rootLayer addSublayer:_controlsLayer];

        _stickWellLayer = [CALayer layer];
        [_controlsLayer addSublayer:_stickWellLayer];

        _stickStemLayer = [CAShapeLayer layer];
        _stickStemLayer.strokeColor = [UIColor colorWithWhite:0 alpha:0.52].CGColor;
        _stickStemLayer.lineCap = kCALineCapRound;
        _stickStemLayer.fillColor = nil;
        [_controlsLayer addSublayer:_stickStemLayer];

        _stickKnobLayer = [CALayer layer];
        [_controlsLayer addSublayer:_stickKnobLayer];

        _dpadLayer = [CALayer layer];
        [_controlsLayer addSublayer:_dpadLayer];

        for (int i = 0; i < SKIN_BTN_COUNT; i++) {
            _btnLayer[i] = [CALayer layer];
            if (i == SKIN_BTN_GEAR) [_rootLayer addSublayer:_btnLayer[i]];
            else [_controlsLayer addSublayer:_btnLayer[i]];
        }

        if (_packID.length > 0) {
            [self loadCachedPackAndScheduleRefresh];
        }
    }
    return self;
}

// ---- Local Cache & Background Remote Fetch ----
- (BOOL)applyPackManifest:(NSDictionary *)manifest cacheDir:(NSURL *)cacheDir {
    if (![manifest isKindOfClass:[NSDictionary class]]) return NO;
    if (parseIntValue(manifest, @"schema", 0) != 1) return NO;

    NSDictionary *backdrop = [manifest[@"backdrop"] isKindOfClass:[NSDictionary class]] ? manifest[@"backdrop"] : nil;
    NSArray *layers = [backdrop[@"layers"] isKindOfClass:[NSArray class]] ? backdrop[@"layers"] : nil;
    NSURL *assetsDir = [cacheDir URLByAppendingPathComponent:@"assets" isDirectory:YES];

    NSMutableDictionary<NSString *, UIImage *> *loaded = [NSMutableDictionary dictionary];
    for (id item in layers) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSString *key = [item[@"key"] isKindOfClass:[NSString class]] ? item[@"key"] : nil;
        NSDictionary *asset = [item[@"asset"] isKindOfClass:[NSDictionary class]] ? item[@"asset"] : nil;
        NSString *sha = [asset[@"sha256"] isKindOfClass:[NSString class]] ? [asset[@"sha256"] lowercaseString] : nil;
        if (!key.length || sha.length != 64) continue;
        NSURL *fileURL = [assetsDir URLByAppendingPathComponent:[NSString stringWithFormat:@"%@.webp", sha]];
        UIImage *img = [UIImage imageWithContentsOfFile:fileURL.path];
        if (!img) return NO; // Incomplete cache — wait for full download
        loaded[key] = img;
    }

    _pal = paletteFromDict(manifest[@"palette"]);
    _backdropSpec = backdrop;
    _layerImages = [loaded copy];
    return YES;
}

- (void)loadCachedPackAndScheduleRefresh {
    NSURL *cacheDir = skinCacheDirectoryForPack(_packID);
    NSURL *skinURL = [cacheDir URLByAppendingPathComponent:@"skin.json"];
    NSURL *metaURL = [cacheDir URLByAppendingPathComponent:@"meta.json"];

    NSDictionary *meta = nil;
    NSData *metaData = [NSData dataWithContentsOfURL:metaURL];
    if (metaData) {
        id parsed = [NSJSONSerialization JSONObjectWithData:metaData options:0 error:nil];
        if ([parsed isKindOfClass:[NSDictionary class]]) meta = parsed;
    }

    BOOL hasLocalPack = NO;
    NSData *skinData = [NSData dataWithContentsOfURL:skinURL];
    if (skinData) {
        id parsed = [NSJSONSerialization JSONObjectWithData:skinData options:0 error:nil];
        if ([parsed isKindOfClass:[NSDictionary class]]) {
            hasLocalPack = [self applyPackManifest:parsed cacheDir:cacheDir];
        }
    }

    if (!skinRemoteEnabled()) return;

    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    NSTimeInterval fetchedAt = [meta[@"fetchedAt"] respondsToSelector:@selector(doubleValue)] ? [meta[@"fetchedAt"] doubleValue] : 0.0;
    BOOL notFound = [meta[@"notFound"] respondsToSelector:@selector(boolValue)] ? [meta[@"notFound"] boolValue] : NO;
    NSString *etag = [meta[@"etag"] isKindOfClass:[NSString class]] ? meta[@"etag"] : nil;

    if (hasLocalPack && (now - fetchedAt) < kRevalidateIntervalSec) return;
    if (!hasLocalPack && notFound && (now - fetchedAt) < kNegativeCacheSec) return;

    [self fetchRemotePackWithCacheDir:cacheDir existingETag:(hasLocalPack ? etag : nil)];
}

- (void)writeMetaAtURL:(NSURL *)metaURL etag:(NSString * _Nullable)etag notFound:(BOOL)notFound {
    NSMutableDictionary *m = [@{
        @"fetchedAt": @([[NSDate date] timeIntervalSince1970]),
        @"notFound": @(notFound),
    } mutableCopy];
    if (etag.length) m[@"etag"] = etag;
    NSData *d = [NSJSONSerialization dataWithJSONObject:m options:0 error:nil];
    if (d) [d writeToURL:metaURL atomically:YES];
}

- (void)fetchRemotePackWithCacheDir:(NSURL *)cacheDir existingETag:(NSString * _Nullable)existingETag {
    NSString *baseStr = skinBaseURLString();
    NSURL *manifestURL = [NSURL URLWithString:[NSString stringWithFormat:@"%@/v1/packs/%@/skin.json", baseStr, _packID]];
    if (!manifestURL) return;

    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = 10.0;
    cfg.timeoutIntervalForResource = 25.0;
    cfg.waitsForConnectivity = NO;
    cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:manifestURL];
    req.HTTPMethod = @"GET";
    [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    if (existingETag.length) {
        [req setValue:existingETag forHTTPHeaderField:@"If-None-Match"];
    }

    NSURL *skinURL = [cacheDir URLByAppendingPathComponent:@"skin.json"];
    NSURL *metaURL = [cacheDir URLByAppendingPathComponent:@"meta.json"];
    NSURL *assetsDir = [cacheDir URLByAppendingPathComponent:@"assets" isDirectory:YES];

    __weak typeof(self) weakSelf = self;
    [[session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSHTTPURLResponse *http = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
        if (error || !http) {
            [session finishTasksAndInvalidate];
            return;
        }
        NSString *newETag = http.allHeaderFields[@"ETag"] ?: http.allHeaderFields[@"etag"] ?: existingETag;
        if (http.statusCode == 304) {
            [weakSelf writeMetaAtURL:metaURL etag:newETag notFound:NO];
            [session finishTasksAndInvalidate];
            return;
        }
        if (http.statusCode == 404) {
            [weakSelf writeMetaAtURL:metaURL etag:nil notFound:YES];
            [session finishTasksAndInvalidate];
            return;
        }
        if (http.statusCode != 200 || data.length == 0) {
            [session finishTasksAndInvalidate];
            return;
        }

        id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![parsed isKindOfClass:[NSDictionary class]] || parseIntValue(parsed, @"schema", 0) != 1) {
            [session finishTasksAndInvalidate];
            return;
        }
        NSDictionary *manifest = (NSDictionary *)parsed;
        NSDictionary *backdrop = [manifest[@"backdrop"] isKindOfClass:[NSDictionary class]] ? manifest[@"backdrop"] : nil;
        NSArray *layers = [backdrop[@"layers"] isKindOfClass:[NSArray class]] ? backdrop[@"layers"] : nil;

        dispatch_group_t group = dispatch_group_create();
        __block BOOL allOK = YES;
        NSFileManager *fm = [NSFileManager defaultManager];

        for (id item in layers) {
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *asset = [item[@"asset"] isKindOfClass:[NSDictionary class]] ? item[@"asset"] : nil;
            NSString *urlStr = [asset[@"url"] isKindOfClass:[NSString class]] ? asset[@"url"] : nil;
            NSString *sha = [asset[@"sha256"] isKindOfClass:[NSString class]] ? [asset[@"sha256"] lowercaseString] : nil;
            if (!urlStr.length || sha.length != 64) continue;

            NSURL *dst = [assetsDir URLByAppendingPathComponent:[NSString stringWithFormat:@"%@.webp", sha]];
            if ([fm fileExistsAtPath:dst.path]) {
                NSData *existing = [NSData dataWithContentsOfURL:dst];
                if (existing && [sha256HexOfData(existing) isEqualToString:sha]) continue;
            }

            NSURL *assetURL = resolveAssetURL(baseStr, urlStr);
            if (!assetURL) { allOK = NO; continue; }

            dispatch_group_enter(group);
            [[session dataTaskWithURL:assetURL completionHandler:^(NSData *aData, NSURLResponse *aResp, NSError *aErr) {
                NSHTTPURLResponse *aHttp = [aResp isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)aResp : nil;
                if (!aErr && aHttp && aHttp.statusCode == 200 && aData.length > 0 && [sha256HexOfData(aData) isEqualToString:sha]) {
                    if (![aData writeToURL:dst atomically:YES]) allOK = NO;
                } else {
                    allOK = NO;
                }
                dispatch_group_leave(group);
            }] resume];
        }

        dispatch_group_notify(group, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            [session finishTasksAndInvalidate];
            if (!allOK) return;
            if (![data writeToURL:skinURL atomically:YES]) return;
            [weakSelf writeMetaAtURL:metaURL etag:newETag notFound:NO];

            dispatch_async(dispatch_get_main_queue(), ^{
                DmDSSkin *strongSelf = weakSelf;
                if (!strongSelf) return;
                if ([strongSelf applyPackManifest:manifest cacheDir:cacheDir] && strongSelf->_hasGeom) {
                    CATransition *fade = [CATransition animation];
                    fade.type = kCATransitionFade;
                    fade.duration = 0.22;
                    [strongSelf->_rootLayer addAnimation:fade forKey:@"dmSkinSwap"];
                    [CATransaction begin];
                    [CATransaction setDisableActions:YES];
                    [strongSelf rebuildAllAssets];
                    strongSelf->_stateInitialized = NO;
                    [CATransaction commit];
                }
            });
        });
    }] resume];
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

// ---- Data-driven Backdrop Layer Renderer ----
- (void)drawArtworkLayers:(NSArray *)layers
            underVignette:(BOOL)underVignette
                      ctx:(CGContextRef)ctx
                     full:(CGRect)full
                     ctrl:(CGRect)ctrl
             ctrlTopLocal:(CGFloat)ctrlTopLocal
                    heroY:(CGFloat)heroY
                        u:(CGFloat)u {
    CGFloat w = full.size.width, h = full.size.height, cx = w * 0.5;
    for (id item in layers) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *spec = (NSDictionary *)item;
        BOOL isUnder = parseBoolValue(spec, @"underVignette", NO);
        if (isUnder != underVignette) continue;

        NSString *key = [spec[@"key"] isKindOfClass:[NSString class]] ? spec[@"key"] : nil;
        UIImage *img = key ? _layerImages[key] : nil;
        if (!img) continue;

        NSString *mode = [spec[@"mode"] isKindOfClass:[NSString class]] ? spec[@"mode"] : @"cover";
        CGFloat alpha = parseFloatValue(spec, @"alpha", 1.0);
        NSString *blendStr = [spec[@"blend"] isKindOfClass:[NSString class]] ? spec[@"blend"] : @"normal";
        CGBlendMode blend = [blendStr isEqualToString:@"softLight"] ? kCGBlendModeSoftLight : kCGBlendModeNormal;

        DmRGBA haloColor;
        if (parseColorValue(spec[@"haloColor"], &haloColor)) {
            CGFloat hr = parseFloatValue(spec, @"haloRadiusU", 120.0) * u;
            CGFloat offY = parseFloatValue(spec, @"offsetYU", 0.0) * u;
            CGPoint hc = CGPointMake(cx, heroY + offY);
            const DmRGBA hCols[3] = {
                haloColor,
                (DmRGBA){ haloColor.r, haloColor.g, haloColor.b, haloColor.a * 0.28 },
                (DmRGBA){ haloColor.r, haloColor.g, haloColor.b, 0.0 }
            };
            const CGFloat hLocs[3] = { 0.0, 0.55, 1.0 };
            fillRadialGradient(ctx, hc, 8.0 * u, hc, hr, hCols, hLocs, 3);
        }

        CGContextSaveGState(ctx);
        DmRGBA shadowCol;
        if (parseColorValue(spec[@"shadowColor"], &shadowCol)) {
            CGFloat blur = parseFloatValue(spec, @"shadowBlurU", 12.0) * u;
            CGContextSetShadowWithColor(ctx, CGSizeZero, blur, uiColor(shadowCol).CGColor);
        }

        if ([mode isEqualToString:@"cover"]) {
            drawImageCover(img, full, blend, alpha);
        } else if ([mode isEqualToString:@"rect_norm"]) {
            NSArray *r = [spec[@"rect"] isKindOfClass:[NSArray class]] ? spec[@"rect"] : nil;
            if (r.count == 4) {
                CGRect dst = CGRectMake([r[0] doubleValue] * w, [r[1] doubleValue] * h,
                                        [r[2] doubleValue] * w, [r[3] doubleValue] * h);
                [img drawInRect:dst blendMode:blend alpha:alpha];
            }
        } else if ([mode isEqualToString:@"hero_square"]) {
            CGFloat sz = parseFloatValue(spec, @"sizeU", 180.0) * u;
            CGFloat offY = parseFloatValue(spec, @"offsetYU", 0.0) * u;
            [img drawInRect:CGRectMake(cx - sz * 0.5, heroY + offY - sz * 0.5, sz, sz) blendMode:blend alpha:alpha];
        } else if ([mode isEqualToString:@"hero_twins"]) {
            CGFloat sz = parseFloatValue(spec, @"sizeU", 30.0) * u;
            CGFloat lx = parseFloatValue(spec, @"leftXU", -150.0) * u;
            CGFloat rx = parseFloatValue(spec, @"rightXU", 120.0) * u;
            CGFloat offY = parseFloatValue(spec, @"offsetYU", 0.0) * u;
            [img drawInRect:CGRectMake(cx + lx, heroY + offY, sz, sz) blendMode:blend alpha:alpha];
            [img drawInRect:CGRectMake(cx + rx, heroY + offY, sz, sz) blendMode:blend alpha:alpha];
        } else if ([mode isEqualToString:@"hero_aspect"]) {
            CGFloat ew = parseFloatValue(spec, @"widthU", 200.0) * u;
            CGFloat eh = ew * (img.size.height / MAX(1.0, img.size.width));
            CGFloat offY = parseFloatValue(spec, @"offsetYU", 0.0) * u;
            [img drawInRect:CGRectMake(cx - ew * 0.5, heroY + offY - eh * 0.5, ew, eh) blendMode:blend alpha:alpha];
        } else if ([mode isEqualToString:@"center_min_frac"]) {
            CGFloat s = MIN(w, h) * parseFloatValue(spec, @"minFrac", 0.70);
            CGFloat offX = parseFloatValue(spec, @"offsetXU", 0.0) * u;
            CGFloat cyFrac = parseFloatValue(spec, @"ctrlYFrac", 0.44);
            CGPoint sc = CGPointMake(cx + offX, ctrlTopLocal + ctrl.size.height * cyFrac);
            [img drawInRect:CGRectMake(sc.x - s * 0.5, sc.y - s * 0.5, s, s) blendMode:blend alpha:alpha];
        }
        CGContextRestoreGState(ctx);
    }
}

- (UIImage *)renderBackdropImage {
    CGRect deck = _geom.deckRect;
    CGRect ctrl = _geom.controlsRect;
    CGFloat w = deck.size.width, h = deck.size.height;
    CGFloat u = _geom.unit;
    CGFloat ox = deck.origin.x, oy = deck.origin.y;
    CGFloat cx = w * 0.5;
    CGFloat heroY = (ctrl.origin.y - oy) + ctrl.size.height * 0.37;
    CGFloat ctrlTopLocal = ctrl.origin.y - oy;

    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = _scale;
    fmt.opaque = YES;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(w, h) format:fmt];

    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *rc) {
        CGContextRef ctx = rc.CGContext;
        CGRect full = CGRectMake(0, 0, w, h);

        // 1. Base gradient (from remote skin pack or neutral anodized graphite fallback)
        NSArray *gradArr = [_backdropSpec[@"gradient"] isKindOfClass:[NSArray class]] ? _backdropSpec[@"gradient"] : nil;
        if (gradArr.count >= 2 && gradArr.count <= 8) {
            DmRGBA cols[8];
            CGFloat locs[8];
            size_t count = 0;
            for (id s in gradArr) {
                if (![s isKindOfClass:[NSDictionary class]]) continue;
                DmRGBA col;
                if (parseColorValue(s[@"color"], &col)) {
                    cols[count] = col;
                    locs[count] = parseFloatValue(s, @"pos", (CGFloat)count / MAX(1, (int)gradArr.count - 1));
                    count++;
                }
            }
            if (count >= 2) {
                fillLinearGradient(ctx, CGPointMake(0, 0), CGPointMake(0, h), cols, locs, count);
            }
        } else {
            const DmRGBA cols[3] = { rgba(0x25272D, 1), rgba(0x1C1E23, 1), rgba(0x13151A, 1) };
            const CGFloat locs[3] = { 0.0, 0.5, 1.0 };
            fillLinearGradient(ctx, CGPointMake(0, 0), CGPointMake(0, h), cols, locs, 3);
        }

        // Optional clear-coat curved gloss reflection
        if (parseBoolValue(_backdropSpec, @"clearCoatGloss", NO)) {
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
        }

        NSArray *layers = [_backdropSpec[@"layers"] isKindOfClass:[NSArray class]] ? _backdropSpec[@"layers"] : nil;
        if (layers.count) {
            [self drawArtworkLayers:layers underVignette:YES ctx:ctx full:full ctrl:ctrl ctrlTopLocal:ctrlTopLocal heroY:heroY u:u];
        }

        // Optional radial vignette
        NSDictionary *vig = [_backdropSpec[@"vignette"] isKindOfClass:[NSDictionary class]] ? _backdropSpec[@"vignette"] : nil;
        NSArray *vStops = [vig[@"stops"] isKindOfClass:[NSArray class]] ? vig[@"stops"] : nil;
        if (vStops.count >= 2 && vStops.count <= 6) {
            DmRGBA vCols[6];
            CGFloat vLocs[6];
            size_t vn = 0;
            for (id s in vStops) {
                if (![s isKindOfClass:[NSDictionary class]]) continue;
                DmRGBA col;
                if (parseColorValue(s[@"color"], &col)) {
                    vCols[vn] = col;
                    vLocs[vn] = parseFloatValue(s, @"pos", (CGFloat)vn / MAX(1, (int)vStops.count - 1));
                    vn++;
                }
            }
            if (vn >= 2) {
                CGFloat cyOff = parseFloatValue(vig, @"centerOffsetYU", 12.0) * u;
                CGFloat inR = parseFloatValue(vig, @"innerRU", 24.0) * u;
                CGFloat outF = parseFloatValue(vig, @"outerFrac", 0.64);
                fillRadialGradient(ctx, CGPointMake(cx, heroY + cyOff), inR,
                                   CGPointMake(cx, h * 0.5), MAX(w, h) * outF, vCols, vLocs, vn);
            }
        }

        if (layers.count) {
            [self drawArtworkLayers:layers underVignette:NO ctx:ctx full:full ctrl:ctrl ctrlTopLocal:ctrlTopLocal heroY:heroY u:u];
        }

        // Optional decorative speaker micro-dots
        NSDictionary *dots = [_backdropSpec[@"speakerDots"] isKindOfClass:[NSDictionary class]] ? _backdropSpec[@"speakerDots"] : nil;
        if (dots) {
            DmRGBA darkDot = rgba(0x000000, 0.45), hiDot = rgba(0xFFFFFF, 0.16);
            parseColorValue(dots[@"dark"], &darkDot);
            parseColorValue(dots[@"highlight"], &hiDot);
            CGFloat sxList[2] = { cx - 146.0 * u, cx + 118.0 * u };
            for (int si = 0; si < 2; si++) {
                for (int r = 0; r < 2; r++) {
                    for (int c = 0; c < 4; c++) {
                        CGFloat dx = sxList[si] + c * 8.0 * u;
                        CGFloat dy = ctrlTopLocal + (19.0 + r * 8.0) * u;
                        CGContextSetFillColorWithColor(ctx, uiColor(darkDot).CGColor);
                        CGContextFillEllipseInRect(ctx, CGRectMake(dx - 1.8 * u, dy - 1.8 * u, 3.6 * u, 3.6 * u));
                        CGContextSetFillColorWithColor(ctx, uiColor(hiDot).CGColor);
                        CGContextFillEllipseInRect(ctx, CGRectMake(dx - 1.4 * u, dy + 1.0 * u - 1.4 * u, 2.8 * u, 2.8 * u));
                    }
                }
            }
        }

        // 2. Clean 1px seam + subtle 10pt cast shadow directly beneath the top game viewport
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

        // 7. Tight cross-shaped D-pad cutout well
        if (_geom.showFull) {
            CGPoint dp = CGPointMake(_geom.dpadCenter.x - ox, _geom.dpadCenter.y - oy + 1.2);
            CGPathRef wp = createDpadCrossPath(dp, _geom.dpadR + 3.2, _geom.dpadArmW * 0.96 + 3.2, 7.5 * u);
            CGContextSetFillColorWithColor(ctx, uiColor(_pal.wellDark).CGColor);
            CGContextAddPath(ctx, wp);
            CGContextFillPath(ctx);
            CGPathRelease(wp);
        }
    }];
}

- (UIImage *)renderStickWell {
    CGFloat sr = _geom.stickRingR;
    CGFloat pad = 8.0;
    CGSize sz = CGSizeMake((sr + pad) * 2.0, (sr + pad) * 2.0);
    CGPoint sc = CGPointMake(sz.width * 0.5, sz.height * 0.5);
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = _scale;
    fmt.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:sz format:fmt];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *rc) {
        CGContextRef ctx = rc.CGContext;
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
        CGContextSaveGState(ctx);
        CGRect spRect = CGRectMake(cc.x - r * 0.72, cc.y - r * 0.34 - r * 0.42, r * 1.44, r * 0.84);
        CGContextAddEllipseInRect(ctx, spRect);
        CGContextClip(ctx);
        DmRGBA sCols[2] = { rgba(0xFFFFFF, _pal.lightGlossCap ? 0.88 : 0.28), rgba(0xFFFFFF, 0.0) };
        CGFloat sLocs[2] = { 0.0, 1.0 };
        fillLinearGradient(ctx, CGPointMake(cc.x, cc.y - r), CGPointMake(cc.x, cc.y), sCols, sLocs, 2);
        CGContextRestoreGState(ctx);
        CGContextRestoreGState(ctx);

        DmRGBA stroke = _pal.capBorder;
        CGFloat lw = 1.3;
        if (_pal.hasFaceRings && bit >= DM_DS_BIT_A && bit <= DM_DS_BIT_Y) {
            stroke = (bit == DM_DS_BIT_A) ? _pal.ringA : (bit == DM_DS_BIT_B) ? _pal.ringB : (bit == DM_DS_BIT_X) ? _pal.ringX : _pal.ringY;
            lw = 2.2;
        }
        CGContextSetStrokeColorWithColor(ctx, uiColor(stroke).CGColor);
        CGContextSetLineWidth(ctx, lw);
        CGContextStrokeEllipseInRect(ctx, CGRectMake(cc.x - (r - 0.8), cc.y - (r - 0.8), (r - 0.8) * 2, (r - 0.8) * 2));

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

        CGContextSaveGState(ctx);
        CGContextSetShadowWithColor(ctx, CGSizeMake(0, 3.2), 5.0, [UIColor colorWithWhite:0 alpha:0.52].CGColor);
        CGContextSetFillColorWithColor(ctx, uiColor(_pal.dpadTop).CGColor);
        CGContextAddPath(ctx, cp);
        CGContextFillPath(ctx);
        CGContextRestoreGState(ctx);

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

        CGContextSaveGState(ctx);
        CGFloat pr = armW * 0.52;
        CGContextAddEllipseInRect(ctx, CGRectMake(cc.x - pr, cc.y - pr, pr * 2, pr * 2));
        CGContextClip(ctx);
        DmRGBA pCols[2] = { rgba(0x000000, 0.24), rgba(0xFFFFFF, 0.06) };
        fillRadialGradient(ctx, CGPointMake(cc.x, cc.y + 2.0), 1.0, cc, pr * 1.1, pCols, locs, 2);
        CGContextRestoreGState(ctx);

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

    static NSString *const faceLabels[4] = { @"A", @"B", @"X", @"Y" };
    for (int b = DM_DS_BIT_A; b <= DM_DS_BIT_Y; b++) {
        _btnIdle[b] = [self renderCircleButton:b radius:_geom.faceR label:faceLabels[b] fontSize:22.0 * u down:NO];
        _btnDown[b] = [self renderCircleButton:b radius:_geom.faceR label:faceLabels[b] fontSize:22.0 * u down:YES];
        [self placeSpriteLayer:_btnLayer[b] image:_btnIdle[b] center:[self facePoint:b]];
        _btnLayer[b].hidden = NO;
    }

    _btnIdle[DM_DS_BIT_LS] = [self renderCircleButton:DM_DS_BIT_LS radius:_geom.l3R label:@"L3" fontSize:12.5 * u down:NO];
    _btnDown[DM_DS_BIT_LS] = [self renderCircleButton:DM_DS_BIT_LS radius:_geom.l3R label:@"L3" fontSize:12.5 * u down:YES];
    [self placeSpriteLayer:_btnLayer[DM_DS_BIT_LS] image:_btnIdle[DM_DS_BIT_LS] center:_geom.l3Center];
    _btnLayer[DM_DS_BIT_LS].hidden = !_geom.showFull;

    _btnIdle[DM_DS_BIT_RS] = [self renderCircleButton:DM_DS_BIT_RS radius:_geom.r3R label:@"R3" fontSize:12.5 * u down:NO];
    _btnDown[DM_DS_BIT_RS] = [self renderCircleButton:DM_DS_BIT_RS radius:_geom.r3R label:@"R3" fontSize:12.5 * u down:YES];
    [self placeSpriteLayer:_btnLayer[DM_DS_BIT_RS] image:_btnIdle[DM_DS_BIT_RS] center:_geom.r3Center];
    _btnLayer[DM_DS_BIT_RS].hidden = !_geom.showFull;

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

    _btnIdle[DM_DS_BIT_MINUS] = [self renderPillButton:_geom.minusRect.size label:@"−" fontSize:17.5 * u down:NO];
    _btnDown[DM_DS_BIT_MINUS] = [self renderPillButton:_geom.minusRect.size label:@"−" fontSize:17.5 * u down:YES];
    [self placeSpriteLayer:_btnLayer[DM_DS_BIT_MINUS] image:_btnIdle[DM_DS_BIT_MINUS] center:CGPointMake(CGRectGetMidX(_geom.minusRect), CGRectGetMidY(_geom.minusRect))];

    _btnIdle[DM_DS_BIT_PLUS] = [self renderPillButton:_geom.plusRect.size label:@"+" fontSize:17.5 * u down:NO];
    _btnDown[DM_DS_BIT_PLUS] = [self renderPillButton:_geom.plusRect.size label:@"+" fontSize:17.5 * u down:YES];
    [self placeSpriteLayer:_btnLayer[DM_DS_BIT_PLUS] image:_btnIdle[DM_DS_BIT_PLUS] center:CGPointMake(CGRectGetMidX(_geom.plusRect), CGRectGetMidY(_geom.plusRect))];

    _btnIdle[SKIN_BTN_GEAR] = [self renderGearButton:17.0 * u down:NO];
    _btnDown[SKIN_BTN_GEAR] = [self renderGearButton:17.0 * u down:YES];
    [self placeSpriteLayer:_btnLayer[SKIN_BTN_GEAR] image:_btnIdle[SKIN_BTN_GEAR] center:CGPointMake(CGRectGetMidX(_geom.gearRect), CGRectGetMidY(_geom.gearRect))];

    for (int s = 0; s < 5; s++) _dpadImg[s] = [self renderDpadState:s];
    [self placeSpriteLayer:_dpadLayer image:_dpadImg[0] center:_geom.dpadCenter];
    _dpadLayer.hidden = !_geom.showFull;

    _stickWellImg = [self renderStickWell];
    [self placeSpriteLayer:_stickWellLayer image:_stickWellImg center:_geom.stickCenter];
    _stickKnobIdle = [self renderStickKnobHeld:NO];
    _stickKnobHeld = [self renderStickKnobHeld:YES];
    [self placeSpriteLayer:_stickKnobLayer image:_stickKnobIdle center:_geom.stickCenter];
    _stickStemLayer.lineWidth = _geom.stickKnobR * 0.44;
    _stickStemLayer.path = NULL;
}

- (void)updateButtons:(uint64_t)buttons
    stickCenterOffset:(CGPoint)stickCenterOffset
          stickOffset:(CGPoint)stickOffset
            stickHeld:(BOOL)stickHeld
           gearActive:(BOOL)gearActive {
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

    CGPoint base = CGPointMake(_geom.stickCenter.x + stickCenterOffset.x, _geom.stickCenter.y + stickCenterOffset.y);
    CGPoint kx = CGPointMake(base.x + stickOffset.x, base.y + stickOffset.y);
    _stickWellLayer.position = base;
    _stickKnobLayer.position = kx;
    if (!_stateInitialized || stickHeld != _lastStickHeld) {
        UIImage *img = stickHeld ? _stickKnobHeld : _stickKnobIdle;
        if (img) _stickKnobLayer.contents = (__bridge id)img.CGImage;
    }
    if (hypot(stickOffset.x, stickOffset.y) > 1.5) {
        CGMutablePathRef sp = CGPathCreateMutable();
        CGPathMoveToPoint(sp, NULL, base.x, base.y);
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
