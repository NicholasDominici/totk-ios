/* Minimal floating Save States bottom-strip overlay over the live game (iOS, iPadOS & iPhone Duo). */
#import "TOTKSaveStatesOverlay.h"
#import <QuartzCore/QuartzCore.h>
#include "savestate.h"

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
@property (nonatomic, copy) void (^onTap)(int slot);
@property (nonatomic, copy) void (^onOverwrite)(int slot);
@property (nonatomic, copy) void (^onDelete)(int slot);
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

    /* Crisp continuous rounded border (solid for occupied, dashed for "+") */
    _borderLayer = [CAShapeLayer layer];
    _borderLayer.fillColor = UIColor.clearColor.CGColor;
    [_clipView.layer addSublayer:_borderLayer];

    [self addTarget:self action:@selector(handleTap) forControlEvents:UIControlEventTouchUpInside];
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    _fallbackGrad.frame = b;
    _scrimGrad.frame = b;
    _timeLabel.frame = CGRectMake(10, b.size.height - 24, b.size.width - 20, 16);
    _spinner.center = CGPointMake(CGRectGetMidX(b), CGRectGetMidY(b));
    _borderLayer.frame = b;
    CGFloat inset = _info.occupied ? 0.5 : 0.625;
    _borderLayer.path = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(b, inset, inset) cornerRadius:14.0 - inset].CGPath;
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

        _borderLayer.strokeColor = [UIColor colorWithWhite:1 alpha:0.24].CGColor;
        _borderLayer.lineWidth = 1.0;
        _borderLayer.lineDashPattern = nil;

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
        _borderLayer.strokeColor = [UIColor colorWithWhite:1 alpha:0.22].CGColor;
        _borderLayer.lineWidth = 1.25;
        _borderLayer.lineDashPattern = @[@6, @5];
        if (_ctxInteraction) {
            [self removeInteraction:_ctxInteraction];
            _ctxInteraction = nil;
        }
    }

    _busyOverlay.hidden = !busy;
    if (busy) [_spinner startAnimating];
    else [_spinner stopAnimating];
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
    UIScrollView *_scrollView;
    UIStackView *_stackView;
    int _busySlot;
    NSString *_statusText;
    BOOL _statusError;
}

- (instancetype)init {
    if (!(self = [super initWithNibName:nil bundle:nil])) return nil;
    self.modalPresentationStyle = UIModalPresentationOverFullScreen;
    self.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    _busySlot = -1;
    return self;
}

- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;

    /* Tap anywhere on the live game above the floating strip to dismiss */
    _backdropTapView = [[UIView alloc] initWithFrame:self.view.bounds];
    _backdropTapView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _backdropTapView.backgroundColor = [UIColor colorWithWhite:0 alpha:0.001];
    UITapGestureRecognizer *dismissTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleDismiss)];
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
        [_stackView.topAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.topAnchor constant:6],
        [_stackView.bottomAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.bottomAnchor constant:-6],
        [_stackView.leadingAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.leadingAnchor],
        [_stackView.trailingAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.trailingAnchor],
        [_stackView.heightAnchor constraintEqualToAnchor:_scrollView.frameLayoutGuide.heightAnchor constant:-12],
    ]];

    [self reloadStrip];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect b = self.view.bounds;
    UIEdgeInsets safe = self.view.safeAreaInsets;
    BOOL isWide = b.size.width > 560.0;
    CGFloat cardW = isWide ? 182.0 : 164.0;
    CGFloat cardH = round(cardW * 10.0 / 16.0);
    CGFloat bottomPad = MAX(safe.bottom, 14.0);
    CGFloat stripH = cardH + 12.0;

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

- (void)handleDismiss {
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

- (void)saveSlot:(int)slot {
    if (_busySlot >= 0) return;
    _busySlot = slot;
    [self setStatus:@"Saving…" error:NO];
    [self reloadStrip];

    __weak TOTKSaveStatesOverlayController *weakSelf = self;
    TOTKSSCallbackBlock cb = ^(int s, int isLoad, int ok, NSString *msg) {
        (void)s; (void)isLoad;
        TOTKSaveStatesOverlayController *strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf->_busySlot = -1;
        [strongSelf setStatus:(ok ? nil : msg) error:!ok];
        [strongSelf reloadStrip];
        [[UINotificationFeedbackGenerator new] notificationOccurred:(ok ? UINotificationFeedbackTypeSuccess : UINotificationFeedbackTypeError)];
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
        [self setStatus:@"Saved in an earlier session" error:YES];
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

    dm_ss_slot_info_t raw[DM_SS_MAX_SLOTS + 1];
    int n = dm_ss_list_slots(raw, DM_SS_MAX_SLOTS + 1);

    BOOL isWide = self.view.bounds.size.width > 560.0;
    CGFloat cardW = isWide ? 182.0 : 164.0;
    CGFloat cardH = round(cardW * 10.0 / 16.0);

    /* 1. "+" empty save card FIRST (when an empty slot exists in 1..DM_SS_MAX_SLOTS) */
    for (int i = 1; i < n; i++) {
        if (!raw[i].occupied) {
            [_stackView addArrangedSubview:[self makeCardForInfo:raw[i] cardW:cardW cardH:cardH]];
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
        [_stackView addArrangedSubview:[self makeCardForInfo:occ[i] cardW:cardW cardH:cardH]];
    }
    [self.view setNeedsLayout];
}
@end
