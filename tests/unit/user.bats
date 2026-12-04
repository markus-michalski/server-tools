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
    # The home directory is root's; .ssh stands for a directory the user owns.
    # A marker file named .untrusted makes any directory count as modifiable.
    is_root_controlled_dir() { [[ -d "$1" && ! -L "$1" && "$1" != */.ssh && ! -e "$1/.untrusted" ]]; }
    path_owner_uid() { echo 0; }
    id() { echo 1001; }
    # Record root's ownership changes and every command run as the user
    chown() { echo "root: chown $*" >>"${TEST_TMPDIR}/commands.log"; }
    run_as_user() {
        local user="$1"
        shift
        echo "as ${user}: $1" >>"${TEST_TMPDIR}/commands.log"
        "$@"
    }
    linux_user_exists() { return 0; }
    get_user_domain() { echo "example.com"; }
    getent() { echo "dev1:x:1001:1001::${HOME_DIR}:/bin/bash"; }
}

make_hard_link() {
    touch "$1"
    ln "$1" "$2" 2>/dev/null || skip "no hard link support"
    [[ "$(stat -c %h "$1")" == "2" ]] || skip "no hard link support"
}

existing_keys() {
    mkdir -p "${HOME_DIR}/.ssh"
    printf '%s\n' "ssh-ed25519 AAAAexisting old@host" >"${HOME_DIR}/.ssh/authorized_keys"
}

# Stubs for create_domain_user up to the point where it would call useradd
stub_domain_user_creation() {
    _WEB_ROOT="${TEST_TMPDIR}/www"
    mkdir -p "${_WEB_ROOT}/example.com/html" "${_WEB_ROOT}/example.com/logs"
    linux_user_exists() { return 1; }
    # "getent passwd" lists no domain users, "getent passwd <name>" finds nobody
    getent() { [[ $# -eq 1 ]]; }
    check_acl_support() { return 0; }
    apache_vhost_exists() { return 0; }
    useradd() { echo "useradd $*" >>"${TEST_TMPDIR}/commands.log"; return 1; }
}

teardown() {
    [[ -d "${TEST_TMPDIR:-}" ]] && rm -rf "$TEST_TMPDIR"
}

@test "create_ssh_dir hands only the directory to the user and creates the key file as the user" {
    run create_ssh_dir "dev1" "$HOME_DIR"
    assert_success
    assert_file_exists "${HOME_DIR}/.ssh/authorized_keys"
    run cat "${TEST_TMPDIR}/commands.log"
    assert_line --index 0 "root: chown -h dev1:dev1 ${HOME_DIR}/.ssh"
    assert_line --index 1 "as dev1: sh"
    assert_equal "${#lines[@]}" 2
}

@test "create_ssh_dir keeps existing keys and leaves their ownership to the user" {
    existing_keys
    run create_ssh_dir "dev1" "$HOME_DIR"
    assert_success
    run cat "${HOME_DIR}/.ssh/authorized_keys"
    assert_output "ssh-ed25519 AAAAexisting old@host"
    run grep -F "chown -h dev1:dev1 ${HOME_DIR}/.ssh/authorized_keys" "${TEST_TMPDIR}/commands.log"
    assert_failure
}

@test "create_ssh_dir does not chown a symlinked key file, even in a root-only directory" {
    mkdir -p "${HOME_DIR}/.ssh"
    touch "${TEST_TMPDIR}/target"
    ln -s "${TEST_TMPDIR}/target" "${HOME_DIR}/.ssh/authorized_keys"
    [[ -L "${HOME_DIR}/.ssh/authorized_keys" ]] || skip "filesystem has no symlink support"
    is_root_controlled_dir() { [[ -d "$1" && ! -L "$1" ]]; }
    run create_ssh_dir "dev1" "$HOME_DIR"
    assert_failure
    run grep -F "authorized_keys" "${TEST_TMPDIR}/commands.log"
    assert_failure
}

@test "create_ssh_dir does not chown a key file with a second name" {
    mkdir -p "${HOME_DIR}/.ssh"
    make_hard_link "${TEST_TMPDIR}/target" "${HOME_DIR}/.ssh/authorized_keys"
    is_root_controlled_dir() { [[ -d "$1" && ! -L "$1" ]]; }
    run create_ssh_dir "dev1" "$HOME_DIR"
    assert_success
    run grep -F "chown -h dev1:dev1 ${HOME_DIR}/.ssh/authorized_keys" "${TEST_TMPDIR}/commands.log"
    assert_failure
}

@test "create_ssh_dir does not create the target of a dangling key file link" {
    mkdir -p "${HOME_DIR}/.ssh" "${TEST_TMPDIR}/elsewhere"
    touch "${TEST_TMPDIR}/elsewhere/keys"
    ln -s "${TEST_TMPDIR}/elsewhere/keys" "${HOME_DIR}/.ssh/authorized_keys"
    [[ -L "${HOME_DIR}/.ssh/authorized_keys" ]] || skip "filesystem has no symlink support"
    rm "${TEST_TMPDIR}/elsewhere/keys"
    run create_ssh_dir "dev1" "$HOME_DIR"
    assert_failure
    assert_not_exists "${TEST_TMPDIR}/elsewhere/keys"
}

@test "add_ssh_key does not write through a symlinked key file" {
    mkdir -p "${HOME_DIR}/.ssh"
    echo "untouched" >"${TEST_TMPDIR}/target"
    ln -s "${TEST_TMPDIR}/target" "${HOME_DIR}/.ssh/authorized_keys"
    [[ -L "${HOME_DIR}/.ssh/authorized_keys" ]] || skip "filesystem has no symlink support"
    run add_ssh_key "dev1" "$KEY"
    assert_failure
    assert_output --partial "regular file"
    run cat "${TEST_TMPDIR}/target"
    assert_output "untouched"
}

@test "add_ssh_key reports a command that timed out" {
    mkdir -p "${HOME_DIR}/.ssh"
    touch "${HOME_DIR}/.ssh/authorized_keys"
    run_as_user() { return 124; }
    run add_ssh_key "dev1" "$KEY"
    assert_failure
    assert_output --partial "timed out"
}

@test "create_ssh_dir reports the exit status of a failed command" {
    run_as_user() { return 7; }
    run create_ssh_dir "dev1" "$HOME_DIR"
    assert_failure
    assert_output --partial "exit status 7"
}

@test "create_domain_user checks what the logs directory contains" {
    stub_domain_user_creation
    make_hard_link "${TEST_TMPDIR}/target" "${_WEB_ROOT}/example.com/logs/access.log"
    run create_domain_user "example.com" "dev1"
    assert_failure
    assert_output --partial "access.log"
    assert_not_exists "${TEST_TMPDIR}/commands.log"
}

@test "create_ssh_dir sets modes 700 and 600" {
    run create_ssh_dir "dev1" "$HOME_DIR"
    assert_success
    probe="${TEST_TMPDIR}/probe"
    touch "$probe"
    chmod 600 "$probe"
    [[ "$(stat -c %a "$probe")" == "600" ]] || skip "filesystem ignores chmod"
    run stat -c %a "${HOME_DIR}/.ssh" "${HOME_DIR}/.ssh/authorized_keys"
    assert_line --index 0 "700"
    assert_line --index 1 "600"
}

@test "create_ssh_dir hands over a key file that root put into a root-only directory" {
    existing_keys
    is_root_controlled_dir() { [[ -d "$1" && ! -L "$1" ]]; }
    run create_ssh_dir "dev1" "$HOME_DIR"
    assert_success
    run cat "${TEST_TMPDIR}/commands.log"
    assert_line --index 0 "root: chown -h dev1:dev1 ${HOME_DIR}/.ssh/authorized_keys"
}

@test "create_ssh_dir refuses a .ssh directory of another account" {
    existing_keys
    path_owner_uid() { echo 33; }
    run create_ssh_dir "dev1" "$HOME_DIR"
    assert_failure
    assert_output --partial "another account"
    assert_not_exists "${TEST_TMPDIR}/commands.log"
}

@test "create_ssh_dir refuses a key file that is not a regular file" {
    mkdir -p "${HOME_DIR}/.ssh/authorized_keys"
    run create_ssh_dir "dev1" "$HOME_DIR"
    assert_failure
    assert_output --partial "regular file"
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
    run cat "${TEST_TMPDIR}/commands.log"
    assert_output "as dev1: sh"
}

@test "add_ssh_key starts a new line when the file does not end with one" {
    mkdir -p "${HOME_DIR}/.ssh"
    printf '%s' "ssh-ed25519 AAAAexisting old@host" >"${HOME_DIR}/.ssh/authorized_keys"
    run add_ssh_key "dev1" "$KEY"
    assert_success
    run cat "${HOME_DIR}/.ssh/authorized_keys"
    assert_line --index 0 "ssh-ed25519 AAAAexisting old@host"
    assert_line --index 1 "$KEY"
}

@test "add_ssh_key refuses a key file that is not a regular file" {
    mkdir -p "${HOME_DIR}/.ssh/authorized_keys"
    run add_ssh_key "dev1" "$KEY"
    assert_failure
}

@test "add_ssh_key stops when the .ssh directory cannot be set up" {
    mkdir -p "${HOME_DIR}/.ssh"
    touch "${HOME_DIR}/.untrusted"
    run add_ssh_key "dev1" "$KEY"
    assert_failure
    assert_not_exists "${HOME_DIR}/.ssh/authorized_keys"
    assert_not_exists "${TEST_TMPDIR}/commands.log"
}

@test "create_domain_user does not create a user for a domain others can modify" {
    stub_domain_user_creation
    touch "${_WEB_ROOT}/example.com/.untrusted"
    run create_domain_user "example.com" "dev1"
    assert_failure
    assert_output --partial "vhost harden --domain example.com"
    assert_not_exists "${TEST_TMPDIR}/commands.log"
}

@test "create_domain_user checks the logs directory too" {
    stub_domain_user_creation
    touch "${_WEB_ROOT}/example.com/logs/.untrusted"
    run create_domain_user "example.com" "dev1"
    assert_failure
    assert_output --partial "vhost harden --domain example.com"
    assert_not_exists "${TEST_TMPDIR}/commands.log"
}

@test "create_domain_user refuses a symlinked html directory" {
    stub_domain_user_creation
    rmdir "${_WEB_ROOT}/example.com/html"
    mkdir "${TEST_TMPDIR}/elsewhere"
    ln -s "${TEST_TMPDIR}/elsewhere" "${_WEB_ROOT}/example.com/html"
    [[ -L "${_WEB_ROOT}/example.com/html" ]] || skip "filesystem has no symlink support"
    run create_domain_user "example.com" "dev1"
    assert_failure
    assert_output --partial "symlink"
    assert_not_exists "${TEST_TMPDIR}/commands.log"
}

@test "create_domain_user reaches useradd for a clean domain" {
    stub_domain_user_creation
    run create_domain_user "example.com" "dev1"
    assert_failure
    assert_file_contains "${TEST_TMPDIR}/commands.log" "useradd"
}

@test "create_domain_user finds the nginx vhost and does not warn when ST_WEBSERVER=nginx (#40)" {
    stub_domain_user_creation
    ST_WEBSERVER=nginx
    apache_vhost_exists() { return 1; }
    nginx_vhost_exists() { return 0; }
    run create_domain_user "example.com" "dev1"
    assert_output --partial "Creating user"
    refute_output --partial "No Apache vhost"
    refute_output --partial "No nginx vhost"
    assert_file_contains "${TEST_TMPDIR}/commands.log" "useradd"
}

@test "create_domain_user names nginx, not Apache, when the nginx vhost is missing (#40)" {
    stub_domain_user_creation
    ST_WEBSERVER=nginx
    apache_vhost_exists() { return 0; }
    nginx_vhost_exists() { return 1; }
    confirm() { return 1; }
    run create_domain_user "example.com" "dev1"
    assert_failure
    assert_output --partial "No nginx vhost found"
    refute_output --partial "Apache"
}

@test "create_domain_user names Apache when the Apache vhost is missing (#40)" {
    stub_domain_user_creation
    ST_WEBSERVER=apache
    apache_vhost_exists() { return 1; }
    nginx_vhost_exists() { return 0; }
    confirm() { return 1; }
    run create_domain_user "example.com" "dev1"
    assert_failure
    assert_output --partial "No Apache vhost found"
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

# --- delete_domain_user reports a failed userdel (issue #59) ---

@test "delete_domain_user fails and reports no deletion when userdel fails (issue #59)" {
    export ST_AUTO_CONFIRM=true
    linux_user_exists() { return 0; }
    get_user_domain() { echo "example.com"; }
    resolve_domain_paths() {
        _USER_HOME="${TEST_TMPDIR}/home"
        _USER_HTML_DIR="${_USER_HOME}/html"
        _USER_LOGS_DIR="${_USER_HOME}/logs"
    }
    remove_acl_rules() { :; }
    usermod() { return 0; }
    pkill() { return 1; }
    pgrep() { return 1; }
    sleep() { :; }
    userdel() { return 1; }
    run delete_domain_user "devuser"
    assert_failure
    refute_output --partial "deleted. Domain"
}

# --- #63: ACL setup/removal and the order of delete_domain_user ---

_acl_dirs() {
    mkdir -p "${HOME_DIR}/html" "${HOME_DIR}/logs"
}

@test "apply_acl_rules refuses an html directory that is a symlink (#63)" {
    mkdir -p "${TEST_TMPDIR}/elsewhere" "${HOME_DIR}/logs"
    ln -s "${TEST_TMPDIR}/elsewhere" "${HOME_DIR}/html"
    [[ -L "${HOME_DIR}/html" ]] || skip "filesystem has no symlink support"
    chown() { echo "chown $*" >>"${TEST_TMPDIR}/calls"; }
    setfacl() { echo "setfacl $*" >>"${TEST_TMPDIR}/calls"; }
    run apply_acl_rules "dev1" "${HOME_DIR}/html" "${HOME_DIR}/logs"
    assert_failure
    [[ ! -e "${TEST_TMPDIR}/calls" ]]
}

@test "apply_acl_rules never follows symlinks while walking (#63)" {
    _acl_dirs
    chown() { echo "chown $*" >>"${TEST_TMPDIR}/calls"; }
    setfacl() { echo "setfacl $*" >>"${TEST_TMPDIR}/calls"; }
    run apply_acl_rules "dev1" "${HOME_DIR}/html" "${HOME_DIR}/logs"
    assert_success
    run grep -c "^setfacl" "${TEST_TMPDIR}/calls"
    local total="$output"
    run grep -c "^setfacl -R -P" "${TEST_TMPDIR}/calls"
    assert_output "$total"
}

@test "remove_acl_rules fails when ownership cannot be restored (#63)" {
    _acl_dirs
    chown() { return 1; }
    setfacl() { return 0; }
    run remove_acl_rules "dev1" "${HOME_DIR}/html" "${HOME_DIR}/logs"
    assert_failure
}

@test "remove_acl_rules fails when the ACLs cannot be removed (#63)" {
    _acl_dirs
    chown() { return 0; }
    setfacl() { return 1; }
    run remove_acl_rules "dev1" "${HOME_DIR}/html" "${HOME_DIR}/logs"
    assert_failure
}

@test "remove_acl_rules tolerates a missing logs directory (#63)" {
    mkdir -p "${HOME_DIR}/html"
    chown() { return 0; }
    setfacl() { return 0; }
    run remove_acl_rules "dev1" "${HOME_DIR}/html" "${HOME_DIR}/logs"
    assert_success
}

_delete_mocks() {
    export ST_AUTO_CONFIRM=true
    linux_user_exists() { return 0; }
    get_user_domain() { echo "example.com"; }
    resolve_domain_paths() {
        _USER_HOME="${TEST_TMPDIR}/home"
        _USER_HTML_DIR="${_USER_HOME}/html"
        _USER_LOGS_DIR="${_USER_HOME}/logs"
    }
    usermod() { echo "usermod" >>"${TEST_TMPDIR}/order"; }
    pkill() { echo "pkill" >>"${TEST_TMPDIR}/order"; return 0; }
    pgrep() { return 1; }
    remove_acl_rules() { echo "remove_acl" >>"${TEST_TMPDIR}/order"; }
    userdel() { echo "userdel" >>"${TEST_TMPDIR}/order"; }
    sleep() { :; }
}

@test "delete_domain_user locks the account and stops its processes before touching files (#63)" {
    _delete_mocks
    run delete_domain_user "devuser"
    assert_success
    local seq
    seq=$(grep -v "^pkill$" "${TEST_TMPDIR}/order" | tr '\n' ' ')
    assert_equal "$seq" "usermod remove_acl userdel "
    # the first pkill comes after the lock and before the ACL removal
    local first_pkill first_acl
    first_pkill=$(grep -n "^pkill$" "${TEST_TMPDIR}/order" | head -1 | cut -d: -f1)
    first_acl=$(grep -n "^remove_acl$" "${TEST_TMPDIR}/order" | cut -d: -f1)
    [[ "$first_pkill" -gt 1 && "$first_pkill" -lt "$first_acl" ]]
}

@test "delete_domain_user stops without changing anything when the account cannot be locked (#63)" {
    _delete_mocks
    usermod() { return 1; }
    run delete_domain_user "devuser"
    assert_failure
    [[ ! -e "${TEST_TMPDIR}/order" ]]
}

@test "delete_domain_user stops when processes of the user survive (#63)" {
    _delete_mocks
    pgrep() { return 0; }
    run delete_domain_user "devuser"
    assert_failure
    run grep -c "remove_acl\|userdel" "${TEST_TMPDIR}/order"
    assert_output "0"
}

@test "delete_domain_user does not delete the user when ownership cannot be restored (#63)" {
    _delete_mocks
    remove_acl_rules() { echo "remove_acl" >>"${TEST_TMPDIR}/order"; return 1; }
    run delete_domain_user "devuser"
    assert_failure
    run grep -c "userdel" "${TEST_TMPDIR}/order"
    assert_output "0"
}

# --- review round 1: ACL helpers, delete preflight, create rollback ---

@test "remove_acl_rules refuses an html path that is a regular file (#63)" {
    mkdir -p "${HOME_DIR}/logs"
    echo x >"${HOME_DIR}/html"
    chown() { echo "chown $*" >>"${TEST_TMPDIR}/calls"; }
    setfacl() { echo "setfacl $*" >>"${TEST_TMPDIR}/calls"; }
    run remove_acl_rules "dev1" "${HOME_DIR}/html" "${HOME_DIR}/logs"
    assert_failure
    [[ ! -e "${TEST_TMPDIR}/calls" ]]
}

@test "remove_acl_rules refuses an html directory that is a symlink (#63)" {
    mkdir -p "${TEST_TMPDIR}/elsewhere" "${HOME_DIR}/logs"
    ln -s "${TEST_TMPDIR}/elsewhere" "${HOME_DIR}/html"
    [[ -L "${HOME_DIR}/html" ]] || skip "filesystem has no symlink support"
    chown() { echo "chown $*" >>"${TEST_TMPDIR}/calls"; }
    setfacl() { echo "setfacl $*" >>"${TEST_TMPDIR}/calls"; }
    run remove_acl_rules "dev1" "${HOME_DIR}/html" "${HOME_DIR}/logs"
    assert_failure
    [[ ! -e "${TEST_TMPDIR}/calls" ]]
}

@test "apply_acl_rules refuses an html tree that holds a file with a second hard link (#65)" {
    _acl_dirs
    echo content >"${HOME_DIR}/html/a"
    ln "${HOME_DIR}/html/a" "${HOME_DIR}/html/b"
    [[ "$(stat -c '%h' "${HOME_DIR}/html/a")" -gt 1 ]] || skip "filesystem has no hard link support"
    chown() { echo "chown $*" >>"${TEST_TMPDIR}/calls"; }
    setfacl() { echo "setfacl $*" >>"${TEST_TMPDIR}/calls"; }
    run apply_acl_rules "dev1" "${HOME_DIR}/html" "${HOME_DIR}/logs"
    assert_failure
    assert_output --partial "hard link"
    [[ ! -e "${TEST_TMPDIR}/calls" ]]
}

@test "apply_acl_rules proceeds for an html tree of single-linked files (#65)" {
    _acl_dirs
    echo content >"${HOME_DIR}/html/a"
    chown() { echo "chown $*" >>"${TEST_TMPDIR}/calls"; }
    setfacl() { echo "setfacl $*" >>"${TEST_TMPDIR}/calls"; }
    run apply_acl_rules "dev1" "${HOME_DIR}/html" "${HOME_DIR}/logs"
    assert_success
    run grep -c "^chown " "${TEST_TMPDIR}/calls"
    assert_output "1"
}

@test "apply_acl_rules ignores a hard-linked file under logs/, which it does not chown (#65)" {
    _acl_dirs
    echo content >"${HOME_DIR}/logs/a.log"
    ln "${HOME_DIR}/logs/a.log" "${HOME_DIR}/logs/b.log"
    [[ "$(stat -c '%h' "${HOME_DIR}/logs/a.log")" -gt 1 ]] || skip "filesystem has no hard link support"
    chown() { echo "chown $*" >>"${TEST_TMPDIR}/calls"; }
    setfacl() { echo "setfacl $*" >>"${TEST_TMPDIR}/calls"; }
    run apply_acl_rules "dev1" "${HOME_DIR}/html" "${HOME_DIR}/logs"
    assert_success
}

@test "apply_acl_rules refuses a hard link that stays inside html/ and says what to do (#65)" {
    _acl_dirs
    mkdir -p "${HOME_DIR}/html/sub"
    echo content >"${HOME_DIR}/html/a"
    ln "${HOME_DIR}/html/a" "${HOME_DIR}/html/sub/b"
    [[ "$(stat -c '%h' "${HOME_DIR}/html/a")" -gt 1 ]] || skip "filesystem has no hard link support"
    chown() { echo "chown $*" >>"${TEST_TMPDIR}/calls"; }
    setfacl() { echo "setfacl $*" >>"${TEST_TMPDIR}/calls"; }
    run apply_acl_rules "dev1" "${HOME_DIR}/html" "${HOME_DIR}/logs"
    assert_failure
    assert_output --partial "Replace each of them by a copy"
    [[ ! -e "${TEST_TMPDIR}/calls" ]]
}

@test "apply_acl_rules refuses when the scan for hard links fails (#65)" {
    _acl_dirs
    find() { return 1; }
    chown() { echo "chown $*" >>"${TEST_TMPDIR}/calls"; }
    setfacl() { echo "setfacl $*" >>"${TEST_TMPDIR}/calls"; }
    run apply_acl_rules "dev1" "${HOME_DIR}/html" "${HOME_DIR}/logs"
    assert_failure
    assert_output --partial "Could not scan"
    [[ ! -e "${TEST_TMPDIR}/calls" ]]
}

@test "remove_acl_rules restores only the departing user's files (chown --from, #65)" {
    _acl_dirs
    chown() { echo "chown $*" >>"${TEST_TMPDIR}/calls"; }
    setfacl() { echo "setfacl $*" >>"${TEST_TMPDIR}/calls"; }
    run remove_acl_rules "dev1" "${HOME_DIR}/html" "${HOME_DIR}/logs"
    assert_success
    run grep -Fx "chown -Rh --from=dev1 www-data:www-data ${HOME_DIR}/html" "${TEST_TMPDIR}/calls"
    assert_success
}

@test "apply_acl_rules refuses a logs path that is not a directory (#63)" {
    mkdir -p "${HOME_DIR}/html"
    echo x >"${HOME_DIR}/logs"
    chown() { echo "chown $*" >>"${TEST_TMPDIR}/calls"; }
    setfacl() { echo "setfacl $*" >>"${TEST_TMPDIR}/calls"; }
    run apply_acl_rules "dev1" "${HOME_DIR}/html" "${HOME_DIR}/logs"
    assert_failure
    [[ ! -e "${TEST_TMPDIR}/calls" ]]
}

@test "remove_acl_rules strips the ACLs before it changes the owner, and www-data's access first (#63)" {
    _acl_dirs
    chown() { echo "chown $*" >>"${TEST_TMPDIR}/calls"; }
    setfacl() { echo "setfacl $*" >>"${TEST_TMPDIR}/calls"; }
    run remove_acl_rules "dev1" "${HOME_DIR}/html" "${HOME_DIR}/logs"
    assert_success
    local top strip own
    top=$(grep -n "^setfacl -x u:www-data ${HOME_DIR}/html$" "${TEST_TMPDIR}/calls" | head -1 | cut -d: -f1)
    strip=$(grep -n "^setfacl -R -P -b ${HOME_DIR}/html$" "${TEST_TMPDIR}/calls" | head -1 | cut -d: -f1)
    own=$(grep -n "^chown -Rh --from=dev1 www-data:www-data ${HOME_DIR}/html$" "${TEST_TMPDIR}/calls" | head -1 | cut -d: -f1)
    [[ -n "$top" && -n "$strip" && -n "$own" ]]
    [[ "$top" -lt "$strip" && "$strip" -lt "$own" ]]
}

@test "delete_domain_user checks html and logs before it locks anything (#63)" {
    _delete_mocks
    mkdir -p "${TEST_TMPDIR}/home/logs"
    echo x >"${TEST_TMPDIR}/home/html"
    run delete_domain_user "devuser"
    assert_failure
    assert_output --partial "Nothing was changed"
    [[ ! -e "${TEST_TMPDIR}/order" ]]
}

@test "delete_domain_user tells how to unlock the account when it stops after locking (#63)" {
    _delete_mocks
    remove_acl_rules() { echo "remove_acl" >>"${TEST_TMPDIR}/order"; return 1; }
    run delete_domain_user "devuser"
    assert_failure
    assert_output --partial "usermod --unlock"
}

_create_mocks() {
    export ST_AUTO_CONFIRM=true
    ST_USER_DEFAULT_SHELL=/bin/bash
    resolve_domain_paths() {
        _USER_HOME="${TEST_TMPDIR}/home"
        _USER_HTML_DIR="${_USER_HOME}/html"
        _USER_LOGS_DIR="${_USER_HOME}/logs"
    }
    mkdir -p "${TEST_TMPDIR}/home/html"
    require_root_controlled_path() { return 0; }
    check_acl_support() { return 0; }
    get_domain_user() { return 1; }
    linux_user_exists() { return 1; }
    apache_vhost_exists() { return 0; }
    useradd() { return 0; }
    create_ssh_dir() { return 0; }
    apply_acl_rules() { return 1; }
    remove_acl_rules() { echo "remove_acl" >>"${TEST_TMPDIR}/order"; return 0; }
    userdel() { echo "userdel" >>"${TEST_TMPDIR}/order"; return 0; }
}

@test "create_domain_user gives ownership back before it removes the user after an ACL failure (#63)" {
    _create_mocks
    run create_domain_user "example.com" "newdev"
    assert_failure
    run cat "${TEST_TMPDIR}/order"
    assert_output "remove_acl
userdel"
}

@test "create_domain_user keeps the user when ownership cannot be given back (#63)" {
    _create_mocks
    remove_acl_rules() { echo "remove_acl" >>"${TEST_TMPDIR}/order"; return 1; }
    run create_domain_user "example.com" "newdev"
    assert_failure
    assert_output --partial "NOT removed"
    [[ "$(grep -c '^userdel$' "${TEST_TMPDIR}/order")" == "0" ]]
}

# --- set_user_password: generated password must be recoverable (#44) ---------

_password_mocks() {
    export ST_CREDENTIAL_DIR="${TEST_TMPDIR}/credentials"
    export ST_CREDENTIAL_FILE_PERMISSIONS=600
    linux_user_exists() { return 0; }
    chpasswd() { cat >/dev/null; }
    generate_password() { echo "GeneratedSecret123"; }
}

@test "set_user_password stores a generated password in a root-only credential file (#44)" {
    _password_mocks
    run set_user_password "dev1"
    assert_success

    local cred_file="${ST_CREDENTIAL_DIR}/dev1.user.txt"
    assert_file_exists "$cred_file"
    run cat "$cred_file"
    assert_output --partial "Username: dev1"
    assert_output --partial "Password: GeneratedSecret123"
}

@test "set_user_password writes the credential file with mode 600 (#44)" {
    _password_mocks
    set_user_password "dev1"

    local perms
    perms=$(stat -c '%a' "${ST_CREDENTIAL_DIR}/dev1.user.txt")
    assert_equal "$perms" "600"
}

@test "set_user_password creates a missing credential directory with mode 700 (#44)" {
    _password_mocks
    run set_user_password "dev1"
    assert_success
    local perms
    perms=$(stat -c '%a' "$ST_CREDENTIAL_DIR")
    assert_equal "$perms" "700"
}

@test "set_user_password replaces the credential file on a second run (#44)" {
    _password_mocks
    set_user_password "dev1"
    generate_password() { echo "SecondSecret456"; }
    run set_user_password "dev1"
    assert_success
    run cat "${ST_CREDENTIAL_DIR}/dev1.user.txt"
    assert_output --partial "Password: SecondSecret456"
    refute_output --partial "GeneratedSecret123"
}

@test "set_user_password does not store a credential file for a supplied password (#44)" {
    _password_mocks
    run set_user_password "dev1" "ExplicitPass123"
    assert_success
    assert_file_not_exists "${ST_CREDENTIAL_DIR}/dev1.user.txt"
}

@test "set_user_password removes the outdated credential file when a password is supplied (#44)" {
    _password_mocks
    set_user_password "dev1"
    assert_file_exists "${ST_CREDENTIAL_DIR}/dev1.user.txt"
    run set_user_password "dev1" "ExplicitPass123"
    assert_success
    assert_file_not_exists "${ST_CREDENTIAL_DIR}/dev1.user.txt"
}

@test "set_user_password fails without changing the account when the generated password cannot be saved (#44)" {
    _password_mocks
    chpasswd() { echo called >"${TEST_TMPDIR}/chpasswd_called"; cat >/dev/null; }
    safe_write_file() { return 1; }
    run set_user_password "dev1"
    assert_failure
    assert_output --partial "could not be saved"
    assert_file_not_exists "${TEST_TMPDIR}/chpasswd_called"
}

@test "set_user_password leaves no stored file behind when chpasswd fails (#44)" {
    _password_mocks
    chpasswd() { cat >/dev/null; return 1; }
    run set_user_password "dev1"
    assert_failure
    assert_file_not_exists "${ST_CREDENTIAL_DIR}/dev1.user.txt"
    assert_file_not_exists "${ST_CREDENTIAL_DIR}/dev1.user.txt.new"
}

@test "set_user_password keeps the earlier stored password when chpasswd fails (#44)" {
    _password_mocks
    set_user_password "dev1"
    generate_password() { echo "SecondSecret456"; }
    chpasswd() { cat >/dev/null; return 1; }
    run set_user_password "dev1"
    assert_failure
    run cat "${ST_CREDENTIAL_DIR}/dev1.user.txt"
    assert_output --partial "Password: GeneratedSecret123"
    refute_output --partial "SecondSecret456"
    assert_file_not_exists "${ST_CREDENTIAL_DIR}/dev1.user.txt.new"
}

@test "set_user_password reports an unrecoverable password when the final move fails (#44)" {
    _password_mocks
    # safe_write_file moves too: only the final move onto the stored file fails
    mv() {
        [[ "${*: -1}" == *"/dev1.user.txt" ]] && return 1
        command mv "$@"
    }
    run set_user_password "dev1"
    assert_failure
    assert_output --partial "not recoverable"
    assert_file_not_exists "${ST_CREDENTIAL_DIR}/dev1.user.txt.new"
}

@test "set_user_password leaves no temporary file after a successful run (#44)" {
    _password_mocks
    run set_user_password "dev1"
    assert_success
    assert_file_not_exists "${ST_CREDENTIAL_DIR}/dev1.user.txt.new"
}

@test "set_user_password does not share a file with a database called user-dev1 (#44)" {
    _password_mocks
    mkdir -p "$ST_CREDENTIAL_DIR"
    echo "database credentials" >"${ST_CREDENTIAL_DIR}/user-dev1.txt"
    run set_user_password "dev1"
    assert_success
    run cat "${ST_CREDENTIAL_DIR}/user-dev1.txt"
    assert_output "database credentials"
    assert_file_exists "${ST_CREDENTIAL_DIR}/dev1.user.txt"
}

@test "set_user_password stops when the password cannot be generated, also with errexit off (#44)" {
    _password_mocks
    chpasswd() { echo called >"${TEST_TMPDIR}/chpasswd_called"; cat >/dev/null; }
    generate_password() { return 1; }
    # the interactive menu calls it as `set_user_password ... || true`, which
    # switches errexit off inside the function
    local rc=0
    set_user_password "dev1" 2>"${TEST_TMPDIR}/err" || rc=$?
    assert_equal "$rc" "1"
    assert_file_not_exists "${TEST_TMPDIR}/chpasswd_called"
    assert_file_not_exists "${ST_CREDENTIAL_DIR}/dev1.user.txt"
    run grep -c "Password generation failed" "${TEST_TMPDIR}/err"
    assert_output "1"
}

@test "delete_domain_user removes the stored credentials of the user (#44)" {
    _delete_mocks
    export ST_CREDENTIAL_DIR="${TEST_TMPDIR}/credentials"
    mkdir -p "$ST_CREDENTIAL_DIR"
    echo "Password: x" >"${ST_CREDENTIAL_DIR}/devuser.user.txt"
    echo "database credentials" >"${ST_CREDENTIAL_DIR}/user-devuser.txt"
    run delete_domain_user "devuser"
    assert_success
    assert_file_not_exists "${ST_CREDENTIAL_DIR}/devuser.user.txt"
    assert_file_exists "${ST_CREDENTIAL_DIR}/user-devuser.txt"
}

@test "delete_domain_user keeps the stored credentials when userdel fails (#44)" {
    _delete_mocks
    userdel() { return 1; }
    export ST_CREDENTIAL_DIR="${TEST_TMPDIR}/credentials"
    mkdir -p "$ST_CREDENTIAL_DIR"
    echo "Password: x" >"${ST_CREDENTIAL_DIR}/devuser.user.txt"
    run delete_domain_user "devuser"
    assert_failure
    assert_file_exists "${ST_CREDENTIAL_DIR}/devuser.user.txt"
}

@test "generate_user_info prints the SSH key count once when there are no keys (#50)" {
    mkdir -p "${HOME_DIR}/.ssh"
    printf '%s\n' "# only a comment" >"${HOME_DIR}/.ssh/authorized_keys"
    run generate_user_info "dev1"
    assert_success
    assert_line "  SSH keys:    0"
    refute_line "0"
}

@test "generate_user_info prints 0 once for an empty authorized_keys file (#50)" {
    mkdir -p "${HOME_DIR}/.ssh"
    : >"${HOME_DIR}/.ssh/authorized_keys"
    run generate_user_info "dev1"
    assert_success
    assert_line "  SSH keys:    0"
    refute_line "0"
}

@test "generate_user_info counts the keys in authorized_keys (#50)" {
    mkdir -p "${HOME_DIR}/.ssh"
    printf '%s\n%s\n' "$KEY" "$KEY" >"${HOME_DIR}/.ssh/authorized_keys"
    run generate_user_info "dev1"
    assert_success
    assert_line "  SSH keys:    2"
    refute_line "0"
}

@test "generate_user_info reports a missing authorized_keys file without a count (#50)" {
    run generate_user_info "dev1"
    assert_success
    assert_line "  SSH keys:    (no authorized_keys file)"
}
