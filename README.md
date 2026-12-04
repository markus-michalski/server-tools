# Server Tools v2

A modular Bash toolkit for managing MySQL databases, Apache virtual hosts, Let's Encrypt SSL certificates, and system cron jobs on Debian/Ubuntu servers.

## Features

- **Database Management** - Create/delete MySQL databases and users with secure credential storage
- **Virtual Host Management** - Apache vHosts with PHP-FPM, security headers, and PHP version switching
- **SSL Management** - Let's Encrypt certificates via Certbot with automatic renewal
- **Cron Management** - System-wide cron jobs via `/etc/cron.d`
- **Security** - Input validation, audit logging, automatic backups before destructive operations
- **Firewall Management** - UFW firewall rules via CLI and interactive menu
- **Fail2Ban Management** - Jail status, ban/unban IPs, configuration overview
- **Log Viewer** - View and search webserver (Apache or Nginx, per `ST_WEBSERVER`), MySQL, and audit logs
- **System Status** - Overview of services, disk usage, and system health
- **Interactive Menu** - TUI-based menu system for easy server administration

## Requirements

- Debian/Ubuntu-based Linux
- Bash 4.4+
- Root access
- Apache 2.4+, MySQL/MariaDB, PHP-FPM (depending on features used)

## Installation

### Quick Install

```bash
git clone https://github.com/markus-michalski/server-tools.git
cd server-tools
git checkout "$(git tag -l 'v*' | sort -V | tail -1)"
sudo ./bin/server-tools install
```

> **Note:** Always check out the latest release tag. The `main` branch may contain untested changes.
> Available releases: [release tags](https://github.com/markus-michalski/server-tools/tags),
> changes: [CHANGELOG.md](CHANGELOG.md)

This installs:
- Libraries to `/usr/local/lib/server-tools/`
- Binary to `/usr/local/bin/server-tools`
- Shortcuts: `st`, `servertools`
- Default config to `/etc/server-tools/config`

### Updating

```bash
cd server-tools
git pull --tags
git checkout "$(git tag -l 'v*' | sort -V | tail -1)"
sudo ./bin/server-tools install
```

After updating from 2.5.x or older, bring the directories of existing domains to
the current layout once (see [Domain Directories](#domain-directories)). The
installer reminds you if this is still open:

```bash
sudo server-tools vhost harden --all --dry-run   # report only
sudo server-tools vhost harden --all
```

### Uninstalling

```bash
sudo server-tools uninstall
```

Removes the binary, the `st`/`servertools` shortcuts, and the installed
libraries. Config (`/etc/server-tools/config`), credentials, backups and
the audit log are left in place -- remove them manually if no longer needed.

### Manual Usage (without install)

```bash
git clone https://github.com/markus-michalski/server-tools.git
cd server-tools
git checkout "$(git tag -l 'v*' | sort -V | tail -1)"
sudo ./bin/server-tools
```

## Usage

```bash
# Start interactive menu
sudo server-tools

# Or use shortcuts
sudo st

# CLI options
server-tools --version     # Show version
server-tools --config      # Show current configuration
server-tools --help        # Show help
```

## Configuration

Configuration file: `/etc/server-tools/config`

Copy the example config and adjust:

```bash
sudo cp conf/server-tools.conf.example /etc/server-tools/config
sudo chmod 600 /etc/server-tools/config
sudo nano /etc/server-tools/config
```

Key settings:

| Variable | Default | Description |
|---|---|---|
| `ST_CREDENTIAL_DIR` | `/root/db-credentials` | Credential file storage (databases, generated user passwords) |
| `ST_DEFAULT_PHP_VERSION` | `8.3` | Default PHP version for new vHosts |
| `ST_CERTBOT_EMAIL` | empty (falls back to `webmaster@<domain>`) | Default email for Let's Encrypt |
| `ST_PASSWORD_LENGTH` | `25` | Generated password length |
| `ST_AUTO_BACKUP` | `true` | Back up configs, database dumps and (with `--remove-files`) site directories before they are deleted or replaced; backups are not removed automatically |
| `ST_AUDIT_LOGGING` | `true` | Enable security audit logging |

See [conf/server-tools.conf.example](conf/server-tools.conf.example) for all options.

## Architecture

The project follows a **Composable Building Blocks** pattern. Each module has:

- **Building blocks** - Small, atomic functions that do one thing (testable in isolation)
- **High-level operations** - Compose building blocks into complete workflows

```
lib/
├── core.sh        # Logging, error handling, dependency checks
├── config.sh      # Configuration loading, validation, defaults
├── security.sh    # Input validation, escaping, audit logging
├── backup.sh      # Backup creation, cleanup, listing
├── database.sh    # MySQL database & user CRUD
├── vhost.sh       # Apache virtual host management
├── ssl.sh         # Let's Encrypt certificate management
├── cron.sh        # System cron job management
├── status.sh      # System status overview
├── log.sh         # Log viewer and search
├── firewall.sh    # UFW firewall management
├── fail2ban.sh    # Fail2Ban jail management
├── cli.sh         # CLI argument parsing and routing
└── menu.sh        # Interactive TUI menus
```

### Adding New Features

The composable architecture makes adding features straightforward. Example: adding "create database for existing user" only requires composing existing building blocks:

```bash
create_db_for_user() {
    local db_name="$1" user="$2"
    validate_input "$db_name" "database" || return 1
    user_exists "$user" || { log_error "User does not exist"; return 1; }
    create_db_only "$db_name" || return 1
    grant_privileges "$db_name" "$user" || return 1
    log_info "Database '$db_name' granted to existing user '$user'"
}
```

Then add a menu entry - done.

## Domain Directories

| Path | Owner | Notes |
|---|---|---|
| `/var/www/` | root | Not writable by any other account |
| `/var/www/<domain>/` | root | Not writable by any other account |
| `/var/www/<domain>/logs/` | root | Not writable by the webserver user; log files belong to `root:adm` |
| `/var/www/<domain>/html/` | `www-data` or the domain user | Website files |

`/var/www` (or a directory above it) may be a symlink if root owns the link and
every directory it leads through is controlled by root.

`vhost create` and `user create` refuse to work in a directory that other
accounts can modify. `vhost create` only initialises a DocumentRoot (welcome
page, `www-data` ownership) if that directory is empty and controlled by root;
existing content is never touched. Replacing an existing vhost without answering
the prompt requires `--force`, `--yes` is not enough; the old configuration is
backed up first. Use `--no-welcome` to skip the welcome page.

`vhost harden --domain <domain>` or `vhost harden --all` (also in the menu)
brings existing domains to this layout:

- The domain and logs directories get owner `root` and lose group and other write
  access. Groups are kept. A deploy user who owns a domain directory loses that
  owner access; you are asked before this happens.
- Existing log files become `root:adm` with mode `640` (`vhost create` does the
  same for a domain it is run on).
- The domain's logrotate configuration is rewritten from the template. If it
  differs, the previous version is saved in `ST_BACKUP_DIR` before anything is
  changed, unless `ST_AUTO_BACKUP` is off. If that fails, the domain is left as
  it is. `vhost create` saves a differing configuration the same way.
- It fails and lists unexpected entries in a logs directory (anything but plain
  files, and directories only root can modify). Inspect and remove them before
  the webserver reloads.
- It warns if accounts other than root can modify the webserver's own log
  directory (`ST_APACHE_LOG_DIR` or `ST_NGINX_LOG_DIR`), or if that directory is
  a symlink. It is left unchanged.

`--all` covers domains with a vhost or logrotate configuration and skips other
directories. `--dry-run` only reports, including which logrotate configurations
get rewritten. If other accounts can modify `/var/www`, it still shows the
preview, while a real run stops before changing anything.

Applications can no longer create files in `logs/` or change them; point
application logs to a directory of their own. Nginx is an exception for existing
files: when it reopens its logs (for example during the system's own log
rotation), it assigns them to its worker user. The directory stays root's.
Programs that read domain logs through the `www-data` group need membership in
`adm` instead.

### Separation between domains

What the tool provides:

- Each domain has its own directory, logs and (optionally) an SSH user whose
  files are limited to that domain's `html/`.
- New vhosts only follow symlinks whose owner also owns the target
  (`SymLinksIfOwnerMatch` for Apache, `disable_symlinks if_not_owner` for
  Nginx), so a domain user cannot publish another domain's files through a link.
  Existing vhost files are not rewritten. Apache still honours `.htaccess`
  (`AllowOverride All`), which can switch the option back on.

What it does not provide:

- All domains of a PHP version share one PHP-FPM pool and run as `www-data`.
  PHP code of one site can read and write every other site's `html/` and
  everything else `www-data` can reach. This tool does not create a pool per
  domain, and it does not set `open_basedir`.
- SSH users are not jailed. Whether one domain user can read another domain's
  files depends on the file modes in that domain; the tool does not remove the
  `other` permission bits of the domain directory.

If sites of different owners must not see each other, run them on separate
servers or containers, or set up one PHP-FPM pool per domain yourself.

## Database Credentials

When creating databases, credential files are saved to `ST_CREDENTIAL_DIR` (default: `/root/db-credentials/`). Each file includes:

- Database name, user, password
- MySQL CLI connection command
- PDO DSN
- Symfony `DATABASE_URL`

`user set-password` without `--password` stores the generated password in `<username>.user.txt` in the same directory. Setting a password explicitly or deleting the user removes that file.

## Security

- All user input is validated before use (domains, database names, paths, emails)
- SQL injection attempts are blocked
- Path traversal attempts are blocked
- Credential files have restricted permissions (600)
- Audit logging tracks all administrative actions
- Automatic backups before destructive operations
- Apache config test before reload (with rollback on failure)

## Development

### Running Tests

```bash
# Setup BATS test framework (first time)
make setup-tests

# Run all tests
make test

# Run tests with verbose output
make test-verbose

# Run a specific test file
npx bats tests/unit/database.bats
```

### Linting

```bash
# Run ShellCheck
make lint

# Check formatting
make format-check

# Auto-format
make format

# Run all checks
make check
```

### Project Structure

```
server-tools/
├── bin/server-tools              # Entry point
├── lib/*.sh                      # Libraries
├── tests/unit/*.bats             # BATS unit tests
├── conf/server-tools.conf.example
├── Makefile
└── .github/workflows/ci.yml     # CI pipeline
```

## Documentation

Detailed setup guides and usage instructions:

- [English](https://faq.markus-michalski.net/en/bash-scripts/server-tools)
- [Deutsch](https://faq.markus-michalski.net/de/bash-scripts/server-tools)

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for development guidelines.

## License

[MIT](LICENSE) - Markus Michalski
