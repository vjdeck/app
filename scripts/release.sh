#!/bin/bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage:
  scripts/release.sh patch|minor|major|VERSION [--dry-run]
  scripts/release.sh X.Y.Z-bN --notes-file FILE [--dry-run]

Examples:
  scripts/release.sh patch
  scripts/release.sh 1.6.0
  scripts/release.sh minor --dry-run
  scripts/release.sh 1.7.0-b1 --notes-file build/notes.md

Publishes VJDeck to the vjdeck/app GitHub Releases. Installed copies check
that repository on launch and update themselves from the VJDeck-VERSION.zip
asset; VJDeck.dmg is for manual installs. Newer copies first try
VJDeck-VERSION-slim.zip, which leaves out large parts that rarely change, and
reuse their installed copy of each part (VJDeck-VERSION-components.json lists
them). A changed part downloads from outside the app release: Deno from Deno's
own release, other parts from vjdeck/cef, where each version of a
part is uploaded once, named by its code directory hash. The separate Intel build (x86_64 only,
no Web Browser) ships as VJDeck-Intel.dmg and VJDeck-VERSION-x86_64.zip, which
Intel copies update from; it has no slim zip or parts. Copies up to 1.8.0 check vjdeck/site
instead, where the last release (v1.9.0) moves them onto vjdeck/app. Keep that
release; new releases are not mirrored there.

Run from a clean main that matches origin/main. The script bumps
Resources/Info.plist, builds Release for Apple silicon and then for Intel, re-signs
ad hoc, packages the zips and DMGs,
commits "Bump version to vVERSION", tags and pushes it, and creates the release.
The matching "## [VERSION]" section of CHANGELOG.md becomes the release notes.

A beta (X.Y.Z-bN) ships the same files as a prerelease, with the notes in FILE.
Its version is only in the built apps: Resources/Info.plist is restored after the
builds, and the tag goes on the current commit without a version commit.
EOF
}

die() {
  echo "Error: $*" >&2
  exit 1
}

validate_semver() {
  [[ "$1" =~ ^(0|[1-9][0-9]*)[.](0|[1-9][0-9]*)[.](0|[1-9][0-9]*)$ ]]
}

validate_beta() {
  [[ "$1" =~ ^(.+)-b[1-9][0-9]*$ ]] && validate_semver "${BASH_REMATCH[1]}"
}

# Prints "draft" or "published", then the asset names of part release $1. Fails when it can't be read.
part_release() {
  gh release view "$1" -R "$PARTS_REPO" --json isDraft,assets \
    --jq '(if .isDraft then "draft" else "published" end), .assets[].name'
}

# True when listing $1 (from part_release) is a published release holding asset $2.
part_is_published() {
  [[ "$(head -n 1 <<<"$1")" == published ]] && tail -n +2 <<<"$1" | grep -qxF "$2"
}

semver_gt() {
  local left="$1"
  local right="$2"
  local left_major left_minor left_patch
  local right_major right_minor right_patch

  IFS=. read -r left_major left_minor left_patch <<<"$left"
  IFS=. read -r right_major right_minor right_patch <<<"$right"

  (( left_major > right_major )) && return 0
  (( left_major < right_major )) && return 1
  (( left_minor > right_minor )) && return 0
  (( left_minor < right_minor )) && return 1
  (( left_patch > right_patch ))
}

RELEASE_REPO="vjdeck/app"
# Update parts other than Deno, one release per part version (tag "<name>-<CDHash prefix>"). Released
# apps' manifests point at them, so never delete them.
PARTS_REPO="vjdeck/cef"
APP_NAME="VJDeck"
# Parts shipped separately as "name|bundle-relative path". The updater reuses the installed copy of
# a part when its code directory hash (CDHash) matches, so list only parts that rarely change.
# Deno is Deno Land's signed build as released, so its manifest entry points at Deno's release.
COMPONENTS=(
  "CEF|Contents/Frameworks/Chromium Embedded Framework.framework"
  "Deno|Contents/Helpers/deno"
)
info_plist="Resources/Info.plist"
plistbuddy="/usr/libexec/PlistBuddy"
web_tools_script="scripts/fetch-web-tools.sh"

start_dir="$PWD"
repo_root="$(git rev-parse --show-toplevel 2>/dev/null)" || die "not inside a git repository"
cd "$repo_root"

target=""
dry_run=0
notes_source=""
while [[ $# -gt 0 ]]; do
  arg="$1"
  shift
  case "$arg" in
    -h|--help)
      usage
      exit 0
      ;;
    --dry-run)
      dry_run=1
      ;;
    --notes-file)
      [[ $# -ge 1 && -n "$1" ]] || die "--notes-file needs a file"
      # Relative to where the script was started, not to the repository root.
      notes_source="$1"
      [[ "$notes_source" == /* ]] || notes_source="$start_dir/$notes_source"
      shift
      ;;
    major|minor|patch|v[0-9]*|[0-9]*)
      [[ -z "$target" ]] || die "specify only one version target"
      target="${arg#v}"
      ;;
    *)
      usage >&2
      die "unknown argument: $arg"
      ;;
  esac
done
[[ -n "$target" ]] || { usage >&2; exit 64; }

current_version="$("$plistbuddy" -c "Print :CFBundleShortVersionString" "$info_plist")"
current_build="$("$plistbuddy" -c "Print :CFBundleVersion" "$info_plist")"
validate_semver "$current_version" || die "current version is not x.y.z: $current_version"
[[ "$current_version" == "$current_build" ]] \
  || die "CFBundleShortVersionString ($current_version) and CFBundleVersion ($current_build) differ"

case "$target" in
  major|minor|patch)
    IFS=. read -r major minor patch <<<"$current_version"
    case "$target" in
      major) (( major += 1 )); minor=0; patch=0 ;;
      minor) (( minor += 1 )); patch=0 ;;
      patch) (( patch += 1 )) ;;
    esac
    version="$major.$minor.$patch"
    ;;
  *)
    version="$target"
    validate_semver "$version" || validate_beta "$version" || die "target version is not x.y.z or x.y.z-bN: $version"
    ;;
esac
# A beta comes before the version it is named after, so that version must be newer than this one too.
base_version="${version%-b*}"
beta=0
[[ "$version" == "$base_version" ]] || beta=1
semver_gt "$base_version" "$current_version" || die "target version $version must be greater than current version $current_version"

tag="v$version"
out_dir="$repo_root/build/release"
# Its DMGs have the same names as the stable ones.
[[ "$beta" == 0 ]] || out_dir="$repo_root/build/beta-$version"
zip="$out_dir/$APP_NAME-$version.zip"
dmg="$out_dir/$APP_NAME.dmg"
slim_zip="$out_dir/$APP_NAME-$version-slim.zip"
manifest="$out_dir/$APP_NAME-$version-components.json"
# The separate Intel app. AppUpdater looks for this zip name on Intel Macs.
intel_dmg="$out_dir/$APP_NAME-Intel.dmg"
intel_zip="$out_dir/$APP_NAME-$version-x86_64.zip"
assets=("$dmg" "$zip" "$slim_zip" "$manifest" "$intel_dmg" "$intel_zip")
# Zips of the parts that vjdeck/cef does not have yet.
parts_dir="$out_dir/parts"
# The pinned Deno that the build embeds; Deno's release serves this exact file.
deno_version="$(sed -n 's/^DENO_VERSION="\(.*\)"$/\1/p' "$web_tools_script" 2>/dev/null)" || deno_version=""
deno_sha256="$(sed -n 's/^DENO_BINARY_SHA256="\(.*\)"$/\1/p' "$web_tools_script" 2>/dev/null)" || deno_sha256=""
[[ -n "$deno_version" && "$deno_sha256" =~ ^[0-9a-f]{64}$ ]] || die "cannot read the pinned Deno from $web_tools_script"
deno_url="https://github.com/denoland/deno/releases/download/v$deno_version/deno-aarch64-apple-darwin.zip"
if [[ "$beta" == 1 ]]; then
  [[ -n "$notes_source" ]] || die "a beta needs its release notes: --notes-file FILE"
  notes="$(cat "$notes_source")" || die "cannot read the release notes: $notes_source"
  notes_from="$notes_source"
else
  [[ -z "$notes_source" ]] || die "--notes-file is only for betas; $version takes its notes from CHANGELOG.md"
  notes="$(awk -v heading="## [$version]" '
    $0 == heading || index($0, heading " ") == 1 { found = 1; next }
    found && /^## / { exit }
    found { print }
    END { if (!found) exit 1 }
  ' CHANGELOG.md)" || die "add a ## [$version] section to CHANGELOG.md before releasing"
  notes_from="CHANGELOG.md [$version]"
fi
[[ -n "${notes//[[:space:]]/}" ]] || die "$notes_from must contain release notes"

if [[ "$dry_run" == "1" ]]; then
  echo "Current version: $current_version"
  echo "Next version:    $version"
  if [[ "$beta" == 1 ]]; then
    echo "Prerelease:      yes, without a version commit"
  else
    echo "Commit message:  Bump version to $tag"
  fi
  echo "Tag:             $tag"
  echo "Release:         https://github.com/$RELEASE_REPO/releases/tag/$tag"
  asset_list=""
  for asset in "${assets[@]}"; do asset_list+="${asset_list:+, }$(basename "$asset")"; done
  echo "Assets:          $asset_list"
  echo "Parts:           Deno from Deno $deno_version's release; others from $PARTS_REPO when changed"
  echo "Notes:           $notes_from"
  exit 0
fi

command -v gh >/dev/null 2>&1 || die "gh is required: brew install gh"
gh auth status >/dev/null 2>&1 || die "gh is not logged in: gh auth login"
for repository in "$RELEASE_REPO" "$PARTS_REPO"; do
  [[ "$(gh api "repos/$repository" --jq '.permissions.push // false')" == true ]] \
    || die "the gh token needs write access to $repository"
done
[[ "$(git branch --show-current)" == main ]] || die "run from the main branch"
[[ -z "$(git status --porcelain)" ]] || die "working tree must be clean before releasing"
git fetch --quiet --tags origin main
[[ "$(git rev-parse HEAD)" == "$(git rev-parse origin/main)" ]] || die "main must match origin/main"
if git rev-parse -q --verify "refs/tags/$tag" >/dev/null; then
  die "tag already exists: $tag"
fi
if gh release view "$tag" -R "$RELEASE_REPO" >/dev/null 2>&1; then
  die "release already exists in $RELEASE_REPO: $tag"
fi

echo "Releasing $tag..."

# What a beta does differently: only its tag is pushed, and its release is a prerelease.
release_commit="$(git rev-parse HEAD)"
push_refs=(main "$tag")
create_flags=()
if [[ "$beta" == 1 ]]; then
  push_refs=("$tag")
  create_flags=(--prerelease)
fi

# Keep a recoverable state and print exact commands after any partial publication.
# release_committed: the version commit exists or, for a beta, everything before the tag is done.
release_committed=0
release_done=0
notes_file="$out_dir/notes-$version.md"
# Temporary copy of the app that the slim zip is made from; never left behind.
slim_stage="$out_dir/slim"
finish_release() {
  local status=$?
  # Closing a terminal can send HUP twice; the second must not stop this or the commands it runs.
  trap '' HUP TERM INT
  trap - EXIT
  # A script stopped by a signal such as SIGTERM can get here with status 0.
  [[ "$status" != 0 || "$release_done" == 1 ]] || status=1
  rm -rf "$slim_stage" "$parts_dir"
  if [[ "$status" != 0 ]]; then
    if [[ "$release_committed" == 0 ]]; then
      # Git handles signals itself, so a second one can still make it fail. It has passed by the retry.
      git restore --source=HEAD --staged --worktree -- "$info_plist" 2>/dev/null \
        || git restore --source=HEAD --staged --worktree -- "$info_plist"
      echo 'Release stopped before committing or tagging; the version file was restored.' >&2
    else
      echo 'Release stopped while publishing. Finish it with these commands:' >&2
      if ! git rev-parse -q --verify "refs/tags/$tag" >/dev/null; then
        printf '  git tag -a %q -m %q %q\n' "$tag" "VJDeck $tag" "$release_commit" >&2
      fi
      printf '  git push --atomic origin%s\n' "$(printf ' %q' "${push_refs[@]}")" >&2
      if gh release view "$tag" -R "$RELEASE_REPO" >/dev/null 2>&1; then
        printf '  gh release upload %q%s -R %q --clobber\n' "$tag" "$(printf ' %q' "${assets[@]}")" "$RELEASE_REPO" >&2
        # An interrupted create leaves a draft, which no installed app sees.
        printf '  gh release edit %q -R %q --title %q --notes-file %q --draft=false%s\n' "$tag" "$RELEASE_REPO" "$tag" "$notes_file" \
          "${create_flags[*]+ ${create_flags[*]}}" >&2
      else
        printf '  gh release create %q%s -R %q --title %q --notes-file %q%s\n' \
          "$tag" "$(printf ' %q' "${assets[@]}")" "$RELEASE_REPO" "$tag" "$notes_file" \
          "${create_flags[*]+ ${create_flags[*]}}" >&2
        echo '  If the release was partially created, use gh release upload --clobber and gh release edit --draft=false instead.' >&2
      fi
    fi
  fi
  exit "$status"
}
trap finish_release EXIT
mkdir -p "$out_dir"
printf '%s\n' "$notes" >"$notes_file"
"$plistbuddy" \
  -c "Set :CFBundleShortVersionString $version" \
  -c "Set :CFBundleVersion $base_version" \
  "$info_plist"

derived_data="$repo_root/build/DerivedData"
"$repo_root/scripts/build-dmg.sh" --derived-data "$derived_data" --output "$dmg"
app="$derived_data/Build/Products/Release/$APP_NAME.app"

built="$("$plistbuddy" -c "Print :CFBundleShortVersionString" "$app/Contents/Info.plist")"
[[ "$built" == "$version" ]] || die "built app reports version $built"

# The updater unpacks VJDeck.app from this zip; the DMG keeps the drag-to-Applications install.
ditto -c -k --keepParent "$app" "$zip"

# The slim zip, and the manifest giving each part's CDHash and download URL. The app's seal records
# each part's CDHash, so an assembled bundle passes codesign only with the exact parts built here.
rm -rf "$slim_stage" "$parts_dir"
ditto "$app" "$slim_stage/$APP_NAME.app"
manifest_entries=""
new_parts=()
for component in "${COMPONENTS[@]}"; do
  name="${component%%|*}"
  path="${component#*|}"
  item="$app/$path"
  [[ -e "$item" ]] || die "missing $name in the built app: $path"
  cdhash="$(codesign -d -vvv "$item" 2>&1 | sed -n 's/^CDHash=//p')" || cdhash=""
  [[ "$cdhash" =~ ^[0-9a-f]{40}$ ]] || die "no code directory hash for $name: $path"
  if [[ "$name" == Deno ]]; then
    # Deno's own zip holds this exact file at its top level, as the updater expects of a part.
    [[ "$(shasum -a 256 "$item" | awk '{print $1}')" == "$deno_sha256" ]] \
      || die "the built app's Deno is not Deno $deno_version as released: $path"
    url="$deno_url"
  else
    part_tag="$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')-${cdhash:0:12}"
    part_asset="$name.zip"
    url="https://github.com/$PARTS_REPO/releases/download/$part_tag/$part_asset"
    # A draft (left by a create that failed before publishing) is not downloadable, so it counts as
    # missing. So does a failed lookup; the upload below looks again before changing anything.
    listing="$(part_release "$part_tag" 2>/dev/null)" || listing=""
    if ! part_is_published "$listing" "$part_asset"; then
      part_zip="$parts_dir/$part_tag/$part_asset"
      mkdir -p "$(dirname "$part_zip")"
      # The archive holds the part itself at its top level. --keepParent does that for a folder, but
      # on a file it also stores the parent folder. No extended attributes: they are not sealed, and
      # quarantine must not travel.
      if [[ -d "$item" ]]; then
        ditto -c -k --norsrc --noqtn --keepParent "$item" "$part_zip"
      else
        ditto -c -k --norsrc --noqtn "$item" "$part_zip"
      fi
      new_parts+=("$part_tag|$part_zip")
    fi
  fi
  rm -rf "${slim_stage:?}/$APP_NAME.app/$path"
  # Copies up to 1.11 look for "asset" in the app release and, not finding it there, take the full
  # zip unless their installed part matches.
  manifest_entries+="${manifest_entries:+,}
    {\"name\": \"$name\", \"path\": \"$path\", \"cdhash\": \"$cdhash\", \"asset\": \"$(basename "$url")\", \"url\": \"$url\"}"
done
ditto -c -k --keepParent "$slim_stage/$APP_NAME.app" "$slim_zip"
rm -rf "$slim_stage"
printf '{\n  "format": 1,\n  "slim": "%s",\n  "components": [%s\n  ]\n}\n' \
  "$(basename "$slim_zip")" "$manifest_entries" >"$manifest"

# The Intel app is its own x86_64 build (not universal) without the Web Browser or CEF: a DMG for
# manual installs and a full zip for its updater, with no slim zip or parts.
intel_derived_data="$repo_root/build/DerivedData-x86_64"
"$repo_root/scripts/build-dmg.sh" --arch x86_64 --derived-data "$intel_derived_data" --output "$intel_dmg"
intel_app="$intel_derived_data/Build/Products/Release/$APP_NAME.app"
built="$("$plistbuddy" -c "Print :CFBundleShortVersionString" "$intel_app/Contents/Info.plist")"
[[ "$built" == "$version" ]] || die "built Intel app reports version $built"
ditto -c -k --keepParent "$intel_app" "$intel_zip"

# New part versions go up before the version commit; one left behind by a later failure is reused.
# A published part zip is never replaced: older manifests download it. Only a draft's is (--clobber
# deletes the old file first). An unreadable release goes to create, which fails if it exists.
for part in ${new_parts[@]+"${new_parts[@]}"}; do
  part_tag="${part%%|*}"
  part_zip="${part#*|}"
  part_asset="$(basename "$part_zip")"
  if listing="$(part_release "$part_tag" 2>/dev/null)"; then
    if part_is_published "$listing" "$part_asset"; then
      echo "$part_tag is already in $PARTS_REPO"
      continue
    elif [[ "$(head -n 1 <<<"$listing")" == draft ]]; then
      gh release upload "$part_tag" "$part_zip" -R "$PARTS_REPO" --clobber
      gh release edit "$part_tag" -R "$PARTS_REPO" --draft=false --latest=false
    else
      gh release upload "$part_tag" "$part_zip" -R "$PARTS_REPO"
    fi
  else
    # --latest=false keeps the repository's Latest badge on its CEF engine build.
    gh release create "$part_tag" "$part_zip" -R "$PARTS_REPO" --title "$part_tag" --latest=false \
      --notes "VJDeck update part. Released apps download it from here; do not delete."
  fi
  echo "Uploaded $part_tag to $PARTS_REPO"
done
rm -rf "$parts_dir"

if [[ "$beta" == 1 ]]; then
  git restore --source=HEAD --staged --worktree -- "$info_plist"
else
  git commit --quiet -m "Bump version to $tag" "$info_plist"
  release_commit="$(git rev-parse HEAD)"
fi
release_committed=1
git tag -a "$tag" -m "VJDeck $tag" "$release_commit"
git push --atomic --quiet origin "${push_refs[@]}"

gh release create "$tag" "${assets[@]}" -R "$RELEASE_REPO" --title "$tag" --notes-file "$notes_file" \
  ${create_flags[@]+"${create_flags[@]}"}
release_done=1
echo "Published https://github.com/$RELEASE_REPO/releases/tag/$tag"
