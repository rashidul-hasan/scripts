# scripts

Personal collection of cross-platform automation and setup scripts.

## Available Scripts

| Script | Description | Guide |
| :--- | :--- | :--- |
| **RustDesk Setup** | Interactive VPS (Docker Compose `hbbs` + `hbbr`), cross-platform client installer/configurator (Linux, macOS, Windows Git Bash & WSL), encrypted backup/restore, and cleanup/uninstall. | [rustdesk/README.md](./rustdesk/README.md) |

---

## Quick Run (One-Liner)

### RustDesk Setup (`rustdesk-setup.sh`)

Download to a local file, make it executable, and run:

```bash
curl -fsSL https://raw.githubusercontent.com/rashidul-hasan/scripts/main/rustdesk/rustdesk-setup.sh -o rustdesk-setup.sh && chmod +x rustdesk-setup.sh && ./rustdesk-setup.sh
```

Or using `wget`:

```bash
wget -qO rustdesk-setup.sh https://raw.githubusercontent.com/rashidul-hasan/scripts/main/rustdesk/rustdesk-setup.sh && chmod +x rustdesk-setup.sh && ./rustdesk-setup.sh
```

---

## Clone Repository

```bash
git clone https://github.com/rashidul-hasan/scripts.git
cd scripts
```
