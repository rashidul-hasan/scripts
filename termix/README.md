# Termix All-in-One Setup & Backup Script

A single interactive Bash script ([`termix-setup.sh`](./termix-setup.sh)) to self-host, configure, back up, restore, and clean up **Termix** (`Termix-SSH/Termix`) across:

- **Linux** (Server via Docker Compose, Desktop App `.deb`/`.rpm`/`AppImage`, and `@termix-ssh/cli`)
- **macOS** (Docker Desktop, Desktop App `.dmg` for Apple Silicon & Intel, and `@termix-ssh/cli`)
- **Windows** via **Git Bash / MSYS2 / Cygwin** or **WSL** (Docker Desktop, Desktop App `.exe`/`.msi`, and `@termix-ssh/cli`)

---

## Quick Start (One-Line Install & Run)

Download the script to a local file, mark it executable, and run:

```bash
curl -fsSL https://raw.githubusercontent.com/rashidul-hasan/scripts/main/termix/termix-setup.sh -o termix-setup.sh && chmod +x termix-setup.sh && ./termix-setup.sh
```

Or using `wget`:

```bash
wget -qO termix-setup.sh https://raw.githubusercontent.com/rashidul-hasan/scripts/main/termix/termix-setup.sh && chmod +x termix-setup.sh && ./termix-setup.sh
```

If you already cloned the repository:

```bash
chmod +x termix-setup.sh
./termix-setup.sh
```

CLI options:

- `./termix-setup.sh --help` — Show supported environments and usage
- `./termix-setup.sh --version` — Print script version

---

## Interactive Menu Options

1. **Deploy / Configure Termix Server (Docker Compose)**
2. **Install Termix Desktop App**
3. **Install Termix CLI (`@termix-ssh/cli`)**
4. **Restore Termix from a Backup File**
5. **Export Backup of Existing Termix Setup**
6. **Cleanup / Uninstall Termix**
7. **Exit**

> **Note for WSL users:** When running inside WSL, the script asks whether you want to target the **Windows Host** or **Linux inside WSL**.

---

## 1. Self-Hosted Server Mode (Docker Compose)

- Auto-installs Docker & Compose on Linux via `https://get.docker.com` if missing.
- Lets you choose the Docker registry (`termixssh/termix` on Docker Hub by default, or `ghcr.io/termix-ssh/termix` on GHCR, with automatic fallback if GHCR hits `denied: denied` from stale local credentials) and image variant:
  - `:latest` (Standard: SSH, SFTP, Docker, metrics, tunnels, remote desktop, alerts)
  - `:latest-full` (All official plugins)
  - `:latest-minimal` (Base layout/themes only)
  - Custom version tag (e.g. `26.10.0`)
- Prompts for port (default `8080`), persistent `./data:/app/data` storage, optional Docker socket mount (`/var/run/docker.sock`) for host container management, and OS firewall rules (`ufw` / `firewalld` / Windows Firewall).
- **Optional Sidecars:**
  - **PostgreSQL (`postgres:16-alpine`):** Auto-generates a strong database password and configures `DATABASE_DIALECT=postgres` + `DATABASE_URL`.
  - **External `guacd` (`guacamole/guacd:latest`):** Configures `REMOTE_DESKTOP_ENGINE=guacd`, `GUACD_HOST`, `GUACD_PORT`, and `GUACD_TUNNEL_HOST`.
  - **Caddy Reverse Proxy (`caddy:2-alpine`):** Configures automatic HTTPS (`80/tcp`, `443/tcp`) for your domain via `Caddyfile`.

---

## 2. Desktop App & CLI Modes

- **Desktop App:** Downloads the latest release from `Termix-SSH/Termix` matching your OS and CPU architecture (`.deb`, `.rpm`, `.AppImage`, `.dmg`, or `.exe`/`.msi`).
- **Termix CLI:** Installs `@termix-ssh/cli` globally via `npm`.

---

## 3. Backup Export & Restore

- Exports `docker-compose.yml`, `Caddyfile` (if present), Postgres password/settings, and an archive of your `./data` directory (SQLite database, SSH keys, and vault) into a `0600` `.backup` file.
- Optionally encrypts backups with **OpenSSL AES-256-CBC (PBKDF2)** (`.backup.enc`).
- **Restore** mode decrypts `.backup.enc`, restores `docker-compose.yml`, `Caddyfile`, and `./data`, and starts the stack with `docker compose up -d`.

---

## 4. Cleanup / Uninstall Mode

- **Server Cleanup:** Optionally exports a backup first, runs `docker compose down --remove-orphans -v` (optionally `--rmi all`), removes firewall rules, and deletes the stack directory.
- **Desktop App & CLI Cleanup:** Uninstalls the Termix Desktop App (and cleans app config/cache directories) and/or removes `@termix-ssh/cli`.
