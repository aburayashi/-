// LCTest — minimal probe for the legacy UIScreen external-display route
// inside LiveContainer. Single file, classic AppDelegate lifecycle,
// no scene manifest on purpose: the whole point is to test the
// pre-scene UIScreen window route.
//
// Phone side: a scrolling log (bundle id / executable path, screen
// count, external screen bounds, window creation events).
// External side: when a second UIScreen appears, a UIWindow is placed
// on it showing a bright green "EXTERNAL OK" screen.

#import <UIKit/UIKit/UIKit.h>

static NSString *LCTimestamp(void) {
    static NSDateFormatter *fmt = nil;
    if (!fmt) {
        fmt = [[NSDateFormatter alloc] init];
        fmt.dateFormat = @"HH:mm:ss.SSS";
    }
    return [fmt stringFromDate:[NSDate date]];
}

@interface LCLogViewController : UIViewController
@property (nonatomic, strong) UITextView *textView;
@property (nonatomic, strong) NSMutableString *logText;
- (void)appendLog:(NSString *)line;
@end

@implementation LCLogViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];
    self.logText = [NSMutableString string];
    self.textView = [[UITextView alloc] initWithFrame:self.view.bounds];
    self.textView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.textView.backgroundColor = [UIColor blackColor];
    self.textView.textColor = [UIColor colorWithRed:0.4 green:1.0 blue:0.4 alpha:1.0];
    self.textView.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    self.textView.editable = NO;
    [self.view addSubview:self.textView];
}

- (void)appendLog:(NSString *)line {
    NSString *stamped = [NSString stringWithFormat:@"[%@] %@\n", LCTimestamp(), line];
    NSLog(@"LCTest: %@", line);
    [self.logText appendString:stamped];
    self.textView.text = self.logText;
    if (self.logText.length > 0) {
        [self.textView scrollRangeToVisible:NSMakeRange(self.logText.length - 1, 1)];
    }
}

@end

@interface LCExternalViewController : UIViewController
@property (nonatomic, copy) NSString *screenDescription;
@end

@implementation LCExternalViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.0 green:0.85 blue:0.0 alpha:1.0];

    CGRect b = self.view.bounds;
    UILabel *big = [[UILabel alloc] initWithFrame:b];
    big.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    big.text = @"EXTERNAL OK";
    big.textAlignment = NSTextAlignmentCenter;
    big.textColor = [UIColor whiteColor];
    big.font = [UIFont boldSystemFontOfSize:120];
    big.adjustsFontSizeToFitWidth = YES;
    big.minimumScaleFactor = 0.2;
    big.numberOfLines = 1;
    [self.view addSubview:big];

    UILabel *sub = [[UILabel alloc] initWithFrame:CGRectMake(0, b.size.height * 0.62, b.size.width, 60)];
    sub.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin;
    sub.text = self.screenDescription ?: @"external screen";
    sub.textAlignment = NSTextAlignmentCenter;
    sub.textColor = [UIColor whiteColor];
    sub.font = [UIFont boldSystemFontOfSize:34];
    sub.adjustsFontSizeToFitWidth = YES;
    [self.view addSubview:sub];
}

@end

@interface LCAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@property (nonatomic, strong) UIWindow *externalWindow;
@property (nonatomic, strong) LCLogViewController *logVC;
@end

@implementation LCAppDelegate

- (void)logLine:(NSString *)line {
    [self.logVC appendLog:line];
}

- (void)dumpEnvironment:(NSString *)context {
    NSBundle *main = [NSBundle mainBundle];
    [self logLine:[NSString stringWithFormat:@"--- %@ ---", context]];
    [self logLine:[NSString stringWithFormat:@"bundle id: %@", [main bundleIdentifier] ?: @"(nil)"]];
    [self logLine:[NSString stringWithFormat:@"executable: %@", [main executablePath] ?: @"(nil)"]];
    [self logLine:[NSString stringWithFormat:@"bundle path: %@", [main bundlePath] ?: @"(nil)"]];
    [self dumpScreens];
}

- (void)dumpScreens {
    NSArray<UIScreen *> *screens = [UIScreen screens];
    [self logLine:[NSString stringWithFormat:@"UIScreen.screens.count = %lu", (unsigned long)screens.count]];
    for (NSUInteger i = 0; i < screens.count; i++) {
        UIScreen *s = screens[i];
        [self logLine:[NSString stringWithFormat:@"  screen[%lu]: bounds %@ scale %.1f main=%@",
                       (unsigned long)i,
                       NSStringFromCGRect(s.bounds), s.scale,
                       (s == [UIScreen mainScreen]) ? @"YES" : @"no"]];
    }
}

- (UIScreen *)firstExternalScreen {
    for (UIScreen *s in [UIScreen screens]) {
        if (s != [UIScreen mainScreen]) return s;
    }
    return nil;
}

- (void)refreshExternalWindow {
    UIScreen *external = [self firstExternalScreen];
    if (external && !self.externalWindow) {
        UIWindow *w = [[UIWindow alloc] initWithFrame:external.bounds];
        w.screen = external;
        w.frame = external.bounds;
        LCExternalViewController *vc = [[LCExternalViewController alloc] init];
        vc.screenDescription = [NSString stringWithFormat:@"external screen: %.0f x %.0f pt (scale %.1f)",
                                external.bounds.size.width, external.bounds.size.height, external.scale];
        w.rootViewController = vc;
        w.windowLevel = UIWindowLevelNormal;
        w.hidden = NO;
        self.externalWindow = w;
        [self logLine:[NSString stringWithFormat:@"external window created on screen bounds %@",
                       NSStringFromCGRect(external.bounds)]];
    } else if (!external && self.externalWindow) {
        self.externalWindow.hidden = YES;
        self.externalWindow = nil;
        [self logLine:@"external window torn down (no external screen)"];
    } else if (external && self.externalWindow) {
        [self logLine:@"external window already present"];
    }
}

- (void)screenConnected:(NSNotification *)note {
    [self logLine:@"UIScreenDidConnectNotification"];
    [self dumpScreens];
    [self refreshExternalWindow];
}

- (void)screenDisconnected:(NSNotification *)note {
    [self logLine:@"UIScreenDidDisconnectNotification"];
    self.externalWindow.hidden = YES;
    self.externalWindow = nil;
    [self logLine:@"external window torn down"];
    [self dumpScreens];
}

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    self.window = [[UIWindow alloc] initWithFrame:[[UIScreen mainScreen] bounds]];
    self.logVC = [[LCLogViewController alloc] init];
    self.window.rootViewController = self.logVC;
    [self.window makeKeyAndVisible];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(screenConnected:)
                                                 name:UIScreenDidConnectNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(screenDisconnected:)
                                                 name:UIScreenDidDisconnectNotification
                                               object:nil];

    [self dumpEnvironment:@"launch"];
    [self refreshExternalWindow];
    return YES;
}

- (void)applicationDidBecomeActive:(UIApplication *)application {
    [self logLine:@"didBecomeActive"];
    [self dumpScreens];
    [self refreshExternalWindow];
}

@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([LCAppDelegate class]));
    }
}
