#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/message.h>

// Full-screen video on a wired external display for the YouTube app.
//
// v0.17 note: the video processing is the device-confirmed v0.12 form,
// restored verbatim in behaviour after the v0.14 rewrite left the
// monitor black; it has not changed since. What changed in v0.17 is
// only the toggle. v0.16's switch was a bar pinned to the settings
// screen by a generic topmost-controller walk, and on a fresh install
// it never appeared — worse, the feature defaulted to OFF whenever
// the saved defaults key was absent, so deleting and reinstalling the
// app silently killed the feature. A missing defaults key now means
// ON. (v0.17.0's Tweaks-section row registration crashed the app at
// launch on device and v0.17.1 removed it as a stopgap; v0.18.0
// restores the row by copying YouPiP's proven registration pattern
// almost verbatim — see the settings-toggle pragma below for what
// v0.17.0 did differently and why those differences are gone.)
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
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    // No saved choice yet (fresh install, or the app data was wiped):
    // the feature is ON. The settings toggle writes the key the first
    // time the user flips it, and that explicit choice wins from then
    // on. (Before v0.17 an absent key read as OFF, which is why a
    // delete + reinstall silently disabled the feature.)
    if ([defaults objectForKey:@"yt.externalDisplay.enabled"] == nil) return YES;
    return [defaults boolForKey:@"yt.externalDisplay.enabled"];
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

#pragma mark - settings toggle (Tweaks section)

// No floating button (the user found it in the way) and no pinned
// bar: the toggle is a real row in the settings list's "Tweaks"
// section, registered through YouTube's own settings machinery.
//
// v0.18.0 restores the row by copying the registration pattern of
// YouPiP's Settings.x — the pattern every working tweak in the
// uYouEnhanced IPA (YouPiP, DontEatMyContent, YouSlider,
// uYouEnhanced itself) shares — almost verbatim. v0.17.0 deviated
// from that pattern in exactly three ways, and one of them (no
// crash log exists to say which) killed the app at launch:
//
// - Its section id was the four-char code 'yted' (2,037,290,532).
//   Every working tweak uses a small integer (YouPiP: 200). A
//   category value in the billions is poison to any settings code
//   that indexes or pads by category value when the category order
//   is consumed. The id is now a small integer too.
// - It hooked -orderedCategoriesForGroupType:. In this IPA the
//   ONLY code that hooks that method is YouGroupSettings itself,
//   and its replacement does not call through for the Tweaks group
//   type, so a second hook there buys nothing and risks the chain.
//   That hook is gone; Tweaks-group membership is claimed in the
//   -orderedCategories getter instead (below).
// - It is otherwise YouPiP's shape: category-order insertion after
//   category 1, the group getter with YouPiP's own no-YouGroupSettings
//   fallback, and the section built in the section item manager.
//
// The 'psyt' group type used below is verified, not guessed:
// YouGroupSettings' own disassembly creates the Tweaks group with
// initWithGroupType:'psyt' and compares against 'psyt' in its
// title/categories replacements.
//
// Every hook body is exception-guarded and falls back to the
// original result, so the worst case of any failure here is "the
// row does not appear" — never a crash. The video-hosting core is
// untouched.
static const NSInteger YTEDSection = 731;
static const NSInteger YTEDTweaksGroup = 'psyt';
static const NSInteger YTEDIconTypeTV = 473; // YT_TV, the monitor icon

@class YTSettingsCell;

@interface YTSettingsSectionItem : NSObject
+ (instancetype)switchItemWithTitle:(NSString *)title titleDescription:(NSString *)titleDescription
    accessibilityIdentifier:(NSString *)accessibilityIdentifier switchOn:(BOOL)switchOn
    switchBlock:(BOOL (^)(YTSettingsCell *, BOOL))switchBlock settingItemId:(int)settingItemId;
@end

@interface YTIIcon : NSObject
@property (nonatomic, assign) int iconType;
@end

@interface YTSettingsViewController : UIViewController
- (void)setSectionItems:(NSMutableArray *)sectionItems forCategory:(NSInteger)category
    title:(NSString *)title icon:(YTIIcon *)icon titleDescription:(NSString *)titleDescription
    headerHidden:(BOOL)headerHidden;
- (void)setSectionItems:(NSMutableArray *)sectionItems forCategory:(NSInteger)category
    title:(NSString *)title titleDescription:(NSString *)titleDescription
    headerHidden:(BOOL)headerHidden;
@end

@interface YTSettingsGroupData : NSObject
@property (nonatomic, readonly, assign) NSUInteger type;
@end

@interface YTSettingsSectionItemManager : NSObject
- (void)updateYTExternalDisplaySectionWithEntry:(id)entry;
@end

%hook YTSettingsSectionItemManager

%new(v@:@)
- (void)updateYTExternalDisplaySectionWithEntry:(id)entry {
    YTSettingsViewController *delegate = nil;
    @try { delegate = [self valueForKey:@"_dataDelegate"]; } @catch (id ex) {}
    if (!delegate) return;
    YTSettingsSectionItem *item = nil;
    @try {
        item = [%c(YTSettingsSectionItem)
            switchItemWithTitle:@"外部ディスプレイ"
            titleDescription:@"有線接続したモニターに、動画を全画面で映します"
            accessibilityIdentifier:nil
            switchOn:YTPersistedOn()
            switchBlock:^BOOL(YTSettingsCell *cell, BOOL enabled) {
                [[NSUserDefaults standardUserDefaults] setBool:enabled
                    forKey:@"yt.externalDisplay.enabled"];
                yt_sceneWaitTicks = 0;
                YTReconcileRegistration();
                return YES;
            }
            settingItemId:0];
    } @catch (id ex) {}
    if (!item) return;
    NSMutableArray *sectionItems = [NSMutableArray arrayWithObject:item];
    @try {
        if ([delegate respondsToSelector:@selector(setSectionItems:forCategory:title:icon:titleDescription:headerHidden:)]) {
            YTIIcon *icon = [%c(YTIIcon) new];
            icon.iconType = (int)YTEDIconTypeTV;
            [delegate setSectionItems:sectionItems forCategory:YTEDSection
                title:@"External Display" icon:icon titleDescription:nil headerHidden:NO];
        } else if ([delegate respondsToSelector:@selector(setSectionItems:forCategory:title:titleDescription:headerHidden:)]) {
            [delegate setSectionItems:sectionItems forCategory:YTEDSection
                title:@"External Display" titleDescription:nil headerHidden:NO];
        }
    } @catch (id ex) {}
}

- (void)updateSectionForCategory:(NSUInteger)category withEntry:(id)entry {
    if (category == (NSUInteger)YTEDSection) {
        [self updateYTExternalDisplaySectionWithEntry:entry];
        return;
    }
    %orig;
}

%end

%hook YTAppSettingsPresentationData

+ (NSArray<NSNumber *> *)settingsCategoryOrder {
    NSArray<NSNumber *> *order = %orig;
    @try {
        if ([order containsObject:@(YTEDSection)]) return order;
        NSUInteger insertIndex = [order indexOfObject:@(1)];
        if (insertIndex == NSNotFound) return order;
        NSMutableArray<NSNumber *> *mutableOrder = order.mutableCopy;
        [mutableOrder insertObject:@(YTEDSection) atIndex:insertIndex + 1];
        return mutableOrder.copy;
    } @catch (id ex) {
        return order;
    }
}

%end

%hook YTSettingsGroupData

- (NSArray<NSNumber *> *)orderedCategories {
    NSArray<NSNumber *> *orig = %orig;
    @try {
        if ([orig containsObject:@(YTEDSection)]) return orig;
        if (self.type == (NSUInteger)YTEDTweaksGroup) {
            // The Tweaks group (created by YouGroupSettings): join it.
            NSMutableArray<NSNumber *> *mutableCategories = orig.mutableCopy;
            [mutableCategories addObject:@(YTEDSection)];
            return mutableCategories.copy;
        }
        // Fallback for installs without YouGroupSettings, mirroring
        // YouPiP: join the first group directly.
        if (self.type == 1 &&
            !class_getClassMethod(objc_getClass("YTSettingsGroupData"), @selector(tweaks))) {
            NSMutableArray<NSNumber *> *mutableCategories = orig.mutableCopy;
            [mutableCategories insertObject:@(YTEDSection) atIndex:0];
            return mutableCategories.copy;
        }
    } @catch (id ex) {}
    return orig;
}

%end

#pragma mark - watch

static void YTWatchTick(void) {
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
