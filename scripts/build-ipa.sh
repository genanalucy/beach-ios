#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
if [[ "$(uname -s)" != Darwin ]]; then
  echo "需要 macOS 和 Xcode。其他系统可用 GitHub Actions，详见 BUILD.md。" >&2
  exit 1
fi

if [[ "${GITHUB_ACTIONS:-}" == true ]]; then
  bash integration/rotation/run.sh
fi

if ! xcrun metal -v >/dev/null 2>&1; then
  xcodebuild -downloadComponent MetalToolchain
fi
xcodegen generate
pod install

mkdir -p build
stage="$(mktemp -d "$PWD/build/ipa.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
archive="$stage/Beach.xcarchive"
xcodebuild archive \
  -workspace Beach.xcworkspace \
  -scheme Beach \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -archivePath "$archive" \
  -derivedDataPath "$PWD/build/DerivedData" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=""

app="$archive/Products/Applications/Beach.app"
for resource in mpv-ca.pem Anime4K_Upscale_CNN_x2_S.glsl; do
  if [[ ! -s "$app/$resource" ]]; then
    echo "缺少 MPV 资源 $resource" >&2
    exit 1
  fi
done
plutil -lint -- "$app/Info.plist"
xcrun lipo "$app/Beach" -verify_arch arm64
mkdir "$stage/Payload"
ditto "$app" "$stage/Payload/Beach.app"
ditto -c -k --norsrc --keepParent "$stage/Payload" "$stage/Beach-unsigned.ipa"
unzip -tq "$stage/Beach-unsigned.ipa"
mv "$stage/Beach-unsigned.ipa" build/
echo "未签名 IPA 已生成于 $PWD/build/Beach-unsigned.ipa"
