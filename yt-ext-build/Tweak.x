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
static CALayer *yt_layer;          // the layer currently hosted (player or sample-buffer)
static CALayer *yt_homeSuperlayer; // where that layer normally lives
static CGRect yt_homeFrame;
static NSString *yt_homeGravity;
static CGFloat yt_hostedAspect;    // width/height of the hosted layer at home (0 = fill)
static NSTimer *yt_watchTimer;
static NSMutableArray *yt_registrations; // every UISceneAccessoryRegistration made
static __weak UIViewController *yt_lastHost; // host of the newest registration
static UIWindow *yt_buttonWindow;  // the floating toggle, on the phone
static UIButton *yt_button;
static int yt_sceneWaitTicks;      // ticks spent on, with video, without a scene
static NSUInteger yt_diagScreens;  // UIScreen.screens.count, last tick
static NSUInteger yt_diagPlayable; // AVPlayerLayers with an item loaded, last tick
static NSUInteger yt_diagSBDL;     // AVSampleBufferDisplayLayers found, last tick

static void YTWatchTick(void);

static UIScreen *YTExternalScreen(void) {
    for (UIScreen *screen in UIScreen.screens) {
        if (screen != UIScreen.mainScreen) return screen;
    }
    return nil;
}

#pragma mark - video layer hunting

// On-device diagnostics (v0.9, button showed "2/0" during playback)
// proved the playing video is NOT an AVPlayerLayer: YouTube renders
// many videos into an AVSampleBufferDisplayLayer fed by its own media
// pipeline. So hunt both kinds. Any CALayer can be re-hosted, so the
// sample-buffer layer is a perfectly good hosting target; it just has
// no player to inspect, so size is the selection signal there.
static NSArray<UIWindow *> *YTAppWindows(void) {
    NSMutableArray<UIWindow *> *out = [NSMutableArray array];
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        if (windowScene.screen != UIScreen.mainScreen) continue;
        for (UIWindow *window in windowScene.windows) {
            if (![out containsObject:window]) [out addObject:window];
        }
    }
    for (UIWindow *window in UIApplication.sharedApplication.windows) {
        if (![out containsObject:window]) [out addObject:window];
    }
    return out;
}

static void YTCollectLayers(UIView *view, NSMutableArray<CALayer *> *playerLayers,
                            NSMutableArray<CALayer *> *sampleLayers) {
    CALayer *layer = view.layer;
    if ([layer isKindOfClass:AVPlayerLayer.class]) {
        if (((AVPlayerLayer *)layer).player) [playerLayers addObject:layer];
    } else if ([layer isKindOfClass:NSClassFromString(@"AVSampleBufferDisplayLayer")]) {
        [sampleLayers addObject:layer];
    }
    for (UIView *sub in view.subviews) YTCollectLayers(sub, playerLayers, sampleLayers);
}

static CALayer *YTFindLayer(void) {
    NSMutableArray<CALayer *> *playerLayers = [NSMutableArray array];
    NSMutableArray<CALayer *> *sampleLayers = [NSMutableArray array];
    for (UIWindow *window in YTAppWindows()) {
        if (window == yt_window || window == yt_buttonWindow) continue;
        if (window.screen && window.screen != UIScreen.mainScreen) continue;
        YTCollectLayers(window, playerLayers, sampleLayers);
    }
    yt_diagSBDL = sampleLayers.count;

    AVPlayerLayer *best = nil;
    double bestScore = -1;
    NSUInteger playable = 0;
    for (CALayer *candidate in playerLayers) {
        AVPlayerLayer *layer = (AVPlayerLayer *)candidate;
        if (!layer.player.currentItem) continue;
        playable++;
        double score = CGRectGetWidth(layer.frame) * CGRectGetHeight(layer.frame);
        if (layer.player.timeControlStatus == AVPlayerTimeControlStatusPlaying) score += 1e9;
        if (layer.player.volume > 0) score += 1e6;
        if (score > bestScore) {
            bestScore = score;
            best = layer;
        }
    }
    yt_diagPlayable = playable;
    if (best) return best;

    // No playable player layer: take the biggest sample-buffer layer —
    // feed thumbnails are plain images, so one of these at player size
    // is the playing video.
    CALayer *bestSample = nil;
    CGFloat bestArea = 10000; // ignore slivers
    for (CALayer *layer in sampleLayers) {
        CGFloat area = CGRectGetWidth(layer.frame) * CGRectGetHeight(layer.frame);
        if (area > bestArea) {
            bestArea = area;
            bestSample = layer;
        }
    }
    return bestSample;
}

#pragma mark - hosting

static void YTRestoreLayer(void) {
    if (!yt_layer) return;
    [yt_layer removeFromSuperlayer];
    if (yt_homeSuperlayer) {
        yt_layer.frame = yt_homeFrame;
        if ([yt_layer isKindOfClass:AVPlayerLayer.class]) {
            ((AVPlayerLayer *)yt_layer).videoGravity = yt_homeGravity ?: AVLayerVideoGravityResizeAspect;
        }
        [yt_homeSuperlayer addSublayer:yt_layer];
    }
    yt_layer = nil;
    yt_homeSuperlayer = nil;
    yt_hostedAspect = 0;
}

// Player layers letterbox themselves via videoGravity; sample-buffer
// layers fill whatever frame they get, so fit those by the aspect
// ratio the layer had at home.
static void YTFitLayer(void) {
    if (!yt_layer || !yt_hostView) return;
    if ([yt_layer isKindOfClass:AVPlayerLayer.class] || yt_hostedAspect <= 0) {
        yt_layer.frame = yt_hostView.bounds;
        return;
    }
    CGRect bounds = yt_hostView.bounds;
    CGFloat width = CGRectGetWidth(bounds);
    CGFloat height = width / yt_hostedAspect;
    if (height > CGRectGetHeight(bounds)) {
        height = CGRectGetHeight(bounds);
        width = height * yt_hostedAspect;
    }
    yt_layer.frame = CGRectMake((CGRectGetWidth(bounds) - width) / 2,
                                (CGRectGetHeight(bounds) - height) / 2, width, height);
}

static void YTHostLayer(CALayer *layer) {
    yt_homeSuperlayer = layer.superlayer;
    yt_homeFrame = layer.frame;
    yt_hostedAspect = CGRectGetHeight(layer.frame) > 0
        ? CGRectGetWidth(layer.frame) / CGRectGetHeight(layer.frame) : 0;
    if ([layer isKindOfClass:AVPlayerLayer.class]) {
        yt_homeGravity = ((AVPlayerLayer *)layer).videoGravity;
        ((AVPlayerLayer *)layer).videoGravity = AVLayerVideoGravityResizeAspect;
    }
    [layer removeFromSuperlayer];
    [yt_hostView.layer addSublayer:layer];
    yt_layer = layer;
    YTFitLayer();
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
    // player layers / sample-buffer layers.
    NSString *title = [NSString stringWithFormat:@"%lu/%lu/%lu",
                       (unsigned long)yt_diagScreens, (unsigned long)yt_diagPlayable,
                       (unsigned long)yt_diagSBDL];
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
    CALayer *layer = YTFindLayer();

    if (yt_sceneHosted) {
        // Scene route is live; it owns the display.
        yt_sceneWaitTicks = 0;
        if (!layer) {
            if (yt_layer) YTRestoreLayer(); // standby
            return;
        }
        if (yt_layer == layer) {
            // YouTube's own layout may try to take the layer back; if it
            // left the host view, move it again.
            if (yt_layer.superlayer != yt_hostView.layer) {
                [yt_hostView.layer addSublayer:yt_layer];
            }
            YTFitLayer();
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
            if (yt_layer.superlayer != yt_hostView.layer) {
                [yt_hostView.layer addSublayer:yt_layer];
            }
            YTFitLayer();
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
