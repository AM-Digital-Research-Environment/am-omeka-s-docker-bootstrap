#!/usr/bin/env bash
# clone_repo's choice of PROJECT_DIR for existing checkouts: always absolute,
# and an explicit --dir / OMEKA_INSTALL_DIR wins over the current directory.
# Only existing checkouts are used, so nothing is cloned.

# shellcheck source=tests/lib.sh
. "$(dirname "$0")/lib.sh"
load_setup

# make_checkout <dir>: the files clone_repo looks for in a template checkout.
make_checkout() {
    mkdir -p "$1"
    touch "$1/docker-compose.yml" "$1/Dockerfile" "$1/.env.example"
}

make_checkout "${TEST_TMP}/here"
make_checkout "${TEST_TMP}/work/site"
mkdir -p "${TEST_TMP}/plain"

# run_clone <cwd> [--dir value]: prints the PROJECT_DIR clone_repo settles on.
run_clone() {
    (
        cd "$1" || exit 1
        clean_env
        NONINTERACTIVE=false
        BOOTSTRAP_REF="" EDGE=false PROJECT_DIR=""
        shift
        parse_args --non-interactive "$@"
        clone_repo >/dev/null 2>&1
        printf '%s\n' "${PROJECT_DIR}"
    )
}

assert_eq "${TEST_TMP}/here" "$(run_clone "${TEST_TMP}/here")" \
    "inside a checkout without --dir: uses the current directory"

assert_eq "${TEST_TMP}/work/site" "$(run_clone "${TEST_TMP}/here" --dir "${TEST_TMP}/work/site")" \
    "inside a checkout with --dir: uses --dir"

assert_eq "${TEST_TMP}/work/site" "$(run_clone "${TEST_TMP}/work" --dir site)" \
    "relative --dir is made absolute"

assert_eq "${TEST_TMP}/work/site" "$(run_clone "${TEST_TMP}/plain" --dir ../work/./site)" \
    "relative --dir with .. and . is made absolute"

finish
