#!/bin/zsh
set -euo pipefail

repo_root="${0:A:h:h}"
: "${CODE_SIGN_IDENTITY:?Set CODE_SIGN_IDENTITY to your Developer ID Application certificate name}"
: "${NOTARY_PROFILE:?Set NOTARY_PROFILE to your notarytool Keychain profile}"
if [[ "$CODE_SIGN_IDENTITY" != "Developer ID Application:"* ]]; then
    echo "Release builds require a Developer ID Application certificate." >&2
    exit 1
fi
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export CODE_SIGN_IDENTITY
export CONFIGURATION=release

# Check authentication before spending time building; no secrets are printed.
xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null
"$repo_root/Scripts/build-app.sh"
app="$repo_root/dist/Ears.app"
work_dir="$(mktemp -d -t ears-notarization)"
trap 'rm -rf "$work_dir"' EXIT

ditto -c -k --keepParent "$app" "$work_dir/Ears.zip"
# Rejected submissions fail the workflow before a distributable ZIP is created.
xcrun notarytool submit "$work_dir/Ears.zip" \
    --keychain-profile "$NOTARY_PROFILE" --wait --output-format plist \
    > "$repo_root/dist/notarization-result.plist"
notary_status="$(/usr/libexec/PlistBuddy -c 'Print :status' "$repo_root/dist/notarization-result.plist")"
if [[ "$notary_status" != "Accepted" ]]; then
    echo "Notarization status: $notary_status. See dist/notarization-result.plist for the submission ID." >&2
    exit 1
fi
xcrun stapler staple "$app"
xcrun stapler validate "$app"
codesign --verify --deep --strict "$app"
spctl --assess --type execute --verbose=2 "$app"

# ZIP the stapled app, not the pre-notarization submission.
ditto -c -k --keepParent "$app" "$work_dir/Ears-notarized.zip"
mv -f "$work_dir/Ears-notarized.zip" "$repo_root/dist/Ears-notarized.zip"
echo "Ready to share: $repo_root/dist/Ears-notarized.zip"
