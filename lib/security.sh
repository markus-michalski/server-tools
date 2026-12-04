#!/bin/bash
# Security library: input validation, escaping, audit logging, password generation

[[ -n "${_SECURITY_SOURCED:-}" ]] && return
_SECURITY_SOURCED=1

source "${BASH_SOURCE%/*}/core.sh"
source "${BASH_SOURCE%/*}/config.sh"

# --- Input validation ---
# Validates input against type-specific rules.
# Returns 0 on valid input, 1 on invalid.

validate_input() {
    local input="$1"
    local type="$2"

    case "$type" in
        domain)
            # RFC 1035: labels 1-63 chars, alphanumeric + hyphens, TLD 2+ letters.
            # At least two labels are required (the group before the TLD repeats
            # one-or-more times), so a single label such as "localhost" or a bare
            # TLD is rejected: a vhost domain becomes a config file name and a
            # directory under /var/www, where a single label could collide with
            # the webserver's own defaults.
            if [[ ! "$input" =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,}$ ]]; then
                log_error "Invalid domain name: $input (a domain needs at least two labels, e.g. example.com)"
                return 1
            fi
            ;;
        database)
            # MySQL identifier: max 64 chars, alphanumeric + underscore + hyphen
            if [[ ! "$input" =~ ^[a-zA-Z0-9_-]{1,64}$ ]]; then
                log_error "Invalid database name: $input (allowed: a-z, 0-9, underscore, hyphen, max 64 chars)"
                return 1
            fi
            ;;
        username)
            # MySQL user: max 32 chars, alphanumeric + underscore + hyphen
            if [[ ! "$input" =~ ^[a-zA-Z0-9_-]{1,32}$ ]]; then
                log_error "Invalid username: $input (allowed: a-z, 0-9, underscore, hyphen, max 32 chars)"
                return 1
            fi
            ;;
        path)
            # The path ends up unquoted in webserver configs: no whitespace, control
            # characters, quotes, backticks, backslashes, semicolons, braces or '$'
            if [[ "$input" =~ [[:space:][:cntrl:]\"\'\`\;\{\}\\\$] ]]; then
                log_error "Path contains characters that are not allowed: $input"
                return 1
            fi
            # Path traversal protection: resolve and check against allowed roots
            local normalized
            normalized=$(realpath --canonicalize-missing "$input" 2>/dev/null || echo "")
            if [[ -z "$normalized" ]]; then
                log_error "Invalid path: $input"
                return 1
            fi
            # Check against allowed base paths
            local allowed
            IFS=':' read -ra allowed <<<"$ST_ALLOWED_DOCROOT_PATHS"
            local path_ok=false
            for base in "${allowed[@]}"; do
                # Ensure prefix match uses trailing slash to prevent /var/www-evil matching /var/www
                if [[ "$normalized" == "$base" ]] || [[ "$normalized" == "$base/"* ]]; then
                    path_ok=true
                    break
                fi
            done
            if [[ "$path_ok" != "true" ]]; then
                log_error "Path not under allowed roots ($ST_ALLOWED_DOCROOT_PATHS): $input"
                return 1
            fi
            ;;
        email)
            # Basic RFC 5322 email validation
            if [[ ! "$input" =~ ^[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$ ]]; then
                log_error "Invalid email address: $input"
                return 1
            fi
            ;;
        password)
            # Length check only (auto-generated passwords are cryptographically secure)
            if [[ ${#input} -lt $ST_PASSWORD_MIN_LENGTH ]]; then
                log_error "Password too short (minimum $ST_PASSWORD_MIN_LENGTH characters)"
                return 1
            fi
            ;;
        php_version)
            # Whitelist of supported PHP-FPM versions
            if [[ ! "$input" =~ ^(7\.4|8\.0|8\.1|8\.2|8\.3|8\.4)$ ]]; then
                log_error "Invalid PHP version: $input (supported: 7.4, 8.0, 8.1, 8.2, 8.3, 8.4)"
                return 1
            fi
            ;;
        cron_schedule)
            # Basic 5-field cron schedule validation. A newline would split the
            # crontab line, so it is refused before the pattern is applied.
            if [[ "$input" == *$'\n'* || "$input" == *$'\r'* ]] || [[ ! "$input" =~ ^[0-9/*,-]+[[:space:]]+[0-9/*,-]+[[:space:]]+[0-9/*,-]+[[:space:]]+[0-9/*,-]+[[:space:]]+[0-9/*,-]+$ ]]; then
                log_error "Invalid cron schedule: $input (expected: '* * * * *' format)"
                return 1
            fi
            ;;
        port)
            # Port number: 1-65535
            if [[ ! "$input" =~ ^[0-9]+$ ]] || [[ "$input" -lt 1 ]] || [[ "$input" -gt 65535 ]]; then
                log_error "Invalid port: $input (must be 1-65535)"
                return 1
            fi
            ;;
        protocol)
            # Network protocol: tcp or udp
            if [[ ! "$input" =~ ^(tcp|udp)$ ]]; then
                log_error "Invalid protocol: $input (must be tcp or udp)"
                return 1
            fi
            ;;
        ip_address)
            # IPv4 address validation
            if [[ ! "$input" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
                log_error "Invalid IP address: $input"
                return 1
            fi
            # Check each octet is 0-255
            local IFS='.'
            local -a octets
            read -ra octets <<<"$input"
            for octet in "${octets[@]}"; do
                if [[ "$octet" -gt 255 ]]; then
                    log_error "Invalid IP address: $input (octet $octet > 255)"
                    return 1
                fi
            done
            ;;
        url)
            # URL validation for redirects and proxy backends. The value is written
            # into webserver configs, so the path may not contain whitespace,
            # control characters (incl. newlines), quotes, backticks, backslashes,
            # semicolons, braces or '$'.
            if [[ ! "$input" =~ ^https?://[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?(:[0-9]{1,5})?(/[^[:space:][:cntrl:]\"\'\`\;\{\}\\\$]*)?$ ]]; then
                log_error "Invalid URL: $input"
                return 1
            fi
            ;;
        linux_username)
            # POSIX username: lowercase letter/underscore start, max 32 chars
            if [[ ! "$input" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
                log_error "Invalid Linux username: $input (lowercase, start with letter/underscore, max 32 chars)"
                return 1
            fi
            # Reject existing system accounts (UID < 1000)
            if getent passwd "$input" &>/dev/null; then
                local existing_uid
                existing_uid=$(getent passwd "$input" | cut -d: -f3)
                if [[ "$existing_uid" -lt 1000 ]]; then
                    log_error "Reserved system username: $input (UID $existing_uid)"
                    return 1
                fi
            fi
            ;;
        ssh_public_key)
            # Reject newlines (injection prevention)
            if [[ "$input" == *$'\n'* ]] || [[ "$input" == *$'\r'* ]]; then
                log_error "SSH key must not contain newlines"
                return 1
            fi
            # Length guard: min 40 chars (shortest valid key), max 8192 chars
            if [[ ${#input} -lt 40 ]] || [[ ${#input} -gt 8192 ]]; then
                log_error "Invalid SSH key length (must be 40-8192 characters)"
                return 1
            fi
            # SSH public key format: ssh-rsa, ssh-ed25519, ecdsa-sha2-*, sk-* (FIDO2)
            if [[ ! "$input" =~ ^(sk-)?(ssh-(rsa|ed25519)(@openssh\.com)?|ecdsa-sha2-nistp(256|384|521)(@openssh\.com)?)[[:space:]]+[A-Za-z0-9+/=]+([[:space:]].*)?$ ]]; then
                log_error "Invalid SSH public key format"
                return 1
            fi
            ;;
        *)
            log_error "Unknown validation type: $type"
            return 1
            ;;
    esac

    return 0
}

# --- String escaping ---

# Escape string for MySQL queries: single quotes are doubled (works in every
# SQL mode), backslashes are doubled
mysql_escape() {
    local str="$1"
    str="${str//\\/\\\\}"
    str="${str//\'/\'\'}"
    echo "$str"
}

# Escape a database name for GRANT/REVOKE. There "_" and "%" are wildcards, so
# `my_db` would also cover `myXdb`; "\_" and "\%" mean the literal characters.
# Do not use this for CREATE, DROP or USE, where the name is taken literally.
mysql_grant_db_escape() {
    local str="$1"
    str="${str//_/\\_}"
    str="${str//%/\\%}"
    echo "$str"
}

# --- Audit logging ---

# Log security-relevant operations
# Usage: audit_log "INFO" "Created database: mydb"
audit_log() {
    [[ "$ST_AUDIT_LOGGING" != "true" ]] && return 0

    local severity="$1"
    shift
    local action="$*"
    # Strip newlines to prevent log injection
    action="${action//$'\n'/ }"
    action="${action//$'\r'/}"
    local timestamp
    timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    local user
    user="${SUDO_USER:-$(whoami)}"

    # Create log file if needed
    if [[ ! -f "$ST_AUDIT_LOG" ]]; then
        local log_dir
        log_dir=$(dirname "$ST_AUDIT_LOG")
        [[ ! -d "$log_dir" ]] && mkdir -p "$log_dir"
        touch "$ST_AUDIT_LOG"
        chmod 600 "$ST_AUDIT_LOG"
    fi

    echo "[$timestamp] [$severity] user=$user action=$action" >>"$ST_AUDIT_LOG"

    if [[ "$severity" == "CRITICAL" ]]; then
        log_warn "CRITICAL: $action"
    fi
}

# --- Password generation ---

# Generate a cryptographically secure password (~6 bits/char entropy)
generate_password() {
    local length="${1:-$ST_PASSWORD_LENGTH}"
    local pw="" chunk

    # One openssl call yields at most 64 chars before filtering; keep
    # drawing until the requested length is reached, never return less.
    while ((${#pw} < length)); do
        chunk=$(openssl rand -base64 48) || return 1
        chunk=${chunk//[=+\/$'\n']/}
        pw+=$chunk
    done

    printf '%s\n' "${pw:0:length}"
}

# --- Safe file operations ---

# Root changes files only in directories that no other account can modify.

# Owner uid of a path itself, without following a final symlink
path_owner_uid() {
    stat -c '%u' "$1" 2>/dev/null
}

# True if only root can create, rename or remove entries in this directory
is_root_controlled_dir() {
    local dir="$1"
    local owner mode

    [[ -d "$dir" && ! -L "$dir" ]] || return 1
    read -r owner mode < <(stat -c '%u %a' "$dir" 2>/dev/null) || return 1
    [[ "$owner" == "0" ]] && (((8#$mode & 8#022) == 0))
}

# Owner, group and mode of a path itself, for reporting
describe_ownership() {
    stat -c '%U:%G %a' "$1" 2>/dev/null || echo "unknown"
}

_reject_path() {
    log_error "Not a directory that only root can modify: $1 (now $(describe_ownership "$1"))"
    log_error "It needs owner root and no group or other write access (chown root <dir>; chmod go-w <dir>)."
}

# Require that only root can modify what an absolute path leads to: every existing
# directory on the way from / must be root-controlled, and a symlink is followed
# only if root owns it. The check ends at the first component that does not exist.
require_root_controlled_path() {
    local path="$1"

    if [[ "$path" != /* || "$path/" == */./* || "$path/" == */../* || "$path" == *[[:cntrl:]]* ]]; then
        log_error "Path must be absolute, without '.', '..' or control characters: $path"
        return 1
    fi

    if ! is_root_controlled_dir "/"; then
        _reject_path "/"
        return 1
    fi

    local -a pending parts
    local current="/" part next target links=0
    IFS=/ read -r -a pending <<<"$path"

    while [[ ${#pending[@]} -gt 0 ]]; do
        part="${pending[0]}"
        pending=("${pending[@]:1}")
        case "$part" in
            "" | .) continue ;;
            ..) # only reachable through a link target
                current=$(dirname "$current")
                continue
                ;;
        esac

        next="${current%/}/${part}"
        [[ -e "$next" || -L "$next" ]] || return 0

        if [[ -L "$next" ]]; then
            links=$((links + 1))
            if [[ $links -gt 16 || "$(path_owner_uid "$next")" != "0" ]]; then
                _reject_path "$next"
                return 1
            fi
            target=$(readlink "$next") || return 1
            if [[ "$target" == *[[:cntrl:]]* ]]; then
                log_error "Link target contains control characters: $next"
                return 1
            fi
            [[ "$target" == /* ]] && current="/"
            IFS=/ read -r -a parts <<<"$target"
            pending=("${parts[@]}" "${pending[@]}")
            continue
        fi

        if ! is_root_controlled_dir "$next"; then
            _reject_path "$next"
            return 1
        fi
        current="$next"
    done
}

# Run a command with the privileges of an unprivileged user: in a session of its
# own without the admin's terminal, with a clean environment and a time limit.
# Input and output are discarded, error output is shown with ST_DEBUG=1 only;
# the exit status is passed on.
run_as_user() {
    local username="$1"
    shift
    local errors rc=0
    errors=$(mktemp) || return 1
    # A file, not a pipe: a process left behind cannot keep the caller waiting
    setsid --wait timeout --kill-after=5 30 \
        runuser -u "$username" -- env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin "$@" </dev/null >/dev/null 2>"$errors" || rc=$?
    if [[ $rc -ne 0 && -s "$errors" ]]; then
        log_debug "Command run as $username failed: $(head -c 2000 "$errors" | cat -v)"
    fi
    rm -f "$errors"
    return "$rc"
}

# Words for the exit status of run_as_user
describe_run_failure() {
    case "$1" in
        124 | 137) echo "timed out" ;;
        *) echo "exit status $1" ;;
    esac
}

# Write file with strict permissions (atomic rename, symlink-safe)
safe_write_file() {
    local file_path="$1"
    local content="$2"
    local permissions="${3:-600}"

    # Reject symlinks to prevent TOCTOU attacks
    if [[ -L "$file_path" ]]; then
        log_error "Refusing to write to symlink: $file_path"
        return 1
    fi

    local old_umask
    old_umask=$(umask)
    umask 077

    # Write to temp file, then atomic rename
    local tmp_file
    tmp_file=$(mktemp "${file_path}.XXXXXX")

    # Clean up temp file on failure to prevent sensitive data leaks
    if ! { echo "$content" >"$tmp_file" && chmod "$permissions" "$tmp_file" && mv -f "$tmp_file" "$file_path"; }; then
        rm -f "$tmp_file"
        umask "$old_umask"
        return 1
    fi

    umask "$old_umask"
}
