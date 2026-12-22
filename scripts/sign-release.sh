#!/usr/bin/env bash
set -euo pipefail

host_identifier=com.lynnswap.XcodeMCPNativeHost

verify_signature() {
  local file="$1" identifier="$2" details
  codesign --verify --deep --strict "$file"
  details="$(codesign -d --verbose=4 "$file" 2>&1)"
  grep -Fx "TeamIdentifier=$APPLE_TEAM_ID" <<< "$details"
  grep -Fx "Identifier=$identifier" <<< "$details"
  grep -q '^Authority=Developer ID Application: ' <<< "$details"
  grep -q '^CodeDirectory .*flags=.*runtime' <<< "$details"
  grep -Eq '^Timestamp=.+$' <<< "$details"
  ! grep -Fxq 'Timestamp=none' <<< "$details"
}

: "${APPLE_TEAM_ID:?Set APPLE_TEAM_ID}"
case "${1:-}:$#" in
  sign:4|package:3|verify:2) ;;
  *)
    echo 'Usage: sign-release.sh sign PREFIX OUTPUT_ZIP CLIENT | package PREFIX OUTPUT_TAR_GZ | verify PREFIX' >&2
    exit 2 ;;
esac

prefix="$2"
host="$prefix/libexec/XcodeMCPNativeHost.app"
test -d "$host"
test -f "$prefix/libexec/xcode-mcp-server"

if [[ "$1" == package ]]; then
  # A directory submission yields a notarized ZIP. Staple the nested app before creating the tarball.
  xcrun stapler staple "$host"
  COPYFILE_DISABLE=1 tar -czf "$3" -C "$prefix" bin libexec
  exit
fi

targets=(libexec/XcodeMCPNativeHost.app)
files="$(mktemp)"
trap 'rm -f "$files"' EXIT
find "$prefix/libexec" -type f \( -name '*.dylib' -o -name XcodeMCPPreviewRenderer -o -name xcode-mcp-server \) -print0 > "$files"
while IFS= read -r -d '' file; do
  identifier="com.lynnswap.XcodeMCPKit.${file##*/}"
  if [[ "$1" == sign ]]; then
    # The manager preserves the staged signing identifier when applying Developer ID.
    codesign --force --sign - --identifier "$identifier" "$file"
    targets+=("${file#"$prefix"/}")
  else
    verify_signature "$file" "$identifier"
  fi
done < "$files"

if [[ "$1" == sign ]]; then
  swift "$4" "$APPLE_TEAM_ID" "$prefix" "$3" "${targets[@]}"
else
  verify_signature "$host" "$host_identifier"
  xcrun stapler validate "$host"
  spctl --assess --type execute "$host"
fi
