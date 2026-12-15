#!/usr/bin/env bash
# ==============================================================================
# termix-setup.sh
# Unified interactive installer, configurator, backup & cleanup tool for Termix
# (https://github.com/Termix-SSH/Termix)
#
# Supports:
#   - Self-hosted Termix Server via Docker Compose (Linux, macOS, Windows Git Bash & WSL)
#     * Image tags: latest, latest-full, latest-minimal
#     * Optional PostgreSQL database sidecar
#     * Optional external guacd (RDP/VNC/Telnet) sidecar
#     * Optional Caddy reverse proxy with automatic HTTPS
#   - Termix Desktop App installer (Linux, macOS, Windows)
#   - Termix CLI (@termix-ssh/cli) installer
#   - Encrypted / Plaintext Backup Export & Restore (Compose + /app/data)
#   - Full Cleanup / Uninstall (Server, Desktop App, CLI)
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
BK_INSTALL_DIR=""
BK_IMAGE_TAG="latest"
BK_PORT="8080"
BK_DB_DIALECT="sqlite"
BK_DB_PASS=""
BK_USE_GUACD="no"
BK_USE_CADDY="no"
BK_DOMAIN=""
BK_COMPOSE_FILE=""
BK_CADDY_FILE=""
BK_DATA_DIR=""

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
    f="$(mktemp "${TMPDIR:-/tmp}/termix-setup.XXXXXX")"
    TEMP_FILES="${TEMP_FILES} ${f}"
    printf '%s' "$f"
}

make_temp_dir() {
    local d
    d="$(mktemp -d "${TMPDIR:-/tmp}/termix-setup-dir.XXXXXX")"
    TEMP_FILES="${TEMP_FILES} ${d}"
    printf '%s' "$d"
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
    local len="${1:-24}"
    local pw=""
    if command -v openssl >/dev/null 2>&1; then
        pw="$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9_-' | head -c "$len")"
    elif [ -r /dev/urandom ]; then
        pw="$(LC_ALL=C tr -dc 'A-Za-z0-9_-' < /dev/urandom | head -c "$len" || true)"
    fi
    if [ "${#pw}" -lt 12 ]; then
        pw="Tx$(date +%s)$$A9xZ"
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

detect_lan_or_public_ip() {
    local ip=""
    if command -v curl >/dev/null 2>&1; then
        ip="$(curl -fsSL --max-time 3 https://api.ipify.org 2>/dev/null || true)"
    fi
    if [ -z "$ip" ] && [ "$TARGET_PLATFORM" = "linux" ] && command -v hostname >/dev/null 2>&1; then
        ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
    elif [ -z "$ip" ] && [ "$TARGET_PLATFORM" = "macos" ]; then
        ip="$(ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null || true)"
    fi
    printf '%s' "$(trim "$ip")"
}

# ------------------------------------------------------------------------------
# GitHub Release & HTTP Helpers
# ------------------------------------------------------------------------------
fetch_github_latest_json() {
    local repo="$1"
    local url="https://api.github.com/repos/${repo}/releases/latest"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL -H "Accept: application/vnd.github+json" "$url"
    elif command -v wget >/dev/null 2>&1; then
        wget -qO- --header="Accept: application/vnd.github+json" "$url"
    else
        die "Neither curl nor wget is available."
    fi
}

find_release_asset_url() {
    local release_json="$1"
    local pattern="$2"
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$release_json" "$pattern" <<'PY' 2>/dev/null || true
import json, re, sys
data = json.loads(sys.argv[1])
pat = re.compile(sys.argv[2], re.IGNORECASE)
for asset in data.get("assets", []):
    url = asset.get("browser_download_url", "")
    if pat.search(url):
        sys.stdout.write(url)
        break
PY
        return 0
    fi
    printf '%s' "$release_json" | grep -oE 'https://[^"]+' | grep -iE "$pattern" | head -n 1 || true
}

download_file() {
    local url="$1"
    local dest="$2"
    info "Downloading $(basename "$url")..."
    if command -v curl >/dev/null 2>&1; then
        curl -fL --progress-bar "$url" -o "$dest"
    elif command -v wget >/dev/null 2>&1; then
        wget -O "$dest" "$url"
    else
        die "Neither curl nor wget is available."
    fi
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
        die "Docker is required for Termix self-hosting."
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

configure_termix_firewall() {
    local port="$1"
    local use_caddy="$2"

    if [ "$TARGET_PLATFORM" = "windows" ]; then
        if [ "$use_caddy" = "no" ] && prompt_yes_no "Add Windows Firewall inbound rule for port ${port}/TCP?" "y"; then
            local fw_cmd="netsh advfirewall firewall add rule name=\"Termix (${port})\" dir=in action=allow protocol=TCP localport=${port}"
            win_run_elevated "cmd.exe" "/c ${fw_cmd}" >/dev/null 2>&1 || warn "Could not add Windows Firewall rule."
        fi
        return 0
    fi

    [ "$HOST_ENV" = "linux-native" ] || return 0

    if command -v ufw >/dev/null 2>&1; then
        local ufw_status
        ufw_status="$(run_priv ufw status 2>/dev/null | head -n 1 || true)"
        info "UFW detected ($ufw_status)."
        if prompt_yes_no "Open Termix ports in UFW?" "y"; then
            if [ "$use_caddy" = "yes" ]; then
                run_priv ufw allow 80/tcp comment "Termix Caddy HTTP"
                run_priv ufw allow 443/tcp comment "Termix Caddy HTTPS"
            else
                run_priv ufw allow "${port}/tcp" comment "Termix Web UI"
            fi
            success "UFW rules added."
        fi
    elif command -v firewall-cmd >/dev/null 2>&1 && run_priv firewall-cmd --state >/dev/null 2>&1; then
        info "firewalld is active."
        if prompt_yes_no "Open Termix ports in firewalld?" "y"; then
            if [ "$use_caddy" = "yes" ]; then
                run_priv firewall-cmd --permanent --add-port="80/tcp"
                run_priv firewall-cmd --permanent --add-port="443/tcp"
            else
                run_priv firewall-cmd --permanent --add-port="${port}/tcp"
            fi
            run_priv firewall-cmd --reload
            success "firewalld rules added."
        fi
    fi
}

# ------------------------------------------------------------------------------
# Mode 1: Termix Server Setup (Docker Compose)
# ------------------------------------------------------------------------------
setup_server() {
    section "Termix Self-Hosted Server Setup (Docker Compose / ${TARGET_PLATFORM})"

    ensure_docker

    local default_dir="$HOME/termix"
    if [ "$HOST_ENV" = "linux-native" ] && { [ "$(id -u)" -eq 0 ] || [ -n "$SUDO_CMD" ]; }; then
        default_dir="/opt/termix"
    fi

    local install_dir image_repo="termixssh/termix" image_tag="latest" port="8080" db_dialect="sqlite" db_pass=""
    local use_guacd="no" mount_docker_sock="no" use_caddy="no" domain=""

    prompt_default install_dir "Termix stack directory" "$default_dir"

    echo ""
    echo "Select Termix Docker registry:"
    echo "  1) termixssh/termix          (Docker Hub - Recommended, avoids GHCR auth issues)"
    echo "  2) ghcr.io/termix-ssh/termix (GitHub Container Registry)"
    local reg_choice
    prompt_default reg_choice "Choose registry [1-2]" "1"
    if [ "$reg_choice" = "2" ]; then
        image_repo="ghcr.io/termix-ssh/termix"
    fi

    echo ""
    echo "Select Termix Docker image variant:"
    echo "  1) latest         (Standard: SSH, SFTP, Docker, metrics, tunnels, remote desktop, alerts)"
    echo "  2) latest-full    (All official plugins pre-installed)"
    echo "  3) latest-minimal (Base layout/themes only - install plugins manually)"
    echo "  4) Custom tag     (e.g. 26.10.0)"
    local img_choice
    prompt_default img_choice "Choose variant [1-4]" "1"
    case "$img_choice" in
        2) image_tag="latest-full" ;;
        3) image_tag="latest-minimal" ;;
        4) prompt_default image_tag "Enter image tag" "latest" ;;
        *) image_tag="latest" ;;
    esac

    prompt_default port "Web UI / API port (PORT)" "8080"

    echo ""
    echo "Database backend:"
    echo "  1) SQLite (Default, zero extra containers, stored in /app/data)"
    echo "  2) PostgreSQL sidecar (postgres:16-alpine)"
    local db_choice
    prompt_default db_choice "Choose database [1-2]" "1"
    if [ "$db_choice" = "2" ]; then
        db_dialect="postgres"
        db_pass="$(generate_password 24)"
    fi

    if prompt_yes_no "Deploy external Apache Guacamole (guacd) sidecar for Remote Desktop?" "n"; then
        use_guacd="yes"
    fi

    if [ "$TARGET_PLATFORM" != "windows" ] && [ -S /var/run/docker.sock ]; then
        if prompt_yes_no "Mount /var/run/docker.sock so Termix can manage containers on this host?" "n"; then
            mount_docker_sock="yes"
        fi
    fi

    if [ "$HOST_ENV" = "linux-native" ] && prompt_yes_no "Add a Caddy reverse proxy with automatic HTTPS (requires a domain pointing to this server)?" "n"; then
        prompt_default domain "Domain name for Termix (e.g. termix.example.com)" ""
        if [ -n "$domain" ]; then
            use_caddy="yes"
        else
            warn "No domain provided; skipping Caddy HTTPS setup."
        fi
    fi

    local data_dir="${install_dir}/data"
    local pg_dir="${install_dir}/postgres-data"
    local caddy_data_dir="${install_dir}/caddy-data"
    local caddy_cfg_dir="${install_dir}/caddy-config"
    local compose_file="${install_dir}/docker-compose.yml"
    local caddy_file="${install_dir}/Caddyfile"

    mkdir -p "$data_dir" 2>/dev/null || run_priv mkdir -p "$data_dir"
    [ "$db_dialect" = "postgres" ] && { mkdir -p "$pg_dir" 2>/dev/null || run_priv mkdir -p "$pg_dir"; }
    if [ "$use_caddy" = "yes" ]; then
        mkdir -p "$caddy_data_dir" "$caddy_cfg_dir" 2>/dev/null || run_priv mkdir -p "$caddy_data_dir" "$caddy_cfg_dir"
    fi

    local tmp_compose
    tmp_compose="$(make_temp_file)"

    local data_vol="./data"
    if [ "$TARGET_PLATFORM" = "windows" ]; then
        data_vol="$(to_win_path "$data_dir")"
    fi

    local need_net="no"
    if [ "$db_dialect" = "postgres" ] || [ "$use_guacd" = "yes" ] || [ "$use_caddy" = "yes" ]; then
        need_net="yes"
    fi

    cat > "$tmp_compose" <<EOF
services:
  termix:
    image: ${image_repo}:${image_tag}
    container_name: termix
    restart: unless-stopped
EOF

    if [ "$use_caddy" = "yes" ]; then
        cat >> "$tmp_compose" <<EOF
    expose:
      - "${port}"
EOF
    else
        cat >> "$tmp_compose" <<EOF
    ports:
      - "${port}:${port}"
EOF
    fi

    cat >> "$tmp_compose" <<EOF
    volumes:
      - ${data_vol}:/app/data
EOF
    if [ "$mount_docker_sock" = "yes" ]; then
        printf "      - /var/run/docker.sock:/var/run/docker.sock\n" >> "$tmp_compose"
    fi

    cat >> "$tmp_compose" <<EOF
    environment:
      PORT: "${port}"
EOF

    if [ "$db_dialect" = "postgres" ]; then
        cat >> "$tmp_compose" <<EOF
      DATABASE_DIALECT: "postgres"
      DATABASE_URL: "postgresql://termix:${db_pass}@termix-postgres:5432/termix"
EOF
    fi

    if [ "$use_guacd" = "yes" ]; then
        cat >> "$tmp_compose" <<EOF
      REMOTE_DESKTOP_ENGINE: "guacd"
      GUACD_HOST: "guacd"
      GUACD_PORT: "4822"
      GUACD_TUNNEL_HOST: "termix"
      GUACD_RECORDING_PATH: "/app/data/plugin-data/remote-desktop/session_recordings/guacamole"
EOF
    fi

    if [ "$db_dialect" = "postgres" ] || [ "$use_guacd" = "yes" ]; then
        printf "    depends_on:\n" >> "$tmp_compose"
        if [ "$db_dialect" = "postgres" ]; then
            cat >> "$tmp_compose" <<EOF
      termix-postgres:
        condition: service_healthy
EOF
        fi
        if [ "$use_guacd" = "yes" ]; then
            cat >> "$tmp_compose" <<EOF
      guacd:
        condition: service_started
EOF
        fi
    fi

    if [ "$need_net" = "yes" ]; then
        cat >> "$tmp_compose" <<EOF
    networks:
      - termix-net
EOF
    fi

    if [ "$db_dialect" = "postgres" ]; then
        local pg_vol="./postgres-data"
        [ "$TARGET_PLATFORM" = "windows" ] && pg_vol="$(to_win_path "$pg_dir")"
        cat >> "$tmp_compose" <<EOF

  termix-postgres:
    image: postgres:16-alpine
    container_name: termix-postgres
    restart: unless-stopped
    environment:
      POSTGRES_USER: "termix"
      POSTGRES_PASSWORD: "${db_pass}"
      POSTGRES_DB: "termix"
    volumes:
      - ${pg_vol}:/var/lib/postgresql/data
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U termix -d termix"]
      interval: 5s
      timeout: 5s
      retries: 10
    networks:
      - termix-net
EOF
    fi

    if [ "$use_guacd" = "yes" ]; then
        cat >> "$tmp_compose" <<EOF

  guacd:
    image: guacamole/guacd:latest
    container_name: guacd
    restart: unless-stopped
    networks:
      - termix-net
EOF
    fi

    if [ "$use_caddy" = "yes" ]; then
        local tmp_caddy
        tmp_caddy="$(make_temp_file)"
        cat > "$tmp_caddy" <<EOF
${domain} {
    reverse_proxy termix:${port}
}
EOF
        cp "$tmp_caddy" "$caddy_file" 2>/dev/null || run_priv cp "$tmp_caddy" "$caddy_file"
        success "Created $caddy_file"

        cat >> "$tmp_compose" <<EOF

  termix-caddy:
    image: caddy:2-alpine
    container_name: termix-caddy
    restart: unless-stopped
    ports:
      - "80:80"
      - "443:443"
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - ./caddy-data:/data
      - ./caddy-config:/config
    depends_on:
      - termix
    networks:
      - termix-net
EOF
    fi

    if [ "$need_net" = "yes" ]; then
        cat >> "$tmp_compose" <<EOF

networks:
  termix-net:
    driver: bridge
EOF
    fi

    cp "$tmp_compose" "$compose_file" 2>/dev/null || run_priv cp "$tmp_compose" "$compose_file"
    success "Created $compose_file"

    configure_termix_firewall "$port" "$use_caddy"

    info "Pulling images and starting Termix..."
    if ! (cd "$install_dir" && run_docker_compose pull); then
        if [ "$image_repo" = "ghcr.io/termix-ssh/termix" ]; then
            warn "GHCR pull failed (often caused by stale/expired 'ghcr.io' credentials in ~/.docker/config.json)."
            echo "How would you like to recover?"
            echo "  1) Switch to Docker Hub mirror (termixssh/termix:${image_tag}) and retry (Recommended)"
            echo "  2) Run 'docker logout ghcr.io' to clear stale GHCR credentials and retry"
            echo "  3) Abort"
            local rec_choice
            prompt_default rec_choice "Choose [1-3]" "1"
            case "$rec_choice" in
                1)
                    image_repo="termixssh/termix"
                    local tmp_fixed
                    tmp_fixed="$(make_temp_file)"
                    sed "s|ghcr\.io/termix-ssh/termix:|termixssh/termix:|g" "$compose_file" > "$tmp_fixed"
                    cp "$tmp_fixed" "$compose_file" 2>/dev/null || run_priv cp "$tmp_fixed" "$compose_file"
                    (cd "$install_dir" && run_docker_compose pull)
                    ;;
                2)
                    docker logout ghcr.io 2>/dev/null || run_priv docker logout ghcr.io 2>/dev/null || true
                    (cd "$install_dir" && run_docker_compose pull)
                    ;;
                *)
                    die "Docker pull aborted."
                    ;;
            esac
        else
            die "Failed to pull Docker images."
        fi
    fi

    (
        cd "$install_dir"
        run_docker_compose up -d
    )

    if [ "$use_caddy" = "no" ] && command -v curl >/dev/null 2>&1; then
        info "Waiting for Termix web UI on http://localhost:${port} ..."
        local waited=0 code="000"
        while [ "$waited" -lt 40 ]; do
            code="$(http_get_code "http://localhost:${port}")"
            if [ "$code" != "000" ]; then
                break
            fi
            sleep 2
            waited=$((waited + 2))
        done
        if [ "$code" != "000" ]; then
            success "Termix is responding (HTTP $code)."
        else
            warn "Termix container started, still initializing. Check logs with: cd ${install_dir} && ${DOCKER_COMPOSE_CMD} logs"
        fi
    fi

    local pub_ip
    pub_ip="$(detect_lan_or_public_ip)"

    BK_INSTALL_DIR="$install_dir"
    BK_IMAGE_TAG="$image_tag"
    BK_PORT="$port"
    BK_DB_DIALECT="$db_dialect"
    BK_DB_PASS="$db_pass"
    BK_USE_GUACD="$use_guacd"
    BK_USE_CADDY="$use_caddy"
    BK_DOMAIN="$domain"
    BK_COMPOSE_FILE="$compose_file"
    BK_CADDY_FILE="$([ "$use_caddy" = "yes" ] && printf '%s' "$caddy_file" || printf '')"
    BK_DATA_DIR="$data_dir"

    section "Termix Server Setup Complete"
    printf "  ${C_BOLD}Install Dir:${C_RESET}   %s\n" "$install_dir"
    printf "  ${C_BOLD}Image:${C_RESET}         %s:%s\n" "$image_repo" "$image_tag"
    printf "  ${C_BOLD}Data Dir:${C_RESET}      %s\n" "$data_dir"
    if [ "$use_caddy" = "yes" ]; then
        printf "  ${C_BOLD}Web UI URL:${C_RESET}    https://%s\n" "$domain"
    else
        printf "  ${C_BOLD}Web UI (Local):${C_RESET} http://localhost:%s\n" "$port"
        [ -n "$pub_ip" ] && printf "  ${C_BOLD}Web UI (Net):${C_RESET}   http://%s:%s\n" "$pub_ip" "$port"
    fi
    if [ "$db_dialect" = "postgres" ]; then
        printf "  ${C_BOLD}Postgres Pass:${C_RESET} %s\n" "$db_pass"
    fi
    echo ""
    info "Open the Web UI URL above to create your admin user and start adding hosts."

    if prompt_yes_no "Export a backup file (docker-compose.yml, credentials, and /app/data)?" "y"; then
        export_backup
    fi
}

# ------------------------------------------------------------------------------
# Mode 2 & 3: Desktop App & CLI Installers
# ------------------------------------------------------------------------------
install_desktop_client() {
    section "Install Termix Desktop App (${TARGET_PLATFORM} / ${HOST_ARCH})"

    local rel_json url tmp_dir
    rel_json="$(fetch_github_latest_json "Termix-SSH/Termix")"
    tmp_dir="$(make_temp_dir)"

    case "$TARGET_PLATFORM" in
        linux)
            case "$LINUX_DISTRO" in
                debian)
                    if [ "$HOST_ARCH" = "aarch64" ]; then
                        url="$(find_release_asset_url "$rel_json" '(arm64|aarch64).*\.deb$')"
                    else
                        url="$(find_release_asset_url "$rel_json" '(amd64|x86_64|x64).*\.deb$')"
                    fi
                    [ -n "$url" ] || url="$(find_release_asset_url "$rel_json" '\.deb$')"
                    if [ -n "$url" ]; then
                        download_file "$url" "${tmp_dir}/termix.deb"
                        run_priv apt-get update
                        run_priv apt-get install -y "${tmp_dir}/termix.deb"
                        success "Installed Termix Desktop (.deb)."
                        return 0
                    fi
                    ;;
                fedora|opensuse)
                    if [ "$HOST_ARCH" = "aarch64" ]; then
                        url="$(find_release_asset_url "$rel_json" '(arm64|aarch64).*\.rpm$')"
                    else
                        url="$(find_release_asset_url "$rel_json" '(x86_64|amd64|x64).*\.rpm$')"
                    fi
                    [ -n "$url" ] || url="$(find_release_asset_url "$rel_json" '\.rpm$')"
                    if [ -n "$url" ]; then
                        download_file "$url" "${tmp_dir}/termix.rpm"
                        if command -v dnf >/dev/null 2>&1; then
                            run_priv dnf install -y "${tmp_dir}/termix.rpm"
                        elif command -v zypper >/dev/null 2>&1; then
                            run_priv zypper --non-interactive install --allow-unsigned-rpm "${tmp_dir}/termix.rpm"
                        fi
                        success "Installed Termix Desktop (.rpm)."
                        return 0
                    fi
                    ;;
            esac

            # AppImage fallback
            if [ "$HOST_ARCH" = "aarch64" ]; then
                url="$(find_release_asset_url "$rel_json" '(arm64|aarch64).*\.AppImage$')"
            else
                url="$(find_release_asset_url "$rel_json" '(x86_64|amd64|x64).*\.AppImage$')"
            fi
            [ -n "$url" ] || url="$(find_release_asset_url "$rel_json" '\.AppImage$')"
            [ -n "$url" ] || die "Could not find a Linux Desktop asset in latest Termix release."
            mkdir -p "$HOME/.local/bin"
            download_file "$url" "$HOME/.local/bin/termix"
            chmod +x "$HOME/.local/bin/termix"
            success "Installed AppImage to $HOME/.local/bin/termix"
            ;;
        macos)
            if [ "$HOST_ARCH" = "aarch64" ]; then
                url="$(find_release_asset_url "$rel_json" '(arm64|aarch64).*\.dmg$')"
            else
                url="$(find_release_asset_url "$rel_json" '(x64|x86_64|amd64).*\.dmg$')"
            fi
            [ -n "$url" ] || url="$(find_release_asset_url "$rel_json" '\.dmg$')"
            [ -n "$url" ] || die "Could not find macOS .dmg in latest Termix release."

            local dmg_file="${tmp_dir}/$(basename "$url")"
            local mount_pt="${tmp_dir}/mnt"
            mkdir -p "$mount_pt"
            download_file "$url" "$dmg_file"
            hdiutil attach "$dmg_file" -mountpoint "$mount_pt" -nobrowse -quiet
            local app_src
            app_src="$(find "$mount_pt" -maxdepth 1 -name '*.app' | head -n 1)"
            [ -n "$app_src" ] || die "No .app bundle found inside DMG."
            local app_name
            app_name="$(basename "$app_src")"
            if [ -d "/Applications/${app_name}" ]; then
                rm -rf "/Applications/${app_name}" 2>/dev/null || run_priv rm -rf "/Applications/${app_name}"
            fi
            cp -R "$app_src" "/Applications/" 2>/dev/null || run_priv cp -R "$app_src" "/Applications/"
            hdiutil detach "$mount_pt" -quiet || true
            xattr -dr com.apple.quarantine "/Applications/${app_name}" 2>/dev/null || true
            success "Installed /Applications/${app_name}"
            ;;
        windows)
            if [ "$HOST_ARCH" = "aarch64" ]; then
                url="$(find_release_asset_url "$rel_json" '(arm64|aarch64).*\.(msi|exe)$')"
            else
                url="$(find_release_asset_url "$rel_json" '(x64|x86_64|amd64|setup|installer).*\.(msi|exe)$')"
            fi
            [ -n "$url" ] || url="$(find_release_asset_url "$rel_json" '\.(msi|exe)$')"
            [ -n "$url" ] || die "Could not find Windows Desktop installer in latest Termix release."

            local win_temp unix_temp inst_win inst_unix
            win_temp="$(win_get_env_path "TEMP")"
            unix_temp="$(to_unix_path "$win_temp")"
            inst_unix="${unix_temp}/$(basename "$url")"
            inst_win="${win_temp}\\$(basename "$url")"
            download_file "$url" "$inst_unix"

            case "$url" in
                *.msi) win_run_elevated "msiexec.exe" "/i \"${inst_win}\" /qn /norestart" ;;
                *)     win_run_elevated "$inst_win" "/S" ;;
            esac
            success "Termix Desktop Windows installer completed."
            ;;
    esac
}

install_termix_cli() {
    section "Install Termix CLI (@termix-ssh/cli)"

    if [ "$TARGET_PLATFORM" = "windows" ]; then
        if run_ps "Get-Command npm -ErrorAction SilentlyContinue | Out-Null; if (\$?) { exit 0 } else { exit 1 }" >/dev/null 2>&1; then
            run_ps "npm install -g @termix-ssh/cli"
            success "Installed @termix-ssh/cli globally via npm."
            return 0
        fi
        die "Node.js / npm not found on Windows. Install Node.js first (e.g. winget install OpenJS.NodeJS.LTS)."
    fi

    if ! command -v npm >/dev/null 2>&1; then
        die "Node.js / npm is required to install @termix-ssh/cli. Install Node.js 18+ and re-run."
    fi

    if npm install -g @termix-ssh/cli 2>/dev/null; then
        success "Installed @termix-ssh/cli globally."
    elif [ -n "$SUDO_CMD" ]; then
        run_priv npm install -g @termix-ssh/cli
        success "Installed @termix-ssh/cli globally via sudo."
    else
        die "Failed to run 'npm install -g @termix-ssh/cli'."
    fi
}

# ------------------------------------------------------------------------------
# Backup Export & Restore
# ------------------------------------------------------------------------------
export_backup() {
    section "Export Termix Backup"

    local host_label ts default_name out_path
    host_label="$(hostname 2>/dev/null | tr -cd 'A-Za-z0-9_.-' || echo 'node')"
    ts="$(date +%Y%m%d-%H%M%S)"
    default_name="./termix-backup-${host_label}-${ts}.backup"

    prompt_default out_path "Backup file path" "$default_name"
    mkdir -p "$(dirname "$out_path")"

    local tmp_bk compose_b64="" caddy_b64="" data_b64=""
    tmp_bk="$(make_temp_file)"

    if [ -n "$BK_COMPOSE_FILE" ] && [ -f "$BK_COMPOSE_FILE" ]; then
        compose_b64="$(b64_encode_file "$BK_COMPOSE_FILE")"
    fi
    if [ -n "$BK_CADDY_FILE" ] && [ -f "$BK_CADDY_FILE" ]; then
        caddy_b64="$(b64_encode_file "$BK_CADDY_FILE")"
    fi

    if [ -n "$BK_DATA_DIR" ] && [ -d "$BK_DATA_DIR" ] && command -v tar >/dev/null 2>&1; then
        if prompt_yes_no "Include Termix /app/data directory (SQLite DB, SSH keys, vault) in backup?" "y"; then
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

    cat > "$tmp_bk" <<EOF
# Termix Setup Backup File
# Generated: $(date -u +"%Y-%m-%dT%H:%M:%SZ")
# WARNING: Store this file securely! It may contain database passwords, SSH keys, and vaults.
BACKUP_VERSION=1
PLATFORM=${TARGET_PLATFORM}
HOSTNAME=${host_label}
INSTALL_DIR=${BK_INSTALL_DIR}
IMAGE_TAG=${BK_IMAGE_TAG}
PORT=${BK_PORT}
DB_DIALECT=${BK_DB_DIALECT}
DB_PASS=${BK_DB_PASS}
USE_GUACD=${BK_USE_GUACD}
USE_CADDY=${BK_USE_CADDY}
DOMAIN=${BK_DOMAIN}
DOCKER_COMPOSE_B64=${compose_b64}
CADDYFILE_B64=${caddy_b64}
DATA_TAR_GZ_B64=${data_b64}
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
    section "Export Existing Termix Setup"
    local default_dir="$HOME/termix"
    if [ "$HOST_ENV" = "linux-native" ] && [ -d "/opt/termix" ]; then
        default_dir="/opt/termix"
    fi

    local tx_dir
    prompt_default tx_dir "Termix install directory" "$default_dir"
    [ -d "$tx_dir" ] || die "Directory not found: $tx_dir"

    BK_INSTALL_DIR="$tx_dir"
    BK_COMPOSE_FILE="${tx_dir}/docker-compose.yml"
    [ -f "${tx_dir}/Caddyfile" ] && BK_CADDY_FILE="${tx_dir}/Caddyfile" || BK_CADDY_FILE=""
    BK_DATA_DIR="${tx_dir}/data"
    export_backup
}

import_backup() {
    section "Restore Termix from Backup"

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

    local install_dir compose_b64 caddy_b64 data_b64 db_pass port domain
    install_dir="$(parse_backup_kv "$plain_bk" "INSTALL_DIR")"
    compose_b64="$(parse_backup_kv "$plain_bk" "DOCKER_COMPOSE_B64")"
    caddy_b64="$(parse_backup_kv "$plain_bk" "CADDYFILE_B64")"
    data_b64="$(parse_backup_kv "$plain_bk" "DATA_TAR_GZ_B64")"
    db_pass="$(parse_backup_kv "$plain_bk" "DB_PASS")"
    port="$(parse_backup_kv "$plain_bk" "PORT")"
    domain="$(parse_backup_kv "$plain_bk" "DOMAIN")"

    [ -n "$db_pass" ] && info "Saved Postgres password: $db_pass"
    [ -n "$domain" ] && info "Saved domain: $domain"

    ensure_docker
    local target_dir
    prompt_default target_dir "Target Termix directory" "${install_dir:-$HOME/termix}"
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
        success "Restored Termix data directory."
    fi

    if [ -f "${target_dir}/docker-compose.yml" ]; then
        (
            cd "$target_dir"
            run_docker_compose up -d
        )
        success "Termix stack restored and started at $target_dir (port ${port:-8080})."
    fi
}

# ------------------------------------------------------------------------------
# Cleanup / Uninstall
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

cleanup_termix_firewall() {
    if [ "$HOST_ENV" = "linux-native" ]; then
        if command -v ufw >/dev/null 2>&1; then
            if prompt_yes_no "Remove Termix UFW firewall rules (8080/tcp, 80/tcp, 443/tcp)?" "n"; then
                local rule
                for rule in 8080/tcp 80/tcp 443/tcp; do
                    run_priv ufw delete allow "$rule" >/dev/null 2>&1 || true
                done
                success "Removed Termix UFW rules."
            fi
        elif command -v firewall-cmd >/dev/null 2>&1 && run_priv firewall-cmd --state >/dev/null 2>&1; then
            if prompt_yes_no "Remove Termix firewalld rules?" "n"; then
                local rule
                for rule in 8080/tcp 80/tcp 443/tcp; do
                    run_priv firewall-cmd --permanent --remove-port="$rule" >/dev/null 2>&1 || true
                done
                run_priv firewall-cmd --reload >/dev/null 2>&1 || true
                success "Removed Termix firewalld rules."
            fi
        fi
    fi
}

cleanup_server() {
    section "Cleanup / Uninstall Termix Docker Server"

    local default_dir="$HOME/termix"
    if [ "$HOST_ENV" = "linux-native" ] && [ -d "/opt/termix" ]; then
        default_dir="/opt/termix"
    fi

    local tx_dir
    prompt_default tx_dir "Termix stack directory to remove" "$default_dir"
    if [ ! -d "$tx_dir" ]; then
        warn "Directory not found: $tx_dir"
        cleanup_termix_firewall
        return 0
    fi

    if [ -f "${tx_dir}/docker-compose.yml" ] && prompt_yes_no "Export a backup before deleting ${tx_dir}?" "y"; then
        BK_INSTALL_DIR="$tx_dir"
        BK_COMPOSE_FILE="${tx_dir}/docker-compose.yml"
        [ -f "${tx_dir}/Caddyfile" ] && BK_CADDY_FILE="${tx_dir}/Caddyfile" || BK_CADDY_FILE=""
        BK_DATA_DIR="${tx_dir}/data"
        export_backup
    fi

    if ! prompt_yes_no "Stop containers and permanently delete ${tx_dir} (including database/vault data)?" "n"; then
        info "Server cleanup cancelled."
        return 0
    fi

    if [ -f "${tx_dir}/docker-compose.yml" ] && check_docker_compose; then
        if prompt_yes_no "Also remove Termix/sidecar Docker images?" "y"; then
            (
                cd "$tx_dir"
                run_docker_compose down --remove-orphans -v --rmi all
            ) || warn "docker compose down reported warnings."
        else
            (
                cd "$tx_dir"
                run_docker_compose down --remove-orphans -v
            ) || warn "docker compose down reported warnings."
        fi
    fi

    cleanup_termix_firewall
    remove_dir_safe "$tx_dir"
    success "Termix server cleanup complete."
}

cleanup_desktop_client() {
    section "Cleanup / Uninstall Termix Desktop App (${TARGET_PLATFORM})"

    if ! prompt_yes_no "Uninstall Termix Desktop App on ${TARGET_PLATFORM}?" "n"; then
        return 0
    fi

    case "$TARGET_PLATFORM" in
        linux)
            if command -v dpkg >/dev/null 2>&1 && dpkg -s termix >/dev/null 2>&1; then
                run_priv apt-get purge -y termix || true
            fi
            if command -v rpm >/dev/null 2>&1 && rpm -q termix >/dev/null 2>&1; then
                run_priv dnf remove -y termix || run_priv zypper --non-interactive remove termix || true
            fi
            rm -f "$HOME/.local/bin/termix" 2>/dev/null || true
            remove_dir_safe "$HOME/.config/termix"
            remove_dir_safe "$HOME/.config/Termix"
            ;;
        macos)
            pkill -x Termix 2>/dev/null || pkill -x termix 2>/dev/null || true
            remove_dir_safe "/Applications/Termix.app"
            remove_dir_safe "$HOME/Library/Application Support/Termix"
            remove_dir_safe "$HOME/Library/Application Support/termix"
            remove_dir_safe "$HOME/Library/Caches/com.termix.app"
            ;;
        windows)
            run_ps "Stop-Process -Name 'Termix*' -Force -ErrorAction SilentlyContinue" >/dev/null 2>&1 || true
            local localapp appdata
            localapp="$(win_get_env_path "LOCALAPPDATA")"
            appdata="$(win_get_env_path "APPDATA")"
            local uninst_cmd
            uninst_cmd="$(run_ps "
\$paths = @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*','HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*','HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*')
\$app = Get-ItemProperty \$paths -ErrorAction SilentlyContinue | Where-Object { \$_.DisplayName -like '*Termix*' } | Select-Object -First 1
if (\$app -and \$app.UninstallString) { Write-Output \$app.UninstallString }
" 2>/dev/null || true)"
            uninst_cmd="$(trim "$(strip_cr "$uninst_cmd")")"
            if [ -n "$uninst_cmd" ]; then
                local esc_u
                esc_u="$(printf '%s' "$uninst_cmd" | sed "s/'/''/g")"
                run_ps "Start-Process -FilePath 'cmd.exe' -ArgumentList '/c ${esc_u}' -Verb RunAs -Wait" >/dev/null 2>&1 || true
            fi
            local d ud
            for d in "${localapp}\\Programs\\Termix" "${appdata}\\Termix" "${localapp}\\Termix"; do
                ud="$(to_unix_path "$d")"
                [ -n "$ud" ] && [ -d "$ud" ] && remove_dir_safe "$ud" || true
            done
            ;;
    esac
    success "Termix Desktop App cleanup complete."
}

cleanup_cli() {
    section "Cleanup / Uninstall Termix CLI"
    if ! prompt_yes_no "Uninstall @termix-ssh/cli?" "n"; then
        return 0
    fi
    if [ "$TARGET_PLATFORM" = "windows" ]; then
        run_ps "npm uninstall -g @termix-ssh/cli" >/dev/null 2>&1 || true
    elif command -v npm >/dev/null 2>&1; then
        npm uninstall -g @termix-ssh/cli 2>/dev/null || run_priv npm uninstall -g @termix-ssh/cli || true
    fi
    success "Termix CLI cleanup complete."
}

cleanup_menu() {
    section "Termix Cleanup & Uninstall"
    echo "What would you like to uninstall and clean up?"
    echo "  1) Self-Hosted Termix Server (Docker containers, images, data, firewall)"
    echo "  2) Termix Desktop App (${TARGET_PLATFORM})"
    echo "  3) Termix CLI (@termix-ssh/cli)"
    echo "  4) All of the above"
    echo "  5) Cancel"
    echo ""
    local c_choice
    prompt_default c_choice "Choose [1-5]" "5"
    case "$c_choice" in
        1) cleanup_server ;;
        2) cleanup_desktop_client ;;
        3) cleanup_cli ;;
        4)
            cleanup_server
            cleanup_desktop_client
            cleanup_cli
            ;;
        5) info "Cancelled." ;;
        *) warn "Invalid selection." ;;
    esac
}

# ------------------------------------------------------------------------------
# Main Menu & Entrypoint
# ------------------------------------------------------------------------------
show_help() {
    cat <<EOF
termix-setup.sh v${SCRIPT_VERSION}
Unified Cross-Platform Termix Server, Desktop App, CLI & Backup Script

Usage:
  ./termix-setup.sh [--help]

Supported Environments:
  - Docker Compose Server: Linux, macOS, Windows (Git Bash / MSYS2 / WSL)
  - Desktop App & CLI:     Linux, macOS, Windows
EOF
}

main() {
    case "${1:-}" in
        -h|--help)
            show_help
            exit 0
            ;;
        -v|--version)
            echo "termix-setup.sh v${SCRIPT_VERSION}"
            exit 0
            ;;
    esac

    detect_platform

    printf "${C_BOLD}${C_CYAN}"
    echo "============================================================"
    echo "          Termix All-in-One Setup & Backup Tool             "
    echo "============================================================"
    printf "${C_RESET}"
    printf "  Detected Environment: ${C_BOLD}%s${C_RESET} (%s / %s)\n\n" "$HOST_ENV" "$HOST_OS" "$HOST_ARCH"

    if [ "$HOST_ENV" = "windows-wsl" ]; then
        echo "WSL detected. Which environment are you targeting?"
        echo "  1) Windows Host (Docker Desktop / Windows Desktop App)"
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
    echo "  1) Deploy / Configure Termix Server (Docker Compose)"
    echo "  2) Install Termix Desktop App (${TARGET_PLATFORM})"
    echo "  3) Install Termix CLI (@termix-ssh/cli)"
    echo "  4) Restore Termix from a Backup File"
    echo "  5) Export Backup of Existing Termix Setup"
    echo "  6) Cleanup / Uninstall Termix"
    echo "  7) Exit"
    echo ""

    local action
    prompt_default action "Select an option [1-7]" "1"

    case "$action" in
        1) setup_server ;;
        2) install_desktop_client ;;
        3) install_termix_cli ;;
        4) import_backup ;;
        5) export_existing_setup ;;
        6) cleanup_menu ;;
        7) exit 0 ;;
        *) die "Invalid selection: $action" ;;
    esac
}

if [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
    main "$@"
fi
