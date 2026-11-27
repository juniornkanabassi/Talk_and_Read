#!/bin/zsh
# release.sh --promote against a throwaway website and a stubbed gh (never the network, never the real website).
# Cases: stable, beta and alpha icon, dry run and real run, and a feed edited after the GitHub promotion then resumed. Headless, no Developer ID. Usage: zsh Tools/test-promote.sh
set -euo pipefail
SRC="${0:A:h:h}"
T=$(mktemp -d /private/tmp/talkread-promote-test.XXXXXX)
V=9.9.9 B=99 REPO=juniornkanabassi/Talk_and_Read
fails=0
ok() { print "PASS  $*"; }
no() { print "FAIL  $*"; fails=$((fails+1)); }
mkdir -p "$T/bin"
cat > "$T/bin/gh" <<'STUB'
#!/bin/zsh
case "$1 $2" in
  "auth status") exit 0;;
  "release view") [[ -s $GH_STUB_LOG ]] && print "false false" || print "false true";;
  "release download") name="" dir=""; while (( $# )); do case $1 in --pattern) name=$2; shift;; --dir) dir=$2; shift;; esac; shift; done
                      mkdir -p "$dir" && cp "$GH_STUB_SITE/$name" "$dir/$name";;
  "release edit") print -r -- "$*" >> "$GH_STUB_LOG"
                  # Another writer edits the feed just after the promotion (the window before the appcast write).
                  [[ -z ${GH_STUB_TOUCH:-} ]] || print '<!-- edited meanwhile -->' >> "$GH_STUB_TOUCH";;
  *) print -u2 "gh stub: unexpected: $*"; exit 1;;
esac
STUB
chmod +x "$T/bin/gh"
[[ $(PATH="$T/bin:$PATH" command -v gh) == "$T/bin/gh" ]] || { print "gh stub not first on PATH"; exit 2; }
# Throwaway Ed25519 key: base64 raw public key, then base64 signature of the zip.
KEYS=("${(@f)$(/usr/bin/swift - <<'SWIFT'
import CryptoKit
let k = Curve25519.Signing.PrivateKey()
print(k.publicKey.rawRepresentation.base64EncodedString())
print(k.rawRepresentation.base64EncodedString())
SWIFT
)}")
sign() { /usr/bin/swift - "$KEYS[2]" "$1" <<'SWIFT'
import CryptoKit
import Foundation
let a = CommandLine.arguments
let k = try! Curve25519.Signing.PrivateKey(rawRepresentation: Data(base64Encoded: a[1])!)
print(try! k.signature(for: Data(contentsOf: URL(fileURLWithPath: a[2]))).base64EncodedString())
SWIFT
}
case_run() {   # <name> <icon channel> <dry 0|1> <expect 0 promoted|1 refused|2 interrupted after GitHub, then resumed>
  local name=$1 icon=$2 dry=$3 expect=$4 C="$T/$1"
  mkdir -p "$C/build/Talk & Read.app/Contents/"{MacOS,Resources} "$C/site" "$C/website/lib" "$C/website/public/apps/talkandread"
  local app="$C/build/Talk & Read.app"
  cp /usr/bin/true "$app/Contents/MacOS/TalkRead"
  cp "$SRC/Design/Icon/Channels/$icon.icns" "$app/Contents/Resources/AppIcon.icns"
  /usr/libexec/PlistBuddy -c "Add CFBundleShortVersionString string $V" -c "Add CFBundleVersion string $B" \
    -c "Add SUPublicEDKey string $KEYS[1]" "$app/Contents/Info.plist" >/dev/null
  /usr/bin/ditto -c -k --keepParent "$app" "$C/site/Talk_and_Read_$V.zip"
  print "not a real disk image" > "$C/site/Talk_and_Read_$V.dmg"
  local zip="$C/site/Talk_and_Read_$V.zip" sig; sig=$(sign "$zip")
  print '{}' > "$C/website/lib/apps.json"
  print 'Test notes.' > "$C/notes.md"
  local feed="$C/website/public/apps/talkandread/appcast.xml"
  /usr/bin/python3 -I "$SRC/Tools/appcast.py" add "$C/missing.xml" "$feed" $V $B \
    "https://github.com/$REPO/releases/download/v$V/Talk_and_Read_$V.zip" $(stat -f %z "$zip") "$sig" "$C/notes.md" 0 26.0 beta >/dev/null
  local before; before=$(shasum -a 256 "$feed")
  export GH_STUB_LOG="$C/gh-edits.log" GH_STUB_SITE="$C/site"; : > "$GH_STUB_LOG"
  local args=(--website "$C/website" --promote $V) rc=0
  (( dry )) && args+=(--dry-run --out "$C/out")
  if (( expect == 2 )); then
    GH_STUB_TOUCH="$feed" PATH="$T/bin:$PATH" zsh "$SRC/release.sh" $args > "$C/log1" 2>&1 || rc=$?
    (( rc != 0 )) || { no "$name: a feed edited after the promotion was overwritten"; cat "$C/log1"; return; }
    grep -q "already a full release on GitHub but the appcast still lists it as a beta: rerun --promote $V to finish" "$C/log1" \
      || { no "$name: the half-done state is not reported"; cat "$C/log1"; return; }
    grep -q 'sparkle:channel' "$feed" && grep -q 'edited meanwhile' "$feed" || { no "$name: the other writer's feed was changed"; return; }
    rc=0   # the resume: the same command again, nobody else writing
  fi
  PATH="$T/bin:$PATH" zsh "$SRC/release.sh" $args > "$C/log" 2>&1 || rc=$?
  if (( expect == 0 || expect == 2 )); then
    (( rc == 0 )) || { no "$name: exit $rc"; cat "$C/log"; return; }
    grep -q '^Zip verified: ' "$C/log" && grep -q '^Promoted ' "$C/log" && grep -q "\"version\": \"$V\"" "$C/log" \
      || { no "$name: missing verified/promoted/release object lines"; cat "$C/log"; return; }
    if (( dry )); then
      [[ $(shasum -a 256 "$feed") == $before ]] || { no "$name: dry run changed the website appcast"; return; }
      [[ ! -s $GH_STUB_LOG ]] || { no "$name: dry run edited the GitHub release"; return; }
      ! grep -q 'sparkle:channel' "$C/out/appcast.xml" || { no "$name: channel tag still in the promoted feed"; return; }
    else
      grep -q -- '--prerelease=false --latest' "$GH_STUB_LOG" || { no "$name: GitHub release not marked full"; return; }
      ! grep -q 'sparkle:channel' "$feed" || { no "$name: website appcast not promoted"; return; }
    fi
    ok "$name: promoted (exit 0)"
  else
    (( rc != 0 )) || { no "$name: was accepted"; cat "$C/log"; return; }
    grep -q "carries the $icon channel icon" "$C/log" || { no "$name: wrong refusal"; cat "$C/log"; return; }
    [[ $(shasum -a 256 "$feed") == $before ]] || { no "$name: website appcast changed"; return; }
    [[ ! -s $GH_STUB_LOG ]] || { no "$name: GitHub release edited"; return; }
    [[ ! -e "$C/out/appcast.xml" ]] || { no "$name: dry run wrote an appcast"; return; }
    ok "$name: refused before any write (exit $rc): $(grep 'carries the' "$C/log")"
  fi
}
case_run stable-dry stable 1 0
case_run beta-dry beta 1 1
case_run alpha-dry alpha 1 1
case_run beta-real beta 0 1
case_run stable-real stable 0 0
case_run stable-resume stable 0 2
print "evidence: $T"
(( fails == 0 ))
