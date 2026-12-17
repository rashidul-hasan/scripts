# scripts

Personal collection of cross-platform automation and setup scripts.

## Available Scripts

| Script | Description | Guide |
| :--- | :--- | :--- |
| **RustDesk Setup** | Interactive VPS (Docker Compose `hbbs` + `hbbr`), cross-platform client installer/configurator (Linux, macOS, Windows Git Bash & WSL), encrypted backup/restore, and cleanup/uninstall. | [rustdesk/README.md](./rustdesk/README.md) |
| **Jellyfin Setup** | Cross-platform Jellyfin Media Server (Docker Compose or Native), Media Player client installer, automated Startup Wizard setup, encrypted backup/restore, and cleanup/uninstall. | [jellyfin/README.md](./jellyfin/README.md) |
| **Termix Setup** | Self-hosted Termix server management platform (Docker Compose with optional PostgreSQL, `guacd`, Caddy HTTPS), Desktop App & CLI installer, encrypted backup/restore, and cleanup/uninstall. | [termix/README.md](./termix/README.md) |
| **WireGuard Setup** | Self-hosted WireGuard VPN server (`wg-easy` v15 via Docker Compose + optional Caddy HTTPS), cross-platform client setup (`wg-quick` / Windows tunnel service), encrypted backup/restore, and cleanup/uninstall. | [wireguard/README.md](./wireguard/README.md) |
| **Immich Setup** | Self-hosted Immich photo/video server (official Docker Compose + optional Caddy HTTPS, automated admin registration, `@immich/cli`), encrypted backup/restore (`pg_dumpall`), and safe cleanup/uninstall. | [immich/README.md](./immich/README.md) |

---

## Quick Run (One-Liners)

### RustDesk Setup (`rustdesk-setup.sh`)

Download to a local file, make it executable, and run:

```bash
curl -fsSL https://raw.githubusercontent.com/rashidul-hasan/scripts/main/rustdesk/rustdesk-setup.sh -o rustdesk-setup.sh && chmod +x rustdesk-setup.sh && ./rustdesk-setup.sh
```

Or using `wget`:

```bash
wget -qO rustdesk-setup.sh https://raw.githubusercontent.com/rashidul-hasan/scripts/main/rustdesk/rustdesk-setup.sh && chmod +x rustdesk-setup.sh && ./rustdesk-setup.sh
```

### Jellyfin Setup (`jellyfin-setup.sh`)

Download to a local file, make it executable, and run:

```bash
curl -fsSL https://raw.githubusercontent.com/rashidul-hasan/scripts/main/jellyfin/jellyfin-setup.sh -o jellyfin-setup.sh && chmod +x jellyfin-setup.sh && ./jellyfin-setup.sh
```

Or using `wget`:

```bash
wget -qO jellyfin-setup.sh https://raw.githubusercontent.com/rashidul-hasan/scripts/main/jellyfin/jellyfin-setup.sh && chmod +x jellyfin-setup.sh && ./jellyfin-setup.sh
```

### Termix Setup (`termix-setup.sh`)

Download to a local file, make it executable, and run:

```bash
curl -fsSL https://raw.githubusercontent.com/rashidul-hasan/scripts/main/termix/termix-setup.sh -o termix-setup.sh && chmod +x termix-setup.sh && ./termix-setup.sh
```

Or using `wget`:

```bash
wget -qO termix-setup.sh https://raw.githubusercontent.com/rashidul-hasan/scripts/main/termix/termix-setup.sh && chmod +x termix-setup.sh && ./termix-setup.sh
```

### WireGuard Setup (`wireguard-setup.sh`)

Download to a local file, make it executable, and run:

```bash
curl -fsSL https://raw.githubusercontent.com/rashidul-hasan/scripts/main/wireguard/wireguard-setup.sh -o wireguard-setup.sh && chmod +x wireguard-setup.sh && ./wireguard-setup.sh
```

Or using `wget`:

```bash
wget -qO wireguard-setup.sh https://raw.githubusercontent.com/rashidul-hasan/scripts/main/wireguard/wireguard-setup.sh && chmod +x wireguard-setup.sh && ./wireguard-setup.sh
```

### Immich Setup (`immich-setup.sh`)

Download to a local file, make it executable, and run:

```bash
curl -fsSL https://raw.githubusercontent.com/rashidul-hasan/scripts/main/immich/immich-setup.sh -o immich-setup.sh && chmod +x immich-setup.sh && ./immich-setup.sh
```

Or using `wget`:

```bash
wget -qO immich-setup.sh https://raw.githubusercontent.com/rashidul-hasan/scripts/main/immich/immich-setup.sh && chmod +x immich-setup.sh && ./immich-setup.sh
```

---

## Clone Repository

```bash
git clone https://github.com/rashidul-hasan/scripts.git
cd scripts
```
