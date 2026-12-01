#!/usr/bin/env bash
# Double-click in Finder to test, build and install Effigy, and build Effigy Camera
# (installed on any iPhone or iPad plugged in by USB and unlocked).
# Everything is also written to build.log so Claude can read the result.
cd "$(dirname "$0")/.."
DD="build/DerivedData"
{
    echo "=== Effigy build $(date) ==="
    sw_vers
    xcodebuild -version
    status=0

    echo
    echo "=== EffigyKit tests ==="
    swift test --package-path EffigyKit 2>&1 || status=$?

    echo
    echo "=== UnrealDrop tests (shared with Reliquary) ==="
    swift test --package-path ../unreal-drop 2>&1 || status=$?

    if [ -d ../reliquary ]; then
        echo
        echo "=== Reliquary (uses UnrealDrop) ==="
        swift build --package-path ../reliquary 2>&1 || status=$?
    fi

    echo
    echo "=== Effigy (Mac) ==="
    xcodebuild -project Effigy.xcodeproj -scheme Effigy -configuration Release \
        -derivedDataPath "$DD" -allowProvisioningUpdates build 2>&1 | grep -E "error:|warning: .*(deprecated|unused)|BUILD|Signing|\*\*" ; mac=${PIPESTATUS[0]}
    if [ "$mac" -ne 0 ]; then
        echo "(retrying with a local signature)"
        xcodebuild -project Effigy.xcodeproj -scheme Effigy -configuration Release \
            -derivedDataPath "$DD" CODE_SIGN_IDENTITY="-" CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM="" build 2>&1 \
            | grep -E "error:|BUILD|\*\*"; mac=${PIPESTATUS[0]}
    fi
    if [ "$mac" -eq 0 ]; then
        osascript -e 'tell application "Effigy" to quit' >/dev/null 2>&1 || true
        rm -rf /Applications/Effigy.app
        cp -R "$DD/Build/Products/Release/Effigy.app" /Applications/ && echo "Installed /Applications/Effigy.app"
    else
        status=$mac
    fi

    echo
    echo "=== Effigy Camera (iPhone and iPad) ==="
    xcodebuild -project Effigy.xcodeproj -scheme EffigyCamera -configuration Debug \
        -destination 'generic/platform=iOS' -derivedDataPath "$DD" -allowProvisioningUpdates build 2>&1 \
        | grep -E "error:|BUILD|Signing|\*\*"; ios=${PIPESTATUS[0]}
    if [ "$ios" -eq 0 ]; then
        APP="$DD/Build/Products/Debug-iphoneos/EffigyCamera.app"
        # Connected iPhones and iPads, by identifier (names can contain spaces).
        tmp=$(mktemp)
        xcrun devicectl list devices --json-output "$tmp" >/dev/null 2>&1
        devices=$(/usr/bin/python3 -c '
import json, sys
try:
    data = json.load(open(sys.argv[1]))
except Exception:
    sys.exit()
for d in data.get("result", {}).get("devices", []):
    kind = d.get("hardwareProperties", {}).get("deviceType", "")
    paired = d.get("connectionProperties", {}).get("pairingState") == "paired"
    if kind in ("iPhone", "iPad") and paired:
        print(d.get("identifier"))
' "$tmp")
        rm -f "$tmp"
        if [ -z "$devices" ]; then
            echo "No paired iPhone or iPad found — plug one in, unlock it and run this again to install."
        fi
        for d in $devices; do
            echo "Installing on $d"
            xcrun devicectl device install app --device "$d" "$APP" 2>&1 | tail -2
        done
    else
        [ "$status" -eq 0 ] && status=$ios
    fi

    echo
    echo "=== exit status: $status ==="
} 2>&1 | tee build.log
echo
echo "Done. You can close this window."
