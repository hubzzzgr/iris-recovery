// No file writes, executable-memory writes, JIT allocation, or protection changes.
#include "RuntimeLoginPatch.h"
#include "RuntimeLoginConfig.h"
#include <mach/mach_vm.h>
#include <mach/vm_statistics.h>
#include <libkern/OSCacheControl.h>
#include <cstring>
#include <unistd.h>

extern "C" const uint8_t IrisLoginOriginalPage[], IrisLoginPatchedPage[];

namespace iris_login_patch {
namespace {
// Allocate the thread list before suspension; do not allocate or log while held.
class OtherThreads {
public:
    OtherThreads() {
        result = task_threads(mach_task_self(), &threads_, &count_);
        if (result != KERN_SUCCESS) return;
        self_ = mach_thread_self();
        for (; processed_ < count_; ++processed_) {
            if (threads_[processed_] == self_) continue;
            result = thread_suspend(threads_[processed_]);
            if (result != KERN_SUCCESS) return;
        }
    }
    ~OtherThreads() {
        for (mach_msg_type_number_t i = 0; i < processed_; ++i)
            if (threads_[i] != self_) resume_(threads_[i]);
        for (mach_msg_type_number_t i = 0; i < count_; ++i)
            releasePort_(mach_task_self(), threads_[i]);
        if (self_ != MACH_PORT_NULL) releasePort_(mach_task_self(), self_);
        if (threads_) releaseMemory_(mach_task_self(), reinterpret_cast<vm_address_t>(threads_),
                                    count_ * sizeof(thread_t));
    }
    kern_return_t result = KERN_SUCCESS;
private:
    // Taking these addresses creates eager bindings before any thread is suspended.
    decltype(&thread_resume) resume_ = &thread_resume;
    decltype(&mach_port_deallocate) releasePort_ = &mach_port_deallocate;
    decltype(&vm_deallocate) releaseMemory_ = &vm_deallocate;
    thread_act_array_t threads_ = nullptr;
    mach_msg_type_number_t count_ = 0, processed_ = 0;
    mach_port_t self_ = MACH_PORT_NULL;
};

bool IsRXPage(uintptr_t address) {
    if (address % kPageSize || address > UINTPTR_MAX - kPageSize) return false;
    mach_vm_address_t start = address;
    mach_vm_size_t size = 0;
    vm_region_basic_info_data_64_t info{};
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object = MACH_PORT_NULL;
    kern_return_t kr = mach_vm_region(mach_task_self(), &start, &size, VM_REGION_BASIC_INFO_64,
        reinterpret_cast<vm_region_info_t>(&info), &count, &object);
    if (object != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), object);
    return kr == KERN_SUCCESS && start <= address && size >= kPageSize &&
        address - start <= size - kPageSize &&
        (info.protection & (VM_PROT_READ | VM_PROT_EXECUTE)) == (VM_PROT_READ | VM_PROT_EXECUTE) &&
        !(info.protection & VM_PROT_WRITE);
}

struct MappingCalls {
    decltype(&mach_vm_remap) remap = &mach_vm_remap;
    decltype(&sys_icache_invalidate) invalidate = &sys_icache_invalidate;
    decltype(&std::memcmp) compare = &std::memcmp;
};

kern_return_t Replace(const MappingCalls &calls, uintptr_t destination, const uint8_t *source) {
    mach_vm_address_t address = destination;
    vm_prot_t current = VM_PROT_NONE, maximum = VM_PROT_NONE;
    // Share the signed file-backed RX mapping. Never make a modified anonymous page executable.
    kern_return_t result = calls.remap(mach_task_self(), &address, kPageSize, 0,
        VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE, mach_task_self(),
        reinterpret_cast<mach_vm_address_t>(source), FALSE, &current, &maximum, VM_INHERIT_COPY);
    if (result == KERN_SUCCESS) calls.invalidate(reinterpret_cast<void *>(destination), kPageSize);
    return result;
}
}

void RuntimePatch::Install(uintptr_t imageBase) {
    if (owned_) return;
    if (sysconf(_SC_PAGESIZE) != static_cast<long>(kPageSize) || imageBase > UINTPTR_MAX - kPageRVA) {
        outcome_ = "unsupported page size or address"; return;
    }
    uintptr_t address = imageBase + kPageRVA;
    if (!IsRXPage(address) || !IsRXPage(reinterpret_cast<uintptr_t>(IrisLoginOriginalPage)) ||
        !IsRXPage(reinterpret_cast<uintptr_t>(IrisLoginPatchedPage))) {
        outcome_ = "page alignment or RX mapping check failed"; return;
    }
    MappingCalls calls;
    OtherThreads paused;
    if (paused.result != KERN_SUCCESS) {
        error_ = paused.result; outcome_ = "thread suspension failed; no remap"; return;
    }
    if (calls.compare(reinterpret_cast<const void *>(address), IrisLoginOriginalPage, kPageSize)) {
        outcome_ = "original page mismatch; no remap"; return;
    }
    error_ = Replace(calls, address, IrisLoginPatchedPage);
    if (error_ != KERN_SUCCESS) {
        outcome_ = "signed page remap denied; patch inactive"; return;
    }
    target_ = address;
    owned_ = true;
    outcome_ = "installed; signed companion page remapped into Iris";
}

void RuntimePatch::Restore() {
    if (!owned_) return;
    if (!IsRXPage(target_)) { outcome_ = "restore refused; target mapping changed"; return; }
    MappingCalls calls;
    OtherThreads paused;
    if (paused.result != KERN_SUCCESS) {
        error_ = paused.result; outcome_ = "restore thread suspension failed"; return;
    }
    if (calls.compare(reinterpret_cast<const void *>(target_), IrisLoginPatchedPage, kPageSize)) {
        outcome_ = "restore refused; foreign page preserved"; return;
    }
    error_ = Replace(calls, target_, IrisLoginOriginalPage);
    if (error_ != KERN_SUCCESS) { outcome_ = "restore remap denied; patch remains active"; return; }
    owned_ = false;
    outcome_ = "restored original signed page";
}
}
