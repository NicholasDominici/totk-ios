// Native game entry point and scene lifecycle for iPhone and iPad, including iPadOS 27.
// Portrait, and an iPhone Duo half folded over a horizontal fold, put the picture in the
// upper area and every touch control in the lower one (dm_split_layout.h, nxnative e2fadf22
// via Odyssey 45998cb); the live narrow camera/HUD follows that area's aspect. Landscape
// keeps the controls over a full-screen picture.
#import <UIKit/UIKit.h>
#import <AVFAudio/AVFAudio.h>
#import <QuartzCore/CAMetalLayer.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <math.h>
#include "runtime.h"
#include "dm_display_geometry.h"
#include "totk_scene_geometry.h"
#include "dm_split_layout.h"
#include "feedback_preferences_ios.h"
#include "simple_settings_ios.h"
#import "touch_pad.h"
#import "TOTKCloudSave.h"
#import "TOTKSettings.h"
#import "TOTKSaveStatesOverlay.h"
#import "DmFPSOverlay.h"
#include "fps_overlay.h"
#include "savestate.h"

int totk_host_main(int argc, char **argv);
void runtime_ios_attach_layer(CAMetalLayer *layer, UIView *host);
int runtime_ios_update_geometry_insets(CAMetalLayer *layer, UIView *host, UIEdgeInsets insets);
double runtime_ios_picture_aspect(void);
int runtime_ios_live_display_profile(void);
static char *host_argv[3];
static BOOL g_romfs_ready;
static NSString *g_docs_dir;
static NSString *g_res_dir;
static void *run_host(void *unused) { (void)unused; return (void *)(intptr_t)totk_host_main(3, host_argv); }

static BOOL totk_romfs_dir_valid(NSFileManager *fm, NSString *dir) {
    if (!dir.length) return NO;
    BOOL hasIndex = [fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"runtime-index.bin"]];
    BOOL hasImage = [fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"romfs.bin"]] ||
                    [fm fileExistsAtPath:[dir stringByAppendingPathComponent:@"romfs.bin.000"]];
    return hasIndex && hasImage;
}

static NSString *totk_locate_romfs(NSFileManager *fm, NSString *docs, NSString *res) {
    NSArray<NSString *> *candidates = @[
        [docs stringByAppendingPathComponent:@"romfs"],
        [docs stringByAppendingPathComponent:@"GameData/romfs"],
        docs,
        [res stringByAppendingPathComponent:@"romfs"],
    ];
    for (NSString *dir in candidates) {
        if (totk_romfs_dir_valid(fm, dir)) return dir;
    }
    return nil;
}

static void totk_exclude_from_backup(NSFileManager *fm, NSString *path) {
    if (!path.length || ![fm fileExistsAtPath:path]) return;
    NSURL *url = [NSURL fileURLWithPath:path];
    [url setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
}
/* The desktop keyboard-overlay shortcut has no counterpart on iOS. */
void runtime_shortcut_help_toggle(void) {}

/* Keep game audio active even when the hardware silent/ringer switch is off. */
static void totk_ios_audio_session(void) {
    AVAudioSession *s = [AVAudioSession sharedInstance];
    NSError *e = nil;
    if (![s setCategory:AVAudioSessionCategoryPlayback error:&e]) {
        fprintf(stderr, "[totk-audio] setCategory Playback failed: %s\n", e.localizedDescription.UTF8String);
    }
    [s setPreferredSampleRate:48000 error:nil];
    [s setPreferredIOBufferDuration:0.005 error:nil];
    e = nil;
    if (![s setActive:YES error:&e]) {
        fprintf(stderr, "[totk-audio] setActive failed: %s\n", e.localizedDescription.UTF8String);
    }
}

static void totk_ios_audio_session_register_observers(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserverForName:AVAudioSessionInterruptionNotification
                        object:[AVAudioSession sharedInstance]
                         queue:nil
                    usingBlock:^(NSNotification *note) {
            NSNumber *typeVal = note.userInfo[AVAudioSessionInterruptionTypeKey];
            if (typeVal && (AVAudioSessionInterruptionType)typeVal.unsignedIntegerValue == AVAudioSessionInterruptionTypeEnded) {
                totk_ios_audio_session();
            }
        }];
        [nc addObserverForName:AVAudioSessionMediaServicesWereResetNotification
                        object:[AVAudioSession sharedInstance]
                         queue:nil
                    usingBlock:^(NSNotification *note) {
            (void)note;
            totk_ios_audio_session();
        }];
    });
}

@interface TOTKMetalView : UIView @end
@implementation TOTKMetalView
+ (Class)layerClass { return CAMetalLayer.class; }
@end

// Reads UIKit's division regions (an iPhone Duo's fold, iOS 27.1) in updateConstraints, which
// registers the view for UIKit's invalidation when the regions change, and lays out again.
@interface TOTKRootView : UIView @end
@implementation TOTKRootView
+ (BOOL)requiresConstraintBasedLayout { return YES; }
- (void)updateConstraints {
#if __has_include(<UIKit/UIHingeInteraction.h>)
    if (@available(iOS 27.1, *)) {
        [self reservedRegionsOfKind:UIViewReservedRegionKind.divisionRegionKind options:UIViewReservedRegionQueryOptionsIncludeInactive];
        [self setNeedsLayout];
    }
#endif
    [super updateConstraints];
}
@end

@interface TOTKGameController : UIViewController
@property(nonatomic,strong) TOTKMetalView *gameView;
@property(nonatomic,strong) TOTKTouchPad *touchPad;
@property(nonatomic,strong) DmFPSOverlay *fpsOverlay;
@property(nonatomic,weak) TOTKSaveStatesOverlayController *saveStatesOverlay;
@property(nonatomic) BOOL partiallyOpen;        // an iPhone Duo's hinge half open (UIHingeInteraction, iOS 27.1)
@property(nonatomic) NSInteger hingeStatus;     // UIHingeStatus; 0 (unknown) without a hinge
@property(nonatomic,copy) NSString *regionLog;  // division regions of the last layout, for the log line
@property(nonatomic,copy) NSString *layoutLog;
- (BOOL)openSettings;
- (void)openSaveStatesWithGamepadFocus:(BOOL)gamepadFocus;
- (void)toggleSaveStatesFromGamepad;
- (void)updateDisplayGeometry;
@end
static __weak TOTKGameController *g_totkGameController;
void totk_savestates_toggle(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ totk_savestates_toggle(); });
        return;
    }
    [g_totkGameController toggleSaveStatesFromGamepad];
}
@implementation TOTKGameController
- (void)loadView { self.view = [TOTKRootView new]; }
- (void)viewDidLoad {
    [super viewDidLoad];
    g_totkGameController = self;
    dm_ss_register_toggle_cb(totk_savestates_toggle);
    self.view.backgroundColor = UIColor.blackColor;
#if __has_include(<UIKit/UIHingeInteraction.h>)
    if (@available(iOS 27.1, *)) {
        __weak TOTKGameController *weakSelf = self;
        [self.view addInteraction:[[UIHingeInteraction alloc] initWithUpdateHandler:^(UIHingeInteraction *interaction, UIHingeInteractionUpdate *update) {
            (void)interaction; [weakSelf hingeChanged:update.hinge];
        }]];
    }
#endif
    self.gameView = [[TOTKMetalView alloc] initWithFrame:self.view.bounds];
    // Narrow live scenes own the full view; the renderer fits a source-bound
    // baseline only when a layout/profile is explicitly unqualified.
    self.gameView.autoresizingMask = UIViewAutoresizingNone;
    [self.view addSubview:self.gameView];
    [self updateDisplayGeometry];
    runtime_ios_attach_layer((CAMetalLayer *)self.gameView.layer, self.gameView);
    TOTKTouchPad *pad=[[TOTKTouchPad alloc] initWithFrame:self.view.bounds];pad.autoresizingMask=UIViewAutoresizingFlexibleWidth|UIViewAutoresizingFlexibleHeight;[self.view addSubview:pad];
    runtime_device_motion_body(pad);   // full screen over the picture: iOS 27+ motion arrives in its frame
    self.touchPad=pad;__weak TOTKGameController *weakSelf=self;
    pad.settingsRequested=^BOOL{return [weakSelf openSettings];};
    self.fpsOverlay=[[DmFPSOverlay alloc] initWithPresentedFrames:^{return fps_overlay_displayed_frames();}
        generatedFrames:^{return fps_overlay_generated_frames();} initiallyVisible:fps_overlay_enabled()];
    [self.view addSubview:self.fpsOverlay];
}
#if __has_include(<UIKit/UIHingeInteraction.h>)
- (void)hingeChanged:(UIHinge *)hinge API_AVAILABLE(ios(27.1)) {
    NSInteger status = hinge ? hinge.status : UIHingeStatusUnknown;
    if (self.hingeStatus != status) { self.hingeStatus = status; fprintf(stderr,"[totk-layout] Duo hinge status %ld\n",(long)status); }
    self.partiallyOpen = status == UIHingeStatusPartiallyOpen;
    [self.view setNeedsUpdateConstraints];
    [self.view setNeedsLayout];
}
#endif
// UIKit's division region (a Duo's fold with its interactive margins; iOS 27.1) when it crosses the view horizontally, else CGRectNull
- (CGRect)divisionInBounds:(CGRect)b {
    CGRect division = CGRectNull;
    NSMutableArray<NSString *> *log = [NSMutableArray array];
#if __has_include(<UIKit/UIHingeInteraction.h>)
    if (@available(iOS 27.1, *)) {
        for (UIViewReservedRegion *region in [self.view reservedRegionsOfKind:UIViewReservedRegionKind.divisionRegionKind options:UIViewReservedRegionQueryOptionsIncludeInactive]) {
            CGRect f = region.frame;
            [log addObject:[NSString stringWithFormat:@"%@ active=%d", NSStringFromCGRect(f), region.isActive]];
            dm_display_rect d = dm_split_horizontal_division(b.size.width, b.size.height, (dm_display_rect){f.origin.x, f.origin.y, f.size.width, f.size.height});
            if (CGRectIsNull(division) && d.width > 0) division = CGRectMake(d.x, d.y, d.width, d.height);
        }
    }
#endif
    self.regionLog = log.count ? [log componentsJoinedByString:@", "] : @"none";
    return division;
}
- (dm_split_layout)splitLayout {
    CGRect b=self.view.bounds;UIEdgeInsets safe=self.view.safeAreaInsets;
    CGRect division=[self divisionInBounds:b];
    BOOL duo=b.size.height>b.size.width && (self.hingeStatus!=0 || !CGRectIsNull(division));
    dm_split_layout l=dm_split_make(b.size.width,b.size.height,(dm_split_insets){safe.top,safe.left,safe.bottom,safe.right},duo,self.partiallyOpen,
        !CGRectIsNull(division),CGRectIsNull(division)?(dm_display_rect){0,0,0,0}:(dm_display_rect){division.origin.x,division.origin.y,division.size.width,division.size.height});
    BOOL folded=(self.hingeStatus==1) || (l.valid && !l.separated && dm_split_is_duo_cover_landscape(b.size.width,b.size.height));
    return dm_split_apply_folded(l,folded);
}
- (void)updateDisplayGeometry {
    CGFloat scale=self.view.window.screen.nativeScale;
    if(!(scale>0))scale=self.view.traitCollection.displayScale;
    dm_split_layout layout=[self splitLayout];
    if(!layout.valid)return;   // transient zero/nonfinite bounds keep the last arrangement
    // The live camera/HUD follows the picture area: the whole view in the overlay, the
    // upper area in the split (about 1.43-1.47:1 on a half-folded Duo).
    dm_display_rect area=layout.picture;dm_split_insets inset=layout.picture_insets;
    UIEdgeInsets pictureInsets=UIEdgeInsetsMake(inset.top,inset.left,inset.bottom,inset.right);
    [self.touchPad arrange:layout];   // controls in the controls rectangle; a new arrangement releases held touches
    dm_display_geometry g=totk_scene_picture(area.width,area.height,scale,runtime_ios_picture_aspect(),runtime_ios_live_display_profile());
    if(g.valid){
        CGRect picture=CGRectMake(area.x+g.picture.x,area.y+g.picture.y,g.picture.width,g.picture.height);
        if(!CGRectEqualToRect(self.gameView.frame,picture)){
            [self.touchPad invalidateDisplayGeometry];
            self.gameView.frame=picture;
        }
        if(runtime_ios_update_geometry_insets((CAMetalLayer *)self.gameView.layer,self.gameView,pictureInsets))
            [self.touchPad invalidateDisplayGeometry];
    }
    // The FPS control sits at the picture area's safe top-left.
    [self.fpsOverlay placeInBounds:CGRectMake(area.x,area.y,area.width,area.height) safeArea:pictureInsets];
    NSString *line=[NSString stringWithFormat:@"%s, hinge %ld%s%s, divisions %@, picture area {{%g, %g}, {%g, %g}}, game %@, controls {{%g, %g}, {%g, %g}}",
        layout.separated?"split":"overlay",(long)self.hingeStatus,self.partiallyOpen?" (half open)":"",layout.folded?" (folded)":"",self.regionLog?:@"none",
        area.x,area.y,area.width,area.height,NSStringFromCGRect(self.gameView.frame),layout.controls.x,layout.controls.y,layout.controls.width,layout.controls.height];
    if(![line isEqualToString:self.layoutLog]){self.layoutLog=line;fprintf(stderr,"[totk-layout] %s\n",line.UTF8String);}
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self updateDisplayGeometry];
}
- (void)viewSafeAreaInsetsDidChange {
    [super viewSafeAreaInsetsDidChange];
    [self.touchPad invalidateDisplayGeometry];
    [self updateDisplayGeometry];
}
- (BOOL)openSettings {
    if(self.presentedViewController || self.touchPad.isSuspended)return NO;
    if(self.saveStatesOverlay){[self.saveStatesOverlay dismissOverlay];return YES;}
    self.touchPad.suspended=YES;runtime_ios_settings_open(1);
    __weak TOTKGameController *weakSelf=self;
    UIViewController *settings=TOTKSettingsPresentationWithSaveStates(^{
        TOTKGameController *controller=weakSelf;if(!controller)return;
        [controller.touchPad reloadPreferences];controller.touchPad.suspended=NO;
        runtime_ios_settings_open(0);
    }, ^{
        [weakSelf openSaveStates];
    });
    [self presentViewController:settings animated:YES completion:nil];return YES;
}
- (void)openSaveStatesWithGamepadFocus:(BOOL)gamepadFocus {
    if (self.presentedViewController || self.saveStatesOverlay) return;
    /* Keep the live game and on-screen DS Mode / touch gamepad active beneath the dock;
       dm_ss_input_hold(1) locks out game inputs while the touch gamepad & controllers drive Save States. */
    TOTKSaveStatesOverlayController *overlay = [TOTKSaveStatesOverlayController new];
    overlay.openedByGamepad = gamepadFocus;
    self.saveStatesOverlay = overlay;
    __weak TOTKGameController *weakSelf = self;
    overlay.onDismiss = ^{
        weakSelf.saveStatesOverlay = nil;
    };
    [overlay presentInParentViewController:self];
}
- (void)openSaveStates {
    [self openSaveStatesWithGamepadFocus:NO];
}
- (void)toggleSaveStatesFromGamepad {
    if (self.saveStatesOverlay) {
        [self.saveStatesOverlay dismissOverlay];
    } else if (!self.presentedViewController) {
        [self openSaveStatesWithGamepadFocus:YES];
    }
}
- (void)startHostIfReady {
    if (!g_romfs_ready) {
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *found = totk_locate_romfs(fm, g_docs_dir, g_res_dir);
        if (found) {
            totk_exclude_from_backup(fm, [g_docs_dir stringByAppendingPathComponent:@"romfs"]);
            setenv("TOTK_ROMFS", found.fileSystemRepresentation, 1);
            fprintf(stderr, "[totk] located RomFS: %s\n", found.fileSystemRepresentation);
            g_romfs_ready = YES;
        }
    }
    if (!g_romfs_ready) {
        __weak TOTKGameController *weakSelf = self;
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"Game Data Required"
                             message:@"Copy the companion romfs folder (containing runtime-index.bin and romfs.bin) into On My iPhone/iPad → Tears of the Kingdom → romfs using the Files app or Finder over USB, then tap Retry."
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"Retry" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            (void)a;
            [weakSelf startHostIfReady];
        }]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    static BOOL started; if (started) return; started = YES;
    [[TOTKCloudSave shared] prepareForController:self completion:^{
        pthread_attr_t attr; pthread_attr_init(&attr); pthread_attr_setstacksize(&attr, 64u << 20);
        pthread_t thread; pthread_create(&thread, &attr, run_host, NULL);
        pthread_detach(thread); pthread_attr_destroy(&attr);
    }];
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self updateDisplayGeometry];
    runtime_device_motion_orientation((int)self.view.window.windowScene.interfaceOrientation);
    [self startHostIfReady];
}
- (void)viewWillTransitionToSize:(CGSize)size withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    [self.touchPad invalidateDisplayGeometry];
    // Invalidate before rotation, then use the actual scene's completed interface basis.
    runtime_device_motion_orientation(UIInterfaceOrientationUnknown);
    [coordinator animateAlongsideTransition:nil completion:^(id<UIViewControllerTransitionCoordinatorContext> context) {
        (void)context;[self updateDisplayGeometry];runtime_device_motion_orientation((int)self.view.window.windowScene.interfaceOrientation);
    }];
}
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (BOOL)prefersStatusBarHidden { return YES; }
// Every orientation the Info.plist allows (landscape on an iPhone, all four on an iPad); a
// Duo's inner display can still present a portrait scene, which splits.
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskAll; }
@end

@interface TOTKScene : UIResponder <UIWindowSceneDelegate> @property(nonatomic,strong) UIWindow *window; @end
@implementation TOTKScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    (void)session; (void)options;
    if (![scene isKindOfClass:UIWindowScene.class]) return;
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [TOTKGameController new];
    [self.window makeKeyAndVisible];
}
- (void)sceneDidBecomeActive:(UIScene *)scene {totk_ios_audio_session();runtime_device_motion_orientation((int)((UIWindowScene *)scene).interfaceOrientation);runtime_ios_foreground(1);[[TOTKCloudSave shared] checkForChanges];}
- (void)sceneDidEnterBackground:(UIScene *)scene {(void)scene;runtime_ios_foreground(0);[[TOTKCloudSave shared] flushForBackground];}
@end

@interface TOTKApp : UIResponder <UIApplicationDelegate> @end
@implementation TOTKApp
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options {
    (void)options;
    // Controller input does not reset the idle timer; auto-lock would suspend the game mid-play or mid shader import.
    application.idleTimerDisabled = YES;
    // Controller preferences are local to this device; the game still owns the authored rumble and motion-aiming behavior.
    NSUserDefaults *preferences=NSUserDefaults.standardUserDefaults;
    [preferences registerDefaults:@{@"TOTKControllerHaptics":@YES,@"TOTKAdaptiveTriggers":@YES,
        @"TOTKGyroAiming":@YES,@"TOTKResolution":@"1080",@"TOTKFeedbackStrength":@0.9,@"TOTKTriggerStrength":@0.55}];
    totk_simple_settings_initialize(preferences);
    BOOL haptics=[preferences boolForKey:@"TOTKControllerHaptics"];
    BOOL triggers=[preferences boolForKey:@"TOTKAdaptiveTriggers"];
    totk_ios_feedback_environment(haptics,triggers,[preferences doubleForKey:@"TOTKFeedbackStrength"],
        [preferences doubleForKey:@"TOTKTriggerStrength"]);
    // Keep stable guest handles across live source switches; Off is neutral/disconnected in the shared ring.
    setenv("TOTK_GYRO","1",1);
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory,NSUserDomainMask,YES).firstObject;
    NSString *res = [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"GameData"];
    g_docs_dir = docs;
    g_res_dir = res;
    for (NSString *name in @[@"save", @"savestates", @"temp", @"shader-cache", @"game-slot", @"romfs"]) [fm createDirectoryAtPath:[docs stringByAppendingPathComponent:name] withIntermediateDirectories:YES attributes:nil error:nil];
    for (NSString *name in @[@"romfs", @"temp", @"shader-cache"]) totk_exclude_from_backup(fm, [docs stringByAppendingPathComponent:name]);
    NSString *ssDir = [docs stringByAppendingPathComponent:@"savestates/0100F2C0115B6000"];
    setenv("TOTK_SAVESTATE_DIR", ssDir.fileSystemRepresentation, 1);
    dm_ss_init(ssDir.fileSystemRepresentation, "0100F2C0115B6000", "The Legend of Zelda: Tears of the Kingdom");
    NSString *log = [docs stringByAppendingPathComponent:@"log.txt"];
    if (freopen(log.fileSystemRepresentation,"w",stderr)) setvbuf(stderr,NULL,_IOLBF,0);
    totk_ios_audio_session();
    totk_ios_audio_session_register_observers();
    // Display profiles pair their signed camera/UI patches with device-local resolution preferences.
    NSString *maximum = [NSBundle.mainBundle objectForInfoDictionaryKey:@"TOTKOutputResolution"];
    if (maximum.length) {
        NSString *aspect=[NSBundle.mainBundle objectForInfoDictionaryKey:@"TOTKDisplayAspect"];
        BOOL ipad=[aspect isEqual:@"4:3"],iphoneNative=[aspect isEqual:@"239:110"];
        // Apply the requested 1080p upgrade once; later Settings choices remain local and persistent.
        if(iphoneNative && ![NSUserDefaults.standardUserDefaults boolForKey:@"TOTKiPhone1080Configured"]){
            [NSUserDefaults.standardUserDefaults setObject:@"1080" forKey:@"TOTKResolution"];
            [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"TOTKiPhoneNativeAspectConfigured"];
            [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"TOTKiPhone1080Configured"];
        }
        NSString *preset = [NSUserDefaults.standardUserDefaults stringForKey:@"TOTKResolution"] ?: (ipad?@"native":@"1080");
        NSDictionary *sizes = ipad?@{@"native":maximum,@"1440":@"2560x1920",@"1080":@"1920x1440",@"720":@"1280x960"}:
            @{@"native":maximum,@"1080":@"1920x1080",@"900":@"1600x900",@"720":@"1280x720",@"540":@"960x540"};
        NSString *selected = sizes[preset] ?: maximum;
        setenv("TOTK_OUTPUT_RES",maximum.UTF8String,1);
        setenv("TOTK_OUTPUT_START_RES",selected.UTF8String,1);
        setenv("TOTK_RENDER_RES",selected.UTF8String,1);
        setenv("TOTK_IOS_DRAWABLE_H",[selected isEqualToString:maximum] ? "0" : [selected componentsSeparatedByString:@"x"].lastObject.UTF8String,1);
        unsetenv("TOTK_IPAD_ASPECT_PATCH");unsetenv("TOTK_IPHONE_ASPECT_PATCH");unsetenv("TOTK_ASPECT_UI_PATCHED");
        unsetenv("TOTK_LIVE_DISPLAY");
        if(ipad){setenv("TOTK_ASPECT","4:3",1);setenv("TOTK_IPAD_ASPECT_PATCH","1",1);
            if([[NSBundle.mainBundle objectForInfoDictionaryKey:@"TOTKLiveDisplayNarrow"] boolValue]) {
                setenv("TOTK_LIVE_DISPLAY","1",1);setenv("TOTK_ASPECT_UI_PATCHED","1",1);
            }
        }
        else if(iphoneNative){setenv("TOTK_ASPECT","239:110",1);setenv("TOTK_IPHONE_ASPECT_PATCH","1",1);setenv("TOTK_ASPECT_UI_PATCHED","1",1);}
        else {unsetenv("TOTK_ASPECT");}
        fprintf(stderr,"[totk] display preset %s: scene and output %s, maximum %s\n",preset.UTF8String,selected.UTF8String,maximum.UTF8String);
    }
    NSString *romfsDir = totk_locate_romfs(fm, docs, res);
    if (romfsDir) {
        setenv("TOTK_ROMFS", romfsDir.fileSystemRepresentation, 1);
        g_romfs_ready = YES;
        fprintf(stderr, "[totk] RomFS: %s\n", romfsDir.fileSystemRepresentation);
    } else {
        setenv("TOTK_ROMFS", [docs stringByAppendingPathComponent:@"romfs"].fileSystemRepresentation, 1);
        g_romfs_ready = NO;
        fprintf(stderr, "[totk] RomFS not found yet in Documents/romfs or bundle GameData/romfs\n");
    }
    setenv("TOTK_OPERATION_MODE","docked",1);
    setenv("TOTK_ROMFS_PATCHES",[res stringByAppendingPathComponent:@"romfs-patches"].fileSystemRepresentation,1);
    setenv("TOTK_ROMFS_PATCHES_OUT",[res stringByAppendingPathComponent:@"romfs-patches-out"].fileSystemRepresentation,1);
    setenv("TOTK_SHARED_FONTS",[res stringByAppendingPathComponent:@"shared-fonts"].fileSystemRepresentation,1);
    setenv("TOTK_SHADER_SEED_DIR",[res stringByAppendingPathComponent:@"shader-seed"].fileSystemRepresentation,1);
    setenv("TOTK_SHADER_CACHE",[docs stringByAppendingPathComponent:@"shader-cache"].fileSystemRepresentation,1);
    // Shaders the shared list lacks (totk_shader_contrib.h), in the Files app for players who want to send them; only the Mac asks.
    setenv("TOTK_SHADER_CONTRIB",[docs stringByAppendingPathComponent:@"shader-list-contribution.txt"].fileSystemRepresentation,1);
    setenv("DM_NVN_SHMAP",[res stringByAppendingPathComponent:@"shader-seed/shader_map.tsv"].fileSystemRepresentation,1);
    setenv("DM_MSL_DIR",[res stringByAppendingPathComponent:@"shader-seed"].fileSystemRepresentation,1);
    NSString *font = [res stringByAppendingPathComponent:@"font"]; setenv("TOTK_FONT_DIR",font.fileSystemRepresentation,1);
    // Same player environment as the Mac launcher (app/launcher.m); the bundle is read-only, so state goes to Documents.
    setenv("TOTK_PROFILE_DIR",[docs stringByAppendingPathComponent:@"save"].fileSystemRepresentation,1);
    setenv("TOTK_GAME_SLOT_DIR",[docs stringByAppendingPathComponent:@"game-slot"].fileSystemRepresentation,1);
    setenv("TOTK_ROMFS_PROOF_DIR",docs.fileSystemRepresentation,1);   // hash the 17 GB RomFS once, not on every launch
    for (NSString *name in @[@"TOTK_GPU_ALLOW_SUBMIT",@"TOTK_GPU_WIDEN",@"TOTK_GPU_BLOCKRT",@"TOTK_GPU_MIDCLEAR"]) setenv(name.UTF8String,"1",1);
    setenv("TOTK_SLOT_OWNER","user",0); setenv("TOTK_SLOT_PURPOSE","player",0);
    unsetenv("TOTK_AUTOLOAD");
    chdir(docs.fileSystemRepresentation);
    host_argv[0] = strdup("TOTK"); host_argv[1] = strdup(res.fileSystemRepresentation); host_argv[2] = strdup("boot");
    return YES;
}
@end

int main(int argc, char **argv) { @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(TOTKApp.class)); } }
