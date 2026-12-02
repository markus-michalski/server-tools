#!/bin/bash
# Config library: configuration loading, validation, and defaults
# All configurable values use the ST_ prefix.

[[ -n "${_CONFIG_SOURCED:-}" ]] && return
_CONFIG_SOURCED=1

source "${BASH_SOURCE%/*}/core.sh"

# --- Default configuration values ---

# Paths
ST_CREDENTIAL_DIR="${ST_CREDENTIAL_DIR:-/root/db-credentials}"
ST_AUDIT_LOG="${ST_AUDIT_LOG:-/var/log/server-tools-audit.log}"
ST_BACKUP_DIR="${ST_BACKUP_DIR:-/root/server-tools-backups}"
ST_CONFIG_FILE="${ST_CONFIG_FILE:-/etc/server-tools/config}"

# Installation targets (install/uninstall; overridable so tests and
# packaging can target a non-system prefix instead of /usr/local)
ST_INSTALL_DIR="${ST_INSTALL_DIR:-/usr/local/lib/server-tools}"
ST_BIN_DIR="${ST_BIN_DIR:-/usr/local/bin}"

# PHP
ST_DEFAULT_PHP_VERSION="${ST_DEFAULT_PHP_VERSION:-8.3}"
ST_PHP_VERSIONS_TO_SCAN="${ST_PHP_VERSIONS_TO_SCAN:-7.4 8.0 8.1 8.2 8.3 8.4}"

# MySQL
ST_MYSQL_CONFIG_FILE="${ST_MYSQL_CONFIG_FILE:-/root/.my.cnf}"
ST_DEFAULT_CHARSET="${ST_DEFAULT_CHARSET:-utf8mb4}"
ST_DEFAULT_COLLATION="${ST_DEFAULT_COLLATION:-utf8mb4_unicode_ci}"

# Passwords
ST_PASSWORD_LENGTH="${ST_PASSWORD_LENGTH:-25}"
ST_PASSWORD_MIN_LENGTH="${ST_PASSWORD_MIN_LENGTH:-12}"

# Fixed system paths, deliberately not taken from the environment: the base
# directory of all domains, the logrotate and the PHP-FPM socket directory.
_WEB_ROOT="/var/www"
_LOGROTATE_DIR="/etc/logrotate.d"
_PHP_RUN_DIR="/run/php"

# Webserver backend selection
ST_WEBSERVER="${ST_WEBSERVER:-apache}" # apache | nginx

# Apache
ST_APACHE_SERVER_ADMIN="${ST_APACHE_SERVER_ADMIN:-webmaster@localhost}"
ST_APACHE_SITES_AVAILABLE="${ST_APACHE_SITES_AVAILABLE:-/etc/apache2/sites-available}"
ST_APACHE_SITES_ENABLED="${ST_APACHE_SITES_ENABLED:-/etc/apache2/sites-enabled}"
ST_DEFAULT_DOCROOT_PATTERN="${ST_DEFAULT_DOCROOT_PATTERN:-/var/www/{domain}/html}"

# Nginx
ST_NGINX_SITES_AVAILABLE="${ST_NGINX_SITES_AVAILABLE:-/etc/nginx/sites-available}"
ST_NGINX_SITES_ENABLED="${ST_NGINX_SITES_ENABLED:-/etc/nginx/sites-enabled}"

# Backup & Safety
ST_AUTO_BACKUP="${ST_AUTO_BACKUP:-true}"
ST_BACKUP_RETENTION_DAYS="${ST_BACKUP_RETENTION_DAYS:-30}"

# Database backups
ST_DB_BACKUP_DIR="${ST_DB_BACKUP_DIR:-/root/db-backups}"
# Directory for the private, short-lived copy of an unpacked dump that
# db restore/import scan and restore from. Only root may be able to change it
# (or it must be sticky and owned by root, like /var/tmp), and it needs as much
# free space as the unpacked dump.
ST_RESTORE_TMPDIR="${ST_RESTORE_TMPDIR:-/var/tmp}"

# SSL / Certbot
ST_CERTBOT_EMAIL="${ST_CERTBOT_EMAIL:-}"
ST_DNS_PROVIDER="${ST_DNS_PROVIDER:-}"
ST_DNS_CREDENTIALS_FILE="${ST_DNS_CREDENTIALS_FILE:-}"

# Logrotate
ST_LOGROTATE_DAYS="${ST_LOGROTATE_DAYS:-14}"
ST_LOGROTATE_ROTATE="${ST_LOGROTATE_ROTATE:-52}"

# Logs
ST_APACHE_LOG_DIR="${ST_APACHE_LOG_DIR:-/var/log/apache2}"
ST_NGINX_LOG_DIR="${ST_NGINX_LOG_DIR:-/var/log/nginx}"
ST_MYSQL_LOG_FILE="${ST_MYSQL_LOG_FILE:-/var/log/mysql/error.log}"
ST_LOG_LINES="${ST_LOG_LINES:-50}"

# Security
ST_ALLOWED_DOCROOT_PATHS="${ST_ALLOWED_DOCROOT_PATHS:-/var/www:/srv/www}"
ST_CREDENTIAL_FILE_PERMISSIONS="${ST_CREDENTIAL_FILE_PERMISSIONS:-600}"
ST_AUDIT_LOGGING="${ST_AUDIT_LOGGING:-true}"

# SSH User Management
ST_USER_DEFAULT_SHELL="${ST_USER_DEFAULT_SHELL:-/bin/bash}"

# Reverse Proxy Defaults
ST_PROXY_PRESERVE_HOST="${ST_PROXY_PRESERVE_HOST:-true}"

# --- Functions ---

# Global log directory of the active webserver backend ($ST_WEBSERVER)
webserver_log_dir() {
    if [[ "${ST_WEBSERVER:-apache}" == "nginx" ]]; then
        echo "$ST_NGINX_LOG_DIR"
    else
        echo "$ST_APACHE_LOG_DIR"
    fi
}

# Load configuration from file
load_config() {
    local config_file="${ST_CONFIG_FILE}"

    if [[ ! -f "$config_file" ]]; then
        log_debug "No config file found at $config_file, using defaults"
        return 0
    fi

    # Security checks only when running as root (prevents privilege escalation)
    if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
        # Check ownership: must be owned by root
        local owner
        owner=$(stat -c '%U' "$config_file" 2>/dev/null || stat -f '%Su' "$config_file" 2>/dev/null)
        if [[ -n "$owner" ]] && [[ "$owner" != "root" ]]; then
            die "Config file not owned by root: $config_file (owner: $owner). Aborting."
        fi

        # Check permissions: must not be world-readable/writable or group-writable
        local perms
        perms=$(stat -c '%a' "$config_file" 2>/dev/null || stat -f '%A' "$config_file" 2>/dev/null)
        if [[ -n "$perms" ]]; then
            local other_perms="${perms: -1}"
            if [[ "$other_perms" =~ [1-7] ]]; then
                die "Config file has unsafe permissions ($perms): $config_file. Fix with: chmod 600 $config_file"
            fi
            local group_perms="${perms: -2:1}"
            if [[ "$group_perms" =~ [2367] ]]; then
                die "Config file is group-writable ($perms): $config_file. Fix with: chmod 600 $config_file"
            fi
        fi
    fi

    # Source the config file
    # shellcheck source=/dev/null
    source "$config_file"

    validate_config
}

# Validate configuration values
validate_config() {
    # Webserver backend must be a supported value
    if [[ "$ST_WEBSERVER" != "apache" ]] && [[ "$ST_WEBSERVER" != "nginx" ]]; then
        log_warn "ST_WEBSERVER must be 'apache' or 'nginx', got: $ST_WEBSERVER. Resetting to 'apache'."
        ST_WEBSERVER="apache"
    fi

    # Password length bounds
    if [[ "$ST_PASSWORD_LENGTH" -lt 12 ]] || [[ "$ST_PASSWORD_LENGTH" -gt 64 ]]; then
        log_warn "ST_PASSWORD_LENGTH should be between 12 and 64, got: $ST_PASSWORD_LENGTH. Resetting to 25."
        ST_PASSWORD_LENGTH=25
    fi

    if [[ "$ST_PASSWORD_MIN_LENGTH" -lt 8 ]]; then
        log_warn "ST_PASSWORD_MIN_LENGTH should be at least 8, got: $ST_PASSWORD_MIN_LENGTH. Resetting to 12."
        ST_PASSWORD_MIN_LENGTH=12
    fi

    # Credential file permissions must be restrictive
    if [[ "$ST_CREDENTIAL_FILE_PERMISSIONS" != "600" ]] && [[ "$ST_CREDENTIAL_FILE_PERMISSIONS" != "400" ]]; then
        log_warn "ST_CREDENTIAL_FILE_PERMISSIONS must be 600 or 400, got: $ST_CREDENTIAL_FILE_PERMISSIONS. Resetting to 600."
        ST_CREDENTIAL_FILE_PERMISSIONS=600
    fi

    # Backup retention bounds
    if [[ "$ST_BACKUP_RETENTION_DAYS" -lt 1 ]] || [[ "$ST_BACKUP_RETENTION_DAYS" -gt 365 ]]; then
        log_warn "ST_BACKUP_RETENTION_DAYS should be between 1 and 365, got: $ST_BACKUP_RETENTION_DAYS. Resetting to 30."
        ST_BACKUP_RETENTION_DAYS=30
    fi
}

# Display current configuration
show_config() {
    print_header "Current Configuration"

    echo "Paths:"
    echo "  Credentials:   $ST_CREDENTIAL_DIR"
    echo "  Audit log:     $ST_AUDIT_LOG"
    echo "  Backups:       $ST_BACKUP_DIR"
    echo "  DB backups:    $ST_DB_BACKUP_DIR"
    echo "  Config file:   $ST_CONFIG_FILE"
    echo ""
    echo "Defaults:"
    echo "  PHP version:   $ST_DEFAULT_PHP_VERSION"
    echo "  DB charset:    $ST_DEFAULT_CHARSET / $ST_DEFAULT_COLLATION"
    echo ""
    echo "Webserver:"
    echo "  Backend:       $ST_WEBSERVER"
    echo ""
    echo "Passwords:"
    echo "  Auto length:   $ST_PASSWORD_LENGTH"
    echo "  Min length:    $ST_PASSWORD_MIN_LENGTH"
    echo ""
    echo "Features:"
    echo "  Auto-backup:   $ST_AUTO_BACKUP"
    echo "  Audit logging: $ST_AUDIT_LOGGING"
    echo ""

    if [[ -f "$ST_CONFIG_FILE" ]]; then
        echo "Config file:     loaded from $ST_CONFIG_FILE"
    else
        echo "Config file:     not found (using defaults)"
    fi
}
