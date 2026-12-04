#!/usr/bin/env bats

load ../test_helper

setup() {
    TEST_TMPDIR="$(mktemp -d)"
    export TEST_TMPDIR NO_COLOR=1
    export ST_CONFIG_FILE="${TEST_TMPDIR}/config"
    export ST_CREDENTIAL_DIR="${TEST_TMPDIR}/credentials"
    export ST_AUDIT_LOG="${TEST_TMPDIR}/audit.log"
    export ST_BACKUP_DIR="${TEST_TMPDIR}/backups"
    export ST_DB_BACKUP_DIR="${TEST_TMPDIR}/db-backups"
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
    export ST_APACHE_LOG_DIR="${TEST_TMPDIR}/apache-logs"
    export ST_NGINX_LOG_DIR="${TEST_TMPDIR}/nginx-logs"
    export ST_MYSQL_LOG_FILE="${TEST_TMPDIR}/mysql-error.log"
    export ST_LOG_LINES=50
    export ST_DNS_PROVIDER=""
    export ST_DNS_CREDENTIALS_FILE=""
    export ST_DEFAULT_CHARSET="utf8mb4"
    export ST_DEFAULT_COLLATION="utf8mb4_unicode_ci"
    mkdir -p "${ST_CREDENTIAL_DIR}" "${ST_BACKUP_DIR}" "${ST_DB_BACKUP_DIR}" "${ST_APACHE_LOG_DIR}" "${ST_NGINX_LOG_DIR}"
    source_lib "cli"
}

teardown() {
    [[ -d "${TEST_TMPDIR:-}" ]] && rm -rf "$TEST_TMPDIR"
}

# =============================================================================
# CLI HELPERS
# =============================================================================

@test "cli_usage prints usage and exits with 1" {
    run cli_usage "db create" "--name <db> --user <user>"
    assert_failure
    assert_output "Usage: server-tools db create --name <db> --user <user>"
}

# =============================================================================
# DATABASE CLI - help and argument validation
# =============================================================================

@test "cli_database shows help when no action given" {
    run cli_database
    assert_success
    assert_output --partial "Usage: server-tools db"
    assert_output --partial "create"
    assert_output --partial "backup"
    assert_output --partial "restore"
}

@test "cli_database shows help with --help flag" {
    run cli_database --help
    assert_success
    assert_output --partial "Usage: server-tools db"
}

@test "cli_database create fails without required args" {
    run cli_database create
    assert_failure
    assert_output --partial "Usage: server-tools db create"
}

@test "cli_database create fails without --user" {
    run cli_database create --name mydb
    assert_failure
    assert_output --partial "Usage: server-tools db create"
}

@test "cli_database create uses ST_DB_PASSWORD when --password is omitted (#45)" {
    create_database() { printf '%s' "$3" >"${TEST_TMPDIR}/received_pw"; }
    export ST_DB_PASSWORD="envSecretDbPw1"
    run cli_database create --name mydb --user myuser
    assert_success
    run cat "${TEST_TMPDIR}/received_pw"
    assert_output "envSecretDbPw1"
}

@test "cli_database create prefers --password over ST_DB_PASSWORD (#45)" {
    create_database() { printf '%s' "$3" >"${TEST_TMPDIR}/received_pw"; }
    export ST_DB_PASSWORD="envSecretDbPw1"
    run cli_database create --name mydb --user myuser --password cliPw2
    assert_success
    run cat "${TEST_TMPDIR}/received_pw"
    assert_output "cliPw2"
}

@test "cli_user set-password uses ST_USER_PASSWORD when --password is omitted (#45)" {
    set_user_password() { printf '%s' "$2" >"${TEST_TMPDIR}/received_pw"; }
    export ST_USER_PASSWORD="envSecretUserPw1"
    run cli_user set-password --username alice
    assert_success
    run cat "${TEST_TMPDIR}/received_pw"
    assert_output "envSecretUserPw1"
}

@test "cli_database delete fails without --name" {
    run cli_database delete
    assert_failure
    assert_output --partial "Usage: server-tools db delete"
}

@test "cli_database backup fails without --name" {
    run cli_database backup
    assert_failure
    assert_output --partial "Usage: server-tools db backup"
}

@test "cli_database restore fails without required args" {
    run cli_database restore --name mydb
    assert_failure
    assert_output --partial "Usage: server-tools db restore"
}

@test "cli_database import fails without required args" {
    run cli_database import --file dump.sql
    assert_failure
    assert_output --partial "Usage: server-tools db import"
}

@test "cli_database export fails without --name" {
    run cli_database export
    assert_failure
    assert_output --partial "Usage: server-tools db export"
}

@test "cli_database info fails without --name" {
    run cli_database info
    assert_failure
    assert_output --partial "Usage: server-tools db info"
}

@test "cli_database grant fails without required args" {
    run cli_database grant --name mydb
    assert_failure
    assert_output --partial "Usage: server-tools db grant"
}

@test "cli_database grants fails without --user" {
    run cli_database grants
    assert_failure
    assert_output --partial "Usage: server-tools db grants"
}

@test "cli_database rejects unknown action" {
    run cli_database nonexistent
    assert_failure
    assert_output --partial "Unknown db action"
}

# =============================================================================
# VHOST CLI
# =============================================================================

@test "cli_vhost shows help when no action given" {
    run cli_vhost
    assert_success
    assert_output --partial "Usage: server-tools vhost"
    assert_output --partial "create"
    assert_output --partial "delete"
    assert_output --partial "redirect"
}

@test "cli_vhost create fails without --domain" {
    run cli_vhost create
    assert_failure
    assert_output --partial "Usage: server-tools vhost create"
}

@test "cli_vhost delete fails without --domain" {
    run cli_vhost delete
    assert_failure
    assert_output --partial "Usage: server-tools vhost delete"
}

@test "cli_vhost php fails without required args" {
    run cli_vhost php --domain example.com
    assert_failure
    assert_output --partial "Usage: server-tools vhost php"
}

@test "cli_vhost info fails without --domain" {
    run cli_vhost info
    assert_failure
    assert_output --partial "Usage: server-tools vhost info"
}

@test "cli_vhost redirect fails without required args" {
    run cli_vhost redirect --from old.com
    assert_failure
    assert_output --partial "Usage: server-tools vhost redirect"
}

@test "cli_vhost rejects unknown action" {
    run cli_vhost nonexistent
    assert_failure
    assert_output --partial "Unknown vhost action"
}

# =============================================================================
# SSL CLI
# =============================================================================

@test "cli_ssl shows help when no action given" {
    run cli_ssl
    assert_success
    assert_output --partial "Usage: server-tools ssl"
    assert_output --partial "create"
    assert_output --partial "wildcard"
}

@test "cli_ssl create fails without --domain" {
    run cli_ssl create
    assert_failure
    assert_output --partial "Usage: server-tools ssl create"
}

@test "cli_ssl delete fails without --domain" {
    run cli_ssl delete
    assert_failure
    assert_output --partial "Usage: server-tools ssl delete"
}

@test "cli_ssl wildcard fails without --domain" {
    run cli_ssl wildcard
    assert_failure
    assert_output --partial "Usage: server-tools ssl wildcard"
}

@test "cli_ssl rejects unknown action" {
    run cli_ssl nonexistent
    assert_failure
    assert_output --partial "Unknown ssl action"
}

# =============================================================================
# CRON CLI
# =============================================================================

@test "cli_cron shows help when no action given" {
    run cli_cron
    assert_success
    assert_output --partial "Usage: server-tools cron"
    assert_output --partial "add"
    assert_output --partial "remove"
}

@test "cli_cron add fails without required args" {
    run cli_cron add --schedule "0 4 * * *" --command "/bin/true"
    assert_failure
    assert_output --partial "Usage: server-tools cron add"
}

@test "cli_cron remove fails without --name" {
    run cli_cron remove
    assert_failure
    assert_output --partial "Usage: server-tools cron remove"
}

@test "cli_cron rejects unknown action" {
    run cli_cron nonexistent
    assert_failure
    assert_output --partial "Unknown cron action"
}

# =============================================================================
# LOGS CLI
# =============================================================================

@test "cli_logs shows help when no action given" {
    run cli_logs
    assert_success
    assert_output --partial "Usage: server-tools logs"
    assert_output --partial "apache"
    assert_output --partial "mysql"
    assert_output --partial "search"
}

@test "cli_logs search fails without --pattern" {
    run cli_logs search
    assert_failure
    assert_output --partial "Usage: server-tools logs search"
}

@test "cli_logs rejects unknown action" {
    run cli_logs nonexistent
    assert_failure
    assert_output --partial "Unknown logs action"
}

# =============================================================================
# FIREWALL CLI
# =============================================================================

@test "cli_firewall shows help when no action given" {
    run cli_firewall
    assert_success
    assert_output --partial "Usage: server-tools firewall"
    assert_output --partial "status"
    assert_output --partial "allow"
    assert_output --partial "deny"
}

@test "cli_firewall allow fails without --port" {
    run cli_firewall allow
    assert_failure
    assert_output --partial "Usage: server-tools firewall allow"
}

@test "cli_firewall deny fails without --port" {
    run cli_firewall deny
    assert_failure
    assert_output --partial "Usage: server-tools firewall deny"
}

@test "cli_firewall rejects unknown action" {
    run cli_firewall nonexistent
    assert_failure
    assert_output --partial "Unknown firewall action"
}

# =============================================================================
# FAIL2BAN CLI
# =============================================================================

@test "cli_fail2ban shows help when no action given" {
    run cli_fail2ban
    assert_success
    assert_output --partial "Usage: server-tools fail2ban"
    assert_output --partial "status"
    assert_output --partial "banned"
    assert_output --partial "unban"
}

@test "cli_fail2ban unban fails without --ip" {
    run cli_fail2ban unban
    assert_failure
    assert_output --partial "Usage: server-tools fail2ban unban"
}

@test "cli_fail2ban rejects unknown action" {
    run cli_fail2ban nonexistent
    assert_failure
    assert_output --partial "Unknown fail2ban action"
}

# =============================================================================
# CLI ARGUMENT ROUTING (mocked operations)
# =============================================================================

@test "cli_database create routes to create_database with parsed args" {
    # Override create_database to capture args
    create_database() { echo "CALLED: db=$1 user=$2 pass=$3"; }
    export -f create_database

    run cli_database create --name testdb --user testuser --password secret123
    assert_success
    assert_output "CALLED: db=testdb user=testuser pass=secret123"
}

@test "cli_database backup routes to backup_database" {
    backup_database() { echo "BACKUP: $1"; }
    export -f backup_database

    run cli_database backup --name mydb
    assert_success
    assert_output "BACKUP: mydb"
}

@test "cli_database grant routes to correct level" {
    grant_user_readonly() { echo "READONLY: db=$1 user=$2"; }
    export -f grant_user_readonly

    run cli_database grant --name mydb --user reader --level readonly
    assert_success
    assert_output "READONLY: db=mydb user=reader"
}

@test "cli_database grant routes readwrite level" {
    grant_user_readwrite() { echo "READWRITE: db=$1 user=$2"; }
    export -f grant_user_readwrite

    run cli_database grant --name mydb --user writer --level readwrite
    assert_success
    assert_output "READWRITE: db=mydb user=writer"
}

@test "cli_database grant rejects invalid level" {
    run cli_database grant --name mydb --user u --level superadmin
    assert_failure
    assert_output --partial "Invalid grant level"
}

@test "cli_vhost create routes with parsed args" {
    create_vhost() { echo "VHOST: domain=$1 aliases=$2 php=$3"; }
    export -f create_vhost

    run cli_vhost create --domain example.com --php 8.3 --aliases "www.example.com"
    assert_success
    assert_output "VHOST: domain=example.com aliases=www.example.com php=8.3"
}

@test "cli_vhost create passes --force and --no-welcome" {
    create_vhost() { echo "VHOST: domain=$1 no_welcome=$5 force=${10}"; }
    export -f create_vhost

    run cli_vhost create --domain example.com --force --no-welcome
    assert_success
    assert_output "VHOST: domain=example.com no_welcome=true force=true"
}

@test "cli_vhost create defaults to welcome page and no force" {
    create_vhost() { echo "VHOST: no_welcome=$5 force=${10}"; }
    export -f create_vhost

    run cli_vhost create --domain example.com
    assert_success
    assert_output "VHOST: no_welcome=false force=false"
}

@test "cli_vhost harden routes a single domain" {
    harden_domain_dirs() { echo "HARDEN: $1"; }
    export -f harden_domain_dirs

    run cli_vhost harden --domain example.com
    assert_success
    assert_output "HARDEN: example.com"
}

@test "cli_vhost harden --all routes to all domains" {
    harden_all_domains() { echo "HARDEN ALL"; }
    export -f harden_all_domains

    run cli_vhost harden --all
    assert_success
    assert_output "HARDEN ALL"
}

@test "cli_vhost harden requires --domain or --all" {
    run cli_vhost harden
    assert_failure
    assert_output --partial "Usage: server-tools vhost harden"
}

@test "cli_vhost harden refuses --all together with --domain" {
    harden_all_domains() { echo "HARDEN ALL"; }
    harden_domain_dirs() { echo "HARDEN: $1"; }
    export -f harden_all_domains harden_domain_dirs

    run cli_vhost harden --all --domain example.com
    assert_failure
    assert_output --partial "Usage: server-tools vhost harden"
    refute_output --partial "HARDEN"
}

@test "cli_vhost harden passes --dry-run on" {
    harden_domain_dirs() { echo "HARDEN: $1 dry=$2"; }
    harden_all_domains() { echo "HARDEN ALL dry=$1"; }
    export -f harden_domain_dirs harden_all_domains

    run cli_vhost harden --domain example.com --dry-run
    assert_output "HARDEN: example.com dry=true"
    run cli_vhost harden --all --dry-run
    assert_output "HARDEN ALL dry=true"
}

@test "cli_vhost harden rejects unknown options instead of changing anything" {
    harden_all_domains() { echo "HARDEN ALL"; }
    export -f harden_all_domains

    run cli_vhost harden --all --dryrun
    assert_failure
    refute_output --partial "HARDEN ALL"
}

@test "cli_vhost redirect routes with parsed args" {
    create_redirect() { echo "REDIRECT: from=$1 to=$2 code=$3"; }
    export -f create_redirect

    run cli_vhost redirect --from old.com --to https://new.com --code 302
    assert_success
    assert_output "REDIRECT: from=old.com to=https://new.com code=302"
}

@test "cli_ssl create routes with parsed args" {
    setup_ssl() { echo "SSL: domain=$1 email=$2"; }
    export -f setup_ssl

    run cli_ssl create --domain example.com --email test@example.com
    assert_success
    assert_output "SSL: domain=example.com email=test@example.com"
}

@test "cli_firewall allow routes with parsed args" {
    allow_port() { echo "ALLOW: port=$1 proto=$2"; }
    export -f allow_port

    run cli_firewall allow --port 8080 --proto tcp
    assert_success
    assert_output "ALLOW: port=8080 proto=tcp"
}

@test "cli_fail2ban unban routes with parsed IP" {
    unban_ip() { echo "UNBAN: $1"; }
    export -f unban_ip

    run cli_fail2ban unban --ip 192.168.1.100
    assert_success
    assert_output "UNBAN: 192.168.1.100"
}

@test "cli_logs search routes with parsed args" {
    search_logs() { echo "SEARCH: pattern=$1 lines=$2"; }
    export -f search_logs

    run cli_logs search --pattern "error" --lines 100
    assert_success
    assert_output "SEARCH: pattern=error lines=100"
}

@test "cli_cron add routes with parsed args" {
    add_cron() { echo "CRON: schedule=$1 command=$2 name=$3"; }
    export -f add_cron

    run cli_cron add --schedule "0 4 * * *" --command "/usr/local/bin/backup.sh" --name "daily-backup"
    assert_success
    assert_output "CRON: schedule=0 4 * * * command=/usr/local/bin/backup.sh name=daily-backup"
}

# =============================================================================
# AUTO-CONFIRM (--yes flag)
# =============================================================================

@test "confirm returns true when ST_AUTO_CONFIRM is set" {
    export ST_AUTO_CONFIRM="true"
    run confirm "Delete everything?"
    assert_success
}

@test "confirm requires input when ST_AUTO_CONFIRM is not set" {
    unset ST_AUTO_CONFIRM
    # Pipe 'n' to simulate user declining
    run bash -c 'source "'"${PROJECT_ROOT}"'/lib/core.sh" && echo "n" | confirm "Continue?"'
    assert_failure
}

# =============================================================================
# LOGS CLI - webserver-neutral actions (#28)
# =============================================================================

@test "cli_logs webserver-errors reads the Nginx log with ST_WEBSERVER=nginx" {
    export ST_WEBSERVER=nginx
    echo "[error] nginx boom" > "${ST_NGINX_LOG_DIR}/error.log"

    run cli_logs webserver-errors --lines 5
    assert_success
    assert_output --partial "Nginx Errors (global)"
    assert_output --partial "nginx boom"
}

@test "cli_logs webserver reads the Nginx access log with ST_WEBSERVER=nginx" {
    export ST_WEBSERVER=nginx
    echo "GET /nginx-hit" > "${ST_NGINX_LOG_DIR}/access.log"

    run cli_logs webserver --lines 5
    assert_success
    assert_output --partial "Nginx Access (global)"
    assert_output --partial "nginx-hit"
}

@test "cli_logs apache-errors alias follows ST_WEBSERVER=nginx" {
    export ST_WEBSERVER=nginx
    echo "[error] nginx boom" > "${ST_NGINX_LOG_DIR}/error.log"

    run cli_logs apache-errors --lines 5
    assert_success
    assert_output --partial "nginx boom"
}

@test "cli_logs apache-errors still reads Apache logs by default" {
    unset ST_WEBSERVER
    echo "[error] apache boom" > "${ST_APACHE_LOG_DIR}/error.log"

    run cli_logs apache-errors --lines 5
    assert_success
    assert_output --partial "Apache Errors (global)"
    assert_output --partial "apache boom"
}

@test "cli_logs help lists the webserver actions" {
    run cli_logs --help
    assert_success
    assert_output --partial "webserver-errors"
}

# --- CLI wiring of the options added for #34, #35 and #58 ---

@test "cli_vhost delete keeps the site files by default (issue #34)" {
    delete_vhost() { echo "delete domain=$1 remove_files=$2"; }
    run cli_vhost delete --domain example.com
    assert_success
    assert_output "delete domain=example.com remove_files=false"
}

@test "cli_vhost delete --remove-files passes the explicit opt-in (issue #34)" {
    delete_vhost() { echo "delete domain=$1 remove_files=$2"; }
    run cli_vhost delete --domain example.com --remove-files
    assert_success
    assert_output "delete domain=example.com remove_files=true"
}

@test "--yes does not imply --remove-files (issue #34)" {
    export ST_AUTO_CONFIRM=true
    delete_vhost() { echo "delete domain=$1 remove_files=$2"; }
    run cli_vhost delete --domain example.com
    assert_output "delete domain=example.com remove_files=false"
}

@test "cli_cron remove passes --name as the job name (issue #35)" {
    remove_cron() { echo "remove name=$1"; }
    run cli_cron remove --name nightly
    assert_success
    assert_output "remove name=nightly"
}

@test "cli_cron remove still accepts --pattern as the job name and warns (issue #35)" {
    remove_cron() { echo "remove name=$1"; }
    run cli_cron remove --pattern nightly
    assert_success
    assert_output --partial "remove name=nightly"
    assert_output --partial "deprecated"
}

@test "vhost help documents --remove-files and cron help documents --name (issues #34, #35)" {
    run cli_vhost --help
    assert_output --partial "--remove-files"
    run cli_cron --help
    assert_output --partial "--name <job-name>"
}

# bin/server-tools needs root, so its global flag loop is cut out of the script
# and run on its own
@test "the global --allow-no-backup flag sets ST_ALLOW_NO_BACKUP (issue #58)" {
    local parse
    parse=$(sed -n '/^args=()/,/^set -- /p' "${PROJECT_ROOT}/bin/server-tools")
    [[ -n "$parse" ]]
    run bash -c 'code=$1; unset ST_ALLOW_NO_BACKUP ST_AUTO_CONFIRM; set -- --allow-no-backup --yes cron list; eval "$code"; echo "$ST_ALLOW_NO_BACKUP $ST_AUTO_CONFIRM $*"' _ "$parse"
    assert_success
    assert_output "true true cron list"
}

@test "ST_ALLOW_NO_BACKUP stays unset without the --allow-no-backup flag (issue #58)" {
    local parse
    parse=$(sed -n '/^args=()/,/^set -- /p' "${PROJECT_ROOT}/bin/server-tools")
    run bash -c 'code=$1; unset ST_ALLOW_NO_BACKUP; set -- --yes cron list; eval "$code"; echo "[${ST_ALLOW_NO_BACKUP:-unset}] $*"' _ "$parse"
    assert_success
    assert_output "[unset] cron list"
}

# --- review round 1: --password-stdin ---

@test "cli_database create reads the password from stdin with --password-stdin (#45)" {
    create_database() { printf '%s' "$3" >"${TEST_TMPDIR}/received_pw"; }
    run cli_database create --name mydb --user myuser --password-stdin <<<"stdinSecretPw9"
    assert_success
    run cat "${TEST_TMPDIR}/received_pw"
    assert_output "stdinSecretPw9"
}

@test "cli_user set-password reads the password from stdin with --password-stdin (#45)" {
    set_user_password() { printf '%s' "$2" >"${TEST_TMPDIR}/received_pw"; }
    run cli_user set-password --username alice --password-stdin <<<"stdinSecretPw9"
    assert_success
    run cat "${TEST_TMPDIR}/received_pw"
    assert_output "stdinSecretPw9"
}


# --- review round 2: --password-stdin without a password ---

@test "cli_database create fails when --password-stdin gets no password (#45)" {
    create_database() { echo called >"${TEST_TMPDIR}/called"; }
    export ST_DB_PASSWORD="fallbackFromEnv1"
    run cli_database create --name mydb --user myuser --password-stdin </dev/null
    assert_failure
    assert_output --partial "no password"
    [[ ! -e "${TEST_TMPDIR}/called" ]]
}

@test "cli_user set-password fails when --password-stdin gets no password (#45)" {
    set_user_password() { echo called >"${TEST_TMPDIR}/called"; }
    export ST_USER_PASSWORD="fallbackFromEnv1"
    run cli_user set-password --username alice --password-stdin </dev/null
    assert_failure
    assert_output --partial "no password"
    [[ ! -e "${TEST_TMPDIR}/called" ]]
}

# =============================================================================
# PER-ACTION --help, unknown options and missing values (issue #51)
# =============================================================================

@test "cli_database delete --help exits 0 with usage and does not delete (#51)" {
    delete_database() { echo "RAN delete"; }
    delete_database_keep_user() { echo "RAN delete"; }
    run cli_database delete --help
    assert_success
    assert_output --partial "Usage: server-tools db delete"
    refute_output --partial "RAN delete"
}

@test "cli_database delete -h exits 0 with usage (#51)" {
    run cli_database delete -h
    assert_success
    assert_output --partial "Usage: server-tools db delete"
}

@test "cli_database backup-all --help exits 0 with usage and does not back up (#51)" {
    backup_all_databases() { echo "RAN backup-all"; }
    run cli_database backup-all --help
    assert_success
    assert_output --partial "Usage: server-tools db backup-all"
    refute_output --partial "RAN backup-all"
}

@test "cli_cron list --help exits 0 with usage and does not list (#51)" {
    list_crons() { echo "RAN list"; }
    run cli_cron list --help
    assert_success
    assert_output --partial "Usage: server-tools cron list"
    refute_output --partial "RAN list"
}

@test "cli_cron list rejects an unknown option instead of listing (#51)" {
    list_crons() { echo "RAN list"; }
    run cli_cron list --bogus
    assert_failure
    assert_output --partial "Unknown option"
    refute_output --partial "RAN list"
}

@test "cli_vhost audit --help exits 0 with usage (#51)" {
    run cli_vhost audit --help
    assert_success
    assert_output --partial "Usage: server-tools vhost audit"
}

@test "cli_database create rejects an unknown option (typo) and does not run (#51)" {
    create_database() { echo "RAN create_database"; }
    run cli_database create --name mydb --user u --nmae x
    assert_failure
    assert_output --partial "Unknown option"
    refute_output --partial "RAN create_database"
}

@test "cli_database create gives a clear message when --name has no value, not an unbound-variable crash (#51)" {
    create_database() { echo "RAN create_database"; }
    run timeout 10 bash -c 'set -euo pipefail; source "'"${PROJECT_ROOT}"'/lib/cli.sh"; cli_database create --name'
    assert_failure
    assert_output --partial "requires a value"
    refute_output --partial "unbound variable"
    refute_output --partial "RAN create_database"
}

# install/uninstall --help must not start the (un)installation (issue #51, owner comment)
@test "install --help exits 0 with usage and does not install (#51)" {
    run bash "${PROJECT_ROOT}/bin/server-tools" install --help
    assert_success
    assert_output --partial "Usage: server-tools install"
}

@test "uninstall --help exits 0 with usage and does not uninstall (#51)" {
    run bash "${PROJECT_ROOT}/bin/server-tools" uninstall --help
    assert_success
    assert_output --partial "Usage: server-tools uninstall"
}

@test "install rejects an unknown argument before dispatching (#51)" {
    run bash "${PROJECT_ROOT}/bin/server-tools" install --bogus
    assert_failure
    assert_output --partial "Unknown option"
    refute_output --partial "must be run as root"
}

# Every action of every command group handles --help and rejects unknown options
_all_cli_actions() {
    cat <<'EOF'
cli_database create
cli_database create-for-user
cli_database delete
cli_database backup
cli_database backup-all
cli_database restore
cli_database import
cli_database export
cli_database list
cli_database info
cli_database grant
cli_database grants
cli_vhost create
cli_vhost harden
cli_vhost delete
cli_vhost list
cli_vhost php
cli_vhost info
cli_vhost redirect
cli_vhost audit
cli_ssl create
cli_ssl delete
cli_ssl wildcard
cli_ssl list
cli_ssl check
cli_ssl renew
cli_cron add
cli_cron remove
cli_cron list
cli_logs mysql
cli_logs audit
cli_logs search
cli_firewall status
cli_firewall allow
cli_firewall deny
cli_fail2ban status
cli_fail2ban banned
cli_fail2ban unban
cli_user create
cli_user delete
cli_user list
cli_user add-key
cli_user set-password
cli_user info
EOF
}

@test "every CLI action prints its usage and exits 0 for --help (#51)" {
    local fn action
    while read -r fn action; do
        run "$fn" "$action" --help
        [[ "$status" -eq 0 ]] || { echo "$fn $action --help: exit $status: $output" >&2; false; }
        [[ "$output" == *"Usage:"* ]] || { echo "$fn $action --help: no usage: $output" >&2; false; }
    done < <(_all_cli_actions)
}

@test "every CLI action rejects an unknown option with a usage error (#51)" {
    local fn action
    while read -r fn action; do
        run "$fn" "$action" --bogus-option
        [[ "$status" -ne 0 ]] || { echo "$fn $action --bogus-option: accepted" >&2; false; }
        [[ "$output" == *"Unknown option"* ]] || { echo "$fn $action --bogus-option: $output" >&2; false; }
    done < <(_all_cli_actions)
}

@test "no CLI option loop swallows unknown flags any more (#51)" {
    run grep -nE '^\s*\*\) shift ;;' "${PROJECT_ROOT}/lib/cli.sh"
    assert_failure
}

@test "a -h or --help that is the value of an option does not skip the root check (#51)" {
    [[ "$EUID" -ne 0 ]] || skip "checks the non-root path"
    local args parts
    for args in "logs search --pattern -h" "logs search --pattern --help" "cron add --name t --schedule * --command -h" "user add-key --username x --key -h" "db info --name -h"; do
        read -ra parts <<<"$args"
        run bash "${PROJECT_ROOT}/bin/server-tools" "${parts[@]}"
        assert_failure
        assert_output --partial "must be run as root"
    done
}

@test "an empty command word never counts as a help request (#51)" {
    [[ "$EUID" -ne 0 ]] || skip "checks the non-root path"
    run bash "${PROJECT_ROOT}/bin/server-tools" "" x -h
    assert_failure
    assert_output --partial "must be run as root"
}

@test "--help of an action needs neither root nor dependencies (#51)" {
    [[ "$EUID" -ne 0 ]] || skip "checks the non-root path"
    local args
    for args in "db create" "vhost create" "ssl create" "cron list" "firewall status" "fail2ban status" "user create" "logs search" "status"; do
        # shellcheck disable=SC2086
        run bash "${PROJECT_ROOT}/bin/server-tools" $args --help
        [[ "$status" -eq 0 ]] || { echo "$args --help: exit $status: $output" >&2; false; }
        refute_output --partial "must be run as root"
    done
}

# --- issue #49: dead settings ---

@test "the dead --quiet flag is gone from the help text and the flag loop (#49)" {
    run grep -nE -- '--quiet|ST_QUIET' "${PROJECT_ROOT}/bin/server-tools"
    assert_failure
}

@test "--quiet is no longer swallowed as a global flag (#49)" {
    local parse
    parse=$(sed -n '/^args=()/,/^set -- /p' "${PROJECT_ROOT}/bin/server-tools")
    run bash -c 'code=$1; unset ST_QUIET; set -- --quiet cron list; eval "$code"; echo "[${ST_QUIET:-unset}] $*"' _ "$parse"
    assert_success
    assert_output "[unset] --quiet cron list"
}
