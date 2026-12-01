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

### Native login-wrapper pass-through patch

The device request stack now identifies Iris's native register-save wrapper at
RVA `0x2a4bc`, returning from its callback at `0x2a560`. Cancelling its Argos
task is followed by the same fatal alert, so the transport block alone does not
fix login. A separate exact-build **file patch to `iris.dylib`** skips the
wrapper's callback while preserving the existing original-function continuation.
Keep the companion already installed; replace the original Iris file in the
IPA with the generated patched Iris file, then re-sign the complete app.

The only changed instruction is at RVA/file offset `0x2a55c`:
`4b ee ff 97` (`bl #0x25e88`) becomes `1f 20 03 d5` (`nop`). The wrapper's
zero-initialized control flag then takes its existing restore/prologue path
and branches through the existing runtime slot at RVA `0x58a310`. No network
response, credential, success status or token is invented. The exact original
wrapper bytes and build identity are in `config/login-pass-through.json`.

Generate and verify from this companion directory, with the original binary
one directory above it:

```sh
python3 scripts/patch-login-pass-through.py --input ../iris.dylib --output build/login-pass-through/iris.dylib
python3 -m venv build/patch-venv
build/patch-venv/bin/python -m pip install --only-binary=:all: -r tests/requirements-login-patch.txt
build/patch-venv/bin/python scripts/verify-login-pass-through.py --input ../iris.dylib --output build/login-pass-through/verification.json
```

The generated file SHA-256 is
`fa2907e3df9a7ae5ad4bccfbaed4b29c6adf05b0d08f20adbc72be56b81cdcd9`
before app re-signing. The script refuses an unknown source build or in-place
modification. The original file is preserved. To roll back, restore that
original and re-sign, or generate a byte-exact restored file:

```sh
python3 scripts/patch-login-pass-through.py --undo --input build/login-pass-through/iris.dylib --output build/login-pass-through/iris-restored.dylib
```

Local checks passed: the original callback-entry control plus 16 patched
register/NZCV fixtures, byte-exact rollback, rejection of an altered input, and
all 252 companion fingerprints preserved. The fixture uses a **synthetic**
continuation pointer; the real runtime slot value and successful Snapchat login
remain device-unverified. The changed file requires re-signing. GitHub verifies
the measured wrapper fixture without redistributing the original Iris binary.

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
