#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/message.h>

// Full-screen video on a wired external display for the YouTube app.
//
// The app has no second-screen output over HDMI/USB-C, and on iOS 27 the
// system only hands an app the external-display scene after it registers
// a scene accessory — a window parked on the mirrored UIScreen never
// composites (proven on device with the Taurus build of this idea). So:
// register a UISceneAccessory whose configuration names the scene
// delegate below, keep the registration disabled while browsing (the
// monitor keeps mirroring), and enable it while a video is loaded. When
// the system connects the external scene, the delegate hosts a black
// view there and the player's AVPlayerLayer is re-hosted into it,
// full-screen. Controls stay on the phone. The UIScreen window remains
// as a fallback for systems without the accessory API.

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
static id yt_registration;         // UISceneAccessoryRegistration (iOS 27)
static BOOL yt_wantDisplay;        // last enabled state pushed to it
static int yt_missingTicks;        // consecutive ticks with no video loaded
static int yt_waitingTicks;        // ticks enabled but the scene has not connected
static BOOL yt_nudgePending;       // a re-enable nudge is half done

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

@interface YTExternalDisplaySceneDelegate : NSObject <UIWindowSceneDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation YTExternalDisplaySceneDelegate

- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)connectionOptions {
    if (![scene isKindOfClass:UIWindowScene.class]) return;
    UIWindowScene *windowScene = (UIWindowScene *)scene;
    UIViewController *vc = [UIViewController new];
    vc.view.backgroundColor = UIColor.blackColor;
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

// Register the accessory on a view controller in the main interface (the
// root view controller is presented for the app's whole life). Starts
// disabled: the system connects the external scene only while a video is
// loaded, so browsing keeps mirroring.
static void YTTryRegisterAccessory(void) {
    if (yt_registration) return;
    Class accessoryClass = NSClassFromString(@"UISceneAccessory");
    if (!accessoryClass) return;
    SEL registerSel = NSSelectorFromString(@"registerSceneAccessory:");
    SEL factorySel = NSSelectorFromString(@"externalNonInteractiveSceneAccessoryWithConfiguration:");
    if (![accessoryClass respondsToSelector:factorySel]) return;

    UIViewController *host = UIApplication.sharedApplication.keyWindow.rootViewController;
    if (!host) {
        for (UIWindow *window in UIApplication.sharedApplication.windows) {
            if (window.rootViewController) {
                host = window.rootViewController;
                break;
            }
        }
    }
    if (!host || ![host respondsToSelector:registerSel]) return;

    UISceneConfiguration *config = [UISceneConfiguration
        configurationWithName:nil
                  sessionRole:UIWindowSceneSessionRoleExternalDisplayNonInteractive];
    config.delegateClass = YTExternalDisplaySceneDelegate.class;
    typedef id (*YTMsgSendId)(id, SEL, id);
    id accessory = ((YTMsgSendId)objc_msgSend)(accessoryClass, factorySel, config);
    if (!accessory) return;
    yt_registration = ((YTMsgSendId)objc_msgSend)(host, registerSel, accessory);
    if (yt_registration) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(yt_registration, @selector(setEnabled:), NO);
        yt_wantDisplay = NO;
    }
}

static void YTPushEnabled(BOOL enabled) {
    if (!yt_registration) return;
    yt_wantDisplay = enabled;
    ((void (*)(id, SEL, BOOL))objc_msgSend)(yt_registration, @selector(setEnabled:), enabled);
}

static void YTSetRegistrationEnabled(BOOL enabled) {
    if (!yt_registration || yt_wantDisplay == enabled) return;
    YTPushEnabled(enabled);
}

#pragma mark - watch

static void YTWatchTick(void) {
    UIScreen *external = YTExternalScreen();
    if (!external) {
        yt_missingTicks = 0;
        yt_waitingTicks = 0;
        yt_nudgePending = NO;
        YTSetRegistrationEnabled(NO);
        if (yt_window && !yt_sceneHosted) YTClearWindow();
        return;
    }
    AVPlayerLayer *layer = YTFindPlayerLayer();

    if (NSClassFromString(@"UISceneAccessory")) {
        // iOS 27 route: the registration's enabled state is the switch.
        YTTryRegisterAccessory();
        if (layer) {
            yt_missingTicks = 0;
            YTSetRegistrationEnabled(YES);
            if (!yt_sceneHosted) {
                // Enabled but the scene is not coming up. After a scene
                // has been torn down once, the system can leave a re-enable
                // unanswered; nudge it with an off/on cycle, spread over
                // two ticks so the off actually lands.
                if (yt_nudgePending) {
                    YTPushEnabled(YES);
                    yt_nudgePending = NO;
                    yt_waitingTicks = 0;
                } else if (++yt_waitingTicks > 5) {
                    YTPushEnabled(NO);
                    yt_nudgePending = YES;
                }
                return;
            }
            yt_waitingTicks = 0;
            if (yt_layer == layer) {
                yt_layer.frame = yt_hostView.bounds;
                return;
            }
            YTRestoreLayer();
            YTHostLayer(layer);
            return;
        }
        // No video right now. Between videos, in ad transitions, and while
        // a new player layer is still spinning up, the scan comes back
        // empty for a tick or two — tearing the scene down on the first
        // empty tick is what killed every attempt after the first success.
        // Only disable once the gap is clearly real.
        yt_waitingTicks = 0;
        if (++yt_missingTicks >= 3) YTSetRegistrationEnabled(NO);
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
