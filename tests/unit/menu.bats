#!/usr/bin/env bats
#
# Routing of the virtual host menu entries that create and harden domains

load ../test_helper

setup() {
    TEST_TMPDIR="$(mktemp -d)"
    export TEST_TMPDIR NO_COLOR=1
    export ST_CONFIG_FILE="${TEST_TMPDIR}/config"
    export ST_AUDIT_LOG="${TEST_TMPDIR}/audit.log"
    source_lib "menu"

    # Feed the menu with the choices in CHOICES, one per display
    show_menu() {
        [[ ${#CHOICES[@]} -gt 0 ]] || exit 99
        MENU_CHOICE="${CHOICES[0]}"
        CHOICES=("${CHOICES[@]:1}")
    }
    press_enter() { :; }
    detect_php_versions() { echo "8.3"; }
    create_vhost() { echo "create domain=$1 php=$3 no_welcome=$5"; }
    harden_domain_dirs() { echo "harden $1"; }
    harden_all_domains() { echo "harden all"; }
}

teardown() {
    [[ -d "${TEST_TMPDIR:-}" ]] && rm -rf "$TEST_TMPDIR"
}

@test "vhost menu creates a welcome page by default" {
    CHOICES=(1 11)
    run vhost_menu <<<$'example.com\n\n\n\n'
    assert_success
    assert_line "create domain=example.com php=8.3 no_welcome=false"
}

@test "vhost menu passes on that no welcome page is wanted" {
    CHOICES=(1 11)
    run vhost_menu <<<$'example.com\n\n\n\nn'
    assert_success
    assert_line "create domain=example.com php=8.3 no_welcome=true"
}

@test "vhost menu hardens a single domain" {
    CHOICES=(10 11)
    run vhost_menu <<<"example.com"
    assert_success
    assert_output "harden example.com"
}

@test "vhost menu hardens all managed domains when no domain is given" {
    CHOICES=(10 11)
    run vhost_menu <<<""
    assert_success
    assert_output "harden all"
}
