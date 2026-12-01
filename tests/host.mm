#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <dlfcn.h>
#include <cassert>
#include <cstring>
void TestIrisNetworkBlocker(bool expectBlocked);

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
        auto blockedURL = reinterpret_cast<bool (*)(const char *)>(dlsym(companion, "IrisCompanionTestBlockedURL"));
        assert(start && tick && stop);
        assert(blockedURL && blockedURL("https://127.0.0.1:443/api/internal/argos"));
        assert(blockedURL("http://127.0.0.1./other-path"));
        assert(!blockedURL("https://127.0.0.1.evil.invalid/api/internal/argos"));
        assert(!blockedURL("http://localhost/api/internal/argos") && !blockedURL(nullptr));
        NSString *testRoot = @(getenv("IRIS_COMPANION_TEST_ROOT"));
        NSString *reportPath = [testRoot stringByAppendingPathComponent:@"Library/Caches/IrisCompanion-report.json"];
        bool stateOnly = !strcmp(argv[3], "state-only");
        bool networkOff = !strcmp(argv[3], "network-off");
        if (stateOnly || networkOff) {
            NSString *documents = [testRoot stringByAppendingPathComponent:@"Documents"];
            [[NSFileManager defaultManager] createDirectoryAtPath:documents withIntermediateDirectories:YES
                attributes:nil error:nullptr];
            // The dedicated build must override these conflicting feature flags.
            NSDictionary *conflictingConfig = stateOnly ? @{@"installRecoveredHooks": @YES,
                @"forceLocalState": @NO, @"observeFatalAlerts": @NO} : @{@"blockIrisAuthRequests": @NO};
            NSData *configData = [NSJSONSerialization dataWithJSONObject:conflictingConfig options:0 error:nullptr];
            assert([configData writeToFile:[documents stringByAppendingPathComponent:@"IrisCompanion.json"] atomically:YES]);
        }
        start();
        if (!strcmp(argv[3], "reject")) {
            assert(*status == 0 && *expiration == 0);
            assert(send(child, selector) == 7);
            TestIrisNetworkBlocker(false);
            puts("PASS: mismatched fingerprint rejected without writes");
            return 0;
        }
        assert(*status == 1 && *expiration == 0x7fffffffffffffffULL);
        TestIrisNetworkBlocker(!networkOff);
        if (stateOnly) {
            assert(send(child, selector) == 7 && send(parent, selector) == 7);
            assert(send(childClass, classSelector) == 10 && send(parentClass, classSelector) == 10);
            [UIAlertController alertControllerWithTitle:@"Iris Fatal Error" message:@"Code: 1" preferredStyle:1];
            // No run-loop drain: the main-thread fatal event must already be persisted.
            NSData *data = [NSData dataWithContentsOfFile:reportPath];
            NSDictionary *report = [NSJSONSerialization JSONObjectWithData:data options:0 error:nullptr];
            assert([report[@"build_profile"] isEqual:@"state-only"]);
            assert([report[@"recovered_hooks_enabled"] isEqual:@NO]);
            assert([report[@"hooks_installed_by_companion"] isEqual:@0]);
            assert([report[@"local_state_override_enabled"] isEqual:@YES]);
            assert([report[@"runtime_config_loaded"] isEqual:@YES]);
            assert([report[@"runtime_config_present"] isEqual:@YES]);
            assert([report[@"session_id"] length] > 0);
            assert([report[@"fatal_alerts"] count] == 1 && alertCalls == 1);
            assert([report[@"iris_auth_tasks_cancelled"] isEqual:@4]);
            tick();
            assert(send(child, selector) == 7);
            stop();
            TestIrisNetworkBlocker(false);
            assert(*status == 0 && *expiration == 0);
            assert(method_getImplementation(class_getClassMethod([UIAlertController class], alertSelector)) == originalAlert);
            puts("PASS: state-only build ignores conflicting feature flags, installs zero recovered hooks, persists fatal capture synchronously, and rolls back");
            return 0;
        }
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
        NSData *reportData = [NSData dataWithContentsOfFile:reportPath];
        NSDictionary *report = [NSJSONSerialization JSONObjectWithData:reportData options:0 error:nullptr];
        NSArray *alerts = report[@"fatal_alerts"];
        assert(alerts.count == 8 && [alerts[0][@"code"] isEqual:@1]);
        assert([alerts[0][@"state"][@"status"] isEqual:@1]);
        assert([report[@"hook_rows"] count] == 2 && [report[@"state_samples"] count] >= 1);
        NSString *reportText = [[NSString alloc] initWithData:reportData encoding:NSUTF8StringEncoding];
        assert([reportText rangeOfString:@"private fixture text"].location == NSNotFound);
        assert([reportText rangeOfString:@"Iris encountered"].location == NSNotFound);
        assert([report[@"build_profile"] isEqual:@"configurable"]);
        assert([report[@"runtime_config_loaded"] isEqual:@(networkOff)]);
        assert([report[@"iris_auth_block_enabled"] isEqual:@(!networkOff)]);
        assert([report[@"iris_auth_tasks_cancelled"] isEqual:@(networkOff ? 0 : 4)]);
        for (NSDictionary *event in report[@"iris_auth_block_events"]) {
            assert([event[@"suspended_before_cancel"] isEqual:@YES]);
            assert([event[@"request_frames"] count] > 0);
        }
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
        TestIrisNetworkBlocker(false);
        assert(method_getImplementation(class_getClassMethod([UIAlertController class], alertSelector)) == originalAlert);
        [UIAlertController alertControllerWithTitle:@"Iris Fatal Error" message:@"Code: 3" preferredStyle:1];
        [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        reportData = [NSData dataWithContentsOfFile:reportPath];
        report = [NSJSONSerialization JSONObjectWithData:reportData options:0 error:nullptr];
        assert([report[@"fatal_alert_observer"] isEqual:@"restored"] && alertCalls == 12);
        assert([report[@"fatal_alerts"] count] == 8);
        puts("PASS: fatal alert forwarding, synchronous persistence, capture limit, privacy and observer restoration");
        assert(*status == (conflict ? 9U : 0U) && *expiration == 0);
        assert(send(child, selector) == (conflict ? 99 : 7));
        assert(send(childClass, classSelector) == 10);
        assert(send(parent, selector) == 7);
        puts(conflict ? "PASS: stop preserves foreign state and IMP" :
                        "PASS: instance/class inherited hooks, state override, idempotency and rollback");
    }
}
