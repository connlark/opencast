#!/usr/bin/env bash
set -euo pipefail

guard="$(cd "$(dirname "$0")/.." && pwd)/check-weak-swift-imports.sh"
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
app="$temp/OpenCast.app"
mkdir -p "$app/PlugIns/Widget.appex"
cp /usr/bin/true "$app/OpenCast"
cat > "$temp/xcrun" <<'SH'
#!/usr/bin/env bash
if [ "$1" = dyld_info ]; then cat "$3.rows"; else cat; fi
SH
chmod +x "$temp/xcrun"
export PATH="$temp:$PATH"

expect() {
  local exit_code=0
  "$guard" --product "$app" > "$temp/result" 2>&1 || exit_code=$?
  [ "$exit_code" = "$1" ] || { cat "$temp/result"; exit 1; }
}

descriptor='_$s10AppIntents0A6EntityP20authenticationPolicyAA020IntentAuthenticationE0OvgZTq'
getter='_$s10AppIntents0A6EntityPAAE20authenticationPolicyAA020IntentAuthenticationE0OvgZ'
echo "0x01 $descriptor [weak-import] (from AppIntents)" > "$app/OpenCast.rows"
expect 0
echo "$getter [weak-import] (from AppIntents)" >> "$app/OpenCast.rows"
expect 1
grep -Fq "$getter" "$temp/result"
echo '_$s10Foundation4DateV2leoiySbAC_ACtFZ [weak-import] (from Foundation)' > "$app/OpenCast.rows"
expect 1
echo "$descriptor [weak-import] (from Elsewhere)" > "$app/OpenCast.rows"
expect 1
echo "0x01 $descriptor [weak-import] (from AppIntents)" > "$app/OpenCast.rows"
cp "$app/OpenCast" "$app/PlugIns/Widget.appex/OpenCast"
cp "$app/OpenCast.rows" "$app/PlugIns/Widget.appex/OpenCast.rows"
expect 1
grep -Fq 'PlugIns/Widget.appex/OpenCast' "$temp/result"
echo 'PASS: AppEntity descriptor exception is limited to the main app and the exact AppIntents symbol'
