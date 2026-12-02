# iOS port

This branch ports the existing FlClash application to iOS. It does not add product features.
The Flutter application and mihomo core remain shared with Android; only platform integration
is implemented separately where Apple requires it.

## Porting constraints

- Keep the existing Flutter screens, profile/configuration models, rule engine, proxy groups,
  connection/log views, backup/restore, and subscription workflows as the source of truth.
- Reuse the existing Go mihomo core. Do not fork or replace its configuration and RPC behavior.
- Implement VPN lifecycle and packet routing with Apple's NetworkExtension
  (`NEPacketTunnelProvider`), not Android's `VpnService`.
- Keep Android-only capabilities (per-app VPN selection, Android TV, Quick Settings tile,
  Android package/UID resolution) platform-specific; do not invent iOS substitutes.
- Do not import unrelated product/UI additions from the reference fork.

## Core binding

`core/mobile/mobile.go` is shared by Android and iOS. Its callback interface is retained so
the exported gomobile API remains stable. The iOS tunnel adapter must implement
`TunHandler`; operations that only exist on Android (UID/package lookup and Android socket
protection) must return safe platform-appropriate results rather than claim those features exist.

The iOS build must generate an iOS arm64 framework from `core/mobile` with gomobile and link
it into both the app and the packet-tunnel extension. The extension owns the TUN file descriptor
provided by NetworkExtension and passes a duplicated descriptor to the Go core.

## Platform build preparation

- Dart platform routing now selects the mobile Core service for iOS without loading Android
  manager/tile wrappers.
- The Rust native-assets target mapper includes iOS device and simulator triples.
- Desktop-only Rust IPC and global-hotkey dependencies are excluded from iOS. Wi-Fi and
  network-change monitoring use the existing unsupported stubs only where iOS has no native
  equivalent; iOS now uses Network.framework for path changes.
- Rust target mapping tests cover iOS device and simulator triples. They are committed but
  have not been run in a macOS/Xcode build environment.

See [CORE_COMPATIBILITY.md](CORE_COMPATIBILITY.md) for the concrete Go mobile API comparison and
reference-Swift incompatibilities.

## Native source groundwork

`ios/Native/AppGroupStateStore.swift` provides a Foundation-only persistence
primitive for the exact shared-state JSON sent by Dart's `syncState` method.
It receives the App Group identifier from the host target rather than
hard-coding a team-specific entitlement value, validates that the payload is
a JSON object, and writes atomically to `shared_state.json`.

The store itself only validates and persists the shared-state JSON. It is now
included in both the Runner and Packet Tunnel source phases; the separate
Runner plugin and Packet Tunnel provider implement the VPN lifecycle, Core
routing, and event bridge. Both targets must be signed with the same App Group.

`ios/Native/ServiceCommandState.swift` captures the monotonically increasing
start/stop revision contract used by Dart. It rejects stale commands and emits
a single `stopped` report in the `{revision, failure}` map shape expected by
`Service`. It is used by the Runner-side `IOSServicePlugin` to reject stale
start/stop commands and report lifecycle completion.

`ios/Native/PacketTunnelManager.swift` adds the app-process NetworkExtension
preference and lifecycle adapter: it creates/loads the matching
`NETunnelProviderManager`, configures the provider bundle ID and App Group,
starts with a command revision option, stops the VPN connection, and exposes
connected runtime in epoch milliseconds. The identifiers are injected from
build configuration. It is included in the Runner target and sends Core RPC
through the installed Packet Tunnel provider; the Go Core itself remains in
the extension process.

See [CHANNEL_CONTRACT.md](CHANNEL_CONTRACT.md) for the exact Flutter channel
method names, argument types, response codecs, and callback payloads.

## Packet Tunnel provider lifecycle

`ios/Native/PacketTunnelProvider.swift` now implements the NetworkExtension
start/stop lifecycle: it reads the shared JSON from the App Group, decodes the
existing VPN settings, applies `NEPacketTunnelNetworkSettings`, builds the Core
init payload using the App Group as `home-dir`, runs the existing mobile
QuickSetup contract, locates and duplicates the NetworkExtension utun file
descriptor, and hands the descriptor plus the existing stack/address/DNS/TUN
options to a narrow `PacketTunnelCoreRuntime` interface. Stop shuts down the
Core TUN and clears NetworkExtension settings.

`ios/Native/GomobilePacketTunnelCoreRuntime.swift` now implements the
provider runtime using the generated `ClashCore` module surface used by the
reference project's gomobile bridge. It implements the generated result and
TUN callback protocols, retains one-shot result handlers until Go replies,
retains the event handler until detached, and registers the runtime factory
before provider startup. The adapter is source-integrated but has not yet been
compiled against a locally generated framework: selector/nullability
compatibility must be confirmed by running `ios/scripts/bind_core.sh` on
macOS/Xcode. `TunnelFileDescriptor` and the Darwin TUN handoff still require
device validation.

## Core RPC process boundary

The Packet Tunnel provider now exposes `handleAppMessage` and forwards the
UTF-8 JSON request to the same Core runtime that owns the TUN. The app-side
`PacketTunnelManager.sendProviderMessage` sends the payload through
`NETunnelProviderSession`, returning the Core response bytes unchanged so the
Dart `Uint8List` and response-envelope/spill-file contract can be preserved.
Core event callbacks are appended to an App Group JSONL queue and drained by
the Runner plugin to Dart's existing `event` method handler. The generated
gomobile runtime adapter is implemented and included in the extension target;
generated-module compilation and runtime behavior remain unverified.

## Go Core binding preparation

The Packet Tunnel init payload now uses `version: 29`. In the target Go Core,
`InitParams.Version` selects whether process ownership uses the legacy procfs
lookup (`<29`) or the `TunHandler.ResolveUid` callback (`>=29`). iOS must use
the callback path; the iOS callback intentionally returns `-1` because iOS does
not expose Android-style UID/package ownership. This value is a compatibility
sentinel, not an iOS SDK version.

`ios/scripts/bind_core.sh` builds the pinned `golang.org/x/mobile`
`gomobile` and `gobind` tools separately into the build output, runs
`gomobile init`, queries `DefaultGODEBUG` from the actual `core` module root,
isolates the Go host-tool environment from inherited cross-compile flags, and
only replaces the last successful framework after a new bind succeeds.
It avoids dynamically evaluating inherited environment values and prepends its
local tool directory to `PATH` so gomobile can resolve the matching `gobind`.
It checks for both Xcode iPhoneOS and iPhoneSimulator SDKs and requests device
arm64 plus simulator arm64/x86_64 slices in one XCFramework bind. The temporary
output directory intentionally retains the basename `ClashCore.xcframework`,
because gomobile derives the framework and Swift module name from the `-o`
basename; the script validates the generated plist and `ClashCore.h` before
replacing the last known-good artifact.

The script still installs/builds the pinned tools from the `core/go.mod` tool
requirements rather than relying on an undeclared global gomobile install. It does
not claim that the Apple framework build has succeeded; macOS/Xcode execution is
still required.

The script has not been executed in this environment: there is no macOS/Xcode
iOS SDK here. The multi-platform gomobile invocation, generated framework
slices, and final XCFramework still need to be verified on macOS.


## Runner and Packet Tunnel target inputs

The iOS target source inputs live under `ios/Runner` and
`ios/PacketTunnel` and are referenced by the committed Xcode project:

- Runner `AppDelegate.swift` implements `FlutterImplicitEngineDelegate` and
  registers generated plugins plus FlClash native channels with the implicit
  engine's application registrar (rather than assuming a window/root controller
  already exists during launch).
- Runner `Info.plist` declares the FlClash build-setting substitutions and the
  camera/photo/local-network usage descriptions required by existing Flutter
  plugins and local proxy connections.
- Runner and Packet Tunnel entitlements request the same App Group; the
  extension additionally requests the `packet-tunnel-provider` NetworkExtension
  entitlement.
- Packet Tunnel `Info.plist` declares the NetworkExtension packet-tunnel
  extension point and provider principal class.

The placeholders `FLCLASH_APP_GROUP_IDENTIFIER` and
`FLCLASH_PACKET_TUNNEL_BUNDLE_IDENTIFIER` must be supplied by the signed Xcode
build configuration. The App Group value must be a real App Group enabled for
both App IDs in the Apple Developer account; the extension bundle identifier
must be a distinct extension ID under the chosen app's bundle-ID namespace.
No Team ID or App Group identifier is assumed. The default bundle identifiers
match the reference iOS project and must be changed if they are unavailable to
the signing team.

These are target input files and are now referenced by the committed
`Runner.xcodeproj`, workspace, and shared scheme. The project uses Flutter's
generated local Swift Package integration rather than CocoaPods. Runner and
PacketTunnel source membership, framework links, extension embedding, and the
Go binding build phase are defined, but none has yet been compiled with an
Apple SDK or validated by Xcode.

## Runner MethodChannel bridge

`ios/Native/IOSServicePlugin.swift` implements the target Dart
`com.follow.clash/service` and `com.follow.clash/core` methods. It persists
`syncState`, prepares the configured Packet Tunnel manager, forwards Core RPC
through `NETunnelProviderSession`, returns `FlutterStandardTypedData`, and
polls the App Group JSONL event queue to deliver typed `event` callbacks.
`ios/Native/IOSNativePluginRegistry.swift` retains the service plugin and
registers both the App Group path and service handlers. The generated Runner
`AppDelegate` calls `IOSNativePluginRegistry.register(with: engine.binaryMessenger)`
for the implicit Flutter engine after it is created. The AppDelegate and native
registry are included in the Runner target; the generated Flutter registrant
still depends on `flutter pub get`.

The Core event queue now appends records under an advisory file lock and the
Runner advances its read offset only through complete newline-terminated JSONL
records. The extension retries interrupted writes and truncates back to the
pre-append file size if a write cannot finish, preventing a damaged partial
record from permanently corrupting subsequent lines. Queue
rotation/retention and cross-process stress tests remain outstanding.

The service revision state is now internally protected by an NSLock, and
start/stop continuations re-check their revision on the main queue after
asynchronous preference loading. Stale work is discarded before it can issue
an obsolete NetworkExtension start/stop request. This narrows the cancellation
race window, but real status-sequence and rapid-toggle tests still require iOS.

The Runner event reader takes a shared advisory file lock while reading,
matching the extension's exclusive append lock. It now persists a byte-offset
cursor in the App Group only after the Dart `event` method-channel handler
replies. This provides at-least-once delivery: a crash after Dart receives an
event but before the cursor is atomically persisted can replay that event, but
the cursor is not advanced before the handler acknowledges it. Once the reader
has acknowledged every byte currently in the queue, it takes the exclusive file
lock and truncates the fully-consumed JSONL file; a crash between truncation and
cursor reset is recovered by detecting that the cursor exceeds the file size.
Handler errors and `FlutterMethodNotImplemented` replies leave the cursor unchanged so a later poll retries. The Runner treats only a non-error, implemented MethodChannel reply as an acknowledgement; this prevents a missing Dart handler from silently consuming a queued event. This protocol
still needs cross-process crash/stress tests and confirmation that the Dart
event handler's method-channel reply is a suitable acknowledgement boundary.

## Shared App Group filesystem

On iOS, `AppPath.supportDirectory` now resolves through the
`com.follow.clash/app_group` Flutter channel to the signed App Group container.
All existing FlClash data rooted at `AppPath.homeDirPath` therefore shares one
filesystem location across the Runner and Packet Tunnel: database, profiles,
configuration, scripts, provider caches, and related files. Android and desktop
continue using `path_provider` unchanged.

`ios/Native/AppGroupPathProvider.swift` implements the matching
`getContainerPath` method. The Runner must register it with the Flutter binary
messenger during engine setup, and its Info.plist must define
`FlClashAppGroupIdentifier` to the same App Group enabled in both targets'
entitlements. The extension reads the same container directly using
`FileManager.containerURL`; it does not need the Flutter channel. The handler is included in the Runner target and registered by the implicit
engine AppDelegate; the signed App Group identifier must be supplied locally.

This switches the iOS data root for a consistent shared filesystem; it does
not yet implement migration of data from an earlier standalone iOS sandbox.

## iOS Go framework build

`ios/scripts/bind_core.sh` builds the existing `core/mobile` package with gomobile
for device arm64 and simulator arm64/x86_64, using the repository's
`build_config.yaml` tags, Core version, linker flags, and Go `DefaultGODEBUG`.
It requests `build/ios/ClashCore.xcframework` for linking into the Packet Tunnel
extension. The committed extension target invokes this script before compiling.
The script expects Xcode's `iphoneos` and `iphonesimulator` SDKs and Go/gomobile
build prerequisites; the multi-slice invocation has not been run in this
workspace.





`PacketTunnelManager.prepare()` now retains the initially loaded manager and its
`NEVPNConnection` instance for the plugin lifetime. This prevents a later
preference reload from replacing the connection object while the Runner is
observing its VPN status notifications. Initial concurrent `prepare()` calls
and real NetworkExtension notification behavior still need device-side testing.

## VPN status-to-Dart lifecycle reporting

The Runner now observes `NEVPNStatusDidChange` for its configured provider connection. If a connection that was connecting, connected, or reasserting transitions to disconnected/invalid while Dart still requests a running session, the plugin emits the existing `stopped` map with the current revision and `failure: "service"`. A user-requested stop clears the desired-running flag first, so it does not become a spurious failure report. The observer is detached on Service.shutdown and reattached on the next init. This mapping still needs validation against actual iOS NetworkExtension status sequences and the Dart lifecycle tests.

## Packet Tunnel startup rollback

The provider now rolls back a failed startup after the Core runtime has been created: it detaches the event listener, calls the existing `StopTun` entry point (which also stops listeners when `QuickSetup` has marked the Core running), clears the NetworkExtension network settings, and only then reports the startup error. This covers settings application, init-payload encoding, QuickSetup, utun descriptor acquisition, and TUN attach failures. It is source-level cleanup logic only and still requires Swift compilation and NetworkExtension lifecycle testing.

## Generated gomobile adapter contract

`ios/GOMOBILE_ADAPTER.md` records the exact exported Go package functions and callback interface signatures in `core/mobile/mobile.go`, and defines the adapter's ownership and completion requirements. In particular, the Go callback interfaces return errors for gobind; the provider-facing Swift protocols are not themselves the generated gomobile protocols. A concrete wrapper must be compiled against the generated `ClashCore.h`/Swift module rather than assuming callback selectors or byte-array conversions. The framework generation and adapter remain unverified until a macOS/Xcode build is available.

## Implementation sequence

1. [x] Enable the shared Go binding for the `ios` build tag and make the shared
   Core/TUN implementation compile-path available to Darwin.
2. [x] Route the shared Flutter Core controller and service abstraction through the mobile
   method-channel implementation on iOS; keep Android-only manager/tile wrappers Android-only.
3. [x] Prepare Rust iOS target triples and exclude desktop-only IPC/hotkey dependencies.
4. [x] Add Runner and Packet Tunnel target definitions, entitlements, shared App Group configuration hook, Flutter project wiring, and extension embedding (signing/build validation remains).
5. [x] Bridge the existing `com.follow.clash/service` and `com.follow.clash/core` method-channel
   contracts to the tunnel coordinator and shared Go core (source-integrated; runtime validation remains).
6. [x] Map iOS VPN lifecycle, network settings, DNS, IPv4/IPv6 routes, and shared-state persistence (source-integrated; device validation remains).
7. [ ] Verify parity for every platform-neutral Android workflow and document unavoidable Apple
   platform restrictions.
8. [ ] Build and test on a macOS/Xcode host with a valid Network Extension provisioning profile.

## Validation status

The Go build tag, Dart mobile-service routing, Rust iOS target/dependency gating, and initial
Runner/PacketTunnel Xcode target definitions are committed. The Xcode project and shared scheme
have only received source-level consistency checks; there is no macOS/Xcode build or device VPN
validation available. These changes must not be treated as a working iOS app until Flutter package
generation, Apple SDK compilation, signing, framework generation, extension embedding, and tunnel
tests pass.


`PacketTunnelManager.prepare()` now coalesces concurrent first-run preference loads into a single shared asynchronous task. The manager reference and preparation task are protected by a lock, so concurrent `init`, `start`, and runtime queries reuse the same prepared `NETunnelProviderManager` rather than racing to publish different connection instances. This is source-level synchronization only; concurrent launch and rapid start/stop sequences still require iOS runtime tests.

`PacketTunnelProvider` now assigns a monotonically increasing startup generation to each `startTunnel` attempt and owns its pending start completion under a lock. A stop invalidates the generation, takes and cancels any still-pending start completion exactly once, detaches/stops the Core runtime, and clears NetworkExtension settings. The settings callback and asynchronous `QuickSetup` callback discard stale generations; the final synchronous `StartTun` attach and event-listener installation are serialized against stop invalidation. If stop wins while Go's asynchronous `QuickSetup` is still running, its eventual callback detaches events and calls `StopTun` again to clean up any Core state created after the first stop. This narrows the provider-side lifecycle race, but NetworkExtension callback ordering, repeated start/stop behavior, and Core shutdown safety still require iOS device testing.

The Runner event-drain state is now confined to its serial service queue. Each
init/shutdown transition advances a generation token; an outstanding Dart
method-channel reply from an earlier generation is ignored and cannot advance
the persisted cursor or continue draining an obsolete batch after shutdown.
This prevents a delayed acknowledgement from a previous Service lifetime from
being applied to a later one. The ordering is source-reviewed only and still
needs lifecycle stress tests on iOS.


The event-drain lifecycle transition is synchronous with the Runner's serial
service queue: `shutdown` invalidates the generation and cancels polling
before replying to Dart, and a successful `init` enables polling before its
reply. This gives the Dart Service lifecycle methods a clear ordering boundary
with outstanding event acknowledgements. The queue synchronization is a small
in-memory critical section; it still requires main-thread and lifecycle stress
tests on an iOS runtime.


## Xcode project and target wiring

A minimal `ios/Runner.xcodeproj` now defines only the FlClash Runner app and
the `PacketTunnel` NetworkExtension target. The Runner target compiles the
Flutter entry point and Runner-side channel/state/manager sources; the
extension compiles the Packet Tunnel provider, configuration, descriptor,
gomobile adapter, and its shared-state primitive. The Runner embeds the
Packet Tunnel appex. The Runner and extension link NetworkExtension; the extension also links and embeds the generated
`build/ios/ClashCore.xcframework`, and runs `scripts/bind_core.sh` before compilation. Flutter's
`Flutter Build`, `Flutter Embed and Thin`, and shared-scheme prepare steps are wired. The project
uses Flutter's generated local Swift package rather than a CocoaPods Podfile; the package is
referenced from
`Flutter/ephemeral/Packages/FlutterGeneratedPluginSwiftPackage`, which is
created by the Flutter package-resolution step.

The project deliberately contains no Widget, certificate server, helper
service, or unrelated reference-fork target. The shared scheme and workspace
are committed, while Flutter-generated files under `ios/Flutter/Generated.xcconfig`,
the generated plugin registrant, the generated local Swift package, and the
Go XCFramework remain build outputs and are not checked in.

Before signing, copy `ios/Flutter/Local.xcconfig.example` to
`ios/Flutter/Local.xcconfig` and replace the App Group placeholder with a real
identifier enabled for both App IDs; the local file is ignored by Git. The
default app bundle ID is `com.follow.clash`; the extension ID is
`com.follow.clash.PacketTunnel`. Change both bundle IDs and the App Group
identifier together to match the signing team. Run `flutter pub get` (and
the repository's required native-asset preparation), then open
`ios/Runner.xcodeproj` in Xcode and select a valid Team/provisioning profile.
The Runner has basic Main and LaunchScreen storyboards and includes
`AppFrameworkInfo.plist`; app icon assets and full launch appearance are not
part of this initial target scaffold.

This is initial project wiring, not a verified build. The project has not
been parsed or built by Xcode in this environment; Flutter package generation,
Apple SDK compilation, signing, extension embedding, gomobile selector
compatibility, and on-device VPN operation remain unverified. The basic storyboard resources are now included, but their behavior and the
complete app launch path still need simulator/device validation before treating
the target as launch-ready.


`PacketTunnelManager`'s preparation task now carries a monotonically increasing generation. A failed older waiter can clear only the task generation it joined; it cannot erase a newer retry that another caller has already started. Successful publication is guarded by the same generation. This closes the concurrent failure/retry cleanup race at source level, but preference-load/save behavior still needs NetworkExtension testing.

The native plugin registry now strongly retains the `AppGroupPathProvider` for the lifetime of the Flutter engine. Its MethodChannel handler captures the provider weakly to avoid a retain cycle, so retaining it in the registry is required; registering a temporary instance would otherwise leave a handler whose owner had already deallocated.

The Runner target now declares `Runner/Runner-Bridging-Header.h` as its Swift Objective-C bridging header. Flutter generates the imported `GeneratedPluginRegistrant.h` alongside `GeneratedPluginRegistrant.m` during package resolution; this keeps the Swift `AppDelegate` able to register generated plugins without checking generated Flutter files into the repository.

A repeated `startTunnel` attempt now takes and stops any runtime installed by the previous generation before publishing a replacement. Without this cleanup, a second start arriving after event-listener installation but before the first QuickSetup/StartTun completion could replace the provider's `core` reference while leaving the first Go runtime and event listener alive. The stale QuickSetup callback still performs its own late cleanup if Go finishes after the new attempt begins.

The Rust `networkChanges()` stream now has an iOS implementation backed by `NWPathMonitor` from Network.framework. It reports initial and subsequent Wi-Fi/cellular path changes through the existing `NetworkState` stream so `ConnectivityManager` can refresh route/host state when the active path changes. The iOS monitor leaves `NetworkState.vpn` false because Network.framework does not expose a reliable active-VPN flag; the app's own Packet Tunnel status remains observed through NetworkExtension. The Rust binding and Apple framework link have not yet been compiled on an iOS SDK.

Failures before Core runtime creation now use the same startup rollback path as later failures. This clears any network settings left by a superseded or previous attempt before returning the error, rather than leaving device routes pointed at a tunnel with no active Core.

The failed-start rollback rechecks its generation while holding the startup lock immediately before requesting removal of NetworkExtension settings. A stale failure therefore cannot issue a late `setTunnelNetworkSettings(nil)` after a newer startup generation has begun. The completion is handed back asynchronously so it cannot re-enter the startup lock if NetworkExtension invokes its callback immediately.

Applying the new generation's NetworkExtension settings is also issued under the startup lock. This orders a valid new settings request after any earlier rollback request and prevents a stale generation from issuing settings after a newer start has already taken ownership. Settings callbacks are dispatched out of the lock before rechecking the generation.

`stopTunnel` now carries its invalidation generation into network-settings cleanup. The clear request is serialized under the same startup lock as a subsequent start's settings application: if a newer start already owns the provider, the stale stop skips clearing its settings; otherwise the stop's clear is submitted first and the next start follows it. This closes the late-stop cleanup race at source level, while actual NetworkExtension callback ordering still requires device testing.


## Runner Service initialization cancellation

The Runner now assigns a serial-queue lifecycle generation when each Service.init() begins. Its asynchronous NetworkExtension preference preparation may enable event polling and attach the VPN status observer only if that generation is still current. Service.shutdown() and any newer init() invalidate older preparations, so a delayed completion cannot resurrect event forwarding after shutdown or supersede a later initialization. A cancelled init returns a non-empty error string through the existing Dart contract. This closes the source-level init/shutdown race; concurrent initialization and shutdown still need Flutter/NetworkExtension runtime tests.

## Serializing the process-global Go Core lifecycle

The gomobile API in `core/mobile/mobile.go` is a set of package-level
functions, not an instance-owned Core. In particular, each Swift runtime
wrapper calls the same Go `QuickSetup`, `StartTun`, and `StopTun` state.
Because `QuickSetup` runs asynchronously and exposes no cancellation handle,
a stale setup callback could otherwise call `StopTun` after a newer tunnel
has already begun configuring the shared Core.

The Packet Tunnel now holds a dedicated Core lifecycle queue across the full
asynchronous `QuickSetup` operation, including its callback's generation
check, TUN attach, and stale-generation cleanup. A newer startup can be
queued while an older setup is pending, but it cannot call `QuickSetup` until
the older callback has returned and any required `StopTun` cleanup has run.
`stopTunnel` still invalidates the current startup immediately and stops the
active Go Core; the old setup callback performs a final cleanup before the
queue admits the next setup. This addresses the identified cross-generation
global-Core race at source level. It does not replace real repeated
start/stop, callback timing, and deadlock tests on an iOS device.


## Event queue crash durability

The Packet Tunnel now calls `fsync` after a complete JSONL append while still
holding the App Group file's exclusive advisory lock. If the write or its
durability barrier fails, it truncates back to the pre-append length and
attempts to sync that rollback before allowing another writer to append.

The Runner persists each byte-offset cursor through a unique sibling temporary
file, writes the complete decimal offset, syncs the file, atomically renames
it over the cursor, and syncs the containing directory. During compaction it
syncs the truncated event log before publishing cursor zero. This preserves
the recovery ordering: after a crash, an old cursor beyond the truncated file
is reset to zero, while a new cursor is never published before the consumed
records have been durably removed. Delivery remains at-least-once: a crash
after Dart handles an event but before the cursor replacement is durable can
redeliver that event. Filesystem and power-loss behavior still requires testing
on APFS with the real App Group container; no device durability claim is made.

## Event delivery callback timeout

The Runner now gives each Dart event delivery attempt a 15-second reply
deadline. If the MethodChannel reply does not arrive, the serial drain releases
the in-flight flag so the next poll can retry the still-unacknowledged record.
Each attempt has a monotonically increasing token; a late reply from an expired
attempt, or from an earlier Service generation, cannot advance the persisted
cursor. MethodChannel errors likewise leave the cursor unchanged and permit a
later retry.

A timeout cannot cancel Dart code that is already executing. If that handler
continues after the deadline, a retry can overlap it and the event may be
processed more than once. This is deliberately still at-least-once delivery;
listeners should tolerate duplicate events. The timeout is a liveness recovery
mechanism, not proof that the prior handler stopped. A malformed event that
repeatedly returns a MethodChannel error can still block later records through
retries and needs a separate dead-letter policy that preserves the original
payload rather than silently discarding it.

## Malformed Core event quarantine

The Dart Service handler now distinguishes a malformed event envelope from
ordinary delivery failures. UTF-8/JSON decoding and CoreMethodCall envelope
conversion failures return the explicit INVALID_CORE_EVENT platform error.
The Runner responds only to that error by appending the exact original event
bytes, base64-encoded one record per line, to
core_events.deadletter.jsonl in the App Group. It records the archive's original length and rolls back a partial append
(with a best-effort fsync) if writing or syncing the record fails. It then
fsyncs the archive and its containing directory before persisting the event
cursor, so an incomplete archive record cannot corrupt the next retry and a
failed archive operation leaves the source event pending rather than discarding it.

Other Flutter errors and missing handlers still leave the cursor unchanged.
The dead-letter archive is intentionally not automatically deleted or
compacted: it preserves diagnostic evidence, but currently has no retention
limit or UI for inspection/export. Operators must account for possible growth
and sensitive event contents. This quarantine covers malformed outer event
envelopes; individual malformed items inside an otherwise valid event batch
are handled by the existing Dart event parser's logging behavior. The new
error mapping, archive durability, and App Group filesystem behavior still
require Flutter/iOS integration and device tests.

## VPN disconnect transition reporting

The Runner's NetworkExtension status observer treats an observed
`.disconnecting` state as part of an active tunnel transition. NetworkExtension
can publish `.connected` -> `.disconnecting` -> `.disconnected`; remembering
`.disconnecting` as active ensures the terminal disconnect still produces the
existing revision-stamped `stopped` report for Dart when the user has not
requested a stop. A requested stop clears the desired-running state first and
continues to suppress failure reporting. Actual status ordering and observer
behavior still require simulator/device validation.

Unexpected VPN disconnect reporting now captures the current start revision and
clears its desired-running flag atomically under `ServiceCommandState`'s lock.
This avoids a race where a newer start could arrive between separately reading
the desired-running flag and revision, causing an old disconnect notification
to be attributed to the new start. A user-requested stop still suppresses the
unexpected-stop report. The transition and rapid-command behavior requires
NetworkExtension integration tests on simulator/device.

## VPN status reconciliation after Runner resume

When the Runner reactivates its Service observer, it now subscribes to
`NEVPNStatusDidChange` before reading the current `NEVPNStatus`. If the
connection is already `.disconnected` or `.invalid`, it reconciles that
terminal state against `ServiceCommandState` and emits the existing stopped
report when a start is still desired. This covers a disconnect that occurred
while the Runner was suspended or while the observer was absent; the atomic
command-state transition prevents duplicate reports. The observer still
tracks `.disconnecting` as an active transition for the normal notification
path. Background suspension, notification ordering, and resume recovery need
NetworkExtension simulator/device validation.

## Stop preparation failure state recovery

A stop command clears the desired-running state immediately so an intentional
disconnect is not reported as an unexpected failure. If loading/preparing the
NetworkExtension preferences then fails before `stopVPNTunnel()` can be issued,
the Runner now restores the desired-running bit only when that stop revision is
still current and no terminal report has completed. This prevents a failed
preparation from leaving a still-running tunnel represented as intentionally
stopped, while preserving newer start/stop commands. The actual connection
status remains authoritative and requires simulator/device testing.

## VPN preference cache invalidation

The Runner now observes `NEVPNConfigurationChange`. When NetworkExtension reports
that VPN preferences changed, it detaches the status observer from the old
`NEVPNConnection`, invalidates the cached `NETunnelProviderManager`, and reloads
the matching provider configuration before observing the replacement connection.
An in-flight preference load invalidated by that notification cannot publish its
stale manager; `prepare()` retries against the latest preferences. Preference
writes are skipped when the provider bundle ID, server address, App Group, and
enabled/description metadata already match, avoiding needless save/notification
cycles. A fresh manager is therefore discovered after external removal/reset,
while a Runner process restart naturally begins with a new preference load.
Notification delivery, preference races, and connection rebinding still need
validation on iOS; this source-level recovery is not a substitute for device tests.

## VPN status observer generation isolation

Each Runner VPN status observer now captures a monotonically increasing observer
generation and the exact `NEVPNConnection` instance it was installed for. A queued
notification from an observer removed during configuration replacement or
Service shutdown is ignored unless both the generation and current connection
identity still match. This prevents a late callback from an old connection from
being interpreted as a disconnect of a newly loaded/reconnected tunnel. The
observer generation is advanced before detaching old observers; actual
NetworkExtension callback ordering still requires simulator/device testing.

## Adopt a Packet Tunnel that survives Runner termination

During a fresh Service initialization, after the VPN status observer is installed,
the Runner checks the current NetworkExtension status. If the Packet Tunnel is
already `.connected`, `.connecting`, or `.reasserting`, native command state
adopts the live session without issuing another `startVPNTunnel()` call and sends
a `restored` notification carrying the current command revision to Dart. Dart
restores its `_startRequested` flag and advances its revision if needed, allowing
subsequent unexpected-stop reports from the surviving tunnel to pass the normal
stale-command filter. This adoption is limited to fresh Service initialization;
configuration-change observer rebinding does not overwrite a current user stop
intent. Actual Runner process termination/relaunch and NetworkExtension status
ordering must be verified on device.

## iOS simulator build automation

The `.github/workflows/ios-build.yaml` workflow runs on pushes to the
`ios` branch and on manual dispatch. It checks out submodules, selects the
available Xcode 26.3/26.2 installation, installs the pinned Go and Flutter
toolchains plus the iOS Rust target triples, supplies a non-secret example
App Group setting for compilation, and runs
`flutter build ios --simulator --debug --no-codesign`. This build compiles
the Runner and Packet Tunnel extension and invokes the gomobile XCFramework
build phase. The unsigned simulator app is uploaded as a short-lived Actions
artifact. It is a compile/integration gate only: it does not produce a
device-installable signed IPA, does not validate Apple Developer entitlements,
and does not replace physical-device VPN testing.


## CI simulator build ordering

The GitHub Actions simulator job explicitly runs `ios/scripts/bind_core.sh`
after Flutter dependencies are resolved and before invoking
`flutter build ios`. The Xcode Packet Tunnel target retains the same script
as a local-build fallback, but CI must not rely on the extension target's
script phase to create a framework that Xcode may resolve while preparing
target dependencies. The explicit prebuild guarantees that
`build/ios/ClashCore.xcframework` exists before Xcode starts resolving and
linking the Packet Tunnel target. This change addresses the first observed CI
failure (missing XCFramework); it does not establish that gomobile generation
or the subsequent Apple SDK compile succeeds. Those results must come from the
next GitHub Actions run.
