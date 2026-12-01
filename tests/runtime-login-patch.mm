// Native signed-page remap check on Apple Silicon macOS, not an iOS login test.
#include "RuntimeLoginPatch.h"
#include "RuntimeLoginConfig.h"
#include <mach/mach_vm.h>
#include <mach/vm_statistics.h>
#include <cassert>
#include <cstring>
#include <cstdio>

extern "C" const uint8_t IrisLoginOriginalPage[], IrisLoginPatchedPage[];

int main() {
    using namespace iris_login_patch;
    RuntimePatch invalid;
    invalid.Install(1);
    assert(!invalid.installed());
    mach_vm_address_t destination = 0;
    vm_prot_t current = 0, maximum = 0;
    assert(mach_vm_remap(mach_task_self(), &destination, kPageSize, kPageSize - 1,
        VM_FLAGS_ANYWHERE, mach_task_self(), reinterpret_cast<mach_vm_address_t>(IrisLoginOriginalPage),
        FALSE, &current, &maximum, VM_INHERIT_COPY) == KERN_SUCCESS);
    assert(destination >= kPageRVA);
    uintptr_t base = destination - kPageRVA;
    RuntimePatch patch;
    patch.Install(base);
    if (!patch.installed()) {
        std::fprintf(stderr, "FAIL: %s; Mach %d\n", patch.outcome(), patch.error());
        return 1;
    }
    assert(!std::memcmp(reinterpret_cast<void *>(destination), IrisLoginPatchedPage, kPageSize));
    patch.Install(base); // Idempotent ownership.
    RuntimePatch foreign;
    foreign.Install(base);
    assert(!foreign.installed()); // A matching foreign patch is not claimed as ours.
    foreign.Restore();
    assert(!std::memcmp(reinterpret_cast<void *>(destination), IrisLoginPatchedPage, kPageSize));
    patch.Restore();
    assert(!patch.installed());
    assert(!std::memcmp(reinterpret_cast<void *>(destination), IrisLoginOriginalPage, kPageSize));
    patch.Restore();
    assert(mach_vm_deallocate(mach_task_self(), destination, kPageSize) == KERN_SUCCESS);
    std::puts("PASS: signed RX remap, wrong mapping rejection, ownership, idempotency and rollback");
}
