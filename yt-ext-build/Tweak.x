#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/message.h>

// Full-screen video on a wired external display for the YouTube app.
//
// The app has no second-screen output over HDMI/USB-C, and on iOS 27 the
// system only hands an app the external-display scene after it registers
// a scene accessory — a window parked on the mirrored UIScreen never
// composites (proven on device with the Taurus build of this idea).
//
// On-device lessons that shape this version:
// - v0.2: the first video connected the scene and played full-screen;
//   every later attempt stayed on mirroring. Disabling the registration
//   when a video ended tore the scene down, and the system did not
//   connect a second scene for the same display session on re-enable.
// - v0.3: an off/on "nudge" while a connection was pending made even the
//   first attempt fail — pushing disabled mid-connect cancels it.
// So the registration, once enabled, is never disabled again by the
// automation. The scene then lives for the whole display session: it
// hosts the player's AVPlayerLayer while a video is loaded and a
// standby view otherwise. Unplugging the display ends the session; the
// next connection starts a fresh one.
// - v0.5: on/off is the user's call, through a small floating "TV"
//   toggle on the phone screen, persisted across launches. Off (the
//   default) is completely stock behaviour. Turning it off is the one
//   deliberate disable; if the scene does not come back when it is
//   turned on again, re-plugging the display starts a fresh session.

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static UIWindow *yt_window;        // window currently hosting (either route)
static UIView *yt_hostView;        // view inside yt_window that holds the layer
static BOOL yt_sceneHosted;        // yt_window belongs to the system's scene
static AVPlayerLayer *yt_layer;    // the layer currently hosted
static CALayer *yt_homeSuperlayer; // where that layer normally lives
static CGRect yt_homeFrame;
static NSString *yt_homeGravity;
static NSTimer *yt_watchTimer;
static NSMutableArray *yt_registrations; // every UISceneAccessoryRegistration made
static __weak UIViewController *yt_lastHost; // host of the newest registration
static UIWindow *yt_buttonWindow;  // the floating toggle, on the phone
static UIButton *yt_button;

static void YTWatchTick(void);

static UIScreen *YTExternalScreen(void) {
    for (UIScreen *screen in UIScreen.screens) {
        if (screen != UIScreen.mainScreen) return screen;
    }
    return nil;
}

#pragma mark - player layer hunting

// Collect every AVPlayerLayer that has an item loaded, then pick the best
// candidate: a playing one beats a paused one, and the bigger on-screen
// area wins ties (the main player beats feed previews and the miniplayer).
static void YTCollectLayers(UIView *view, NSMutableArray<AVPlayerLayer *> *out) {
    if ([view.layer isKindOfClass:AVPlayerLayer.class]) {
        AVPlayerLayer *layer = (AVPlayerLayer *)view.layer;
        if (layer.player && layer.player.currentItem) [out addObject:layer];
    }
    for (UIView *sub in view.subviews) YTCollectLayers(sub, out);
}

static AVPlayerLayer *YTFindPlayerLayer(void) {
    NSMutableArray<AVPlayerLayer *> *candidates = [NSMutableArray array];
    for (UIWindow *window in UIApplication.sharedApplication.windows) {
        if (window == yt_window) continue;
        if (window.screen && window.screen != UIScreen.mainScreen) continue;
        YTCollectLayers(window, candidates);
    }
    AVPlayerLayer *best = nil;
    double bestScore = -1;
    for (AVPlayerLayer *layer in candidates) {
        double score = CGRectGetWidth(layer.frame) * CGRectGetHeight(layer.frame);
        if (layer.player.timeControlStatus == AVPlayerTimeControlStatusPlaying) score += 1e9;
        if (layer.player.volume > 0) score += 1e6;
        if (score > bestScore) {
            bestScore = score;
            best = layer;
        }
    }
    return best;
}

#pragma mark - hosting

static void YTRestoreLayer(void) {
    if (!yt_layer) return;
    [yt_layer removeFromSuperlayer];
    if (yt_homeSuperlayer) {
        yt_layer.frame = yt_homeFrame;
        yt_layer.videoGravity = yt_homeGravity ?: AVLayerVideoGravityResizeAspect;
        [yt_homeSuperlayer addSublayer:yt_layer];
    }
    yt_layer = nil;
    yt_homeSuperlayer = nil;
}

static void YTHostLayer(AVPlayerLayer *layer) {
    yt_homeSuperlayer = layer.superlayer;
    yt_homeFrame = layer.frame;
    yt_homeGravity = layer.videoGravity;
    [layer removeFromSuperlayer];
    layer.videoGravity = AVLayerVideoGravityResizeAspect;
    layer.frame = yt_hostView.bounds;
    [yt_hostView.layer addSublayer:layer];
    yt_layer = layer;
}

static void YTClearWindow(void) {
    YTRestoreLayer();
    yt_window.hidden = YES;
    yt_window = nil;
    yt_hostView = nil;
    yt_sceneHosted = NO;
}

// Fallback route: our own window on the external UIScreen.
static void YTShowOnScreen(UIScreen *screen) {
    UIViewController *vc = [UIViewController new];
    vc.view.backgroundColor = UIColor.blackColor;
    UIWindow *window = [[UIWindow alloc] initWithFrame:screen.bounds];
    window.screen = screen;
    window.rootViewController = vc;
    window.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    window.hidden = NO;
    if (window.screen != screen) window.screen = screen;
    yt_window = window;
    yt_hostView = vc.view;
    yt_sceneHosted = NO;
}

#pragma mark - iOS 27 scene accessory

// The scene's root view controller: black, with a dim standby label the
// hosted video layer covers while a video is up.
static UIViewController *YTStandbyController(void) {
    UIViewController *vc = [UIViewController new];
    vc.view.backgroundColor = UIColor.blackColor;
    UILabel *label = [UILabel new];
    label.text = @"YouTube";
    label.textColor = [UIColor colorWithWhite:0.35 alpha:1.0];
    label.font = [UIFont systemFontOfSize:28 weight:UIFontWeightSemibold];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    [vc.view addSubview:label];
    [NSLayoutConstraint activateConstraints:@[
        [label.centerXAnchor constraintEqualToAnchor:vc.view.centerXAnchor],
        [label.centerYAnchor constraintEqualToAnchor:vc.view.centerYAnchor],
    ]];
    return vc;
}

@interface YTExternalDisplaySceneDelegate : NSObject <UIWindowSceneDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation YTExternalDisplaySceneDelegate

- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)connectionOptions {
    if (![scene isKindOfClass:UIWindowScene.class]) return;
    UIWindowScene *windowScene = (UIWindowScene *)scene;
    UIViewController *vc = YTStandbyController();
    UIWindow *window = [[UIWindow alloc] initWithWindowScene:windowScene];
    window.frame = windowScene.screen.bounds;
    window.rootViewController = vc;
    window.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    window.hidden = NO;
    self.window = window;
    yt_window = window;
    yt_hostView = vc.view;
    yt_sceneHosted = YES;
    YTWatchTick();
}

- (void)sceneDidDisconnect:(UIScene *)scene {
    if (yt_sceneHosted) {
        YTRestoreLayer();
        yt_window = nil;
        yt_hostView = nil;
        yt_sceneHosted = NO;
    }
    self.window.hidden = YES;
    self.window = nil;
}

@end

// Registration plumbing. Everything iOS 27-only goes through the runtime;
// the build SDK may predate the classes.
static BOOL YTPersistedOn(void);

// A view controller in the app's own main interface to hang a
// registration on: the topmost presented controller of the app's main
// window. Never the tweak's own button window — a 52x34 floating window
// is not "presented" in any sense the system honours. Apple's rule is
// that the system presents the registration belonging to the topmost,
// most recently presented view controller, so the registration has to
// follow the interface as it changes.
static UIViewController *YTBestHostController(void) {
    UIWindow *bestWindow = UIApplication.sharedApplication.keyWindow;
    if (!bestWindow || bestWindow == yt_buttonWindow || !bestWindow.rootViewController) {
        bestWindow = nil;
        CGFloat bestArea = 0;
        for (UIWindow *window in UIApplication.sharedApplication.windows) {
            if (window == yt_buttonWindow) continue;
            if (window.screen && window.screen != UIScreen.mainScreen) continue;
            if (!window.rootViewController) continue;
            CGFloat area = CGRectGetWidth(window.bounds) * CGRectGetHeight(window.bounds);
            if (area > bestArea) {
                bestArea = area;
                bestWindow = window;
            }
        }
    }
    UIViewController *host = bestWindow.rootViewController;
    while (host.presentedViewController) host = host.presentedViewController;
    return host;
}

static void YTRegisterOnHost(UIViewController *host) {
    Class accessoryClass = NSClassFromString(@"UISceneAccessory");
    if (!accessoryClass) return;
    SEL registerSel = NSSelectorFromString(@"registerSceneAccessory:");
    SEL factorySel = NSSelectorFromString(@"externalNonInteractiveSceneAccessoryWithConfiguration:");
    if (![accessoryClass respondsToSelector:factorySel]) return;
    if (![host respondsToSelector:registerSel]) return;

    UISceneConfiguration *config = [UISceneConfiguration
        configurationWithName:nil
                  sessionRole:UIWindowSceneSessionRoleExternalDisplayNonInteractive];
    config.delegateClass = YTExternalDisplaySceneDelegate.class;
    typedef id (*YTMsgSendId)(id, SEL, id);
    id accessory = ((YTMsgSendId)objc_msgSend)(accessoryClass, factorySel, config);
    if (!accessory) return;
    id registration = ((YTMsgSendId)objc_msgSend)(host, registerSel, accessory);
    if (!registration) return;
    ((void (*)(id, SEL, BOOL))objc_msgSend)(registration, @selector(setEnabled:), YES);
    if (!yt_registrations) yt_registrations = [NSMutableArray array];
    [yt_registrations addObject:registration];
    yt_lastHost = host;
}

// Registrations are per view controller and coexist; the system presents
// the one on the topmost presented controller. So while the toggle is
// on, the current topmost controller must carry an enabled registration:
// register a fresh one whenever the top of the interface changes. (A
// single registration made once, early — possibly on a transient or
// background controller — is simply never presented; that is the likely
// reason v0.5 turned red yet never connected.) While off, disable
// everything made so far and forget it.
static void YTReconcileRegistration(void) {
    if (!YTPersistedOn()) {
        if (yt_registrations.count) {
            for (id registration in yt_registrations) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(registration, @selector(setEnabled:), NO);
            }
            [yt_registrations removeAllObjects];
            yt_lastHost = nil;
            if (yt_layer) YTRestoreLayer();
        }
        return;
    }
    UIViewController *host = YTBestHostController();
    if (host && host != yt_lastHost) YTRegisterOnHost(host);
}

// The toggle's state, persisted in the app's defaults. Off is stock
// behaviour; on arms the external scene.
static BOOL YTPersistedOn(void) {
    return [[NSUserDefaults standardUserDefaults] boolForKey:@"yt.externalDisplay.enabled"];
}

#pragma mark - floating toggle

static void YTRefreshButton(void) {
    if (!yt_button) return;
    BOOL on = YTPersistedOn();
    yt_button.backgroundColor = on ? [UIColor colorWithRed:0.90 green:0.12 blue:0.12 alpha:0.92]
                                   : [UIColor colorWithWhite:0.10 alpha:0.62];
}

@interface YTButtonController : UIViewController
@end

@implementation YTButtonController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;
    UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
    button.frame = self.view.bounds;
    button.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    button.layer.cornerRadius = 17;
    button.titleLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBold];
    [button setTitle:@"TV" forState:UIControlStateNormal];
    [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [button addTarget:self action:@selector(togglePressed) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:button];
    yt_button = button;
    YTRefreshButton();
}

- (void)togglePressed {
    BOOL on = !YTPersistedOn();
    [[NSUserDefaults standardUserDefaults] setBool:on forKey:@"yt.externalDisplay.enabled"];
    YTReconcileRegistration();
    YTRefreshButton();
}

@end

static void YTEnsureButton(void) {
    if (yt_buttonWindow) return;
    UIWindowScene *mainScene = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        if (windowScene.screen == UIScreen.mainScreen) {
            mainScene = windowScene;
            break;
        }
    }
    if (!mainScene) return;
    CGRect screen = UIScreen.mainScreen.bounds;
    CGRect frame = CGRectMake(CGRectGetWidth(screen) - 62, CGRectGetHeight(screen) * 0.58, 52, 34);
    UIWindow *window = [[UIWindow alloc] initWithWindowScene:mainScene];
    window.frame = frame;
    window.windowLevel = UIWindowLevelNormal + 5;
    window.backgroundColor = UIColor.clearColor;
    window.rootViewController = [YTButtonController new];
    window.hidden = NO;
    yt_buttonWindow = window;
}

#pragma mark - watch

static void YTWatchTick(void) {
    // The toggle must exist whether or not a display is attached, so the
    // user can arm it before plugging anything in.
    YTEnsureButton();
    UIScreen *external = YTExternalScreen();
    if (!external) {
        if (yt_window && !yt_sceneHosted) YTClearWindow();
        return;
    }
    AVPlayerLayer *layer = YTFindPlayerLayer();

    if (NSClassFromString(@"UISceneAccessory")) {
        // iOS 27 route. The floating toggle decides; the scene only ever
        // connects while it is on.
        YTReconcileRegistration();
        if (!yt_sceneHosted) return; // scene not connected (yet)
        if (!layer) {
            // Standby: hand the layer back so the phone shows the video
            // again (miniplayer etc.) and the monitor idles.
            if (yt_layer) YTRestoreLayer();
            return;
        }
        if (yt_layer == layer) {
            yt_layer.frame = yt_hostView.bounds;
            return;
        }
        YTRestoreLayer();
        YTHostLayer(layer);
        return;
    }

    // Fallback route: our own window on the screen, only while playing.
    if (!layer) {
        if (yt_window) YTClearWindow();
        return;
    }
    if (yt_layer == layer && yt_window) {
        yt_layer.frame = yt_hostView.bounds;
        return;
    }
    if (yt_window) YTClearWindow();
    YTShowOnScreen(external);
    YTHostLayer(layer);
}

%ctor {
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:UIApplicationDidBecomeActiveNotification object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
        if (yt_watchTimer) return;
        yt_watchTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *timer) {
            YTWatchTick();
        }];
        YTWatchTick();
    }];
    [center addObserverForName:UIScreenDidDisconnectNotification object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
        if (yt_window && !yt_sceneHosted && yt_window.screen == (UIScreen *)note.object) YTClearWindow();
    }];
}

#pragma clang diagnostic pop
