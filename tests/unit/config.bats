#!/usr/bin/env bats

load ../test_helper

setup() {
    TEST_TMPDIR="$(mktemp -d)"
    export TEST_TMPDIR NO_COLOR=1
    export ST_CONFIG_FILE="${TEST_TMPDIR}/config"
    export ST_CREDENTIAL_DIR="${TEST_TMPDIR}/credentials"
    export ST_AUDIT_LOG="${TEST_TMPDIR}/audit.log"
    export ST_BACKUP_DIR="${TEST_TMPDIR}/backups"
    mkdir -p "${ST_CREDENTIAL_DIR}" "${ST_BACKUP_DIR}"
    source_lib "config"
}

teardown() {
    [[ -d "${TEST_TMPDIR:-}" ]] && rm -rf "$TEST_TMPDIR"
}

@test "load_config succeeds with no config file" {
    run load_config
    assert_success
}

@test "load_config loads values from config file" {
    echo 'ST_PASSWORD_LENGTH=30' > "$ST_CONFIG_FILE"
    chmod 600 "$ST_CONFIG_FILE"

    source_lib "config"
    load_config

    assert_equal "$ST_PASSWORD_LENGTH" "30"
}

@test "load_config skips ownership checks for non-root users" {
    echo 'ST_PASSWORD_LENGTH=30' > "$ST_CONFIG_FILE"
    chmod 644 "$ST_CONFIG_FILE"

    # Non-root: ownership/permission checks are skipped, config loads normally
    run load_config
    assert_success
}

@test "validate_config resets bad password length" {
    ST_PASSWORD_LENGTH=5
    validate_config
    assert_equal "$ST_PASSWORD_LENGTH" "25"
}

@test "validate_config resets bad min password length" {
    ST_PASSWORD_MIN_LENGTH=3
    validate_config
    assert_equal "$ST_PASSWORD_MIN_LENGTH" "12"
}

@test "validate_config resets bad backup retention" {
    ST_BACKUP_RETENTION_DAYS=999
    validate_config
    assert_equal "$ST_BACKUP_RETENTION_DAYS" "30"
}

@test "validate_config resets an invalid ST_WEBSERVER value to apache" {
    ST_WEBSERVER="httpd"
    validate_config
    assert_equal "$ST_WEBSERVER" "apache"
}

@test "validate_config accepts ST_WEBSERVER=nginx" {
    ST_WEBSERVER="nginx"
    validate_config
    assert_equal "$ST_WEBSERVER" "nginx"
}

@test "validate_config accepts valid values" {
    ST_PASSWORD_LENGTH=20
    ST_PASSWORD_MIN_LENGTH=12
    ST_BACKUP_RETENTION_DAYS=60
    run validate_config
    assert_success
}

@test "show_config displays configuration" {
    run show_config
    assert_success
    assert_output --partial "Credentials:"
    assert_output --partial "PHP version:"
    assert_output --partial "Auto-backup:"
}

@test "default values are set" {
    assert_equal "$ST_DEFAULT_PHP_VERSION" "8.3"
    assert_equal "$ST_DEFAULT_CHARSET" "utf8mb4"
    assert_equal "$ST_PASSWORD_LENGTH" "25"
    assert_equal "$ST_AUTO_BACKUP" "true"
}

# --- issue #49: dead settings and documented defaults ---

@test "ST_DEFAULT_DOCROOT_PATTERN is not defined because nothing reads it (#49)" {
    run grep -rn "ST_DEFAULT_DOCROOT_PATTERN" "${PROJECT_ROOT}/lib" "${PROJECT_ROOT}/bin" "${PROJECT_ROOT}/README.md" "${PROJECT_ROOT}/conf"
    assert_failure
}

@test "ST_MONITORED_SERVICES is not referenced anywhere (#49)" {
    run grep -rn "ST_MONITORED_SERVICES" "${PROJECT_ROOT}/lib" "${PROJECT_ROOT}/bin" "${PROJECT_ROOT}/tests/unit/cli.bats" "${PROJECT_ROOT}/README.md" "${PROJECT_ROOT}/conf"
    assert_failure
}

@test "ST_CERTBOT_EMAIL defaults to empty and the README says so (#49)" {
    [[ -z "$ST_CERTBOT_EMAIL" ]]
    run grep -F '| `ST_CERTBOT_EMAIL` |' "${PROJECT_ROOT}/README.md"
    assert_success
    refute_output --partial '`admin@example.com`'
    assert_output --partial 'webmaster@<domain>'
}

@test "the config templates show the real ST_CERTBOT_EMAIL default (#49)" {
    run grep -n "ST_CERTBOT_EMAIL" "${PROJECT_ROOT}/conf/server-tools.conf.example" "${PROJECT_ROOT}/lib/install.sh"
    assert_success
    refute_output --partial "admin@example.com"
    assert_output --partial 'ST_CERTBOT_EMAIL=""'
}
