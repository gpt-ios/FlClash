# iOS Flutter channel contract

This document describes the channel contract implemented by the current Dart
code on the `ios` branch. It is the source of truth for the iOS Runner bridge;
the reference project's Swift implementation must be adapted to this contract.

## Channel names and codecs

Both channels use Flutter's standard method codec:

- `com.follow.clash/service`
- `com.follow.clash/core`

The `core` channel should use a background task queue where supported. Core
calls can perform file and network work and must not block the Flutter UI
thread. The service channel handles lifecycle commands and callbacks.

## Service channel: Dart to native

| Method | Argument | Native result | Contract |
| --- | --- | --- | --- |
| `init` | none | `String` | Empty string means success; a non-empty string is an initialization error. Start forwarding Core events after initialization. |
| `shutdown` | none | `bool` | Detach event forwarding. It does not mean the VPN tunnel must be stopped. |
| `getRunTime` | none | `int` | Runtime in milliseconds since Unix epoch; zero means no active run. |
| `syncState` | JSON `String` | `String` | Persist the complete shared-state JSON for the Packet Tunnel extension; empty string means success. |
| `start` | `int revision` | `bool` | Request tunnel start. Return whether the request was accepted, not whether the tunnel is already running. |
| `stop` | `int revision` | `bool` | Request tunnel stop. Return whether the request was accepted. |

Dart treats a null result from `start` or `stop` as false. A native
implementation should return an explicit boolean.

## Service channel: native to Dart

| Method | Argument | Meaning |
| --- | --- | --- |
| `event` | Flutter typed data containing UTF-8 JSON bytes | A Core event batch encoded as the same `CoreMethodCall` envelope used by the Core protocol. |
| `stopped` | map `{ "revision": int, "failure": String? }` | The run associated with this command revision ended. `failure` is the platform-neutral start-failure code, or null. |

The `failure` field currently recognizes only `vpn_permission` and `service` in the Dart enum. Map an explicit VPN permission denial to `vpn_permission`, and other tunnel startup failures to `service`; keep detailed native diagnostics in logs rather than inventing new Dart status codes.\n\nThe `stopped` argument **must be a map**, not a bare integer. Dart casts it to
`Map<Object?, Object?>`, checks that its revision equals the latest command
revision, and ignores stale reports. A report must only be sent when the
tunnel is no longer requested to run.

The current Dart listener recognizes only `event` and `stopped`. Extra
reference-project callbacks such as `startFailed` or `vpnDiagnostic` are not
part of this contract and must not be assumed to have a Dart consumer.

## Core channel: Dart to native

Only one method is currently sent:

| Method | Argument | Native result |
| --- | --- | --- |
| `invokeMethod` | JSON `String` containing `{id, method, arguments}` | Flutter typed data containing UTF-8 JSON response bytes. |

The response bytes must encode the existing Core response envelope:
`{id, result, error?, file?}`. Error responses use
`{code, message, details?}` under `error`. Large responses may use the
existing spill-file protocol; preserve its response envelope and file path
semantics rather than converting large payloads into a different format.

The Dart caller invokes `invokeMethod<Uint8List>`; returning a String or a
JSON map is a codec/type mismatch. The native bridge should return
`FlutterStandardTypedData(bytes: response)` (or the equivalent typed-data
value for its Flutter embedding API).

## Core ownership and routing

The service plugin is the transport boundary, not the Core protocol
implementation. While a Packet Tunnel is running, runtime Core calls must be
forwarded to the Go Core owned by the Network Extension. Calls needed to
prepare or validate files before a tunnel exists may be handled by an app-side
Core only if the iOS design deliberately starts and maintains that Core.
Configuration updates that must affect both instances need an explicit,
ordered handoff; do not silently send every method to whichever Core happens
to be reachable.

The current Core method wire names are defined in `lib/core/method.dart`.
The native bridge should treat the method envelope as opaque and preserve
request IDs, argument JSON, response JSON, and call ordering. It should not
duplicate the Dart Core method schema in Swift.

## Known incompatibility in the reference implementation

The reference `ServicePlugin.swift` shown in the reference repository sends
`stopped` with a bare integer revision. The current target Dart code expects
a map containing both `revision` and `failure`. Porting that implementation
unchanged is incompatible.

The reference plugin also exposes additional methods and channels for tile
controls, icon selection, certificate installation, and diagnostics. Those
are not automatically part of this target branch's Dart contract. Add a native
method only when the target Dart code has a corresponding caller and required
behavior.

## Required contract tests before device integration

- Verify all six service request methods and their exact result codec types.
- Verify `event` delivers typed bytes containing a valid Core event envelope.
- Verify `stopped` with the current revision is delivered and stale revisions
  are ignored by Dart.
- Verify `stopped` carries a map, including a nullable `failure`, not an
  integer.
- Verify Core `invokeMethod` returns typed bytes for success and Core errors.
- Verify large/spilled Core responses preserve the existing response envelope.
- Verify start/stop races cannot emit a stopped report for a newer active run.
