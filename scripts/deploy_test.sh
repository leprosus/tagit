#!/bin/sh
# Exercise deployment with real disposable Git repositories and mocked services.
set -eu
project=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
suite=$(mktemp -d "${TMPDIR:-/tmp}/tagit-deploy-tests.XXXXXX")
trap 'rm -rf "$suite"' 0
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE || :
mkdir "$suite/bin"
for tool in gh go curl golangci-lint; do
	printf '#!/bin/sh\nexit 0\n' > "$suite/bin/$tool"
	chmod +x "$suite/bin/$tool"
done
cat > "$suite/bin/build" <<'MOCK'
#!/bin/sh
set -eu
printf '%s\n' "$*" >> "$TEST_CALLS"
target=$1
shift
for argument do
	case "$argument" in
		VERSION=*) version=${argument#VERSION=} ;;
		DIST_DIR=*) archives=${argument#DIST_DIR=} ;;
		BREW_FORMULA=*) formula=${argument#BREW_FORMULA=} ;;
	esac
done
test "${FAIL_AT:-}" != "$target" || exit 1
case "$target" in
	release)
		mkdir -p "$archives"
		for name in macos-arm64 macos-x86_64 linux-x86_64; do
			printf '%s %s\n' "$version" "$name" > "$archives/tagit-$name.tar.gz"
		done ;;
	brew) printf 'version "%s"\n' "$version" > "$formula" ;;
esac
MOCK
chmod +x "$suite/bin/build"
export PATH="$suite/bin:$PATH"
number=0
fixture() {
	number=$((number + 1))
	case_root="$suite/case $number"
	mkdir -p "$case_root/source" "$case_root/tap/Formula"
	source_repo="$case_root/source"
	tap="$case_root/tap"
	for repository in "$source_repo" "$tap"; do
		git init -q -b main "$repository"
		git -C "$repository" config user.name Tester
		git -C "$repository" config user.email tester@example.com
		git -C "$repository" config commit.gpgsign false
		printf 'initial\n' > "$repository/file"
		git -C "$repository" add .
		git -C "$repository" commit -qm Initial
		git init -q --bare "$repository.git"
		git -C "$repository" remote add origin "$repository.git"
		git -C "$repository" push -q -u origin main
	done
	printf 'old formula\n' > "$tap/Formula/tagit.rb"
	git -C "$tap" add .
	git -C "$tap" commit -qm Formula
	git -C "$tap" push -q
	git -C "$source_repo" tag v1.9.99
	git -C "$source_repo" tag v1.10.0
	git -C "$source_repo" tag v9.0.0-beta
	export TEST_CALLS="$case_root/calls" FAIL_AT=
	: > "$TEST_CALLS"
	state_root="$source_repo/.git/tagit-deploy"
}
run() {
	(cd "$source_repo" && sh "$project/scripts/deploy.sh" "$suite/bin/build" "$tap/Formula/tagit.rb") > "$case_root/output" 2>&1
}
expect_failure() {
	if run; then cat "$case_root/output"; exit 1; fi
	test ! -d "$state_root/lock.d"
}
assert_version() { test "$(cat "$state_root/current")" = "$1"; }
passed() { printf 'ok - %s\n' "$1"; }
fixture
printf 'change\n' > "$source_repo/new file"
mkdir "$source_repo/dist"
printf 'local archive\n' > "$source_repo/dist/local"
run
assert_version v1.10.1
test -f "$state_root/runs/v1.10.1/complete"
git -C "$source_repo" cat-file -e HEAD:'new file'
if git -C "$source_repo" cat-file -e HEAD:dist/local 2>/dev/null; then exit 1; fi
test "$(git -C "$source_repo.git" rev-parse main)" = "$(git -C "$source_repo" rev-parse HEAD)"
test "$(git -C "$tap.git" rev-parse main)" = "$(git -C "$tap" rev-parse HEAD)"
run
assert_version v1.10.2
passed 'semantic ordering, commits, pushes, dist exclusion, next release'
fixture
FAIL_AT=publish
expect_failure
release_commit=$(git -C "$source_repo" rev-parse HEAD)
FAIL_AT=
run
assert_version v1.10.1
test "$(git -C "$source_repo" rev-parse HEAD)" = "$release_commit"
test "$(grep -c '^release ' "$TEST_CALLS")" = 1
passed 'publication failure resumes without rebuilding or recommitting'
fixture
FAIL_AT=brew
expect_failure
FAIL_AT=
run
test "$(grep -c '^publish ' "$TEST_CALLS")" = 1
passed 'formula failure resumes after publication'
fixture
printf '#!/bin/sh\nexit 1\n' > "$tap.git/hooks/pre-receive"
chmod +x "$tap.git/hooks/pre-receive"
expect_failure
tap_commit=$(git -C "$tap" rev-parse HEAD)
rm "$tap.git/hooks/pre-receive"
run
test "$(git -C "$tap" rev-parse HEAD)" = "$tap_commit"
passed 'tap push failure reuses formula commit'
fixture
printf 'user change\n' >> "$tap/Formula/tagit.rb"
expect_failure
test ! -f "$state_root/current"
grep -q 'user change' "$tap/Formula/tagit.rb"
passed 'dirty tap is preserved'
fixture
FAIL_AT=test
expect_failure
test ! -f "$state_root/current"
passed 'failed checks prevent release'
fixture
FAIL_AT=publish
expect_failure
printf 'changed source\n' >> "$source_repo/file"
FAIL_AT=
expect_failure
passed 'source changes block unsafe resume'
fixture
FAIL_AT=publish
expect_failure
printf 'changed archive\n' >> "$state_root/v1.10.1/tagit-macos-arm64.tar.gz"
FAIL_AT=
expect_failure
passed 'archive changes block unsafe resume'
fixture
git -C "$source_repo" tag -d v1.9.99 v1.10.0 v9.0.0-beta >/dev/null
run
assert_version v0.0.1
passed 'first release without tags'
fixture
git -C "$source_repo" tag v2.0.99999999999999999999
run
assert_version v2.0.100000000000000000000
passed 'patch carry without integer overflow'
fixture
mkdir -p "$state_root/lock.d"
printf '%s\n' "$$" > "$state_root/lock.d/pid"
if run; then exit 1; fi
test "$(cat "$state_root/lock.d/pid")" = "$$"
printf '2147483647\n' > "$state_root/lock.d/pid"
run
passed 'active lock rejected and stale lock reclaimed'
fixture
cp "$project/Makefile" "$source_repo/Makefile"
(cd "$source_repo" && make -n deploy) > "$case_root/output" 2>&1
test ! -e "$state_root"
passed 'make dry run never deploys'
