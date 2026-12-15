#!/bin/bash
# Build a Clawban release, sign it for Sparkle and publish it as a GitHub release that installed copies update from.
#
#   scripts/publish-update.sh --dry-run   build, sign and write the appcast into dist/; upload nothing
#   scripts/publish-update.sh             the same, then create the GitHub release (zip + appcast.xml)
#
# Installed release builds check https://github.com/<repo>/releases/latest/download/appcast.xml every 30 min, so the
# newest release's appcast.xml is the feed. Local builds (scripts/install.sh) never self-update.
#
# Normally run by CI on every push to main (docs/releasing.md); run it by hand only when the runner is down.
#
# Needs: xcodegen, xcodebuild, gh (logged in or GH_TOKEN, for the real run), and the Sparkle signing key: either the
# file ~/.clawban-release/sparkle-ed25519.key (override with CLAWBAN_SPARKLE_KEY_FILE) or the key "clawban" in the
# login keychain (made once with Sparkle's `generate_keys --account clawban`; export it with `generate_keys --account clawban -x FILE`).
# Signs with the project's Apple Development identity so the Keychain keeps trusting the app across updates.
# Version: 0.1.<commit count>; build number: UTC timestamp (Sparkle orders updates by it).
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD

DRY_RUN=0
[ "${1:-}" = "--dry-run" ] && DRY_RUN=1
REPO=${CLAWBAN_RELEASES_REPO:-sidpremkumar/clawban}
APP=Clawban
say() { printf '\n==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

for tool in xcodegen xcodebuild ditto git; do command -v "$tool" >/dev/null || die "$tool not found"; done
[ "$DRY_RUN" = 1 ] || { command -v gh >/dev/null && gh auth status >/dev/null 2>&1 || die "gh isn't logged in (gh auth login)"; }
if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
  echo "note: uncommitted changes are in the build; commit and push first for a release you can trace" >&2
fi
if [ "$DRY_RUN" = 0 ]; then
  git fetch origin --quiet
  [ -n "$(git branch -r --contains HEAD 2>/dev/null)" ] || die "HEAD isn't on origin. Push it first so the release points at public source."
fi

SHA=$(git rev-parse --short HEAD)
VERSION="0.1.$(git rev-list --count HEAD)"
BUILD=$(date -u +%Y%m%d%H%M)
TAG="v$VERSION"
ZIP="$APP-$VERSION.zip"
DIST=$ROOT/dist
DD=$ROOT/build/ReleaseDD
rm -rf "$DIST" && mkdir -p "$DIST"

say "Building $APP $VERSION ($BUILD) from $SHA"
xcodegen generate --quiet
xcodebuild -project Clawban.xcodeproj -scheme Clawban -configuration Release -derivedDataPath "$DD" \
  MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD" CLAWBAN_UPDATES_ENABLED=YES build -quiet
APP_PATH=$DD/Build/Products/Release/$APP.app
[ -d "$APP_PATH" ] || die "build produced no $APP.app"
codesign --verify --deep --strict "$APP_PATH" || die "signature check failed"
[ "$(/usr/libexec/PlistBuddy -c 'Print :ClawbanUpdatesEnabled' "$APP_PATH/Contents/Info.plist")" = YES ] || die "updates flag missing from the build"

say "Packaging $ZIP"
ditto -c -k --sequesterRsrc --keepParent "$APP_PATH" "$DIST/$ZIP"

SIGN=$DD/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update
[ -x "$SIGN" ] || die "sign_update not found at $SIGN"
# The Sparkle key comes from a file when there is one (the CI runner: no keychain prompt can block it), else the keychain.
KEY_FILE=${CLAWBAN_SPARKLE_KEY_FILE:-$HOME/.clawban-release/sparkle-ed25519.key}
if [ -f "$KEY_FILE" ]; then
  ATTRS=$("$SIGN" --ed-key-file "$KEY_FILE" "$DIST/$ZIP") || die "Sparkle signing with $KEY_FILE failed"
else
  ATTRS=$("$SIGN" --account clawban "$DIST/$ZIP") || die "Sparkle signing failed: no key file at $KEY_FILE and no 'clawban' key in the login keychain"
fi
case "$ATTRS" in *edSignature*) ;; *) die "Sparkle signing gave no signature" ;; esac

# Notes: the commits since the last release (its commit rides in the release body as "Built from `sha`").
LAST=""
[ "$DRY_RUN" = 1 ] || LAST=$(gh release view --repo "$REPO" --json body --jq .body 2>/dev/null | sed -n 's/.*Built from `\([0-9a-f]*\)`.*/\1/p' | head -1 || true)
RANGE="HEAD~1..HEAD"
[ -n "$LAST" ] && git merge-base --is-ancestor "$LAST" HEAD 2>/dev/null && RANGE="$LAST..HEAD"
NOTES=${CLAWBAN_RELEASE_NOTES:-$(git log -n 25 --no-merges --pretty='- %s' "$RANGE")}
[ -n "$NOTES" ] || NOTES="- Rebuilt from $SHA"
NOTES_HTML=$(printf '%s\n' "$NOTES" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's|^- \(.*\)|<li>\1</li>|')

URL="https://github.com/$REPO/releases/download/$TAG/$ZIP"
cat > "$DIST/appcast.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>$APP</title>
    <item>
      <title>$APP $VERSION</title>
      <pubDate>$(LC_ALL=C date -u "+%a, %d %b %Y %H:%M:%S +0000")</pubDate>
      <sparkle:version>$BUILD</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>15.0</sparkle:minimumSystemVersion>
      <description><![CDATA[<ul>
$NOTES_HTML
</ul>]]></description>
      <enclosure url="$URL" type="application/octet-stream" $ATTRS />
    </item>
  </channel>
</rss>
XML
xmllint --noout "$DIST/appcast.xml" || die "appcast.xml isn't valid XML"
echo "$DIST/$ZIP ($(du -h "$DIST/$ZIP" | cut -f1)), $DIST/appcast.xml"

if [ "$DRY_RUN" = 1 ]; then say "Dry run: nothing uploaded"; exit 0; fi
if git ls-remote --exit-code --tags origin "refs/tags/$TAG" >/dev/null 2>&1; then die "tag $TAG already exists on origin"; fi
say "Creating the GitHub release $TAG"
gh release create "$TAG" "$DIST/$ZIP" "$DIST/appcast.xml" --repo "$REPO" --target "$(git rev-parse HEAD)" \
  --title "$APP $VERSION" --notes "$(printf '%s\n\nBuilt from `%s`.' "$NOTES" "$SHA")"
say "Published $TAG. Installed copies pick it up within 30 min."
