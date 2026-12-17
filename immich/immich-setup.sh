#!/usr/bin/env bash
# ==============================================================================
# immich-setup.sh
# Unified interactive installer, configurator, backup & cleanup tool for Immich
# (https://immich.app / https://github.com/immich-app/immich)
#
# Supports:
#   - Self-Hosted Immich Server via Official Docker Compose
#     (Linux, macOS, Windows Git Bash & WSL)
#     * Downloads latest official docker-compose.yml & example.env
#     * Safe alphanumeric DB_PASSWORD generation
#     * Optional custom port / Caddy automatic HTTPS via docker-compose.override.yml
#     * GHCR pull recovery (docker logout ghcr.io on stale credential errors)
#     * Automated first admin account registration (/api/auth/admin-sign-up)
#   - Immich CLI (@immich/cli) installer for bulk uploads
#   - Encrypted / Plaintext Backup Export & Restore (Compose, .env, pg_dumpall)
#   - Full Cleanup / Uninstall (protects photo UPLOAD_LOCATION by default)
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
BK_UPLOAD_LOCATION=""
BK_DB_LOCATION=""
BK_PORT="2283"
BK_DB_PASS=""
BK_USE_CADDY="no"
BK_DOMAIN=""
BK_ADMIN_EMAIL=""
BK_ADMIN_NAME=""
BK_ADMIN_PASS=""
BK_COMPOSE_FILE=""
BK_OVERRIDE_FILE=""
BK_ENV_FILE=""
BK_CADDY_FILE=""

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
    f="$(mktemp "${TMPDIR:-/tmp}/immich-setup.XXXXXX")"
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

json_escape() {
    printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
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

# Immich recommends strictly alphanumeric DB_PASSWORD (no special chars)
generate_alnum_password() {
    local len="${1:-28}"
    local pw=""
    if command -v openssl >/dev/null 2>&1; then
        pw="$(openssl rand -base64 64 | tr -dc 'A-Za-z0-9' | head -c "$len")"
    elif [ -r /dev/urandom ]; then
        pw="$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c "$len" || true)"
    fi
    if [ "${#pw}" -lt 16 ]; then
        pw="ImmichDb$(date +%s)A9xZ2k"
    fi
    printf '%s' "$pw"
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
        pw="Im$(date +%s)$$A9xZ"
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
    if [ -z "$raw" ] && [ "$var_name" = "USERPROFILE" ]; then
        raw="$(run_ps "[Environment]::GetFolderPath('UserProfile')" 2>/dev/null || true)"
        raw="$(trim "$(strip_cr "$raw")")"
    fi
    printf '%s' "$raw"
}

detect_lan_or_public_ip() {
    local ip=""
    case "$TARGET_PLATFORM" in
        linux)
            if command -v hostname >/dev/null 2>&1; then
                ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
            fi
            ;;
        macos)
            ip="$(ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null || true)"
            ;;
        windows)
            ip="$(run_ps "(Get-NetIPAddress -AddressFamily IPv4 | Where-Object { \$_.IPAddress -notlike '127.*' -and \$_.IPAddress -notlike '169.254.*' -and \$_.PrefixOrigin -ne 'WellKnown' } | Select-Object -First 1 -ExpandProperty IPAddress)" 2>/dev/null || true)"
            ip="$(trim "$(strip_cr "$ip")")"
            ;;
    esac
    if [ -z "$ip" ] && command -v curl >/dev/null 2>&1; then
        ip="$(curl -fsSL --max-time 3 https://api.ipify.org 2>/dev/null || true)"
    fi
    printf '%s' "$(trim "$ip")"
}

detect_timezone() {
    local tz=""
    if [ -f /etc/timezone ]; then
        tz="$(trim "$(cat /etc/timezone 2>/dev/null || true)")"
    elif [ -L /etc/localtime ]; then
        tz="$(readlink /etc/localtime 2>/dev/null | sed 's|.*/zoneinfo/||' || true)"
    elif command -v timedatectl >/dev/null 2>&1; then
        tz="$(timedatectl show --property=Timezone --value 2>/dev/null || true)"
    fi
    printf '%s' "${tz:-Etc/UTC}"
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
# .env Helper (Safe Key Upsert without Breaking Comments)
# ------------------------------------------------------------------------------
set_env_var() {
    local env_file="$1"
    local key="$2"
    local val="$3"
    local tmp_out
    tmp_out="$(make_temp_file)"

    awk -v k="$key" -v v="$val" '
    BEGIN { found = 0 }
    {
        if ($0 ~ "^#?[[:space:]]*" k "=") {
            if (!found) {
                print k "=" v
                found = 1
            }
            next
        }
        print $0
    }
    END {
        if (!found) print k "=" v
    }' "$env_file" > "$tmp_out"

    cp "$tmp_out" "$env_file" 2>/dev/null || run_priv cp "$tmp_out" "$env_file"
}

read_env_var() {
    local env_file="$1"
    local key="$2"
    [ -f "$env_file" ] || return 0
    awk -v k="$key" '
    $0 ~ "^" k "=" {
        sub(/^[^=]*=/, "")
        print
        exit
    }' "$env_file" 2>/dev/null || true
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
        die "Docker is required for Immich deployment."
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

configure_immich_firewall() {
    local port="$1"
    local use_caddy="$2"

    if [ "$TARGET_PLATFORM" = "windows" ]; then
        if [ "$use_caddy" = "no" ] && prompt_yes_no "Add Windows Firewall inbound rule for port ${port}/TCP?" "y"; then
            local fw_cmd="netsh advfirewall firewall add rule name=\"Immich (${port})\" dir=in action=allow protocol=TCP localport=${port}"
            win_run_elevated "cmd.exe" "/c ${fw_cmd}" >/dev/null 2>&1 || warn "Could not add Windows Firewall rule."
        fi
        return 0
    fi

    [ "$HOST_ENV" = "linux-native" ] || return 0

    if command -v ufw >/dev/null 2>&1; then
        local ufw_status
        ufw_status="$(run_priv ufw status 2>/dev/null | head -n 1 || true)"
        info "UFW detected ($ufw_status)."
        if prompt_yes_no "Open Immich ports in UFW?" "y"; then
            if [ "$use_caddy" = "yes" ]; then
                run_priv ufw allow 80/tcp comment "Immich Caddy HTTP"
                run_priv ufw allow 443/tcp comment "Immich Caddy HTTPS"
            else
                run_priv ufw allow "${port}/tcp" comment "Immich Web UI"
            fi
            success "UFW rules added."
        fi
    elif command -v firewall-cmd >/dev/null 2>&1 && run_priv firewall-cmd --state >/dev/null 2>&1; then
        info "firewalld is active."
        if prompt_yes_no "Open Immich ports in firewalld?" "y"; then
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
# Automated First Admin Setup (/api/auth/admin-sign-up)
# ------------------------------------------------------------------------------
register_immich_admin() {
    local base_url="$1"

    command -v curl >/dev/null 2>&1 || return 0

    info "Waiting for Immich API at ${base_url} ..."
    local waited=0 code="000"
    while [ "$waited" -lt 60 ]; do
        code="$(http_get_code "${base_url}/api/server/ping")"
        if [ "$code" = "200" ]; then
            break
        fi
        sleep 2
        waited=$((waited + 2))
    done

    if [ "$code" != "200" ]; then
        warn "Immich API did not respond within 60s (HTTP $code). Open ${base_url} in your browser once ready."
        return 0
    fi
    success "Immich server is up and responding."

    if ! prompt_yes_no "Create the initial Immich Admin account automatically via API?" "y"; then
        info "Open ${base_url} in your browser to register your admin account."
        return 0
    fi

    local admin_email admin_name admin_pass="" pw_choice
    prompt_default admin_email "Admin email" "admin@example.com"
    prompt_default admin_name "Admin display name" "Admin"

    echo ""
    echo "Admin password:"
    echo "  1) Auto-generate a strong random password (Recommended)"
    echo "  2) Enter a custom password"
    prompt_default pw_choice "Choose [1-2]" "1"
    if [ "$pw_choice" = "2" ]; then
        local p1 p2
        while true; do
            prompt_secret p1 "Enter admin password"
            prompt_secret p2 "Confirm admin password"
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
        success "Generated admin password: ${admin_pass}"
    fi

    local payload resp_code
    payload="{\"email\":\"$(json_escape "$admin_email")\",\"password\":\"$(json_escape "$admin_pass")\",\"name\":\"$(json_escape "$admin_name")\"}"

    resp_code="$(curl -s -o /dev/null -w "%{http_code}" -X POST "${base_url}/api/auth/admin-sign-up" \
        -H "Content-Type: application/json" -d "$payload" || echo "000")"

    if [ "$resp_code" = "201" ] || [ "$resp_code" = "200" ]; then
        success "Admin user '${admin_email}' created!"
        BK_ADMIN_EMAIL="$admin_email"
        BK_ADMIN_NAME="$admin_name"
        BK_ADMIN_PASS="$admin_pass"
    else
        warn "Admin registration returned HTTP ${resp_code} (server may already have an admin)."
    fi
}

# ------------------------------------------------------------------------------
# Mode 1: Immich Self-Hosted Server (Official Docker Compose)
# ------------------------------------------------------------------------------
setup_server() {
    section "Immich Self-Hosted Server Setup (Docker Compose / ${TARGET_PLATFORM})"

    ensure_docker

    local default_dir="$HOME/immich-app"
    if [ "$HOST_ENV" = "linux-native" ] && { [ "$(id -u)" -eq 0 ] || [ -n "$SUDO_CMD" ]; }; then
        default_dir="/opt/immich"
    fi

    local install_dir upload_loc db_loc tz_val port="2283"
    local use_caddy="no" domain="" disable_ml="no"

    prompt_default install_dir "Immich stack directory" "$default_dir"
    prompt_default upload_loc "Photo/Video upload storage path (UPLOAD_LOCATION)" "${install_dir}/library"
    prompt_default db_loc "PostgreSQL data path (DB_DATA_LOCATION)" "${install_dir}/postgres"

    tz_val="$(detect_timezone)"
    prompt_default tz_val "Timezone (TZ)" "$tz_val"
    prompt_default port "Web UI port" "2283"

    if prompt_yes_no "Disable Immich Machine Learning container (saves RAM on low-memory VPS)?" "n"; then
        disable_ml="yes"
    fi

    if [ "$HOST_ENV" = "linux-native" ] && prompt_yes_no "Add a Caddy reverse proxy with automatic HTTPS (requires a domain)?" "n"; then
        prompt_default domain "Domain name for Immich (e.g. photos.example.com)" ""
        if [ -n "$domain" ]; then
            use_caddy="yes"
        else
            warn "No domain provided; skipping Caddy setup."
        fi
    fi

    local upload_unix="$upload_loc" db_unix="$db_loc"
    if [ "$TARGET_PLATFORM" = "windows" ]; then
        upload_unix="$(to_unix_path "$upload_loc")"
        db_unix="$(to_unix_path "$db_loc")"
    fi

    mkdir -p "$install_dir" "$upload_unix" "$db_unix" 2>/dev/null \
        || run_priv mkdir -p "$install_dir" "$upload_unix" "$db_unix"

    local compose_file="${install_dir}/docker-compose.yml"
    local override_file="${install_dir}/docker-compose.override.yml"
    local env_file="${install_dir}/.env"
    local caddy_file="${install_dir}/Caddyfile"

    local tmp_compose tmp_env
    tmp_compose="$(make_temp_file)"
    tmp_env="$(make_temp_file)"

    info "Fetching latest official Immich docker-compose.yml & example.env..."
    download_file "https://github.com/immich-app/immich/releases/latest/download/docker-compose.yml" "$tmp_compose"
    download_file "https://github.com/immich-app/immich/releases/latest/download/example.env" "$tmp_env"

    cp "$tmp_compose" "$compose_file" 2>/dev/null || run_priv cp "$tmp_compose" "$compose_file"
    cp "$tmp_env" "$env_file" 2>/dev/null || run_priv cp "$tmp_env" "$env_file"

    local db_pass
    db_pass="$(generate_alnum_password 28)"

    local upload_env="$upload_loc" db_env="$db_loc"
    if [ "$TARGET_PLATFORM" = "windows" ] && [ "$HOST_ENV" = "windows-wsl" ]; then
        upload_env="$(to_win_path "$upload_unix")"
        db_env="$(to_win_path "$db_unix")"
    fi

    set_env_var "$env_file" "UPLOAD_LOCATION" "$upload_env"
    set_env_var "$env_file" "DB_DATA_LOCATION" "$db_env"
    set_env_var "$env_file" "TZ" "$tz_val"
    set_env_var "$env_file" "DB_PASSWORD" "$db_pass"
    chmod 600 "$env_file" 2>/dev/null || run_priv chmod 600 "$env_file" || true
    success "Configured $compose_file and $env_file"

    # Write docker-compose.override.yml cleanly if custom port, ML disabled, or Caddy HTTPS needed
    rm -f "$override_file" 2>/dev/null || run_priv rm -f "$override_file" 2>/dev/null || true
    if [ "$port" != "2283" ] || [ "$use_caddy" = "yes" ] || [ "$disable_ml" = "yes" ]; then
        local tmp_ov
        tmp_ov="$(make_temp_file)"
        cat > "$tmp_ov" <<EOF
services:
EOF
        if [ "$port" != "2283" ] && [ "$use_caddy" = "no" ]; then
            cat >> "$tmp_ov" <<EOF
  immich-server:
    ports: !override
      - "${port}:2283"
EOF
        elif [ "$use_caddy" = "yes" ]; then
            cat >> "$tmp_ov" <<EOF
  immich-server:
    ports: !override []
    expose:
      - "2283"
EOF
        fi

        if [ "$disable_ml" = "yes" ]; then
            cat >> "$tmp_ov" <<EOF
  immich-machine-learning:
    profiles: ["disabled"]
EOF
        fi

        if [ "$use_caddy" = "yes" ]; then
            mkdir -p "${install_dir}/caddy-data" "${install_dir}/caddy-config" 2>/dev/null \
                || run_priv mkdir -p "${install_dir}/caddy-data" "${install_dir}/caddy-config"
            local tmp_cad
            tmp_cad="$(make_temp_file)"
            cat > "$tmp_cad" <<EOF
${domain} {
    reverse_proxy immich-server:2283
}
EOF
            cp "$tmp_cad" "$caddy_file" 2>/dev/null || run_priv cp "$tmp_cad" "$caddy_file"
            cat >> "$tmp_ov" <<EOF
  immich-caddy:
    image: caddy:2-alpine
    container_name: immich_caddy
    restart: unless-stopped
    ports:
      - "80:80"
      - "443:443"
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - ./caddy-data:/data
      - ./caddy-config:/config
    depends_on:
      - immich-server
EOF
        fi
        cp "$tmp_ov" "$override_file" 2>/dev/null || run_priv cp "$tmp_ov" "$override_file"
        success "Created $override_file"
    fi

    configure_immich_firewall "$port" "$use_caddy"

    info "Pulling Immich Docker images (this may take a few minutes)..."
    if ! (cd "$install_dir" && run_docker_compose pull); then
        warn "Image pull failed (if GHCR returned 'denied: denied', stale ~/.docker/config.json creds may be cached)."
        if prompt_yes_no "Run 'docker logout ghcr.io' and retry pulling?" "y"; then
            docker logout ghcr.io 2>/dev/null || run_priv docker logout ghcr.io 2>/dev/null || true
            (cd "$install_dir" && run_docker_compose pull)
        else
            die "Failed to pull Immich Docker images."
        fi
    fi

    info "Starting Immich stack..."
    (
        cd "$install_dir"
        run_docker_compose up -d
    )

    BK_INSTALL_DIR="$install_dir"
    BK_UPLOAD_LOCATION="$upload_loc"
    BK_DB_LOCATION="$db_loc"
    BK_PORT="$port"
    BK_DB_PASS="$db_pass"
    BK_USE_CADDY="$use_caddy"
    BK_DOMAIN="$domain"
    BK_COMPOSE_FILE="$compose_file"
    BK_OVERRIDE_FILE="$([ -f "$override_file" ] && printf '%s' "$override_file" || printf '')"
    BK_ENV_FILE="$env_file"
    BK_CADDY_FILE="$([ "$use_caddy" = "yes" ] && printf '%s' "$caddy_file" || printf '')"

    local local_url="http://localhost:${port}"
    [ "$use_caddy" = "yes" ] && local_url="http://localhost:2283"
    if [ "$use_caddy" = "no" ]; then
        register_immich_admin "$local_url"
    else
        info "Caddy HTTPS enabled. Open https://${domain} once DNS propagates to complete setup."
    fi

    local lan_ip
    lan_ip="$(detect_lan_or_public_ip)"

    section "Immich Setup Complete"
    printf "  ${C_BOLD}Install Dir:${C_RESET}     %s\n" "$install_dir"
    printf "  ${C_BOLD}Media Library:${C_RESET}   %s\n" "$upload_loc"
    printf "  ${C_BOLD}DB Password:${C_RESET}     %s\n" "$db_pass"
    if [ "$use_caddy" = "yes" ]; then
        printf "  ${C_BOLD}Web UI URL:${C_RESET}      https://%s\n" "$domain"
    else
        printf "  ${C_BOLD}Web UI (Local):${C_RESET}  http://localhost:%s\n" "$port"
        [ -n "$lan_ip" ] && printf "  ${C_BOLD}Web UI (LAN):${C_RESET}    http://%s:%s\n" "$lan_ip" "$port"
    fi
    [ -n "$BK_ADMIN_EMAIL" ] && printf "  ${C_BOLD}Admin Email:${C_RESET}     %s\n" "$BK_ADMIN_EMAIL"
    [ -n "$BK_ADMIN_PASS" ]  && printf "  ${C_BOLD}Admin Password:${C_RESET}  %s\n" "$BK_ADMIN_PASS"
    echo ""

    if prompt_yes_no "Export a backup file (compose, .env, DB dump & credentials)?" "y"; then
        export_backup
    fi
}

# ------------------------------------------------------------------------------
# Mode 2: Immich CLI (@immich/cli) Installer
# ------------------------------------------------------------------------------
install_immich_cli() {
    section "Install Immich CLI (@immich/cli)"

    if [ "$TARGET_PLATFORM" = "windows" ]; then
        if run_ps "Get-Command npm -ErrorAction SilentlyContinue | Out-Null; if (\$?) { exit 0 } else { exit 1 }" >/dev/null 2>&1; then
            run_ps "npm install -g @immich/cli"
            success "Installed @immich/cli globally via npm."
            return 0
        fi
        die "Node.js / npm not found on Windows. Install Node.js 22+ first (e.g. winget install OpenJS.NodeJS.LTS)."
    fi

    if ! command -v npm >/dev/null 2>&1; then
        die "Node.js / npm (22+) is required to install @immich/cli. Alternatively run via Docker: ghcr.io/immich-app/immich-cli:latest"
    fi

    if npm install -g @immich/cli 2>/dev/null; then
        success "Installed @immich/cli globally."
    elif [ -n "$SUDO_CMD" ]; then
        run_priv npm install -g @immich/cli
        success "Installed @immich/cli globally via sudo."
    else
        die "Failed to install @immich/cli."
    fi
}

# ------------------------------------------------------------------------------
# Backup Export & Restore
# ------------------------------------------------------------------------------
export_backup() {
    section "Export Immich Backup"

    local host_label ts default_name out_path
    host_label="$(hostname 2>/dev/null | tr -cd 'A-Za-z0-9_.-' || echo 'node')"
    ts="$(date +%Y%m%d-%H%M%S)"
    default_name="./immich-backup-${host_label}-${ts}.backup"

    prompt_default out_path "Backup file path" "$default_name"
    mkdir -p "$(dirname "$out_path")"

    local tmp_bk compose_b64="" override_b64="" env_b64="" caddy_b64="" pg_dump_b64=""
    tmp_bk="$(make_temp_file)"

    [ -n "$BK_COMPOSE_FILE" ]  && [ -f "$BK_COMPOSE_FILE" ]  && compose_b64="$(b64_encode_file "$BK_COMPOSE_FILE")"
    [ -n "$BK_OVERRIDE_FILE" ] && [ -f "$BK_OVERRIDE_FILE" ] && override_b64="$(b64_encode_file "$BK_OVERRIDE_FILE")"
    [ -n "$BK_ENV_FILE" ]      && [ -f "$BK_ENV_FILE" ]      && env_b64="$(b64_encode_file "$BK_ENV_FILE")"
    [ -n "$BK_CADDY_FILE" ]    && [ -f "$BK_CADDY_FILE" ]    && caddy_b64="$(b64_encode_file "$BK_CADDY_FILE")"

    # Offer live Postgres SQL dump if immich_postgres is running
    if command -v docker >/dev/null 2>&1; then
        local pg_running
        pg_running="$(docker ps --filter "name=immich_postgres" --format "{{.Names}}" 2>/dev/null || run_priv docker ps --filter "name=immich_postgres" --format "{{.Names}}" 2>/dev/null || true)"
        if [ -n "$pg_running" ] && prompt_yes_no "Include a live PostgreSQL database dump (pg_dumpall) in backup?" "y"; then
            local tmp_sql tmp_sql_gz db_u="postgres"
            [ -n "$BK_ENV_FILE" ] && [ -f "$BK_ENV_FILE" ] && {
                local env_u
                env_u="$(read_env_var "$BK_ENV_FILE" "DB_USERNAME")"
                [ -n "$env_u" ] && db_u="$env_u"
            }
            tmp_sql="$(make_temp_file)"
            tmp_sql_gz="$(make_temp_file)"
            info "Dumping PostgreSQL database from immich_postgres..."
            if (docker exec -t immich_postgres pg_dumpall --clean --if-exists --username="$db_u" > "$tmp_sql" 2>/dev/null \
                || run_priv docker exec -t immich_postgres pg_dumpall --clean --if-exists --username="$db_u" > "$tmp_sql" 2>/dev/null); then
                gzip -c "$tmp_sql" > "$tmp_sql_gz"
                pg_dump_b64="$(b64_encode_file "$tmp_sql_gz")"
                success "Database dump captured."
            else
                warn "Could not dump immich_postgres; continuing without SQL dump."
            fi
        fi
    fi

    cat > "$tmp_bk" <<EOF
# Immich Setup Backup File
# Generated: $(date -u +"%Y-%m-%dT%H:%M:%SZ")
# WARNING: Store this file securely! It contains DB_PASSWORD, admin credentials, and optionally your DB dump.
BACKUP_VERSION=1
PLATFORM=${TARGET_PLATFORM}
HOSTNAME=${host_label}
INSTALL_DIR=${BK_INSTALL_DIR}
UPLOAD_LOCATION=${BK_UPLOAD_LOCATION}
DB_DATA_LOCATION=${BK_DB_LOCATION}
PORT=${BK_PORT}
DB_PASSWORD=${BK_DB_PASS}
USE_CADDY=${BK_USE_CADDY}
DOMAIN=${BK_DOMAIN}
ADMIN_EMAIL=${BK_ADMIN_EMAIL}
ADMIN_NAME=${BK_ADMIN_NAME}
ADMIN_PASS=${BK_ADMIN_PASS}
DOCKER_COMPOSE_B64=${compose_b64}
DOCKER_OVERRIDE_B64=${override_b64}
ENV_FILE_B64=${env_b64}
CADDYFILE_B64=${caddy_b64}
PG_DUMP_GZ_B64=${pg_dump_b64}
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
    section "Export Existing Immich Setup"
    local default_dir="$HOME/immich-app"
    [ "$HOST_ENV" = "linux-native" ] && [ -d "/opt/immich" ] && default_dir="/opt/immich"

    local im_dir
    prompt_default im_dir "Immich stack directory" "$default_dir"
    [ -d "$im_dir" ] || die "Directory not found: $im_dir"

    BK_INSTALL_DIR="$im_dir"
    BK_COMPOSE_FILE="${im_dir}/docker-compose.yml"
    [ -f "${im_dir}/docker-compose.override.yml" ] && BK_OVERRIDE_FILE="${im_dir}/docker-compose.override.yml" || BK_OVERRIDE_FILE=""
    [ -f "${im_dir}/.env" ] && BK_ENV_FILE="${im_dir}/.env" || BK_ENV_FILE=""
    [ -f "${im_dir}/Caddyfile" ] && BK_CADDY_FILE="${im_dir}/Caddyfile" || BK_CADDY_FILE=""
    if [ -n "$BK_ENV_FILE" ]; then
        BK_UPLOAD_LOCATION="$(read_env_var "$BK_ENV_FILE" "UPLOAD_LOCATION")"
        BK_DB_LOCATION="$(read_env_var "$BK_ENV_FILE" "DB_DATA_LOCATION")"
        BK_DB_PASS="$(read_env_var "$BK_ENV_FILE" "DB_PASSWORD")"
    fi

    prompt_default BK_ADMIN_EMAIL "Admin email to save in backup (optional)" ""
    if [ -n "$BK_ADMIN_EMAIL" ]; then
        prompt_secret BK_ADMIN_PASS "Admin password to save in backup (optional, Enter to skip)"
    fi
    export_backup
}

import_backup() {
    section "Restore Immich from Backup"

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

    local install_dir compose_b64 override_b64 env_b64 caddy_b64 pg_b64 admin_e admin_p
    install_dir="$(parse_backup_kv "$plain_bk" "INSTALL_DIR")"
    compose_b64="$(parse_backup_kv "$plain_bk" "DOCKER_COMPOSE_B64")"
    override_b64="$(parse_backup_kv "$plain_bk" "DOCKER_OVERRIDE_B64")"
    env_b64="$(parse_backup_kv "$plain_bk" "ENV_FILE_B64")"
    caddy_b64="$(parse_backup_kv "$plain_bk" "CADDYFILE_B64")"
    pg_b64="$(parse_backup_kv "$plain_bk" "PG_DUMP_GZ_B64")"
    admin_e="$(parse_backup_kv "$plain_bk" "ADMIN_EMAIL")"
    admin_p="$(parse_backup_kv "$plain_bk" "ADMIN_PASS")"

    [ -n "$admin_e" ] && info "Saved admin email: $admin_e"
    [ -n "$admin_p" ] && info "Saved admin pass:  $admin_p"

    ensure_docker
    local target_dir
    prompt_default target_dir "Target Immich stack directory" "${install_dir:-$HOME/immich-app}"
    mkdir -p "$target_dir" 2>/dev/null || run_priv mkdir -p "$target_dir"

    if [ -n "$compose_b64" ]; then
        local t1
        t1="$(make_temp_file)"
        b64_decode_str "$compose_b64" > "$t1"
        cp "$t1" "${target_dir}/docker-compose.yml" 2>/dev/null || run_priv cp "$t1" "${target_dir}/docker-compose.yml"
    fi
    if [ -n "$override_b64" ]; then
        local t2
        t2="$(make_temp_file)"
        b64_decode_str "$override_b64" > "$t2"
        cp "$t2" "${target_dir}/docker-compose.override.yml" 2>/dev/null || run_priv cp "$t2" "${target_dir}/docker-compose.override.yml"
    fi
    if [ -n "$env_b64" ]; then
        local t3
        t3="$(make_temp_file)"
        b64_decode_str "$env_b64" > "$t3"
        cp "$t3" "${target_dir}/.env" 2>/dev/null || run_priv cp "$t3" "${target_dir}/.env"
        chmod 600 "${target_dir}/.env" 2>/dev/null || true
    fi
    if [ -n "$caddy_b64" ]; then
        local t4
        t4="$(make_temp_file)"
        b64_decode_str "$caddy_b64" > "$t4"
        cp "$t4" "${target_dir}/Caddyfile" 2>/dev/null || run_priv cp "$t4" "${target_dir}/Caddyfile"
    fi

    if [ -f "${target_dir}/.env" ]; then
        local ul dl
        ul="$(read_env_var "${target_dir}/.env" "UPLOAD_LOCATION")"
        dl="$(read_env_var "${target_dir}/.env" "DB_DATA_LOCATION")"
        [ -n "$ul" ] && { mkdir -p "$ul" 2>/dev/null || run_priv mkdir -p "$ul" || true; }
        [ -n "$dl" ] && { mkdir -p "$dl" 2>/dev/null || run_priv mkdir -p "$dl" || true; }
    fi

    if [ -n "$pg_b64" ] && [ -f "${target_dir}/docker-compose.yml" ]; then
        info "Starting Postgres container to restore SQL dump..."
        (
            cd "$target_dir"
            run_docker_compose create
            run_docker_compose start database
        )
        sleep 8
        local tmp_gz tmp_sql db_u="postgres"
        [ -f "${target_dir}/.env" ] && {
            local eu
            eu="$(read_env_var "${target_dir}/.env" "DB_USERNAME")"
            [ -n "$eu" ] && db_u="$eu"
        }
        tmp_gz="$(make_temp_file)"
        tmp_sql="$(make_temp_file)"
        b64_decode_str "$pg_b64" > "$tmp_gz"
        gunzip -c "$tmp_gz" > "$tmp_sql"
        (docker exec -i immich_postgres psql --username="$db_u" < "$tmp_sql" \
            || run_priv docker exec -i immich_postgres psql --username="$db_u" < "$tmp_sql") >/dev/null
        success "PostgreSQL database restored."
    fi

    if [ -f "${target_dir}/docker-compose.yml" ]; then
        (
            cd "$target_dir"
            run_docker_compose up -d
        )
        success "Immich stack restored and started at $target_dir"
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

cleanup_immich_firewall() {
    if [ "$HOST_ENV" = "linux-native" ]; then
        if command -v ufw >/dev/null 2>&1; then
            if prompt_yes_no "Remove Immich UFW firewall rules (2283/tcp, 80/tcp, 443/tcp)?" "n"; then
                local rule
                for rule in 2283/tcp 80/tcp 443/tcp; do
                    run_priv ufw delete allow "$rule" >/dev/null 2>&1 || true
                done
                success "Removed Immich UFW rules."
            fi
        elif command -v firewall-cmd >/dev/null 2>&1 && run_priv firewall-cmd --state >/dev/null 2>&1; then
            if prompt_yes_no "Remove Immich firewalld rules?" "n"; then
                local rule
                for rule in 2283/tcp 80/tcp 443/tcp; do
                    run_priv firewall-cmd --permanent --remove-port="$rule" >/dev/null 2>&1 || true
                done
                run_priv firewall-cmd --reload >/dev/null 2>&1 || true
                success "Removed Immich firewalld rules."
            fi
        fi
    fi
}

cleanup_server() {
    section "Cleanup / Uninstall Immich Server"

    local default_dir="$HOME/immich-app"
    [ "$HOST_ENV" = "linux-native" ] && [ -d "/opt/immich" ] && default_dir="/opt/immich"

    local im_dir
    prompt_default im_dir "Immich stack directory to remove" "$default_dir"
    if [ ! -d "$im_dir" ]; then
        warn "Directory not found: $im_dir"
        cleanup_immich_firewall
        return 0
    fi

    local upload_loc="" db_loc=""
    if [ -f "${im_dir}/.env" ]; then
        upload_loc="$(read_env_var "${im_dir}/.env" "UPLOAD_LOCATION")"
        db_loc="$(read_env_var "${im_dir}/.env" "DB_DATA_LOCATION")"
    fi

    if [ -f "${im_dir}/docker-compose.yml" ] && prompt_yes_no "Export a backup before removing Immich?" "y"; then
        BK_INSTALL_DIR="$im_dir"
        BK_COMPOSE_FILE="${im_dir}/docker-compose.yml"
        [ -f "${im_dir}/docker-compose.override.yml" ] && BK_OVERRIDE_FILE="${im_dir}/docker-compose.override.yml" || BK_OVERRIDE_FILE=""
        [ -f "${im_dir}/.env" ] && BK_ENV_FILE="${im_dir}/.env" || BK_ENV_FILE=""
        [ -f "${im_dir}/Caddyfile" ] && BK_CADDY_FILE="${im_dir}/Caddyfile" || BK_CADDY_FILE=""
        export_backup
    fi

    if ! prompt_yes_no "Stop containers and remove Immich stack at ${im_dir}?" "n"; then
        info "Server cleanup cancelled."
        return 0
    fi

    if [ -f "${im_dir}/docker-compose.yml" ] && check_docker_compose; then
        if prompt_yes_no "Also remove Immich Docker images?" "y"; then
            (
                cd "$im_dir"
                run_docker_compose --profile disabled down --remove-orphans -v --rmi all 2>/dev/null \
                    || run_docker_compose down --remove-orphans -v --rmi all
            ) || warn "docker compose down reported warnings."
        else
            (
                cd "$im_dir"
                run_docker_compose --profile disabled down --remove-orphans -v 2>/dev/null \
                    || run_docker_compose down --remove-orphans -v
            ) || warn "docker compose down reported warnings."
        fi
    fi

    cleanup_immich_firewall

    # Protect photo library if UPLOAD_LOCATION is outside im_dir; if inside, ask explicitly!
    local delete_photos="no"
    if [ -n "$upload_loc" ]; then
        case "$upload_loc" in
            ./*|"$im_dir"/*)
                if prompt_yes_no "UPLOAD_LOCATION (${upload_loc}) is inside ${im_dir}. Delete uploaded photos/videos too? (WARNING: irreversible)" "n"; then
                    delete_photos="yes"
                else
                    info "Preserving ${upload_loc} — removing compose/env/db files only."
                fi
                ;;
            *)
                info "External UPLOAD_LOCATION (${upload_loc}) will NOT be touched."
                ;;
        esac
    fi

    if [ "$delete_photos" = "yes" ] || [ -z "$upload_loc" ] || { case "$upload_loc" in ./*|"$im_dir"/*) false ;; *) true ;; esac; }; then
        remove_dir_safe "$im_dir"
    else
        rm -f "${im_dir}/docker-compose.yml" "${im_dir}/docker-compose.override.yml" "${im_dir}/.env" "${im_dir}/Caddyfile" 2>/dev/null || true
        [ -n "$db_loc" ] && remove_dir_safe "${im_dir}/postgres" || true
        remove_dir_safe "${im_dir}/caddy-data"
        remove_dir_safe "${im_dir}/caddy-config"
    fi

    success "Immich server cleanup complete."
}

cleanup_cli() {
    section "Cleanup / Uninstall Immich CLI"
    if ! prompt_yes_no "Uninstall @immich/cli?" "n"; then
        return 0
    fi
    if [ "$TARGET_PLATFORM" = "windows" ]; then
        run_ps "npm uninstall -g @immich/cli" >/dev/null 2>&1 || true
    elif command -v npm >/dev/null 2>&1; then
        npm uninstall -g @immich/cli 2>/dev/null || run_priv npm uninstall -g @immich/cli || true
    fi
    remove_dir_safe "$HOME/.config/immich"
    success "Immich CLI cleanup complete."
}

cleanup_menu() {
    section "Immich Cleanup & Uninstall"
    echo "What would you like to uninstall & clean up?"
    echo "  1) Self-Hosted Immich Server (Docker containers, images, configs)"
    echo "  2) Immich CLI (@immich/cli)"
    echo "  3) Both Server and CLI"
    echo "  4) Cancel"
    echo ""
    local c_choice
    prompt_default c_choice "Choose [1-4]" "4"
    case "$c_choice" in
        1) cleanup_server ;;
        2) cleanup_cli ;;
        3)
            cleanup_server
            cleanup_cli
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
immich-setup.sh v${SCRIPT_VERSION}
Unified Cross-Platform Immich Photo/Video Server & CLI Setup Script

Usage:
  ./immich-setup.sh [--help]

Supported Environments:
  - Immich Server (Docker Compose): Linux, macOS, Windows (Git Bash / MSYS2 / WSL)
  - Immich CLI (@immich/cli):       Linux, macOS, Windows
EOF
}

main() {
    case "${1:-}" in
        -h|--help)
            show_help
            exit 0
            ;;
        -v|--version)
            echo "immich-setup.sh v${SCRIPT_VERSION}"
            exit 0
            ;;
    esac

    detect_platform

    printf "${C_BOLD}${C_CYAN}"
    echo "============================================================"
    echo "          Immich All-in-One Setup & Backup Tool             "
    echo "============================================================"
    printf "${C_RESET}"
    printf "  Detected Environment: ${C_BOLD}%s${C_RESET} (%s / %s)\n\n" "$HOST_ENV" "$HOST_OS" "$HOST_ARCH"

    if [ "$HOST_ENV" = "windows-wsl" ]; then
        echo "WSL detected. Which environment are you targeting?"
        echo "  1) Windows Host (Docker Desktop / Windows CLI)"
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
    echo "  1) Deploy / Configure Immich Server (Official Docker Compose)"
    echo "  2) Install Immich CLI (@immich/cli)"
    echo "  3) Restore Immich from a Backup File"
    echo "  4) Export Backup of Existing Immich Setup"
    echo "  5) Cleanup / Uninstall Immich (Server or CLI)"
    echo "  6) Exit"
    echo ""

    local action
    prompt_default action "Select an option [1-6]" "1"

    case "$action" in
        1) setup_server ;;
        2) install_immich_cli ;;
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
