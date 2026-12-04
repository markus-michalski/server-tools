#!/bin/bash
# User library: per-domain SSH user management with ACL-based isolation
#
# Building blocks: atomic functions for user creation, ACL management, SSH setup
# High-level ops: create/delete/list/manage domain users
#
# Design: 1:1 mapping between user and domain. Multiple devs share one user
# with separate SSH keys. Isolation via POSIX ACLs (no chroot).

[[ -n "${_USER_SOURCED:-}" ]] && return
_USER_SOURCED=1

source "${BASH_SOURCE%/*}/core.sh"
source "${BASH_SOURCE%/*}/config.sh"
source "${BASH_SOURCE%/*}/security.sh"
source "${BASH_SOURCE%/*}/vhost.sh"

# =============================================================================
# BUILDING BLOCKS
# =============================================================================

# Check if a Linux system user exists
linux_user_exists() {
    local username="$1"
    getent passwd "$username" &>/dev/null
}

# Derive domain from a user's home directory
# Convention: home=/var/www/{domain} -> domain={domain}
get_user_domain() {
    local username="$1"
    local home
    home=$(getent passwd "$username" | cut -d: -f6)

    if [[ "$home" == "${_WEB_ROOT}/"* ]]; then
        basename "$home"
    else
        return 1
    fi
}

# Find the Linux user assigned to a domain (reverse lookup)
# Scans passwd for users with home=/var/www/{domain} and UID >= 1000
get_domain_user() {
    local domain="$1"
    local target_home="${_WEB_ROOT}/${domain}"
    local result
    result=$(getent passwd | awk -F: -v home="$target_home" '$6 == home && $3 >= 1000 { print $1; exit }')
    if [[ -n "$result" ]]; then
        echo "$result"
        return 0
    fi
    return 1
}

# Compute and validate domain paths
# Sets: _USER_HOME, _USER_HTML_DIR, _USER_LOGS_DIR
resolve_domain_paths() {
    local domain="$1"
    _USER_HOME="${_WEB_ROOT}/${domain}"
    _USER_HTML_DIR="${_USER_HOME}/html"
    _USER_LOGS_DIR="${_USER_HOME}/logs"

    if [[ ! -d "$_USER_HOME" ]]; then
        log_error "Domain directory does not exist: $_USER_HOME"
        return 1
    fi

    # Reject symlinks to prevent TOCTOU attacks
    if [[ -L "$_USER_HOME" ]]; then
        log_error "Domain path is a symlink (rejected for security): $_USER_HOME"
        return 1
    fi
}

# Verify ACL tools are installed and filesystem supports ACLs
check_acl_support() {
    if ! command_exists setfacl || ! command_exists getfacl; then
        log_error "ACL tools not installed. Install with: apt install acl"
        return 1
    fi

    # Read-only probe: check if getfacl works on the web root
    if [[ -d "$_WEB_ROOT" ]]; then
        if ! getfacl "$_WEB_ROOT" >/dev/null 2>&1; then
            log_error "Filesystem does not support ACLs. Mount with 'acl' option or use ext4/xfs."
            return 1
        fi
    fi
}

# Apply ACL rules for a user-domain binding
# html/: user owns, www-data gets ACL rwX
# logs/: root owns, user gets ACL rX (read-only)
apply_acl_rules() {
    local username="$1"
    local html_dir="$2"
    local logs_dir="$3"

    log_debug "Applying ACLs: $username -> $html_dir, $logs_dir"

    # The recursive changes below run as root: both targets must be real
    # directories, and -P (physical walk) keeps setfacl from following links
    # inside them. chown -h never follows links either.
    local dir
    for dir in "$html_dir" "$logs_dir"; do
        if [[ -L "$dir" || ! -d "$dir" ]]; then
            log_error "Not a plain directory (missing or a symlink): $dir"
            return 1
        fi
    done

    # A file with more than one hard link shares its inode with a name that may
    # sit outside this tree; a recursive chown would hand that inode over as
    # well. Refuse rather than change the ownership of something that is also
    # linked elsewhere. Only html/ is chowned below, so only html/ is checked.
    # Every multiply linked file is refused, also one whose names all lie inside
    # html/: telling those apart from links to the outside is not worth the
    # complexity. A scan that fails counts as "cannot prove it is safe".
    local linked
    if ! linked=$(find "$html_dir" -type f -links +1 -print 2>/dev/null); then
        log_error "Could not scan $html_dir for files with more than one hard link"
        return 1
    fi
    if [[ -n "$linked" ]]; then
        log_error "Refusing to change ownership: files with more than one hard link under $html_dir:"
        log_error "$linked"
        log_error "Replace each of them by a copy (also links that stay inside html/), then run this again."
        return 1
    fi

    # html/: change ownership to user, grant www-data ACL
    chown -Rh "${username}:${username}" "$html_dir" || {
        log_error "chown failed for $html_dir"
        return 1
    }
    setfacl -R -P -m "u:www-data:rwX" "$html_dir" || {
        log_error "setfacl failed for $html_dir"
        return 1
    }
    setfacl -R -P -d -m "u:www-data:rwX" "$html_dir" || {
        log_error "setfacl default failed for $html_dir"
        return 1
    }

    # logs/: keep ownership, grant user read-only ACL
    setfacl -R -P -m "u:${username}:rX" "$logs_dir" || {
        log_error "setfacl failed for $logs_dir"
        return 1
    }
    setfacl -R -P -d -m "u:${username}:rX" "$logs_dir" || {
        log_error "setfacl default failed for $logs_dir"
        return 1
    }

    log_debug "ACLs applied successfully"
}

# Remove ACL entries and restore www-data ownership
remove_acl_rules() {
    local username="$1"
    local html_dir="$2"
    local logs_dir="$3"

    log_debug "Removing ACLs for $username"

    # A directory that does not exist has nothing to restore; one that is a
    # symlink or not a directory is refused (the walk below runs as root)
    local dir
    for dir in "$html_dir" "$logs_dir"; do
        if [[ -L "$dir" || (-e "$dir" && ! -d "$dir") ]]; then
            log_error "Not a plain directory (symlink or file): $dir"
            return 1
        fi
    done

    # Restore html/ to www-data ownership, remove all ACLs. A failure is an
    # error: files left owned by the user's UID would fall to whoever gets
    # that UID next.
    if [[ -d "$html_dir" ]]; then
        # The webserver's PHP (www-data) has write access through an ACL and keeps
        # running while this happens. Take that access away from the top
        # directory first so it cannot rename the directories being walked, then
        # strip the ACLs, and only then hand the tree over. This narrows the
        # window; code running as www-data can still change files inside the tree.
        setfacl -x "u:www-data" "$html_dir" 2>/dev/null || true
        setfacl -R -P -b "$html_dir" || {
            log_error "Could not remove the ACLs of $html_dir"
            return 1
        }
        # Restore only the files the departing user owns (--from). This still
        # leaves nothing owned by the user's UID (the invariant below), but a
        # file that the user hard-linked from elsewhere and that is owned by
        # another account is left untouched, so a recursive chown cannot hand a
        # foreign inode to www-data.
        chown -Rh --from="$username" www-data:www-data "$html_dir" || {
            log_error "Could not restore ownership of $html_dir"
            return 1
        }
    fi

    # Remove only user-specific ACL entries from logs/
    if [[ -d "$logs_dir" ]]; then
        setfacl -R -P -x "u:${username}" "$logs_dir" 2>/dev/null || true
        setfacl -R -P -d -x "u:${username}" "$logs_dir" 2>/dev/null || true
    fi

    log_debug "ACLs removed"
}

# Create .ssh directory with correct permissions. The user owns the directory
# afterwards, so everything inside it is handled with the user's privileges.
create_ssh_dir() {
    local username="$1"
    local home_dir="$2"
    local ssh_dir="${home_dir}/.ssh"

    require_root_controlled_path "$home_dir" || return 1
    if [[ -L "$ssh_dir" ]]; then
        log_error "SSH directory is a symlink (rejected for security): $ssh_dir"
        return 1
    fi

    local keys="${ssh_dir}/authorized_keys"
    if [[ -e "$ssh_dir" ]]; then
        local owner uid
        owner=$(path_owner_uid "$ssh_dir") || return 1
        uid=$(id -u "$username") || return 1
        if [[ "$owner" != "0" && "$owner" != "$uid" ]]; then
            log_error "SSH directory belongs to another account, inspect it first: $ssh_dir"
            return 1
        fi
    fi

    # A key file in a directory only root can modify was put there by root
    if is_root_controlled_dir "$ssh_dir" && [[ -f "$keys" && ! -L "$keys" && "$(stat -c %h "$keys")" == "1" ]]; then
        chown -h "${username}:${username}" "$keys" || return 1
    fi

    mkdir -p "$ssh_dir" || return 1
    chown -h "${username}:${username}" "$ssh_dir" || return 1
    chmod 700 "$ssh_dir" || return 1
    local rc=0
    # shellcheck disable=SC2016 # $1 expands in the inner shell
    run_as_user "$username" sh -c 'umask 077; [ -e "$1" ] || [ -L "$1" ] || : >"$1"; [ ! -L "$1" ] && [ -f "$1" ] && chmod 600 "$1"' sh "$keys" || rc=$?
    if [[ $rc -ne 0 ]]; then
        log_error "Failed to set up $keys ($(describe_run_failure "$rc")). It must be a regular file owned by $username."
        return 1
    fi
}

# Generate formatted info for a domain user (output-only, no mutations)
generate_user_info() {
    local username="$1"
    local passwd_entry
    passwd_entry=$(getent passwd "$username")
    local home uid shell gecos
    IFS=: read -r _ _ uid _ gecos home shell <<<"$passwd_entry"
    local domain
    domain=$(basename "$home")

    echo "  Username:    $username"
    echo "  Domain:      $domain"
    echo "  UID:         $uid"
    echo "  Home:        $home"
    echo "  Shell:       $shell"

    if [[ -n "$gecos" ]]; then
        echo "  Info:        $gecos"
    fi

    # SSH key count
    local key_file="${home}/.ssh/authorized_keys"
    if [[ -f "$key_file" ]]; then
        local key_count
        key_count=$(grep -cE "^(sk-)?(ssh-|ecdsa-)" "$key_file" 2>/dev/null || true)
        key_count="${key_count:-0}"
        echo "  SSH keys:    $key_count"
    else
        echo "  SSH keys:    (no authorized_keys file)"
    fi

    # ACL status for html/
    if command_exists getfacl && [[ -d "${home}/html" ]]; then
        local html_owner
        html_owner=$(stat -c '%U' "${home}/html" 2>/dev/null || echo "unknown")
        echo "  html/ owner: $html_owner"
        if getfacl "${home}/html" 2>/dev/null | grep -q "user:www-data:"; then
            echo "  html/ ACL:   www-data access configured"
        else
            echo "  html/ ACL:   no www-data ACL found"
        fi
    fi
}

# =============================================================================
# HIGH-LEVEL OPERATIONS
# =============================================================================

# Create a Linux user for a domain with ACL-based isolation
create_domain_user() {
    local domain="$1"
    local username="$2"

    # Validation
    validate_input "$domain" "domain" || return 1
    validate_input "$username" "linux_username" || return 1

    # Check domain directory exists
    resolve_domain_paths "$domain" || return 1

    # What root changes below must be out of reach of other accounts (fail fast)
    if [[ -L "$_USER_HTML_DIR" || -L "$_USER_LOGS_DIR" ]]; then
        log_error "html and logs must be real directories, not symlinks: $_USER_HOME"
        return 1
    fi
    require_root_controlled_path "$_WEB_ROOT" || return 1
    if ! require_root_controlled_path "$_USER_HOME" \
        || { [[ -d "$_USER_LOGS_DIR" ]] && ! { require_root_controlled_path "$_USER_LOGS_DIR" && check_log_entries "$_USER_LOGS_DIR"; }; }; then
        log_error "To repair an existing domain run: server-tools vhost harden --domain $domain"
        return 1
    fi

    # Check ACL support before making any changes (fail fast)
    check_acl_support || return 1

    # Check: domain already has a user?
    local existing_user
    if existing_user=$(get_domain_user "$domain") && [[ -n "$existing_user" ]]; then
        log_error "Domain '$domain' already has user '$existing_user'. One user per domain."
        return 1
    fi

    # Check: Linux user already exists?
    if linux_user_exists "$username"; then
        log_error "Linux user '$username' already exists"
        return 1
    fi

    # Warn if no vhost exists
    if ! _ws_dispatch vhost_exists "$domain"; then
        local ws_label="Apache"
        [[ "${ST_WEBSERVER:-apache}" == "nginx" ]] && ws_label="nginx"
        log_warn "No ${ws_label} vhost found for '$domain'. User will be created but web access may not work."
        confirm "Continue without vhost?" || return 1
    fi

    # Validate shell path
    # Validate shell path (must be absolute, no traversal)
    if [[ "$ST_USER_DEFAULT_SHELL" != /* ]]; then
        log_error "Shell must be an absolute path: $ST_USER_DEFAULT_SHELL"
        return 1
    fi
    if [[ ! -x "$ST_USER_DEFAULT_SHELL" ]]; then
        log_error "Configured shell does not exist or is not executable: $ST_USER_DEFAULT_SHELL"
        return 1
    fi
    if [[ -f /etc/shells ]] && ! grep -qxF "$ST_USER_DEFAULT_SHELL" /etc/shells; then
        log_warn "Shell '$ST_USER_DEFAULT_SHELL' is not listed in /etc/shells"
    fi

    log_info "Creating user '$username' for domain '$domain'..."

    # Phase 1: Create Linux user (no home dir creation, it already exists)
    if ! useradd \
        --home-dir "$_USER_HOME" \
        --no-create-home \
        --shell "$ST_USER_DEFAULT_SHELL" \
        --comment "server-tools domain user for ${domain}" \
        "$username"; then
        log_error "useradd failed"
        return 1
    fi

    # Phase 2: Create .ssh directory
    local ssh_preexisted=false
    [[ -d "${_USER_HOME}/.ssh" ]] && ssh_preexisted=true

    if ! create_ssh_dir "$username" "$_USER_HOME"; then
        log_error ".ssh setup failed, rolling back user..."
        [[ "$ssh_preexisted" == "false" ]] && rm -rf "${_USER_HOME}/.ssh"
        userdel "$username" 2>/dev/null
        return 1
    fi

    # Phase 3: Apply ACLs
    if ! apply_acl_rules "$username" "$_USER_HTML_DIR" "$_USER_LOGS_DIR"; then
        log_error "ACL setup failed, rolling back..."
        # Part of html/ may already belong to the new user: give it back first,
        # so no file stays owned by a UID that is about to disappear
        if ! remove_acl_rules "$username" "$_USER_HTML_DIR" "$_USER_LOGS_DIR"; then
            log_error "Rollback could not restore ownership; the user '$username' was NOT removed. Check ${_USER_HTML_DIR} and remove the user by hand."
            return 1
        fi
        [[ "$ssh_preexisted" == "false" ]] && rm -rf "${_USER_HOME}/.ssh"
        userdel "$username" 2>/dev/null
        return 1
    fi

    audit_log "INFO" "Created domain user: $username for $domain"
    log_info "User '$username' created for domain '$domain'"
    echo ""
    echo "  Username:  $username"
    echo "  Domain:    $domain"
    echo "  Home:      $_USER_HOME"
    echo "  Shell:     $ST_USER_DEFAULT_SHELL"
    echo ""
    echo "  Next steps:"
    echo "  - Add SSH key: server-tools user add-key --username $username --key \"ssh-ed25519 ...\""
    echo "  - Set password: server-tools user set-password --username $username"
}

# Delete a domain user and restore permissions
delete_domain_user() {
    local username="$1"

    validate_input "$username" "linux_username" || return 1

    if ! linux_user_exists "$username"; then
        log_error "User '$username' does not exist"
        return 1
    fi

    local domain
    domain=$(get_user_domain "$username") || {
        log_error "User '$username' is not a domain user (home not under ${_WEB_ROOT}/)"
        return 1
    }

    resolve_domain_paths "$domain" || return 1

    # Check before the account is locked: a layout that remove_acl_rules refuses
    # must not leave the user locked out with its processes killed
    local dir
    for dir in "$_USER_HTML_DIR" "$_USER_LOGS_DIR"; do
        if [[ -L "$dir" || (-e "$dir" && ! -d "$dir") ]]; then
            log_error "Not a plain directory (symlink or file): $dir. Nothing was changed."
            return 1
        fi
    done

    echo "WARNING: This will delete user '$username' and restore '$domain' to www-data ownership."
    echo "  Files in ${_USER_HTML_DIR}/ will NOT be deleted, only re-owned."
    confirm "Delete user '$username'?" || {
        echo "Aborted."
        return 1
    }

    log_info "Deleting user '$username' (domain: $domain)..."

    # 1. Lock the account so no new login can start while the user is removed
    if ! usermod --lock --expiredate 1 "$username"; then
        log_error "Could not lock '$username'. Nothing was changed."
        return 1
    fi

    # 2. Stop the user's processes (SIGTERM first, then SIGKILL) BEFORE touching
    #    its files: a running process could otherwise create files or swap
    #    directories while ownership is being restored
    pkill -u "$username" 2>/dev/null || true
    sleep 1
    pkill -9 -u "$username" 2>/dev/null || true
    # Wait for processes to terminate (max 5 seconds)
    local wait_count=0
    while pgrep -u "$username" >/dev/null 2>&1 && [[ $wait_count -lt 10 ]]; do
        sleep 0.5
        wait_count=$((wait_count + 1))
    done
    if pgrep -u "$username" >/dev/null 2>&1; then
        log_error "Processes of '$username' are still running. The account is locked; ownership and the user were not changed. To unlock it: usermod --unlock --expiredate '' $username"
        return 1
    fi

    # 3. Remove ACLs and restore ownership (before deleting user, so UID resolves)
    if ! remove_acl_rules "$username" "$_USER_HTML_DIR" "$_USER_LOGS_DIR"; then
        log_error "Ownership could not be restored. The account is locked but still exists: files owned by it must not be orphaned. To unlock it: usermod --unlock --expiredate '' $username"
        return 1
    fi

    # 4. Remove .ssh directory
    rm -rf "${_USER_HOME:?}/.ssh"

    # 5. Delete user (--remove not used, we handle cleanup ourselves)
    if ! userdel "$username" 2>/dev/null; then
        log_error "userdel failed for '$username'. The user still exists; ACLs and the .ssh directory were already removed."
        return 1
    fi

    # A stored password of the deleted account would only mislead later
    local stored_credentials
    stored_credentials=$(user_credentials_file "$username")
    if [[ -e "$stored_credentials" ]]; then
        if rm -f -- "$stored_credentials"; then
            log_info "Removed stored credentials of '$username': $stored_credentials"
        else
            log_warn "Could not remove stored credentials: $stored_credentials"
        fi
    fi

    audit_log "INFO" "Deleted domain user: $username (domain: $domain)"
    log_info "User '$username' deleted. Domain '$domain' restored to www-data ownership."
}

# List all domain users
list_domain_users() {
    print_header "Domain Users"

    local found=0
    printf "  %-20s %-30s %s\n" "USERNAME" "DOMAIN" "SHELL"
    printf "  %-20s %-30s %s\n" "--------" "------" "-----"

    while IFS=: read -r username _ uid _ _ home shell; do
        if [[ "$home" == "${_WEB_ROOT}/"* ]] && [[ "$uid" -ge 1000 ]]; then
            local domain
            domain=$(basename "$home")
            printf "  %-20s %-30s %s\n" "$username" "$domain" "$shell"
            found=1
        fi
    done < <(getent passwd)

    if [[ $found -eq 0 ]]; then
        echo "  No domain users found."
    fi
}

# Add an SSH public key to a domain user
add_ssh_key() {
    local username="$1"
    local key="$2"

    validate_input "$username" "linux_username" || return 1
    validate_input "$key" "ssh_public_key" || return 1

    if ! linux_user_exists "$username"; then
        log_error "User '$username' does not exist"
        return 1
    fi

    if ! get_user_domain "$username" >/dev/null; then
        log_error "User '$username' is not a domain user (home not under ${_WEB_ROOT}/)"
        return 1
    fi

    local home
    home=$(getent passwd "$username" | cut -d: -f6)
    local auth_keys="${home}/.ssh/authorized_keys"

    if [[ ! -f "$auth_keys" ]]; then
        create_ssh_dir "$username" "$home" || return 1
    fi

    # Runs as the user, who owns the directory. Exit status 3 reports a duplicate.
    # A missing newline at the end of the file is added before the new key.
    # shellcheck disable=SC2016 # $1 and $2 expand in the inner shell
    local script='[ ! -L "$2" ] && [ -f "$2" ] || exit 4
grep -qxF -e "$1" "$2" && exit 3
if [ -s "$2" ] && [ -n "$(tail -c 1 "$2")" ]; then echo >>"$2" || exit 1; fi
printf "%s\n" "$1" >>"$2" && chmod 600 "$2"'
    local rc=0
    run_as_user "$username" sh -c "$script" sh "$key" "$auth_keys" || rc=$?

    if [[ $rc -eq 3 ]]; then
        log_warn "Key already exists in authorized_keys"
        return 0
    fi
    if [[ $rc -ne 0 ]]; then
        log_error "Failed to add SSH key to $auth_keys ($(describe_run_failure "$rc")). It must be a regular file owned by $username."
        return 1
    fi

    audit_log "INFO" "Added SSH key for user: $username"
    log_info "SSH key added for '$username'"
}

# Path of the credential file of a system user. A database name can never
# contain a dot, so this file cannot collide with a database's <name>.txt.
user_credentials_file() {
    printf '%s/%s.user.txt' "$ST_CREDENTIAL_DIR" "$1"
}

# Persist a generated user password to a root-only credential file so that
# non-interactive callers (cron, ssh without a tty, redirected output) can
# recover it. Mirrors how database credentials are stored (safe_write_file,
# mode ST_CREDENTIAL_FILE_PERMISSIONS, default 600).
save_user_password_credentials() {
    local username="$1"
    local password="$2"
    local credentials_file="${3:-}"
    if [[ -z "$credentials_file" ]]; then
        credentials_file=$(user_credentials_file "$username")
    fi

    # Ensure credential directory exists with strict permissions
    if [[ ! -d "$ST_CREDENTIAL_DIR" ]]; then
        if ! (umask 077 && mkdir -p -- "$ST_CREDENTIAL_DIR"); then
            log_error "Cannot create credential directory: $ST_CREDENTIAL_DIR"
            return 1
        fi
    fi

    local content
    content="# Login credentials for system user: ${username}
# Created: $(date '+%Y-%m-%d %H:%M:%S')
# =========================================

Username: ${username}
Password: ${password}
"

    safe_write_file "$credentials_file" "$content" "$ST_CREDENTIAL_FILE_PERMISSIONS"
}

# Set or generate password for a domain user
set_user_password() {
    local username="$1"
    local password="${2:-}"
    local generated=false

    validate_input "$username" "linux_username" || return 1

    if ! linux_user_exists "$username"; then
        log_error "User '$username' does not exist"
        return 1
    fi

    if [[ -z "$password" ]]; then
        # The menu calls this function with errexit off, so a failed generation
        # must be caught here: an empty password would otherwise be set
        if ! password=$(generate_password "") || [[ -z "$password" ]]; then
            log_error "Password generation failed. Nothing was changed."
            return 1
        fi
        generated=true
        log_info "Generated secure password (${#password} chars)"
    else
        validate_input "$password" "password" || return 1
    fi

    # Reject colons in password (chpasswd format is user:pass)
    if [[ "$password" == *:* ]]; then
        log_error "Password must not contain ':' (conflicts with chpasswd format)"
        return 1
    fi

    local credentials_file
    credentials_file=$(user_credentials_file "$username")

    # A generated password is shown only on a terminal; in non-interactive use
    # (cron, ssh without a tty, redirected output) it would otherwise be lost.
    # Store it in a root-only credential file BEFORE the account is changed, so
    # a failed write never leaves an account with an unknown password. It is
    # written next to the final file and only moved into place once chpasswd
    # worked: a failed chpasswd must not destroy the stored password of the
    # earlier, still valid one.
    local pending_file="${credentials_file}.new"
    if [[ "$generated" == true ]]; then
        if ! save_user_password_credentials "$username" "$password" "$pending_file"; then
            rm -f -- "$pending_file"
            log_error "The generated password could not be saved. Nothing was changed."
            return 1
        fi
    fi

    if ! echo "${username}:${password}" | chpasswd; then
        rm -f -- "$pending_file"
        log_error "Failed to set password for '$username'"
        return 1
    fi

    audit_log "INFO" "Password set for domain user: $username"
    log_info "Password set for '$username'"

    if [[ "$generated" == true ]]; then
        if ! mv -f -- "$pending_file" "$credentials_file"; then
            rm -f -- "$pending_file"
            log_error "Password for '$username' was set, but the generated password could not be saved and is not recoverable. Reset it with: passwd $username"
            return 1
        fi
        log_info "Credentials saved: ${credentials_file}"
    elif [[ -e "$credentials_file" ]]; then
        # The stored password is no longer valid
        rm -f -- "$credentials_file"
        log_info "Removed outdated credential file: ${credentials_file}"
    fi

    # Only show password on terminal (not in pipes/scripts)
    if [[ -t 1 ]]; then
        echo ""
        echo "  Username: $username"
        echo "  Password: $password"
    fi
}

# Display detailed info about a domain user
show_user_info() {
    local username="$1"

    validate_input "$username" "linux_username" || return 1

    if ! linux_user_exists "$username"; then
        log_error "User '$username' does not exist"
        return 1
    fi

    print_header "User: $username"
    generate_user_info "$username"
}
