#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/message.h>

// Full-screen video on a wired external display for the YouTube app.
//
// Facts established on device and from the two apps' bundles:
// - YouTube 21.15.5 is built with the iOS 26.2 SDK and has NO scene
//   manifest (app-delegate lifecycle), so the iOS 27 scene-accessory
//   gate that Spotify 9.1.90 (iOS 27 SDK) sits behind may not be the
//   route this app honours at all.
// - The accessory route connected exactly once (the first attempt, in
//   v0.2) and never again in any later version, whatever the automation
//   around the registration did. The UIScreen route was never cleanly
//   tested on this app (v0.1's result was never reported).
// So this version runs BOTH routes behind the user's TV toggle and,
// instead of guessing further, reports the chain's state on the toggle
// button itself: grey "TV" = off, red "TV" = on, waiting for the
// system, orange = external scene connected, green = video is up on
// the monitor. Whichever route the system honours wins; the scene
// route is preferred when both are live.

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
static int yt_sceneWaitTicks;      // ticks spent on, with video, without a scene
static NSUInteger yt_diagScreens;  // UIScreen.screens.count, last tick
static NSUInteger yt_diagPlayable; // layers with an item loaded, last tick

static void YTWatchTick(void);

static UIScreen *YTExternalScreen(void) {
    for (UIScreen *screen in UIScreen.screens) {
        if (screen != UIScreen.mainScreen) return screen;
    }
    return nil;
}

#pragma mark - player layer hunting

// Collect every AVPlayerLayer backed by a player, then pick the best
// playable candidate (one with an item loaded): a playing one beats a
// paused one, and the bigger on-screen area wins ties (the main player
// beats feed previews and the miniplayer).
static void YTCollectLayers(UIView *view, NSMutableArray<AVPlayerLayer *> *out) {
    if ([view.layer isKindOfClass:AVPlayerLayer.class]) {
        AVPlayerLayer *layer = (AVPlayerLayer *)view.layer;
        if (layer.player) [out addObject:layer];
    }
    for (UIView *sub in view.subviews) YTCollectLayers(sub, out);
}

static AVPlayerLayer *YTFindPlayerLayer(void) {
    NSMutableArray<AVPlayerLayer *> *all = [NSMutableArray array];
    for (UIWindow *window in UIApplication.sharedApplication.windows) {
        if (window == yt_window) continue;
        if (window.screen && window.screen != UIScreen.mainScreen) continue;
        YTCollectLayers(window, all);
    }
    NSMutableArray<AVPlayerLayer *> *candidates = [NSMutableArray array];
    for (AVPlayerLayer *layer in all) {
        if (layer.player.currentItem) [candidates addObject:layer];
    }
    yt_diagPlayable = candidates.count;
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

// The UIScreen route: our own window on the external screen.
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
    // The scene route wins over the screen route: hand the layer back
    // before the screen window goes away.
    if (yt_window && !yt_sceneHosted) YTClearWindow();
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
    yt_sceneWaitTicks = 0;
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

#pragma mark - registration plumbing

static BOOL YTPersistedOn(void) {
    return [[NSUserDefaults standardUserDefaults] boolForKey:@"yt.externalDisplay.enabled"];
}

// A view controller in the app's own main interface to hang a
// registration on: the topmost presented controller of the app's main
// window. Never the tweak's own button window. Apple's rule is that the
// system presents the registration belonging to the topmost, most
// recently presented view controller, so the registration follows the
// interface as it changes.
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
// the one on the topmost presented controller. While the toggle is on,
// the current topmost controller must carry an enabled registration.
// While off, disable everything made so far and forget it.
static void YTReconcileRegistration(void) {
    if (!YTPersistedOn()) {
        if (yt_registrations.count) {
            for (id registration in yt_registrations) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(registration, @selector(setEnabled:), NO);
            }
            [yt_registrations removeAllObjects];
            yt_lastHost = nil;
            if (yt_layer) YTRestoreLayer();
            if (yt_window && !yt_sceneHosted) YTClearWindow();
        }
        return;
    }
    if (!NSClassFromString(@"UISceneAccessory")) return;
    UIViewController *host = YTBestHostController();
    if (host && host != yt_lastHost) YTRegisterOnHost(host);
}

#pragma mark - floating toggle (also the status readout)

static void YTUpdateButton(void) {
    if (!yt_button) return;
    if (!YTPersistedOn()) {
        yt_button.backgroundColor = [UIColor colorWithWhite:0.10 alpha:0.62];
        [yt_button setTitle:@"TV" forState:UIControlStateNormal];
        return;
    }
    // While on, the title is a live diagnostic: screens seen / playable
    // video layers found. "1/0" while a video plays means the hunt or
    // the screen list is where the chain breaks.
    NSString *title = [NSString stringWithFormat:@"%lu/%lu",
                       (unsigned long)yt_diagScreens, (unsigned long)yt_diagPlayable];
    [yt_button setTitle:title forState:UIControlStateNormal];
    if (yt_layer) {
        yt_button.backgroundColor = [UIColor colorWithRed:0.10 green:0.65 blue:0.20 alpha:0.92];
    } else if (yt_sceneHosted) {
        yt_button.backgroundColor = [UIColor colorWithRed:0.95 green:0.55 blue:0.10 alpha:0.92];
    } else {
        yt_button.backgroundColor = [UIColor colorWithRed:0.90 green:0.12 blue:0.12 alpha:0.92];
    }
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
    YTUpdateButton();
}

- (void)togglePressed {
    BOOL on = !YTPersistedOn();
    [[NSUserDefaults standardUserDefaults] setBool:on forKey:@"yt.externalDisplay.enabled"];
    yt_sceneWaitTicks = 0;
    YTReconcileRegistration();
    YTUpdateButton();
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

static void YTWatchTickBody(void) {
    YTEnsureButton();
    yt_diagScreens = UIScreen.screens.count;
    UIScreen *external = YTExternalScreen();
    if (!external && yt_window && !yt_sceneHosted) YTClearWindow();
    if (!YTPersistedOn()) {
        YTReconcileRegistration();
        yt_diagPlayable = 0;
        return;
    }
    YTReconcileRegistration();
    AVPlayerLayer *layer = YTFindPlayerLayer();

    if (yt_sceneHosted) {
        // Scene route is live; it owns the display.
        yt_sceneWaitTicks = 0;
        if (!layer) {
            if (yt_layer) YTRestoreLayer(); // standby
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

    if (!layer) {
        yt_sceneWaitTicks = 0;
        if (yt_window) YTClearWindow(); // screen route idles back to mirroring
        return;
    }
    // No scene yet. Give the accessory route a few seconds to connect,
    // then fall back to putting our own window on the screen — for an
    // iOS 26 SDK app like this one, that may be the honoured route.
    if (yt_window) { // screen route already up
        if (yt_layer == layer) {
            yt_layer.frame = yt_hostView.bounds;
            return;
        }
        YTClearWindow();
        YTShowOnScreen(external);
        YTHostLayer(layer);
        return;
    }
    if (++yt_sceneWaitTicks >= 3 && external) {
        YTShowOnScreen(external);
        YTHostLayer(layer);
    }
}

static void YTWatchTick(void) {
    YTWatchTickBody();
    YTUpdateButton();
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
