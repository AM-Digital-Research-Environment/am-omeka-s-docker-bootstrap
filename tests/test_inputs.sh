#!/usr/bin/env bash
# validate_inputs: bad settings stop the script before anything is installed,
# except on an installed site, where they are ignored.

# shellcheck source=tests/lib.sh
. "$(dirname "$0")/lib.sh"
load_setup

# check <expected status> <description> [VAR=value ...]
check() {
    local expected="$1" desc="$2" out rc
    shift 2
    out=$(
        clean_env
        OMEKA_INSTALL_DIR="${TEST_TMP}/site"
        DOMAIN_NAME=""
        for pair in "$@"; do eval "${pair%%=*}=\${pair#*=}"; done
        set -e
        validate_inputs 2>&1
    )
    rc=$?
    assert_eq "${expected}" "${rc}" "${desc} (output: ${out})"
}

check 0 "defaults"
check 0 "good domain" DOMAIN_NAME=Omeka.Example.edu
check 0 "good port" OMEKA_HTTP_PORT=8080
check 1 "bad domain" DOMAIN_NAME=http://omeka.example.edu
check 1 "bad port" OMEKA_HTTP_PORT=080
check 1 "bad CADDY_TLS" DOMAIN_NAME=omeka.example.edu CADDY_TLS=yes
check 1 "bad ACME_CA" DOMAIN_NAME=omeka.example.edu ACME_CA=http://ca
check 1 "bad admin address" OMEKA_ADMIN_EMAIL=nobody
check 1 "admin password with a quote" "OMEKA_ADMIN_PASSWORD=it's"
check 1 "MySQL password with a backslash" 'MYSQL_PASSWORD=a\b'

mkdir -p "${TEST_TMP}/site"
touch "${TEST_TMP}/site/.env"
check 0 "installed site: settings are ignored" OMEKA_HTTP_PORT=080 'MYSQL_PASSWORD=a\b'

# ask_http_port asks again after a bad or busy port; without prompts it stops.
asked="${TEST_TMP}/asked"
out=$(
    NONINTERACTIVE=false
    printf '%s\n' nonsense 80 8080 > "${asked}"
    ask() { head -n1 "${asked}"; sed 1d "${asked}" > "${asked}.n"; mv "${asked}.n" "${asked}"; }
    check_free_ports() { [[ "$1" != 80 ]]; }
    ask_http_port 2>/dev/null
    echo "${HTTP_PORT}"
)
assert_eq 8080 "${out}" "ask_http_port: asks until the port is valid and free"
( NONINTERACTIVE=true; check_free_ports() { return 1; }; ask_http_port ) 2>/dev/null
assert_eq 1 "$?" "ask_http_port: stops on a busy port without prompts"

finish
