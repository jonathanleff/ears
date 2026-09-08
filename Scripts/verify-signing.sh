#!/bin/zsh
set -euo pipefail
app="${1:-${0:A:h:h}/dist/Ears.app}"
codesign --verify --deep --strict "$app"
requirement_output="$(codesign -d -r- "$app" 2>&1)"
requirement="${requirement_output##*designated => }"
if [[ "$requirement" != *cdhash* && "$requirement" != *certificate* ]]; then
    echo "Ears must have a hash-bound or certificate-bound identity." >&2
    exit 1
fi
probe_dir="$(mktemp -d -t ears-signing-probe)"
trap 'rm -rf "$probe_dir"' EXIT
cp /usr/bin/true "$probe_dir/unrelated"
codesign --force --sign - --identifier com.jonathan.ears "$probe_dir/unrelated"
if codesign --verify -R "$requirement" "$probe_dir/unrelated" 2>"$probe_dir/result"; then
    echo "Unrelated code unexpectedly satisfies the Ears identity requirement." >&2
    exit 1
fi
echo "Verified app signature and rejected unrelated code with the same bundle identifier."
echo "$requirement"
