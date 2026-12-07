#!/bin/bash
# Build a release of AgentBar: universal app, signed with the Developer ID,
# notarized and stapled, zipped, and the Homebrew cask written for it.
#
#   scripts/release.sh 0.1.0
#
# Needs (once):
#   - a "Developer ID Application" certificate in the keychain
#   - notarization credentials stored as a keychain profile named
#     agentbar-notary (AGENTBAR_NOTARY_PROFILE picks another):
#       xcrun notarytool store-credentials agentbar-notary --apple-id <you> --team-id <TEAM>
#   - AGENTBAR_REPO=<github-user>/agentbar (for the download URL in the cask)
# AGENTBAR_SKIP_NOTARIZE=1 builds and zips without notarizing (to try the script).
#
# Then: commit Casks/agentbar.rb, tag v<version>, push, and create the GitHub
# release with dist/AgentBar-<version>.zip. The repo is its own tap:
#   brew tap zachfleeman/agentbar https://github.com/zachfleeman/agentbar && brew install --cask agentbar
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION=${1:?usage: scripts/release.sh <version, e.g. 0.1.0>}
[[ $VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "version like 0.1.5 (no v)"; exit 1; }
REPO=${AGENTBAR_REPO:?set AGENTBAR_REPO=<github-user>/agentbar}
PROFILE=${AGENTBAR_NOTARY_PROFILE:-agentbar-notary}

[ -z "$(git status --porcelain)" ] || { echo "commit or stash your changes first"; exit 1; }
git rev-parse -q --verify "refs/tags/v$VERSION" >/dev/null && { echo "v$VERSION is already tagged"; exit 1; }

identities=$(security find-identity -v -p codesigning)
if [ -z "${AGENTBAR_SIGN_IDENTITY:-}" ]; then
    AGENTBAR_SIGN_IDENTITY=$(printf '%s\n' "$identities" | sed -n '/Developer ID Application/{s/.*"\(Developer ID Application: [^"]*\)".*/\1/p;q;}')
fi
[ -n "$AGENTBAR_SIGN_IDENTITY" ] || { echo "no 'Developer ID Application' certificate in the keychain"; exit 1; }

AGENTBAR_VERSION=$VERSION AGENTBAR_UNIVERSAL=1 AGENTBAR_HARDENED=1 AGENTBAR_SIGN_IDENTITY=$AGENTBAR_SIGN_IDENTITY scripts/bundle.sh
APP=build/AgentBar.app
codesign --verify --strict --deep --verbose=2 "$APP"
lipo -archs "$APP/Contents/MacOS/AgentBar"
lipo -archs "$APP/Contents/Resources/bin/agentbar"

mkdir -p dist
ZIP=dist/AgentBar-$VERSION.zip
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"
if [ "${AGENTBAR_SKIP_NOTARIZE:-0}" != 1 ]; then
    # An upload that times out (abortedUpload) leaves a submission Apple never
    # finishes; try again, up to three times.
    for attempt in 1 2 3; do
        xcrun notarytool submit "$ZIP" --keychain-profile "$PROFILE" --wait && break
        [ "$attempt" = 3 ] && { echo "notarization upload failed 3 times"; exit 1; }
        echo "upload failed; retrying ($attempt/3)"; sleep 20
    done
    xcrun stapler staple "$APP"
    spctl --assess --type execute --verbose=2 "$APP"
    rm -f "$ZIP"
    ditto -c -k --keepParent "$APP" "$ZIP"          # again, with the stapled ticket
fi

SHA=$(shasum -a 256 "$ZIP" | cut -d' ' -f1)
mkdir -p Casks
sed -e "s/@VERSION@/$VERSION/" -e "s/@SHA256@/$SHA/" -e "s#@REPO@#$REPO#g" packaging/homebrew/agentbar.rb > Casks/agentbar.rb
echo
echo "built $ZIP ($SHA)"
echo "next: git commit Casks/agentbar.rb, git tag v$VERSION, git push --tags,"
echo "      gh release create v$VERSION $ZIP --title \"AgentBar $VERSION\""
