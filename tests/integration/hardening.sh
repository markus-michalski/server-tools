#!/bin/bash
# Integration test for domain directory ownership, run as root against real
# Apache, PHP-FPM, ACL, runuser and logrotate. It changes the system it runs on
# and is meant for disposable CI runners only.
#
# Requires: apache2, php8.3-fpm, acl, logrotate, curl; server-tools installed.
set -euo pipefail

readonly ST=/usr/local/bin/server-tools
readonly PHP=8.3
readonly OLD=old.example.test
readonly NEW=new.example.test
readonly DEV=stdev
readonly KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGb9ECWmEzf6FQbrBZ9w7lshQhqowtrbLDFw4rXAxZ ci@example"

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

step() {
    echo
    echo "--- $* ---"
}

assert_stat() {
    local path="$1" expected="$2" actual
    actual=$(stat -c '%U:%G %a' "$path")
    [[ "$actual" == "$expected" ]] || fail "$path is '$actual', expected '$expected'"
}

assert_owner() {
    local path="$1" expected="$2" actual
    actual=$(stat -c '%U' "$path")
    [[ "$actual" == "$expected" ]] || fail "$path belongs to '$actual', expected '$expected'"
}

request() {
    curl -fsS -H "Host: $1" http://127.0.0.1/ >/dev/null
}

test_old_layout() {
    local dir="/var/www/${OLD}"

    step "harden a domain in the old layout"
    mkdir -p "${dir}/html" "${dir}/logs"
    echo "old entry" >"${dir}/logs/access.log"
    chown www-data:www-data "${dir}/logs" "${dir}/logs/access.log"
    printf '%s/logs/*.log {\n    weekly\n    create 640 www-data www-data\n}\n' "$dir" \
        >"/etc/logrotate.d/vhost-${OLD}"

    local report
    report=$("$ST" vhost harden --all --dry-run 2>&1) || fail "dry run failed: $report"
    grep -qF "vhost-${OLD}: gets rewritten" <<<"$report" || fail "dry run does not announce the logrotate rewrite"
    assert_stat "${dir}/logs" "www-data:www-data 755"

    step "a web root others can modify: preview only, and no changes"
    # Restored on failure too, so that one failed check does not cause others
    trap 'chmod g-w /var/www /var/log/apache2' EXIT
    chmod g+w /var/www
    if report=$("$ST" vhost harden --all --dry-run 2>&1); then
        fail "dry run accepted a group-writable web root"
    fi
    grep -qF "/var/www (now root:root 775)" <<<"$report" || fail "error does not name the current permissions: $report"
    grep -qF "${dir}/logs (now " <<<"$report" || fail "dry run shows no preview: $report"
    if "$ST" vhost harden --all; then
        fail "harden accepted a group-writable web root"
    fi
    assert_stat "${dir}/logs" "www-data:www-data 755"
    grep -q "create 640 www-data www-data" "/etc/logrotate.d/vhost-${OLD}" \
        || fail "a refused run changed the logrotate config"
    chmod g-w /var/www

    step "warn about a webserver log directory others can modify"
    chmod g+w /var/log/apache2
    report=$("$ST" vhost harden --all --dry-run 2>&1) || fail "dry run failed: $report"
    grep -qF "webserver log directory: /var/log/apache2" <<<"$report" || fail "no warning: $report"
    chmod g-w /var/log/apache2
    trap - EXIT
    report=$("$ST" vhost harden --all --dry-run 2>&1) || fail "dry run failed: $report"
    if grep -qF "webserver log directory" <<<"$report"; then
        fail "warning for the default log directory: $report"
    fi

    "$ST" vhost harden --all
    local previous
    previous=$(tar -xzOf /root/server-tools-backups/logrotate_"${OLD}"_*.tar.gz) \
        || fail "no copy of the previous logrotate config"
    grep -q "create 640 www-data www-data" <<<"$previous" || fail "the copy is not the previous config"
    assert_owner "$dir" root
    assert_owner "${dir}/logs" root
    assert_stat "${dir}/logs/access.log" "root:adm 640"
    grep -q "create 640 root adm" "/etc/logrotate.d/vhost-${OLD}" || fail "logrotate config not rewritten"
    if runuser -u www-data -- touch "${dir}/logs/new-file"; then
        fail "www-data can still create log files"
    fi

    step "harden reports a link in the logs directory"
    ln -s /tmp/st-integration-target "${dir}/logs/extra.log"
    if "$ST" vhost harden --domain "$OLD"; then
        fail "harden accepted a link in the logs directory"
    fi
    rm -f "${dir}/logs/extra.log"
    "$ST" vhost harden --domain "$OLD"

    step "harden reports a subdirectory others can modify"
    mkdir "${dir}/logs/app"
    chown root:www-data "${dir}/logs/app"
    chmod 775 "${dir}/logs/app"
    if "$ST" vhost harden --domain "$OLD"; then
        fail "harden accepted a group-writable subdirectory"
    fi
    rmdir "${dir}/logs/app"
    "$ST" vhost harden --domain "$OLD"
}

test_vhost_create() {
    local dir="/var/www/${NEW}"

    step "create a PHP vhost"
    "$ST" vhost create --domain "$NEW" --php "$PHP"
    assert_stat "$dir" "root:root 755"
    assert_stat "${dir}/logs" "root:root 755"
    assert_stat "${dir}/html" "www-data:www-data 755"
    assert_stat "${dir}/html/index.php" "www-data:www-data 644"
    # The reload is asynchronous: the default site may still answer at first
    local page="" attempt
    for attempt in 1 2 3 4 5 6 7 8 9 10; do
        page=$(curl -fsS -H "Host: ${NEW}" http://127.0.0.1/) || page=""
        ! grep -q "<h1>Welcome to ${NEW}</h1>" <<<"$page" || break
        sleep 1
    done
    grep -q "<h1>Welcome to ${NEW}</h1>" <<<"$page" \
        || fail "PHP does not render the welcome page (${attempt} attempts)"

    step "replacing a vhost needs --force and keeps the site"
    echo '<?php echo "app";' >"${dir}/html/index.php"
    if "$ST" --yes vhost create --domain "$NEW" --php "$PHP"; then
        fail "--yes replaced an existing vhost"
    fi
    "$ST" --yes vhost create --domain "$NEW" --php "$PHP" --force
    grep -q '"app"' "${dir}/html/index.php" || fail "index.php was overwritten"
}

test_domain_user() {
    local dir="/var/www/${NEW}"

    step "create a domain user and add keys"
    "$ST" user create --domain "$NEW" --username "$DEV"
    assert_stat "${dir}/.ssh" "${DEV}:${DEV} 700"
    assert_stat "${dir}/.ssh/authorized_keys" "${DEV}:${DEV} 600"
    "$ST" user add-key --username "$DEV" --key "$KEY"
    "$ST" user add-key --username "$DEV" --key "$KEY"
    [[ "$(grep -cxF "$KEY" "${dir}/.ssh/authorized_keys")" == "1" ]] || fail "key missing or added twice"
    assert_stat "${dir}/.ssh/authorized_keys" "${DEV}:${DEV} 600"
}

test_logrotate() {
    local dir="/var/www/${NEW}"
    local state
    state=$(mktemp)

    step "rotate logs, then write and read them again"
    request "$NEW"
    logrotate -f -s "$state" "/etc/logrotate.d/vhost-${NEW}"
    assert_stat "${dir}/logs/access.log" "root:adm 640"
    # The reload after rotation is asynchronous: an old worker may still answer
    # and log to the rotated file
    local attempt
    for attempt in 1 2 3 4 5 6 7 8 9 10; do
        request "$NEW"
        sleep 1
        [[ ! -s "${dir}/logs/access.log" ]] || break
    done
    [[ -s "${dir}/logs/access.log" ]] || fail "the webserver does not write to the new log file (${attempt} attempts)"
    runuser -u "$DEV" -- cat "${dir}/logs/access.log" >/dev/null || fail "domain user cannot read the log"
    # shellcheck disable=SC2016 # $1 expands in the inner shell
    if runuser -u www-data -- sh -c 'echo x >>"$1"' sh "${dir}/logs/access.log"; then
        fail "www-data can write to the log file"
    fi
    rm -f "$state"
}

main() {
    [[ "${CI:-}" == "true" ]] || fail "refusing to run outside CI"
    [[ "$EUID" -eq 0 ]] || fail "must run as root"

    test_old_layout
    test_vhost_create
    test_domain_user
    test_logrotate

    step "delete the domain user: only the user's files go back to www-data"
    local html="/var/www/${NEW}/html"
    # shellcheck disable=SC2016 # $1 expands in the inner shell
    runuser -u "$DEV" -- sh -c 'echo mine >"$1"' sh "${html}/owned-by-user.txt"
    echo foreign >"${html}/owned-by-root.txt"
    chown root:root "${html}/owned-by-root.txt"
    assert_owner "${html}/owned-by-user.txt" "$DEV"
    # The name stops resolving once the account is gone, so keep the UID
    local dev_uid
    dev_uid=$(id -u "$DEV")
    "$ST" --yes user delete --username "$DEV"
    [[ ! -e "/var/www/${NEW}/.ssh" ]] || fail ".ssh was not removed"
    assert_owner "${html}/owned-by-user.txt" www-data
    assert_owner "${html}/owned-by-root.txt" root
    [[ -z "$(find "$html" -uid "$dev_uid" -print -quit)" ]] \
        || fail "a file under ${html} is still owned by UID ${dev_uid}"

    echo
    echo "All integration checks passed"
}

main "$@"
