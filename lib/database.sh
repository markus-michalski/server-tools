#!/bin/bash
# Database library: composable MySQL database and user management
#
# Architecture: building blocks + high-level operations
# - Building blocks: one atomic operation each, independently testable
# - High-level ops: compose blocks into workflows, add validation + logging

[[ -n "${_DATABASE_SOURCED:-}" ]] && return
_DATABASE_SOURCED=1

source "${BASH_SOURCE%/*}/core.sh"
source "${BASH_SOURCE%/*}/config.sh"
source "${BASH_SOURCE%/*}/security.sh"
source "${BASH_SOURCE%/*}/backup.sh"

# MySQL credentials check (loaded on demand)
_MYSQL_LOADED=false

# =============================================================================
# BUILDING BLOCKS - atomic operations, composable
# =============================================================================

# Verify MySQL config file exists and has safe permissions
load_mysql_credentials() {
    [[ "$_MYSQL_LOADED" == "true" ]] && return 0

    if [[ ! -f "$ST_MYSQL_CONFIG_FILE" ]]; then
        log_error "MySQL config not found: $ST_MYSQL_CONFIG_FILE"
        return 1
    fi

    # Warn if config file has insecure permissions
    local perms
    perms=$(stat -c '%a' "$ST_MYSQL_CONFIG_FILE" 2>/dev/null)
    if [[ -n "$perms" ]] && [[ "$perms" != "600" ]] && [[ "$perms" != "400" ]]; then
        log_warn "MySQL config has insecure permissions ($perms): $ST_MYSQL_CONFIG_FILE"
        log_warn "Recommendation: chmod 600 $ST_MYSQL_CONFIG_FILE"
    fi

    _MYSQL_LOADED=true
    log_debug "MySQL config verified: $ST_MYSQL_CONFIG_FILE"
}

# Test MySQL connectivity
mysql_check_connection() {
    if ! "$(mysql_bin)" --defaults-file="${ST_MYSQL_CONFIG_FILE}" -e "SELECT 1" &>/dev/null; then
        log_error "Cannot connect to MySQL. Check credentials in $ST_MYSQL_CONFIG_FILE"
        audit_log "ERROR" "MySQL connection failed"
        return 1
    fi
}

# Execute a MySQL query with connection check
# The query is passed on stdin rather than via -e so that queries containing
# secrets (e.g. CREATE USER ... IDENTIFIED BY '<password>') never appear in the
# mysql process argument vector, where other local users could read them via
# ps / /proc/<pid>/cmdline for the lifetime of the process.
mysql_cmd() {
    local query="$1"
    mysql_check_connection || return 1
    "$(mysql_bin)" --defaults-file="${ST_MYSQL_CONFIG_FILE}" 2>&1 <<<"$query"
}

# Check if a database exists
db_exists() {
    local db_name="$1"
    local escaped
    escaped=$(mysql_escape "$db_name")
    mysql_cmd "USE \`${escaped}\`" &>/dev/null
}

# Check if a MySQL user exists
user_exists() {
    local username="$1"
    local escaped
    escaped=$(mysql_escape "$username")
    local result
    result=$(mysql_cmd "SELECT COUNT(*) FROM mysql.user WHERE user='${escaped}'" 2>/dev/null | tail -1)
    [[ "$result" -gt 0 ]] 2>/dev/null
}

# Create a database (no user, no grants)
create_db_only() {
    local db_name="$1"
    local charset="${2:-$ST_DEFAULT_CHARSET}"
    local collation="${3:-$ST_DEFAULT_COLLATION}"
    local escaped
    escaped=$(mysql_escape "$db_name")

    # Whitelist validation for charset and collation (prevent SQL injection)
    if [[ ! "$charset" =~ ^[a-zA-Z0-9_]+$ ]]; then
        log_error "Invalid charset: $charset"
        return 1
    fi
    if [[ ! "$collation" =~ ^[a-zA-Z0-9_]+$ ]]; then
        log_error "Invalid collation: $collation"
        return 1
    fi

    if db_exists "$db_name"; then
        log_error "Database '$db_name' already exists"
        return 1
    fi

    mysql_cmd "CREATE DATABASE \`${escaped}\` CHARACTER SET ${charset} COLLATE ${collation}"
}

# Create a MySQL user (no database, no grants)
create_user_only() {
    local username="$1"
    local password="$2"
    local host="${3:-localhost}"
    local escaped_user escaped_pass

    escaped_user=$(mysql_escape "$username")
    escaped_pass=$(mysql_escape "$password")

    mysql_cmd "CREATE USER IF NOT EXISTS '${escaped_user}'@'${host}' IDENTIFIED BY '${escaped_pass}'"
}

# Earlier versions granted on the plain database name. For a name with "_" or
# "%" MySQL keeps that as a separate entry from the escaped one, and the escaped
# entry (the more specific one) wins: left in place, an old grant would silently
# stop applying. After a new grant the old one is therefore removed, so the user
# ends up with exactly the privileges that were just granted. Nothing to remove
# is not an error; the new grant is already in place when this runs.
_revoke_plain_name_grant() {
    local db_name="$1"
    local username="$2"
    local host="${3:-localhost}"
    local plain escaped_pattern escaped_user

    plain=$(mysql_escape "$db_name")
    escaped_pattern=$(mysql_grant_db_escape "$db_name")
    [[ "$plain" != "$escaped_pattern" ]] || return 0
    escaped_user=$(mysql_escape "$username")

    mysql_cmd "REVOKE ALL PRIVILEGES ON \`${plain}\`.* FROM '${escaped_user}'@'${host}'" >/dev/null 2>&1 || true
}

# Grant all privileges on a database to a user
grant_privileges() {
    local db_name="$1"
    local username="$2"
    local host="${3:-localhost}"
    local escaped_db escaped_user

    escaped_db=$(mysql_grant_db_escape "$db_name")
    escaped_user=$(mysql_escape "$username")

    mysql_cmd "GRANT ALL PRIVILEGES ON \`${escaped_db}\`.* TO '${escaped_user}'@'${host}'" || return 1
    _revoke_plain_name_grant "$db_name" "$username" "$host"
    mysql_cmd "FLUSH PRIVILEGES"
}

# Revoke all privileges on a database from a user
revoke_privileges() {
    local db_name="$1"
    local username="$2"
    local host="${3:-localhost}"
    local escaped_db escaped_pattern escaped_user

    escaped_db=$(mysql_escape "$db_name")
    escaped_pattern=$(mysql_grant_db_escape "$db_name")
    escaped_user=$(mysql_escape "$username")

    # Grants are made on the escaped name (see grant_privileges), but grants
    # made earlier used the plain name, which MySQL stores as a different
    # entry. Revoke both; it is only an error if neither existed.
    local revoked=1 output="" output_plain=""
    if output=$(mysql_cmd "REVOKE ALL PRIVILEGES ON \`${escaped_pattern}\`.* FROM '${escaped_user}'@'${host}'"); then
        revoked=0
    fi
    if [[ "$escaped_pattern" != "$escaped_db" ]]; then
        if output_plain=$(mysql_cmd "REVOKE ALL PRIVILEGES ON \`${escaped_db}\`.* FROM '${escaped_user}'@'${host}'"); then
            revoked=0
        else
            # neither form could be revoked: report the error of the plain attempt
            [[ $revoked -eq 0 ]] || output="$output_plain"
        fi
    fi
    if [[ $revoked -ne 0 ]]; then
        [[ -z "${output:-}" ]] || echo "$output"
        return 1
    fi
    mysql_cmd "FLUSH PRIVILEGES"
}

# Grant read-only (SELECT) on a database to a user
grant_readonly() {
    local db_name="$1"
    local username="$2"
    local host="${3:-localhost}"
    local escaped_db escaped_user

    escaped_db=$(mysql_grant_db_escape "$db_name")
    escaped_user=$(mysql_escape "$username")

    mysql_cmd "GRANT SELECT ON \`${escaped_db}\`.* TO '${escaped_user}'@'${host}'" || return 1
    _revoke_plain_name_grant "$db_name" "$username" "$host"
    mysql_cmd "FLUSH PRIVILEGES"
}

# Grant read-write (SELECT, INSERT, UPDATE, DELETE) on a database to a user
grant_readwrite() {
    local db_name="$1"
    local username="$2"
    local host="${3:-localhost}"
    local escaped_db escaped_user

    escaped_db=$(mysql_grant_db_escape "$db_name")
    escaped_user=$(mysql_escape "$username")

    mysql_cmd "GRANT SELECT, INSERT, UPDATE, DELETE ON \`${escaped_db}\`.* TO '${escaped_user}'@'${host}'" || return 1
    _revoke_plain_name_grant "$db_name" "$username" "$host"
    mysql_cmd "FLUSH PRIVILEGES"
}

# Show grants for a specific user
show_user_grants() {
    local username="$1"
    local host="${2:-localhost}"
    local escaped_user
    escaped_user=$(mysql_escape "$username")

    mysql_cmd "SHOW GRANTS FOR '${escaped_user}'@'${host}'" 2>/dev/null
}

# Dump a database to a compressed file
dump_database() {
    local db_name="$1"
    local output_dir="${2:-$ST_DB_BACKUP_DIR}"
    local timestamp
    timestamp=$(date '+%Y%m%d_%H%M%S')
    local output_file="${output_dir}/db_${db_name}_${timestamp}.sql.gz"

    # Ensure output directory exists
    if [[ ! -d "$output_dir" ]]; then
        mkdir -p "$output_dir"
        chmod 700 "$output_dir"
    fi

    # Run pipeline in subshell to scope pipefail without eval
    if ! (
        set -o pipefail
        "$(mysqldump_bin)" --defaults-file="${ST_MYSQL_CONFIG_FILE}" --single-transaction --routines --triggers \
            "$db_name" 2>/dev/null | gzip >"$output_file"
    ); then
        rm -f "$output_file"
        return 1
    fi

    chmod 600 "$output_file"
    echo "$output_file"
}

# Restore a dump file into a database
# Print the plain SQL of a dump file, whatever its compression
_dump_stream() {
    case "$1" in
        *.sql.gz) gunzip -c "$1" ;;
        *.sql.zip) unzip -p "$1" ;;
        *) cat -- "$1" ;;
    esac
}

# Read a SQL dump on stdin and stop at the first statement that a restore of ONE
# database has no business running. Prints "line <n>: <reason>" and returns 1.
#
# Quoted strings and comments are removed first, then the dump is cut into
# statements (at ";" and at a DELIMITER set by the dump), so a forbidden
# statement is found wherever it sits: behind another statement on the same line,
# after a comment, or split over several lines. Refused: mysql client commands,
# account, privilege and server statements, prepared statements, events, file
# access, SET of global variables, and statements aimed at another database.
#
# This is a guard against the usual dangerous constructs, NOT a security
# boundary. The restore still runs with the administrative MySQL account: a
# table name qualified with another database, a DEFINER clause, or SQL that
# this scan does not model are not caught. Do not restore dumps of people you
# do not trust. A string that runs over several lines is not supported and is
# refused; --trust-dump skips this scan for a dump that is known to be good.
_dump_guard() {
    local db_name="$1"
    local prog
    read -r -d '' prog <<'AWK' || true
function fail(why) {
    printf "line %d: %s\n", NR, why
    exit 1
}
function repl(s, lit,    out, p) {
    out = ""
    while ((p = index(s, lit)) > 0) {
        out = out substr(s, 1, p - 1) ";"
        s = substr(s, p + length(lit))
    }
    return out s
}
function check(s,    t, off, rest, name, q) {
    gsub(/[ \t\r\n]+/, " ", s)
    sub(/^ /, "", s)
    sub(/ $/, "", s)
    if (s == "") return
    t = tolower(s)
    if (t ~ /^(system|source|shell|connect|tee|notee|pager|nopager|rehash|edit|ego|prompt|exit|quit) /) {
        fail("mysql client command in dump")
    }
    if (t ~ /^(prepare|execute|deallocate) /) {
        fail("prepared statement in dump")
    }
    if (t ~ /^(grant|revoke|shutdown)( |$)/ || t ~ /^set password/ || t ~ /^(create|alter|drop) (user|server|role|resource) / || t ~ /^rename user / || t ~ /^(install|uninstall|kill|reset|flush|purge|change) / || t ~ /^(start|stop) (slave|replica|group_replication)/) {
        fail("account, privilege or server statement in dump")
    }
    if (t ~ /^(create|alter) (definer ?= ?[^ ]+ )?event /) {
        fail("event in dump")
    }
    if (t ~ /^set / && t ~ /(^| |,)(@@)?(global|persist|persist_only)[ .]/ && t !~ /^set @@global\.gtid_purged ?=( ?\003)+$/) {
        fail("account, privilege or server statement in dump")
    }
    if (t ~ /^load data/ || t ~ /into (outfile|dumpfile)/ || t ~ /load_file ?\(/ || t ~ /^create .* soname /) {
        fail("file access in dump")
    }
    if (t ~ /^alter (database|schema) /) {
        if (t !~ /^alter (database|schema) [^ ]+( (default )?(character set|charset|collate) ?=? ?[a-z0-9_]+)+$/) {
            fail("ALTER DATABASE other than character set or collation")
        }
    }
    if (match(t, /^(use|create (database|schema)|drop (database|schema)) /)) {
        off = RLENGTH
        rest = substr(t, off + 1)
        if (match(rest, /^if (not )?exists /)) {
            off += RLENGTH
        }
        name = substr(s, off + 1)
        if (substr(name, 1, 1) == "`") {
            name = substr(name, 2)
            q = index(name, "`")
            name = (q > 0) ? substr(name, 1, q - 1) : name
        } else {
            sub(/[ (].*$/, "", name)
        }
        if (name != target) {
            fail("statement targets another database")
        }
    }
}
BEGIN {
    delim = ";"
    buf = ""
}
{
    line = $0
    sub(/\r$/, "", line)
    if (tolower(line) ~ /^[ \t]*delimiter[ \t]/) {
        delim = line
        sub(/^[ \t]*[Dd][Ee][Ll][Ii][Mm][Ii][Tt][Ee][Rr][ \t]+/, "", delim)
        sub(/[ \t]+$/, "", delim)
        next
    }
    if (line ~ /^[ \t]*(--|#)/) next
    gsub(/'([^'\\]|\\.|'')*'/, "\003", line)
    gsub(/"([^"\\]|\\.|"")*"/, "\003", line)
    sub(/(^|[ \t])--[ \t].*$/, " ", line)
    gsub(/\/\*[mM]?![0-9]*/, "\001", line)
    gsub(/\/\*([^*]|\*+[^*\/])*\*+\//, " ", line)
    gsub(/\001/, " ", line)
    gsub(/\*\//, " ", line)
    if (line ~ /['"]/) {
        fail("a string runs over several lines (use --trust-dump if the dump is known to be good)")
    }
    if (line ~ /\\/) {
        fail("mysql client command in dump")
    }
    if (delim != ";") line = repl(line, delim)
    n = split(line, part, ";")
    for (i = 1; i < n; i++) {
        buf = buf " " part[i]
        check(buf)
        buf = ""
    }
    buf = buf " " part[n]
}
END {
    check(buf)
}
AWK
    LC_ALL=C awk -v target="$db_name" "$prog"
}

# Refuse to restore a dump that fails _dump_guard (see there). The scan reads the
# private copy that is restored afterwards, so the file cannot change in between.
# ST_TRUST_DUMP=true skips the scan.
check_dump_safe() {
    local db_name="$1"
    local copy="$2"
    local dump_file="$3"
    local finding

    if [[ "${ST_TRUST_DUMP:-false}" == "true" ]]; then
        log_warn "Restoring $dump_file without scanning it (--trust-dump)"
        return 0
    fi

    if ! finding=$(_dump_guard "$db_name" <"$copy"); then
        log_error "Refusing to restore $dump_file: ${finding:-the scan could not be completed}"
        log_error "If this dump is known to be good, run it again with --trust-dump."
        return 1
    fi
}

# The restore itself: the dump is unpacked ONCE into a private copy, scanned,
# and restored from that copy. --local-infile=0 and --binary-mode switch off the
# mysql client commands that read files or run programs.
_restore_from_copy() {
    local db_name="$1"
    local dump_file="$2"
    local copy="$3"

    if ! _dump_stream "$dump_file" >"$copy"; then
        log_error "Could not read $dump_file"
        return 1
    fi

    check_dump_safe "$db_name" "$copy" "$dump_file" || return 1

    local rc=0
    "$(mysql_bin)" --defaults-file="${ST_MYSQL_CONFIG_FILE}" --local-infile=0 --binary-mode "$db_name" <"$copy" 2>&1 || rc=$?
    if [[ $rc -ne 0 ]]; then
        log_error "Restore failed for $dump_file (exit code: $rc)"
        return 1
    fi
}

restore_dump() {
    local db_name="$1"
    local dump_file="$2"

    # Validate format before running
    case "$dump_file" in
        *.sql.gz | *.sql.zip | *.sql) ;;
        *)
            log_error "Unsupported file format: $dump_file (expected .sql, .sql.gz, .sql.zip)"
            return 1
            ;;
    esac

    local tmp_dir="${ST_RESTORE_TMPDIR:-${TMPDIR:-/tmp}}"
    local copy
    if ! copy=$(umask 077 && mktemp "${tmp_dir%/}/st-restore.XXXXXX"); then
        log_error "Cannot create a temporary file in $tmp_dir (set ST_RESTORE_TMPDIR)"
        return 1
    fi

    local rc=0
    _restore_from_copy "$db_name" "$dump_file" "$copy" || rc=$?
    rm -f -- "$copy"
    return "$rc"
}

# Export a database to a specific file path
export_to_file() {
    local db_name="$1"
    local output_file="$2"

    # Validate format before running (avoids early return inside subshell)
    case "$output_file" in
        *.sql.gz | *.sql) ;;
        *)
            log_error "Unsupported output format: $output_file (use .sql or .sql.gz)"
            return 1
            ;;
    esac

    if [[ "$output_file" != /* || "$output_file/" == */./* || "$output_file/" == */../* || "$output_file" == *[[:cntrl:]]* ]]; then
        log_error "Output path must be absolute, without '.', '..' or control characters: $output_file"
        return 1
    fi

    # The dump is written as root: never into a directory another user can
    # change, never over an existing file, and never through a symlink
    require_root_controlled_path "$(dirname "$output_file")" || return 1
    if [[ -e "$output_file" || -L "$output_file" ]]; then
        log_error "Output file already exists: $output_file"
        return 1
    fi

    # Run in subshell to scope pipefail; the umask keeps the dump private from
    # the moment it is created (no window between creation and chmod)
    local rc=0
    (
        set -o pipefail
        umask 077
        set -o noclobber
        case "$output_file" in
            *.sql.gz)
                "$(mysqldump_bin)" --defaults-file="${ST_MYSQL_CONFIG_FILE}" --single-transaction --routines --triggers \
                    "$db_name" 2>/dev/null | gzip >"$output_file"
                ;;
            *.sql)
                "$(mysqldump_bin)" --defaults-file="${ST_MYSQL_CONFIG_FILE}" --single-transaction --routines --triggers \
                    "$db_name" >"$output_file" 2>/dev/null
                ;;
        esac
    ) || rc=$?

    if [[ $rc -ne 0 ]]; then
        rm -f "$output_file"
        return 1
    fi

    chmod 600 "$output_file"
}

# Drop a database
drop_db_only() {
    local db_name="$1"
    local escaped
    escaped=$(mysql_escape "$db_name")
    mysql_cmd "DROP DATABASE IF EXISTS \`${escaped}\`"
}

# Drop a MySQL user
drop_user_only() {
    local username="$1"
    local host="${2:-localhost}"
    local escaped
    escaped=$(mysql_escape "$username")
    mysql_cmd "DROP USER IF EXISTS '${escaped}'@'${host}'" || return 1
    mysql_cmd "FLUSH PRIVILEGES"
}

# Save credentials to file
save_credentials() {
    local db_name="$1"
    local username="$2"
    local password="$3"
    local credentials_file="${ST_CREDENTIAL_DIR}/${db_name}.txt"

    # Ensure credential directory exists with strict permissions
    if [[ ! -d "$ST_CREDENTIAL_DIR" ]]; then
        local old_umask
        old_umask=$(umask)
        umask 077
        mkdir -p "$ST_CREDENTIAL_DIR"
        umask "$old_umask"
    fi

    local content
    content="# Database Credentials for: ${db_name}
# Created: $(date '+%Y-%m-%d %H:%M:%S')
# =========================================

Database: ${db_name}
Username: ${username}
Password: ${password}

# Connection Strings
# ------------------
# PDO DSN:
#   mysql:host=localhost;dbname=${db_name};charset=utf8mb4
#
# Symfony DATABASE_URL:
#   mysql://${username}:${password}@localhost:3306/${db_name}?charset=utf8mb4
"

    if ! safe_write_file "$credentials_file" "$content" "$ST_CREDENTIAL_FILE_PERMISSIONS"; then
        log_error "Failed to save credentials: $credentials_file"
        return 1
    fi
    log_info "Credentials saved: $credentials_file"
}

# Remove credentials file
remove_credentials() {
    local db_name="$1"
    local credentials_file="${ST_CREDENTIAL_DIR}/${db_name}.txt"

    if [[ -f "$credentials_file" ]]; then
        rm -f "$credentials_file"
        log_info "Credentials removed: $credentials_file"
    fi
}

# =============================================================================
# HIGH-LEVEL OPERATIONS - compose building blocks
# =============================================================================

# Create a new database with a dedicated user
create_database() {
    local db_name="$1"
    local username="$2"
    local password="${3:-}"

    # Validate inputs
    validate_input "$db_name" "database" || return 1
    validate_input "$username" "username" || return 1

    # Auto-generate password if empty
    if [[ -z "$password" ]]; then
        password=$(generate_password "") # uses default length
        log_info "Generated secure password (${ST_PASSWORD_LENGTH} chars)"
    else
        validate_input "$password" "password" || return 1
    fi

    # Load credentials
    load_mysql_credentials || return 1

    # Execute building blocks
    log_info "Creating database '$db_name' with user '$username'..."

    create_db_only "$db_name" || return 1
    create_user_only "$username" "$password" || {
        # Rollback: drop the database we just created
        drop_db_only "$db_name"
        return 1
    }
    grant_privileges "$db_name" "$username" || return 1
    if ! save_credentials "$db_name" "$username" "$password"; then
        log_error "Database '$db_name' and user '$username' were created, but the credentials could not be saved and the password was not stored. Reset it with: ALTER USER '$username'@'localhost' IDENTIFIED BY '<new password>'"
        [[ -t 1 ]] && echo "  Password:    $password"
        return 1
    fi

    audit_log "INFO" "Created database: $db_name with user: $username"
    log_info "Database '$db_name' created successfully"
    echo ""
    echo "  Database:    $db_name"
    echo "  Username:    $username"
    if [[ -t 1 ]]; then
        echo "  Password:    $password"
    else
        echo "  Password:    (hidden - see credentials file)"
    fi
    echo "  Credentials: ${ST_CREDENTIAL_DIR}/${db_name}.txt"
}

# Create a database for an existing user (no new user created)
create_db_for_user() {
    local db_name="$1"
    local username="$2"

    validate_input "$db_name" "database" || return 1
    validate_input "$username" "username" || return 1

    load_mysql_credentials || return 1

    if ! user_exists "$username"; then
        log_error "User '$username' does not exist"
        return 1
    fi

    log_info "Creating database '$db_name' for existing user '$username'..."

    create_db_only "$db_name" || return 1
    grant_privileges "$db_name" "$username" || return 1
    if ! save_credentials "$db_name" "$username" "(existing user - no password stored)"; then
        log_error "Database '$db_name' was created and granted to '$username', but the credentials file could not be saved"
        return 1
    fi

    audit_log "INFO" "Created database: $db_name for existing user: $username"
    log_info "Database '$db_name' granted to user '$username'"
}

# Back up what deleting a database destroys: its content (a dump) and its
# credential file. Called after the deletion was confirmed. Returns 0 to
# proceed, 1 to abort.
backup_database_before_delete() {
    local db_name="$1"

    [[ "$ST_AUTO_BACKUP" != "true" ]] && return 0

    local complete=true
    local credentials_file="${ST_CREDENTIAL_DIR}/${db_name}.txt"

    log_info "Auto-backup enabled, creating backup..."
    if [[ -e "$credentials_file" ]] && ! create_backup "$credentials_file" "db_${db_name}"; then
        complete=false
    fi

    log_info "Dumping database '$db_name' before deletion..."
    local dump_file
    if dump_file=$(dump_database "$db_name"); then
        log_info "Database dump saved: $dump_file"
    else
        log_warn "Database dump failed."
        complete=false
    fi

    [[ "$complete" == "true" ]] && return 0

    # One question for both parts of the backup
    log_warn "The backup of database '$db_name' is incomplete."
    confirm_continue_without_backup
}

# Delete a database but keep the user account
delete_database_keep_user() {
    local db_name="$1"
    local username="${2:-}"

    validate_input "$db_name" "database" || return 1

    load_mysql_credentials || return 1

    if ! db_exists "$db_name"; then
        log_error "Database '$db_name' does not exist"
        return 1
    fi

    echo "WARNING: This will permanently delete database '$db_name'"
    if [[ -n "$username" ]]; then
        echo "User '$username' will NOT be deleted (only privileges revoked)"
    fi

    confirm "Delete database '$db_name'?" || {
        echo "Aborted."
        return 1
    }

    backup_database_before_delete "$db_name" || return 1

    log_info "Deleting database '$db_name'..."

    # Revoke privileges before dropping the database
    if [[ -n "$username" ]]; then
        validate_input "$username" "username" || return 1
        if user_exists "$username"; then
            revoke_privileges "$db_name" "$username" || log_warn "Failed to revoke privileges for '$username'"
        fi
    fi

    drop_db_only "$db_name" || return 1
    remove_credentials "$db_name"

    audit_log "INFO" "Deleted database: $db_name (user kept: ${username:-none})"
    log_info "Database '$db_name' deleted successfully (user kept)"
}

# Reassign a database from one user to another
reassign_db_to_user() {
    local db_name="$1"
    local old_user="$2"
    local new_user="$3"

    validate_input "$db_name" "database" || return 1
    validate_input "$old_user" "username" || return 1
    validate_input "$new_user" "username" || return 1

    load_mysql_credentials || return 1

    if ! db_exists "$db_name"; then
        log_error "Database '$db_name' does not exist"
        return 1
    fi

    if ! user_exists "$old_user"; then
        log_error "Current user '$old_user' does not exist"
        return 1
    fi

    if ! user_exists "$new_user"; then
        log_error "New user '$new_user' does not exist"
        return 1
    fi

    if [[ "$old_user" == "$new_user" ]]; then
        log_error "Old and new user are the same"
        return 1
    fi

    log_info "Reassigning '$db_name' from '$old_user' to '$new_user'..."

    revoke_privileges "$db_name" "$old_user" || return 1
    grant_privileges "$db_name" "$new_user" || {
        # Rollback: re-grant to old user
        log_warn "Failed to grant to '$new_user', restoring '$old_user' access..."
        grant_privileges "$db_name" "$old_user" || log_error "CRITICAL: Rollback failed! Manual intervention required."
        return 1
    }

    audit_log "INFO" "Reassigned $db_name from $old_user to $new_user"
    log_info "Database '$db_name' reassigned from '$old_user' to '$new_user'"
}

# Grant access on an existing database to an existing user
assign_db_to_user() {
    local db_name="$1"
    local username="$2"

    validate_input "$db_name" "database" || return 1
    validate_input "$username" "username" || return 1

    load_mysql_credentials || return 1

    if ! db_exists "$db_name"; then
        log_error "Database '$db_name' does not exist"
        return 1
    fi

    if ! user_exists "$username"; then
        log_error "User '$username' does not exist"
        return 1
    fi

    log_info "Granting '$username' access to '$db_name'..."
    grant_privileges "$db_name" "$username" || return 1

    audit_log "INFO" "Granted $username access to $db_name"
    log_info "User '$username' now has access to '$db_name'"
}

# Delete a database and optionally its user
delete_database() {
    local db_name="$1"
    local username="${2:-}"
    local drop_user="${3:-false}"

    validate_input "$db_name" "database" || return 1

    load_mysql_credentials || return 1

    if ! db_exists "$db_name"; then
        log_error "Database '$db_name' does not exist"
        return 1
    fi

    echo "WARNING: This will permanently delete database '$db_name'"
    [[ -n "$username" ]] && [[ "$drop_user" == "true" ]] && echo "WARNING: User '$username' will also be dropped"

    confirm "Delete database '$db_name'?" || {
        echo "Aborted."
        return 1
    }

    backup_database_before_delete "$db_name" || return 1

    log_info "Deleting database '$db_name'..."
    drop_db_only "$db_name" || return 1

    if [[ -n "$username" ]] && [[ "$drop_user" == "true" ]]; then
        validate_input "$username" "username" || return 1
        log_info "Dropping user '$username'..."
        drop_user_only "$username" || log_warn "Failed to drop user '$username'"
    fi

    remove_credentials "$db_name"

    audit_log "INFO" "Deleted database: $db_name"
    log_info "Database '$db_name' deleted successfully"
}

# List all databases (excluding system databases)
list_databases() {
    load_mysql_credentials || return 1

    print_header "Databases"
    echo "MySQL databases:"
    mysql_cmd "SHOW DATABASES" 2>/dev/null | grep -Ev "^(Database|information_schema|performance_schema|mysql|sys)$" | sed 's/^/  - /'
    echo ""
    echo "MySQL users:"
    mysql_cmd "SELECT CONCAT(user, '@', host) FROM mysql.user WHERE user NOT IN ('root', 'mysql.sys', 'mysql.session', 'mysql.infoschema', 'debian-sys-maint') ORDER BY user" 2>/dev/null | tail -n +2 | sed 's/^/  - /'
}

# Show detailed info about a database
show_db_info() {
    local db_name="$1"

    validate_input "$db_name" "database" || return 1
    load_mysql_credentials || return 1

    if ! db_exists "$db_name"; then
        log_error "Database '$db_name' does not exist"
        return 1
    fi

    print_header "Database: $db_name"

    # Size
    echo "Size:"
    mysql_cmd "SELECT ROUND(SUM(data_length + index_length) / 1024 / 1024, 2) AS 'Size (MB)' FROM information_schema.tables WHERE table_schema = '$(mysql_escape "$db_name")'" 2>/dev/null | tail -1 | sed 's/^/  /'
    echo " MB"

    # Tables
    echo ""
    echo "Tables:"
    mysql_cmd "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = '$(mysql_escape "$db_name")'" 2>/dev/null | tail -1 | sed 's/^/  /'

    # Grants
    echo ""
    echo "Users with access:"
    mysql_cmd "SELECT DISTINCT CONCAT(grantee) FROM information_schema.schema_privileges WHERE table_schema IN ('$(mysql_escape "$db_name")', '$(mysql_escape "$(mysql_grant_db_escape "$db_name")")')" 2>/dev/null | tail -n +2 | sed 's/^/  /'

    # Credential file
    echo ""
    local cred_file="${ST_CREDENTIAL_DIR}/${db_name}.txt"
    if [[ -f "$cred_file" ]]; then
        echo "Credentials: $cred_file"
    else
        echo "Credentials: not stored"
    fi
}

# Backup a single database to compressed dump
backup_database() {
    local db_name="$1"

    validate_input "$db_name" "database" || return 1
    load_mysql_credentials || return 1

    if ! db_exists "$db_name"; then
        log_error "Database '$db_name' does not exist"
        return 1
    fi

    log_info "Backing up database '$db_name'..."
    local dump_file
    dump_file=$(dump_database "$db_name") || {
        log_error "Failed to backup database '$db_name'"
        return 1
    }

    audit_log "INFO" "Database backup: $db_name -> $dump_file"
    log_info "Backup saved: $dump_file"
    echo ""
    echo "  File: $dump_file"
    echo "  Size: $(du -h "$dump_file" 2>/dev/null | cut -f1)"
}

# Backup all non-system databases
backup_all_databases() {
    load_mysql_credentials || return 1

    local databases
    databases=$(mysql_cmd "SHOW DATABASES" 2>/dev/null | grep -Ev "^(Database|information_schema|performance_schema|mysql|sys)$")

    if [[ -z "$databases" ]]; then
        log_warn "No user databases found to backup"
        return 0
    fi

    local count=0
    local failed=0
    log_info "Backing up all databases..."

    for db in $databases; do
        # Validate db name from SHOW DATABASES output before using in file paths
        if ! validate_input "$db" "database"; then
            log_warn "Skipping invalid database name: $db"
            failed=$((failed + 1))
            continue
        fi
        log_info "Backing up '$db'..."
        local dump_file
        dump_file=$(dump_database "$db") || {
            log_error "Failed to backup '$db'"
            failed=$((failed + 1))
            continue
        }
        log_info "  -> $dump_file"
        count=$((count + 1))
    done

    audit_log "INFO" "Bulk database backup: $count succeeded, $failed failed"
    log_info "Backup complete: $count databases backed up, $failed failed"
}

# Restore a database from a dump file
restore_database() {
    local db_name="$1"
    local dump_file="$2"

    validate_input "$db_name" "database" || return 1

    if [[ -z "$dump_file" ]]; then
        log_error "Dump file path is required"
        return 1
    fi

    if [[ ! -f "$dump_file" ]]; then
        log_error "File not found: $dump_file"
        return 1
    fi

    load_mysql_credentials || return 1

    if ! db_exists "$db_name"; then
        log_error "Database '$db_name' does not exist. Create it first."
        return 1
    fi

    echo "WARNING: This will overwrite all data in database '$db_name'"
    confirm "Restore '$dump_file' into '$db_name'?" || {
        echo "Aborted."
        return 1
    }

    log_info "Restoring '$dump_file' into '$db_name'..."
    restore_dump "$db_name" "$dump_file" || {
        log_error "Failed to restore database '$db_name'"
        return 1
    }

    audit_log "INFO" "Database restored: $db_name from $dump_file"
    log_info "Database '$db_name' restored successfully"
}

# Import a SQL file into an existing database
import_database() {
    local db_name="$1"
    local sql_file="$2"

    validate_input "$db_name" "database" || return 1

    if [[ -z "$sql_file" ]]; then
        log_error "SQL file path is required"
        return 1
    fi

    if [[ ! -f "$sql_file" ]]; then
        log_error "File not found: $sql_file"
        return 1
    fi

    # Validate file extension
    case "$sql_file" in
        *.sql | *.sql.gz | *.sql.zip) ;;
        *)
            log_error "Unsupported file format (expected .sql, .sql.gz, .sql.zip)"
            return 1
            ;;
    esac

    load_mysql_credentials || return 1

    if ! db_exists "$db_name"; then
        log_error "Database '$db_name' does not exist"
        return 1
    fi

    log_info "Importing '$sql_file' into '$db_name'..."
    restore_dump "$db_name" "$sql_file" || {
        log_error "Import failed"
        return 1
    }

    audit_log "INFO" "SQL import: $sql_file -> $db_name"
    log_info "Import into '$db_name' completed successfully"
}

# Export a database to a specific file
export_db_to_file() {
    local db_name="$1"
    local output_file="${2:-}"

    validate_input "$db_name" "database" || return 1
    load_mysql_credentials || return 1

    if ! db_exists "$db_name"; then
        log_error "Database '$db_name' does not exist"
        return 1
    fi

    # Default output path
    if [[ -z "$output_file" ]]; then
        local timestamp
        timestamp=$(date '+%Y%m%d_%H%M%S')
        output_file="${ST_DB_BACKUP_DIR}/${db_name}_export_${timestamp}.sql.gz"
    fi

    log_info "Exporting '$db_name' to '$output_file'..."
    export_to_file "$db_name" "$output_file" || {
        log_error "Export failed"
        return 1
    }

    audit_log "INFO" "Database export: $db_name -> $output_file"
    log_info "Export saved: $output_file"
    echo ""
    echo "  File: $output_file"
    echo "  Size: $(du -h "$output_file" 2>/dev/null | cut -f1)"
}

# Grant read-only access (high-level operation)
grant_user_readonly() {
    local db_name="$1"
    local username="$2"

    validate_input "$db_name" "database" || return 1
    validate_input "$username" "username" || return 1

    load_mysql_credentials || return 1

    if ! db_exists "$db_name"; then
        log_error "Database '$db_name' does not exist"
        return 1
    fi

    if ! user_exists "$username"; then
        log_error "User '$username' does not exist"
        return 1
    fi

    log_info "Granting read-only access on '$db_name' to '$username'..."
    grant_readonly "$db_name" "$username" || return 1

    audit_log "INFO" "Granted SELECT on $db_name to $username"
    log_info "User '$username' now has read-only access to '$db_name'"
}

# Grant read-write access (high-level operation)
grant_user_readwrite() {
    local db_name="$1"
    local username="$2"

    validate_input "$db_name" "database" || return 1
    validate_input "$username" "username" || return 1

    load_mysql_credentials || return 1

    if ! db_exists "$db_name"; then
        log_error "Database '$db_name' does not exist"
        return 1
    fi

    if ! user_exists "$username"; then
        log_error "User '$username' does not exist"
        return 1
    fi

    log_info "Granting read-write access on '$db_name' to '$username'..."
    grant_readwrite "$db_name" "$username" || return 1

    audit_log "INFO" "Granted SELECT,INSERT,UPDATE,DELETE on $db_name to $username"
    log_info "User '$username' now has read-write access to '$db_name'"
}

# Show grants for a user (high-level operation)
show_grants() {
    local username="$1"

    validate_input "$username" "username" || return 1
    load_mysql_credentials || return 1

    if ! user_exists "$username"; then
        log_error "User '$username' does not exist"
        return 1
    fi

    print_header "Grants for: $username"
    show_user_grants "$username" | tail -n +2 | sed 's/^/  /'
}
