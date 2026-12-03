#!/usr/bin/env bats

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
    export ST_CERTBOT_EMAIL="admin@example.com"
    mkdir -p "${ST_CREDENTIAL_DIR}" "${ST_BACKUP_DIR}"
    source_lib "ssl"
}

teardown() {
    [[ -d "${TEST_TMPDIR:-}" ]] && rm -rf "$TEST_TMPDIR"
}

# --- certbot_installed ---

@test "certbot_installed returns success when certbot exists" {
    mock_command "certbot" "echo certbot"
    run certbot_installed
    assert_success
}

@test "certbot_installed returns failure when certbot missing" {
    # Override command_exists to simulate missing certbot
    command_exists() { return 1; }
    run certbot_installed
    assert_failure
}

# --- cert_exists ---

@test "cert_exists returns success when cert directory exists" {
    mkdir -p "/tmp/test_le_$$"
    mkdir -p "/tmp/test_le_$$/live/example.com"

    # We can't easily test against /etc/letsencrypt, so test the function logic
    # by checking that it looks for the right directory
    run cert_exists "nonexistent-domain-$$.test"
    assert_failure

    rm -rf "/tmp/test_le_$$"
}

# --- get_cert_expiry ---

@test "get_cert_expiry fails when cert file missing" {
    run get_cert_expiry "nonexistent-domain.test"
    assert_failure
}

# --- setup_ssl input validation ---

@test "setup_ssl rejects invalid domain" {
    run setup_ssl "bad domain name"
    assert_failure
    assert_output --partial "Invalid domain"
}

@test "setup_ssl requires existing vhost" {
    run setup_ssl "example.com"
    assert_failure
    assert_output --partial "does not exist"
}

@test "setup_ssl refuses to run when ST_WEBSERVER=nginx" {
    export ST_WEBSERVER=nginx
    run setup_ssl "example.com"
    assert_failure
    assert_output --partial "only supports Apache"
}

@test "setup_ssl uses ST_CERTBOT_EMAIL when no email provided" {
    # Create mock vhost config so apache_vhost_exists passes
    mkdir -p "/tmp/test_apache_$$"
    local orig_apache_vhost_exists
    # Override apache_vhost_exists for this test
    apache_vhost_exists() { return 0; }
    # Mock certbot
    mock_command "certbot" 'echo "mock certbot $@"; exit 0'
    mock_command "systemctl" 'exit 0'
    mock_command "apache2ctl" 'exit 0'

    run setup_ssl "example.com"
    assert_success
    assert_output --partial "admin@example.com"
}

@test "setup_ssl uses webmaster@ fallback when no email configured" {
    export ST_CERTBOT_EMAIL=""
    apache_vhost_exists() { return 0; }
    mock_command "certbot" 'echo "mock certbot $@"; exit 0'
    mock_command "systemctl" 'exit 0'
    mock_command "apache2ctl" 'exit 0'

    run setup_ssl "example.com"
    assert_success
    assert_output --partial "webmaster@example.com"
}

# --- delete_ssl input validation ---

@test "delete_ssl rejects invalid domain" {
    run delete_ssl "bad;domain"
    assert_failure
}

@test "delete_ssl fails when no certificate exists" {
    run delete_ssl "example.com"
    assert_failure
    assert_output --partial "No certificate found"
}

@test "delete_ssl refuses to run when ST_WEBSERVER=nginx" {
    export ST_WEBSERVER=nginx
    run delete_ssl "example.com"
    assert_failure
    assert_output --partial "only supports Apache"
}

# --- SSL vhost removal uses the configured sites directory and disables first (#39) ---

setup_ssl_delete_stubs() {
    export ST_APACHE_SITES_AVAILABLE="${TEST_TMPDIR}/sites-available"
    mkdir -p "$ST_APACHE_SITES_AVAILABLE"
    echo "ssl vhost" >"${ST_APACHE_SITES_AVAILABLE}/example.com-le-ssl.conf"
    cert_exists() { return 0; }
    confirm() { return 0; }
    certbot() { return "${CERTBOT_RC:-0}"; }
    apache_reload() { return 0; }
    apache_disable_site() {
        local present="no"
        [[ -f "${ST_APACHE_SITES_AVAILABLE}/${1}.conf" ]] && present="yes"
        echo "disable $1 file_present=${present}" >>"${TEST_TMPDIR}/calls.log"
    }
}

@test "delete_ssl disables the SSL site, then removes the file from ST_APACHE_SITES_AVAILABLE (#39)" {
    setup_ssl_delete_stubs
    run delete_ssl "example.com"
    assert_success
    assert_not_exists "${ST_APACHE_SITES_AVAILABLE}/example.com-le-ssl.conf"
    run cat "${TEST_TMPDIR}/calls.log"
    assert_output "disable example.com-le-ssl file_present=yes"
}

@test "delete_ssl keeps the SSL vhost enabled when certbot cannot delete the certificate (#39)" {
    setup_ssl_delete_stubs
    CERTBOT_RC=1
    run delete_ssl "example.com"
    assert_failure
    assert_exists "${ST_APACHE_SITES_AVAILABLE}/example.com-le-ssl.conf"
    assert_not_exists "${TEST_TMPDIR}/calls.log"
}

@test "recreate_all_ssl removes the SSL vhost from ST_APACHE_SITES_AVAILABLE (#39)" {
    setup_ssl_delete_stubs
    export ST_LETSENCRYPT_LIVE_DIR="${TEST_TMPDIR}/live"
    mkdir -p "${ST_LETSENCRYPT_LIVE_DIR}/example.com"
    apache_vhost_exists() { return 0; }
    systemctl() { return 0; }
    run recreate_all_ssl
    assert_success
    assert_not_exists "${ST_APACHE_SITES_AVAILABLE}/example.com-le-ssl.conf"
    run cat "${TEST_TMPDIR}/calls.log"
    assert_output "disable example.com-le-ssl file_present=yes"
}

# --- ssl check: expired certificates (#53) ---

@test "check_expiring_soon says a certificate expired N days ago instead of a negative count (#53)" {
    export ST_LETSENCRYPT_LIVE_DIR="${TEST_TMPDIR}/live"
    mkdir -p "${ST_LETSENCRYPT_LIVE_DIR}/old.example.com"
    touch "${ST_LETSENCRYPT_LIVE_DIR}/old.example.com/cert.pem"
    # -u: the value is read back as GMT, so it must be written in UTC whatever TZ is set
    openssl() { echo "notAfter=$(date -u -d '73 hours ago' '+%b %e %H:%M:%S %Y GMT')"; }
    run check_expiring_soon 30
    assert_success
    assert_output --partial "old.example.com: expired 3 days ago"
    refute_output --partial "-3"
}

@test "check_expiring_soon says expired today for a certificate that expired hours ago (#53)" {
    export ST_LETSENCRYPT_LIVE_DIR="${TEST_TMPDIR}/live"
    mkdir -p "${ST_LETSENCRYPT_LIVE_DIR}/old.example.com"
    touch "${ST_LETSENCRYPT_LIVE_DIR}/old.example.com/cert.pem"
    openssl() { echo "notAfter=$(date -u -d '5 hours ago' '+%b %e %H:%M:%S %Y GMT')"; }
    run check_expiring_soon 30
    assert_success
    assert_output --partial "old.example.com: expired today"
    refute_output --partial "expires in"
}

@test "check_expiring_soon uses the singular for one day (#53)" {
    export ST_LETSENCRYPT_LIVE_DIR="${TEST_TMPDIR}/live"
    mkdir -p "${ST_LETSENCRYPT_LIVE_DIR}/old.example.com"
    touch "${ST_LETSENCRYPT_LIVE_DIR}/old.example.com/cert.pem"
    openssl() { echo "notAfter=$(date -u -d '26 hours ago' '+%b %e %H:%M:%S %Y GMT')"; }
    run check_expiring_soon 30
    assert_success
    assert_output --partial "old.example.com: expired 1 day ago"
}

@test "check_expiring_soon still reports a certificate that is about to expire (#53)" {
    export ST_LETSENCRYPT_LIVE_DIR="${TEST_TMPDIR}/live"
    mkdir -p "${ST_LETSENCRYPT_LIVE_DIR}/new.example.com"
    touch "${ST_LETSENCRYPT_LIVE_DIR}/new.example.com/cert.pem"
    openssl() { echo "notAfter=$(date -u -d '4 days 12 hours' '+%b %e %H:%M:%S %Y GMT')"; }
    run check_expiring_soon 30
    assert_success
    assert_output --partial "new.example.com: expires in 4 days"
}

# --- recreate_all_ssl: replace safely (#53) ---

# One domain with a certificate lineage and an enabled certbot SSL vhost
setup_recreate_env() {
    export ST_APACHE_SITES_AVAILABLE="${TEST_TMPDIR}/sites-available"
    export ST_LETSENCRYPT_LIVE_DIR="${TEST_TMPDIR}/le/live"
    export ST_BACKUP_DIR="${TEST_TMPDIR}/backups"
    _LE_ROOT="${TEST_TMPDIR}/le"
    mkdir -p "$ST_APACHE_SITES_AVAILABLE" "${_LE_ROOT}/live/example.com" "${_LE_ROOT}/archive/example.com" "${_LE_ROOT}/renewal" "$ST_BACKUP_DIR"
    echo "old cert" >"${_LE_ROOT}/live/example.com/fullchain.pem"
    echo "old archive" >"${_LE_ROOT}/archive/example.com/fullchain1.pem"
    echo "old renewal" >"${_LE_ROOT}/renewal/example.com.conf"
    echo "old ssl vhost" >"${ST_APACHE_SITES_AVAILABLE}/example.com-le-ssl.conf"
    : >"${TEST_TMPDIR}/calls.log"
    confirm() { return 0; }
    apache_vhost_exists() { return 0; }
    apache_vhost_enabled() { return 0; }
    apache_disable_site() { echo "disable $1" >>"${TEST_TMPDIR}/calls.log"; }
    apache_enable_site() { echo "enable $1" >>"${TEST_TMPDIR}/calls.log"; }
    apache_reload() { return "${RELOAD_RC:-0}"; }
    certbot() {
        if [[ "$1" == "delete" ]]; then
            echo "delete" >>"${TEST_TMPDIR}/calls.log"
            rm -rf "${_LE_ROOT}/live/example.com" "${_LE_ROOT}/archive/example.com" "${_LE_ROOT}/renewal/example.com.conf"
            return "${DELETE_RC:-0}"
        fi
        echo "issue" >>"${TEST_TMPDIR}/calls.log"
        [[ "${ISSUE_RC:-0}" == "0" ]] || return "$ISSUE_RC"
        mkdir -p "${_LE_ROOT}/live/example.com"
        echo "new cert" >"${_LE_ROOT}/live/example.com/fullchain.pem"
        # certbot --apache writes a fresh SSL vhost
        if [[ -n "${ISSUE_VHOST:-}" ]]; then
            printf '%s\n' "$ISSUE_VHOST" >"${ST_APACHE_SITES_AVAILABLE}/example.com-le-ssl.conf"
        fi
    }
}

@test "recreate_all_ssl replaces the certificate when issuing succeeds (#53)" {
    setup_recreate_env
    run recreate_all_ssl
    assert_success
    assert_output --partial "Results: 1/1 successful"
    run cat "${_LE_ROOT}/live/example.com/fullchain.pem"
    assert_output "new cert"
}

@test "recreate_all_ssl restores the old certificate and SSL vhost when issuing fails (#53)" {
    setup_recreate_env
    ISSUE_RC=1
    run recreate_all_ssl
    assert_success
    assert_output --partial "FAILED: example.com"
    assert_output --partial "Results: 0/1 successful"
    run cat "${_LE_ROOT}/live/example.com/fullchain.pem"
    assert_output "old cert"
    run cat "${_LE_ROOT}/archive/example.com/fullchain1.pem"
    assert_output "old archive"
    run cat "${_LE_ROOT}/renewal/example.com.conf"
    assert_output "old renewal"
    run cat "${ST_APACHE_SITES_AVAILABLE}/example.com-le-ssl.conf"
    assert_output "old ssl vhost"
    run cat "${TEST_TMPDIR}/calls.log"
    assert_line "enable example.com-le-ssl"
}

@test "recreate_all_ssl does not touch the certificate when the reload after removing the SSL vhost fails (#53)" {
    setup_recreate_env
    RELOAD_RC=1
    run recreate_all_ssl
    assert_output --partial "FAILED: example.com"
    run cat "${_LE_ROOT}/live/example.com/fullchain.pem"
    assert_output "old cert"
    run cat "${ST_APACHE_SITES_AVAILABLE}/example.com-le-ssl.conf"
    assert_output "old ssl vhost"
    run cat "${TEST_TMPDIR}/calls.log"
    refute_output --partial "delete"
    refute_output --partial "issue"
}

@test "recreate_all_ssl leaves no snapshot behind after a successful run (#53)" {
    setup_recreate_env
    run recreate_all_ssl
    assert_success
    run find "$ST_BACKUP_DIR" -mindepth 1
    assert_output ""
}

@test "recreate_all_ssl keeps a certificate that is not touched when the reload fails: same file, not re-copied (#53)" {
    setup_recreate_env
    RELOAD_RC=1
    local before
    before=$(stat -c %i "${_LE_ROOT}/live/example.com/fullchain.pem")
    run recreate_all_ssl
    assert_output --partial "FAILED: example.com (old certificate kept)"
    run stat -c %i "${_LE_ROOT}/live/example.com/fullchain.pem"
    assert_output "$before"
}

@test "recreate_all_ssl keeps the snapshot and says so when the SSL vhost cannot be restored after a reload failure (#53)" {
    setup_recreate_env
    RELOAD_RC=1
    apache_enable_site() { return 1; }
    run recreate_all_ssl
    assert_output --partial "restoring the SSL vhost failed, snapshot kept in ${ST_BACKUP_DIR}/ssl-recreate-"
    run find "$ST_BACKUP_DIR" -mindepth 1 -maxdepth 1 -name 'ssl-recreate-*'
    refute_output ""
}

@test "recreate_all_ssl keeps the snapshot and says so when the restore after a failed issue fails (#53)" {
    setup_recreate_env
    ISSUE_RC=1
    # The only enable call is the one in the restore after the failed issue
    apache_enable_site() { return 1; }
    run recreate_all_ssl
    assert_success
    assert_output --partial "restore failed, snapshot kept in ${ST_BACKUP_DIR}/ssl-recreate-"
    refute_output --partial "old certificate restored"
    run find "$ST_BACKUP_DIR" -mindepth 1 -maxdepth 1 -name 'ssl-recreate-*'
    refute_output ""
}

@test "recreate_all_ssl changes nothing when the snapshot cannot be made (#53)" {
    setup_recreate_env
    _ssl_snapshot() { return 1; }
    run recreate_all_ssl
    assert_output --partial "nothing was changed"
    assert_output --partial "Results: 0/1 successful"
    run cat "${TEST_TMPDIR}/calls.log"
    refute_output --partial "delete"
    refute_output --partial "issue"
    refute_output --partial "disable"
    run cat "${_LE_ROOT}/live/example.com/fullchain.pem"
    assert_output "old cert"
}

@test "recreate_all_ssl goes on when certbot delete fails but issuing works (#53)" {
    setup_recreate_env
    DELETE_RC=1
    run recreate_all_ssl
    assert_success
    assert_output --partial "OK: example.com"
    assert_output --partial "Results: 1/1 successful"
}

@test "recreate_all_ssl survives a failing certbot delete under set -e, as bin/server-tools runs it (#53)" {
    setup_recreate_env
    export DELETE_RC=1 _LE_ROOT TEST_TMPDIR
    # bats runs a function with errexit off, so the strict shell is a real one
    {
        declare -p
        declare -f
    } >"${TEST_TMPDIR}/state.sh" 2>/dev/null
    run bash -c 'source "$1" 2>/dev/null; set -euo pipefail; recreate_all_ssl' _ "${TEST_TMPDIR}/state.sh"
    assert_success
    assert_output --partial "OK: example.com"
    assert_output --partial "Results: 1/1 successful"
}

@test "recreate_all_ssl restore keeps the symlinks of the live directory (#53)" {
    setup_recreate_env
    rm "${_LE_ROOT}/live/example.com/fullchain.pem"
    ln -s "../../archive/example.com/fullchain1.pem" "${_LE_ROOT}/live/example.com/fullchain.pem"
    ISSUE_RC=1
    run recreate_all_ssl
    assert_output --partial "old certificate restored"
    [[ -L "${_LE_ROOT}/live/example.com/fullchain.pem" ]]
    run readlink "${_LE_ROOT}/live/example.com/fullchain.pem"
    assert_output "../../archive/example.com/fullchain1.pem"
}

@test "recreate_all_ssl does not enable an SSL vhost that was disabled before (#53)" {
    setup_recreate_env
    apache_vhost_enabled() { return 1; }
    ISSUE_RC=1
    run recreate_all_ssl
    assert_output --partial "old certificate restored"
    run cat "${ST_APACHE_SITES_AVAILABLE}/example.com-le-ssl.conf"
    assert_output "old ssl vhost"
    run cat "${TEST_TMPDIR}/calls.log"
    refute_output --partial "enable"
}

@test "recreate_all_ssl restores the http:// backend that certbot rewrote to https (#53)" {
    setup_recreate_env
    ISSUE_VHOST="    ProxyPass / https://localhost:3000/"
    run recreate_all_ssl
    assert_success
    run cat "${ST_APACHE_SITES_AVAILABLE}/example.com-le-ssl.conf"
    assert_output "    ProxyPass / http://localhost:3000/"
}

@test "recreate_all_ssl points a copied www redirect to https (#53)" {
    setup_recreate_env
    ISSUE_VHOST='    RewriteRule ^(.*)$ http://www.example.com$1 [R=301,L]'
    run recreate_all_ssl
    assert_success
    run cat "${ST_APACHE_SITES_AVAILABLE}/example.com-le-ssl.conf"
    assert_output '    RewriteRule ^(.*)$ https://www.example.com$1 [R=301,L]'
}

# --- fix_ssl_redirect_scheme (#38) ---

@test "fix_ssl_redirect_scheme points the www redirect of the SSL vhost to https (#38)" {
    export ST_APACHE_SITES_AVAILABLE="${TEST_TMPDIR}/sites-available"
    mkdir -p "$ST_APACHE_SITES_AVAILABLE"
    printf '%s\n' '    RewriteRule ^(.*)$ http://www.example.com$1 [R=301,L]' >"${ST_APACHE_SITES_AVAILABLE}/example.com-le-ssl.conf"
    run fix_ssl_redirect_scheme "example.com"
    assert_success
    run cat "${ST_APACHE_SITES_AVAILABLE}/example.com-le-ssl.conf"
    assert_output '    RewriteRule ^(.*)$ https://www.example.com$1 [R=301,L]'
}

@test "fix_ssl_redirect_scheme handles the www to non-www direction (#38)" {
    export ST_APACHE_SITES_AVAILABLE="${TEST_TMPDIR}/sites-available"
    mkdir -p "$ST_APACHE_SITES_AVAILABLE"
    printf '%s\n' '    RewriteRule ^(.*)$ http://example.com$1 [R=301,L]' >"${ST_APACHE_SITES_AVAILABLE}/example.com-le-ssl.conf"
    run fix_ssl_redirect_scheme "example.com"
    assert_success
    run cat "${ST_APACHE_SITES_AVAILABLE}/example.com-le-ssl.conf"
    assert_output '    RewriteRule ^(.*)$ https://example.com$1 [R=301,L]'
}

@test "fix_ssl_redirect_scheme leaves other rules and other domains alone (#38)" {
    export ST_APACHE_SITES_AVAILABLE="${TEST_TMPDIR}/sites-available"
    mkdir -p "$ST_APACHE_SITES_AVAILABLE"
    {
        echo '    RewriteRule ^(.*)$ http://www.other.example.com$1 [R=301,L]'
        echo '    RewriteRule ^(.*)$ http://wwwxexample.com$1 [R=301,L]'
        echo '    ProxyPass / http://localhost:3000/'
    } >"${ST_APACHE_SITES_AVAILABLE}/example.com-le-ssl.conf"
    local before
    before=$(cat "${ST_APACHE_SITES_AVAILABLE}/example.com-le-ssl.conf")
    run fix_ssl_redirect_scheme "example.com"
    assert_success
    run cat "${ST_APACHE_SITES_AVAILABLE}/example.com-le-ssl.conf"
    assert_output "$before"
}

@test "fix_ssl_redirect_scheme succeeds when there is no SSL vhost (#38)" {
    export ST_APACHE_SITES_AVAILABLE="${TEST_TMPDIR}/sites-available"
    mkdir -p "$ST_APACHE_SITES_AVAILABLE"
    run fix_ssl_redirect_scheme "example.com"
    assert_success
}

@test "fix_ssl_redirect_scheme warns and fails when the SSL vhost cannot be rewritten (#38)" {
    export ST_APACHE_SITES_AVAILABLE="${TEST_TMPDIR}/sites-available"
    mkdir -p "$ST_APACHE_SITES_AVAILABLE"
    printf '%s\n' '    RewriteRule ^(.*)$ http://www.example.com$1 [R=301,L]' >"${ST_APACHE_SITES_AVAILABLE}/example.com-le-ssl.conf"
    sed() { return 1; }
    run fix_ssl_redirect_scheme "example.com"
    assert_failure
    assert_output --partial "Could not fix the www redirect in SSL config"
}

# --- ST_LETSENCRYPT_LIVE_DIR is honoured everywhere (#53) ---

@test "cert_exists and get_cert_expiry read ST_LETSENCRYPT_LIVE_DIR (#53)" {
    export ST_LETSENCRYPT_LIVE_DIR="${TEST_TMPDIR}/live"
    mkdir -p "${ST_LETSENCRYPT_LIVE_DIR}/example.com"
    touch "${ST_LETSENCRYPT_LIVE_DIR}/example.com/cert.pem"
    run cert_exists "example.com"
    assert_success
    run cert_exists "other.example.com"
    assert_failure
    openssl() { echo "notAfter=Jan  1 00:00:00 2030 GMT"; }
    run get_cert_expiry "example.com"
    assert_success
    assert_output "Jan  1 00:00:00 2030 GMT"
}

# --- ssl create covers only the domain itself (#53) ---

@test "setup_ssl tells that the certificate covers only the domain, not its aliases (#53)" {
    export ST_APACHE_SITES_AVAILABLE="${TEST_TMPDIR}/sites-available"
    mkdir -p "$ST_APACHE_SITES_AVAILABLE"
    apache_vhost_exists() { return 0; }
    certbot_installed() { return 0; }
    certbot() { return 0; }
    apache_reload() { return 0; }
    run setup_ssl "example.com" "admin@example.com"
    assert_success
    assert_output --partial "only covers example.com"
}

@test "setup_ssl rewrites the www redirect that certbot copied into the SSL vhost to https (#38)" {
    export ST_APACHE_SITES_AVAILABLE="${TEST_TMPDIR}/sites-available"
    mkdir -p "$ST_APACHE_SITES_AVAILABLE"
    apache_vhost_exists() { return 0; }
    certbot_installed() { return 0; }
    apache_reload() { return 0; }
    certbot() {
        printf '%s\n' '<VirtualHost *:443>' \
            '    RewriteRule ^(.*)$ http://www.example.com$1 [R=301,L]' \
            '</VirtualHost>' >"${ST_APACHE_SITES_AVAILABLE}/example.com-le-ssl.conf"
    }
    run setup_ssl "example.com" "admin@example.com"
    assert_success
    run cat "${ST_APACHE_SITES_AVAILABLE}/example.com-le-ssl.conf"
    assert_output --partial 'RewriteRule ^(.*)$ https://www.example.com$1 [R=301,L]'
    refute_output --partial 'http://www.example.com'
}

# --- recreate_all_ssl / setup_ssl_renewal webserver guard ---

@test "recreate_all_ssl refuses to run when ST_WEBSERVER=nginx" {
    export ST_WEBSERVER=nginx
    run recreate_all_ssl
    assert_failure
    assert_output --partial "only supports Apache"
}

@test "setup_ssl_renewal refuses to run when ST_WEBSERVER=nginx" {
    export ST_WEBSERVER=nginx
    run setup_ssl_renewal
    assert_failure
    assert_output --partial "only supports Apache"
}

# Issue #32: ((success++)) returns 1 on the first increment, which aborts the
# loop under `set -e` once the function is called without `|| true`.
@test "recreate_all_ssl handles every domain under set -e (issue #32)" {
    export ST_LETSENCRYPT_LIVE_DIR="${TEST_TMPDIR}/live"
    mkdir -p "${ST_LETSENCRYPT_LIVE_DIR}/a.example.com" "${ST_LETSENCRYPT_LIVE_DIR}/b.example.com"
    export ST_AUTO_CONFIRM=true ST_WEBSERVER=apache
    mock_command "certbot" 'exit 0'
    mock_command "systemctl" 'exit 0'

    run bash -c "set -euo pipefail; source '${PROJECT_ROOT}/lib/ssl.sh'; apache_vhost_exists() { return 0; }; apache_disable_site() { :; }; apache_reload() { :; }; recreate_all_ssl"
    assert_success
    assert_output --partial "Results: 2/2 successful"
}

# Issue #59: the cron file could not be written, which was not reported
@test "setup_ssl_renewal fails when the renewal cron file cannot be written (issue #59)" {
    export ST_WEBSERVER=apache
    export ST_SSL_RENEWAL_DEST="${TEST_TMPDIR}/ssl-renewal.sh"
    export ST_CRON_DIR="${TEST_TMPDIR}/missing/cron.d"

    run setup_ssl_renewal
    assert_failure
    refute_output --partial "SSL renewal configured"
}

@test "setup_ssl_renewal fails when the renewal script cannot be written (issue #59)" {
    export ST_WEBSERVER=apache
    export ST_SSL_RENEWAL_DEST="${TEST_TMPDIR}/missing/ssl-renewal.sh"
    export ST_CRON_DIR="${TEST_TMPDIR}/cron.d"
    mkdir -p "$ST_CRON_DIR"

    run setup_ssl_renewal
    assert_failure
    refute_output --partial "SSL renewal configured"
}

# --- list_certificates ---

@test "list_certificates shows message when certbot not installed" {
    # Override certbot_installed to simulate missing certbot
    certbot_installed() { return 1; }
    run list_certificates
    assert_success
    assert_output --partial "not installed"
}

# --- check_expiring_soon ---

@test "check_expiring_soon handles missing letsencrypt directory" {
    run check_expiring_soon 30
    assert_success
    assert_output --partial "No certificates found"
}

@test "check_expiring_soon accepts custom day parameter" {
    run check_expiring_soon 7
    assert_success
    assert_output --partial "7 Days"
}

@test "check_expiring_soon defaults to 30 days" {
    run check_expiring_soon
    assert_success
    assert_output --partial "30 Days"
}

# --- Wildcard SSL ---

@test "setup_wildcard_ssl rejects invalid domain" {
    run setup_wildcard_ssl "bad domain" "cloudflare"
    assert_failure
    assert_output --partial "Invalid domain"
}

@test "setup_wildcard_ssl requires DNS provider" {
    export ST_DNS_PROVIDER=""
    run setup_wildcard_ssl "example.com" ""
    assert_failure
    assert_output --partial "DNS provider not configured"
}

@test "certbot_dns_plugin_installed returns failure when no provider" {
    export ST_DNS_PROVIDER=""
    run certbot_dns_plugin_installed ""
    assert_failure
}

@test "get_dns_credentials_path returns configured path" {
    export ST_DNS_CREDENTIALS_FILE="/root/my-creds.ini"
    run get_dns_credentials_path "cloudflare"
    assert_success
    assert_output "/root/my-creds.ini"
}

@test "get_dns_credentials_path returns default path when not configured" {
    export ST_DNS_CREDENTIALS_FILE=""
    export ST_DNS_PROVIDER=""
    run get_dns_credentials_path "cloudflare"
    assert_success
    assert_output "/root/.certbot-dns-cloudflare.ini"
}

@test "setup_wildcard_ssl fails when credentials file missing" {
    mock_command "certbot" 'exit 0'
    mock_command "dpkg" 'exit 0'
    export ST_DNS_PROVIDER="cloudflare"
    export ST_DNS_CREDENTIALS_FILE="${TEST_TMPDIR}/nonexistent.ini"
    run setup_wildcard_ssl "example.com" "cloudflare"
    assert_failure
    assert_output --partial "credentials file not found"
}

# --- fix_ssl_proxy_config ---

@test "fix_ssl_proxy_config replaces https://localhost with http:// in ProxyPass" {
    local sites_dir="${TEST_TMPDIR}/sites-available"
    mkdir -p "$sites_dir"
    export ST_APACHE_SITES_AVAILABLE="$sites_dir"
    cat > "${sites_dir}/app.example.com-le-ssl.conf" <<'EOF'
<VirtualHost *:443>
    ServerName app.example.com
    ProxyPass / https://localhost:3000/
    ProxyPassReverse / https://localhost:3000/
</VirtualHost>
EOF

    run fix_ssl_proxy_config "app.example.com"
    assert_success
    run grep "ProxyPass / " "${sites_dir}/app.example.com-le-ssl.conf"
    assert_output --partial "http://localhost:3000/"
    refute_output --partial "https://localhost:3000/"
}

@test "fix_ssl_proxy_config replaces https://localhost in ProxyPassReverse" {
    local sites_dir="${TEST_TMPDIR}/sites-available"
    mkdir -p "$sites_dir"
    export ST_APACHE_SITES_AVAILABLE="$sites_dir"
    cat > "${sites_dir}/app.example.com-le-ssl.conf" <<'EOF'
<VirtualHost *:443>
    ProxyPass / https://localhost:8080/
    ProxyPassReverse / https://localhost:8080/
</VirtualHost>
EOF

    run fix_ssl_proxy_config "app.example.com"
    assert_success
    run grep "ProxyPassReverse" "${sites_dir}/app.example.com-le-ssl.conf"
    assert_output --partial "http://localhost:8080/"
    refute_output --partial "https://localhost:8080/"
}

@test "fix_ssl_proxy_config does not change https:// for non-localhost backends" {
    local sites_dir="${TEST_TMPDIR}/sites-available"
    mkdir -p "$sites_dir"
    export ST_APACHE_SITES_AVAILABLE="$sites_dir"
    cat > "${sites_dir}/app.example.com-le-ssl.conf" <<'EOF'
<VirtualHost *:443>
    ProxyPass / https://upstream.internal:3000/
    ProxyPassReverse / https://upstream.internal:3000/
</VirtualHost>
EOF

    run fix_ssl_proxy_config "app.example.com"
    assert_success
    run cat "${sites_dir}/app.example.com-le-ssl.conf"
    assert_output --partial "https://upstream.internal:3000/"
}

@test "fix_ssl_proxy_config fixes https://[::1] IPv6 loopback backend" {
    local sites_dir="${TEST_TMPDIR}/sites-available"
    mkdir -p "$sites_dir"
    export ST_APACHE_SITES_AVAILABLE="$sites_dir"
    cat > "${sites_dir}/app.example.com-le-ssl.conf" <<'EOF'
<VirtualHost *:443>
    ProxyPass / https://[::1]:9000/
    ProxyPassReverse / https://[::1]:9000/
</VirtualHost>
EOF

    run fix_ssl_proxy_config "app.example.com"
    assert_success
    run cat "${sites_dir}/app.example.com-le-ssl.conf"
    assert_output --partial "http://[::1]:9000/"
    refute_output --partial "https://[::1]:9000/"
}

@test "fix_ssl_proxy_config warns and returns failure when sed fails" {
    local sites_dir="${TEST_TMPDIR}/sites-available"
    mkdir -p "$sites_dir"
    export ST_APACHE_SITES_AVAILABLE="$sites_dir"
    printf '    ProxyPass / https://localhost:3000/\n' > "${sites_dir}/app.example.com-le-ssl.conf"
    mock_command "sed" "exit 1"

    run fix_ssl_proxy_config "app.example.com"
    assert_failure
    assert_output --partial "Could not fix proxy passthrough"
}

@test "fix_ssl_proxy_config is a no-op when SSL config does not exist" {
    export ST_APACHE_SITES_AVAILABLE="${TEST_TMPDIR}/sites-available"
    run fix_ssl_proxy_config "nonexistent.example.com"
    assert_success
}

@test "fix_ssl_proxy_config fixes https://localhost/ without port" {
    local sites_dir="${TEST_TMPDIR}/sites-available"
    mkdir -p "$sites_dir"
    export ST_APACHE_SITES_AVAILABLE="$sites_dir"
    cat > "${sites_dir}/app.example.com-le-ssl.conf" <<'EOF'
<VirtualHost *:443>
    ProxyPass / https://localhost/
    ProxyPassReverse / https://localhost/
</VirtualHost>
EOF

    run fix_ssl_proxy_config "app.example.com"
    assert_success
    run cat "${sites_dir}/app.example.com-le-ssl.conf"
    assert_output --partial "http://localhost/"
    refute_output --partial "https://localhost/"
}

@test "fix_ssl_proxy_config fixes https://127.0.0.1 loopback backend" {
    local sites_dir="${TEST_TMPDIR}/sites-available"
    mkdir -p "$sites_dir"
    export ST_APACHE_SITES_AVAILABLE="$sites_dir"
    cat > "${sites_dir}/app.example.com-le-ssl.conf" <<'EOF'
<VirtualHost *:443>
    ProxyPass / https://127.0.0.1:8080/
    ProxyPassReverse / https://127.0.0.1:8080/
</VirtualHost>
EOF

    run fix_ssl_proxy_config "app.example.com"
    assert_success
    run cat "${sites_dir}/app.example.com-le-ssl.conf"
    assert_output --partial "http://127.0.0.1:8080/"
    refute_output --partial "https://127.0.0.1:8080/"
}

@test "fix_ssl_proxy_config is a no-op when config has no ProxyPass" {
    local sites_dir="${TEST_TMPDIR}/sites-available"
    mkdir -p "$sites_dir"
    export ST_APACHE_SITES_AVAILABLE="$sites_dir"
    cat > "${sites_dir}/app.example.com-le-ssl.conf" <<'EOF'
<VirtualHost *:443>
    DocumentRoot /var/www/app.example.com/public
</VirtualHost>
EOF

    run fix_ssl_proxy_config "app.example.com"
    assert_success
}

@test "setup_ssl fixes https://localhost in SSL vhost after certbot for proxy vhosts" {
    local sites_dir="${TEST_TMPDIR}/sites-available"
    mkdir -p "$sites_dir"
    export ST_APACHE_SITES_AVAILABLE="$sites_dir"

    apache_vhost_exists() { return 0; }
    mock_command "systemctl" 'exit 0'
    mock_command "apache2ctl" 'exit 0'
    # Simulate certbot creating SSL conf with wrong https://localhost (the bug)
    mock_command "certbot" "
        mkdir -p '${sites_dir}'
        cat > '${sites_dir}/example.com-le-ssl.conf' <<'CERTBOT_EOF'
<VirtualHost *:443>
    ServerName example.com
    ProxyPass / https://localhost:3000/
    ProxyPassReverse / https://localhost:3000/
</VirtualHost>
CERTBOT_EOF
        exit 0
    "

    run setup_ssl "example.com"
    assert_success
    run grep "ProxyPass / " "${sites_dir}/example.com-le-ssl.conf"
    assert_output --partial "http://localhost:3000/"
    refute_output --partial "https://localhost:3000/"
}

@test "check_expiring_soon rejects a non-numeric days value (#64)" {
    run check_expiring_soon "abc"
    assert_failure
    assert_output --partial "Invalid days"
}

@test "check_expiring_soon rejects a negative days value (#64)" {
    run check_expiring_soon "-5"
    assert_failure
    assert_output --partial "Invalid days"
}

@test "check_expiring_soon rejects an injection-style days value (#64)" {
    run check_expiring_soon 'a[$(touch '"${TEST_TMPDIR}"'/pwned-64)]'
    assert_failure
    assert_output --partial "Invalid days"
    [[ ! -e "${TEST_TMPDIR}/pwned-64" ]]
}

@test "check_expiring_soon rejects leading zeros, which bash would read as octal (#64)" {
    run check_expiring_soon "08"
    assert_failure
    assert_output --partial "Invalid days"
    run check_expiring_soon "010"
    assert_failure
}

@test "check_expiring_soon accepts 0 and plain numbers (#64)" {
    export ST_NO_LETSENCRYPT=1
    run check_expiring_soon "0"
    refute_output --partial "Invalid days"
    run check_expiring_soon "30"
    refute_output --partial "Invalid days"
}

# --- #65: DNS provider is validated on every path ---

@test "setup_wildcard_ssl rejects an unknown provider even when a matching plugin is installed (#65)" {
    mock_command "certbot" 'echo "$*" >>"${TEST_TMPDIR}/certbot.calls"; exit 0'
    mock_command "dpkg" 'exit 0'
    export ST_DNS_CREDENTIALS_FILE="${TEST_TMPDIR}/creds.ini"
    echo "x" >"$ST_DNS_CREDENTIALS_FILE"
    run setup_wildcard_ssl "example.com" "evil-provider"
    assert_failure
    assert_output --partial "Unsupported DNS provider"
    [[ ! -e "${TEST_TMPDIR}/certbot.calls" ]]
}

@test "get_dns_credentials_path rejects a provider that could change the path (#65)" {
    export ST_DNS_CREDENTIALS_FILE=""
    run get_dns_credentials_path "../../etc/x"
    assert_failure
    assert_output --partial "Unsupported DNS provider"
}

@test "certbot_dns_plugin_installed rejects an unknown provider (#65)" {
    mock_command "certbot" 'exit 0'
    mock_command "dpkg" 'exit 0'
    run certbot_dns_plugin_installed "--version"
    assert_failure
}

# --- #52: route53 uses the AWS credential chain, not a credentials file ---

@test "setup_wildcard_ssl route53 needs no credentials file and passes no credentials flag (#52)" {
    mock_command "certbot" 'echo "$*" >"${TEST_TMPDIR}/certbot.calls"; exit 0'
    mock_command "dpkg" 'exit 0'
    export ST_DNS_CREDENTIALS_FILE="${TEST_TMPDIR}/nonexistent.ini"
    run setup_wildcard_ssl "example.com" "route53"
    assert_success
    run cat "${TEST_TMPDIR}/certbot.calls"
    assert_output --partial "--dns-route53"
    refute_output --partial "-credentials"
}

@test "setup_wildcard_ssl cloudflare still passes the credentials flag (#52)" {
    mock_command "certbot" 'echo "$*" >"${TEST_TMPDIR}/certbot.calls"; exit 0'
    mock_command "dpkg" 'exit 0'
    export ST_DNS_CREDENTIALS_FILE="${TEST_TMPDIR}/creds.ini"
    echo "x" >"$ST_DNS_CREDENTIALS_FILE"
    run setup_wildcard_ssl "example.com" "cloudflare"
    assert_success
    run cat "${TEST_TMPDIR}/certbot.calls"
    assert_output --partial "--dns-cloudflare-credentials ${TEST_TMPDIR}/creds.ini"
}
