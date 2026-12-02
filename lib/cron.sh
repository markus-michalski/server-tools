#!/bin/bash
# Cron library: system cron job management via /etc/cron.d
#
# Building blocks: cron file operations, schedule validation
# High-level ops: add, remove, list cron jobs

[[ -n "${_CRON_SOURCED:-}" ]] && return
_CRON_SOURCED=1

source "${BASH_SOURCE%/*}/core.sh"
source "${BASH_SOURCE%/*}/config.sh"
source "${BASH_SOURCE%/*}/security.sh"
source "${BASH_SOURCE%/*}/backup.sh"

# =============================================================================
# BUILDING BLOCKS
# =============================================================================

# Directory holding system cron jobs (overridable for tests)
cron_dir() {
    echo "${ST_CRON_DIR:-/etc/cron.d}"
}

# Marker line written by generate_cron_content; only files carrying it are
# managed by server-tools
cron_is_managed() {
    grep -q '^# Cron Job - Created .* by server-tools$' "$1" 2>/dev/null
}

# Generate a sanitized cron file name from a label
cron_file_name() {
    local name="$1"
    # Replace non-alphanumeric chars with underscores, lowercase
    echo "$name" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9_-]/_/g'
}

# Check if a cron job file exists by name
cron_exists() {
    local name="$1"
    local file
    file="$(cron_dir)/$(cron_file_name "$name")"
    [[ -f "$file" ]]
}

# Generate cron file content (pure function)
generate_cron_content() {
    local schedule="$1"
    local command="$2"
    local user="${3:-root}"

    cat <<EOF
# Cron Job - Created $(date '+%Y-%m-%d %H:%M:%S') by server-tools
${schedule} ${user} ${command}
EOF
}

# =============================================================================
# HIGH-LEVEL OPERATIONS
# =============================================================================

# Add a system cron job to /etc/cron.d
add_cron() {
    local schedule="$1"
    local command="$2"
    local name="${3:-}"

    if [[ -z "$schedule" ]] || [[ -z "$command" ]]; then
        log_error "Schedule and command are required"
        return 1
    fi

    validate_input "$schedule" "cron_schedule" || return 1

    # Validate cron command (prevent injection via newlines or non-printable chars)
    if [[ "$command" == *$'\n'* ]]; then
        log_error "Cron command must not contain newlines"
        return 1
    fi
    if [[ ${#command} -gt 500 ]]; then
        log_error "Cron command too long (max 500 chars)"
        return 1
    fi
    if [[ ! "$command" =~ ^[[:print:]]+$ ]]; then
        log_error "Cron command contains non-printable characters"
        return 1
    fi

    # Generate name if not provided
    if [[ -z "$name" ]]; then
        name="custom_$(date +%s)"
    fi

    local safe_name
    safe_name=$(cron_file_name "$name")
    local cron_file
    cron_file="$(cron_dir)/${safe_name}"

    # Check for existing cron with same name
    if [[ -f "$cron_file" ]]; then
        log_warn "Cron job '$safe_name' already exists"
        confirm "Overwrite existing cron job?" || return 1
    fi

    log_info "Creating cron job '$safe_name'..."

    local content
    content=$(generate_cron_content "$schedule" "$command")
    if ! safe_write_file "$cron_file" "$content" 644; then
        log_error "Failed to write cron job: $cron_file"
        return 1
    fi

    audit_log "INFO" "Created cron job: $safe_name ($schedule)"
    log_info "Cron job created: $cron_file"
    echo "  Schedule: $schedule"
    echo "  Command:  $command"
}

# Remove a cron job created by server-tools, addressed by its name (the same
# name `cron add` takes). Exactly one file is affected; files without the
# server-tools marker (system or package cron jobs) are never touched.
remove_cron() {
    local name="$1"

    if [[ -z "$name" ]]; then
        log_error "Cron job name is required"
        return 1
    fi

    local dir
    dir=$(cron_dir)
    if [[ ! -d "$dir" ]]; then
        log_error "No cron directory found"
        return 1
    fi

    local file
    file="${dir}/$(cron_file_name "$name")"
    if [[ -L "$file" ]]; then
        log_error "Cron job '$(basename "$file")' is a symlink, not removing it"
        return 1
    fi
    if [[ ! -f "$file" ]]; then
        log_warn "No cron job named '$name' found"
        return 1
    fi

    if ! cron_is_managed "$file"; then
        log_error "Cron job '$(basename "$file")' is not managed by server-tools, not removing it"
        return 1
    fi

    echo "Found: $file"
    cat "$file"
    echo ""
    confirm "Delete this cron job?" || {
        echo "Aborted."
        return 1
    }

    # Backup after confirmation; a failed backup aborts the removal
    backup_before_delete "$file" "cron_$(basename "$file")" || return 1

    rm -f "$file"
    audit_log "INFO" "Deleted cron job: $(basename "$file")"
    log_info "Cron job deleted: $file"
}

# List all system cron jobs
list_crons() {
    print_header "Cron Jobs"

    local dir
    dir=$(cron_dir)
    echo "System cron jobs (${dir}):"
    local count=0

    if [[ -d "$dir" ]]; then
        for file in "$dir"/*; do
            if [[ -f "$file" ]]; then
                echo "  $(basename "$file"):"
                sed 's/^/    /' "$file"
                echo ""
                count=$((count + 1))
            fi
        done
    fi

    if [[ $count -eq 0 ]]; then
        echo "  (none)"
    fi

    echo ""
    echo "Root crontab:"
    if ! crontab -l 2>/dev/null; then
        echo "  (none)"
    fi
}
