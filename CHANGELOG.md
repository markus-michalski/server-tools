# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added
- Nothing yet

### Changed
- Nothing yet

### Deprecated
- Nothing yet

### Removed
- Nothing yet

### Fixed
- Nothing yet

### Security
- Nothing yet

## [3.1.0] - 2026-12-04

### Changed
- update references after repository rename (#68)

### Fixed
- correct db create, password handling, CLI option parsing and dependency checks (#55) (#75)
- pin CI ShellCheck to 0.10.0 and resolve SC2119 (#74)
- harden validators, ACL chown and installer (epic #55, phase 3) (#73)
- SSL and virtual host fixes (epic #55, phase 4) (#71)
- harden restore, export, passwords, ACLs and CI (epic #55, phase 3) (#70)
- prevent data loss and false success messages (epic #55, phase 2) (#69)

## [3.0.1] - 2026-12-02

### Fixed
- safer harden runs and correct repository URL (#67)

## [3.0.0] - 2026-12-01

### Fixed
- harden root file operations inside domain directories (#66)
- search per-domain error and access logs (#30) (#31)
- follow ST_WEBSERVER in the log viewer (#28) (#29)
- follow ST_WEBSERVER for the webserver service and version (#27)
- don't abort the status display on a stopped service (#26)

## [2.5.1] - 2026-10-06

### Fixed
- consolidate make/bin/server-tools installers, fix symlink leak (#25)
- install lib/webserver/*.sh with make install (#21)

## [2.5.0] - 2026-09-11

### Added
- add 'vhost audit' to surface template drift (#13) (#17)
- add Nginx support for vhost management (#11) (#19)

### Fixed
- stop truncating www/HTTPS redirect snippets to a comment (#18) (#20)

## [2.4.1] - 2026-09-10

### Added
- emit X-Forwarded-Proto/Port headers in generated vhosts (#15)

### Changed
- add /.claude/worktrees* to .gitignore

## [2.4.0] - 2026-06-06

### Added
- make MySQL/MariaDB optional, support both naming conventions

### Changed
- add .git-workflow to .gitignore

### Fixed
- fix shfmt formatting in mysql_available()
- restore http:// for localhost ProxyPass in SSL vhost after certbot (#10)

## [2.3.1] - 2026-04-01


## [2.3.0] - 2026-03-13

### Added
- add reverse proxy mode for vhost creation

### Fixed
- allow port numbers in URL validation

## [2.2.0] - 2026-02-19

### Added
- add per-domain SSH user management with ACL-based isolation

### Changed
- trigger CI re-run

### Fixed
- export global flags to silence ShellCheck SC2034

## [2.1.2] - 2026-02-19

### Changed
- clean up changelog by removing empty sections and updating unreleased version

### Fixed
- allow hyphens in database names and usernames
- prevent sed from mangling its own line during install

## [2.1.1] - 2026-02-19

### Changed
- add update instructions to README

### Fixed
- use tag -l instead of describe for checkout command

## [2.1.0] - 2026-02-19

### Changed
- recommend checking out latest release tag instead of main
- update README with missing modules and documentation links
- remove trailing blank lines in cli.sh

### Fixed
- consume stdin in mysql mock to prevent SIGPIPE with pipefail

### Security
- fix audit findings from comprehensive code review
- harden credential handling, config sourcing, and input validation

## [2.0.0] - 2026-02-18

### Added
- Modular architecture with composable building blocks pattern
- Input validation for all user inputs (domains, database names, paths, emails)
- Audit logging for all administrative actions
- Automatic backups before destructive operations
- Secure credential file storage with PDO DSN and Symfony DATABASE_URL
- Apache security headers (X-Content-Type-Options, X-Frame-Options, Referrer-Policy, Permissions-Policy)
- PHP version switching for virtual hosts with rollback on failure
- SSL certificate expiry monitoring
- Bulk SSL certificate recreation
- Configurable settings via `/etc/server-tools/config`
- BATS unit tests (126 tests)
- ShellCheck and shfmt integration
- GitHub Actions CI pipeline
- MIT License

### Changed
- Complete rewrite from single-file monolith to modular multi-file architecture
- All UI text translated to English
- Configuration variables use `ST_` prefix
- Improved error handling with rollback support
- Database menu now includes "create for existing user" and "assign to user" operations

### Removed
- German UI text
- Emoji in menu headers (replaced with clean ASCII)

## [1.0.0] - 2025-01-01

### Added
- Initial release with database, vhost, SSL, and cron management
- Interactive menu system
- Single-file architecture

[Unreleased]: https://github.com/markus-michalski/server-tools/compare/v3.1.0...HEAD
[2.0.0]: https://github.com/markus-michalski/server-tools/releases/tag/v2.0.0
[2.1.0]: https://github.com/markus-michalski/server-tools/releases/tag/v2.1.0
[2.1.1]: https://github.com/markus-michalski/server-tools/releases/tag/v2.1.1
[2.1.2]: https://github.com/markus-michalski/server-tools/releases/tag/v2.1.2
[2.2.0]: https://github.com/markus-michalski/server-tools/releases/tag/v2.2.0
[2.3.0]: https://github.com/markus-michalski/server-tools/releases/tag/v2.3.0
[2.3.1]: https://github.com/markus-michalski/server-tools/releases/tag/v2.3.1
[2.4.0]: https://github.com/markus-michalski/server-tools/releases/tag/v2.4.0
[2.4.1]: https://github.com/markus-michalski/server-tools/releases/tag/v2.4.1
[2.5.0]: https://github.com/markus-michalski/server-tools/releases/tag/v2.5.0
[2.5.1]: https://github.com/markus-michalski/server-tools/releases/tag/v2.5.1
[3.0.0]: https://github.com/markus-michalski/server-tools/releases/tag/v3.0.0
[3.0.1]: https://github.com/markus-michalski/server-tools/releases/tag/v3.0.1
[3.1.0]: https://github.com/markus-michalski/server-tools/releases/tag/v3.1.0
