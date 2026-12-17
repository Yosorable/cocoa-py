// Run by tools/test_ios_scene_windows.py in an arm64 iOS Simulator.
#import <UIKit/UIKit.h>
#import <QuartzCore/CAMetalLayer.h>
#include "../../native/metal/MetalUIKitViews.h"

static NSUInteger opened, appeared, disappeared, released;

@interface TestController : CocoaPyMetalViewController
@end
@implementation TestController
- (void)viewDidAppear:(BOOL)animated {
    ++appeared;
    [super viewDidAppear:animated];
}
- (void)viewDidDisappear:(BOOL)animated {
    ++disappeared;
    [super viewDidDisappear:animated];
}
- (void)dealloc { ++released; }
@end

@interface TestApp : UIResponder <UIApplicationDelegate>
@end
@implementation TestApp
@end

@interface TestScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@property(nonatomic, strong) UIWindow *visible;
@property(nonatomic) BOOL backgrounded;
@end

@implementation TestScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [UIViewController new];
    [self.window makeKeyAndVisible];
}

- (UIWindow *)openWindow {
    UIWindow *window = [[UIWindow alloc] initWithWindowScene:self.window.windowScene];
    window.rootViewController = [[TestController alloc] initWithTitle:@"Window test"];
    window.windowLevel = UIWindowLevelAlert;
    [window makeKeyAndVisible];
    ++opened;
    return window;
}

- (void)closeWindow:(UIWindow *)window {
    [(TestController *)window.rootViewController closeWindow:window];
    NSCAssert(window.hidden, @"Close must immediately hide the window");
}

- (void)sceneDidBecomeActive:(UIScene *)scene {
    if (!opened) {
        for (int i = 0; i < 24; ++i) [self closeWindow:[self openWindow]];
        self.visible = [self openWindow];
        [self checkWindows];
    } else if (self.backgrounded) {
        [self checkWindows];
    }
}

- (void)checkWindows {
    NSUInteger closed = opened - (self.visible ? 1 : 0);
    if (appeared == opened && disappeared == closed && released == closed) {
        NSCAssert((self.visible ?: self.window).isKeyWindow, @"Input focus was not restored");
        if (self.visible) {
            fprintf(stderr, "WINDOWS_READY\n");
        } else {
            fprintf(stderr, "WINDOWS_OK %lu\n", (unsigned long)released);
            exit(0);
        }
        return;
    }
    [self performSelector:@selector(checkWindows) withObject:nil afterDelay:0.05];
}

- (void)sceneWillResignActive:(UIScene *)scene {
    [self closeWindow:self.visible];
    self.visible = nil;
    [self closeWindow:[self openWindow]];
}

- (void)sceneDidEnterBackground:(UIScene *)scene {
    self.backgrounded = YES;
    [self closeWindow:[self openWindow]];
    fprintf(stderr, "WINDOWS_BACKGROUND\n");
}
@end

int main(int argc, char **argv) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, @"TestApp"); }
}
