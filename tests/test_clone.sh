#!/usr/bin/env bash
# clone_repo: which directory is used, which template version ends up in it,
# and what a failed or unfinished run leaves behind. A small local repository
# stands in for the template, so nothing is downloaded.

# shellcheck source=tests/lib.sh
. "$(dirname "$0")/lib.sh"
load_setup

# Independent of the developer's git configuration.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.org
export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.org

# make_checkout <dir>: the files that identify a template checkout.
make_checkout() {
    mkdir -p "$1"
    echo 'name: omeka' > "$1/docker-compose.yml"
    touch "$1/Dockerfile" "$1/.env.example"
}

# ── The stand-in template: v1.9.0, v1.10.0, v2.0.0-rc1, then main ────────────

TEMPLATE="${TEST_TMP}/template"
make_checkout "${TEMPLATE}"
mkdir "${TEMPLATE}/docs"
touch "${TEMPLATE}/docs/page.md"
git init -q "${TEMPLATE}"
git -C "${TEMPLATE}" checkout -q -b main
commit() {
    echo "$1" > "${TEMPLATE}/VERSION"
    git -C "${TEMPLATE}" add -A
    git -C "${TEMPLATE}" commit -q -m "$1"
}
for v in v1.9.0 v1.10.0 v2.0.0-rc1; do
    commit "${v}"
    git -C "${TEMPLATE}" tag "${v}"
done
commit main
git -C "${TEMPLATE}" branch topic v1.9.0

# run_clone <cwd> [options]: runs clone_repo without prompts as main does,
# prints "<PROJECT_DIR>|<EXISTING_INSTALL>"; messages go to $TEST_TMP/log.
run_clone() {
    (
        cd "$1" || exit 1
        shift
        clean_env
        NONINTERACTIVE=false BOOTSTRAP_REF="" EDGE=false PROJECT_DIR="" SUDO=""
        REPO_URL="${TEMPLATE}"
        set -e
        trap cleanup EXIT
        parse_args --non-interactive "$@"
        clone_repo
        printf '%s|%s\n' "${PROJECT_DIR}" "${EXISTING_INSTALL}"
    ) 2>"${TEST_TMP}/log"
}
log() { cat "${TEST_TMP}/log"; }
version() { cat "$1/VERSION" 2>/dev/null; }

work="${TEST_TMP}/work"
mkdir -p "${work}" "${TEST_TMP}/plain"

# ── Choice of directory ──────────────────────────────────────────────────────

make_checkout "${TEST_TMP}/here"
make_checkout "${work}/site"

assert_eq "${TEST_TMP}/here|false" "$(run_clone "${TEST_TMP}/here")" \
    "inside a checkout without --dir: uses the current directory"
assert_eq "${work}/site|false" "$(run_clone "${TEST_TMP}/here" --dir "${work}/site")" \
    "inside a checkout with --dir: uses --dir"
assert_eq "${work}/site|false" "$(run_clone "${work}" --dir site)" \
    "relative --dir is made absolute"
assert_eq "${work}/site|false" "$(run_clone "${TEST_TMP}/plain" --dir ../work/./site)" \
    "relative --dir with .. and . is made absolute"
# shellcheck disable=SC2088  # the literal ~ is the point
assert_eq "${work}/site|false" "$(HOME="${work}" run_clone "${TEST_TMP}/plain" --dir '~/site')" \
    "a literal ~ is expanded"

# Another Docker project is not the template, here or in --dir.
make_checkout "${TEST_TMP}/other"
echo 'name: shop' > "${TEST_TMP}/other/docker-compose.yml"
assert_false "another Docker project is not a template checkout" is_template_checkout "${TEST_TMP}/other"
run_clone "${TEST_TMP}/plain" --dir "${TEST_TMP}/other" >/dev/null
assert_eq 1 "$?" "--dir with another Docker project: exits 1"
assert_contains "is not empty" "$(log)" "--dir with another Docker project: says why"
assert_true "--dir with another Docker project: left alone" test -f "${TEST_TMP}/other/Dockerfile"

# ── Fresh clones ─────────────────────────────────────────────────────────────

assert_eq "${work}/new/deep|false" "$(run_clone "${work}" --dir new/deep/)" "fresh clone, parents created"
assert_eq v1.10.0 "$(version "${work}/new/deep")" "fresh clone: latest release, not a pre-release"

mkdir "${work}/empty"
run_clone "${work}" --dir empty >/dev/null
assert_eq v1.10.0 "$(version "${work}/empty")" "an empty directory is accepted"

mkdir "${work}/dot"
assert_eq "${work}/dot|false" "$(run_clone "${work}/dot" --dir .)" "--dir . in an empty directory"
assert_eq v1.10.0 "$(version "${work}/dot")" "--dir .: template in place"

# A directory that cannot be replaced, such as a mount point.
mkdir "${work}/mount"
( rmdir() { return 1; }; run_clone "${work}" --dir mount >/dev/null )
assert_eq v1.10.0 "$(version "${work}/mount")" "a directory that cannot be removed is filled"

run_clone "${work}" --dir edge --edge >/dev/null
assert_eq main "$(version "${work}/edge")" "--edge: main"
run_clone "${work}" --dir branch --ref topic >/dev/null
assert_eq v1.9.0 "$(version "${work}/branch")" "--ref with a branch"
sha=$(git -C "${TEMPLATE}" rev-parse --short v1.9.0)
run_clone "${work}" --dir sha --ref "${sha}" >/dev/null
assert_eq v1.9.0 "$(version "${work}/sha")" "--ref with a commit"

# ── Failures leave nothing behind ────────────────────────────────────────────

for bad in v9.9.9 docs VERSION; do
    run_clone "${work}" --dir retry --ref "${bad}" >/dev/null
    assert_eq 1 "$?" "--ref ${bad}: exits 1"
    assert_contains "no tag, branch or commit named '${bad}'" "$(log)" "--ref ${bad}: says so"
    assert_false "--ref ${bad}: no directory left" test -e "${work}/retry"
done
run_clone "${work}" --dir retry >/dev/null
assert_eq v1.10.0 "$(version "${work}/retry")" "retry after a bad --ref: latest release"

( TEMPLATE="${TEST_TMP}/nowhere"; run_clone "${work}" --dir offline >/dev/null )
assert_eq 1 "$?" "failed download: exits 1"
assert_false "failed download: no directory left" test -e "${work}/offline"
assert_eq "" "$(find "${TEST_TMP}" -name '*.partial.*')" "no temporary clone left anywhere"

mkdir "${work}/precious"
echo x > "${work}/precious/thesis"
run_clone "${work}" --dir precious >/dev/null
assert_eq 1 "$?" "non-empty directory: exits 1"
assert_eq x "$(cat "${work}/precious/thesis")" "non-empty directory: nothing deleted"

# ── Existing checkouts ───────────────────────────────────────────────────────

# No .env: an unfinished run of this script. The version is chosen again.
run_clone "${work}" --dir unfinished --ref v1.9.0 >/dev/null
assert_eq v1.9.0 "$(version "${work}/unfinished")" "unfinished: first run at --ref"
run_clone "${work}" --dir unfinished >/dev/null
assert_eq v1.10.0 "$(version "${work}/unfinished")" "unfinished: re-run without --ref takes the latest release"
run_clone "${work}" --dir unfinished --edge >/dev/null
assert_eq main "$(version "${work}/unfinished")" "unfinished: re-run with --edge"

# A clone the user made stays put, unless --ref asks otherwise.
git clone -q "${TEMPLATE}" "${work}/manual"
run_clone "${work}" --dir manual >/dev/null
assert_eq main "$(version "${work}/manual")" "manual clone: left as it is"
run_clone "${work}" --dir manual --ref v1.9.0 >/dev/null
assert_eq v1.9.0 "$(version "${work}/manual")" "manual clone: explicit --ref applies"

# With a .env it is an installed site and never moves.
touch "${work}/unfinished/.env"
assert_eq "${work}/unfinished|true" "$(run_clone "${work}" --dir unfinished --ref v1.9.0)" "installed: recognised"
assert_eq main "$(version "${work}/unfinished")" "installed: --ref does not move it"
assert_contains "only apply to a new installation" "$(log)" "installed: says --ref is ignored"

finish
