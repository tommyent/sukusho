#!/bin/zsh
# Check the optimizer build and release gates using local fixtures, without compiling or signing.
set -euo pipefail
cd "${0:A:h:h}"
scratch="$(mktemp -d)"
trap 'trash "$scratch" || print -ru2 -- "check-release-helpers: fixture kept at $scratch"' EXIT
fixture="$scratch/repo"
source_repo="$scratch/source"
mkdir -p "$fixture"/{scripts,Vendor/optimizers} "$scratch"/{bin,source,dirty,stale/libwebp-arm64}
cp scripts/{release.sh,optimizer-helpers.sha256} "$fixture/scripts/"
cp Vendor/optimizers/{oxipng,cwebp,webpmux,cjpeg,jpegtran,VERSIONS.txt} "$fixture/Vendor/optimizers/"

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_ALLOW_PROTOCOL=file
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=advice.detachedHead GIT_CONFIG_VALUE_0=false
local_git() { git -c core.hooksPath=/dev/null -c user.name=Fixture -c user.email=fixture@example.com "$@"; }
git_fixture() { local_git -C "$fixture" "$@"; }
local_git -C "$source_repo" init -q --template=
print -r -- 'pinned source' > "$source_repo/README"
local_git -C "$source_repo" add README
local_git -C "$source_repo" commit -qm 'Pinned dependency'
local_git -C "$source_repo" tag fixture
pin="$(local_git -C "$source_repo" rev-parse HEAD)"
export OPTIMIZER_FIXTURE_SOURCE="$source_repo"
sed "/^fetch /s@https://.*@\"file://\$OPTIMIZER_FIXTURE_SOURCE\" fixture $pin@" \
    scripts/build-optimizers.sh > "$fixture/scripts/build-optimizers.sh"
chmod +x "$fixture/scripts/build-optimizers.sh"

git_fixture init -q --template=
git_fixture add .
git_fixture commit -qm 'Reviewed helpers'
(cd "$fixture" && shasum -a 256 -c scripts/optimizer-helpers.sha256)

local_git clone -q --depth 1 --branch fixture "file://$source_repo" "$scratch/dirty/oxipng"
print -r -- 'local edit' > "$scratch/dirty/oxipng/README"
print -r -- 'old CMake output' > "$scratch/stale/libwebp-arm64/CMakeCache.txt"
ln -s /usr/bin/true "$scratch/bin/security"
for tool in xcodebuild codesign xcrun cargo rustc cmake; do
    ln -s /usr/bin/false "$scratch/bin/$tool"
done
export PATH="$scratch/bin:$PATH"

failures=0
refused() {
    local label=$1 reason=$2
    shift 2
    if "$@" > "$scratch/output" 2>&1 || ! grep -Fq -- "$reason" "$scratch/output"; then
        print -ru2 -- "check-release-helpers: $label expected '$reason', got: $(< "$scratch/output")"
        failures=1
    else
        print -r -- "check-release-helpers: $label passed"
    fi
}
refused 'dirty source folder' 'WORK must be empty' env WORK="$scratch/dirty" "$fixture/scripts/build-optimizers.sh"
refused 'stale output folder' 'WORK must be empty' env WORK="$scratch/stale" "$fixture/scripts/build-optimizers.sh"
git_fixture diff --exit-code HEAD -- Vendor/optimizers
[[ -z "$(git_fixture status --porcelain -- Vendor/optimizers)" ]]

# A valid manifest lets either release mode proceed to its signing identity check.
for personal in '' 1; do
    refused "approved helper inputs (PERSONAL=${personal:-unset})" 'expected one Developer ID Application identity' \
        env BETA= PERSONAL="$personal" DEVELOPER_ID= "$fixture/scripts/release.sh"
done

license_dir="$fixture/Vendor/optimizers/OptimizerLicenses"
mkdir "$license_dir"
print -r -- 'stray license text' > "$license_dir/stray.txt"
refused 'untracked vendor file' 'commit or remove the untracked files first' \
    env BETA= PERSONAL= DEVELOPER_ID= "$fixture/scripts/release.sh"
mv "$license_dir/stray.txt" "$scratch/"

# Move the first line to the end so the hashes are correct but the order differs.
manifest=scripts/optimizer-helpers.sha256
first_hash="$(head -n 1 "$manifest")"
{ tail -n +2 "$manifest"; print -r -- "$first_hash"; } > "$fixture/$manifest"
git_fixture commit -qm 'Reorder reviewed hashes' -- "$manifest"
refused 'reordered manifest shows the misplaced line' "+$first_hash" \
    env BETA= PERSONAL= DEVELOPER_ID= "$fixture/scripts/release.sh"
git_fixture revert --no-edit HEAD >/dev/null

# Commit both the changed file and its generated metadata so the old clean-tree check passes.
helper="$fixture/Vendor/optimizers/cwebp"
print -r -- 'different helper bytes' > "$helper"
digest="$(shasum -a 256 "$helper" | cut -d' ' -f1)"
sed -i '' "s/^cwebp:.*/cwebp: x86_64 arm64, $(stat -f %z "$helper") bytes, sha256 $digest/" "$fixture/Vendor/optimizers/VERSIONS.txt"
git_fixture add Vendor/optimizers
git_fixture commit -qm 'Helper replacement with generated metadata'
for personal in '' 1; do
    refused "changed helper (PERSONAL=${personal:-unset})" 'optimizer helper hashes do not match' \
        env BETA= PERSONAL="$personal" DEVELOPER_ID= "$fixture/scripts/release.sh"
done
exit "$failures"
