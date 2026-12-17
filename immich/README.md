# Immich Self-Hosted Photo & Video Server Setup Script

A single interactive Bash script ([`immich-setup.sh`](./immich-setup.sh)) to deploy, configure, back up, restore, and clean up **Immich** (`immich-app/immich`) across:

- **Linux** (Server via official Docker Compose + optional Caddy HTTPS + `ufw`/`firewalld` + `@immich/cli`)
- **macOS** (Docker Desktop + `@immich/cli`)
- **Windows** via **Git Bash / MSYS2 / Cygwin** or **WSL** (Docker Desktop + `@immich/cli`)

---

## Quick Start (One-Line Install & Run)

Download the script to a local file, mark it executable, and run:

```bash
curl -fsSL https://raw.githubusercontent.com/rashidul-hasan/scripts/main/immich/immich-setup.sh -o immich-setup.sh && chmod +x immich-setup.sh && ./immich-setup.sh
```

Or using `wget`:

```bash
wget -qO immich-setup.sh https://raw.githubusercontent.com/rashidul-hasan/scripts/main/immich/immich-setup.sh && chmod +x immich-setup.sh && ./immich-setup.sh
```

If you already cloned the repository:

```bash
chmod +x immich-setup.sh
./immich-setup.sh
```

CLI options:

- `./immich-setup.sh --help` — Show supported environments and usage
- `./immich-setup.sh --version` — Print script version

---

## Interactive Menu Options

1. **Deploy / Configure Immich Server (Official Docker Compose)**
2. **Install Immich CLI (`@immich/cli`)**
3. **Restore Immich from a Backup File**
4. **Export Backup of Existing Immich Setup**
5. **Cleanup / Uninstall Immich (Server or CLI)**
6. **Exit**

> **Note for WSL users:** When running inside WSL, the script asks whether you want to target the **Windows Host** or **Linux inside WSL**.

---

## 1. Self-Hosted Immich Server Mode (Official Docker Compose)

- Auto-installs Docker & Compose on Linux via `https://get.docker.com` if missing.
- Downloads the latest official `docker-compose.yml` and `example.env` directly from `immich-app/immich/releases/latest`.
- Prompts for stack directory (default `/opt/immich` or `~/immich-app`), `UPLOAD_LOCATION` (photo/video storage), `DB_DATA_LOCATION`, timezone (`TZ`), and Web UI port (default `2283`).
- Generates a safe strictly-alphanumeric `DB_PASSWORD` in `.env` (`chmod 600`).
- Uses `docker-compose.override.yml` (keeping the official `docker-compose.yml` untouched) for:
  - Custom port mapping
  - Optionally disabling `immich-machine-learning` on low-RAM servers
  - Optional **Caddy (`caddy:2-alpine`)** reverse proxy for automatic HTTPS (`80/tcp`, `443/tcp`)
- Automatically handles `ghcr.io` pull recovery (`docker logout ghcr.io`) if stale local credentials trigger `denied: denied`.
- Offers **automated initial admin registration** via `POST /api/auth/admin-sign-up` (email, display name, and auto-generated 20-char or custom password).

---

## 2. Immich CLI (`@immich/cli`) Mode

Installs `@immich/cli` globally via `npm` so you can bulk upload folders from the command line (`immich login`, `immich upload --recursive ...`).

---

## 3. Backup Export & Restore

- Exports `docker-compose.yml`, `docker-compose.override.yml` (if present), `.env`, `Caddyfile` (if present), admin credentials, and an optional live PostgreSQL SQL dump (`pg_dumpall` from `immich_postgres`, gzipped) into a `0600` `.backup` file.
- Optionally encrypts backups with **OpenSSL AES-256-CBC (PBKDF2)** (`.backup.enc`).
- **Restore** mode decrypts `.backup.enc`, recreates the compose files & `.env`, restores the Postgres SQL dump if included, and starts the stack.

---

## 4. Cleanup / Uninstall Mode

- **Server Cleanup:** Optionally exports a backup first, stops & removes containers/volumes (optionally `--rmi all`), removes firewall rules, and cleans up stack files while **protecting your `UPLOAD_LOCATION` photos/videos** (external libraries are untouched; in-folder libraries require explicit confirmation before deletion).
- **CLI Cleanup:** Uninstalls `@immich/cli` and removes `~/.config/immich`.
