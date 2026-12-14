#!/usr/bin/env bash
# ==============================================================================
# rustdesk-setup.sh
# Unified interactive installer, configurator, and backup tool for RustDesk
# Supports:
#   - VPS / Self-Hosted Server (Docker Compose: hbbs + hbbr)
#   - Client: Linux (Debian/Ubuntu, Fedora/RHEL, openSUSE, Arch, Flatpak/AppImage)
#   - Client: macOS (Homebrew Cask or GitHub DMG for Apple Silicon / Intel)
#   - Client: Windows (via Git Bash / MSYS2 / Cygwin OR WSL)
#   - Encrypted / Plaintext Backup Export & Restore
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

# Active session metadata for backup export
SESSION_MODE=""          # vps | client
BK_SERVER_HOST=""
BK_RELAY_HOST=""
BK_API_SERVER=""
BK_PUBLIC_KEY=""
BK_PRIVATE_KEY=""
BK_CONFIG_STRING=""
BK_NETWORK_MODE=""
BK_REQUIRE_KEY=""
BK_PORTS=""
BK_INSTALL_DIR=""
BK_COMPOSE_FILE=""
BK_DEVICE_ID=""
BK_PERMANENT_PASS=""
BK_DIRECT_IP=""
BK_UNATTENDED=""
BK_TOML_FILE=""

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
    f="$(mktemp "${TMPDIR:-/tmp}/rustdesk-setup.XXXXXX")"
    TEMP_FILES="${TEMP_FILES} ${f}"
    printf '%s' "$f"
}

make_temp_dir() {
    local d
    d="$(mktemp -d "${TMPDIR:-/tmp}/rustdesk-setup-dir.XXXXXX")"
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

reverse_str() {
    local s="$1"
    local out=""
    local i=${#s}
    while [ "$i" -gt 0 ]; do
        i=$((i - 1))
        out="${out}${s:$i:1}"
    done
    printf '%s' "$out"
}

b64_encode_nopad() {
    printf '%s' "$1" | base64 | tr -d '\r\n=' | tr '/+' '_-'
}

b64_encode_file() {
    base64 < "$1" | tr -d '\r\n'
}

b64_decode_str() {
    local s
    s="$(printf '%s' "$1" | tr '_-' '/+')"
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

json_escape() {
    printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

# Encode {"host":...,"relay":...,"key":...,"api":...} -> base64 (no =) -> reversed
encode_rustdesk_config() {
    local host="$1"
    local relay="$2"
    local key="$3"
    local api="${4:-}"
    local json="{"
    local sep=""

    if [ -n "$host" ]; then
        json="${json}${sep}\"host\":\"$(json_escape "$host")\""
        sep=","
    fi
    if [ -n "$relay" ]; then
        json="${json}${sep}\"relay\":\"$(json_escape "$relay")\""
        sep=","
    fi
    if [ -n "$key" ]; then
        json="${json}${sep}\"key\":\"$(json_escape "$key")\""
        sep=","
    fi
    if [ -n "$api" ]; then
        json="${json}${sep}\"api\":\"$(json_escape "$api")\""
    fi
    json="${json}}"

    local b64
    b64="$(b64_encode_nopad "$json")"
    reverse_str "$b64"
}

# Extract a simple string field from JSON without requiring jq
extract_json_field() {
    local json="$1"
    local field="$2"
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$json" "$field" <<'PY' 2>/dev/null || true
import json, sys
try:
    data = json.loads(sys.argv[1])
    val = data.get(sys.argv[2], "")
    if val is None:
        val = ""
    sys.stdout.write(str(val))
except Exception:
    pass
PY
        return 0
    fi

    # POSIX awk fallback for flat JSON objects
    printf '%s' "$json" | awk -v key="\"${field}\"" '
    {
        idx = index($0, key)
        if (idx == 0) exit
        rest = substr($0, idx + length(key))
        sub(/^[[:space:]]*:[[:space:]]*"/, "", rest)
        val = ""
        esc = 0
        for (i = 1; i <= length(rest); i++) {
            c = substr(rest, i, 1)
            if (esc) {
                val = val c
                esc = 0
            } else if (c == "\\") {
                esc = 1
            } else if (c == "\"") {
                break
            } else {
                val = val c
            }
        }
        printf "%s", val
    }'
}

decode_rustdesk_config() {
    local cfg="$1"
    local rev json
    rev="$(reverse_str "$cfg")"
    json="$(b64_decode_str "$rev")" || return 1
    case "$json" in
        \{*\}) ;;
        *) return 1 ;;
    esac
    DECODED_HOST="$(extract_json_field "$json" "host")"
    DECODED_RELAY="$(extract_json_field "$json" "relay")"
    DECODED_KEY="$(extract_json_field "$json" "key")"
    DECODED_API="$(extract_json_field "$json" "api")"
    return 0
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
        # Last-resort fallback
        pw="Rd$(date +%s)$$!A9x"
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
            *debian*|*ubuntu*|*mint*|*pop*) LINUX_DISTRO="debian" ;;
            *fedora*|*rhel*|*centos*|*rocky*|*alma*) LINUX_DISTRO="fedora" ;;
            *suse*|*opensuse*) LINUX_DISTRO="opensuse" ;;
            *arch*|*manjaro*|*endeavouros*) LINUX_DISTRO="arch" ;;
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

# ------------------------------------------------------------------------------
# GitHub Release Fetcher (no jq required)
# ------------------------------------------------------------------------------
fetch_latest_release_json() {
    local json=""
    if command -v curl >/dev/null 2>&1; then
        json="$(curl -fsSL -H "Accept: application/vnd.github+json" "https://api.github.com/repos/rustdesk/rustdesk/releases/latest")"
    elif command -v wget >/dev/null 2>&1; then
        json="$(wget -qO- --header="Accept: application/vnd.github+json" "https://api.github.com/repos/rustdesk/rustdesk/releases/latest")"
    else
        die "Neither curl nor wget is available to download RustDesk."
    fi
    printf '%s' "$json"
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

# ------------------------------------------------------------------------------
# RustDesk2.toml Updater
# ------------------------------------------------------------------------------
# Safely sets/updates rendezvous_server and [options] keys while preserving
# existing unrelated settings in RustDesk2.toml.
update_rustdesk_toml() {
    local file="$1"
    local host="$2"
    local relay="$3"
    local key="$4"
    local api="${5:-}"
    local direct_ip="${6:-}"

    local parent_dir tmp_file
    parent_dir="$(dirname "$file")"
    if [ ! -d "$parent_dir" ]; then
        mkdir -p "$parent_dir" 2>/dev/null || run_priv mkdir -p "$parent_dir"
    fi

    tmp_file="$(make_temp_file)"
    if [ -f "$file" ]; then
        cp "$file" "$tmp_file" 2>/dev/null || run_priv cp "$file" "$tmp_file"
    else
        : > "$tmp_file"
    fi

    local out_file
    out_file="$(make_temp_file)"

    awk -v q="'" -v host="$host" -v relay="$relay" -v key="$key" -v api="$api" -v direct="$direct_ip" '
    BEGIN {
        in_options = 0
        seen_options = 0
        seen_rend = 0
        seen_custom_rend = 0
        seen_relay = 0
        seen_key = 0
        seen_api = 0
        seen_direct = 0
    }
    function emit_missing_options() {
        if (host != "" && !seen_custom_rend) print "custom-rendezvous-server = " q host q
        if (relay != "" && !seen_relay)      print "relay-server = " q relay q
        if (key != "" && !seen_key)          print "key = " q key q
        if (api != "" && !seen_api)          print "api-server = " q api q
        if (direct != "" && !seen_direct)    print "direct-server = " q direct q
    }
    /^\[.*\]/ {
        if (in_options) {
            emit_missing_options()
            in_options = 0
        }
        if ($0 ~ /^\[options\][[:space:]]*$/) {
            if (!seen_rend && host != "") {
                print "rendezvous_server = " q host ":21116" q
                seen_rend = 1
            }
            in_options = 1
            seen_options = 1
        }
        print $0
        next
    }
    {
        if (!in_options && $0 ~ /^rendezvous_server[[:space:]]*=/ && host != "") {
            print "rendezvous_server = " q host ":21116" q
            seen_rend = 1
            next
        }
        if (in_options) {
            if ($0 ~ /^custom-rendezvous-server[[:space:]]*=/ && host != "") {
                print "custom-rendezvous-server = " q host q
                seen_custom_rend = 1
                next
            }
            if ($0 ~ /^relay-server[[:space:]]*=/ && relay != "") {
                print "relay-server = " q relay q
                seen_relay = 1
                next
            }
            if ($0 ~ /^key[[:space:]]*=/ && key != "") {
                print "key = " q key q
                seen_key = 1
                next
            }
            if ($0 ~ /^api-server[[:space:]]*=/ && api != "") {
                print "api-server = " q api q
                seen_api = 1
                next
            }
            if ($0 ~ /^direct-server[[:space:]]*=/ && direct != "") {
                print "direct-server = " q direct q
                seen_direct = 1
                next
            }
        }
        print $0
    }
    END {
        if (!seen_rend && host != "" && !seen_options) {
            print "rendezvous_server = " q host ":21116" q
            seen_rend = 1
        }
        if (!seen_options) {
            print ""
            print "[options]"
            emit_missing_options()
        } else if (in_options) {
            emit_missing_options()
        }
    }' "$tmp_file" > "$out_file"

    if [ -w "$parent_dir" ] && { [ ! -e "$file" ] || [ -w "$file" ]; }; then
        cp "$out_file" "$file"
    else
        run_priv cp "$out_file" "$file"
    fi
}

read_toml_option() {
    local file="$1"
    local opt_key="$2"
    [ -f "$file" ] || return 0
    awk -v k="$opt_key" -v q="'" '
    $0 ~ "^" k "[[:space:]]*=" {
        sub(/^[^=]*=[[:space:]]*/, "")
        re = "^[" q "\"]|[" q "\"][[:space:]]*$"
        gsub(re, "")
        print
        exit
    }' "$file" 2>/dev/null || true
}

# ------------------------------------------------------------------------------
# VPS / Docker Compose Server Setup
# ------------------------------------------------------------------------------
detect_public_ip() {
    local ip=""
    if command -v curl >/dev/null 2>&1; then
        ip="$(curl -fsSL --max-time 4 https://api.ipify.org 2>/dev/null || curl -fsSL --max-time 4 https://ifconfig.me 2>/dev/null || true)"
    elif command -v wget >/dev/null 2>&1; then
        ip="$(wget -qO- --timeout=4 https://api.ipify.org 2>/dev/null || true)"
    fi
    ip="$(trim "$ip")"
    printf '%s' "$ip"
}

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

ensure_docker_vps() {
    if check_docker_compose; then
        success "Docker & Compose found ($DOCKER_COMPOSE_CMD)."
        return 0
    fi

    if [ "$HOST_ENV" != "linux-native" ]; then
        die "Docker / Docker Compose not found. Please install Docker Desktop first."
    fi

    warn "Docker and/or Docker Compose v2 is not installed."
    if ! prompt_yes_no "Install Docker Engine & Compose plugin automatically using get.docker.com?" "y"; then
        die "Docker is required for VPS deployment."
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

configure_vps_firewall() {
    local p_nat="$1" p_id="$2" p_relay="$3" include_ws="$4" p_ws1="$5" p_ws2="$6"

    if command -v ufw >/dev/null 2>&1; then
        local ufw_status
        ufw_status="$(run_priv ufw status 2>/dev/null | head -n 1 || true)"
        info "UFW detected ($ufw_status)."
        if prompt_yes_no "Open RustDesk ports in UFW?" "y"; then
            run_priv ufw allow "${p_nat}/tcp" comment "RustDesk NAT test"
            run_priv ufw allow "${p_id}/tcp" comment "RustDesk hbbs ID"
            run_priv ufw allow "${p_id}/udp" comment "RustDesk hbbs UDP"
            run_priv ufw allow "${p_relay}/tcp" comment "RustDesk hbbr relay"
            if [ "$include_ws" = "yes" ]; then
                run_priv ufw allow "${p_ws1}/tcp" comment "RustDesk WebSocket hbbs"
                run_priv ufw allow "${p_ws2}/tcp" comment "RustDesk WebSocket hbbr"
            fi
            success "UFW rules added."
        fi
    elif command -v firewall-cmd >/dev/null 2>&1 && run_priv firewall-cmd --state >/dev/null 2>&1; then
        info "firewalld is active."
        if prompt_yes_no "Open RustDesk ports in firewalld?" "y"; then
            run_priv firewall-cmd --permanent --add-port="${p_nat}/tcp"
            run_priv firewall-cmd --permanent --add-port="${p_id}/tcp"
            run_priv firewall-cmd --permanent --add-port="${p_id}/udp"
            run_priv firewall-cmd --permanent --add-port="${p_relay}/tcp"
            if [ "$include_ws" = "yes" ]; then
                run_priv firewall-cmd --permanent --add-port="${p_ws1}/tcp"
                run_priv firewall-cmd --permanent --add-port="${p_ws2}/tcp"
            fi
            run_priv firewall-cmd --reload
            success "firewalld rules added."
        fi
    else
        info "No active UFW/firewalld detected. Remember to open ports in your cloud security group!"
    fi
}

setup_vps() {
    section "RustDesk VPS / Relay Server Setup (Docker Compose)"

    if [ "$HOST_OS" != "linux" ]; then
        warn "You are running on $HOST_OS. VPS relay servers normally run on Linux."
        prompt_yes_no "Continue with Docker Compose server setup anyway?" "n" || return 0
    fi

    ensure_docker_vps

    local default_dir="/opt/rustdesk"
    if [ "$(id -u)" -ne 0 ] && [ -z "$SUDO_CMD" ]; then
        default_dir="$HOME/rustdesk"
    fi

    local install_dir server_host net_mode require_key include_ws="no"
    local p_nat="21115" p_id="21116" p_relay="21117" p_ws1="21118" p_ws2="21119"
    local auto_ip

    prompt_default install_dir "Installation directory" "$default_dir"

    auto_ip="$(detect_public_ip)"
    prompt_default server_host "Public domain or IP address of this VPS" "${auto_ip:-your-server-ip}"

    if [ "$HOST_OS" = "linux" ]; then
        echo ""
        echo "Docker network mode:"
        echo "  1) host   (Recommended on Linux VPS - preserves real client IPs)"
        echo "  2) bridge (Explicit port mapping)"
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

    if prompt_yes_no "Enforce public key authentication (-k _)? (Recommended)" "y"; then
        require_key="yes"
    else
        require_key="no"
    fi

    if [ "$net_mode" = "bridge" ]; then
        if prompt_yes_no "Customize default ports (21115, 21116, 21117)?" "n"; then
            prompt_default p_nat "NAT test TCP port" "21115"
            prompt_default p_id "ID server TCP/UDP port" "21116"
            prompt_default p_relay "Relay server TCP port" "21117"
        fi
    fi

    if prompt_yes_no "Enable WebSocket / Web Client ports (21118, 21119)?" "n"; then
        include_ws="yes"
        if [ "$net_mode" = "bridge" ]; then
            prompt_default p_ws1 "hbbs WebSocket port" "21118"
            prompt_default p_ws2 "hbbr WebSocket port" "21119"
        fi
    fi

    local relay_arg="${server_host}:${p_relay}"
    local hbbs_cmd="hbbs -r ${relay_arg}"
    local hbbr_cmd="hbbr"
    if [ "$require_key" = "yes" ]; then
        hbbs_cmd="${hbbs_cmd} -k _"
        hbbr_cmd="${hbbr_cmd} -k _"
    fi

    local data_dir="${install_dir}/data"
    local compose_file="${install_dir}/docker-compose.yml"

    mkdir -p "$data_dir" 2>/dev/null || run_priv mkdir -p "$data_dir"

    # Optional: restore existing keypair before first start
    if [ ! -f "${data_dir}/id_ed25519" ] && prompt_yes_no "Import an existing id_ed25519 keypair instead of generating a new one?" "n"; then
        local existing_priv existing_pub
        prompt_default existing_priv "Path to existing id_ed25519 private key" ""
        prompt_default existing_pub "Path to existing id_ed25519.pub public key" ""
        if [ -f "$existing_priv" ] && [ -f "$existing_pub" ]; then
            cp "$existing_priv" "${data_dir}/id_ed25519" 2>/dev/null || run_priv cp "$existing_priv" "${data_dir}/id_ed25519"
            cp "$existing_pub" "${data_dir}/id_ed25519.pub" 2>/dev/null || run_priv cp "$existing_pub" "${data_dir}/id_ed25519.pub"
            chmod 600 "${data_dir}/id_ed25519" 2>/dev/null || run_priv chmod 600 "${data_dir}/id_ed25519"
            success "Existing keypair imported."
        else
            warn "Key files not found; new keys will be generated."
        fi
    fi

    local tmp_compose
    tmp_compose="$(make_temp_file)"

    if [ "$net_mode" = "host" ]; then
        cat > "$tmp_compose" <<EOF
services:
  hbbs:
    container_name: hbbs
    image: rustdesk/rustdesk-server:latest
    command: ${hbbs_cmd}
    volumes:
      - ./data:/root
    network_mode: "host"
    depends_on:
      - hbbr
    restart: unless-stopped

  hbbr:
    container_name: hbbr
    image: rustdesk/rustdesk-server:latest
    command: ${hbbr_cmd}
    volumes:
      - ./data:/root
    network_mode: "host"
    restart: unless-stopped
EOF
    else
        cat > "$tmp_compose" <<EOF
networks:
  rustdesk-net:
    driver: bridge

services:
  hbbs:
    container_name: hbbs
    image: rustdesk/rustdesk-server:latest
    command: ${hbbs_cmd}
    volumes:
      - ./data:/root
    ports:
      - "${p_nat}:21115"
      - "${p_id}:21116"
      - "${p_id}:21116/udp"
EOF
        if [ "$include_ws" = "yes" ]; then
            cat >> "$tmp_compose" <<EOF
      - "${p_ws1}:21118"
EOF
        fi
        cat >> "$tmp_compose" <<EOF
    networks:
      - rustdesk-net
    depends_on:
      - hbbr
    restart: unless-stopped

  hbbr:
    container_name: hbbr
    image: rustdesk/rustdesk-server:latest
    command: ${hbbr_cmd}
    volumes:
      - ./data:/root
    ports:
      - "${p_relay}:21117"
EOF
        if [ "$include_ws" = "yes" ]; then
            cat >> "$tmp_compose" <<EOF
      - "${p_ws2}:21119"
EOF
        fi
        cat >> "$tmp_compose" <<EOF
    networks:
      - rustdesk-net
    restart: unless-stopped
EOF
    fi

    cp "$tmp_compose" "$compose_file" 2>/dev/null || run_priv cp "$tmp_compose" "$compose_file"
    success "Created $compose_file"

    if [ "$HOST_ENV" = "linux-native" ]; then
        configure_vps_firewall "$p_nat" "$p_id" "$p_relay" "$include_ws" "$p_ws1" "$p_ws2"
    fi

    info "Pulling images and starting RustDesk server containers..."
    (
        cd "$install_dir"
        run_docker_compose pull
        run_docker_compose up -d
    )

    info "Waiting for key generation (${data_dir}/id_ed25519.pub)..."
    local waited=0
    while [ ! -f "${data_dir}/id_ed25519.pub" ] && [ "$waited" -lt 25 ]; do
        sleep 1
        waited=$((waited + 1))
    done

    local pub_key="" priv_key=""
    if [ -f "${data_dir}/id_ed25519.pub" ]; then
        pub_key="$(trim "$(cat "${data_dir}/id_ed25519.pub" 2>/dev/null || run_priv cat "${data_dir}/id_ed25519.pub")")"
    else
        warn "id_ed25519.pub not found yet. Check logs with: cd ${install_dir} && ${DOCKER_COMPOSE_CMD} logs"
    fi
    if [ -f "${data_dir}/id_ed25519" ]; then
        priv_key="$(trim "$(cat "${data_dir}/id_ed25519" 2>/dev/null || run_priv cat "${data_dir}/id_ed25519")")"
    fi

    local relay_client="$server_host"
    if [ "$p_relay" != "21117" ]; then
        relay_client="${server_host}:${p_relay}"
    fi
    local id_client="$server_host"
    if [ "$p_id" != "21116" ]; then
        id_client="${server_host}:${p_id}"
    fi

    local cfg_str=""
    if [ -n "$pub_key" ]; then
        cfg_str="$(encode_rustdesk_config "$id_client" "$relay_client" "$pub_key" "")"
    fi

    # Record session metadata for backup
    SESSION_MODE="vps"
    BK_SERVER_HOST="$id_client"
    BK_RELAY_HOST="$relay_client"
    BK_API_SERVER=""
    BK_PUBLIC_KEY="$pub_key"
    BK_PRIVATE_KEY="$priv_key"
    BK_CONFIG_STRING="$cfg_str"
    BK_NETWORK_MODE="$net_mode"
    BK_REQUIRE_KEY="$require_key"
    BK_PORTS="nat=${p_nat}/tcp,id=${p_id}/tcp+udp,relay=${p_relay}/tcp,ws=${include_ws}(${p_ws1},${p_ws2})"
    BK_INSTALL_DIR="$install_dir"
    BK_COMPOSE_FILE="$compose_file"

    section "VPS Setup Complete"
    printf "  ${C_BOLD}Install Dir:${C_RESET}    %s\n" "$install_dir"
    printf "  ${C_BOLD}ID Server:${C_RESET}      %s\n" "$id_client"
    printf "  ${C_BOLD}Relay Server:${C_RESET}   %s\n" "$relay_client"
    printf "  ${C_BOLD}Public Key:${C_RESET}     %s\n" "${pub_key:-<pending>}"
    if [ -n "$cfg_str" ]; then
        printf "  ${C_BOLD}Config String:${C_RESET}  %s\n" "$cfg_str"
        printf "\n  ${C_DIM}Clients can run this script and paste the Config String above.${C_RESET}\n"
    fi
    printf "\n  ${C_YELLOW}Cloud Firewall Reminder:${C_RESET} Ensure TCP %s,%s,%s and UDP %s are open inbound.\n\n" "$p_nat" "$p_id" "$p_relay" "$p_id"

    if prompt_yes_no "Export a backup file (includes keys & config string)?" "y"; then
        export_backup
    fi
}

# ------------------------------------------------------------------------------
# Client Detection, Installation & Service Management
# ------------------------------------------------------------------------------
find_client_binary() {
    case "$TARGET_PLATFORM" in
        linux)
            if command -v rustdesk >/dev/null 2>&1; then
                command -v rustdesk
            elif [ -x /usr/bin/rustdesk ]; then
                printf '/usr/bin/rustdesk'
            elif [ -x /opt/rustdesk/rustdesk ]; then
                printf '/opt/rustdesk/rustdesk'
            fi
            ;;
        macos)
            if [ -x "/Applications/RustDesk.app/Contents/MacOS/rustdesk" ]; then
                printf '/Applications/RustDesk.app/Contents/MacOS/rustdesk'
            elif [ -x "/Applications/RustDesk.app/Contents/MacOS/RustDesk" ]; then
                printf '/Applications/RustDesk.app/Contents/MacOS/RustDesk'
            fi
            ;;
        windows)
            local pf pf86 localapp unix_p
            pf="$(win_get_env_path "ProgramFiles")"
            pf86="$(win_get_env_path "ProgramFiles(x86)")"
            localapp="$(win_get_env_path "LOCALAPPDATA")"
            for cand in "${pf}\\RustDesk\\rustdesk.exe" "${pf86}\\RustDesk\\rustdesk.exe" "${localapp}\\Programs\\RustDesk\\rustdesk.exe"; do
                unix_p="$(to_unix_path "$cand")"
                if [ -n "$unix_p" ] && [ -f "$unix_p" ]; then
                    printf '%s' "$cand"
                    return 0
                fi
            done
            ;;
    esac
}

install_client_linux() {
    local rel_json url tmp_dir pkg_file
    rel_json="$(fetch_latest_release_json)"
    tmp_dir="$(make_temp_dir)"

    case "$LINUX_DISTRO" in
        debian)
            if [ "$HOST_ARCH" = "aarch64" ]; then
                url="$(find_release_asset_url "$rel_json" 'aarch64\.deb$')"
            else
                url="$(find_release_asset_url "$rel_json" 'x86_64\.deb$')"
            fi
            [ -n "$url" ] || die "Could not find .deb package in latest RustDesk release."
            pkg_file="${tmp_dir}/$(basename "$url")"
            download_file "$url" "$pkg_file"
            run_priv apt-get update
            run_priv apt-get install -y "$pkg_file"
            ;;
        fedora|opensuse)
            if [ "$HOST_ARCH" = "aarch64" ]; then
                url="$(find_release_asset_url "$rel_json" 'aarch64\.rpm$')"
            else
                url="$(find_release_asset_url "$rel_json" 'x86_64\.rpm$')"
            fi
            [ -n "$url" ] || die "Could not find .rpm package in latest RustDesk release."
            pkg_file="${tmp_dir}/$(basename "$url")"
            download_file "$url" "$pkg_file"
            if command -v dnf >/dev/null 2>&1; then
                run_priv dnf install -y "$pkg_file"
            elif command -v yum >/dev/null 2>&1; then
                run_priv yum install -y "$pkg_file"
            elif command -v zypper >/dev/null 2>&1; then
                run_priv zypper --non-interactive install --allow-unsigned-rpm "$pkg_file"
            else
                die "No supported RPM package manager found."
            fi
            ;;
        arch)
            if command -v yay >/dev/null 2>&1; then
                yay -S --noconfirm rustdesk-bin
            elif command -v paru >/dev/null 2>&1; then
                paru -S --noconfirm rustdesk-bin
            elif command -v flatpak >/dev/null 2>&1; then
                flatpak install -y flathub com.rustdesk.RustDesk
            else
                die "On Arch, please install yay/paru (for rustdesk-bin) or flatpak."
            fi
            ;;
        *)
            if command -v flatpak >/dev/null 2>&1; then
                info "Installing via Flatpak..."
                flatpak install -y flathub com.rustdesk.RustDesk
            else
                if [ "$HOST_ARCH" = "aarch64" ]; then
                    url="$(find_release_asset_url "$rel_json" 'aarch64\.AppImage$')"
                else
                    url="$(find_release_asset_url "$rel_json" 'x86_64\.AppImage$')"
                fi
                [ -n "$url" ] || die "Could not find AppImage for your architecture."
                mkdir -p "$HOME/.local/bin"
                download_file "$url" "$HOME/.local/bin/rustdesk"
                chmod +x "$HOME/.local/bin/rustdesk"
                success "Installed AppImage to $HOME/.local/bin/rustdesk"
            fi
            ;;
    esac
}

install_client_macos() {
    if command -v brew >/dev/null 2>&1; then
        info "Homebrew detected. Installing RustDesk cask..."
        if brew install --cask rustdesk; then
            success "RustDesk installed via Homebrew."
            return 0
        fi
        warn "Homebrew install failed; falling back to GitHub DMG."
    fi

    local rel_json url tmp_dir dmg_file mount_pt
    rel_json="$(fetch_latest_release_json)"
    if [ "$HOST_ARCH" = "aarch64" ]; then
        url="$(find_release_asset_url "$rel_json" 'aarch64\.dmg$')"
    else
        url="$(find_release_asset_url "$rel_json" 'x86_64\.dmg$')"
    fi
    [ -n "$url" ] || die "Could not find macOS .dmg in latest RustDesk release."

    tmp_dir="$(make_temp_dir)"
    dmg_file="${tmp_dir}/$(basename "$url")"
    mount_pt="${tmp_dir}/mnt"
    mkdir -p "$mount_pt"

    download_file "$url" "$dmg_file"
    info "Mounting DMG..."
    hdiutil attach "$dmg_file" -mountpoint "$mount_pt" -nobrowse -quiet
    if [ -d "/Applications/RustDesk.app" ]; then
        rm -rf "/Applications/RustDesk.app" 2>/dev/null || run_priv rm -rf "/Applications/RustDesk.app"
    fi
    cp -R "${mount_pt}/RustDesk.app" "/Applications/" 2>/dev/null || run_priv cp -R "${mount_pt}/RustDesk.app" "/Applications/"
    hdiutil detach "$mount_pt" -quiet || true
    xattr -dr com.apple.quarantine "/Applications/RustDesk.app" 2>/dev/null || true
    success "Installed /Applications/RustDesk.app"
}

install_client_windows() {
    if run_ps "Get-Command winget -ErrorAction SilentlyContinue | Out-Null; if (\$?) { exit 0 } else { exit 1 }" >/dev/null 2>&1; then
        info "Installing RustDesk via winget..."
        if run_ps "winget install --id RustDesk.RustDesk -e --accept-package-agreements --accept-source-agreements --silent"; then
            success "RustDesk installed via winget."
            return 0
        fi
        warn "winget install did not complete cleanly; falling back to GitHub installer."
    fi

    local rel_json url tmp_dir inst_unix inst_win
    rel_json="$(fetch_latest_release_json)"
    if [ "$HOST_ARCH" = "aarch64" ]; then
        url="$(find_release_asset_url "$rel_json" 'aarch64.*\.(msi|exe)$')"
    else
        url="$(find_release_asset_url "$rel_json" 'x86_64.*\.(msi|exe)$')"
    fi
    [ -n "$url" ] || die "Could not find Windows installer in latest RustDesk release."

    local win_temp unix_temp
    win_temp="$(win_get_env_path "TEMP")"
    unix_temp="$(to_unix_path "$win_temp")"
    inst_unix="${unix_temp}/$(basename "$url")"
    inst_win="${win_temp}\\$(basename "$url")"

    download_file "$url" "$inst_unix"

    case "$url" in
        *.msi)
            win_run_elevated "msiexec.exe" "/i \"${inst_win}\" /qn /norestart"
            ;;
        *)
            win_run_elevated "$inst_win" "--silent-install"
            ;;
    esac
    sleep 3
    success "Windows installer completed."
}

stop_client_service() {
    case "$TARGET_PLATFORM" in
        linux)
            if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet rustdesk 2>/dev/null; then
                run_priv systemctl stop rustdesk || true
            fi
            pkill -x rustdesk 2>/dev/null || run_priv pkill -x rustdesk 2>/dev/null || true
            sleep 1
            ;;
        macos)
            pkill -x RustDesk 2>/dev/null || pkill -x rustdesk 2>/dev/null || true
            ;;
        windows)
            run_ps "Stop-Service -Name 'RustDesk' -Force -ErrorAction SilentlyContinue; Stop-Process -Name 'rustdesk' -Force -ErrorAction SilentlyContinue" >/dev/null 2>&1 || true
            ;;
    esac
}

start_client_service() {
    local want_service="$1"
    case "$TARGET_PLATFORM" in
        linux)
            if [ "$want_service" = "yes" ] && command -v systemctl >/dev/null 2>&1; then
                if systemctl list-unit-files | grep -q '^rustdesk\.service'; then
                    run_priv systemctl enable --now rustdesk || true
                    success "Linux rustdesk systemd service enabled & started."
                else
                    warn "rustdesk.service unit not found; start RustDesk manually or install via .deb/.rpm."
                fi
            fi
            ;;
        macos)
            if [ "$want_service" = "yes" ]; then
                info "On macOS, open RustDesk and grant Screen Recording & Accessibility permissions."
                if prompt_yes_no "Open macOS Privacy settings (Screen Recording & Accessibility) now?" "y"; then
                    open "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture" 2>/dev/null || true
                    open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility" 2>/dev/null || true
                fi
            fi
            open -a "/Applications/RustDesk.app" 2>/dev/null || true
            ;;
        windows)
            if [ "$want_service" = "yes" ]; then
                win_run_elevated "sc.exe" "config RustDesk start= auto" >/dev/null 2>&1 || true
                win_run_elevated "sc.exe" "start RustDesk" >/dev/null 2>&1 || true
                success "Windows RustDesk service set to auto-start."
            fi
            ;;
    esac
}

run_client_cli() {
    local bin="$1"
    shift
    case "$TARGET_PLATFORM" in
        linux)
            if [ -n "$SUDO_CMD" ]; then
                "$SUDO_CMD" "$bin" "$@" >/dev/null 2>&1 || "$bin" "$@" >/dev/null 2>&1 || true
            else
                "$bin" "$@" >/dev/null 2>&1 || true
            fi
            ;;
        macos)
            "$bin" "$@" >/dev/null 2>&1 || true
            ;;
        windows)
            local joined="" a
            for a in "$@"; do
                joined="${joined} \"${a}\""
            done
            win_run_elevated "$bin" "$(trim "$joined")" >/dev/null 2>&1 || true
            ;;
    esac
}

get_client_device_id() {
    local bin="$1"
    local id=""
    [ -n "$bin" ] || return 0
    case "$TARGET_PLATFORM" in
        linux|macos)
            id="$("$bin" --get-id 2>/dev/null || true)"
            ;;
        windows)
            id="$(run_ps "& '${bin}' --get-id" 2>/dev/null || true)"
            ;;
    esac
    id="$(trim "$(strip_cr "$id")")"
    printf '%s' "$id"
}

get_real_linux_user_home() {
    if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
        local h=""
        if command -v getent >/dev/null 2>&1; then
            h="$(getent passwd "$SUDO_USER" | cut -d: -f6 || true)"
        fi
        if [ -z "$h" ]; then
            h="$(eval printf '%s' "~$SUDO_USER" 2>/dev/null || true)"
        fi
        [ -n "$h" ] && printf '%s' "$h"
    else
        printf '%s' "$HOME"
    fi
}

get_client_toml_paths() {
    case "$TARGET_PLATFORM" in
        linux)
            local user_home
            user_home="$(get_real_linux_user_home)"
            printf '%s\n' "${user_home}/.config/rustdesk/RustDesk2.toml"
            if [ -n "$HOME" ] && [ "$HOME" != "$user_home" ] && [ "$HOME" != "/root" ]; then
                printf '%s\n' "$HOME/.config/rustdesk/RustDesk2.toml"
            fi
            if [ "$(id -u)" -eq 0 ] || [ -n "$SUDO_CMD" ]; then
                printf '%s\n' "/root/.config/rustdesk/RustDesk2.toml"
            fi
            if command -v flatpak >/dev/null 2>&1 && flatpak info com.rustdesk.RustDesk >/dev/null 2>&1; then
                printf '%s\n' "${user_home}/.var/app/com.rustdesk.RustDesk/config/rustdesk/RustDesk2.toml"
            fi
            ;;
        macos)
            printf '%s\n' "$HOME/Library/Preferences/com.carriez.RustDesk/RustDesk2.toml"
            printf '%s\n' "/Library/Preferences/com.carriez.RustDesk/RustDesk2.toml"
            ;;
        windows)
            local appdata unix_appdata
            appdata="$(win_get_env_path "APPDATA")"
            unix_appdata="$(to_unix_path "$appdata")"
            if [ -n "$unix_appdata" ]; then
                printf '%s\n' "${unix_appdata}/RustDesk/config/RustDesk2.toml"
            fi
            local svc_win="C:\\Windows\\ServiceProfiles\\LocalService\\AppData\\Roaming\\RustDesk\\config\\RustDesk2.toml"
            local svc_unix
            svc_unix="$(to_unix_path "$svc_win")"
            if [ -n "$svc_unix" ] && [ -d "$(dirname "$(dirname "$svc_unix")")" ]; then
                printf '%s\n' "$svc_unix"
            fi
            ;;
    esac
}

apply_client_settings() {
    local host="$1"
    local relay="$2"
    local key="$3"
    local api="$4"
    local direct_ip="$5"
    local perm_pass="$6"
    local want_service="$7"
    local cfg_str="$8"

    local bin
    bin="$(find_client_binary || true)"

    stop_client_service

    if [ -n "$bin" ]; then
        if [ -n "$cfg_str" ]; then
            info "Applying config string via RustDesk CLI..."
            # Re-encode with URL-safe Base64 so RustDesk's URL_SAFE_NO_PAD parser always accepts it
            local cli_cfg="$cfg_str"
            if [ -n "$host" ] && [ -n "$key" ]; then
                cli_cfg="$(encode_rustdesk_config "$host" "${relay:-$host}" "$key" "$api")"
            fi
            run_client_cli "$bin" --config "$cli_cfg"
        fi
        if [ -n "$perm_pass" ]; then
            info "Setting permanent unattended access password..."
            run_client_cli "$bin" --password "$perm_pass"
        fi
    else
        warn "RustDesk binary not found; skipped CLI --config / --password invocation."
    fi

    # Update RustDesk2.toml across user and system service locations (after CLI calls so it cannot be overwritten)
    local first_toml="" p
    while IFS= read -r p; do
        [ -n "$p" ] || continue
        if [ -n "$host" ] || [ -n "$relay" ] || [ -n "$key" ] || [ -n "$api" ] || [ -n "$direct_ip" ]; then
            if [ -w "$(dirname "$p")" ] || [ -w "$(dirname "$(dirname "$p")")" ] 2>/dev/null || [ "$TARGET_PLATFORM" != "linux" ] || [ -n "$SUDO_CMD" ]; then
                update_rustdesk_toml "$p" "$host" "$relay" "$key" "$api" "$direct_ip" || warn "Could not update $p (permissions?)"
                if [ "$TARGET_PLATFORM" = "linux" ] && [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
                    local real_home
                    real_home="$(get_real_linux_user_home)"
                    case "$p" in
                        "${real_home}"/*)
                            chown -R "${SUDO_USER}:" "$(dirname "$p")" 2>/dev/null || true
                            ;;
                    esac
                fi
                if [ -z "$first_toml" ] && [ -f "$p" ]; then
                    first_toml="$p"
                fi
            fi
        elif [ -z "$first_toml" ] && [ -f "$p" ]; then
            first_toml="$p"
        fi
    done <<EOF
$(get_client_toml_paths)
EOF

    # On Windows, ensure the LocalService RustDesk2.toml also receives the config
    if [ "$TARGET_PLATFORM" = "windows" ] && [ -n "$first_toml" ] && [ -f "$first_toml" ] && { [ -n "$host" ] || [ -n "$relay" ] || [ -n "$key" ]; }; then
        local win_user_toml esc_user_toml
        win_user_toml="$(to_win_path "$first_toml")"
        esc_user_toml="$(printf '%s' "$win_user_toml" | sed "s/'/''/g")"
        local svc_dir="C:\\Windows\\ServiceProfiles\\LocalService\\AppData\\Roaming\\RustDesk\\config"
        if ! win_is_admin; then
            run_ps "Start-Process -FilePath 'cmd.exe' -ArgumentList '/c if not exist \"${svc_dir}\" mkdir \"${svc_dir}\" & copy /Y \"${esc_user_toml}\" \"${svc_dir}\\RustDesk2.toml\"' -Verb RunAs -Wait" >/dev/null 2>&1 || true
        else
            run_ps "New-Item -ItemType Directory -Force -Path '${svc_dir}' | Out-Null; Copy-Item -Force -Path '${esc_user_toml}' -Destination '${svc_dir}\\RustDesk2.toml'" >/dev/null 2>&1 || true
        fi
    fi

    start_client_service "$want_service"

    local dev_id=""
    if [ -n "$bin" ]; then
        sleep 1
        dev_id="$(get_client_device_id "$bin" || true)"
    fi

    SESSION_MODE="client"
    BK_SERVER_HOST="$host"
    BK_RELAY_HOST="$relay"
    BK_API_SERVER="$api"
    BK_PUBLIC_KEY="$key"
    BK_PRIVATE_KEY=""
    BK_CONFIG_STRING="$cfg_str"
    BK_DEVICE_ID="$dev_id"
    BK_PERMANENT_PASS="$perm_pass"
    BK_DIRECT_IP="$direct_ip"
    BK_UNATTENDED="$want_service"
    BK_TOML_FILE="$first_toml"

    section "Client Setup Complete"
    printf "  ${C_BOLD}Platform:${C_RESET}       %s (%s)\n" "$TARGET_PLATFORM" "$HOST_ARCH"
    [ -n "$dev_id" ]    && printf "  ${C_BOLD}Device ID:${C_RESET}      %s\n" "$dev_id"
    [ -n "$host" ]      && printf "  ${C_BOLD}ID Server:${C_RESET}      %s\n" "$host"
    [ -n "$relay" ]     && printf "  ${C_BOLD}Relay Server:${C_RESET}   %s\n" "$relay"
    [ -n "$api" ]       && printf "  ${C_BOLD}API Server:${C_RESET}     %s\n" "$api"
    [ -n "$key" ]       && printf "  ${C_BOLD}Public Key:${C_RESET}     %s\n" "$key"
    [ -n "$perm_pass" ] && printf "  ${C_BOLD}Permanent Pass:${C_RESET} %s\n" "$perm_pass"
    [ -n "$first_toml" ] && printf "  ${C_BOLD}Config File:${C_RESET}    %s\n" "$first_toml"
    echo ""
}

setup_client() {
    section "RustDesk Client Setup ($TARGET_PLATFORM / $HOST_ARCH)"

    local existing_bin
    existing_bin="$(find_client_binary || true)"
    if [ -n "$existing_bin" ]; then
        info "RustDesk is already installed at: $existing_bin"
        if prompt_yes_no "Reinstall / update RustDesk to latest release?" "n"; then
            case "$TARGET_PLATFORM" in
                linux)   install_client_linux ;;
                macos)   install_client_macos ;;
                windows) install_client_windows ;;
            esac
        fi
    else
        if prompt_yes_no "Install RustDesk client now?" "y"; then
            case "$TARGET_PLATFORM" in
                linux)   install_client_linux ;;
                macos)   install_client_macos ;;
                windows) install_client_windows ;;
            esac
        fi
    fi

    echo ""
    echo "How would you like to configure the server settings?"
    echo "  1) Paste a RustDesk Config String (generated by VPS setup)"
    echo "  2) Enter ID Server, Relay Server, and Public Key manually"
    echo "  3) Skip server configuration (keep current / public servers)"
    local cfg_mode
    prompt_default cfg_mode "Choose option [1-3]" "1"

    local host="" relay="" key="" api="" cfg_str=""
    case "$cfg_mode" in
        1)
            while true; do
                prompt_default cfg_str "Paste RustDesk Config String" ""
                if [ -z "$cfg_str" ]; then
                    warn "Empty config string; skipping server config."
                    break
                fi
                if decode_rustdesk_config "$cfg_str"; then
                    host="$DECODED_HOST"
                    relay="${DECODED_RELAY:-$DECODED_HOST}"
                    key="$DECODED_KEY"
                    api="$DECODED_API"
                    success "Decoded config -> ID: ${host}, Relay: ${relay}"
                    break
                else
                    warn "Could not decode config string. Please verify or choose manual entry."
                    if ! prompt_yes_no "Try pasting again?" "y"; then
                        cfg_str=""
                        break
                    fi
                fi
            done
            ;;
        2)
            prompt_default host "ID Server (hostname or IP)" ""
            if [ -n "$host" ]; then
                prompt_default relay "Relay Server (hostname or IP)" "$host"
                prompt_default key "Server Public Key (from id_ed25519.pub)" ""
                prompt_default api "API Server (optional, leave blank for OSS)" ""
                if [ -n "$key" ]; then
                    cfg_str="$(encode_rustdesk_config "$host" "$relay" "$key" "$api")"
                fi
            fi
            ;;
        3)
            info "Skipping server configuration."
            ;;
    esac

    local want_service="no"
    if prompt_yes_no "Enable RustDesk background service for unattended access?" "y"; then
        want_service="yes"
    fi

    echo ""
    echo "Permanent password for unattended access:"
    echo "  1) Auto-generate a strong random password (Recommended)"
    echo "  2) Enter a custom password"
    echo "  3) Skip (do not set permanent password)"
    local pw_choice perm_pass=""
    prompt_default pw_choice "Choose option [1-3]" "1"
    case "$pw_choice" in
        1)
            perm_pass="$(generate_password 20)"
            success "Generated password: ${perm_pass}"
            ;;
        2)
            local p1 p2
            while true; do
                prompt_secret p1 "Enter permanent password"
                prompt_secret p2 "Confirm permanent password"
                if [ -z "$p1" ]; then
                    warn "Password cannot be empty."
                elif [ "$p1" = "$p2" ]; then
                    perm_pass="$p1"
                    break
                else
                    warn "Passwords did not match. Try again."
                fi
            done
            ;;
        *)
            perm_pass=""
            ;;
    esac

    local direct_ip=""
    if prompt_yes_no "Enable Direct IP access on this client?" "n"; then
        direct_ip="Y"
    fi

    apply_client_settings "$host" "$relay" "$key" "$api" "$direct_ip" "$perm_pass" "$want_service" "$cfg_str"

    if prompt_yes_no "Export a backup file of all configs & passwords?" "y"; then
        export_backup
    fi
}

# ------------------------------------------------------------------------------
# Backup Export & Restore
# ------------------------------------------------------------------------------
export_backup() {
    section "Export RustDesk Backup"

    local host_label ts default_name out_path
    host_label="$(hostname 2>/dev/null | tr -cd 'A-Za-z0-9_.-' || echo 'node')"
    ts="$(date +%Y%m%d-%H%M%S)"
    default_name="./rustdesk-backup-${SESSION_MODE:-config}-${host_label}-${ts}.backup"

    prompt_default out_path "Backup file path" "$default_name"
    mkdir -p "$(dirname "$out_path")"

    local tmp_bk
    tmp_bk="$(make_temp_file)"

    local compose_b64="" toml_b64="" priv_b64=""
    if [ -n "$BK_COMPOSE_FILE" ] && [ -f "$BK_COMPOSE_FILE" ]; then
        compose_b64="$(b64_encode_file "$BK_COMPOSE_FILE")"
    fi
    if [ -n "$BK_TOML_FILE" ] && [ -f "$BK_TOML_FILE" ]; then
        toml_b64="$(b64_encode_file "$BK_TOML_FILE")"
    fi
    if [ -n "$BK_PRIVATE_KEY" ]; then
        priv_b64="$(printf '%s' "$BK_PRIVATE_KEY" | base64 | tr -d '\r\n')"
    fi

    cat > "$tmp_bk" <<EOF
# RustDesk Setup Backup File
# Generated: $(date -u +"%Y-%m-%dT%H:%M:%SZ")
# WARNING: Store this file securely! It may contain private keys and passwords.
BACKUP_VERSION=1
MODE=${SESSION_MODE}
PLATFORM=${TARGET_PLATFORM}
HOSTNAME=${host_label}
SERVER_HOST=${BK_SERVER_HOST}
RELAY_HOST=${BK_RELAY_HOST}
API_SERVER=${BK_API_SERVER}
PUBLIC_KEY=${BK_PUBLIC_KEY}
CLIENT_CONFIG_STRING=${BK_CONFIG_STRING}
DEVICE_ID=${BK_DEVICE_ID}
PERMANENT_PASSWORD=${BK_PERMANENT_PASS}
DIRECT_IP=${BK_DIRECT_IP}
UNATTENDED_SERVICE=${BK_UNATTENDED}
NETWORK_MODE=${BK_NETWORK_MODE}
REQUIRE_KEY=${BK_REQUIRE_KEY}
PORTS=${BK_PORTS}
INSTALL_DIR=${BK_INSTALL_DIR}
PRIVATE_KEY_B64=${priv_b64}
DOCKER_COMPOSE_B64=${compose_b64}
RUSTDESK_TOML_B64=${toml_b64}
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
    section "Export Existing RustDesk Configuration"
    echo "What do you want to export?"
    echo "  1) Existing VPS Docker Compose server (e.g. /opt/rustdesk)"
    echo "  2) Existing local RustDesk client"
    local choice
    prompt_default choice "Choose [1-2]" "2"

    if [ "$choice" = "1" ]; then
        local vps_dir
        prompt_default vps_dir "VPS install directory" "/opt/rustdesk"
        [ -d "$vps_dir" ] || die "Directory not found: $vps_dir"
        SESSION_MODE="vps"
        BK_INSTALL_DIR="$vps_dir"
        BK_COMPOSE_FILE="${vps_dir}/docker-compose.yml"
        if [ -f "${vps_dir}/data/id_ed25519.pub" ]; then
            BK_PUBLIC_KEY="$(trim "$(cat "${vps_dir}/data/id_ed25519.pub" 2>/dev/null || run_priv cat "${vps_dir}/data/id_ed25519.pub")")"
        fi
        if [ -f "${vps_dir}/data/id_ed25519" ]; then
            BK_PRIVATE_KEY="$(trim "$(cat "${vps_dir}/data/id_ed25519" 2>/dev/null || run_priv cat "${vps_dir}/data/id_ed25519")")"
        fi
        local auto_ip
        auto_ip="$(detect_public_ip)"
        prompt_default BK_SERVER_HOST "Server host/IP for config string" "$auto_ip"
        BK_RELAY_HOST="$BK_SERVER_HOST"
        if [ -n "$BK_SERVER_HOST" ] && [ -n "$BK_PUBLIC_KEY" ]; then
            BK_CONFIG_STRING="$(encode_rustdesk_config "$BK_SERVER_HOST" "$BK_RELAY_HOST" "$BK_PUBLIC_KEY" "")"
        fi
        export_backup
    else
        local found_toml="" p
        while IFS= read -r p; do
            if [ -f "$p" ]; then
                found_toml="$p"
                break
            fi
        done <<EOF
$(get_client_toml_paths)
EOF
        SESSION_MODE="client"
        BK_TOML_FILE="$found_toml"
        if [ -n "$found_toml" ]; then
            BK_SERVER_HOST="$(read_toml_option "$found_toml" "custom-rendezvous-server")"
            BK_RELAY_HOST="$(read_toml_option "$found_toml" "relay-server")"
            BK_API_SERVER="$(read_toml_option "$found_toml" "api-server")"
            BK_PUBLIC_KEY="$(read_toml_option "$found_toml" "key")"
            BK_DIRECT_IP="$(read_toml_option "$found_toml" "direct-server")"
            if [ -n "$BK_SERVER_HOST" ] && [ -n "$BK_PUBLIC_KEY" ]; then
                BK_CONFIG_STRING="$(encode_rustdesk_config "$BK_SERVER_HOST" "${BK_RELAY_HOST:-$BK_SERVER_HOST}" "$BK_PUBLIC_KEY" "$BK_API_SERVER")"
            fi
        fi
        local bin
        bin="$(find_client_binary || true)"
        [ -n "$bin" ] && BK_DEVICE_ID="$(get_client_device_id "$bin" || true)"
        prompt_secret BK_PERMANENT_PASS "Include permanent password in backup (optional, Enter to skip)"
        export_backup
    fi
}

import_backup() {
    section "Restore / Apply from Backup"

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

    local mode host relay api pub_key cfg_str perm_pass direct_ip unattended
    local priv_b64 compose_b64 install_dir
    mode="$(parse_backup_kv "$plain_bk" "MODE")"
    host="$(parse_backup_kv "$plain_bk" "SERVER_HOST")"
    relay="$(parse_backup_kv "$plain_bk" "RELAY_HOST")"
    api="$(parse_backup_kv "$plain_bk" "API_SERVER")"
    pub_key="$(parse_backup_kv "$plain_bk" "PUBLIC_KEY")"
    cfg_str="$(parse_backup_kv "$plain_bk" "CLIENT_CONFIG_STRING")"
    perm_pass="$(parse_backup_kv "$plain_bk" "PERMANENT_PASSWORD")"
    direct_ip="$(parse_backup_kv "$plain_bk" "DIRECT_IP")"
    unattended="$(parse_backup_kv "$plain_bk" "UNATTENDED_SERVICE")"
    priv_b64="$(parse_backup_kv "$plain_bk" "PRIVATE_KEY_B64")"
    compose_b64="$(parse_backup_kv "$plain_bk" "DOCKER_COMPOSE_B64")"
    install_dir="$(parse_backup_kv "$plain_bk" "INSTALL_DIR")"

    info "Backup mode: ${mode:-unknown} | Server: ${host:-<none>}"

    if [ "$mode" = "vps" ]; then
        echo "This is a VPS backup. You can:"
        echo "  1) Restore the VPS Docker Compose server & keys on this machine"
        echo "  2) Configure THIS machine as a RustDesk Client pointing to this VPS"
        local act
        prompt_default act "Choose [1-2]" "2"
        if [ "$act" = "1" ]; then
            ensure_docker_vps
            local target_dir
            prompt_default target_dir "Target VPS install directory" "${install_dir:-/opt/rustdesk}"
            mkdir -p "${target_dir}/data" 2>/dev/null || run_priv mkdir -p "${target_dir}/data"
            if [ -n "$compose_b64" ]; then
                local tmp_c
                tmp_c="$(make_temp_file)"
                b64_decode_str "$compose_b64" > "$tmp_c"
                cp "$tmp_c" "${target_dir}/docker-compose.yml" 2>/dev/null || run_priv cp "$tmp_c" "${target_dir}/docker-compose.yml"
            fi
            if [ -n "$priv_b64" ]; then
                local tmp_k
                tmp_k="$(make_temp_file)"
                b64_decode_str "$priv_b64" > "$tmp_k"
                cp "$tmp_k" "${target_dir}/data/id_ed25519" 2>/dev/null || run_priv cp "$tmp_k" "${target_dir}/data/id_ed25519"
                chmod 600 "${target_dir}/data/id_ed25519" 2>/dev/null || run_priv chmod 600 "${target_dir}/data/id_ed25519"
            fi
            if [ -n "$pub_key" ]; then
                local tmp_p
                tmp_p="$(make_temp_file)"
                printf '%s\n' "$pub_key" > "$tmp_p"
                cp "$tmp_p" "${target_dir}/data/id_ed25519.pub" 2>/dev/null || run_priv cp "$tmp_p" "${target_dir}/data/id_ed25519.pub"
            fi
            (
                cd "$target_dir"
                run_docker_compose up -d
            )
            success "VPS restored and started at $target_dir"
            return 0
        fi
    fi

    # Apply as client (works for both client backups and VPS backups used on a client!)
    if [ -z "$(find_client_binary || true)" ]; then
        if prompt_yes_no "RustDesk client is not installed yet. Install it now?" "y"; then
            case "$TARGET_PLATFORM" in
                linux)   install_client_linux ;;
                macos)   install_client_macos ;;
                windows) install_client_windows ;;
            esac
        fi
    fi

    if [ -z "$cfg_str" ] && [ -n "$host" ] && [ -n "$pub_key" ]; then
        cfg_str="$(encode_rustdesk_config "$host" "${relay:-$host}" "$pub_key" "$api")"
    fi

    apply_client_settings "$host" "${relay:-$host}" "$pub_key" "$api" "$direct_ip" "$perm_pass" "${unattended:-yes}" "$cfg_str"
}

# ------------------------------------------------------------------------------
# Cleanup / Uninstall (VPS & Client)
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

cleanup_vps_firewall() {
    if command -v ufw >/dev/null 2>&1; then
        if prompt_yes_no "Remove RustDesk UFW firewall rules (ports 21115-21119)?" "n"; then
            local rule
            for rule in 21115/tcp 21116/tcp 21116/udp 21117/tcp 21118/tcp 21119/tcp; do
                run_priv ufw delete allow "$rule" >/dev/null 2>&1 || true
            done
            success "Removed RustDesk UFW rules."
        fi
    elif command -v firewall-cmd >/dev/null 2>&1 && run_priv firewall-cmd --state >/dev/null 2>&1; then
        if prompt_yes_no "Remove RustDesk firewalld rules (ports 21115-21119)?" "n"; then
            local rule
            for rule in 21115/tcp 21116/tcp 21116/udp 21117/tcp 21118/tcp 21119/tcp; do
                run_priv firewall-cmd --permanent --remove-port="$rule" >/dev/null 2>&1 || true
            done
            run_priv firewall-cmd --reload >/dev/null 2>&1 || true
            success "Removed RustDesk firewalld rules."
        fi
    fi
}

cleanup_vps() {
    section "Cleanup / Uninstall RustDesk VPS Server"

    local default_dir="/opt/rustdesk"
    if [ "$(id -u)" -ne 0 ] && [ -z "$SUDO_CMD" ]; then
        default_dir="$HOME/rustdesk"
    fi

    local vps_dir
    prompt_default vps_dir "VPS install directory to remove" "$default_dir"

    if [ ! -d "$vps_dir" ]; then
        warn "Directory not found: $vps_dir"
        if [ "$HOST_ENV" = "linux-native" ]; then
            cleanup_vps_firewall
        fi
        return 0
    fi

    if [ -f "${vps_dir}/docker-compose.yml" ] || [ -d "${vps_dir}/data" ]; then
        if prompt_yes_no "Export a backup of VPS keys & docker-compose.yml before deleting?" "y"; then
            SESSION_MODE="vps"
            BK_INSTALL_DIR="$vps_dir"
            BK_COMPOSE_FILE="${vps_dir}/docker-compose.yml"
            if [ -f "${vps_dir}/data/id_ed25519.pub" ]; then
                BK_PUBLIC_KEY="$(trim "$(cat "${vps_dir}/data/id_ed25519.pub" 2>/dev/null || run_priv cat "${vps_dir}/data/id_ed25519.pub")")"
            fi
            if [ -f "${vps_dir}/data/id_ed25519" ]; then
                BK_PRIVATE_KEY="$(trim "$(cat "${vps_dir}/data/id_ed25519" 2>/dev/null || run_priv cat "${vps_dir}/data/id_ed25519")")"
            fi
            export_backup
        fi
    fi

    if ! prompt_yes_no "Stop containers and permanently delete ${vps_dir} (including keys/data)?" "n"; then
        info "VPS cleanup cancelled."
        return 0
    fi

    if [ -f "${vps_dir}/docker-compose.yml" ] && check_docker_compose; then
        info "Stopping and removing RustDesk Docker containers..."
        if prompt_yes_no "Also remove rustdesk/rustdesk-server Docker images?" "y"; then
            (
                cd "$vps_dir"
                run_docker_compose down --remove-orphans --rmi all
            ) || warn "docker compose down reported warnings."
        else
            (
                cd "$vps_dir"
                run_docker_compose down --remove-orphans
            ) || warn "docker compose down reported warnings."
        fi
    fi

    if [ "$HOST_ENV" = "linux-native" ]; then
        cleanup_vps_firewall
    fi

    remove_dir_safe "$vps_dir"
    success "RustDesk VPS cleanup complete."
}

cleanup_client_linux() {
    if command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files 2>/dev/null | grep -q '^rustdesk\.service'; then
        info "Disabling rustdesk systemd service..."
        run_priv systemctl disable --now rustdesk || true
    fi

    if command -v dpkg >/dev/null 2>&1 && dpkg -s rustdesk >/dev/null 2>&1; then
        info "Purging rustdesk deb package..."
        run_priv apt-get purge -y rustdesk || true
    fi
    if command -v rpm >/dev/null 2>&1 && rpm -q rustdesk >/dev/null 2>&1; then
        info "Removing rustdesk rpm package..."
        if command -v dnf >/dev/null 2>&1; then
            run_priv dnf remove -y rustdesk || true
        elif command -v yum >/dev/null 2>&1; then
            run_priv yum remove -y rustdesk || true
        elif command -v zypper >/dev/null 2>&1; then
            run_priv zypper --non-interactive remove rustdesk || true
        fi
    fi
    if command -v pacman >/dev/null 2>&1; then
        if pacman -Qi rustdesk-bin >/dev/null 2>&1; then
            run_priv pacman -Rns --noconfirm rustdesk-bin || true
        elif pacman -Qi rustdesk >/dev/null 2>&1; then
            run_priv pacman -Rns --noconfirm rustdesk || true
        fi
    fi
    if command -v flatpak >/dev/null 2>&1 && flatpak info com.rustdesk.RustDesk >/dev/null 2>&1; then
        info "Uninstalling Flatpak RustDesk..."
        flatpak uninstall -y --delete-data com.rustdesk.RustDesk || true
    fi
    if [ -f "$HOME/.local/bin/rustdesk" ]; then
        rm -f "$HOME/.local/bin/rustdesk"
        success "Removed $HOME/.local/bin/rustdesk"
    fi

    local user_home
    user_home="$(get_real_linux_user_home)"
    remove_dir_safe "${user_home}/.config/rustdesk"
    remove_dir_safe "${user_home}/.local/share/rustdesk"
    remove_dir_safe "${user_home}/.cache/rustdesk"
    if [ "$HOME" != "$user_home" ] && [ "$HOME" != "/root" ]; then
        remove_dir_safe "$HOME/.config/rustdesk"
        remove_dir_safe "$HOME/.local/share/rustdesk"
        remove_dir_safe "$HOME/.cache/rustdesk"
    fi
    if [ "$(id -u)" -eq 0 ] || [ -n "$SUDO_CMD" ]; then
        remove_dir_safe "/root/.config/rustdesk"
    fi
}

cleanup_client_macos() {
    local plist
    for plist in /Library/LaunchDaemons/*rustdesk* /Library/LaunchDaemons/*RustDesk* \
                 /Library/LaunchAgents/*rustdesk* /Library/LaunchAgents/*RustDesk* \
                 "$HOME/Library/LaunchAgents/"*rustdesk* "$HOME/Library/LaunchAgents/"*RustDesk*; do
        [ -e "$plist" ] || continue
        info "Unloading launchd item: $plist"
        case "$plist" in
            /Library/*)
                run_priv launchctl unload "$plist" >/dev/null 2>&1 || true
                run_priv rm -f "$plist" || true
                ;;
            *)
                launchctl unload "$plist" >/dev/null 2>&1 || true
                rm -f "$plist" || true
                ;;
        esac
    done

    if command -v brew >/dev/null 2>&1 && brew list --cask rustdesk >/dev/null 2>&1; then
        info "Uninstalling RustDesk Homebrew cask..."
        brew uninstall --cask rustdesk || true
    fi

    remove_dir_safe "/Applications/RustDesk.app"
    remove_dir_safe "$HOME/Library/Preferences/com.carriez.RustDesk"
    remove_dir_safe "/Library/Preferences/com.carriez.RustDesk"
    remove_dir_safe "$HOME/Library/Application Support/RustDesk"
    remove_dir_safe "$HOME/Library/Caches/com.carriez.RustDesk"
    remove_dir_safe "$HOME/Library/Logs/RustDesk"
    remove_dir_safe "$HOME/.config/rustdesk"
}

cleanup_client_windows() {
    if run_ps "if (Get-Service -Name 'RustDesk' -ErrorAction SilentlyContinue) { exit 0 } else { exit 1 }" >/dev/null 2>&1; then
        info "Stopping and deleting Windows RustDesk service..."
        win_run_elevated "sc.exe" "stop RustDesk" >/dev/null 2>&1 || true
        win_run_elevated "sc.exe" "delete RustDesk" >/dev/null 2>&1 || true
    fi

    if run_ps "Get-Command winget -ErrorAction SilentlyContinue | Out-Null; if (\$?) { exit 0 } else { exit 1 }" >/dev/null 2>&1; then
        if run_ps "winget list --id RustDesk.RustDesk -e 2>\$null | Select-String -Quiet 'RustDesk'" >/dev/null 2>&1; then
            info "Uninstalling RustDesk via winget..."
            run_ps "winget uninstall --id RustDesk.RustDesk -e --silent --accept-source-agreements" >/dev/null 2>&1 || true
        fi
    fi

    # Handle MSI / EXE uninstallers via Windows Registry if still installed
    local uninst_info
    uninst_info="$(run_ps "
\$paths = @(
  'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
  'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
  'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
)
\$app = Get-ItemProperty \$paths -ErrorAction SilentlyContinue | Where-Object { \$_.DisplayName -like '*RustDesk*' } | Select-Object -First 1
if (\$app) {
  if (\$app.PSChildName -match '^\{[0-9A-Fa-f-]+\}$') {
    Write-Output ('MSI:' + \$app.PSChildName)
  } elseif (\$app.QuietUninstallString) {
    Write-Output ('CMD:' + \$app.QuietUninstallString)
  } elseif (\$app.UninstallString) {
    Write-Output ('CMD:' + \$app.UninstallString)
  }
}" 2>/dev/null || true)"
    uninst_info="$(trim "$(strip_cr "$uninst_info")")"

    case "$uninst_info" in
        MSI:*)
            local guid="${uninst_info#MSI:}"
            info "Running MSI uninstaller for ${guid}..."
            win_run_elevated "msiexec.exe" "/x ${guid} /qn /norestart" || true
            ;;
        CMD:*)
            local cmd_str="${uninst_info#CMD:}"
            info "Running Windows uninstaller..."
            local exe_path
            exe_path="$(find_client_binary || true)"
            if [ -n "$exe_path" ]; then
                win_run_elevated "$exe_path" "--uninstall" >/dev/null 2>&1 || true
            else
                local esc_cmd
                esc_cmd="$(printf '%s' "$cmd_str" | sed "s/'/''/g")"
                run_ps "Start-Process -FilePath 'cmd.exe' -ArgumentList '/c ${esc_cmd}' -Verb RunAs -Wait" >/dev/null 2>&1 || true
            fi
            ;;
    esac

    sleep 2

    local pf pf86 localapp appdata
    pf="$(win_get_env_path "ProgramFiles")"
    pf86="$(win_get_env_path "ProgramFiles(x86)")"
    localapp="$(win_get_env_path "LOCALAPPDATA")"
    appdata="$(win_get_env_path "APPDATA")"

    local win_dir unix_dir
    for win_dir in \
        "${pf}\\RustDesk" \
        "${pf86}\\RustDesk" \
        "${localapp}\\Programs\\RustDesk" \
        "${appdata}\\RustDesk" \
        "${localapp}\\RustDesk" \
        "C:\\Windows\\ServiceProfiles\\LocalService\\AppData\\Roaming\\RustDesk"; do
        unix_dir="$(to_unix_path "$win_dir")"
        [ -n "$unix_dir" ] || continue
        if [ -d "$unix_dir" ]; then
            if ! rm -rf "$unix_dir" 2>/dev/null; then
                local esc_win
                esc_win="$(printf '%s' "$win_dir" | sed "s/'/''/g")"
                run_ps "Start-Process -FilePath 'cmd.exe' -ArgumentList '/c rmdir /s /q \"${esc_win}\"' -Verb RunAs -Wait" >/dev/null 2>&1 || true
            fi
            if [ ! -d "$unix_dir" ]; then
                success "Removed: $win_dir"
            fi
        fi
    done
}

cleanup_client() {
    section "Cleanup / Uninstall RustDesk Client ($TARGET_PLATFORM)"

    local found_toml="" p
    while IFS= read -r p; do
        if [ -f "$p" ]; then
            found_toml="$p"
            break
        fi
    done <<EOF
$(get_client_toml_paths)
EOF

    if [ -n "$found_toml" ]; then
        if prompt_yes_no "Export a backup of current client config before uninstalling?" "n"; then
            SESSION_MODE="client"
            BK_TOML_FILE="$found_toml"
            BK_SERVER_HOST="$(read_toml_option "$found_toml" "custom-rendezvous-server")"
            BK_RELAY_HOST="$(read_toml_option "$found_toml" "relay-server")"
            BK_API_SERVER="$(read_toml_option "$found_toml" "api-server")"
            BK_PUBLIC_KEY="$(read_toml_option "$found_toml" "key")"
            BK_DIRECT_IP="$(read_toml_option "$found_toml" "direct-server")"
            if [ -n "$BK_SERVER_HOST" ] && [ -n "$BK_PUBLIC_KEY" ]; then
                BK_CONFIG_STRING="$(encode_rustdesk_config "$BK_SERVER_HOST" "${BK_RELAY_HOST:-$BK_SERVER_HOST}" "$BK_PUBLIC_KEY" "$BK_API_SERVER")"
            fi
            local bin
            bin="$(find_client_binary || true)"
            [ -n "$bin" ] && BK_DEVICE_ID="$(get_client_device_id "$bin" || true)"
            export_backup
        fi
    fi

    if ! prompt_yes_no "Uninstall RustDesk client and remove all config/cache files on ${TARGET_PLATFORM}?" "n"; then
        info "Client cleanup cancelled."
        return 0
    fi

    stop_client_service

    case "$TARGET_PLATFORM" in
        linux)   cleanup_client_linux ;;
        macos)   cleanup_client_macos ;;
        windows) cleanup_client_windows ;;
    esac

    success "RustDesk client cleanup complete."
}

cleanup_menu() {
    section "RustDesk Cleanup & Uninstall"
    echo "What would you like to uninstall and clean up?"
    echo "  1) VPS / Self-Hosted Server (Docker containers, images, data, firewall rules)"
    echo "  2) RustDesk Client (${TARGET_PLATFORM}: app/package, service, configs)"
    echo "  3) Both VPS Server and Client"
    echo "  4) Cancel"
    echo ""
    local c_choice
    prompt_default c_choice "Choose [1-4]" "4"
    case "$c_choice" in
        1) cleanup_vps ;;
        2) cleanup_client ;;
        3)
            cleanup_vps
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
rustdesk-setup.sh v${SCRIPT_VERSION}
Unified RustDesk VPS (Docker Compose) & Cross-Platform Client Setup Script

Usage:
  ./rustdesk-setup.sh [--help]

Supported Environments:
  - VPS / Server: Linux (Docker Compose hbbs + hbbr)
  - Client:       Linux Desktop, macOS, Windows (Git Bash / MSYS2 / WSL)
EOF
}

main() {
    case "${1:-}" in
        -h|--help)
            show_help
            exit 0
            ;;
        -v|--version)
            echo "rustdesk-setup.sh v${SCRIPT_VERSION}"
            exit 0
            ;;
    esac

    detect_platform

    printf "${C_BOLD}${C_CYAN}"
    echo "============================================================"
    echo "          RustDesk All-in-One Setup & Backup Tool           "
    echo "============================================================"
    printf "${C_RESET}"
    printf "  Detected Environment: ${C_BOLD}%s${C_RESET} (%s / %s)\n\n" "$HOST_ENV" "$HOST_OS" "$HOST_ARCH"

    if [ "$HOST_ENV" = "windows-wsl" ]; then
        echo "WSL detected. Which environment are you targeting?"
        echo "  1) Windows Host (install/configure RustDesk on Windows)"
        echo "  2) Linux inside WSL (e.g. WSLg client or VPS script testing)"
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
    echo "  1) Configure VPS / Self-Hosted Relay Server (Docker Compose)"
    echo "  2) Install & Configure RustDesk Client (${TARGET_PLATFORM})"
    echo "  3) Restore / Apply from a Backup File"
    echo "  4) Export Backup of Existing RustDesk Setup"
    echo "  5) Cleanup / Uninstall RustDesk (VPS or Client)"
    echo "  6) Exit"
    echo ""

    local action
    prompt_default action "Select an option [1-6]" "2"

    case "$action" in
        1) setup_vps ;;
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
