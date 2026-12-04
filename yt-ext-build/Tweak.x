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

static void YTSetRegistrationEnabled(BOOL enabled) {
    if (!yt_registration || yt_wantDisplay == enabled) return;
    yt_wantDisplay = enabled;
    ((void (*)(id, SEL, BOOL))objc_msgSend)(yt_registration, @selector(setEnabled:), enabled);
}

#pragma mark - watch

static void YTWatchTick(void) {
    UIScreen *external = YTExternalScreen();
    if (!external) {
        YTSetRegistrationEnabled(NO);
        if (yt_window && !yt_sceneHosted) YTClearWindow();
        return;
    }
    AVPlayerLayer *layer = YTFindPlayerLayer();

    if (NSClassFromString(@"UISceneAccessory")) {
        // iOS 27 route: the registration's enabled state is the switch.
        YTTryRegisterAccessory();
        YTSetRegistrationEnabled(layer != nil);
        if (!yt_sceneHosted) return; // scene not connected (yet)
        if (!layer) return;          // disconnect is on its way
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
