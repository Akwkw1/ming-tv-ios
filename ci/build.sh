#!/usr/bin/env bash
set -euo pipefail

git config user.email "ci@users.noreply.github.com"
git config user.name "ci"

if git apply --check fix.patch 2>/dev/null; then
  git apply fix.patch
  echo "patch applied"
elif git apply --check -R fix.patch 2>/dev/null; then
  echo "patch already applied"
elif git apply -3 fix.patch; then
  echo "patch applied with 3way"
else
  echo "::error::fix.patch failed to apply"; exit 1
fi
git --no-pager diff --stat

brew install xcodegen
cd ios
xcodegen generate
set -o pipefail
xcodebuild -project MingTV.xcodeproj -scheme MingTV -configuration Release \
  -sdk iphoneos -derivedDataPath build \
  CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO \
  clean build 2>&1 | tee build.log | tail -n 80
cd ..

APP=$(find ios/build/Build/Products/Release-iphoneos -maxdepth 1 -name "*.app" | head -1)
echo "app=$APP"
[ -n "$APP" ] || { echo "::error::no .app produced"; exit 1; }

rm -rf Payload && mkdir -p Payload
cp -R "$APP" Payload/
zip -qry MingTV-unsigned.ipa Payload
ls -lh MingTV-unsigned.ipa
shasum -a 256 MingTV-unsigned.ipa

TAG="build-${GITHUB_RUN_NUMBER:-manual}"
if [ -n "${GH_TOKEN:-}" ]; then
  gh release create "$TAG" MingTV-unsigned.ipa -R "$GITHUB_REPOSITORY" \
    -t "MingTV 1.1.2 未签名 IPA (${TAG})" \
    -n "iPad 全屏退出修复: 全屏状态改由按钮/布局状态驱动, 不再依赖被系统拒绝的转屏请求。"
fi
