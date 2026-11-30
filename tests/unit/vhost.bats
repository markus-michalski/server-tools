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
    export ST_WEBSERVER=apache
    mkdir -p "$_WEB_ROOT" "$_LOGROTATE_DIR" "$ST_APACHE_SITES_AVAILABLE"
    is_root_controlled_dir() {
        [[ -d "$1" && ! -L "$1" && ! -e "$1/.untrusted" ]]
    }
    chown() { echo "chown $*" >>"${TEST_TMPDIR}/chown.log"; }
}

stub_webserver() {
    apache_enable_modules_proxy() { :; }
    apache_enable_site() { :; }
    apache_reload() { :; }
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
    assert_output "chown -h root:root ${_WEB_ROOT}/example.com/logs"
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
    echo "custom config" >"${ST_APACHE_SITES_AVAILABLE}/app.example.com.conf"
    run create_proxy_vhost <<<"n"
    assert_failure
    run cat "${ST_APACHE_SITES_AVAILABLE}/app.example.com.conf"
    assert_output "custom config"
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
    assert_line --index 0 "chown -h root:root ${_WEB_ROOT}/example.com"
    assert_line --index 1 "chown -h root:root ${_WEB_ROOT}/example.com/logs"
    run cat "${_LOGROTATE_DIR}/vhost-example.com"
    assert_output --partial "create 640 root adm"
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

@test "harden_all_domains handles every domain with a logs directory and reports failures" {
    setup_web_root
    mkdir -p "${_WEB_ROOT}/a.example.com/logs" "${_WEB_ROOT}/b.example.com/logs" "${_WEB_ROOT}/html"
    harden_domain_dirs() {
        echo "harden $1"
        [[ "$1" != "a.example.com" ]]
    }
    run harden_all_domains
    assert_failure
    assert_line "harden a.example.com"
    assert_line "harden b.example.com"
    refute_output --partial "harden html"
}
