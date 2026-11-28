#!/bin/zsh
# Builds, signs, notarizes and publishes a Lumerist release.
#
#   zsh Scripts/release.sh --dry-run    everything except notarization and upload
#   zsh Scripts/release.sh              full release as a GitHub *pre-release*
#   zsh Scripts/release.sh --final      full release, not marked as pre-release
#
# Options: --notary-profile NAME (default lumerist-notary), --repo OWNER/NAME
# (default ziago/Lumerist).
#
# One-time setup on the release Mac:
#   1. A "Developer ID Application" certificate in the login keychain.
#   2. Notarization credentials, stored once (the password is an app-specific
#      password from appleid.apple.com, typed at the prompt, never in files):
#        xcrun notarytool store-credentials lumerist-notary --apple-id <email> --team-id <TEAMID>
#   3. gh logged in with permission to create releases on the repository.
#   4. The update signing key (ECDSA P-256) in the login keychain, generic
#      password "lumerist-update-signing" holding the base64 of its PKCS#8 PEM.
#      It signs SHA256SUMS, without which the app does not update itself; its
#      public key is in Shared/update-public-keys.json and built into the app.
#      Never in files or in CI.
#
# The version comes from the top-level VERSION file; release notes come from
# the matching "## [x.y.z]" (or "## x.y.z") section of CHANGELOG.md, which
# starts with "### Highlights" (the app's update window shows them).
# Output: build/release/<version>/ (git-ignored).
#
# Mac and Windows ship together. A release downloads the Windows packages
# itself: the "windows-packages" artifact of the one successful CI run that a
# push to main started for this exact commit. A run started by a pull request
# (whose workflow and build scripts the pull request controls) is never used.
# A dry run uses build/release/<version>/windows/ as it is, and only warns
# when packages are missing.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
source "$root/Scripts/plugin-version.zsh"

dry_run=0
prerelease=1
profile="lumerist-notary"
repo="ziago/Lumerist"
while (( $# > 0 )); do
  case "$1" in
    --dry-run) dry_run=1 ;;
    --final) prerelease=0 ;;
    --notary-profile) shift; profile="${1:?--notary-profile needs a name}" ;;
    --repo) shift; repo="${1:?--repo needs OWNER/NAME}" ;;
    -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
    *) print -u2 "Unknown option: $1"; exit 64 ;;
  esac
  shift
done

step() { print -P "%F{cyan}==>%f $*"; }
fail() { print -u2 -P "%F{red}error:%f $*"; exit 1; }
warn() { print -u2 -P "%F{yellow}warning:%f $*"; }

version="$(lumerist_version "$root")"
tag="v$version"
out="$root/build/release/$version"
app="$out/Lumerist.app"
zip="$out/Lumerist-$version.zip"
dmg="$out/Lumerist-$version.dmg"
notes="$out/release-notes.md"

# --- Preflight -------------------------------------------------------------
if (( dry_run )); then run_kind="dry run"; else run_kind="release"; fi
step "Lumerist $version → $repo ($run_kind)"

identity="${LUMERIST_SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Developer ID Application/ { print $2; exit }')}"
if [[ -z "$identity" ]]; then
  if (( dry_run )); then
    warn "No \"Developer ID Application\" identity: the dry run signs for development only."
  else
    fail "No \"Developer ID Application\" certificate in the keychain (needed for notarization)."
  fi
fi

if ! xcrun notarytool history --keychain-profile "$profile" >/dev/null 2>&1; then
  message="Notarization profile '$profile' is missing or not working. Create it once with:
    xcrun notarytool store-credentials $profile --apple-id <email> --team-id <TEAMID>"
  if (( dry_run )); then warn "$message"; else fail "$message"; fi
fi

mkdir -p "$out"
if [[ -f "$root/CHANGELOG.md" ]]; then
  # Literal match (index, not regex) on "## [x.y.z]" or "## x.y.z", so dots are
  # not wildcards and "1.0.0" never picks up a "1.0.0-beta" section.
  awk -v v="$version" '
    /^## / {
      if (found) exit
      heading = $0
      sub(/^## \[?/, "", heading)
      if (index(heading, v) == 1) {
        rest = substr(heading, length(v) + 1)
        if (rest ~ /^(\]|[ (]|$)/) { found = 1; next }
      }
    }
    found { print }
  ' "$root/CHANGELOG.md" > "$notes"
fi
if [[ ! -s "$notes" ]]; then
  message="CHANGELOG.md has no section for $version (expected a heading like '## [$version]')."
  if (( dry_run )); then warn "$message"; print "Lumerist $version" > "$notes"; else fail "$message"; fi
fi
# The app's update window shows the release's Highlights: the section starts
# with "### Highlights" and its "- " points (3 to 5, in plain text).
highlights="$(awk '
  NF == 0 { next }
  !started { if ($0 != "### Highlights") exit; started = 1; next }
  /^### / { exit }
  /^- / { count++ }
  END { print count + 0 }
' "$notes")"
if (( highlights == 0 )); then
  message="The $version section of CHANGELOG.md must start with \"### Highlights\" and at least one \"- \" point (the update window shows them)."
  if (( dry_run )); then warn "$message"; else fail "$message"; fi
elif (( highlights < 3 || highlights > 5 )); then
  warn "The $version Highlights have $highlights points; 3 to 5 read best in the update window."
fi
# Above the notes, which file to download. The update window reads only the
# Highlights, so this block never reaches it.
download_help="$(cat <<'EOF'
### Which file do I download?
- **Mac:** `Lumerist-VERSION.dmg`
- **Windows:** `Lumerist-VERSION-windows-x64-setup.exe`, or
  `Lumerist-VERSION-windows-arm64-setup.exe` on an ARM PC (*Settings → System →
  About → System type* tells you which). The `.zip` files hold the same app
  without an installer.
- **Nothing else.** `SHA256SUMS` and `SHA256SUMS.sig` are what Lumerist uses to
  check a new version before installing it, and *Source code* is for
  developers.
EOF
)"
{ print -r -- "${download_help//VERSION/$version}"; print; cat "$notes"; } > "$notes.new" && mv "$notes.new" "$notes"

if (( ! dry_run )); then
  gh auth status >/dev/null 2>&1 || fail "gh is not logged in (run: gh auth login)."
  gh release view "$tag" --repo "$repo" >/dev/null 2>&1 && fail "Release $tag already exists on $repo."
  # The published DMG must be built from exactly the commit the tag points to.
  git -C "$root" rev-parse --is-inside-work-tree >/dev/null 2>&1 || fail "Not a git repository."
  [[ -z "$(git -C "$root" status --porcelain)" ]] || fail "Uncommitted changes: commit or stash them first."
  git -C "$root" fetch --quiet --tags || fail "git fetch failed."
  upstream="$(git -C "$root" rev-parse '@{u}' 2>/dev/null)" || fail "The current branch has no upstream: push it first."
  [[ "$(git -C "$root" rev-parse HEAD)" == "$upstream" ]] || fail "HEAD is not pushed (or is behind its upstream)."
  [[ -z "$(git -C "$root" ls-remote --tags origin "refs/tags/$tag")" ]] || fail "Tag $tag already exists on the remote."
  head_commit="$(git -C "$root" rev-parse HEAD)"
  # Folders that ship as they are (the plug-in is copied whole into the app and
  # into Lightroom; the fonts by pattern): a file git ignores would ship too.
  ignored="$(git -C "$root" status --porcelain --ignored -- Lightroom/Lumerist.lrplugin Resources/Fonts | sed -n 's/^!! //p')"
  [[ -z "$ignored" ]] || fail "Files git ignores would ship with the release; remove them first:
$ignored"
fi

# --- Windows packages (built by CI on Windows, same version and commit) ------
windows="$out/windows"

# Downloads the packages from the CI run of the push to main for $head_commit.
# The search asks GitHub for push runs on main only, and the run is checked
# again on its own before anything of it is used.
fetch_windows_packages() {
  local -a runs
  runs=("${(@f)$(gh run list --repo "$repo" --workflow ci.yml --branch main --event push \
    --commit "$head_commit" --status success --limit 10 --json databaseId --jq '.[].databaseId')}")
  runs=(${runs:#}) # no run: no line, not an empty one
  (( ${#runs} == 1 )) || fail "Expected exactly one successful CI run of the push to main for $head_commit, found ${#runs}.
  Wait for CI to finish (gh run list --repo $repo --commit $head_commit), then try again."
  local run="${runs[1]}"
  local facts
  facts="$(gh run view "$run" --repo "$repo" --json event,headBranch,headSha,conclusion \
    --jq '[.event, .headBranch, .headSha, .conclusion] | join(" ")')"
  [[ "$facts" == "push main $head_commit success" ]] \
    || fail "CI run $run is not a successful push to main of $head_commit (it says: $facts)."
  local download
  download="$(mktemp -d "${TMPDIR:-/tmp}/lumerist-windows.XXXXXX")"
  gh run download "$run" --repo "$repo" -n windows-packages -D "$download" \
    || { rm -rf "$download"; fail "Could not download the windows-packages artifact of CI run $run (it is kept 14 days)."; }
  [[ -d "$download/$version/windows" ]] \
    || { rm -rf "$download"; fail "CI run $run has no Windows packages for $version."; }
  rm -rf "$windows"
  mv "$download/$version/windows" "$windows"
  rm -rf "$download"
  step "Windows packages: CI run $run (push to main, $head_commit)"
}
if (( ! dry_run )); then
  fetch_windows_packages
fi
windows_assets=()
for arch in x64 arm64; do
  for file in "Lumerist-$version-windows-$arch-setup.exe" "Lumerist-$version-windows-$arch.zip"; do
    windows_assets+=("$windows/$file" "$windows/$file.sha256")
  done
done
missing=()
for file in "${windows_assets[@]}"; do
  [[ -f "$file" ]] || missing+=("${file#$out/}")
done
if (( ${#missing} )); then
  message="Windows packages missing: ${missing[*]}
  A release downloads them from CI by itself; for a dry run, put a CI run's packages in $windows
  (gh run download <run> -n windows-packages -D build/release)."
  if (( dry_run )); then warn "$message"; windows_assets=(); else fail "$message"; fi
elif (( ! dry_run )); then
  [[ "$(cat "$windows/BUILD-COMMIT" 2>/dev/null)" == "$head_commit" ]] \
    || fail "The Windows packages were not built from $head_commit (see $windows/BUILD-COMMIT)."
fi
if (( ${#windows_assets} )); then
  ( cd "$windows" && shasum -a 256 -c -- *.sha256 >/dev/null ) || fail "A Windows package does not match its checksum."
  step "Windows packages: ${#windows_assets} files, checksums verified"
fi
# CI's .sha256 files only check the download above. SHA256SUMS has the same
# lines, so a release publishes the packages without them.
windows_packages=("${(@)windows_assets:#*.sha256}")

# --- Build ------------------------------------------------------------------
rm -rf "$app" "$zip" "$dmg" "$dmg.sha256"
if [[ -n "$identity" ]]; then
  step "Universal build, Developer ID signature, hardened runtime"
  LUMERIST_SIGN_IDENTITY="$identity" zsh "$root/Scripts/build-macos-app.sh" --release --output "$out"
else
  step "Universal build (development signature: dry run only)"
  zsh "$root/Scripts/build-macos-app.sh" --universal --output "$out"
fi

step "Checking the app"
codesign --verify --deep --strict --verbose=2 "$app"
lipo -archs "$app/Contents/MacOS/LumeristApp"
codesign -dv "$app" 2>&1 | grep -E "Authority=|flags=|Timestamp=" || true
[[ -f "$app/Contents/Resources/Lumerist.lrplugin/Info.lua" ]] || fail "The plug-in is missing from the app bundle."

# --- Notarize the app -----------------------------------------------------------
notarize() {
  local file="$1"
  local result
  # "|| true": a rejected submission must still reach the log below.
  result="$(xcrun notarytool submit "$file" --keychain-profile "$profile" --wait --output-format plist)" || true
  # Not "status": zsh reserves that name (the last exit code) and refuses to assign it.
  local outcome submission
  outcome="$(print -r -- "$result" | plutil -extract status raw -o - - 2>/dev/null || true)"
  submission="$(print -r -- "$result" | plutil -extract id raw -o - - 2>/dev/null || true)"
  if [[ "$outcome" != "Accepted" ]]; then
    [[ -n "$submission" ]] && xcrun notarytool log "$submission" --keychain-profile "$profile" || true
    fail "Notarization of $(basename "$file") ended with status: ${outcome:-unknown}"
  fi
}

ditto -c -k --sequesterRsrc --keepParent "$app" "$zip"
if (( dry_run )); then
  step "Dry run: skipping notarization and stapling of the app"
else
  step "Notarizing the app (this can take a few minutes)"
  notarize "$zip"
  xcrun stapler staple "$app"
  xcrun stapler validate "$app"
fi

# --- Disk image ------------------------------------------------------------
step "Building the disk image"
staging="$(mktemp -d "${TMPDIR:-/tmp}/lumerist-dmg.XXXXXX")"
trap 'rm -rf "$staging"' EXIT
ditto "$app" "$staging/Lumerist.app"
ln -s /Applications "$staging/Applications"
hdiutil create -volname "Lumerist $version" -srcfolder "$staging" -fs HFS+ -format UDZO -ov "$dmg" >/dev/null
if [[ -n "$identity" ]]; then
  codesign --force --timestamp --sign "$identity" "$dmg"
fi
if (( dry_run )); then
  step "Dry run: skipping notarization and stapling of the disk image"
else
  step "Notarizing the disk image"
  notarize "$dmg"
  xcrun stapler staple "$dmg"
  xcrun stapler validate "$dmg"
  spctl --assess --type open --context context:primary-signature --verbose "$dmg"
fi

# --- Signed checksums ---------------------------------------------------------
# The app's updater installs only a file listed in SHA256SUMS whose signature,
# SHA256SUMS.sig, matches a public key built into the app. SHA256SUMS: one line
# per published package ("<sha256>  <name>", sorted by name, LF); releases
# have no per-package .sha256 files. SHA256SUMS.sig: the base64 of the DER
# ECDSA P-256 / SHA-256 signature of SHA256SUMS' exact bytes. The private key (base64 of a PKCS#8
# PEM) stays in this Mac's Keychain, generic password "lumerist-update-signing":
# it never reaches CI, the repository or the disk. The public keys the app
# trusts (any one of them may sign) are in Shared/update-public-keys.json, the
# same file the app is checked against. /usr/bin/openssl (LibreSSL) so the
# release does not depend on Homebrew.
update_signing_service="lumerist-update-signing"
update_keys_file="$root/Shared/update-public-keys.json"
update_public_keys=()
key_count="$(plutil -extract updatePublicKeys raw -o - "$update_keys_file" 2>/dev/null)" \
  || fail "Cannot read the update public keys from $update_keys_file."
for (( index = 0; index < key_count; index++ )); do
  update_public_keys+=("$(plutil -extract "updatePublicKeys.$index" raw -o - "$update_keys_file")")
done
(( ${#update_public_keys} )) || fail "$update_keys_file lists no update public key."
sums="$out/SHA256SUMS"
sums_signature="$out/SHA256SUMS.sig"
rm -f "$sums" "$sums_signature"
summed=("$dmg" "${windows_packages[@]}")
for file in "${summed[@]}"; do
  print -r -- "$(shasum -a 256 < "$file" | cut -d ' ' -f 1)  ${file:t}"
done | LC_ALL=C sort -k 2 > "$sums"
step "SHA256SUMS: ${#summed} packages"

# True when the signature checks out against one of the keys the app trusts.
verify_sums() {
  local key
  for key in "${update_public_keys[@]}"; do
    /usr/bin/openssl dgst -sha256 \
      -verify <(print -r -- "$key" | base64 -d | /usr/bin/openssl pkey -pubin -inform DER) \
      -signature <(base64 -d < "$sums_signature") "$sums" >/dev/null 2>&1 && return 0
  done
  return 1
}
if ! security find-generic-password -s "$update_signing_service" >/dev/null 2>&1; then
  message="No \"$update_signing_service\" key in the Keychain: SHA256SUMS cannot be signed, and the app would not update itself."
  if (( dry_run )); then warn "$message"; rm -f "$sums"; else fail "$message"; fi
else
  # The key goes from the Keychain to openssl through a pipe, never a file.
  /usr/bin/openssl dgst -sha256 \
    -sign <(security find-generic-password -s "$update_signing_service" -w | base64 -d) "$sums" \
    | base64 > "$sums_signature" || fail "Signing SHA256SUMS failed."
  verify_sums || fail "SHA256SUMS.sig does not verify with any key in Shared/update-public-keys.json (is the Keychain key the right one?)."
  step "SHA256SUMS signed and verified"
fi
update_assets=()
[[ -s "$sums" && -s "$sums_signature" ]] && update_assets=("$sums" "$sums_signature")

# --- Publish ---------------------------------------------------------------
release_flags=(--title "Lumerist $version" --notes-file "$notes" --repo "$repo")
(( prerelease )) && release_flags+=(--prerelease)
if (( dry_run )); then
  step "Dry run complete. A real run would publish:"
  print "  gh release create $tag ${(q)dmg} ${(q)windows_packages[@]} ${(q)update_assets[@]} ${release_flags[*]}"
else
  # Created as a draft on the built commit, checked, and only then published,
  # so a half-uploaded release is never visible to users.
  step "Creating draft release $tag on GitHub"
  (( ${#update_assets} == 2 )) || fail "SHA256SUMS and its signature are missing."
  gh release create "$tag" "$dmg" "${windows_packages[@]}" "${update_assets[@]}" "${release_flags[@]}" --target "$head_commit" --draft
  assets="$(gh release view "$tag" --repo "$repo" --json assets --jq '.assets[].name')"
  for expected in "$(basename "$dmg")" "${windows_packages[@]:t}" "${update_assets[@]:t}"; do
    print -r -- "$assets" | grep -qxF "$expected" || fail "Draft $tag is missing $expected; fix it on GitHub before publishing."
  done
  step "Publishing $tag"
  gh release edit "$tag" --repo "$repo" --draft=false
  gh release view "$tag" --repo "$repo" --json url --jq .url
fi

print
print "Artifacts in $out:"
ls -lh "$out" | sed 1d
