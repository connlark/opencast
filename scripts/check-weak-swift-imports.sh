#!/usr/bin/env bash
# A seed can report a new OS version while lacking a back-deployed function.
# The version check then passes and the client calls a null weak import.
#
# Usage: scripts/check-weak-swift-imports.sh --product <path>
#   <path> is an .xcarchive, an .app, or a Mach-O file. For a bundle, the check
#   reads every Mach-O file inside it: executables, Debug builds'
#   `.debug.dylib` siblings, frameworks, and app extensions with their own
#   debug dylibs (test bundles and dSYM companions excluded). A product
#   from which no import can be read fails the check.
# Runs under the system bash 3.2.
set -euo pipefail

usage() {
  printf 'usage: %s --product <xcarchive | app | Mach-O path>\n' "$0" >&2
  exit 2
}

product=""
while [ $# -gt 0 ]; do
  case "$1" in
    --product)
      [ $# -ge 2 ] || usage
      product="$2"
      shift 2
      ;;
    *)
      usage
      ;;
  esac
done
[ -n "$product" ] || usage
[ -e "$product" ] || { printf 'FAIL: no such product: %s\n' "$product" >&2; exit 2; }

case "$product" in
  *.xcarchive|*.xcarchive/)
    app=$(find "$product/Products/Applications" -maxdepth 1 -name '*.app' -print -quit)
    [ -n "$app" ] || { printf 'FAIL: no .app inside %s\n' "$product" >&2; exit 2; }
    ;;
  *)
    app="$product"
    ;;
esac

app=${app%/}
binaries=()
if [ -d "$app" ]; then
  bundle="$app"
  # A test bundle a test run injects into a Debug product never ships.
  while IFS= read -r -d '' file; do
    case "$(file -b "$file")" in
      "Mach-O 64-bit dSYM companion file "*) continue ;;
      Mach-O*) binaries+=("$file") ;;
    esac
  done < <(find "$app" -type f -not -path '*.xctest/*' -print0 | sort -z)
  [ "${#binaries[@]}" -gt 0 ] || { printf 'FAIL: no Mach-O files inside %s\n' "$app" >&2; exit 2; }
else
  bundle=${app%/*}
  binaries+=("$app")
fi

# Swift skips an absent requirement descriptor when building a witness table.
# The default getter is a callable symbol and must still fail.
is_app_entity_descriptor() {
  local binary="$1" symbol="$2" row="$3"
  [ "${bundle##*/}" = OpenCast.app ] &&
    { [ "$binary" = "$bundle/OpenCast" ] || [ "$binary" = "$bundle/OpenCast.debug.dylib" ]; } &&
    [ "$symbol" = '_$s10AppIntents0A6EntityP20authenticationPolicyAA020IntentAuthenticationE0OvgZTq' ] &&
    [[ " $row" == *" $symbol [weak-import] (from AppIntents)" ]]
}

failures=0
descriptors=0
import_rows=0
swift_symbol='_\$s[^[:space:]]+'
for binary in "${binaries[@]}"; do
  imports=$(xcrun dyld_info -imports "$binary")
  # Count import records only: a row's symbol (`_…`) stands in column 1 or 2;
  # architecture and `-imports:` header lines carry none.
  rows=$(printf '%s\n' "$imports" | awk '$1 ~ /^_/ || $2 ~ /^_/ { n++ } END { print n + 0 }')
  import_rows=$((import_rows + rows))
  # Chained-fixup rows put the symbol in column 2, other rows in column 1, so
  # take the Swift symbol token wherever it stands.
  weak=$(printf '%s\n' "$imports" | grep -F '[weak-import]' || true)
  while IFS= read -r row; do
    [[ $row =~ $swift_symbol ]] || continue
    symbol=${BASH_REMATCH[0]}
    if is_app_entity_descriptor "$binary" "$symbol" "$row"; then
      descriptors=$((descriptors + 1))
      continue
    fi
    demangled=$(printf '%s\n' "${symbol#_}" | xcrun swift-demangle --simplified)
    printf 'FAIL: %s weak-imports %s (%s)\n' "${binary#"$app"/}" "$symbol" "$demangled"
    failures=$((failures + 1))
  done <<< "$weak"
done

# A product that imports nothing at all means dyld_info output this script
# cannot read (a single Xcode preview stub may legitimately import nothing).
if [ "$import_rows" -eq 0 ]; then
  printf 'FAIL: no imports read from any binary of %s; dyld_info output not understood\n' "$product" >&2
  exit 2
fi

if [ "$failures" -gt 0 ]; then
  printf 'FAIL: %d disallowed weak Swift import(s). Check for calls to @backDeployed APIs newer than the deployment target. A missing function can crash the app. For Date comparisons, use timeIntervalSinceReferenceDate.\n' "$failures" >&2
  exit 1
fi
printf 'PASS: no disallowed weak Swift imports in %d binar%s of %s (AppEntity descriptors: %d)\n' "${#binaries[@]}" "$([ "${#binaries[@]}" -eq 1 ] && echo y || echo ies)" "$product" "$descriptors"
