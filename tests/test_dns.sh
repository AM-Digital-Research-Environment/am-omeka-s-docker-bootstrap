#!/usr/bin/env bash
# check_domain_dns, with getent and the server's addresses replaced.

# shellcheck source=tests/lib.sh
. "$(dirname "$0")/lib.sh"
load_setup

# dns <addresses in DNS>: what check_domain_dns says on 203.0.113.9 / 2001:db8::9.
dns() {
    (
        clean_env
        NONINTERACTIVE=true
        DOMAIN_NAME=omeka.example.edu
        answer="$1"
        getent() {
            [[ -n "${answer}" ]] || return 2
            printf '%s STREAM\n' ${answer}
        }
        host_addresses() { printf '%s\n' 127.0.0.1 ::1 203.0.113.9 2001:db8::9; }
        set -e
        check_domain_dns 2>&1
    )
}

assert_contains "resolves to this server" "$(dns 203.0.113.9)" "A record of this server"
assert_contains "resolves to this server" "$(dns '203.0.113.9 2001:db8::9')" "A and AAAA of this server"
assert_contains "resolves to this server" "$(dns '198.51.100.1 2001:db8::9')" "public A behind NAT, own AAAA"
assert_contains "AAAA (IPv6)" "$(dns '203.0.113.9 2001:db8::bad')" "right A, wrong AAAA: warns"
assert_contains "none of" "$(dns 198.51.100.1)" "another server's address: warns"
assert_contains "cannot be checked from here" "$(dns 127.0.1.1)" "only /etc/hosts loopback: says so"
assert_contains "resolves to this server" "$(dns '127.0.1.1 203.0.113.9')" "loopback next to the real address"

out=$(dns "")
assert_contains "does not resolve" "${out}" "no record: warns"
assert_no_line_matching '\\033' "${out}" "no record: no raw colour codes"

# A getent without -s (musl) is asked again without it.
out=$(
    getent() { [[ "$1" != -s ]] || return 1; echo "203.0.113.9 STREAM"; }
    resolve_domain omeka.example.edu
)
assert_eq 203.0.113.9 "${out}" "resolve_domain without -s support"

finish
