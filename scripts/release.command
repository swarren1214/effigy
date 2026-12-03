#!/usr/bin/env bash
# Double-click in Finder to publish a new Effigy release on GitHub. Copies of Effigy that are
# already installed find it within a few hours (or at once with Effigy → Check for Updates…),
# download it and offer "Relaunch to Update".
#
# Release notes: write scripts/RELEASE_NOTES.md first. Its first line names the version
# ("# Effigy 1.2.0"); the rest becomes the release notes. Without that file you're asked for
# the version and GitHub writes the notes from the commits. The file is deleted after a
# successful release (it's not tracked by git).
#
# Steps: set the version and build number, run the EffigyKit tests, build Effigy (Release,
# signed as usual), zip it, install it in /Applications, commit, tag vX.Y.Z, push, and create
# the GitHub release with Effigy-X.Y.Z.zip (what installed copies update from) and
# Effigy-X.Y.Z.dmg (for installing by hand) attached. Everything goes to build.log too.
cd "$(dirname "$0")/.."
REPO="swarren1214/effigy"
DD="build/DerivedData"
OUT="build/release"
NOTES_SOURCE="scripts/RELEASE_NOTES.md"
export GIT_TERMINAL_PROMPT=0
{
    set -o pipefail
    echo "=== Effigy release $(date) ==="
    fail() { echo; echo "RELEASE FAILED: $*"; echo "=== exit status: 1 ==="; exit 1; }

    git fetch -q origin || fail "couldn't reach GitHub"
    if [ -n "$(git rev-list HEAD..origin/main 2>/dev/null)" ]; then
        fail "GitHub has commits this Mac doesn't (pull first)"
    fi

    pbx="Effigy.xcodeproj/project.pbxproj"
    current=$(grep -m1 "MARKETING_VERSION" "$pbx" | sed -E 's/.*= *([^;]+);/\1/')

    # Version: from the notes file's first line, else ask (default: the next patch, or the
    # project's version if that was never released).
    version=""
    if [ -f "$NOTES_SOURCE" ]; then
        version=$(head -1 "$NOTES_SOURCE" | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -1)
    fi
    if [ -z "$version" ]; then
        if git ls-remote --tags origin "v$current" | grep -q .; then
            IFS=. read -r a b c <<< "$current"
            default="$a.${b:-0}.$(( ${c:-0} + 1 ))"
        else
            default="$current"
        fi
        version=$(osascript -e "text returned of (display dialog \"Version to release:\" default answer \"$default\" with title \"Release Effigy\")") \
            || fail "cancelled"
    fi
    [[ "$version" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || fail "\"$version\" isn't a version like 1.2.3"
    git ls-remote --tags origin "v$version" | grep -q . && fail "v$version is already released"
    echo "Releasing Effigy $version (was $current)"

    # Notes: the file minus its first line. Trailer lines (Co-Authored-By: …) go on the commit only.
    rm -rf "$OUT"; mkdir -p "$OUT"
    notes="$OUT/notes.md"
    trailers="$OUT/trailers.txt"
    : > "$trailers"
    if [ -f "$NOTES_SOURCE" ]; then
        tail -n +2 "$NOTES_SOURCE" | grep -vE '^(Co-Authored-By|Claude-Session):' | sed -e '/./,$!d' > "$notes"
        grep -E '^(Co-Authored-By|Claude-Session):' "$NOTES_SOURCE" > "$trailers" || true
    else
        : > "$notes"
    fi

    # Version and build number for the Mac and camera apps.
    build=$(( $(grep -m1 "CURRENT_PROJECT_VERSION" "$pbx" | sed -E 's/[^0-9]*([0-9]+).*/\1/') + 1 ))
    sed -i '' -E "s/MARKETING_VERSION = [^;]+;/MARKETING_VERSION = $version;/; s/CURRENT_PROJECT_VERSION = [^;]+;/CURRENT_PROJECT_VERSION = $build;/" "$pbx"
    echo "Version $version, build $build"

    echo
    echo "=== EffigyKit tests ==="
    swift test --package-path EffigyKit > "$OUT/tests.log" 2>&1 || { tail -30 "$OUT/tests.log"; fail "tests failed"; }
    grep -E "Test run with" "$OUT/tests.log" | tail -1

    echo
    echo "=== Build ==="
    xcodebuild -project Effigy.xcodeproj -scheme Effigy -configuration Release \
        -derivedDataPath "$DD" -allowProvisioningUpdates build > "$OUT/xcodebuild.log" 2>&1 \
        || { grep -E "error:" "$OUT/xcodebuild.log" | sort -u | head -20; fail "build failed"; }
    APP="$DD/Build/Products/Release/Effigy.app"
    built=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$APP/Contents/Info.plist")
    [ "$built" = "$version" ] || fail "the build says $built, not $version"
    codesign --verify --deep --strict "$APP" || fail "the app's signature doesn't verify"
    codesign -dv "$APP" 2>&1 | grep -E "Authority=Apple|TeamIdentifier" | head -2
    ZIP="$OUT/Effigy-$version.zip"
    ditto -c -k --keepParent "$APP" "$ZIP" || fail "couldn't zip the app"
    echo "Built $ZIP ($(du -h "$ZIP" | cut -f1))"
    # A disk image for people installing by hand: the app beside a shortcut to Applications.
    DMG="$OUT/Effigy-$version.dmg"
    stage=$(mktemp -d)
    cp -R "$APP" "$stage/" && ln -s /Applications "$stage/Applications"
    hdiutil create -volname "Effigy $version" -srcfolder "$stage" -ov -format UDZO "$DMG" > "$OUT/hdiutil.log" 2>&1 \
        || { tail -5 "$OUT/hdiutil.log"; fail "couldn't make the disk image"; }
    rm -rf "$stage"
    echo "Built $DMG ($(du -h "$DMG" | cut -f1))"

    osascript -e 'tell application "Effigy" to quit' >/dev/null 2>&1 || true
    sleep 1
    rm -rf /Applications/Effigy.app
    cp -R "$APP" /Applications/ && echo "Installed /Applications/Effigy.app"

    echo
    echo "=== Git ==="
    git add -A
    {
        echo "Effigy $version"
        if [ -s "$notes" ]; then echo; cat "$notes"; fi
        if [ -s "$trailers" ]; then echo; cat "$trailers"; fi
    } > "$OUT/commit.txt"
    git commit -q -F "$OUT/commit.txt" || echo "(nothing new to commit)"
    git tag -d "v$version" >/dev/null 2>&1 || true   # left over from a run that failed to push
    git tag -a "v$version" -m "Effigy $version" || fail "couldn't tag v$version"
    git push -q origin HEAD "v$version" || fail "git push failed — check you're signed in to GitHub (VS Code, GitHub Desktop or 'gh auth login'), then run this again"
    echo "Pushed $(git rev-parse --short HEAD) and v$version"

    echo
    echo "=== GitHub release ==="
    if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
        if [ -s "$notes" ]; then
            gh release create "v$version" "$ZIP" "$DMG" --repo "$REPO" --title "Effigy $version" --notes-file "$notes" \
                || fail "couldn't create the release"
        else
            gh release create "v$version" "$ZIP" "$DMG" --repo "$REPO" --title "Effigy $version" --generate-notes \
                || fail "couldn't create the release"
        fi
    else
        token=$(printf "protocol=https\nhost=github.com\n\n" | git credential fill 2>/dev/null | sed -n 's/^password=//p')
        [ -n "$token" ] || fail "no GitHub sign-in found for the release (install GitHub CLI: brew install gh, then gh auth login)"
        body=$(/usr/bin/python3 -c 'import json,sys
notes=open(sys.argv[3]).read().strip()
d={"tag_name":sys.argv[1],"name":sys.argv[2]}
if notes: d["body"]=notes
else: d["generate_release_notes"]=True
print(json.dumps(d))' "v$version" "Effigy $version" "$notes")
        resp=$(curl -fsS -X POST -H "Authorization: Bearer $token" -H "Accept: application/vnd.github+json" \
            "https://api.github.com/repos/$REPO/releases" -d "$body") || fail "couldn't create the release"
        upload=$(printf '%s' "$resp" | /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin)["upload_url"].split("{")[0])')
        curl -fsS -X POST -H "Authorization: Bearer $token" -H "Content-Type: application/zip" \
            --data-binary @"$ZIP" "$upload?name=Effigy-$version.zip" > /dev/null || fail "couldn't upload the app to the release"
        curl -fsS -X POST -H "Authorization: Bearer $token" -H "Content-Type: application/x-apple-diskimage" \
            --data-binary @"$DMG" "$upload?name=Effigy-$version.dmg" > /dev/null || fail "couldn't upload the disk image to the release"
    fi
    rm -f "$NOTES_SOURCE"
    echo "Released https://github.com/$REPO/releases/tag/v$version"
    echo
    echo "=== exit status: 0 ==="
} 2>&1 | tee build.log
echo
echo "Done. You can close this window."
