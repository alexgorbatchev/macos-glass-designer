#!/usr/bin/env bash
# Build, notarize and publish a release from this Mac.
#
#   scripts/release.sh build <version>
#   scripts/release.sh publish <version> <notes.md>
#
# build checks out the release commit in a temporary worktree, runs `just check`
# there, signs the app with Developer ID and the hardened runtime, notarizes and
# staples it, then wraps it in a disk image that is signed, notarized and
# stapled too. The release commit is origin's v<version> tag when it exists,
# otherwise HEAD, which must already be on origin/main.
#
# publish pushes the v<version> tag when origin lacks it, creates the GitHub
# release with the disk image and its checksum file, then downloads both again
# and checks them.
#
# Environment:
#   SIGNING_IDENTITY  Developer ID Application identity, name or SHA-1
#                     (default: the only one in the keychain)
#   NOTARY_PROFILE    notarytool keychain profile (default: AppleNotarization)
#   NOTARY_KEYCHAIN   keychain holding that profile (optional)
set -euo pipefail

cd "$(dirname "$0")/.."
root=$PWD
app_name="macOS Glass Designer"
repo="alexgorbatchev/macos-glass-designer"

die() {
  echo "release: $*" >&2
  exit 1
}

usage() {
  die "usage: scripts/release.sh build <version> | publish <version> <notes.md>"
}

command=${1:-}
version=${2:-}
[ -n "$command" ] && [ -n "$version" ] || usage
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$ ]] || die "version must look like 1.2.3, got $version"
tag="v$version"
out="dist/release/$version"
dmg_name="macos-glass-designer-$version-macos-arm64.dmg"
sums_name="macos-glass-designer-$version-SHA256SUMS.txt"

[ "$(uname -m)" = arm64 ] || die "build on an Apple Silicon Mac"

# The commit origin's tag points at, or nothing when origin has no such tag.
remote_tag_commit() {
  git ls-remote --tags origin "refs/tags/$tag^{}" "refs/tags/$tag" |
    awk -v peeled="refs/tags/$tag^{}" -v plain="refs/tags/$tag" '
      $2 == peeled { commit = $1; found = 1 }
      $2 == plain && !found { commit = $1 }
      END { print commit }'
}

# Globals so the exit trap still sees them after build returns.
work=""
src=""
mount=""

build() {
  local identity profile commit app volume dmg
  identity=${SIGNING_IDENTITY:-}
  if [ -z "$identity" ]; then
    local identities
    identities=$(security find-identity -v -p codesigning | grep -c '"Developer ID Application: ' || true)
    [ "$identities" = 1 ] || die "found $identities Developer ID Application identities; set SIGNING_IDENTITY"
    identity=$(security find-identity -v -p codesigning | awk -F'"' '/"Developer ID Application: / { print $2; exit }')
  fi
  profile=${NOTARY_PROFILE:-AppleNotarization}
  local notary=(--keychain-profile "$profile")
  [ -z "${NOTARY_KEYCHAIN:-}" ] || notary+=(--keychain "$NOTARY_KEYCHAIN")
  xcrun notarytool history "${notary[@]}" >/dev/null || die "notarytool profile $profile is not usable"

  git fetch --quiet origin main
  commit=$(remote_tag_commit)
  if [ -n "$commit" ]; then
    echo "release: building $tag at $commit" >&2
    git cat-file -e "$commit^{commit}" 2>/dev/null || git fetch --quiet origin "refs/tags/$tag:refs/tags/$tag"
  else
    commit=$(git rev-parse HEAD)
    git merge-base --is-ancestor "$commit" origin/main || die "HEAD $commit is not on origin/main; push it first"
    echo "release: origin has no $tag; building HEAD $commit" >&2
  fi

  mkdir -p .tmp
  work=$(mktemp -d "$root/.tmp/release-$version-XXXXXX")
  src="$work/src"
  cleanup() {
    [ -z "$mount" ] || hdiutil detach -quiet "$mount" 2>/dev/null || true
    git -C "$root" worktree remove --force "$src" 2>/dev/null || true
    rm -rf "$work"
  }
  trap cleanup EXIT

  git worktree add --quiet --detach "$src" "$commit"
  local plist_version
  plist_version=$(plutil -extract CFBundleShortVersionString raw "$src/Resources/Info.plist")
  [ "$plist_version" = "$version" ] || die "Info.plist at $commit says $plist_version, not $version"

  (cd "$src" && just check)

  volume="$work/volume"
  mkdir -p "$volume"
  ditto "$src/dist/$app_name.app" "$volume/$app_name.app"
  app="$volume/$app_name.app"

  # The app has one executable; anything else would need signing first, inside out.
  local executables
  executables=$(find "$app" -type f -exec file {} + | grep -c 'Mach-O' || true)
  [ "$executables" = 1 ] || die "the app holds $executables Mach-O files; sign nested code inside out before the app"

  codesign --force --options runtime --timestamp --sign "$identity" "$app"
  codesign --verify --deep --strict --verbose=2 "$app"
  if codesign -d --entitlements - --xml "$app" 2>/dev/null | grep -q get-task-allow; then
    die "the signed app carries the get-task-allow entitlement"
  fi

  # Send a file to Apple and wait for its verdict. Submission records and logs
  # stay under dist/release/<version>/notary so an interrupted wait can be
  # resumed with `xcrun notarytool wait <id>` instead of uploading again.
  local records="$root/$out/notary"
  rm -rf "$records"
  mkdir -p "$records"
  notarize() {
    local file=$1 base id status
    base=$(basename "$file")
    shasum -a 256 "$file" >"$records/$base.sha256"
    xcrun notarytool submit "$file" "${notary[@]}" --output-format json >"$records/$base.submit.json"
    id=$(jq -r .id "$records/$base.submit.json")
    echo "release: submitted $base as $id; waiting for Apple" >&2
    until xcrun notarytool wait "$id" "${notary[@]}" --timeout 60s --output-format json >"$records/$base.wait.json" 2>/dev/null; do
      status=$(jq -r '.status // "unknown"' "$records/$base.wait.json" 2>/dev/null || echo unknown)
      case "$status" in
        Invalid | Rejected) break ;;
      esac
      echo "release: $id still $status" >&2
    done
    xcrun notarytool info "$id" "${notary[@]}" --output-format json >"$records/$base.info.json"
    xcrun notarytool log "$id" "${notary[@]}" "$records/$base.log.json" >/dev/null
    status=$(jq -r .status "$records/$base.info.json")
    echo "release: notarization $id of $base: $status" >&2
    [ "$status" = Accepted ] || {
      cat "$records/$base.log.json" >&2
      exit 1
    }
    jq -e '.issues == null or .issues == []' "$records/$base.log.json" >/dev/null ||
      echo "release: warning: Apple's log for $base lists issues; see $records/$base.log.json" >&2
  }

  ditto -c -k --sequesterRsrc --keepParent "$app" "$work/app.zip"
  notarize "$work/app.zip"
  xcrun stapler staple "$app"
  xcrun stapler validate "$app"
  spctl --assess --type execute --verbose=4 "$app"

  ln -s /Applications "$volume/Applications"
  dmg="$work/$dmg_name"
  hdiutil create -quiet -volname "$app_name" -srcfolder "$volume" -format UDZO "$dmg"
  codesign --force --timestamp --sign "$identity" "$dmg"
  notarize "$dmg"
  xcrun stapler staple "$dmg"
  xcrun stapler validate "$dmg"
  spctl --assess --type open --context context:primary-signature --verbose=4 "$dmg"

  # What people get is what was checked.
  mount=$(mktemp -d /tmp/glass-dmg.XXXXXX)
  hdiutil attach -quiet -nobrowse -readonly -mountpoint "$mount" "$dmg"
  xcrun stapler validate "$mount/$app_name.app"
  spctl --assess --type execute --verbose=4 "$mount/$app_name.app"
  hdiutil detach -quiet "$mount"
  mount=""

  rm -f "$out/$dmg_name" "$out/$sums_name" "$out/commit"
  mv "$dmg" "$out/$dmg_name"
  (cd "$out" && shasum -a 256 "$dmg_name" >"$sums_name")
  echo "$commit" >"$out/commit"
  echo "release: $out/$dmg_name is signed, notarized and stapled" >&2
}

publish() {
  local notes=${1:-}
  [ -n "$notes" ] || usage
  [ -s "$notes" ] || die "release notes $notes are missing or empty"
  [ -s "$out/$dmg_name" ] && [ -s "$out/$sums_name" ] && [ -s "$out/commit" ] ||
    die "$out is incomplete; run scripts/release.sh build $version"
  (cd "$out" && shasum -a 256 -c "$sums_name" >/dev/null) || die "$out/$dmg_name does not match its checksum"
  gh release view "$tag" --repo "$repo" >/dev/null 2>&1 && die "release $tag already exists"

  local commit remote
  commit=$(cat "$out/commit")
  remote=$(remote_tag_commit)
  if [ -z "$remote" ]; then
    git fetch --quiet origin main
    git merge-base --is-ancestor "$commit" origin/main || die "$commit is not on origin/main"
    if git rev-parse -q --verify "refs/tags/$tag" >/dev/null; then
      [ "$(git rev-parse "$tag^{commit}")" = "$commit" ] || die "local $tag does not point at $commit"
    else
      git tag -a "$tag" -m "$app_name $version" "$commit"
    fi
    git push origin "refs/tags/$tag"
  elif [ "$remote" != "$commit" ]; then
    die "origin's $tag points at $remote, but $out was built from $commit"
  fi

  local flags=(--repo "$repo" --verify-tag --title "$app_name $tag" --notes-file "$notes")
  if [[ "$version" == *-* ]]; then flags+=(--prerelease); else flags+=(--latest); fi
  gh release create "$tag" "${flags[@]}" "$out/$dmg_name" "$out/$sums_name"

  mkdir -p .tmp
  check=$(mktemp -d "$root/.tmp/release-check-XXXXXX")
  trap 'rm -rf "$check"' EXIT
  gh release download "$tag" --repo "$repo" --dir "$check"
  (cd "$check" && shasum -a 256 -c "$sums_name")
  gh release view "$tag" --repo "$repo" --json url --jq .url
}

case "$command" in
  build) build ;;
  publish) publish "${3:-}" ;;
  *) usage ;;
esac
