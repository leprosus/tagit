#!/bin/sh
# Publish a patch release and its Homebrew formula. State is data, never sourced.
set -eu

make_command=${1:-make}
formula=${2:-../homebrew-tap/Formula/tagit.rb}
lock_owned=false
lock_directory=

fail() {
	printf '%s\n' "$*" >&2
	exit 1
}

cleanup() {
	status=$?
	trap - 0
	if test "$lock_owned" = true; then
		rm -f "$lock_directory/pid"
		rmdir "$lock_directory"
	fi
	if test "$status" -ne 0; then
		printf 'Deployment stopped. Fix the cause and run make deploy again to resume.\n' >&2
	fi
	exit "$status"
}
trap cleanup 0
trap 'exit 130' INT
trap 'exit 143' HUP TERM

# Write each checkpoint atomically, without evaluating its contents as shell code.
checkpoint() {
	printf '%s\n' "$2" > "$state/$1.tmp"
	mv -f "$state/$1.tmp" "$state/$1"
}

checksum() {
	checksum_output=$(shasum -a 256 "$1")
	printf '%s\n' "${checksum_output%% *}"
}

dirty_source() {
	git status --porcelain --untracked-files=all -- . ':(exclude)dist'
}

dirty_tap() {
	git -C "$tap" status --porcelain --untracked-files=all -- "$@"
}

is_release_commit() {
	test "$(git -C "$1" log -1 --format=%P)" = "$2" &&
		test "$(git -C "$1" log -1 --format=%s)" = "$3"
}

root=$(git rev-parse --show-toplevel)
cd "$root"
formula_directory=$(CDPATH= cd -- "$(dirname "$formula")" && pwd -P)
formula="$formula_directory/$(basename "$formula")"
tap=$(git -C "$formula_directory" rev-parse --show-toplevel)
test "$tap" != "$root" || fail 'The Homebrew tap must be a separate repository.'
case "$formula" in
	"$tap"/*) relative_formula=${formula#"$tap"/} ;;
	*) fail 'The formula must be inside the Homebrew tap.' ;;
esac
directory=$(git rev-parse --git-path tagit-deploy)
mkdir -p "$directory"
directory=$(CDPATH= cd -- "$directory" && pwd -P)
lock_directory="$directory/lock.d"
if ! mkdir "$lock_directory" 2>/dev/null; then
	# A killed process may leave its directory behind. Only one reclaimer acts.
	mkdir "$directory/reclaim.d" 2>/dev/null || fail 'Another make deploy is acquiring the lock.'
	if test -f "$lock_directory/pid"; then
		owner=$(cat "$lock_directory/pid")
		case "$owner" in
			''|*[!0-9]*) owner= ;;
		esac
		if test -n "$owner" && ! kill -0 "$owner" 2>/dev/null; then
			rm -f "$lock_directory/pid"
			rmdir "$lock_directory"
		fi
	fi
	rmdir "$directory/reclaim.d"
	mkdir "$lock_directory" 2>/dev/null || fail "Another make deploy is running; lock: $lock_directory"
fi
lock_owned=true
printf '%s\n' "$$" > "$lock_directory/pid"
# Do not silently start a second release over an unfinished older implementation.
test ! -f "$directory/state.json" || fail "An older deployment journal exists at $directory/state.json. Finish that deployment before switching scripts."

for tool in gh go curl tar shasum golangci-lint; do
	command -v "$tool" >/dev/null || fail "Required command is missing: $tool"
done
gh auth status --hostname github.com
branch=$(git branch --show-current)
tap_branch=$(git -C "$tap" branch --show-current)
test -n "$branch" && test -n "$tap_branch" || fail 'Both repositories must be on a branch, not detached HEAD.'

state=
if test -f "$directory/current"; then
	version=$(cat "$directory/current")
	printf '%s\n' "$version" | grep -Eq '^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$' || fail 'Invalid saved release version.'
	state="$directory/runs/$version"
	if test -f "$state/complete"; then
		state=
	else
		test "$(cat "$state/branch")" = "$branch" &&
			test "$(cat "$state/tap_branch")" = "$tap_branch" &&
			test "$(cat "$state/formula")" = "$formula" || fail 'Resume from the same branches and BREW_FORMULA path.'
	fi
fi
if test -n "$state" && test -f "$state/formula_started"; then
	test -z "$(dirty_tap . ":(exclude)$relative_formula")" || fail 'Commit unrelated changes in the tap before resuming.'
else
	test -z "$(dirty_tap .)" || fail 'Commit or stash changes in the Homebrew tap before deploying.'
fi

git fetch --tags origin
git -C "$tap" fetch origin
git merge-base --is-ancestor "origin/$branch" HEAD
if test -z "$state"; then
	git -C "$tap" merge --ff-only "origin/$tap_branch"
	"$make_command" test lint
	tags=$(git tag --list --sort=-version:refname)
	latest=$(printf '%s\n' "$tags" | awk '/^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$/ { print; exit }')
	latest=${latest:-v0.0.0}
	# Increment decimal digits individually, without machine-integer overflow.
	patch=$(printf '%s\n' "${latest##*.}" | awk '{ carry=1; result=""; for (i=length($0); i>0; i--) { digit=substr($0,i,1)+carry; carry=(digit>9); result=(digit%10) result } print (carry ? "1" : "") result }')
	version="${latest%.*}.$patch"
	state="$directory/runs/$version"
	mkdir -p "$state"
	checkpoint branch "$branch"
	checkpoint tap_branch "$tap_branch"
	checkpoint formula "$formula"
	checkpoint starting_head "$(git rev-parse HEAD)"
	checkpoint tap_head "$(git -C "$tap" rev-parse HEAD)"
	printf '%s\n' "$version" > "$directory/current.tmp"
	mv -f "$directory/current.tmp" "$directory/current"
fi
printf 'Deploying %s\n' "$version"

if test ! -f "$state/source_commit"; then
	starting_head=$(cat "$state/starting_head")
	if test "$(git rev-parse HEAD)" = "$starting_head"; then
		git add --all -- . ':(exclude)dist'
		git commit --allow-empty --only -m "Release $version" -- . ':(exclude)dist'
	else
		is_release_commit "$root" "$starting_head" "Release $version" || fail 'HEAD changed during an unfinished deployment.'
	fi
	checkpoint source_commit "$(git rev-parse HEAD)"
fi
source_commit=$(cat "$state/source_commit")
test "$(git rev-parse HEAD)" = "$source_commit" && test -z "$(dirty_source)" || fail 'Source changes appeared after the release commit; restore that checkout before resuming.'
existing=$(git tag --list "$version")
if test -n "$existing"; then
	test "$(git rev-parse "refs/tags/$version^{commit}")" = "$source_commit" || fail 'The release tag points to another commit.'
else
	git tag "$version" "$source_commit"
fi
archives="$directory/$version"
if test ! -f "$state/archives.sha256"; then
	"$make_command" release "VERSION=$version" "DIST_DIR=$archives"
	(cd "$archives" && shasum -a 256 tagit-macos-arm64.tar.gz tagit-macos-x86_64.tar.gz tagit-linux-x86_64.tar.gz) > "$state/archives.sha256.tmp"
	mv -f "$state/archives.sha256.tmp" "$state/archives.sha256"
fi
(cd "$archives" && shasum -a 256 -c "$state/archives.sha256") || fail 'Saved release archives are missing or changed; they cannot be safely reused.'
git push origin "HEAD:refs/heads/$branch"
if test ! -f "$state/published"; then
	"$make_command" publish "VERSION=$version" "DIST_DIR=$archives" PUBLISH_BUILD=0
	checkpoint published true
fi
if test ! -f "$state/formula_digest"; then
	test "$(git -C "$tap" rev-parse HEAD)" = "$(cat "$state/tap_head")" || fail 'The tap branch changed during deployment.'
	checkpoint formula_started true
	"$make_command" brew "VERSION=$version" "BREW_FORMULA=$formula"
	checkpoint formula_digest "$(checksum "$formula")"
fi
test "$(checksum "$formula")" = "$(cat "$state/formula_digest")" || fail 'The generated formula changed during deployment.'
if test ! -f "$state/tap_commit"; then
	tap_head=$(cat "$state/tap_head")
	if test "$(git -C "$tap" rev-parse HEAD)" = "$tap_head"; then
		git -C "$tap" add -- "$relative_formula"
		git -C "$tap" commit --only -m "Update tagit to $version" -- "$relative_formula"
	else
		is_release_commit "$tap" "$tap_head" "Update tagit to $version" || fail 'The tap branch changed during deployment.'
	fi
	checkpoint tap_commit "$(git -C "$tap" rev-parse HEAD)"
fi
test "$(git -C "$tap" rev-parse HEAD)" = "$(cat "$state/tap_commit")" && test -z "$(dirty_tap .)" || fail 'The tap checkout changed after its release commit.'
git -C "$tap" push origin "HEAD:refs/heads/$tap_branch"
checkpoint complete true
printf 'Published %s and the Homebrew formula. Archives: %s\n' "$version" "$archives"
printf 'Update an installation with: brew update && brew upgrade leprosus/tap/tagit\n'
