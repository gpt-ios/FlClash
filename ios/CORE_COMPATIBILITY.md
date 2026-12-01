# iOS Core API compatibility

This note compares the iOS native integration in the reference project with the
Go mobile API currently present in this repository. It is a porting checklist,
not a claim that the iOS tunnel is implemented.

## Mobile entry points already present

The current `core/mobile/mobile.go` exposes the core operations needed by the
basic Packet Tunnel lifecycle:

- `QuickSetup`, `StartTun`, and `StopTun`
- `InvokeMethod` and `SetEventListener`
- `StartListener` and `StopListener`
- `UpdateDns` and `ResetNetwork`
- `GetTraffic` and `GetTotalTraffic`
- `ForceGC` and `SetMitmPressure`

The shared `TunHandler` contract includes socket protection and UID/package
lookup callbacks. iOS cannot provide Android package ownership information;
the iOS implementation must return documented neutral values and must not
claim per-app VPN support.

## Go framework generation

The Android module binds `./mobile` with gomobile and the repository's
`build_config.yaml`. `ios/scripts/bind_core.sh` mirrors those flags for an
iOS arm64 framework and outputs `build/ios/ClashCore.xcframework`. It is
device-only for now and deliberately rejects simulator builds. It is not yet
attached to an Xcode target or executed on a macOS/Xcode host.

## Go mobile build-tag adaptation

The previous build-tag blocker has been addressed narrowly: `core/lib.go` and
`core/tun/tun.go` now build for `android || ios`. The existing TUN adapter uses
`sing_tun.New` with the supplied file descriptor; the pinned `sing-tun v0.4.29`
contains a Darwin implementation that accepts an existing utun descriptor.
Android-only descriptor-pressure and Linux `/proc` UID lookup functions now
have non-Android/non-Linux stubs. On iOS, process UID/package resolution remains
unavailable and must return no owner; the provider's Protect callback must be
a safe no-op success because iOS has no Android-style VpnService.protect API.

This is a source-level adaptation only. It has not yet been verified with
`GOOS=ios`, gomobile bind, the exact Apple SDK, or an actual NetworkExtension
provider. The Darwin TUN implementation and its iOS sandbox/entitlement behavior
still require device validation.

## Reference-only memory diagnostics

The reference project's `TunnelMemoryMonitor.swift` also calls:

- `MobileReportMemoryFootprint`
- `MobileGetMemoryDiagnostics`
- `MobileRequestMemoryProfile`

Those methods are not exported by this repository's current
`core/mobile/mobile.go`. The reference monitor therefore cannot be copied
unchanged. First implement the basic tunnel lifecycle using APIs that exist
here; consider memory diagnostics only if the matching Go-side implementation
is deliberately ported and tested. Do not add empty Swift stubs that imply
diagnostics work.

## Native integration must be adapted, not copied

The reference Swift files depend on its generated `ClashCore` framework,
`Shared` module, App Group helpers, mailbox protocol, and Core method schema.
This repository has different generated bindings and a different Core method
implementation. The iOS Runner and Packet Tunnel targets must be created around
this repository's own channel contracts:

- `com.follow.clash/service`
- `com.follow.clash/core`

The app and extension must share one App Group, and the extension must own the
NetworkExtension-provided packet tunnel descriptor. The Go framework must be
built from this repository's `core/mobile` package and linked into the
extension; do not substitute a framework generated from the reference fork.

## Packet Tunnel provider integration boundary

The native provider now consumes the shared state and applies NetworkExtension
settings, then calls the existing `mobile.QuickSetup` and `mobile.StartTun`
semantics through `PacketTunnelCoreRuntime`. The interface intentionally does
not guess gomobile-generated Objective-C names. The extension must register a
concrete adapter built against the generated framework. Until that adapter is
implemented and linked, startup fails explicitly with a Core-adapter-unavailable
error. No successful VPN connection is claimed.

The provider passes `home-dir` as the App Group container path, matching
Flutter's `AppPath.homeDirPath`. The utun descriptor is duplicated before
handoff; the Go TUN wrapper then takes ownership of the passed descriptor and
creates its own sing-tun descriptor. Descriptor behavior still needs iOS device
verification.

## Core RPC transport

The Core channel's existing `invokeMethod` JSON string is forwarded unchanged
from the app to `NETunnelProviderSession.sendProviderMessage`, then passed to
`mobile.InvokeMethod` inside the extension through the runtime adapter. The
provider returns the raw response bytes; Dart continues decoding the same JSON
response envelope and spill-file references. Core event bytes are currently
persisted as JSONL in the App Group; the Runner still needs a reliable drain and
Dart MethodChannel delivery implementation. The extension remains the sole
owner of the Go Core instance. The TUN callback adapter returns `true` for
iOS's no-op socket-protection callback and returns `-1` / empty string for
Android-only UID and package ownership lookups; iOS does not expose those
Android capabilities.

## Go mobile InitParams version

The Go Core `InitParams.Version` is used as an Android SDK threshold: values
below 29 trigger procfs ownership lookup, while 29 and above use the mobile
`TunHandler.ResolveUid` callback. The iOS provider therefore sends 29 as a
sentinel so iOS uses the callback implementation (`-1`, no process owner),
not as a claim about an iOS SDK level.

## Runner service bridge

The Runner-side bridge implements the six Dart service methods and forwards
`invokeMethod` to the extension. Core replies are returned as Flutter typed
bytes, and queued Core event lines are polled from the App Group and delivered
as typed bytes. The Runner must register the bridge through
`IOSNativePluginRegistry` from its Flutter engine setup. The source has not
been compiled against a generated Flutter iOS project; lifecycle status
notifications and concurrent start/stop behavior still need integration tests.

## Shared App Group filesystem

Flutter's iOS `AppPath.supportDirectory` now resolves to the App Group
container via `com.follow.clash/app_group.getContainerPath`. Existing app data
paths are derived from that root, so the database, profiles, config, scripts,
and provider caches are visible to both app and extension. The Swift
`AppGroupPathProvider` reads `FlClashAppGroupIdentifier` from Runner Info.plist
and returns the signed container path. It still needs registration in the
Runner Flutter engine and matching App Group entitlements on both targets.

## Shared VPN configuration decoding

`ios/Native/PacketTunnelConfiguration.swift` decodes the Flutter `SharedState`
JSON shape used by `Service.syncState`. It validates the required `setupParams`,
VPN enabled flag, port, and stack, and extracts the existing routing, DNS,
proxy, MTU, and congestion fields without inventing new app settings. This is a
configuration adapter only; it does not yet call the generated Go framework.

`ios/Native/PacketTunnelNetworkConfiguration.swift` now maps these options to
`NEPacketTunnelNetworkSettings`, including configured CIDR routes, IPv6, DNS,
optional loopback HTTP(S) proxy, and the TUN address/DNS strings passed to
`mobile.StartTun`. The MTU follows the reference port's 9000 default and clamps
configured values to the IPv6-safe 1280–65535 range. These network defaults
still require validation against a built Core and real iOS devices.

## Packet Tunnel descriptor ownership

`ios/Native/TunnelFileDescriptor.swift` contains the NetworkExtension-side utun
lookup and an explicit `dup` helper. The original descriptor stays owned by
iOS; only the duplicate may be passed to `mobile.StartTun`, because the Go Core
owns and closes the descriptor it receives. This helper is not yet called by a
`NEPacketTunnelProvider` and has not been compiled with an Apple SDK.

## Current status

No Xcode project, Runner target, Packet Tunnel extension, generated Go framework,
or iOS signing configuration is present in this repository branch. The Swift
integration and actual VPN lifecycle remain unimplemented and unverified.
