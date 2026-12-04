#!/bin/bash
# CLI library: non-interactive command-line interface
#
# Maps CLI subcommands to high-level operations from other modules.
# Provides argument parsing with --name, --value style flags.

[[ -n "${_CLI_SOURCED:-}" ]] && return
_CLI_SOURCED=1

source "${BASH_SOURCE%/*}/core.sh"
source "${BASH_SOURCE%/*}/config.sh"
source "${BASH_SOURCE%/*}/security.sh"
source "${BASH_SOURCE%/*}/backup.sh"
source "${BASH_SOURCE%/*}/database.sh"
source "${BASH_SOURCE%/*}/vhost.sh"
source "${BASH_SOURCE%/*}/ssl.sh"
source "${BASH_SOURCE%/*}/cron.sh"
source "${BASH_SOURCE%/*}/status.sh"
source "${BASH_SOURCE%/*}/log.sh"
source "${BASH_SOURCE%/*}/firewall.sh"
source "${BASH_SOURCE%/*}/fail2ban.sh"

# =============================================================================
# CLI HELPERS
# =============================================================================

# Print a usage line for a subcommand/action. With no extra words only the
# command name is printed (no trailing space).
cli_usage_line() {
    local command="$1"
    shift
    if [[ -n "$*" ]]; then
        echo "Usage: server-tools $command $*"
    else
        echo "Usage: server-tools $command"
    fi
}

# Show usage for a subcommand and exit with an error (missing/invalid options).
cli_usage() {
    cli_usage_line "$@"
    exit 1
}

# Show usage in response to --help/-h and exit successfully.
cli_help() {
    cli_usage_line "$@"
    exit 0
}

# Reject an unknown option with a usage error. Remaining arguments are the
# usage hint handed on to cli_usage.
reject_unknown_option() {
    local command="$1" option="$2"
    shift 2
    log_error "Unknown option for $command: $option"
    cli_usage "$command" "$@"
}

# Guard an option that requires a value: call before reading "$2" so a missing
# value produces a clear usage error instead of an unbound-variable crash under
# 'set -u'. "remaining" is "$#" inside the option loop; the rest is the usage
# hint for cli_usage.
require_arg() {
    local command="$1" option="$2" remaining="$3"
    shift 3
    [[ "$remaining" -ge 2 ]] && return 0
    log_error "Option $option requires a value"
    cli_usage "$command" "$@"
}

# For actions that take no options: handle --help/-h (exit 0) and reject any
# other argument with a usage error. Pass the arguments after the action name.
cli_no_options() {
    local command="$1"
    shift
    case "${1:-}" in
        "") return 0 ;;
        --help | -h) cli_help "$command" ;;
        *) reject_unknown_option "$command" "$1" ;;
    esac
}

# Read a password for --password-stdin and print it. On a terminal it is asked
# for without echo; otherwise the first line of stdin is used. An empty password
# is an error: the caller asked for stdin explicitly, so the tool must not fall
# back to an environment variable or generate one.
read_password_stdin() {
    local pw=""

    if [[ -t 0 ]]; then
        IFS= read -rs -p "Password: " pw || true
        echo >&2
    else
        IFS= read -r pw || true
    fi
    if [[ -z "$pw" ]]; then
        log_error "--password-stdin: no password was given on stdin"
        return 1
    fi
    printf '%s' "$pw"
}

# =============================================================================
# DATABASE CLI
# =============================================================================

cli_database() {
    local action="${1:-}"
    shift 2>/dev/null || true

    case "$action" in
        create)
            local usage="--name <db> --user <user> [--password <pass> | --password-stdin]"
            local name="" user="" password=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --name)
                        require_arg "db create" "$1" "$#" "$usage"
                        name="$2"
                        shift 2
                        ;;
                    --user)
                        require_arg "db create" "$1" "$#" "$usage"
                        user="$2"
                        shift 2
                        ;;
                    --password)
                        require_arg "db create" "$1" "$#" "$usage"
                        password="$2"
                        shift 2
                        ;;
                    --password-stdin)
                        password=$(read_password_stdin) || return 1
                        shift
                        ;;
                    --help | -h) cli_help "db create" "$usage" ;;
                    *) reject_unknown_option "db create" "$1" "$usage" ;;
                esac
            done
            [[ -z "$name" || -z "$user" ]] && cli_usage "db create" "$usage"
            # --password is visible in `ps`; allow passing it via the environment instead
            password="${password:-${ST_DB_PASSWORD:-}}"
            create_database "$name" "$user" "$password"
            ;;
        create-for-user)
            local usage="--name <db> --user <user>"
            local name="" user=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --name)
                        require_arg "db create-for-user" "$1" "$#" "$usage"
                        name="$2"
                        shift 2
                        ;;
                    --user)
                        require_arg "db create-for-user" "$1" "$#" "$usage"
                        user="$2"
                        shift 2
                        ;;
                    --help | -h) cli_help "db create-for-user" "$usage" ;;
                    *) reject_unknown_option "db create-for-user" "$1" "$usage" ;;
                esac
            done
            [[ -z "$name" || -z "$user" ]] && cli_usage "db create-for-user" "$usage"
            create_db_for_user "$name" "$user"
            ;;
        delete)
            local usage="--name <db> [--user <user>] [--drop-user]"
            local name="" user="" drop_user="false"
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --name)
                        require_arg "db delete" "$1" "$#" "$usage"
                        name="$2"
                        shift 2
                        ;;
                    --user)
                        require_arg "db delete" "$1" "$#" "$usage"
                        user="$2"
                        shift 2
                        ;;
                    --drop-user)
                        drop_user="true"
                        shift
                        ;;
                    --help | -h) cli_help "db delete" "$usage" ;;
                    *) reject_unknown_option "db delete" "$1" "$usage" ;;
                esac
            done
            [[ -z "$name" ]] && cli_usage "db delete" "$usage"
            if [[ "$drop_user" == "true" ]]; then
                delete_database "$name" "$user" "true"
            else
                delete_database_keep_user "$name" "$user"
            fi
            ;;
        backup)
            local usage="--name <db>"
            local name=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --name)
                        require_arg "db backup" "$1" "$#" "$usage"
                        name="$2"
                        shift 2
                        ;;
                    --help | -h) cli_help "db backup" "$usage" ;;
                    *) reject_unknown_option "db backup" "$1" "$usage" ;;
                esac
            done
            [[ -z "$name" ]] && cli_usage "db backup" "$usage"
            backup_database "$name"
            ;;
        backup-all)
            cli_no_options "db backup-all" "$@"
            backup_all_databases
            ;;
        restore)
            local usage="--name <db> --file <path>"
            local name="" file=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --name)
                        require_arg "db restore" "$1" "$#" "$usage"
                        name="$2"
                        shift 2
                        ;;
                    --file)
                        require_arg "db restore" "$1" "$#" "$usage"
                        file="$2"
                        shift 2
                        ;;
                    --help | -h) cli_help "db restore" "$usage" ;;
                    *) reject_unknown_option "db restore" "$1" "$usage" ;;
                esac
            done
            [[ -z "$name" || -z "$file" ]] && cli_usage "db restore" "$usage"
            restore_database "$name" "$file"
            ;;
        import)
            local usage="--name <db> --file <path>"
            local name="" file=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --name)
                        require_arg "db import" "$1" "$#" "$usage"
                        name="$2"
                        shift 2
                        ;;
                    --file)
                        require_arg "db import" "$1" "$#" "$usage"
                        file="$2"
                        shift 2
                        ;;
                    --help | -h) cli_help "db import" "$usage" ;;
                    *) reject_unknown_option "db import" "$1" "$usage" ;;
                esac
            done
            [[ -z "$name" || -z "$file" ]] && cli_usage "db import" "$usage"
            import_database "$name" "$file"
            ;;
        export)
            local usage="--name <db> [--output </absolute/path/to/new-file.sql[.gz]>]"
            local name="" output=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --name)
                        require_arg "db export" "$1" "$#" "$usage"
                        name="$2"
                        shift 2
                        ;;
                    --output)
                        require_arg "db export" "$1" "$#" "$usage"
                        output="$2"
                        shift 2
                        ;;
                    --help | -h) cli_help "db export" "$usage" ;;
                    *) reject_unknown_option "db export" "$1" "$usage" ;;
                esac
            done
            [[ -z "$name" ]] && cli_usage "db export" "$usage"
            export_db_to_file "$name" "$output"
            ;;
        list)
            cli_no_options "db list" "$@"
            list_databases
            ;;
        info)
            local usage="--name <db>"
            local name=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --name)
                        require_arg "db info" "$1" "$#" "$usage"
                        name="$2"
                        shift 2
                        ;;
                    --help | -h) cli_help "db info" "$usage" ;;
                    *) reject_unknown_option "db info" "$1" "$usage" ;;
                esac
            done
            [[ -z "$name" ]] && cli_usage "db info" "$usage"
            show_db_info "$name"
            ;;
        grant)
            local usage="--name <db> --user <user> [--level all|readonly|readwrite]"
            local name="" user="" level="all"
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --name)
                        require_arg "db grant" "$1" "$#" "$usage"
                        name="$2"
                        shift 2
                        ;;
                    --user)
                        require_arg "db grant" "$1" "$#" "$usage"
                        user="$2"
                        shift 2
                        ;;
                    --level)
                        require_arg "db grant" "$1" "$#" "$usage"
                        level="$2"
                        shift 2
                        ;;
                    --help | -h) cli_help "db grant" "$usage" ;;
                    *) reject_unknown_option "db grant" "$1" "$usage" ;;
                esac
            done
            [[ -z "$name" || -z "$user" ]] && cli_usage "db grant" "$usage"
            case "$level" in
                readonly) grant_user_readonly "$name" "$user" ;;
                readwrite) grant_user_readwrite "$name" "$user" ;;
                all) assign_db_to_user "$name" "$user" ;;
                *) die "Invalid grant level: $level (use: all, readonly, readwrite)" ;;
            esac
            ;;
        grants)
            local usage="--user <user>"
            local user=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --user)
                        require_arg "db grants" "$1" "$#" "$usage"
                        user="$2"
                        shift 2
                        ;;
                    --help | -h) cli_help "db grants" "$usage" ;;
                    *) reject_unknown_option "db grants" "$1" "$usage" ;;
                esac
            done
            [[ -z "$user" ]] && cli_usage "db grants" "$usage"
            show_grants "$user"
            ;;
        --help | -h | "")
            cat <<EOF
Usage: server-tools db <action> [options]

Actions:
  create          Create database and user
  create-for-user Create database for existing user
  delete          Delete database (optionally with user)
  backup          Backup a single database
  backup-all      Backup all databases
  restore         Restore from backup file
  import          Import SQL file
  export          Export database to file
  list            List all databases
  info            Show database details
  grant           Grant access to user
  grants          Show user grants

Security:
  --password is visible to other local users via 'ps' while the command runs.
  For 'create', pipe the password in with --password-stdin, or set
  ST_DB_PASSWORD (sudo removes it unless you run
  'sudo --preserve-env=ST_DB_PASSWORD server-tools ...'), or omit the
  password to auto-generate a secure one.
  'restore' and 'import' do not check the statements of the dump and run it
  with the administrative MySQL account: only restore dumps you trust. They
  switch off the mysql client commands that run programs or read files.
  'export --output' needs an absolute path to a new file in a directory only
  root can change.

Run 'server-tools db <action> --help' for details.
EOF
            ;;
        *)
            die "Unknown db action: $action. Use 'server-tools db --help'"
            ;;
    esac
}

# =============================================================================
# VHOST CLI
# =============================================================================

cli_vhost() {
    local action="${1:-}"
    shift 2>/dev/null || true

    case "$action" in
        create)
            local usage="--domain <domain> [--type php|proxy] [--php <version>] [--aliases <a,b>] [--docroot <path>] [--backend <url>] [--websocket] [--preserve-host on|off] [--no-welcome] [--force]"
            local domain="" php="" aliases="" docroot="" vhost_type="php"
            local backend="" websocket="false" preserve_host="$ST_PROXY_PRESERVE_HOST"
            local no_welcome="false" force="false"
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --domain)
                        require_arg "vhost create" "$1" "$#" "$usage"
                        domain="$2"
                        shift 2
                        ;;
                    --php)
                        require_arg "vhost create" "$1" "$#" "$usage"
                        php="$2"
                        shift 2
                        ;;
                    --aliases)
                        require_arg "vhost create" "$1" "$#" "$usage"
                        aliases="$2"
                        shift 2
                        ;;
                    --docroot)
                        require_arg "vhost create" "$1" "$#" "$usage"
                        docroot="$2"
                        shift 2
                        ;;
                    --type)
                        require_arg "vhost create" "$1" "$#" "$usage"
                        vhost_type="$2"
                        shift 2
                        ;;
                    --backend)
                        require_arg "vhost create" "$1" "$#" "$usage"
                        backend="$2"
                        shift 2
                        ;;
                    --websocket)
                        websocket="true"
                        shift
                        ;;
                    --preserve-host)
                        require_arg "vhost create" "$1" "$#" "$usage"
                        preserve_host="$2"
                        shift 2
                        ;;
                    --no-welcome)
                        no_welcome="true"
                        shift
                        ;;
                    --force)
                        force="true"
                        shift
                        ;;
                    --help | -h) cli_help "vhost create" "$usage" ;;
                    *) reject_unknown_option "vhost create" "$1" "$usage" ;;
                esac
            done
            [[ -z "$domain" ]] && cli_usage "vhost create" "$usage"
            if [[ "$vhost_type" != "php" ]] && [[ "$vhost_type" != "proxy" ]]; then
                die "Invalid vhost type: $vhost_type (must be php or proxy)"
            fi
            create_vhost "$domain" "$aliases" "${php:-$ST_DEFAULT_PHP_VERSION}" "$docroot" "$no_welcome" "$vhost_type" "$backend" "$websocket" "$preserve_host" "$force"
            ;;
        harden)
            local usage="(--domain <domain> | --all) [--dry-run]"
            local domain="" all="false" dry_run="false"
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --domain)
                        require_arg "vhost harden" "$1" "$#" "$usage"
                        domain="$2"
                        shift 2
                        ;;
                    --all)
                        all="true"
                        shift
                        ;;
                    --dry-run)
                        dry_run="true"
                        shift
                        ;;
                    --help | -h) cli_help "vhost harden" "$usage" ;;
                    *) reject_unknown_option "vhost harden" "$1" "$usage" ;;
                esac
            done
            if [[ "$all" == "true" && -z "$domain" ]]; then
                harden_all_domains "$dry_run"
            elif [[ "$all" == "false" && -n "$domain" ]]; then
                harden_domain_dirs "$domain" "$dry_run"
            else
                cli_usage "vhost harden" "$usage"
            fi
            ;;
        delete)
            local usage="--domain <domain> [--remove-files]"
            local domain="" remove_files="false"
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --domain)
                        require_arg "vhost delete" "$1" "$#" "$usage"
                        domain="$2"
                        shift 2
                        ;;
                    --remove-files)
                        remove_files="true"
                        shift
                        ;;
                    --help | -h) cli_help "vhost delete" "$usage" ;;
                    *) reject_unknown_option "vhost delete" "$1" "$usage" ;;
                esac
            done
            [[ -z "$domain" ]] && cli_usage "vhost delete" "$usage"
            delete_vhost "$domain" "$remove_files"
            ;;
        list)
            cli_no_options "vhost list" "$@"
            list_vhosts
            ;;
        php)
            local usage="--domain <domain> --version <php>"
            local domain="" version=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --domain)
                        require_arg "vhost php" "$1" "$#" "$usage"
                        domain="$2"
                        shift 2
                        ;;
                    --version)
                        require_arg "vhost php" "$1" "$#" "$usage"
                        version="$2"
                        shift 2
                        ;;
                    --help | -h) cli_help "vhost php" "$usage" ;;
                    *) reject_unknown_option "vhost php" "$1" "$usage" ;;
                esac
            done
            [[ -z "$domain" || -z "$version" ]] && cli_usage "vhost php" "$usage"
            change_php_version "$domain" "$version"
            ;;
        info)
            local usage="--domain <domain>"
            local domain=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --domain)
                        require_arg "vhost info" "$1" "$#" "$usage"
                        domain="$2"
                        shift 2
                        ;;
                    --help | -h) cli_help "vhost info" "$usage" ;;
                    *) reject_unknown_option "vhost info" "$1" "$usage" ;;
                esac
            done
            [[ -z "$domain" ]] && cli_usage "vhost info" "$usage"
            show_vhost_info "$domain"
            ;;
        redirect)
            local usage="--from <domain> --to <url> [--code 301|302]"
            local from="" to="" code="301"
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --from)
                        require_arg "vhost redirect" "$1" "$#" "$usage"
                        from="$2"
                        shift 2
                        ;;
                    --to)
                        require_arg "vhost redirect" "$1" "$#" "$usage"
                        to="$2"
                        shift 2
                        ;;
                    --code)
                        require_arg "vhost redirect" "$1" "$#" "$usage"
                        code="$2"
                        shift 2
                        ;;
                    --help | -h) cli_help "vhost redirect" "$usage" ;;
                    *) reject_unknown_option "vhost redirect" "$1" "$usage" ;;
                esac
            done
            [[ -z "$from" || -z "$to" ]] && cli_usage "vhost redirect" "$usage"
            create_redirect "$from" "$to" "$code"
            ;;
        audit)
            local usage="[--domain <domain>]"
            local domain=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --domain)
                        require_arg "vhost audit" "$1" "$#" "$usage"
                        domain="$2"
                        shift 2
                        ;;
                    --help | -h) cli_help "vhost audit" "$usage" ;;
                    *) reject_unknown_option "vhost audit" "$1" "$usage" ;;
                esac
            done
            if [[ -n "$domain" ]]; then
                audit_vhost "$domain"
            else
                audit_all_vhosts
            fi
            ;;
        --help | -h | "")
            cat <<EOF
Usage: server-tools vhost <action> [options]

Actions:
  create    Create virtual host (PHP-FPM or Reverse Proxy)
  delete    Delete virtual host
  list      List virtual hosts
  php       Change PHP version
  info      Show vhost details
  redirect  Create domain redirect
  audit     Diff vhost(s) against the canonical template, surface drift
  harden    Make domain and logs directories of existing domains root-owned

Create options:
  --domain <domain>         Domain name (required)
  --type php|proxy          VHost type (default: php)
  --php <version>           PHP version (for type=php)
  --backend <url>           Backend URL (for type=proxy, required)
  --websocket               Enable WebSocket proxy support
  --preserve-host on|off    ProxyPreserveHost (default: on)
  --aliases <aliases>       Space-separated server aliases
  --docroot <path>          Custom DocumentRoot (for type=php)
  --no-welcome              Do not create a welcome page
  --force                   Replace an existing vhost configuration without asking

Delete options:
  --domain <domain>         Domain name (required)
  --remove-files            Also delete the site directory /var/www/<domain> (--yes does not imply this;
                            archived first when auto-backup is on)

Audit options:
  --domain <domain>         Audit a single vhost (default: audit all vhosts)

Harden options:
  --domain <domain>         Harden a single domain
  --all                     Harden every managed domain that has a logs directory
  --dry-run                 Only report what would change

Run 'server-tools vhost <action> --help' for details.
EOF
            ;;
        *)
            die "Unknown vhost action: $action. Use 'server-tools vhost --help'"
            ;;
    esac
}

# =============================================================================
# SSL CLI
# =============================================================================

cli_ssl() {
    local action="${1:-}"
    shift 2>/dev/null || true

    case "$action" in
        create)
            local usage="--domain <domain> [--email <email>]"
            local domain="" email=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --domain)
                        require_arg "ssl create" "$1" "$#" "$usage"
                        domain="$2"
                        shift 2
                        ;;
                    --email)
                        require_arg "ssl create" "$1" "$#" "$usage"
                        email="$2"
                        shift 2
                        ;;
                    --help | -h) cli_help "ssl create" "$usage" ;;
                    *) reject_unknown_option "ssl create" "$1" "$usage" ;;
                esac
            done
            [[ -z "$domain" ]] && cli_usage "ssl create" "$usage"
            setup_ssl "$domain" "$email"
            ;;
        delete)
            local usage="--domain <domain>"
            local domain=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --domain)
                        require_arg "ssl delete" "$1" "$#" "$usage"
                        domain="$2"
                        shift 2
                        ;;
                    --help | -h) cli_help "ssl delete" "$usage" ;;
                    *) reject_unknown_option "ssl delete" "$1" "$usage" ;;
                esac
            done
            [[ -z "$domain" ]] && cli_usage "ssl delete" "$usage"
            delete_ssl "$domain"
            ;;
        wildcard)
            local usage="--domain <domain> [--provider <name>]"
            local domain="" provider=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --domain)
                        require_arg "ssl wildcard" "$1" "$#" "$usage"
                        domain="$2"
                        shift 2
                        ;;
                    --provider)
                        require_arg "ssl wildcard" "$1" "$#" "$usage"
                        provider="$2"
                        shift 2
                        ;;
                    --help | -h) cli_help "ssl wildcard" "$usage" ;;
                    *) reject_unknown_option "ssl wildcard" "$1" "$usage" ;;
                esac
            done
            [[ -z "$domain" ]] && cli_usage "ssl wildcard" "$usage"
            setup_wildcard_ssl "$domain" "$provider"
            ;;
        list)
            cli_no_options "ssl list" "$@"
            list_certificates
            ;;
        check)
            local usage="[--days <n>]"
            local days=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --days)
                        require_arg "ssl check" "$1" "$#" "$usage"
                        days="$2"
                        shift 2
                        ;;
                    --help | -h) cli_help "ssl check" "$usage" ;;
                    *) reject_unknown_option "ssl check" "$1" "$usage" ;;
                esac
            done
            check_expiring_soon "${days:-30}"
            ;;
        renew)
            cli_no_options "ssl renew" "$@"
            setup_ssl_renewal
            ;;
        --help | -h | "")
            cat <<EOF
Usage: server-tools ssl <action> [options]

Actions:
  create    Create SSL certificate
  delete    Delete SSL certificate
  wildcard  Create wildcard certificate (DNS challenge)
  list      List all certificates
  check     Check expiring certificates
  renew     Setup automatic renewal

Run 'server-tools ssl <action> --help' for details.
EOF
            ;;
        *)
            die "Unknown ssl action: $action. Use 'server-tools ssl --help'"
            ;;
    esac
}

# =============================================================================
# CRON CLI
# =============================================================================

cli_cron() {
    local action="${1:-}"
    shift 2>/dev/null || true

    case "$action" in
        add)
            local usage="--schedule '<cron>' --command '<cmd>' --name '<name>'"
            local schedule="" command="" name=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --schedule)
                        require_arg "cron add" "$1" "$#" "$usage"
                        schedule="$2"
                        shift 2
                        ;;
                    --command)
                        require_arg "cron add" "$1" "$#" "$usage"
                        command="$2"
                        shift 2
                        ;;
                    --name)
                        require_arg "cron add" "$1" "$#" "$usage"
                        name="$2"
                        shift 2
                        ;;
                    --help | -h) cli_help "cron add" "$usage" ;;
                    *) reject_unknown_option "cron add" "$1" "$usage" ;;
                esac
            done
            [[ -z "$schedule" || -z "$command" || -z "$name" ]] \
                && cli_usage "cron add" "$usage"
            add_cron "$schedule" "$command" "$name"
            ;;
        remove)
            local usage="--name <job-name>"
            local name=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --name)
                        require_arg "cron remove" "$1" "$#" "$usage"
                        name="$2"
                        shift 2
                        ;;
                    --pattern)
                        require_arg "cron remove" "$1" "$#" "$usage"
                        log_warn "--pattern is deprecated: its value is now the exact job name, not a search pattern. Use --name."
                        name="$2"
                        shift 2
                        ;;
                    --help | -h) cli_help "cron remove" "$usage" ;;
                    *) reject_unknown_option "cron remove" "$1" "$usage" ;;
                esac
            done
            [[ -z "$name" ]] && cli_usage "cron remove" "$usage"
            remove_cron "$name"
            ;;
        list)
            cli_no_options "cron list" "$@"
            list_crons
            ;;
        --help | -h | "")
            cat <<EOF
Usage: server-tools cron <action> [options]

Actions:
  add     Add cron job
  remove  Remove cron job
  list    List cron jobs

Remove options:
  --name <job-name>         Name of a job created with 'cron add' (exact match; other cron files are never touched)

Run 'server-tools cron <action> --help' for details.
EOF
            ;;
        *)
            die "Unknown cron action: $action. Use 'server-tools cron --help'"
            ;;
    esac
}

# =============================================================================
# STATUS CLI
# =============================================================================

cli_status() {
    cli_no_options "status" "$@"
    show_full_status
}

# =============================================================================
# LOGS CLI
# =============================================================================

cli_logs() {
    local action="${1:-}"
    shift 2>/dev/null || true

    case "$action" in
        webserver | apache)
            local usage="[--domain <domain>] [--lines <n>] [--errors]"
            local domain="" lines=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --domain)
                        require_arg "logs webserver" "$1" "$#" "$usage"
                        domain="$2"
                        shift 2
                        ;;
                    --lines)
                        require_arg "logs webserver" "$1" "$#" "$usage"
                        lines="$2"
                        shift 2
                        ;;
                    --errors)
                        action="webserver-errors"
                        shift
                        ;;
                    --help | -h) cli_help "logs webserver" "$usage" ;;
                    *) reject_unknown_option "logs webserver" "$1" "$usage" ;;
                esac
            done
            if [[ "$action" == "webserver-errors" ]]; then
                show_webserver_errors "$domain" "${lines:-$ST_LOG_LINES}"
            else
                show_webserver_access "$domain" "${lines:-$ST_LOG_LINES}"
            fi
            ;;
        webserver-errors | apache-errors)
            local usage="[--domain <domain>] [--lines <n>]"
            local domain="" lines=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --domain)
                        require_arg "logs webserver-errors" "$1" "$#" "$usage"
                        domain="$2"
                        shift 2
                        ;;
                    --lines)
                        require_arg "logs webserver-errors" "$1" "$#" "$usage"
                        lines="$2"
                        shift 2
                        ;;
                    --help | -h) cli_help "logs webserver-errors" "$usage" ;;
                    *) reject_unknown_option "logs webserver-errors" "$1" "$usage" ;;
                esac
            done
            show_webserver_errors "$domain" "${lines:-$ST_LOG_LINES}"
            ;;
        mysql)
            local usage="[--lines <n>]"
            local lines=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --lines)
                        require_arg "logs mysql" "$1" "$#" "$usage"
                        lines="$2"
                        shift 2
                        ;;
                    --help | -h) cli_help "logs mysql" "$usage" ;;
                    *) reject_unknown_option "logs mysql" "$1" "$usage" ;;
                esac
            done
            show_mysql_errors "${lines:-$ST_LOG_LINES}"
            ;;
        audit)
            local usage="[--lines <n>] [--filter <text>]"
            local lines="" filter=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --lines)
                        require_arg "logs audit" "$1" "$#" "$usage"
                        lines="$2"
                        shift 2
                        ;;
                    --filter)
                        require_arg "logs audit" "$1" "$#" "$usage"
                        filter="$2"
                        shift 2
                        ;;
                    --help | -h) cli_help "logs audit" "$usage" ;;
                    *) reject_unknown_option "logs audit" "$1" "$usage" ;;
                esac
            done
            show_audit_log_entries "${lines:-$ST_LOG_LINES}" "$filter"
            ;;
        search)
            local usage="--pattern <text> [--domain <domain>] [--lines <n>]"
            local pattern="" lines="" domain=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --pattern)
                        require_arg "logs search" "$1" "$#" "$usage"
                        pattern="$2"
                        shift 2
                        ;;
                    --domain)
                        require_arg "logs search" "$1" "$#" "$usage"
                        domain="$2"
                        shift 2
                        ;;
                    --lines)
                        require_arg "logs search" "$1" "$#" "$usage"
                        lines="$2"
                        shift 2
                        ;;
                    --help | -h) cli_help "logs search" "$usage" ;;
                    *) reject_unknown_option "logs search" "$1" "$usage" ;;
                esac
            done
            [[ -z "$pattern" ]] && cli_usage "logs search" "$usage"
            search_logs "$pattern" "${lines:-$ST_LOG_LINES}" "$domain"
            ;;
        --help | -h | "")
            cat <<EOF
Usage: server-tools logs <action> [options]

Actions:
  webserver        Show webserver access log (Apache or Nginx, per ST_WEBSERVER)
  webserver-errors Show webserver error log (Apache or Nginx, per ST_WEBSERVER)
  apache           Alias for 'webserver'
  apache-errors    Alias for 'webserver-errors'
  mysql            Show MySQL error log
  audit            Show audit log
  search           Search the global webserver error, MySQL and audit logs
                   (with --domain: that domain's error and access logs)

Common options:
  --domain <domain>   Domain filter (webserver logs, search)
  --lines <n>         Number of lines (default: $ST_LOG_LINES)

Run 'server-tools logs <action> --help' for details.
EOF
            ;;
        *)
            die "Unknown logs action: $action. Use 'server-tools logs --help'"
            ;;
    esac
}

# =============================================================================
# FIREWALL CLI
# =============================================================================

cli_firewall() {
    local action="${1:-}"
    shift 2>/dev/null || true

    case "$action" in
        status)
            cli_no_options "firewall status" "$@"
            show_firewall_status
            ;;
        allow)
            local usage="--port <port> [--proto tcp|udp]"
            local port="" proto=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --port)
                        require_arg "firewall allow" "$1" "$#" "$usage"
                        port="$2"
                        shift 2
                        ;;
                    --proto)
                        require_arg "firewall allow" "$1" "$#" "$usage"
                        proto="$2"
                        shift 2
                        ;;
                    --help | -h) cli_help "firewall allow" "$usage" ;;
                    *) reject_unknown_option "firewall allow" "$1" "$usage" ;;
                esac
            done
            [[ -z "$port" ]] && cli_usage "firewall allow" "$usage"
            allow_port "$port" "$proto"
            ;;
        deny)
            local usage="--port <port> [--proto tcp|udp]"
            local port="" proto=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --port)
                        require_arg "firewall deny" "$1" "$#" "$usage"
                        port="$2"
                        shift 2
                        ;;
                    --proto)
                        require_arg "firewall deny" "$1" "$#" "$usage"
                        proto="$2"
                        shift 2
                        ;;
                    --help | -h) cli_help "firewall deny" "$usage" ;;
                    *) reject_unknown_option "firewall deny" "$1" "$usage" ;;
                esac
            done
            [[ -z "$port" ]] && cli_usage "firewall deny" "$usage"
            deny_port "$port" "$proto"
            ;;
        --help | -h | "")
            cat <<EOF
Usage: server-tools firewall <action> [options]

Actions:
  status  Show firewall status
  allow   Allow a port
  deny    Deny a port

Run 'server-tools firewall <action> --help' for details.
EOF
            ;;
        *)
            die "Unknown firewall action: $action. Use 'server-tools firewall --help'"
            ;;
    esac
}

# =============================================================================
# FAIL2BAN CLI
# =============================================================================

cli_fail2ban() {
    local action="${1:-}"
    shift 2>/dev/null || true

    case "$action" in
        status)
            cli_no_options "fail2ban status" "$@"
            show_fail2ban_status
            ;;
        banned)
            cli_no_options "fail2ban banned" "$@"
            show_banned
            ;;
        unban)
            local usage="--ip <address>"
            local ip=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --ip)
                        require_arg "fail2ban unban" "$1" "$#" "$usage"
                        ip="$2"
                        shift 2
                        ;;
                    --help | -h) cli_help "fail2ban unban" "$usage" ;;
                    *) reject_unknown_option "fail2ban unban" "$1" "$usage" ;;
                esac
            done
            [[ -z "$ip" ]] && cli_usage "fail2ban unban" "$usage"
            unban_ip "$ip"
            ;;
        --help | -h | "")
            cat <<EOF
Usage: server-tools fail2ban <action> [options]

Actions:
  status  Show Fail2Ban status
  banned  Show all banned IPs
  unban   Unban an IP address

Run 'server-tools fail2ban <action> --help' for details.
EOF
            ;;
        *)
            die "Unknown fail2ban action: $action. Use 'server-tools fail2ban --help'"
            ;;
    esac
}

# =============================================================================
# USER CLI
# =============================================================================

cli_user() {
    local action="${1:-}"
    shift 2>/dev/null || true

    case "$action" in
        create)
            local usage="--domain <domain> --username <user>"
            local domain="" username=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --domain)
                        require_arg "user create" "$1" "$#" "$usage"
                        domain="$2"
                        shift 2
                        ;;
                    --username)
                        require_arg "user create" "$1" "$#" "$usage"
                        username="$2"
                        shift 2
                        ;;
                    --help | -h) cli_help "user create" "$usage" ;;
                    *) reject_unknown_option "user create" "$1" "$usage" ;;
                esac
            done
            [[ -z "$domain" || -z "$username" ]] && cli_usage "user create" "$usage"
            create_domain_user "$domain" "$username"
            ;;
        delete)
            local usage="--username <user>"
            local username=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --username)
                        require_arg "user delete" "$1" "$#" "$usage"
                        username="$2"
                        shift 2
                        ;;
                    --help | -h) cli_help "user delete" "$usage" ;;
                    *) reject_unknown_option "user delete" "$1" "$usage" ;;
                esac
            done
            [[ -z "$username" ]] && cli_usage "user delete" "$usage"
            delete_domain_user "$username"
            ;;
        list)
            cli_no_options "user list" "$@"
            list_domain_users
            ;;
        add-key)
            local usage="--username <user> --key \"ssh-ed25519 ...\""
            local username="" key=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --username)
                        require_arg "user add-key" "$1" "$#" "$usage"
                        username="$2"
                        shift 2
                        ;;
                    --key)
                        require_arg "user add-key" "$1" "$#" "$usage"
                        key="$2"
                        shift 2
                        ;;
                    --help | -h) cli_help "user add-key" "$usage" ;;
                    *) reject_unknown_option "user add-key" "$1" "$usage" ;;
                esac
            done
            [[ -z "$username" || -z "$key" ]] && cli_usage "user add-key" "$usage"
            add_ssh_key "$username" "$key"
            ;;
        set-password)
            local usage="--username <user> [--password <pass> | --password-stdin]"
            local username="" password=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --username)
                        require_arg "user set-password" "$1" "$#" "$usage"
                        username="$2"
                        shift 2
                        ;;
                    --password)
                        require_arg "user set-password" "$1" "$#" "$usage"
                        password="$2"
                        shift 2
                        ;;
                    --password-stdin)
                        password=$(read_password_stdin) || return 1
                        shift
                        ;;
                    --help | -h) cli_help "user set-password" "$usage" ;;
                    *) reject_unknown_option "user set-password" "$1" "$usage" ;;
                esac
            done
            [[ -z "$username" ]] && cli_usage "user set-password" "$usage"
            # --password is visible in `ps`; allow passing it via the environment instead
            password="${password:-${ST_USER_PASSWORD:-}}"
            set_user_password "$username" "$password"
            ;;
        info)
            local usage="--username <user>"
            local username=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --username)
                        require_arg "user info" "$1" "$#" "$usage"
                        username="$2"
                        shift 2
                        ;;
                    --help | -h) cli_help "user info" "$usage" ;;
                    *) reject_unknown_option "user info" "$1" "$usage" ;;
                esac
            done
            [[ -z "$username" ]] && cli_usage "user info" "$usage"
            show_user_info "$username"
            ;;
        --help | -h | "")
            cat <<EOF
Usage: server-tools user <action> [options]

Actions:
  create        Create SSH user for a domain
  delete        Delete SSH user (restores www-data ownership)
  list          List all domain users
  add-key       Add SSH public key to user
  set-password  Set user password
  info          Show user details

Security:
  --password is visible to other local users via 'ps' while the command runs.
  For 'set-password', pipe the password in with --password-stdin, or set
  ST_USER_PASSWORD (sudo removes it unless you run
  'sudo --preserve-env=ST_USER_PASSWORD server-tools ...'), or omit the
  password to auto-generate a secure one.

Run 'server-tools user <action> --help' for details.
EOF
            ;;
        *)
            die "Unknown user action: $action. Use 'server-tools user --help'"
            ;;
    esac
}
