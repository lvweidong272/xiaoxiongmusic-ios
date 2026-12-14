#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
output="$PWD/build"
derived="$output/DerivedData"
project=(-project BearMusic.xcodeproj -scheme BearMusic -derivedDataPath "$derived")
carplay=${CARPLAY:-0}
case "$carplay" in
    0) ipa=BearMusic-unsigned.ipa ;;
    1) ipa=BearMusic-CarPlay-unsigned.ipa ;;
    *) echo "CARPLAY must be 0 or 1" >&2; exit 2 ;;
esac

xcodebuild -version
plutil -lint Config/Info.plist

# Match the active Xcode even when multiple runtimes are installed.
sdk=$(xcrun --sdk iphonesimulator --show-sdk-version)
device=$(xcrun simctl list devices available --json | python3 -c '
import json, re, sys

sdk = tuple(map(int, sys.argv[1].split(".")[:2]))
choices = []
for runtime, devices in json.load(sys.stdin)["devices"].items():
    match = re.search(r"\.iOS-(\d+)-(\d+)", runtime)
    if not match:
        continue
    version = tuple(map(int, match.groups()))
    if (17, 0) <= version <= sdk:
        for item in devices:
            if item["name"].startswith("iPhone") and item.get("isAvailable", True):
                choices.append((version, item["name"] == "iPhone 17 Pro Max", item["name"], item["udid"]))
if not choices:
    sys.exit("No compatible iPhone simulator. Install an iOS 17+ runtime in Xcode.")
version, _, name, udid = max(choices)
print(f"Testing on {name}, iOS {version[0]}.{version[1]}", file=sys.stderr)
print(udid)
' "$sdk")

xcodebuild "${project[@]}" -configuration Debug \
    -destination "platform=iOS Simulator,id=$device" \
    -parallel-testing-enabled NO test

# Only the opt-in preview tag captures the freshly installed app on a hosted simulator.
if [[ "${CAPTURE_PREVIEW:-0}" == 1 ]]; then
    xcrun simctl bootstatus "$device" -b
    xcrun simctl install "$device" "$derived/Build/Products/Debug-iphonesimulator/BearMusic.app"
    container=$(xcrun simctl get_app_container "$device" com.xiaoxiong.music data)
    [[ -d "$container/Library" ]]
    for view in Player Sources Radio Library Lyrics Search; do
        name=$(echo "$view" | tr '[:upper:]' '[:lower:]')
        marker="$container/Library/Caches/BearMusicPreview.$name"
        rm -f "$marker"
        xcrun simctl launch --terminate-running-process "$device" com.xiaoxiong.music -preview "$name"
        for ((attempt=0; attempt<65; attempt++)); do
            if [[ -s "$marker" ]]; then break; fi
            sleep 1
        done
        if [[ ! -s "$marker" ]]; then
            echo "Expected $name preview to be ready before capture" >&2
            exit 1
        fi
        sleep 2
        xcrun simctl io "$device" screenshot "$output/$view.png"
    done
fi

# Keep the normal SwiftUI manifest untouched. Only the device build gets this scene.
mkdir -p "$output"
stage=$(mktemp -d "$output/.package.XXXXXX")
trap 'rm -rf -- "$stage"' EXIT
release=(CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO)
role=CPTemplateApplicationSceneSessionRoleApplication
if [[ "$carplay" == 1 ]]; then
    python3 - "$stage/Info.plist" "$role" <<'PY'
from pathlib import Path
import plistlib, sys

info = plistlib.loads(Path("Config/Info.plist").read_bytes())
manifest = info["UIApplicationSceneManifest"]
manifest["UIApplicationSupportsMultipleScenes"] = True
manifest["UISceneConfigurations"][sys.argv[2]] = [{
    "UISceneClassName": "CPTemplateApplicationScene",
    "UISceneConfigurationName": "BearMusicCarPlay",
    "UISceneDelegateClassName": "$(PRODUCT_MODULE_NAME).CarPlaySceneDelegate",
}]
Path(sys.argv[1]).write_bytes(plistlib.dumps(info, sort_keys=False))
PY
    release+=("INFOPLIST_FILE=${stage#"$PWD/"}/Info.plist")
fi

# No Apple account, provisioning profile or signing key is required for this build.
xcodebuild "${project[@]}" -configuration Release \
    -destination "generic/platform=iOS" \
    "${release[@]}" build

app="$derived/Build/Products/Release-iphoneos/BearMusic.app"
plutil -lint "$app/Info.plist"
if [[ "$(plutil -extract CFBundleSupportedPlatforms.0 raw -o - "$app/Info.plist")" != "iPhoneOS" ||
      ! -x "$app/BearMusic" || -e "$app/embedded.mobileprovision" || -e "$app/_CodeSignature" ]]; then
    echo "Expected an unsigned iPhone app in $app" >&2
    exit 1
fi
key="UIApplicationSceneManifest.UISceneConfigurations.$role.0.UISceneDelegateClassName"
if ! delegate=$(plutil -extract "$key" raw -o - "$app/Info.plist" 2>/dev/null); then
    delegate=""
fi
if [[ "$carplay" == 1 && "$delegate" != "BearMusic.CarPlaySceneDelegate" ]] ||
   [[ "$carplay" == 0 && -n "$delegate" ]]; then
    echo "Unexpected CarPlay scene in the built Info.plist (CARPLAY=$carplay)" >&2
    exit 1
fi

# Use a fresh Payload every time, so a previous build cannot leave files in the IPA.
mkdir "$stage/Payload"
ditto "$app" "$stage/Payload/BearMusic.app"
ditto -c -k --norsrc --keepParent "$stage/Payload" "$stage/$ipa"
unzip -tq "$stage/$ipa"
# Check the device payload itself. A simulator build can have different launch resources.
python3 - "$stage/$ipa" <<'PY'
import plistlib, sys, zipfile

app = "Payload/BearMusic.app/"
with zipfile.ZipFile(sys.argv[1]) as ipa:
    info = plistlib.loads(ipa.read(app + "Info.plist"))
    other = {"UILaunchScreen", "UILaunchScreens", "UILaunchStoryboards", "UILaunchImages"}
    if info.get("UILaunchStoryboardName") != "LaunchScreen" or other.intersection(info):
        sys.exit("Expected one launch storyboard named LaunchScreen in the device Info.plist")
    bundles = (app + "LaunchScreen.storyboardc/", app + "Base.lproj/LaunchScreen.storyboardc/")
    if not any(item.filename.startswith(bundles) and item.file_size > 0 for item in ipa.infolist()):
        sys.exit("Missing compiled LaunchScreen.storyboardc in the device IPA")
PY
mv "$stage/$ipa" "$output/"
shasum -a 256 "$output/$ipa"
