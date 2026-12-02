# iOS Core API compatibility

This document records the compatibility boundary between this repository's Go
mobile API and the iOS Runner/Packet Tunnel integration. It distinguishes
source integration from behavior that still requires an Apple SDK and device.

## Mobile entry points

The current `core/mobile/mobile.go` exposes the operations used by the iOS
Packet Tunnel:

- `QuickSetup`, `StartTun`, and `StopTun`
- `InvokeMethod` and `SetEventListener`
- `StartListener` and `StopListener`
- `UpdateDns` and `ResetNetwork`
- `GetTraffic` and `GetTotalTraffic`
- `ForceGC` and `SetMitmPressure`

The iOS adapter in `ios/Native/GomobilePacketTunnelCoreRuntime.swift`
implements the generated result/TUN callback protocols, retains asynchronous
callbacks for their Go-owned lifetimes, and registers the concrete runtime
factory before provider startup. It is included in the PacketTunnel target.
Generated selector/nullability compatibility has not been verified by an
actual gomobile/Xcode build.

## Platform callback limits

The shared `TunHandler` contract includes socket protection and UID/package
lookup callbacks. iOS cannot provide Android package ownership information;
the adapter returns `-1` and an empty package name. Its Protect callback is a
no-op success because iOS has no Android-style `VpnService.protect` API.
These neutral results do not imply per-app VPN support.

The Packet Tunnel init payload uses `version: 29`. In the Go Core,
`InitParams.Version` selects procfs ownership lookup below 29 and the
`TunHandler.ResolveUid` callback at 29 or above. This value is a compatibility
sentinel, not an iOS SDK version.

## Go framework generation

`ios/scripts/bind_core.sh` builds the pinned gomobile/gobind tools from the
Core module requirements and requests device arm64 plus simulator arm64 and
x86_64 slices. It generates `build/ios/ClashCore.xcframework` and validates
the generated plist/header before replacing the previous successful output.
The PacketTunnel Xcode target invokes this script before compiling.

The script has not been executed in this environment: there is no macOS/Xcode
iOS SDK here. The XCFramework, actual generated Swift module, and callback
selectors still require verification on a macOS/Xcode host.

## Go mobile build-tag adaptation

`core/lib.go` and `core/tun/tun.go` build for `android || ios`. The existing
TUN adapter uses `sing_tun.New` with the supplied file descriptor; the pinned
`sing-tun v0.4.29` contains a Darwin implementation that accepts an existing
utun descriptor. Android-only descriptor-pressure and Linux `/proc` UID
lookup functions have non-Android/non-Linux stubs.

This is source-level adaptation only. It has not yet been verified with
`GOOS=ios`, gomobile bind, the exact Apple SDK, or an actual
NetworkExtension provider. The Darwin TUN implementation and its iOS
sandbox/entitlement behavior still require device validation.

## Reference-only APIs not available here

The reference project's memory monitor calls:

- `MobileReportMemoryFootprint`
- `MobileGetMemoryDiagnostics`
- `MobileRequestMemoryProfile`

Those methods are not exported by this repository's current
`core/mobile/mobile.go`. The reference monitor is therefore not copied.
Do not add empty Swift stubs that imply diagnostics work.

## Native integration boundary

The reference Swift files depend on its generated `ClashCore` framework,
`Shared` module, App Group helpers, mailbox protocol, and Core method schema.
This repository's integration is built around its own channel contracts:

- `com.follow.clash/service`
- `com.follow.clash/core`
- `com.follow.clash/app_group`

The Runner and PacketTunnel targets share one App Group. The extension owns
the NetworkExtension packet-tunnel descriptor and passes a duplicate to the
Go Core. The Go framework must be built from this repository's own
`core/mobile` package; do not substitute a framework from the reference fork.

## Packet Tunnel provider lifecycle

`ios/Native/PacketTunnelProvider.swift` reads the shared state from the App
Group, decodes the existing VPN options, applies NetworkExtension settings,
runs `QuickSetup`, locates the utun descriptor, duplicates it, and calls
`StartTun` through `PacketTunnelCoreRuntime`. Startup generations prevent
stale settings/QuickSetup callbacks from completing a superseded start.
Stop invalidates startup, detaches events, stops the Core, and clears tunnel
settings. Repeated starts also stop any runtime installed by the previous
generation before replacing it.

The descriptor helper is called by the provider. The original descriptor
remains owned by NetworkExtension; the duplicate is handed to Go, whose TUN
wrapper owns/closes it. This ownership path still needs iOS device validation.

## Core RPC and events

The Dart Core channel's existing `invokeMethod` JSON string is forwarded from
the Runner through `NETunnelProviderSession.sendProviderMessage`, then passed
to `mobile.InvokeMethod` inside the extension. The provider returns the raw
response bytes, preserving Dart's JSON response envelope and spill-file
contract.

Core events are appended to an App Group JSONL queue by the extension. The
Runner drains complete newline-terminated records and advances a byte-offset
cursor only after Dart's `event` MethodChannel handler replies. This gives
at-least-once delivery: a crash after Dart receives an event but before cursor
persistence may replay it. Handler errors and missing handlers do not advance
the cursor. Cross-process crash/stress tests and real Flutter lifecycle tests
remain outstanding.

## Network settings

`ios/Native/PacketTunnelConfiguration.swift` decodes the Flutter
`SharedState` JSON shape used by `Service.syncState`. It validates the
required `setupParams`, VPN enabled flag, port, and stack, and extracts the
existing routing, DNS, proxy, MTU, and congestion fields.

`ios/Native/PacketTunnelNetworkConfiguration.swift` maps those options to
`NEPacketTunnelNetworkSettings`, including configured CIDR routes, IPv6, DNS,
optional loopback HTTP(S) proxy, and the TUN address/DNS strings passed to
`mobile.StartTun`. The MTU follows the reference port's 9000 default and
clamps configured values to the IPv6-safe 1280–65535 range. These settings
still require validation against a built Core and real iOS devices.

## Runner service bridge and shared storage

`ios/Native/IOSServicePlugin.swift` implements the Dart service lifecycle
methods, forwards Core RPC, reports VPN status changes, and drains the event
queue. `IOSNativePluginRegistry` retains both the service plugin and App Group
path provider for the Flutter engine lifetime. The Runner's
`AppDelegate` registers generated plugins and these native handlers on the
implicit Flutter engine.

Flutter's `AppPath.supportDirectory` resolves to the App Group container via
`com.follow.clash/app_group.getContainerPath`. Existing app data paths
(database, profiles, config, scripts, and provider caches) derive from that
root and are visible to both app and extension. Migration from a prior
standalone sandbox has not been implemented.

## Network change reporting

The Rust `networkChanges()` stream now uses Network.framework's
`NWPathMonitor` on iOS to report initial and subsequent Wi-Fi/cellular path
changes to Flutter's existing `ConnectivityManager`. The iOS implementation
leaves `NetworkState.vpn` false because Network.framework does not expose a
reliable active-VPN flag; the Runner observes its own Packet Tunnel status
through NetworkExtension. This Rust/Apple framework integration has not yet
been compiled for an iOS target.

## Current validation status

The Runner and PacketTunnel Xcode targets, Flutter plugin bridging header,
App Group entitlements/configuration, Go framework build phase, and native
source membership are committed. Static Xcode project object checks pass, but
the project has not been parsed or built by Xcode in this environment. Flutter
package generation, Apple SDK compilation, signing, gomobile selector
compatibility, Rust iOS linking, extension embedding, and on-device VPN
operation remain unverified. Do not treat the current source integration as a
verified installable iOS app.
