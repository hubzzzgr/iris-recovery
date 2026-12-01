# Iris companion (experimental)

An ARM64 iOS 15+ companion **loaded alongside the original `iris.dylib`**.
It attempts to remove local account gating using the measured status and raw
expiration globals, then installs recovered Iris replacement functions through
the Objective-C runtime. It does not replace Iris or reproduce its features.

**This is an experiment, not a verified complete login bypass.** Source recovery
provided 61 complete hook pairs out of 250 direct wrapper sites. The other 189
rows require 275 unresolved class/selector values and are not installed. Neither
the real startup sequence nor Snapchat compatibility was established. A successful
compile or desktop smoke check does not establish iOS feature access.

## Exact target

### Native login patch contained in the companion

Keep the original `iris.dylib` unchanged. Replace only `IrisCompanion.dylib`
with the newly built companion and re-sign the complete app as usual.
The earlier file-patching recipe is retained for analysis only; it is not
part of the build or installation procedure.

The primary companion defaults `patchNativeLogin` to true. After target
validation, it compares the complete original RX page at RVA `0x28000` and
attempts to map an immutable, signed page embedded in the companion over
that page in memory. Only instruction RVA `0x2a55c` differs:
`4b ee ff 97` (`bl #0x25e88`) becomes `1f 20 03 d5` (`nop`).
The existing register restore/prologue and continuation slot `0x58a310`
remain intact. No file is opened for patching and no executable memory is
made writable. Both original and modified pages are compiled into the
companion before code signing. Their measured hashes and source identity
are in `config/runtime-login-patch.json`; the instruction recipe remains in
`config/login-pass-through.json`.

The runtime verifies 16 KiB page size, alignment, RX permissions and original
page contents. It suspends other threads during compare/remap and balances
suspension counts on every return path. Stop restores the signed original
page only if the current page still matches the companion's replacement.
The state-only diagnostic build disables this patch to preserve isolation.
Set `patchNativeLogin: false` in the configurable build to opt out.

The report adds `native_login_patch` (installed, outcome, Mach error),
`native_login_instruction_hex` and `native_login_patch_enabled`.
`source_sha256` remains the configured source identity, not a hash of live
memory. Successful installation should show `installed: true` and
`native_login_instruction_hex: "1f2003d5"`; after successful Stop it should
show `installed: false` and `"4beeff97"`. A remap denial is reported and no
unsigned-code or writable-text fallback is attempted.

This is an experimental use of signed-page remapping. Availability of
`mach_vm_remap` does not establish that the target iOS kernel will permit
this mapping, that Iris integrity checks accept it, or that login succeeds.
The macOS fixture checks remapping and rollback; the ARM64 emulator checks
the wrapper continuation with a synthetic pointer. Device verification is
still required. Load the companion before attempting login; an already
running callback or previously queued fatal dialog is not cancelled.

From the companion directory on an Apple Silicon Mac with Xcode:

```sh
python3 scripts/prepare-runtime-login-patch.py --check
bash scripts/build-ios.sh
bash scripts/smoke-macos.sh
```

Output: `build/IrisCompanion.dylib`. The original Iris file is not needed
on the build runner because the two verified page assets are included.
To reproduce those assets from the exact original without changing it:

```sh
python3 scripts/prepare-runtime-login-patch.py --input ../iris.dylib --check
```

API reference: [Apple mach_vm_remap](https://developer.apple.com/documentation/kernel/1402218-mach_vm_remap).

- Original SHA-256: `af6f1745d4499da643b7726171852541e3ff75c951ad62f594bf880055026a76`
- Original Mach-O UUID: `A941E5EF-4E18-3EB4-BDA9-C674E163432A`
- Thin ARM64, image base zero, minimum iOS 15.0.
- Build-specific values, recovered pairs, original code bytes, and unresolved
  identifiers are centralized in `config/target.json`.
- Runtime matching uses UUID, zero-based segment layout, original code
  fingerprints, and mapped page permissions. Re-signing changes the file digest,
  so the runtime does not compare the entire on-disk SHA-256.

The exact addresses are measured **RVAs**, never fixed runtime VAs. The companion
adds the loaded image base and checks access before each state update.

## Attempted behavior

The current revision also blocks the exact observed auth host
`authapi.eintim.dev` by default. It wraps the four `NSURLSession` data-task
factories accepting a URL/request, with or without a completion handler, and
cancels matching tasks immediately after creation while they are suspended.
URL paths, query values, headers and bodies are neither inspected nor logged.
Other hosts use the original factories. `Sources/NetworkPolicy.h` centralizes
the host and covered selectors; the existing UUID/code validation must pass
before these wrappers are installed. New loaded images trigger another scan
for directly implemented factory methods on NSURLSession subclasses.

Blocked tasks retain Foundation's real cancellation behavior, including its
original completion/delegate callbacks with `NSURLErrorCancelled`. This stops
the observed HTTP transport; it does not establish an authenticated Iris
session or prove that Iris accepts cancellation. Code: 1 and Snapchat login
remain device-unverified for this revision. Raw sockets, other networking APIs,
upload/download factories, redirects from an initially unrelated host and tasks
already running before installation are outside this blocker's coverage. It
is not a system firewall or a claim that every possible Iris transport is blocked.

Reports include the blocker installation status, exact host, cancelled-task
count, whether each task was suspended, and module-relative request stacks.
These stacks are captured before the asynchronous network boundary, so the
device inspector does not need to expose them. Records are capped at 32.
`blockIrisAuthRequests: false` restores pass-through behavior at the next launch.
The existing disable/stop controls turn the policy off and restore owned
factory implementations; foreign replacements are preserved. Wrapper blocks
remain allocated for in-flight calls. Already-cancelled tasks stay cancelled.

The native smoke uses a loopback-only HTTP server and a test-only blocked host.
It checks zero target TCP connections for all four factories, normal cancellation
callbacks, unrelated-host delivery, opt-out, bad-target rejection and rollback.
No smoke request is sent to Iris or Snapchat. API behavior references:
[task lifecycle](https://developer.apple.com/documentation/foundation/urlsessiontask),
[cancellation](https://developer.apple.com/documentation/foundation/urlsessiontask/cancel()).

1. Wait for the matching loaded image and pin its lifetime.
2. Validate its UUID, segments, predicate/replacement bytes, and writable slots.
3. Save the current status/expiration. Once per second, release-store status `1`
   and raw expiration `INT64_MAX`. These inputs passed earlier synthetic predicate
   fixtures; their complete meaning on a device is unverified.
4. Resolve each known class/selector against the actual host. Use its runtime
   encoding and install Iris's corresponding original replacement. Preserve the
   prior IMP in the measured Iris original-function slot. Inherited methods get
   a subclass override. Missing/ambiguous methods and occupied slots are skipped.
5. Write diagnostics without tokens, passwords, Keychain data, or HTTP traffic.

The diagnostic revision observes the `UIAlertController` factory after target
validation. Only the exact title `Iris Fatal Error` triggers a capture. The
original factory receives all original arguments and its return value is
preserved; the error and its restart action are not suppressed. Up to eight
events record a numeric code, the two measured state values, and module-relative
stack offsets. No dialog message, account text, or symbol strings are stored.
The report also includes host/OS versions, named hook outcomes, and the last 32
changed state samples taken before the once-per-second override. State words
are sampled independently; changes between ticks can be missed. A main-queue
dispatch in Iris can hide the originating caller from the presentation stack.

The recovered pairs include ad configuration, Iris navigation integration,
status-bar appearance, alternate icons, and landing-page customizations. They
do **not** establish complete media/chat/location feature support. No unknown
class/selector names, response data, token contents, or string layouts are guessed.
Runtime text pages and the original file are not patched.

## Build

No Theos, substrate library, or third-party native dependencies are required.
Use macOS with Xcode's iPhoneOS SDK:

```sh
bash scripts/build-ios.sh
bash scripts/smoke-macos.sh  # Native Apple Silicon smoke, not an iOS device test
```

Output: `build/IrisCompanion.dylib` (ARM64, ad-hoc signed), SHA-256, exported
symbols, dependencies, and recorded Xcode/SDK/compiler versions. Actions pins
checkout v4.2.2 and upload-artifact v4.6.2 by immutable commit SHA. Xcode is the
runner's installed toolchain; the build records its exact version rather than
claiming a fixed SDK or bit-reproducible output.

The same build also produces `build/state-only/IrisCompanion.dylib`. This
dedicated control keeps local-state override and fatal observation enabled and
never installs recovered feature hooks, even when a runtime file requests them.
It preserves `enabled: false`, the disable-file control, target validation and
rollback. Replace the existing companion with this variant for the isolation
test; keep the original matching `iris.dylib`. No runtime JSON edit is needed.
The report must identify `build_profile: "state-only"`,
`recovered_hooks_enabled: false` and `hooks_installed_by_companion: 0`.
This control does not remove hooks installed by Iris itself or fix the fatal
condition. Each variant has separate SHA-256, architecture/signature checks,
export and dependency records. The native fixture tests the locked profile
against a runtime configuration that requests the opposite behavior.

The macOS smoke harness builds a separate fixture dylib, derives its UUID/RVAs
from that artifact, and exercises the same companion implementation. It checks
state writes, inherited instance/class hooks, original IMP calls, repeated ticks,
rollback, preservation of third-party changes, and rejection of bad fingerprints.

## Add to a sideloadable IPA

1. Keep the original matching `iris.dylib` and its dependencies in the app.
2. Add `IrisCompanion.dylib` through the IPA patcher's **inject dylib** operation.
   Merely copying a file into the bundle does not load it. A typical placement
   is `Payload/<App>.app/Frameworks/IrisCompanion.dylib` with a corresponding
   `LC_LOAD_DYLIB` path of `@executable_path/Frameworks/IrisCompanion.dylib`.
3. Re-sign the complete patched app with your sideloading tool. The build's ad-hoc
   signature is not a device provisioning signature. The final IPA and device
   installation are not performed by this repository.
4. Launch and inspect `Library/Caches/IrisCompanion-report.json` in the app sandbox.
   Also collect `Library/Caches/IrisCompanion.log` and the actual Snapchat/iOS
   version. The report distinguishes installed, absent, ambiguous, and occupied
   hooks and explicitly retains the unresolved counts.

## Controls and rollback

Optional `Documents/IrisCompanion.json` in the host app's sandbox:

```json
{
  "enabled": true,
  "forceLocalState": true,
  "installRecoveredHooks": true,
  "observeFatalAlerts": true,
  "blockIrisAuthRequests": true,
  "preferences": { "iris_disable_ads_enabled": true }
}
```

Without that file the experiment enables local state override and recovered
hooks, while preserving existing feature preferences. Only the documented ad
preference is accepted from `preferences`; the example enables it explicitly.
That preference persists in the host's defaults and can be set back to false.

### Diagnosing the Snapchat-login fatal alert

Use `config/diagnostics/state-only.json` as `Documents/IrisCompanion.json` and
fully quit/relaunch the app before retrying. This keeps the current local-state
override and skips companion-installed Iris feature hooks. It works as an
isolation control with the earlier companion too; alert capture requires this
source revision to be rebuilt. It does not disable hooks installed by Iris itself.

If the failure disappears in that run, repeat with `state-and-hooks.json` to
check whether companion hook installation reproduces it. If it persists with
state-only, those recovered hooks are not required for the failure under that
test; incomplete Iris initialization, state transitions, original Iris hooks,
and host compatibility still require evidence. `observe-only.json` disables
both companion mutations while retaining the observer, though Iris's own login
gate may prevent reaching the same Snapchat screen. None of these controls is
a verified fix or an emulated successful Iris session. The preference defaults
are deliberately omitted so each run preserves existing feature settings.

After each run, save `Library/Caches/IrisCompanion-report.json` and
`Library/Caches/IrisCompanion.log` with a run label before relaunching. Reports
are replaced each process launch; the log appends. Include the exact Snapchat
version/build, iOS version, and whether the same login screen was reached.
Do not delete the app's database or create a guessed `key_value` schema based
only on the screenshot. SQLite's error number and Iris's dialog number have
not been shown to share an error domain.

Build and verify the diagnostic source on an Apple Silicon Mac:

```sh
cd companion
bash scripts/build-ios.sh
bash scripts/smoke-macos.sh
```

The extended smoke harness checks alert forwarding, numeric-only capture,
event limits, structured report output, and observer restoration in addition
to the existing state/hook checks. It does not test UIKit or Snapchat.

To disable immediately, create `Documents/IrisCompanion.disable`; the next tick
stops the timer and restores companion-owned IMPs and state values that still
equal its forced values. Alternatively call exported `IrisCompanionStop()`.
Original-function slots and the image pin are retained for in-flight calls.
This is best-effort rollback, not a safe dynamic-unload interface. Fully quit the
app and remove the companion load command/file to remove it completely. Remove
the disable file and relaunch to restart. `enabled: false` disables at next launch.

State polling can race Iris's own transitions between ticks. Original startup
side effects, protection lifecycle, remote authentication, full feature parity,
and successful access to Iris's settings remain unverified.

## Repository replacement

The requested content replacement preserves the prior history. The baseline
before this experiment is commit `73f73db751e67b53440c296eaecaaea50e39b867`.
Restore its tree in a new commit to recover the previous offline-rebuild project.

## Evidence provenance

The generation input was the supplied binary and saved
`analysis/companion-tables.json`, `IRIS-AUTH-STATE-FOLLOWUP.md`, and predicate
fixtures. The binary is not redistributed here. From the original workspace:

```sh
python3 companion/scripts/generate.py --export-evidence .
python3 companion/scripts/validate-state.py
```

The second command requires that workspace's pinned Capstone 5.0.6 and Unicorn
2.1.2 analysis dependencies; it is not a build dependency or a device login test.
