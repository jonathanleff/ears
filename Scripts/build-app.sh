#!/bin/zsh
set -euo pipefail

repo_root="${0:A:h:h}"
configuration="${CONFIGURATION:-release}"
signing_identity="${CODE_SIGN_IDENTITY:--}"
output_root="$repo_root/dist"
app="$output_root/Ears.app"

cd "$repo_root"
swift build -c "$configuration"
binary_path="$(swift build -c "$configuration" --show-bin-path)/Ears"

mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$binary_path" "$app/Contents/MacOS/Ears"
cp "$repo_root/Resources/Info.plist" "$app/Contents/Info.plist"
if [[ "$signing_identity" == "-" ]]; then
    # An ordinary ad-hoc signature derives its designated requirement from the
    # binary hash. That hash changes on every build, causing macOS TCC to treat
    # each build as a new application. Embed a stable local requirement so
    # privacy grants remain associated with this bundle identifier.
    codesign \
        --force \
        --deep \
        --sign - \
        --requirements '=designated => identifier "com.jonathan.ears"' \
        "$app"
else
    codesign --force --deep --sign "$signing_identity" "$app"
fi

echo "$app"
