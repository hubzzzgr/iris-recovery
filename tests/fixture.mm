#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <cstdint>

extern "C" {
__attribute__((visibility("default"))) uint32_t IRFixtureStatus = 0;
__attribute__((visibility("default"))) uint64_t IRFixtureExpiration = 0;
__attribute__((visibility("default"))) IMP IRFixtureOriginal = nullptr;
__attribute__((visibility("default"))) IMP IRFixtureClassOriginal = nullptr;
__attribute__((visibility("default"), noinline)) int IRFixtureReplacement(id self, SEL selector) {
    return reinterpret_cast<int (*)(id, SEL)>(IRFixtureOriginal)(self, selector) + 1;
}
__attribute__((visibility("default"), noinline)) int IRFixtureClassReplacement(id self, SEL selector) {
    return reinterpret_cast<int (*)(id, SEL)>(IRFixtureClassOriginal)(self, selector) + 2;
}
}
@interface IRFixtureParent : NSObject
- (int)value;
+ (int)classValue;
@end
@implementation IRFixtureParent
- (int)value { return 7; }
+ (int)classValue { return 10; }
@end
@interface IRFixtureChild : IRFixtureParent @end
@implementation IRFixtureChild @end
