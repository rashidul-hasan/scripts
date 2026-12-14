#!/usr/bin/env bash
# ==============================================================================
# jellyfin-setup.sh
# Unified interactive installer, configurator, backup & cleanup tool for Jellyfin
# Supports:
#   - Jellyfin Server via Docker Compose (Linux, macOS, Windows Git Bash & WSL)
#   - Jellyfin Server Native Install (Linux deb/rpm/Arch, macOS brew/DMG, Windows winget/exe)
#   - Jellyfin Media Player Client Install (Linux, macOS, Windows)
#   - Automated Startup Wizard (language, admin user & password)
#   - Encrypted / Plaintext Backup Export & Restore
#   - Full Cleanup / Uninstall (Docker & Native, preserving media folders)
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
BK_INSTALL_METHOD=""   # docker | native
BK_INSTALL_DIR=""
BK_CONFIG_DIR=""
BK_CACHE_DIR=""
BK_MEDIA_DIRS=""
BK_HTTP_PORT="8096"
BK_HTTPS_PORT=""
BK_NETWORK_MODE=""
BK_PUBLISHED_URL=""
BK_ADMIN_USER=""
BK_ADMIN_PASS=""
BK_COMPOSE_FILE=""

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
    f="$(mktemp "${TMPDIR:-/tmp}/jellyfin-setup.XXXXXX")"
    TEMP_FILES="${TEMP_FILES} ${f}"
    printf '%s' "$f"
}

make_temp_dir() {
    local d
    d="$(mktemp -d "${TMPDIR:-/tmp}/jellyfin-setup-dir.XXXXXX")"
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

generate_password() {
    local len="${1:-20}"
    local pw=""
    if command -v openssl >/dev/null 2>&1; then
        pw="$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9@#%^&*_-' | head -c "$len")"
    elif [ -r /dev/urandom ]; then
        pw="$(LC_ALL=C tr -dc 'A-Za-z0-9@#%^&*_-' < /dev/urandom | head -c "$len" || true)"
    fi
    if [ "${#pw}" -lt 12 ]; then
        pw="Jf$(date +%s)$$!A9x"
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
    case "$TARGET_PLATFORM" in
        linux)
            if command -v hostname >/dev/null 2>&1; then
                ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
            fi
            if [ -z "$ip" ] && command -v ip >/dev/null 2>&1; then
                ip="$(ip route get 1.1.1.1 2>/dev/null | awk '/src/ {for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}' || true)"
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
    printf '%s' "${tz:-UTC}"
}

# ------------------------------------------------------------------------------
# GitHub Release & Download Helpers (no jq required)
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
pat = re.compile(sys.argv[2])
for asset in data.get("assets", []):
    url = asset.get("browser_download_url", "")
    if pat.search(url):
        sys.stdout.write(url)
        break
PY
        return 0
    fi
    printf '%s' "$release_json" | grep -oE 'https://[^"]+' | grep -E "$pattern" | head -n 1 || true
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

http_post_json() {
    local url="$1"
    local body="$2"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL -X POST "$url" -H "Content-Type: application/json" -d "$body"
    else
        return 1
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
        die "Docker / Docker Compose not found. Please install Docker Desktop (or choose Native OS Install)."
    fi

    warn "Docker and/or Docker Compose v2 is not installed."
    if ! prompt_yes_no "Install Docker Engine & Compose plugin automatically using get.docker.com?" "y"; then
        die "Docker is required for Docker Compose deployment."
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

configure_jellyfin_firewall() {
    local http_port="$1"
    local https_port="$2"
    local enable_dlna="$3"

    if [ "$TARGET_PLATFORM" = "windows" ]; then
        if prompt_yes_no "Add Windows Firewall inbound rule for port ${http_port}/TCP?" "y"; then
            local fw_cmd="netsh advfirewall firewall add rule name=\"Jellyfin HTTP (${http_port})\" dir=in action=allow protocol=TCP localport=${http_port}"
            win_run_elevated "cmd.exe" "/c ${fw_cmd}" >/dev/null 2>&1 || warn "Could not add Windows Firewall rule."
        fi
        return 0
    fi

    [ "$HOST_ENV" = "linux-native" ] || return 0

    if command -v ufw >/dev/null 2>&1; then
        local ufw_status
        ufw_status="$(run_priv ufw status 2>/dev/null | head -n 1 || true)"
        info "UFW detected ($ufw_status)."
        if prompt_yes_no "Open Jellyfin ports in UFW?" "y"; then
            run_priv ufw allow "${http_port}/tcp" comment "Jellyfin HTTP"
            if [ -n "$https_port" ]; then
                run_priv ufw allow "${https_port}/tcp" comment "Jellyfin HTTPS"
            fi
            if [ "$enable_dlna" = "yes" ]; then
                run_priv ufw allow 1900/udp comment "Jellyfin DLNA"
                run_priv ufw allow 7359/udp comment "Jellyfin discovery"
            fi
            success "UFW rules added."
        fi
    elif command -v firewall-cmd >/dev/null 2>&1 && run_priv firewall-cmd --state >/dev/null 2>&1; then
        info "firewalld is active."
        if prompt_yes_no "Open Jellyfin ports in firewalld?" "y"; then
            run_priv firewall-cmd --permanent --add-port="${http_port}/tcp"
            if [ -n "$https_port" ]; then
                run_priv firewall-cmd --permanent --add-port="${https_port}/tcp"
            fi
            if [ "$enable_dlna" = "yes" ]; then
                run_priv firewall-cmd --permanent --add-port="1900/udp"
                run_priv firewall-cmd --permanent --add-port="7359/udp"
            fi
            run_priv firewall-cmd --reload
            success "firewalld rules added."
        fi
    fi
}

# ------------------------------------------------------------------------------
# Jellyfin Startup Wizard Automation
# ------------------------------------------------------------------------------
run_jellyfin_startup_wizard() {
    local base_url="$1"

    if ! command -v curl >/dev/null 2>&1; then
        warn "curl not found; complete the setup wizard in your browser at ${base_url}"
        return 0
    fi

    info "Waiting for Jellyfin web server at ${base_url} ..."
    local waited=0 code="000"
    while [ "$waited" -lt 45 ]; do
        code="$(http_get_code "${base_url}/System/Info/Public")"
        if [ "$code" = "200" ]; then
            break
        fi
        sleep 2
        waited=$((waited + 2))
    done

    if [ "$code" != "200" ]; then
        warn "Jellyfin did not respond in time (HTTP $code). Open ${base_url} manually once ready."
        return 0
    fi
    success "Jellyfin is up and responding."

    # Check if startup wizard is already completed
    local pub_json
    pub_json="$(curl -fsSL --max-time 4 "${base_url}/System/Info/Public" 2>/dev/null || true)"
    if printf '%s' "$pub_json" | grep -q '"StartupWizardCompleted":true'; then
        info "Jellyfin startup wizard is already completed."
        return 0
    fi

    if ! prompt_yes_no "Automatically complete the Jellyfin initial setup wizard (admin user & language)?" "y"; then
        info "Skipping wizard automation. Open ${base_url} in your browser to finish setup."
        return 0
    fi

    local ui_culture meta_country meta_lang admin_user admin_pass="" pw_choice
    prompt_default ui_culture "UI culture" "en-US"
    prompt_default meta_country "Metadata country code (e.g. US, GB, BD)" "US"
    prompt_default meta_lang "Preferred metadata language" "en"
    prompt_default admin_user "Admin username" "admin"

    echo ""
    echo "Admin account password:"
    echo "  1) Auto-generate a strong random password (Recommended)"
    echo "  2) Enter a custom password"
    prompt_default pw_choice "Choose option [1-2]" "1"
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

    local cfg_json user_json
    cfg_json="{\"UICulture\":\"$(json_escape "$ui_culture")\",\"MetadataCountryCode\":\"$(json_escape "$meta_country")\",\"PreferredMetadataLanguage\":\"$(json_escape "$meta_lang")\"}"
    user_json="{\"Name\":\"$(json_escape "$admin_user")\",\"Password\":\"$(json_escape "$admin_pass")\"}"

    info "Applying initial configuration..."
    http_post_json "${base_url}/Startup/Configuration" "$cfg_json" >/dev/null \
        || warn "Could not set /Startup/Configuration (may already be configured)."

    info "Creating admin user '${admin_user}'..."
    http_post_json "${base_url}/Startup/User" "$user_json" >/dev/null \
        || warn "Could not create user via /Startup/User."

    info "Completing startup wizard..."
    http_post_json "${base_url}/Startup/Complete" "{}" >/dev/null \
        || warn "Could not finalize /Startup/Complete."

    BK_ADMIN_USER="$admin_user"
    BK_ADMIN_PASS="$admin_pass"
    success "Jellyfin initial setup wizard completed!"
}

# ------------------------------------------------------------------------------
# Mode 1: Docker Compose Server Setup (Any Platform)
# ------------------------------------------------------------------------------
setup_docker_server() {
    section "Jellyfin Server Setup (Docker Compose / ${TARGET_PLATFORM})"

    ensure_docker

    local default_dir="$HOME/jellyfin"
    if [ "$HOST_ENV" = "linux-native" ] && { [ "$(id -u)" -eq 0 ] || [ -n "$SUDO_CMD" ]; }; then
        default_dir="/opt/jellyfin"
    fi

    local install_dir config_dir cache_dir net_mode http_port="8096" https_port=""
    local enable_dlna="no" published_url="" tz_val
    local media_volumes="" media_list=""

    prompt_default install_dir "Jellyfin stack directory" "$default_dir"
    prompt_default config_dir "Config directory" "${install_dir}/config"
    prompt_default cache_dir "Cache directory" "${install_dir}/cache"

    echo ""
    info "Add your media folders (movies, shows, music, etc.)."
    local default_media="${HOME}/Media"
    if [ "$TARGET_PLATFORM" = "windows" ]; then
        local win_home
        win_home="$(win_get_env_path "USERPROFILE")"
        [ -n "$win_home" ] && default_media="${win_home}\\Media"
    fi

    local first_media="" add_more="y"
    while [ "$add_more" = "y" ]; do
        local mpath ro_flag="rw" container_mp
        prompt_default mpath "Media folder path on host (Enter to skip/finish)" "$default_media"
        default_media=""
        [ -n "$mpath" ] || break

        local mpath_unix="$mpath"
        if [ "$TARGET_PLATFORM" = "windows" ]; then
            mpath_unix="$(to_unix_path "$mpath")"
        fi

        if [ ! -d "$mpath_unix" ]; then
            if prompt_yes_no "Folder '${mpath}' does not exist. Create it now?" "y"; then
                mkdir -p "$mpath_unix" 2>/dev/null || run_priv mkdir -p "$mpath_unix"
            fi
        fi

        local mount_name
        prompt_default mount_name "Mount label inside Jellyfin (/media/<label>)" "$(basename "$mpath_unix" | tr -cd 'A-Za-z0-9_-')"
        [ -n "$mount_name" ] || mount_name="media"
        container_mp="/media/${mount_name}"

        if prompt_yes_no "Mount '${mpath}' as read-only (:ro)?" "n"; then
            ro_flag="ro"
        fi

        local host_vol="$mpath"
        if [ "$TARGET_PLATFORM" = "windows" ] && [ "$HOST_ENV" = "windows-wsl" ]; then
            host_vol="$(to_win_path "$mpath_unix")"
        fi

        if [ "$ro_flag" = "ro" ]; then
            media_volumes="${media_volumes}      - ${host_vol}:${container_mp}:ro\n"
        else
            media_volumes="${media_volumes}      - ${host_vol}:${container_mp}\n"
        fi
        media_list="${media_list}${mpath}(${ro_flag});"
        [ -n "$first_media" ] || first_media="$mpath"

        if ! prompt_yes_no "Add another media folder?" "n"; then
            add_more="n"
        fi
    done

    if [ "$HOST_ENV" = "linux-native" ]; then
        echo ""
        echo "Docker network mode:"
        echo "  1) host   (Recommended on Linux - enables DLNA & autodiscovery)"
        echo "  2) bridge (Explicit port mappings)"
        local net_choice
        prompt_default net_choice "Select network mode [1-2]" "1"
        if [ "$net_choice" = "2" ]; then
            net_mode="bridge"
        else
            net_mode="host"
        fi
    else
        net_mode="bridge"
    fi

    if [ "$net_mode" = "bridge" ]; then
        prompt_default http_port "HTTP Web UI port" "8096"
        if prompt_yes_no "Expose HTTPS port (8920)?" "n"; then
            prompt_default https_port "HTTPS port" "8920"
        fi
        if prompt_yes_no "Expose DLNA / local network discovery UDP ports (1900, 7359)?" "y"; then
            enable_dlna="yes"
        fi
    else
        enable_dlna="yes"
    fi

    local detected_ip default_pub_url
    detected_ip="$(detect_lan_or_public_ip)"
    default_pub_url=""
    if [ -n "$detected_ip" ]; then
        default_pub_url="http://${detected_ip}:${http_port}"
    fi
    prompt_default published_url "Published Server URL (for client autodiscovery, optional)" "$default_pub_url"

    tz_val="$(detect_timezone)"
    prompt_default tz_val "Timezone (TZ)" "$tz_val"

    local use_hw_accel="no"
    if [ "$HOST_ENV" = "linux-native" ] && [ -d /dev/dri ]; then
        if prompt_yes_no "Detected /dev/dri GPU device. Enable hardware transcoding passthrough?" "y"; then
            use_hw_accel="yes"
        fi
    fi

    local run_uid_gid=""
    if [ "$HOST_ENV" = "linux-native" ]; then
        local cur_uid cur_gid
        cur_uid="$(id -u)"
        cur_gid="$(id -g)"
        if [ "$cur_uid" -ne 0 ]; then
            if prompt_yes_no "Run Jellyfin container as current user (${cur_uid}:${cur_gid})?" "y"; then
                run_uid_gid="${cur_uid}:${cur_gid}"
            fi
        fi
    fi

    mkdir -p "$install_dir" "$config_dir" "$cache_dir" 2>/dev/null \
        || run_priv mkdir -p "$install_dir" "$config_dir" "$cache_dir"

    if [ -n "$run_uid_gid" ]; then
        chown -R "$run_uid_gid" "$config_dir" "$cache_dir" 2>/dev/null || run_priv chown -R "$run_uid_gid" "$config_dir" "$cache_dir" || true
    fi

    local compose_file="${install_dir}/docker-compose.yml"
    local tmp_compose
    tmp_compose="$(make_temp_file)"

    local cfg_vol="$config_dir" cache_vol="$cache_dir"
    if [ "$TARGET_PLATFORM" = "windows" ]; then
        cfg_vol="$(to_win_path "$config_dir")"
        cache_vol="$(to_win_path "$cache_dir")"
    fi

    cat > "$tmp_compose" <<EOF
services:
  jellyfin:
    image: jellyfin/jellyfin:latest
    container_name: jellyfin
EOF
    if [ -n "$run_uid_gid" ]; then
        printf "    user: \"%s\"\n" "$run_uid_gid" >> "$tmp_compose"
    fi
    if [ "$net_mode" = "host" ]; then
        printf "    network_mode: \"host\"\n" >> "$tmp_compose"
    else
        cat >> "$tmp_compose" <<EOF
    ports:
      - "${http_port}:8096"
EOF
        if [ -n "$https_port" ]; then
            printf "      - \"%s:8920\"\n" "$https_port" >> "$tmp_compose"
        fi
        if [ "$enable_dlna" = "yes" ]; then
            printf "      - \"7359:7359/udp\"\n" >> "$tmp_compose"
            printf "      - \"1900:1900/udp\"\n" >> "$tmp_compose"
        fi
    fi

    cat >> "$tmp_compose" <<EOF
    volumes:
      - ${cfg_vol}:/config
      - ${cache_vol}:/cache
EOF
    if [ -n "$media_volumes" ]; then
        printf "%b" "$media_volumes" >> "$tmp_compose"
    fi

    if [ "$use_hw_accel" = "yes" ]; then
        cat >> "$tmp_compose" <<EOF
    devices:
      - /dev/dri:/dev/dri
EOF
    fi

    cat >> "$tmp_compose" <<EOF
    environment:
      - TZ=${tz_val}
EOF
    if [ -n "$published_url" ]; then
        printf "      - JELLYFIN_PublishedServerUrl=%s\n" "$published_url" >> "$tmp_compose"
    fi
    printf "    restart: unless-stopped\n" >> "$tmp_compose"

    cp "$tmp_compose" "$compose_file" 2>/dev/null || run_priv cp "$tmp_compose" "$compose_file"
    success "Created $compose_file"

    configure_jellyfin_firewall "$http_port" "$https_port" "$enable_dlna"

    info "Pulling jellyfin/jellyfin:latest and starting container..."
    (
        cd "$install_dir"
        run_docker_compose pull
        run_docker_compose up -d
    )

    BK_INSTALL_METHOD="docker"
    BK_INSTALL_DIR="$install_dir"
    BK_CONFIG_DIR="$config_dir"
    BK_CACHE_DIR="$cache_dir"
    BK_MEDIA_DIRS="$media_list"
    BK_HTTP_PORT="$http_port"
    BK_HTTPS_PORT="$https_port"
    BK_NETWORK_MODE="$net_mode"
    BK_PUBLISHED_URL="$published_url"
    BK_COMPOSE_FILE="$compose_file"

    local local_url="http://localhost:${http_port}"
    run_jellyfin_startup_wizard "$local_url"

    section "Jellyfin Docker Setup Complete"
    printf "  ${C_BOLD}Install Dir:${C_RESET}    %s\n" "$install_dir"
    printf "  ${C_BOLD}Config Dir:${C_RESET}     %s\n" "$config_dir"
    printf "  ${C_BOLD}Web UI (Local):${C_RESET} %s\n" "$local_url"
    [ -n "$published_url" ] && printf "  ${C_BOLD}Web UI (LAN):${C_RESET}   %s\n" "$published_url"
    [ -n "$BK_ADMIN_USER" ] && printf "  ${C_BOLD}Admin User:${C_RESET}     %s\n" "$BK_ADMIN_USER"
    [ -n "$BK_ADMIN_PASS" ] && printf "  ${C_BOLD}Admin Pass:${C_RESET}     %s\n" "$BK_ADMIN_PASS"
    echo ""

    if prompt_yes_no "Export a backup file of this Jellyfin setup & credentials?" "y"; then
        export_backup
    fi
}

# ------------------------------------------------------------------------------
# Mode 2: Native OS Server Install (Linux / macOS / Windows)
# ------------------------------------------------------------------------------
setup_native_server() {
    section "Jellyfin Server Native Install (${TARGET_PLATFORM} / ${HOST_ARCH})"

    case "$TARGET_PLATFORM" in
        linux)
            case "$LINUX_DISTRO" in
                debian)
                    local tmp_dir inst_sh sum_sh
                    tmp_dir="$(make_temp_dir)"
                    inst_sh="${tmp_dir}/install-debuntu.sh"
                    sum_sh="${tmp_dir}/install-debuntu.sh.sha256sum"
                    download_file "https://repo.jellyfin.org/install-debuntu.sh" "$inst_sh"
                    download_file "https://repo.jellyfin.org/install-debuntu.sh.sha256sum" "$sum_sh"
                    (
                        cd "$tmp_dir"
                        sha256sum -c install-debuntu.sh.sha256sum
                    )
                    run_priv bash "$inst_sh"
                    if command -v systemctl >/dev/null 2>&1; then
                        run_priv systemctl enable --now jellyfin
                    fi
                    ;;
                fedora)
                    local fed_ver
                    fed_ver="$(rpm -E %fedora 2>/dev/null || echo '')"
                    if [ -n "$fed_ver" ]; then
                        run_priv dnf install -y \
                            "https://mirrors.rpmfusion.org/free/fedora/rpmfusion-free-release-${fed_ver}.noarch.rpm" \
                            "https://mirrors.rpmfusion.org/nonfree/fedora/rpmfusion-nonfree-release-${fed_ver}.noarch.rpm" || true
                    fi
                    run_priv dnf install -y jellyfin
                    if command -v systemctl >/dev/null 2>&1; then
                        run_priv systemctl enable --now jellyfin
                    fi
                    ;;
                arch)
                    run_priv pacman -Sy --noconfirm jellyfin-server jellyfin-web
                    if command -v systemctl >/dev/null 2>&1; then
                        run_priv systemctl enable --now jellyfin
                    fi
                    ;;
                *)
                    die "Native install is unsupported on this Linux distro (${LINUX_DISTRO}). Use Docker Compose mode instead."
                    ;;
            esac
            configure_jellyfin_firewall "8096" "" "yes"
            ;;
        macos)
            if command -v brew >/dev/null 2>&1; then
                info "Homebrew detected. Installing Jellyfin cask..."
                if ! brew install --cask jellyfin; then
                    warn "Homebrew install failed; falling back to GitHub DMG."
                    install_jellyfin_macos_dmg
                fi
            else
                install_jellyfin_macos_dmg
            fi
            info "Launching Jellyfin.app..."
            open -a "/Applications/Jellyfin.app" 2>/dev/null || true
            ;;
        windows)
            if run_ps "Get-Command winget -ErrorAction SilentlyContinue | Out-Null; if (\$?) { exit 0 } else { exit 1 }" >/dev/null 2>&1; then
                info "Installing Jellyfin.Server via winget..."
                if ! run_ps "winget install --id Jellyfin.Server -e --accept-package-agreements --accept-source-agreements --silent"; then
                    die "winget install failed. Try Docker Compose mode or install from jellyfin.org/downloads/windows."
                fi
            else
                die "winget.exe not found. Please install winget or use Docker Compose mode."
            fi
            configure_jellyfin_firewall "8096" "" "no"
            ;;
    esac

    BK_INSTALL_METHOD="native"
    BK_INSTALL_DIR=""
    BK_HTTP_PORT="8096"
    local detected_ip
    detected_ip="$(detect_lan_or_public_ip)"
    [ -n "$detected_ip" ] && BK_PUBLISHED_URL="http://${detected_ip}:8096"

    run_jellyfin_startup_wizard "http://localhost:8096"

    section "Jellyfin Native Setup Complete"
    printf "  ${C_BOLD}Platform:${C_RESET}       %s (%s)\n" "$TARGET_PLATFORM" "$HOST_ARCH"
    printf "  ${C_BOLD}Web UI (Local):${C_RESET} http://localhost:8096\n"
    [ -n "$BK_PUBLISHED_URL" ] && printf "  ${C_BOLD}Web UI (LAN):${C_RESET}   %s\n" "$BK_PUBLISHED_URL"
    [ -n "$BK_ADMIN_USER" ]    && printf "  ${C_BOLD}Admin User:${C_RESET}     %s\n" "$BK_ADMIN_USER"
    [ -n "$BK_ADMIN_PASS" ]    && printf "  ${C_BOLD}Admin Pass:${C_RESET}     %s\n" "$BK_ADMIN_PASS"
    echo ""

    if prompt_yes_no "Export a backup file of this Jellyfin setup & credentials?" "y"; then
        export_backup
    fi
}

install_jellyfin_macos_dmg() {
    local rel_json url tmp_dir dmg_file mount_pt
    rel_json="$(fetch_github_latest_json "jellyfin/jellyfin-server-macos")"
    if [ "$HOST_ARCH" = "aarch64" ]; then
        url="$(find_release_asset_url "$rel_json" 'arm64\.dmg$')"
    else
        url="$(find_release_asset_url "$rel_json" '(amd64|x64|x86_64)\.dmg$')"
    fi
    [ -n "$url" ] || die "Could not find macOS Jellyfin .dmg in latest release."

    tmp_dir="$(make_temp_dir)"
    dmg_file="${tmp_dir}/$(basename "$url")"
    mount_pt="${tmp_dir}/mnt"
    mkdir -p "$mount_pt"

    download_file "$url" "$dmg_file"
    hdiutil attach "$dmg_file" -mountpoint "$mount_pt" -nobrowse -quiet
    if [ -d "/Applications/Jellyfin.app" ]; then
        rm -rf "/Applications/Jellyfin.app" 2>/dev/null || run_priv rm -rf "/Applications/Jellyfin.app"
    fi
    cp -R "${mount_pt}/Jellyfin.app" "/Applications/" 2>/dev/null || run_priv cp -R "${mount_pt}/Jellyfin.app" "/Applications/"
    hdiutil detach "$mount_pt" -quiet || true
    xattr -dr com.apple.quarantine "/Applications/Jellyfin.app" 2>/dev/null || true
    success "Installed /Applications/Jellyfin.app"
}

# ------------------------------------------------------------------------------
# Mode 3: Jellyfin Media Player Client Install
# ------------------------------------------------------------------------------
install_jellyfin_client() {
    section "Install Jellyfin Desktop / Media Player Client (${TARGET_PLATFORM})"

    case "$TARGET_PLATFORM" in
        linux)
            if command -v flatpak >/dev/null 2>&1; then
                info "Installing Jellyfin Media Player via Flatpak..."
                flatpak install -y flathub com.github.iwalton3.jellyfin-media-player
                success "Installed Jellyfin Media Player (Flatpak)."
            else
                local rel_json url tmp_dir
                rel_json="$(fetch_github_latest_json "jellyfin/jellyfin-desktop")"
                if [ "$LINUX_DISTRO" = "debian" ]; then
                    url="$(find_release_asset_url "$rel_json" '\.deb$')"
                    [ -n "$url" ] || die "No .deb found; install Flatpak or check jellyfin.org/downloads."
                    tmp_dir="$(make_temp_dir)"
                    download_file "$url" "${tmp_dir}/jmp.deb"
                    run_priv apt-get update
                    run_priv apt-get install -y "${tmp_dir}/jmp.deb"
                else
                    url="$(find_release_asset_url "$rel_json" '\.AppImage$')"
                    [ -n "$url" ] || die "No AppImage/Flatpak found; install Flatpak first."
                    mkdir -p "$HOME/.local/bin"
                    download_file "$url" "$HOME/.local/bin/jellyfin-media-player"
                    chmod +x "$HOME/.local/bin/jellyfin-media-player"
                    success "Installed AppImage to $HOME/.local/bin/jellyfin-media-player"
                fi
            fi
            ;;
        macos)
            if command -v brew >/dev/null 2>&1; then
                info "Installing Jellyfin Media Player via Homebrew..."
                brew install --cask jellyfin-media-player
                success "Installed Jellyfin Media Player."
            else
                local rel_json url tmp_dir dmg_file mount_pt app_src
                rel_json="$(fetch_github_latest_json "jellyfin/jellyfin-desktop")"
                url="$(find_release_asset_url "$rel_json" '\.dmg$')"
                [ -n "$url" ] || die "Could not find macOS client .dmg."
                tmp_dir="$(make_temp_dir)"
                dmg_file="${tmp_dir}/$(basename "$url")"
                mount_pt="${tmp_dir}/mnt"
                mkdir -p "$mount_pt"
                download_file "$url" "$dmg_file"
                hdiutil attach "$dmg_file" -mountpoint "$mount_pt" -nobrowse -quiet
                app_src="$(find "$mount_pt" -maxdepth 1 -name '*.app' | head -n 1)"
                [ -n "$app_src" ] || die "No .app bundle found inside DMG."
                cp -R "$app_src" "/Applications/" 2>/dev/null || run_priv cp -R "$app_src" "/Applications/"
                hdiutil detach "$mount_pt" -quiet || true
                xattr -dr com.apple.quarantine "/Applications/$(basename "$app_src")" 2>/dev/null || true
                success "Installed /Applications/$(basename "$app_src")"
            fi
            ;;
        windows)
            if run_ps "Get-Command winget -ErrorAction SilentlyContinue | Out-Null; if (\$?) { exit 0 } else { exit 1 }" >/dev/null 2>&1; then
                info "Installing Jellyfin Media Player via winget..."
                run_ps "winget install --id Jellyfin.JellyfinMediaPlayer -e --accept-package-agreements --accept-source-agreements --silent"
                success "Installed Jellyfin Media Player via winget."
            else
                local rel_json url win_temp unix_temp inst_win inst_unix
                rel_json="$(fetch_github_latest_json "jellyfin/jellyfin-desktop")"
                url="$(find_release_asset_url "$rel_json" 'windows.*\.exe$')"
                [ -n "$url" ] || die "Could not find Windows client installer."
                win_temp="$(win_get_env_path "TEMP")"
                unix_temp="$(to_unix_path "$win_temp")"
                inst_unix="${unix_temp}/$(basename "$url")"
                inst_win="${win_temp}\\$(basename "$url")"
                download_file "$url" "$inst_unix"
                win_run_elevated "$inst_win" "/S"
                success "Installed Jellyfin Media Player."
            fi
            ;;
    esac
}

# ------------------------------------------------------------------------------
# Backup Export & Restore
# ------------------------------------------------------------------------------
export_backup() {
    section "Export Jellyfin Backup"

    local host_label ts default_name out_path
    host_label="$(hostname 2>/dev/null | tr -cd 'A-Za-z0-9_.-' || echo 'node')"
    ts="$(date +%Y%m%d-%H%M%S)"
    default_name="./jellyfin-backup-${host_label}-${ts}.backup"

    prompt_default out_path "Backup file path" "$default_name"
    mkdir -p "$(dirname "$out_path")"

    local tmp_bk compose_b64=""
    tmp_bk="$(make_temp_file)"
    if [ -n "$BK_COMPOSE_FILE" ] && [ -f "$BK_COMPOSE_FILE" ]; then
        compose_b64="$(b64_encode_file "$BK_COMPOSE_FILE")"
    fi

    cat > "$tmp_bk" <<EOF
# Jellyfin Setup Backup File
# Generated: $(date -u +"%Y-%m-%dT%H:%M:%SZ")
# WARNING: Store this file securely! It may contain admin credentials.
BACKUP_VERSION=1
PLATFORM=${TARGET_PLATFORM}
HOSTNAME=${host_label}
INSTALL_METHOD=${BK_INSTALL_METHOD}
INSTALL_DIR=${BK_INSTALL_DIR}
CONFIG_DIR=${BK_CONFIG_DIR}
CACHE_DIR=${BK_CACHE_DIR}
MEDIA_DIRS=${BK_MEDIA_DIRS}
HTTP_PORT=${BK_HTTP_PORT}
HTTPS_PORT=${BK_HTTPS_PORT}
NETWORK_MODE=${BK_NETWORK_MODE}
PUBLISHED_URL=${BK_PUBLISHED_URL}
ADMIN_USER=${BK_ADMIN_USER}
ADMIN_PASS=${BK_ADMIN_PASS}
DOCKER_COMPOSE_B64=${compose_b64}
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
    section "Export Existing Jellyfin Setup"
    local default_dir="$HOME/jellyfin"
    if [ "$HOST_ENV" = "linux-native" ] && [ -d "/opt/jellyfin" ]; then
        default_dir="/opt/jellyfin"
    fi

    if prompt_yes_no "Is your Jellyfin server running via Docker Compose?" "y"; then
        local jf_dir
        prompt_default jf_dir "Jellyfin Docker stack directory" "$default_dir"
        [ -d "$jf_dir" ] || die "Directory not found: $jf_dir"
        BK_INSTALL_METHOD="docker"
        BK_INSTALL_DIR="$jf_dir"
        BK_CONFIG_DIR="${jf_dir}/config"
        BK_CACHE_DIR="${jf_dir}/cache"
        BK_COMPOSE_FILE="${jf_dir}/docker-compose.yml"
    else
        BK_INSTALL_METHOD="native"
    fi

    prompt_default BK_ADMIN_USER "Admin username to save in backup (optional)" ""
    if [ -n "$BK_ADMIN_USER" ]; then
        prompt_secret BK_ADMIN_PASS "Admin password to save in backup (optional, Enter to skip)"
    fi
    export_backup
}

import_backup() {
    section "Restore Jellyfin from Backup"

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

    local method install_dir cfg_dir cache_dir compose_b64 pub_url admin_u admin_p
    method="$(parse_backup_kv "$plain_bk" "INSTALL_METHOD")"
    install_dir="$(parse_backup_kv "$plain_bk" "INSTALL_DIR")"
    cfg_dir="$(parse_backup_kv "$plain_bk" "CONFIG_DIR")"
    cache_dir="$(parse_backup_kv "$plain_bk" "CACHE_DIR")"
    compose_b64="$(parse_backup_kv "$plain_bk" "DOCKER_COMPOSE_B64")"
    pub_url="$(parse_backup_kv "$plain_bk" "PUBLISHED_URL")"
    admin_u="$(parse_backup_kv "$plain_bk" "ADMIN_USER")"
    admin_p="$(parse_backup_kv "$plain_bk" "ADMIN_PASS")"

    info "Backup method: ${method:-unknown} | Published URL: ${pub_url:-<none>}"
    [ -n "$admin_u" ] && info "Saved admin user: $admin_u"
    [ -n "$admin_p" ] && info "Saved admin pass: $admin_p"

    if [ "$method" = "docker" ] && [ -n "$compose_b64" ]; then
        ensure_docker
        local target_dir
        prompt_default target_dir "Target Jellyfin Docker directory" "${install_dir:-$HOME/jellyfin}"
        mkdir -p "$target_dir" "${cfg_dir:-$target_dir/config}" "${cache_dir:-$target_dir/cache}" 2>/dev/null \
            || run_priv mkdir -p "$target_dir" "${cfg_dir:-$target_dir/config}" "${cache_dir:-$target_dir/cache}"
        local tmp_c
        tmp_c="$(make_temp_file)"
        b64_decode_str "$compose_b64" > "$tmp_c"
        cp "$tmp_c" "${target_dir}/docker-compose.yml" 2>/dev/null || run_priv cp "$tmp_c" "${target_dir}/docker-compose.yml"
        (
            cd "$target_dir"
            run_docker_compose up -d
        )
        success "Jellyfin Docker stack restored and started at $target_dir"
    else
        warn "This backup does not contain a Docker Compose stack; use Native Install or review the decrypted details above."
    fi
}

# ------------------------------------------------------------------------------
# Cleanup / Uninstall (Docker, Native & Client)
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

cleanup_jellyfin_firewall() {
    if [ "$HOST_ENV" = "linux-native" ]; then
        if command -v ufw >/dev/null 2>&1; then
            if prompt_yes_no "Remove Jellyfin UFW firewall rules (8096, 8920, 1900, 7359)?" "n"; then
                local rule
                for rule in 8096/tcp 8920/tcp 1900/udp 7359/udp; do
                    run_priv ufw delete allow "$rule" >/dev/null 2>&1 || true
                done
                success "Removed Jellyfin UFW rules."
            fi
        elif command -v firewall-cmd >/dev/null 2>&1 && run_priv firewall-cmd --state >/dev/null 2>&1; then
            if prompt_yes_no "Remove Jellyfin firewalld rules?" "n"; then
                local rule
                for rule in 8096/tcp 8920/tcp 1900/udp 7359/udp; do
                    run_priv firewall-cmd --permanent --remove-port="$rule" >/dev/null 2>&1 || true
                done
                run_priv firewall-cmd --reload >/dev/null 2>&1 || true
                success "Removed Jellyfin firewalld rules."
            fi
        fi
    fi
}

cleanup_docker_server() {
    section "Cleanup / Uninstall Jellyfin Docker Stack"

    local default_dir="$HOME/jellyfin"
    if [ "$HOST_ENV" = "linux-native" ] && [ -d "/opt/jellyfin" ]; then
        default_dir="/opt/jellyfin"
    fi

    local jf_dir
    prompt_default jf_dir "Jellyfin Docker stack directory to remove" "$default_dir"
    if [ ! -d "$jf_dir" ]; then
        warn "Directory not found: $jf_dir"
        cleanup_jellyfin_firewall
        return 0
    fi

    if [ -f "${jf_dir}/docker-compose.yml" ] && prompt_yes_no "Export a backup of docker-compose.yml before deleting?" "y"; then
        BK_INSTALL_METHOD="docker"
        BK_INSTALL_DIR="$jf_dir"
        BK_COMPOSE_FILE="${jf_dir}/docker-compose.yml"
        export_backup
    fi

    if ! prompt_yes_no "Stop container and remove ${jf_dir} (config & cache; your media folders elsewhere will NOT be deleted)?" "n"; then
        info "Docker cleanup cancelled."
        return 0
    fi

    if [ -f "${jf_dir}/docker-compose.yml" ] && check_docker_compose; then
        if prompt_yes_no "Also remove jellyfin/jellyfin Docker images?" "y"; then
            (
                cd "$jf_dir"
                run_docker_compose down --remove-orphans --rmi all
            ) || warn "docker compose down reported warnings."
        else
            (
                cd "$jf_dir"
                run_docker_compose down --remove-orphans
            ) || warn "docker compose down reported warnings."
        fi
    fi

    cleanup_jellyfin_firewall
    remove_dir_safe "$jf_dir"
    success "Jellyfin Docker cleanup complete."
}

cleanup_native_server() {
    section "Cleanup / Uninstall Native Jellyfin Server (${TARGET_PLATFORM})"

    if ! prompt_yes_no "Uninstall native Jellyfin server and remove server config/cache on ${TARGET_PLATFORM}?" "n"; then
        info "Native cleanup cancelled."
        return 0
    fi

    case "$TARGET_PLATFORM" in
        linux)
            if command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files 2>/dev/null | grep -q '^jellyfin\.service'; then
                run_priv systemctl disable --now jellyfin || true
            fi
            if command -v dpkg >/dev/null 2>&1 && dpkg -s jellyfin >/dev/null 2>&1; then
                run_priv apt-get purge -y jellyfin jellyfin-server jellyfin-web jellyfin-ffmpeg* || true
                run_priv rm -f /etc/apt/sources.list.d/jellyfin.list /etc/apt/sources.list.d/jellyfin.sources || true
            fi
            if command -v rpm >/dev/null 2>&1 && rpm -q jellyfin >/dev/null 2>&1; then
                run_priv dnf remove -y jellyfin || run_priv yum remove -y jellyfin || true
            fi
            if command -v pacman >/dev/null 2>&1 && pacman -Qi jellyfin-server >/dev/null 2>&1; then
                run_priv pacman -Rns --noconfirm jellyfin-server jellyfin-web || true
            fi
            remove_dir_safe "/etc/jellyfin"
            remove_dir_safe "/var/lib/jellyfin"
            remove_dir_safe "/var/cache/jellyfin"
            remove_dir_safe "/var/log/jellyfin"
            cleanup_jellyfin_firewall
            ;;
        macos)
            pkill -x Jellyfin 2>/dev/null || pkill -x jellyfin 2>/dev/null || true
            if command -v brew >/dev/null 2>&1 && brew list --cask jellyfin >/dev/null 2>&1; then
                brew uninstall --cask jellyfin || true
            fi
            remove_dir_safe "/Applications/Jellyfin.app"
            remove_dir_safe "$HOME/Library/Application Support/jellyfin"
            remove_dir_safe "$HOME/Library/Caches/jellyfin"
            remove_dir_safe "$HOME/.config/jellyfin"
            remove_dir_safe "$HOME/.local/share/jellyfin"
            ;;
        windows)
            run_ps "Stop-Service -Name 'Jellyfin*' -Force -ErrorAction SilentlyContinue; Stop-Process -Name 'jellyfin*' -Force -ErrorAction SilentlyContinue" >/dev/null 2>&1 || true
            if run_ps "Get-Command winget -ErrorAction SilentlyContinue | Out-Null; if (\$?) { exit 0 } else { exit 1 }" >/dev/null 2>&1; then
                run_ps "winget uninstall --id Jellyfin.Server -e --silent --accept-source-agreements" >/dev/null 2>&1 || true
            fi
            local pf pd localapp
            pf="$(win_get_env_path "ProgramFiles")"
            pd="$(win_get_env_path "ProgramData")"
            localapp="$(win_get_env_path "LOCALAPPDATA")"
            local d ud
            for d in "${pf}\\Jellyfin" "${pd}\\Jellyfin" "${localapp}\\jellyfin"; do
                ud="$(to_unix_path "$d")"
                [ -n "$ud" ] && [ -d "$ud" ] && remove_dir_safe "$ud" || true
            done
            ;;
    esac
    success "Native Jellyfin server cleanup complete."
}

cleanup_client() {
    section "Cleanup / Uninstall Jellyfin Media Player Client (${TARGET_PLATFORM})"

    if ! prompt_yes_no "Uninstall Jellyfin Media Player client on ${TARGET_PLATFORM}?" "n"; then
        return 0
    fi

    case "$TARGET_PLATFORM" in
        linux)
            if command -v flatpak >/dev/null 2>&1 && flatpak info com.github.iwalton3.jellyfin-media-player >/dev/null 2>&1; then
                flatpak uninstall -y --delete-data com.github.iwalton3.jellyfin-media-player || true
            fi
            if command -v dpkg >/dev/null 2>&1 && dpkg -s jellyfin-media-player >/dev/null 2>&1; then
                run_priv apt-get purge -y jellyfin-media-player || true
            fi
            rm -f "$HOME/.local/bin/jellyfin-media-player" 2>/dev/null || true
            remove_dir_safe "$HOME/.local/share/jellyfinmediaplayer"
            ;;
        macos)
            pkill -x "Jellyfin Media Player" 2>/dev/null || pkill -x "Jellyfin" 2>/dev/null || true
            if command -v brew >/dev/null 2>&1 && brew list --cask jellyfin-media-player >/dev/null 2>&1; then
                brew uninstall --cask jellyfin-media-player || true
            fi
            remove_dir_safe "/Applications/Jellyfin Media Player.app"
            remove_dir_safe "$HOME/Library/Application Support/Jellyfin Media Player"
            ;;
        windows)
            run_ps "winget uninstall --id Jellyfin.JellyfinMediaPlayer -e --silent --accept-source-agreements" >/dev/null 2>&1 || true
            ;;
    esac
    success "Jellyfin client cleanup complete."
}

cleanup_menu() {
    section "Jellyfin Cleanup & Uninstall"
    echo "What would you like to uninstall & clean up?"
    echo "  1) Docker Compose Jellyfin Server (containers, images, stack dir)"
    echo "  2) Native Jellyfin Server (${TARGET_PLATFORM})"
    echo "  3) Jellyfin Media Player Client (${TARGET_PLATFORM})"
    echo "  4) Cancel"
    echo ""
    local c_choice
    prompt_default c_choice "Choose [1-4]" "4"
    case "$c_choice" in
        1) cleanup_docker_server ;;
        2) cleanup_native_server ;;
        3) cleanup_client ;;
        4) info "Cancelled." ;;
        *) warn "Invalid selection." ;;
    esac
}

# ------------------------------------------------------------------------------
# Main Menu & Entrypoint
# ------------------------------------------------------------------------------
show_help() {
    cat <<EOF
jellyfin-setup.sh v${SCRIPT_VERSION}
Unified Cross-Platform Jellyfin Media Server & Client Setup Script

Usage:
  ./jellyfin-setup.sh [--help]

Supported Environments:
  - Docker Compose Server: Linux, macOS, Windows (Git Bash / MSYS2 / WSL)
  - Native Server:         Linux (deb/rpm/Arch), macOS, Windows
  - Desktop Client:        Linux, macOS, Windows
EOF
}

main() {
    case "${1:-}" in
        -h|--help)
            show_help
            exit 0
            ;;
        -v|--version)
            echo "jellyfin-setup.sh v${SCRIPT_VERSION}"
            exit 0
            ;;
    esac

    detect_platform

    printf "${C_BOLD}${C_CYAN}"
    echo "============================================================"
    echo "         Jellyfin All-in-One Setup & Backup Tool            "
    echo "============================================================"
    printf "${C_RESET}"
    printf "  Detected Environment: ${C_BOLD}%s${C_RESET} (%s / %s)\n\n" "$HOST_ENV" "$HOST_OS" "$HOST_ARCH"

    if [ "$HOST_ENV" = "windows-wsl" ]; then
        echo "WSL detected. Which environment are you targeting?"
        echo "  1) Windows Host (Docker Desktop / Windows native)"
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
    echo "  1) Setup Jellyfin Server with Docker Compose (Recommended)"
    echo "  2) Setup Jellyfin Server Natively (${TARGET_PLATFORM})"
    echo "  3) Install Jellyfin Media Player Client (${TARGET_PLATFORM})"
    echo "  4) Restore Jellyfin from a Backup File"
    echo "  5) Export Backup of Existing Jellyfin Setup"
    echo "  6) Cleanup / Uninstall Jellyfin"
    echo "  7) Exit"
    echo ""

    local action
    prompt_default action "Select an option [1-7]" "1"

    case "$action" in
        1) setup_docker_server ;;
        2) setup_native_server ;;
        3) install_jellyfin_client ;;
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
