#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Thin installation shim for the upstream dev-browser v1 CLI.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
# Reuse the npm-only install path, including user-writable prefix detection.
source "${SCRIPT_DIR}/setup/_common.sh"
source "${SCRIPT_DIR}/shared-constants.sh"

check_cli() {
    local version=""
    if ! command -v dev-browser >/dev/null 2>&1; then
        return 1
    fi
    version=$(dev-browser --version) || return 1
    case "$version" in
        1.*|v1.*|dev-browser\ 1.*|dev-browser\ v1.*) return 0 ;;
        *) print_warning "Expected dev-browser v1, found: $version"; return 1 ;;
    esac
}

install_dev_browser() {
    if ! check_cli; then
        if ! command -v npm >/dev/null 2>&1 || ! command -v node >/dev/null 2>&1; then
            print_warning "dev-browser deferred: install Node.js with npm, then rerun dev-browser-helper.sh setup"
            return 1
        fi
        if ! _npm_global_install_via_npm "dev-browser@1"; then
            print_error "dev-browser installation failed; check the npm global prefix permissions"
            return 1
        fi
        hash -r
        if ! check_cli; then
            print_error "dev-browser binary unavailable: run npm rebuild -g dev-browser and check npm's global bin PATH"
            print_info "For a private mirror use DEV_BROWSER_DOWNLOAD_BASE; DEV_BROWSER_SKIP_DOWNLOAD=1 requires a separately provisioned binary"
            return 1
        fi
    fi

    # Verify the packaged CLI without launching Chrome or downloading it implicitly.
    dev-browser status || return 1
    local option=""
    for option in "$@"; do
        case "$option" in
            --install-chrome) dev-browser install || return 1 ;;
            --install-skill) dev-browser install-skill --agents || return 1 ;;
            *) print_error "Unknown setup option: $option"; return 1 ;;
        esac
    done
    if [[ -d "${HOME}/.aidevops/dev-browser" ]]; then
        print_info "Legacy aidevops dev-browser checkout left untouched; v1 uses ~/.dev-browser/v1"
    fi
    print_success "dev-browser v1 CLI ready (Chrome is checked on first automation run)"
    print_info "If Chrome is missing or snap-packaged: dev-browser install, or set DEV_BROWSER_CHROME"
    print_info "Optional bundled skill: dev-browser install-skill --agents (old Claude skill copies are left untouched)"
    return 0
}

show_status() {
    if ! check_cli; then
        print_error "dev-browser v1 unavailable; run dev-browser-helper.sh setup (binary download recovery: npm rebuild -g dev-browser)"
        return 1
    fi
    dev-browser status
    return $?
}

legacy_command() {
    local command="$1"
    case "$command" in
        start|restart) print_info "Use dev-browser -e 'await browser.listPages()'; the daemon starts automatically" ;;
        start-headless|headless) print_info "Use dev-browser --headless -e 'await browser.listPages()'" ;;
        start-clean|reset-profile) print_info "Use dev-browser -b NEW_NAME for a separate profile; no existing data is deleted" ;;
        stop) print_info "Use dev-browser stop [NAME] (without NAME stops all v1 browsers)" ;;
        profile) print_info "Use dev-browser browsers; profiles live under ~/.dev-browser/v1/browsers" ;;
        test) print_info "Use dev-browser --headless -e 'const p = await browser.getPage(\"test\"); p.url()'" ;;
        update) print_info "Use npm install -g dev-browser@1, then dev-browser --version" ;;
        logs|clean) print_info "Use dev-browser status and dev-browser help config; v1 owns logs and temporary state" ;;
    esac
    return 0
}

show_help() {
    printf '%s\n' \
        'dev-browser-helper.sh setup [--install-chrome] [--install-skill]' \
        'dev-browser-helper.sh status' \
        'All automation and lifecycle operations use dev-browser directly; see dev-browser --help.' \
        'Installation uses npm and the v1 release binary embeds its runtime; no standalone Bun is installed.'
    return 0
}

main() {
    local command="${1:-help}"
    [[ $# -eq 0 ]] || shift
    case "$command" in
        setup|install) install_dev_browser "$@"; return $? ;;
        status) show_status; return $? ;;
        help|--help|-h) show_help; return 0 ;;
        start|restart|start-headless|headless|start-clean|reset-profile|stop|profile|test|update|logs|clean)
            legacy_command "$command"; return 0 ;;
        *) print_error "Unknown command: $command"; show_help; return 1 ;;
    esac
    return 0
}

main "$@"
