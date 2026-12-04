#!/bin/bash
# Core library: logging, error handling, dependency checks
# Sourced by all other libraries and the main entry point.

[[ -n "${_CORE_SOURCED:-}" ]] && return
_CORE_SOURCED=1

# Version: from install marker, git tag, or fallback
if [[ -f "${BASH_SOURCE%/*}/.version" ]]; then
    ST_VERSION=$(cat "${BASH_SOURCE%/*}/.version")
elif command -v git >/dev/null 2>&1; then
    ST_VERSION=$(git -C "${BASH_SOURCE%/*}" describe --tags --always 2>/dev/null || echo "dev")
else
    ST_VERSION="dev"
fi
export ST_VERSION

# Color support (respects NO_COLOR: https://no-color.org/)
if [[ -t 2 ]] && [[ -z "${NO_COLOR:-}" ]]; then
    readonly _RED=$'\033[0;31m'
    readonly _YELLOW=$'\033[0;33m'
    readonly _GREEN=$'\033[0;32m'
    readonly _BLUE=$'\033[0;34m'
    readonly _BOLD=$'\033[1m'
    readonly _RESET=$'\033[0m'
else
    readonly _RED="" _YELLOW="" _GREEN="" _BLUE="" _BOLD="" _RESET=""
fi

# --- Logging ---

log_info() {
    echo "${_GREEN}[INFO]${_RESET} $*" >&2
}

log_warn() {
    echo "${_YELLOW}[WARN]${_RESET} $*" >&2
}

log_error() {
    echo "${_RED}[ERROR]${_RESET} $*" >&2
}

log_debug() {
    if [[ "${ST_DEBUG:-0}" == "1" ]]; then
        echo "${_BLUE}[DEBUG]${_RESET} $*" >&2
    fi
}

# Fatal error: log and exit
die() {
    log_error "$@"
    exit 1
}

# --- Dependency checks ---

# Check if a command is available
command_exists() {
    command -v "$1" >/dev/null 2>&1
}

# Require a command or die with helpful message
require_command() {
    local cmd="$1"
    local install_hint="${2:-}"

    if ! command_exists "$cmd"; then
        if [[ -n "$install_hint" ]]; then
            die "'$cmd' is required but not installed. Install with: $install_hint"
        else
            die "'$cmd' is required but not installed."
        fi
    fi
}

# Check root privileges
check_root() {
    if [[ "${EUID}" -ne 0 ]]; then
        die "This tool must be run as root."
    fi
}

# Verify the system commands the chosen command group needs (MySQL tools are
# checked separately via mysql_available).
#   webserver (default)  webserver binary, openssl, gzip, systemctl, realpath
#   host                 openssl, gzip, systemctl, realpath (no webserver needed)
#   database             openssl, gzip, realpath (a database-only host is fine)
# The webserver binary follows the selected backend rather than a hardcoded apache2ctl.
# Uses the inline default deliberately: core.sh doesn't source config.sh (config.sh
# sources core.sh, not the other way around), so ST_WEBSERVER may not be set yet.
check_dependencies() {
    local scope="${1:-webserver}"
    local missing=()
    local required=()
    local webserver_cmd="apache2ctl"
    [[ "${ST_WEBSERVER:-apache}" == "nginx" ]] && webserver_cmd="nginx"

    case "$scope" in
        webserver) required=("$webserver_cmd" openssl gzip systemctl realpath) ;;
        host) required=(openssl gzip systemctl realpath) ;;
        database) required=(openssl gzip realpath) ;;
        *) die "Unknown dependency scope: $scope" ;;
    esac

    for cmd in "${required[@]}"; do
        if ! command_exists "$cmd"; then
            missing+=("$cmd")
        fi
    done

    if [[ ${#missing[@]} -gt 0 ]]; then
        die "Missing required commands: ${missing[*]}"
    fi
}

# Returns 0 if mysql/mariadb client and dump tool are available on this host
mysql_available() {
    (command_exists mysql || command_exists mariadb) \
        && (command_exists mysqldump || command_exists mariadb-dump)
}

# Returns the mysql client binary name (mysql preferred, mariadb as fallback)
mysql_bin() {
    command_exists mysql && echo "mysql" || echo "mariadb"
}

# Returns the mysqldump binary name (mysqldump preferred, mariadb-dump as fallback)
mysqldump_bin() {
    command_exists mysqldump && echo "mysqldump" || echo "mariadb-dump"
}

# --- User interaction ---

# True if prompts can be answered by a person
stdin_is_terminal() {
    [[ -t 0 ]]
}

# Ask for confirmation, returns 0 for yes, 1 for no
# Skips prompt when ST_AUTO_CONFIRM is set (for CLI --yes flag)
# Usage: confirm "Delete database?" || return 1
confirm() {
    local prompt="${1:-Continue?}"

    # Auto-confirm for non-interactive CLI usage
    if [[ "${ST_AUTO_CONFIRM:-}" == "true" ]]; then
        return 0
    fi

    local response
    read -r -p "${_BOLD}${prompt} (y/N):${_RESET} " response
    [[ "$response" =~ ^[yYjJ]$ ]]
}

# Print a section header
print_header() {
    echo ""
    echo "${_BOLD}=== $* ===${_RESET}"
    echo ""
}
