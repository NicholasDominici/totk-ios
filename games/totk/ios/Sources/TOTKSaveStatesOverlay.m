/* Minimal floating Save States bottom-strip overlay over the live game (iOS, iPadOS & iPhone Duo).
 * Supports both touch and full gamepad navigation:
 *   - Touch: tap screenshot to resume, tap + to save, press-and-hold for Overwrite/Delete, tap game above to dismiss.
 *   - Gamepad: ZL+ZR+Minus toggles strip; D-pad/Left Stick navigates; A resumes/saves; hold A or X/Y for Overwrite/Delete; B dismisses.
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
    if (tsUnix == 0) return @"";
    NSTimeInterval dt = [[NSDate date] timeIntervalSince1970] - (double)tsUnix;
    if (dt < 0) dt = 0;
    if (dt < 10) return @"Just now";
    if (dt < 60) return [NSString stringWithFormat:@"%ds ago", (int)dt];
    if (dt < 3600) return [NSString stringWithFormat:@"%dm ago", (int)(dt / 60)];
    if (dt < 86400) return [NSString stringWithFormat:@"%dh ago", (int)(dt / 3600)];
    int days = (int)(dt / 86400);
    return days == 1 ? @"1d ago" : [NSString stringWithFormat:@"%dd ago", days];
}

@interface TOTKSaveSlotCard : UIControl <UIContextMenuInteractionDelegate>
@property (nonatomic) dm_ss_slot_info_t info;
@property (nonatomic) BOOL busy;
@property (nonatomic) BOOL gamepadFocused;
@property (nonatomic, copy) void (^onTap)(int slot);
@property (nonatomic, copy) void (^onOverwrite)(int slot);
@property (nonatomic, copy) void (^onDelete)(int slot);
- (void)setGamepadFocused:(BOOL)focused animated:(BOOL)animated;
@end

@implementation TOTKSaveSlotCard {
    UIView *_clipView;
    UIImageView *_imageView;
    UIView *_fallbackView;
    CAGradientLayer *_fallbackGrad;
    UIImageView *_fallbackIcon;
    UIView *_scrimView;
    CAGradientLayer *_scrimGrad;
    UILabel *_timeLabel;
    UIVisualEffectView *_emptyBlur;
    UIView *_emptyTint;
    UIImageView *_plusIcon;
    UIView *_busyOverlay;
    UIActivityIndicatorView *_spinner;
    CAShapeLayer *_borderLayer;
    UIContextMenuInteraction *_ctxInteraction;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.backgroundColor = UIColor.clearColor;
    self.layer.shadowColor = UIColor.blackColor.CGColor;
    self.layer.shadowOpacity = 0.45f;
    self.layer.shadowRadius = 12.0;
    self.layer.shadowOffset = CGSizeMake(0, 6);

    _clipView = [[UIView alloc] initWithFrame:self.bounds];
    _clipView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _clipView.userInteractionEnabled = NO;
    _clipView.layer.cornerRadius = 14.0;
    _clipView.layer.cornerCurve = kCACornerCurveContinuous;
    _clipView.clipsToBounds = YES;
    [self addSubview:_clipView];

    /* Empty "+" state content */
    _emptyBlur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    _emptyBlur.frame = _clipView.bounds;
    _emptyBlur.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_clipView addSubview:_emptyBlur];

    _emptyTint = [[UIView alloc] initWithFrame:_clipView.bounds];
    _emptyTint.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _emptyTint.backgroundColor = [UIColor colorWithWhite:0 alpha:0.28];
    [_clipView addSubview:_emptyTint];

    UIImageSymbolConfiguration *plusCfg = [UIImageSymbolConfiguration configurationWithPointSize:22 weight:UIImageSymbolWeightMedium];
    _plusIcon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"plus" withConfiguration:plusCfg]];
    _plusIcon.tintColor = [UIColor colorWithWhite:1 alpha:0.72];
    _plusIcon.contentMode = UIViewContentModeCenter;
    _plusIcon.frame = _clipView.bounds;
    _plusIcon.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_clipView addSubview:_plusIcon];

    /* Occupied fallback */
    _fallbackView = [[UIView alloc] initWithFrame:_clipView.bounds];
    _fallbackView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _fallbackGrad = [CAGradientLayer layer];
    _fallbackGrad.colors = @[
        (id)[UIColor colorWithWhite:0.16 alpha:1].CGColor,
        (id)[UIColor colorWithWhite:0.08 alpha:1].CGColor,
    ];
    _fallbackGrad.startPoint = CGPointMake(0, 0);
    _fallbackGrad.endPoint = CGPointMake(1, 1);
    [_fallbackView.layer addSublayer:_fallbackGrad];
    UIImageSymbolConfiguration *gcCfg = [UIImageSymbolConfiguration configurationWithPointSize:24 weight:UIImageSymbolWeightRegular];
    _fallbackIcon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"gamecontroller.fill" withConfiguration:gcCfg]];
    _fallbackIcon.tintColor = [UIColor colorWithWhite:1 alpha:0.24];
    _fallbackIcon.contentMode = UIViewContentModeCenter;
    _fallbackIcon.frame = _fallbackView.bounds;
    _fallbackIcon.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_fallbackView addSubview:_fallbackIcon];
    [_clipView addSubview:_fallbackView];

    /* Occupied screenshot */
    _imageView = [[UIImageView alloc] initWithFrame:_clipView.bounds];
    _imageView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _imageView.contentMode = UIViewContentModeScaleAspectFill;
    _imageView.clipsToBounds = YES;
    [_clipView addSubview:_imageView];

    /* Bottom gradient scrim for relative time legibility */
    _scrimView = [[UIView alloc] initWithFrame:_clipView.bounds];
    _scrimView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _scrimGrad = [CAGradientLayer layer];
    _scrimGrad.colors = @[
        (id)UIColor.clearColor.CGColor,
        (id)UIColor.clearColor.CGColor,
        (id)[UIColor colorWithWhite:0 alpha:0.76].CGColor,
    ];
    _scrimGrad.startPoint = CGPointMake(0.5, 0.0);
    _scrimGrad.endPoint = CGPointMake(0.5, 1.0);
    [_scrimView.layer addSublayer:_scrimGrad];
    [_clipView addSubview:_scrimView];

    /* Relative time label ONLY */
    _timeLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _timeLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    _timeLabel.textColor = [UIColor colorWithWhite:1 alpha:0.96];
    _timeLabel.layer.shadowColor = UIColor.blackColor.CGColor;
    _timeLabel.layer.shadowOpacity = 0.65f;
    _timeLabel.layer.shadowRadius = 2.0;
    _timeLabel.layer.shadowOffset = CGSizeMake(0, 1);
    _timeLabel.numberOfLines = 1;
    [_clipView addSubview:_timeLabel];

    /* Busy spinner overlay */
    _busyOverlay = [[UIView alloc] initWithFrame:_clipView.bounds];
    _busyOverlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _busyOverlay.backgroundColor = [UIColor colorWithWhite:0 alpha:0.50];
    _busyOverlay.hidden = YES;
    _spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    _spinner.color = UIColor.whiteColor;
    _spinner.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
    [_busyOverlay addSubview:_spinner];
    [_clipView addSubview:_busyOverlay];

    /* Crisp continuous rounded border (solid white 2.5pt when focused, solid/dashed when unfocused) */
    _borderLayer = [CAShapeLayer layer];
    _borderLayer.fillColor = UIColor.clearColor.CGColor;
    [_clipView.layer addSublayer:_borderLayer];

    [self addTarget:self action:@selector(handleTap) forControlEvents:UIControlEventTouchUpInside];
    return self;
}

- (void)updateFocusAppearanceAnimated:(BOOL)animated {
    BOOL occ = _info.occupied != 0;
    if (_gamepadFocused) {
        _borderLayer.strokeColor = UIColor.whiteColor.CGColor;
        _borderLayer.lineWidth = 2.5;
        _borderLayer.lineDashPattern = nil;
        _plusIcon.tintColor = [UIColor colorWithWhite:1 alpha:0.96];
        self.layer.shadowColor = UIColor.whiteColor.CGColor;
        self.layer.shadowOpacity = 0.28f;
        self.layer.shadowRadius = 14.0;
        self.layer.shadowOffset = CGSizeMake(0, 4);
    } else {
        if (occ) {
            _borderLayer.strokeColor = [UIColor colorWithWhite:1 alpha:0.24].CGColor;
            _borderLayer.lineWidth = 1.0;
            _borderLayer.lineDashPattern = nil;
        } else {
            _borderLayer.strokeColor = [UIColor colorWithWhite:1 alpha:0.22].CGColor;
            _borderLayer.lineWidth = 1.25;
            _borderLayer.lineDashPattern = @[@6, @5];
        }
        _plusIcon.tintColor = [UIColor colorWithWhite:1 alpha:0.72];
        self.layer.shadowColor = UIColor.blackColor.CGColor;
        self.layer.shadowOpacity = 0.45f;
        self.layer.shadowRadius = 12.0;
        self.layer.shadowOffset = CGSizeMake(0, 6);
    }

    [self updateBorderPath];
    CGAffineTransform target = _gamepadFocused ? CGAffineTransformMakeScale(1.04, 1.04) : CGAffineTransformIdentity;
    if (animated) {
        [UIView animateWithDuration:0.22
                              delay:0
             usingSpringWithDamping:0.82
              initialSpringVelocity:0
                            options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                         animations:^{ self.transform = target; }
                         completion:nil];
    } else {
        self.transform = target;
    }
}

- (CGAffineTransform)restingTransform {
    return _gamepadFocused ? CGAffineTransformMakeScale(1.04, 1.04) : CGAffineTransformIdentity;
}

- (void)setGamepadFocused:(BOOL)gamepadFocused {
    [self setGamepadFocused:gamepadFocused animated:NO];
}

- (void)setGamepadFocused:(BOOL)focused animated:(BOOL)animated {
    if (_gamepadFocused == focused && !animated) {
        [self updateFocusAppearanceAnimated:NO];
        return;
    }
    _gamepadFocused = focused;
    [self updateFocusAppearanceAnimated:animated];
}

- (void)updateBorderPath {
    CGRect b = self.bounds;
    _borderLayer.frame = b;
    CGFloat inset = _gamepadFocused ? 1.25 : (_info.occupied ? 0.5 : 0.625);
    _borderLayer.path = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(b, inset, inset) cornerRadius:14.0 - inset].CGPath;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    _fallbackGrad.frame = b;
    _scrimGrad.frame = b;
    _timeLabel.frame = CGRectMake(10, b.size.height - 24, b.size.width - 20, 16);
    _spinner.center = CGPointMake(CGRectGetMidX(b), CGRectGetMidY(b));
    [self updateBorderPath];
    self.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:b cornerRadius:14.0].CGPath;
}

- (void)applyInfo:(dm_ss_slot_info_t)info busy:(BOOL)busy {
    _info = info;
    _busy = busy;

    BOOL occ = info.occupied != 0;
    _emptyBlur.hidden = occ;
    _emptyTint.hidden = occ;
    _plusIcon.hidden = occ;

    _scrimView.hidden = !occ;
    _timeLabel.hidden = !occ;

    if (occ) {
        UIImage *img = info.thumb_path[0] ? [UIImage imageWithContentsOfFile:@(info.thumb_path)] : nil;
        _imageView.image = img;
        _imageView.hidden = (img == nil);
        _fallbackView.hidden = (img != nil);
        _timeLabel.text = ssRelativeTime(info.timestamp_unix);
        CGFloat a = info.live_session ? 1.0 : 0.62;
        _imageView.alpha = a;
        _fallbackView.alpha = a;
        _scrimView.alpha = a;
        _timeLabel.alpha = a;

        if (!busy && !_ctxInteraction) {
            _ctxInteraction = [[UIContextMenuInteraction alloc] initWithDelegate:self];
            [self addInteraction:_ctxInteraction];
        } else if (busy && _ctxInteraction) {
            [self removeInteraction:_ctxInteraction];
            _ctxInteraction = nil;
        }
    } else {
        _imageView.image = nil;
        _imageView.hidden = YES;
        _fallbackView.hidden = YES;
        _timeLabel.text = @"";
        if (_ctxInteraction) {
            [self removeInteraction:_ctxInteraction];
            _ctxInteraction = nil;
        }
    }

    _busyOverlay.hidden = !busy;
    if (busy) [_spinner startAnimating];
    else [_spinner stopAnimating];
    [self updateFocusAppearanceAnimated:NO];
    [self setNeedsLayout];
}

- (void)handleTap {
    if (_busy) return;
    if (self.onTap) self.onTap(_info.slot);
}

- (UIContextMenuConfiguration *)contextMenuInteraction:(UIContextMenuInteraction *)interaction
                        configurationForMenuAtLocation:(CGPoint)location {
    (void)interaction; (void)location;
    if (!_info.occupied || _busy) return nil;
    int slot = _info.slot;
    __weak TOTKSaveSlotCard *weakSelf = self;
    return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:nil actionProvider:^UIMenu *(NSArray<UIMenuElement *> *suggested) {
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
    params.visiblePath = [UIBezierPath bezierPathWithRoundedRect:self.bounds cornerRadius:14.0];
    params.backgroundColor = UIColor.clearColor;
    return [[UITargetedPreview alloc] initWithView:self parameters:params];
}
@end

typedef void (^TOTKSSCallbackBlock)(int slot, int isLoad, int ok, NSString *msg);

static void totk_ss_ios_bridge_cb(int slot, int is_load, int ok, const char *msg, void *user) {
    if (!user) return;
    TOTKSSCallbackBlock block = (__bridge_transfer TOTKSSCallbackBlock)user;
    NSString *text = (msg && *msg) ? @(msg) : (ok ? @"Done" : @"Failed");
    dispatch_async(dispatch_get_main_queue(), ^{
        block(slot, is_load, ok, text);
    });
}

@implementation TOTKSaveStatesOverlayController {
    UIView *_backdropTapView;
    UIView *_bottomFadeView;
    CAGradientLayer *_bottomFadeGrad;
    UIVisualEffectView *_statusPill;
    UILabel *_statusLabel;
    UIView *_actionPillShadow;
    UIVisualEffectView *_actionPill;
    UIButton *_overwriteButton;
    UIButton *_deleteButton;
    UIScrollView *_scrollView;
    UIStackView *_stackView;
    NSMutableArray<TOTKSaveSlotCard *> *_cards;
    int _busySlot;
    NSString *_statusText;
    BOOL _statusError;

    /* Gamepad focus & inline action pill state */
    NSInteger _focusIndex;      /* -1 = no gamepad focus */
    int _actionSlotId;          /* 0 = closed */
    int _actionSelection;       /* 0 = Overwrite, 1 = Delete */
    NSTimer *_padTimer;
    BOOL _inputHeld;
    BOOL _dismissing;
    BOOL _pollReady;
    uint64_t _prevButtons;
    int _navDir;
    CFTimeInterval _navNextTime;
    CFTimeInterval _aDownTime;
    BOOL _aHoldFired;

    /* Save / load transition animation state */
    BOOL _hasLoadOrigin;
    CGPoint _loadOriginInWindow;
    UIImage *_loadPreviewImage;
}

- (instancetype)init {
    if (!(self = [super initWithNibName:nil bundle:nil])) return nil;
    self.modalPresentationStyle = UIModalPresentationOverFullScreen;
    self.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    _busySlot = -1;
    _focusIndex = -1;
    _cards = [NSMutableArray array];
    return self;
}

- (void)dealloc {
    [self stopGamepad];
}

- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }

- (UIButton *)makeActionButtonWithTitle:(NSString *)title symbol:(NSString *)symbol action:(SEL)action {
    UIButtonConfiguration *cfg = [UIButtonConfiguration plainButtonConfiguration];
    cfg.title = title;
    cfg.image = [UIImage systemImageNamed:symbol
                        withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:12 weight:UIImageSymbolWeightSemibold]];
    cfg.imagePlacement = NSDirectionalRectEdgeLeading;
    cfg.imagePadding = 6.0;
    cfg.contentInsets = NSDirectionalEdgeInsetsMake(8.0, 14.0, 8.0, 14.0);
    cfg.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    cfg.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *incoming) {
        NSMutableDictionary *d = [incoming mutableCopy];
        d[NSFontAttributeName] = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
        return d;
    };
    UIButton *btn = [UIButton buttonWithConfiguration:cfg primaryAction:nil];
    [btn addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return btn;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;

    /* Tap anywhere on the live game above the floating strip to dismiss (or close action pill) */
    _backdropTapView = [[UIView alloc] initWithFrame:self.view.bounds];
    _backdropTapView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _backdropTapView.backgroundColor = [UIColor colorWithWhite:0 alpha:0.001];
    UITapGestureRecognizer *dismissTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleBackdropTap)];
    [_backdropTapView addGestureRecognizer:dismissTap];
    [self.view addSubview:_backdropTapView];

    /* Subtle bottom fade behind floating rectangles, seamless to physical screen edges */
    _bottomFadeView = [[UIView alloc] initWithFrame:CGRectZero];
    _bottomFadeView.userInteractionEnabled = NO;
    _bottomFadeGrad = [CAGradientLayer layer];
    _bottomFadeGrad.colors = @[
        (id)UIColor.clearColor.CGColor,
        (id)[UIColor colorWithWhite:0 alpha:0.45].CGColor,
        (id)[UIColor colorWithWhite:0 alpha:0.80].CGColor,
    ];
    _bottomFadeGrad.startPoint = CGPointMake(0.5, 0.0);
    _bottomFadeGrad.endPoint = CGPointMake(0.5, 1.0);
    [_bottomFadeView.layer addSublayer:_bottomFadeGrad];
    [self.view addSubview:_bottomFadeView];

    /* Optional minimal status pill (shown only while saving or on error) */
    _statusPill = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    _statusPill.layer.masksToBounds = YES;
    _statusPill.hidden = YES;
    _statusLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _statusLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    _statusLabel.textColor = UIColor.whiteColor;
    [_statusPill.contentView addSubview:_statusLabel];
    [self.view addSubview:_statusPill];

    /* Sleek glass inline Overwrite / Delete pill (shown on hold-A or X/Y) */
    _actionPillShadow = [[UIView alloc] initWithFrame:CGRectZero];
    _actionPillShadow.backgroundColor = UIColor.clearColor;
    _actionPillShadow.layer.shadowColor = UIColor.blackColor.CGColor;
    _actionPillShadow.layer.shadowOpacity = 0.45f;
    _actionPillShadow.layer.shadowRadius = 12.0;
    _actionPillShadow.layer.shadowOffset = CGSizeMake(0, 4);
    _actionPillShadow.hidden = YES;

    _actionPill = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    _actionPill.layer.masksToBounds = YES;
    [_actionPillShadow addSubview:_actionPill];

    _overwriteButton = [self makeActionButtonWithTitle:@"Overwrite" symbol:@"arrow.triangle.2.circlepath" action:@selector(handleOverwriteTap)];
    _deleteButton = [self makeActionButtonWithTitle:@"Delete" symbol:@"trash" action:@selector(handleDeleteTap)];
    [_actionPill.contentView addSubview:_overwriteButton];
    [_actionPill.contentView addSubview:_deleteButton];
    [self.view addSubview:_actionPillShadow];

    /* Horizontal floating strip of 16:10 screenshot cards */
    _scrollView = [[UIScrollView alloc] initWithFrame:CGRectZero];
    _scrollView.showsHorizontalScrollIndicator = NO;
    _scrollView.showsVerticalScrollIndicator = NO;
    _scrollView.alwaysBounceHorizontal = YES;
    _scrollView.clipsToBounds = NO;
    _scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    [self.view addSubview:_scrollView];

    _stackView = [[UIStackView alloc] initWithFrame:CGRectZero];
    _stackView.axis = UILayoutConstraintAxisHorizontal;
    _stackView.alignment = UIStackViewAlignmentCenter;
    _stackView.spacing = 12.0;
    _stackView.translatesAutoresizingMaskIntoConstraints = NO;
    [_scrollView addSubview:_stackView];

    [NSLayoutConstraint activateConstraints:@[
        [_stackView.topAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.topAnchor constant:10],
        [_stackView.bottomAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.bottomAnchor constant:-10],
        [_stackView.leadingAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.leadingAnchor],
        [_stackView.trailingAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.trailingAnchor],
        [_stackView.heightAnchor constraintEqualToAnchor:_scrollView.frameLayoutGuide.heightAnchor constant:-20],
    ]];

    [self reloadStrip];
    if (self.openedByGamepad && _cards.count > 0) {
        _focusIndex = 0;
        [self syncFocusUIAnimated:NO];
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self startGamepad];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self stopGamepad];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect b = self.view.bounds;
    UIEdgeInsets safe = self.view.safeAreaInsets;
    BOOL isWide = b.size.width > 560.0;
    CGFloat cardW = isWide ? 182.0 : 164.0;
    CGFloat cardH = round(cardW * 10.0 / 16.0);
    CGFloat bottomPad = MAX(safe.bottom, 10.0);
    CGFloat stripH = cardH + 20.0;

    CGFloat fadeH = cardH + 120.0 + bottomPad;
    _bottomFadeView.frame = CGRectMake(0, b.size.height - fadeH, b.size.width, fadeH);
    _bottomFadeGrad.frame = _bottomFadeView.bounds;

    _scrollView.frame = CGRectMake(0, b.size.height - bottomPad - stripH, b.size.width, stripH);
    CGFloat lead = MAX(safe.left, 18.0);
    CGFloat trail = MAX(safe.right, 18.0);
    _scrollView.contentInset = UIEdgeInsetsMake(0, lead, 0, trail);

    /* Keep card sizes matched on rotation/resize */
    for (UIView *v in _stackView.arrangedSubviews) {
        for (NSLayoutConstraint *c in v.constraints) {
            if (c.firstAttribute == NSLayoutAttributeWidth) c.constant = cardW;
            else if (c.firstAttribute == NSLayoutAttributeHeight) c.constant = cardH;
        }
    }

    if (_actionSlotId > 0) {
        _statusPill.hidden = YES;
        _actionPillShadow.hidden = NO;
        CGSize owSize = [_overwriteButton sizeThatFits:CGSizeMake(240, 44)];
        CGSize dlSize = [_deleteButton sizeThatFits:CGSizeMake(240, 44)];
        CGFloat btnH = MAX(ceil(owSize.height), ceil(dlSize.height));
        CGFloat owW = ceil(owSize.width);
        CGFloat dlW = ceil(dlSize.width);
        CGFloat pad = 6.0, gap = 8.0;
        CGFloat pw = pad + owW + gap + dlW + pad;
        CGFloat ph = pad + btnH + pad;
        _actionPillShadow.frame = CGRectMake(lead, _scrollView.frame.origin.y - ph - 10.0, pw, ph);
        _actionPillShadow.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:_actionPillShadow.bounds cornerRadius:ph / 2.0].CGPath;
        _actionPill.frame = _actionPillShadow.bounds;
        _actionPill.layer.cornerRadius = ph / 2.0;
        _overwriteButton.frame = CGRectMake(pad, pad, owW, btnH);
        _deleteButton.frame = CGRectMake(pad + owW + gap, pad, dlW, btnH);
    } else {
        _actionPillShadow.hidden = YES;
        if (_statusText.length > 0) {
            _statusPill.hidden = NO;
            _statusLabel.text = _statusText;
            _statusLabel.textColor = _statusError
                ? [UIColor colorWithRed:1.0 green:0.45 blue:0.45 alpha:1.0]
                : UIColor.whiteColor;
            CGSize ts = [_statusLabel sizeThatFits:CGSizeMake(b.size.width - 60, 24)];
            CGFloat pw = ceil(ts.width) + 24.0;
            CGFloat ph = ceil(ts.height) + 10.0;
            _statusPill.frame = CGRectMake(lead, _scrollView.frame.origin.y - ph - 10.0, pw, ph);
            _statusPill.layer.cornerRadius = ph / 2.0;
            _statusLabel.frame = CGRectMake(12.0, 5.0, ceil(ts.width), ceil(ts.height));
        } else {
            _statusPill.hidden = YES;
        }
    }
}

/* ---- Gamepad polling & navigation ---- */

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
    _padTimer = [NSTimer timerWithTimeInterval:1.0 / 60.0 repeats:YES block:^(NSTimer *t) {
        (void)t;
        [weakSelf pollGamepad];
    }];
    [[NSRunLoop mainRunLoop] addTimer:_padTimer forMode:NSRunLoopCommonModes];
}

- (void)stopGamepad {
    [_padTimer invalidate];
    _padTimer = nil;
    if (_inputHeld) {
        _inputHeld = NO;
        dm_ss_input_hold(0);
    }
}

- (void)syncFocusUIAnimated:(BOOL)animated {
    for (NSInteger i = 0; i < (NSInteger)_cards.count; i++) {
        [_cards[i] setGamepadFocused:(i == _focusIndex) animated:animated];
    }
}

- (void)scrollFocusedCardIntoViewAnimated:(BOOL)animated {
    if (_focusIndex < 0 || _focusIndex >= (NSInteger)_cards.count) return;
    [self.view layoutIfNeeded];
    TOTKSaveSlotCard *card = _cards[_focusIndex];
    CGRect frameInScroll = [_scrollView convertRect:card.bounds fromView:card];
    CGFloat visibleW = _scrollView.bounds.size.width;
    if (visibleW <= 0) return;
    CGFloat minX = -_scrollView.contentInset.left;
    CGFloat maxX = MAX(minX, _scrollView.contentSize.width - visibleW + _scrollView.contentInset.right);
    CGFloat targetX = CGRectGetMidX(frameInScroll) - visibleW * 0.5;
    if (targetX < minX) targetX = minX;
    if (targetX > maxX) targetX = maxX;
    [_scrollView setContentOffset:CGPointMake(targetX, 0) animated:animated];
}

- (void)moveFocusBy:(NSInteger)delta {
    NSInteger count = (NSInteger)_cards.count;
    if (count == 0) return;
    NSInteger cur = _focusIndex >= 0 ? _focusIndex : 0;
    NSInteger next = cur + delta;
    if (next < 0) next = 0;
    if (next >= count) next = count - 1;
    if (next != cur) {
        _focusIndex = next;
        [self syncFocusUIAnimated:YES];
        [self scrollFocusedCardIntoViewAnimated:YES];
        [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
    }
}

- (void)syncActionPillButtons {
    BOOL owSel = (_actionSelection == 0);
    UIButtonConfiguration *owCfg = _overwriteButton.configuration;
    owCfg.baseForegroundColor = owSel ? UIColor.blackColor : UIColor.whiteColor;
    owCfg.background.backgroundColor = owSel ? UIColor.whiteColor : [UIColor colorWithWhite:1 alpha:0.14];
    _overwriteButton.configuration = owCfg;

    BOOL dlSel = (_actionSelection == 1);
    UIButtonConfiguration *dlCfg = _deleteButton.configuration;
    dlCfg.baseForegroundColor = dlSel ? UIColor.whiteColor : [UIColor colorWithRed:1.0 green:0.42 blue:0.42 alpha:1.0];
    dlCfg.background.backgroundColor = dlSel
        ? [UIColor colorWithRed:0.88 green:0.16 blue:0.20 alpha:1.0]
        : [UIColor colorWithWhite:1 alpha:0.14];
    _deleteButton.configuration = dlCfg;
}

- (void)openActionPillForSlot:(int)slot {
    _actionSlotId = slot;
    _actionSelection = 0;
    [self syncActionPillButtons];
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded];
    _actionPillShadow.alpha = 0.0;
    _actionPillShadow.transform = CGAffineTransformMakeScale(0.94, 0.94);
    [UIView animateWithDuration:0.22
                          delay:0
         usingSpringWithDamping:0.85
          initialSpringVelocity:0
                        options:UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        self->_actionPillShadow.alpha = 1.0;
        self->_actionPillShadow.transform = CGAffineTransformIdentity;
    } completion:nil];
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
}

- (void)closeActionPill {
    if (_actionSlotId == 0) return;
    _actionSlotId = 0;
    [UIView animateWithDuration:0.14 animations:^{
        self->_actionPillShadow.alpha = 0.0;
        self->_actionPillShadow.transform = CGAffineTransformMakeScale(0.94, 0.94);
    } completion:^(BOOL finished) {
        (void)finished;
        if (self->_actionSlotId == 0) {
            self->_actionPillShadow.hidden = YES;
            self->_actionPillShadow.alpha = 1.0;
            self->_actionPillShadow.transform = CGAffineTransformIdentity;
            [self.view setNeedsLayout];
        }
    }];
}

- (void)pollGamepad {
    if (_dismissing) return;
    uint64_t b = 0;
    int32_t axes[4] = {0, 0, 0, 0};
    dm_ss_input_peek(&b, axes);

    CFTimeInterval now = CACurrentMediaTime();
    if (!_pollReady) {
        _prevButtons = b;
        _pollReady = YES;
        return;
    }

    uint64_t pressed = b & ~_prevButtons;
    uint64_t released = ~b & _prevButtons;
    _prevButtons = b;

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

    /* Inline Overwrite / Delete action pill open */
    if (_actionSlotId > 0) {
        int dir = hDir != 0 ? hDir : vDir;
        if (dir != 0) {
            if (dir != _navDir) {
                _navDir = dir;
                _navNextTime = now + 0.30;
                _actionSelection = (_actionSelection == 0) ? 1 : 0;
                [self syncActionPillButtons];
                [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
            } else if (now >= _navNextTime) {
                _navNextTime = now + 0.16;
                _actionSelection = (_actionSelection == 0) ? 1 : 0;
                [self syncActionPillButtons];
                [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
            }
        } else {
            _navDir = 0;
        }

        if (pressed & kSSBtnB) {
            [self closeActionPill];
            [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
            return;
        }
        if (pressed & kSSBtnA) {
            int sl = _actionSlotId;
            int choice = _actionSelection;
            [self closeActionPill];
            if (choice == 0) [self saveSlot:sl];
            else [self deleteSlot:sl];
            return;
        }
        return;
    }

    /* Strip navigation */
    if (hDir != 0) {
        if (_focusIndex < 0) {
            _focusIndex = 0;
            _navDir = hDir;
            _navNextTime = now + 0.32;
            [self syncFocusUIAnimated:YES];
            [self scrollFocusedCardIntoViewAnimated:YES];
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

    /* X or Y opens Overwrite/Delete on the focused occupied card */
    if (pressed & (kSSBtnX | kSSBtnY)) {
        if (_focusIndex < 0) {
            _focusIndex = 0;
            [self syncFocusUIAnimated:YES];
            [self scrollFocusedCardIntoViewAnimated:YES];
        }
        if (_focusIndex >= 0 && _focusIndex < (NSInteger)_cards.count && _cards[_focusIndex].info.occupied) {
            [self openActionPillForSlot:_cards[_focusIndex].info.slot];
        }
        return;
    }

    /* A: immediate save on "+", or short-press resume / 0.42s hold for Overwrite/Delete on occupied card */
    if (pressed & kSSBtnA) {
        if (_focusIndex < 0) {
            _focusIndex = 0;
            [self syncFocusUIAnimated:YES];
            [self scrollFocusedCardIntoViewAnimated:YES];
            [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
            return;
        }
        if (_focusIndex >= 0 && _focusIndex < (NSInteger)_cards.count) {
            dm_ss_slot_info_t info = _cards[_focusIndex].info;
            if (!info.occupied) {
                [self saveSlot:info.slot];
                _aDownTime = 0;
                _aHoldFired = NO;
            } else {
                _aDownTime = now;
                _aHoldFired = NO;
            }
        }
    }

    if (_aDownTime > 0 && !_aHoldFired && (b & kSSBtnA)) {
        if (now - _aDownTime >= 0.42) {
            _aHoldFired = YES;
            _aDownTime = 0;
            if (_focusIndex >= 0 && _focusIndex < (NSInteger)_cards.count && _cards[_focusIndex].info.occupied) {
                [self openActionPillForSlot:_cards[_focusIndex].info.slot];
            }
        }
    }

    if (released & kSSBtnA) {
        if (_aDownTime > 0 && !_aHoldFired) {
            _aDownTime = 0;
            if (_focusIndex >= 0 && _focusIndex < (NSInteger)_cards.count && _cards[_focusIndex].info.occupied) {
                [self loadSlot:_cards[_focusIndex].info.slot];
            }
        }
        _aDownTime = 0;
        _aHoldFired = NO;
    }
}

/* ---- Actions & dismissal ---- */

- (void)handleOverwriteTap {
    int sl = _actionSlotId;
    [self closeActionPill];
    if (sl > 0) [self saveSlot:sl];
}

- (void)handleDeleteTap {
    int sl = _actionSlotId;
    [self closeActionPill];
    if (sl > 0) [self deleteSlot:sl];
}

- (void)handleBackdropTap {
    if (_actionSlotId > 0) {
        [self closeActionPill];
        return;
    }
    [self handleDismiss];
}

- (void)dismissOverlay {
    [self handleDismiss];
}

- (void)handleDismiss {
    if (_dismissing) return;
    _dismissing = YES;
    [self stopGamepad];
    void (^cb)(void) = self.onDismiss;
    self.onDismiss = nil;
    [self dismissViewControllerAnimated:YES completion:^{
        if (cb) cb();
    }];
}

- (void)setStatus:(NSString *)text error:(BOOL)isErr {
    _statusText = [text copy];
    _statusError = isErr;
    [self.view setNeedsLayout];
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

/* Apple-screenshot-style capture animation: crisp shutter flash over the live game viewport,
 * brief lifted-frame beat, then spring swoop directly into the saved slot card in the bottom strip. */
- (void)playSaveScreenshotAnimationForSlot:(int)slot {
    TOTKSaveSlotCard *destCard = [self cardForSlot:slot];
    if (!destCard) return;
    [self.view layoutIfNeeded];

    CGRect gameRect = [self gameViewportRectInView:self.view];
    CGRect destRect = [self.view convertRect:destCard.bounds fromView:destCard];
    UIImage *thumb = destCard.info.thumb_path[0] ? [UIImage imageWithContentsOfFile:@(destCard.info.thumb_path)] : nil;

    /* 1. Crisp shutter flash confined to the live game viewport */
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

    /* 2. Floating screenshot card that pops inward (Apple screenshot lift) and swoops into the slot */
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
    flyImg.layer.borderWidth = 3.5;
    [flyWrap addSubview:flyImg];
    [self.view addSubview:flyWrap];

    /* Hold the destination card invisible until the swooping screenshot lands in it */
    destCard.alpha = 0.0;

    CGFloat insetX = MIN(18.0, gameRect.size.width * 0.04);
    CGFloat insetY = MIN(18.0, gameRect.size.height * 0.04);
    CGRect liftedRect = CGRectInset(gameRect, insetX, insetY);

    [UIView animateWithDuration:0.13 delay:0.0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        flyWrap.frame = liftedRect;
        flyWrap.layer.shadowOpacity = 0.42f;
        flyImg.layer.cornerRadius = 18.0;
    } completion:^(BOOL f1) {
        (void)f1;
        [UIView animateWithDuration:0.42
                              delay:0.03
             usingSpringWithDamping:0.84
              initialSpringVelocity:0.35
                            options:UIViewAnimationOptionCurveEaseInOut
                         animations:^{
            flyWrap.frame = destRect;
            flyWrap.layer.shadowRadius = 12.0;
            flyWrap.layer.shadowOffset = CGSizeMake(0, 6);
            flyImg.layer.cornerRadius = 14.0;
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

/* Subtle full-screen ripple wave + soft visual shift into the newly restored game state.
 * Hosted directly on the UIWindow so it flows smoothly across the entire screen as the strip dismisses. */
- (void)playLoadRippleAnimation {
    UIWindow *win = self.view.window;
    if (!win) return;

    CGRect winBounds = win.bounds;
    CGRect gameRect = [self gameViewportRectInView:win];
    CGPoint origin = _hasLoadOrigin ? _loadOriginInWindow : CGPointMake(CGRectGetMidX(gameRect), CGRectGetMidY(gameRect));
    UIImage *previewImg = _loadPreviewImage;
    _hasLoadOrigin = NO;
    _loadPreviewImage = nil;

    UIView *fxHost = [[UIView alloc] initWithFrame:winBounds];
    fxHost.userInteractionEnabled = NO;
    fxHost.backgroundColor = UIColor.clearColor;
    fxHost.clipsToBounds = YES;
    [win addSubview:fxHost];

    CGFloat dx = MAX(origin.x, winBounds.size.width - origin.x);
    CGFloat dy = MAX(origin.y, winBounds.size.height - origin.y);
    CGFloat maxR = hypot(dx, dy) * 1.12;
    CAMediaTimingFunction *easeOut = [CAMediaTimingFunction functionWithControlPoints:0.16f :1.0f :0.30f :1.0f];

    if (previewImg) {
        UIImageView *veil = [[UIImageView alloc] initWithFrame:gameRect];
        veil.contentMode = UIViewContentModeScaleAspectFill;
        veil.clipsToBounds = YES;
        veil.image = previewImg;
        veil.alpha = 0.58;
        veil.transform = CGAffineTransformConcat(CGAffineTransformMakeScale(1.032, 1.032), CGAffineTransformMakeTranslation(0, 6.0));
        [fxHost addSubview:veil];

        UIView *shimmer = [[UIView alloc] initWithFrame:gameRect];
        shimmer.backgroundColor = [UIColor colorWithRed:0.86 green:0.95 blue:1.0 alpha:0.14];
        shimmer.alpha = 1.0;
        [fxHost addSubview:shimmer];

        [UIView animateWithDuration:0.40 delay:0.0 options:UIViewAnimationOptionCurveEaseOut animations:^{
            veil.transform = CGAffineTransformIdentity;
            veil.alpha = 0.0;
            shimmer.alpha = 0.0;
        } completion:^(BOOL finished) {
            (void)finished;
            [veil removeFromSuperview];
            [shimmer removeFromSuperview];
        }];
    }

    void (^spawnRing)(CFTimeInterval, CFTimeInterval, CGFloat, CGFloat, CGFloat, UIColor *) =
        ^(CFTimeInterval delay, CFTimeInterval dur, CGFloat startW, CGFloat endW, CGFloat peakAlpha, UIColor *tint) {
        CAShapeLayer *ring = [CAShapeLayer layer];
        ring.frame = winBounds;
        ring.fillColor = UIColor.clearColor.CGColor;
        ring.strokeColor = tint.CGColor;
        ring.lineWidth = startW;
        ring.opacity = 0.0f;
        ring.shadowColor = tint.CGColor;
        ring.shadowOpacity = 0.55f;
        ring.shadowRadius = 14.0;
        ring.shadowOffset = CGSizeZero;

        CGRect r0 = CGRectMake(origin.x - 16.0, origin.y - 16.0, 32.0, 32.0);
        CGRect r1 = CGRectMake(origin.x - maxR, origin.y - maxR, maxR * 2.0, maxR * 2.0);
        CGPathRef p0 = [UIBezierPath bezierPathWithOvalInRect:r0].CGPath;
        CGPathRef p1 = [UIBezierPath bezierPathWithOvalInRect:r1].CGPath;
        ring.path = p1;
        [fxHost.layer addSublayer:ring];

        CFTimeInterval begin = CACurrentMediaTime() + delay;

        CABasicAnimation *pathAnim = [CABasicAnimation animationWithKeyPath:@"path"];
        pathAnim.fromValue = (__bridge id)p0;
        pathAnim.toValue = (__bridge id)p1;

        CABasicAnimation *widthAnim = [CABasicAnimation animationWithKeyPath:@"lineWidth"];
        widthAnim.fromValue = @(startW);
        widthAnim.toValue = @(endW);

        CAKeyframeAnimation *opAnim = [CAKeyframeAnimation animationWithKeyPath:@"opacity"];
        opAnim.values = @[@(0.0), @(peakAlpha), @(peakAlpha * 0.65), @(0.0)];
        opAnim.keyTimes = @[@(0.0), @(0.14), @(0.55), @(1.0)];

        CAAnimationGroup *grp = [CAAnimationGroup animation];
        grp.animations = @[pathAnim, widthAnim, opAnim];
        grp.duration = dur;
        grp.beginTime = begin;
        grp.timingFunction = easeOut;
        grp.fillMode = kCAFillModeBoth;
        grp.removedOnCompletion = NO;
        [ring addAnimation:grp forKey:@"ssRipple"];
    };

    spawnRing(0.00, 0.58, 30.0, 2.0, 0.36, [UIColor colorWithRed:0.88 green:0.96 blue:1.0 alpha:1.0]);
    spawnRing(0.08, 0.56, 14.0, 1.0, 0.22, UIColor.whiteColor);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.70 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [fxHost removeFromSuperview];
    });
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
    TOTKSaveSlotCard *srcCard = [self cardForSlot:slot];
    UIWindow *win = self.view.window;
    if (srcCard && win) {
        _loadOriginInWindow = [win convertPoint:CGPointMake(CGRectGetMidX(srcCard.bounds), CGRectGetMidY(srcCard.bounds)) fromView:srcCard];
        _hasLoadOrigin = YES;
        _loadPreviewImage = srcCard.info.thumb_path[0] ? [UIImage imageWithContentsOfFile:@(srcCard.info.thumb_path)] : nil;
    } else {
        _hasLoadOrigin = NO;
        _loadPreviewImage = nil;
    }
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
            [strongSelf playLoadRippleAnimation];
            [strongSelf handleDismiss];
        } else {
            strongSelf->_hasLoadOrigin = NO;
            strongSelf->_loadPreviewImage = nil;
            [strongSelf setStatus:msg error:YES];
            [strongSelf reloadStrip];
            [[UINotificationFeedbackGenerator new] notificationOccurred:UINotificationFeedbackTypeError];
        }
    };
    void *ptr = (__bridge_retained void *)[cb copy];
    if (!dm_ss_request_load(slot, totk_ss_ios_bridge_cb, ptr)) {
        CFRelease(ptr);
        _busySlot = -1;
        _hasLoadOrigin = NO;
        _loadPreviewImage = nil;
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

- (TOTKSaveSlotCard *)makeCardForInfo:(dm_ss_slot_info_t)info cardW:(CGFloat)cardW cardH:(CGFloat)cardH {
    TOTKSaveSlotCard *card = [[TOTKSaveSlotCard alloc] initWithFrame:CGRectMake(0, 0, cardW, cardH)];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [card.widthAnchor constraintEqualToConstant:cardW],
        [card.heightAnchor constraintEqualToConstant:cardH],
    ]];
    [card applyInfo:info busy:(_busySlot == info.slot)];
    __weak TOTKSaveStatesOverlayController *weakSelf = self;
    if (info.occupied) {
        card.onTap = ^(int s) { [weakSelf loadSlot:s]; };
        card.onOverwrite = ^(int s) { [weakSelf saveSlot:s]; };
        card.onDelete = ^(int s) { [weakSelf deleteSlot:s]; };
    } else {
        card.onTap = ^(int s) { [weakSelf saveSlot:s]; };
    }
    return card;
}

- (void)reloadStrip {
    for (UIView *v in [_stackView.arrangedSubviews copy]) {
        [_stackView removeArrangedSubview:v];
        [v removeFromSuperview];
    }
    [_cards removeAllObjects];

    dm_ss_slot_info_t raw[DM_SS_MAX_SLOTS + 1];
    int n = dm_ss_list_slots(raw, DM_SS_MAX_SLOTS + 1);

    BOOL isWide = self.view.bounds.size.width > 560.0;
    CGFloat cardW = isWide ? 182.0 : 164.0;
    CGFloat cardH = round(cardW * 10.0 / 16.0);

    /* 1. "+" empty save card FIRST (when an empty slot exists in 1..DM_SS_MAX_SLOTS) */
    for (int i = 1; i < n; i++) {
        if (!raw[i].occupied) {
            TOTKSaveSlotCard *card = [self makeCardForInfo:raw[i] cardW:cardW cardH:cardH];
            [_stackView addArrangedSubview:card];
            [_cards addObject:card];
            break;
        }
    }

    /* 2. Occupied screenshots sorted NEWEST-FIRST */
    dm_ss_slot_info_t occ[DM_SS_MAX_SLOTS];
    int n_occ = 0;
    for (int i = 1; i < n; i++) {
        if (raw[i].occupied) occ[n_occ++] = raw[i];
    }
    for (int i = 0; i < n_occ; i++) {
        for (int j = i + 1; j < n_occ; j++) {
            if (occ[j].timestamp_unix > occ[i].timestamp_unix) {
                dm_ss_slot_info_t tmp = occ[i]; occ[i] = occ[j]; occ[j] = tmp;
            }
        }
    }
    for (int i = 0; i < n_occ; i++) {
        TOTKSaveSlotCard *card = [self makeCardForInfo:occ[i] cardW:cardW cardH:cardH];
        [_stackView addArrangedSubview:card];
        [_cards addObject:card];
    }

    if (_cards.count == 0) {
        _focusIndex = -1;
    } else if (_focusIndex >= (NSInteger)_cards.count) {
        _focusIndex = (NSInteger)_cards.count - 1;
    }
    [self syncFocusUIAnimated:NO];
    [self.view setNeedsLayout];
}
@end
