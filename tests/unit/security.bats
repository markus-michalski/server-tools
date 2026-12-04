#!/usr/bin/env bats

load ../test_helper

setup() {
    TEST_TMPDIR="$(mktemp -d)"
    export TEST_TMPDIR NO_COLOR=1
    export ST_CONFIG_FILE="${TEST_TMPDIR}/config"
    export ST_CREDENTIAL_DIR="${TEST_TMPDIR}/credentials"
    export ST_AUDIT_LOG="${TEST_TMPDIR}/audit.log"
    export ST_BACKUP_DIR="${TEST_TMPDIR}/backups"
    export ST_ALLOWED_DOCROOT_PATHS="/var/www:/srv/www"
    export ST_PASSWORD_MIN_LENGTH=12
    export ST_PASSWORD_LENGTH=25
    export ST_AUDIT_LOGGING=true
    mkdir -p "${ST_CREDENTIAL_DIR}" "${ST_BACKUP_DIR}"
    source_lib "security"
}

teardown() {
    [[ -d "${TEST_TMPDIR:-}" ]] && rm -rf "$TEST_TMPDIR"
}

# --- Domain validation ---

@test "validate_input accepts valid domain" {
    run validate_input "example.com" "domain"
    assert_success
}

@test "validate_input accepts subdomain" {
    run validate_input "sub.example.com" "domain"
    assert_success
}

@test "validate_input rejects domain with path traversal" {
    run validate_input "../etc/passwd" "domain"
    assert_failure
}

@test "validate_input rejects domain with spaces" {
    run validate_input "exam ple.com" "domain"
    assert_failure
}

@test "validate_input rejects empty domain" {
    run validate_input "" "domain"
    assert_failure
}

@test "validate_input rejects a single-label domain (#65)" {
    run validate_input "localhost" "domain"
    assert_failure
}

@test "validate_input rejects a bare TLD (#65)" {
    run validate_input "com" "domain"
    assert_failure
}

@test "validate_input accepts the shortest valid domain, two labels (#65)" {
    run validate_input "example.com" "domain"
    assert_success
}

@test "validate_input tells why a single-label domain is refused (#65)" {
    run validate_input "localhost" "domain"
    assert_failure
    assert_output --partial "at least two labels"
}

@test "validate_input still accepts a multi-level domain (#65)" {
    run validate_input "a.b.example.com" "domain"
    assert_success
}

# --- Database validation ---

@test "validate_input accepts valid database name" {
    run validate_input "my_database" "database"
    assert_success
}

@test "validate_input rejects database with special chars" {
    run validate_input "my;database" "database"
    assert_failure
}

@test "validate_input rejects database with SQL injection" {
    run validate_input "db'; DROP TABLE--" "database"
    assert_failure
}

@test "validate_input rejects database name over 64 chars" {
    local long_name
    long_name=$(printf 'a%.0s' {1..65})
    run validate_input "$long_name" "database"
    assert_failure
}

# --- Username validation ---

@test "validate_input accepts valid username" {
    run validate_input "db_user" "username"
    assert_success
}

@test "validate_input rejects username over 32 chars" {
    local long_name
    long_name=$(printf 'a%.0s' {1..33})
    run validate_input "$long_name" "username"
    assert_failure
}

# --- Email validation ---

@test "validate_input accepts valid email" {
    run validate_input "user@example.com" "email"
    assert_success
}

@test "validate_input rejects email without @" {
    run validate_input "userexample.com" "email"
    assert_failure
}

# --- Password validation ---

@test "validate_input accepts password meeting min length" {
    run validate_input "abcdefghijklmnop" "password"
    assert_success
}

@test "validate_input rejects short password" {
    run validate_input "short" "password"
    assert_failure
}

# --- PHP version validation ---

@test "validate_input accepts valid PHP version" {
    run validate_input "8.3" "php_version"
    assert_success
}

@test "validate_input rejects unsupported PHP version" {
    run validate_input "5.6" "php_version"
    assert_failure
}

# --- Cron schedule validation ---

@test "validate_input accepts valid cron schedule" {
    run validate_input "0 4 * * *" "cron_schedule"
    assert_success
}

@test "validate_input rejects invalid cron schedule" {
    run validate_input "every day at 4" "cron_schedule"
    assert_failure
}

# --- Unknown type ---

@test "validate_input rejects unknown type" {
    run validate_input "test" "unknown_type"
    assert_failure
    assert_output --partial "Unknown validation type"
}

# --- MySQL escaping ---

@test "mysql_escape escapes backslashes" {
    run mysql_escape 'back\slash'
    assert_output 'back\\slash'
}

# --- Password generation ---

@test "generate_password creates password of correct length" {
    local pw
    pw=$(generate_password 20)
    assert_equal "${#pw}" "20"
}

@test "generate_password uses default length from config" {
    ST_PASSWORD_LENGTH=15
    local pw
    pw=$(generate_password)
    assert_equal "${#pw}" "15"
}

@test "generate_password returns exactly the requested length for 12..64" {
    local len pw
    for len in 12 13 40 41 43 44 45 50 63 64; do
        pw=$(generate_password "$len")
        assert_equal "${#pw}" "$len"
    done
}

@test "generate_password returns length 64 on repeated runs" {
    local i pw
    for i in $(seq 1 30); do
        pw=$(generate_password 64)
        assert_equal "${#pw}" "64"
    done
}

@test "generate_password only uses base64 characters without = + /" {
    local pw
    pw=$(generate_password 64)
    [[ "$pw" =~ ^[A-Za-z0-9]{64}$ ]]
}

@test "generate_password also returns a length above the configured maximum (#43)" {
    local pw
    pw=$(generate_password 100)
    [[ ${#pw} -eq 100 ]]
}

@test "generate_password fails when openssl fails" {
    openssl() { return 1; }
    run generate_password 20
    assert_failure
    assert_output ""
}

# --- Audit logging ---

@test "audit_log creates log file" {
    audit_log "INFO" "Test action"
    assert_file_exists "$ST_AUDIT_LOG"
}

@test "audit_log writes correct format" {
    audit_log "INFO" "Test action"
    run cat "$ST_AUDIT_LOG"
    assert_output --regexp "\[.*\] \[INFO\] user=.* action=Test action"
}

@test "audit_log skips when disabled" {
    ST_AUDIT_LOGGING="false"
    audit_log "INFO" "Should not appear"
    assert_file_not_exists "$ST_AUDIT_LOG"
}

# --- Safe file write ---

@test "safe_write_file creates file with content" {
    local test_file="${TEST_TMPDIR}/test.txt"
    safe_write_file "$test_file" "hello world" 644

    assert_file_exists "$test_file"
    run cat "$test_file"
    assert_output "hello world"
}

@test "safe_write_file sets correct permissions" {
    local test_file="${TEST_TMPDIR}/secret.txt"
    safe_write_file "$test_file" "secret" 600

    local perms
    perms=$(stat -c '%a' "$test_file")
    assert_equal "$perms" "600"
}

# --- Port validation ---

@test "validate_input accepts valid port 80" {
    run validate_input "80" "port"
    assert_success
}

@test "validate_input accepts valid port 443" {
    run validate_input "443" "port"
    assert_success
}

@test "validate_input accepts valid port 65535" {
    run validate_input "65535" "port"
    assert_success
}

@test "validate_input accepts valid port 1" {
    run validate_input "1" "port"
    assert_success
}

@test "validate_input rejects port 0" {
    run validate_input "0" "port"
    assert_failure
    assert_output --partial "Invalid port"
}

@test "validate_input rejects port over 65535" {
    run validate_input "70000" "port"
    assert_failure
    assert_output --partial "Invalid port"
}

@test "validate_input rejects non-numeric port" {
    run validate_input "http" "port"
    assert_failure
    assert_output --partial "Invalid port"
}

# --- Protocol validation ---

@test "validate_input accepts tcp protocol" {
    run validate_input "tcp" "protocol"
    assert_success
}

@test "validate_input accepts udp protocol" {
    run validate_input "udp" "protocol"
    assert_success
}

@test "validate_input rejects icmp protocol" {
    run validate_input "icmp" "protocol"
    assert_failure
    assert_output --partial "Invalid protocol"
}

@test "validate_input rejects empty protocol" {
    run validate_input "" "protocol"
    assert_failure
}

# --- IP address validation ---

@test "validate_input accepts valid IPv4" {
    run validate_input "192.168.1.1" "ip_address"
    assert_success
}

@test "validate_input accepts IPv4 with zeros" {
    run validate_input "0.0.0.0" "ip_address"
    assert_success
}

@test "validate_input accepts IPv4 max octets" {
    run validate_input "255.255.255.255" "ip_address"
    assert_success
}

@test "validate_input rejects IP with octet over 255" {
    run validate_input "192.168.1.256" "ip_address"
    assert_failure
    assert_output --partial "Invalid IP"
}

@test "validate_input rejects malformed IP" {
    run validate_input "1.2.3" "ip_address"
    assert_failure
    assert_output --partial "Invalid IP"
}

@test "validate_input rejects IP with letters" {
    run validate_input "abc.def.ghi.jkl" "ip_address"
    assert_failure
    assert_output --partial "Invalid IP"
}

# --- URL validation ---

@test "validate_input accepts valid https URL" {
    run validate_input "https://example.com" "url"
    assert_success
}

@test "validate_input accepts valid http URL" {
    run validate_input "http://example.com" "url"
    assert_success
}

@test "validate_input accepts URL with path" {
    run validate_input "https://example.com/path/to/page" "url"
    assert_success
}

@test "validate_input rejects URL without protocol" {
    run validate_input "example.com" "url"
    assert_failure
    assert_output --partial "Invalid URL"
}

@test "validate_input accepts URL with port" {
    run validate_input "http://localhost:3000" "url"
    assert_success
}

@test "validate_input accepts URL with port and path" {
    run validate_input "http://localhost:8080/api" "url"
    assert_success
}

@test "validate_input rejects URL with a space in the path (#46)" {
    run validate_input "http://a.example/x y" "url"
    assert_failure
    assert_output --partial "Invalid URL"
}

@test "validate_input rejects URL with an embedded newline (#46)" {
    run validate_input $'http://a.example/x\nRewriteRule .* /evil' "url"
    assert_failure
    assert_output --partial "Invalid URL"
}

@test "validate_input rejects URL with a carriage return or tab (#46)" {
    run validate_input $'http://a.example/x\r' "url"
    assert_failure
    run validate_input $'http://a.example/x\ty' "url"
    assert_failure
}

@test "validate_input rejects URL with config metacharacters (#46)" {
    local bad
    for bad in 'http://a.example/x"y' "http://a.example/x'y" 'http://a.example/x`y' 'http://a.example/x;y' 'http://a.example/x{y}' 'http://a.example/x\y' 'http://a.example/$x'; do
        run validate_input "$bad" "url"
        assert_failure
    done
}

@test "validate_input still accepts URL with query and fragment (#46)" {
    run validate_input "https://a.example/p/a-th_1.2~x?a=1&b=2#frag" "url"
    assert_success
}

@test "validate_input rejects ftp URL" {
    run validate_input "ftp://example.com" "url"
    assert_failure
    assert_output --partial "Invalid URL"
}

# =============================================================================
# ROOT-CONTROLLED PATHS
# =============================================================================

@test "is_root_controlled_dir accepts a root-owned directory without group/other write" {
    stat() { echo "0 755"; }
    run is_root_controlled_dir "$TEST_TMPDIR"
    assert_success
}

@test "is_root_controlled_dir accepts a root-owned setgid directory" {
    stat() { echo "0 2755"; }
    run is_root_controlled_dir "$TEST_TMPDIR"
    assert_success
}

@test "is_root_controlled_dir rejects a directory owned by another user" {
    stat() { echo "33 755"; }
    run is_root_controlled_dir "$TEST_TMPDIR"
    assert_failure
}

@test "is_root_controlled_dir rejects a group-writable directory" {
    stat() { echo "0 775"; }
    run is_root_controlled_dir "$TEST_TMPDIR"
    assert_failure
}

@test "is_root_controlled_dir rejects a world-writable sticky directory" {
    stat() { echo "0 1777"; }
    run is_root_controlled_dir "$TEST_TMPDIR"
    assert_failure
}

@test "is_root_controlled_dir rejects a regular file" {
    stat() { echo "0 644"; }
    touch "${TEST_TMPDIR}/file"
    run is_root_controlled_dir "${TEST_TMPDIR}/file"
    assert_failure
}

@test "is_root_controlled_dir rejects a symlink to a directory" {
    stat() { echo "0 755"; }
    mkdir "${TEST_TMPDIR}/target"
    ln -s "${TEST_TMPDIR}/target" "${TEST_TMPDIR}/link"
    [[ -L "${TEST_TMPDIR}/link" ]] || skip "filesystem has no symlink support"
    run is_root_controlled_dir "${TEST_TMPDIR}/link"
    assert_failure
}

@test "is_root_controlled_dir rejects a world-writable directory" {
    stat() { echo "0 757"; }
    run is_root_controlled_dir "$TEST_TMPDIR"
    assert_failure
}

@test "is_root_controlled_dir fails when stat fails" {
    stat() { return 1; }
    run is_root_controlled_dir "$TEST_TMPDIR"
    assert_failure
}

@test "is_root_controlled_dir accepts the real file system root" {
    [[ "$(command stat -c %u /)" == "0" ]] || skip "/ is not owned by uid 0 here"
    run is_root_controlled_dir "/"
    assert_success
}

@test "is_root_controlled_dir rejects a real directory of an unprivileged user" {
    [[ "$EUID" -ne 0 ]] || skip "needs an unprivileged test run"
    run is_root_controlled_dir "$TEST_TMPDIR"
    assert_failure
}

@test "require_root_controlled_path stops at the first missing component" {
    is_root_controlled_dir() { echo "$1" >>"${TEST_TMPDIR}/checked"; }
    mkdir "${TEST_TMPDIR}/base"
    run require_root_controlled_path "${TEST_TMPDIR}/base/new/deeper"
    assert_success
    run tail -n1 "${TEST_TMPDIR}/checked"
    assert_output "${TEST_TMPDIR}/base"
    run head -n1 "${TEST_TMPDIR}/checked"
    assert_output "/"
}

@test "require_root_controlled_path rejects a path with a newline" {
    is_root_controlled_dir() { return 0; }
    run require_root_controlled_path "${TEST_TMPDIR}/a"$'\n'"/x"
    assert_failure
    assert_output --partial "control characters"
}

@test "require_root_controlled_path says how to repair a rejected directory" {
    is_root_controlled_dir() { return 1; }
    run require_root_controlled_path "$TEST_TMPDIR"
    assert_failure
    assert_output --partial "chmod go-w"
}

@test "path_owner_uid reports the owner of a link, not of its target" {
    [[ "$EUID" -ne 0 ]] || skip "needs an unprivileged test run"
    ln -s / "${TEST_TMPDIR}/link"
    [[ -L "${TEST_TMPDIR}/link" ]] || skip "filesystem has no symlink support"
    run path_owner_uid "${TEST_TMPDIR}/link"
    assert_output "$EUID"
}

@test "require_root_controlled_path rejects a relative path" {
    is_root_controlled_dir() { return 0; }
    run require_root_controlled_path "some/dir"
    assert_failure
    assert_output --partial "absolute"
}

@test "require_root_controlled_path rejects '..' components" {
    is_root_controlled_dir() { return 0; }
    run require_root_controlled_path "${TEST_TMPDIR}/new/../other"
    assert_failure
}

@test "require_root_controlled_path rejects '.' components" {
    is_root_controlled_dir() { return 0; }
    run require_root_controlled_path "${TEST_TMPDIR}/./other"
    assert_failure
}

@test "require_root_controlled_path follows a symlink owned by root and checks its target" {
    mkdir -p "${TEST_TMPDIR}/target/sub"
    ln -s "${TEST_TMPDIR}/target" "${TEST_TMPDIR}/link"
    [[ -L "${TEST_TMPDIR}/link" ]] || skip "filesystem has no symlink support"
    path_owner_uid() { echo 0; }
    is_root_controlled_dir() { echo "$1" >>"${TEST_TMPDIR}/checked"; }
    run require_root_controlled_path "${TEST_TMPDIR}/link/sub"
    assert_success
    run tail -n1 "${TEST_TMPDIR}/checked"
    assert_output "${TEST_TMPDIR}/target/sub"
}

@test "require_root_controlled_path rejects a symlink target others control" {
    mkdir "${TEST_TMPDIR}/target"
    ln -s "../$(basename "$TEST_TMPDIR")/target" "${TEST_TMPDIR}/link"
    [[ -L "${TEST_TMPDIR}/link" ]] || skip "filesystem has no symlink support"
    path_owner_uid() { echo 0; }
    is_root_controlled_dir() { [[ "$1" != */target ]]; }
    run require_root_controlled_path "${TEST_TMPDIR}/link"
    assert_failure
}

@test "require_root_controlled_path rejects a link target with a newline" {
    mkdir "${TEST_TMPDIR}/a"
    ln -s "${TEST_TMPDIR}/a"$'\n'"/hidden" "${TEST_TMPDIR}/link" 2>/dev/null || skip "filesystem has no symlink support"
    [[ -L "${TEST_TMPDIR}/link" ]] || skip "filesystem has no symlink support"
    path_owner_uid() { echo 0; }
    is_root_controlled_dir() { return 0; }
    run require_root_controlled_path "${TEST_TMPDIR}/link"
    assert_failure
    assert_output --partial "control characters"
}

@test "require_root_controlled_path gives up on a link cycle" {
    ln -s "${TEST_TMPDIR}/second" "${TEST_TMPDIR}/first" 2>/dev/null || skip "filesystem has no symlink support"
    ln -s "${TEST_TMPDIR}/first" "${TEST_TMPDIR}/second" 2>/dev/null || skip "filesystem has no symlink support"
    [[ -L "${TEST_TMPDIR}/first" ]] || skip "filesystem has no symlink support"
    # Stops pretending to be root after 50 links, so a missing limit cannot hang
    path_owner_uid() {
        echo "$1" >>"${TEST_TMPDIR}/links"
        if [[ $(wc -l <"${TEST_TMPDIR}/links") -gt 50 ]]; then echo 1001; else echo 0; fi
    }
    is_root_controlled_dir() { return 0; }
    run require_root_controlled_path "${TEST_TMPDIR}/first"
    assert_failure
    [[ $(wc -l <"${TEST_TMPDIR}/links") -le 16 ]]
}

@test "require_root_controlled_path rejects a symlink not owned by root, even with a trailing slash" {
    mkdir "${TEST_TMPDIR}/target"
    ln -s "${TEST_TMPDIR}/target" "${TEST_TMPDIR}/link"
    [[ -L "${TEST_TMPDIR}/link" ]] || skip "filesystem has no symlink support"
    path_owner_uid() { echo 1001; }
    is_root_controlled_dir() { return 0; }
    run require_root_controlled_path "${TEST_TMPDIR}/link/"
    assert_failure
}

@test "require_root_controlled_path fails if any ancestor is not root-controlled" {
    is_root_controlled_dir() { [[ "$1" != "${TEST_TMPDIR}" ]]; }
    mkdir -p "${TEST_TMPDIR}/base/child"
    run require_root_controlled_path "${TEST_TMPDIR}/base/child"
    assert_failure
    assert_output --partial "${TEST_TMPDIR}"
}

@test "run_as_user runs in a new session, time-limited, with a clean environment" {
    setsid() { echo "setsid $*" >"${TEST_TMPDIR}/call"; }
    run run_as_user "dev1" chmod 600 /some/file
    assert_success
    run cat "${TEST_TMPDIR}/call"
    assert_output "setsid --wait timeout --kill-after=5 30 runuser -u dev1 -- env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin chmod 600 /some/file"
}

@test "run_as_user gives the command no input, hides its output and passes the status on" {
    setsid() {
        cat >"${TEST_TMPDIR}/stdin"
        echo "visible"
        return 3
    }
    run run_as_user "dev1" true <<<"typed by the admin"
    assert_equal "$status" 3
    assert_output ""
    run cat "${TEST_TMPDIR}/stdin"
    assert_output ""
}

@test "run_as_user shows error output of a failed command only in debug mode" {
    setsid() {
        echo "permission denied" >&2
        return 1
    }
    run run_as_user "dev1" true
    assert_failure
    assert_output ""

    export ST_DEBUG=1
    run run_as_user "dev1" true
    assert_failure
    assert_output --partial "permission denied"
}

@test "describe_run_failure names timeouts" {
    run describe_run_failure 124
    assert_output "timed out"
    run describe_run_failure 137
    assert_output "timed out"
    run describe_run_failure 1
    assert_output "exit status 1"
}

# --- #62: path validator ---

@test "validate_input path accepts a docroot below an allowed root (#62)" {
    run validate_input "/var/www/example.com/public" "path"
    assert_success
}

@test "validate_input path rejects a path outside the allowed roots (#62)" {
    run validate_input "/etc/cron.d" "path"
    assert_failure
}

@test "validate_input path rejects whitespace, control characters and config metacharacters (#62)" {
    local bad
    for bad in "/var/www/a b" $'/var/www/a\nb' $'/var/www/a\tb' '/var/www/a"b' "/var/www/a'b" '/var/www/a;b' '/var/www/a$b' '/var/www/a`b' '/var/www/a{b}' '/var/www/a\b'; do
        run validate_input "$bad" "path"
        assert_failure
    done
}

# --- #65: SQL quoting ---

@test "mysql_escape doubles single quotes instead of using a backslash (#65)" {
    run mysql_escape "it's a test"
    assert_output "it''s a test"
}

@test "mysql_grant_db_escape escapes the wildcards _ and % (#65)" {
    local bs='\'
    run mysql_grant_db_escape "my_db"
    assert_output "my${bs}_db"
    run mysql_grant_db_escape "a%b"
    assert_output "a${bs}%b"
    run mysql_grant_db_escape "plain"
    assert_output "plain"
}

@test "validate_input cron_schedule rejects a newline (#65)" {
    run validate_input $'0 3\n* * *' "cron_schedule"
    assert_failure
}

@test "validate_input cron_schedule still accepts a normal schedule (#65)" {
    run validate_input "*/5 0 1,15 * 1-5" "cron_schedule"
    assert_success
}
