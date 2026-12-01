#!/bin/sh
# Build the shared Go Core as an Apple framework for the Runner and Packet Tunnel.
# Run from an Xcode Run Script phase with PLATFORM_NAME=iphoneos.
set -eu

if [ "${PLATFORM_NAME:-iphoneos}" != "iphoneos" ]; then
  echo "error: FlClashCore currently builds for iOS arm64 devices only; got ${PLATFORM_NAME}" >&2
  exit 1
fi

script_dir="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$script_dir/../.." && pwd)"
core="$root/core"
out="$root/build/ios"
xcframework="$out/ClashCore.xcframework"
stamp="$out/ClashCore.stamp"

# Xcode launched from the GUI may not inherit the shell's Go installation path.
PATH="$PATH:/opt/homebrew/bin:/usr/local/bin:/usr/local/go/bin:$HOME/go/bin"
go="$(command -v go || true)"
if [ -z "$go" ]; then
  echo "error: building FlClashCore requires Go on PATH" >&2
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

mkdir -p "$out/bin"
tools="$out/bin"
(cd "$core" && "$go" build -o "$tools/" golang.org/x/mobile/cmd/gomobile golang.org/x/mobile/cmd/gobind)

godebug="$(cd "$core" && "$go" list -f '{{.DefaultGODEBUG}}' ./cmd/core)"
ldflags="$(config_value go_ldflags)"
version="$(config_value core_version)"
if [ -n "$version" ]; then
  ldflags="$ldflags -X=github.com/metacubex/mihomo/constant.Version=$version"
fi

rm -rf "$xcframework"
# Do not leak Xcode's compiler flags into gomobile's clang invocation.
set -- HOME="$HOME" PATH="$tools:$PATH" TMPDIR="${TMPDIR:-/tmp}"
[ -n "${DEVELOPER_DIR:-}" ] && set -- "$@" DEVELOPER_DIR="$DEVELOPER_DIR"
for name in $(env | sed -n 's/^\(GO[A-Z0-9_]*\)=.*/\1/p'); do
  eval "set -- \"\$@\" $name=\"\${$name}\""
done
(cd "$core" && env -i "$@" \
  "$tools/gomobile" bind \
  -target=ios/arm64 \
  -iosversion="${IPHONEOS_DEPLOYMENT_TARGET:-15.0}" \
  -tags="$(config_value tags)" \
  -ldflags="$ldflags -X=runtime.godebugDefault=$godebug" \
  -o "$xcframework" \
  ./mobile)

touch "$stamp"
echo "Built iOS Core: $xcframework"
