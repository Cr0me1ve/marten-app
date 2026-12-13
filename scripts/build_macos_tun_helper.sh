#!/bin/bash
set -euo pipefail
REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
HELPER_BUILD_DIR="$REPO_DIR/build/macos-tun-helper"
mkdir -p "$HELPER_BUILD_DIR"
python3 - "$REPO_DIR" "$HELPER_BUILD_DIR" <<'PY'
import pathlib, plistlib, re, sys
repo, output = map(pathlib.Path, sys.argv[1:])
version, build = re.search(r'^version:\s*([^+\s]+)\+(\d+)', (repo / 'pubspec.yaml').read_text(), re.M).groups()
info = plistlib.loads((repo / 'macos/TunHelper/Info.plist').read_bytes())
info['CFBundleShortVersionString'] = version
info['CFBundleVersion'] = build
(output / 'HelperInfo.plist').write_bytes(plistlib.dumps(info))
PY
for GO_HELPER_ARCH in arm64 amd64; do
  if [[ "$GO_HELPER_ARCH" == amd64 ]]; then SWIFT_HELPER_ARCH=x86_64; else SWIFT_HELPER_ARCH=arm64; fi
  (
    cd "$REPO_DIR/marten-core"
    CGO_ENABLED=1 GOOS=darwin GOARCH="$GO_HELPER_ARCH" \
      CGO_CFLAGS="-mmacosx-version-min=13.0 -O2" CGO_LDFLAGS="-mmacosx-version-min=13.0" go build -trimpath -buildmode=c-shared \
      -ldflags='-s -w -extldflags=-Wl,-install_name,@rpath/marten-tun-helper.dylib' \
      -o "$HELPER_BUILD_DIR/marten-tun-helper-$GO_HELPER_ARCH.dylib" ./platform/macos/tunhelper
  )
  xcrun swiftc -target "$SWIFT_HELPER_ARCH-apple-macos13.0" -O \
    -module-cache-path "$HELPER_BUILD_DIR/ModuleCache.noindex" \
    "$REPO_DIR/macos/Shared/TunHelperProtocol.swift" "$REPO_DIR/macos/TunHelper/main.swift" \
    "$HELPER_BUILD_DIR/marten-tun-helper-$GO_HELPER_ARCH.dylib" \
    -Xlinker -rpath -Xlinker '@executable_path/../Frameworks' \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$HELPER_BUILD_DIR/HelperInfo.plist" \
    -o "$HELPER_BUILD_DIR/MartenTunHelper-$GO_HELPER_ARCH"
done
lipo -create "$HELPER_BUILD_DIR/MartenTunHelper-arm64" "$HELPER_BUILD_DIR/MartenTunHelper-amd64" -output "$HELPER_BUILD_DIR/MartenTunHelper"
lipo -create "$HELPER_BUILD_DIR/marten-tun-helper-arm64.dylib" "$HELPER_BUILD_DIR/marten-tun-helper-amd64.dylib" -output "$HELPER_BUILD_DIR/marten-tun-helper.dylib"
if [[ -n "${TARGET_BUILD_DIR:-}" && -n "${CONTENTS_FOLDER_PATH:-}" ]]; then
  CONTENTS_DIR="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH"
  mkdir -p "$CONTENTS_DIR/MacOS" "$CONTENTS_DIR/Frameworks"
  cp "$HELPER_BUILD_DIR/MartenTunHelper" "$CONTENTS_DIR/MacOS/MartenTunHelper"
  cp "$HELPER_BUILD_DIR/marten-tun-helper.dylib" "$CONTENTS_DIR/Frameworks/marten-tun-helper.dylib"
fi
