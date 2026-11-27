#!/bin/zsh
# Publishes one Talk & Read release (PLAN 0.7.0 decision 4). Run only on Junior's explicit instruction to publish.
#
# Usage: zsh release.sh --website <website checkout> --notes <notes.md> [--beta] [--zip <zip>] [--dmg <dmg>] [--resume] [--dry-run [--out <dir>]]
#        zsh release.sh --website <website checkout> --promote <version> [--dry-run [--out <dir>]]
#        zsh release.sh --website <website checkout> --withdraw <version> [--dry-run [--out <dir>]]
#   1. build.sh (sign, notarise, staple; it writes the zip and the disk image), unless --zip names a zip it already made;
#      --dmg names its disk image (default: the zip's path ending .dmg). The zip must hold only Talk & Read.app, a
#      notarised build of this clean HEAD (TRSourceCommit) carrying Junior's Developer ID and the source's bundle id,
#      version, build, SUPublicEDKey and SUFeedURL. The disk image must be stapled and accepted by Gatekeeper, and the
#      app inside it (mounted read-only) must be the zipped app byte for byte, for every architecture.
#   2. sign_update the zip with the EdDSA key in the login keychain (account $TALKREAD_SPARKLE_ACCOUNT, default
#      talkandread), then check that signature against the SUPublicEDKey inside the zipped app. The pinned Sparkle tools
#      are resolved into this run's own private folder, never taken from a shared cache.
#   3. prepare the appcast privately from <website>/public/apps/talkandread/appcast.xml (new if missing), read as XML:
#      the build number must be greater than every build in it, from <sparkle:version> or the enclosure attribute
#      (equal only with --resume, for the same version); unreadable, ambiguous or malformed items stop it. Markdown notes.
#   4. print the lib/apps.json release object for the website session (its url, bytes and sha256 are the DMG's;
#      the appcast enclosure stays the zip)
#   5. tag this repository v<version> on the checked commit, push the tag to origin and read it back, then create the
#      GitHub release v<version> on this repository (juniornkanabassi/Talk_and_Read) from that tag with
#      Talk_and_Read_<version>.zip (the Sparkle update) and Talk_and_Read_<version>.dmg (the website download), then
#      download each asset back and compare its sha256
#   6. only then replace the website's appcast.xml (refused if it changed since step 3)
#   7. report the tag (made and pushed in step 5, so the release and the source point at the same commit)
# Releases up to 0.8.0 were first published on juniornkanabassi/talkandread-releases and were copied here byte for byte
# on 25 Oct 2026, so the appcast now points every item at this repo.
# Only x.y.z versions are released, a beta included: it is a normal version with a higher build number.
# --beta: the same release, but its appcast item carries <sparkle:channel>beta</sparkle:channel> (only copies whose
#   Settings ▸ General ▸ Get beta updates is on are offered it), the GitHub release is a prerelease, and no lib/apps.json
#   release object is printed (the website keeps offering the last full release). Repeat --beta with --resume.
# --promote <version>: make that beta a full release without rebuilding it. Downloads its zip and disk image from the
#   GitHub release, checks the zip's length and EdDSA signature (with the key inside the zipped app) against the appcast
#   item and the app's version and build against it, removes the item's channel tag (the enclosure, signature and length
#   stay as they are), marks the GitHub release a full release, then replaces the website's appcast.xml (refused if it
#   changed meanwhile) and prints the lib/apps.json release object. Refused if a full release with a higher build is
#   already in the feed (Sparkle would never offer this one), or if the zipped app carries the blue beta (or orange
#   alpha) channel icon: publish a new build instead. Both are checked before anything is written.
# --withdraw <version>: remove that item from the appcast so the feed stops offering it. Sparkle cannot roll anyone
#   back: copies that already installed it keep it until a newer build is published. A comment, <!-- withdrawn build N -->,
#   stays in the feed so no later release (or promote) can reuse build N or a lower one.
#   The GitHub release is left alone (mark it a prerelease or draft by hand).
# --resume --zip <the zip it published>: finish a release a failed run left behind (never rebuilds): an existing
#   release and tag are reused only when they match (each asset, if present, must be this file byte for byte; the tag
#   must be on HEAD); a missing asset is uploaded and a draft is published. A prerelease is refused, unless --beta is repeated.
# --dry-run: everything except the upload and the tag, into --out or a new /private/tmp/talkread-release-dry.XXXXXX;
#   every check a real run would stop on is listed as "a real run would refuse" instead of stopping.
# Every step stops the script on failure. It never commits to or pushes the website: the website session does that.
set -euo pipefail
ROOT="${0:A:h}"
REPO=juniornkanabassi/Talk_and_Read
ACCOUNT="${TALKREAD_SPARKLE_ACCOUNT:-talkandread}"
# Every gh call names github.com, so GH_HOST cannot point publication at another host.
GHREPO="github.com/$REPO"
DRY=0 RESUME=0 BETA=0 WEBSITE="" NOTES="" ZIP="" DMG="" OUT="" PROMOTE="" WITHDRAW=""
die() { print -u2 "release.sh: $*"; exit 1; }
while (( $# )); do case $1 in
  --dry-run) DRY=1; shift;;
  --resume) RESUME=1; shift;;
  --beta) BETA=1; shift;;
  --promote) PROMOTE=${2:-}; shift 2;;
  --withdraw) WITHDRAW=${2:-}; shift 2;;
  --website) WEBSITE=${2:-}; shift 2;;
  --notes) NOTES=${2:-}; shift 2;;
  --zip) ZIP=${2:-}; shift 2;;
  --dmg) DMG=${2:-}; shift 2;;
  --out) OUT=${2:-}; shift 2;;
  -h|--help) sed -n 2,48p "$0"; exit 0;;
  *) die "unknown argument $1 (see --help)";; esac; done
[[ -n $WEBSITE && -f $WEBSITE/lib/apps.json ]] || die "--website must be the website checkout (no lib/apps.json in '$WEBSITE')"
if [[ -n $PROMOTE$WITHDRAW ]]; then
  [[ -z $PROMOTE || -z $WITHDRAW ]] || die "--promote and --withdraw are separate runs"
  (( ! BETA && ! RESUME )) && [[ -z $NOTES$ZIP$DMG ]] || die "--promote and --withdraw take only --website, --dry-run and --out"
else
  [[ -n $NOTES && -s $NOTES ]] || die "--notes must name a non-empty Markdown file"
  ! grep -q -e ']]>' -e '<item' -e '</item>' "$NOTES" || die "the notes may not contain ]]>, <item or </item>"
fi
# A resumed run must reuse the zip already uploaded: rebuilding would replace it with different bytes.
(( ! RESUME )) || [[ -n $ZIP ]] || die "--resume needs --zip naming the zip the first run published"
(( DRY )) || [[ -z $OUT ]] || die "--out is for --dry-run only"
src() { /usr/libexec/PlistBuddy -c "Print $1" "$ROOT/Resources/Info.plist"; }
SRC_VERSION=$(src CFBundleShortVersionString)
# A beta is the same release in the appcast's beta channel and a GitHub prerelease; BETAFLAG is for the rerun hints.
CHANNEL="" PRE=false BETAFLAG="" PREFLAG=()
(( ! BETA )) || { CHANNEL=beta PRE=true BETAFLAG=" --beta" PREFLAG=(--prerelease); }
HEAD=$(git -C "$ROOT" rev-parse HEAD)
STATUS=$(git -C "$ROOT" status --porcelain --untracked-files=all) || die "git status failed"
CLEAN=$([[ -z $STATUS ]] && print 1 || print 0)
step() { print "\n== $*"; }
# The check that matters: the app's own public key (what every installed copy verifies with) accepts the signature.
verify_sig() {   # <SUPublicEDKey> <signature> <zip>
  /usr/bin/swift - "$1" "$2" "$3" <<'SWIFT'
import CryptoKit
import Foundation
let a = CommandLine.arguments
guard let key = Data(base64Encoded: a[1]), let sig = Data(base64Encoded: a[2]),
      let pk = try? Curve25519.Signing.PublicKey(rawRepresentation: key),
      pk.isValidSignature(sig, for: try Data(contentsOf: URL(fileURLWithPath: a[3]), options: .alwaysMapped)) else { exit(1) }
SWIFT
}
digest() { [[ -f $1 ]] && shasum -a 256 "$1" | cut -d' ' -f1 || print none; }
release_object() { cat <<JSON
{
  "version": "$VERSION",
  "date": "$(date +%Y-%m-%d)",
  "file": null,
  "url": "$DMG_URL",
  "bytes": $DMG_BYTES,
  "sha256": "$DMG_SHA",
  "minMacOS": "$MIN_MACOS",
  "arch": "$ARCH",
  "signing": "$SIGNING",
  "notes": []
}
JSON
}

# --promote and --withdraw edit the live feed only: no build, no zip of this checkout.
if [[ -n $PROMOTE$WITHDRAW ]]; then
  VERSION=${PROMOTE:-$WITHDRAW}
  [[ $VERSION =~ '^[0-9]+\.[0-9]+\.[0-9]+$' ]] || die "'$VERSION' is not a release number (x.y.z)"
  APPCAST="$WEBSITE/public/apps/talkandread/appcast.xml"
  [[ -f $APPCAST ]] || die "no appcast at $APPCAST"
  if (( DRY )); then
    [[ -n $OUT ]] || OUT=$(mktemp -d /private/tmp/talkread-release-dry.XXXXXX)
    OUT=${OUT:A}; mkdir -p "$OUT"
  fi
  WORK=$(mktemp -d /private/tmp/talkread-release.XXXXXX)
  trap 'rm -rf "$WORK"' EXIT
  SEEN=$(digest "$APPCAST") LIVE=""
  APPCAST_PY=(/usr/bin/python3 -I "$ROOT/Tools/appcast.py")
  if [[ -n $WITHDRAW ]]; then
    step "Withdraw $VERSION from the appcast"
    $APPCAST_PY withdraw "$APPCAST" "$WORK/appcast.xml" "$VERSION" || die "could not prepare the appcast"
  else
    step "Promote $VERSION to a full release"
    gh auth status --hostname github.com >/dev/null 2>&1 || die "gh is not signed in to github.com"
    ENC=("${(@f)$($APPCAST_PY enclosure "$APPCAST" "$VERSION")}") || die "the appcast has no single item for $VERSION"
    URL=$ENC[1] LENGTH=$ENC[2] SIG=$ENC[3] BUILD=$ENC[4] MIN_MACOS=$ENC[5]
    [[ $ENC[6] == beta ]] || die "the appcast's item for $VERSION is not a beta: nothing to promote"
    DMG_URL="https://github.com/$REPO/releases/download/v$VERSION/Talk_and_Read_$VERSION.dmg"
    [[ $URL == "https://github.com/$REPO/releases/download/v$VERSION/Talk_and_Read_$VERSION.zip" ]] || die "the item's enclosure is $URL, not this repository's v$VERSION zip"
    STATE=$(gh release view "v$VERSION" --repo $GHREPO --json isDraft,isPrerelease --jq '"\(.isDraft) \(.isPrerelease)"') || die "no GitHub release v$VERSION on $REPO"
    [[ $STATE == "false "* ]] || die "v$VERSION on $REPO is still a draft"
    # What the release holds now, downloaded back: the zip must be the one the appcast's signature and length describe.
    for name in Talk_and_Read_$VERSION.zip Talk_and_Read_$VERSION.dmg; do
      gh release download "v$VERSION" --repo $GHREPO --pattern "$name" --dir "$WORK/dl" || die "could not download $name"
    done
    ZIP="$WORK/dl/Talk_and_Read_$VERSION.zip" DMG="$WORK/dl/Talk_and_Read_$VERSION.dmg"
    [[ $(stat -f %z "$ZIP") == $LENGTH ]] || die "the release's zip is not $LENGTH bytes, the length in the appcast"
    /usr/bin/ditto -x -k "$ZIP" "$WORK/app" || die "could not unpack the zip"
    APP="$WORK/app/Talk & Read.app"
    plist() { /usr/libexec/PlistBuddy -c "Print $1" "$APP/Contents/Info.plist" 2>/dev/null || true; }
    [[ $(plist CFBundleShortVersionString) == $VERSION && $(plist CFBundleVersion) == $BUILD ]] \
      || die "the zipped app is $(plist CFBundleShortVersionString) (build $(plist CFBundleVersion)), not $VERSION (build $BUILD) as the appcast says"
    KEY=$(plist SUPublicEDKey)
    verify_sig "$KEY" "$SIG" "$ZIP" || die "the zip's signature in the appcast does not match the app's SUPublicEDKey"
    print "Zip verified: $LENGTH bytes, signature accepted by the app's own SUPublicEDKey"
    # Before any write: a beta built with channel icons carries the blue (or orange) icon, which a full release must not ship.
    # shortcut: compares with this checkout's artwork only; if a channel icon is redrawn, keep the old file's hash here too.
    [[ -f "$APP/Contents/Resources/AppIcon.icns" ]] || die "the zipped app has no AppIcon.icns"
    for c in beta alpha; do
      [[ -f "$ROOT/Design/Icon/Channels/$c.icns" ]] || die "no $c channel artwork in this checkout"
      ! /usr/bin/cmp -s "$APP/Contents/Resources/AppIcon.icns" "$ROOT/Design/Icon/Channels/$c.icns" \
        || die "v$VERSION carries the $c channel icon; a full release needs the white icon: publish a new build instead of promoting this one"
    done
    ARCHS=$(/usr/bin/lipo -archs "$APP/Contents/MacOS/TalkRead") || die "could not read the app's architectures"
    ARCH=$ARCHS; [[ $ARCH == "x86_64 arm64" || $ARCH == "arm64 x86_64" ]] && ARCH=universal
    if /usr/bin/xcrun stapler validate -q "$APP" 2>/dev/null; then SIGNING=notarised; else SIGNING=not-notarised; fi
    DMG_BYTES=$(stat -f %z "$DMG") DMG_SHA=$(shasum -a 256 "$DMG" | cut -d' ' -f1)
    $APPCAST_PY promote "$APPCAST" "$WORK/appcast.xml" "$VERSION" || die "could not prepare the appcast"
    if (( DRY )); then
      print "dry run, not run: gh release edit v$VERSION --prerelease=false --latest --repo $GHREPO"
    else
      # Checked before the GitHub edit as well as before the write below, so a feed that changed meanwhile leaves the release a prerelease.
      [[ $(digest "$APPCAST") == $SEEN ]] || die "$APPCAST changed while this ran; nothing was changed, rerun it"
      # Promote only runs when no higher full build is in the feed, so this one is the newest: say so, rather than leave "Latest" to GitHub.
      gh release edit "v$VERSION" --repo $GHREPO --prerelease=false --latest || die "could not mark v$VERSION a full release (rerun --promote $VERSION)"
      # From here GitHub already serves the full release: every later failure says so, and a rerun finishes the feed.
      LIVE=" (v$VERSION is already a full release on GitHub but the appcast still lists it as a beta: rerun --promote $VERSION to finish)"
      [[ $(gh release view "v$VERSION" --repo $GHREPO --json isDraft,isPrerelease --jq '"\(.isDraft) \(.isPrerelease)"') == "false false" ]] \
        || die "v$VERSION on $REPO is still a prerelease or draft (rerun --promote $VERSION)"
    fi
  fi
  step "Website appcast"
  if (( DRY )); then
    APPCAST="$OUT/appcast.xml"
    /bin/cp "$WORK/appcast.xml" "$APPCAST"
  else
    [[ $(digest "$APPCAST") == $SEEN ]] || die "$APPCAST changed while this ran; rerun it$LIVE"
    /bin/cp "$WORK/appcast.xml" "$APPCAST.tmp.$$" && /bin/mv -f "$APPCAST.tmp.$$" "$APPCAST" || die "could not write $APPCAST$LIVE"
  fi
  print "Wrote $APPCAST"
  if [[ -n $PROMOTE ]]; then
    print "\nRelease object for lib/apps.json (the website session commits it with $APPCAST):"
    release_object
  else
    print "The website session commits $APPCAST. Copies that already installed $VERSION keep it: publish a higher build to move them on."
  fi
  exit 0
fi

# Beta versions are ordinary x.y.z numbers: Sparkle compares build numbers, and the beta channel tag keeps an item
# from copies that have not opted in.
EXISTS=0 TAGGED=0
preflight=()   # read-only checks: a real run stops on any of them, a dry run lists them
[[ $SRC_VERSION =~ '^[0-9]+\.[0-9]+\.[0-9]+$' ]] || preflight+=("version '$SRC_VERSION' is not a release number (x.y.z)")
(( CLEAN )) || preflight+=("the source has uncommitted changes; commit them first")
# The tag is pushed to origin and the release is made on $REPO, so they must be the same repository.
ORIGIN=$(git -C "$ROOT" remote get-url origin 2>/dev/null || true)
[[ ${${ORIGIN%.git}:l} == (https://github.com/|git@github.com:)${REPO:l} ]] || preflight+=("origin is '$ORIGIN', not $REPO")
for url in ${(f)"$(git -C "$ROOT" remote get-url --push --all origin 2>/dev/null)"}; do
  [[ ${${url%.git}:l} == (https://github.com/|git@github.com:)${REPO:l} ]] || preflight+=("origin pushes to '$url', not $REPO")
done
if git -C "$ROOT" rev-parse -q --verify "refs/tags/v$SRC_VERSION" >/dev/null; then
  if (( RESUME )) && [[ $(git -C "$ROOT" rev-parse "v$SRC_VERSION^{commit}") == $HEAD ]]; then TAGGED=1
  else preflight+=("tag v$SRC_VERSION already exists$( (( RESUME )) && print " on another commit" || print "; --resume finishes that release")"); fi
fi
if gh auth status --hostname github.com >/dev/null 2>&1; then
  # Sparkle and website visitors download anonymously, so a release on a private repository would publish an appcast
  # whose every download fails. Refuse until Junior has made the repository public.
  VISIBILITY=$(gh repo view $GHREPO --json visibility --jq .visibility 2>/dev/null) || VISIBILITY=UNREADABLE
  [[ $VISIBILITY == PUBLIC ]] || preflight+=("$REPO is ${VISIBILITY:l}: its release downloads would fail for everyone; make it public first")
  # The release is made from the pushed tag, so a tag already on origin must be this HEAD (peeled, for annotated tags).
  RTAGS=$(git -C "$ROOT" ls-remote origin "refs/tags/v$SRC_VERSION" "refs/tags/v$SRC_VERSION^{}") || { RTAGS=""; preflight+=("could not read tags from origin"); }
  RTAG=$(print -r -- "$RTAGS" | sort -k2 | tail -1 | cut -f1)
  [[ -z $RTAG || $RTAG == $HEAD ]] || preflight+=("tag v$SRC_VERSION on origin points at another commit ($RTAG)")
  ROBJ=$(print -r -- "$RTAGS" | grep -v '\^{}$' | cut -f1 || true)
  LOBJ=$(git -C "$ROOT" rev-parse -q --verify "refs/tags/v$SRC_VERSION" || true)
  [[ -z $ROBJ || -z $LOBJ || $ROBJ == $LOBJ ]] || preflight+=("the local tag v$SRC_VERSION is not the tag on origin; delete the local one")
  # A tag pushed by an earlier run is reused as it is (a fresh annotated tag would be a different object and its push
  # refused), and only by --resume.
  [[ -z $RTAG || -n $LOBJ ]] || (( RESUME )) || preflight+=("tag v$SRC_VERSION is already on origin; --resume finishes that release")
  if [[ $RTAG == $HEAD && -z $LOBJ ]] && (( RESUME && ! DRY )); then
    git -C "$ROOT" fetch -q origin "refs/tags/v$SRC_VERSION:refs/tags/v$SRC_VERSION" || die "could not fetch tag v$SRC_VERSION"
    TAGGED=1
  fi
  if gh release view "v$SRC_VERSION" --repo $GHREPO >/dev/null 2>&1; then
    (( RESUME )) || preflight+=("release v$SRC_VERSION already exists on $REPO; --resume finishes it if it holds this zip")
    EXISTS=1
  fi
else
  preflight+=("gh is not signed in to github.com")
fi
if (( ${#preflight} )); then
  (( DRY )) || die "refusing: ${(j:; :)preflight}"
  for p in $preflight; do print "dry run: a real run would refuse: $p"; done
fi
if (( DRY )); then
  [[ -n $OUT ]] || OUT=$(mktemp -d /private/tmp/talkread-release-dry.XXXXXX)
  OUT=${OUT:A}   # from the caller's folder, before build.sh changes into the repository
  mkdir -p "$OUT"
fi
WORK=$(mktemp -d /private/tmp/talkread-release.XXXXXX)
MNT="$WORK/mnt" MOUNTED=0
# A detach that fails keeps MOUNTED set and stops the run; the work folder (and the mount in it) is then left and named.
detach() {
  (( MOUNTED )) || return 0
  /usr/bin/hdiutil detach -quiet "$MNT" || /usr/bin/hdiutil detach -quiet -force "$MNT" || { print -u2 "release.sh: could not detach $MNT"; return 1; }
  MOUNTED=0
}
trap 'detach && rm -rf "$WORK"' EXIT

step "1. Build"
if [[ -z $ZIP ]]; then
  (( ! DRY )) || export TALKREAD_OUTPUT_ROOT="$OUT/Outputs"
  # Its own scratch folder: a build elsewhere sharing the cache could replace the executable before it is packaged.
  RELEASE_CHANNEL="${CHANNEL:-stable}" TALKREAD_BUILD_ROOT="$WORK/build" zsh "$ROOT/build.sh" || die "build.sh failed (if its zip already exists, pass that zip with --zip)"
  ZIP="${TALKREAD_OUTPUT_ROOT:-$ROOT/../Outputs}/Talk & Read $SRC_VERSION.zip"
fi
[[ -f $ZIP ]] || die "no zip at $ZIP"
# The pinned Sparkle's tools, resolved (not built) into this run's own folder (mktemp, mode 0700): a cache shared in
# /private/tmp could hold a replacement written by another user.
SIGN_UPDATE="$WORK/tools/artifacts/sparkle/Sparkle/bin/sign_update"
/usr/bin/swift package resolve --disable-automatic-resolution --package-path "$ROOT" --scratch-path "$WORK/tools" >/dev/null || die "could not resolve Sparkle"
[[ -x $SIGN_UPDATE ]] || die "no sign_update at $SIGN_UPDATE"
# Everything from here reads private copies, so a build that replaces the zip or disk image mid-run cannot change
# what is checked, signed and published.
SRC_ZIP=$ZIP ZIP="$WORK/input.zip"
/bin/cp "$SRC_ZIP" "$ZIP" || die "could not copy $SRC_ZIP"
# Sparkle installs the first matching bundle it finds in the zip, so the zip must hold this one app and nothing else.
# (ditto's __MACOSX entries carry that app's own extended attributes, the bundle folder's included)
LISTING=("${(@f)$(/usr/bin/zipinfo -1 "$ZIP")}") || die "could not list $SRC_ZIP"
OTHERS=(${${${LISTING:#(__MACOSX/|)Talk\ \&\ Read.app/*}:#__MACOSX/}:#__MACOSX/._Talk\ \&\ Read.app})
(( ${#OTHERS} == 0 )) || die "$SRC_ZIP holds more than Talk & Read.app: ${OTHERS[1]}"
[[ ${(j:\n:)LISTING} != *(/..|../)* ]] || die "$SRC_ZIP has a .. path"
/usr/bin/ditto -x -k "$ZIP" "$WORK/app" || die "could not unpack $SRC_ZIP"
[[ -d "$WORK/app/Talk & Read.app" && ! -L "$WORK/app/Talk & Read.app" ]] || die "$SRC_ZIP does not hold Talk & Read.app as a folder"
APP="$WORK/app/Talk & Read.app"
plist() { /usr/libexec/PlistBuddy -c "Print $1" "$APP/Contents/Info.plist" 2>/dev/null || true; }
VERSION=$(plist CFBundleShortVersionString)
BUILD=$(plist CFBundleVersion)
KEY=$(plist SUPublicEDKey)
COMMIT=$(plist TRSourceCommit)
MIN_MACOS=$(plist LSMinimumSystemVersion)
/usr/bin/codesign --verify --deep --strict "$APP" || die "the zipped app does not verify"
if /usr/bin/xcrun stapler validate -q "$APP" 2>/dev/null; then SIGNING=notarised; else SIGNING=not-notarised; fi
print "Talk & Read $VERSION (build $BUILD, commit ${COMMIT:-unknown}, macOS ${MIN_MACOS:-unknown}+), $SIGNING: $SRC_ZIP"
[[ -n $KEY && $KEY != REPLACE_WITH_* ]] || die "SUPublicEDKey in the app is not set"
[[ $MIN_MACOS =~ '^[0-9]+(\.[0-9]+)*$' ]] || die "LSMinimumSystemVersion in the app is '$MIN_MACOS', not a version"
problems=()
[[ $COMMIT == $HEAD ]] || problems+=("the zip was built from '${COMMIT:-an unknown commit}', not HEAD $HEAD")
(( CLEAN )) || problems+=("the source has uncommitted changes")
# The disk image must hold this same build. It is read-only mounted without browsing, at a private mount point.
# build.sh writes it beside the zip, from the same stapled app, only for a notarised build.
[[ -n $DMG ]] || DMG="${SRC_ZIP%.zip}.dmg"
[[ -f $DMG ]] || die "no disk image at $DMG (build.sh writes one only for a notarised build; or pass --dmg)"
SRC_DMG=$DMG
/bin/cp "$DMG" "$WORK/input.dmg" || die "could not copy $DMG"
DMG="$WORK/input.dmg"
/usr/bin/xcrun stapler validate -q "$DMG" 2>/dev/null || problems+=("the disk image is not notarised and stapled")
/usr/sbin/spctl -a -t open --context context:primary-signature "$DMG" 2>/dev/null || problems+=("Gatekeeper does not accept the disk image")
mkdir "$MNT"
/usr/bin/hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$MNT" "$DMG" >/dev/null || die "could not mount $DMG"
MOUNTED=1
DAPP="$MNT/Talk & Read.app"
[[ -d $DAPP ]] || die "no Talk & Read.app inside $DMG"
/usr/bin/codesign --verify --deep --strict "$DAPP" 2>/dev/null || problems+=("the app in the disk image does not verify")
cdhash() { /usr/bin/codesign -dv --verbose=4 --arch "$2" "$1" 2>&1 | sed -n 's/^CDHash=//p'; }
dplist() { /usr/libexec/PlistBuddy -c "Print $1" "$DAPP/Contents/Info.plist" 2>/dev/null || true; }
for k in CFBundleShortVersionString CFBundleVersion TRSourceCommit; do
  [[ $(dplist $k) == $(plist $k) ]] || problems+=("$k is '$(dplist $k)' in the disk image but '$(plist $k)' in the zip")
done
ARCHS=$(/usr/bin/lipo -archs "$APP/Contents/MacOS/TalkRead") || die "could not read the app's architectures"
[[ $(/usr/bin/lipo -archs "$DAPP/Contents/MacOS/TalkRead" 2>/dev/null) == $ARCHS ]] || problems+=("the app in the disk image is not built for '$ARCHS' like the zipped app")
for arch in ${=ARCHS}; do
  CDHASH=$(cdhash "$APP" $arch)
  [[ -n $CDHASH && $(cdhash "$DAPP" $arch) == $CDHASH ]] || problems+=("the $arch code in the disk image has CDHash '$(cdhash "$DAPP" $arch)', the zipped app '$CDHASH'")
done
/usr/bin/diff -rq --no-dereference "$APP" "$DAPP" >/dev/null 2>&1 || problems+=("the app in the disk image differs from the zipped app")
# Permissions and entry types too (an executable without its x bit has the same bytes and CDHash).
modes() { (cd "$1" && /usr/bin/find . -exec /usr/bin/stat -f '%Sp %N' {} + | LC_ALL=C sort); }
[[ $(modes "$APP") == $(modes "$DAPP") ]] || problems+=("the app in the disk image has different file permissions or types from the zipped app")
[[ -x "$APP/Contents/MacOS/TalkRead" && -x "$APP/Contents/Helpers/talkread" ]] || problems+=("the zipped app's executables are not executable")
detach || die "the disk image is still mounted at $MNT"
DEVELOPER_ID='anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = M6L2VW4W5Z'
/usr/bin/codesign --verify -R="$DEVELOPER_ID" "$APP" 2>/dev/null || problems+=("the zipped app is not signed with Junior's Developer ID (team M6L2VW4W5Z), so its updater would stay off")
for k in CFBundleIdentifier CFBundleShortVersionString CFBundleVersion SUPublicEDKey SUFeedURL; do
  [[ $(plist $k) == $(src $k) ]] || problems+=("$k is '$(plist $k)' in the zip but '$(src $k)' in the source")
done
[[ $SIGNING == notarised ]] || problems+=("the zipped app is not notarised and stapled")
if (( ${#problems} )); then
  (( DRY )) || die "refusing: ${(j:; :)problems}"
  for p in $problems; do print "dry run: a real run would refuse: $p"; done
fi

step "2. Sign the zip (EdDSA, keychain account $ACCOUNT)"
SIG=$("$SIGN_UPDATE" --account "$ACCOUNT" -p "$ZIP") || die "sign_update failed"
BYTES=$(stat -f %z "$ZIP")
SHA=$(shasum -a 256 "$ZIP" | cut -d' ' -f1)
DMG_BYTES=$(stat -f %z "$DMG")
DMG_SHA=$(shasum -a 256 "$DMG" | cut -d' ' -f1)
"$SIGN_UPDATE" --account "$ACCOUNT" --verify "$ZIP" "$SIG" || die "sign_update --verify rejected the signature"
# The check that matters: the app's own public key (what every installed copy verifies with) accepts the signature.
verify_sig "$KEY" "$SIG" "$ZIP" || die "the signature does not match the app's SUPublicEDKey (wrong keychain account?)"
print "Signature verified against the app's SUPublicEDKey ($BYTES bytes)"

step "3. Appcast (prepared privately; the website copy changes only after the asset is verified)"
URL="https://github.com/$REPO/releases/download/v$VERSION/Talk_and_Read_$VERSION.zip"   # the appcast enclosure
# Versioned, because the website checks each stored release against its own bytes and sha256.
DMG_URL="https://github.com/$REPO/releases/download/v$VERSION/Talk_and_Read_$VERSION.dmg"
APPCAST="$WEBSITE/public/apps/talkandread/appcast.xml"
SEEN=$(digest "$APPCAST")
/usr/bin/python3 -I "$ROOT/Tools/appcast.py" add "$APPCAST" "$WORK/appcast.xml" "$VERSION" "$BUILD" "$URL" "$BYTES" "$SIG" "$NOTES" "$RESUME" "$MIN_MACOS" "$CHANNEL" || die "could not prepare the appcast"

step "4. Release object for lib/apps.json (newest first in the app's releases)"
ARCH=$ARCHS
[[ $ARCH == "x86_64 arm64" || $ARCH == "arm64 x86_64" ]] && ARCH=universal
if (( BETA )); then print "Beta: no release object; the website keeps offering the last full release (--promote prints it)"
elif (( DRY )); then release_object; else print "Printed after step 5, once both assets are verified on the release"; fi

# The files are copied under their asset names for gh; WANT maps each name to its sha256.
NAMES=("Talk_and_Read_$VERSION.zip" "Talk_and_Read_$VERSION.dmg")
typeset -A WANT=("Talk_and_Read_$VERSION.zip" $SHA "Talk_and_Read_$VERSION.dmg" $DMG_SHA)
/bin/cp "$ZIP" "$WORK/Talk_and_Read_$VERSION.zip"
/bin/cp "$DMG" "$WORK/Talk_and_Read_$VERSION.dmg"
step "5. GitHub release v$VERSION on $REPO"
if (( DRY )); then
  print "dry run, not run: git tag -a v$VERSION -m 'Talk & Read $VERSION' $HEAD; git push origin refs/tags/v$VERSION"
  print "dry run, not run: gh release create v$VERSION --draft ${PREFLAG[@]} --verify-tag ${(q)NAMES} --repo $GHREPO --title 'Talk & Read $VERSION' --notes-file '$NOTES'"
  print "asset Talk_and_Read_$VERSION.zip: $BYTES bytes, sha256 $SHA (Sparkle appcast enclosure)"
  print "asset Talk_and_Read_$VERSION.dmg: $DMG_BYTES bytes, sha256 $DMG_SHA (website download)"
  # Only when the zip is this source's version: a different one is already listed above as a refusal.
  if (( EXISTS )) && [[ $VERSION == $SRC_VERSION ]]; then
    [[ $(gh release view "v$VERSION" --repo $GHREPO --json isPrerelease --jq .isPrerelease) == $PRE ]] \
      || print "dry run: a real run would refuse: v$VERSION on $REPO is not a $( (( BETA )) && print "beta prerelease" || print "full release" )"
    HAVE=$(gh release view "v$VERSION" --repo $GHREPO --json assets --jq '.assets[].name')
    for name in $NAMES; do
      print -r -- "$HAVE" | grep -qx "$name" || { print "dry run: $name would be uploaded"; continue; }
      gh release download "v$VERSION" --repo $GHREPO --pattern "$name" --dir "$WORK/existing" || die "could not download the existing $name"
      [[ $(shasum -a 256 "$WORK/existing/$name" | cut -d' ' -f1) == $WANT[$name] ]] \
        || print "dry run: a real run would refuse: v$VERSION on $REPO already holds a different $name"
    done
  fi
else
  # The tag goes on the commit checked in step 1; refuse if the checkout moved or changed since.
  STATUS=$(git -C "$ROOT" status --porcelain --untracked-files=all) || die "git status failed"
  [[ $(git -C "$ROOT" rev-parse HEAD) == $HEAD && -z $STATUS ]] \
    || die "the checkout changed since step 1 (HEAD was $HEAD); nothing uploaded"
  # The release is made from the tag: make it on the checked commit if needed, push it, and read it back from origin
  # before anything is uploaded or published.
  if (( ! TAGGED )); then
    git -C "$ROOT" tag -a "v$VERSION" -m "Talk & Read $VERSION" "$HEAD" || die "git tag failed"
    TAGGED=1
  fi
  git -C "$ROOT" push origin "refs/tags/v$VERSION" || die "could not push tag v$VERSION (rerun with --resume$BETAFLAG --zip ${(q)SRC_ZIP} --dmg ${(q)SRC_DMG})"
  RTAGS=$(git -C "$ROOT" ls-remote origin "refs/tags/v$VERSION" "refs/tags/v$VERSION^{}") \
    || die "could not read tag v$VERSION back from origin; nothing uploaded (rerun with --resume$BETAFLAG --zip ${(q)SRC_ZIP} --dmg ${(q)SRC_DMG})"
  RTAG=$(print -r -- "$RTAGS" | sort -k2 | tail -1 | cut -f1)
  [[ $RTAG == $HEAD ]] || die "tag v$VERSION on origin is '$RTAG', not $HEAD; nothing uploaded"
  if (( EXISTS )); then
    # A full release must not be a prerelease (it is not what /releases/latest serves, so the website must not point
    # at it), and a beta must be one. A draft is what an interrupted gh release create leaves: it is finished below
    # once its assets check out.
    STATE=$(gh release view "v$VERSION" --repo $GHREPO --json isDraft,isPrerelease --jq '"\(.isDraft) \(.isPrerelease)"')
    [[ $STATE == *" $PRE" ]] || die "v$VERSION on $REPO is not a $( (( BETA )) && print "beta prerelease" || print "full release" ) (--beta must match the earlier run; --promote publishes a beta); nothing uploaded"
    HAVE=$(gh release view "v$VERSION" --repo $GHREPO --json assets --jq '.assets[].name')
    missing=()
    for name in $NAMES; do   # every asset already there is checked first; only then is a missing one uploaded
      if print -r -- "$HAVE" | grep -qx "$name"; then
        print "v$VERSION already has $name; checking it is this file"
        gh release download "v$VERSION" --repo $GHREPO --pattern "$name" --dir "$WORK/existing" || die "could not download the existing $name"
        [[ $(shasum -a 256 "$WORK/existing/$name" | cut -d' ' -f1) == $WANT[$name] ]] \
          || die "v$VERSION on $REPO already holds a different $name: refusing a conflicting release; nothing uploaded, the website appcast is unchanged"
      else
        missing+=($name)
      fi
    done
    for name in $missing; do gh release upload "v$VERSION" "$WORK/$name" --repo $GHREPO || die "gh release upload $name failed"; done
  else
    # Created as a draft and published only after both assets are downloaded back and verified, below.
    STATE="true $PRE"
    gh release create "v$VERSION" --draft "${PREFLAG[@]}" --verify-tag "$WORK/Talk_and_Read_$VERSION.zip" "$WORK/Talk_and_Read_$VERSION.dmg" --repo $GHREPO --title "Talk & Read $VERSION" --notes-file "$NOTES" || die "gh release create failed (rerun with --resume$BETAFLAG --zip ${(q)SRC_ZIP} --dmg ${(q)SRC_DMG})"
  fi
  for name in $NAMES; do
    gh release download "v$VERSION" --repo $GHREPO --pattern "$name" --dir "$WORK/remote" || die "could not download $name back (rerun with --resume$BETAFLAG --zip ${(q)SRC_ZIP} --dmg ${(q)SRC_DMG})"
    [[ $(shasum -a 256 "$WORK/remote/$name" | cut -d' ' -f1) == $WANT[$name] ]] \
      || die "v$VERSION on $REPO holds a different $name (sha256 differs): refusing a conflicting release; the website appcast is unchanged"
    print "Verified $name on the release (sha256 $WANT[$name])"
  done
  if [[ $STATE == "true "* ]]; then
    gh release edit "v$VERSION" --repo $GHREPO --draft=false --verify-tag || die "could not publish the draft v$VERSION (rerun with --resume$BETAFLAG --zip ${(q)SRC_ZIP} --dmg ${(q)SRC_DMG})"
  fi
  [[ $(gh release view "v$VERSION" --repo $GHREPO --json isDraft,isPrerelease --jq '"\(.isDraft) \(.isPrerelease)"') == "false $PRE" ]] \
    || die "v$VERSION on $REPO is still a draft, or its prerelease flag is not $PRE"
  print "Published v$VERSION"
  print "Zip (appcast): $URL"
  print "DMG (website): $DMG_URL"
  (( BETA )) || { print "\nRelease object for lib/apps.json:"; release_object; }
fi

step "6. Website appcast"
if (( DRY )); then
  APPCAST="$OUT/appcast.xml"
  /bin/cp "$WORK/appcast.xml" "$APPCAST"
else
  [[ $(digest "$APPCAST") == $SEEN ]] || die "$APPCAST changed while this ran; rerun with --resume$BETAFLAG --zip ${(q)SRC_ZIP} --dmg ${(q)SRC_DMG}"
  mkdir -p "${APPCAST:h}"
  /bin/cp "$WORK/appcast.xml" "$APPCAST.tmp.$$" && /bin/mv -f "$APPCAST.tmp.$$" "$APPCAST" || die "could not write $APPCAST"
fi
print "Wrote $APPCAST"

step "7. Tag v$VERSION"
if (( DRY )); then
  print "dry run: the tag is made and pushed in step 5"
  print "\nDry run done: appcast $APPCAST"
else
  print "v$VERSION is on HEAD and origin. The website session commits $APPCAST$( (( BETA )) || print " and the release object above" )."
fi
