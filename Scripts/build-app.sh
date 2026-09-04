#!/bin/zsh
set -euo pipefail

repo_root="${0:A:h:h}"
configuration="${CONFIGURATION:-release}"
signing_identity="${CODE_SIGN_IDENTITY:--}"
google_client_id="${GOOGLE_CLIENT_ID:-}"
google_reversed_client_id="${GOOGLE_REVERSED_CLIENT_ID:-}"
apple_team_id="${APPLE_TEAM_ID:-}"
app_identifier_prefix="${APP_IDENTIFIER_PREFIX:-$apple_team_id}"
output_root="$repo_root/dist"
app="$output_root/Ears.app"

if [[ -n "$google_client_id" || -n "$google_reversed_client_id" ]]; then
    if [[ -z "$google_client_id" || -z "$google_reversed_client_id" ]]; then
        echo "Google Docs packaging requires both GOOGLE_CLIENT_ID and GOOGLE_REVERSED_CLIENT_ID." >&2
        exit 1
    fi
    if [[ "$signing_identity" == "-" || -z "$app_identifier_prefix" ]]; then
        echo "Persistent Google Sign-In requires APPLE_TEAM_ID (or APP_IDENTIFIER_PREFIX) and an Apple CODE_SIGN_IDENTITY (not ad-hoc signing)." >&2
        exit 1
    fi
fi

cd "$repo_root"
swift build -c "$configuration"
binary_dir="$(swift build -c "$configuration" --show-bin-path)"
binary_path="$binary_dir/Ears"

mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$binary_path" "$app/Contents/MacOS/Ears"
cp "$repo_root/Resources/Info.plist" "$app/Contents/Info.plist"
cp "$repo_root/Resources/Ears.icns" "$app/Contents/Resources/Ears.icns"
for resource_bundle in "$binary_dir"/*.bundle(N); do
    rm -rf "$app/Contents/Resources/${resource_bundle:t}"
    cp -R "$resource_bundle" "$app/Contents/Resources/"
done

if [[ -n "$google_client_id" ]]; then
    /usr/libexec/PlistBuddy -c "Add :GIDClientID string $google_client_id" "$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes array" "$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:0 dict" "$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:0:CFBundleURLSchemes array" "$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:0:CFBundleURLSchemes:0 string $google_reversed_client_id" "$app/Contents/Info.plist"
fi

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
    codesign_args=(--force --deep --sign "$signing_identity")
    if [[ -n "$app_identifier_prefix" ]]; then
        entitlements_file="$(mktemp -t ears-entitlements).plist"
        trap 'rm -f "$entitlements_file"' EXIT
        cp "$repo_root/Resources/Ears.entitlements" "$entitlements_file"
        /usr/libexec/PlistBuddy -c "Set :keychain-access-groups:0 $app_identifier_prefix.com.jonathan.ears" "$entitlements_file"
        codesign_args+=(--entitlements "$entitlements_file")
    fi
    codesign "${codesign_args[@]}" "$app"
fi

echo "$app"
