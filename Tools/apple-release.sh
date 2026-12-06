#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
build="$root/.build"
out="$build/assembled"
mkdir -p "$build" "$out" "$build/tools"
export PAROLU_BUILD="$build"
finish() {
  local status=$?
  if [[ "$status" != 0 && ! -f "$out/release-info.json" && -f "$build/checks.tsv" ]]; then
    python3 Tools/release_checks.py partial-manifest || true
  fi
  return "$status"
}
trap finish EXIT

# Use the stable, preinstalled default Xcode on the pinned runner image.
xcodebuild -version | tee "$build/xcode.txt"
xcodebuild -showsdks
xcrun simctl list devices available -j > "$build/devices.json"
python3 Tools/release_checks.py prepare
xcodegen="$build/tools/xcodegen/bin/xcodegen"
if [[ ! -x "$xcodegen" ]]; then
  curl -fsSL --retry 3 https://github.com/yonaskolb/XcodeGen/releases/download/2.44.1/xcodegen.zip -o "$build/tools/xcodegen.zip"
  printf '%s  %s\n' a2e905fb68446e9bb4008cdfe2e13e3f176d0cbcca828b71770f8e53fca91b73 "$build/tools/xcodegen.zip" | shasum -c -a 256
  ditto -x -k "$build/tools/xcodegen.zip" "$build/tools"
fi
"$xcodegen" generate --spec project.yml
xcodebuild -list -project Parolu.xcodeproj
common=(-project Parolu.xcodeproj -clonedSourcePackagesDirPath "$build/packages" COMPILER_INDEX_STORE_ENABLE=NO)
status="$build/checks.tsv"
: > "$status"
mark() { printf '%s\t%s\n' "$1" "$2" >> "$status"; }
diagnose() {
  grep -E '(error:|failed:|XCTAssert|Test Case .* (failed|passed)|Undefined symbols)' "$1" | cut -c 1-400 || true
  tail -n 26 "$1"
}

# Run the targeted reference/feature verification before creating distribution packages.
xcodebuild "${common[@]}" -scheme Parolu-macOS -configuration Debug \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$build/mac-tests" \
  -resultBundlePath "$build/mac-core.xcresult" -parallel-testing-enabled NO \
  -only-testing:ParoluMacTests test CODE_SIGNING_ALLOWED=NO > "$build/mac-core.log" 2>&1 || {
    diagnose "$build/mac-core.log"; exit 1;
  }
grep -E '(Test Case .* passed|Executed [0-9]+ tests)' "$build/mac-core.log" | cut -c 1-400 || true
mark macOSCore passed

capture() {
  local platform="$1" scheme="$2" destination="$3" test="$4" derived="$5" action="$6"
  local result="$build/$platform.xcresult"
  if xcodebuild "${common[@]}" -scheme "$scheme" -configuration Debug -destination "$destination" -derivedDataPath "$derived" \
    -only-testing:"$test" -parallel-testing-enabled NO -resultBundlePath "$result" \
    "$action" CODE_SIGNING_ALLOWED=NO > "$build/$platform.log" 2>&1; then
    :
  else
    diagnose "$build/$platform.log"
    mark "$platform" failed
    local diagnostics="$build/attachments-$platform"
    mkdir -p "$diagnostics"
    if xcrun xcresulttool export attachments --path "$result" --output-path "$diagnostics"; then
      python3 Tools/release_checks.py screenshots "$platform" "$diagnostics" || true
      python3 Tools/release_checks.py ui-diagnostics "$diagnostics" || true
    fi
    return 1
  fi
  local attachments="$build/attachments-$platform"
  mkdir -p "$attachments"
  if ! xcrun xcresulttool export attachments --path "$result" --output-path "$attachments" ||
    ! python3 Tools/release_checks.py screenshots "$platform" "$attachments"; then
    mark "$platform" screenshot-export-failed
    return 1
  fi
  mark "$platform" passed
}
mac_ui_failed=0
capture macOS Parolu-macOS 'platform=macOS,arch=arm64' ParoluMacUI "$build/mac-tests" test || mac_ui_failed=1
ui_failed=0
if xcodebuild "${common[@]}" -scheme Parolu-iOS -configuration Debug -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath "$build/mobile-tests" -only-testing:ParoluMobileUI build-for-testing \
  ARCHS=arm64 CODE_SIGNING_ALLOWED=NO > "$build/mobile-simulator.log" 2>&1; then
  if ! python3 Tools/release_checks.py destinations > "$build/sim-destinations.tsv"; then
    mark simulatorDestinations incomplete
    ui_failed=1
  fi
  while IFS=$'\t' read -r platform device name; do
    printf '%s destination: %s (%s)\n' "$platform" "$name" "$device"
    if ! xcrun simctl boot "$device" && ! xcrun simctl list devices booted | grep -q "$device"; then
      mark "$platform" simulator-boot-failed
      ui_failed=1
      continue
    fi
    if ! xcrun simctl bootstatus "$device" -b; then
      mark "$platform" simulator-boot-failed
      ui_failed=1
      continue
    fi
    xcrun simctl status_bar "$device" override --time '9:41' --dataNetwork wifi --wifiMode active --wifiBars 3 --batteryState discharging --batteryLevel 100 || true
    capture "$platform" Parolu-iOS "platform=iOS Simulator,id=$device" ParoluMobileUI "$build/mobile-tests" test-without-building || ui_failed=1
    xcrun simctl shutdown "$device" || true
  done < "$build/sim-destinations.tsv"
else
  diagnose "$build/mobile-simulator.log"
  mark iPhone simulator-build-failed
  mark iPad simulator-build-failed
  ui_failed=1
fi

package_mac() (
  set -e
  xcodebuild "${common[@]}" -scheme Parolu-macOS -configuration Release -destination 'generic/platform=macOS' \
    -derivedDataPath "$build/mac-release" build CODE_SIGNING_ALLOWED=NO > "$build/mac-release.log" 2>&1 || {
      diagnose "$build/mac-release.log"; exit 1;
    }
  mac="$build/mac-release/Build/Products/Release/Parolu.app"
  # Xcode can strip the development headers and module maps from embedded frameworks.
  # Sign the runtime copies after embedding, before signing their containing app.
  for framework in "$mac/Contents/Frameworks/"*.framework "$mac/Contents/Frameworks/"*.dylib; do
    [[ -e "$framework" ]] || continue
    codesign --force --sign - "$framework"
  done
  codesign --force --sign - --entitlements Config/VeraMac.entitlements "$mac/Contents/PlugIns/Vera.appex"
  codesign --force --sign - "$mac"
  codesign --verify --deep --strict --verbose=2 "$mac"
  stage="$build/dmg-root"
  mkdir "$stage"
  ditto "$mac" "$stage/Parolu.app"
  ln -s /Applications "$stage/Applications"
  hdiutil create -quiet -volname 'Parolu!' -srcfolder "$stage" -fs HFS+ -format UDZO "$out/Parolu-macOS.dmg"
  mount="$build/dmg-mounted"
  mkdir "$mount"
  trap 'hdiutil detach "$mount" >/dev/null 2>&1 || true' EXIT
  hdiutil attach -readonly -nobrowse -mountpoint "$mount" "$out/Parolu-macOS.dmg"
  python3 Tools/release_checks.py validate macOS "$mount/Parolu.app"

  exe="$mount/Parolu.app/Contents/MacOS/Parolu"
  "$exe" --parolu-ui-test > "$build/packaged-app.log" 2>&1 &
  app_pid=$!
  sleep 4
  if ! kill -0 "$app_pid" 2>/dev/null; then
    cat "$build/packaged-app.log"
    exit 1
  fi
  kill -TERM "$app_pid"
  wait "$app_pid" || true
  mark packagedMacLaunch passed
)

package_mobile() (
  set -e
  xcodebuild "${common[@]}" -scheme Parolu-iOS -configuration Release -destination 'generic/platform=iOS' \
    -derivedDataPath "$build/mobile-release" build ARCHS=arm64 CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO > "$build/mobile-release.log" 2>&1 || {
      diagnose "$build/mobile-release.log"; exit 1;
    }
  mobile="$build/mobile-release/Build/Products/Release-iphoneos/Parolu.app"
  payload="$build/ipa-root/Payload"
  mkdir -p "$payload"
  ditto "$mobile" "$payload/Parolu.app"
  ditto -c -k --keepParent "$payload" "$out/Parolu-iOS-iPadOS.ipa"
  # Re-extract the produced IPA so validation uses the actual ZIP rather than the staged app.
  mkdir "$build/ipa-verify"
  ditto -x -k "$out/Parolu-iOS-iPadOS.ipa" "$build/ipa-verify"
  python3 Tools/release_checks.py validate iOS-iPadOS "$build/ipa-verify/Payload/Parolu.app"
  mark packagedMobileValidation passed
)

# Package the platforms independently so a failure cannot hide the other bundle's result.
set +e
if [[ "$mac_ui_failed" == 0 ]]; then
  package_mac
  if [[ "$?" != 0 ]]; then
    mark packagedMacValidation failed
    mac_ui_failed=1
  fi
fi
if [[ "$ui_failed" == 0 ]]; then
  package_mobile
  if [[ "$?" != 0 ]]; then
    mark packagedMobileValidation failed
    ui_failed=1
  fi
fi
set -e
if [[ "$mac_ui_failed" != 0 || "$ui_failed" != 0 ]]; then exit 1; fi
python3 Tools/release_checks.py manifest
