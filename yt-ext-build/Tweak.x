#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/message.h>

// Full-screen video on a wired external display for the YouTube app.
//
// v0.16 note: the video processing is the device-confirmed v0.12 form,
// restored verbatim in behaviour after the v0.14 rewrite left the
// monitor black. The only change from v0.12 is the toggle's home: the
// floating button is gone (the user found it in the way) and the
// switch now sits at the bottom of YouTube's own settings screen.
//
// Established facts:
// - YouTube renders most videos into an AVSampleBufferDisplayLayer fed
//   by its own media pipeline, NOT an AVPlayerLayer (v0.9 diagnostics
//   showed "2 screens / 0 player layers" during playback). Both kinds
//   of layer are hunted; any CALayer can be re-hosted.
// - The layer is moved into a window on the external screen at its
//   native size; the hosted layer fills the host exactly (v0.11), so
//   the picture fills the monitor with no mirror bars. The phone keeps
//   the controls; its video area goes black.
// - Once hosted, the layer stays hosted across ticks (the hunt cannot
//   see it inside the host window) and is refitted while it remains in
//   the host view (v0.11).
// - The app resets the layer's frame to phone size at every video
//   start, so a KVO watcher corrects the frame in the same runloop
//   pass, before it is ever drawn (v0.12).
// - The iOS 27 scene-accessory route stays armed with a short grace
//   period; if the system connects the external scene, its delegate
//   takes over from the screen window.

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static UIWindow *yt_window;        // window currently hosting (either route)
static UIView *yt_hostView;        // view inside yt_window that holds the layer
static BOOL yt_sceneHosted;        // yt_window belongs to the system's scene
static CALayer *yt_layer;          // the layer currently hosted (player or sample-buffer)
static CALayer *yt_homeSuperlayer; // where that layer normally lives
static CGRect yt_homeFrame;
static NSString *yt_homeGravity;
static NSTimer *yt_watchTimer;
static NSMutableArray *yt_registrations; // every UISceneAccessoryRegistration made
static __weak UIViewController *yt_lastHost; // host of the newest registration
static int yt_sceneWaitTicks;      // ticks spent on, with video, without a scene
static BOOL yt_fitting;            // re-entrancy guard for our own frame sets

static void YTWatchTick(void);
static void YTFitLayer(void);
static void YTRefitFromKVO(void);
static void YTReconcileRegistration(void);

static UIScreen *YTExternalScreen(void) {
    for (UIScreen *screen in UIScreen.screens) {
        if (screen != UIScreen.mainScreen) return screen;
    }
    return nil;
}

#pragma mark - instant refit (KVO)

// The app resets the hosted layer's frame to phone size when a video
// starts; the 1-second tick used to leave the picture small in the
// monitor's top-left corner for up to a second. Watching the layer's
// bounds/position and correcting inside the same runloop pass removes
// that window entirely.
static void *YTFrameContext = &YTFrameContext;

@interface YTFrameObserver : NSObject
@end

@implementation YTFrameObserver

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object
                        change:(NSDictionary *)change context:(void *)context {
    if (context == YTFrameContext) {
        YTRefitFromKVO();
    } else {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
    }
}

@end

static YTFrameObserver *yt_frameObserver;

static void YTObserveLayer(CALayer *layer) {
    if (!yt_frameObserver) yt_frameObserver = [YTFrameObserver new];
    [layer addObserver:yt_frameObserver forKeyPath:@"bounds" options:0 context:YTFrameContext];
    [layer addObserver:yt_frameObserver forKeyPath:@"position" options:0 context:YTFrameContext];
}

static void YTUnobserveLayer(CALayer *layer) {
    if (!yt_frameObserver) return;
    [layer removeObserver:yt_frameObserver forKeyPath:@"bounds" context:YTFrameContext];
    [layer removeObserver:yt_frameObserver forKeyPath:@"position" context:YTFrameContext];
}

#pragma mark - video layer hunting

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
        if (window == yt_window) continue;
        if (window.screen && window.screen != UIScreen.mainScreen) continue;
        YTCollectLayers(window, playerLayers, sampleLayers);
    }

    // A playable player layer wins: playing beats paused, then the
    // bigger on-screen area (main player over previews/miniplayer).
    AVPlayerLayer *best = nil;
    double bestScore = -1;
    for (CALayer *candidate in playerLayers) {
        AVPlayerLayer *layer = (AVPlayerLayer *)candidate;
        if (!layer.player.currentItem) continue;
        double score = CGRectGetWidth(layer.frame) * CGRectGetHeight(layer.frame);
        if (layer.player.timeControlStatus == AVPlayerTimeControlStatusPlaying) score += 1e9;
        if (layer.player.volume > 0) score += 1e6;
        if (score > bestScore) {
            bestScore = score;
            best = layer;
        }
    }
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
    YTUnobserveLayer(yt_layer);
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
}

// The hosted layer fills the host exactly. (Aspect-fitting it, as
// v0.10 did, only ever shrank the picture into the middle of the
// monitor with bars on all four sides.)
static void YTFitLayer(void) {
    if (!yt_layer || !yt_hostView) return;
    yt_fitting = YES;
    yt_layer.frame = yt_hostView.bounds;
    yt_fitting = NO;
}

static void YTRefitFromKVO(void) {
    if (yt_fitting || !yt_layer || !yt_hostView) return;
    if (yt_layer.superlayer != yt_hostView.layer) return;
    if (!CGRectEqualToRect(yt_layer.frame, yt_hostView.bounds)) YTFitLayer();
}

static void YTHostLayer(CALayer *layer) {
    yt_homeSuperlayer = layer.superlayer;
    yt_homeFrame = layer.frame;
    if ([layer isKindOfClass:AVPlayerLayer.class]) {
        yt_homeGravity = ((AVPlayerLayer *)layer).videoGravity;
        ((AVPlayerLayer *)layer).videoGravity = AVLayerVideoGravityResizeAspect;
    }
    [layer removeFromSuperlayer];
    [yt_hostView.layer addSublayer:layer];
    yt_layer = layer;
    YTFitLayer();
    YTObserveLayer(layer);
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

// The app's main window: the key window when it belongs to the app's
// own interface, else the largest main-screen window with a root.
static UIWindow *YTMainWindow(void) {
    UIWindow *window = UIApplication.sharedApplication.keyWindow;
    if (window && window.rootViewController &&
        (!window.screen || window.screen == UIScreen.mainScreen)) return window;
    UIWindow *best = nil;
    CGFloat bestArea = 0;
    for (UIWindow *candidate in UIApplication.sharedApplication.windows) {
        if (candidate.screen && candidate.screen != UIScreen.mainScreen) continue;
        if (!candidate.rootViewController) continue;
        CGFloat area = CGRectGetWidth(candidate.bounds) * CGRectGetHeight(candidate.bounds);
        if (area > bestArea) {
            bestArea = area;
            best = candidate;
        }
    }
    return best;
}

// The topmost presented controller of the main window (v0.12 form;
// the registration belongs to the topmost presented controller).
static UIViewController *YTBestHostController(void) {
    UIWindow *window = YTMainWindow();
    UIViewController *host = window.rootViewController;
    while (host.presentedViewController) host = host.presentedViewController;
    return host;
}

// The actually-visible controller: like the above, but also descends
// into navigation stacks and tab bars. YouTube pushes its settings
// screen onto a navigation stack rather than presenting it, which is
// why the v0.14 settings switch (presented-only walk) never appeared.
static UIViewController *YTTopViewController(void) {
    UIViewController *top = YTMainWindow().rootViewController;
    for (;;) {
        if (top.presentedViewController) {
            top = top.presentedViewController;
        } else if ([top isKindOfClass:UINavigationController.class]) {
            top = ((UINavigationController *)top).visibleViewController;
        } else if ([top isKindOfClass:UITabBarController.class]) {
            top = ((UITabBarController *)top).selectedViewController;
        } else {
            return top;
        }
        if (!top) return nil;
    }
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

// Registrations are per view controller and coexist; the system
// presents the one on the topmost presented controller. While the
// toggle is on, the current topmost controller must carry an enabled
// registration. While off, disable everything made so far and forget
// it.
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

#pragma mark - settings switch

// No floating button (the user found it in the way): whenever a
// settings screen is the visible interface, a slim bar with the on/off
// switch is pinned to the bottom of that screen. Detection is generic
// — any visible view controller whose class name contains "Settings" —
// because YouTube's settings are assembled from section controllers
// whose exact host class varies by version.
static const NSInteger YTSettingsBarTag = 0xED1501;
static const NSInteger YTSettingsSwitchTag = 0xED1502;

@interface YTSettingsSwitchHandler : NSObject
@end

@implementation YTSettingsSwitchHandler

- (void)switchChanged:(UISwitch *)sender {
    [[NSUserDefaults standardUserDefaults] setBool:sender.isOn forKey:@"yt.externalDisplay.enabled"];
    yt_sceneWaitTicks = 0;
    YTReconcileRegistration();
}

@end

static YTSettingsSwitchHandler *yt_switchHandler;

static void YTAttachSettingsSwitchIfNeeded(void) {
    UIViewController *top = YTTopViewController();
    if (!top || !top.viewIfLoaded) return;
    if (![NSStringFromClass(top.class) containsString:@"Settings"]) return;
    UIView *existing = [top.view viewWithTag:YTSettingsBarTag];
    if (existing) {
        UISwitch *sw = (UISwitch *)[existing viewWithTag:YTSettingsSwitchTag];
        if (sw && sw.isOn != YTPersistedOn()) sw.on = YTPersistedOn();
        return;
    }
    if (!yt_switchHandler) yt_switchHandler = [YTSettingsSwitchHandler new];
    UIView *bar = [UIView new];
    bar.tag = YTSettingsBarTag;
    bar.backgroundColor = UIColor.secondarySystemBackgroundColor;
    bar.translatesAutoresizingMaskIntoConstraints = NO;
    UILabel *label = [UILabel new];
    label.text = @"外部ディスプレイ（モニター全画面）";
    label.font = [UIFont systemFontOfSize:15];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    UISwitch *sw = [UISwitch new];
    sw.tag = YTSettingsSwitchTag;
    sw.on = YTPersistedOn();
    sw.translatesAutoresizingMaskIntoConstraints = NO;
    [sw addTarget:yt_switchHandler action:@selector(switchChanged:)
        forControlEvents:UIControlEventValueChanged];
    [bar addSubview:label];
    [bar addSubview:sw];
    [top.view addSubview:bar];
    [NSLayoutConstraint activateConstraints:@[
        [bar.leadingAnchor constraintEqualToAnchor:top.view.leadingAnchor],
        [bar.trailingAnchor constraintEqualToAnchor:top.view.trailingAnchor],
        [bar.bottomAnchor constraintEqualToAnchor:top.view.safeAreaLayoutGuide.bottomAnchor],
        [bar.heightAnchor constraintEqualToConstant:52],
        [label.leadingAnchor constraintEqualToAnchor:bar.leadingAnchor constant:16],
        [label.centerYAnchor constraintEqualToAnchor:bar.centerYAnchor],
        [sw.trailingAnchor constraintEqualToAnchor:bar.trailingAnchor constant:-16],
        [sw.centerYAnchor constraintEqualToAnchor:bar.centerYAnchor],
    ]];
}

#pragma mark - watch

static void YTWatchTick(void) {
    YTAttachSettingsSwitchIfNeeded();
    UIScreen *external = YTExternalScreen();
    if (!external && yt_window && !yt_sceneHosted) YTClearWindow();
    if (!YTPersistedOn()) {
        YTReconcileRegistration();
        return;
    }
    YTReconcileRegistration();

    // Once a layer is hosted, the hunt can no longer see it (it lives
    // in the host window, which the hunt skips) — so "not found" must
    // not tear the hosting down. Keep it while it stays in the host
    // view; the player view persists across videos, so the hosted
    // layer is normally the next video's layer too.
    if (yt_layer && yt_hostView) {
        if (yt_layer.superlayer == yt_hostView.layer) {
            YTFitLayer();
            return;
        }
        if (yt_sceneHosted) YTRestoreLayer(); else YTClearWindow();
    }

    CALayer *layer = YTFindLayer();

    if (yt_sceneHosted) {
        // Scene route is live; it owns the display.
        yt_sceneWaitTicks = 0;
        if (!layer) {
            if (yt_layer) YTRestoreLayer(); // standby
            return;
        }
        if (yt_layer == layer) {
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
