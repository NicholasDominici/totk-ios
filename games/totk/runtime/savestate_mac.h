/* Minimal Save States floating HUD panel for macOS (included by frontend.m).
 * Mouse: click screenshot to resume, click + to save, press-and-hold or right-click to overwrite or delete.
 * Gamepad: ZL+ZR+Minus toggles panel; D-pad/Left Stick navigates; A resumes/saves; hold A or X/Y for Overwrite/Delete; B closes.
 */
#pragma once
#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#include "savestate.h"

@interface DmSaveSlotCardView : NSView
@property (nonatomic) dm_ss_slot_info_t info;
@property (nonatomic) BOOL gamepadFocused;
@property (nonatomic, copy) void (^onLoad)(int slot);
@property (nonatomic, copy) void (^onSave)(int slot);
@property (nonatomic, copy) void (^onDelete)(int slot);
@end

@implementation DmSaveSlotCardView {
    NSImageView *_imgView;
    NSView *_scrim;
    NSTextField *_timeLabel;
    NSTextField *_plusLabel;
}

- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.wantsLayer = YES;
    self.layer.cornerRadius = 12.0;
    self.layer.masksToBounds = YES;
    self.layer.backgroundColor = [NSColor colorWithWhite:1 alpha:0.06].CGColor;

    _imgView = [[NSImageView alloc] initWithFrame:self.bounds];
    _imgView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    _imgView.imageScaling = NSImageScaleAxesIndependently;
    _imgView.wantsLayer = YES;
    _imgView.layer.contentsGravity = kCAGravityResizeAspectFill;
    [self addSubview:_imgView];

    _scrim = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, frame.size.width, 46)];
    _scrim.autoresizingMask = NSViewWidthSizable | NSViewMaxYMargin;
    _scrim.wantsLayer = YES;
    CAGradientLayer *grad = [CAGradientLayer layer];
    grad.colors = @[
        (id)[NSColor colorWithWhite:0 alpha:0.74].CGColor,
        (id)[NSColor colorWithWhite:0 alpha:0.0].CGColor,
    ];
    grad.startPoint = CGPointMake(0.5, 0.0);
    grad.endPoint = CGPointMake(0.5, 1.0);
    grad.frame = _scrim.bounds;
    grad.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
    [_scrim.layer addSublayer:grad];
    [self addSubview:_scrim];

    _timeLabel = [NSTextField labelWithString:@""];
    _timeLabel.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightSemibold];
    _timeLabel.textColor = [NSColor colorWithWhite:1 alpha:0.95];
    _timeLabel.frame = NSMakeRect(10, 7, frame.size.width - 20, 16);
    _timeLabel.autoresizingMask = NSViewWidthSizable | NSViewMaxYMargin;
    [self addSubview:_timeLabel];

    _plusLabel = [NSTextField labelWithString:@"+"];
    _plusLabel.font = [NSFont systemFontOfSize:24 weight:NSFontWeightLight];
    _plusLabel.textColor = [NSColor colorWithWhite:1 alpha:0.46];
    _plusLabel.alignment = NSTextAlignmentCenter;
    _plusLabel.frame = NSMakeRect(0, (frame.size.height - 28) / 2.0, frame.size.width, 28);
    _plusLabel.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin | NSViewMaxYMargin;
    [self addSubview:_plusLabel];

    NSPressGestureRecognizer *hold = [[NSPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleLongPress:)];
    hold.minimumPressDuration = 0.45;
    [self addGestureRecognizer:hold];

    return self;
}

- (void)updateBorder {
    if (_gamepadFocused) {
        self.layer.borderColor = NSColor.whiteColor.CGColor;
        self.layer.borderWidth = 2.5;
        _plusLabel.textColor = [NSColor colorWithWhite:1 alpha:0.95];
    } else {
        self.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.18].CGColor;
        self.layer.borderWidth = 1.0;
        _plusLabel.textColor = [NSColor colorWithWhite:1 alpha:0.46];
    }
}

- (void)setGamepadFocused:(BOOL)gamepadFocused {
    _gamepadFocused = gamepadFocused;
    [self updateBorder];
}

- (void)applyInfo:(dm_ss_slot_info_t)info {
    _info = info;
    if (info.occupied) {
        _plusLabel.hidden = YES;
        _imgView.hidden = NO;
        _scrim.hidden = NO;
        _imgView.alphaValue = info.live_session ? 1.0 : 0.62;

        NSImage *img = info.thumb_path[0] ? [[NSImage alloc] initWithContentsOfFile:@(info.thumb_path)] : nil;
        _imgView.image = img;

        NSTimeInterval dt = [[NSDate date] timeIntervalSince1970] - (double)info.timestamp_unix;
        if (dt < 0) dt = 0;
        if (info.timestamp_unix == 0) _timeLabel.stringValue = @"";
        else if (dt < 10) _timeLabel.stringValue = @"Just now";
        else if (dt < 60) _timeLabel.stringValue = [NSString stringWithFormat:@"%ds ago", (int)dt];
        else if (dt < 3600) _timeLabel.stringValue = [NSString stringWithFormat:@"%dm ago", (int)(dt / 60)];
        else if (dt < 86400) _timeLabel.stringValue = [NSString stringWithFormat:@"%dh ago", (int)(dt / 3600)];
        else _timeLabel.stringValue = [NSString stringWithFormat:@"%dd ago", (int)(dt / 86400)];
    } else {
        _imgView.image = nil;
        _imgView.hidden = YES;
        _scrim.hidden = YES;
        _timeLabel.stringValue = @"";
        _plusLabel.hidden = NO;
    }
    [self updateBorder];
}

- (NSMenu *)slotContextMenu {
    if (!_info.occupied) return nil;
    NSMenu *m = [[NSMenu alloc] initWithTitle:@""];
    [m addItemWithTitle:@"Overwrite" action:@selector(menuOverwrite:) keyEquivalent:@""].target = self;
    [m addItemWithTitle:@"Delete" action:@selector(menuDelete:) keyEquivalent:@""].target = self;
    return m;
}

- (NSMenu *)menuForEvent:(NSEvent *)event {
    (void)event;
    return [self slotContextMenu];
}

- (void)handleLongPress:(NSPressGestureRecognizer *)g {
    if (g.state != NSGestureRecognizerStateBegan || !_info.occupied) return;
    NSMenu *m = [self slotContextMenu];
    if (m) [NSMenu popUpContextMenu:m withEvent:NSApp.currentEvent forView:self];
}

- (void)mouseUp:(NSEvent *)event {
    (void)event;
    if (_info.occupied) {
        if (self.onLoad) self.onLoad(_info.slot);
    } else {
        if (self.onSave) self.onSave(_info.slot);
    }
}

- (void)menuOverwrite:(id)s { (void)s; if (self.onSave) self.onSave(_info.slot); }
- (void)menuDelete:(id)s { (void)s; if (self.onDelete) self.onDelete(_info.slot); }
@end

@interface DmSaveStatesPanel : NSPanel
- (void)refresh;
- (void)showWithGamepadFocus:(BOOL)focus;
@end

@implementation DmSaveStatesPanel {
    NSMutableArray<DmSaveSlotCardView *> *_cards;
    NSTextField *_statusLabel;
    NSView *_actionBar;
    NSButton *_overwriteBtn;
    NSButton *_deleteBtn;
    NSTimer *_padTimer;
    uint64_t _prevBtn;
    BOOL _pollReady;
    int _focusIdx;          /* -1 = no gamepad focus */
    int _actionSlot;        /* 0 = action bar closed */
    int _actionSel;         /* 0 = Overwrite, 1 = Delete */
    int _navDir;
    CFTimeInterval _navNextTime;
    CFTimeInterval _aDownTime;
    BOOL _aHoldFired;
}

- (instancetype)init {
    NSRect r = NSMakeRect(0, 0, 860, 356);
    self = [super initWithContentRect:r
                            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskUtilityWindow | NSWindowStyleMaskHUDWindow
                              backing:NSBackingStoreBuffered
                                defer:NO];
    if (!self) return nil;
    self.title = @"Save States";
    self.floatingPanel = YES;
    self.releasedWhenClosed = NO;
    self.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    _focusIdx = -1;

    NSVisualEffectView *bg = [[NSVisualEffectView alloc] initWithFrame:r];
    bg.material = NSVisualEffectMaterialHUDWindow;
    bg.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    bg.state = NSVisualEffectStateActive;
    self.contentView = bg;

    NSTextField *hdr = [NSTextField labelWithString:@"Save States"];
    hdr.font = [NSFont systemFontOfSize:17 weight:NSFontWeightBold];
    hdr.textColor = NSColor.whiteColor;
    hdr.frame = NSMakeRect(16, 316, 160, 22);
    [bg addSubview:hdr];

    _statusLabel = [NSTextField labelWithString:@""];
    _statusLabel.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
    _statusLabel.textColor = [NSColor colorWithWhite:1 alpha:0.65];
    _statusLabel.frame = NSMakeRect(130, 318, 420, 17);
    [bg addSubview:_statusLabel];

    /* Inline gamepad action pill (Overwrite / Delete) — hidden until hold-A or X/Y */
    _actionBar = [[NSView alloc] initWithFrame:NSMakeRect(560, 312, 190, 30)];
    _actionBar.wantsLayer = YES;
    _actionBar.layer.cornerRadius = 15;
    _actionBar.layer.backgroundColor = [NSColor colorWithWhite:0.15 alpha:0.95].CGColor;
    _actionBar.hidden = YES;
    _overwriteBtn = [NSButton buttonWithTitle:@"Overwrite" target:self action:@selector(actionOverwrite:)];
    _overwriteBtn.bordered = NO;
    _overwriteBtn.wantsLayer = YES;
    _overwriteBtn.layer.cornerRadius = 11;
    _overwriteBtn.frame = NSMakeRect(4, 4, 92, 22);
    [_actionBar addSubview:_overwriteBtn];
    _deleteBtn = [NSButton buttonWithTitle:@"Delete" target:self action:@selector(actionDelete:)];
    _deleteBtn.bordered = NO;
    _deleteBtn.wantsLayer = YES;
    _deleteBtn.layer.cornerRadius = 11;
    _deleteBtn.frame = NSMakeRect(100, 4, 86, 22);
    [_actionBar addSubview:_deleteBtn];
    [bg addSubview:_actionBar];

    NSButton *saveBtn = [NSButton buttonWithTitle:@"+ Save" target:self action:@selector(saveNextPressed:)];
    saveBtn.bezelStyle = NSBezelStyleRounded;
    saveBtn.frame = NSMakeRect(760, 313, 84, 28);
    [bg addSubview:saveBtn];

    _cards = [NSMutableArray array];
    const CGFloat pad = 16, gap = 14, cw = 196, ch = 128;
    for (int i = 0; i < DM_SS_MAX_SLOTS; i++) {
        int col = i % 4, row = i / 4;
        CGFloat x = pad + col * (cw + gap);
        CGFloat y = 294 - (row + 1) * ch - row * gap;
        DmSaveSlotCardView *card = [[DmSaveSlotCardView alloc] initWithFrame:NSMakeRect(x, y, cw, ch)];
        __weak DmSaveStatesPanel *weakSelf = self;
        card.onLoad = ^(int slot) { [weakSelf doLoad:slot]; };
        card.onSave = ^(int slot) { [weakSelf doSave:slot]; };
        card.onDelete = ^(int slot) {
            dm_ss_delete_slot(slot);
            [weakSelf refresh];
        };
        [bg addSubview:card];
        [_cards addObject:card];
    }
    [self center];
    [self refresh];
    return self;
}

- (void)showWithGamepadFocus:(BOOL)focus {
    [self refresh];
    _actionSlot = 0;
    _actionBar.hidden = YES;
    _focusIdx = focus ? 0 : -1;
    [self syncFocusUI];
    [self makeKeyAndOrderFront:nil];
    [self startGamepadPoll];
}

- (void)orderOut:(id)sender {
    [self stopGamepadPoll];
    [super orderOut:sender];
}

- (void)close {
    [self stopGamepadPoll];
    [super close];
}

- (void)startGamepadPoll {
    dm_ss_input_hold(1);
    _pollReady = NO;
    _navDir = 0;
    _aDownTime = 0;
    _aHoldFired = NO;
    [_padTimer invalidate];
    __weak DmSaveStatesPanel *weakSelf = self;
    _padTimer = [NSTimer timerWithTimeInterval:1.0 / 60.0 repeats:YES block:^(NSTimer *t) {
        (void)t;
        [weakSelf pollGamepad];
    }];
    [[NSRunLoop mainRunLoop] addTimer:_padTimer forMode:NSRunLoopCommonModes];
}

- (void)stopGamepadPoll {
    [_padTimer invalidate];
    _padTimer = nil;
    _actionSlot = 0;
    _actionBar.hidden = YES;
    dm_ss_input_hold(0);
}

- (void)syncFocusUI {
    for (int i = 0; i < (int)_cards.count; i++) {
        _cards[i].gamepadFocused = (i == _focusIdx);
    }
}

- (void)syncActionBarUI {
    _actionBar.hidden = (_actionSlot == 0);
    if (_actionSlot == 0) return;
    _overwriteBtn.layer.backgroundColor = (_actionSel == 0 ? NSColor.whiteColor : [NSColor colorWithWhite:1 alpha:0.12]).CGColor;
    _overwriteBtn.attributedTitle = [[NSAttributedString alloc] initWithString:@"Overwrite" attributes:@{
        NSFontAttributeName: [NSFont systemFontOfSize:11.5 weight:NSFontWeightSemibold],
        NSForegroundColorAttributeName: _actionSel == 0 ? NSColor.blackColor : NSColor.whiteColor,
    }];
    _deleteBtn.layer.backgroundColor = (_actionSel == 1 ? [NSColor colorWithRed:0.88 green:0.16 blue:0.20 alpha:1.0] : [NSColor colorWithWhite:1 alpha:0.12]).CGColor;
    _deleteBtn.attributedTitle = [[NSAttributedString alloc] initWithString:@"Delete" attributes:@{
        NSFontAttributeName: [NSFont systemFontOfSize:11.5 weight:NSFontWeightSemibold],
        NSForegroundColorAttributeName: _actionSel == 1 ? NSColor.whiteColor : [NSColor colorWithRed:1 green:0.45 blue:0.45 alpha:1.0],
    }];
}

- (void)pollGamepad {
    if (!self.isVisible) { [self stopGamepadPoll]; return; }
    uint64_t b = 0; int32_t axes[4] = {0, 0, 0, 0};
    dm_ss_input_peek(&b, axes);
    CFTimeInterval now = CACurrentMediaTime();
    if (!_pollReady) { _prevBtn = b; _pollReady = YES; return; }
    uint64_t pressed = b & ~_prevBtn;
    uint64_t released = ~b & _prevBtn;
    _prevBtn = b;

    const uint64_t kA = 1ull << 0, kB = 1ull << 1, kX = 1ull << 2, kY = 1ull << 3;
    const uint64_t kL = 1ull << 12, kU = 1ull << 13, kR = 1ull << 14, kD = 1ull << 15;
    int dir = 0;
    if ((b & kL) || axes[0] < -14000) dir = 1;
    else if ((b & kR) || axes[0] > 14000) dir = 2;
    else if ((b & kU) || axes[1] > 14000) dir = 3;
    else if ((b & kD) || axes[1] < -14000) dir = 4;

    if (_actionSlot > 0) {
        if (dir) {
            BOOL changed = (dir != _navDir);
            if (changed || now >= _navNextTime) {
                _navDir = dir;
                _navNextTime = now + (changed ? 0.30 : 0.16);
                _actionSel = _actionSel ? 0 : 1;
                [self syncActionBarUI];
            }
        } else {
            _navDir = 0;
        }
        if (pressed & kB) { _actionSlot = 0; [self syncActionBarUI]; return; }
        if (pressed & kA) {
            int s = _actionSlot, sel = _actionSel;
            _actionSlot = 0; [self syncActionBarUI];
            if (sel == 0) [self doSave:s];
            else { dm_ss_delete_slot(s); [self refresh]; }
            return;
        }
        return;
    }

    if (dir) {
        BOOL fire = NO;
        if (dir != _navDir) { _navDir = dir; _navNextTime = now + 0.30; fire = YES; }
        else if (now >= _navNextTime) { _navNextTime = now + 0.14; fire = YES; }
        if (fire) {
            if (_focusIdx < 0) { _focusIdx = 0; }
            else {
                int col = _focusIdx % 4, row = _focusIdx / 4;
                if (dir == 1 && col > 0) col--;
                else if (dir == 2 && col < 3) col++;
                else if (dir == 3 && row > 0) row--;
                else if (dir == 4 && row < 1) row++;
                int next = row * 4 + col;
                if (next < (int)_cards.count) _focusIdx = next;
            }
            [self syncFocusUI];
        }
    } else {
        _navDir = 0;
    }

    if (pressed & kB) { [self orderOut:nil]; return; }

    if (pressed & (kX | kY)) {
        if (_focusIdx < 0) { _focusIdx = 0; [self syncFocusUI]; }
        if (_focusIdx < (int)_cards.count && _cards[_focusIdx].info.occupied) {
            _actionSlot = _cards[_focusIdx].info.slot;
            _actionSel = 0;
            [self syncActionBarUI];
        }
        return;
    }

    if (pressed & kA) {
        if (_focusIdx < 0) { _focusIdx = 0; [self syncFocusUI]; return; }
        if (_focusIdx < (int)_cards.count) {
            dm_ss_slot_info_t info = _cards[_focusIdx].info;
            if (!info.occupied) {
                [self doSave:info.slot];
                _aDownTime = 0; _aHoldFired = NO;
            } else {
                _aDownTime = now; _aHoldFired = NO;
            }
        }
    }
    if (_aDownTime > 0 && !_aHoldFired && (b & kA) && (now - _aDownTime >= 0.42)) {
        _aHoldFired = YES; _aDownTime = 0;
        if (_focusIdx >= 0 && _focusIdx < (int)_cards.count && _cards[_focusIdx].info.occupied) {
            _actionSlot = _cards[_focusIdx].info.slot;
            _actionSel = 0;
            [self syncActionBarUI];
        }
    }
    if (released & kA) {
        if (_aDownTime > 0 && !_aHoldFired && _focusIdx >= 0 && _focusIdx < (int)_cards.count && _cards[_focusIdx].info.occupied) {
            [self doLoad:_cards[_focusIdx].info.slot];
        }
        _aDownTime = 0; _aHoldFired = NO;
    }
}

- (void)actionOverwrite:(id)s { (void)s; int sl = _actionSlot; _actionSlot = 0; [self syncActionBarUI]; if (sl) [self doSave:sl]; }
- (void)actionDelete:(id)s { (void)s; int sl = _actionSlot; _actionSlot = 0; [self syncActionBarUI]; if (sl) { dm_ss_delete_slot(sl); [self refresh]; } }

static void ss_mac_panel_cb(int slot, int is_load, int ok, const char *msg, void *user) {
    DmSaveStatesPanel *panel = (__bridge_transfer DmSaveStatesPanel *)user;
    NSString *text = msg && *msg ? @(msg) : (ok ? @"" : @"Failed");
    dispatch_async(dispatch_get_main_queue(), ^{
        panel->_statusLabel.stringValue = ok ? @"" : text;
        [panel refresh];
        if (is_load && ok) [panel orderOut:nil];
        (void)slot;
    });
}

- (void)saveNextPressed:(id)sender {
    (void)sender;
    [self doSave:dm_ss_find_next_empty_slot()];
}

- (void)doSave:(int)slot {
    _statusLabel.stringValue = @"Saving…";
    if (!dm_ss_request_save(slot, ss_mac_panel_cb, (__bridge_retained void *)self)) {
        CFRelease((__bridge CFTypeRef)self);
        _statusLabel.stringValue = @"Save already in progress";
    }
}

- (void)doLoad:(int)slot {
    _statusLabel.stringValue = @"";
    if (!dm_ss_request_load(slot, ss_mac_panel_cb, (__bridge_retained void *)self)) {
        CFRelease((__bridge CFTypeRef)self);
        _statusLabel.stringValue = @"Saved in an earlier session";
    }
}

- (void)refresh {
    dm_ss_slot_info_t info[DM_SS_MAX_SLOTS + 1];
    dm_ss_list_slots(info, DM_SS_MAX_SLOTS + 1);
    for (int i = 0; i < DM_SS_MAX_SLOTS && i < (int)_cards.count; i++) {
        [_cards[i] applyInfo:info[i + 1]];
    }
}
@end

static DmSaveStatesPanel *g_ss_panel;

static void ss_mac_toggle_from_pad(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!g_ss_panel) g_ss_panel = [DmSaveStatesPanel new];
        if (g_ss_panel.isVisible) [g_ss_panel orderOut:nil];
        else [g_ss_panel showWithGamepadFocus:YES];
    });
}

@interface DmSaveStatesMenuTarget : NSObject
@end
@implementation DmSaveStatesMenuTarget
- (void)openGallery:(id)sender {
    (void)sender;
    if (!g_ss_panel) g_ss_panel = [DmSaveStatesPanel new];
    [g_ss_panel showWithGamepadFocus:NO];
}
@end

static DmSaveStatesMenuTarget *g_ss_target;
