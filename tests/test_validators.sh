#!/usr/bin/env bash
# valid_domain, valid_port, valid_email and is_placeholder_email.

# shellcheck source=tests/lib.sh
. "$(dirname "$0")/lib.sh"
load_setup

for d in example.com omeka.example.edu a.b a-b.c-d.org xn--bcher-kva.example \
    omeka2.uni-bayreuth.de 1x.example.com; do
    assert_true "valid_domain accepts '${d}'" valid_domain "${d}"
done

# ask_https lowercases before validating, so upper case is rejected here.
for d in "" localhost Example.com "http://example.com" "example.com/" \
    "example.com:443" -a.com a-.com a..com .a.com a.com. "a b.com" \
    "*.example.com" exa_mple.com "omeka.example.edu'" 'omeka.example.edu"' \
    "omeka.example.edu;rm" $'omeka.example.edu\nevil.com' \
    127.0.0.1 203.0.113.10 example.123; do
    assert_false "valid_domain rejects '${d}'" valid_domain "${d}"
done

for p in 1 22 80 443 8080 65535; do
    assert_true "valid_port accepts '${p}'" valid_port "${p}"
done

for p in "" 0 00 080 077 099999 65536 99999 123456 -1 +80 " 80" "80 " 8o 1e3 0x50 \
    $'80\n81'; do
    assert_false "valid_port rejects '${p}'" valid_port "${p}"
done

for e in a@b.co admin@example.com first.last+tag@uni.example.edu \
    Admin.Name@Uni-Bayreuth.DE; do
    assert_true "valid_email accepts '${e}'" valid_email "${e}"
done

for e in "" a@b @b.com a@ a@@b.com "a b@c.com" "a@b c.com" "a'b@c.com" \
    'a"b@c.com' "a@b'.com" $'a@b.com\nX=1' a@.com.; do
    assert_false "valid_email rejects '${e}'" valid_email "${e}"
done

for e in admin@example.com ops@EXAMPLE.ORG x@example.net; do
    assert_true "is_placeholder_email: ${e}" is_placeholder_email "${e}"
done
for e in admin@example.edu admin@example.com.au admin@myexample.com webmaster@uni.de; do
    assert_false "is_placeholder_email: not ${e}" is_placeholder_email "${e}"
done

for v in true TRUE yes Y on 1; do
    assert_eq true "$(normalize_bool "${v}")" "normalize_bool: ${v} is true"
done
for v in "" false no 0 off nonsense; do
    assert_eq false "$(normalize_bool "${v}")" "normalize_bool: '${v}' is false"
done

for v in 2.24.4 v2.24.4 2.24.10 2.30.0-ubuntu1 5.0.0 3.0; do
    assert_true "version_at_least: ${v} is recent enough" version_at_least "${v}" 2.24.4
done
for v in 2.24.3 2.9.9 v1.99.99 2.24; do
    assert_false "version_at_least: ${v} is too old" version_at_least "${v}" 2.24.4
done
version_at_least dev 2.24.4
assert_eq 2 "$?" "version_at_least: 'dev' is not a version"

finish
