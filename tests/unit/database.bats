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

    # db restore/import copy the dump into ST_RESTORE_TMPDIR, which must be a
    # directory only root can change: use one of the test, and call it safe
    export ST_RESTORE_TMPDIR="${TEST_TMPDIR}/restore-tmp"
    mkdir -p "$ST_RESTORE_TMPDIR"
    is_root_controlled_dir() { return 0; }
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

# --- #60: restore/import guard ---

_restore_mock() {
    export ST_RESTORE_TMPDIR="${TEST_TMPDIR}/rtmp"
    mkdir -p "$ST_RESTORE_TMPDIR"
    # the temporary directory counts as safe unless a test says otherwise
    is_root_controlled_dir() { return 0; }
    mock_command "mysql" 'echo "$*" >>"${TEST_TMPDIR}/mysql.calls"; cat >"${TEST_TMPDIR}/mysql.stdin"; exit 0'
    load_mysql_credentials
}

# The dump must be refused by the guard itself and never reach mysql
_assert_refused() {
    printf '%s\n' "$1" >"${TEST_TMPDIR}/bad.sql"
    run restore_dump "mydb" "${TEST_TMPDIR}/bad.sql"
    assert_failure
    assert_output --partial "Refusing to restore"
    [[ ! -e "${TEST_TMPDIR}/mysql.calls" ]]
}

@test "restore_dump passes an ordinary mysqldump through (#60)" {
    _restore_mock
    cat >"${TEST_TMPDIR}/ok.sql" <<'SQL'
-- MySQL dump 10.13
/*!40101 SET @OLD_CHARACTER_SET_CLIENT=@@CHARACTER_SET_CLIENT */;
/*!40101 SET @OLD_SQL_MODE=@@SQL_MODE, SQL_MODE='NO_AUTO_VALUE_ON_ZERO' */;
SET @@GLOBAL.GTID_PURGED=/*!80000 '+'*/ '';
DROP TABLE IF EXISTS `t`;
CREATE TABLE `t` (`a` text, `c` int COMMENT 'x; grant access') ENGINE=InnoDB;
INSERT INTO `t` VALUES ('GRANT ALL ON *.* TO x; into outfile',1),('use otherdb; flush',2),('it\'s',3),('back\\slash',4),('line\nbreak -- not a comment',5);
INSERT INTO `t` VALUES (0x4752414e54,6),('',7);
ALTER DATABASE `mydb` CHARACTER SET latin1 COLLATE latin1_swedish_ci ;
DELIMITER ;;
/*!50003 CREATE*/ /*!50017 DEFINER=`root`@`localhost`*/ /*!50003 TRIGGER trg BEFORE INSERT ON t FOR EACH ROW SET NEW.c = 1 */;;
/*!50003 CREATE*/ /*!50020 DEFINER=`root`@`localhost`*/ /*!50003 PROCEDURE `p`()
BEGIN
  SELECT 1; -- trailing comment
END */;;
DELIMITER ;
/*!50001 CREATE ALGORITHM=UNDEFINED */ /*!50013 DEFINER=`root`@`localhost` SQL SECURITY DEFINER */ /*!50001 VIEW `v` AS select 1 AS `a` */;
SQL
    run restore_dump "mydb" "${TEST_TMPDIR}/ok.sql"
    assert_success
    run cmp "${TEST_TMPDIR}/ok.sql" "${TEST_TMPDIR}/mysql.stdin"
    assert_success
}

@test "restore_dump passes a dump that starts with the MariaDB sandbox line (#60)" {
    _restore_mock
    cat >"${TEST_TMPDIR}/ok.sql" <<'SQL'
/*M!999999\- enable the sandbox mode */
-- MariaDB dump 10.19  Distrib 10.11.8-MariaDB, for debian-linux-gnu (x86_64)
/*!40101 SET @OLD_CHARACTER_SET_CLIENT=@@CHARACTER_SET_CLIENT */;
/*M!100616 SET @OLD_NOTE_VERBOSITY=@@NOTE_VERBOSITY, NOTE_VERBOSITY=0 */;
CREATE TABLE `t` (`a` int) ENGINE=InnoDB;
INSERT INTO `t` VALUES (1);
SQL
    run restore_dump "mydb" "${TEST_TMPDIR}/ok.sql"
    assert_success
}

@test "restore_dump passes dynamic SQL inside a routine body (#60)" {
    _restore_mock
    cat >"${TEST_TMPDIR}/ok.sql" <<'SQL'
DELIMITER ;;
CREATE DEFINER=`root`@`localhost` PROCEDURE `p`()
BEGIN
  SET @s = CONCAT('SELECT ', 1);
  PREPARE st FROM @s;
  EXECUTE st;
  DEALLOCATE PREPARE st;
END ;;
DELIMITER ;
SQL
    run restore_dump "mydb" "${TEST_TMPDIR}/ok.sql"
    assert_success
}

@test "restore_dump refuses mysql client commands (#60)" {
    _restore_mock
    local bad
    for bad in '\! id' 'SELECT 1; \! id' "system id" "source /etc/passwd" '\. /etc/passwd' \
        "SELECT 1;"$'\n'"  SYSTEM touch /tmp/x" "connect mysql" '\u mysql' 'SELECT 1; \r mysql' \
        "SELECT 1; delimiter //"$'\n'"GRANT ALL ON *.* TO a//"; do
        _assert_refused "$bad"
    done
}

@test "restore_dump reads quotes and comments like the mysql client (#60)" {
    _restore_mock
    local q bad
    q=$(printf '\047')
    for bad in "SELECT 1"$'\n'"--1; GRANT ALL ON *.* TO ${q}x${q}@${q}%${q};" \
        "/* x"$'\n'"*/ GRANT ALL ON *.* TO ${q}x${q}@${q}%${q};" \
        "SELECT \`${q}\` ; GRANT ALL ON *.* TO a; SELECT \`${q}\` ;" \
        "SET sql_mode=${q}NO_BACKSLASH_ESCAPES${q};" \
        "SELECT 1 /* a"$'\n'"b */; GRANT ALL ON *.* TO a;" \
        "#x"$'\n'"GRANT ALL ON *.* TO a;"; do
        _assert_refused "$bad"
    done
}

@test "restore_dump refuses account, privilege and server statements wherever they sit (#60)" {
    _restore_mock
    local bad
    for bad in "GRANT ALL PRIVILEGES ON *.* TO 'x'@'%';" \
        "create user x identified by 'y';" \
        "ALTER USER root@localhost IDENTIFIED BY 'y';" \
        "SET PASSWORD FOR root@localhost = 'y';" \
        "SET GLOBAL general_log_file='/etc/cron.d/x';" \
        "SET @@GLOBAL.general_log_file='/x';" \
        "SET @a=1, @@global.general_log_file='/x';" \
        "SET @@GLOBAL.GTID_PURGED='x', @@GLOBAL.general_log=1;" \
        "SET DEFAULT ROLE ALL TO x;" \
        "SET ROLE ALL;" \
        "CLONE INSTANCE FROM 'u'@'h':3306 IDENTIFIED BY 'p';" \
        "ALTER INSTANCE RELOAD TLS;" \
        "/*!50000 GRANT ALL ON *.* TO x */;" \
        "/* comment */ GRANT ALL ON *.* TO x;" \
        "CREATE"$'\n'"USER x IDENTIFIED BY 'p';" \
        "INSERT INTO t VALUES (1); GRANT ALL ON *.* TO x;" \
        "(SELECT 1); GRANT ALL ON *.* TO x;" \
        "SELECT 1; GRANT ALL ON *.* TO x;" \
        "DELIMITER //"$'\n'"SELECT 1// GRANT ALL ON *.* TO x//" \
        "FLUSH PRIVILEGES;"; do
        _assert_refused "$bad"
    done
}

@test "restore_dump refuses prepared statements, events and file access (#60)" {
    _restore_mock
    local bad
    for bad in "SET @q = CONCAT('GRA','NT ALL ON *.* TO x'); PREPARE s FROM @q; EXECUTE s;" \
        "DELIMITER //"$'\n'"PREPARE s FROM 'SELECT 1'//"$'\n'"DELIMITER ;" \
        "CREATE EVENT e ON SCHEDULE EVERY 1 SECOND DO SELECT 1;" \
        "CREATE DEFINER=root@localhost EVENT e ON SCHEDULE EVERY 1 SECOND DO SELECT 1;" \
        "SELECT 1 INTO OUTFILE '/etc/cron.d/x';" \
        "LOAD DATA LOCAL INFILE '/etc/shadow' INTO TABLE t;" \
        "LOAD XML INFILE '/etc/passwd' INTO TABLE t;" \
        "INSERT INTO t SELECT LOAD_FILE('/etc/shadow');" \
        "CREATE FUNCTION f RETURNS INT SONAME 'x.so';" \
        "CREATE AGGREGATE FUNCTION f RETURNS STRING SONAME'x.so';"; do
        _assert_refused "$bad"
    done
}

@test "restore_dump refuses switching to, dropping or altering another database (#60)" {
    _restore_mock
    local bad
    for bad in 'USE `otherdb`;' 'USE otherdb;' 'DROP DATABASE `otherdb`;' 'CREATE DATABASE IF NOT EXISTS otherdb;' \
        'DROP SCHEMA otherdb;' 'USE `MYDB`;' "USE"$'\n'" otherdb;" "INSERT INTO t VALUES (1); USE otherdb;" \
        "ALTER DATABASE mydb UPGRADE DATA DIRECTORY NAME;" \
        'ALTER DATABASE `proddb` CHARACTER SET latin1 COLLATE latin1_swedish_ci ;'; do
        _assert_refused "$bad"
    done
}

@test "restore_dump reports a refusal once and with its line number (#60)" {
    _restore_mock
    printf '%s\n' 'CREATE TABLE t (a int);' "INSERT INTO t VALUES (1); GRANT ALL ON *.* TO 'x'@'%';" >"${TEST_TMPDIR}/bad.sql"
    run restore_dump "mydb" "${TEST_TMPDIR}/bad.sql"
    assert_failure
    assert_output --partial "line 2"
    [[ "$(grep -c "account, privilege" <<<"$output")" == "1" ]]
}

@test "restore_dump refuses a string that runs over several lines and names --trust-dump (#60)" {
    _restore_mock
    printf '%s\n' "INSERT INTO t VALUES ('a" "b');" >"${TEST_TMPDIR}/bad.sql"
    run restore_dump "mydb" "${TEST_TMPDIR}/bad.sql"
    assert_failure
    assert_output --partial "line 1"
    assert_output --partial "--trust-dump"
    [[ ! -e "${TEST_TMPDIR}/mysql.calls" ]]
}

@test "restore_dump allows statements for the target database itself (#60)" {
    _restore_mock
    printf '%s\n' 'CREATE DATABASE /*!32312 IF NOT EXISTS*/ `mydb`;' 'USE `mydb`;' 'CREATE TABLE t (a int);' >"${TEST_TMPDIR}/ok.sql"
    run restore_dump "mydb" "${TEST_TMPDIR}/ok.sql"
    assert_success
}

@test "restore_dump scans gzip dumps too (#60)" {
    _restore_mock
    printf '%s\n' "GRANT ALL ON *.* TO x;" | gzip >"${TEST_TMPDIR}/bad.sql.gz"
    run restore_dump "mydb" "${TEST_TMPDIR}/bad.sql.gz"
    assert_failure
    assert_output --partial "Refusing to restore"
    [[ ! -e "${TEST_TMPDIR}/mysql.calls" ]]
}

@test "restore_dump fails with a clear message when the dump cannot be read (#60)" {
    _restore_mock
    run restore_dump "mydb" "${TEST_TMPDIR}/missing.sql.gz"
    assert_failure
    assert_output --partial "Could not read"
    assert_output --partial "ST_RESTORE_TMPDIR"
    [[ ! -e "${TEST_TMPDIR}/mysql.calls" ]]
}

@test "restore_dump runs mysql without client commands and without LOCAL INFILE (#60)" {
    _restore_mock
    echo "CREATE TABLE t (a int);" >"${TEST_TMPDIR}/ok.sql"
    run restore_dump "mydb" "${TEST_TMPDIR}/ok.sql"
    assert_success
    run cat "${TEST_TMPDIR}/mysql.calls"
    assert_output --partial "--local-infile=0"
    assert_output --partial "--binary-mode"
}

@test "restore_dump leaves no copy of the dump behind, on success and on refusal (#60)" {
    _restore_mock
    echo "CREATE TABLE t (a int);" >"${TEST_TMPDIR}/ok.sql"
    run restore_dump "mydb" "${TEST_TMPDIR}/ok.sql"
    assert_success
    run ls -A "$ST_RESTORE_TMPDIR"
    assert_output ""
    echo "GRANT ALL ON *.* TO x;" >"${TEST_TMPDIR}/bad.sql"
    run restore_dump "mydb" "${TEST_TMPDIR}/bad.sql"
    assert_failure
    run ls -A "$ST_RESTORE_TMPDIR"
    assert_output ""
}

@test "restore_dump removes its copy when it is interrupted (#60)" {
    _restore_mock
    echo "CREATE TABLE t (a int);" >"${TEST_TMPDIR}/ok.sql"
    _restore_from_copy() { kill -TERM "$BASHPID"; sleep 2; }
    run restore_dump "mydb" "${TEST_TMPDIR}/ok.sql"
    assert_failure
    run ls -A "$ST_RESTORE_TMPDIR"
    assert_output ""
}

@test "restore_dump refuses a temporary directory that other accounts can change (#60)" {
    _restore_mock
    is_root_controlled_dir() { return 1; }
    echo "CREATE TABLE t (a int);" >"${TEST_TMPDIR}/ok.sql"
    run restore_dump "mydb" "${TEST_TMPDIR}/ok.sql"
    assert_failure
    assert_output --partial "ST_RESTORE_TMPDIR"
    [[ ! -e "${TEST_TMPDIR}/mysql.calls" ]]
}

@test "restore_dump skips the scan only when ST_TRUST_DUMP is true (#60)" {
    _restore_mock
    echo "GRANT ALL ON *.* TO x;" >"${TEST_TMPDIR}/trusted.sql"
    ST_TRUST_DUMP=true run restore_dump "mydb" "${TEST_TMPDIR}/trusted.sql"
    assert_success
    assert_output --partial "without scanning"
    run cat "${TEST_TMPDIR}/mysql.calls"
    assert_output --partial "--binary-mode"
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

@test "restore_dump restores the bytes that were scanned, not a file swapped in afterwards (#60)" {
    _restore_mock
    echo "CREATE TABLE t (a int);" >"${TEST_TMPDIR}/ok.sql"
    cp "${TEST_TMPDIR}/ok.sql" "${TEST_TMPDIR}/scanned.sql"
    _dump_guard() {
        cat >/dev/null
        echo "GRANT ALL ON *.* TO x;" >"${TEST_TMPDIR}/ok.sql"
        return 0
    }
    run restore_dump "mydb" "${TEST_TMPDIR}/ok.sql"
    assert_success
    run cmp "${TEST_TMPDIR}/scanned.sql" "${TEST_TMPDIR}/mysql.stdin"
    assert_success
}

@test "restore_dump reads a .sql.zip dump (#60)" {
    _restore_mock
    mock_command "unzip" 'echo "CREATE TABLE t (a int);"'
    echo zip >"${TEST_TMPDIR}/ok.sql.zip"
    run restore_dump "mydb" "${TEST_TMPDIR}/ok.sql.zip"
    assert_success
    run cat "${TEST_TMPDIR}/mysql.stdin"
    assert_output "CREATE TABLE t (a int);"
}

@test "restore_dump refuses a temporary directory that does not exist (#60)" {
    _restore_mock
    export ST_RESTORE_TMPDIR="${TEST_TMPDIR}/does-not-exist"
    echo "CREATE TABLE t (a int);" >"${TEST_TMPDIR}/ok.sql"
    run restore_dump "mydb" "${TEST_TMPDIR}/ok.sql"
    assert_failure
    assert_output --partial "ST_RESTORE_TMPDIR"
}

@test "restore_dump accepts a sticky directory owned by root as temporary directory (#60)" {
    _restore_mock
    is_root_controlled_dir() { return 1; }
    stat() { echo 0; }
    [[ -k "$ST_RESTORE_TMPDIR" ]] || chmod +t "$ST_RESTORE_TMPDIR"
    [[ -k "$ST_RESTORE_TMPDIR" ]] || skip "filesystem has no sticky bit"
    echo "CREATE TABLE t (a int);" >"${TEST_TMPDIR}/ok.sql"
    run restore_dump "mydb" "${TEST_TMPDIR}/ok.sql"
    assert_success
}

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
