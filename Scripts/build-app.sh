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

# The app target uses SwiftUI macros, whose compiler plugins ship only with
# Xcode. Under the Command Line Tools toolchain the build fails with "external
# macro implementation type 'SwiftUIMacros.StateMacro' could not be found", so
# resolve a real Xcode toolchain here instead of leaving it to the caller. A
# Developer directory belongs to Xcode, rather than the Command Line Tools,
# when it contains a Platforms directory.
if [[ -z "${DEVELOPER_DIR:-}" ]]; then
    for candidate in "$(xcode-select --print-path 2>/dev/null || true)" /Applications/Xcode.app/Contents/Developer; do
        if [[ -n "$candidate" && -d "$candidate/Platforms/MacOSX.platform" ]]; then
            export DEVELOPER_DIR="$candidate"
            break
        fi
    done
fi

if [[ -z "${DEVELOPER_DIR:-}" || ! -d "$DEVELOPER_DIR/Platforms/MacOSX.platform" ]]; then
    echo "Ears needs a full Xcode toolchain: the Command Line Tools do not ship the SwiftUI macro plugins the app target uses." >&2
    if [[ -n "${DEVELOPER_DIR:-}" ]]; then
        echo "DEVELOPER_DIR is set to $DEVELOPER_DIR, which is not an Xcode Developer directory." >&2
    fi
    echo "Install Xcode, then run 'sudo xcode-select -s /Applications/Xcode.app/Contents/Developer', or set DEVELOPER_DIR to its Developer directory." >&2
    exit 1
fi

echo "Xcode toolchain: $DEVELOPER_DIR"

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
# Capture source identity before building; keep Apple's numeric version fields intact.
source_revision="$(git rev-parse --verify HEAD 2>/dev/null || true)"
if [[ -z "$source_revision" ]]; then
    source_revision="unknown"
elif [[ -n "$(git status --porcelain --untracked-files=normal)" ]]; then
    source_revision="$source_revision-dirty"
fi
swift build -c "$configuration"
binary_dir="$(swift build -c "$configuration" --show-bin-path)"
binary_path="$binary_dir/Ears"

# Newer SDKs allow this API for macOS 15, but macOS 15.5 lacks its symbols.
# Check the linked executable: source tests alone cannot catch launch failures.
undefined_symbols="$(/usr/bin/nm -u "$binary_path")"
if [[ "$undefined_symbols" == *'9CoreAudio0B13HardwareError'* ]]; then
    echo "Ears references AudioHardwareError, which prevents launch on macOS 15.5." >&2
    exit 1
fi

mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$binary_path" "$app/Contents/MacOS/Ears"
cp "$repo_root/Resources/Info.plist" "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :EarsSourceRevision string $source_revision" "$app/Contents/Info.plist"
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
    # Preserve the ordinary hash-bound ad-hoc identity. Identifier-only
    # requirements allow unrelated code to impersonate this application.
    codesign \
        --force \
        --deep \
        --sign - \
        "$app"
else
    codesign_args=(--force --sign "$signing_identity")
    entitlements_file="$(mktemp -t ears-entitlements).plist"
    trap 'rm -f "$entitlements_file"' EXIT
    cp "$repo_root/Resources/Ears.entitlements" "$entitlements_file"
    if [[ "$signing_identity" == "Developer ID Application:"* ]]; then
        codesign_args+=(--options runtime --timestamp)
    fi
    if [[ -n "$google_client_id" ]]; then
        /usr/libexec/PlistBuddy -c "Set :keychain-access-groups:0 $app_identifier_prefix.com.jonathan.ears" "$entitlements_file"
    else
        /usr/libexec/PlistBuddy -c "Delete :keychain-access-groups" "$entitlements_file"
    fi
    codesign_args+=(--entitlements "$entitlements_file")
    codesign "${codesign_args[@]}" "$app"
fi

codesign --verify --deep --strict "$app"
echo "$app"
