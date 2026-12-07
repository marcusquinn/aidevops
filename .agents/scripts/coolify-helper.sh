#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# shellcheck disable=SC2129
set -euo pipefail

# Coolify Helper Script
# This script provides easy access to Coolify-hosted applications and services

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
source "${SCRIPT_DIR}/shared-constants.sh"


# Usage message constants (not provided by shared-constants.sh)
readonly USAGE_COMMAND_OPTIONS="Usage: $0 [command] [options]"
readonly HELP_USAGE_INFO="Use '$0 help' for usage information"

# Configuration file: explicit override, repo/deployed configs/ (SCRIPT_DIR/../../
# is the repo root or ~/.aidevops), then ~/.aidevops/configs. Never CWD-relative.
DEFAULT_CONFIG_FILE="${HOME}/.aidevops/configs/coolify-config.json"
CONFIG_FILE="$DEFAULT_CONFIG_FILE"
for config_candidate in "${COOLIFY_CONFIG_FILE:-}" \
    "${SCRIPT_DIR}/../../configs/coolify-config.json" "$DEFAULT_CONFIG_FILE"; do
    if [[ -n "$config_candidate" && -f "$config_candidate" ]]; then
        CONFIG_FILE="$config_candidate"
        break
    fi
done
unset config_candidate

# Credential-registry fallback (GH#34817): the stored token's metadata names the
# instance as `instance:<host>` reach. Token values are never read or printed.
COOLIFY_SECRET_NAME="${COOLIFY_SECRET_NAME:-COOLIFY_API_TOKEN}"
REGISTRY_RECORD_HINT="aidevops secret record ${COOLIFY_SECRET_NAME} --provider coolify --account REF --resources instance:coolify.example.com"

# Print "NAME<TAB>https://HOST<TAB>ACCOUNT" for the registry's Coolify credential.
registry_instances() {
    local inventory="${SCRIPT_DIR}/credential_inventory.py"
    local name record
    if ! command -v python3 >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1 || [[ ! -f "$inventory" ]]; then
        return 1
    fi
    name=$(python3 "$inventory" resolve coolify 2>/dev/null) || name="$COOLIFY_SECRET_NAME"
    record=$(python3 "$inventory" describe "$name" --json 2>/dev/null) || return 1
    jq -r --arg name "$name" '(.account.name // .account_ref // "account unrecorded") as $account
        | .reach.resources[]? | select(startswith("instance:"))
        | [$name, ("https://" + sub("^instance:"; "")), $account] | @tsv' <<<"$record"
    return 0
}

print_config_guidance() {
    print_error "Configuration file not found: $CONFIG_FILE"
    print_info "Copy and customize: cp configs/coolify-config.json.txt $DEFAULT_CONFIG_FILE"
    print_info "Or record the API token's instance: $REGISTRY_RECORD_HINT"
    return 0
}

# Check if config file exists
check_config() {
    if [[ ! -f "$CONFIG_FILE" ]]; then
        print_config_guidance
        exit 1
    fi

    if ! jq empty "$CONFIG_FILE" 2>/dev/null; then
        print_error "Invalid JSON in configuration file: $CONFIG_FILE"
        exit 1
    fi

    return 0
}

# List instances recorded in the credential registry (no JSON config needed)
list_registry_instances() {
    local instances
    instances=$(registry_instances) || instances=""
    if [[ -z "$instances" ]]; then
        print_config_guidance
        return 1
    fi
    print_info "Coolify instances from the credential registry (no $CONFIG_FILE):"
    local name url account
    while IFS=$'\t' read -r name url account; do
        echo "  - $url"
        echo "    API token: $name (value not shown)"
        echo "    Account: $account"
        echo ""
    done <<<"$instances"
    print_info "SSH commands (connect/exec/status) still need $CONFIG_FILE"
    return 0
}

# Read one field of a server entry. Keys are passed via --arg so hyphenated
# names such as coolify-main are not parsed by jq as subtraction.
_coolify_server_field() {
    local server="$1"
    local field="$2"
    jq -r --arg s "$server" --arg f "$field" '.servers[$s][$f]' "$CONFIG_FILE"
    return $?
}

# List all Coolify servers
list_servers() {
    if ! command -v jq >/dev/null 2>&1; then
        print_error "jq is required for JSON parsing. Install with: brew install jq"
        return 1
    fi

    if [[ ! -f "$CONFIG_FILE" ]]; then
        list_registry_instances
        return $?
    fi

    check_config
    print_info "Available Coolify servers:"

    servers=$(jq -r '.servers | keys[]' "$CONFIG_FILE")
    for server in $servers; do
        name=$(_coolify_server_field "$server" name)
        host=$(_coolify_server_field "$server" host)
        coolify_url=$(_coolify_server_field "$server" coolify_url)
        description=$(_coolify_server_field "$server" description)
        
        echo "  - $server: $name"
        echo "    Host: $host"
        echo "    Coolify URL: $coolify_url"
        echo "    Description: $description"
        echo ""
    done
    return 0
}

# Connect to Coolify server via SSH
connect_server() {
    local server="$1"
    
    if [[ -z "$server" ]]; then
        print_error "Usage: connect [server-name]"
        list_servers
        return 1
    fi
    
    check_config
    
    local host
    host=$(_coolify_server_field "$server" host)
    local port
    port=$(_coolify_server_field "$server" port)
    local username
    username=$(_coolify_server_field "$server" username)
    local ssh_key
    ssh_key=$(_coolify_server_field "$server" ssh_key)
    
    if [[ "$host" == "null" ]]; then
        print_error "Server '$server' not found in configuration"
        list_servers
        return 1
    fi
    
    print_info "Connecting to $server ($host)..."
    
    if [[ "$ssh_key" != "null" ]]; then
        ssh -i "$ssh_key" -p "$port" "$username@$host"
    else
        ssh -p "$port" "$username@$host"
    fi
    return 0
}

# Open Coolify web interface
open_coolify() {
    local server="${1:-coolify-main}"
    local coolify_url

    if [[ ! -f "$CONFIG_FILE" ]]; then
        local instances first_instance
        instances=$(registry_instances) || instances=""
        # Fields: NAME<TAB>URL<TAB>ACCOUNT; take URL from the first line.
        first_instance="${instances%%$'\n'*}"
        first_instance="${first_instance#*$'\t'}"
        coolify_url="${first_instance%%$'\t'*}"
        if [[ -z "$coolify_url" ]]; then
            print_config_guidance
            return 1
        fi
    else
        check_config
        coolify_url=$(_coolify_server_field "$server" coolify_url)
    fi
    
    if [[ "$coolify_url" == "null" ]]; then
        print_error "Coolify URL not found for server '$server'"
        return 1
    fi
    
    print_info "Opening Coolify web interface: $coolify_url"
    
    if command -v open >/dev/null 2>&1; then
        # macOS
        open "$coolify_url"
    elif command -v xdg-open >/dev/null 2>&1; then
        # Linux
        xdg-open "$coolify_url"
    else
        print_info "Please open this URL in your browser: $coolify_url"
    fi
    return 0
}

# List applications on a server
list_apps() {
    local server="${1:-main_server}"
    
    check_config
    
    print_info "Applications on $server:"
    
    local apps
    apps=$(jq -r --arg s "$server" '.applications[$s][]?.name' "$CONFIG_FILE" 2>/dev/null)
    if [[ -z "$apps" ]]; then
        print_warning "No applications configured for server '$server'"
        return 1
    fi
    
    echo "$apps" | while read -r app; do
        if [[ -n "$app" ]]; then
            local type
            type=$(jq -r --arg s "$server" --arg app "$app" '.applications[$s][] | select(.name == $app) | .type' "$CONFIG_FILE")
            local domain
            domain=$(jq -r --arg s "$server" --arg app "$app" '.applications[$s][] | select(.name == $app) | .domain' "$CONFIG_FILE")
            local branch
            branch=$(jq -r --arg s "$server" --arg app "$app" '.applications[$s][] | select(.name == $app) | .branch' "$CONFIG_FILE")
            
            echo "  - $app ($type)"
            echo "    Domain: $domain"
            echo "    Branch: $branch"
            echo ""
        fi
    done
    return 0
}

# Execute command on Coolify server
exec_command() {
    local server="$1"
    local command="$2"
    
    if [[ -z "$server" || -z "$command" ]]; then
        print_error "Usage: exec [server-name] [command]"
        return 1
    fi
    
    check_config
    
    local host
    host=$(_coolify_server_field "$server" host)
    local port
    port=$(_coolify_server_field "$server" port)
    local username
    username=$(_coolify_server_field "$server" username)
    local ssh_key
    ssh_key=$(_coolify_server_field "$server" ssh_key)
    
    if [[ "$host" == "null" ]]; then
        print_error "Server '$server' not found in configuration"
        return 1
    fi
    
    print_info "Executing on $server: $command"
    
    if [[ "$ssh_key" != "null" ]]; then
        ssh -i "$ssh_key" -p "$port" "$username@$host" "$command"
    else
        ssh -p "$port" "$username@$host" "$command"
    fi
    return 0
}

# Check Coolify server status
check_status() {
    local server="${1:-coolify-main}"

    check_config

    local host
    host=$(_coolify_server_field "$server" host)
    local coolify_url
    coolify_url=$(_coolify_server_field "$server" coolify_url)

    if [[ "$host" == "null" ]]; then
        print_error "Server '$server' not found in configuration"
        return 1
    fi

    print_info "Checking status of $server..."

    # Check SSH connectivity
    if exec_command "$server" "echo 'SSH connection successful'" >/dev/null 2>&1; then
        print_success "SSH connection: OK"
    else
        print_error "SSH connection: FAILED"
    fi

    # Check Coolify web interface
    local http_head
    # Guarded assignment: a refused connection must reach the warning branch under set -e.
    if http_head=$(curl -s --head "$coolify_url") && [[ "${http_head%%$'\n'*}" == *"200 OK"* ]]; then
        print_success "Coolify web interface: OK"
    else
        print_warning "Coolify web interface: Not responding"
    fi

    # Check Docker status
    print_info "Docker containers:"
    exec_command "$server" "docker ps --format 'table {{.Names}}\t{{.Status}}'"
    return 0
}

# Print the generated SSH config fragment for all configured Coolify servers
_coolify_ssh_entries() {
    echo "# Coolify Servers - Generated by coolify-helper.sh"
    echo "# $(date)"
    echo ""

    local servers server name host port username ssh_key
    # Explicit returns: errexit is suspended when the caller tests this function.
    servers=$(jq -r '.servers | keys[] | select(test("^[A-Za-z0-9._-]+$"))' "$CONFIG_FILE") || return 1
    for server in $servers; do
        # --arg keeps hyphenated keys (coolify-main) valid; rows with control
        # characters are dropped so a value cannot inject extra ssh directives.
        IFS=$'\t' read -r name host port username ssh_key < <(jq -r --arg s "$server" \
            '.servers[$s] | [.name, .host, .port, .username, .ssh_key]
             | if any(.[]; tostring | test("[[:cntrl:]]")) then empty else map(tostring) | @tsv end' \
            "$CONFIG_FILE") || {
            print_warning "Skipping server '$server': missing or unsafe values" >&2
            continue
        }

        echo "Host $server"
        echo "    HostName $host"
        echo "    Port $port"
        echo "    User $username"
        if [[ "$ssh_key" != "null" ]]; then
            echo "    IdentityFile $ssh_key"
        fi
        echo "    # $name"
        echo ""
    done
    return 0
}

# Generate SSH configs for Coolify servers into a private ~/.ssh fragment.
# Never a shared /tmp path (GH#34951): a fresh mktemp file in ~/.ssh is
# renamed over the target, so a planted symlink is replaced, not followed.
generate_ssh_configs() {
    check_config

    print_info "Generating SSH configurations for Coolify servers..."

    local ssh_dir="$HOME/.ssh"
    local target="$ssh_dir/coolify_config"
    local temp_config
    if [[ ! -d "$ssh_dir" ]]; then
        mkdir -m 700 "$ssh_dir" || return 1
    fi
    temp_config=$(mktemp "$ssh_dir/.coolify_config.XXXXXX") || return 1

    if ! _coolify_ssh_entries >"$temp_config" || ! chmod 600 "$temp_config" ||
        ! mv -f "$temp_config" "$target"; then
        rm -f "$temp_config"
        print_error "Failed to generate $target"
        return 1
    fi

    print_success "SSH configuration generated: $target"
    print_info "Add 'Include ~/.ssh/coolify_config' to your ~/.ssh/config"
    return 0
}

# Main function
main() {
    # Assign positional parameters to local variables. Optional positions
    # default to empty so `help`, `list` and one-argument commands work under
    # `set -u`; each command keeps its own missing-argument validation.
    local command="${1:-help}"
    local param2="${2:-}"
    local param3="${3:-}"

    local server_name="$param2"
    local command_to_run="$param3"

    # Main command handler
    case "$command" in
    "list")
        list_servers
        ;;
    "connect")
        connect_server "$server_name"
        ;;
    "open")
        open_coolify "$server_name"
        ;;
    "apps")
        list_apps "$server_name"
        ;;
    "exec")
        exec_command "$server_name" "$command_to_run"
        ;;
    "status")
        check_status "$param2"
        ;;
    "generate-ssh-configs")
        generate_ssh_configs
        ;;
    "help"|"-h"|"--help"|"")
        echo "Coolify Helper Script"
        echo "$USAGE_COMMAND_OPTIONS"
        echo ""
        echo "Server Management Commands:"
        echo "  list                        - List all configured Coolify servers"
        echo "  connect [server]            - Connect to Coolify server via SSH"
        echo "  open [server]               - Open Coolify web interface in browser"
        echo "  status [server]             - Check server and Coolify status"
        echo "  exec [server] [command]     - Execute command on Coolify server"
        echo "  generate-ssh-configs        - Generate SSH configurations"
        echo ""
        echo "Application Management Commands:"
        echo "  apps [server]               - List applications on server"
        echo ""
        echo "Examples:"
        echo "  $0 list"
        echo "  $0 connect coolify-main"
        echo "  $0 open coolify-staging"
        echo "  $0 apps main_server"
        echo "  $0 exec coolify-main 'docker ps'"
        echo "  $0 status coolify-main"
        echo ""
        echo "Server Names:"
        echo "  - coolify-main     (default production server)"
        echo "  - coolify-staging  (staging server)"
        echo ""
        echo "Requirements:"
        echo "  - jq for JSON parsing"
        echo "  - SSH access to Coolify servers"
        echo "  - Coolify installed and running on target servers"
        ;;
    *)
        print_error "$ERROR_UNKNOWN_COMMAND $command"
        print_info "$HELP_USAGE_INFO"
        exit 1
        ;;
esac
return 0
}

# Run main function
main "$@"
