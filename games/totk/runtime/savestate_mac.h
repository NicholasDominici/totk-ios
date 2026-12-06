/* Minimal Save States floating HUD panel for macOS (included by frontend.m).
 * Click any screenshot to resume, click an empty slot to save, or press-and-hold / right-click to overwrite or delete.
 */
#pragma once
#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#include "savestate.h"

@interface DmSaveSlotCardView : NSView
@property (nonatomic) dm_ss_slot_info_t info;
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

- (void)applyInfo:(dm_ss_slot_info_t)info {
    _info = info;
    if (info.occupied) {
        self.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.18].CGColor;
        self.layer.borderWidth = 1.0;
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
        self.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.18].CGColor;
        self.layer.borderWidth = 1.0;
        _imgView.image = nil;
        _imgView.hidden = YES;
        _scrim.hidden = YES;
        _timeLabel.stringValue = @"";
        _plusLabel.hidden = NO;
    }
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
@end

@implementation DmSaveStatesPanel {
    NSMutableArray<DmSaveSlotCardView *> *_cards;
    NSTextField *_statusLabel;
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
    _statusLabel.frame = NSMakeRect(130, 318, 560, 17);
    [bg addSubview:_statusLabel];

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

@interface DmSaveStatesMenuTarget : NSObject
@end
@implementation DmSaveStatesMenuTarget
- (void)openGallery:(id)sender {
    (void)sender;
    if (!g_ss_panel) g_ss_panel = [DmSaveStatesPanel new];
    [g_ss_panel refresh];
    [g_ss_panel makeKeyAndOrderFront:nil];
}
@end

static DmSaveStatesMenuTarget *g_ss_target;
