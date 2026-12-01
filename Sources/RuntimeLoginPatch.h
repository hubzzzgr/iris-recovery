#pragma once
#include <cstdint>
#include <mach/mach.h>

namespace iris_login_patch {
class RuntimePatch {
public:
    void Install(uintptr_t imageBase);
    void Restore();
    bool installed() const { return owned_; }
    const char *outcome() const { return outcome_; }
    kern_return_t error() const { return error_; }
private:
    uintptr_t target_ = 0;
    bool owned_ = false;
    const char *outcome_ = "not attempted";
    kern_return_t error_ = KERN_SUCCESS;
};
}
