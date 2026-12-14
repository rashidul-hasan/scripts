# Jellyfin Media Server All-in-One Setup & Backup Script

A single interactive Bash script ([`jellyfin-setup.sh`](./jellyfin-setup.sh)) to install, configure, back up, restore, and clean up **Jellyfin** across:

- **Linux** (Docker Compose, or native Debian/Ubuntu/Mint/RPi OS, Fedora, Arch)
- **macOS** (Docker Desktop, or native Homebrew Cask / DMG for Apple Silicon & Intel)
- **Windows** via **Git Bash / MSYS2 / Cygwin** or **WSL** (Docker Desktop or native `winget`)

---

## Quick Start (One-Line Install & Run)

Download the script to a local file, mark it executable, and run:

```bash
curl -fsSL https://raw.githubusercontent.com/rashidul-hasan/scripts/main/jellyfin/jellyfin-setup.sh -o jellyfin-setup.sh && chmod +x jellyfin-setup.sh && ./jellyfin-setup.sh
```

Or using `wget`:

```bash
wget -qO jellyfin-setup.sh https://raw.githubusercontent.com/rashidul-hasan/scripts/main/jellyfin/jellyfin-setup.sh && chmod +x jellyfin-setup.sh && ./jellyfin-setup.sh
```

If you already cloned the repository:

```bash
chmod +x jellyfin-setup.sh
./jellyfin-setup.sh
```

CLI options:

- `./jellyfin-setup.sh --help` — Show supported environments and usage
- `./jellyfin-setup.sh --version` — Print script version

---

## Interactive Menu Options

1. **Setup Jellyfin Server with Docker Compose (Recommended)**
2. **Setup Jellyfin Server Natively**
3. **Install Jellyfin Media Player Client**
4. **Restore Jellyfin from a Backup File**
5. **Export Backup of Existing Jellyfin Setup**
6. **Cleanup / Uninstall Jellyfin**
7. **Exit**

> **Note for WSL users:** When running inside WSL, the script asks whether you want to target the **Windows Host** (Docker Desktop / native Windows) or **Linux inside WSL**.

---

## 1. Docker Compose Server Mode (Any Platform)

- Auto-installs Docker & Compose on Linux via `https://get.docker.com` if missing.
- Prompts for stack, config, cache, and one or more **media folders** (with optional `:ro` read-only mounts).
- Supports `host` (recommended on Linux for DLNA/autodiscovery) or `bridge` network mode with custom HTTP (`8096`) / HTTPS (`8920`) / DLNA (`1900/udp`, `7359/udp`) ports.
- Auto-detects `/dev/dri` on Linux and offers hardware transcoding passthrough.
- Sets `JELLYFIN_PublishedServerUrl` and `TZ`, opens OS firewall rules (`ufw` / `firewalld` / Windows Firewall), starts the container, and **can automatically complete the Jellyfin Startup Wizard** (admin username, auto-generated or custom password, UI culture, metadata country/language).

---

## 2. Native OS Server & Media Player Client Modes

- **Native Server:**
  - **Linux:** Uses the official verified `install-debuntu.sh` (Debian/Ubuntu), RPM Fusion + `dnf` (Fedora), or `pacman` (Arch).
  - **macOS:** Installs `jellyfin` via Homebrew Cask or latest `.dmg` from `jellyfin/jellyfin-server-macos`.
  - **Windows:** Installs `Jellyfin.Server` via `winget`.
  - Automatically runs the optional **Startup Wizard** completion step (`http://localhost:8096`).
- **Desktop Client:** Installs **Jellyfin Media Player** on Linux (Flatpak / `.deb` / AppImage), macOS (Homebrew / DMG), or Windows (`winget` / installer).

---

## 3. Backup Export & Restore

- Exports server config paths, ports, `docker-compose.yml`, published URL, and admin credentials into a `0600` `.backup` file.
- Optionally encrypts backups with **OpenSSL AES-256-CBC (PBKDF2)** (`.backup.enc`).
- **Restore** mode decrypts `.backup.enc` and brings the Docker Compose stack back up.

---

## 4. Cleanup / Uninstall Mode

- **Docker Cleanup:** Optionally exports a backup, stops/removes containers (and optionally `jellyfin/jellyfin` images), removes firewall rules, and deletes the stack directory (`config`/`cache`) **without touching your separate media folders**.
- **Native Cleanup:** Disables/stops Jellyfin services, uninstalls packages/apps, removes server config/cache directories, and cleans firewall rules.
- **Client Cleanup:** Uninstalls Jellyfin Media Player across Linux, macOS, and Windows.
