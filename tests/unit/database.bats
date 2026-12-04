#!/usr/bin/env bats

load ../test_helper

setup() {
    TEST_TMPDIR="$(mktemp -d)"
    export TEST_TMPDIR NO_COLOR=1
    export ST_CONFIG_FILE="${TEST_TMPDIR}/config"
    export ST_CREDENTIAL_DIR="${TEST_TMPDIR}/credentials"
    export ST_AUDIT_LOG="${TEST_TMPDIR}/audit.log"
    export ST_BACKUP_DIR="${TEST_TMPDIR}/backups"
    export ST_MYSQL_CONFIG_FILE="${TEST_TMPDIR}/.my.cnf"
    export ST_AUTO_BACKUP=true
    export ST_BACKUP_RETENTION_DAYS=30
    export ST_AUDIT_LOGGING=true
    export ST_PASSWORD_LENGTH=25
    export ST_PASSWORD_MIN_LENGTH=12
    export ST_DEFAULT_CHARSET=utf8mb4
    export ST_DEFAULT_COLLATION=utf8mb4_unicode_ci
    export ST_CREDENTIAL_FILE_PERMISSIONS=600
    export ST_ALLOWED_DOCROOT_PATHS="/var/www:/srv/www"
    mkdir -p "${ST_CREDENTIAL_DIR}" "${ST_BACKUP_DIR}"

    # Create mock .my.cnf
    echo 'password=testpass123' > "$ST_MYSQL_CONFIG_FILE"

    # Reset loaded state
    _MYSQL_LOADED=false

    source_lib "database"
}

teardown() {
    [[ -d "${TEST_TMPDIR:-}" ]] && rm -rf "$TEST_TMPDIR"
}

# Mock the mysql client. The query arrives on stdin (see mysql_cmd), so it is
# appended to the arguments the mock body inspects. Calls with -e (the connection
# check) carry their query in the arguments and leave stdin alone.
mock_mysql() {
    mock_command "mysql" 'if [[ " $* " != *" -e "* ]]; then set -- "$@" "$(cat)"; fi
'"$1"
}

# --- Credential loading ---

@test "load_mysql_credentials verifies config file exists" {
    load_mysql_credentials
    assert_equal "$_MYSQL_LOADED" "true"
}

@test "load_mysql_credentials fails when file missing" {
    rm -f "$ST_MYSQL_CONFIG_FILE"
    _MYSQL_LOADED=false
    run load_mysql_credentials
    assert_failure
    assert_output --partial "MySQL config not found"
}

@test "load_mysql_credentials loads only once" {
    load_mysql_credentials
    assert_equal "$_MYSQL_LOADED" "true"

    # Remove file - should not re-check (already loaded)
    rm -f "$ST_MYSQL_CONFIG_FILE"
    run load_mysql_credentials
    assert_success
}

# --- Building blocks with mocked mysql ---

@test "db_exists returns success when database exists" {
    mock_mysql 'exit 0'
    load_mysql_credentials
    run db_exists "testdb"
    assert_success
}

@test "db_exists returns failure when database missing" {
    mock_mysql 'echo "ERROR 1049"; exit 1'
    load_mysql_credentials
    run db_exists "nonexistent"
    assert_failure
}

@test "user_exists returns success when user exists" {
    mock_mysql 'echo -e "COUNT(*)\n1"'
    load_mysql_credentials
    run user_exists "testuser"
    assert_success
}

@test "user_exists returns failure when user missing" {
    mock_mysql 'echo -e "COUNT(*)\n0"'
    load_mysql_credentials
    run user_exists "nonexistent"
    assert_failure
}

@test "create_db_only calls mysql with CREATE DATABASE" {
    local captured_query=""
    mock_mysql '
        for arg in "$@"; do
            if [[ "$arg" == *"CREATE DATABASE"* ]]; then
                echo "OK"
                exit 0
            fi
            if [[ "$arg" == *"USE"* ]]; then
                exit 1  # db_exists check - return "not found"
            fi
        done
        exit 0
    '
    load_mysql_credentials
    run create_db_only "newdb"
    assert_success
}

@test "create_user_only calls mysql with CREATE USER" {
    mock_mysql 'exit 0'
    load_mysql_credentials
    run create_user_only "newuser" "password123"
    assert_success
}

@test "mysql_cmd passes the query via stdin, never in the process arguments (#45)" {
    mock_command "mysql" 'printf "%s\n" "$@" >"${TEST_TMPDIR}/mysql.argv"; cat >"${TEST_TMPDIR}/mysql.stdin"; exit 0'
    load_mysql_credentials
    local secret="topSecretPw42"
    run mysql_cmd "CREATE USER 'u'@'localhost' IDENTIFIED BY '${secret}'"
    assert_success
    # Secret must NOT appear in mysql's argument vector (readable via ps / /proc/<pid>/cmdline)
    run grep -F "$secret" "${TEST_TMPDIR}/mysql.argv"
    assert_failure
    # The query must not be passed via -e
    run grep -Fx -- "-e" "${TEST_TMPDIR}/mysql.argv"
    assert_failure
    # The query must reach mysql on stdin instead
    run grep -F "$secret" "${TEST_TMPDIR}/mysql.stdin"
    assert_success
}

@test "grant_privileges calls mysql with GRANT" {
    mock_mysql 'exit 0'
    load_mysql_credentials
    run grant_privileges "mydb" "myuser"
    assert_success
}

@test "drop_db_only calls mysql with DROP DATABASE" {
    mock_mysql 'exit 0'
    load_mysql_credentials
    run drop_db_only "olddb"
    assert_success
}

@test "drop_user_only calls mysql with DROP USER" {
    mock_mysql 'exit 0'
    load_mysql_credentials
    run drop_user_only "olduser"
    assert_success
}

# --- Credential file management ---

@test "save_credentials creates file with correct content" {
    save_credentials "testdb" "testuser" "testpass"

    local cred_file="${ST_CREDENTIAL_DIR}/testdb.txt"
    assert_file_exists "$cred_file"

    run cat "$cred_file"
    assert_output --partial "Database: testdb"
    assert_output --partial "Username: testuser"
    assert_output --partial "Password: testpass"
    assert_output --partial "Symfony DATABASE_URL"
    assert_output --partial "PDO DSN"
}

@test "save_credentials sets correct permissions" {
    save_credentials "testdb" "testuser" "testpass"

    local perms
    perms=$(stat -c '%a' "${ST_CREDENTIAL_DIR}/testdb.txt")
    assert_equal "$perms" "600"
}

@test "save_credentials creates credential directory if missing" {
    export ST_CREDENTIAL_DIR="${TEST_TMPDIR}/new_creds"
    save_credentials "testdb" "testuser" "testpass"
    assert_dir_exists "$ST_CREDENTIAL_DIR"
}

@test "remove_credentials deletes credential file" {
    echo "test" > "${ST_CREDENTIAL_DIR}/testdb.txt"
    remove_credentials "testdb"
    assert_file_not_exists "${ST_CREDENTIAL_DIR}/testdb.txt"
}

@test "remove_credentials handles missing file gracefully" {
    run remove_credentials "nonexistent"
    assert_success
}

# --- High-level operation validation ---

@test "create_database rejects invalid database name" {
    run create_database "invalid;name" "user" "pass"
    assert_failure
    assert_output --partial "Invalid database name"
}

@test "create_database rejects invalid username" {
    run create_database "validdb" "invalid;user" "pass"
    assert_failure
    assert_output --partial "Invalid username"
}

@test "create_db_for_user rejects invalid database name" {
    run create_db_for_user "bad;name" "user"
    assert_failure
}

@test "assign_db_to_user rejects invalid inputs" {
    run assign_db_to_user "bad;db" "user"
    assert_failure
}

@test "delete_database rejects invalid database name" {
    run delete_database "bad;db"
    assert_failure
}

# --- delete_database_keep_user validation ---

@test "delete_database_keep_user rejects invalid database name" {
    run delete_database_keep_user "bad;db"
    assert_failure
    assert_output --partial "Invalid database name"
}

@test "delete_database_keep_user rejects invalid username" {
    mock_mysql 'exit 0'
    load_mysql_credentials
    run delete_database_keep_user "validdb" "bad;user"
    assert_failure
}

# --- reassign_db_to_user validation ---

@test "reassign_db_to_user rejects invalid database name" {
    run reassign_db_to_user "bad;db" "user1" "user2"
    assert_failure
    assert_output --partial "Invalid database name"
}

@test "reassign_db_to_user rejects invalid old username" {
    run reassign_db_to_user "validdb" "bad;user" "user2"
    assert_failure
    assert_output --partial "Invalid username"
}

@test "reassign_db_to_user rejects invalid new username" {
    run reassign_db_to_user "validdb" "user1" "bad;user"
    assert_failure
    assert_output --partial "Invalid username"
}

@test "reassign_db_to_user rejects same old and new user" {
    mock_mysql '
        for arg in "$@"; do
            if [[ "$arg" == *"USE"* ]]; then
                exit 0
            fi
            if [[ "$arg" == *"COUNT"* ]]; then
                echo -e "COUNT(*)\n1"
                exit 0
            fi
        done
        exit 0
    '
    load_mysql_credentials
    run reassign_db_to_user "validdb" "sameuser" "sameuser"
    assert_failure
    assert_output --partial "same"
}

@test "revoke_privileges calls mysql with REVOKE" {
    mock_mysql 'exit 0'
    load_mysql_credentials
    run revoke_privileges "mydb" "myuser"
    assert_success
}

# --- grant_readonly / grant_readwrite building blocks ---

@test "grant_readonly calls mysql successfully" {
    mock_mysql 'exit 0'
    load_mysql_credentials
    run grant_readonly "mydb" "myuser"
    assert_success
}

@test "grant_readwrite calls mysql successfully" {
    mock_mysql 'exit 0'
    load_mysql_credentials
    run grant_readwrite "mydb" "myuser"
    assert_success
}

@test "show_user_grants calls mysql with SHOW GRANTS" {
    mock_mysql 'echo "GRANT USAGE ON *.* TO user@localhost"; exit 0'
    load_mysql_credentials
    run show_user_grants "myuser"
    assert_success
}

# --- High-level grant operations ---

@test "grant_user_readonly rejects invalid database name" {
    run grant_user_readonly "bad;db" "user"
    assert_failure
    assert_output --partial "Invalid database"
}

@test "grant_user_readonly rejects invalid username" {
    run grant_user_readonly "validdb" "bad;user"
    assert_failure
    assert_output --partial "Invalid username"
}

@test "grant_user_readwrite rejects invalid database name" {
    run grant_user_readwrite "bad;db" "user"
    assert_failure
    assert_output --partial "Invalid database"
}

@test "grant_user_readwrite rejects invalid username" {
    run grant_user_readwrite "validdb" "bad;user"
    assert_failure
    assert_output --partial "Invalid username"
}

@test "show_grants rejects invalid username" {
    run show_grants "bad;user"
    assert_failure
    assert_output --partial "Invalid username"
}

# --- Backup operations ---

@test "backup_database rejects invalid database name" {
    run backup_database "bad;db"
    assert_failure
    assert_output --partial "Invalid database"
}

@test "dump_database creates compressed output file" {
    export ST_DB_BACKUP_DIR="${TEST_TMPDIR}/db-backups"
    mock_command "mysqldump" 'echo "CREATE TABLE test"'
    load_mysql_credentials
    run dump_database "testdb"
    assert_success
    assert_output --partial "db_testdb_"
    assert_output --partial ".sql.gz"
}

@test "backup_all_databases handles empty database list" {
    mock_mysql '
        for arg in "$@"; do
            if [[ "$arg" == *"SHOW DATABASES"* ]]; then
                echo "Database"
                echo "information_schema"
                echo "mysql"
                echo "performance_schema"
                echo "sys"
                exit 0
            fi
        done
        exit 0
    '
    load_mysql_credentials
    run backup_all_databases
    assert_success
    assert_output --partial "No user databases"
}

# Issue #32: ((count++)) returns exit 1 on the first increment (count == 0),
# so `server-tools db backup-all` aborted after the first database under
# `set -e`. Reproduce with two user databases under strict mode.
@test "backup_all_databases backs up every database under set -e (issue #32)" {
    export ST_DB_BACKUP_DIR="${TEST_TMPDIR}/db-backups"
    mock_mysql '
        for arg in "$@"; do
            if [[ "$arg" == *"SHOW DATABASES"* ]]; then
                echo "Database"
                echo "shop_one"
                echo "shop_two"
                exit 0
            fi
        done
        exit 0
    '
    mock_command "mysqldump" 'echo "CREATE TABLE t"'

    run bash -c "set -euo pipefail; source '${PROJECT_ROOT}/lib/database.sh'; load_mysql_credentials; backup_all_databases"
    assert_success
    assert_output --partial "2 databases backed up"
}

# --- Write failures are not reported as success (issue #59) ---

@test "save_credentials fails and reports no success when the file cannot be written (issue #59)" {
    safe_write_file() { return 1; }
    run save_credentials "shopdb" "shopuser" "secret-password-123"
    assert_failure
    refute_output --partial "Credentials saved"
}

@test "create_database fails and reports no success when the credentials cannot be saved (issue #59)" {
    mock_mysql '
        for arg in "$@"; do
            [[ "$arg" == "USE "* ]] && exit 1
        done
        exit 0
    '
    safe_write_file() { return 1; }
    load_mysql_credentials
    run create_database "shopdb" "shopuser" "secret-password-123"
    assert_failure
    assert_output --partial "credentials could not be saved"
    assert_output --partial "ALTER USER"
    refute_output --partial "created successfully"
}

@test "create_db_for_user fails and reports no success when the credentials cannot be saved (issue #59)" {
    mock_mysql '
        for arg in "$@"; do
            [[ "$arg" == "USE "* ]] && exit 1
            [[ "$arg" == *"SELECT COUNT"* ]] && { echo "COUNT(*)"; echo 1; exit 0; }
        done
        exit 0
    '
    safe_write_file() { return 1; }
    load_mysql_credentials
    run create_db_for_user "shopdb" "shopuser"
    assert_failure
    assert_output --partial "could not be saved"
    refute_output --partial "granted to user"
}

# --- create_database and an already-existing user (issue #41) ---

@test "create_database refuses an existing user instead of storing a password that will not work (#41)" {
    export MYSQL_LOG="${TEST_TMPDIR}/mysql.log"
    # user_exists -> true (COUNT 1); db_exists -> false (USE fails)
    mock_mysql '
        echo "$*" >>"$MYSQL_LOG"
        for arg in "$@"; do
            [[ "$arg" == "USE "* ]] && exit 1
            [[ "$arg" == *"SELECT COUNT"* ]] && { echo "COUNT(*)"; echo 1; exit 0; }
        done
        exit 0
    '
    load_mysql_credentials
    run create_database "shopdb" "existinguser" "secret-password-123"
    assert_failure
    assert_output --partial "already exists"
    assert_output --partial "create-for-user"
    # No credential file with the unusable password must be written
    assert_file_not_exists "${ST_CREDENTIAL_DIR}/shopdb.txt"
    # Nothing must have been created
    run grep -c "CREATE USER" "$MYSQL_LOG"
    assert_output "0"
    run grep -c "CREATE DATABASE" "$MYSQL_LOG"
    assert_output "0"
}

@test "create_database rolls back the new database and user when granting fails (#41)" {
    export MYSQL_LOG="${TEST_TMPDIR}/mysql.log"
    # user_exists -> false (COUNT 0); db_exists -> false (USE fails); GRANT fails
    mock_mysql '
        echo "$*" >>"$MYSQL_LOG"
        for arg in "$@"; do
            [[ "$arg" == "USE "* ]] && exit 1
            [[ "$arg" == *"SELECT COUNT"* ]] && { echo "COUNT(*)"; echo 0; exit 0; }
            [[ "$arg" == *"GRANT ALL"* ]] && { echo "ERROR 1045: grant failed"; exit 1; }
        done
        exit 0
    '
    load_mysql_credentials
    run create_database "shopdb" "newuser" "secret-password-123"
    assert_failure
    # The freshly created user and database must both be dropped again
    run grep -c "DROP USER" "$MYSQL_LOG"
    assert_output "1"
    run grep -c "DROP DATABASE" "$MYSQL_LOG"
    assert_output "1"
    # No credentials must be left behind
    assert_file_not_exists "${ST_CREDENTIAL_DIR}/shopdb.txt"
}

@test "create_user_only uses a plain CREATE USER, never IF NOT EXISTS (#41)" {
    export MYSQL_LOG="${TEST_TMPDIR}/mysql.log"
    mock_mysql '
        echo "$*" >>"$MYSQL_LOG"
        cat >>"$MYSQL_LOG"
        exit 0
    '
    load_mysql_credentials
    run create_user_only "newuser" "password123"
    assert_success
    run grep -c "CREATE USER" "$MYSQL_LOG"
    assert_output "1"
    run grep -c "IF NOT EXISTS" "$MYSQL_LOG"
    assert_output "0"
}

@test "create_database drops the new database when the user appears meanwhile and CREATE USER fails (#41)" {
    export MYSQL_LOG="${TEST_TMPDIR}/mysql.log"
    # user_exists -> false, but CREATE USER fails (user created by someone else in between)
    mock_mysql '
        query=$(cat)
        all="$* $query"
        echo "$all" >>"$MYSQL_LOG"
        for arg in "$@"; do
            [[ "$arg" == "USE "* ]] && exit 1
        done
        [[ "$all" == *"SELECT COUNT"* ]] && { echo "COUNT(*)"; echo 0; exit 0; }
        [[ "$all" == *"CREATE USER"* ]] && { echo "ERROR 1396: exists"; exit 1; }
        exit 0
    '
    load_mysql_credentials
    run create_database "shopdb" "racyuser" "secret-password-123"
    assert_failure
    run grep -c "DROP DATABASE" "$MYSQL_LOG"
    assert_output "1"
    # The user was not created by us, so it must not be dropped
    run grep -c "DROP USER" "$MYSQL_LOG"
    assert_output "0"
}

@test "create_database says so when the rollback after a failed grant fails too (#41)" {
    export MYSQL_LOG="${TEST_TMPDIR}/mysql.log"
    mock_mysql '
        query=$(cat)
        all="$* $query"
        echo "$all" >>"$MYSQL_LOG"
        for arg in "$@"; do
            [[ "$arg" == "USE "* ]] && exit 1
        done
        [[ "$all" == *"SELECT COUNT"* ]] && { echo "COUNT(*)"; echo 0; exit 0; }
        [[ "$all" == *"GRANT ALL"* ]] && exit 1
        [[ "$all" == *"DROP USER"* || "$all" == *"DROP DATABASE"* ]] && exit 1
        exit 0
    '
    load_mysql_credentials
    run create_database "shopdb" "newuser" "secret-password-123"
    assert_failure
    assert_output --partial "Rollback failed: could not drop user 'newuser'"
    assert_output --partial "Rollback failed: could not drop database 'shopdb'"
}

@test "create_database stops when the password cannot be generated, also with errexit off (#43)" {
    export MYSQL_LOG="${TEST_TMPDIR}/mysql.log"
    mock_mysql 'echo "$*" >>"$MYSQL_LOG"; cat >>"$MYSQL_LOG"; exit 0'
    load_mysql_credentials
    generate_password() { return 1; }
    local rc=0
    create_database "shopdb" "newuser" 2>"${TEST_TMPDIR}/err" || rc=$?
    assert_equal "$rc" "1"
    run grep -c "Password generation failed" "${TEST_TMPDIR}/err"
    assert_output "1"
    [[ ! -s "$MYSQL_LOG" ]] || { run grep -c "CREATE" "$MYSQL_LOG"; assert_output "0"; }
    assert_file_not_exists "${ST_CREDENTIAL_DIR}/shopdb.txt"
}

# --- SQL failures propagate (issue #57) ---

# mysql mock: logs every statement, answers user lookups, fails on the statement
# containing $1
mock_mysql_failing_on() {
    export MYSQL_FAIL_ON="$1"
    export MYSQL_LOG="${TEST_TMPDIR}/mysql.log"
    mock_mysql '
        echo "$*" >>"$MYSQL_LOG"
        for arg in "$@"; do
            [[ "$arg" == *"SELECT COUNT"* ]] && { echo "COUNT(*)"; echo 1; exit 0; }
            if [[ "$arg" == *"$MYSQL_FAIL_ON"* ]]; then
                echo "ERROR 1396: statement failed"
                exit 1
            fi
        done
        exit 0
    '
    load_mysql_credentials
}

@test "grant and revoke helpers fail when their SQL statement fails (issue #57)" {
    mock_mysql_failing_on "GRANT ALL"
    run grant_privileges "shopdb" "shopuser"
    assert_failure
    mock_mysql_failing_on "REVOKE ALL"
    run revoke_privileges "shopdb" "shopuser"
    assert_failure
    mock_mysql_failing_on "GRANT SELECT ON"
    run grant_readonly "shopdb" "shopuser"
    assert_failure
    mock_mysql_failing_on "GRANT SELECT, INSERT"
    run grant_readwrite "shopdb" "shopuser"
    assert_failure
}

@test "drop_user_only fails when DROP USER fails (issue #57)" {
    mock_mysql_failing_on "DROP USER"
    run drop_user_only "shopuser"
    assert_failure
}

@test "reassign_db_to_user restores the old grant when the new GRANT fails (issue #57)" {
    mock_mysql_failing_on "TO 'newuser'"
    run reassign_db_to_user "shopdb" "olduser" "newuser"
    assert_failure
    run grep -c "GRANT ALL PRIVILEGES .* TO 'olduser'" "$MYSQL_LOG"
    assert_output "1"
}

@test "reassign_db_to_user stops when REVOKE fails (issue #57)" {
    mock_mysql_failing_on "REVOKE ALL"
    run reassign_db_to_user "shopdb" "olduser" "newuser"
    assert_failure
    run grep -c "GRANT ALL" "$MYSQL_LOG"
    assert_output "0"
}

@test "delete_database warns when DROP USER fails (issue #57)" {
    setup_delete_db
    mock_mysql_failing_on "DROP USER"
    export ST_AUTO_CONFIRM=true
    run delete_database "shopdb" "shopuser" "true"
    assert_output --partial "Failed to drop user"
}

# --- Backup before delete (issue #36) ---

setup_delete_db() {
    export ST_DB_BACKUP_DIR="${TEST_TMPDIR}/db-backups"
    mock_mysql 'exit 0'
    mock_command "mysqldump" 'echo "CREATE TABLE t"'
    echo "credentials" > "${ST_CREDENTIAL_DIR}/shopdb.txt"
    load_mysql_credentials
}

@test "delete_database takes no backup when the deletion is declined (issue #36)" {
    setup_delete_db
    run delete_database "shopdb" <<<"n"
    assert_failure
    assert_equal "$(find "$ST_BACKUP_DIR" -type f | wc -l)" "0"
    assert_dir_not_exists "$ST_DB_BACKUP_DIR"
}

@test "delete_database dumps the database content before dropping it (issue #36)" {
    setup_delete_db
    export ST_AUTO_CONFIRM=true
    run delete_database "shopdb"
    assert_success
    run bash -c "gzip -dc '${ST_DB_BACKUP_DIR}'/db_shopdb_*.sql.gz"
    assert_success
    assert_output --partial "CREATE TABLE t"
    run bash -c "ls '${ST_BACKUP_DIR}'/db_shopdb_*.tar.gz"
    assert_success
}

@test "delete_database does not drop the database under --yes when the dump fails (issue #58)" {
    setup_delete_db
    mock_command "mysqldump" 'exit 1'
    mock_mysql 'echo "$*" >>"${TEST_TMPDIR}/mysql.log"; exit 0'
    export ST_AUTO_CONFIRM=true

    run delete_database "shopdb"
    assert_failure
    run grep -c "DROP DATABASE" "${TEST_TMPDIR}/mysql.log"
    assert_output "0"
}

@test "backup_database_before_delete writes nothing when auto-backup is off (issue #36)" {
    setup_delete_db
    ST_AUTO_BACKUP=false
    run backup_database_before_delete "shopdb"
    assert_success
    assert_equal "$(find "$ST_BACKUP_DIR" -type f | wc -l)" "0"
    assert_dir_not_exists "$ST_DB_BACKUP_DIR"
}

@test "backup_database_before_delete asks once when the dump fails interactively (issue #36)" {
    setup_delete_db
    mock_command "mysqldump" 'exit 1'
    run backup_database_before_delete "shopdb" <<<"y"
    assert_success
    run backup_database_before_delete "shopdb" <<<"n"
    assert_failure
}

@test "backup_database_before_delete asks only once when both parts of the backup fail (issue #36)" {
    setup_delete_db
    mock_command "mysqldump" 'exit 1'
    mock_command "tar" 'exit 1'
    confirm() { echo "ASKED: $1"; return 0; }
    run backup_database_before_delete "shopdb"
    assert_success
    assert_equal "$(grep -c 'ASKED' <<<"$output")" "1"
}

@test "delete_database_keep_user takes no backup when declined, dumps when confirmed (issue #36)" {
    setup_delete_db
    run delete_database_keep_user "shopdb" "" <<<"n"
    assert_failure
    assert_equal "$(find "$ST_BACKUP_DIR" -type f | wc -l)" "0"
    assert_dir_not_exists "$ST_DB_BACKUP_DIR"

    export ST_AUTO_CONFIRM=true
    run delete_database_keep_user "shopdb" ""
    assert_success
    run bash -c "ls '${ST_DB_BACKUP_DIR}'/db_shopdb_*.sql.gz"
    assert_success
}

# --- Restore operations ---

@test "restore_database rejects invalid database name" {
    run restore_database "bad;db" "/tmp/test.sql"
    assert_failure
    assert_output --partial "Invalid database"
}

@test "restore_database requires dump file" {
    run restore_database "validdb" ""
    assert_failure
    assert_output --partial "Dump file path is required"
}

@test "restore_database fails when file not found" {
    run restore_database "validdb" "/nonexistent/file.sql"
    assert_failure
    assert_output --partial "File not found"
}

# --- Import operations ---

@test "import_database rejects invalid database name" {
    run import_database "bad;db" "/tmp/test.sql"
    assert_failure
    assert_output --partial "Invalid database"
}

@test "import_database requires SQL file" {
    run import_database "validdb" ""
    assert_failure
    assert_output --partial "SQL file path is required"
}

@test "import_database fails when file not found" {
    run import_database "validdb" "/nonexistent/file.sql"
    assert_failure
    assert_output --partial "File not found"
}

@test "import_database rejects unsupported file format" {
    touch "${TEST_TMPDIR}/test.csv"
    run import_database "validdb" "${TEST_TMPDIR}/test.csv"
    assert_failure
    assert_output --partial "Unsupported file format"
}

@test "import_database accepts .sql file extension" {
    touch "${TEST_TMPDIR}/test.sql"
    mock_mysql '
        for arg in "$@"; do
            if [[ "$arg" == *"USE"* ]]; then
                exit 0
            fi
        done
        exit 0
    '
    load_mysql_credentials
    run import_database "validdb" "${TEST_TMPDIR}/test.sql"
    assert_success
}

@test "import_database accepts .sql.gz file extension" {
    echo "" | gzip > "${TEST_TMPDIR}/test.sql.gz"
    mock_mysql '
        cat >/dev/null
        exit 0
    '
    load_mysql_credentials
    run import_database "validdb" "${TEST_TMPDIR}/test.sql.gz"
    assert_success
}

# --- Export operations ---

@test "export_db_to_file rejects invalid database name" {
    run export_db_to_file "bad;db"
    assert_failure
    assert_output --partial "Invalid database"
}

# --- restore_dump building block ---

@test "restore_dump rejects unsupported file format" {
    mock_mysql 'exit 0'
    load_mysql_credentials
    run restore_dump "mydb" "/tmp/test.tar.gz"
    assert_failure
    assert_output --partial "Unsupported file format"
}

@test "export_to_file rejects unsupported output format" {
    mock_command "mysqldump" 'echo "data"'
    load_mysql_credentials
    run export_to_file "mydb" "/tmp/test.csv"
    assert_failure
    assert_output --partial "Unsupported output format"
}

# --- #62: export output path ---

@test "export_to_file refuses a relative output path (#62)" {
    mock_command "mysqldump" 'echo "data"'
    load_mysql_credentials
    run export_to_file "mydb" "relative/out.sql"
    assert_failure
    assert_output --partial "absolute"
}

@test "export_to_file refuses to overwrite an existing file (#62)" {
    mock_command "mysqldump" 'echo "new data"'
    load_mysql_credentials
    require_root_controlled_path() { return 0; }
    echo "precious" >"${TEST_TMPDIR}/existing.sql"
    run export_to_file "mydb" "${TEST_TMPDIR}/existing.sql"
    assert_failure
    assert_output --partial "already exists"
    run cat "${TEST_TMPDIR}/existing.sql"
    assert_output "precious"
}

@test "export_to_file refuses an output directory that is not root-controlled (#62)" {
    mock_command "mysqldump" 'echo "data"'
    load_mysql_credentials
    require_root_controlled_path() { log_error "not root-controlled: $1"; return 1; }
    run export_to_file "mydb" "${TEST_TMPDIR}/out.sql"
    assert_failure
    assert_output --partial "not root-controlled"
    [[ ! -e "${TEST_TMPDIR}/out.sql" ]]
}

@test "export_to_file creates the dump with a restrictive umask (#62)" {
    mock_command "mysqldump" 'umask >"${TEST_TMPDIR}/umask.out"; echo "data"'
    load_mysql_credentials
    require_root_controlled_path() { return 0; }
    run export_to_file "mydb" "${TEST_TMPDIR}/out.sql"
    assert_success
    run cat "${TEST_TMPDIR}/umask.out"
    assert_output "0077"
}

# --- #65: grants on databases whose name contains _ or % ---

@test "grant_privileges escapes the wildcard _ in the database name (#65)" {
    local bs='\'
    mock_mysql 'echo "$*" >>"${TEST_TMPDIR}/q.log"; exit 0'
    load_mysql_credentials
    run grant_privileges "my_db" "shopuser"
    assert_success
    run grep -F "ON \`my${bs}_db\`.*" "${TEST_TMPDIR}/q.log"
    assert_success
}

@test "grant_readonly and grant_readwrite escape the wildcard _ too (#65)" {
    local bs='\'
    mock_mysql 'echo "$*" >>"${TEST_TMPDIR}/q.log"; exit 0'
    load_mysql_credentials
    run grant_readonly "my_db" "shopuser"
    assert_success
    run grant_readwrite "my_db" "shopuser"
    assert_success
    run grep -cF "my${bs}_db" "${TEST_TMPDIR}/q.log"
    assert_output "2"
}

@test "grant_privileges leaves a name without wildcards alone (#65)" {
    mock_mysql 'echo "$*" >>"${TEST_TMPDIR}/q.log"; exit 0'
    load_mysql_credentials
    run grant_privileges "shopdb" "shopuser"
    assert_success
    run grep -F 'ON `shopdb`.*' "${TEST_TMPDIR}/q.log"
    assert_success
}

@test "revoke_privileges removes a grant made before the escaping existed (#65)" {
    local bs='\'
    # only the plain form `my_db` exists: the escaped REVOKE is refused
    mock_mysql 'case "$*" in *"'"${bs}"'_"*) echo "ERROR 1141: no such grant"; exit 1 ;; esac; exit 0'
    load_mysql_credentials
    run revoke_privileges "my_db" "shopuser"
    assert_success
}

@test "revoke_privileges removes a grant made with the escaped name (#65)" {
    local bs='\'
    # only the escaped form exists: the plain REVOKE is refused
    mock_mysql 'case "$*" in *"ON "?"my_db"?*) echo "ERROR 1141: no such grant"; exit 1 ;; esac; exit 0'
    load_mysql_credentials
    run revoke_privileges "my_db" "shopuser"
    assert_success
}

@test "revoke_privileges fails when neither form could be revoked (#65)" {
    mock_mysql_failing_on "REVOKE ALL"
    run revoke_privileges "my_db" "shopuser"
    assert_failure
}

# --- review round 1: legacy grants, db info ---

@test "granting on a name with a wildcard drops the grant made on the plain name before (#65)" {
    mock_mysql 'echo "$*" >>"${TEST_TMPDIR}/q.log"; exit 0'
    load_mysql_credentials
    run grant_readonly "my_db" "shopuser"
    assert_success
    run grep -n 'REVOKE ALL PRIVILEGES ON `my_db`' "${TEST_TMPDIR}/q.log"
    assert_success
    # the new grant comes first, so the user is never without access
    local grant_line revoke_line
    grant_line=$(grep -n "GRANT SELECT" "${TEST_TMPDIR}/q.log" | head -1 | cut -d: -f1)
    revoke_line=$(grep -n 'REVOKE ALL PRIVILEGES ON `my_db`' "${TEST_TMPDIR}/q.log" | head -1 | cut -d: -f1)
    [[ "$grant_line" -lt "$revoke_line" ]]
}

@test "grant_privileges and grant_readwrite drop the plain-name grant too (#65)" {
    mock_mysql 'echo "$*" >>"${TEST_TMPDIR}/q.log"; exit 0'
    load_mysql_credentials
    run grant_privileges "my_db" "shopuser"
    assert_success
    run grant_readwrite "my_db" "shopuser"
    assert_success
    run grep -c 'REVOKE ALL PRIVILEGES ON `my_db`' "${TEST_TMPDIR}/q.log"
    assert_output "2"
}

@test "granting on a name without wildcards revokes nothing (#65)" {
    mock_mysql 'echo "$*" >>"${TEST_TMPDIR}/q.log"; exit 0'
    load_mysql_credentials
    run grant_privileges "shopdb" "shopuser"
    assert_success
    run grep -c "REVOKE" "${TEST_TMPDIR}/q.log"
    assert_output "0"
}

@test "a failing cleanup of the plain-name grant does not fail the grant (#65)" {
    mock_mysql 'echo "$*" >>"${TEST_TMPDIR}/q.log"; case "$*" in *REVOKE*) echo "ERROR 1141"; exit 1 ;; esac; exit 0'
    load_mysql_credentials
    run grant_privileges "my_db" "shopuser"
    assert_success
}

@test "show_db_info looks up grants under the plain and the escaped name (#65)" {
    local bs='\'
    mock_mysql 'echo "$*" >>"${TEST_TMPDIR}/q.log"; echo "COUNT(*)"; echo 1; exit 0'
    load_mysql_credentials
    run show_db_info "my_db"
    run grep "schema_privileges" "${TEST_TMPDIR}/q.log"
    assert_success
    assert_output --partial "'my_db'"
    assert_output --partial "'my${bs}${bs}_db'"
}

# --- review round 1: export_to_file paths ---

@test "export_to_file refuses '.' and '..' components and control characters (#62)" {
    mock_command "mysqldump" 'echo "data"'
    load_mysql_credentials
    require_root_controlled_path() { return 0; }
    local bad
    for bad in "/x/../etc/out.sql" "/x/./out.sql" "/x/a"$'\n'"b.sql" "/x/a"$'\t'"b.sql"; do
        run export_to_file "mydb" "$bad"
        assert_failure
        assert_output --partial "absolute"
    done
}

@test "export_to_file writes a plain and a gzip dump to a new file (#62)" {
    mock_command "mysqldump" 'echo "data"'
    load_mysql_credentials
    require_root_controlled_path() { return 0; }
    run export_to_file "mydb" "${TEST_TMPDIR}/out.sql"
    assert_success
    run cat "${TEST_TMPDIR}/out.sql"
    assert_output "data"
    run export_to_file "mydb" "${TEST_TMPDIR}/out.sql.gz"
    assert_success
    run gzip -dc "${TEST_TMPDIR}/out.sql.gz"
    assert_output "data"
}

@test "export_to_file removes a half-written dump when mysqldump fails (#62)" {
    mock_command "mysqldump" 'echo "partial"; exit 1'
    load_mysql_credentials
    require_root_controlled_path() { return 0; }
    run export_to_file "mydb" "${TEST_TMPDIR}/out.sql"
    assert_failure
    [[ ! -e "${TEST_TMPDIR}/out.sql" ]]
}

# --- review round 2 ---

@test "export_to_file does not overwrite a file that appears while the dump is written (#62)" {
    export TARGET="${TEST_TMPDIR}/out.sql"
    mock_command "mysqldump" 'echo precious >"$TARGET"; echo data'
    load_mysql_credentials
    require_root_controlled_path() { return 0; }
    run export_to_file "mydb" "$TARGET"
    assert_failure
    assert_output --partial "already exists"
    run cat "$TARGET"
    assert_output "precious"
    run ls -A "$TEST_TMPDIR"
    refute_output --partial "out.sql."
}

@test "export_to_file leaves no temporary file behind when mysqldump fails (#62)" {
    mock_command "mysqldump" 'echo "partial"; exit 1'
    load_mysql_credentials
    require_root_controlled_path() { return 0; }
    run export_to_file "mydb" "${TEST_TMPDIR}/out.sql"
    assert_failure
    run ls -A "$TEST_TMPDIR"
    refute_output --partial "out.sql"
}

# --- #60: restore runs the mysql client without its dangerous commands ---

_restore_recorder() {
    mock_command "mysql" 'echo "$*" >>"${TEST_TMPDIR}/mysql.calls"; cat >"${TEST_TMPDIR}/mysql.stdin"; exit 0'
    load_mysql_credentials
}

@test "restore_dump runs mysql with --binary-mode and --local-infile=0 for every format (#60)" {
    _restore_recorder
    echo "CREATE TABLE t (a int);" >"${TEST_TMPDIR}/d.sql"
    gzip -c "${TEST_TMPDIR}/d.sql" >"${TEST_TMPDIR}/d.sql.gz"
    mock_command "unzip" 'echo "CREATE TABLE t (a int);"'
    echo zip >"${TEST_TMPDIR}/d.sql.zip"
    local f
    for f in d.sql d.sql.gz d.sql.zip; do
        rm -f "${TEST_TMPDIR}/mysql.calls"
        run restore_dump "mydb" "${TEST_TMPDIR}/${f}"
        assert_success
        run cat "${TEST_TMPDIR}/mysql.calls"
        assert_output --partial "--binary-mode"
        assert_output --partial "--local-infile=0"
        run cat "${TEST_TMPDIR}/mysql.stdin"
        assert_output "CREATE TABLE t (a int);"
    done
}

@test "restore_dump reports a failing mysql (#60)" {
    mock_command "mysql" 'cat >/dev/null; echo "ERROR 1064"; exit 1'
    load_mysql_credentials
    echo "BROKEN" >"${TEST_TMPDIR}/d.sql"
    run restore_dump "mydb" "${TEST_TMPDIR}/d.sql"
    assert_failure
    assert_output --partial "Restore failed"
}

@test "restore_dump reports a gzip dump that cannot be read (#60)" {
    _restore_recorder
    echo "not gzip" >"${TEST_TMPDIR}/d.sql.gz"
    run restore_dump "mydb" "${TEST_TMPDIR}/d.sql.gz"
    assert_failure
    assert_output --partial "Restore failed"
}

# --- review round 3: export_to_file ---

@test "export_to_file says so when the filesystem cannot make the final name (#62)" {
    mock_command "mysqldump" 'echo data'
    load_mysql_credentials
    require_root_controlled_path() { return 0; }
    ln() { return 1; }
    run export_to_file "mydb" "${TEST_TMPDIR}/out.sql"
    assert_failure
    assert_output --partial "hard link"
    refute_output --partial "already exists"
    run ls -A "$TEST_TMPDIR"
    refute_output --partial "out.sql"
}

@test "export_to_file removes its temporary file when it is interrupted by INT or TERM (#62)" {
    export SUBPID_FILE="${TEST_TMPDIR}/subpid"
    load_mysql_credentials
    require_root_controlled_path() { return 0; }
    # A shell that was started with SIGINT ignored (a background job, some job
    # runners) cannot trap it, and neither can its subshells: the INT half then
    # tests nothing, so it is left out there
    local sigign=0 sig
    if [[ -r /proc/$$/status ]]; then
        sigign=$(awk '/^SigIgn:/ { print $2 }' /proc/$$/status)
        (((0x${sigign:-0} & 2) != 0)) && sigign=1 || sigign=0
    fi
    for sig in INT TERM; do
        if [[ "$sig" == "INT" && "$sigign" == "1" ]]; then
            echo "# SIGINT is ignored in this environment: INT not tested" >&3
            continue
        fi
        export SIGNAL="$sig"
        mock_command "mysqldump" 'echo "$PPID" >"$SUBPID_FILE"; kill -"$SIGNAL" "$PPID"; sleep 1'
        # Only the subshell that runs the dump may remove the file: the cleanup of
        # the calling function would hide a missing trap
        rm() { [[ "$BASHPID" == "$(cat "$SUBPID_FILE" 2>/dev/null)" ]] || return 0; command rm "$@"; }
        run export_to_file "mydb" "${TEST_TMPDIR}/out.sql"
        unset -f rm
        assert_failure
        run ls -A "$TEST_TMPDIR"
        refute_output --partial "out.sql."
    done
}

# --- review round 4: the MariaDB sandbox line breaks mysql --binary-mode (MDEV-34395) ---

@test "restore_dump drops the MariaDB sandbox line that --binary-mode cannot read (#60)" {
    _restore_recorder
    local f
    for f in '/*M!999999\- enable the sandbox mode */' '/*!999999\- enable the sandbox mode */'; do
        printf '%s\n' "$f" "CREATE TABLE t (a int);" >"${TEST_TMPDIR}/d.sql"
        run restore_dump "mydb" "${TEST_TMPDIR}/d.sql"
        assert_success
        run cat "${TEST_TMPDIR}/mysql.stdin"
        assert_output "CREATE TABLE t (a int);"
    done
}

@test "restore_dump drops the sandbox line from gzip dumps and from dumps with CRLF lines (#60)" {
    _restore_recorder
    printf '%s\r\n' '/*M!999999\- enable the sandbox mode */' "CREATE TABLE t (a int);" | gzip >"${TEST_TMPDIR}/d.sql.gz"
    run restore_dump "mydb" "${TEST_TMPDIR}/d.sql.gz"
    assert_success
    run cat "${TEST_TMPDIR}/mysql.stdin"
    refute_output --partial "sandbox"
    assert_output --partial "CREATE TABLE t"
}

@test "restore_dump drops the sandbox line from zip dumps too (#60)" {
    _restore_recorder
    mock_command "unzip" 'printf "%s\n" "/*M!999999\\- enable the sandbox mode */" "CREATE TABLE t (a int);"'
    echo zip >"${TEST_TMPDIR}/d.sql.zip"
    run restore_dump "mydb" "${TEST_TMPDIR}/d.sql.zip"
    assert_success
    run cat "${TEST_TMPDIR}/mysql.stdin"
    assert_output "CREATE TABLE t (a int);"
}

@test "restore_dump leaves every other line alone, also a later sandbox-like one (#60)" {
    _restore_recorder
    printf '%s\n' "-- first line" '/*M!999999\- enable the sandbox mode */' "CREATE TABLE t (a int);" >"${TEST_TMPDIR}/d.sql"
    run restore_dump "mydb" "${TEST_TMPDIR}/d.sql"
    assert_success
    run cmp "${TEST_TMPDIR}/d.sql" "${TEST_TMPDIR}/mysql.stdin"
    assert_success
}

# --- #42: export into a backup directory that does not exist yet ---

@test "export_to_file creates a missing default backup directory with mode 700 (#42)" {
    mock_command "mysqldump" 'echo "data"'
    load_mysql_credentials
    require_root_controlled_path() { return 0; }
    ST_DB_BACKUP_DIR="${TEST_TMPDIR}/fresh/backups"
    run export_to_file "mydb" "${ST_DB_BACKUP_DIR}/mydb_export.sql.gz"
    assert_success
    [[ -d "$ST_DB_BACKUP_DIR" ]]
    run stat -c '%a' "$ST_DB_BACKUP_DIR"
    assert_output "700"
    run gzip -dc "${ST_DB_BACKUP_DIR}/mydb_export.sql.gz"
    assert_output "data"
}

@test "export_to_file checks the parent directory before creating the default backup directory (#42)" {
    mock_command "mysqldump" 'echo "data"'
    load_mysql_credentials
    require_root_controlled_path() { return 1; }
    ST_DB_BACKUP_DIR="${TEST_TMPDIR}/fresh/backups"
    run export_to_file "mydb" "${ST_DB_BACKUP_DIR}/mydb_export.sql.gz"
    assert_failure
    [[ ! -e "$ST_DB_BACKUP_DIR" ]]
}

@test "export_to_file reports a default backup directory that cannot be created (#42)" {
    [[ "$EUID" -ne 0 ]] || skip "root can create directories anywhere"
    mock_command "mysqldump" 'echo "data"'
    load_mysql_credentials
    require_root_controlled_path() { return 0; }
    mkdir -p "${TEST_TMPDIR}/readonly"
    chmod 500 "${TEST_TMPDIR}/readonly"
    ST_DB_BACKUP_DIR="${TEST_TMPDIR}/readonly/backups"
    run export_to_file "mydb" "${ST_DB_BACKUP_DIR}/mydb_export.sql.gz"
    chmod 700 "${TEST_TMPDIR}/readonly"
    assert_failure
    assert_output --partial "Cannot create backup directory"
}

@test "export_to_file names a missing custom output directory instead of creating it (#42)" {
    mock_command "mysqldump" 'echo "data"'
    load_mysql_credentials
    require_root_controlled_path() { return 0; }
    ST_DB_BACKUP_DIR="${TEST_TMPDIR}/backups"
    run export_to_file "mydb" "${TEST_TMPDIR}/elsewhere/out.sql"
    assert_failure
    assert_output --partial "does not exist"
    [[ ! -e "${TEST_TMPDIR}/elsewhere" ]]
}
