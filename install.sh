#!/bin/bash

# Color definitions for terminal output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
PURPLE='\033[0;35m'
CYAN='\033[0;36m'
WHITE='\033[1;37m'
NC='\033[0m' # No Color

# Logging functions
log_info() {
    echo -e "${NC} $1"
}

log_success() {
    echo -e "${GREEN}${NC} $1"
}

log_warning() {
    echo -e "${YELLOW}[WARNING]${NC} $1"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $1"
}

log_step() {
    echo -e "${NC} $1"
}

log_config() {
    echo -e "${CYAN}[CONFIG]${NC} $1"
}

# Default values
service_name="komari-agent"
target_dir="/opt/komari"
github_proxy=""
install_dns64="2a00:1098:2c::1"
agent_custom_dns_seen=false
agent_fallback_dns_seen=false
install_action="install"
# A trailing action is installer syntax, never an argument to the agent.
if [ "$#" -gt 0 ]; then
    case "${!#}" in
        rep|del|status)
            install_action="${!#}"
            set -- "${@:1:$(($# - 1))}"
            ;;
    esac
fi
install_version="" # New parameter for specifying version
run_in_background=""  # Force nohup mode even if init system available
install_dir_specified=false
service_user="${SUDO_USER:-$(id -un 2>/dev/null || id -u)}"
user_service=false
 

# Detect OS
os_type=$(uname -s)
case $os_type in
    Darwin)
        os_name="darwin"
        target_dir="/usr/local/komari"  # Use /usr/local on macOS
        # Check if we can write to /usr/local, fallback to user directory
        if [ ! -w "/usr/local" ] && [ "$EUID" -ne 0 ]; then
            target_dir="$HOME/.komari"
            log_info "No write permission to /usr/local, using user directory: $target_dir"
        fi
        ;;
    Linux)
        os_name="linux"
        ;;
    FreeBSD)
        os_name="freebsd"
        ;;
    MINGW*|MSYS*|CYGWIN*)
        os_name="windows"
        target_dir="/c/komari"  # Use C:\komari on Windows
        ;;
    *)
        log_error "Unsupported operating system: $os_type"
        exit 1
        ;;
esac

# Parse install-specific arguments
komari_args=""
while [[ $# -gt 0 ]]; do
    case $1 in
        --install-dns64)
            install_dns64="$2"
            shift 2
            ;;
        --custom-dns)
            agent_custom_dns_seen=true
            komari_args="$komari_args --custom-dns $2"
            shift 2
            ;;
        --fallback-dns)
            agent_fallback_dns_seen=true
            komari_args="$komari_args --fallback-dns $2"
            shift 2
            ;;
        --install-dir)
            target_dir="$2"
            install_dir_specified=true
            shift 2
            ;;
        --install-service-name)
            service_name="$2"
            shift 2
            ;;
        --install-ghproxy)
            github_proxy="$2"
            shift 2
            ;;
        --install-version)
            install_version="$2"
            shift 2
            ;;
        --run-in-background|--background)
            run_in_background="true"
            shift
            ;;
        --install*)
            log_warning "Unknown install parameter: $1"
            shift
            ;;
        *)
            # Non-install arguments go to komari_args
            komari_args="$komari_args $1"
            shift
            ;;
    esac
done

case "$install_dns64" in
    off|0|false) install_dns64="" ;;
    *[!0-9a-fA-F:.]*) log_error "--install-dns64 expects a DNS server IP or off"; exit 1 ;;
esac
if [ -n "$install_dns64" ] && [ "$agent_custom_dns_seen" = false ] && [ "$agent_fallback_dns_seen" = false ]; then
    komari_args="$komari_args --fallback-dns $install_dns64"
fi
case "$service_name" in
    ""|.*|*[!a-zA-Z0-9_.-]*) log_error "Invalid service name"; exit 1 ;;
esac

# Remove leading space from komari_args if present
komari_args="${komari_args# }"

# A direct, unprivileged installation belongs entirely to the invoking user.
if [ "$EUID" -ne 0 ] && [ "$install_dir_specified" = false ]; then
    case "$os_name" in
        linux|freebsd)
            target_dir="${XDG_DATA_HOME:-$HOME/.local/share}/komari"
            ;;
    esac
fi

# Determine PID file location based on privileges
if [ "$EUID" -ne 0 ]; then
    # Fallback to home folder if target or parent directory is not writable
    parent_dir=$(dirname "$target_dir" 2>/dev/null || echo "/opt")
    if [ ! -w "$parent_dir" ] && [ ! -w "$target_dir" 2>/dev/null ]; then
        target_dir="$HOME/.komari"
        log_info "No write permission to target parent directory, falling back to user directory: $target_dir"
    fi
    pid_file="${target_dir}/${service_name}.pid"
    log_info "Running as non-root user. Skipping root privilege validation."
else
    pid_file="/var/run/${service_name}.pid"
fi

komari_agent_path="${target_dir}/agent"
nohup_log="${target_dir}/agent.log"

# Check the executable as well as the PID; a stale PID must not target another app.
is_agent_pid() {
    case "$1" in ""|*[!0-9]*) return 1 ;; esac
    kill -0 "$1" 2>/dev/null || return 1
    if [ -d /proc ]; then
        local executable expected
        executable=$(readlink "/proc/$1/exe" 2>/dev/null) || return 1
        expected=$(readlink -f "$komari_agent_path" 2>/dev/null || echo "$komari_agent_path")
        [ "$executable" = "$expected" ] || [ "$executable" = "$expected (deleted)" ]
    else
        local command
        command=$(ps -p "$1" -o args= 2>/dev/null)
        case "$command" in "$komari_agent_path"|"$komari_agent_path "*) return 0 ;; *) return 1 ;; esac
    fi
}

stop_background_agent() {
    local pid attempt pids="" executable expected entry
    if [ -f "$pid_file" ]; then
        pid=$(cat "$pid_file")
        if is_agent_pid "$pid"; then pids="$pid"; fi
    fi
    # Older installers could leave overwritten (deleted) executables running.
    if [ -d /proc ]; then
        expected=$(readlink -f "$komari_agent_path" 2>/dev/null || echo "$komari_agent_path")
        for entry in /proc/[0-9]*/exe; do
            executable=$(readlink "$entry" 2>/dev/null) || continue
            if [ "$executable" = "$expected" ] || [ "$executable" = "$expected (deleted)" ]; then
                pid=${entry%/exe}
                pid=${pid##*/}
                case " $pids " in *" $pid "*) ;; *) pids="$pids $pid" ;; esac
            fi
        done
    fi
    for pid in $pids; do
        if is_agent_pid "$pid"; then
            log_info "Stopping background agent (PID: $pid)..."
            kill "$pid" 2>/dev/null || return 1
            for attempt in 1 2 3; do
                is_agent_pid "$pid" || break
                sleep 1
            done
            if is_agent_pid "$pid"; then kill -KILL "$pid" 2>/dev/null || return 1; fi
        fi
    done
    rm -f "$pid_file"
}

show_installation_status() {
    local user_unit="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/${service_name}.service"
    if [ "$EUID" -ne 0 ] && [ -f "$user_unit" ] && command -v systemctl >/dev/null 2>&1; then
        systemctl --user status --no-pager "$service_name.service"
    elif [ "$EUID" -eq 0 ] && [ -f "/etc/systemd/system/$service_name.service" ] && command -v systemctl >/dev/null 2>&1; then
        systemctl status --no-pager "$service_name.service"
    elif [ "$EUID" -eq 0 ] && [ -f "/etc/init.d/$service_name" ]; then
        "/etc/init.d/$service_name" status
    elif [ "$EUID" -eq 0 ] && [ -f "/etc/init/$service_name.conf" ] && command -v initctl >/dev/null 2>&1; then
        initctl status "$service_name"
    elif command -v supervisorctl >/dev/null 2>&1 && { [ -f "/etc/supervisor/conf.d/$service_name.conf" ] || [ -f "/etc/supervisord.d/$service_name.ini" ]; }; then
        supervisorctl status "$service_name"
    elif [ "$os_name" = darwin ] && command -v launchctl >/dev/null 2>&1 && { [ -f "$HOME/Library/LaunchAgents/com.komari.$service_name.plist" ] || [ -f "/Library/LaunchDaemons/com.komari.$service_name.plist" ]; }; then
        launchctl list "com.komari.$service_name"
    elif [ -f "$pid_file" ] && is_agent_pid "$(cat "$pid_file")"; then
        log_success "$service_name is running (PID: $(cat "$pid_file"))"
    elif [ -f "$komari_agent_path" ]; then
        log_info "$service_name is installed but not running"
        return 3
    else
        log_info "$service_name is not installed in $target_dir"
        return 3
    fi
}

if [ "$install_action" = status ]; then
    show_installation_status
    exit $?
fi

# User services are the preferred service type for a non-root Linux installation.
# Without a systemd user session we fall back to background (nohup) mode instead.
if [ "$EUID" -ne 0 ] && [ "$os_name" = "linux" ]; then
    if command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1; then
        user_service=true
    else
        log_warning "No running systemd user session; will fall back to background (nohup) mode"
    fi
fi

if [ "$install_action" != del ]; then
echo -e "${WHITE}===========================================${NC}"
echo -e "${WHITE}    Komari Agent Installation Script     ${NC}"
echo -e "${WHITE}===========================================${NC}"
echo ""
log_config "Installation configuration:"
log_config "  Service name: ${GREEN}$service_name${NC}"
log_config "  Service user: ${GREEN}$service_user${NC}"
log_config "  Install directory: ${GREEN}$target_dir${NC}"
log_config "  GitHub proxy: ${GREEN}${github_proxy:-"(direct)"}${NC}"
log_config "  DNS64/NAT64: ${GREEN}${install_dns64:-"(disabled)"}${NC} (nat64.net; system DNS unchanged)"
log_config "  Binary arguments: ${GREEN}$komari_args${NC}"
if [ -n "$install_version" ]; then
    log_config "  Specified agent version: ${GREEN}$install_version${NC}"
else
    log_config "  Agent version: ${GREEN}v1.5.0${NC}"
fi
echo ""
fi

# Function to uninstall the previous installation
uninstall_previous() {
    log_step "Checking for previous installation..."
    
    # Stop and disable service if it exists
    if [ "$user_service" = true ]; then
        if systemctl --user list-unit-files | grep -Fq "${service_name}.service"; then
            log_info "Stopping and disabling existing systemd user service..."
            systemctl --user stop "${service_name}.service" || true
            systemctl --user disable "${service_name}.service" || true
            rm -f "${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/${service_name}.service"
            systemctl --user daemon-reload
        fi
    elif [ "$EUID" -eq 0 ] && command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files | grep -Fq "${service_name}.service"; then
        log_info "Stopping and disabling existing systemd service..."
        systemctl stop ${service_name}.service
        systemctl disable ${service_name}.service
        rm -f "/etc/systemd/system/${service_name}.service"
        systemctl daemon-reload
    elif [ "$EUID" -eq 0 ] && command -v rc-service >/dev/null 2>&1 && [ -f "/etc/init.d/${service_name}" ]; then
        log_info "Stopping and disabling existing OpenRC service..."
        rc-service ${service_name} stop
        rc-update del ${service_name} default
        rm -f "/etc/init.d/${service_name}"
    elif [ "$EUID" -eq 0 ] && command -v uci >/dev/null 2>&1 && [ -f "/etc/init.d/${service_name}" ]; then
        log_info "Stopping and disabling existing procd service..."
        /etc/init.d/${service_name} stop
        /etc/init.d/${service_name} disable
        rm -f "/etc/init.d/${service_name}"
    elif [ "$EUID" -eq 0 ] && command -v initctl >/dev/null 2>&1 && [ -f "/etc/init/${service_name}.conf" ]; then
        log_info "Stopping and removing existing upstart service..."
        initctl stop ${service_name}
        rm -f "/etc/init/${service_name}.conf"
    elif [ "$os_name" = "darwin" ] && command -v launchctl >/dev/null 2>&1; then
        # macOS launchd service - check both system and user locations
        system_plist="/Library/LaunchDaemons/com.komari.${service_name}.plist"
        user_plist="$HOME/Library/LaunchAgents/com.komari.${service_name}.plist"
        
        if [ -f "$system_plist" ]; then
            log_info "Stopping and removing existing system launchd service..."
            launchctl bootout system "$system_plist" 2>/dev/null || true
            rm -f "$system_plist"
        fi
        
        if [ -f "$user_plist" ]; then
            log_info "Stopping and removing existing user launchd service..."
            launchctl bootout gui/$(id -u) "$user_plist" 2>/dev/null || true
            rm -f "$user_plist"
        fi
    fi

    if [ "$EUID" -eq 0 ] && command -v supervisorctl >/dev/null 2>&1; then
        supervisorctl stop ${service_name} >/dev/null 2>&1 || true
        supervisorctl remove ${service_name} >/dev/null 2>&1 || true
        rm -f /etc/supervisor/conf.d/${service_name}.conf 2>/dev/null || true
        rm -f /etc/supervisord.d/${service_name}.ini 2>/dev/null || true
    fi
    

    stop_background_agent || return 1
    # Also remove an inactive user unit when no user bus is currently available.
    if [ "$EUID" -ne 0 ]; then
        rm -f "${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/${service_name}.service"
    fi
    # Remove old binary if it exists
    if [ -f "$komari_agent_path" ]; then
        log_info "Removing old binary..."
        rm -f "$komari_agent_path"
    fi
}

if [ "$install_action" = del ]; then
    uninstall_previous || exit 1
    rm -f "$target_dir/agent.sh" "$target_dir/$service_name.sh" "$nohup_log" "$target_dir/$service_name.pid"
    rmdir "$target_dir" 2>/dev/null || true
    log_success "$service_name uninstalled (unrelated files and saved data preserved)"
    exit 0
fi
if [ "$install_action" = rep ]; then
    log_info "Replacement requested; existing agent is preserved until the new binary is verified."
fi

# The old installation is stopped only after a new binary is downloaded.

install_dependencies() {
    log_step "Checking and installing dependencies..."

    # We need at least one download tool: curl or wget
    local has_curl=false
    local has_wget=false
    command -v curl >/dev/null 2>&1 && has_curl=true
    command -v wget >/dev/null 2>&1 && has_wget=true

    if [ "$has_curl" = false ] && [ "$has_wget" = false ]; then
        if [ "$EUID" -ne 0 ]; then
            log_error "No download tool found (curl or wget) and cannot install dependencies without root privileges."
            log_info "Install curl or wget with your system package manager, then run this script again."
            exit 1
        fi
        # Try installing curl first (smaller, more common)
        if command -v apt >/dev/null 2>&1; then
            log_info "Using apt to install curl..."
            apt update && apt install -y curl
        elif command -v yum >/dev/null 2>&1; then
            log_info "Using yum to install curl..."
            yum install -y curl
        elif command -v apk >/dev/null 2>&1; then
            log_info "Using apk to install curl..."
            apk add curl
        elif command -v brew >/dev/null 2>&1; then
            log_info "Using Homebrew to install curl..."
            brew install curl
        else
            # No package manager - try wget as last resort
            if command -v wget >/dev/null 2>&1; then
                log_info "Using wget (already available)"
            else
                log_error "No download tool found (curl or wget) and no package manager available"
                exit 1
            fi
        fi
    fi

    # Check that at least one download tool is now available
    if command -v curl >/dev/null 2>&1; then
        log_success "Download tool: curl"
    elif command -v wget >/dev/null 2>&1; then
        log_success "Download tool: wget"
    else
        log_error "Neither curl nor wget is available"
        exit 1
    fi
}

 
# Install dependencies
install_dependencies

 

# Architecture detection with platform-specific support
arch=$(uname -m)
case $arch in
    x86_64|amd64)
        arch="amd64"
        ;;
    aarch64|arm64)
        arch="arm64"
        ;;
    loongarch64|loong64)
        arch="loong64"
        ;;
    i386|i686)
        # x86 (32-bit) support
        case $os_name in
            freebsd|linux|windows)
                arch="386"
                ;;
            *)
                log_error "32-bit x86 architecture not supported on $os_name"
                exit 1
                ;;
        esac
        ;;
    armv7*|armv6*)
        # ARM 32-bit support
        case $os_name in
            freebsd|linux)
                arch="arm"
                ;;
            *)
                log_error "32-bit ARM architecture not supported on $os_name"
                exit 1
                ;;
        esac
        ;;
    *)
        log_error "Unsupported architecture: $arch on $os_name"
        exit 1
        ;;
esac
log_info "Detected OS: ${GREEN}$os_name${NC}, Architecture: ${GREEN}$arch${NC}"

# Keep the default binary aligned with this installer and the v1.5.0 panel.
# Snapshot remains an explicit opt-in channel.
file_name="komari-agent-${os_name}-${arch}"
log_step "Creating installation directory: ${GREEN}$target_dir${NC}"
mkdir -p "$target_dir"
if [ "$EUID" -eq 0 ] && [ "$service_user" != "root" ]; then
    chown "$service_user" "$target_dir"
fi
komari_download_tmp=$(mktemp "$target_dir/.agent-download.XXXXXX") || exit 1
dns64_helper=""
trap 'rm -f "$komari_download_tmp"; [ -z "$dns64_helper" ] || rm -f "$dns64_helper"' EXIT

# Use the same proxy and DNS64 fallback for release discovery and binaries.
download_file() {
    local url="$1" output="$2" helper_url
    if [ -n "$github_proxy" ]; then
        url="${github_proxy%/}/$url"
    fi
    if command -v curl >/dev/null 2>&1 && curl -fL --connect-timeout 10 --max-time 120 -o "$output" "$url"; then
        return 0
    elif command -v wget >/dev/null 2>&1 && wget --timeout=30 --tries=2 -qO "$output" "$url"; then
        return 0
    fi
    if [ -n "$install_dns64" ]; then
        log_info "Direct download failed; trying DNS64/NAT64 with TLS verification."
        if command -v python3 >/dev/null 2>&1; then
            if [ -z "$dns64_helper" ]; then
                dns64_helper=$(mktemp "$target_dir/.dns64-helper.XXXXXX") || return 1
                helper_url="https://raw.githubusercontent.com/zv201413/komari-agent_new/main/nat64-download.py"
                if [ -n "$github_proxy" ]; then
                    helper_url="${github_proxy%/}/$helper_url"
                fi
                if ! { command -v curl >/dev/null 2>&1 && curl -fsSL --connect-timeout 10 --max-time 30 "$helper_url" -o "$dns64_helper"; } &&
                   ! { command -v wget >/dev/null 2>&1 && wget --timeout=15 --tries=2 -qO "$dns64_helper" "$helper_url"; }; then
                    return 1
                fi
            fi
            python3 "$dns64_helper" --dns "$install_dns64" --url "$url" --output "$output" && return 0
        else
            log_warning "DNS64 download fallback requires Python 3.8+; install python3 or upload the binary manually."
        fi
    fi
    return 1
}

version_to_install="${install_version:-v1.5.0}"
if [ "$version_to_install" = snapshot ]; then
    log_info "Resolving the latest Snapshot from the GitHub release feed..."
    if ! download_file "https://github.com/zv201413/komari-agent_new/releases.atom" "$komari_download_tmp"; then
        log_error "Cannot resolve latest Snapshot; retry or specify --install-version Snapshot-YYMMDDHHMM. Previous installation preserved."
        exit 1
    fi
    # Match only release links, never titles or release-note contents.
    version_to_install=$(sed -n 's@^[[:space:]]*<link .*href="https://github.com/zv201413/komari-agent_new/releases/tag/\(Snapshot-[0-9]\{10\}\)".*@\1@p' "$komari_download_tmp" | LC_ALL=C sort -r | head -n 1)
    if [ -z "$version_to_install" ]; then
        log_error "No published Snapshot found; specify --install-version explicitly. Previous installation preserved."
        exit 1
    fi
fi
log_info "Installing agent version: ${GREEN}$version_to_install${NC}"
if [ "$version_to_install" = latest ]; then
    download_path="latest/download"
else
    download_path="download/${version_to_install}"
fi
download_url="https://github.com/zv201413/komari-agent_new/releases/${download_path}/${file_name}"
log_step "Downloading $file_name..."
log_info "URL: ${CYAN}$download_url${NC}"
# Do not mistake the release feed or a partial response for a downloaded binary.
: > "$komari_download_tmp"
if ! download_file "$download_url" "$komari_download_tmp" || [ ! -s "$komari_download_tmp" ]; then
    log_error "Download failed; the previous installation has been preserved."
    exit 1
fi
chmod +x "$komari_download_tmp" || exit 1
agent_help=$("$komari_download_tmp" --help) || { log_error "Downloaded agent cannot execute; previous installation preserved."; exit 1; }
for required_flag in --fallback-dns --cgroup-cpu; do
    case " $komari_args " in
        *" $required_flag "*|*" $required_flag="*)
            if ! printf '%s\n' "$agent_help" | grep -Fq -- "$required_flag"; then
                log_error "Version $version_to_install does not support $required_flag; use --install-version v1.5.0 or snapshot. Previous installation preserved."
                exit 1
            fi
            ;;
    esac
done
uninstall_previous || exit 1
mv "$komari_download_tmp" "$komari_agent_path" || exit 1

# Set executable permissions
chmod +x "$komari_agent_path"
if [ "$EUID" -eq 0 ] && [ "$service_user" != "root" ]; then
    chown "$service_user" "$komari_agent_path"
fi
log_success "Komari-agent installed to ${GREEN}$komari_agent_path${NC}"

# Detect init system and configure service
log_step "Configuring system service..."

# Create a background (nohup) service when no init system is available.
# Writes PID to pid_file and starts the agent with nohup in the background.
# Also creates a helper script for management (start/stop/status/restart).
install_background_service() {
    local launcher="${target_dir}/${service_name}.sh"
    local manager="${target_dir}/agent.sh"

    mkdir -p "$target_dir"

    # Create launcher script that wraps the binary with nohup
    cat > "$launcher" << LAUNCHER
#!/bin/sh
PID_FILE="${pid_file}"
AGENT_BIN="${komari_agent_path}"
ARGS="${komari_args}"
LOG="${nohup_log}"

case "\$1" in
    start)
        echo "Starting ${service_name}..."
        nohup "\$AGENT_BIN" \$ARGS >> "\$LOG" 2>&1 &
        echo \$! > "\$PID_FILE"
        echo "Started (PID: \$(cat "\$PID_FILE"))"
        ;;
    stop)
        if [ -f "\$PID_FILE" ]; then
            PID=\$(cat "\$PID_FILE")
            echo "Stopping ${service_name} (PID: \$PID)..."
            kill "\$PID" 2>/dev/null
            rm -f "\$PID_FILE"
            echo "Stopped"
        else
            echo "PID file not found. Trying pkill..."
            pkill -f "\$AGENT_BIN" 2>/dev/null || killall "\$(basename "\$AGENT_BIN")" 2>/dev/null || echo "Not running"
        fi
        ;;
    status)
        if [ -f "\$PID_FILE" ] && kill -0 \$(cat "\$PID_FILE") 2>/dev/null; then
            echo "${service_name} is running (PID: \$(cat "\$PID_FILE"))"
        else
            echo "${service_name} is not running"
        fi
        ;;
    restart)
        \$0 stop
        sleep 1
        \$0 start
        ;;
    logs)
        tail -f "\$LOG"
        ;;
    *)
        echo "Usage: \$0 {start|stop|status|restart|logs}"
        ;;
esac
LAUNCHER
    chmod +x "$launcher"

    # Also create a symlink-friendly manager in target_dir
    cat > "$manager" << MANAGER
#!/bin/sh
exec ${launcher} "\$@"
MANAGER
    chmod +x "$manager"

    # Start the service
    "$launcher" start
    return $?
}

# Function to detect actual init system
detect_init_system() {
    # Check if running on NixOS (special case)
    if [ -f /etc/NIXOS ]; then
        echo "nixos"
        return
    fi
    
    # Alpine Linux MUST be checked first
    # Alpine always uses OpenRC, even in containers where PID 1 might be different
    if [ -f /etc/alpine-release ]; then
        if command -v rc-service >/dev/null 2>&1 || [ -f /sbin/openrc-run ]; then
            echo "openrc"
            return
        fi
    fi
    
    # Get PID 1 process for other detection (/proc/1/comm preferred, fallback to ps)
    local pid1_process
    if [ -f /proc/1/comm ]; then
        pid1_process=$(cat /proc/1/comm | tr -d ' ')
    else
        pid1_process=$(ps -p 1 -o comm= 2>/dev/null | tr -d ' ')
    fi
    
    # If PID 1 is systemd, use systemd
    if [ "$pid1_process" = "systemd" ] || [ -d /run/systemd/system ]; then
        if command -v systemctl >/dev/null 2>&1; then
            # Additional verification that systemd is actually functioning
            if systemctl list-units >/dev/null 2>&1; then
                echo "systemd"
                return
            fi
        fi
    fi
    
    # Check for Gentoo OpenRC (PID 1 is openrc-init)
    if [ "$pid1_process" = "openrc-init" ]; then
        if command -v rc-service >/dev/null 2>&1; then
            echo "openrc"
            return
        fi
    fi
    
    # Check for other OpenRC systems (not Alpine, already handled)
    # Some systems use traditional init with OpenRC
    if [ "$pid1_process" = "init" ] && [ ! -f /etc/alpine-release ]; then
        # Check if OpenRC is actually managing services
        if [ -d /run/openrc ] && command -v rc-service >/dev/null 2>&1; then
            echo "openrc"
            return
        fi
        # Check for OpenRC files
        if [ -f /sbin/openrc ] && command -v rc-service >/dev/null 2>&1; then
            echo "openrc"
            return
        fi
    fi
    
    # Check for OpenWrt's procd
    if command -v uci >/dev/null 2>&1 && [ -f /etc/rc.common ]; then
        echo "procd"
        return
    fi
    
    # Check for macOS launchd
    if [ "$os_name" = "darwin" ] && command -v launchctl >/dev/null 2>&1; then
        echo "launchd"
        return
    fi
    
    # Fallback: if systemctl exists and appears functional, assume systemd
    if command -v systemctl >/dev/null 2>&1; then
        if systemctl list-units >/dev/null 2>&1; then
            echo "systemd"
            return
        fi
    fi
    
    # Last resort: check for OpenRC without other indicators
    if command -v rc-service >/dev/null 2>&1 && [ -d /etc/init.d ]; then
        echo "openrc"
        return
    fi

    # check for Upstart (CentOS 6)
    if command -v initctl >/dev/null 2>&1 && [ -d /etc/init ]; then
        echo "upstart"
        return
    fi
    
    echo "unknown"
}

init_system=$(detect_init_system)
if [ -n "$run_in_background" ]; then
    init_system="unknown"
    log_info "Background mode requested. Forcing nohup mode (init system: unknown)"
elif [ "$user_service" = true ]; then
    init_system="systemd-user"
    log_info "Detected init system: ${GREEN}$init_system${NC}"
elif [ "$EUID" -ne 0 ] && [ "$os_name" != "darwin" ]; then
    init_system="unknown"
    log_info "Running as non-root user without systemd user session. Forcing background mode (init system: unknown)"
else
    log_info "Detected init system: ${GREEN}$init_system${NC}"
fi

# Handle each init system
if [ "$init_system" = "nixos" ]; then
    log_warning "NixOS detected. System services must be configured declaratively."
    log_info "Please add the following to your NixOS configuration:"
    echo ""
    echo -e "${CYAN}systemd.services.${service_name} = {${NC}"
    echo -e "${CYAN}  description = \"Komari Agent Service\";${NC}"
    echo -e "${CYAN}  after = [ \"network.target\" ];${NC}"
    echo -e "${CYAN}  wantedBy = [ \"multi-user.target\" ];${NC}"
    echo -e "${CYAN}  serviceConfig = {${NC}"
    echo -e "${CYAN}    Type = \"simple\";${NC}"
    echo -e "${CYAN}    ExecStart = \"${komari_agent_path} ${komari_args}\";${NC}"
    echo -e "${CYAN}    WorkingDirectory = \"${target_dir}\";${NC}"
    echo -e "${CYAN}    Restart = \"always\";${NC}"
    echo -e "${CYAN}    User = \"${service_user}\";${NC}"
    echo -e "${CYAN}  };${NC}"
    echo -e "${CYAN}};${NC}"
    echo ""
    log_info "Then run: sudo nixos-rebuild switch"
    log_warning "Service not started automatically on NixOS. Please rebuild your configuration."
elif [ "$init_system" = "openrc" ]; then
    # OpenRC service configuration
    log_info "Using OpenRC for service management"
    service_file="/etc/init.d/${service_name}"
    cat > "$service_file" << EOF
#!/sbin/openrc-run

name="Komari Agent Service"
description="Komari monitoring agent"
command="${komari_agent_path}"
command_args="${komari_args}"
command_user="${service_user}"
directory="${target_dir}"
pidfile="/run/${service_name}.pid"
retry="SIGTERM/30"
supervisor=supervise-daemon

depend() {
    need net
    after network
}
EOF

    # Set permissions and enable service
    chmod +x "$service_file"
    rc-update add ${service_name} default
    rc-service ${service_name} start
    log_success "OpenRC service configured and started"
elif [ "$init_system" = "systemd-user" ]; then
    log_info "Using systemd user service management"
    service_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
    service_file="${service_dir}/${service_name}.service"
    mkdir -p "$service_dir"
    cat > "$service_file" << EOF
[Unit]
Description=Komari Agent Service
After=network.target

[Service]
Type=simple
ExecStart=${komari_agent_path} ${komari_args}
WorkingDirectory=${target_dir}
Restart=always

[Install]
WantedBy=default.target
EOF
    systemctl --user daemon-reload
    systemctl --user enable --now "${service_name}.service"
    log_success "Systemd user service configured and started"
elif [ "$init_system" = "systemd" ]; then
    # Systemd service configuration
    log_info "Using systemd for service management"
    service_file="/etc/systemd/system/${service_name}.service"
    cat > "$service_file" << EOF
[Unit]
Description=Komari Agent Service
After=network.target

[Service]
Type=simple
ExecStart=${komari_agent_path} ${komari_args}
WorkingDirectory=${target_dir}
Restart=always
User=${service_user}

[Install]
WantedBy=multi-user.target
EOF

    # Reload systemd and start service
    systemctl daemon-reload
    systemctl enable ${service_name}.service
    systemctl start ${service_name}.service
    log_success "Systemd service configured and started"
elif [ "$init_system" = "procd" ]; then
    # procd service configuration (OpenWrt)
    log_info "Using procd for service management"
    service_file="/etc/init.d/${service_name}"
    cat > "$service_file" << EOF
#!/bin/sh /etc/rc.common

START=99
STOP=10

USE_PROCD=1

PROG="${komari_agent_path}"
ARGS="${komari_args}"

start_service() {
    procd_open_instance
    procd_set_param command \$PROG \$ARGS
    procd_set_param respawn
    procd_set_param stdout 1
    procd_set_param stderr 1
    procd_set_param user ${service_user}
    procd_close_instance
}

stop_service() {
    killall \$(basename \$PROG)
}

reload_service() {
    stop
    start
}
EOF

    # Set permissions and enable service
    chmod +x "$service_file"
    /etc/init.d/${service_name} enable
    /etc/init.d/${service_name} start
    log_success "procd service configured and started"
elif [ "$init_system" = "launchd" ]; then
    # macOS launchd service configuration
    log_info "Using launchd for service management"
    
    # Determine if this should be a system or user service based on installation directory
    if [[ "$target_dir" =~ ^/Users/.* ]] || [ "$EUID" -ne 0 ]; then
        # User-level service (LaunchAgent)
        plist_dir="$HOME/Library/LaunchAgents"
        plist_file="$plist_dir/com.komari.${service_name}.plist"
        log_info "Installing as user-level service (LaunchAgent)"
        mkdir -p "$plist_dir"
        service_user="$(whoami)"
        log_dir="$HOME/Library/Logs"
    else
        # System-level service (LaunchDaemon)
        plist_dir="/Library/LaunchDaemons"
        plist_file="$plist_dir/com.komari.${service_name}.plist"
        log_info "Installing as system-level service (LaunchDaemon)"
        log_dir="/var/log"
    fi
    
    # Create the launchd plist file
    cat > "$plist_file" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.komari.${service_name}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${komari_agent_path}</string>
EOF
    
    # Add program arguments if provided
    if [ -n "$komari_args" ]; then
        echo "$komari_args" | xargs -n1 printf "        <string>%s</string>\n" >> "$plist_file"
    fi
    
    cat >> "$plist_file" << EOF
    </array>
    <key>WorkingDirectory</key>
    <string>${target_dir}</string>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>UserName</key>
    <string>${service_user}</string>
    <key>StandardOutPath</key>
    <string>${log_dir}/${service_name}.log</string>
    <key>StandardErrorPath</key>
    <string>${log_dir}/${service_name}.log</string>
</dict>
</plist>
EOF
    
    # Load and start the service
    if [[ "$target_dir" =~ ^/Users/.* ]] || [ "$EUID" -ne 0 ]; then
        # User-level service
        if launchctl bootstrap gui/$(id -u) "$plist_file"; then
            log_success "User-level launchd service configured and started"
        else
            log_error "Failed to load user-level launchd service"
            exit 1
        fi
    else
        # System-level service
        if launchctl bootstrap system "$plist_file"; then
            log_success "System-level launchd service configured and started"
        else
            log_error "Failed to load system-level launchd service"
            exit 1
        fi
    fi
elif [ "$init_system" = "upstart" ]; then
    # Upstart service configuration
    log_info "Using upstart for service management"
    service_file="/etc/init/${service_name}.conf"
    cat > "$service_file" << EOF
# KOMARI Agent
description "Komari Agent Service"

chdir ${target_dir}
start on filesystem or runlevel [2345]
stop on runlevel [!2345]

respawn
respawn limit 10 5
umask 022

console none

setuid ${service_user}

pre-start script
    test -x ${komari_agent_path} || { stop; exit 0; }
end script

# Start
script
    exec ${komari_agent_path} ${komari_args}
end script
EOF
    # enable Upstart unit
    initctl reload-configuration
    initctl start ${service_name}
    log_success "Upstart service configured and started"
else
    # Unknown/no init system → background (nohup) fallback
    # This handles Docker containers, PaaS platforms, and other
    # restricted environments where systemd/openrc are unavailable.
    log_warning "No supported init system detected ($init_system)."

    if command -v supervisorctl >/dev/null 2>&1; then
        conf_path="/etc/supervisor/conf.d/${service_name}.conf"
        conf_dir=$(dirname "$conf_path")
        if [ ! -d "$conf_dir" ] && [ -d "/etc/supervisord.d" ]; then
            conf_path="/etc/supervisord.d/${service_name}.ini"
        fi

        cat > "$conf_path" << SUPERVISOR_EOF
[program:${service_name}]
command=${komari_agent_path} ${komari_args}
directory=${target_dir}
autostart=true
autorestart=true
user=root
stdout_logfile=${target_dir}/agent.log
stderr_logfile=${target_dir}/agent.log
SUPERVISOR_EOF

        if supervisorctl reread && supervisorctl update; then
            supervisorctl start ${service_name}
            log_success "Supervisord service configured and started"
            echo ""
            echo -e "${WHITE}===========================================${NC}"
            log_success "Komari-agent installation completed! (supervisord mode)"
            log_config "Service: ${GREEN}$service_name${NC}"
            log_config "Arguments: ${GREEN}$komari_args${NC}"
            echo -e "${WHITE}===========================================${NC}"
            exit 0
        else
            log_warning "supervisorctl available but reread/update failed, falling back to nohup"
            rm -f "$conf_path"
        fi
    fi

    log_info "Falling back to background process (nohup) mode."

    # If nohup is available, use it; otherwise run directly with &
    if ! install_background_service; then
        log_error "Failed to start background service"
        exit 1
    fi
    log_success "Background service started (PID: $(cat "$pid_file" 2>/dev/null || echo "unknown"))"
fi

echo ""
echo -e "${WHITE}===========================================${NC}"
if [ -f /etc/NIXOS ]; then
    log_success "Komari-agent binary installed!"
    log_warning "NixOS requires declarative service configuration."
    log_info "Please add the service configuration to your NixOS config and rebuild."
elif [ "$init_system" = "unknown" ] || [ -n "$run_in_background" ]; then
    log_success "Komari-agent installation completed! (background mode)"
    echo ""
    log_info "Management commands:"
    log_info "  Start:   ${GREEN}${target_dir}/agent.sh start${NC}"
    log_info "  Stop:    ${GREEN}${target_dir}/agent.sh stop${NC}"
    log_info "  Status:  ${GREEN}${target_dir}/agent.sh status${NC}"
    log_info "  Logs:    ${GREEN}${target_dir}/agent.sh logs${NC}"
    echo ""
    log_info "Or use the launcher directly:"
    log_info "  ${GREEN}${target_dir}/${service_name}.sh {start|stop|status|restart|logs}${NC}"
else
    log_success "Komari-agent installation completed!"
fi
log_config "Service: ${GREEN}$service_name${NC}"
log_config "Arguments: ${GREEN}$komari_args${NC}"
echo -e "${WHITE}===========================================${NC}"
