/* Frosted-glass floating Save States dock over the live game (iOS, iPadOS & iPhone Duo).
 * Supports both touch and full gamepad navigation:
 *   - Touch: tap screenshot to load, tap + / header Save to save, press-and-hold for Overwrite/Delete, tap outside dock to dismiss.
 *   - Gamepad: ZL+ZR+Minus toggles dock; D-pad/Left Stick glides focus ring; A loads/saves; X quick-saves; Y or hold A for Overwrite/Delete; B dismisses.
 */
#import "TOTKSaveStatesOverlay.h"
#import <QuartzCore/QuartzCore.h>
#include "savestate.h"

static const uint64_t kSSBtnA     = 1ULL << 0;
static const uint64_t kSSBtnB     = 1ULL << 1;
static const uint64_t kSSBtnX     = 1ULL << 2;
static const uint64_t kSSBtnY     = 1ULL << 3;
static const uint64_t kSSBtnLeft  = 1ULL << 12;
static const uint64_t kSSBtnUp    = 1ULL << 13;
static const uint64_t kSSBtnRight = 1ULL << 14;
static const uint64_t kSSBtnDown  = 1ULL << 15;

static NSString *ssRelativeTime(uint64_t tsUnix) {
    if (tsUnix == 0) return @"Saved";
    NSTimeInterval dt = [[NSDate date] timeIntervalSince1970] - (double)tsUnix;
    if (dt < 0) dt = 0;
    if (dt < 10) return @"Just now";
    if (dt < 60) return [NSString stringWithFormat:@"%ds ago", (int)dt];
    if (dt < 3600) return [NSString stringWithFormat:@"%dm ago", (int)(dt / 60)];
    if (dt < 86400) return [NSString stringWithFormat:@"%dh ago", (int)(dt / 3600)];
    int days = (int)(dt / 86400);
    return days == 1 ? @"1d ago" : [NSString stringWithFormat:@"%dd ago", days];
}

#pragma mark - Slot Card

@interface TOTKSaveSlotCard : UIControl <UIContextMenuInteractionDelegate>
@property (nonatomic) dm_ss_slot_info_t info;
@property (nonatomic) BOOL isBusy;
@property (nonatomic) BOOL gamepadFocused;
@property (nonatomic, copy) void (^onTap)(int slot);
@property (nonatomic, copy) void (^onOverwrite)(int slot);
@property (nonatomic, copy) void (^onDelete)(int slot);
- (void)configureWithInfo:(dm_ss_slot_info_t)info busy:(BOOL)busy;
- (void)setGamepadFocused:(BOOL)gamepadFocused animated:(BOOL)animated;
- (void)flashConfirm;
@end

@implementation TOTKSaveSlotCard {
    UIView *_clipView;
    UIView *_emptyBg;
    UIImageView *_plusView;
    UIImageView *_imageView;
    CAGradientLayer *_fallbackGrad;
    UIImageView *_fallbackIcon;
    CAGradientLayer *_scrimGrad;
    UIView *_slotPill;
    UILabel *_slotPillLabel;
    UILabel *_titleLabel;
    UIView *_flashView;
    UIView *_busyScrim;
    UIActivityIndicatorView *_spinner;
    CAShapeLayer *_borderLayer;
    UIContextMenuInteraction *_ctxInteraction;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.backgroundColor = UIColor.clearColor;
    self.clipsToBounds = NO;

    _clipView = [[UIView alloc] initWithFrame:self.bounds];
    _clipView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _clipView.userInteractionEnabled = NO;
    _clipView.clipsToBounds = YES;
    _clipView.layer.cornerRadius = 12.0;
    _clipView.layer.cornerCurve = kCACornerCurveContinuous;
    [self addSubview:_clipView];

    _emptyBg = [[UIView alloc] initWithFrame:_clipView.bounds];
    _emptyBg.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _emptyBg.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.065];
    [_clipView addSubview:_emptyBg];

    UIImageSymbolConfiguration *plusCfg = [UIImageSymbolConfiguration configurationWithPointSize:20 weight:UIImageSymbolWeightMedium];
    _plusView = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"plus" withConfiguration:plusCfg]];
    _plusView.tintColor = [UIColor colorWithWhite:1.0 alpha:0.78];
    _plusView.contentMode = UIViewContentModeCenter;
    [_clipView addSubview:_plusView];

    _fallbackGrad = [CAGradientLayer layer];
    _fallbackGrad.colors = @[
        (id)[UIColor colorWithRed:0.15 green:0.16 blue:0.20 alpha:1.0].CGColor,
        (id)[UIColor colorWithRed:0.07 green:0.075 blue:0.095 alpha:1.0].CGColor,
    ];
    _fallbackGrad.startPoint = CGPointMake(0, 0);
    _fallbackGrad.endPoint = CGPointMake(1, 1);
    [_clipView.layer addSublayer:_fallbackGrad];

    UIImageSymbolConfiguration *padCfg = [UIImageSymbolConfiguration configurationWithPointSize:22 weight:UIImageSymbolWeightRegular];
    _fallbackIcon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"gamecontroller.fill" withConfiguration:padCfg]];
    _fallbackIcon.tintColor = [UIColor colorWithWhite:1.0 alpha:0.24];
    _fallbackIcon.contentMode = UIViewContentModeCenter;
    _fallbackIcon.frame = _clipView.bounds;
    _fallbackIcon.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_clipView addSubview:_fallbackIcon];

    _imageView = [[UIImageView alloc] initWithFrame:_clipView.bounds];
    _imageView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _imageView.contentMode = UIViewContentModeScaleAspectFill;
    _imageView.clipsToBounds = YES;
    [_clipView addSubview:_imageView];

    _scrimGrad = [CAGradientLayer layer];
    _scrimGrad.colors = @[
        (id)UIColor.clearColor.CGColor,
        (id)UIColor.clearColor.CGColor,
        (id)[UIColor colorWithWhite:0.0 alpha:0.80].CGColor,
    ];
    _scrimGrad.locations = @[@0.0, @0.42, @1.0];
    _scrimGrad.startPoint = CGPointMake(0.5, 0.0);
    _scrimGrad.endPoint = CGPointMake(0.5, 1.0);
    [_clipView.layer addSublayer:_scrimGrad];

    _slotPill = [UIView new];
    _slotPill.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.56];
    _slotPill.layer.cornerCurve = kCACornerCurveContinuous;
    [_clipView addSubview:_slotPill];

    _slotPillLabel = [UILabel new];
    _slotPillLabel.font = [UIFont systemFontOfSize:9.5 weight:UIFontWeightBold];
    _slotPillLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.88];
    _slotPillLabel.textAlignment = NSTextAlignmentCenter;
    [_slotPill addSubview:_slotPillLabel];

    _titleLabel = [UILabel new];
    _titleLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
    _titleLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.95];
    _titleLabel.numberOfLines = 1;
    _titleLabel.layer.shadowColor = UIColor.blackColor.CGColor;
    _titleLabel.layer.shadowOpacity = 0.65f;
    _titleLabel.layer.shadowRadius = 2.0;
    _titleLabel.layer.shadowOffset = CGSizeMake(0, 1);
    [_clipView addSubview:_titleLabel];

    _flashView = [[UIView alloc] initWithFrame:_clipView.bounds];
    _flashView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _flashView.backgroundColor = UIColor.whiteColor;
    _flashView.alpha = 0.0;
    [_clipView addSubview:_flashView];

    _busyScrim = [[UIView alloc] initWithFrame:_clipView.bounds];
    _busyScrim.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _busyScrim.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.52];
    _busyScrim.hidden = YES;
    [_clipView addSubview:_busyScrim];

    _spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    _spinner.color = UIColor.whiteColor;
    _spinner.hidesWhenStopped = YES;
    [_busyScrim addSubview:_spinner];

    _borderLayer = [CAShapeLayer layer];
    _borderLayer.fillColor = UIColor.clearColor.CGColor;
    [_clipView.layer addSublayer:_borderLayer];

    _ctxInteraction = [[UIContextMenuInteraction alloc] initWithDelegate:self];
    [self addInteraction:_ctxInteraction];

    [self addTarget:self action:@selector(handleTap) forControlEvents:UIControlEventTouchUpInside];
    return self;
}

- (void)updateBorderPath {
    CGRect b = self.bounds;
    CGFloat inset = 0.5;
    CGFloat radius = MAX(0.0, 12.0 - inset);
    _borderLayer.frame = b;
    _borderLayer.path = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(b, inset, inset) cornerRadius:radius].CGPath;
}

- (void)updateFocusStyling {
    BOOL occupied = _info.occupied != 0;
    if (_gamepadFocused) {
        _borderLayer.strokeColor = UIColor.clearColor.CGColor;
        _borderLayer.lineWidth = 0.0;
        _borderLayer.lineDashPattern = nil;
        _plusView.tintColor = [UIColor colorWithWhite:1.0 alpha:0.98];
        _titleLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.98];
        if (occupied) {
            CGFloat imgAlpha = _info.live_session ? 1.0 : 0.90;
            _imageView.alpha = imgAlpha;
            _fallbackIcon.alpha = imgAlpha;
        }
    } else {
        if (occupied) {
            _borderLayer.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.20].CGColor;
            _borderLayer.lineWidth = 1.0;
            _borderLayer.lineDashPattern = nil;
            CGFloat imgAlpha = _info.live_session ? 0.80 : 0.70;
            _imageView.alpha = imgAlpha;
            _fallbackIcon.alpha = imgAlpha;
            _titleLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.84];
        } else {
            _borderLayer.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.24].CGColor;
            _borderLayer.lineWidth = 1.0;
            _borderLayer.lineDashPattern = @[@5, @4];
            _plusView.tintColor = [UIColor colorWithWhite:1.0 alpha:0.72];
            _titleLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.56];
        }
    }
    [self updateBorderPath];
}

- (CGAffineTransform)restingTransform {
    return _gamepadFocused ? CGAffineTransformMakeScale(1.032, 1.032) : CGAffineTransformIdentity;
}

- (void)setGamepadFocused:(BOOL)gamepadFocused {
    [self setGamepadFocused:gamepadFocused animated:YES];
}

- (void)setGamepadFocused:(BOOL)gamepadFocused animated:(BOOL)animated {
    _gamepadFocused = gamepadFocused;
    [self updateFocusStyling];
    CGAffineTransform target = self.highlighted ? CGAffineTransformMakeScale(0.955, 0.955) : [self restingTransform];
    if (animated) {
        [UIView animateWithDuration:0.24
                              delay:0.0
             usingSpringWithDamping:0.80
              initialSpringVelocity:0.0
                            options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                         animations:^{ self.transform = target; }
                         completion:nil];
    } else {
        self.transform = target;
    }
}

- (void)flashConfirm {
    _flashView.alpha = 0.34;
    CGAffineTransform rest = [self restingTransform];
    self.transform = CGAffineTransformScale(rest, 0.955, 0.955);
    [UIView animateWithDuration:0.18
                          delay:0.0
         usingSpringWithDamping:0.78
          initialSpringVelocity:0.0
                        options:UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        self->_flashView.alpha = 0.0;
        self.transform = rest;
    } completion:nil];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    _fallbackGrad.frame = b;
    _scrimGrad.frame = b;
    _plusView.frame = CGRectMake(0, 2, b.size.width, b.size.height - 18);

    [_slotPillLabel sizeToFit];
    CGFloat pillW = MAX(42.0, ceil(_slotPillLabel.bounds.size.width) + 14.0);
    CGFloat pillH = 17.0;
    _slotPill.frame = CGRectMake(7.0, 7.0, pillW, pillH);
    _slotPill.layer.cornerRadius = pillH / 2.0;
    _slotPillLabel.frame = _slotPill.bounds;

    _titleLabel.frame = CGRectMake(8.0, b.size.height - 21.0, b.size.width - 16.0, 15.0);
    _spinner.center = CGPointMake(b.size.width / 2.0, b.size.height / 2.0);
    [self updateBorderPath];
}

- (void)configureWithInfo:(dm_ss_slot_info_t)info busy:(BOOL)busy {
    _info = info;
    _isBusy = busy;

    BOOL occupied = info.occupied != 0;
    _emptyBg.hidden = occupied;
    _plusView.hidden = occupied;

    _fallbackGrad.hidden = !occupied;
    _fallbackIcon.hidden = !occupied;
    _imageView.hidden = !occupied;
    _scrimGrad.hidden = !occupied;

    if (occupied) {
        UIImage *img = info.thumb_path[0] ? [UIImage imageWithContentsOfFile:@(info.thumb_path)] : nil;
        _imageView.image = img;
        _fallbackIcon.hidden = (img != nil);
        _slotPillLabel.text = [NSString stringWithFormat:@"Slot %d", info.slot];
        _slotPill.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.56];
        _titleLabel.text = ssRelativeTime(info.timestamp_unix);
    } else {
        _imageView.image = nil;
        _slotPillLabel.text = @"New";
        _slotPill.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
        _titleLabel.text = @"Save State";
    }

    _busyScrim.hidden = !busy;
    if (busy) [_spinner startAnimating];
    else [_spinner stopAnimating];

    [self updateFocusStyling];
    [self setNeedsLayout];
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    CGAffineTransform target = highlighted ? CGAffineTransformMakeScale(0.955, 0.955) : [self restingTransform];
    [UIView animateWithDuration:0.11 animations:^{
        self.transform = target;
        self->_flashView.alpha = highlighted ? 0.16 : 0.0;
    }];
}

- (void)handleTap {
    if (_isBusy) return;
    [self flashConfirm];
    if (self.onTap) self.onTap(_info.slot);
}

#pragma mark - UIContextMenuInteractionDelegate

- (UIContextMenuConfiguration *)contextMenuInteraction:(UIContextMenuInteraction *)interaction
                        configurationForMenuAtLocation:(CGPoint)location {
    (void)interaction; (void)location;
    if (!_info.occupied || _isBusy) return nil;
    int slot = _info.slot;
    __weak TOTKSaveSlotCard *weakSelf = self;
    return [UIContextMenuConfiguration configurationWithIdentifier:nil
                                                   previewProvider:nil
                                                    actionProvider:^UIMenu *(NSArray<UIMenuElement *> *suggested) {
        (void)suggested;
        UIAction *overwrite = [UIAction actionWithTitle:@"Overwrite"
                                                  image:[UIImage systemImageNamed:@"arrow.triangle.2.circlepath"]
                                             identifier:nil
                                                handler:^(__kindof UIAction *action) {
            (void)action;
            if (weakSelf.onOverwrite) weakSelf.onOverwrite(slot);
        }];
        UIAction *del = [UIAction actionWithTitle:@"Delete"
                                            image:[UIImage systemImageNamed:@"trash"]
                                       identifier:nil
                                          handler:^(__kindof UIAction *action) {
            (void)action;
            if (weakSelf.onDelete) weakSelf.onDelete(slot);
        }];
        del.attributes = UIMenuElementAttributesDestructive;
        return [UIMenu menuWithTitle:@"" children:@[overwrite, del]];
    }];
}

- (UITargetedPreview *)contextMenuInteraction:(UIContextMenuInteraction *)interaction
    previewForHighlightingMenuWithConfiguration:(UIContextMenuConfiguration *)configuration {
    (void)interaction; (void)configuration;
    UIPreviewParameters *params = [UIPreviewParameters new];
    params.backgroundColor = UIColor.clearColor;
    params.visiblePath = [UIBezierPath bezierPathWithRoundedRect:_clipView.bounds cornerRadius:12.0];
    return [[UITargetedPreview alloc] initWithView:_clipView parameters:params];
}

@end

#pragma mark - Async Bridge

typedef void (^TOTKSSCallbackBlock)(int slot, int isLoad, int ok, NSString *msg);

static void totk_ss_ios_bridge_cb(int slot, int is_load, int ok, const char *msg, void *user) {
    if (!user) return;
    TOTKSSCallbackBlock block = (__bridge_transfer TOTKSSCallbackBlock)user;
    NSString *text = (msg && *msg) ? [NSString stringWithUTF8String:msg] : (ok ? @"Done" : @"Failed");
    dispatch_async(dispatch_get_main_queue(), ^{
        block(slot, is_load, ok, text);
    });
}

#pragma mark - Overlay View Controller

@interface TOTKSaveStatesPassThroughView : UIView
@property (nonatomic, copy) BOOL (^shouldPassThroughPoint)(CGPoint point);
@end

@implementation TOTKSaveStatesPassThroughView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.shouldPassThroughPoint && self.shouldPassThroughPoint(point)) {
        return nil;
    }
    return [super hitTest:point withEvent:event];
}
@end

@implementation TOTKSaveStatesOverlayController {
    UIView *_dismissArea;
    UIView *_fadeView;
    CAGradientLayer *_fadeGrad;

    UIView *_dockWrap;
    UIVisualEffectView *_dockBlur;
    UIView *_dockTint;
    CAShapeLayer *_dockBorder;
    UILabel *_headerTitleLabel;
    UILabel *_headerHintLabel;
    UIButton *_headerSaveBtn;
    UIView *_bannerPill;
    UILabel *_bannerLabel;

    UIView *_actionPillWrap;
    UIVisualEffectView *_actionPill;
    UIButton *_overwriteBtn;
    UIButton *_deleteBtn;

    UIScrollView *_scrollView;
    UIView *_focusRingView;
    NSMutableArray<TOTKSaveSlotCard *> *_cards;
    int _firstEmptySlot;
    int _busySlot;
    NSString *_statusText;
    BOOL _statusError;
    BOOL _didAnimateIn;
    BOOL _dismissing;

    BOOL _inputHeld;
    NSInteger _focusIndex;
    int _actionSlot;
    int _actionSel;
    NSTimer *_padTimer;
    uint64_t _prevBtn;
    BOOL _pollReady;
    int _navDir;
    CFTimeInterval _navNextTime;
    CFTimeInterval _aDownTime;
    BOOL _aHoldFired;
}

- (instancetype)init {
    if ((self = [super initWithNibName:nil bundle:nil])) {
        self.modalPresentationStyle = UIModalPresentationOverFullScreen;
        self.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
        _cards = [NSMutableArray array];
        _busySlot = -1;
        _focusIndex = -1;
    }
    return self;
}

- (void)dealloc {
    [self stopGamepad];
}

- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }

- (UIButton *)makePillButtonWithTitle:(NSString *)title symbol:(NSString *)symbol action:(SEL)action {
    UIButtonConfiguration *cfg = [UIButtonConfiguration plainButtonConfiguration];
    cfg.title = title;
    UIImageSymbolConfiguration *symCfg = [UIImageSymbolConfiguration configurationWithPointSize:12 weight:UIImageSymbolWeightSemibold];
    cfg.image = [UIImage systemImageNamed:symbol withConfiguration:symCfg];
    cfg.imagePadding = 5.0;
    cfg.contentInsets = NSDirectionalEdgeInsetsMake(7.0, 13.0, 7.0, 13.0);
    cfg.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    cfg.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *incoming) {
        NSMutableDictionary *d = [incoming mutableCopy];
        d[NSFontAttributeName] = [UIFont systemFontOfSize:12.5 weight:UIFontWeightSemibold];
        return d;
    };
    UIButton *btn = [UIButton buttonWithConfiguration:cfg primaryAction:nil];
    [btn addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return btn;
}

- (void)loadView {
    TOTKSaveStatesPassThroughView *root = [[TOTKSaveStatesPassThroughView alloc] initWithFrame:CGRectZero];
    root.backgroundColor = UIColor.clearColor;
    __weak TOTKSaveStatesOverlayController *weakSelf = self;
    root.shouldPassThroughPoint = ^BOOL(CGPoint pt) {
        TOTKSaveStatesOverlayController *s = weakSelf;
        if (!s) return YES;
        if (CGRectContainsPoint(s->_dockWrap.frame, pt)) return NO;
        if (!s->_actionPillWrap.hidden && CGRectContainsPoint(s->_actionPillWrap.frame, pt)) return NO;
        CGRect b = s.view.bounds;
        CGRect gameRect = [s gameViewportRectInView:s.view];
        BOOL isSplitDSMode = (CGRectGetMaxY(gameRect) < b.size.height - 60.0);
        if (isSplitDSMode) {
            return pt.y >= CGRectGetMaxY(gameRect);
        }
        BOOL inTouchSideBand = (pt.y >= b.size.height * 0.36) &&
                               (pt.x < b.size.width * 0.26 || pt.x > b.size.width * 0.74);
        return inTouchSideBand;
    };
    self.view = root;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;

    _dismissArea = [[UIView alloc] initWithFrame:self.view.bounds];
    _dismissArea.backgroundColor = [UIColor colorWithWhite:0 alpha:0.001];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleBackgroundTap)];
    tap.cancelsTouchesInView = NO;
    [_dismissArea addGestureRecognizer:tap];
    [self.view addSubview:_dismissArea];

    _fadeView = [UIView new];
    _fadeView.userInteractionEnabled = NO;
    _fadeGrad = [CAGradientLayer layer];
    _fadeGrad.colors = @[
        (id)UIColor.clearColor.CGColor,
        (id)[UIColor colorWithWhite:0.0 alpha:0.44].CGColor,
    ];
    _fadeGrad.locations = @[@0.0, @1.0];
    _fadeGrad.startPoint = CGPointMake(0.5, 0.0);
    _fadeGrad.endPoint = CGPointMake(0.5, 1.0);
    [_fadeView.layer addSublayer:_fadeGrad];
    [self.view addSubview:_fadeView];

    _dockWrap = [UIView new];
    _dockWrap.backgroundColor = UIColor.clearColor;
    _dockWrap.layer.shadowColor = UIColor.blackColor.CGColor;
    _dockWrap.layer.shadowOpacity = 0.48f;
    _dockWrap.layer.shadowRadius = 22.0;
    _dockWrap.layer.shadowOffset = CGSizeMake(0, 8);
    [self.view addSubview:_dockWrap];

    _dockBlur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    _dockBlur.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _dockBlur.clipsToBounds = YES;
    _dockBlur.layer.cornerRadius = 20.0;
    _dockBlur.layer.cornerCurve = kCACornerCurveContinuous;
    [_dockWrap addSubview:_dockBlur];

    _dockTint = [UIView new];
    _dockTint.userInteractionEnabled = NO;
    _dockTint.backgroundColor = [UIColor colorWithRed:0.07 green:0.075 blue:0.095 alpha:0.72];
    [_dockBlur.contentView addSubview:_dockTint];

    _dockBorder = [CAShapeLayer layer];
    _dockBorder.fillColor = UIColor.clearColor.CGColor;
    _dockBorder.strokeColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
    _dockBorder.lineWidth = 1.0;
    [_dockBlur.layer addSublayer:_dockBorder];

    _headerTitleLabel = [UILabel new];
    _headerTitleLabel.text = @"Save States";
    _headerTitleLabel.font = [UIFont systemFontOfSize:14.5 weight:UIFontWeightSemibold];
    _headerTitleLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.94];
    [_dockBlur.contentView addSubview:_headerTitleLabel];

    _bannerPill = [UIView new];
    _bannerPill.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
    _bannerPill.clipsToBounds = YES;
    _bannerPill.hidden = YES;
    _bannerPill.userInteractionEnabled = NO;
    _bannerLabel = [UILabel new];
    _bannerLabel.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightSemibold];
    _bannerLabel.textColor = UIColor.whiteColor;
    [_bannerPill addSubview:_bannerLabel];
    [_dockBlur.contentView addSubview:_bannerPill];

    _headerHintLabel = [UILabel new];
    _headerHintLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightMedium];
    _headerHintLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.62];
    _headerHintLabel.textAlignment = NSTextAlignmentRight;
    [_dockBlur.contentView addSubview:_headerHintLabel];

    UIButtonConfiguration *saveCfg = [UIButtonConfiguration plainButtonConfiguration];
    saveCfg.title = @"Save";
    UIImageSymbolConfiguration *sSym = [UIImageSymbolConfiguration configurationWithPointSize:10.5 weight:UIImageSymbolWeightBold];
    saveCfg.image = [UIImage systemImageNamed:@"plus" withConfiguration:sSym];
    saveCfg.imagePadding = 4.0;
    saveCfg.baseForegroundColor = [UIColor colorWithWhite:1.0 alpha:0.92];
    saveCfg.background.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
    saveCfg.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    saveCfg.contentInsets = NSDirectionalEdgeInsetsMake(4.0, 10.0, 4.0, 10.0);
    saveCfg.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *incoming) {
        NSMutableDictionary *d = [incoming mutableCopy];
        d[NSFontAttributeName] = [UIFont systemFontOfSize:11.5 weight:UIFontWeightSemibold];
        return d;
    };
    _headerSaveBtn = [UIButton buttonWithConfiguration:saveCfg primaryAction:nil];
    [_headerSaveBtn addTarget:self action:@selector(headerSaveTapped) forControlEvents:UIControlEventTouchUpInside];
    [_dockBlur.contentView addSubview:_headerSaveBtn];

    _scrollView = [UIScrollView new];
    _scrollView.showsHorizontalScrollIndicator = NO;
    _scrollView.showsVerticalScrollIndicator = NO;
    _scrollView.alwaysBounceHorizontal = YES;
    _scrollView.clipsToBounds = YES;
    _scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    [_dockBlur.contentView addSubview:_scrollView];

    _focusRingView = [UIView new];
    _focusRingView.userInteractionEnabled = NO;
    _focusRingView.backgroundColor = UIColor.clearColor;
    _focusRingView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.98].CGColor;
    _focusRingView.layer.borderWidth = 2.5;
    _focusRingView.layer.cornerRadius = 13.5;
    _focusRingView.layer.cornerCurve = kCACornerCurveContinuous;
    _focusRingView.layer.shadowColor = [UIColor colorWithRed:0.55 green:0.85 blue:1.0 alpha:1.0].CGColor;
    _focusRingView.layer.shadowOpacity = 0.82f;
    _focusRingView.layer.shadowRadius = 10.0;
    _focusRingView.layer.shadowOffset = CGSizeZero;
    _focusRingView.layer.zPosition = 50.0;
    _focusRingView.alpha = 0.0;
    [_scrollView addSubview:_focusRingView];

    _actionPillWrap = [UIView new];
    _actionPillWrap.backgroundColor = UIColor.clearColor;
    _actionPillWrap.layer.shadowColor = UIColor.blackColor.CGColor;
    _actionPillWrap.layer.shadowOpacity = 0.45f;
    _actionPillWrap.layer.shadowRadius = 14.0;
    _actionPillWrap.layer.shadowOffset = CGSizeMake(0, 4);
    _actionPillWrap.hidden = YES;
    _actionPill = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    _actionPill.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    _actionPill.clipsToBounds = YES;
    _actionPill.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
    _actionPill.layer.borderWidth = 1.0;
    [_actionPillWrap addSubview:_actionPill];
    _overwriteBtn = [self makePillButtonWithTitle:@"Overwrite" symbol:@"arrow.triangle.2.circlepath" action:@selector(actionOverwriteTapped)];
    _deleteBtn = [self makePillButtonWithTitle:@"Delete" symbol:@"trash" action:@selector(actionDeleteTapped)];
    [_actionPill.contentView addSubview:_overwriteBtn];
    [_actionPill.contentView addSubview:_deleteBtn];
    [self.view addSubview:_actionPillWrap];

    [self reloadStrip];
    if (_cards.count > 0) {
        _focusIndex = 0;
        [self syncFocusUIAnimated:NO];
    }
    [self updateHeaderHints];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self startGamepad];
    if (!_didAnimateIn) {
        _didAnimateIn = YES;
        [self.view layoutIfNeeded];
        _dockWrap.alpha = 0.0;
        _dockWrap.transform = CGAffineTransformMakeTranslation(0, 32.0);
        _fadeView.alpha = 0.0;
        [UIView animateWithDuration:0.28
                              delay:0.0
             usingSpringWithDamping:0.86
              initialSpringVelocity:0.0
                            options:UIViewAnimationOptionAllowUserInteraction
                         animations:^{
            self->_dockWrap.alpha = 1.0;
            self->_dockWrap.transform = CGAffineTransformIdentity;
            self->_fadeView.alpha = 1.0;
        } completion:nil];
    }
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self stopGamepad];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self layoutStrip];
}

- (void)handleBackgroundTap {
    if (_actionSlot > 0) {
        [self closeActionPillAnimated:YES];
    } else {
        [self handleDismiss];
    }
}

- (void)presentInParentViewController:(UIViewController *)parent {
    if (!parent || self.parentViewController) return;
    [parent addChildViewController:self];
    self.view.frame = parent.view.bounds;
    self.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [parent.view addSubview:self.view];
    [self didMoveToParentViewController:parent];
    [self.view layoutIfNeeded];
}

- (void)handleDismiss {
    if (_dismissing) return;
    _dismissing = YES;
    [self stopGamepad];
    void (^cb)(void) = self.onDismiss;
    self.onDismiss = nil;
    if (self.parentViewController) {
        [UIView animateWithDuration:0.16 delay:0 options:UIViewAnimationOptionCurveEaseIn animations:^{
            self->_dockWrap.alpha = 0.0;
            self->_dockWrap.transform = CGAffineTransformMakeTranslation(0, 22.0);
            self->_fadeView.alpha = 0.0;
            self->_actionPillWrap.alpha = 0.0;
        } completion:^(BOOL finished) {
            (void)finished;
            [self willMoveToParentViewController:nil];
            [self.view removeFromSuperview];
            [self removeFromParentViewController];
            if (cb) cb();
        }];
    } else if (self.presentingViewController) {
        [UIView animateWithDuration:0.16 delay:0 options:UIViewAnimationOptionCurveEaseIn animations:^{
            self->_dockWrap.alpha = 0.0;
            self->_dockWrap.transform = CGAffineTransformMakeTranslation(0, 22.0);
            self->_fadeView.alpha = 0.0;
            self->_actionPillWrap.alpha = 0.0;
        } completion:nil];
        [self dismissViewControllerAnimated:YES completion:^{
            if (cb) cb();
        }];
    } else {
        if (cb) cb();
    }
}

- (void)dismissOverlay {
    [self handleDismiss];
}

- (void)headerSaveTapped {
    if (_busySlot >= 0) return;
    if (_firstEmptySlot > 0) {
        [self saveSlot:_firstEmptySlot];
    } else if (_cards.count > 0) {
        NSInteger idx = (_focusIndex >= 0 && _focusIndex < (NSInteger)_cards.count) ? _focusIndex : 0;
        if (_cards[idx].info.occupied) {
            [self openActionPillForSlot:_cards[idx].info.slot];
        }
    }
}

- (void)updateHeaderHints {
    BOOL showGamepadHints = (_focusIndex >= 0 || self.openedByGamepad);
    if (_actionSlot > 0) {
        _headerHintLabel.text = @"A  Confirm   •   B  Back";
        _headerHintLabel.hidden = NO;
        _headerSaveBtn.hidden = YES;
    } else if (showGamepadHints) {
        BOOL focusedEmpty = (_focusIndex >= 0 && _focusIndex < (NSInteger)_cards.count && !_cards[_focusIndex].info.occupied);
        _headerHintLabel.text = focusedEmpty ? @"A  Save   •   B  Close" : @"A  Load   •   X  Save";
        _headerHintLabel.hidden = NO;
        _headerSaveBtn.hidden = YES;
    } else {
        _headerHintLabel.hidden = YES;
        _headerSaveBtn.hidden = (_firstEmptySlot == 0 && _cards.count == 0);
    }
}

- (void)startGamepad {
    if (!_inputHeld) {
        dm_ss_input_hold(1);
        _inputHeld = YES;
    }
    _pollReady = NO;
    _navDir = 0;
    _aDownTime = 0;
    _aHoldFired = NO;
    [_padTimer invalidate];
    __weak TOTKSaveStatesOverlayController *weakSelf = self;
    _padTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 / 60.0 repeats:YES block:^(NSTimer *t) {
        (void)t;
        [weakSelf pollGamepad];
    }];
}

- (void)stopGamepad {
    [_padTimer invalidate];
    _padTimer = nil;
    if (_inputHeld) {
        dm_ss_input_hold(0);
        _inputHeld = NO;
    }
}

- (void)updateFocusRingAnimated:(BOOL)animated {
    if (_focusIndex < 0 || _focusIndex >= (NSInteger)_cards.count) {
        if (animated) {
            [UIView animateWithDuration:0.16 animations:^{ self->_focusRingView.alpha = 0.0; }];
        } else {
            _focusRingView.alpha = 0.0;
        }
        return;
    }
    TOTKSaveSlotCard *card = _cards[_focusIndex];
    CGRect targetBounds = CGRectMake(0, 0, card.bounds.size.width + 5.0, card.bounds.size.height + 5.0);
    CGPoint targetCenter = card.center;
    CGAffineTransform targetTransform = CGAffineTransformMakeScale(1.032, 1.032);
    BOOL wasHidden = (_focusRingView.alpha < 0.05);

    if (animated && !wasHidden) {
        [UIView animateWithDuration:0.24
                              delay:0.0
             usingSpringWithDamping:0.80
              initialSpringVelocity:0.0
                            options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            self->_focusRingView.bounds = targetBounds;
            self->_focusRingView.center = targetCenter;
            self->_focusRingView.transform = targetTransform;
            self->_focusRingView.alpha = 1.0;
        } completion:nil];
    } else {
        _focusRingView.bounds = targetBounds;
        _focusRingView.center = targetCenter;
        _focusRingView.transform = targetTransform;
        if (animated) {
            [UIView animateWithDuration:0.18 animations:^{ self->_focusRingView.alpha = 1.0; }];
        } else {
            _focusRingView.alpha = 1.0;
        }
    }
}

- (void)syncFocusUIAnimated:(BOOL)animated {
    for (NSInteger i = 0; i < (NSInteger)_cards.count; i++) {
        [_cards[i] setGamepadFocused:(i == _focusIndex) animated:animated];
    }
    [self updateFocusRingAnimated:animated];
    [self updateHeaderHints];
}

- (void)scrollToFocusedCardAnimated:(BOOL)animated {
    if (_focusIndex < 0 || _focusIndex >= (NSInteger)_cards.count) return;
    CGFloat viewW = _scrollView.bounds.size.width;
    CGFloat contentW = _scrollView.contentSize.width;
    if (viewW <= 0 || contentW <= viewW) return;
    TOTKSaveSlotCard *card = _cards[_focusIndex];
    CGFloat targetX = card.center.x - viewW / 2.0;
    CGFloat maxX = MAX(0.0, contentW - viewW);
    if (targetX < 0.0) targetX = 0.0;
    if (targetX > maxX) targetX = maxX;
    if (animated) {
        [UIView animateWithDuration:0.20 delay:0 options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction animations:^{
            self->_scrollView.contentOffset = CGPointMake(targetX, 0);
        } completion:nil];
    } else {
        _scrollView.contentOffset = CGPointMake(targetX, 0);
    }
}

- (void)moveFocusBy:(int)delta {
    NSInteger count = (NSInteger)_cards.count;
    if (count == 0) return;
    NSInteger cur = _focusIndex < 0 ? 0 : _focusIndex;
    NSInteger next = cur + delta;
    if (next < 0) next = 0;
    if (next >= count) next = count - 1;
    if (next != _focusIndex) {
        _focusIndex = next;
        [self syncFocusUIAnimated:YES];
        [self scrollToFocusedCardAnimated:YES];
        [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
    }
}

- (void)syncActionPillStyling {
    UIButtonConfiguration *owCfg = _overwriteBtn.configuration;
    owCfg.baseForegroundColor = (_actionSel == 0) ? UIColor.blackColor : UIColor.whiteColor;
    owCfg.background.backgroundColor = (_actionSel == 0) ? UIColor.whiteColor : [UIColor colorWithWhite:1 alpha:0.14];
    _overwriteBtn.configuration = owCfg;

    UIButtonConfiguration *delCfg = _deleteBtn.configuration;
    delCfg.baseForegroundColor = (_actionSel == 1) ? UIColor.whiteColor : [UIColor colorWithRed:1.0 green:0.42 blue:0.42 alpha:1.0];
    delCfg.background.backgroundColor = (_actionSel == 1)
        ? [UIColor colorWithRed:0.88 green:0.16 blue:0.20 alpha:1.0]
        : [UIColor colorWithWhite:1 alpha:0.14];
    _deleteBtn.configuration = delCfg;
}

- (void)openActionPillForSlot:(int)slot {
    _actionSlot = slot;
    _actionSel = 0;
    [self syncActionPillStyling];
    [self updateHeaderHints];
    _actionPillWrap.hidden = NO;
    [self layoutStrip];
    _actionPillWrap.alpha = 0.0;
    _actionPillWrap.transform = CGAffineTransformMakeScale(0.94, 0.94);
    [UIView animateWithDuration:0.22
                          delay:0.0
         usingSpringWithDamping:0.85
          initialSpringVelocity:0.0
                        options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        self->_actionPillWrap.alpha = 1.0;
        self->_actionPillWrap.transform = CGAffineTransformIdentity;
    } completion:nil];
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
}

- (void)closeActionPillAnimated:(BOOL)animated {
    if (_actionSlot == 0) return;
    _actionSlot = 0;
    [self updateHeaderHints];
    if (animated) {
        [UIView animateWithDuration:0.14 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
            self->_actionPillWrap.alpha = 0.0;
            self->_actionPillWrap.transform = CGAffineTransformMakeScale(0.94, 0.94);
        } completion:^(BOOL finished) {
            (void)finished;
            if (self->_actionSlot == 0) {
                self->_actionPillWrap.hidden = YES;
                self->_actionPillWrap.transform = CGAffineTransformIdentity;
                self->_actionPillWrap.alpha = 1.0;
            }
        }];
    } else {
        _actionPillWrap.hidden = YES;
        _actionPillWrap.transform = CGAffineTransformIdentity;
        _actionPillWrap.alpha = 1.0;
    }
}

- (void)actionOverwriteTapped {
    int slot = _actionSlot;
    [self closeActionPillAnimated:YES];
    if (slot > 0) [self saveSlot:slot];
}

- (void)actionDeleteTapped {
    int slot = _actionSlot;
    [self closeActionPillAnimated:YES];
    if (slot > 0) [self deleteSlot:slot];
}

- (void)pollGamepad {
    uint64_t b = 0;
    int32_t axes[4] = {0, 0, 0, 0};
    dm_ss_input_peek(&b, axes);

    CFTimeInterval now = CACurrentMediaTime();
    if (!_pollReady) {
        _prevBtn = b;
        _pollReady = YES;
        return;
    }

    uint64_t pressed = b & ~_prevBtn;
    uint64_t released = ~b & _prevBtn;
    _prevBtn = b;

    if (_cards.count == 0) {
        if (pressed & kSSBtnB) [self handleDismiss];
        return;
    }

    int hDir = 0;
    if ((b & kSSBtnLeft) || axes[0] < -14000) hDir = -1;
    else if ((b & kSSBtnRight) || axes[0] > 14000) hDir = 1;
    int vDir = 0;
    if ((b & kSSBtnUp) || axes[1] > 14000) vDir = -1;
    else if ((b & kSSBtnDown) || axes[1] < -14000) vDir = 1;

    if (_actionSlot > 0) {
        int dir = hDir ? hDir : vDir;
        if (dir != 0) {
            if (dir != _navDir) {
                _navDir = dir;
                _navNextTime = now + 0.30;
                _actionSel = (_actionSel == 0) ? 1 : 0;
                [self syncActionPillStyling];
                [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
            } else if (now >= _navNextTime) {
                _navNextTime = now + 0.16;
                _actionSel = (_actionSel == 0) ? 1 : 0;
                [self syncActionPillStyling];
                [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
            }
        } else {
            _navDir = 0;
        }

        if (pressed & kSSBtnB) {
            [self closeActionPillAnimated:YES];
            [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
            return;
        }
        if (pressed & kSSBtnA) {
            int slot = _actionSlot;
            int choice = _actionSel;
            [self closeActionPillAnimated:YES];
            if (choice == 0) [self saveSlot:slot];
            else [self deleteSlot:slot];
            return;
        }
        return;
    }

    if (hDir != 0) {
        if (_focusIndex < 0) {
            _focusIndex = 0;
            _navDir = hDir;
            _navNextTime = now + 0.32;
            [self syncFocusUIAnimated:YES];
            [self scrollToFocusedCardAnimated:YES];
            [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
        } else if (hDir != _navDir) {
            _navDir = hDir;
            _navNextTime = now + 0.32;
            [self moveFocusBy:hDir];
        } else if (now >= _navNextTime) {
            _navNextTime = now + 0.14;
            [self moveFocusBy:hDir];
        }
    } else {
        _navDir = 0;
    }

    if (pressed & kSSBtnB) {
        [self handleDismiss];
        return;
    }

    if (pressed & kSSBtnX) {
        if (_busySlot < 0) {
            if (_firstEmptySlot > 0) {
                [self saveSlot:_firstEmptySlot];
            } else {
                if (_focusIndex < 0) {
                    _focusIndex = 0;
                    [self syncFocusUIAnimated:YES];
                }
                if (_focusIndex >= 0 && _focusIndex < (NSInteger)_cards.count && _cards[_focusIndex].info.occupied) {
                    [self openActionPillForSlot:_cards[_focusIndex].info.slot];
                }
            }
        }
        return;
    }

    if (pressed & kSSBtnY) {
        if (_focusIndex < 0) {
            _focusIndex = 0;
            [self syncFocusUIAnimated:YES];
            [self scrollToFocusedCardAnimated:YES];
        }
        if (_focusIndex >= 0 && _focusIndex < (NSInteger)_cards.count && _cards[_focusIndex].info.occupied && _busySlot < 0) {
            [self openActionPillForSlot:_cards[_focusIndex].info.slot];
        }
        return;
    }

    if (pressed & kSSBtnA) {
        if (_focusIndex < 0) {
            _focusIndex = 0;
            [self syncFocusUIAnimated:YES];
            [self scrollToFocusedCardAnimated:YES];
            [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
            return;
        }
        if (_focusIndex < (NSInteger)_cards.count) {
            dm_ss_slot_info_t info = _cards[_focusIndex].info;
            if (!info.occupied) {
                [_cards[_focusIndex] flashConfirm];
                [self saveSlot:info.slot];
                _aDownTime = 0;
                _aHoldFired = NO;
            } else {
                _aDownTime = now;
                _aHoldFired = NO;
            }
        }
    }

    if (_aDownTime > 0 && !_aHoldFired && (b & kSSBtnA) && (now - _aDownTime >= 0.42)) {
        _aHoldFired = YES;
        _aDownTime = 0;
        if (_focusIndex >= 0 && _focusIndex < (NSInteger)_cards.count && _cards[_focusIndex].info.occupied && _busySlot < 0) {
            [self openActionPillForSlot:_cards[_focusIndex].info.slot];
        }
    }

    if (released & kSSBtnA) {
        if (_aDownTime > 0 && !_aHoldFired) {
            _aDownTime = 0;
            if (_focusIndex >= 0 && _focusIndex < (NSInteger)_cards.count && _cards[_focusIndex].info.occupied) {
                [_cards[_focusIndex] flashConfirm];
                [self loadSlot:_cards[_focusIndex].info.slot];
            }
        }
        _aDownTime = 0;
        _aHoldFired = NO;
    }
}

- (void)setStatus:(NSString *)text error:(BOOL)isError {
    _statusText = text;
    _statusError = isError;
    if (text.length) {
        _bannerLabel.text = text;
        _bannerLabel.textColor = isError ? [UIColor colorWithRed:1.0 green:0.46 blue:0.46 alpha:1.0] : [UIColor colorWithWhite:1.0 alpha:0.94];
        _bannerPill.backgroundColor = isError
            ? [UIColor colorWithRed:0.88 green:0.18 blue:0.22 alpha:0.26]
            : [UIColor colorWithWhite:1.0 alpha:0.14];
        _bannerPill.hidden = NO;
    } else {
        _bannerPill.hidden = YES;
    }
    [self layoutStrip];
}

- (void)layoutStrip {
    CGRect b = self.view.bounds;
    if (b.size.width <= 0 || b.size.height <= 0) return;

    UIEdgeInsets safe = self.view.safeAreaInsets;
    CGRect gameRect = [self gameViewportRectInView:self.view];
    _dismissArea.frame = gameRect;

    CGFloat horizMargin = gameRect.size.width > 500.0 ? 22.0 : 12.0;
    CGFloat maxDockW = MIN(gameRect.size.width - horizMargin * 2.0, 620.0);
    CGFloat targetDockW = MAX(MIN(gameRect.size.width - 16.0, 340.0), MIN(maxDockW, round(gameRect.size.width * 0.84)));
    CGFloat dockW = MIN(targetDockW, gameRect.size.width - 16.0);

    CGFloat sidePad = dockW > 420.0 ? 16.0 : 12.0;
    CGFloat cardGap = dockW > 420.0 ? 12.0 : 9.0;
    CGFloat innerW = dockW - sidePad * 2.0;

    CGFloat cardW = floor((innerW - cardGap * 2.0) / 3.0);
    cardW = MAX(96.0, MIN(184.0, cardW));
    CGFloat cardH = round(cardW * 192.0 / 336.0);

    CGFloat headerH = 32.0;
    CGFloat vPad = 10.0;
    CGFloat scrollH = cardH + vPad * 2.0;
    CGFloat dockH = headerH + scrollH + 4.0;
    CGFloat cornerR = dockW > 420.0 ? 20.0 : 17.0;

    CGFloat safeBottomLimit = b.size.height - MAX(safe.bottom, 10.0);
    CGFloat dockBottom = MIN(CGRectGetMaxY(gameRect) - 12.0, safeBottomLimit);
    CGFloat dockX = round(CGRectGetMidX(gameRect) - dockW / 2.0);
    CGFloat dockY = round(MAX(CGRectGetMinY(gameRect) + 8.0, dockBottom - dockH));

    CGFloat fadeH = MIN(gameRect.size.height * 0.50, dockH + 86.0);
    _fadeView.frame = CGRectMake(gameRect.origin.x, CGRectGetMaxY(gameRect) - fadeH, gameRect.size.width, fadeH);
    _fadeGrad.frame = _fadeView.bounds;

    CGAffineTransform savedDockTransform = _dockWrap.transform;
    _dockWrap.transform = CGAffineTransformIdentity;
    _dockWrap.bounds = CGRectMake(0, 0, dockW, dockH);
    _dockWrap.center = CGPointMake(dockX + dockW / 2.0, dockY + dockH / 2.0);
    _dockWrap.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:_dockWrap.bounds cornerRadius:cornerR].CGPath;

    _dockBlur.frame = _dockWrap.bounds;
    _dockBlur.layer.cornerRadius = cornerR;
    _dockTint.frame = _dockBlur.bounds;
    _dockBorder.frame = _dockBlur.bounds;
    _dockBorder.path = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(_dockBlur.bounds, 0.5, 0.5) cornerRadius:cornerR - 0.5].CGPath;
    _dockWrap.transform = savedDockTransform;

    [_headerTitleLabel sizeToFit];
    CGFloat titleW = ceil(_headerTitleLabel.bounds.size.width);
    CGFloat titleH = ceil(_headerTitleLabel.bounds.size.height);
    _headerTitleLabel.frame = CGRectMake(sidePad, round(8.0 + (22.0 - titleH) / 2.0), titleW, titleH);

    if (!_bannerPill.hidden) {
        [_bannerLabel sizeToFit];
        CGFloat bw = ceil(_bannerLabel.bounds.size.width) + 16.0;
        CGFloat bh = 18.0;
        _bannerPill.frame = CGRectMake(CGRectGetMaxX(_headerTitleLabel.frame) + 10.0, 10.0, bw, bh);
        _bannerPill.layer.cornerRadius = bh / 2.0;
        _bannerLabel.frame = CGRectMake(8.0, round((bh - _bannerLabel.bounds.size.height) / 2.0), _bannerLabel.bounds.size.width, _bannerLabel.bounds.size.height);
    }

    if (!_headerHintLabel.hidden) {
        [_headerHintLabel sizeToFit];
        CGFloat hw = ceil(_headerHintLabel.bounds.size.width);
        CGFloat hh = ceil(_headerHintLabel.bounds.size.height);
        _headerHintLabel.frame = CGRectMake(dockW - sidePad - hw, round(9.0 + (22.0 - hh) / 2.0), hw, hh);
    }
    if (!_headerSaveBtn.hidden) {
        [_headerSaveBtn sizeToFit];
        CGFloat sw = ceil(_headerSaveBtn.bounds.size.width);
        CGFloat sh = ceil(_headerSaveBtn.bounds.size.height);
        _headerSaveBtn.frame = CGRectMake(dockW - sidePad - sw, round(8.0 + (24.0 - sh) / 2.0), sw, sh);
    }

    _scrollView.frame = CGRectMake(0, headerH, dockW, scrollH);
    NSUInteger count = _cards.count;
    CGFloat totalCardsW = count > 0 ? (count * cardW + (count - 1) * cardGap) : 0.0;
    CGFloat startX = (totalCardsW + sidePad * 2.0 <= dockW)
        ? round((dockW - totalCardsW) / 2.0)
        : sidePad;

    CGFloat x = startX;
    for (TOTKSaveSlotCard *card in _cards) {
        card.bounds = CGRectMake(0, 0, cardW, cardH);
        card.center = CGPointMake(x + cardW / 2.0, vPad + cardH / 2.0);
        x += cardW + cardGap;
    }
    if (count > 0) x -= cardGap;
    _scrollView.contentSize = CGSizeMake(MAX(x + sidePad, dockW), scrollH);

    [self updateFocusRingAnimated:NO];

    if (!_actionPillWrap.hidden) {
        [_overwriteBtn sizeToFit];
        [_deleteBtn sizeToFit];
        CGFloat pad = 5.0, gap = 7.0;
        CGFloat owW = ceil(_overwriteBtn.bounds.size.width);
        CGFloat delW = ceil(_deleteBtn.bounds.size.width);
        CGFloat btnH = ceil(MAX(_overwriteBtn.bounds.size.height, _deleteBtn.bounds.size.height));
        CGFloat pillW = pad + owW + gap + delW + pad;
        CGFloat pillH = pad * 2.0 + btnH;
        CGAffineTransform savedPillT = _actionPillWrap.transform;
        _actionPillWrap.transform = CGAffineTransformIdentity;
        _actionPillWrap.bounds = CGRectMake(0, 0, pillW, pillH);
        _actionPillWrap.center = CGPointMake(CGRectGetMidX(gameRect), dockY - 10.0 - pillH / 2.0);
        _actionPill.frame = _actionPillWrap.bounds;
        _actionPill.layer.cornerRadius = pillH / 2.0;
        _overwriteBtn.frame = CGRectMake(pad, pad, owW, btnH);
        _deleteBtn.frame = CGRectMake(pad + owW + gap, pad, delW, btnH);
        _actionPillWrap.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:_actionPillWrap.bounds cornerRadius:pillH / 2.0].CGPath;
        _actionPillWrap.transform = savedPillT;
    }
}

static CALayer *totk_ss_find_metal_layer(CALayer *layer) {
    if (!layer) return nil;
    if ([layer isKindOfClass:[CAMetalLayer class]] && layer.bounds.size.width > 1.0 && layer.bounds.size.height > 1.0) {
        return layer;
    }
    for (CALayer *sub in layer.sublayers) {
        CALayer *hit = totk_ss_find_metal_layer(sub);
        if (hit) return hit;
    }
    return nil;
}

- (CGRect)gameViewportRectInView:(UIView *)targetView {
    UIWindow *win = self.view.window;
    CALayer *ml = win ? totk_ss_find_metal_layer(win.rootViewController.view.layer) : nil;
    if (ml && targetView) {
        CGRect r = [targetView.layer convertRect:ml.bounds fromLayer:ml];
        if (!CGRectIsEmpty(r) && !CGRectIsInfinite(r) && r.size.width > 40.0 && r.size.height > 40.0) {
            return r;
        }
    }
    return targetView ? targetView.bounds : self.view.bounds;
}

- (TOTKSaveSlotCard *)cardForSlot:(int)slot {
    for (TOTKSaveSlotCard *card in _cards) {
        if (card.info.slot == slot) return card;
    }
    return nil;
}

- (void)playSaveScreenshotAnimationForSlot:(int)slot {
    TOTKSaveSlotCard *destCard = [self cardForSlot:slot];
    if (!destCard) return;
    [self.view layoutIfNeeded];

    CGRect gameRect = [self gameViewportRectInView:self.view];
    CGRect destRect = [self.view convertRect:destCard.bounds fromView:destCard];
    UIImage *thumb = destCard.info.thumb_path[0] ? [UIImage imageWithContentsOfFile:@(destCard.info.thumb_path)] : nil;

    UIView *flash = [[UIView alloc] initWithFrame:gameRect];
    flash.backgroundColor = UIColor.whiteColor;
    flash.alpha = 0.85;
    flash.userInteractionEnabled = NO;
    [self.view addSubview:flash];
    [UIView animateWithDuration:0.20 delay:0.0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        flash.alpha = 0.0;
    } completion:^(BOOL finished) {
        (void)finished;
        [flash removeFromSuperview];
    }];

    UIView *flyWrap = [[UIView alloc] initWithFrame:gameRect];
    flyWrap.userInteractionEnabled = NO;
    flyWrap.backgroundColor = UIColor.clearColor;
    flyWrap.layer.shadowColor = UIColor.blackColor.CGColor;
    flyWrap.layer.shadowOpacity = 0.0f;
    flyWrap.layer.shadowRadius = 18.0;
    flyWrap.layer.shadowOffset = CGSizeMake(0, 8);

    UIImageView *flyImg = [[UIImageView alloc] initWithFrame:flyWrap.bounds];
    flyImg.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    flyImg.contentMode = UIViewContentModeScaleAspectFill;
    flyImg.clipsToBounds = YES;
    flyImg.image = thumb;
    flyImg.backgroundColor = [UIColor colorWithWhite:0.10 alpha:1.0];
    flyImg.layer.cornerRadius = 0.0;
    flyImg.layer.cornerCurve = kCACornerCurveContinuous;
    flyImg.layer.borderColor = UIColor.whiteColor.CGColor;
    flyImg.layer.borderWidth = 3.0;
    [flyWrap addSubview:flyImg];
    [self.view addSubview:flyWrap];

    destCard.alpha = 0.0;

    CGFloat insetX = MIN(18.0, gameRect.size.width * 0.04);
    CGFloat insetY = MIN(18.0, gameRect.size.height * 0.04);
    CGRect liftedRect = CGRectInset(gameRect, insetX, insetY);

    [UIView animateWithDuration:0.13 delay:0.0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        flyWrap.frame = liftedRect;
        flyWrap.layer.shadowOpacity = 0.42f;
        flyImg.layer.cornerRadius = 16.0;
    } completion:^(BOOL f1) {
        (void)f1;
        [UIView animateWithDuration:0.42
                              delay:0.03
             usingSpringWithDamping:0.84
              initialSpringVelocity:0.35
                            options:UIViewAnimationOptionCurveEaseInOut
                         animations:^{
            flyWrap.frame = destRect;
            flyWrap.layer.shadowRadius = 10.0;
            flyWrap.layer.shadowOffset = CGSizeMake(0, 4);
            flyImg.layer.cornerRadius = 12.0;
            flyImg.layer.borderWidth = 1.0;
            flyImg.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.24].CGColor;
        } completion:^(BOOL f2) {
            (void)f2;
            destCard.alpha = 1.0;
            [flyWrap removeFromSuperview];
            CGAffineTransform rest = [destCard restingTransform];
            destCard.transform = CGAffineTransformScale(rest, 1.035, 1.035);
            [UIView animateWithDuration:0.18
                                  delay:0.0
                 usingSpringWithDamping:0.75
                  initialSpringVelocity:0.0
                                options:UIViewAnimationOptionAllowUserInteraction
                             animations:^{
                destCard.transform = rest;
            } completion:nil];
        }];
    }];
}

- (void)saveSlot:(int)slot {
    if (_busySlot >= 0) return;
    _busySlot = slot;
    [self setStatus:@"Saving…" error:NO];
    [self reloadStrip];

    __weak TOTKSaveStatesOverlayController *weakSelf = self;
    TOTKSSCallbackBlock cb = ^(int s, int isLoad, int ok, NSString *msg) {
        (void)isLoad;
        TOTKSaveStatesOverlayController *strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf->_busySlot = -1;
        [strongSelf setStatus:(ok ? nil : msg) error:!ok];
        [strongSelf reloadStrip];
        if (ok) {
            if (strongSelf->_focusIndex >= 0) {
                for (NSInteger i = 0; i < (NSInteger)strongSelf->_cards.count; i++) {
                    if (strongSelf->_cards[i].info.slot == s) {
                        strongSelf->_focusIndex = i;
                        break;
                    }
                }
                [strongSelf syncFocusUIAnimated:YES];
                [strongSelf scrollToFocusedCardAnimated:YES];
            }
            [strongSelf playSaveScreenshotAnimationForSlot:s];
            [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
        } else {
            [[UINotificationFeedbackGenerator new] notificationOccurred:UINotificationFeedbackTypeError];
        }
    };
    void *ptr = (__bridge_retained void *)[cb copy];
    if (!dm_ss_request_save(slot, totk_ss_ios_bridge_cb, ptr)) {
        CFRelease(ptr);
        _busySlot = -1;
        [self setStatus:@"Save already in progress" error:YES];
        [self reloadStrip];
    }
}

- (void)loadSlot:(int)slot {
    if (_busySlot >= 0) return;
    _busySlot = slot;
    [self setStatus:nil error:NO];
    [self reloadStrip];
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];

    __weak TOTKSaveStatesOverlayController *weakSelf = self;
    TOTKSSCallbackBlock cb = ^(int s, int isLoad, int ok, NSString *msg) {
        (void)s; (void)isLoad;
        TOTKSaveStatesOverlayController *strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf->_busySlot = -1;
        if (ok) {
            [[UINotificationFeedbackGenerator new] notificationOccurred:UINotificationFeedbackTypeSuccess];
            [strongSelf handleDismiss];
        } else {
            [strongSelf setStatus:msg error:YES];
            [strongSelf reloadStrip];
            [[UINotificationFeedbackGenerator new] notificationOccurred:UINotificationFeedbackTypeError];
        }
    };
    void *ptr = (__bridge_retained void *)[cb copy];
    if (!dm_ss_request_load(slot, totk_ss_ios_bridge_cb, ptr)) {
        CFRelease(ptr);
        _busySlot = -1;
        [self setStatus:@"Slot unavailable" error:YES];
        [self reloadStrip];
    }
}

- (void)deleteSlot:(int)slot {
    dm_ss_delete_slot(slot);
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
    [self setStatus:nil error:NO];
    [self reloadStrip];
}

static int totk_compare_slots_by_number(const void *a, const void *b) {
    const dm_ss_slot_info_t *sa = (const dm_ss_slot_info_t *)a;
    const dm_ss_slot_info_t *sb = (const dm_ss_slot_info_t *)b;
    return sa->slot - sb->slot;
}

- (void)reloadStrip {
    for (TOTKSaveSlotCard *c in _cards) [c removeFromSuperview];
    [_cards removeAllObjects];

    dm_ss_slot_info_t raw[DM_SS_MAX_SLOTS + 1];
    int n = dm_ss_list_slots(raw, DM_SS_MAX_SLOTS + 1);

    dm_ss_slot_info_t occ[DM_SS_MAX_SLOTS];
    int nOcc = 0;
    dm_ss_slot_info_t firstEmpty = {0};
    BOOL hasEmpty = NO;

    for (int i = 1; i < n; i++) {
        if (raw[i].occupied) {
            if (nOcc < DM_SS_MAX_SLOTS) occ[nOcc++] = raw[i];
        } else if (!hasEmpty) {
            firstEmpty = raw[i];
            hasEmpty = YES;
        }
    }
    _firstEmptySlot = hasEmpty ? firstEmpty.slot : 0;
    if (nOcc > 1) qsort(occ, (size_t)nOcc, sizeof(dm_ss_slot_info_t), totk_compare_slots_by_number);

    __weak TOTKSaveStatesOverlayController *weakSelf = self;
    for (int i = 0; i < nOcc; i++) {
        TOTKSaveSlotCard *card = [TOTKSaveSlotCard new];
        [card configureWithInfo:occ[i] busy:(_busySlot == occ[i].slot)];
        card.onTap = ^(int s) { [weakSelf loadSlot:s]; };
        card.onOverwrite = ^(int s) { [weakSelf saveSlot:s]; };
        card.onDelete = ^(int s) { [weakSelf deleteSlot:s]; };
        [_scrollView insertSubview:card belowSubview:_focusRingView];
        [_cards addObject:card];
    }

    if (hasEmpty) {
        TOTKSaveSlotCard *plusCard = [TOTKSaveSlotCard new];
        [plusCard configureWithInfo:firstEmpty busy:(_busySlot == firstEmpty.slot)];
        plusCard.onTap = ^(int s) { [weakSelf saveSlot:s]; };
        [_scrollView insertSubview:plusCard belowSubview:_focusRingView];
        [_cards addObject:plusCard];
    }

    if (_cards.count == 0) {
        _focusIndex = -1;
    } else if (_focusIndex >= (NSInteger)_cards.count) {
        _focusIndex = (NSInteger)_cards.count - 1;
    }
    if (_actionSlot > 0) {
        BOOL stillOccupied = NO;
        for (int i = 0; i < nOcc; i++) if (occ[i].slot == _actionSlot) stillOccupied = YES;
        if (!stillOccupied) [self closeActionPillAnimated:NO];
    }

    [self layoutStrip];
    [self syncFocusUIAnimated:NO];
}

@end
