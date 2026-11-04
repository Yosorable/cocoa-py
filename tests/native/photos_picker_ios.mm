// Run by tools/test_ios_photos_picker.py in an arm64 iOS Simulator.
#include "../../native/photos/PhotosModule.mm"

static void emit(NSDictionary *record) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:record options:0 error:nil];
    puts([[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding].UTF8String);
    fflush(stdout);
}

@interface PhotoPickerTestApp : UIResponder <UIApplicationDelegate>
@end
@implementation PhotoPickerTestApp
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options { return YES; }
@end

@interface PhotoPickerTestScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@property(nonatomic, strong) CocoaPyPhotoPickerDelegate *request;
@property(nonatomic, weak) CocoaPyPhotoPickerDelegate *previous;
@property(nonatomic) NSUInteger index;
@property(nonatomic) NSTimeInterval started;
@property(nonatomic, copy) NSString *caseName;
@property(nonatomic) BOOL presentedAtAction;
@property(nonatomic) NSUInteger completions;
@property(nonatomic) BOOL cancelled;
@property(nonatomic) NSUInteger selectedCount;
@property(nonatomic, copy) NSString *error;
@end

@implementation PhotoPickerTestScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [UIViewController new];
    self.window.rootViewController.view.backgroundColor = UIColor.systemBackgroundColor;
    [self.window makeKeyAndVisible];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [self runNext]; });
}
- (void)runNext {
    if (self.previous) {
        emit(@{@"error": @"Previous picker request was retained", @"index": @(self.index)});
        exit(1);
    }
    NSArray<NSString *> *cases = @[@"dismiss-0", @"dismiss-0.05", @"dismiss-0.25", @"dismiss-1",
                                   @"cancel-0.05", @"cancel-0.25", @"cancel-1"];
    if (self.index == cases.count * 3) { exit(0); }
    self.caseName = cases[self.index % cases.count];
    self.completions = 0;
    self.cancelled = NO;
    self.selectedCount = 0;
    self.error = nil;
    __weak PhotoPickerTestScene *weakSelf = self;
    self.request = [[CocoaPyPhotoPickerDelegate alloc] initWithAllowImages:YES allowVideos:NO
        completion:^(NSArray<NSDictionary *> *results, NSString *error, BOOL cancelled) {
            PhotoPickerTestScene *owner = weakSelf;
            owner.completions++;
            owner.cancelled = cancelled;
            owner.selectedCount = results.count;
            owner.error = error;
        }];
    self.started = NSProcessInfo.processInfo.systemUptime;
    PHPickerConfiguration *configuration = [PHPickerConfiguration new];
    configuration.selectionLimit = 1;
    configuration.filter = PHPickerFilter.imagesFilter;
    PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:configuration];
    self.request.picker = picker;
    picker.delegate = self.request;
    CocoaPyObservePhotoPicker(picker, self.request);
    [self.window.rootViewController presentViewController:picker animated:YES completion:nil];
    picker.presentationController.delegate = self.request;
    NSString *action = [self.caseName componentsSeparatedByString:@"-"].firstObject;
    double delay = [self.caseName componentsSeparatedByString:@"-"].lastObject.doubleValue;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        self.presentedAtAction = self.request.picker.presentingViewController != nil;
        if ([action isEqualToString:@"dismiss"]) {
            [self.window.rootViewController dismissViewControllerAnimated:YES completion:nil];
        } else if ([action isEqualToString:@"cancel"]) {
            [self.request picker:self.request.picker didFinishPicking:@[]];
        }
        [self checkFinished];
    });
}
- (void)checkFinished {
    NSDictionary *state = @{@"completions": @(self.completions), @"cancelled": @(self.cancelled),
                            @"selected": @(self.selectedCount), @"error": self.error ?: NSNull.null};
    NSTimeInterval elapsed = NSProcessInfo.processInfo.systemUptime - self.started;
    BOOL finished = self.completions > 0;
    BOOL dismissed = self.request.picker == nil && self.window.rootViewController.presentedViewController == nil;
    if (finished && dismissed) {
        BOOL passed = self.completions == 1 && self.cancelled && self.error == nil && self.selectedCount == 0;
        emit(@{@"case": self.caseName, @"round": @(self.index / 7), @"passed": @(passed),
               @"elapsed": @(elapsed), @"presented_at_action": @(self.presentedAtAction),
               @"state": state, @"os": NSProcessInfo.processInfo.operatingSystemVersionString});
        if (!passed) exit(1);
        self.previous = self.request;
        self.request = nil;
        self.index++;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ [self runNext]; });
    } else if (elapsed > 5) {
        emit(@{@"case": self.caseName, @"passed": @NO, @"finished": @(finished),
               @"dismissed": @(dismissed), @"state": state});
        exit(1);
    } else {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ [self checkFinished]; });
    }
}
@end

int main(int argc, char **argv) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(PhotoPickerTestApp.class)); }
}
