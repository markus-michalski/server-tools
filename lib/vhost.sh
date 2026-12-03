#!/bin/bash
# VHost library: composable virtual host management (Apache or Nginx) with PHP-FPM
#
# This file is webserver-agnostic: input validation, directory creation,
# confirmation prompts, rollback-on-failure, logrotate setup, and audit
# logging all live here. Webserver-specific mechanics (config file syntax,
# enabling/disabling sites, reload/config-test) live in lib/webserver/apache.sh
# and lib/webserver/nginx.sh, selected at runtime via $ST_WEBSERVER and
# dispatched through _ws_dispatch().

[[ -n "${_VHOST_SOURCED:-}" ]] && return
_VHOST_SOURCED=1

source "${BASH_SOURCE%/*}/core.sh"
source "${BASH_SOURCE%/*}/config.sh"
source "${BASH_SOURCE%/*}/security.sh"
source "${BASH_SOURCE%/*}/backup.sh"
source "${BASH_SOURCE%/*}/webserver/apache.sh"
source "${BASH_SOURCE%/*}/webserver/nginx.sh"

# Dispatch to the configured webserver backend's implementation of $1, called
# with the remaining arguments. E.g. `_ws_dispatch generate_vhost_config "$domain" ...`
# calls `apache_generate_vhost_config "$domain" ...` or `nginx_generate_vhost_config ...`
# depending on $ST_WEBSERVER.
_ws_dispatch() {
    local fn="$1"
    shift
    case "${ST_WEBSERVER:-apache}" in
        nginx) "nginx_${fn}" "$@" ;;
        *) "apache_${fn}" "$@" ;;
    esac
}

# =============================================================================
# BUILDING BLOCKS
# =============================================================================

# Detect installed PHP-FPM versions by checking for sockets
detect_php_versions() {
    local versions=()
    for version in $ST_PHP_VERSIONS_TO_SCAN; do
        if php_fpm_available "$version"; then
            versions+=("$version")
        fi
    done
    echo "${versions[*]}"
}

# True if the PHP-FPM socket of a version exists
php_fpm_available() {
    [[ -S "${_PHP_RUN_DIR}/php${1}-fpm.sock" ]]
}

# Generate welcome page content (pure function)
generate_welcome_page() {
    local domain="$1"

    cat <<'PHPEOF'
<?php
$domain = htmlspecialchars($_SERVER['SERVER_NAME'] ?? 'unknown', ENT_QUOTES, 'UTF-8');
$docroot = htmlspecialchars(__DIR__, ENT_QUOTES, 'UTF-8');
?>
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>Welcome to <?= $domain ?></title>
    <style>
        body { font-family: system-ui, sans-serif; margin: 40px; color: #333; }
        h1 { color: #2d5016; }
        .info { background: #f0f0f0; padding: 15px; border-left: 4px solid #2d5016; margin: 15px 0; }
    </style>
</head>
<body>
    <h1>Welcome to <?= $domain ?></h1>
    <div class="info">
        <p><strong>Status:</strong> Virtual host created successfully</p>
        <p><strong>PHP:</strong> <?= phpversion() ?></p>
        <p><strong>Created:</strong> <?= date('Y-m-d H:i:s') ?></p>
        <p><strong>DocumentRoot:</strong> <?= $docroot ?></p>
    </div>
</body>
</html>
PHPEOF
}

# =============================================================================
# LOGROTATE - pure functions + operations
# =============================================================================

# Generate logrotate config for a domain (pure function)
#
# The postrotate reload command must be baked in as static text here, at
# generation time: logrotate runs this file later, asynchronously via cron,
# when $ST_WEBSERVER (a live bash variable in *this* process) no longer
# exists to look up. Pick the backend-appropriate pid-check + reload command
# now, once, based on $ST_WEBSERVER at the time the vhost is created.
generate_logrotate_config() {
    local domain="$1"
    local log_dir="${_WEB_ROOT}/${domain}/logs"
    local pid_check reload_cmd
    if [[ "${ST_WEBSERVER:-apache}" == "nginx" ]]; then
        pid_check="/var/run/nginx.pid"
        reload_cmd="systemctl reload nginx"
    else
        pid_check="/var/run/apache2/apache2.pid"
        reload_cmd="systemctl reload apache2"
    fi

    cat <<LOGROTATEEOF
${log_dir}/*.log {
    weekly
    missingok
    rotate ${ST_LOGROTATE_ROTATE}
    maxage ${ST_LOGROTATE_DAYS}
    compress
    delaycompress
    notifempty
    create 640 root adm
    sharedscripts
    postrotate
        if [ -f ${pid_check} ]; then
            ${reload_cmd} > /dev/null 2>&1 || true
        fi
    endscript
}
LOGROTATEEOF
}

# True if an existing logrotate config differs from what setup_logrotate writes
logrotate_config_differs() {
    local domain="$1"
    local config_file="${_LOGROTATE_DIR}/vhost-${domain}"

    [[ -f "$config_file" && ! -L "$config_file" ]] || return 1
    [[ "$(<"$config_file")" != "$(generate_logrotate_config "$domain")" ]]
}

# Fails for a symlinked logrotate config, which safe_write_file refuses to write
require_replaceable_logrotate_config() {
    local config_file="${_LOGROTATE_DIR}/vhost-${1}"

    [[ -L "$config_file" && -f "$config_file" ]] || return 0
    log_error "Logrotate config is a symlink and cannot be rewritten: $config_file"
    return 1
}

# Keep a copy of a logrotate config that is about to be replaced by a different
# one, unless auto-backup is off
backup_logrotate_config() {
    local domain="$1"

    [[ "$ST_AUTO_BACKUP" == "true" ]] || return 0
    logrotate_config_differs "$domain" || return 0
    create_backup "${_LOGROTATE_DIR}/vhost-${domain}" "logrotate_${domain}"
}

# Setup logrotate for a domain. A differing config is backed up first, unless the
# caller has already done that (backed_up=true).
setup_logrotate() {
    local domain="$1"
    local backed_up="${2:-false}"

    validate_input "$domain" "domain" || return 1

    local config
    config=$(generate_logrotate_config "$domain")
    if [[ "$backed_up" != "true" ]]; then
        backup_logrotate_config "$domain" || return 1
    fi
    safe_write_file "${_LOGROTATE_DIR}/vhost-${domain}" "$config" 644 || return 1

    audit_log "INFO" "Logrotate: created config for $domain"
    log_info "Logrotate configured for $domain"
}

# Remove logrotate config for a domain
remove_logrotate() {
    local domain="$1"
    local config_file="${_LOGROTATE_DIR}/vhost-${domain}"

    if [[ -f "$config_file" ]]; then
        rm -f "$config_file"
        audit_log "INFO" "Logrotate: removed config for $domain"
        log_info "Logrotate config removed for $domain"
    fi
}

# =============================================================================
# DOMAIN DIRECTORIES
# =============================================================================

# Only regular files with a single name, and directories that only root can
# modify, are expected in a logs directory. Fails and lists everything else.
check_log_entries() {
    local logs_dir="$1"
    local unsafe

    unsafe=$(find "$logs_dir" -mindepth 1 \( \
        \( ! -type f ! -type d \) \
        -o \( -type d \( ! -user 0 -o -perm /022 \) \) \
        -o \( -type f -links +1 \) \
        \)) || return 1
    [[ -z "$unsafe" ]] && return 0

    log_error "Unexpected entries in $logs_dir. Inspect and remove them before the webserver reloads:"
    local entry
    while IFS= read -r entry; do
        printf '  %q\n' "$entry" >&2
    done <<<"$unsafe"
    return 1
}

# Create the logs directory of a domain, writable by root only
prepare_logs_dir() {
    local domain="$1"
    local domain_dir="${_WEB_ROOT}/${domain}"
    local logs_dir="${domain_dir}/logs"

    require_root_controlled_path "$_WEB_ROOT" || return 1
    if ! require_root_controlled_path "$domain_dir"; then
        log_error "To repair an existing domain run: server-tools vhost harden --domain $domain"
        return 1
    fi
    if [[ -L "$logs_dir" ]]; then
        log_error "Logs directory is a symlink: $logs_dir"
        return 1
    fi

    # An existing directory keeps its group and any stricter mode
    local mode="go-w"
    if [[ ! -d "$logs_dir" ]]; then
        (umask 022 && mkdir -p "$logs_dir") || return 1
        mode="755"
    fi
    chown -h root "$logs_dir" || return 1
    chmod "$mode" "$logs_dir" || return 1
    check_log_entries "$logs_dir" || return 1
    # Log files an older version left behind
    secure_log_files "$logs_dir"
}

# Hand existing log files to root, so the webserver user can no longer change them
secure_log_files() {
    local logs_dir="$1"
    local file

    while IFS= read -r -d '' file; do
        chown -h root:adm "$file" || return 1
        chmod 640 "$file" || return 1
    done < <(find "$logs_dir" -mindepth 1 -maxdepth 1 -type f -links 1 -print0)
}

# Create a DocumentRoot. Only an empty directory that nobody but root can modify
# is initialised (welcome page, webserver ownership); anything else stays as is.
prepare_docroot() {
    local docroot="$1"
    local domain="$2"
    local no_welcome="${3:-false}"

    # Without a trailing slash a link is recognised as a link
    while [[ "$docroot" == */ && "$docroot" != "/" ]]; do
        docroot="${docroot%/}"
    done

    if [[ ! -e "$docroot" && ! -L "$docroot" ]]; then
        if ! require_root_controlled_path "$docroot"; then
            log_error "Create $docroot as the owner of its parent directory, then run this again."
            return 1
        fi
        (umask 022 && mkdir -p "$docroot") || return 1
    fi

    if [[ ! -d "$docroot" ]]; then
        log_error "DocumentRoot is not a directory: $docroot"
        return 1
    fi

    local content
    if [[ -L "$docroot" ]] || ! require_root_controlled_path "$docroot" 2>/dev/null; then
        log_info "Keeping the existing DocumentRoot unchanged: $docroot"
        return 0
    fi
    content=$(ls -A "$docroot") || return 1
    if [[ -n "$content" ]]; then
        log_info "Keeping the existing DocumentRoot unchanged: $docroot"
        return 0
    fi

    chmod 755 "$docroot" || return 1
    if [[ "$no_welcome" != "true" ]]; then
        generate_welcome_page "$domain" >"${docroot}/index.php" || return 1
        chmod 644 "${docroot}/index.php" || return 1
        chown -h www-data:www-data "${docroot}/index.php" || return 1
    fi
    # Last step: from here on the webserver user can modify the directory
    chown -h www-data:www-data "$docroot"
}

# The webserver opens its own logs as root, so only root should be able to modify
# their directory. This is only reported: other software may rely on the setting.
warn_webserver_log_dir() {
    local log_dir target
    log_dir=$(webserver_log_dir)
    # Without a trailing slash a link is recognised as a link
    while [[ "$log_dir" == */ && "$log_dir" != "/" ]]; do
        log_dir="${log_dir%/}"
    done

    [[ -d "$log_dir" ]] || return 0
    target=$(readlink -f "$log_dir") || return 0
    # Whoever controls the path to a link can redirect it. The parents are not
    # checked here: Ubuntu ships /var/log writable for a system group.
    if [[ -L "$log_dir" ]]; then
        log_warn "The webserver log directory is a symlink: $log_dir. Check who controls the path to $target"
    fi
    is_root_controlled_dir "$target" && return 0

    log_warn "Accounts other than root can modify the webserver log directory: $log_dir (now $(describe_ownership "$target"))"
    log_warn "It is left unchanged. Find out why, then restrict it (chown root <dir>; chmod go-w <dir>)."
}

# Checks that concern the server as a whole, made once per harden run. Fails if
# others can modify the web root.
check_harden_prerequisites() {
    warn_webserver_log_dir
    require_root_controlled_path "$_WEB_ROOT"
}

# For a dry run: say what happens to the logrotate config of a domain
report_logrotate_change() {
    local domain="$1"
    local config_file="${_LOGROTATE_DIR}/vhost-${domain}"

    require_replaceable_logrotate_config "$domain" || return 1
    logrotate_config_differs "$domain" || return 0

    if [[ "$ST_AUTO_BACKUP" == "true" ]]; then
        log_info "$config_file: gets rewritten from the template, the current version is saved in $ST_BACKUP_DIR"
    else
        log_warn "$config_file: gets rewritten from the template, no copy is kept (auto-backup is off)"
    fi
}

# Take the domain and logs directories of an existing domain back to root and
# rewrite its logrotate config. Groups are kept. With dry_run=true it only
# reports what would change. prerequisites_checked=true skips the server-wide
# checks the caller has already made.
harden_domain_dirs() {
    local domain="$1"
    local dry_run="${2:-false}"
    local prerequisites_checked="${3:-false}"

    validate_input "$domain" "domain" || return 1

    local domain_dir="${_WEB_ROOT}/${domain}"
    local logs_dir="${domain_dir}/logs"

    if [[ -L "$domain_dir" || ! -d "$domain_dir" ]]; then
        log_error "Domain directory does not exist or is a symlink: $domain_dir"
        return 1
    fi
    local result=0
    if [[ "$prerequisites_checked" != "true" ]] && ! check_harden_prerequisites; then
        # A dry run changes nothing, so it can still show what is to be done
        [[ "$dry_run" == "true" ]] || return 1
        result=1
    fi

    local domain_before logs_before=""
    domain_before=$(describe_ownership "$domain_dir")
    log_info "$domain_dir (now $domain_before): owner becomes root, group/other write access is removed"
    if [[ -d "$logs_dir" && ! -L "$logs_dir" ]]; then
        logs_before=$(describe_ownership "$logs_dir")
        log_info "$logs_dir (now $logs_before): same, and the log files in it become root:adm 640"
    fi

    if [[ "$dry_run" == "true" ]]; then
        report_logrotate_change "$domain" || result=1
        if [[ -L "$logs_dir" ]]; then
            log_error "Logs directory is a symlink. Inspect and remove it: $logs_dir"
            return 1
        fi
        [[ ! -d "$logs_dir" ]] || check_log_entries "$logs_dir" || result=1
        return "$result"
    fi

    if [[ "$(path_owner_uid "$domain_dir")" != "0" ]]; then
        confirm "$domain_dir belongs to another account, which loses its owner access. Continue?" || return 1
    fi

    # Before the first change, so that a failure leaves the domain as it was
    if ! require_replaceable_logrotate_config "$domain" || ! backup_logrotate_config "$domain"; then
        log_error "Nothing was changed for '$domain'"
        return 1
    fi

    audit_log "INFO" "Hardening $domain_dir (was $domain_before) and logs (was ${logs_before:-none})"

    # Parent first: afterwards nobody can swap the logs directory
    chown -h root "$domain_dir" || return 1
    chmod go-w "$domain_dir" || return 1

    if [[ -L "$logs_dir" ]]; then
        log_error "Logs directory is a symlink. Inspect and remove it: $logs_dir"
        return 1
    fi

    if [[ -d "$logs_dir" ]]; then
        chown -h root "$logs_dir" || return 1
        chmod go-w "$logs_dir" || return 1
        check_log_entries "$logs_dir" || result=1
        secure_log_files "$logs_dir" || return 1
    fi

    if [[ -f "${_LOGROTATE_DIR}/vhost-${domain}" ]]; then
        setup_logrotate "$domain" "true" || return 1
    fi

    if [[ $result -eq 0 ]]; then
        audit_log "INFO" "Hardened domain directories: $domain"
        log_info "Domain directories of '$domain' are hardened"
    fi
    return "$result"
}

# True if server-tools set up a logrotate config or a vhost for this name
is_managed_domain() {
    [[ -f "${_LOGROTATE_DIR}/vhost-${1}" ]] || _ws_dispatch vhost_exists "$1"
}

# Harden every managed domain below the web root that has a logs directory
harden_all_domains() {
    local dry_run="${1:-false}"
    local dir domain
    local found=0 failed=0

    if ! check_harden_prerequisites; then
        [[ "$dry_run" == "true" ]] || return 1
        failed=1
    fi

    for dir in "$_WEB_ROOT"/*/; do
        domain=$(basename "$dir")
        [[ -e "${_WEB_ROOT}/${domain}/logs" || -L "${_WEB_ROOT}/${domain}/logs" ]] || continue
        if ! is_managed_domain "$domain"; then
            log_info "Skipping ${_WEB_ROOT}/${domain}: no vhost managed here (use: vhost harden --domain <domain>)"
            continue
        fi
        found=1
        if ! validate_input "$domain" "domain" 2>/dev/null; then
            log_warn "Skipping directory that is not a domain name: ${_WEB_ROOT}/${domain}"
            failed=1
            continue
        fi
        harden_domain_dirs "$domain" "$dry_run" "true" || failed=1
    done

    if [[ $found -eq 0 ]]; then
        log_info "No managed domains with a logs directory found in $_WEB_ROOT"
    fi
    return "$failed"
}

# =============================================================================
# HIGH-LEVEL OPERATIONS
# =============================================================================

# Normalise a --preserve-host value to the "true"/"false" the generators expect.
# Accepts on|true|yes|1 and off|false|no|0 in any case; prints the result. The
# same rule applies to the configuration default ST_PROXY_PRESERVE_HOST.
normalize_preserve_host() {
    local value="${1:-}"
    case "${value,,}" in
        on | true | yes | 1) echo "true" ;;
        off | false | no | 0) echo "false" ;;
        *)
            log_error "Invalid --preserve-host / ST_PROXY_PRESERVE_HOST value '${value}' (use on or off)"
            return 1
            ;;
    esac
}

# Create a complete virtual host (PHP-FPM or Reverse Proxy)
create_vhost() {
    local domain="$1"
    local aliases="${2:-}"
    local php_version="${3:-$ST_DEFAULT_PHP_VERSION}"
    local custom_docroot="${4:-}"
    local no_welcome="${5:-false}"
    local vhost_type="${6:-php}"
    local backend_url="${7:-}"
    local websocket="${8:-false}"
    local preserve_host="${9:-$ST_PROXY_PRESERVE_HOST}"
    local force="${10:-false}"

    # Validate inputs
    validate_input "$domain" "domain" || return 1

    # Validate aliases
    if [[ -n "$aliases" ]]; then
        local alias
        for alias in $aliases; do
            validate_input "$alias" "domain" || return 1
        done
    fi

    # Type-specific validation
    if [[ "$vhost_type" == "proxy" ]]; then
        if [[ -z "$backend_url" ]]; then
            log_error "Backend URL is required for proxy vhosts (--backend)"
            return 1
        fi
        validate_input "$backend_url" "url" || return 1
        preserve_host=$(normalize_preserve_host "$preserve_host") || return 1
    else
        validate_input "$php_version" "php_version" || return 1

        # Check PHP-FPM socket
        if ! php_fpm_available "$php_version"; then
            log_error "PHP ${php_version} FPM is not installed or not running"
            log_info "Installed PHP versions: $(detect_php_versions)"
            return 1
        fi
    fi

    # Check for existing vhost. Only --force replaces it without a person answering.
    if _ws_dispatch vhost_exists "$domain"; then
        log_warn "Virtual host for '$domain' already exists"
        if [[ "$force" != "true" ]]; then
            if [[ "${ST_AUTO_CONFIRM:-}" == "true" ]] || ! stdin_is_terminal; then
                log_error "Not overwriting the existing configuration. Use --force to replace it."
                return 1
            fi
            confirm "Overwrite existing configuration?" || return 1
        fi
        backup_before_delete "$(_ws_dispatch vhost_config_path "$domain")" "vhost_${domain}" || return 1
    fi

    # Proxy mode: no DocumentRoot needed, only logs directory
    if [[ "$vhost_type" == "proxy" ]]; then
        log_info "Creating reverse proxy vhost for $domain..."
        echo "  Type:     reverse proxy"
        echo "  Backend:  $backend_url"
        echo "  WebSocket: $websocket"

        # Only create logs directory
        prepare_logs_dir "$domain" || return 1

        # Setup logrotate for domain logs
        setup_logrotate "$domain" || return 1

        # Write proxy vhost config
        local config
        config=$(_ws_dispatch generate_proxy_config "$domain" "$aliases" "$backend_url" "$websocket" "$preserve_host")
        safe_write_file "$(_ws_dispatch vhost_config_path "$domain")" "$config" 640 || return 1

        # Enable required webserver modules
        _ws_dispatch enable_modules_proxy "$websocket"
    else
        # Determine document root
        local docroot
        if [[ -z "$custom_docroot" ]]; then
            docroot="${_WEB_ROOT}/${domain}/html"
        else
            validate_input "$custom_docroot" "path" || return 1
            docroot="$custom_docroot"
        fi

        log_info "Creating virtual host for $domain..."
        echo "  DocumentRoot: $docroot"
        echo "  PHP version:  $php_version"

        # Create directory structure. The logs directory comes first, so that a
        # domain directory used as DocumentRoot is not empty and stays root's.
        prepare_logs_dir "$domain" || return 1
        prepare_docroot "$docroot" "$domain" "$no_welcome" || return 1

        # Setup logrotate for domain logs
        setup_logrotate "$domain" || return 1

        # Write vhost config
        local config
        config=$(_ws_dispatch generate_vhost_config "$domain" "$aliases" "$php_version" "$docroot")
        safe_write_file "$(_ws_dispatch vhost_config_path "$domain")" "$config" 640 || return 1

        # Enable required webserver modules
        _ws_dispatch enable_modules_php
    fi

    # Enable site
    _ws_dispatch enable_site "$domain" || return 1

    # Safe reload
    if ! _ws_dispatch reload; then
        log_error "Webserver reload failed - rolling back..."
        _ws_dispatch disable_site "$domain"
        return 1
    fi

    if [[ "$vhost_type" == "proxy" ]]; then
        audit_log "INFO" "Created proxy vhost: $domain -> $backend_url"
        log_info "Proxy vhost '$domain' -> '$backend_url' created successfully"
    else
        audit_log "INFO" "Created virtual host: $domain (PHP $php_version)"
        log_info "Virtual host '$domain' created successfully"
    fi
}

# Remove the site directory (${_WEB_ROOT}/<domain>, which holds the
# DocumentRoot and logs) of a domain. Deleting site data is destructive and is
# never implied by --yes: it happens only when remove_files is "true" (the
# caller's explicit --remove-files opt-in). The guard resolves the path with
# realpath and deletes it only when it is a real directory that is a direct
# child of the web root, so a symlinked or relocated domain directory cannot
# redirect the deletion elsewhere. docroot is optional and only used to warn
# when the configured DocumentRoot lives outside the removed directory.
remove_vhost_site_dir() {
    local domain="$1"
    local remove_files="$2"
    local docroot="${3:-}"
    local site_dir="${_WEB_ROOT}/${domain}"

    if [[ "$remove_files" != "true" ]]; then
        if [[ -e "$site_dir" || -L "$site_dir" ]]; then
            log_info "Site files kept: ${site_dir} (use --remove-files to delete them)"
        fi
        return 0
    fi

    if [[ ! -e "$site_dir" && ! -L "$site_dir" ]]; then
        log_info "No site directory to delete: ${site_dir}"
        return 0
    fi
    if [[ -L "$site_dir" ]]; then
        log_error "Site directory is a symlink, not deleted: ${site_dir}"
        return 1
    fi
    if [[ ! -d "$site_dir" ]]; then
        log_error "Site path is not a directory, not deleted: ${site_dir}"
        return 1
    fi

    local resolved web_root_resolved
    resolved=$(realpath "$site_dir" 2>/dev/null) || {
        log_error "Cannot resolve site directory, not deleted: ${site_dir}"
        return 1
    }
    web_root_resolved=$(realpath "$_WEB_ROOT" 2>/dev/null) || {
        log_error "Cannot resolve web root: ${_WEB_ROOT}"
        return 1
    }
    if [[ "$(dirname "$resolved")" != "$web_root_resolved" ]]; then
        log_error "Site directory is not a direct child of ${_WEB_ROOT}, not deleted: ${resolved}"
        return 1
    fi

    if [[ -n "$docroot" ]]; then
        local docroot_resolved
        docroot_resolved=$(realpath "$docroot" 2>/dev/null || echo "$docroot")
        if [[ "$docroot_resolved" != "$resolved" && "$docroot_resolved" != "$resolved/"* ]]; then
            log_warn "DocumentRoot ${docroot} is outside ${resolved} and is NOT removed."
        fi
    fi

    if ! rm -rf -- "$resolved"; then
        log_error "Failed to delete site directory completely: ${resolved} (it may be partly deleted; the archive is in ${ST_BACKUP_DIR} if auto-backup is on)"
        return 1
    fi
    log_info "Site directory deleted: ${resolved}"
    audit_log "INFO" "Deleted site directory: ${resolved}"
}

# Delete a virtual host
delete_vhost() {
    local domain="$1"
    local remove_files="${2:-false}"

    validate_input "$domain" "domain" || return 1

    if ! _ws_dispatch vhost_exists "$domain"; then
        log_error "Virtual host '$domain' does not exist"
        return 1
    fi

    # Block deletion if a domain user is assigned
    if command_exists getent; then
        local domain_user
        domain_user=$(getent passwd | awk -F: -v home="${_WEB_ROOT}/${domain}" '$6 == home && $3 >= 1000 { print $1; exit }')
        if [[ -n "$domain_user" ]]; then
            log_error "Domain '$domain' has assigned user '$domain_user'."
            log_error "Delete user first: server-tools user delete --username $domain_user"
            return 1
        fi
    fi

    local docroot
    docroot=$(_ws_dispatch get_vhost_docroot "$domain")

    echo "WARNING: Virtual host will be deleted!"
    echo "  Domain:       $domain"
    echo "  DocumentRoot: $docroot"
    if [[ "$remove_files" == "true" ]]; then
        echo "  Site files:   ${_WEB_ROOT}/${domain} (will be DELETED)"
    else
        echo "  Site files:   ${_WEB_ROOT}/${domain} (kept; pass --remove-files to delete)"
    fi

    confirm "Delete virtual host '$domain'?" || {
        echo "Aborted."
        return 1
    }

    # Back up what is about to be destroyed: the vhost config and, when the
    # site files are removed too, the site directory
    backup_before_delete "$(_ws_dispatch vhost_config_path "$domain")" "vhost_${domain}" || return 1
    if [[ "$remove_files" == "true" ]]; then
        backup_before_delete "${_WEB_ROOT}/${domain}" "site_${domain}" || return 1
    fi

    # Disable site
    _ws_dispatch disable_site "$domain"

    # SSL site disable + config removal is Apache/certbot-specific: certbot
    # --apache splits SSL into a separate "<domain>-le-ssl.conf" file with its
    # own sites-enabled symlink. Nginx SSL/certbot integration isn't wired up
    # yet (tracked as follow-up work), so there's no equivalent file on nginx.
    if [[ "${ST_WEBSERVER:-apache}" == "apache" ]]; then
        apache_disable_site "${domain}-le-ssl" 2>/dev/null || true
    fi

    # Remove config files
    rm -f "$(_ws_dispatch vhost_config_path "$domain")"
    if [[ "${ST_WEBSERVER:-apache}" == "apache" ]]; then
        rm -f "${ST_APACHE_SITES_AVAILABLE}/${domain}-le-ssl.conf"
    fi

    # Remove logrotate config
    remove_logrotate "$domain"

    # Remove the site files only on an explicit opt-in (never implied by --yes)
    # A refused or failed removal does not stop the cleanup below, but the
    # command ends with a failure so that scripts can tell
    local site_rc=0
    remove_vhost_site_dir "$domain" "$remove_files" "$docroot" || site_rc=1

    _ws_dispatch reload || log_warn "Webserver reload failed"

    audit_log "INFO" "Deleted virtual host: $domain"
    if [[ $site_rc -ne 0 ]]; then
        log_error "Virtual host '$domain' was removed, but its site files were not (completely) removed"
        return 1
    fi
    log_info "Virtual host '$domain' deleted"
}

# List virtual hosts
list_vhosts() {
    print_header "Virtual Hosts"

    # Directory layout (and filename convention: Apache uses "<domain>.conf",
    # Debian's nginx convention uses the bare "<domain>") differs enough
    # between backends that a single glob can't express both -- branch here
    # rather than inventing a new _ws_dispatch abstraction for one caller.
    if [[ "${ST_WEBSERVER:-apache}" == "nginx" ]]; then
        echo "Active sites:"
        local found=0
        for f in "${ST_NGINX_SITES_ENABLED}"/*; do
            [[ -f "$f" ]] || continue
            echo "  - $(basename "$f")"
            found=1
        done
        [[ $found -eq 0 ]] && echo "  (none)"

        echo ""
        echo "Available sites:"
        found=0
        for f in "${ST_NGINX_SITES_AVAILABLE}"/*; do
            [[ -f "$f" ]] || continue
            echo "  - $(basename "$f")"
            found=1
        done
        [[ $found -eq 0 ]] && echo "  (none)"
    else
        echo "Active sites:"
        local found=0
        for f in "${ST_APACHE_SITES_ENABLED}"/*.conf; do
            [[ -f "$f" ]] || continue
            echo "  - $(basename "$f" .conf)"
            found=1
        done
        [[ $found -eq 0 ]] && echo "  (none)"

        echo ""
        echo "Available sites:"
        found=0
        for f in "${ST_APACHE_SITES_AVAILABLE}"/*.conf; do
            [[ -f "$f" ]] || continue
            echo "  - $(basename "$f" .conf)"
            found=1
        done
        [[ $found -eq 0 ]] && echo "  (none)"
    fi
}

# =============================================================================
# AUDIT - diff a deployed vhost config against the canonical template
# =============================================================================

# Audit a single deployed vhost against the canonical template
audit_vhost() {
    local domain="$1"

    validate_input "$domain" "domain" || return 1

    if ! _ws_dispatch vhost_exists "$domain"; then
        log_error "Virtual host '$domain' does not exist"
        return 1
    fi

    # Template drift checks are Apache-directive-specific (ProxyPass, ErrorLog/CustomLog,
    # RequestHeader) -- issue #13 that motivated this predates nginx support entirely, and
    # no equivalent nginx drift has been reported. Skip cleanly on nginx rather than
    # misapplying Apache syntax checks to an nginx server block.
    if [[ "${ST_WEBSERVER:-apache}" == "nginx" ]]; then
        echo "Vhost: ${domain}"
        echo "  [SKIP]  template audit not yet implemented for nginx (see #13)"
        return 0
    fi

    local config_content
    config_content=$(cat "$(_ws_dispatch vhost_config_path "$domain")")
    apache_audit_vhost_config "$domain" "$config_content"
}

# Audit all deployed vhosts against the canonical template; prints a report and returns
# non-zero if any vhost has drifted (useful for scripting/CI, e.g. a periodic drift check)
audit_all_vhosts() {
    print_header "VHost Template Audit"

    if [[ "${ST_WEBSERVER:-apache}" == "nginx" ]]; then
        echo "(template audit not yet implemented for nginx, see #13)"
        return 0
    fi

    local drift_found=0
    local found=0
    local f domain
    for f in "${ST_APACHE_SITES_AVAILABLE}"/*.conf; do
        [[ -f "$f" ]] || continue
        [[ "$f" == *-le-ssl.conf ]] && continue
        domain=$(basename "$f" .conf)

        # Apache's own stock configs aren't managed by server-tools and aren't domains --
        # skip them rather than reporting a confusing "invalid domain" error as drift.
        case "$domain" in
            000-default | default-ssl | default) continue ;;
        esac

        found=1
        audit_vhost "$domain" || drift_found=1
        echo ""
    done

    if [[ $found -eq 0 ]]; then
        echo "(no vhosts found)"
        return 0
    fi

    if [[ $drift_found -eq 0 ]]; then
        log_info "No drift detected across audited vhosts"
    else
        log_warn "Drift detected - see [DRIFT] lines above"
    fi

    return "$drift_found"
}

# Print the certbot-generated SSL vhost file of a domain (Apache only: certbot
# --apache moves the *:443 vhost into "<domain>-le-ssl.conf"). Fails when the
# backend is not Apache or the file does not exist.
vhost_ssl_config_path() {
    local domain="$1"
    [[ "${ST_WEBSERVER:-apache}" == "apache" ]] || return 1
    local ssl_config="${ST_APACHE_SITES_AVAILABLE}/${domain}-le-ssl.conf"
    [[ -f "$ssl_config" ]] || return 1
    echo "$ssl_config"
}

# Change PHP version for an existing vhost
change_php_version() {
    local domain="$1"
    local php_version="$2"

    validate_input "$domain" "domain" || return 1
    validate_input "$php_version" "php_version" || return 1

    local config
    config=$(_ws_dispatch vhost_config_path "$domain")
    if [[ ! -f "$config" ]]; then
        log_error "Virtual host '$domain' does not exist"
        return 1
    fi

    if ! php_fpm_available "$php_version"; then
        log_error "PHP ${php_version} FPM is not installed or not running"
        return 1
    fi

    log_info "Changing PHP version for '$domain' to $php_version..."

    # certbot keeps the HTTPS vhost in a second file; it needs the same change
    local ssl_config="" ssl_backup=""
    ssl_config=$(vhost_ssl_config_path "$domain") || ssl_config=""

    # Backup to temp dir (not in webserver config dir to avoid stale .backup files)
    local config_backup
    config_backup=$(mktemp "/tmp/vhost-backup-XXXXXX")
    if ! cp "$config" "$config_backup"; then
        log_error "Failed to backup configuration"
        rm -f "$config_backup"
        return 1
    fi
    if [[ -n "$ssl_config" ]]; then
        ssl_backup=$(mktemp "/tmp/vhost-backup-XXXXXX")
        if ! cp "$ssl_config" "$ssl_backup"; then
            log_error "Failed to backup configuration"
            rm -f "$config_backup" "$ssl_backup"
            return 1
        fi
    fi

    # Replace PHP version in config (and in the SSL vhost when there is one)
    if ! _ws_dispatch change_php_version_in_config "$config" "$php_version" \
        || { [[ -n "$ssl_config" ]] && ! _ws_dispatch change_php_version_in_config "$ssl_config" "$php_version"; }; then
        log_error "Failed to update configuration"
        cp "$config_backup" "$config"
        [[ -z "$ssl_config" ]] || cp "$ssl_backup" "$ssl_config"
        rm -f "$config_backup" "$ssl_backup"
        return 1
    fi

    # Safe reload with rollback
    if ! _ws_dispatch reload; then
        log_error "Webserver reload failed - rolling back..."
        cp "$config_backup" "$config"
        [[ -z "$ssl_config" ]] || cp "$ssl_backup" "$ssl_config"
        rm -f "$config_backup" "$ssl_backup"
        _ws_dispatch reload || true
        return 1
    fi

    rm -f "$config_backup" "$ssl_backup"
    audit_log "INFO" "Changed PHP version for $domain to $php_version"
    log_info "PHP version for '$domain' changed to $php_version"
}

# Show info about a single vhost
show_vhost_info() {
    local domain="$1"

    validate_input "$domain" "domain" || return 1

    if ! _ws_dispatch vhost_exists "$domain"; then
        log_error "Virtual host '$domain' does not exist"
        return 1
    fi

    print_header "Virtual Host: $domain"

    local vtype
    vtype=$(_ws_dispatch get_vhost_type "$domain")

    echo "  Domain:       $domain"
    echo "  Type:         ${vtype:-unknown}"

    if [[ "$vtype" == "proxy" ]]; then
        local backend
        backend=$(_ws_dispatch get_vhost_backend "$domain")
        echo "  Backend:      ${backend:-unknown}"

        # Check for WebSocket support
        if _ws_dispatch websocket_enabled "$domain"; then
            echo "  WebSocket:    enabled"
        else
            echo "  WebSocket:    disabled"
        fi
    else
        local docroot php_version
        docroot=$(_ws_dispatch get_vhost_docroot "$domain")
        php_version=$(_ws_dispatch get_vhost_php_version "$domain")
        echo "  DocumentRoot: ${docroot:-unknown}"
        echo "  PHP version:  ${php_version:-unknown}"
    fi

    # Check if SSL is configured. SSL/certbot integration only exists for
    # Apache today (see lib/ssl.sh) -- be honest about that on nginx rather
    # than printing a possibly-wrong "not configured".
    if [[ "${ST_WEBSERVER:-apache}" == "apache" ]]; then
        if [[ -f "${ST_APACHE_SITES_AVAILABLE}/${domain}-le-ssl.conf" ]]; then
            echo "  SSL:          enabled"
        else
            echo "  SSL:          not configured"
        fi
    else
        echo "  SSL:          not applicable (nginx)"
    fi

    # Check if site is enabled
    if _ws_dispatch vhost_enabled "$domain"; then
        echo "  Status:       enabled"
    else
        echo "  Status:       disabled"
    fi
}

# =============================================================================
# REDIRECT MANAGEMENT
# =============================================================================

# Create a redirect vhost (high-level operation)
create_redirect() {
    local source_domain="$1"
    local target_url="$2"
    local code="${3:-301}"

    validate_input "$source_domain" "domain" || return 1
    validate_input "$target_url" "url" || return 1

    if [[ "$code" != "301" ]] && [[ "$code" != "302" ]]; then
        log_error "Invalid redirect code: $code (must be 301 or 302)"
        return 1
    fi

    # A fragment never reaches the server, and Apache would append the client's
    # query string to it, so it is rejected instead of redirecting differently
    # on the two backends.
    if [[ "$target_url" == *"#"* ]]; then
        log_error "Redirect target must not contain a fragment (#): $target_url"
        return 1
    fi

    local config_file
    config_file=$(_ws_dispatch vhost_config_path "$source_domain")
    if [[ -f "$config_file" ]]; then
        log_error "Config already exists: $config_file"
        return 1
    fi

    log_info "Creating redirect: $source_domain -> $target_url ($code)"

    local config
    config=$(_ws_dispatch generate_redirect_config "$source_domain" "$target_url" "$code")

    safe_write_file "$config_file" "$config" 644 || return 1
    if ! _ws_dispatch enable_site "$source_domain"; then
        # Without this the leftover file makes every retry stop at "Config already exists"
        rm -f "$config_file"
        return 1
    fi
    if ! _ws_dispatch reload; then
        log_error "Webserver reload failed - rolling back..."
        _ws_dispatch disable_site "$source_domain"
        rm -f "$config_file"
        _ws_dispatch reload || true
        return 1
    fi

    audit_log "INFO" "Created redirect: $source_domain -> $target_url ($code)"
    log_info "Redirect created successfully"
}

# Add www redirect to existing vhost
add_www_redirect() {
    local domain="$1"
    local direction="${2:-to_www}"

    validate_input "$domain" "domain" || return 1

    local config_file
    config_file=$(_ws_dispatch vhost_config_path "$domain")
    if [[ ! -f "$config_file" ]]; then
        log_error "VHost config not found: $config_file"
        return 1
    fi

    # Ensure the rewrite-equivalent capability is available (no-op on nginx)
    _ws_dispatch rewrite_module_ensure

    # Backup to temp dir (not in webserver config dir to avoid stale .bak files)
    local config_backup
    config_backup=$(mktemp "/tmp/vhost-backup-XXXXXX")
    cp "$config_file" "$config_backup" || {
        rm -f "$config_backup"
        return 1
    }

    # certbot keeps the HTTPS vhost in a second file; without the redirect there
    # https://<domain> would keep serving the non-canonical host
    local ssl_config="" ssl_backup=""
    ssl_config=$(vhost_ssl_config_path "$domain") || ssl_config=""
    if [[ -n "$ssl_config" ]]; then
        ssl_backup=$(mktemp "/tmp/vhost-backup-XXXXXX")
        cp "$ssl_config" "$ssl_backup" || {
            rm -f "$config_backup" "$ssl_backup"
            return 1
        }
    fi

    local snippet
    snippet=$(_ws_dispatch generate_www_redirect_snippet "$domain" "$direction")

    # Insert snippet before the config's closing tag. Function names differ
    # between backends (apache_insert_before_close vs.
    # nginx_insert_before_server_close), so branch inline rather than forcing
    # this through _ws_dispatch's shared-suffix convention.
    if [[ "${ST_WEBSERVER:-apache}" == "nginx" ]]; then
        nginx_insert_before_server_close "$config_file" "$snippet"
    else
        apache_insert_before_close "$config_file" "$snippet"
    fi || {
        log_error "Failed to insert www redirect into $config_file"
        rm -f "$config_backup" "$ssl_backup"
        return 1
    }

    if [[ -n "$ssl_config" ]]; then
        local ssl_snippet
        ssl_snippet=$(apache_generate_www_redirect_snippet "$domain" "$direction" "https")
        apache_insert_before_close "$ssl_config" "$ssl_snippet" || {
            log_error "Failed to insert www redirect into $ssl_config"
            cp "$config_backup" "$config_file"
            rm -f "$config_backup" "$ssl_backup"
            return 1
        }
    fi

    _ws_dispatch reload || {
        log_warn "Webserver reload failed, restoring backup..."
        cp "$config_backup" "$config_file"
        [[ -z "$ssl_config" ]] || cp "$ssl_backup" "$ssl_config"
        rm -f "$config_backup" "$ssl_backup"
        _ws_dispatch reload
        return 1
    }

    rm -f "$config_backup" "$ssl_backup"
    audit_log "INFO" "Added www redirect for $domain ($direction)"
    log_info "WWW redirect added for $domain"
}

# Force HTTPS redirect on existing vhost
force_https() {
    local domain="$1"

    validate_input "$domain" "domain" || return 1

    local config_file
    config_file=$(_ws_dispatch vhost_config_path "$domain")
    if [[ ! -f "$config_file" ]]; then
        log_error "VHost config not found: $config_file"
        return 1
    fi

    # Ensure the rewrite-equivalent capability is available (no-op on nginx)
    _ws_dispatch rewrite_module_ensure

    # Backup to temp dir (not in webserver config dir to avoid stale .bak files)
    local config_backup
    config_backup=$(mktemp "/tmp/vhost-backup-XXXXXX")
    cp "$config_file" "$config_backup" || {
        rm -f "$config_backup"
        return 1
    }

    local snippet
    snippet=$(_ws_dispatch generate_https_redirect_snippet "$domain")

    # See add_www_redirect for why this is an inline branch, not _ws_dispatch.
    if [[ "${ST_WEBSERVER:-apache}" == "nginx" ]]; then
        nginx_insert_before_server_close "$config_file" "$snippet"
    else
        apache_insert_before_close "$config_file" "$snippet"
    fi || {
        log_error "Failed to insert HTTPS redirect into $config_file"
        rm -f "$config_backup"
        return 1
    }

    _ws_dispatch reload || {
        log_warn "Webserver reload failed, restoring backup..."
        cp "$config_backup" "$config_file"
        rm -f "$config_backup"
        _ws_dispatch reload
        return 1
    }

    rm -f "$config_backup"
    audit_log "INFO" "Added HTTPS redirect for $domain"
    log_info "HTTPS redirect added for $domain"
}
