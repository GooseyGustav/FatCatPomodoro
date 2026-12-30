#!/usr/bin/env bash
# =============================================================================
# ship.sh — release FatCatPomodoro to every existing user, in one command
#
#   ./scripts/ship.sh            next patch version (1.0.0 → 1.0.1)
#   ./scripts/ship.sh 1.1.0      a version you choose
#   ./scripts/ship.sh --no-publish [version]   build and sign, but upload nothing
#
# It picks the next build number, builds, notarizes, signs for Sparkle, uploads,
# publishes, and checks what the server really serves. Installed apps then
# download the update at their next daily check and install it by themselves.
#
# Every release gets a new version AND a new build number, even a small fix:
# Sparkle ignores a build number it has already seen, and the server lets
# browsers and proxies cache each DMG address for a year.
#
# Needs, on this Mac: the Developer ID certificate, the notarytool profile
# "FatCatPomodoro-notarize", the Sparkle private key, and SSH access to the server.
#
# Optional environment:
#   RELEASE_HOST     SSH target                     (dev@dl.asifthatworks.com)
#   SPARKLE_ACCOUNT  keychain account of the Sparkle key
#   SPARKLE_KEY_FILE private key file, instead of the keychain
#   SIGN_UPDATE      path to Sparkle's sign_update
# =============================================================================
set -euo pipefail

PRODUCT="fatcatpomodoro"
NAME="FatCatPomodoro"
MIN_MACOS="14.0"
INFO_PLIST="Sources/FatCatPomodoro/Info.plist"
VERSION_FILES=(project.yml FatCatPomodoro.xcodeproj/project.pbxproj)

HOST="${RELEASE_HOST:-dev@dl.asifthatworks.com}"
DROP="/home/dev/dl-drop"
FEED="https://dl.asifthatworks.com/$PRODUCT"

cd "$(dirname "${BASH_SOURCE[0]}")/.."

# Builds, notarizes and staples the disk image; sets DMG.
build_dmg() {
    export NOTARYTOOL_KEYCHAIN_PROFILE="${NOTARYTOOL_KEYCHAIN_PROFILE:-FatCatPomodoro-notarize}"
    DMG="build/$NAME-$VERSION.dmg"
    ./scripts/build_archive.sh
    ./scripts/notarize.sh
    ./scripts/make_dmg.sh
    ./scripts/notarize.sh "$DMG"
}

fail() { echo "❌  $*" >&2; exit 1; }
fetch() { curl -fsS -H 'Cache-Control: no-cache' "$@"; }

PUBLISH=1
if [ "${1:-}" = "--no-publish" ]; then PUBLISH=0; shift; fi
REQUESTED="${1:-}"

# ── Which version is this? ───────────────────────────────────────────────────
[ -z "$(git status --porcelain --untracked-files=no)" ] \
    || fail "Uncommitted changes. Commit them first, so the release can be rebuilt later."

LATEST="$(fetch "$FEED/latest.json")" || fail "Can't read $FEED/latest.json"
PROJECT_VERSION="$(sed -nE 's/^ *MARKETING_VERSION: *"?([0-9.]+)"?.*/\1/p' project.yml | head -1)"
PROJECT_BUILD="$(sed -nE 's/^ *CURRENT_PROJECT_VERSION: *"?([0-9]+)"?.*/\1/p' project.yml | head -1)"

NEXT="$(python3 - "$LATEST" "$PROJECT_VERSION" "$PROJECT_BUILD" "$REQUESTED" <<'PY'
import json, re, sys
live, project, project_build, requested = json.loads(sys.argv[1]), sys.argv[2], int(sys.argv[3]), sys.argv[4]
def key(v):
    if not re.fullmatch(r"\d+(\.\d+){1,2}", v):
        sys.exit(f"❌  Not a version number: {v!r}")
    return tuple(int(x) for x in (v.split(".") + ["0"])[:3])
if key(project) < key(live["version"]) or project_build < live["build"]:
    sys.exit(f"❌  This checkout is {project} ({project_build}), older than the live {live['version']} ({live['build']}). Pull or push the newer source first.")
if requested:
    version = requested
    if key(version) <= key(live["version"]):
        sys.exit(f"❌  {version} is not newer than the live {live['version']}.")
else:
    major, minor, patch = key(project)
    version = f"{major}.{minor}.{patch + 1}"
print(version, project_build + 1)
PY
)"
VERSION="${NEXT% *}"
BUILD="${NEXT#* }"
echo "▶ $NAME $VERSION (build $BUILD); live now: $(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(d["version"], "build", d["build"])' "$LATEST")"

if [ "$PUBLISH" = 1 ]; then
    ssh -o BatchMode=yes "$HOST" "test -x $DROP/publish-release.sh" \
        || fail "Can't reach the publish script on $HOST. Set RELEASE_HOST to the SSH name you use for the server."
fi

# ── Build ────────────────────────────────────────────────────────────────────
# Put the version files back if anything fails before the update is live.
trap 'git checkout -q -- "${VERSION_FILES[@]}"' EXIT
for file in "${VERSION_FILES[@]}"; do
    sed -E -i.bak \
        -e "s/(MARKETING_VERSION(: *\"?| = ))[0-9.]+/\\1$VERSION/" \
        -e "s/(CURRENT_PROJECT_VERSION(: *\"?| = ))[0-9]+/\\1$BUILD/" "$file"
    rm -f "$file.bak"
done

build_dmg
[ -f "$DMG" ] || fail "No disk image at $DMG"

# ── Sign for Sparkle, and prove installed apps will accept it ────────────────
SIGN_UPDATE="${SIGN_UPDATE:-$(find "$HOME/Library/Developer/Xcode/DerivedData" .build \
    -path '*/artifacts/*/Sparkle/bin/sign_update' -type f 2>/dev/null | head -1 || true)}"
[ -x "$SIGN_UPDATE" ] || fail "Sparkle's sign_update not found. Set SIGN_UPDATE to its path."

PUBLIC_KEY="$(python3 -c 'import plistlib,sys; print(plistlib.load(open(sys.argv[1],"rb"))["SUPublicEDKey"])' "$INFO_PLIST")"

signature_is_valid() {
    swift - "$PUBLIC_KEY" "$1" "$DMG" <<'SWIFT'
import CryptoKit
import Foundation
let args = CommandLine.arguments.suffix(3).map { $0 }
guard let key = Data(base64Encoded: args[0]), let signature = Data(base64Encoded: args[1]),
      let file = FileManager.default.contents(atPath: args[2]),
      let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: key),
      publicKey.isValidSignature(signature, for: file) else { exit(1) }
SWIFT
}

SIGNATURE=""
if [ -n "${SPARKLE_KEY_FILE:-}" ]; then
    CANDIDATE="$("$SIGN_UPDATE" -p --ed-key-file "$SPARKLE_KEY_FILE" "$DMG")"
    signature_is_valid "$CANDIDATE" && SIGNATURE="$CANDIDATE"
else
    # Each app has its own key, so use the account whose key matches this app.
    for account in ${SPARKLE_ACCOUNT:-$PRODUCT $NAME ed25519}; do
        CANDIDATE="$("$SIGN_UPDATE" -p --account "$account" "$DMG" 2>/dev/null)" || continue
        if signature_is_valid "$CANDIDATE"; then SIGNATURE="$CANDIDATE"; break; fi
    done
fi
[ -n "$SIGNATURE" ] || fail "No Sparkle key here matches SUPublicEDKey in $INFO_PLIST. Set SPARKLE_ACCOUNT or SPARKLE_KEY_FILE."

SHA="$(shasum -a 256 "$DMG" | awk '{print $1}')"
MANIFEST="${DMG%.dmg}.release.json"
printf '{"product":"%s","version":"%s","build":%s,"min_macos":"%s","sha256":"%s","edSignature":"%s","notarized":true}\n' \
    "$PRODUCT" "$VERSION" "$BUILD" "$MIN_MACOS" "$SHA" "$SIGNATURE" > "$MANIFEST"
echo "✓ Signed: $DMG"

if [ "$PUBLISH" = 0 ]; then
    echo "Nothing uploaded (--no-publish). The version files are back to $PROJECT_VERSION ($PROJECT_BUILD)."
    exit 0
fi

# ── Publish ──────────────────────────────────────────────────────────────────
REMOTE="$DROP/$PRODUCT/$NAME-$VERSION"
scp -q "$DMG" "$HOST:$REMOTE.dmg"
scp -q "$MANIFEST" "$HOST:$REMOTE.release.json"
ssh "$HOST" "$DROP/publish-release.sh --dmg $REMOTE.dmg --verify-only && $DROP/publish-release.sh --dmg $REMOTE.dmg"

# The update is out from here on, so keep the new version numbers.
trap - EXIT
git commit -q -m "Release $VERSION (build $BUILD)" -- "${VERSION_FILES[@]}"
git tag "v$VERSION"

# ── Check what users get ─────────────────────────────────────────────────────
APPCAST="$(fetch "$FEED/appcast.xml")"
SERVED="$(python3 - "$APPCAST" <<'PY'
import sys, xml.etree.ElementTree as ET
S = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
item = ET.fromstring(sys.argv[1].encode()).find("channel/item")
enclosure = item.find("enclosure")
print(enclosure.get(S + "version") or item.findtext(S + "version"), enclosure.get(S + "edSignature"), enclosure.get("url"))
PY
)"
[ "$SERVED" = "$BUILD $SIGNATURE $FEED/$NAME-$VERSION.dmg" ] \
    || fail "Published, but the live feed is not what was sent: $SERVED"
SERVED_SHA="$(fetch "$FEED/$NAME-$VERSION.dmg" | shasum -a 256 | awk '{print $1}')"
[ "$SERVED_SHA" = "$SHA" ] || fail "Published, but the served DMG differs: $SERVED_SHA"

echo "✅  $NAME $VERSION (build $BUILD) is live. Installed apps pick it up within a day."
echo "    Now run: git push && git push origin v$VERSION"
