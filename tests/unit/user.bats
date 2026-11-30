#!/usr/bin/env bats
#
# Tests for SSH directory and key management in lib/user.sh. Root-only checks
# and commands are replaced by functions, since the test run is unprivileged.

load ../test_helper

KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGb9ECWmEzf6FQbrBZ9w7lshQhqowtrbLDFw4rXAxZ example@host"

setup() {
    TEST_TMPDIR="$(mktemp -d)"
    export TEST_TMPDIR NO_COLOR=1
    export ST_CONFIG_FILE="${TEST_TMPDIR}/config"
    export ST_AUDIT_LOG="${TEST_TMPDIR}/audit.log"
    export ST_AUDIT_LOGGING=true
    source_lib "user"

    HOME_DIR="${TEST_TMPDIR}/home"
    mkdir -p "$HOME_DIR"
    is_root_controlled_dir() { [[ -d "$1" && ! -L "$1" ]]; }
    chown() { :; }
    # Record every command that would run with the user's privileges
    run_as_user() {
        local user="$1"
        shift
        echo "as ${user}: $1" >>"${TEST_TMPDIR}/as-user.log"
        "$@"
    }
    linux_user_exists() { return 0; }
    get_user_domain() { echo "example.com"; }
    getent() { echo "dev1:x:1001:1001::${HOME_DIR}:/bin/bash"; }
}

teardown() {
    [[ -d "${TEST_TMPDIR:-}" ]] && rm -rf "$TEST_TMPDIR"
}

@test "create_ssh_dir creates .ssh and an empty authorized_keys as the user" {
    run create_ssh_dir "dev1" "$HOME_DIR"
    assert_success
    assert_file_exists "${HOME_DIR}/.ssh/authorized_keys"
    assert_file_contains "${TEST_TMPDIR}/as-user.log" "as dev1"
}

@test "create_ssh_dir refuses a home directory others can modify" {
    is_root_controlled_dir() { return 1; }
    run create_ssh_dir "dev1" "$HOME_DIR"
    assert_failure
    assert_not_exists "${HOME_DIR}/.ssh"
}

@test "create_ssh_dir refuses a symlinked .ssh directory" {
    mkdir "${TEST_TMPDIR}/elsewhere"
    ln -s "${TEST_TMPDIR}/elsewhere" "${HOME_DIR}/.ssh"
    [[ -L "${HOME_DIR}/.ssh" ]] || skip "filesystem has no symlink support"
    run create_ssh_dir "dev1" "$HOME_DIR"
    assert_failure
    assert_not_exists "${TEST_TMPDIR}/elsewhere/authorized_keys"
}

@test "create_ssh_dir fails when the file cannot be created as the user" {
    run_as_user() { return 1; }
    run create_ssh_dir "dev1" "$HOME_DIR"
    assert_failure
    assert_not_exists "${HOME_DIR}/.ssh/authorized_keys"
}

@test "add_ssh_key writes the key with the user's privileges" {
    mkdir -p "${HOME_DIR}/.ssh"
    touch "${HOME_DIR}/.ssh/authorized_keys"
    run add_ssh_key "dev1" "$KEY"
    assert_success
    assert_file_contains "${HOME_DIR}/.ssh/authorized_keys" "ssh-ed25519"
    assert_file_contains "${TEST_TMPDIR}/as-user.log" "as dev1"
}

@test "add_ssh_key does not touch the key file as root" {
    mkdir -p "${HOME_DIR}/.ssh"
    touch "${HOME_DIR}/.ssh/authorized_keys"
    run_as_user() { return 1; }
    run add_ssh_key "dev1" "$KEY"
    assert_failure
    assert_output --partial "Failed to add SSH key"
    run cat "${HOME_DIR}/.ssh/authorized_keys"
    assert_output ""
}

@test "add_ssh_key creates the .ssh directory when it is missing" {
    run add_ssh_key "dev1" "$KEY"
    assert_success
    assert_file_contains "${HOME_DIR}/.ssh/authorized_keys" "ssh-ed25519"
}

@test "add_ssh_key does not add the same key twice" {
    run add_ssh_key "dev1" "$KEY"
    run add_ssh_key "dev1" "$KEY"
    assert_success
    assert_output --partial "already exists"
    run grep -c "ssh-ed25519" "${HOME_DIR}/.ssh/authorized_keys"
    assert_output "1"
}

@test "add_ssh_key refuses a user that is not a domain user" {
    get_user_domain() { return 1; }
    run add_ssh_key "admin" "$KEY"
    assert_failure
    assert_output --partial "not a domain user"
    assert_not_exists "${HOME_DIR}/.ssh"
}
