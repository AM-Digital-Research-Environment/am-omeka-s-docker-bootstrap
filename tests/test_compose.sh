#!/usr/bin/env bash
# How the script talks to Docker, with a stub `docker` command: .env is the
# only source of settings, failures are described correctly, and access goes
# through sudo when needed.

# shellcheck source=tests/lib.sh
. "$(dirname "$0")/lib.sh"
load_setup

mkdir -p "${TEST_TMP}/bin" "${TEST_TMP}/site"
cat > "${TEST_TMP}/bin/docker" << 'EOF'
#!/usr/bin/env bash
if [[ "$1" == info ]]; then
    [[ -z "${STUB_NO_ACCESS:-}" || -n "${STUB_VIA_SUDO:-}" ]]
    exit
fi
echo "$* MYSQL=${MYSQL_PASSWORD-unset} ADMIN=${OMEKA_ADMIN_PASSWORD-unset} PORT=${NGINX_PORT-unset} OTHER=${OTHER-unset}" >> "${STUB_LOG}"
if [[ "$2" == up ]]; then exit "${STUB_UP:-0}"; fi
if [[ "$2" == version ]]; then echo "${STUB_VERSION:-2.30.0}"; fi
exit 0
EOF
cat > "${TEST_TMP}/bin/sudo" << 'EOF'
#!/usr/bin/env bash
STUB_VIA_SUDO=1 exec "$@"
EOF
chmod +x "${TEST_TMP}/bin/docker" "${TEST_TMP}/bin/sudo"
export PATH="${TEST_TMP}/bin:${PATH}" STUB_LOG="${TEST_TMP}/docker.log"

PROJECT_DIR="${TEST_TMP}/site"

# ── A second run with other values in the environment ────────────────────────

printf "MYSQL_PASSWORD='original'\nNGINX_BIND=0.0.0.0\nNGINX_PORT=8080\n" > "${PROJECT_DIR}/.env"
before=$(cksum < "${PROJECT_DIR}/.env")
( export MYSQL_PASSWORD=new OMEKA_ADMIN_PASSWORD=new NGINX_PORT=99 OTHER=kept
  set -e; run_existing_install ) 2>/dev/null
assert_eq 0 "$?" "re-run succeeds"
assert_contains "MYSQL=unset ADMIN=unset PORT=unset OTHER=kept" "$(cat "${STUB_LOG}")" \
    "re-run: settings from the environment do not reach Compose"
assert_eq "${before}" "$(cksum < "${PROJECT_DIR}/.env")" "re-run: .env unchanged"

# ── Finishing an install whose first run stopped early ───────────────────────

ENV_MYSQL_PASSWORD=p ENV_SECRET_KEY=k ADMIN_EMAIL=a@uni.edu ADMIN_PASSWORD=secret
SITE_TITLE=T ENABLE_HTTPS=false HTTP_PORT=80
write_env_file
out=$( (set -e; ADMIN_PASSWORD=""; EXISTING_INSTALL=true; run_existing_install; print_summary) 2>&1 )
assert_contains "An earlier run did not finish" "${out}" "unfinished install: says so"
assert_contains "Earlier installation completed" "${out}" "unfinished install: summary says .env changed"
assert_contains "secret" "${out}" "unfinished install: shows the admin password"
if [[ "${out}" == *"changed nothing in .env"* || "${out}" == *"not modified"* ]]; then
    fail "unfinished install: must not claim .env is unchanged"
else
    pass
fi

# ── Failures ─────────────────────────────────────────────────────────────────

cd "${PROJECT_DIR}" || exit 1
out=$( (export STUB_UP=1; start_and_wait) 2>&1 )
assert_eq 2 "$?" "failed start exits 2"
assert_contains "could not be started" "${out}" "immediate failure: not called a timeout"
out=$( (export STUB_UP=1; WAIT_TIMEOUT=0; start_and_wait) 2>&1 )
assert_contains "did not become healthy" "${out}" "timeout: called a timeout"

# ── Access and version ───────────────────────────────────────────────────────

SUDO="sudo"
docker_reachable
assert_eq "docker compose" "${COMPOSE_CMD}" "direct access: no sudo"
export STUB_NO_ACCESS=1
docker_reachable
assert_eq "sudo docker compose" "${COMPOSE_CMD}" "no direct access: sudo"
SUDO=""
assert_false "no access at all" docker_reachable
unset STUB_NO_ACCESS

# Without prompts nobody is added to the docker group.
out=$( (NONINTERACTIVE=true; COMPOSE_CMD="sudo docker compose"; SUDO="echo"; unset USER; set -eu; offer_docker_group) 2>&1 )
assert_eq 0 "$?" "offer_docker_group works without \$USER"
assert_no_line_matching usermod "${out}" "no prompts: docker group unchanged"

export STUB_VERSION=2.20.0
( EXISTING_INSTALL=false; check_compose_version ) 2>/dev/null
assert_eq 1 "$?" "old Compose: a new installation stops"
( EXISTING_INSTALL=true; set -e; check_compose_version ) 2>/dev/null
assert_eq 0 "$?" "old Compose: an installed site only gets a warning"

# ── apt lock ─────────────────────────────────────────────────────────────────

out=$(
    sleep() { :; }
    apt_get() {
        [[ ! -f "${TEST_TMP}/unlocked" ]] || return 0
        touch "${TEST_TMP}/unlocked"
        echo "E: Could not get lock /var/lib/apt/lists/lock"
        return 100
    }
    apt_update 2>&1
)
assert_eq 0 "$?" "apt_update waits for a lock"
assert_contains "Waiting for another package manager" "${out}" "apt_update says that it waits"
( apt_get() { echo "E: no network"; return 100; }; apt_update ) 2>/dev/null
assert_eq 1 "$?" "apt_update stops on other errors"

finish
