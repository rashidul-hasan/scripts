# WireGuard Self-Hosted VPN All-in-One Setup & Backup Script

A single interactive Bash script ([`wireguard-setup.sh`](./wireguard-setup.sh)) to self-host a **WireGuard VPN** server (powered by [`wg-easy`](https://github.com/wg-easy/wg-easy) v15) and configure WireGuard clients across:

- **Linux VPS** (Docker Compose `wg-easy` + Web UI + optional Caddy HTTPS + `ufw`/`firewalld`)
- **Linux Desktop** (`wireguard-tools` + `wg-quick` + optional `systemd` auto-start)
- **macOS** (`wireguard-tools` via Homebrew + `wg-quick`)
- **Windows** via **Git Bash / MSYS2 / Cygwin** or **WSL** (`WireGuard.WireGuard` via `winget` + Windows tunnel service)

---

## Quick Start (One-Line Install & Run)

Download the script to a local file, mark it executable, and run:

```bash
curl -fsSL https://raw.githubusercontent.com/rashidul-hasan/scripts/main/wireguard/wireguard-setup.sh -o wireguard-setup.sh && chmod +x wireguard-setup.sh && ./wireguard-setup.sh
```

Or using `wget`:

```bash
wget -qO wireguard-setup.sh https://raw.githubusercontent.com/rashidul-hasan/scripts/main/wireguard/wireguard-setup.sh && chmod +x wireguard-setup.sh && ./wireguard-setup.sh
```

If you already cloned the repository:

```bash
chmod +x wireguard-setup.sh
./wireguard-setup.sh
```

CLI options:

- `./wireguard-setup.sh --help` — Show supported environments and usage
- `./wireguard-setup.sh --version` — Print script version

---

## Interactive Menu Options

1. **Deploy WireGuard VPN Server (`wg-easy` Docker Compose + Web UI)**
2. **Setup WireGuard VPN Client**
3. **Restore WireGuard from a Backup File**
4. **Export Backup of Existing WireGuard Setup**
5. **Cleanup / Uninstall WireGuard (Server or Client)**
6. **Exit**

> **Note for WSL users:** When running inside WSL, the script asks whether you want to target the **Windows Host** or **Linux inside WSL**.

---

## 1. Self-Hosted VPN Server Mode (`wg-easy` v15)

- Auto-installs Docker & Compose on Linux via `https://get.docker.com` if missing.
- Automatically handles `ghcr.io` pull recovery (`docker logout ghcr.io`) if stale credentials cause `denied: denied`.
- Prompts for stack directory (default `/opt/wireguard`), public domain/IP, WireGuard UDP port (`51820`), Web UI TCP port (`51821`), and optional IPv6 support.
- **Unattended Admin Setup (`INIT_ENABLED=true`):** Pre-creates your Web UI admin account (auto-generated 20-char or custom password) and automatically strips `INIT_PASSWORD` from `docker-compose.yml` after first initialization.
- **Optional Caddy Reverse Proxy:** Adds `caddy:2-alpine` for automatic HTTPS (`80/tcp`, `443/tcp`) on your domain.
- Opens OS firewall ports (`51820/udp`, plus Web UI or `80`/`443` if Caddy is enabled).

### Required Inbound Ports

| Port | Protocol | Purpose |
| :--- | :--- | :--- |
| `51820` | UDP | WireGuard VPN tunnel |
| `51821` | TCP | `wg-easy` Web UI (omit if using Caddy HTTPS) |
| `80`, `443` | TCP | Optional Caddy automatic HTTPS for Web UI |

---

## 2. WireGuard Client Mode

- Installs `wireguard-tools` (`apt`, `dnf`, `zypper`, `pacman`, or `brew`) or `WireGuard.WireGuard` (`winget`).
- Imports a `.conf` file (from path or pasted directly in terminal) with `0600` permissions.
- Starts the VPN tunnel immediately (`wg-quick up` on Linux/macOS or `wireguard.exe /installtunnelservice` on Windows) and optionally enables boot-time auto-start.

---

## 3. Backup Export & Restore

- **Server backups** include `docker-compose.yml`, `Caddyfile` (if used), Web UI admin credentials, and an archive of `./data` (`/etc/wireguard` keys and peer configs).
- **Client backups** include the tunnel name and `.conf` file.
- Optionally encrypted with **OpenSSL AES-256-CBC (PBKDF2)** (`.backup.enc`, `chmod 600`).

---

## 4. Cleanup / Uninstall Mode

- **Server Cleanup:** Optionally exports a backup first, stops & removes containers/volumes (optionally `--rmi all`), removes firewall rules, and deletes the stack directory.
- **Client Cleanup:** Tears down the tunnel, disables auto-start / deletes Windows tunnel service, deletes the `.conf`, and optionally uninstalls WireGuard tools/app.
