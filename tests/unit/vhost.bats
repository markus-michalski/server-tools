#!/usr/bin/env bats
#
# Tests for the webserver-agnostic orchestration layer in lib/vhost.sh:
# input validation, welcome page, logrotate, and high-level operation
# routing. Webserver-specific config generation/queries/mechanics are tested
# in tests/unit/webserver_apache.bats and tests/unit/webserver_nginx.bats;
# backend dispatch (_ws_dispatch) is tested in
# tests/unit/vhost_webserver_router.bats.

load ../test_helper

setup() {
    TEST_TMPDIR="$(mktemp -d)"
    export TEST_TMPDIR NO_COLOR=1
    export ST_CONFIG_FILE="${TEST_TMPDIR}/config"
    export ST_CREDENTIAL_DIR="${TEST_TMPDIR}/credentials"
    export ST_AUDIT_LOG="${TEST_TMPDIR}/audit.log"
    export ST_BACKUP_DIR="${TEST_TMPDIR}/backups"
    export ST_AUTO_BACKUP=true
    export ST_BACKUP_RETENTION_DAYS=30
    export ST_AUDIT_LOGGING=true
    export ST_PASSWORD_LENGTH=25
    export ST_PASSWORD_MIN_LENGTH=12
    export ST_DEFAULT_PHP_VERSION=8.3
    export ST_PHP_VERSIONS_TO_SCAN="7.4 8.0 8.1 8.2 8.3 8.4"
    export ST_APACHE_SERVER_ADMIN="webmaster@localhost"
    export ST_ALLOWED_DOCROOT_PATHS="/var/www:/srv/www"
    export ST_CREDENTIAL_FILE_PERMISSIONS=600
    mkdir -p "${ST_CREDENTIAL_DIR}" "${ST_BACKUP_DIR}"
    source_lib "vhost"
}

teardown() {
    [[ -d "${TEST_TMPDIR:-}" ]] && rm -rf "$TEST_TMPDIR"
}

# --- Welcome page ---

@test "generate_welcome_page produces valid PHP" {
    run generate_welcome_page "example.com"
    assert_success
    assert_output --partial "<?php"
    assert_output --partial "phpversion()"
    assert_output --partial "htmlspecialchars"
}

@test "generate_welcome_page includes HTML structure" {
    run generate_welcome_page "example.com"
    assert_success
    assert_output --partial "<!DOCTYPE html>"
    assert_output --partial "</html>"
}

# --- Input validation ---

@test "create_vhost rejects invalid domain" {
    run create_vhost "bad domain name"
    assert_failure
    assert_output --partial "Invalid domain"
}

@test "create_vhost rejects invalid PHP version" {
    run create_vhost "example.com" "" "5.6"
    assert_failure
    assert_output --partial "Invalid PHP version"
}

@test "delete_vhost rejects invalid domain" {
    run delete_vhost "bad;domain"
    assert_failure
}

@test "change_php_version rejects invalid domain" {
    run change_php_version "bad;domain" "8.3"
    assert_failure
}

@test "change_php_version rejects invalid PHP version" {
    run change_php_version "example.com" "5.6"
    assert_failure
    assert_output --partial "Invalid PHP version"
}

@test "show_vhost_info rejects invalid domain" {
    run show_vhost_info "bad;domain"
    assert_failure
}

@test "audit_vhost rejects invalid domain" {
    run audit_vhost "bad;domain"
    assert_failure
}

@test "audit_vhost fails when the vhost does not exist" {
    export ST_APACHE_SITES_AVAILABLE="${TEST_TMPDIR}/sites-available"
    mkdir -p "$ST_APACHE_SITES_AVAILABLE"
    run audit_vhost "example.com"
    assert_failure
}

@test "audit_vhost skips cleanly on nginx (template audit not yet implemented)" {
    export ST_WEBSERVER="nginx"
    export ST_NGINX_SITES_AVAILABLE="${TEST_TMPDIR}/nginx-sites-available"
    mkdir -p "$ST_NGINX_SITES_AVAILABLE"
    touch "${ST_NGINX_SITES_AVAILABLE}/example.com"
    run audit_vhost "example.com"
    assert_success
    assert_output --partial "[SKIP]"
    assert_output --partial "nginx"
}

@test "audit_all_vhosts skips cleanly on nginx (template audit not yet implemented)" {
    export ST_WEBSERVER="nginx"
    run audit_all_vhosts
    assert_success
    assert_output --partial "not yet implemented for nginx"
}

@test "audit_all_vhosts reports no vhosts found when sites-available is empty" {
    export ST_APACHE_SITES_AVAILABLE="${TEST_TMPDIR}/sites-available"
    mkdir -p "$ST_APACHE_SITES_AVAILABLE"
    run audit_all_vhosts
    assert_success
    assert_output --partial "(no vhosts found)"
}

@test "audit_all_vhosts skips Apache's own stock configs" {
    export ST_APACHE_SITES_AVAILABLE="${TEST_TMPDIR}/sites-available"
    mkdir -p "$ST_APACHE_SITES_AVAILABLE"
    printf '<VirtualHost *:80>\n</VirtualHost>\n' > "${ST_APACHE_SITES_AVAILABLE}/000-default.conf"
    printf '<VirtualHost *:443>\n</VirtualHost>\n' > "${ST_APACHE_SITES_AVAILABLE}/default-ssl.conf"
    run audit_all_vhosts
    assert_success
    assert_output --partial "(no vhosts found)"
    refute_output --partial "Vhost: 000-default"
    refute_output --partial "Vhost: default-ssl"
}

@test "audit_all_vhosts audits a real deployed vhost and reports drift" {
    export ST_APACHE_SITES_AVAILABLE="${TEST_TMPDIR}/sites-available"
    mkdir -p "$ST_APACHE_SITES_AVAILABLE"
    printf '<VirtualHost *:80>\n    ServerName example.com\n    ProxyPass / http://localhost:3000/\n</VirtualHost>\n' \
        > "${ST_APACHE_SITES_AVAILABLE}/example.com.conf"
    run audit_all_vhosts
    assert_failure
    assert_output --partial "Vhost: example.com"
    assert_output --partial "[DRIFT]"
}

# --- Redirect high-level validation ---

@test "create_redirect rejects invalid domain" {
    run create_redirect "bad;domain" "https://example.com/" 301
    assert_failure
}

@test "create_redirect rejects invalid URL" {
    run create_redirect "example.com" "not-a-url" 301
    assert_failure
    assert_output --partial "Invalid URL"
}

@test "create_redirect rejects invalid redirect code" {
    run create_redirect "example.com" "https://new.com/" 200
    assert_failure
    assert_output --partial "Invalid redirect code"
}

@test "create_redirect rejects a target with a fragment and writes nothing (#47)" {
    export ST_APACHE_SITES_AVAILABLE="${TEST_TMPDIR}/sites-available"
    mkdir -p "$ST_APACHE_SITES_AVAILABLE"
    run create_redirect "old.example.com" "https://new.example.com/page#top" 301
    assert_failure
    assert_output --partial "must not contain a fragment"
    run find "$ST_APACHE_SITES_AVAILABLE" -type f
    assert_output ""
}

@test "add_www_redirect rejects invalid domain" {
    run add_www_redirect "bad;domain"
    assert_failure
}

@test "force_https rejects invalid domain" {
    run force_https "bad;domain"
    assert_failure
}

# =============================================================================
# LOGROTATE
# =============================================================================

@test "generate_logrotate_config contains domain log path" {
    run generate_logrotate_config "example.com"
    assert_success
    assert_output --partial "/var/www/example.com/logs/*.log"
}

@test "generate_logrotate_config contains weekly rotation" {
    run generate_logrotate_config "example.com"
    assert_success
    assert_output --partial "weekly"
}

@test "generate_logrotate_config contains compress directives" {
    run generate_logrotate_config "example.com"
    assert_success
    assert_output --partial "compress"
    assert_output --partial "delaycompress"
}

@test "generate_logrotate_config contains postrotate with apache reload" {
    run generate_logrotate_config "example.com"
    assert_success
    assert_output --partial "postrotate"
    assert_output --partial "systemctl reload apache2"
}

@test "generate_logrotate_config bakes in the nginx reload command when ST_WEBSERVER=nginx" {
    # postrotate runs later, asynchronously via cron/logrotate -- $ST_WEBSERVER
    # (a live bash variable in this process) won't exist then, so the
    # backend-correct command must be baked in as static text at generation
    # time, not looked up dynamically when logrotate actually runs.
    export ST_WEBSERVER=nginx
    run generate_logrotate_config "example.com"
    assert_success
    assert_output --partial "systemctl reload nginx"
    assert_output --partial "/var/run/nginx.pid"
    refute_output --partial "apache2"
}

@test "generate_logrotate_config uses ST_LOGROTATE_ROTATE value" {
    export ST_LOGROTATE_ROTATE=10
    run generate_logrotate_config "example.com"
    assert_success
    assert_output --partial "rotate 10"
}

@test "generate_logrotate_config uses ST_LOGROTATE_DAYS for maxage" {
    export ST_LOGROTATE_DAYS=30
    run generate_logrotate_config "example.com"
    assert_success
    assert_output --partial "maxage 30"
}

@test "generate_logrotate_config creates new log files owned by root" {
    run generate_logrotate_config "example.com"
    assert_success
    assert_output --partial "create 640 root adm"
    refute_output --partial "www-data"
}

# =============================================================================
# REVERSE PROXY - high-level validation
# =============================================================================

@test "create_vhost proxy mode rejects missing backend URL" {
    run create_vhost "app.example.com" "" "" "" "false" "proxy" "" "false" "true"
    assert_failure
    assert_output --partial "Backend URL is required"
}

@test "create_vhost proxy mode rejects invalid backend URL" {
    run create_vhost "app.example.com" "" "" "" "false" "proxy" "not-a-url" "false" "true"
    assert_failure
    assert_output --partial "Invalid URL"
}

@test "create_vhost proxy mode rejects invalid domain" {
    run create_vhost "bad domain" "" "" "" "false" "proxy" "http://localhost:3000" "false" "true"
    assert_failure
    assert_output --partial "Invalid domain"
}

# =============================================================================
# ROOT FILE OPERATIONS IN DOMAIN DIRECTORIES
# =============================================================================

# Redirect all paths into the test directory and stand in for the root-only
# checks and commands, which an unprivileged test run cannot perform. A marker
# file named .untrusted makes a directory count as modifiable by others.
setup_web_root() {
    _WEB_ROOT="${TEST_TMPDIR}/www"
    _LOGROTATE_DIR="${TEST_TMPDIR}/logrotate.d"
    export ST_APACHE_SITES_AVAILABLE="${TEST_TMPDIR}/sites-available"
    export ST_APACHE_LOG_DIR="${TEST_TMPDIR}/apache-logs"
    export ST_NGINX_LOG_DIR="${TEST_TMPDIR}/nginx-logs"
    export ST_WEBSERVER=apache
    mkdir -p "$_WEB_ROOT" "$_LOGROTATE_DIR" "$ST_APACHE_SITES_AVAILABLE"
    is_root_controlled_dir() {
        [[ -d "$1" && ! -L "$1" && ! -e "$1/.untrusted" ]]
    }
    path_owner_uid() { echo 0; }
    chown() { echo "chown $*" >>"${TEST_TMPDIR}/chown.log"; }
}

stub_webserver() {
    apache_enable_modules_proxy() { :; }
    apache_enable_modules_php() { :; }
    apache_enable_site() { echo "enable $1" >>"${TEST_TMPDIR}/webserver.log"; }
    apache_reload() { :; }
    php_fpm_available() { return 0; }
}

create_php_vhost() {
    local docroot="${1:-}" no_welcome="${2:-false}"
    create_vhost "site.example.com" "" "8.3" "$docroot" "$no_welcome" "php" "" "false" "true" "true"
}

# Creates a file with two names, or skips where that is not supported
make_hard_link() {
    touch "$1"
    ln "$1" "$2" 2>/dev/null || skip "no hard link support"
    [[ "$(stat -c %h "$1")" == "2" ]] || skip "no hard link support"
}

# Skips unless chmod has an effect on this file system
require_chmod_support() {
    local probe="${TEST_TMPDIR}/probe"
    touch "$probe"
    chmod 600 "$probe"
    [[ "$(stat -c %a "$probe")" == "600" ]] || skip "filesystem ignores chmod"
}

create_proxy_vhost() {
    local force="${1:-false}"
    create_vhost "app.example.com" "" "" "" "false" "proxy" "http://localhost:3000" "false" "true" "$force"
}

# --- logs directory ---

@test "prepare_logs_dir creates a logs directory owned by root" {
    setup_web_root
    run prepare_logs_dir "example.com"
    assert_success
    assert_dir_exists "${_WEB_ROOT}/example.com/logs"
    run cat "${TEST_TMPDIR}/chown.log"
    assert_output "chown -h root ${_WEB_ROOT}/example.com/logs"
}

@test "prepare_logs_dir creates traversable directories under a strict umask" {
    setup_web_root
    require_chmod_support
    umask 077
    run prepare_logs_dir "example.com"
    assert_success
    run stat -c %a "${_WEB_ROOT}/example.com" "${_WEB_ROOT}/example.com/logs"
    assert_line --index 0 "755"
    assert_line --index 1 "755"
}

@test "prepare_logs_dir keeps a stricter mode of an existing logs directory" {
    setup_web_root
    require_chmod_support
    mkdir -p "${_WEB_ROOT}/example.com/logs"
    chmod 770 "${_WEB_ROOT}/example.com/logs"
    run prepare_logs_dir "example.com"
    assert_success
    run stat -c %a "${_WEB_ROOT}/example.com/logs"
    assert_output "750"
}

@test "prepare_logs_dir fails when the owner cannot be changed" {
    setup_web_root
    chown() { return 1; }
    run prepare_logs_dir "example.com"
    assert_failure
}

@test "check_log_entries rejects a subdirectory others can modify" {
    setup_web_root
    [[ "$EUID" -ne 0 ]] || skip "needs an unprivileged test run"
    mkdir -p "${_WEB_ROOT}/example.com/logs/app"
    run check_log_entries "${_WEB_ROOT}/example.com/logs"
    assert_failure
    assert_output --partial "app"
}

@test "check_log_entries also looks inside subdirectories" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com/logs/app"
    make_hard_link "${TEST_TMPDIR}/other" "${_WEB_ROOT}/example.com/logs/app/nested.log"
    run check_log_entries "${_WEB_ROOT}/example.com/logs"
    assert_failure
    assert_output --partial "nested.log"
}

@test "harden_domain_dirs does not change a log file with a second name" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com/logs"
    make_hard_link "${TEST_TMPDIR}/other" "${_WEB_ROOT}/example.com/logs/access.log"
    run harden_domain_dirs "example.com"
    assert_failure
    run grep -F "access.log" "${TEST_TMPDIR}/chown.log"
    assert_failure
}

@test "harden_domain_dirs reports unexpected log entries in a dry run" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com/logs"
    make_hard_link "${TEST_TMPDIR}/other" "${_WEB_ROOT}/example.com/logs/access.log"
    run harden_domain_dirs "example.com" "true"
    assert_failure
    assert_output --partial "access.log"
    assert_not_exists "${TEST_TMPDIR}/chown.log"
}

@test "harden_domain_dirs records the previous ownership in the audit log" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com/logs"
    describe_ownership() { echo "deploy:www-data 750"; }
    run harden_domain_dirs "example.com"
    assert_success
    assert_file_contains "$ST_AUDIT_LOG" "was deploy:www-data 750"
}

@test "create_vhost hands log files of an older version to root" {
    setup_web_root
    stub_webserver
    mkdir -p "${_WEB_ROOT}/site.example.com/logs"
    touch "${_WEB_ROOT}/site.example.com/logs/access.log"
    run create_php_vhost
    assert_success
    assert_file_contains "${TEST_TMPDIR}/chown.log" "chown -h root:adm ${_WEB_ROOT}/site.example.com/logs/access.log"
}

@test "create_vhost keeps the old config when its backup fails" {
    setup_web_root
    stub_webserver
    echo "custom config" >"${ST_APACHE_SITES_AVAILABLE}/app.example.com.conf"
    backup_before_delete() { return 1; }
    run create_proxy_vhost "true"
    assert_failure
    run cat "${ST_APACHE_SITES_AVAILABLE}/app.example.com.conf"
    assert_output "custom config"
}

@test "create_vhost proxy mode stops when the logrotate config cannot be written" {
    setup_web_root
    stub_webserver
    # Only the logrotate write fails; the vhost config could be written
    safe_write_file() { [[ "$1" != "${_LOGROTATE_DIR}/"* ]]; }
    run create_proxy_vhost
    assert_failure
    assert_not_exists "${TEST_TMPDIR}/webserver.log"
}

@test "create_vhost proxy mode stops when the vhost config cannot be written" {
    setup_web_root
    stub_webserver
    safe_write_file() { [[ "$1" == "${_LOGROTATE_DIR}/"* ]]; }
    run create_proxy_vhost
    assert_failure
    assert_not_exists "${TEST_TMPDIR}/webserver.log"
}

# --- --preserve-host values (#37) ---

# Captures the vhost config that create_vhost writes (not the logrotate file)
capture_vhost_config() {
    safe_write_file() {
        [[ "$1" == "${_LOGROTATE_DIR}/"* ]] && return 0
        printf '%s\n' "$2" >"${TEST_TMPDIR}/vhost.conf"
    }
}

@test "normalize_preserve_host maps on/true/yes/1 to true and off/false/no/0 to false (#37)" {
    local v
    for v in on ON true True yes 1; do
        run normalize_preserve_host "$v"
        assert_success
        assert_output "true"
    done
    for v in off OFF false False no 0; do
        run normalize_preserve_host "$v"
        assert_success
        assert_output "false"
    done
}

@test "normalize_preserve_host rejects unknown values (#37)" {
    run normalize_preserve_host "maybe"
    assert_failure
    assert_output --partial "Invalid --preserve-host"
    run normalize_preserve_host ""
    assert_failure
}

@test "create_vhost proxy mode honours --preserve-host off on Apache (#37)" {
    setup_web_root
    stub_webserver
    capture_vhost_config
    ST_WEBSERVER=apache
    run create_vhost "app.example.com" "" "" "" "false" "proxy" "http://localhost:3000" "false" "off" "true"
    assert_success
    assert_file_contains "${TEST_TMPDIR}/vhost.conf" "ProxyPreserveHost Off"
}

@test "create_vhost proxy mode keeps ProxyPreserveHost On for --preserve-host on (#37)" {
    setup_web_root
    stub_webserver
    capture_vhost_config
    ST_WEBSERVER=apache
    run create_vhost "app.example.com" "" "" "" "false" "proxy" "http://localhost:3000" "false" "on" "true"
    assert_success
    assert_file_contains "${TEST_TMPDIR}/vhost.conf" "ProxyPreserveHost On"
}

@test "create_vhost proxy mode honours --preserve-host off on nginx (#37)" {
    setup_web_root
    stub_webserver
    nginx_enable_site() { :; }
    nginx_enable_modules_proxy() { :; }
    nginx_reload() { :; }
    capture_vhost_config
    ST_WEBSERVER=nginx
    run create_vhost "app.example.com" "" "" "" "false" "proxy" "http://localhost:3000" "false" "off" "true"
    assert_success
    run grep -c "proxy_set_header Host" "${TEST_TMPDIR}/vhost.conf"
    assert_output "0"
}

@test "create_vhost proxy mode rejects an unknown --preserve-host value before writing anything (#37)" {
    setup_web_root
    stub_webserver
    capture_vhost_config
    run create_vhost "app.example.com" "" "" "" "false" "proxy" "http://localhost:3000" "false" "maybe" "true"
    assert_failure
    assert_output --partial "Invalid --preserve-host"
    assert_not_exists "${TEST_TMPDIR}/vhost.conf"
    assert_not_exists "${TEST_TMPDIR}/webserver.log"
}

# --- SSL vhost file next to <domain>.conf (#38) ---

# Writes <domain>.conf and the certbot-generated <domain>-le-ssl.conf
write_apache_pair() {
    local domain="$1" version="${2:-8.1}"
    local sock="proxy:unix:/run/php/php${version}-fpm.sock|fcgi://localhost"
    {
        echo "<VirtualHost *:80>"
        echo "    ServerName ${domain}"
        echo "    SetHandler \"${sock}\""
        echo "</VirtualHost>"
    } >"${ST_APACHE_SITES_AVAILABLE}/${domain}.conf"
    {
        echo "<VirtualHost *:443>"
        echo "    ServerName ${domain}"
        echo "    SetHandler \"${sock}\""
        echo "</VirtualHost>"
    } >"${ST_APACHE_SITES_AVAILABLE}/${domain}-le-ssl.conf"
}

stub_apache_reload_ok() {
    php_fpm_available() { return 0; }
    apache_rewrite_module_ensure() { :; }
    apache_reload() { return 0; }
}

@test "change_php_version updates the certbot SSL vhost too (#38)" {
    setup_web_root
    stub_apache_reload_ok
    write_apache_pair "example.com" 8.1
    run change_php_version "example.com" "8.3"
    assert_success
    assert_file_contains "${ST_APACHE_SITES_AVAILABLE}/example.com.conf" "php8.3-fpm.sock"
    assert_file_contains "${ST_APACHE_SITES_AVAILABLE}/example.com-le-ssl.conf" "php8.3-fpm.sock"
}

@test "change_php_version restores both vhost files when the reload fails (#38)" {
    setup_web_root
    stub_apache_reload_ok
    apache_reload() { return 1; }
    write_apache_pair "example.com" 8.1
    run change_php_version "example.com" "8.3"
    assert_failure
    assert_file_contains "${ST_APACHE_SITES_AVAILABLE}/example.com.conf" "php8.1-fpm.sock"
    assert_file_contains "${ST_APACHE_SITES_AVAILABLE}/example.com-le-ssl.conf" "php8.1-fpm.sock"
}

@test "change_php_version still works when no SSL vhost exists (#38)" {
    setup_web_root
    stub_apache_reload_ok
    write_apache_pair "example.com" 8.1
    rm "${ST_APACHE_SITES_AVAILABLE}/example.com-le-ssl.conf"
    run change_php_version "example.com" "8.3"
    assert_success
    assert_file_contains "${ST_APACHE_SITES_AVAILABLE}/example.com.conf" "php8.3-fpm.sock"
    assert_not_exists "${ST_APACHE_SITES_AVAILABLE}/example.com-le-ssl.conf"
}

@test "change_php_version ignores a stray -le-ssl.conf under nginx (#38)" {
    setup_web_root
    ST_WEBSERVER=nginx
    export ST_NGINX_SITES_AVAILABLE="${TEST_TMPDIR}/nginx-sites"
    mkdir -p "$ST_NGINX_SITES_AVAILABLE"
    printf 'server {\n    fastcgi_pass unix:/run/php/php8.1-fpm.sock;\n}\n' >"${ST_NGINX_SITES_AVAILABLE}/example.com"
    echo "php8.1-fpm.sock" >"${ST_APACHE_SITES_AVAILABLE}/example.com-le-ssl.conf"
    php_fpm_available() { return 0; }
    nginx_reload() { return 0; }
    run change_php_version "example.com" "8.3"
    assert_success
    assert_file_contains "${ST_APACHE_SITES_AVAILABLE}/example.com-le-ssl.conf" "php8.1-fpm.sock"
}

@test "add_www_redirect adds the redirect to the SSL vhost with an https target (#38)" {
    setup_web_root
    stub_apache_reload_ok
    write_apache_pair "example.com"
    run add_www_redirect "example.com" "to_www"
    assert_success
    assert_file_contains "${ST_APACHE_SITES_AVAILABLE}/example.com.conf" "http://www.example.com"
    assert_file_contains "${ST_APACHE_SITES_AVAILABLE}/example.com-le-ssl.conf" "https://www.example.com"
    run grep -c "http://www" "${ST_APACHE_SITES_AVAILABLE}/example.com-le-ssl.conf"
    assert_output "0"
}

@test "add_www_redirect restores both vhost files when the reload fails (#38)" {
    setup_web_root
    stub_apache_reload_ok
    apache_reload() { return 1; }
    write_apache_pair "example.com"
    run add_www_redirect "example.com" "to_www"
    assert_failure
    run grep -c "Redirect non-www" "${ST_APACHE_SITES_AVAILABLE}/example.com.conf"
    assert_output "0"
    run grep -c "Redirect non-www" "${ST_APACHE_SITES_AVAILABLE}/example.com-le-ssl.conf"
    assert_output "0"
}

# --- create_redirect rolls back when the reload fails (#48) ---

@test "create_redirect disables the site and removes the config when the reload fails (#48)" {
    setup_web_root
    apache_enable_site() { echo "enable $1" >>"${TEST_TMPDIR}/webserver.log"; }
    apache_disable_site() { echo "disable $1" >>"${TEST_TMPDIR}/webserver.log"; }
    apache_reload() { echo "reload" >>"${TEST_TMPDIR}/webserver.log"; return 1; }
    run create_redirect "old.example.com" "https://new.example.com/" 301
    assert_failure
    assert_not_exists "${ST_APACHE_SITES_AVAILABLE}/old.example.com.conf"
    run cat "${TEST_TMPDIR}/webserver.log"
    assert_line "enable old.example.com"
    assert_line "disable old.example.com"
    # the failed reload, then a second one that brings the webserver back
    run grep -c '^reload$' "${TEST_TMPDIR}/webserver.log"
    assert_output "2"
}

@test "create_redirect keeps the config and the enabled site when the reload succeeds (#48)" {
    setup_web_root
    apache_enable_site() { echo "enable $1" >>"${TEST_TMPDIR}/webserver.log"; }
    apache_disable_site() { echo "disable $1" >>"${TEST_TMPDIR}/webserver.log"; }
    apache_reload() { return 0; }
    run create_redirect "old.example.com" "https://new.example.com/" 301
    assert_success
    assert_output --partial "Creating redirect: old.example.com -> https://new.example.com/ (301)"
    assert_exists "${ST_APACHE_SITES_AVAILABLE}/old.example.com.conf"
    run cat "${TEST_TMPDIR}/webserver.log"
    refute_output --partial "disable"
}

# --- review round 1: failure branches and the configured default (#37, #38, #48) ---

@test "create_vhost proxy mode takes the preserve-host default from ST_PROXY_PRESERVE_HOST, also yes/no (#37)" {
    setup_web_root
    stub_webserver
    capture_vhost_config
    ST_WEBSERVER=apache
    ST_PROXY_PRESERVE_HOST=no
    run create_vhost "app.example.com" "" "" "" "false" "proxy" "http://localhost:3000" "false" "" "true"
    assert_success
    assert_file_contains "${TEST_TMPDIR}/vhost.conf" "ProxyPreserveHost Off"
    ST_PROXY_PRESERVE_HOST=yes
    run create_vhost "app.example.com" "" "" "" "false" "proxy" "http://localhost:3000" "false" "" "true"
    assert_success
    assert_file_contains "${TEST_TMPDIR}/vhost.conf" "ProxyPreserveHost On"
}

@test "create_vhost proxy mode names the config variable when the default is not a valid value (#37)" {
    setup_web_root
    stub_webserver
    capture_vhost_config
    ST_PROXY_PRESERVE_HOST=sometimes
    run create_vhost "app.example.com" "" "" "" "false" "proxy" "http://localhost:3000" "false" "" "true"
    assert_failure
    assert_output --partial "ST_PROXY_PRESERVE_HOST"
}

@test "add_www_redirect restores the port 80 vhost when the SSL vhost cannot be changed (#38)" {
    setup_web_root
    stub_apache_reload_ok
    write_apache_pair "example.com"
    eval "_real_insert() $(declare -f apache_insert_before_close | tail -n +2)"
    apache_insert_before_close() {
        [[ "$1" == *-le-ssl.conf ]] && return 1
        _real_insert "$@"
    }
    run add_www_redirect "example.com" "to_www"
    assert_failure
    run grep -c "Redirect non-www" "${ST_APACHE_SITES_AVAILABLE}/example.com.conf"
    assert_output "0"
    run grep -c "Redirect non-www" "${ST_APACHE_SITES_AVAILABLE}/example.com-le-ssl.conf"
    assert_output "0"
}

@test "change_php_version restores both vhost files when the SSL vhost cannot be changed (#38)" {
    setup_web_root
    stub_apache_reload_ok
    write_apache_pair "example.com" 8.1
    apache_change_php_version_in_config() {
        [[ "$1" == *-le-ssl.conf ]] && return 1
        sed -i "s|php8.1-fpm|php${2}-fpm|" "$1"
    }
    run change_php_version "example.com" "8.3"
    assert_failure
    assert_file_contains "${ST_APACHE_SITES_AVAILABLE}/example.com.conf" "php8.1-fpm.sock"
    assert_file_contains "${ST_APACHE_SITES_AVAILABLE}/example.com-le-ssl.conf" "php8.1-fpm.sock"
}

@test "create_redirect removes the config when the site cannot be enabled, so a retry works (#48)" {
    setup_web_root
    apache_enable_site() { return 1; }
    apache_reload() { return 0; }
    run create_redirect "old.example.com" "https://new.example.com/" 301
    assert_failure
    assert_not_exists "${ST_APACHE_SITES_AVAILABLE}/old.example.com.conf"
    apache_enable_site() { return 0; }
    run create_redirect "old.example.com" "https://new.example.com/" 301
    assert_success
    assert_exists "${ST_APACHE_SITES_AVAILABLE}/old.example.com.conf"
}

@test "create_redirect rolls back under nginx when the reload fails (#48)" {
    setup_web_root
    ST_WEBSERVER=nginx
    export ST_NGINX_SITES_AVAILABLE="${TEST_TMPDIR}/nginx-sites"
    mkdir -p "$ST_NGINX_SITES_AVAILABLE"
    nginx_enable_site() { echo "enable $1" >>"${TEST_TMPDIR}/webserver.log"; }
    nginx_disable_site() { echo "disable $1" >>"${TEST_TMPDIR}/webserver.log"; }
    nginx_reload() { echo "reload" >>"${TEST_TMPDIR}/webserver.log"; return 1; }
    run create_redirect "old.example.com" "https://new.example.com/" 301
    assert_failure
    assert_not_exists "${ST_NGINX_SITES_AVAILABLE}/old.example.com"
    run cat "${TEST_TMPDIR}/webserver.log"
    assert_line "disable old.example.com"
    run grep -c '^reload$' "${TEST_TMPDIR}/webserver.log"
    assert_output "2"
}

@test "check_log_entries rejects a file with more than one name" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com/logs"
    touch "${TEST_TMPDIR}/other"
    ln "${TEST_TMPDIR}/other" "${_WEB_ROOT}/example.com/logs/access.log" || skip "no hard link support"
    [[ "$(stat -c %h "${TEST_TMPDIR}/other")" == "2" ]] || skip "no hard link support"
    run check_log_entries "${_WEB_ROOT}/example.com/logs"
    assert_failure
    assert_output --partial "access.log"
}

@test "prepare_logs_dir refuses a domain directory others can modify" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com"
    touch "${_WEB_ROOT}/example.com/.untrusted"
    run prepare_logs_dir "example.com"
    assert_failure
    assert_output --partial "vhost harden --domain example.com"
    assert_not_exists "${_WEB_ROOT}/example.com/logs"
}

@test "prepare_logs_dir refuses a symlinked logs directory" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com" "${TEST_TMPDIR}/elsewhere"
    ln -s "${TEST_TMPDIR}/elsewhere" "${_WEB_ROOT}/example.com/logs"
    [[ -L "${_WEB_ROOT}/example.com/logs" ]] || skip "filesystem has no symlink support"
    run prepare_logs_dir "example.com"
    assert_failure
    assert_output --partial "symlink"
    assert_not_exists "${TEST_TMPDIR}/chown.log"
}

@test "prepare_logs_dir reports links planted inside the logs directory" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com/logs"
    touch "${TEST_TMPDIR}/target"
    ln -s "${TEST_TMPDIR}/target" "${_WEB_ROOT}/example.com/logs/access.log"
    [[ -L "${_WEB_ROOT}/example.com/logs/access.log" ]] || skip "filesystem has no symlink support"
    run prepare_logs_dir "example.com"
    assert_failure
    assert_output --partial "access.log"
}

# --- document root ---

@test "prepare_docroot initialises a new directory with a welcome page" {
    setup_web_root
    run prepare_docroot "${_WEB_ROOT}/example.com/html" "example.com"
    assert_success
    assert_file_contains "${_WEB_ROOT}/example.com/html/index.php" "phpversion"
    run cat "${TEST_TMPDIR}/chown.log"
    assert_output --partial "chown -h www-data:www-data ${_WEB_ROOT}/example.com/html"
}

@test "prepare_docroot skips the welcome page on request" {
    setup_web_root
    run prepare_docroot "${_WEB_ROOT}/example.com/html" "example.com" "true"
    assert_success
    assert_dir_exists "${_WEB_ROOT}/example.com/html"
    assert_not_exists "${_WEB_ROOT}/example.com/html/index.php"
}

@test "prepare_docroot never overwrites an existing index.php" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com/html"
    echo "my application" >"${_WEB_ROOT}/example.com/html/index.php"
    run prepare_docroot "${_WEB_ROOT}/example.com/html" "example.com"
    assert_success
    assert_not_exists "${TEST_TMPDIR}/chown.log"
    run cat "${_WEB_ROOT}/example.com/html/index.php"
    assert_output "my application"
}

@test "prepare_docroot leaves a directory with other content untouched" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com/html"
    touch "${_WEB_ROOT}/example.com/html/app.html"
    run prepare_docroot "${_WEB_ROOT}/example.com/html" "example.com"
    assert_success
    assert_not_exists "${_WEB_ROOT}/example.com/html/index.php"
    assert_not_exists "${TEST_TMPDIR}/chown.log"
}

@test "prepare_docroot does not write into an existing directory others control" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com/html"
    is_root_controlled_dir() { [[ "$1" != */html ]]; }
    run prepare_docroot "${_WEB_ROOT}/example.com/html" "example.com"
    assert_success
    assert_not_exists "${_WEB_ROOT}/example.com/html/index.php"
    assert_not_exists "${TEST_TMPDIR}/chown.log"
}

@test "prepare_docroot refuses to create a directory below one others control" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com/html"
    touch "${_WEB_ROOT}/example.com/html/.untrusted"
    run prepare_docroot "${_WEB_ROOT}/example.com/html/public" "example.com"
    assert_failure
    assert_not_exists "${_WEB_ROOT}/example.com/html/public"
}

@test "prepare_docroot fails when the path is a regular file" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com"
    touch "${_WEB_ROOT}/example.com/html"
    run prepare_docroot "${_WEB_ROOT}/example.com/html" "example.com"
    assert_failure
}

@test "prepare_docroot treats a directory with only dotfiles as in use" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com/html"
    touch "${_WEB_ROOT}/example.com/html/.htaccess"
    run prepare_docroot "${_WEB_ROOT}/example.com/html" "example.com"
    assert_success
    assert_not_exists "${_WEB_ROOT}/example.com/html/index.php"
    assert_not_exists "${TEST_TMPDIR}/chown.log"
}

@test "prepare_docroot initialises an existing empty directory only root can modify" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com/html"
    run prepare_docroot "${_WEB_ROOT}/example.com/html" "example.com"
    assert_success
    assert_file_exists "${_WEB_ROOT}/example.com/html/index.php"
}

@test "prepare_docroot leaves a symlinked DocumentRoot alone, also with a trailing slash" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com" "${TEST_TMPDIR}/release"
    ln -s "${TEST_TMPDIR}/release" "${_WEB_ROOT}/example.com/html"
    [[ -L "${_WEB_ROOT}/example.com/html" ]] || skip "filesystem has no symlink support"
    run prepare_docroot "${_WEB_ROOT}/example.com/html/" "example.com"
    assert_success
    assert_not_exists "${TEST_TMPDIR}/release/index.php"
    assert_not_exists "${TEST_TMPDIR}/chown.log"
}

@test "prepare_docroot fails for a dangling symlink and creates nothing" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com" "${TEST_TMPDIR}/gone"
    ln -s "${TEST_TMPDIR}/gone" "${_WEB_ROOT}/example.com/html"
    [[ -L "${_WEB_ROOT}/example.com/html" ]] || skip "filesystem has no symlink support"
    rmdir "${TEST_TMPDIR}/gone"
    run prepare_docroot "${_WEB_ROOT}/example.com/html" "example.com"
    assert_failure
    assert_not_exists "${TEST_TMPDIR}/gone"
}

@test "prepare_docroot sets 755 and 644 under a strict umask" {
    setup_web_root
    require_chmod_support
    umask 077
    run prepare_docroot "${_WEB_ROOT}/example.com/html" "example.com"
    assert_success
    run stat -c %a "${_WEB_ROOT}/example.com/html" "${_WEB_ROOT}/example.com/html/index.php"
    assert_line --index 0 "755"
    assert_line --index 1 "644"
}

@test "prepare_docroot fails when the owner cannot be changed" {
    setup_web_root
    chown() { return 1; }
    run prepare_docroot "${_WEB_ROOT}/example.com/html" "example.com"
    assert_failure
}

# --- PHP vhost creation ---

@test "create_vhost sets up logs, DocumentRoot and welcome page for a new PHP domain" {
    setup_web_root
    stub_webserver
    run create_php_vhost
    assert_success
    assert_dir_exists "${_WEB_ROOT}/site.example.com/logs"
    assert_file_exists "${_WEB_ROOT}/site.example.com/html/index.php"
    assert_file_contains "${ST_APACHE_SITES_AVAILABLE}/site.example.com.conf" "${_WEB_ROOT}/site.example.com/html"
    assert_file_exists "${_LOGROTATE_DIR}/vhost-site.example.com"
}

@test "create_vhost passes --no-welcome on to the DocumentRoot setup" {
    setup_web_root
    stub_webserver
    run create_php_vhost "" "true"
    assert_success
    assert_not_exists "${_WEB_ROOT}/site.example.com/html/index.php"
}

@test "create_vhost with --force keeps an existing index.php" {
    setup_web_root
    stub_webserver
    mkdir -p "${_WEB_ROOT}/site.example.com/html"
    echo "my application" >"${_WEB_ROOT}/site.example.com/html/index.php"
    echo "old" >"${ST_APACHE_SITES_AVAILABLE}/site.example.com.conf"
    run create_php_vhost
    assert_success
    run cat "${_WEB_ROOT}/site.example.com/html/index.php"
    assert_output "my application"
}

@test "create_vhost never hands the domain directory to the webserver user" {
    setup_web_root
    stub_webserver
    export ST_ALLOWED_DOCROOT_PATHS="$_WEB_ROOT"
    run create_php_vhost "${_WEB_ROOT}/site.example.com"
    assert_success
    run grep -F "www-data" "${TEST_TMPDIR}/chown.log"
    assert_failure
}

@test "create_vhost writes no config when the DocumentRoot is refused" {
    setup_web_root
    stub_webserver
    prepare_docroot() { return 1; }
    run create_php_vhost
    assert_failure
    assert_not_exists "${ST_APACHE_SITES_AVAILABLE}/site.example.com.conf"
    assert_not_exists "${_LOGROTATE_DIR}/vhost-site.example.com"
    assert_not_exists "${TEST_TMPDIR}/webserver.log"
}

@test "create_vhost stops when the logrotate config cannot be written" {
    setup_web_root
    stub_webserver
    # Only the logrotate write fails; the vhost config could be written
    safe_write_file() { [[ "$1" != "${_LOGROTATE_DIR}/"* ]]; }
    run create_php_vhost
    assert_failure
    assert_not_exists "${TEST_TMPDIR}/webserver.log"
}

@test "create_vhost stops when the vhost config cannot be written" {
    setup_web_root
    stub_webserver
    safe_write_file() { [[ "$1" == "${_LOGROTATE_DIR}/"* ]]; }
    run create_php_vhost
    assert_failure
    assert_not_exists "${TEST_TMPDIR}/webserver.log"
}

# --- overwriting an existing vhost ---

@test "create_vhost does not overwrite an existing vhost with --yes alone" {
    setup_web_root
    stub_webserver
    export ST_AUTO_CONFIRM=true
    echo "custom config" >"${ST_APACHE_SITES_AVAILABLE}/app.example.com.conf"
    run create_proxy_vhost
    assert_failure
    assert_output --partial "--force"
    run cat "${ST_APACHE_SITES_AVAILABLE}/app.example.com.conf"
    assert_output "custom config"
}

@test "create_vhost overwrites an existing vhost with force" {
    setup_web_root
    stub_webserver
    export ST_AUTO_CONFIRM=true
    echo "custom config" >"${ST_APACHE_SITES_AVAILABLE}/app.example.com.conf"
    run create_proxy_vhost "true"
    assert_success
    assert_file_contains "${ST_APACHE_SITES_AVAILABLE}/app.example.com.conf" "ProxyPass"
}

@test "create_vhost keeps an existing vhost when the prompt is declined" {
    setup_web_root
    stub_webserver
    stdin_is_terminal() { return 0; }
    echo "custom config" >"${ST_APACHE_SITES_AVAILABLE}/app.example.com.conf"
    run create_proxy_vhost <<<"n"
    assert_failure
    run cat "${ST_APACHE_SITES_AVAILABLE}/app.example.com.conf"
    assert_output "custom config"
}

@test "create_vhost replaces an existing vhost when a person confirms" {
    setup_web_root
    stub_webserver
    stdin_is_terminal() { return 0; }
    echo "custom config" >"${ST_APACHE_SITES_AVAILABLE}/app.example.com.conf"
    run create_proxy_vhost <<<"y"
    assert_success
    assert_file_contains "${ST_APACHE_SITES_AVAILABLE}/app.example.com.conf" "ProxyPass"
}

@test "create_vhost does not take a piped answer as confirmation" {
    setup_web_root
    stub_webserver
    echo "custom config" >"${ST_APACHE_SITES_AVAILABLE}/app.example.com.conf"
    run create_proxy_vhost <<<"y"
    assert_failure
    assert_output --partial "--force"
}

@test "create_vhost with force needs no answer and backs up the old config" {
    setup_web_root
    stub_webserver
    echo "custom config" >"${ST_APACHE_SITES_AVAILABLE}/app.example.com.conf"
    run create_proxy_vhost "true" </dev/null
    assert_success
    run bash -c "ls '${ST_BACKUP_DIR}' | grep -c vhost_app.example.com"
    assert_output "1"
}

@test "create_vhost writes nothing when the domain directory is not safe" {
    setup_web_root
    stub_webserver
    mkdir -p "${_WEB_ROOT}/app.example.com"
    touch "${_WEB_ROOT}/app.example.com/.untrusted"
    # "run" disables errexit, like the interactive menu does
    run create_proxy_vhost
    assert_failure
    assert_not_exists "${ST_APACHE_SITES_AVAILABLE}/app.example.com.conf"
    assert_not_exists "${_LOGROTATE_DIR}/vhost-app.example.com"
}

# --- hardening existing domains ---

@test "harden_domain_dirs takes domain and logs directory back to root and rewrites logrotate" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com/logs"
    echo "create 640 www-data www-data" >"${_LOGROTATE_DIR}/vhost-example.com"
    run harden_domain_dirs "example.com"
    assert_success
    run cat "${TEST_TMPDIR}/chown.log"
    assert_line --index 0 "chown -h root ${_WEB_ROOT}/example.com"
    assert_line --index 1 "chown -h root ${_WEB_ROOT}/example.com/logs"
    run cat "${_LOGROTATE_DIR}/vhost-example.com"
    assert_output --partial "create 640 root adm"
}

@test "harden_domain_dirs hands existing log files to root" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com/logs"
    touch "${_WEB_ROOT}/example.com/logs/access.log"
    run harden_domain_dirs "example.com"
    assert_success
    assert_file_contains "${TEST_TMPDIR}/chown.log" "chown -h root:adm ${_WEB_ROOT}/example.com/logs/access.log"
}

@test "harden_domain_dirs removes group and other write access but keeps traversal" {
    setup_web_root
    require_chmod_support
    mkdir -p "${_WEB_ROOT}/example.com/logs"
    touch "${_WEB_ROOT}/example.com/logs/error.log"
    chmod 770 "${_WEB_ROOT}/example.com"
    chmod 777 "${_WEB_ROOT}/example.com/logs"
    run harden_domain_dirs "example.com"
    assert_success
    run stat -c %a "${_WEB_ROOT}/example.com" "${_WEB_ROOT}/example.com/logs" "${_WEB_ROOT}/example.com/logs/error.log"
    assert_line --index 0 "750"
    assert_line --index 1 "755"
    assert_line --index 2 "640"
}

@test "harden_domain_dirs changes nothing in a dry run" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com/logs"
    echo "create 640 www-data www-data" >"${_LOGROTATE_DIR}/vhost-example.com"
    run harden_domain_dirs "example.com" "true"
    assert_success
    assert_output --partial "${_WEB_ROOT}/example.com/logs"
    assert_not_exists "${TEST_TMPDIR}/chown.log"
    assert_file_contains "${_LOGROTATE_DIR}/vhost-example.com" "www-data"
}

@test "harden_domain_dirs asks before taking a domain directory from another account" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com/logs"
    path_owner_uid() { echo 1001; }
    run harden_domain_dirs "example.com" <<<"n"
    assert_failure
    assert_not_exists "${TEST_TMPDIR}/chown.log"
}

@test "harden_domain_dirs takes the directory over once confirmed" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com/logs"
    path_owner_uid() { echo 1001; }
    run harden_domain_dirs "example.com" <<<"y"
    assert_success
    assert_file_exists "${TEST_TMPDIR}/chown.log"
}

@test "harden_domain_dirs refuses a web root others can modify" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com/logs"
    touch "${_WEB_ROOT}/.untrusted"
    run harden_domain_dirs "example.com"
    assert_failure
    assert_not_exists "${TEST_TMPDIR}/chown.log"
}

@test "harden_domain_dirs refuses a symlinked domain directory" {
    setup_web_root
    mkdir -p "${TEST_TMPDIR}/elsewhere"
    ln -s "${TEST_TMPDIR}/elsewhere" "${_WEB_ROOT}/example.com"
    [[ -L "${_WEB_ROOT}/example.com" ]] || skip "filesystem has no symlink support"
    run harden_domain_dirs "example.com"
    assert_failure
    assert_output --partial "symlink"
    assert_not_exists "${TEST_TMPDIR}/chown.log"
}

@test "harden_domain_dirs refuses a symlinked logs directory without touching its target" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com" "${TEST_TMPDIR}/elsewhere"
    ln -s "${TEST_TMPDIR}/elsewhere" "${_WEB_ROOT}/example.com/logs"
    [[ -L "${_WEB_ROOT}/example.com/logs" ]] || skip "filesystem has no symlink support"
    run harden_domain_dirs "example.com"
    assert_failure
    assert_output --partial "symlink"
    run grep -F "logs" "${TEST_TMPDIR}/chown.log"
    assert_failure
}

@test "harden_domain_dirs stops when the owner of the domain directory cannot be changed" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com/logs"
    chown() {
        echo "chown $*" >>"${TEST_TMPDIR}/chown.log"
        [[ "${*: -1}" != "${_WEB_ROOT}/example.com" ]]
    }
    run harden_domain_dirs "example.com"
    assert_failure
    run grep -F "logs" "${TEST_TMPDIR}/chown.log"
    assert_failure
}

@test "harden_domain_dirs fails when the owner of the logs directory cannot be changed" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com/logs"
    chown() { [[ "${*: -1}" != "${_WEB_ROOT}/example.com/logs" ]]; }
    run harden_domain_dirs "example.com"
    assert_failure
}

@test "harden_domain_dirs fails when the logrotate config cannot be rewritten" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com/logs"
    echo "old config" >"${_LOGROTATE_DIR}/vhost-example.com"
    safe_write_file() { return 1; }
    run harden_domain_dirs "example.com"
    assert_failure
    refute_output --partial "are hardened"
}

@test "harden_domain_dirs does not create a logrotate config that did not exist" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com/logs"
    run harden_domain_dirs "example.com"
    assert_success
    assert_not_exists "${_LOGROTATE_DIR}/vhost-example.com"
}

@test "harden_domain_dirs rejects an invalid domain" {
    setup_web_root
    run harden_domain_dirs "../etc"
    assert_failure
    assert_output --partial "Invalid domain"
}

@test "harden_domain_dirs fails for a missing domain directory" {
    setup_web_root
    run harden_domain_dirs "missing.example.com"
    assert_failure
    assert_output --partial "does not exist"
}

@test "harden_domain_dirs fails when links are left in the logs directory" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com/logs"
    touch "${TEST_TMPDIR}/target"
    ln -s "${TEST_TMPDIR}/target" "${_WEB_ROOT}/example.com/logs/error.log"
    [[ -L "${_WEB_ROOT}/example.com/logs/error.log" ]] || skip "filesystem has no symlink support"
    run harden_domain_dirs "example.com"
    assert_failure
    assert_output --partial "error.log"
}

@test "harden_all_domains handles every managed domain and reports failures" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/a.example.com/logs" "${_WEB_ROOT}/b.example.com/logs" "${_WEB_ROOT}/html"
    touch "${_LOGROTATE_DIR}/vhost-a.example.com" "${ST_APACHE_SITES_AVAILABLE}/b.example.com.conf"
    harden_domain_dirs() {
        echo "harden $1 dry=$2"
        [[ "$1" != "a.example.com" ]]
    }
    run harden_all_domains
    assert_failure
    assert_line "harden a.example.com dry=false"
    assert_line "harden b.example.com dry=false"
    refute_output --partial "harden html"
}

@test "harden_all_domains passes the dry run on" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/a.example.com/logs"
    touch "${_LOGROTATE_DIR}/vhost-a.example.com"
    harden_domain_dirs() { echo "harden $1 dry=$2"; }
    run harden_all_domains "true"
    assert_success
    assert_line "harden a.example.com dry=true"
}

@test "harden_all_domains skips directories without a vhost or logrotate config" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/legacyapp/logs"
    harden_domain_dirs() { echo "harden $1"; }
    run harden_all_domains
    assert_success
    assert_output --partial "Skipping ${_WEB_ROOT}/legacyapp"
    refute_output --partial "harden legacyapp"
}

@test "harden_all_domains fails for a managed directory that is not a domain name" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/my_site/logs"
    touch "${_LOGROTATE_DIR}/vhost-my_site"
    run harden_all_domains
    assert_failure
    assert_output --partial "not a domain name"
}

@test "harden_all_domains succeeds when there is nothing to do" {
    setup_web_root
    run harden_all_domains
    assert_success
    assert_output --partial "No managed domains"
}

# --- logrotate configs with local changes ---

# A domain whose logrotate config differs from the current template
setup_custom_logrotate() {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com/logs"
    echo "rotate 400 # local change" >"${_LOGROTATE_DIR}/vhost-example.com"
}

# Number of saved copies of that config
count_logrotate_backups() {
    find "$ST_BACKUP_DIR" -name 'logrotate_example.com_*.tar.gz' | wc -l | tr -d ' '
}

@test "harden_domain_dirs saves a changed logrotate config before rewriting it" {
    setup_custom_logrotate
    run harden_domain_dirs "example.com"
    assert_success
    assert_equal "$(count_logrotate_backups)" "1"
    run tar -xzOf "$ST_BACKUP_DIR"/logrotate_example.com_*.tar.gz
    assert_output "rotate 400 # local change"
    assert_file_contains "${_LOGROTATE_DIR}/vhost-example.com" "create 640 root adm"
}

@test "harden_domain_dirs keeps no copy of a logrotate config that matches the template" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com/logs"
    generate_logrotate_config "example.com" >"${_LOGROTATE_DIR}/vhost-example.com"
    run harden_domain_dirs "example.com"
    assert_success
    assert_equal "$(count_logrotate_backups)" "0"
}

@test "harden_domain_dirs changes nothing when the logrotate backup fails" {
    setup_custom_logrotate
    create_backup() { return 1; }
    ST_AUTO_CONFIRM=true run harden_domain_dirs "example.com"
    assert_failure
    assert_output --partial "Nothing was changed for 'example.com'"
    refute_output --partial "are hardened"
    assert_not_exists "${TEST_TMPDIR}/chown.log"
    run cat "${_LOGROTATE_DIR}/vhost-example.com"
    assert_output "rotate 400 # local change"
}

@test "create_vhost saves a changed logrotate config" {
    setup_web_root
    stub_webserver
    echo "local" >"${_LOGROTATE_DIR}/vhost-site.example.com"
    run create_php_vhost
    assert_success
    run find "$ST_BACKUP_DIR" -name 'logrotate_site.example.com_*'
    assert_output --partial "logrotate_site.example.com_"
}

@test "create_vhost writes no vhost when the logrotate backup fails" {
    setup_web_root
    stub_webserver
    echo "local" >"${_LOGROTATE_DIR}/vhost-site.example.com"
    create_backup() { return 1; }
    run create_php_vhost
    assert_failure
    assert_not_exists "${ST_APACHE_SITES_AVAILABLE}/site.example.com.conf"
    assert_not_exists "${TEST_TMPDIR}/webserver.log"
    run cat "${_LOGROTATE_DIR}/vhost-site.example.com"
    assert_output "local"
}

@test "harden_domain_dirs changes nothing when the logrotate config is a symlink" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com/logs"
    echo "elsewhere" >"${TEST_TMPDIR}/rotate"
    ln -s "${TEST_TMPDIR}/rotate" "${_LOGROTATE_DIR}/vhost-example.com"
    [[ -L "${_LOGROTATE_DIR}/vhost-example.com" ]] || skip "filesystem has no symlink support"
    run harden_domain_dirs "example.com"
    assert_failure
    assert_output --partial "Logrotate config is a symlink"
    assert_output --partial "Nothing was changed for 'example.com'"
    assert_not_exists "${TEST_TMPDIR}/chown.log"
}

@test "setup_logrotate refuses a symlinked config without copying it" {
    setup_web_root
    echo "elsewhere" >"${TEST_TMPDIR}/rotate"
    ln -s "${TEST_TMPDIR}/rotate" "${_LOGROTATE_DIR}/vhost-example.com"
    [[ -L "${_LOGROTATE_DIR}/vhost-example.com" ]] || skip "filesystem has no symlink support"
    run setup_logrotate "example.com"
    assert_failure
    assert_equal "$(count_logrotate_backups)" "0"
    run cat "${TEST_TMPDIR}/rotate"
    assert_output "elsewhere"
}

@test "setup_logrotate rewrites without a copy when auto-backup is off" {
    setup_custom_logrotate
    ST_AUTO_BACKUP=false
    run setup_logrotate "example.com"
    assert_success
    assert_equal "$(count_logrotate_backups)" "0"
    assert_file_contains "${_LOGROTATE_DIR}/vhost-example.com" "create 640 root adm"
}

@test "harden_domain_dirs dry run announces the logrotate rewrite and where the copy goes" {
    setup_custom_logrotate
    run harden_domain_dirs "example.com" "true"
    assert_success
    assert_output --partial "${_LOGROTATE_DIR}/vhost-example.com: gets rewritten"
    assert_output --partial "$ST_BACKUP_DIR"
    assert_equal "$(count_logrotate_backups)" "0"
    run cat "${_LOGROTATE_DIR}/vhost-example.com"
    assert_output "rotate 400 # local change"
}

@test "harden_domain_dirs dry run says when no copy of the logrotate config is kept" {
    setup_custom_logrotate
    ST_AUTO_BACKUP=false
    run harden_domain_dirs "example.com" "true"
    assert_success
    assert_output --partial "no copy is kept"
}

@test "harden_domain_dirs dry run does not announce a rewrite for a matching logrotate config" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com/logs"
    generate_logrotate_config "example.com" >"${_LOGROTATE_DIR}/vhost-example.com"
    run harden_domain_dirs "example.com" "true"
    assert_success
    refute_output --partial "gets rewritten"
}

@test "harden_domain_dirs dry run reports a symlinked logrotate config" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com/logs"
    echo "elsewhere" >"${TEST_TMPDIR}/rotate"
    ln -s "${TEST_TMPDIR}/rotate" "${_LOGROTATE_DIR}/vhost-example.com"
    [[ -L "${_LOGROTATE_DIR}/vhost-example.com" ]] || skip "filesystem has no symlink support"
    run harden_domain_dirs "example.com" "true"
    assert_failure
    assert_output --partial "Logrotate config is a symlink"
}

# --- web root check ---

@test "require_root_controlled_path names owner and mode of a rejected directory" {
    setup_web_root
    touch "${_WEB_ROOT}/.untrusted"
    describe_ownership() { echo "deploy:www-data 775"; }
    run require_root_controlled_path "$_WEB_ROOT"
    assert_failure
    assert_output --partial "${_WEB_ROOT} (now deploy:www-data 775)"
}

@test "harden_domain_dirs dry run still previews below a web root others can modify" {
    setup_custom_logrotate
    touch "${_WEB_ROOT}/.untrusted"
    run harden_domain_dirs "example.com" "true"
    assert_failure
    assert_output --partial "${_WEB_ROOT}/example.com/logs (now "
    assert_output --partial "gets rewritten"
    assert_not_exists "${TEST_TMPDIR}/chown.log"
}

@test "harden_all_domains dry run reports the web root once and previews every domain" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/a.example.com/logs" "${_WEB_ROOT}/b.example.com/logs"
    touch "${_LOGROTATE_DIR}/vhost-a.example.com" "${_LOGROTATE_DIR}/vhost-b.example.com"
    touch "${_WEB_ROOT}/.untrusted"
    run harden_all_domains "true"
    assert_failure
    assert_equal "$(grep -c 'Not a directory that only root can modify' <<<"$output")" "1"
    assert_output --partial "${_WEB_ROOT}/a.example.com/logs (now "
    assert_output --partial "${_WEB_ROOT}/b.example.com/logs (now "
    assert_not_exists "${TEST_TMPDIR}/chown.log"
}

@test "harden_all_domains stops before any domain when others can modify the web root" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/a.example.com/logs"
    touch "${_LOGROTATE_DIR}/vhost-a.example.com" "${_WEB_ROOT}/.untrusted"
    harden_domain_dirs() { echo "harden $1"; }
    run harden_all_domains
    assert_failure
    assert_output --partial "Not a directory that only root can modify"
    refute_output --partial "harden a.example.com"
}

# --- webserver log directory ---

@test "harden_domain_dirs warns when others can modify the webserver log directory" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com/logs" "$ST_APACHE_LOG_DIR"
    touch "${ST_APACHE_LOG_DIR}/.untrusted"
    describe_ownership() { echo "deploy:adm 775"; }
    run harden_domain_dirs "example.com"
    assert_success
    assert_output --partial "webserver log directory: ${ST_APACHE_LOG_DIR} (now deploy:adm 775)"
    run grep -F "apache-logs" "${TEST_TMPDIR}/chown.log"
    assert_failure
}

@test "harden_domain_dirs dry run warns about the webserver log directory" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com/logs" "$ST_APACHE_LOG_DIR"
    touch "${ST_APACHE_LOG_DIR}/.untrusted"
    run harden_domain_dirs "example.com" "true"
    assert_success
    assert_output --partial "webserver log directory"
}

@test "harden_domain_dirs accepts a webserver log directory only root can modify" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com/logs" "$ST_APACHE_LOG_DIR"
    run harden_domain_dirs "example.com"
    assert_success
    refute_output --partial "webserver log directory"
}

@test "harden_domain_dirs ignores a missing webserver log directory" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com/logs"
    run harden_domain_dirs "example.com"
    assert_success
    refute_output --partial "webserver log directory"
}

@test "harden_domain_dirs checks the Nginx log directory for an Nginx setup" {
    setup_web_root
    ST_WEBSERVER=nginx
    mkdir -p "${_WEB_ROOT}/example.com/logs" "$ST_APACHE_LOG_DIR" "$ST_NGINX_LOG_DIR"
    touch "${ST_APACHE_LOG_DIR}/.untrusted" "${ST_NGINX_LOG_DIR}/.untrusted"
    run harden_domain_dirs "example.com"
    assert_success
    assert_output --partial "webserver log directory: ${ST_NGINX_LOG_DIR}"
    refute_output --partial "${ST_APACHE_LOG_DIR}"
}

@test "harden_domain_dirs reports a linked webserver log directory" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com/logs" "${TEST_TMPDIR}/real-logs"
    ln -s "${TEST_TMPDIR}/real-logs" "$ST_APACHE_LOG_DIR"
    [[ -L "$ST_APACHE_LOG_DIR" ]] || skip "filesystem has no symlink support"
    run harden_domain_dirs "example.com"
    assert_success
    assert_output --partial "webserver log directory is a symlink: ${ST_APACHE_LOG_DIR}"
    refute_output --partial "can modify"
}

@test "harden_domain_dirs warns about a linked webserver log directory with an unsafe target" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com/logs" "${TEST_TMPDIR}/real-logs"
    touch "${TEST_TMPDIR}/real-logs/.untrusted"
    ln -s "${TEST_TMPDIR}/real-logs" "$ST_APACHE_LOG_DIR"
    [[ -L "$ST_APACHE_LOG_DIR" ]] || skip "filesystem has no symlink support"
    run harden_domain_dirs "example.com"
    assert_success
    assert_output --partial "webserver log directory: ${ST_APACHE_LOG_DIR} (now "
}

@test "harden_domain_dirs reports a linked webserver log directory written with a trailing slash" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/example.com/logs" "${TEST_TMPDIR}/real-logs"
    ln -s "${TEST_TMPDIR}/real-logs" "$ST_APACHE_LOG_DIR"
    [[ -L "$ST_APACHE_LOG_DIR" ]] || skip "filesystem has no symlink support"
    ST_APACHE_LOG_DIR="${ST_APACHE_LOG_DIR}//"
    run harden_domain_dirs "example.com"
    assert_success
    assert_output --partial "webserver log directory is a symlink"
}

@test "harden_all_domains warns about the webserver log directory once" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/a.example.com/logs" "${_WEB_ROOT}/b.example.com/logs" "$ST_APACHE_LOG_DIR"
    touch "${_LOGROTATE_DIR}/vhost-a.example.com" "${_LOGROTATE_DIR}/vhost-b.example.com"
    touch "${ST_APACHE_LOG_DIR}/.untrusted"
    run harden_all_domains "true"
    assert_success
    assert_equal "$(grep -c 'webserver log directory' <<<"$output")" "1"
}

# =============================================================================
# SITE DIRECTORY REMOVAL ON DELETE (issue #34)
# =============================================================================
# delete_vhost must never remove the DocumentRoot/site files just because
# --yes was passed. Removal requires an explicit opt-in (remove_files=true),
# the guard validates the real resolved path, and the removed path is a direct
# child of the web root.

# Stand in for the webserver backend so delete_vhost runs against temp paths
stub_delete_vhost() {
    setup_web_root
    VHOST_CONF="${TEST_TMPDIR}/site.conf"
    echo "conf" >"$VHOST_CONF"
    mkdir -p "${_WEB_ROOT}/site.example.com/html"
    echo "page" >"${_WEB_ROOT}/site.example.com/html/index.php"
    _ws_dispatch() {
        case "$1" in
            vhost_exists) return 0 ;;
            get_vhost_docroot) echo "${_WEB_ROOT}/site.example.com/html" ;;
            vhost_config_path) echo "$VHOST_CONF" ;;
            reload) echo reload >>"${TEST_TMPDIR}/reload.log" ;;
            *) return 0 ;;
        esac
    }
    apache_disable_site() { :; }
}

@test "delete_vhost takes no backup when the deletion is declined (issue #36)" {
    stub_delete_vhost
    run delete_vhost "site.example.com" "true" <<<"n"
    assert_failure
    assert_equal "$(find "$ST_BACKUP_DIR" -type f | wc -l)" "0"
    assert_dir_exists "${_WEB_ROOT}/site.example.com"
}

@test "delete_vhost archives the site files it removes (issue #36)" {
    stub_delete_vhost
    export ST_AUTO_CONFIRM=true
    run delete_vhost "site.example.com" "true"
    assert_success
    assert_dir_not_exists "${_WEB_ROOT}/site.example.com"
    run bash -c "ls '${ST_BACKUP_DIR}'/vhost_site.example.com_*.tar.gz"
    assert_success
    run bash -c "tar -tzf \"\$(ls '${ST_BACKUP_DIR}'/site_site.example.com_*.tar.gz)\""
    assert_success
    assert_output --partial "index.php"
}

@test "delete_vhost keeps the site files by default even with --yes (issue #34)" {
    stub_delete_vhost
    export ST_AUTO_CONFIRM=true
    run delete_vhost "site.example.com"
    assert_success
    assert_output --partial "kept"
    assert_file_exists "${_WEB_ROOT}/site.example.com/html/index.php"
    assert_file_not_exists "$VHOST_CONF"
}

@test "delete_vhost keeps the site files when their archive fails (issue #36)" {
    stub_delete_vhost
    export ST_AUTO_CONFIRM=true
    mock_command "tar" 'exit 1'
    run delete_vhost "site.example.com" "true"
    assert_failure
    assert_file_exists "${_WEB_ROOT}/site.example.com/html/index.php"
}

@test "delete_vhost fails and still reloads when the site files cannot be removed (issue #34)" {
    stub_delete_vhost
    export ST_AUTO_CONFIRM=true
    rm() {
        # Only the removal of the site directory (rm -rf -- <dir>) fails
        if [[ "$1" == "-rf" && "$2" == "--" ]]; then return 1; fi
        command rm "$@"
    }
    run delete_vhost "site.example.com" "true"
    assert_failure
    assert_output --partial "Failed to delete site directory"
    assert_output --partial "not (completely) removed"
    refute_output --partial "Site directory deleted"
    run cat "${TEST_TMPDIR}/reload.log"
    assert_output "reload"
}

@test "remove_vhost_site_dir keeps site files without the explicit opt-in (issue #34)" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/site.example.com/html"
    echo "data" > "${_WEB_ROOT}/site.example.com/html/index.php"

    # remove_files=false, even though ST_AUTO_CONFIRM would auto-answer prompts
    export ST_AUTO_CONFIRM=true
    run remove_vhost_site_dir "site.example.com" "false" "${_WEB_ROOT}/site.example.com/html"
    assert_success
    assert_dir_exists "${_WEB_ROOT}/site.example.com"
    assert_output --partial "kept"
}

@test "remove_vhost_site_dir removes the site directory with the explicit opt-in (issue #34)" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/site.example.com/html"

    run remove_vhost_site_dir "site.example.com" "true" "${_WEB_ROOT}/site.example.com/html"
    assert_success
    assert_dir_not_exists "${_WEB_ROOT}/site.example.com"
    assert_output --partial "${_WEB_ROOT}/site.example.com"
}

@test "remove_vhost_site_dir refuses to follow a symlinked domain directory (issue #34)" {
    setup_web_root
    local outside="${TEST_TMPDIR}/outside"
    mkdir -p "$outside"
    echo "precious" > "${outside}/keep.txt"
    ln -s "$outside" "${_WEB_ROOT}/evil.example.com" 2>/dev/null || skip "no symlink support"
    [[ -L "${_WEB_ROOT}/evil.example.com" ]] || skip "no symlink support"

    run remove_vhost_site_dir "evil.example.com" "true" "${_WEB_ROOT}/evil.example.com"
    assert_failure
    assert_output --partial "symlink"
    # The symlink target must be untouched
    assert_file_exists "${outside}/keep.txt"
}

@test "remove_vhost_site_dir fails for a regular file at the site path (issue #34)" {
    setup_web_root
    echo "not a directory" > "${_WEB_ROOT}/file.example.com"

    run remove_vhost_site_dir "file.example.com" "true" ""
    assert_failure
    assert_output --partial "not a directory"
    assert_file_exists "${_WEB_ROOT}/file.example.com"
}

@test "remove_vhost_site_dir warns when the DocumentRoot lives outside the site dir (issue #34)" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/site.example.com"
    local custom="${TEST_TMPDIR}/custom-docroot"
    mkdir -p "$custom"

    run remove_vhost_site_dir "site.example.com" "true" "$custom"
    assert_success
    assert_output --partial "outside"
    # Custom docroot outside the web root is not removed
    assert_dir_exists "$custom"
}
