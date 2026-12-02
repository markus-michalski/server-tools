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
    mkdir -p "${ST_CREDENTIAL_DIR}" "${ST_BACKUP_DIR}"
    source_lib "backup"
}

teardown() {
    [[ -d "${TEST_TMPDIR:-}" ]] && rm -rf "$TEST_TMPDIR"
}

@test "create_backup creates tar.gz file" {
    # Create a source file to backup
    echo "test content" > "${TEST_TMPDIR}/testfile.txt"

    run create_backup "${TEST_TMPDIR}/testfile.txt" "test_backup"
    assert_success

    # Verify backup file exists
    local backup_count
    backup_count=$(ls "${ST_BACKUP_DIR}"/test_backup_*.tar.gz 2>/dev/null | wc -l)
    assert_equal "$backup_count" "1"
}

@test "create_backup fails for nonexistent source" {
    run create_backup "${TEST_TMPDIR}/nonexistent" "test"
    assert_failure
    assert_output --partial "does not exist"
}

@test "create_backup creates backup directory if missing" {
    export ST_BACKUP_DIR="${TEST_TMPDIR}/new_backups"
    echo "test" > "${TEST_TMPDIR}/testfile.txt"

    # Don't use 'run' - mkdir needs to happen in current shell
    create_backup "${TEST_TMPDIR}/testfile.txt" "test"
    assert_dir_exists "${ST_BACKUP_DIR}"
}

@test "backup_before_delete skips when disabled" {
    ST_AUTO_BACKUP=false
    run backup_before_delete "${TEST_TMPDIR}/something" "test"
    assert_success
}

@test "backup_before_delete skips when target missing" {
    run backup_before_delete "${TEST_TMPDIR}/nonexistent" "test"
    assert_success
}

@test "backup_before_delete creates backup for existing target" {
    echo "important data" > "${TEST_TMPDIR}/important.txt"

    run backup_before_delete "${TEST_TMPDIR}/important.txt" "important"
    assert_success
    assert_output --partial "Backup created"
}

# Issue #58: with --yes (ST_AUTO_CONFIRM) the "Continue without backup?" prompt
# answered itself, so a failed backup did not stop the deletion.
@test "backup_before_delete aborts under --yes when the backup fails (issue #58)" {
    echo "important data" > "${TEST_TMPDIR}/important.txt"
    mock_command "tar" 'exit 1'
    export ST_AUTO_CONFIRM=true

    run backup_before_delete "${TEST_TMPDIR}/important.txt" "important"
    assert_failure
    assert_output --partial "--allow-no-backup"
}

@test "backup_before_delete continues under --yes only with --allow-no-backup (issue #58)" {
    echo "important data" > "${TEST_TMPDIR}/important.txt"
    mock_command "tar" 'exit 1'
    export ST_AUTO_CONFIRM=true
    export ST_ALLOW_NO_BACKUP=true

    run backup_before_delete "${TEST_TMPDIR}/important.txt" "important"
    assert_success
    assert_output --partial "without a backup"
}

@test "backup_before_delete still asks interactively when the backup fails (issue #58)" {
    echo "important data" > "${TEST_TMPDIR}/important.txt"
    mock_command "tar" 'exit 1'

    run backup_before_delete "${TEST_TMPDIR}/important.txt" "important" <<<"y"
    assert_success
    run backup_before_delete "${TEST_TMPDIR}/important.txt" "important" <<<"n"
    assert_failure
}

@test "list_backups shows no backups message when empty" {
    rm -rf "${ST_BACKUP_DIR}"/*

    run list_backups
    assert_success
    assert_output --partial "No backups found"
}

@test "list_backups shows existing backups" {
    touch "${ST_BACKUP_DIR}/test_20250101_120000.tar.gz"

    run list_backups
    assert_success
    assert_output --partial "test_20250101_120000.tar.gz"
}

@test "cleanup_old_backups removes old files" {
    # Create an old backup file (set modification time to 60 days ago)
    local old_backup="${ST_BACKUP_DIR}/old_backup_20240101.tar.gz"
    touch -d "60 days ago" "$old_backup"

    # Create a recent backup
    local new_backup="${ST_BACKUP_DIR}/new_backup_20250218.tar.gz"
    touch "$new_backup"

    run cleanup_old_backups
    assert_success

    # Old backup should be removed, new should remain
    assert_file_not_exists "$old_backup"
    assert_file_exists "$new_backup"
}

# Issue #32: ((count++)) returns exit 1 when count is 0, aborting the loop
# under `set -e` after the first file. Run under the same strict mode as
# bin/server-tools so a buggy increment truncates the cleanup.
@test "cleanup_old_backups removes ALL old files under set -e (issue #32)" {
    local old1="${ST_BACKUP_DIR}/old1_20240101.tar.gz"
    local old2="${ST_BACKUP_DIR}/old2_20240101.tar.gz"
    touch -d "60 days ago" "$old1"
    touch -d "61 days ago" "$old2"

    run bash -c "set -euo pipefail; source '${PROJECT_ROOT}/lib/backup.sh'; cleanup_old_backups"
    assert_success

    assert_file_not_exists "$old1"
    assert_file_not_exists "$old2"
}

# Issue #32: list_backups advertised an automatic cleanup that never runs
# (cleanup_old_backups is not called from any runtime path). The message is
# removed so the output does not promise a retention behaviour that is absent.
@test "list_backups does not advertise an inactive auto-cleanup (issue #32)" {
    touch "${ST_BACKUP_DIR}/test_20250101_120000.tar.gz"

    run list_backups
    assert_success
    refute_output --partial "Auto-cleanup"
}
