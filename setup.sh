#!/bin/bash
# =============================================================================
# Omeka S Docker — One-Click Setup Script
# =============================================================================
# This script bootstraps a fresh Linux server with everything needed to run
# Omeka S: installs Docker, clones the omeka-s-docker template at its latest
# release, writes .env (with optional automatic HTTPS through the template's
# bundled Caddy), starts the stack and waits until it is healthy.
#
# Run it again on an installed site (a project directory with a .env) and it
# changes nothing: it keeps .env as it is and just brings the stack up.
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/AM-Digital-Research-Environment/am-omeka-s-docker-bootstrap/main/setup.sh | bash
#   — or —
#   wget -qO- https://raw.githubusercontent.com/AM-Digital-Research-Environment/am-omeka-s-docker-bootstrap/main/setup.sh | bash
#   — or —
#   bash setup.sh [options]    (if already downloaded)
#   Options through a pipe:  curl -fsSL <url> | bash -s -- --domain omeka.example.edu
#
# The usage() function below prints the options and environment variables;
# keep it in sync with this header.
#
# Options (each also settable via environment variable):
#   -y, --yes, --non-interactive   Never prompt, accept defaults      (NONINTERACTIVE=true)
#   --dir <path>                   Installation directory             (OMEKA_INSTALL_DIR)
#   --domain <name>                Domain name — enables HTTPS        (OMEKA_DOMAIN)
#   --port <port>                  HTTP port when not using HTTPS     (OMEKA_HTTP_PORT)
#   --edge                         Deploy the template's main branch
#                                  instead of the latest release      (BOOTSTRAP_EDGE=true)
#   --ref <tag|branch|sha>         Deploy an exact template ref       (BOOTSTRAP_REF)
#   -h, --help                     Show this help
#
# Additional environment variables (fresh installs only):
#   MYSQL_PASSWORD          MySQL password (default: generated, never asked)
#   OMEKA_ADMIN_EMAIL       Admin account email (asked; non-interactive
#                           default: admin@example.com)
#   OMEKA_ADMIN_PASSWORD    Admin account password (default: generated)
#   OMEKA_TITLE             Site title (default: "Omeka S")
#   ACME_CA                 HTTPS only: ACME directory URL, e.g. Let's Encrypt
#                           staging, written to .env
#   CADDY_TLS               HTTPS only: "internal" for a certificate from
#                           Caddy's own CA (no public DNS needed), written to .env
#
# Prompts read from /dev/tty, so interactive use works with `curl | bash`.
# Without a TTY (CI, cron), the script automatically switches to
# non-interactive mode and accepts all defaults.
#
# Exit status: 0 on success, 2 when the services did not start or did not
# become healthy in time, 1 for any other error.
#
# For tests: SETUP_SH_NO_MAIN=1 defines everything without running main, so
# the script can be sourced.
#
# Supports: Ubuntu, Debian, Fedora, RHEL/CentOS/Rocky/Alma Linux
# =============================================================================

set -euo pipefail

# ── Colours & helpers ────────────────────────────────────────────────────────

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m' # No Colour

# All logging goes to stderr: several helpers below are called inside
# command substitution, where anything written to stdout would be captured
# into the variable instead of shown to the user. Messages are printed as
# they are (%s): they can hold passwords or paths with backslashes, which
# `echo -e` would treat as escapes.
log_step()  { printf >&2 '\n%b▸%b %b%s%b\n' "${BLUE}" "${NC}" "${BOLD}" "$*" "${NC}"; }
log_ok()    { printf >&2 '  %b✔%b %s\n' "${GREEN}" "${NC}" "$*"; }
log_warn()  { printf >&2 '  %b⚠%b %s\n' "${YELLOW}" "${NC}" "$*"; }
log_error() { printf >&2 '  %b✖%b %s\n' "${RED}" "${NC}" "$*"; }
log_info()  { printf >&2 '  %bℹ%b %s\n' "${CYAN}" "${NC}" "$*"; }

# Bash 4's ${x,,} would do, but this also runs in the Bash 3.2 of macOS, where
# the unit tests are run too.
lower() { printf '%s\n' "$1" | tr '[:upper:]' '[:lower:]'; }

# Prints true or false for the usual spellings of a switch (true/yes/y/on/1).
normalize_bool() {
    case "$(lower "$1")" in
        true|yes|y|on|1) echo true ;;
        *)               echo false ;;
    esac
}

# Interactivity: prompts must read from /dev/tty because with `curl | bash`
# stdin is the script itself — a plain `read` would eat script lines.
NONINTERACTIVE="$(normalize_bool "${NONINTERACTIVE:-false}")"

detect_interactivity() {
    # -r/-w on /dev/tty can succeed without a controlling terminal, so try to
    # actually open it.
    if [[ "${NONINTERACTIVE}" != "true" ]] && ! { true < /dev/tty > /dev/tty; } 2>/dev/null; then
        NONINTERACTIVE=true
        log_warn "No TTY available — running non-interactively with defaults."
    fi
}

# Reads one line from the terminal into REPLY. A closed terminal ends the
# script: going on with an empty answer would repeat some prompts forever.
read_tty() {
    REPLY=""
    if ! read -r REPLY < /dev/tty && [[ -z "${REPLY}" ]]; then
        echo >&2 ""
        log_error "No answer: the terminal was closed. Stopping."
        exit 1
    fi
}

ask() {
    local prompt="$1" default="$2" REPLY
    if [[ "${NONINTERACTIVE}" == "true" ]]; then
        log_info "${prompt}: ${default} (no prompt)"
        printf '%s\n' "${default}"
        return
    fi
    echo >&2 -en "  ${CYAN}?${NC} ${prompt} [${default}]: "
    read_tty
    printf '%s\n' "${REPLY:-$default}"
}

ask_yes_no() {
    local prompt="$1" default="${2:-y}" reply REPLY
    if [[ "${NONINTERACTIVE}" == "true" ]]; then
        reply="$default"
        log_info "${prompt} ${reply} (default)"
    else
        echo >&2 -en "  ${CYAN}?${NC} ${prompt} [${default}]: "
        read_tty
        reply="${REPLY:-$default}"
    fi
    [[ "$(normalize_bool "${reply}")" == true ]]
}

banner() {
    echo -e "${BLUE}"
    cat << 'BANNER'
  ╔══════════════════════════════════════════════════════════╗
  ║               Omeka S Docker Setup                      ║
  ║         Digital Archive — One-Click Installer           ║
  ╚══════════════════════════════════════════════════════════╝
BANNER
    echo -e "${NC}"
    echo -e "  This script installs Docker (if needed), sets up Omeka S with a"
    echo -e "  generated configuration (optionally with automatic HTTPS), starts"
    echo -e "  it and waits until it is ready. On an existing installation it"
    echo -e "  keeps the configuration and only starts the services.\n"
}

# Self-contained (no reading of $0): under `curl ... | bash -s -- --help`
# there is no script file to read. Keep in sync with the header comment.
usage() {
    cat << 'USAGE'
Omeka S Docker — one-click setup

Installs Docker if needed, clones the omeka-s-docker template at its latest
release, writes .env, starts the stack and waits until it is healthy.
On a directory that already has a .env, nothing is changed: the existing
configuration is kept and the stack is started.

Usage:
  curl -fsSL https://raw.githubusercontent.com/AM-Digital-Research-Environment/am-omeka-s-docker-bootstrap/main/setup.sh | bash
  curl -fsSL <same URL> | bash -s -- [options]
  bash setup.sh [options]

Options (each also settable via environment variable):
  -y, --yes, --non-interactive   Never prompt, accept defaults      (NONINTERACTIVE=true)
  --dir <path>                   Installation directory             (OMEKA_INSTALL_DIR)
                                 default: /opt/omeka-s
  --domain <name>                Domain name — enables HTTPS        (OMEKA_DOMAIN)
  --port <port>                  HTTP port when not using HTTPS     (OMEKA_HTTP_PORT)
                                 default: 80
  --edge                         Deploy the template's main branch
                                 instead of the latest release      (BOOTSTRAP_EDGE=true)
  --ref <tag|branch|sha>         Deploy an exact template ref       (BOOTSTRAP_REF)
  -h, --help                     Show this help

Additional environment variables (fresh installs only):
  MYSQL_PASSWORD          MySQL password (default: generated, never asked)
  OMEKA_ADMIN_EMAIL       Admin account email (asked; non-interactive
                          default: admin@example.com)
  OMEKA_ADMIN_PASSWORD    Admin account password (default: generated)
  OMEKA_TITLE             Site title (default: "Omeka S")
  ACME_CA                 HTTPS only: ACME directory URL, e.g. Let's Encrypt
                          staging, written to .env
  CADDY_TLS               HTTPS only: "internal" for a certificate from
                          Caddy's own CA (no public DNS needed), written to .env

HTTPS uses the template's bundled Caddy (template v2.9.0 or later): the
domain must point to this server and ports 80 and 443 must be free.

Exit status: 0 on success, 2 when the services did not start or did not
become healthy in time, 1 for any other error.
USAGE
}

# ── Global state ─────────────────────────────────────────────────────────────

ENABLE_HTTPS=false
DOMAIN_NAME="${OMEKA_DOMAIN:-}"
HTTP_PORT="${OMEKA_HTTP_PORT:-80}"
EXISTING_INSTALL=false     # true when the project directory already has a .env
LEGACY_HOST_PROXY=false    # true for an old .env with Caddy on the host
PROJECT_DIR=""
COMPOSE_CMD="docker compose"   # "sudo docker compose" without direct access
MIN_COMPOSE_VERSION="2.24.4"   # what the template requires
STAGING_DIR=""             # unfinished clone, removed on exit
SUDO=""
DISTRO_ID=""
DISTRO_NAME=""
EDGE="$(normalize_bool "${BOOTSTRAP_EDGE:-false}")"
BOOTSTRAP_REF="${BOOTSTRAP_REF:-}"
DEPLOYED_REF=""
ADMIN_EMAIL=""
ADMIN_PASSWORD=""
SITE_TITLE=""
ENV_MYSQL_PASSWORD=""      # value written as MYSQL_PASSWORD
ENV_SECRET_KEY=""          # value written as OMEKA_SECRET_KEY
WAIT_TIMEOUT=600   # seconds `docker compose up --wait` may take
ENV_WRITTEN=false          # true once this run wrote a fresh .env
ADMIN_CREDS_REMOVED=false  # true once OMEKA_ADMIN_* left .env again
# Marker lines around the first-install admin block in .env.
ADMIN_BLOCK_START="# >>> First admin account (removed by setup.sh after the first install)"
ADMIN_BLOCK_END="# <<< First admin account"

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -y|--yes|--non-interactive) NONINTERACTIVE=true ;;
            --edge)      EDGE=true ;;
            --ref)       BOOTSTRAP_REF="${2:?--ref needs a value}"; shift ;;
            --ref=*)     BOOTSTRAP_REF="${1#*=}"; : "${BOOTSTRAP_REF:?--ref needs a value}" ;;
            --dir)       OMEKA_INSTALL_DIR="${2:?--dir needs a value}"; shift ;;
            --dir=*)     OMEKA_INSTALL_DIR="${1#*=}"; : "${OMEKA_INSTALL_DIR:?--dir needs a value}" ;;
            --domain)    OMEKA_DOMAIN="${2:?--domain needs a value}"; DOMAIN_NAME="${OMEKA_DOMAIN}"; shift ;;
            --domain=*)  OMEKA_DOMAIN="${1#*=}"; : "${OMEKA_DOMAIN:?--domain needs a value}"; DOMAIN_NAME="${OMEKA_DOMAIN}" ;;
            --port)      OMEKA_HTTP_PORT="${2:?--port needs a value}"; shift ;;
            --port=*)    OMEKA_HTTP_PORT="${1#*=}"; : "${OMEKA_HTTP_PORT:?--port needs a value}" ;;
            -h|--help)   usage; exit 0 ;;
            *)
                log_error "Unknown option: $1 (see --help)"
                exit 1
                ;;
        esac
        shift
    done
}

# True when the directory this run will most likely use already has a .env.
# Only a guess before the directory prompt; clone_repo decides.
targets_installed_site() {
    if [[ -n "${OMEKA_INSTALL_DIR:-}" ]]; then
        [[ -f "${OMEKA_INSTALL_DIR}/.env" ]]
    elif is_template_checkout .; then
        [[ -f .env ]]
    else
        [[ -f /opt/omeka-s/.env ]]
    fi
}

# Rejects unusable settings before anything is installed or downloaded. On an
# installed site these settings are ignored, so they are not checked.
validate_inputs() {
    if targets_installed_site; then
        return
    fi
    if [[ -n "${DOMAIN_NAME}" ]]; then
        check_domain_name
        check_tls_settings
    elif ! valid_port "${OMEKA_HTTP_PORT:-80}"; then
        log_error "'${OMEKA_HTTP_PORT}' is not a valid port number (--port / OMEKA_HTTP_PORT)."
        exit 1
    fi
    if [[ -n "${DOMAIN_NAME}" && -n "${OMEKA_HTTP_PORT:-}" ]]; then
        log_warn "--port is ignored with --domain: HTTPS always uses ports 80 and 443."
    fi
    if [[ -n "${OMEKA_ADMIN_EMAIL:-}" ]] && ! valid_email "${OMEKA_ADMIN_EMAIL}"; then
        log_error "OMEKA_ADMIN_EMAIL '${OMEKA_ADMIN_EMAIL}' is not a valid email address."
        exit 1
    fi
    mysql_password_check "${MYSQL_PASSWORD:-}"
    env_quote_check "OMEKA_ADMIN_PASSWORD" "${OMEKA_ADMIN_PASSWORD:-}"
}

# ── Pre-flight checks ───────────────────────────────────────────────────────

preflight() {
    log_step "Running pre-flight checks"

    # Must be Linux
    if [[ "$(uname -s)" != "Linux" ]]; then
        log_error "This script is designed for Linux servers."
        exit 1
    fi
    log_ok "Running on Linux ($(uname -r))"

    detect_distro
    log_ok "Detected: ${DISTRO_NAME}"
    detect_sudo
    check_resources
}

# Sets DISTRO_ID and DISTRO_NAME from /etc/os-release (read in a subshell, so
# its variables do not leak into this script).
detect_distro() {
    if [[ ! -f /etc/os-release ]]; then
        log_error "Cannot detect Linux distribution (/etc/os-release not found)."
        exit 1
    fi
    DISTRO_ID=$(. /etc/os-release && echo "${ID:-}")
    DISTRO_NAME=$(. /etc/os-release && echo "${PRETTY_NAME:-${ID:-unknown}}")
}

# Sets SUDO: empty as root, "sudo" otherwise (Docker installation and the
# firewall need root).
detect_sudo() {
    if [[ $EUID -ne 0 ]]; then
        if ! command -v sudo &>/dev/null; then
            log_error "This script needs root privileges. Run with: sudo bash setup.sh"
            exit 1
        fi
        SUDO="sudo"
        log_info "Will use sudo for system-level commands."
    else
        SUDO=""
        log_ok "Running as root"
    fi
}

check_resources() {
    # Check available RAM. The template recommends ~4 GB: its default
    # per-service memory ceilings add up to about 3.5 GiB. MemTotal sits a
    # little below a VM's nominal size (the kernel reserves some), so the
    # thresholds leave headroom: a "4 GB" server passes, a "2 GB" one warns.
    local total_ram_mb
    total_ram_mb=$(awk '/MemTotal/ {printf "%.0f", $2/1024}' /proc/meminfo)
    if (( total_ram_mb < 1800 )); then
        log_error "Only ${total_ram_mb} MB RAM detected — well below the recommended 4 GB."
        log_warn "The install may succeed, but expect out-of-memory errors under load or during upgrades."
    elif (( total_ram_mb < 3500 )); then
        log_warn "Only ${total_ram_mb} MB RAM detected. Recommended: 4 GB or more (out-of-memory errors are likely under load or during upgrades)."
    else
        log_ok "RAM: ${total_ram_mb} MB"
    fi

    # Check available disk (warn if < 10 GB free)
    local free_disk_gb
    free_disk_gb=$(df -BG / | awk 'NR==2 {gsub("G",""); print $4}')
    if (( free_disk_gb < 10 )); then
        log_warn "Only ${free_disk_gb} GB free disk space. Recommended: 10 GB or more."
    else
        log_ok "Free disk: ${free_disk_gb} GB"
    fi
}

# ── Docker installation ─────────────────────────────────────────────────────

install_docker() {
    log_step "Checking Docker"

    if command -v docker &>/dev/null; then
        local docker_version
        docker_version=$(docker --version 2>/dev/null || true)
        log_ok "Docker already installed: ${docker_version}"
    else
        log_info "Docker not found — installing..."

        if ! ask_yes_no "Install Docker Engine via the official repository?" "y"; then
            log_error "Docker is required. Aborting."
            exit 1
        fi

        install_docker_packages
        log_ok "Docker installed successfully"
    fi

    # Ensure Docker Compose v2 is available
    if docker compose version &>/dev/null; then
        log_ok "Docker Compose v2: $(docker compose version --short 2>/dev/null)"
    else
        log_error "Docker Compose v2 plugin not found."
        compose_install_hint
        exit 1
    fi

    connect_to_docker
    offer_docker_group
}

compose_install_hint() {
    local manager
    case "$(distro_family)" in
        debian) manager="apt-get" ;;
        fedora) manager="dnf" ;;
        rhel)   manager="yum" ;;
        *)
            log_info "Install Docker's Compose v2 plugin: https://docs.docker.com/compose/install/linux/"
            return
            ;;
    esac
    log_info "Install it with: ${SUDO:+${SUDO} }${manager} install docker-compose-plugin"
    log_info "(It comes from Docker's own package repository, not the distribution's.)"
}

# Succeeds, and sets COMPOSE_CMD, when the daemon answers this user directly
# or through sudo.
docker_reachable() {
    if docker info &>/dev/null; then
        COMPOSE_CMD="docker compose"
    elif [[ -n "${SUDO}" ]] && $SUDO docker info &>/dev/null; then
        COMPOSE_CMD="${SUDO} docker compose"
    else
        return 1
    fi
}

connect_to_docker() {
    if ! docker_reachable; then
        log_info "Starting Docker daemon..."
        if command -v systemctl &>/dev/null; then
            $SUDO systemctl enable --now docker || true
        else
            $SUDO service docker start || true
        fi
        if ! docker_reachable; then
            log_error "The Docker daemon does not answer. See why with:"
            log_info "  ${SUDO:+${SUDO} }docker info"
            exit 1
        fi
    fi
    log_ok "Docker daemon is running"
}

# The docker group is as powerful as root, so it is the user's decision, and
# never made without prompts.
offer_docker_group() {
    if [[ "${COMPOSE_CMD}" == "docker compose" ]]; then
        return
    fi
    log_info "Your user has no direct access to Docker: this script uses sudo for it."
    if [[ "${NONINTERACTIVE}" == "true" ]]; then
        return
    fi
    log_info "Members of the 'docker' group need no sudo, but can do anything root can."
    if ask_yes_no "Add your user to the 'docker' group?" "n"; then
        $SUDO usermod -aG docker "$(id -un)"
        log_ok "Added. It takes effect the next time you log in."
    fi
}

# version_at_least <version> <minimum>: compares major.minor.patch. A leading
# "v" and a suffix such as "-ubuntu1" are ignored. Exit status 2: not a version.
version_at_least() {
    local re='^v?([0-9]+)\.([0-9]+)(\.([0-9]+))?' have
    [[ "$1" =~ $re ]] || return 2
    have=$(( 10#${BASH_REMATCH[1]} * 1000000 + 10#${BASH_REMATCH[2]} * 1000 + 10#${BASH_REMATCH[4]:-0} ))
    [[ "$2" =~ $re ]] || return 2
    (( have >= 10#${BASH_REMATCH[1]} * 1000000 + 10#${BASH_REMATCH[2]} * 1000 + 10#${BASH_REMATCH[4]:-0} ))
}

# A new installation needs a recent Compose. An installed site only gets a
# warning: it may well run on an older template.
check_compose_version() {
    local version rc=0
    version=$(docker compose version --short 2>/dev/null || true)
    version_at_least "${version}" "${MIN_COMPOSE_VERSION}" || rc=$?
    case "${rc}" in
        0) return ;;
        2)
            log_warn "Cannot tell the Docker Compose version ('${version}'); ${MIN_COMPOSE_VERSION} or later is needed."
            return
            ;;
    esac
    if [[ "${EXISTING_INSTALL}" == "true" ]]; then
        log_warn "Docker Compose ${version} is old: current templates need ${MIN_COMPOSE_VERSION} or later."
        return
    fi
    log_error "Docker Compose ${version} is too old: the template needs ${MIN_COMPOSE_VERSION} or later."
    log_info "Update Docker and its Compose plugin, then run this script again."
    compose_install_hint
    exit 1
}

# The package family of DISTRO_ID: debian, fedora, rhel or other.
distro_family() {
    case "${DISTRO_ID}" in
        ubuntu|debian|linuxmint|pop)       echo debian ;;
        fedora)                            echo fedora ;;
        centos|rhel|rocky|almalinux|ol)    echo rhel ;;
        *)                                 echo other ;;
    esac
}

# apt-get without dialogs (debconf, needrestart). It waits up to 5 minutes for
# the dpkg lock: new servers often run automatic updates just after booting.
apt_get() {
    $SUDO env DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 LC_ALL=C \
        apt-get -o DPkg::Lock::Timeout=300 "$@"
}

# `apt-get update` takes another lock, which that timeout does not cover.
apt_update() {
    local out tries=30
    while ! out=$(apt_get update -qq 2>&1); do
        if [[ "${out}" != *"Could not get lock"* ]] || (( --tries == 0 )); then
            printf >&2 '%s\n' "${out}"
            log_error "Updating the package lists failed (see above)."
            exit 1
        fi
        if (( tries == 29 )); then
            log_info "Waiting for another package manager to finish (automatic updates?)..."
        fi
        sleep 10
    done
}

# Installs packages with the distribution's package manager.
pkg_install() {
    case "$(distro_family)" in
        debian) apt_get install -y -qq "$@" >/dev/null ;;
        fedora) $SUDO dnf install -y "$@" >/dev/null ;;
        rhel)   $SUDO yum install -y "$@" >/dev/null ;;
        *)      return 1 ;;
    esac
}

DOCKER_PACKAGES=(docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin)

# Adds Docker's package repository and installs Docker Engine with the
# Compose and Buildx plugins. Packages only: no daemon start, systemd or
# group changes, so it also runs in a plain distro container. Needs only
# DISTRO_ID (detect_distro) and SUDO.
install_docker_packages() {
    case "$(distro_family)" in
        debian) install_docker_debian ;;
        fedora) install_docker_fedora ;;
        rhel)   install_docker_rhel ;;
        *)
            # Try the convenience script as a fallback
            log_warn "Unsupported distro '${DISTRO_ID}'. Trying Docker's convenience script..."
            install_docker_convenience
            ;;
    esac
}

install_docker_debian() {
    log_info "Installing Docker for Debian/Ubuntu..."

    # Prerequisites
    apt_update
    pkg_install ca-certificates curl gnupg

    # Docker publishes packages for Debian and Ubuntu only. Linux Mint and
    # Pop!_OS are Ubuntu derivatives: they use Ubuntu's repository, under the
    # Ubuntu release they are built on (UBUNTU_CODENAME), not their own name.
    local repo_distro codename
    case "${DISTRO_ID}" in
        linuxmint|pop) repo_distro="ubuntu" ;;
        *)             repo_distro="${DISTRO_ID}" ;;
    esac
    codename=$(. /etc/os-release && echo "${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}")
    if [[ -z "${codename}" ]]; then
        log_error "Cannot tell which ${repo_distro} release this is (no VERSION_CODENAME in /etc/os-release)."
        exit 1
    fi

    # Docker's official GPG key
    $SUDO install -m 0755 -d /etc/apt/keyrings
    curl -fsSL "https://download.docker.com/linux/${repo_distro}/gpg" | \
        $SUDO gpg --batch --yes --dearmor -o /etc/apt/keyrings/docker.gpg
    $SUDO chmod a+r /etc/apt/keyrings/docker.gpg

    # Repository
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/${repo_distro} ${codename} stable" | \
        $SUDO tee /etc/apt/sources.list.d/docker.list >/dev/null

    # Install
    apt_update
    pkg_install "${DOCKER_PACKAGES[@]}"
}

install_docker_fedora() {
    log_info "Installing Docker for Fedora..."

    local repo_url="https://download.docker.com/linux/fedora/docker-ce.repo"
    pkg_install dnf-plugins-core
    # Fedora 41+ ships dnf5, whose config-manager has a different syntax.
    # Errors stay visible: a failure here would otherwise end the script
    # silently under `set -e`.
    if command -v dnf5 &>/dev/null; then
        $SUDO dnf config-manager addrepo --overwrite --from-repofile="${repo_url}"
    else
        $SUDO dnf config-manager --add-repo "${repo_url}"
    fi
    pkg_install "${DOCKER_PACKAGES[@]}"
}

install_docker_rhel() {
    log_info "Installing Docker for RHEL/CentOS/Rocky/Alma..."

    pkg_install yum-utils
    $SUDO yum-config-manager --add-repo \
        https://download.docker.com/linux/centos/docker-ce.repo >/dev/null
    pkg_install "${DOCKER_PACKAGES[@]}"
}

install_docker_convenience() {
    curl -fsSL https://get.docker.com | $SUDO sh
}

# ── Install git ──────────────────────────────────────────────────────────────

install_git() {
    if command -v git &>/dev/null; then
        return
    fi

    log_step "Installing git"

    case "$(distro_family)" in
        debian)
            # The package lists may be empty or stale when Docker was already
            # there and nothing refreshed them.
            apt_update
            ;;
        other)
            log_error "Please install git manually, then re-run this script."
            exit 1
            ;;
    esac
    pkg_install git

    log_ok "git installed"
}

# ── Clone repository ─────────────────────────────────────────────────────────

REPO_URL="https://github.com/AM-Digital-Research-Environment/omeka-s-docker.git"

# True when <dir> holds the omeka-s-docker template (any release so far), not
# just some other Docker project.
is_template_checkout() {
    [[ -f "$1/docker-compose.yml" && -f "$1/Dockerfile" && -f "$1/.env.example" ]] &&
        grep -qi 'omeka' "$1/docker-compose.yml"
}

# Removes what an interrupted or failed run left half-done (EXIT trap).
cleanup() {
    if [[ -n "${STAGING_DIR}" && -d "${STAGING_DIR}" ]]; then
        $SUDO rm -rf "${STAGING_DIR}"
    fi
    if [[ -n "${PROJECT_DIR}" ]]; then
        rm -f "${PROJECT_DIR}/.env.tmp.$$"
    fi
}

# The newest release tag (vX.Y.Z) in <dir>; pre-releases such as v3.0.0-rc1
# do not count.
latest_release_tag() {
    git -C "$1" tag --list 'v*' --sort=-version:refname \
        | awk '/^v[0-9]+(\.[0-9]+)*$/ && !found { print; found = 1 }'
}

# Checks out a tag, branch or commit in <dir>. The ref is resolved first:
# `git checkout <name>` alone also accepts a file name, and changes nothing.
checkout_ref() {
    local dir="$1" ref="$2"
    if git -C "${dir}" rev-parse -q --verify "refs/tags/${ref}^{commit}" >/dev/null; then
        git -C "${dir}" checkout -q "refs/tags/${ref}" --
    elif git -C "${dir}" rev-parse -q --verify "refs/remotes/origin/${ref}^{commit}" >/dev/null; then
        git -C "${dir}" checkout -q "${ref}" -- &&
            git -C "${dir}" merge -q --ff-only "refs/remotes/origin/${ref}"
    elif git -C "${dir}" rev-parse -q --verify "${ref}^{commit}" >/dev/null; then
        git -C "${dir}" checkout -q --detach "${ref}" --
    else
        log_error "The template has no tag, branch or commit named '${ref}'."
        return 1
    fi
}

# Puts the checkout in <dir> at the requested version and sets DEPLOYED_REF.
# By default: the latest release tag (tested by the template's CI). --edge
# takes main; --ref an exact tag, branch or commit.
checkout_release() {
    local dir="$1" ref label
    if [[ -n "${BOOTSTRAP_REF}" ]]; then
        ref="${BOOTSTRAP_REF}"
        label="${ref}"
    elif [[ "${EDGE}" == "true" ]]; then
        ref="main"
        label="main (edge)"
    else
        ref=$(latest_release_tag "${dir}")
        label="${ref}"
        if [[ -z "${ref}" ]]; then
            log_warn "No release tags found — using the main branch."
            ref="main"
            label="main (no releases found)"
        fi
    fi
    checkout_ref "${dir}" "${ref}" || return 1
    DEPLOYED_REF="${label}"
    log_ok "Template version: ${label}"
}

# "" when <dir> can take a fresh clone, else why it cannot.
install_dir_problem() {
    local dir="$1" content
    if [[ ! -e "${dir}" && ! -L "${dir}" ]]; then
        return
    fi
    if [[ ! -d "${dir}" ]]; then
        echo "${dir} exists and is not a directory."
    elif ! content=$($SUDO ls -A "${dir}"); then
        echo "${dir} cannot be read."
    elif [[ -n "${content}" ]]; then
        echo "${dir} is not empty and does not contain the Omeka S template."
    fi
}

clone_repo() {
    log_step "Setting up Omeka S Docker"

    # Are we already inside the cloned repo? An explicit --dir /
    # OMEKA_INSTALL_DIR wins over the current directory.
    if [[ -z "${OMEKA_INSTALL_DIR:-}" ]] && is_template_checkout .; then
        PROJECT_DIR="$(pwd)"
        log_ok "Already inside the project directory: ${PROJECT_DIR}"
        use_existing_checkout
        return
    fi

    local install_dir problem
    while :; do
        install_dir=$(ask "Installation directory" "${OMEKA_INSTALL_DIR:-/opt/omeka-s}")
        # A prompt does not expand ~, and a relative path must survive a cd.
        case "${install_dir}" in
            "~")   install_dir="${HOME}" ;;
            "~/"*) install_dir="${HOME}/${install_dir#??}" ;;
            /*)    ;;
            *)     install_dir="$(pwd)/${install_dir}" ;;
        esac

        if is_template_checkout "${install_dir}"; then
            PROJECT_DIR="$(cd "${install_dir}" && pwd)"
            log_ok "Existing checkout found at ${PROJECT_DIR}"
            use_existing_checkout
            return
        fi

        problem=$(install_dir_problem "${install_dir}")
        if [[ -z "${problem}" ]]; then
            break
        fi
        log_error "${problem}"
        log_info "Choose a new or empty directory; this script never deletes existing files."
        if [[ "${NONINTERACTIVE}" == "true" ]]; then
            exit 1
        fi
    done

    install_git
    clone_template "${install_dir}"
    PROJECT_DIR="$(cd "${install_dir}" && pwd)"
    log_ok "Installed the template in ${PROJECT_DIR}"
}

# Clones next to <install_dir> and moves the result into place only once the
# requested version is checked out, so a failure (a mistyped --ref, a network
# error) leaves nothing that the next run would mistake for a checkout.
clone_template() {
    local install_dir="$1"
    while [[ "${install_dir}" == */ ]]; do
        install_dir="${install_dir%/}"
    done
    log_info "Cloning repository..."
    $SUDO mkdir -p "$(dirname "${install_dir}")"
    STAGING_DIR="${install_dir}.partial.$$"
    if ! $SUDO git clone -q "${REPO_URL}" "${STAGING_DIR}"; then
        log_error "Downloading the template failed (see above)."
        cleanup
        exit 1
    fi
    # If we cloned as root, give the current user ownership
    if [[ -n "${SUDO}" ]]; then
        $SUDO chown -R "$(id -u):$(id -g)" "${STAGING_DIR}"
    fi
    # Marks the clone as ours: see use_existing_checkout.
    git -C "${STAGING_DIR}" config omeka-bootstrap.managed true
    if ! checkout_release "${STAGING_DIR}"; then
        cleanup
        exit 1
    fi

    if [[ -d "${install_dir}" ]] && ! $SUDO rmdir "${install_dir}" 2>/dev/null; then
        # An empty directory that cannot be replaced, such as a mount point.
        $SUDO cp -a "${STAGING_DIR}/." "${install_dir}/"
        cleanup
    else
        $SUDO mv "${STAGING_DIR}" "${install_dir}"
    fi
    STAGING_DIR=""
}

# With a .env, a checkout is an installed site (see detect_existing_install)
# and is never moved to another version. Without one, nothing is installed
# yet: --ref/--edge apply, and a clone this script made in an earlier,
# unfinished run moves to the latest release. A checkout the user made stays
# where it is unless --ref/--edge asks otherwise.
use_existing_checkout() {
    local managed
    if [[ -f "${PROJECT_DIR}/.env" ]]; then
        EXISTING_INSTALL=true
        describe_checkout
        if [[ -n "${BOOTSTRAP_REF}" || "${EDGE}" == "true" ]]; then
            log_warn "--ref/--edge only apply to a new installation; this one is not moved."
        fi
        if [[ -n "${OMEKA_DOMAIN:-}" || -n "${OMEKA_HTTP_PORT:-}" ]]; then
            log_warn "--domain/--port only apply to a new installation; this one keeps the"
            log_warn "address already set in ${PROJECT_DIR}/.env (edit that file to change it)."
        fi
        return
    fi

    managed=$(git -C "${PROJECT_DIR}" config --get omeka-bootstrap.managed 2>/dev/null || true)
    if [[ -z "${BOOTSTRAP_REF}" && "${EDGE}" != "true" && "${managed}" != "true" ]]; then
        describe_checkout
        return
    fi
    if ! git -C "${PROJECT_DIR}" fetch -q --tags origin; then
        log_warn "Could not look for newer template versions; using what is already here."
    fi
    if ! checkout_release "${PROJECT_DIR}"; then
        log_error "Could not switch ${PROJECT_DIR} to the requested version."
        exit 1
    fi
}

describe_checkout() {
    DEPLOYED_REF=$(git -C "${PROJECT_DIR}" describe --tags --always 2>/dev/null || echo "unknown")
    log_info "Template checkout: ${DEPLOYED_REF} (left as it is)"
}

# ── Existing installation ────────────────────────────────────────────────────

# Prints the value of KEY from the project's .env (last assignment wins, as in
# Compose), without surrounding quotes or a trailing " # comment". Prints
# nothing when the key is absent.
env_value() {
    local key="$1" line value
    local single="^'([^']*)'[[:space:]]*(#.*)?\$" double='^"(([^"\\]|\\.)*)"[[:space:]]*(#.*)?$'
    line=$(grep -E "^[[:space:]]*(export[[:space:]]+)?${key}=" "${PROJECT_DIR}/.env" | tail -n1 || true)
    [[ -n "${line}" ]] || return 0
    value="${line#*=}"
    if [[ "${value}" =~ $single || "${value}" =~ $double ]]; then
        value="${BASH_REMATCH[1]}"
    else
        value="${value%% #*}"
        value="${value%"${value##*[![:space:]]}"}"
    fi
    printf '%s\n' "${value}"
}

# Derives the mode, domain and port from an existing .env without changing
# it. Three layouts are recognised:
#   - bundled Caddy:   COMPOSE_FILE lists compose.tls.yml, SERVER_NAME = domain
#   - legacy host Caddy (written by earlier versions of this script):
#                      NGINX_BIND=127.0.0.1 plus a SERVER_NAME; that Caddy is
#                      left alone, the site is https://SERVER_NAME
#   - plain HTTP:      NGINX_PORT (default 80)
detect_existing_install() {
    local compose_file server_name nginx_bind
    compose_file=$(env_value COMPOSE_FILE)
    server_name=$(env_value SERVER_NAME)
    nginx_bind=$(env_value NGINX_BIND)
    HTTP_PORT=$(env_value NGINX_PORT)
    HTTP_PORT="${HTTP_PORT:-80}"
    LEGACY_HOST_PROXY=false
    # .env decides, not this shell's environment (see compose()).
    CADDY_TLS=$(env_value CADDY_TLS)

    if [[ ":${compose_file}:" == *":compose.tls.yml:"* ]]; then
        ENABLE_HTTPS=true
        DOMAIN_NAME="${server_name}"
    elif [[ "${nginx_bind:-127.0.0.1}" == "127.0.0.1" && -n "${server_name}" && "${server_name}" != "_" ]]; then
        ENABLE_HTTPS=false
        LEGACY_HOST_PROXY=true
        DOMAIN_NAME="${server_name}"
    else
        ENABLE_HTTPS=false
        DOMAIN_NAME=""
    fi
}

# Re-run on an installed site: nothing is asked, regenerated or rewritten.
# The stack is (re)started with the configuration it already has.
run_existing_install() {
    log_step "Existing installation found at ${PROJECT_DIR}"
    # A .env written by a run as root is root's, mode 0600. Reading it piece
    # by piece would fail quietly and misread the site (HTTPS as HTTP), so
    # stop here instead.
    if [[ ! -r "${PROJECT_DIR}/.env" ]]; then
        log_error "${PROJECT_DIR}/.env is not readable by $(id -un)."
        log_info "Run this script again with sudo (or as root)."
        exit 1
    fi
    detect_existing_install
    if grep -qxF "${ADMIN_BLOCK_START}" "${PROJECT_DIR}/.env"; then
        log_info "An earlier run did not finish: completing it with its configuration."
    else
        log_ok "Keeping the existing configuration (.env is not modified)"
    fi
    if [[ "${ENABLE_HTTPS}" == "true" ]]; then
        log_info "Mode: HTTPS via the bundled Caddy for ${DOMAIN_NAME}"
    elif [[ "${LEGACY_HOST_PROXY}" == "true" ]]; then
        log_info "Mode: behind the Caddy on this host for ${DOMAIN_NAME} (left untouched)"
    else
        log_info "Mode: HTTP on port ${HTTP_PORT}"
    fi

    cd "${PROJECT_DIR}"
    log_step "Starting Omeka S"
    # `up` builds the image only if it is missing; an installed site is not
    # rebuilt behind the operator's back.
    start_and_wait

    # A first run that wrote .env but never got healthy leaves the admin block
    # in it; the install has run now, so finish what that run started.
    if grep -qxF "${ADMIN_BLOCK_START}" .env; then
        ADMIN_EMAIL=$(env_value OMEKA_ADMIN_EMAIL)
        ADMIN_PASSWORD=$(env_value OMEKA_ADMIN_PASSWORD)
        finish_first_install
    fi
}

# ── HTTPS (the template's bundled Caddy)─────────────────────────────────────

# A single DNS name, as Caddy and nginx expect it in SERVER_NAME. An all-digit
# last label is refused: that is an IP address, for which Caddy issues no
# Let's Encrypt certificate.
valid_domain() {
    [[ "$1" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]] &&
        [[ ! "$1" =~ \.[0-9]+$ ]]
}

# A TCP port, 1-65535, in plain decimal: no leading zero, which Bash
# arithmetic would read as octal.
valid_port() {
    [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$1 <= 65535 ))
}

# Lowercases DOMAIN_NAME and exits if it is not a usable name.
check_domain_name() {
    DOMAIN_NAME=$(lower "${DOMAIN_NAME}")
    if ! valid_domain "${DOMAIN_NAME}"; then
        log_error "'${DOMAIN_NAME}' is not a valid domain name (expected something like omeka.example.edu)."
        exit 1
    fi
}

check_tls_settings() {
    case "${CADDY_TLS:-}" in
        ""|acme|internal) ;;
        *)
            log_error "CADDY_TLS must be 'acme' or 'internal' (got '${CADDY_TLS}')."
            exit 1
            ;;
    esac
    if [[ -n "${ACME_CA:-}" && ! "${ACME_CA}" =~ ^https://[^[:space:]\'\"\#]+$ ]]; then
        log_error "ACME_CA must be an https:// URL (got '${ACME_CA}')."
        exit 1
    fi
}

ask_https() {
    log_step "HTTPS Configuration"

    # A domain passed via --domain / OMEKA_DOMAIN implies HTTPS.
    if [[ -n "${DOMAIN_NAME}" ]]; then
        check_domain_name
        ENABLE_HTTPS=true
        log_ok "HTTPS will be enabled for ${DOMAIN_NAME} (domain provided)"
    elif [[ "${NONINTERACTIVE}" == "true" ]]; then
        ENABLE_HTTPS=false
        log_ok "Non-interactive: HTTP only (pass --domain or set OMEKA_DOMAIN for HTTPS)"
        return
    else
        echo >&2 ""
        echo >&2 -e "  Omeka S can be served over ${BOLD}HTTPS${NC} with a free, automatically renewed"
        echo >&2 -e "  Let's Encrypt certificate. This needs a domain name whose DNS already"
        echo >&2 -e "  points to this server, and ports 80 and 443 reachable from the internet."
        echo >&2 ""
        echo >&2 -e "  ${BOLD}y${NC} — set up automatic HTTPS (recommended for a public site)"
        echo >&2 -e "  ${BOLD}n${NC} — HTTP only (local or test machine)"
        echo >&2 ""
        echo >&2 -e "  To put the site behind a web server you already run, answer n, then follow"
        echo >&2 -e "  docs/PRODUCTION.md in the installation directory: NGINX_BIND and"
        echo >&2 -e "  NGINX_TRUSTED_PROXY_CIDR in .env must be changed for that."
        echo >&2 ""

        if ! ask_yes_no "Enable automatic HTTPS?" "y"; then
            ENABLE_HTTPS=false
            log_ok "Skipping HTTPS — Omeka S will be available over HTTP"
            return
        fi
        ENABLE_HTTPS=true
        while :; do
            DOMAIN_NAME=$(ask "Domain name (e.g. omeka.example.edu)" "")
            DOMAIN_NAME=$(lower "${DOMAIN_NAME}")
            if valid_domain "${DOMAIN_NAME}"; then
                break
            fi
            log_warn "Please enter a domain name such as omeka.example.edu (no http://, no slash)."
        done
        log_ok "HTTPS will be enabled for ${DOMAIN_NAME}"
    fi

    require_tls_overlay
    check_tls_settings
}

# HTTPS comes from the template's compose.tls.yml overlay, added in v2.9.0.
# Stop rather than fall back to HTTP: the user asked for HTTPS.
require_tls_overlay() {
    if [[ -f "${PROJECT_DIR}/compose.tls.yml" ]]; then
        return
    fi
    log_error "HTTPS needs template v2.9.0 or later, but the checkout in ${PROJECT_DIR}"
    log_error "(${DEPLOYED_REF:-unknown ref}) has no compose.tls.yml."
    log_info "Run this script again with --ref v2.9.0 or a newer release tag, or leave"
    log_info "out --domain to install HTTP only."
    exit 1
}

# Prints the listening socket(s) on a TCP port and succeeds if there is one.
# Without ss nothing can be checked, so the port counts as free.
port_listeners() {
    local port="$1" out
    command -v ss &>/dev/null || return 1
    out=$($SUDO ss -Hltnp "sport = :${port}" 2>/dev/null) || return 1
    [[ -n "${out}" ]] || return 1
    printf '%s\n' "${out}"
}

# Fails, with a hint, when something already listens on one of the ports.
check_free_ports() {
    local port listeners program busy=false
    if ! command -v ss &>/dev/null; then
        log_warn "Cannot check whether port(s) $* are free ('ss' is not installed)."
        return
    fi
    for port in "$@"; do
        if listeners=$(port_listeners "${port}"); then
            busy=true
            program=$(grep -o 'users:(("[^"]*"' <<< "${listeners}" | head -n1 | cut -d'"' -f2 || true)
            log_error "Port ${port} is already in use${program:+ by '${program}'}."
            case "${program}" in
                docker-proxy)
                    log_info "  Another Docker container publishes it: see 'docker ps'. An earlier"
                    log_info "  Omeka S stack can be stopped with 'docker compose down' in its directory." ;;
                nginx|apache2|httpd|caddy|lighttpd|traefik|haproxy)
                    log_info "  Another web server runs on this machine. If it is not needed:"
                    log_info "    sudo systemctl disable --now ${program}" ;;
                *)
                    log_info "  See what it is with: sudo ss -ltnp 'sport = :${port}'" ;;
            esac
        fi
    done
    if [[ "${busy}" == "true" ]]; then
        if [[ "${ENABLE_HTTPS}" == "true" ]]; then
            log_info "HTTPS needs ports 80 and 443 to itself. Free them, or install HTTP only on"
            log_info "another port (--port 8080, no --domain) and set up the existing web server as"
            log_info "a proxy: docs/PRODUCTION.md in ${PROJECT_DIR}."
        else
            log_info "Choose another port (--port, or OMEKA_HTTP_PORT), or free this one."
        fi
        return 1
    fi
    log_ok "Port(s) $* free"
}

# IPv4/IPv6 addresses configured on this host, one per line.
host_addresses() {
    {
        # Either tool may be missing; an empty list only softens the warning.
        hostname -I 2>/dev/null | tr ' ' '\n' || true
        ip -o addr show 2>/dev/null | awk '{ split($4, a, "/"); print a[1] }' || true
    } | sed '/^$/d' | sort -u
}

# The addresses a name resolves to, one per line. Asks DNS directly where getent
# can (glibc), so that /etc/hosts does not hide the public record. Status 2
# means "not found"; anything else that this getent has no -s.
resolve_domain() {
    local out rc=0
    out=$(getent -s hosts:dns ahosts "$1" 2>/dev/null) || rc=$?
    if (( rc != 0 && rc != 2 )); then
        out=$(getent ahosts "$1" 2>/dev/null || true)
    fi
    awk 'NF { print $1 }' <<< "${out}" | sort -u
}

# True when a line of <list 1> is also a line of <list 2>.
any_line_in() {
    local line
    while IFS= read -r line; do
        if [[ -n "${line}" ]] && grep -qxF -- "${line}" <<< "$2"; then
            return 0
        fi
    done <<< "$1"
    return 1
}

# Warns (and asks, interactively) when the domain does not resolve, or not to
# this host. Let's Encrypt validates over the public DNS, so a wrong record
# means failed attempts, and repeated failures run into its rate limits.
check_domain_dns() {
    if [[ "${CADDY_TLS:-}" == "internal" ]]; then
        log_info "CADDY_TLS=internal: certificate from Caddy's own CA, DNS not checked."
        return
    fi
    if ! command -v getent &>/dev/null; then
        log_warn "Cannot check DNS for ${DOMAIN_NAME} ('getent' is not available)."
        return
    fi

    local resolved public own
    resolved=$(resolve_domain "${DOMAIN_NAME}")
    # /etc/hosts often gives a server's own name a loopback address (127.0.1.1
    # on Debian). That says nothing about the public DNS.
    public=$(grep -vE '^(127\.|::1$)' <<< "${resolved}" || true)
    if [[ -n "${resolved}" && -z "${public}" ]]; then
        log_warn "This server resolves ${DOMAIN_NAME} to itself (${resolved//$'\n'/ }, usually from"
        log_warn "/etc/hosts), so its public DNS record cannot be checked from here. Make sure"
        log_warn "it points to this server's public IP address."
        return
    fi
    resolved="${public}"

    if [[ -z "${resolved}" ]]; then
        log_warn "${DOMAIN_NAME} does not resolve to any address."
        log_warn "Caddy cannot get a certificate until the domain has a DNS A record"
        log_warn "(and AAAA for IPv6) pointing to this server's public IP address."
        log_warn "Let's Encrypt allows only 5 identical certificates per week and limits"
        log_warn "failed attempts too, so create the record first and wait until it works:"
        log_info "  getent ahosts ${DOMAIN_NAME}"
        if [[ "${NONINTERACTIVE}" == "true" ]]; then
            log_warn "Non-interactive: continuing anyway. Caddy retries on its own once DNS works."
            return
        fi
        if ! ask_yes_no "Continue anyway?" "n"; then
            log_error "Stopped. Set up DNS, then run this script again."
            exit 1
        fi
        return
    fi

    own=$(host_addresses)
    local v4 v6
    v4=$(grep -v ':' <<< "${resolved}" || true)
    v6=$(grep ':' <<< "${resolved}" || true)
    if any_line_in "${v4}" "${own}" && [[ -n "${v6}" ]] && ! any_line_in "${v6}" "${own}"; then
        log_warn "The A record of ${DOMAIN_NAME} points to this server, but its AAAA (IPv6)"
        log_warn "record does not: ${v6//$'\n'/ }. Let's Encrypt and most browsers try IPv6"
        log_warn "first. Correct the AAAA record or remove it, or the certificate may fail."
        confirm_dns_warning
        return
    fi
    if any_line_in "${resolved}" "${own}"; then
        log_ok "${DOMAIN_NAME} resolves to this server"
        return
    fi
    log_warn "${DOMAIN_NAME} resolves to $(tr '\n' ' ' <<< "${resolved}")but none of"
    log_warn "these addresses is configured on this server."
    log_warn "That is normal behind NAT or on cloud servers whose public IP is not on the"
    log_warn "network interface. Otherwise fix the DNS record, or the certificate will fail."
    confirm_dns_warning
}

confirm_dns_warning() {
    if [[ "${NONINTERACTIVE}" != "true" ]] && ! ask_yes_no "Continue?" "y"; then
        log_error "Stopped. Fix DNS, then run this script again."
        exit 1
    fi
}

# HTTPS pre-checks, before anything is written or started. The HTTP port is
# checked by ask_http_port.
check_https_prerequisites() {
    log_step "Checking ports and DNS"
    check_free_ports 80 443 || exit 1
    check_domain_dns
}

# ── Configure environment ────────────────────────────────────────────────────

generate_password() {
    # Generate a 24-character password using /dev/urandom (alphanumeric).
    # Bound the read on the INPUT side: piping an endless /dev/urandom stream
    # into `head` sends tr SIGPIPE (exit 141) once head closes the pipe, which
    # `set -euo pipefail` treats as fatal.
    local pw
    pw=$(head -c 512 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9')
    echo "${pw:0:24}"
}

generate_secret_key() {
    # 32 random bytes, base64-encoded (44 characters, one line), like the
    # template's `openssl rand -base64 32` without needing openssl. head
    # bounds the read, so nothing upstream gets SIGPIPE (see above).
    head -c 32 /dev/urandom | base64 | tr -d '\n'
}

# Docker Compose reads a single-quoted .env value literally, with two
# exceptions that differ between Compose versions: a backslash before a
# single quote, and so a single quote itself or a trailing backslash (which
# would escape the closing quote), cannot be written reliably. Line breaks
# would end the value. Refuse such values rather than write a broken .env.
env_quote_ok() {
    local value="$1"
    [[ "${value}" != *"'"* && "${value}" != *$'\n'* && "${value}" != *$'\r'* && "${value}" != *\\ ]]
}

env_quote_check() {
    local name="$1" value="$2"
    if ! env_quote_ok "${value}"; then
        log_error "${name} cannot contain a single quote ('), a line break, or end with a backslash."
        log_info "Choose another value (or leave ${name} unset to have one generated)."
        exit 1
    fi
}

# Exits on a MySQL password that .env or the MySQL image cannot take: the
# image mangles backslashes when it first creates the account.
mysql_password_check() {
    env_quote_check "MYSQL_PASSWORD" "$1"
    if [[ "$1" == *\\* ]]; then
        log_error "MYSQL_PASSWORD cannot contain a backslash (the MySQL image does not handle it)."
        log_info "Choose another value (or leave MYSQL_PASSWORD unset to have one generated)."
        exit 1
    fi
}

# Makes a site title safe for a single-quoted .env value, saying what changed:
# a straight apostrophe becomes a typographic one (’), line breaks become
# spaces, trailing backslashes go. The title can be edited in the Omeka admin
# afterwards anyway.
sanitize_title() {
    local title="$1" original="$1"
    title="${title//\'/’}"
    title="${title//$'\r'/ }"
    title="${title//$'\n'/ }"
    while [[ "${title}" == *\\ || "${title}" == *[[:space:]] ]]; do
        title="${title%?}"
    done
    if [[ "${title}" != "${original}" ]]; then
        log_info "Site title adjusted for .env: ${title}"
    fi
    if [[ -z "${title//[[:space:]]/}" ]]; then
        title="Omeka S"
    fi
    printf '%s\n' "${title}"
}

# A plausible address: something@domain.tld, nothing that would break .env.
valid_email() {
    [[ "$1" =~ ^[^[:space:]\'\"@]+@[^[:space:]\'\"@]+\.[^[:space:]\'\"@]+$ ]]
}

is_placeholder_email() {
    [[ "$(lower "$1")" =~ @example\.(com|org|net)$ ]]
}

# Sets ADMIN_EMAIL. Interactively a real address is required: it is the login
# name, and password resets go there once outgoing mail is set up.
ask_admin_email() {
    if [[ "${NONINTERACTIVE}" == "true" ]]; then
        ADMIN_EMAIL="${OMEKA_ADMIN_EMAIL:-admin@example.com}"
        if ! valid_email "${ADMIN_EMAIL}"; then
            log_error "OMEKA_ADMIN_EMAIL '${ADMIN_EMAIL}' is not a valid email address."
            exit 1
        fi
        log_info "Admin account email: ${ADMIN_EMAIL}"
        if is_placeholder_email "${ADMIN_EMAIL}"; then
            log_warn "${ADMIN_EMAIL} is a placeholder, not an address that can receive mail."
            log_warn "Set OMEKA_ADMIN_EMAIL, or change the address in the Omeka admin after logging in."
        fi
        return
    fi
    while :; do
        ADMIN_EMAIL=$(ask "Admin account email (your login name)" "${OMEKA_ADMIN_EMAIL:-}")
        if ! valid_email "${ADMIN_EMAIL}"; then
            log_warn "Please enter a valid email address, such as name@university.edu."
        elif is_placeholder_email "${ADMIN_EMAIL}"; then
            log_warn "example.com addresses receive no mail; please enter a real address."
        else
            break
        fi
    done
}

# Sets HTTP_PORT to a valid, free port; asks again until there is one.
ask_http_port() {
    while :; do
        HTTP_PORT=$(ask "HTTP port for Omeka S" "${OMEKA_HTTP_PORT:-80}")
        if ! valid_port "${HTTP_PORT}"; then
            log_error "'${HTTP_PORT}' is not a valid port number (1-65535)."
        elif check_free_ports "${HTTP_PORT}"; then
            return
        fi
        if [[ "${NONINTERACTIVE}" == "true" ]]; then
            exit 1
        fi
    done
}

configure_env() {
    log_step "Configuring environment"

    echo >&2 ""
    echo >&2 -e "  ${BOLD}Let's configure your Omeka S instance:${NC}"
    echo >&2 ""

    # MySQL password: never asked. Nobody types it in anywhere, and a random
    # one is safer than anything chosen at a prompt.
    if [[ -n "${MYSQL_PASSWORD:-}" ]]; then
        ENV_MYSQL_PASSWORD="${MYSQL_PASSWORD}"
        log_ok "Using MySQL password from environment"
    else
        ENV_MYSQL_PASSWORD=$(generate_password)
        log_ok "MySQL password generated (stored in .env)"
    fi
    mysql_password_check "${ENV_MYSQL_PASSWORD}"

    # Admin account: creating it here avoids the placeholder account the
    # template's installer would otherwise create.
    ask_admin_email
    if [[ -n "${OMEKA_ADMIN_PASSWORD:-}" ]]; then
        ADMIN_PASSWORD="${OMEKA_ADMIN_PASSWORD}"
        log_ok "Using admin password from environment"
    else
        ADMIN_PASSWORD=$(generate_password)
        log_info "Admin password generated (shown once, in the summary at the end)."
    fi
    env_quote_check "OMEKA_ADMIN_PASSWORD" "${ADMIN_PASSWORD}"

    # Site title
    SITE_TITLE=$(ask "Site title" "${OMEKA_TITLE:-Omeka S}")
    SITE_TITLE=$(sanitize_title "${SITE_TITLE}")

    # HTTP port. With HTTPS, the bundled Caddy owns ports 80/443 and nginx is
    # not published on the host at all.
    if [[ "${ENABLE_HTTPS}" != "true" ]]; then
        ask_http_port
    fi

    ENV_SECRET_KEY=$(generate_secret_key)
    if (( ${#ENV_SECRET_KEY} != 44 )); then
        log_error "Could not generate OMEKA_SECRET_KEY (is base64 installed?)."
        exit 1
    fi

    write_env_file
    ENV_WRITTEN=true
    log_ok "Configuration saved to .env"
}

# Writes ${PROJECT_DIR}/.env from variables only (no prompts), mode 0600:
#   ENV_MYSQL_PASSWORD, ENV_SECRET_KEY, ADMIN_EMAIL, ADMIN_PASSWORD,
#   SITE_TITLE, DEPLOYED_REF (comment only), ENABLE_HTTPS, and then
#   HTTPS:  DOMAIN_NAME, optional ACME_CA and CADDY_TLS
#   HTTP:   HTTP_PORT
# Exits if a value cannot be written safely (see env_quote_ok).
write_env_file() {
    local env_file="${PROJECT_DIR}/.env"
    local tmp_file="${env_file}.tmp.$$"

    mysql_password_check "${ENV_MYSQL_PASSWORD}"
    env_quote_check "OMEKA_SECRET_KEY" "${ENV_SECRET_KEY}"
    env_quote_check "OMEKA_ADMIN_EMAIL" "${ADMIN_EMAIL}"
    env_quote_check "OMEKA_ADMIN_PASSWORD" "${ADMIN_PASSWORD}"
    env_quote_check "OMEKA_TITLE" "${SITE_TITLE}"

    # Built in a file only the owner can read, then moved into place.
    (
        umask 077
        render_env > "${tmp_file}"
    )
    chmod 600 "${tmp_file}"
    mv -f "${tmp_file}" "${env_file}"
}

# Prints the .env content for write_env_file.
render_env() {
    cat << EOF
# Omeka S Docker — Generated by setup.sh on $(date -Iseconds)
# Template ref: ${DEPLOYED_REF:-unknown}

# Values in single quotes are taken literally by Docker Compose ($, ", #
# and spaces need no escaping), but cannot contain a single quote.

# MySQL password
MYSQL_PASSWORD='${ENV_MYSQL_PASSWORD}'

# Encryption key for secrets Omeka stores (module API keys and similar).
# NEVER change it after the first start: anything already encrypted with it
# becomes unreadable. Back it up together with the rest of this file.
OMEKA_SECRET_KEY='${ENV_SECRET_KEY}'

${ADMIN_BLOCK_START}
# Read only by the very first start, which creates this account. setup.sh
# deletes this block once that install has finished; changing these values
# later would not change the real account (use the Omeka admin for that).
OMEKA_ADMIN_EMAIL='${ADMIN_EMAIL}'
OMEKA_ADMIN_USERNAME='admin'
OMEKA_ADMIN_PASSWORD='${ADMIN_PASSWORD}'
${ADMIN_BLOCK_END}

OMEKA_TITLE='${SITE_TITLE}'
EOF

    if [[ "${ENABLE_HTTPS}" == "true" ]]; then
        # nginx keeps the template's default NGINX_TRUSTED_PROXY_CIDR, which
        # covers the Docker bridge Caddy connects from.
        cat << EOF

# HTTPS: the template's bundled Caddy (compose.tls.yml) listens on ports 80
# and 443 and obtains and renews the certificate for SERVER_NAME by itself.
# Its certificates live in the caddy_data Docker volume: keep that volume.
# See docs/PRODUCTION.md, "Bundled HTTPS (Caddy)", in this directory.
COMPOSE_FILE=docker-compose.yml:compose.tls.yml
SERVER_NAME=${DOMAIN_NAME}
EOF
        if ! is_placeholder_email "${ADMIN_EMAIL}"; then
            echo "ACME_EMAIL='${ADMIN_EMAIL}'"
        fi
        if [[ -n "${ACME_CA:-}" ]]; then
            echo "ACME_CA=${ACME_CA}"
        fi
        if [[ -n "${CADDY_TLS:-}" ]]; then
            echo "CADDY_TLS=${CADDY_TLS}"
        fi
    else
        # With no proxy in front, nginx must not believe client-supplied
        # X-Forwarded-For / X-Forwarded-Proto: that would let a client dodge the
        # admin-login rate limit and pose as HTTPS.
        cat << EOF

# Where nginx listens on the host: all interfaces, so the site is reachable
# from outside.
NGINX_BIND=0.0.0.0
NGINX_PORT=${HTTP_PORT}

# Direct HTTP, no reverse proxy: trust no peer's forwarded headers.
# 192.0.2.1 is a documentation-only address, not a proxy to configure.
# If you later put a reverse proxy in front, set this to its address as seen
# by the web container (see the template's docs/PRODUCTION.md).
NGINX_TRUSTED_PROXY_CIDR=192.0.2.1/32
EOF
    fi
}

# The template reads OMEKA_ADMIN_* only on the first install, and the php
# container warns on every later start while OMEKA_ADMIN_PASSWORD is still
# set. Once that install is done (php is healthy only after it), delete the
# block from .env: the credentials are then shown once, in the summary. If a
# marker is missing or misplaced (edited by hand), only the OMEKA_ADMIN_* lines
# go, never the settings after them.
remove_admin_credentials() {
    local env_file="${PROJECT_DIR}/.env"
    local tmp_file="${env_file}.tmp.$$"
    local first last has_block=0
    first=$(grep -nxF "${ADMIN_BLOCK_START}" "${env_file}" | tail -n1 | cut -d: -f1 || true)
    last=$(grep -nxF "${ADMIN_BLOCK_END}" "${env_file}" | tail -n1 | cut -d: -f1 || true)
    if [[ -n "${first}" && -n "${last}" ]] && (( first < last )); then
        has_block=1
    fi
    (
        umask 077
        awk -v has_block="${has_block}" -v start="${ADMIN_BLOCK_START}" -v end="${ADMIN_BLOCK_END}" '
            $0 == start { skip = has_block; next }
            $0 == end { drop_blank = skip; skip = 0; next }
            skip { next }
            /^OMEKA_ADMIN_(EMAIL|USERNAME|PASSWORD)=/ { next }
            drop_blank && $0 == "" { drop_blank = 0; next }
            { drop_blank = 0; print }
        ' "${env_file}" > "${tmp_file}"
    )
    chmod 600 "${tmp_file}"
    # Run as root on a user's installation: the file stays the user's.
    chown --reference="${env_file}" "${tmp_file}" 2>/dev/null || true
    mv -f "${tmp_file}" "${env_file}"
    ADMIN_CREDS_REMOVED=true
}

# After a fresh install: drop the admin credentials from .env and recreate
# php so they leave its environment too.
finish_first_install() {
    log_step "Removing the admin password from .env"
    remove_admin_credentials
    log_ok "OMEKA_ADMIN_* removed from .env (only needed by the first install)"
    start_and_wait
}

# ── Firewall ─────────────────────────────────────────────────────────────────

configure_firewall() {
    # Determine which ports to open (port/protocol). 443/udp carries HTTP/3;
    # browsers fall back to TCP without it.
    local ports=() p
    if [[ "${ENABLE_HTTPS}" == "true" ]]; then
        ports=(80/tcp 443/tcp 443/udp)
    else
        ports=("${HTTP_PORT}/tcp")
    fi

    # Only suggest firewall changes if a firewall is active. Docker publishes
    # ports past ufw and firewalld, so "no" does not keep a port closed.
    local note="Docker usually publishes its ports past this firewall, whatever you answer here.
    To keep the site private, use your provider's firewall or NGINX_BIND in .env."
    if command -v ufw &>/dev/null && $SUDO ufw status 2>/dev/null | grep -q "Status: active"; then
        log_step "Firewall detected (ufw)"
        log_info "${note}"
        for p in "${ports[@]}"; do
            if ask_yes_no "Open port ${p} in ufw?" "y"; then
                $SUDO ufw allow "${p}" comment "Omeka S" >/dev/null
                log_ok "Port ${p} opened"
            fi
        done
    elif command -v firewall-cmd &>/dev/null && $SUDO firewall-cmd --state 2>/dev/null | grep -q "running"; then
        log_step "Firewall detected (firewalld)"
        log_info "${note}"
        for p in "${ports[@]}"; do
            if ask_yes_no "Open port ${p} in firewalld?" "y"; then
                $SUDO firewall-cmd --permanent --add-port="${p}" >/dev/null
                log_ok "Port ${p} opened"
            fi
        done
        $SUDO firewall-cmd --reload >/dev/null
    fi
}

# ── Build & Launch ───────────────────────────────────────────────────────────

# Runs Docker Compose in the current directory with .env as the only source of
# the site's settings. Compose prefers variables from the environment, so a
# MYSQL_PASSWORD or OMEKA_ADMIN_PASSWORD passed to this script would otherwise
# override .env, on an installed site too, and recreate its containers.
compose() {
    local name unset_args=()
    for name in MYSQL_PASSWORD OMEKA_TITLE OMEKA_ADMIN_EMAIL OMEKA_ADMIN_USERNAME \
        OMEKA_ADMIN_PASSWORD ACME_CA CADDY_TLS \
        $(sed -nE 's/^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=.*/\2/p' .env); do
        case "${name}" in
            PATH|HOME) ;;
            *) unset_args+=(-u "${name}") ;;
        esac
    done
    # Unquoted on purpose: COMPOSE_CMD is two or three words.
    env "${unset_args[@]}" ${COMPOSE_CMD} "$@"
}

launch() {
    log_step "Building and starting Omeka S"

    cd "${PROJECT_DIR}"

    configure_firewall

    log_info "Building the Docker image (this may take a few minutes on first run)..."
    if ! compose build --pull 2>&1 | while IFS= read -r line; do
        printf >&2 '    %s\n' "${line}"
    done; then
        log_error "Building the Docker image failed (see the output above)."
        log_info "A network hiccup is the usual cause: simply run this script again."
        exit 1
    fi

    start_and_wait
    if [[ "${ENV_WRITTEN}" == "true" ]]; then
        finish_first_install
    fi
}

# Starts the stack and blocks until every service reports healthy. First boot
# includes the Omeka S installation (database, modules), which takes a few
# minutes. Compose's own --wait fails on an unhealthy or exited container
# instead of mistaking it for a healthy one, and returns non-zero on timeout.
start_and_wait() {
    local started="${SECONDS}"
    log_info "Starting services and waiting until they are healthy (up to $(( WAIT_TIMEOUT / 60 )) minutes)..."
    if compose up -d --wait --wait-timeout "${WAIT_TIMEOUT}"; then
        log_ok "All services are healthy"
        return 0
    fi

    local timed_out=false
    if (( SECONDS - started >= WAIT_TIMEOUT )); then
        timed_out=true
    fi
    echo >&2 ""
    if [[ "${timed_out}" == "true" ]]; then
        log_error "Omeka S did not become healthy within $(( WAIT_TIMEOUT / 60 )) minutes."
    else
        log_error "Omeka S could not be started: Docker Compose reported an error (see above)."
    fi
    echo >&2 ""
    log_info "Service status:"
    compose ps >&2 || true
    echo >&2 ""
    log_info "Last lines of the php service log:"
    compose logs --no-color --tail 30 php >&2 || true
    echo >&2 ""
    if [[ "${timed_out}" == "true" ]]; then
        log_info "What to do: read the log lines above for an error. A slow server may"
        log_info "simply need more time: wait a few minutes, then check again with"
        log_info "  cd ${PROJECT_DIR} && ${COMPOSE_CMD} ps"
    else
        log_info "What to do: read the messages above for an error, fix its cause, then run"
        log_info "this script again; it keeps its configuration."
    fi
    log_info "Too little memory (under 4 GB) is the most common cause of a failed start."
    if [[ "${ADMIN_CREDS_REMOVED}" == "true" ]]; then
        # Omeka itself is installed; the credentials are no longer in .env,
        # so this is the last chance to see them.
        echo >&2 ""
        log_warn "Omeka S was installed. Store this admin login now, it is not saved anywhere:"
        log_info "  Email:    ${ADMIN_EMAIL}"
        log_info "  Password: ${ADMIN_PASSWORD}"
    fi
    exit 2
}

# ── Detect server IP ────────────────────────────────────────────────────────

get_server_ip() {
    # The source address of the default route (no packet is sent), else the
    # first configured address. Each step can print nothing without failing,
    # so test the output rather than the exit status.
    local addr
    addr=$(ip -4 route get 1.1.1.1 2>/dev/null \
        | awk '{ for (i = 1; i < NF; i++) if ($i == "src") { print $(i + 1); exit } }' || true)
    if [[ -z "${addr}" ]]; then
        addr=$(hostname -I 2>/dev/null | awk '{ print $1 }' || true)
    fi
    echo "${addr:-your-server-ip}"
}

# ── Summary ──────────────────────────────────────────────────────────────────

print_summary() {
    local ip
    ip=$(get_server_ip)

    local url
    if [[ "${ENABLE_HTTPS}" == "true" || "${LEGACY_HOST_PROXY}" == "true" ]]; then
        url="https://${DOMAIN_NAME}"
    else
        url="http://${ip}"
        if [[ "${HTTP_PORT}" != "80" ]]; then
            url="http://${ip}:${HTTP_PORT}"
        fi
    fi

    echo ""
    echo -e "${GREEN}"
    if [[ "${EXISTING_INSTALL}" == "true" ]]; then
        cat << 'DONE'
  ╔══════════════════════════════════════════════════════════╗
  ║              Omeka S is running                          ║
  ╚══════════════════════════════════════════════════════════╝
DONE
    else
        cat << 'DONE'
  ╔══════════════════════════════════════════════════════════╗
  ║              Setup Complete!                             ║
  ╚══════════════════════════════════════════════════════════╝
DONE
    fi
    echo -e "${NC}"
    echo -e "  ${BOLD}Access Omeka S at:${NC}  ${CYAN}${url}${NC}"
    if [[ -n "${DEPLOYED_REF}" ]]; then
        echo -e "  ${BOLD}Template version:${NC}   ${DEPLOYED_REF}"
    fi
    echo ""

    # The template's scripts call docker themselves.
    local run="bash"
    if [[ "${COMPOSE_CMD}" == sudo* ]]; then
        run="sudo bash"
    fi

    if [[ "${EXISTING_INSTALL}" == "true" ]]; then
        if [[ "${ADMIN_CREDS_REMOVED}" == "true" ]]; then
            echo -e "  ${BOLD}Earlier installation completed:${NC} its admin login was removed from .env,"
            echo -e "  everything else in that file was kept."
        else
            echo -e "  ${BOLD}Existing configuration kept:${NC} this run changed nothing in .env."
        fi
        echo -e "  To change settings, edit ${PROJECT_DIR}/.env by hand, then run"
        echo -e "  '${COMPOSE_CMD} up -d' in that directory."
        if [[ "${LEGACY_HOST_PROXY}" == "true" ]]; then
            echo -e "  HTTPS comes from the Caddy installed on this host by an earlier version"
            echo -e "  of this script (/etc/caddy/Caddyfile); it was left untouched."
        fi
        echo ""
    fi

    if [[ -n "${ADMIN_PASSWORD}" ]]; then
        echo -e "  ${BOLD}Admin login${NC} ${YELLOW}(shown only this once, not saved anywhere: store it now,${NC}"
        echo -e "  ${YELLOW}e.g. in a password manager)${NC}"
        printf '    Email:    %b%s%b\n' "${BOLD}" "${ADMIN_EMAIL}" "${NC}"
        printf '    Password: %b%s%b\n' "${BOLD}" "${ADMIN_PASSWORD}" "${NC}"
        echo -e "    Log in at ${CYAN}${url}/login${NC}. Change the password later under your"
        echo -e "    user's Password tab in the Omeka admin."
        echo ""
    fi

    if [[ "${ENABLE_HTTPS}" == "true" ]]; then
        if [[ "${CADDY_TLS:-}" == "internal" ]]; then
            echo -e "  ${BOLD}HTTPS:${NC}  bundled Caddy container, certificate from Caddy's own CA"
            echo -e "          (browsers warn until its root certificate is trusted)"
        else
            echo -e "  ${BOLD}HTTPS:${NC}  bundled Caddy container, automatic Let's Encrypt certificate"
            if [[ "${EXISTING_INSTALL}" != "true" ]]; then
                echo -e "          The first certificate can take a minute; until then the browser"
                echo -e "          may show a security error. Watch it arrive with"
                echo -e "          ${COMPOSE_CMD} logs -f caddy   ${CYAN}# look for \"certificate obtained\"${NC}"
            fi
        fi
        echo -e "          Keep the ${BOLD}caddy_data${NC} Docker volume: it holds the certificate."
        echo -e "          Deleting it forces new certificates, and Let's Encrypt allows only"
        echo -e "          5 identical ones per week."
        echo ""
    fi

    echo -e "  ${BOLD}Project directory:${NC}  ${PROJECT_DIR}"
    echo ""
    echo -e "  ${BOLD}Docker commands:${NC}"
    echo -e "    cd ${PROJECT_DIR}"
    echo -e "    ${COMPOSE_CMD} logs -f php   ${CYAN}# Application logs${NC}"
    if [[ "${ENABLE_HTTPS}" == "true" ]]; then
        echo -e "    ${COMPOSE_CMD} logs -f caddy ${CYAN}# HTTPS / certificate logs${NC}"
    fi
    echo -e "    ${COMPOSE_CMD} ps            ${CYAN}# Check service status${NC}"
    echo -e "    ${COMPOSE_CMD} down          ${CYAN}# Stop all services${NC}"
    echo -e "    ${COMPOSE_CMD} up -d         ${CYAN}# Start all services${NC}"
    echo ""
    echo -e "  ${BOLD}Module management:${NC}"
    echo -e "    ${run} scripts/install-module.sh list       ${CYAN}# List available modules${NC}"
    echo -e "    ${run} scripts/install-module.sh CSVImport  ${CYAN}# Install a module${NC}"
    echo ""
    echo -e "  ${BOLD}Keeping it up to date${NC} (run from ${PROJECT_DIR}):"
    echo -e "    ${run} scripts/update-omeka.sh --dry-run  ${CYAN}# New Omeka S version (backs up first)${NC}"
    # Added in template v2.3.0; an older --ref checkout doesn't have it.
    if [[ -f "${PROJECT_DIR}/scripts/update-extensions.sh" ]]; then
        echo -e "    ${run} scripts/update-extensions.sh       ${CYAN}# Modules and themes, in place${NC}"
    fi
    echo -e "    ${run} scripts/backup.sh                 ${CYAN}# Always before moving to a new template tag${NC}"
    echo -e "    Details: ${CYAN}https://github.com/AM-Digital-Research-Environment/omeka-s-docker#keeping-it-up-to-date${NC}"
    echo ""
}

# ── Main ─────────────────────────────────────────────────────────────────────

main() {
    parse_args "$@"
    trap cleanup EXIT
    validate_inputs
    detect_interactivity
    banner
    preflight
    install_docker
    clone_repo
    check_compose_version
    if [[ "${EXISTING_INSTALL}" == "true" ]]; then
        run_existing_install
    else
        ask_https
        if [[ "${ENABLE_HTTPS}" == "true" ]]; then
            check_https_prerequisites
        fi
        configure_env
        launch
    fi
    print_summary
}

# The last statement, so a truncated download never runs a partial script.
# SETUP_SH_NO_MAIN=1 only defines the functions (for tests that source this
# file). Not based on BASH_SOURCE, which `curl | bash` does not set usefully.
if [[ "${SETUP_SH_NO_MAIN:-}" != "1" ]]; then
    main "$@"
fi
