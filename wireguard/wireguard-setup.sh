#!/usr/bin/env bash
# ==============================================================================
# wireguard-setup.sh
# Unified interactive installer, configurator, backup & cleanup tool for
# self-hosted WireGuard VPN (Server via wg-easy Docker Compose + Cross-Platform Client)
#
# Supports:
#   - Self-Hosted WireGuard VPN Server (wg-easy v15 via Docker Compose + Web UI)
#     * Unattended admin init (INIT_ENABLED=true) & auto-cleanup of INIT_PASSWORD
#     * Optional Caddy reverse proxy with automatic HTTPS for the Web UI
#     * GHCR pull recovery (docker logout ghcr.io on stale credential errors)
#   - WireGuard Client Setup (Linux, macOS, Windows Git Bash & WSL)
#     * Installs wireguard-tools / WireGuard for Windows
#     * Imports .conf file or pasted config, brings tunnel up & enables auto-start
#   - Encrypted / Plaintext Backup Export & Restore
#   - Full Cleanup / Uninstall (Server & Client)
# ==============================================================================

set -euo pipefail

SCRIPT_VERSION="1.0.0"

# ------------------------------------------------------------------------------
# Colors & Logging
# ------------------------------------------------------------------------------
if [ -t 1 ]; then
    C_RESET='\033[0m'
    C_BOLD='\033[1m'
    C_DIM='\033[2m'
    C_RED='\033[0;31m'
    C_GREEN='\033[0;32m'
    C_YELLOW='\033[0;33m'
    C_BLUE='\033[0;34m'
    C_CYAN='\033[0;36m'
else
    C_RESET='' C_BOLD='' C_DIM='' C_RED='' C_GREEN='' C_YELLOW='' C_BLUE='' C_CYAN=''
fi

info()    { printf "${C_BLUE}[INFO]${C_RESET} %s\n" "$*"; }
success() { printf "${C_GREEN}[OK]${C_RESET}   %s\n" "$*"; }
warn()    { printf "${C_YELLOW}[WARN]${C_RESET} %s\n" "$*" >&2; }
err()     { printf "${C_RED}[ERR]${C_RESET}  %s\n" "$*" >&2; }
die()     { err "$*"; exit 1; }

section() {
    printf "\n${C_BOLD}${C_CYAN}==> %s${C_RESET}\n" "$*"
    printf "${C_DIM}%s${C_RESET}\n" "------------------------------------------------------------"
}

# ------------------------------------------------------------------------------
# Global State
# ------------------------------------------------------------------------------
HOST_OS=""          # linux | macos | windows
HOST_ENV=""         # linux-native | macos | windows-gitbash | windows-wsl
HOST_ARCH=""        # x86_64 | aarch64
TARGET_PLATFORM=""  # linux | macos | windows
LINUX_DISTRO=""     # debian | fedora | opensuse | arch | unknown
SUDO_CMD=""
DOCKER_COMPOSE_CMD=""

# Session metadata for backup export
SESSION_MODE=""        # server | client
BK_INSTALL_DIR=""
BK_WG_HOST=""
BK_WG_PORT="51820"
BK_UI_PORT="51821"
BK_ADMIN_USER=""
BK_ADMIN_PASS=""
BK_USE_CADDY="no"
BK_DOMAIN=""
BK_COMPOSE_FILE=""
BK_CADDY_FILE=""
BK_DATA_DIR=""
BK_TUNNEL_NAME=""
BK_CLIENT_CONF_FILE=""

TEMP_FILES=""

cleanup() {
    if [ -n "$TEMP_FILES" ]; then
        local f
        for f in $TEMP_FILES; do
            rm -rf "$f" 2>/dev/null || true
        done
    fi
}
trap cleanup EXIT

make_temp_file() {
    local f
    f="$(mktemp "${TMPDIR:-/tmp}/wireguard-setup.XXXXXX")"
    TEMP_FILES="${TEMP_FILES} ${f}"
    printf '%s' "$f"
}

# ------------------------------------------------------------------------------
# Portable Helpers (Bash 3.2+ Compatible)
# ------------------------------------------------------------------------------
to_lower() {
    printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

trim() {
    printf '%s' "$1" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}

strip_cr() {
    printf '%s' "$1" | tr -d '\r'
}

b64_encode_file() {
    base64 < "$1" | tr -d '\r\n'
}

b64_decode_str() {
    local s="$1"
    local mod=$(( ${#s} % 4 ))
    if [ "$mod" -eq 2 ]; then
        s="${s}=="
    elif [ "$mod" -eq 3 ]; then
        s="${s}="
    elif [ "$mod" -eq 1 ]; then
        return 1
    fi
    printf '%s' "$s" | base64 -d 2>/dev/null || printf '%s' "$s" | base64 -D 2>/dev/null
}

prompt_default() {
    local __var="$1"
    local __msg="$2"
    local __def="${3:-}"
    local __ans=""
    if [ -n "$__def" ]; then
        printf "%s [%s]: " "$__msg" "$__def" >&2
    else
        printf "%s: " "$__msg" >&2
    fi
    IFS= read -r __ans
    __ans="$(trim "$__ans")"
    if [ -z "$__ans" ]; then
        __ans="$__def"
    fi
    printf -v "$__var" '%s' "$__ans"
}

prompt_yes_no() {
    local msg="$1"
    local def="${2:-y}"
    local hint ans
    if [ "$(to_lower "$def")" = "y" ]; then
        hint="Y/n"
    else
        hint="y/N"
    fi
    while true; do
        printf "%s [%s]: " "$msg" "$hint" >&2
        IFS= read -r ans
        ans="$(to_lower "$(trim "$ans")")"
        if [ -z "$ans" ]; then
            ans="$(to_lower "$def")"
        fi
        case "$ans" in
            y|yes) return 0 ;;
            n|no)  return 1 ;;
            *)     warn "Please answer y or n." ;;
        esac
    done
}

prompt_secret() {
    local __var="$1"
    local __msg="$2"
    local __ans=""
    printf "%s: " "$__msg" >&2
    if [ -t 0 ]; then
        stty -echo 2>/dev/null || true
        IFS= read -r __ans
        stty echo 2>/dev/null || true
        printf "\n" >&2
    else
        IFS= read -r __ans
    fi
    printf -v "$__var" '%s' "$__ans"
}

generate_password() {
    local len="${1:-20}"
    local pw=""
    if command -v openssl >/dev/null 2>&1; then
        pw="$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9@#%^&*_-' | head -c "$len")"
    elif [ -r /dev/urandom ]; then
        pw="$(LC_ALL=C tr -dc 'A-Za-z0-9@#%^&*_-' < /dev/urandom | head -c "$len" || true)"
    fi
    if [ "${#pw}" -lt 12 ]; then
        pw="Wg$(date +%s)$$A9xZ"
    fi
    printf '%s' "$pw"
}

init_sudo() {
    if [ "$(id -u 2>/dev/null || echo 1)" -eq 0 ]; then
        SUDO_CMD=""
    elif command -v sudo >/dev/null 2>&1; then
        SUDO_CMD="sudo"
    else
        SUDO_CMD=""
    fi
}

run_priv() {
    if [ -n "$SUDO_CMD" ]; then
        "$SUDO_CMD" "$@"
    else
        "$@"
    fi
}

# ------------------------------------------------------------------------------
# Platform & Windows Interop Helpers
# ------------------------------------------------------------------------------
detect_platform() {
    local uname_s uname_m
    uname_s="$(uname -s 2>/dev/null || echo Unknown)"
    uname_m="$(uname -m 2>/dev/null || echo x86_64)"

    case "$uname_m" in
        x86_64|amd64|AMD64) HOST_ARCH="x86_64" ;;
        aarch64|arm64|ARM64) HOST_ARCH="aarch64" ;;
        *) HOST_ARCH="$uname_m" ;;
    esac

    case "$uname_s" in
        Darwin)
            HOST_OS="macos"
            HOST_ENV="macos"
            TARGET_PLATFORM="macos"
            ;;
        MINGW*|MSYS*|CYGWIN*)
            HOST_OS="windows"
            HOST_ENV="windows-gitbash"
            TARGET_PLATFORM="windows"
            ;;
        Linux)
            if [ -n "${WSL_DISTRO_NAME:-}" ] || grep -qiE 'microsoft|wsl' /proc/version 2>/dev/null; then
                HOST_OS="linux"
                HOST_ENV="windows-wsl"
                TARGET_PLATFORM="windows"
            else
                HOST_OS="linux"
                HOST_ENV="linux-native"
                TARGET_PLATFORM="linux"
            fi
            detect_linux_distro
            ;;
        *)
            die "Unsupported OS: $uname_s"
            ;;
    esac

    init_sudo
}

detect_linux_distro() {
    LINUX_DISTRO="unknown"
    if [ -r /etc/os-release ]; then
        # shellcheck disable=SC1091
        . /etc/os-release
        local id_all
        id_all="$(to_lower "${ID:-} ${ID_LIKE:-}")"
        case "$id_all" in
            *debian*|*ubuntu*|*mint*|*pop*|*raspbian*) LINUX_DISTRO="debian" ;;
            *fedora*|*rhel*|*centos*|*rocky*|*alma*)   LINUX_DISTRO="fedora" ;;
            *suse*|*opensuse*)                         LINUX_DISTRO="opensuse" ;;
            *arch*|*manjaro*|*endeavouros*)            LINUX_DISTRO="arch" ;;
        esac
    fi
}

find_powershell() {
    if command -v powershell.exe >/dev/null 2>&1; then
        printf 'powershell.exe'
    elif [ -x "/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe" ]; then
        printf '/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe'
    elif [ -x "/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe" ]; then
        printf '/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe'
    else
        return 1
    fi
}

run_ps() {
    local ps_bin
    ps_bin="$(find_powershell)" || die "powershell.exe not found. Ensure Windows PowerShell is accessible."
    MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL="*" "$ps_bin" -NoProfile -ExecutionPolicy Bypass -Command "$1"
}

to_win_path() {
    local p="$1"
    if [ "$HOST_ENV" = "windows-wsl" ] && command -v wslpath >/dev/null 2>&1; then
        wslpath -w "$p"
    elif command -v cygpath >/dev/null 2>&1; then
        cygpath -w "$p"
    else
        printf '%s' "$p"
    fi
}

to_unix_path() {
    local p
    p="$(strip_cr "$1")"
    if [ "$HOST_ENV" = "windows-wsl" ] && command -v wslpath >/dev/null 2>&1; then
        wslpath -u "$p"
    elif command -v cygpath >/dev/null 2>&1; then
        cygpath -u "$p"
    else
        printf '%s' "$p"
    fi
}

win_is_admin() {
    local out
    out="$(run_ps "([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)" 2>/dev/null || echo False)"
    out="$(to_lower "$(trim "$(strip_cr "$out")")")"
    [ "$out" = "true" ]
}

win_run_elevated() {
    local win_exe="$1"
    local args="$2"
    local esc_exe esc_args
    esc_exe="$(printf '%s' "$win_exe" | sed "s/'/''/g")"
    esc_args="$(printf '%s' "$args" | sed "s/'/''/g")"
    if win_is_admin; then
        run_ps "& '${esc_exe}' ${args}"
    else
        info "Requesting Windows Administrator privileges (UAC prompt may appear)..."
        run_ps "Start-Process -FilePath '${esc_exe}' -ArgumentList '${esc_args}' -Verb RunAs -Wait"
    fi
}

win_get_env_path() {
    local var_name="$1"
    local raw
    raw="$(run_ps "[Environment]::GetEnvironmentVariable('${var_name}')" 2>/dev/null || true)"
    raw="$(trim "$(strip_cr "$raw")")"
    if [ -z "$raw" ] && [ "$var_name" = "APPDATA" ]; then
        raw="$(run_ps "[Environment]::GetFolderPath('ApplicationData')" 2>/dev/null || true)"
        raw="$(trim "$(strip_cr "$raw")")"
    elif [ -z "$raw" ] && [ "$var_name" = "ProgramFiles" ]; then
        raw="$(run_ps "[Environment]::GetFolderPath('ProgramFiles')" 2>/dev/null || true)"
        raw="$(trim "$(strip_cr "$raw")")"
    fi
    printf '%s' "$raw"
}

detect_public_ip() {
    local ip=""
    if command -v curl >/dev/null 2>&1; then
        ip="$(curl -fsSL --max-time 4 https://api.ipify.org 2>/dev/null || curl -fsSL --max-time 4 https://ifconfig.me 2>/dev/null || true)"
    elif command -v wget >/dev/null 2>&1; then
        ip="$(wget -qO- --timeout=4 https://api.ipify.org 2>/dev/null || true)"
    fi
    printf '%s' "$(trim "$ip")"
}

http_get_code() {
    local url="$1"
    if command -v curl >/dev/null 2>&1; then
        curl -s -o /dev/null -w "%{http_code}" --max-time 3 "$url" 2>/dev/null || echo "000"
    else
        echo "000"
    fi
}

# ------------------------------------------------------------------------------
# Docker & Firewall Helpers
# ------------------------------------------------------------------------------
check_docker_compose() {
    if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
        DOCKER_COMPOSE_CMD="docker compose"
        return 0
    elif command -v docker-compose >/dev/null 2>&1; then
        DOCKER_COMPOSE_CMD="docker-compose"
        return 0
    fi
    return 1
}

ensure_docker() {
    if check_docker_compose; then
        success "Docker & Compose found ($DOCKER_COMPOSE_CMD)."
        return 0
    fi

    if [ "$HOST_ENV" != "linux-native" ]; then
        die "Docker / Docker Compose not found. Please install Docker Desktop first."
    fi

    warn "Docker and/or Docker Compose v2 is not installed."
    if ! prompt_yes_no "Install Docker Engine & Compose plugin automatically using get.docker.com?" "y"; then
        die "Docker is required for wg-easy server deployment."
    fi

    if command -v curl >/dev/null 2>&1; then
        curl -fsSL https://get.docker.com | run_priv sh
    elif command -v wget >/dev/null 2>&1; then
        wget -qO- https://get.docker.com | run_priv sh
    else
        die "Neither curl nor wget is available to install Docker."
    fi

    if command -v systemctl >/dev/null 2>&1; then
        run_priv systemctl enable --now docker
    fi

    if [ "$(id -u)" -ne 0 ] && command -v usermod >/dev/null 2>&1; then
        run_priv usermod -aG docker "$USER" || true
    fi

    check_docker_compose || die "Docker installation finished, but 'docker compose' is still unavailable."
    success "Docker & Compose installed."
}

run_docker_compose() {
    if docker info >/dev/null 2>&1; then
        $DOCKER_COMPOSE_CMD "$@"
    else
        run_priv $DOCKER_COMPOSE_CMD "$@"
    fi
}

configure_wg_firewall() {
    local wg_port="$1"
    local ui_port="$2"
    local use_caddy="$3"
    local expose_ui="$4"

    [ "$HOST_ENV" = "linux-native" ] || return 0

    if command -v ufw >/dev/null 2>&1; then
        local ufw_status
        ufw_status="$(run_priv ufw status 2>/dev/null | head -n 1 || true)"
        info "UFW detected ($ufw_status)."
        if prompt_yes_no "Open WireGuard ports in UFW?" "y"; then
            run_priv ufw allow "${wg_port}/udp" comment "WireGuard VPN"
            if [ "$use_caddy" = "yes" ]; then
                run_priv ufw allow 80/tcp comment "WireGuard Caddy HTTP"
                run_priv ufw allow 443/tcp comment "WireGuard Caddy HTTPS"
            elif [ "$expose_ui" = "yes" ]; then
                run_priv ufw allow "${ui_port}/tcp" comment "wg-easy Web UI"
            fi
            success "UFW rules added."
        fi
    elif command -v firewall-cmd >/dev/null 2>&1 && run_priv firewall-cmd --state >/dev/null 2>&1; then
        info "firewalld is active."
        if prompt_yes_no "Open WireGuard ports in firewalld?" "y"; then
            run_priv firewall-cmd --permanent --add-port="${wg_port}/udp"
            if [ "$use_caddy" = "yes" ]; then
                run_priv firewall-cmd --permanent --add-port="80/tcp"
                run_priv firewall-cmd --permanent --add-port="443/tcp"
            elif [ "$expose_ui" = "yes" ]; then
                run_priv firewall-cmd --permanent --add-port="${ui_port}/tcp"
            fi
            run_priv firewall-cmd --reload
            success "firewalld rules added."
        fi
    else
        info "No active UFW/firewalld detected. Remember to open ${wg_port}/udp in your cloud security group!"
    fi
}

# ------------------------------------------------------------------------------
# Mode 1: Self-Hosted WireGuard Server (wg-easy v15 Docker Compose)
# ------------------------------------------------------------------------------
setup_server() {
    section "WireGuard Self-Hosted VPN Server (wg-easy / Docker Compose)"

    if [ "$HOST_OS" != "linux" ]; then
        warn "Running on $HOST_OS. Self-hosted VPN servers normally run on a Linux VPS."
        prompt_yes_no "Continue with Docker Compose setup anyway?" "n" || return 0
    fi

    ensure_docker

    local default_dir="$HOME/wireguard"
    if [ "$HOST_ENV" = "linux-native" ] && { [ "$(id -u)" -eq 0 ] || [ -n "$SUDO_CMD" ]; }; then
        default_dir="/opt/wireguard"
    fi

    local install_dir wg_host wg_port="51820" ui_port="51821"
    local admin_user="admin" admin_pass="" auto_init="yes"
    local use_caddy="no" domain="" expose_ui="yes" enable_ipv6="yes"

    prompt_default install_dir "WireGuard stack directory" "$default_dir"

    local auto_ip
    auto_ip="$(detect_public_ip)"
    prompt_default wg_host "Public domain or IPv4 address for VPN clients" "${auto_ip:-vpn.example.com}"
    prompt_default wg_port "WireGuard UDP port" "51820"
    prompt_default ui_port "wg-easy Web Admin UI TCP port" "51821"

    if prompt_yes_no "Pre-initialize admin account automatically (unattended setup)?" "y"; then
        auto_init="yes"
        prompt_default admin_user "Web UI admin username" "admin"
        echo ""
        echo "Web UI admin password:"
        echo "  1) Auto-generate a strong random password (Recommended)"
        echo "  2) Enter a custom password"
        local pw_choice
        prompt_default pw_choice "Choose [1-2]" "1"
        if [ "$pw_choice" = "2" ]; then
            local p1 p2
            while true; do
                prompt_secret p1 "Enter Web UI password"
                prompt_secret p2 "Confirm Web UI password"
                if [ -z "$p1" ]; then
                    warn "Password cannot be empty."
                elif [ "$p1" = "$p2" ]; then
                    admin_pass="$p1"
                    break
                else
                    warn "Passwords did not match."
                fi
            done
        else
            admin_pass="$(generate_password 20)"
            success "Generated Web UI password: ${admin_pass}"
        fi
    else
        auto_init="no"
    fi

    if [ "$HOST_ENV" = "linux-native" ] && prompt_yes_no "Add a Caddy reverse proxy with automatic HTTPS for the Web UI (requires a domain)?" "n"; then
        prompt_default domain "Domain name for Web UI (e.g. wg.example.com)" "$wg_host"
        if [ -n "$domain" ]; then
            use_caddy="yes"
            expose_ui="no"
        fi
    fi

    if ! prompt_yes_no "Enable IPv6 inside the Docker wg network?" "y"; then
        enable_ipv6="no"
    fi

    local data_dir="${install_dir}/data"
    local caddy_data_dir="${install_dir}/caddy-data"
    local caddy_cfg_dir="${install_dir}/caddy-config"
    local compose_file="${install_dir}/docker-compose.yml"
    local caddy_file="${install_dir}/Caddyfile"

    mkdir -p "$data_dir" 2>/dev/null || run_priv mkdir -p "$data_dir"
    if [ "$use_caddy" = "yes" ]; then
        mkdir -p "$caddy_data_dir" "$caddy_cfg_dir" 2>/dev/null || run_priv mkdir -p "$caddy_data_dir" "$caddy_cfg_dir"
    fi

    local write_compose
    write_compose() {
        local include_init="$1"
        local tmp_compose
        tmp_compose="$(make_temp_file)"

        cat > "$tmp_compose" <<EOF
services:
  wg-easy:
    image: ghcr.io/wg-easy/wg-easy:15
    container_name: wg-easy
    restart: unless-stopped
    environment:
      - PORT=${ui_port}
      - HOST=0.0.0.0
      - INSECURE=$([ "$use_caddy" = "yes" ] && printf 'false' || printf 'true')
EOF
        if [ "$include_init" = "yes" ]; then
            cat >> "$tmp_compose" <<EOF
      - INIT_ENABLED=true
      - INIT_USERNAME=${admin_user}
      - INIT_PASSWORD=${admin_pass}
      - INIT_HOST=${wg_host}
      - INIT_PORT=${wg_port}
EOF
        fi

        cat >> "$tmp_compose" <<EOF
    volumes:
      - ./data:/etc/wireguard
      - /lib/modules:/lib/modules:ro
    ports:
      - "${wg_port}:51820/udp"
EOF
        if [ "$use_caddy" = "no" ]; then
            printf "      - \"%s:%s/tcp\"\n" "$ui_port" "$ui_port" >> "$tmp_compose"
        else
            printf "    expose:\n      - \"%s\"\n" "$ui_port" >> "$tmp_compose"
        fi

        cat >> "$tmp_compose" <<EOF
    cap_add:
      - NET_ADMIN
      - SYS_MODULE
    sysctls:
      - net.ipv4.ip_forward=1
      - net.ipv4.conf.all.src_valid_mark=1
EOF
        if [ "$enable_ipv6" = "yes" ]; then
            cat >> "$tmp_compose" <<EOF
      - net.ipv6.conf.all.disable_ipv6=0
      - net.ipv6.conf.all.forwarding=1
      - net.ipv6.conf.default.forwarding=1
    networks:
      wg:
        ipv4_address: 10.42.42.42
        ipv6_address: fdcc:ad94:bacf:61a3::2a
EOF
        else
            cat >> "$tmp_compose" <<EOF
    networks:
      wg:
        ipv4_address: 10.42.42.42
EOF
        fi

        if [ "$use_caddy" = "yes" ]; then
            cat >> "$tmp_compose" <<EOF

  wg-caddy:
    image: caddy:2-alpine
    container_name: wg-caddy
    restart: unless-stopped
    ports:
      - "80:80"
      - "443:443"
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - ./caddy-data:/data
      - ./caddy-config:/config
    depends_on:
      - wg-easy
    networks:
      - wg
EOF
        fi

        if [ "$enable_ipv6" = "yes" ]; then
            cat >> "$tmp_compose" <<EOF

networks:
  wg:
    driver: bridge
    enable_ipv6: true
    ipam:
      driver: default
      config:
        - subnet: 10.42.42.0/24
        - subnet: fdcc:ad94:bacf:61a3::/64
EOF
        else
            cat >> "$tmp_compose" <<EOF

networks:
  wg:
    driver: bridge
    ipam:
      driver: default
      config:
        - subnet: 10.42.42.0/24
EOF
        fi

        cp "$tmp_compose" "$compose_file" 2>/dev/null || run_priv cp "$tmp_compose" "$compose_file"
    }

    write_compose "$auto_init"
    success "Created $compose_file"

    if [ "$use_caddy" = "yes" ]; then
        local tmp_caddy
        tmp_caddy="$(make_temp_file)"
        cat > "$tmp_caddy" <<EOF
${domain} {
    reverse_proxy wg-easy:${ui_port}
}
EOF
        cp "$tmp_caddy" "$caddy_file" 2>/dev/null || run_priv cp "$tmp_caddy" "$caddy_file"
        success "Created $caddy_file"
    fi

    configure_wg_firewall "$wg_port" "$ui_port" "$use_caddy" "$expose_ui"

    info "Pulling wg-easy image..."
    if ! (cd "$install_dir" && run_docker_compose pull); then
        warn "Image pull failed (if GHCR returned 'denied: denied', stale ~/.docker/config.json creds may be cached)."
        if prompt_yes_no "Run 'docker logout ghcr.io' and retry pulling?" "y"; then
            docker logout ghcr.io 2>/dev/null || run_priv docker logout ghcr.io 2>/dev/null || true
            (cd "$install_dir" && run_docker_compose pull)
        else
            die "Failed to pull Docker images."
        fi
    fi

    info "Starting WireGuard server..."
    (
        cd "$install_dir"
        run_docker_compose up -d
    )

    if command -v curl >/dev/null 2>&1; then
        info "Waiting for wg-easy Web UI to initialize..."
        local waited=0 code="000"
        while [ "$waited" -lt 35 ]; do
            code="$(http_get_code "http://localhost:${ui_port}")"
            if [ "$code" != "000" ]; then
                break
            fi
            sleep 2
            waited=$((waited + 2))
        done
    fi

    # Security best practice: strip plaintext INIT_PASSWORD from docker-compose.yml after first init
    if [ "$auto_init" = "yes" ]; then
        sleep 3
        info "Removing temporary INIT_* credentials from docker-compose.yml..."
        write_compose "no"
        (
            cd "$install_dir"
            run_docker_compose up -d
        )
        success "Cleaned INIT_PASSWORD from docker-compose.yml."
    fi

    SESSION_MODE="server"
    BK_INSTALL_DIR="$install_dir"
    BK_WG_HOST="$wg_host"
    BK_WG_PORT="$wg_port"
    BK_UI_PORT="$ui_port"
    BK_ADMIN_USER="$admin_user"
    BK_ADMIN_PASS="$admin_pass"
    BK_USE_CADDY="$use_caddy"
    BK_DOMAIN="$domain"
    BK_COMPOSE_FILE="$compose_file"
    BK_CADDY_FILE="$([ "$use_caddy" = "yes" ] && printf '%s' "$caddy_file" || printf '')"
    BK_DATA_DIR="$data_dir"

    section "WireGuard Server Setup Complete"
    printf "  ${C_BOLD}Install Dir:${C_RESET}   %s\n" "$install_dir"
    printf "  ${C_BOLD}VPN Endpoint:${C_RESET}  %s:%s (UDP)\n" "$wg_host" "$wg_port"
    if [ "$use_caddy" = "yes" ]; then
        printf "  ${C_BOLD}Web UI URL:${C_RESET}    https://%s\n" "$domain"
    else
        printf "  ${C_BOLD}Web UI URL:${C_RESET}    http://%s:%s\n" "$wg_host" "$ui_port"
        printf "  ${C_YELLOW}Security Note:${C_RESET} Web UI is over HTTP. Consider restricting port %s to your IP or enabling Caddy HTTPS.\n" "$ui_port"
    fi
    if [ "$auto_init" = "yes" ]; then
        printf "  ${C_BOLD}Admin User:${C_RESET}    %s\n" "$admin_user"
        printf "  ${C_BOLD}Admin Pass:${C_RESET}    %s\n" "$admin_pass"
    fi
    echo ""
    info "Open the Web UI to create client configs (.conf / QR code), then use Option 2 on any device to connect."

    if prompt_yes_no "Export a backup file (docker-compose.yml, credentials, and /etc/wireguard data)?" "y"; then
        export_backup
    fi
}

# ------------------------------------------------------------------------------
# Mode 2: Cross-Platform WireGuard Client Setup
# ------------------------------------------------------------------------------
get_wg_conf_dir() {
    case "$TARGET_PLATFORM" in
        linux)
            printf '/etc/wireguard'
            ;;
        macos)
            if [ -d "/opt/homebrew/etc/wireguard" ] || [ "$HOST_ARCH" = "aarch64" ]; then
                printf '/opt/homebrew/etc/wireguard'
            else
                printf '/usr/local/etc/wireguard'
            fi
            ;;
        windows)
            local pf
            pf="$(win_get_env_path "ProgramFiles")"
            printf '%s\\WireGuard\\Data\\Configurations' "$pf"
            ;;
    esac
}

find_windows_wg_exe() {
    local pf pf86 unix_p cand
    pf="$(win_get_env_path "ProgramFiles")"
    pf86="$(win_get_env_path "ProgramFiles(x86)")"
    for cand in "${pf}\\WireGuard\\wireguard.exe" "${pf86}\\WireGuard\\wireguard.exe"; do
        unix_p="$(to_unix_path "$cand")"
        if [ -n "$unix_p" ] && [ -f "$unix_p" ]; then
            printf '%s' "$cand"
            return 0
        fi
    done
}

install_wg_client_tools() {
    case "$TARGET_PLATFORM" in
        linux)
            if command -v wg-quick >/dev/null 2>&1; then
                success "wireguard-tools already installed."
                return 0
            fi
            info "Installing wireguard-tools..."
            case "$LINUX_DISTRO" in
                debian)
                    run_priv apt-get update
                    run_priv apt-get install -y wireguard wireguard-tools resolvconf || run_priv apt-get install -y wireguard wireguard-tools openresolv
                    ;;
                fedora)
                    run_priv dnf install -y wireguard-tools
                    ;;
                opensuse)
                    run_priv zypper --non-interactive install wireguard-tools
                    ;;
                arch)
                    run_priv pacman -Sy --noconfirm wireguard-tools openresolv
                    ;;
                *)
                    die "Unsupported Linux distro (${LINUX_DISTRO}). Install wireguard-tools manually."
                    ;;
            esac
            success "wireguard-tools installed."
            ;;
        macos)
            if command -v wg-quick >/dev/null 2>&1; then
                success "wireguard-tools already installed."
                return 0
            fi
            command -v brew >/dev/null 2>&1 || die "Homebrew is required to install wireguard-tools on macOS (or install WireGuard from the Mac App Store)."
            info "Installing wireguard-tools via Homebrew..."
            brew install wireguard-tools
            success "wireguard-tools installed."
            ;;
        windows)
            local existing
            existing="$(find_windows_wg_exe || true)"
            if [ -n "$existing" ]; then
                success "WireGuard for Windows already installed at: $existing"
                return 0
            fi
            if run_ps "Get-Command winget -ErrorAction SilentlyContinue | Out-Null; if (\$?) { exit 0 } else { exit 1 }" >/dev/null 2>&1; then
                info "Installing WireGuard.WireGuard via winget..."
                run_ps "winget install --id WireGuard.WireGuard -e --accept-package-agreements --accept-source-agreements --silent"
                sleep 2
                success "WireGuard for Windows installed."
            else
                die "winget not found. Download WireGuard from https://www.wireguard.com/install/."
            fi
            ;;
    esac
}

setup_client() {
    section "WireGuard VPN Client Setup (${TARGET_PLATFORM} / ${HOST_ARCH})"

    install_wg_client_tools

    local tunnel_name="wg0"
    prompt_default tunnel_name "Tunnel name (alphanumeric, e.g. wg0 or homevpn)" "wg0"
    tunnel_name="$(printf '%s' "$tunnel_name" | tr -cd 'A-Za-z0-9_-')"
    [ -n "$tunnel_name" ] || tunnel_name="wg0"

    echo ""
    echo "How would you like to provide the WireGuard client config?"
    echo "  1) Path to an existing .conf file (downloaded from wg-easy Web UI)"
    echo "  2) Paste the .conf contents directly in terminal"
    echo "  3) Only install WireGuard tools (configure tunnel later)"
    local src_choice
    prompt_default src_choice "Choose [1-3]" "1"

    local tmp_conf
    tmp_conf="$(make_temp_file)"

    case "$src_choice" in
        1)
            local src_path
            prompt_default src_path "Path to .conf file" ""
            [ -f "$src_path" ] || die "File not found: $src_path"
            cp "$src_path" "$tmp_conf"
            ;;
        2)
            info "Paste your WireGuard .conf contents below. End with a single line containing 'EOF':"
            : > "$tmp_conf"
            local line
            while IFS= read -r line; do
                [ "$(trim "$(strip_cr "$line")")" = "EOF" ] && break
                printf '%s\n' "$line" >> "$tmp_conf"
            done
            ;;
        3)
            success "WireGuard client tools installed."
            return 0
            ;;
        *)
            die "Invalid choice."
            ;;
    esac

    grep -q '\[Interface\]' "$tmp_conf" || die "Invalid WireGuard config (missing [Interface] section)."

    case "$TARGET_PLATFORM" in
        linux|macos)
            local conf_dir conf_file
            conf_dir="$(get_wg_conf_dir)"
            conf_file="${conf_dir}/${tunnel_name}.conf"
            run_priv mkdir -p "$conf_dir"
            run_priv cp "$tmp_conf" "$conf_file"
            run_priv chmod 600 "$conf_file"
            success "Saved tunnel config to $conf_file (chmod 600)"

            if prompt_yes_no "Bring tunnel '${tunnel_name}' up now?" "y"; then
                run_priv wg-quick down "$tunnel_name" >/dev/null 2>&1 || true
                run_priv wg-quick up "$tunnel_name"
                success "Tunnel '${tunnel_name}' is UP."
                run_priv wg show "$tunnel_name" || true
            fi

            if [ "$TARGET_PLATFORM" = "linux" ] && command -v systemctl >/dev/null 2>&1; then
                if prompt_yes_no "Enable automatic tunnel startup on boot (wg-quick@${tunnel_name})?" "n"; then
                    run_priv systemctl enable "wg-quick@${tunnel_name}"
                    success "Enabled wg-quick@${tunnel_name}.service"
                fi
            fi

            BK_CLIENT_CONF_FILE="$conf_file"
            ;;
        windows)
            local wg_exe win_temp unix_temp conf_unix conf_win
            wg_exe="$(find_windows_wg_exe || true)"
            [ -n "$wg_exe" ] || die "wireguard.exe not found after installation."

            win_temp="$(win_get_env_path "TEMP")"
            unix_temp="$(to_unix_path "$win_temp")"
            conf_unix="${unix_temp}/${tunnel_name}.conf"
            conf_win="${win_temp}\\${tunnel_name}.conf"
            cp "$tmp_conf" "$conf_unix"

            if prompt_yes_no "Install & start Windows tunnel service '${tunnel_name}'?" "y"; then
                win_run_elevated "$wg_exe" "/uninstalltunnelservice ${tunnel_name}" >/dev/null 2>&1 || true
                win_run_elevated "$wg_exe" "/installtunnelservice \"${conf_win}\""
                success "Windows tunnel service 'WireGuardTunnel\$${tunnel_name}' installed & started."
            fi

            BK_CLIENT_CONF_FILE="$conf_unix"
            ;;
    esac

    SESSION_MODE="client"
    BK_TUNNEL_NAME="$tunnel_name"

    if prompt_yes_no "Export a backup of this client tunnel config?" "y"; then
        export_backup
    fi
}

# ------------------------------------------------------------------------------
# Backup Export & Restore
# ------------------------------------------------------------------------------
export_backup() {
    section "Export WireGuard Backup"

    local host_label ts default_name out_path
    host_label="$(hostname 2>/dev/null | tr -cd 'A-Za-z0-9_.-' || echo 'node')"
    ts="$(date +%Y%m%d-%H%M%S)"
    default_name="./wireguard-backup-${SESSION_MODE:-config}-${host_label}-${ts}.backup"

    prompt_default out_path "Backup file path" "$default_name"
    mkdir -p "$(dirname "$out_path")"

    local tmp_bk compose_b64="" caddy_b64="" data_b64="" client_conf_b64=""
    tmp_bk="$(make_temp_file)"

    if [ -n "$BK_COMPOSE_FILE" ] && [ -f "$BK_COMPOSE_FILE" ]; then
        compose_b64="$(b64_encode_file "$BK_COMPOSE_FILE")"
    fi
    if [ -n "$BK_CADDY_FILE" ] && [ -f "$BK_CADDY_FILE" ]; then
        caddy_b64="$(b64_encode_file "$BK_CADDY_FILE")"
    fi
    if [ -n "$BK_DATA_DIR" ] && [ -d "$BK_DATA_DIR" ] && command -v tar >/dev/null 2>&1; then
        if prompt_yes_no "Include WireGuard server data directory (/etc/wireguard keys & peers) in backup?" "y"; then
            local tmp_tar
            tmp_tar="$(make_temp_file)"
            (
                cd "$(dirname "$BK_DATA_DIR")"
                tar -czf "$tmp_tar" "$(basename "$BK_DATA_DIR")" 2>/dev/null \
                    || run_priv tar -czf "$tmp_tar" "$(basename "$BK_DATA_DIR")"
            )
            data_b64="$(b64_encode_file "$tmp_tar")"
        fi
    fi
    if [ -n "$BK_CLIENT_CONF_FILE" ] && { [ -f "$BK_CLIENT_CONF_FILE" ] || run_priv test -f "$BK_CLIENT_CONF_FILE" 2>/dev/null; }; then
        local tmp_c
        tmp_c="$(make_temp_file)"
        cat "$BK_CLIENT_CONF_FILE" > "$tmp_c" 2>/dev/null || run_priv cat "$BK_CLIENT_CONF_FILE" > "$tmp_c"
        client_conf_b64="$(b64_encode_file "$tmp_c")"
    fi

    cat > "$tmp_bk" <<EOF
# WireGuard Setup Backup File
# Generated: $(date -u +"%Y-%m-%dT%H:%M:%SZ")
# WARNING: Store this file securely! It contains VPN private keys and/or admin passwords.
BACKUP_VERSION=1
MODE=${SESSION_MODE}
PLATFORM=${TARGET_PLATFORM}
HOSTNAME=${host_label}
INSTALL_DIR=${BK_INSTALL_DIR}
WG_HOST=${BK_WG_HOST}
WG_PORT=${BK_WG_PORT}
UI_PORT=${BK_UI_PORT}
ADMIN_USER=${BK_ADMIN_USER}
ADMIN_PASS=${BK_ADMIN_PASS}
USE_CADDY=${BK_USE_CADDY}
DOMAIN=${BK_DOMAIN}
TUNNEL_NAME=${BK_TUNNEL_NAME}
DOCKER_COMPOSE_B64=${compose_b64}
CADDYFILE_B64=${caddy_b64}
DATA_TAR_GZ_B64=${data_b64}
CLIENT_CONF_B64=${client_conf_b64}
EOF

    if command -v openssl >/dev/null 2>&1 && prompt_yes_no "Encrypt backup file with AES-256 passphrase (recommended)?" "y"; then
        local enc_path="${out_path}"
        case "$enc_path" in
            *.enc) ;;
            *) enc_path="${enc_path}.enc" ;;
        esac
        local pass1 pass2
        while true; do
            prompt_secret pass1 "Enter encryption passphrase"
            prompt_secret pass2 "Confirm encryption passphrase"
            if [ -z "$pass1" ]; then
                warn "Passphrase cannot be empty."
            elif [ "$pass1" = "$pass2" ]; then
                break
            else
                warn "Passphrases do not match."
            fi
        done

        local pass_file
        pass_file="$(make_temp_file)"
        chmod 600 "$pass_file"
        printf '%s' "$pass1" > "$pass_file"

        openssl enc -aes-256-cbc -pbkdf2 -iter 100000 -salt -in "$tmp_bk" -out "$enc_path" -pass "file:${pass_file}"
        chmod 600 "$enc_path" 2>/dev/null || true
        success "Encrypted backup saved to: $enc_path"
    else
        cp "$tmp_bk" "$out_path"
        chmod 600 "$out_path" 2>/dev/null || true
        success "Plaintext backup saved to: $out_path (permissions 600)"
        warn "Keep this file in a secure password manager or encrypted drive."
    fi
}

parse_backup_kv() {
    local file="$1"
    local key="$2"
    awk -v k="$key" '
    $0 ~ "^" k "=" {
        sub(/^[^=]*=/, "")
        print
        exit
    }' "$file"
}

export_existing_setup() {
    section "Export Existing WireGuard Setup"
    echo "What do you want to export?"
    echo "  1) WireGuard Docker Server (wg-easy)"
    echo "  2) WireGuard Client tunnel (.conf)"
    local choice
    prompt_default choice "Choose [1-2]" "1"

    if [ "$choice" = "1" ]; then
        local default_dir="$HOME/wireguard"
        [ "$HOST_ENV" = "linux-native" ] && [ -d "/opt/wireguard" ] && default_dir="/opt/wireguard"
        local wg_dir
        prompt_default wg_dir "WireGuard server directory" "$default_dir"
        [ -d "$wg_dir" ] || die "Directory not found: $wg_dir"
        SESSION_MODE="server"
        BK_INSTALL_DIR="$wg_dir"
        BK_COMPOSE_FILE="${wg_dir}/docker-compose.yml"
        [ -f "${wg_dir}/Caddyfile" ] && BK_CADDY_FILE="${wg_dir}/Caddyfile" || BK_CADDY_FILE=""
        BK_DATA_DIR="${wg_dir}/data"
        prompt_default BK_ADMIN_USER "Web UI admin username (optional)" ""
        [ -n "$BK_ADMIN_USER" ] && prompt_secret BK_ADMIN_PASS "Web UI admin password (optional)"
        export_backup
    else
        local tname conf_path
        prompt_default tname "Tunnel name" "wg0"
        conf_path="$(get_wg_conf_dir)/${tname}.conf"
        prompt_default conf_path "Path to .conf file" "$conf_path"
        SESSION_MODE="client"
        BK_TUNNEL_NAME="$tname"
        BK_CLIENT_CONF_FILE="$conf_path"
        export_backup
    fi
}

import_backup() {
    section "Restore WireGuard from Backup"

    local bk_path
    prompt_default bk_path "Path to backup file (.backup or .backup.enc)" ""
    [ -f "$bk_path" ] || die "Backup file not found: $bk_path"

    local plain_bk
    plain_bk="$(make_temp_file)"

    if head -c 8 "$bk_path" 2>/dev/null | grep -q '^Salted__'; then
        command -v openssl >/dev/null 2>&1 || die "openssl is required to decrypt this backup."
        local pass pass_file
        prompt_secret pass "Enter decryption passphrase"
        pass_file="$(make_temp_file)"
        chmod 600 "$pass_file"
        printf '%s' "$pass" > "$pass_file"
        openssl enc -d -aes-256-cbc -pbkdf2 -iter 100000 -in "$bk_path" -out "$plain_bk" -pass "file:${pass_file}" \
            || die "Decryption failed (wrong passphrase?)."
        success "Backup decrypted."
    else
        cp "$bk_path" "$plain_bk"
    fi

    local mode install_dir compose_b64 caddy_b64 data_b64 client_b64 tunnel_name admin_u admin_p
    mode="$(parse_backup_kv "$plain_bk" "MODE")"
    install_dir="$(parse_backup_kv "$plain_bk" "INSTALL_DIR")"
    compose_b64="$(parse_backup_kv "$plain_bk" "DOCKER_COMPOSE_B64")"
    caddy_b64="$(parse_backup_kv "$plain_bk" "CADDYFILE_B64")"
    data_b64="$(parse_backup_kv "$plain_bk" "DATA_TAR_GZ_B64")"
    client_b64="$(parse_backup_kv "$plain_bk" "CLIENT_CONF_B64")"
    tunnel_name="$(parse_backup_kv "$plain_bk" "TUNNEL_NAME")"
    admin_u="$(parse_backup_kv "$plain_bk" "ADMIN_USER")"
    admin_p="$(parse_backup_kv "$plain_bk" "ADMIN_PASS")"

    info "Backup mode: ${mode:-unknown}"
    [ -n "$admin_u" ] && info "Saved admin user: $admin_u"
    [ -n "$admin_p" ] && info "Saved admin pass: $admin_p"

    if [ "$mode" = "client" ] && [ -n "$client_b64" ]; then
        local out_conf
        out_conf="$(make_temp_file)"
        b64_decode_str "$client_b64" > "$out_conf"
        install_wg_client_tools
        local tname="${tunnel_name:-wg0}"
        prompt_default tname "Tunnel name to restore" "$tname"
        if [ "$TARGET_PLATFORM" = "windows" ]; then
            local wg_exe win_temp unix_temp cw cu
            wg_exe="$(find_windows_wg_exe || true)"
            win_temp="$(win_get_env_path "TEMP")"
            unix_temp="$(to_unix_path "$win_temp")"
            cu="${unix_temp}/${tname}.conf"
            cw="${win_temp}\\${tname}.conf"
            cp "$out_conf" "$cu"
            [ -n "$wg_exe" ] && win_run_elevated "$wg_exe" "/installtunnelservice \"${cw}\""
        else
            local cdir cf
            cdir="$(get_wg_conf_dir)"
            cf="${cdir}/${tname}.conf"
            run_priv mkdir -p "$cdir"
            run_priv cp "$out_conf" "$cf"
            run_priv chmod 600 "$cf"
            run_priv wg-quick up "$tname" || true
        fi
        success "Client tunnel '${tname}' restored."
        return 0
    fi

    ensure_docker
    local target_dir
    prompt_default target_dir "Target WireGuard server directory" "${install_dir:-/opt/wireguard}"
    mkdir -p "$target_dir" 2>/dev/null || run_priv mkdir -p "$target_dir"

    if [ -n "$compose_b64" ]; then
        local tmp_c
        tmp_c="$(make_temp_file)"
        b64_decode_str "$compose_b64" > "$tmp_c"
        cp "$tmp_c" "${target_dir}/docker-compose.yml" 2>/dev/null || run_priv cp "$tmp_c" "${target_dir}/docker-compose.yml"
    fi
    if [ -n "$caddy_b64" ]; then
        local tmp_cad
        tmp_cad="$(make_temp_file)"
        b64_decode_str "$caddy_b64" > "$tmp_cad"
        cp "$tmp_cad" "${target_dir}/Caddyfile" 2>/dev/null || run_priv cp "$tmp_cad" "${target_dir}/Caddyfile"
    fi
    if [ -n "$data_b64" ]; then
        local tmp_tar
        tmp_tar="$(make_temp_file)"
        b64_decode_str "$data_b64" > "$tmp_tar"
        tar -xzf "$tmp_tar" -C "$target_dir" 2>/dev/null || run_priv tar -xzf "$tmp_tar" -C "$target_dir"
        success "Restored WireGuard data directory."
    fi

    if [ -f "${target_dir}/docker-compose.yml" ]; then
        (
            cd "$target_dir"
            run_docker_compose up -d
        )
        success "WireGuard server restored and started at $target_dir."
    fi
}

# ------------------------------------------------------------------------------
# Cleanup / Uninstall (Server & Client)
# ------------------------------------------------------------------------------
remove_dir_safe() {
    local target="$1"
    if [ -z "$target" ] || [ "$target" = "/" ] || [ "$target" = "$HOME" ]; then
        warn "Refusing to remove unsafe path: ${target:-<empty>}"
        return 1
    fi
    if [ -e "$target" ]; then
        rm -rf "$target" 2>/dev/null || run_priv rm -rf "$target"
        success "Removed: $target"
    fi
}

cleanup_wg_firewall() {
    if [ "$HOST_ENV" = "linux-native" ]; then
        if command -v ufw >/dev/null 2>&1; then
            if prompt_yes_no "Remove WireGuard UFW firewall rules (51820/udp, 51821/tcp, 80/tcp, 443/tcp)?" "n"; then
                local rule
                for rule in 51820/udp 51821/tcp 80/tcp 443/tcp; do
                    run_priv ufw delete allow "$rule" >/dev/null 2>&1 || true
                done
                success "Removed WireGuard UFW rules."
            fi
        elif command -v firewall-cmd >/dev/null 2>&1 && run_priv firewall-cmd --state >/dev/null 2>&1; then
            if prompt_yes_no "Remove WireGuard firewalld rules?" "n"; then
                local rule
                for rule in 51820/udp 51821/tcp 80/tcp 443/tcp; do
                    run_priv firewall-cmd --permanent --remove-port="$rule" >/dev/null 2>&1 || true
                done
                run_priv firewall-cmd --reload >/dev/null 2>&1 || true
                success "Removed WireGuard firewalld rules."
            fi
        fi
    fi
}

cleanup_server() {
    section "Cleanup / Uninstall WireGuard Server (wg-easy)"

    local default_dir="$HOME/wireguard"
    [ "$HOST_ENV" = "linux-native" ] && [ -d "/opt/wireguard" ] && default_dir="/opt/wireguard"

    local wg_dir
    prompt_default wg_dir "WireGuard stack directory to remove" "$default_dir"
    if [ ! -d "$wg_dir" ]; then
        warn "Directory not found: $wg_dir"
        cleanup_wg_firewall
        return 0
    fi

    if [ -f "${wg_dir}/docker-compose.yml" ] && prompt_yes_no "Export a backup before deleting ${wg_dir}?" "y"; then
        SESSION_MODE="server"
        BK_INSTALL_DIR="$wg_dir"
        BK_COMPOSE_FILE="${wg_dir}/docker-compose.yml"
        [ -f "${wg_dir}/Caddyfile" ] && BK_CADDY_FILE="${wg_dir}/Caddyfile" || BK_CADDY_FILE=""
        BK_DATA_DIR="${wg_dir}/data"
        export_backup
    fi

    if ! prompt_yes_no "Stop containers and permanently delete ${wg_dir} (including all VPN keys & peer configs)?" "n"; then
        info "Server cleanup cancelled."
        return 0
    fi

    if [ -f "${wg_dir}/docker-compose.yml" ] && check_docker_compose; then
        if prompt_yes_no "Also remove wg-easy/Caddy Docker images?" "y"; then
            (
                cd "$wg_dir"
                run_docker_compose down --remove-orphans -v --rmi all
            ) || warn "docker compose down reported warnings."
        else
            (
                cd "$wg_dir"
                run_docker_compose down --remove-orphans -v
            ) || warn "docker compose down reported warnings."
        fi
    fi

    cleanup_wg_firewall
    remove_dir_safe "$wg_dir"
    success "WireGuard server cleanup complete."
}

cleanup_client() {
    section "Cleanup / Uninstall WireGuard Client (${TARGET_PLATFORM})"

    local tname
    prompt_default tname "Tunnel name to bring down & remove (or Enter to skip tunnel removal)" "wg0"

    if ! prompt_yes_no "Remove WireGuard tunnel '${tname}' and uninstall client tools on ${TARGET_PLATFORM}?" "n"; then
        info "Client cleanup cancelled."
        return 0
    fi

    case "$TARGET_PLATFORM" in
        linux)
            if [ -n "$tname" ]; then
                if command -v systemctl >/dev/null 2>&1; then
                    run_priv systemctl disable --now "wg-quick@${tname}" >/dev/null 2>&1 || true
                fi
                run_priv wg-quick down "$tname" >/dev/null 2>&1 || true
                run_priv rm -f "/etc/wireguard/${tname}.conf" || true
            fi
            if prompt_yes_no "Also uninstall wireguard-tools package and remove /etc/wireguard?" "n"; then
                if command -v dpkg >/dev/null 2>&1 && dpkg -s wireguard-tools >/dev/null 2>&1; then
                    run_priv apt-get purge -y wireguard wireguard-tools || true
                elif command -v dnf >/dev/null 2>&1 && rpm -q wireguard-tools >/dev/null 2>&1; then
                    run_priv dnf remove -y wireguard-tools || true
                elif command -v pacman >/dev/null 2>&1 && pacman -Qi wireguard-tools >/dev/null 2>&1; then
                    run_priv pacman -Rns --noconfirm wireguard-tools || true
                fi
                remove_dir_safe "/etc/wireguard"
            fi
            ;;
        macos)
            local cdir
            cdir="$(get_wg_conf_dir)"
            if [ -n "$tname" ]; then
                run_priv wg-quick down "$tname" >/dev/null 2>&1 || true
                run_priv rm -f "${cdir}/${tname}.conf" || true
            fi
            if command -v brew >/dev/null 2>&1 && brew list --formula wireguard-tools >/dev/null 2>&1; then
                if prompt_yes_no "Uninstall wireguard-tools via Homebrew?" "y"; then
                    brew uninstall wireguard-tools || true
                fi
            fi
            ;;
        windows)
            local wg_exe
            wg_exe="$(find_windows_wg_exe || true)"
            if [ -n "$tname" ] && [ -n "$wg_exe" ]; then
                win_run_elevated "$wg_exe" "/uninstalltunnelservice ${tname}" >/dev/null 2>&1 || true
            fi
            if prompt_yes_no "Uninstall WireGuard for Windows application too?" "y"; then
                run_ps "winget uninstall --id WireGuard.WireGuard -e --silent --accept-source-agreements" >/dev/null 2>&1 || true
            fi
            ;;
    esac
    success "WireGuard client cleanup complete."
}

cleanup_menu() {
    section "WireGuard Cleanup & Uninstall"
    echo "What would you like to uninstall and clean up?"
    echo "  1) Self-Hosted WireGuard Server (wg-easy containers, images, keys/data, firewall)"
    echo "  2) WireGuard Client (${TARGET_PLATFORM}: tunnel service, .conf, tools)"
    echo "  3) Both Server and Client"
    echo "  4) Cancel"
    echo ""
    local c_choice
    prompt_default c_choice "Choose [1-4]" "4"
    case "$c_choice" in
        1) cleanup_server ;;
        2) cleanup_client ;;
        3)
            cleanup_server
            cleanup_client
            ;;
        4) info "Cancelled." ;;
        *) warn "Invalid selection." ;;
    esac
}

# ------------------------------------------------------------------------------
# Main Menu & Entrypoint
# ------------------------------------------------------------------------------
show_help() {
    cat <<EOF
wireguard-setup.sh v${SCRIPT_VERSION}
Unified Cross-Platform WireGuard Self-Hosted VPN Server & Client Setup Script

Usage:
  ./wireguard-setup.sh [--help]

Supported Environments:
  - VPN Server (wg-easy): Linux VPS (Docker Compose + optional Caddy HTTPS)
  - VPN Client:           Linux, macOS, Windows (Git Bash / MSYS2 / WSL)
EOF
}

main() {
    case "${1:-}" in
        -h|--help)
            show_help
            exit 0
            ;;
        -v|--version)
            echo "wireguard-setup.sh v${SCRIPT_VERSION}"
            exit 0
            ;;
    esac

    detect_platform

    printf "${C_BOLD}${C_CYAN}"
    echo "============================================================"
    echo "         WireGuard All-in-One Setup & Backup Tool           "
    echo "============================================================"
    printf "${C_RESET}"
    printf "  Detected Environment: ${C_BOLD}%s${C_RESET} (%s / %s)\n\n" "$HOST_ENV" "$HOST_OS" "$HOST_ARCH"

    if [ "$HOST_ENV" = "windows-wsl" ]; then
        echo "WSL detected. Which environment are you targeting?"
        echo "  1) Windows Host (WireGuard for Windows / Docker Desktop)"
        echo "  2) Linux inside WSL"
        local wsl_target
        prompt_default wsl_target "Choose [1-2]" "1"
        if [ "$wsl_target" = "2" ]; then
            TARGET_PLATFORM="linux"
        else
            TARGET_PLATFORM="windows"
        fi
        echo ""
    fi

    echo "What would you like to do?"
    echo "  1) Deploy WireGuard VPN Server (wg-easy Docker Compose + Web UI)"
    echo "  2) Setup WireGuard VPN Client (${TARGET_PLATFORM})"
    echo "  3) Restore WireGuard from a Backup File"
    echo "  4) Export Backup of Existing WireGuard Setup"
    echo "  5) Cleanup / Uninstall WireGuard (Server or Client)"
    echo "  6) Exit"
    echo ""

    local action
    prompt_default action "Select an option [1-6]" "1"

    case "$action" in
        1) setup_server ;;
        2) setup_client ;;
        3) import_backup ;;
        4) export_existing_setup ;;
        5) cleanup_menu ;;
        6) exit 0 ;;
        *) die "Invalid selection: $action" ;;
    esac
}

if [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
    main "$@"
fi
