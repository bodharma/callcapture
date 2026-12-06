#!/usr/bin/env bash
set -euo pipefail
fixture_dir="$(mktemp -d)"
trap 'rm -rf "$fixture_dir"' EXIT
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
mkdir -p "$fixture_dir/Scripts" "$fixture_dir/Test.app" "$fixture_dir/bin"
cp "$script_dir/sign-app.sh" "$script_dir/entitlements.plist" "$fixture_dir/Scripts/"
cat > "$fixture_dir/bin/codesign" <<'STUB'
#!/bin/bash
printf '%s\n' "$@" >> "$SIGN_TEST_LOG"
echo 'Identifier=com.callcapture.app'
STUB
chmod +x "$fixture_dir/bin/codesign"
export PATH="$fixture_dir/bin:$PATH" SIGN_TEST_LOG="$fixture_dir/calls"
unset SIGN_IDENTITY
bash "$fixture_dir/Scripts/sign-app.sh" "$fixture_dir/Test.app" >/dev/null
grep -qx -- '-' "$SIGN_TEST_LOG"
printf '%s\n' '1111111111111111111111111111111111111111' > "$fixture_dir/.signing-identity"
: > "$SIGN_TEST_LOG"
bash "$fixture_dir/Scripts/sign-app.sh" "$fixture_dir/Test.app" >/dev/null
grep -qx '1111111111111111111111111111111111111111' "$SIGN_TEST_LOG"
: > "$SIGN_TEST_LOG"
SIGN_IDENTITY='Explicit test identity' bash "$fixture_dir/Scripts/sign-app.sh" "$fixture_dir/Test.app" >/dev/null
grep -qx 'Explicit test identity' "$SIGN_TEST_LOG"
printf '%s\n' 'invalid identity' > "$fixture_dir/.signing-identity"
: > "$SIGN_TEST_LOG"
if bash "$fixture_dir/Scripts/sign-app.sh" "$fixture_dir/Test.app" >/dev/null 2>&1; then exit 1; fi
test ! -s "$SIGN_TEST_LOG"
echo 'Signing selection: ad-hoc fallback, local fingerprint, environment priority and invalid-file rejection passed.'
