// Experimental local-state override and recovered-hook installer.
// All Iris-specific addresses and bytes live in generated TargetConfig.h.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <TargetConfig.h>
#include "NetworkPolicy.h"
#include "RuntimeLoginPatch.h"
#include "RuntimeLoginConfig.h"
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <mach/vm_map.h>
#include <dlfcn.h>
#include <atomic>
#include <vector>
#include <cstring>
#include <cerrno>
#include <cstdlib>
#include <fcntl.h>
#include <unistd.h>

namespace {
using namespace iris_config;
constexpr size_t kHookCount = sizeof(kHooks) / sizeof(kHooks[0]);
#ifdef IRIS_COMPANION_STATE_ONLY
constexpr bool kStateOnlyBuild = true;
#else
constexpr bool kStateOnlyBuild = false;
#endif
std::atomic<const mach_header *> candidate{nullptr};
const mach_header_64 *target = nullptr;
uintptr_t base = 0;
void *targetPin = nullptr; // Retained for process lifetime: installed IMPs belong to Iris.
dispatch_source_t timer;
bool started = false, stopped = false, rejected = false, stateSaved = false;
bool forceState = true, installHooks = !kStateOnlyBuild;
bool observeFatalAlerts = true;
bool patchNativeLogin = !kStateOnlyBuild;
iris_login_patch::RuntimePatch loginPatch;
bool runtimeConfigPresent = false, runtimeConfigLoaded = false;
std::atomic<bool> blockAuthRequests{true};
std::atomic<uint64_t> blockedAuthTasks{0};
std::atomic<bool> networkScanNeeded{true};
uint32_t savedStatus = 0;
uint64_t savedExpiration = 0;
NSString *rootDirectory, *reportPath, *logPath, *disablePath;
NSString *runtimeConfigPath, *sessionID;
NSMutableArray<NSString *> *outcomes;
NSString *lastSummary;
NSMutableArray<NSDictionary *> *stateHistory, *fatalAlerts;
NSMutableArray<NSDictionary *> *blockedRequests;
NSDictionary *lastObservedState;
using AlertFactory = id (*)(id, SEL, NSString *, NSString *, NSInteger);
std::atomic<AlertFactory> originalAlertFactory{nullptr};
std::atomic<unsigned> fatalCaptureCount{0};
Class alertMetaclass = Nil;
NSString *alertObserverOutcome = @"not installed";
struct Installed { Class cls; SEL selector; IMP original, replacement; uintptr_t slot; };
std::vector<Installed> installed;
struct FactoryHook { Class cls; SEL selector; IMP original, replacement; };
std::vector<FactoryHook> factoryHooks;
NSString *networkBlockerOutcome = @"not installed";
char cancelledTaskMarker;

bool UUIDMatches(const mach_header *header) {
    if (!header || header->magic != MH_MAGIC_64 || header->cputype != CPU_TYPE_ARM64)
        return false;
    const auto *h = reinterpret_cast<const mach_header_64 *>(header);
    if (h->sizeofcmds > 1024 * 1024 || h->ncmds > h->sizeofcmds / sizeof(load_command))
        return false;
    const uint8_t *cursor = reinterpret_cast<const uint8_t *>(h + 1);
    const uint8_t *end = cursor + h->sizeofcmds;
    for (uint32_t i = 0; i < h->ncmds; ++i) {
        if (cursor + sizeof(load_command) > end) return false;
        const auto *command = reinterpret_cast<const load_command *>(cursor);
        if (command->cmdsize < sizeof(load_command) || command->cmdsize > size_t(end - cursor))
            return false;
        if (command->cmd == LC_UUID && command->cmdsize >= sizeof(uuid_command))
            return std::memcmp(reinterpret_cast<const uuid_command *>(command)->uuid, kUUID, 16) == 0;
        cursor += command->cmdsize;
    }
    return false;
}

void ImageAdded(const mach_header *header, intptr_t) {
    // Loader callback: no Foundation, Objective-C messages, dlopen or hook work.
    if (UUIDMatches(header)) candidate.store(header, std::memory_order_release);
    networkScanNeeded.store(true, std::memory_order_release);
}

bool Accessible(uintptr_t address, size_t length, vm_prot_t required) {
    if (!length || address > UINTPTR_MAX - length) return false;
    uintptr_t cursor = address, end = address + length;
    while (cursor < end) {
        vm_address_t region = cursor;
        vm_size_t size = 0;
        vm_region_basic_info_data_64_t info{};
        mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t object = MACH_PORT_NULL;
        kern_return_t result = vm_region_64(mach_task_self(), &region, &size,
            VM_REGION_BASIC_INFO_64, reinterpret_cast<vm_region_info_t>(&info), &count, &object);
        if (object != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), object);
        if (result != KERN_SUCCESS || region > cursor || !size || region > UINTPTR_MAX - size ||
            region + size <= cursor || (info.protection & required) != required) return false;
        cursor = static_cast<uintptr_t>(region + size);
    }
    return true;
}

bool Address(uintptr_t rva, size_t size, vm_prot_t protection) {
    if (!target || rva > UINTPTR_MAX - base) return false;
    // The measured image has preferred __TEXT base zero; base is its loaded header.
    const uint8_t *cursor = reinterpret_cast<const uint8_t *>(target + 1);
    for (uint32_t i = 0; i < target->ncmds; ++i) {
        const auto *command = reinterpret_cast<const load_command *>(cursor);
        if (command->cmd == LC_SEGMENT_64 && command->cmdsize >= sizeof(segment_command_64)) {
            const auto *segment = reinterpret_cast<const segment_command_64 *>(command);
            if (rva >= segment->vmaddr && rva - segment->vmaddr <= segment->vmsize &&
                size <= segment->vmsize - (rva - segment->vmaddr) &&
                (segment->initprot & protection) == protection)
                return Accessible(base + rva, size, protection);
        }
        cursor += command->cmdsize;
    }
    return false;
}

void Log(NSString *message) {
    NSString *line = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], message];
    NSLog(@"[IrisCompanion] %@", message);
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    int descriptor = open(logPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND, 0600);
    if (descriptor < 0) return;
    const char *cursor = static_cast<const char *>(data.bytes);
    size_t remaining = data.length;
    while (remaining) {
        ssize_t written = write(descriptor, cursor, remaining);
        if (written < 0 && errno == EINTR) continue;
        if (written <= 0) break;
        cursor += written;
        remaining -= static_cast<size_t>(written);
    }
    close(descriptor);
}

void Report(NSString *phase) {
    NSMutableArray *rows = [NSMutableArray arrayWithCapacity:kHookCount];
    for (size_t i = 0; i < kHookCount; ++i)
        [rows addObject:@{@"site": @(kHooks[i].site), @"class": @(kHooks[i].className),
            @"selector": @(kHooks[i].selector), @"outcome": outcomes[i]}];
    NSBundle *bundle = [NSBundle mainBundle];
    NSMutableDictionary *report = [@{
        @"report_schema": @5,
        @"build_profile": kStateOnlyBuild ? @"state-only" : @"configurable",
        @"session_id": sessionID ?: @"not started",
        @"runtime_config_path": runtimeConfigPath ?: @"not started",
        @"runtime_config_present": @(runtimeConfigPresent),
        @"runtime_config_loaded": @(runtimeConfigLoaded),
        @"phase": phase, @"experimental": @YES, @"device_behavior_verified": @NO,
        @"source_sha256": @(kSHA256), @"resolved_hook_rows": @(kHookCount),
        @"unresolved_hook_rows": @(kUnresolvedHooks), @"unresolved_name_values": @(kUnresolvedNames),
        @"hooks_installed_by_companion": @(installed.size()),
        @"local_state_override_enabled": @(forceState),
        @"recovered_hooks_enabled": @(installHooks),
        @"fatal_alert_observer": alertObserverOutcome,
        @"native_login_patch_enabled": @(patchNativeLogin),
        @"native_login_patch": @{
            @"installed": @(loginPatch.installed()), @"outcome": @(loginPatch.outcome()),
            @"mach_error": @(loginPatch.error()),
            @"mach_error_text": @(mach_error_string(loginPatch.error())),
            @"instruction_rva": @(iris_login_patch::kInstructionRVA),
            @"on_disk_iris_modified": @NO
        },
        @"iris_auth_block_enabled": @(blockAuthRequests.load(std::memory_order_acquire)),
        @"iris_auth_blocker": networkBlockerOutcome,
        @"iris_auth_blocked_host": @(iris_network_policy::kAuthHost),
        @"iris_auth_factory_hooks": @(factoryHooks.size()),
        @"iris_auth_tasks_cancelled": @(blockedAuthTasks.load(std::memory_order_relaxed)),
        @"iris_auth_block_events": blockedRequests ?: @[],
        @"state_samples": stateHistory ?: @[], @"fatal_alerts": fatalAlerts ?: @[],
        @"hook_rows": rows,
        @"host_version": [bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"unknown",
        @"host_build": [bundle objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"unknown",
        @"os_version": [NSProcessInfo processInfo].operatingSystemVersionString,
        @"hook_outcomes": outcomes ?: @[], @"timestamp": @([[NSDate date] timeIntervalSince1970])
    } mutableCopy];
    if (target) report[@"image_base"] = [NSString stringWithFormat:@"0x%llx", (unsigned long long)base];
    if (target && Address(iris_login_patch::kInstructionRVA, 4, VM_PROT_READ)) {
        const auto *instruction = reinterpret_cast<const uint8_t *>(base + iris_login_patch::kInstructionRVA);
        report[@"native_login_instruction_hex"] = [NSString stringWithFormat:@"%02x%02x%02x%02x",
            instruction[0], instruction[1], instruction[2], instruction[3]];
    }
    NSData *data = [NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingPrettyPrinted error:nullptr];
    [data writeToFile:reportPath options:NSDataWritingAtomic error:nullptr];
    NSString *summary = [NSString stringWithFormat:@"%@: %lu hooks installed, %zu unresolved rows",
        phase, (unsigned long)installed.size(), kUnresolvedHooks];
    if (![lastSummary isEqualToString:summary]) { lastSummary = summary; Log(summary); }
}

NSArray<NSDictionary *> *ImageStackFrames() {
    NSMutableArray *frames = [NSMutableArray array];
    for (NSNumber *address in [NSThread callStackReturnAddresses]) {
        if (frames.count == 64) break;
        Dl_info info{};
        uintptr_t pc = address.unsignedLongLongValue;
        if (dladdr(reinterpret_cast<void *>(pc), &info) && info.dli_fbase && info.dli_fname)
            [frames addObject:@{@"module": [@(info.dli_fname) lastPathComponent],
                @"image_offset": [NSString stringWithFormat:@"0x%llx",
                    (unsigned long long)(pc - reinterpret_cast<uintptr_t>(info.dli_fbase))]}];
    }
    return frames;
}

bool IsBlockedAuthURL(NSURL *url) {
    NSString *host = url.host.lowercaseString;
    while ([host hasSuffix:@"."]) host = [host substringToIndex:host.length - 1];
    return [host isEqualToString:@(iris_network_policy::kAuthHost)];
}

void CancelAuthTask(NSURLSessionDataTask *task, NSURL *requestedURL) {
    if (!task || !blockAuthRequests.load(std::memory_order_acquire) || !IsBlockedAuthURL(requestedURL)) return;
    @synchronized (task) {
        if (objc_getAssociatedObject(task, &cancelledTaskMarker)) return;
        objc_setAssociatedObject(task, &cancelledTaskMarker, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    // Foundation creates these tasks suspended. Cancel before the caller can resume.
    bool wasSuspended = task.state == NSURLSessionTaskStateSuspended;
    uint64_t ordinal = blockedAuthTasks.fetch_add(1, std::memory_order_relaxed) + 1;
    NSDictionary *event = @{@"ordinal": @(ordinal), @"timestamp": @([[NSDate date] timeIntervalSince1970]),
        @"suspended_before_cancel": @(wasSuspended), @"task_id": @(task.taskIdentifier),
        @"request_frames": ImageStackFrames()};
    auto record = ^{
        [blockedRequests addObject:event];
        if (blockedRequests.count > 32) [blockedRequests removeObjectAtIndex:0];
        Log([NSString stringWithFormat:@"Iris auth task cancelled before returning to caller; suspended=%@, ordinal=%@.",
            event[@"suspended_before_cancel"], event[@"ordinal"]]);
        Report(@"Iris auth request blocked; login behavior unverified");
    };
    if ([NSThread isMainThread]) record();
    else dispatch_async(dispatch_get_main_queue(), record);
    [task cancel];
}

void InstallNetworkBlocker() {
    if (!blockAuthRequests.load(std::memory_order_acquire)) {
        networkBlockerOutcome = @"disabled"; return;
    }
    // Materialize the shared session's concrete class without issuing a request.
    (void)[NSURLSession sharedSession];
    unsigned classCount = 0;
    Class *classes = objc_copyClassList(&classCount);
    for (unsigned i = 0; i < classCount; ++i) {
        Class cls = classes[i], parent = cls;
        while (parent && parent != [NSURLSession class]) parent = class_getSuperclass(parent);
        if (!parent) continue;
        unsigned methodCount = 0;
        Method *methods = class_copyMethodList(cls, &methodCount);
        for (unsigned j = 0; j < methodCount; ++j) {
            Method method = methods[j];
            SEL selector = method_getName(method);
            bool selected = false;
            for (const char *name : iris_network_policy::kFactories)
                if (selector == sel_registerName(name)) { selected = true; break; }
            if (!selected) continue;
            bool seen = false;
            for (const auto &hook : factoryHooks)
                if (hook.cls == cls && hook.selector == selector) { seen = true; break; }
            if (seen) continue;
            unsigned argumentCount = method_getNumberOfArguments(method);
            if (argumentCount != 3 && argumentCount != 4) continue;
            char *returnType = method_copyReturnType(method);
            bool valid = returnType && returnType[0] == '@';
            free(returnType);
            for (unsigned k = 2; valid && k < argumentCount; ++k) {
                char *type = method_copyArgumentType(method, k);
                valid = type && type[0] == '@';
                if (k == 3) valid = valid && type[1] == '?';
                free(type);
            }
            if (!valid) continue;
            IMP original = method_getImplementation(method);
            if (!original) continue;
            bool requestArgument = std::strstr(sel_getName(selector), "WithRequest:") != nullptr;
            IMP replacement = nullptr;
            if (argumentCount == 4) {
                using Completion = void (^)(NSData *, NSURLResponse *, NSError *);
                using Factory = NSURLSessionDataTask *(*)(id, SEL, id, Completion);
                Factory call = reinterpret_cast<Factory>(original);
                replacement = imp_implementationWithBlock(^NSURLSessionDataTask *(id self, id argument, Completion completion) {
                    NSURL *url = requestArgument ? [(NSURLRequest *)argument URL] : (NSURL *)argument;
                    NSURLSessionDataTask *task = call(self, selector, argument, completion);
                    CancelAuthTask(task, url);
                    return task;
                });
            } else {
                using Factory = NSURLSessionDataTask *(*)(id, SEL, id);
                Factory call = reinterpret_cast<Factory>(original);
                replacement = imp_implementationWithBlock(^NSURLSessionDataTask *(id self, id argument) {
                    NSURL *url = requestArgument ? [(NSURLRequest *)argument URL] : (NSURL *)argument;
                    NSURLSessionDataTask *task = call(self, selector, argument);
                    CancelAuthTask(task, url);
                    return task;
                });
            }
            if (!replacement) continue;
            // Only direct method owners are wrapped. Captured originals preserve super-call chains.
            IMP previous = method_setImplementation(method, replacement);
            if (previous != original) {
                if (method_getImplementation(method) == replacement) method_setImplementation(method, previous);
                // This wrapper was briefly visible; retain it for potential in-flight calls.
                continue;
            }
            factoryHooks.push_back({cls, selector, original, replacement});
        }
        free(methods);
    }
    free(classes);
    networkBlockerOutcome = factoryHooks.empty() ? @"factory unavailable; requests not blocked" :
        @"installed; cancels exact-host NSURLSession data tasks";
}

void RecordFatalEvent(NSDictionary *event) {
    [fatalAlerts addObject:event];
    Log([NSString stringWithFormat:@"Observed Iris fatal alert: code=%@, state=%@; dialog unchanged.",
        event[@"code"], event[@"state"]]);
    Report(stopped ? @"stopped; fatal alert observed" : @"Iris fatal alert observed; cause unresolved");
}

NSDictionary *StateSnapshot() {
    if (!Address(kStatus, 4, VM_PROT_READ) || !Address(kExpiration, 8, VM_PROT_READ))
        return @{@"readable": @NO};
    // These are two independent atomic samples, not an atomic state pair.
    return @{@"readable": @YES,
        @"status": @(__atomic_load_n(reinterpret_cast<uint32_t *>(base + kStatus), __ATOMIC_ACQUIRE)),
        @"raw_expiration": [NSString stringWithFormat:@"0x%016llx", (unsigned long long)
            __atomic_load_n(reinterpret_cast<uint64_t *>(base + kExpiration), __ATOMIC_ACQUIRE)]};
}

bool SampleState() {
    NSDictionary *sample = StateSnapshot();
    if ([sample isEqual:lastObservedState]) return false;
    lastObservedState = sample;
    [stateHistory addObject:@{@"before_override": sample,
        @"timestamp": @([[NSDate date] timeIntervalSince1970])}];
    if (stateHistory.count > 32) [stateHistory removeObjectAtIndex:0];
    Log([NSString stringWithFormat:@"State sampled before override: %@", sample]);
    return true;
}

id ObservedAlertFactory(id self, SEL selector, NSString *title, NSString *message, NSInteger style) {
    AlertFactory original = originalAlertFactory.load(std::memory_order_acquire);
    if ([title isEqualToString:@"Iris Fatal Error"] &&
        fatalCaptureCount.fetch_add(1, std::memory_order_relaxed) < 8) {
        // Store only a numeric error code, never arbitrary dialog text.
        NSNumber *code = nil;
        NSRange marker = [message rangeOfString:@"Code: " options:NSBackwardsSearch];
        if (message && marker.location != NSNotFound) {
            NSString *suffix = [message substringFromIndex:NSMaxRange(marker)];
            NSScanner *scanner = [NSScanner scannerWithString:suffix];
            long long value = 0;
            if ([scanner scanLongLong:&value] && scanner.isAtEnd) code = @(value);
        }
        NSDictionary *event = @{@"code": code ?: [NSNull null], @"state": StateSnapshot(),
            @"timestamp": @([[NSDate date] timeIntervalSince1970]),
            @"main_thread": @([NSThread isMainThread]), @"frames": ImageStackFrames()};
        // Persist a main-thread event before returning the dialog to its caller.
        if ([NSThread isMainThread]) RecordFatalEvent(event);
        else dispatch_async(dispatch_get_main_queue(), ^{ RecordFatalEvent(event); });
    }
    return original ? original(self, selector, title, message, style) : nil;
}

void InstallAlertObserver() {
    if (!observeFatalAlerts) { alertObserverOutcome = @"disabled"; return; }
    Class cls = objc_lookUpClass("UIAlertController");
    SEL selector = sel_registerName("alertControllerWithTitle:message:preferredStyle:");
    Method method = cls ? class_getClassMethod(cls, selector) : nullptr;
    if (!method || method_getNumberOfArguments(method) != 5) {
        alertObserverOutcome = @"factory unavailable"; return;
    }
    alertMetaclass = object_getClass(cls);
    IMP current = method_getImplementation(method);
    originalAlertFactory.store(reinterpret_cast<AlertFactory>(current), std::memory_order_release);
    IMP previous = class_replaceMethod(alertMetaclass, selector,
        reinterpret_cast<IMP>(ObservedAlertFactory), method_getTypeEncoding(method));
    if (previous) originalAlertFactory.store(reinterpret_cast<AlertFactory>(previous), std::memory_order_release);
    alertObserverOutcome = @"installed; forwards unchanged";
}

bool VerifyTarget() {
    if (!UUIDMatches(reinterpret_cast<const mach_header *>(target))) return false;
    // Reject any image without the measured zero-based layout.
    const uint8_t *cursor = reinterpret_cast<const uint8_t *>(target + 1);
    bool textFound = false;
    for (uint32_t i = 0; i < target->ncmds; ++i) {
        const auto *command = reinterpret_cast<const load_command *>(cursor);
        if (command->cmd == LC_SEGMENT_64 && command->cmdsize >= sizeof(segment_command_64)) {
            const auto *segment = reinterpret_cast<const segment_command_64 *>(command);
            if (std::strncmp(segment->segname, "__TEXT", 16) == 0)
                textFound = segment->vmaddr == 0 && segment->fileoff == 0;
        }
        cursor += command->cmdsize;
    }
    if (!textFound || !Address(kStatus, 4, VM_PROT_READ | VM_PROT_WRITE) ||
        !Address(kExpiration, 8, VM_PROT_READ | VM_PROT_WRITE)) return false;
    for (const auto &check : kChecks)
        if (!Address(check.rva, 16, VM_PROT_READ | VM_PROT_EXECUTE) ||
            std::memcmp(reinterpret_cast<void *>(base + check.rva), check.bytes, 16)) return false;
    for (const auto &hook : kHooks)
        if (!Address(hook.replacement, 16, VM_PROT_READ | VM_PROT_EXECUTE) ||
            !Address(hook.slot, sizeof(IMP), VM_PROT_READ | VM_PROT_WRITE) ||
            std::memcmp(reinterpret_cast<void *>(base + hook.replacement), hook.bytes, 16)) return false;
    return true;
}

void ApplyState() {
    if (!forceState) return;
    if (!Address(kStatus, 4, VM_PROT_READ | VM_PROT_WRITE) ||
        !Address(kExpiration, 8, VM_PROT_READ | VM_PROT_WRITE)) return;
    auto *status = reinterpret_cast<uint32_t *>(base + kStatus);
    auto *expiration = reinterpret_cast<uint64_t *>(base + kExpiration);
    if (!stateSaved) {
        savedStatus = __atomic_load_n(status, __ATOMIC_ACQUIRE);
        savedExpiration = __atomic_load_n(expiration, __ATOMIC_ACQUIRE);
        stateSaved = true;
        Log(@"Applying experimental status=1 and raw expiration=INT64_MAX; this is local state, not server authentication.");
    }
    __atomic_store_n(expiration, kForcedExpiration, __ATOMIC_RELEASE);
    __atomic_store_n(status, kForcedStatus, __ATOMIC_RELEASE);
}

NSString *Install(const Hook &hook) {
    Class cls = objc_lookUpClass(hook.className);
    if (!cls) return @"class absent";
    SEL selector = sel_registerName(hook.selector);
    Method instance = class_getInstanceMethod(cls, selector);
    Method classMethod = class_getClassMethod(cls, selector);
    if (instance && classMethod) return @"ambiguous instance/class method; skipped";
    Method method = instance ?: classMethod;
    if (!method) return @"selector absent";
    Class destination = instance ? cls : object_getClass(cls);
    IMP replacement = reinterpret_cast<IMP>(base + hook.replacement);
    IMP current = method_getImplementation(method);
    auto *slot = reinterpret_cast<uintptr_t *>(base + hook.slot);
    uintptr_t existing = __atomic_load_n(slot, __ATOMIC_ACQUIRE);
    if (current == replacement) return existing ? @"already installed" : @"replacement present without original; skipped";
    if (existing) return @"original slot occupied; skipped";
    const char *encoding = method_getTypeEncoding(method);
    unsigned argumentCount = 2;
    for (const char *p = hook.selector; *p; ++p) if (*p == ':') ++argumentCount;
    if (!encoding || method_getNumberOfArguments(method) != argumentCount || !current)
        return @"invalid runtime method encoding; skipped";
    uintptr_t expected = 0;
    if (!__atomic_compare_exchange_n(slot, &expected, reinterpret_cast<uintptr_t>(current), false,
                                     __ATOMIC_RELEASE, __ATOMIC_RELAXED)) return @"original slot raced; skipped";
    // class_replaceMethod adds an override for inherited methods, preserving the superclass.
    IMP previous = class_replaceMethod(destination, selector, replacement, encoding);
    if (previous && previous != current) {
        __atomic_store_n(slot, reinterpret_cast<uintptr_t>(previous), __ATOMIC_RELEASE);
        current = previous;
    }
    installed.push_back({destination, selector, current, replacement, base + hook.slot});
    return @"installed";
}

void Stop() {
    if (stopped) return;
    stopped = true;
    blockAuthRequests.store(false, std::memory_order_release);
    if (timer) { dispatch_source_cancel(timer); timer = nil; }
    loginPatch.Restore();
    for (auto it = factoryHooks.rbegin(); it != factoryHooks.rend(); ++it) {
        Method method = class_getInstanceMethod(it->cls, it->selector);
        if (method && method_getImplementation(method) == it->replacement)
            method_setImplementation(method, it->original);
        // Keep wrapper blocks alive for calls already in flight.
    }
    if (!factoryHooks.empty()) networkBlockerOutcome = @"stopped; owned factories restored";
    if (alertMetaclass) {
        SEL selector = sel_registerName("alertControllerWithTitle:message:preferredStyle:");
        Method method = class_getInstanceMethod(alertMetaclass, selector);
        if (method && method_getImplementation(method) == reinterpret_cast<IMP>(ObservedAlertFactory)) {
            class_replaceMethod(alertMetaclass, selector,
                reinterpret_cast<IMP>(originalAlertFactory.load(std::memory_order_acquire)),
                method_getTypeEncoding(method));
            alertObserverOutcome = @"restored";
        } else alertObserverOutcome = @"foreign replacement preserved";
    }
    for (auto it = installed.rbegin(); it != installed.rend(); ++it) {
        Method method = class_getInstanceMethod(it->cls, it->selector);
        if (method && method_getImplementation(method) == it->replacement)
            class_replaceMethod(it->cls, it->selector, it->original, method_getTypeEncoding(method));
        // Keep original slots valid for calls already in flight.
    }
    if (stateSaved && Address(kStatus, 4, VM_PROT_READ | VM_PROT_WRITE) &&
        Address(kExpiration, 8, VM_PROT_READ | VM_PROT_WRITE)) {
        uint32_t status = kForcedStatus;
        uint64_t expiration = kForcedExpiration;
        __atomic_compare_exchange_n(reinterpret_cast<uint32_t *>(base + kStatus), &status, savedStatus,
                                    false, __ATOMIC_RELEASE, __ATOMIC_RELAXED);
        __atomic_compare_exchange_n(reinterpret_cast<uint64_t *>(base + kExpiration), &expiration, savedExpiration,
                                    false, __ATOMIC_RELEASE, __ATOMIC_RELAXED);
    }
    Report(@"stopped; relaunch to restart");
}

void Tick() {
    if (stopped || rejected) return;
    if ([[NSFileManager defaultManager] fileExistsAtPath:disablePath]) { Stop(); return; }
    if (!target) {
        const mach_header *found = candidate.load(std::memory_order_acquire);
        if (!found) return;
        Dl_info info{};
        if (!dladdr(found, &info) || !info.dli_fname) return;
        targetPin = dlopen(info.dli_fname, RTLD_NOW | RTLD_NOLOAD);
        if (!targetPin) return;
        target = reinterpret_cast<const mach_header_64 *>(found);
        base = reinterpret_cast<uintptr_t>(found);
        if (!VerifyTarget()) {
            rejected = true;
            Log(@"Target rejected: layout, code fingerprint, or writable state mismatch. No modifications applied.");
            Report(@"target rejected");
            return;
        }
        Log(@"Matched target UUID and measured code fingerprints.");
        InstallAlertObserver();
        if (patchNativeLogin) {
            loginPatch.Install(base);
            Log([NSString stringWithFormat:@"Native login patch: %s; Mach result %d (%s).",
                loginPatch.outcome(), loginPatch.error(), mach_error_string(loginPatch.error())]);
        }
    }
    if (networkScanNeeded.exchange(false, std::memory_order_acq_rel)) InstallNetworkBlocker();
    bool stateChanged = SampleState();
    ApplyState();
    bool changed = false;
    if (installHooks) for (size_t index = 0; index < kHookCount; ++index) {
        // Installed rows cannot be reinstalled over a third-party replacement.
        if ([outcomes[index] isEqualToString:@"installed"] || [outcomes[index] isEqualToString:@"already installed"])
            continue;
        NSString *outcome = Install(kHooks[index]);
        if (![outcomes[index] isEqualToString:outcome]) {
            outcomes[index] = outcome;
            changed = true;
        }
    }
    if (changed || stateChanged || !lastSummary || [lastSummary hasPrefix:@"waiting"])
        Report(@"experimental override active; target behavior unverified");
}

void Start() {
    if (started) return;
    started = true;
    sessionID = [NSUUID UUID].UUIDString;
    NSString *home = NSHomeDirectory();
#ifdef IRIS_COMPANION_TESTING
    if (const char *testRoot = getenv("IRIS_COMPANION_TEST_ROOT")) home = @(testRoot);
#endif
    rootDirectory = [home stringByAppendingPathComponent:@"Documents"];
    NSString *cache = [home stringByAppendingPathComponent:@"Library/Caches"];
    for (NSString *directory in @[rootDirectory, cache])
        [[NSFileManager defaultManager] createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:nullptr];
    reportPath = [cache stringByAppendingPathComponent:@"IrisCompanion-report.json"];
    logPath = [cache stringByAppendingPathComponent:@"IrisCompanion.log"];
    disablePath = [rootDirectory stringByAppendingPathComponent:@"IrisCompanion.disable"];
    outcomes = [NSMutableArray arrayWithCapacity:kHookCount];
    stateHistory = [NSMutableArray array];
    fatalAlerts = [NSMutableArray array];
    blockedRequests = [NSMutableArray array];
    for (size_t i = 0; i < kHookCount; ++i) [outcomes addObject:@"pending"];
    runtimeConfigPath = [rootDirectory stringByAppendingPathComponent:@"IrisCompanion.json"];
    runtimeConfigPresent = [[NSFileManager defaultManager] fileExistsAtPath:runtimeConfigPath];
    NSData *data = [NSData dataWithContentsOfFile:runtimeConfigPath];
    if (runtimeConfigPresent && !data) { Log(@"Runtime configuration unreadable; disabled."); Stop(); return; }
    NSDictionary *config = @{};
    if (data) {
        id object = [NSJSONSerialization JSONObjectWithData:data options:0 error:nullptr];
        if (![object isKindOfClass:[NSDictionary class]]) { Log(@"Invalid runtime configuration; disabled."); Stop(); return; }
        config = object;
        for (NSString *key in @[@"enabled", @"forceLocalState", @"installRecoveredHooks", @"observeFatalAlerts", @"blockIrisAuthRequests", @"patchNativeLogin"])
            if (config[key] && ![config[key] isKindOfClass:[NSNumber class]]) {
                Log(@"Invalid runtime boolean; disabled."); Stop(); return;
            }
        runtimeConfigLoaded = true;
    }
    forceState = config[@"forceLocalState"] ? [config[@"forceLocalState"] boolValue] : true;
    installHooks = config[@"installRecoveredHooks"] ? [config[@"installRecoveredHooks"] boolValue] : true;
    observeFatalAlerts = config[@"observeFatalAlerts"] ? [config[@"observeFatalAlerts"] boolValue] : true;
    patchNativeLogin = config[@"patchNativeLogin"] ? [config[@"patchNativeLogin"] boolValue] : true;
#ifdef IRIS_COMPANION_TESTING
    // Runtime remapping has a separate signed-page fixture; this host uses a different image layout.
    patchNativeLogin = false;
#endif
    blockAuthRequests.store(config[@"blockIrisAuthRequests"] ? [config[@"blockIrisAuthRequests"] boolValue] : true,
                            std::memory_order_release);
    if (kStateOnlyBuild) {
        forceState = true;
        installHooks = false;
        observeFatalAlerts = true;
        patchNativeLogin = false;
    }
    if (!installHooks)
        for (size_t i = 0; i < kHookCount; ++i)
            outcomes[i] = kStateOnlyBuild ? @"disabled by state-only build" : @"disabled by configuration";
    Log([NSString stringWithFormat:@"Session %@; profile=%@; runtime configuration %@; recovered hooks %@.",
        sessionID, kStateOnlyBuild ? @"state-only" : @"configurable",
        runtimeConfigLoaded ? @"loaded" : @"absent; defaults used", installHooks ? @"enabled" : @"disabled"]);
    if ((config[@"enabled"] && ![config[@"enabled"] boolValue]) ||
        [[NSFileManager defaultManager] fileExistsAtPath:disablePath]) { Stop(); return; }
    // Only the preference with recovered corresponding hooks is accepted here.
    id preferences = config[@"preferences"];
    if ([preferences isKindOfClass:[NSDictionary class]] &&
        [preferences[@"iris_disable_ads_enabled"] isKindOfClass:[NSNumber class]])
        [[NSUserDefaults standardUserDefaults] setBool:[preferences[@"iris_disable_ads_enabled"] boolValue]
                                               forKey:@"iris_disable_ads_enabled"];
    _dyld_register_func_for_add_image(ImageAdded);
    Report(@"waiting for matching Iris image");
    Tick();
#ifndef IRIS_COMPANION_TESTING
    if (!stopped && !rejected) {
        timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), NSEC_PER_SEC, NSEC_PER_SEC / 10);
        dispatch_source_set_event_handler(timer, ^{ @autoreleasepool { Tick(); } });
        dispatch_resume(timer);
    }
#endif
}
} // namespace

extern "C" __attribute__((visibility("default"))) void IrisCompanionStop() {
    if ([NSThread isMainThread]) Stop();
    else dispatch_async(dispatch_get_main_queue(), ^{ Stop(); });
}

#ifdef IRIS_COMPANION_TESTING
extern "C" __attribute__((visibility("default"))) void IrisCompanionTestStart() { Start(); }
extern "C" __attribute__((visibility("default"))) void IrisCompanionTestTick() { Tick(); }
extern "C" __attribute__((visibility("default"))) bool IrisCompanionTestBlockedURL(const char *url) {
    return url && IsBlockedAuthURL([NSURL URLWithString:@(url)]);
}
#else
__attribute__((constructor)) static void Bootstrap() {
    dispatch_async(dispatch_get_main_queue(), ^{ @autoreleasepool { Start(); } });
}
#endif
