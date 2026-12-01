#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <dlfcn.h>
#include <cassert>
#include <cstring>

static int ConflictingReplacement(id, SEL) { return 99; }
// macOS fixture only: exercise the runtime observer without UIKit or a device.
static unsigned alertCalls = 0;
@interface UIAlertController : NSObject
+ (id)alertControllerWithTitle:(NSString *)title message:(NSString *)message preferredStyle:(NSInteger)style;
@end
@implementation UIAlertController
+ (id)alertControllerWithTitle:(NSString *)title message:(NSString *)message preferredStyle:(NSInteger)style {
    ++alertCalls;
    return @{@"title": title ?: @"", @"message": message ?: @"", @"style": @(style)};
}
@end

int main(int argc, const char **argv) {
    @autoreleasepool {
        assert(argc == 4);
        void *fixture = dlopen(argv[1], RTLD_NOW | RTLD_GLOBAL);
        if (!fixture) { fprintf(stderr, "%s\n", dlerror()); return 1; }
        auto *status = static_cast<uint32_t *>(dlsym(fixture, "IRFixtureStatus"));
        auto *expiration = static_cast<uint64_t *>(dlsym(fixture, "IRFixtureExpiration"));
        assert(status && expiration && *status == 0 && *expiration == 0);
        Class childClass = objc_lookUpClass("IRFixtureChild");
        Class parentClass = objc_lookUpClass("IRFixtureParent");
        id child = [childClass new], parent = [parentClass new];
        SEL selector = sel_registerName("value"), classSelector = sel_registerName("classValue");
        auto send = reinterpret_cast<int (*)(id, SEL)>(objc_msgSend);
        assert(send(child, selector) == 7 && send(parent, selector) == 7);
        SEL alertSelector = sel_registerName("alertControllerWithTitle:message:preferredStyle:");
        IMP originalAlert = method_getImplementation(class_getClassMethod([UIAlertController class], alertSelector));
        void *companion = dlopen(argv[2], RTLD_NOW | RTLD_LOCAL);
        if (!companion) { fprintf(stderr, "%s\n", dlerror()); return 1; }
        auto start = reinterpret_cast<void (*)()>(dlsym(companion, "IrisCompanionTestStart"));
        auto tick = reinterpret_cast<void (*)()>(dlsym(companion, "IrisCompanionTestTick"));
        auto stop = reinterpret_cast<void (*)()>(dlsym(companion, "IrisCompanionStop"));
        assert(start && tick && stop);
        start();
        if (!strcmp(argv[3], "reject")) {
            assert(*status == 0 && *expiration == 0);
            assert(send(child, selector) == 7);
            puts("PASS: mismatched fingerprint rejected without writes");
            return 0;
        }
        assert(*status == 1 && *expiration == 0x7fffffffffffffffULL);
        assert(send(child, selector) == 8 && send(parent, selector) == 7);
        assert(send(childClass, classSelector) == 12 && send(parentClass, classSelector) == 10);
        NSDictionary *alert = [UIAlertController alertControllerWithTitle:@"Iris Fatal Error"
            message:@"Iris encountered a fatal error and needs to be restarted. Code: 1" preferredStyle:1];
        assert([alert[@"title"] isEqual:@"Iris Fatal Error"] && [alert[@"style"] isEqual:@1]);
        assert([alert[@"message"] hasSuffix:@"Code: 1"]);
        for (int i = 0; i < 9; ++i)
            [UIAlertController alertControllerWithTitle:@"Iris Fatal Error" message:@"Code: 2" preferredStyle:1];
        [UIAlertController alertControllerWithTitle:@"Other dialog" message:@"private fixture text" preferredStyle:0];
        assert(alertCalls == 11); // All calls reach the original, including after the capture cap.
        [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        NSString *reportPath = [@(getenv("IRIS_COMPANION_TEST_ROOT"))
            stringByAppendingPathComponent:@"Library/Caches/IrisCompanion-report.json"];
        NSData *reportData = [NSData dataWithContentsOfFile:reportPath];
        NSDictionary *report = [NSJSONSerialization JSONObjectWithData:reportData options:0 error:nullptr];
        NSArray *alerts = report[@"fatal_alerts"];
        assert(alerts.count == 8 && [alerts[0][@"code"] isEqual:@1]);
        assert([alerts[0][@"state"][@"status"] isEqual:@1]);
        assert([report[@"hook_rows"] count] == 2 && [report[@"state_samples"] count] >= 1);
        NSString *reportText = [[NSString alloc] initWithData:reportData encoding:NSUTF8StringEncoding];
        assert([reportText rangeOfString:@"private fixture text"].location == NSNotFound);
        assert([reportText rangeOfString:@"Iris encountered"].location == NSNotFound);
        tick(); tick();
        assert(send(child, selector) == 8); // No double wrapping.
        *status = 5;
        tick();
        assert(*status == 1);
        bool conflict = !strcmp(argv[3], "conflict");
        if (conflict) {
            *status = 9;
            class_replaceMethod(childClass, selector, reinterpret_cast<IMP>(ConflictingReplacement), "i@:");
        }
        stop(); stop(); tick();
        assert(method_getImplementation(class_getClassMethod([UIAlertController class], alertSelector)) == originalAlert);
        [UIAlertController alertControllerWithTitle:@"Iris Fatal Error" message:@"Code: 3" preferredStyle:1];
        [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        reportData = [NSData dataWithContentsOfFile:reportPath];
        report = [NSJSONSerialization JSONObjectWithData:reportData options:0 error:nullptr];
        assert([report[@"fatal_alert_observer"] isEqual:@"restored"] && alertCalls == 12);
        assert([report[@"fatal_alerts"] count] == 8);
        assert(*status == (conflict ? 9U : 0U) && *expiration == 0);
        assert(send(child, selector) == (conflict ? 99 : 7));
        assert(send(childClass, classSelector) == 10);
        assert(send(parent, selector) == 7);
        puts(conflict ? "PASS: stop preserves foreign state and IMP" :
                        "PASS: instance/class inherited hooks, state override, idempotency and rollback");
    }
}
