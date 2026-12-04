#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>

// Full-screen video on a wired external display for the YouTube app.
// The app has no second-screen output over HDMI/USB-C, so while a video
// is loaded this re-hosts the player's AVPlayerLayer in a full-screen
// window on the external display. Browsing stays mirrored; playback
// takes over the monitor. Controls stay on the phone.

// Spotify (the Taurus target) ships without a scene manifest, and YouTube
// may or may not grow an external-display scene, so both routes are kept:
// an external UIWindowScene if the system made one, else a UIScreen window.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static UIWindow *yt_window;
static UIView *yt_hostView;
static AVPlayerLayer *yt_layer;        // the layer currently hosted
static CALayer *yt_homeSuperlayer;     // where that layer normally lives
static CGRect yt_homeFrame;
static NSString *yt_homeGravity;
static NSTimer *yt_watchTimer;

static UIScreen *YTExternalScreen(void) {
    for (UIScreen *screen in UIScreen.screens) {
        if (screen != UIScreen.mainScreen) return screen;
    }
    return nil;
}

static UIWindowScene *YTExternalScene(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        if (windowScene.screen && windowScene.screen != UIScreen.mainScreen) return windowScene;
    }
    return nil;
}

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

static void YTHideExternal(void) {
    YTRestoreLayer();
    yt_window.hidden = YES;
    yt_window = nil;
    yt_hostView = nil;
}

static void YTShowExternal(AVPlayerLayer *layer) {
    UIScreen *screen = YTExternalScreen();
    if (!screen) return;

    UIViewController *vc = [UIViewController new];
    vc.view.backgroundColor = UIColor.blackColor;

    UIWindowScene *scene = YTExternalScene();
    UIWindow *window = scene ? [[UIWindow alloc] initWithWindowScene:scene]
                             : [[UIWindow alloc] initWithFrame:screen.bounds];
    if (!scene) window.screen = screen;
    window.frame = screen.bounds;
    window.rootViewController = vc;
    window.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    window.hidden = NO;
    if (!scene && window.screen != screen) window.screen = screen;
    yt_window = window;
    yt_hostView = vc.view;

    yt_homeSuperlayer = layer.superlayer;
    yt_homeFrame = layer.frame;
    yt_homeGravity = layer.videoGravity;
    [layer removeFromSuperlayer];
    layer.videoGravity = AVLayerVideoGravityResizeAspect;
    layer.frame = yt_hostView.bounds;
    [yt_hostView.layer addSublayer:layer];
    yt_layer = layer;
}

static void YTWatchTick(void) {
    if (!YTExternalScreen()) {
        if (yt_window) YTHideExternal();
        return;
    }
    AVPlayerLayer *layer = YTFindPlayerLayer();
    if (!layer) {
        if (yt_window) YTHideExternal();
        return;
    }
    if (yt_layer == layer && yt_window) {
        yt_layer.frame = yt_hostView.bounds; // keep full-screen across resizes
        return;
    }
    if (yt_window) YTHideExternal();
    YTShowExternal(layer);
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
        if (yt_window && yt_window.screen == (UIScreen *)note.object) YTHideExternal();
    }];
}

#pragma clang diagnostic pop
