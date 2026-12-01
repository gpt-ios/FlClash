#!/bin/sh
# Build the shared Go Core as an Apple framework for the Runner and Packet Tunnel.
# Run from an Xcode Run Script phase with PLATFORM_NAME=iphoneos.
set -eu

if [ "${PLATFORM_NAME:-iphoneos}" != "iphoneos" ] && [ "${PLATFORM_NAME:-iphoneos}" != "iphonesimulator" ]; then
  echo "error: FlClashCore supports iOS device and simulator builds only; got ${PLATFORM_NAME}" >&2
  exit 1
fi

script_dir="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$script_dir/../.." && pwd)"
core="$root/core"
out="$root/build/ios"
xcframework="$out/ClashCore.xcframework"
stamp="$out/ClashCore.stamp"
tools="$out/bin"
temporary="$out/.ClashCore-build/ClashCore.xcframework"

# Xcode launched from the GUI may not inherit the shell's Go installation path.
PATH="${PATH}:/opt/homebrew/bin:/usr/local/bin:/usr/local/go/bin:$HOME/go/bin"
export PATH
go="$(command -v go || true)"
if [ -z "$go" ]; then
  echo "error: building FlClashCore requires Go on PATH" >&2
  exit 1
fi
if ! command -v xcrun >/dev/null 2>&1 || ! xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1 || ! xcrun --sdk iphonesimulator --show-sdk-path >/dev/null 2>&1; then
  echo "error: building FlClashCore requires Xcode with both iPhoneOS and iPhoneSimulator SDKs; select a full Xcode installation with xcode-select" >&2
  exit 1
fi

config_value() {
  sed -n "s/^$1:[[:space:]]*//p" "$root/build_config.yaml" | tr -d "\"'"
}

if [ -d "$xcframework" ] && [ -f "$stamp" ] &&
  [ -z "$(find "$core" "$root/build_config.yaml" "$0" \
    \( -name '*.go' -o -name 'go.mod' -o -name 'go.sum' -o -name '*.yaml' -o -name '*.sh' \) \
    -not -path '*/.github/*' -newer "$stamp" -print -quit)" ]; then
  exit 0
fi

mkdir -p "$tools"
PATH="$tools:$PATH"
export PATH
# Build each command explicitly; this avoids relying on multi-package -o behavior.
(cd "$core" && "$go" build -o "$tools/gomobile" golang.org/x/mobile/cmd/gomobile)
(cd "$core" && "$go" build -o "$tools/gobind" golang.org/x/mobile/cmd/gobind)

godebug="$(cd "$core" && "$go" list -f '{{.DefaultGODEBUG}}' .)"
ldflags="$(config_value go_ldflags)"
version="$(config_value core_version)"
tags="$(config_value tags)"
if [ -n "$version" ]; then
  ldflags="$ldflags -X=github.com/metacubex/mihomo/constant.Version=$version"
fi

# Keep the environment deterministic without eval'ing arbitrary environment values.
# Preserve only Go/toolchain and Apple SDK settings needed by gomobile/cgo.
set --
for name in HOME PATH TMPDIR DEVELOPER_DIR SDKROOT GOPATH GOMODCACHE GOPROXY GOSUMDB GOTOOLCHAIN GOENV; do
  eval 'value=${'"$name"'-}'
  if [ -n "$value" ]; then
    set -- "$@" "$name=$value"
  fi
done
# gomobile init prepares the platform binding support before framework generation.
env -i "$@" "$tools/gomobile" init

rm -rf "$temporary"
mkdir -p "$(dirname "$temporary")"
(cd "$core" && env -i "$@" \
  "$tools/gomobile" bind \
  -target=ios/arm64,iossimulator/arm64,iossimulator/amd64 \
  -iosversion="${IPHONEOS_DEPLOYMENT_TARGET:-15.0}" \
  -tags="$tags" \
  -ldflags="$ldflags -X=runtime.godebugDefault=$godebug" \
  -o "$temporary" \
  ./mobile)

# The output basename must remain ClashCore.xcframework: gomobile derives
# the generated framework/module name from the -o basename. A suffix such as
# ClashCore.build.xcframework would produce the wrong module name.
if [ ! -d "$temporary" ] || [ ! -f "$temporary/Info.plist" ] ||
  ! find "$temporary" -name ClashCore.h -print -quit | grep -q .; then
  echo "error: gomobile did not produce a valid ClashCore XCFramework" >&2
  exit 1
fi
if command -v plutil >/dev/null 2>&1; then
  plutil -lint "$temporary/Info.plist"
fi

# Replace the last known-good framework only after a successful bind.
rm -rf "$xcframework"
mv "$temporary" "$xcframework"
touch "$stamp"
echo "Built iOS Core: $xcframework"
