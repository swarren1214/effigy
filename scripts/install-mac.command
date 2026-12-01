#!/usr/bin/env bash
# Double-click in Finder to build the Effigy Mac app and install it in /Applications.
# Output also goes to build.log so Claude can read any errors.
cd "$(dirname "$0")/.."
DD="build/DerivedData"
{
    echo "=== Effigy Mac install $(date) ==="
    status=0
    xcodebuild -project Effigy.xcodeproj -scheme Effigy -configuration Release \
        -derivedDataPath "$DD" -allowProvisioningUpdates build 2>&1 | grep -E "error:|BUILD|Signing|\*\*"; status=${PIPESTATUS[0]}
    if [ "$status" -ne 0 ]; then
        echo "(retrying with a local signature)"
        xcodebuild -project Effigy.xcodeproj -scheme Effigy -configuration Release \
            -derivedDataPath "$DD" CODE_SIGN_IDENTITY="-" CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM="" build 2>&1 \
            | grep -E "error:|BUILD|\*\*"; status=${PIPESTATUS[0]}
    fi
    if [ "$status" -eq 0 ]; then
        osascript -e 'tell application "Effigy" to quit' >/dev/null 2>&1 || true
        sleep 1
        rm -rf /Applications/Effigy.app
        cp -R "$DD/Build/Products/Release/Effigy.app" /Applications/ && echo "Installed /Applications/Effigy.app"
        open /Applications/Effigy.app
    else
        echo "Build failed — nothing installed."
    fi
    echo "=== exit status: $status ==="
} 2>&1 | tee build.log
echo
echo "Done. You can close this window."
