# linkvault
linkvault 
# LinkVault

A fast, lightweight, self-hosted bookmark and resource manager designed for local networks. LinkVault organizes saved web links into color-coded categories and named profiles while tracking prices, contacts, deadlines, personal observations, and screenshot attachments.

![LinkVault Dashboard Preview](screenshot.png)

## Features

- **Organized Masonry & List Views:** Responsive desktop and mobile drawer interface with dark and light themes.
- **Multi-Profile Workspaces:** Separate bookmark collections for different users or projects without login overhead on a trusted LAN.
- **Rich Bookmark Metadata:**
  - Automatic page title and description fetching with website favicons.
  - Personal observation and detailed notes field.
  - Price tracking with multi-currency support (`CZK`, `EUR`, `USD`, `GBP`) and historical price logs.
  - Contact cards with name/company, click-to-call phone numbers, and email links.
  - Interactive monthly **Due Calendar** to filter upcoming deadlines.
  - Multi-image screenshot attachments with full-screen lightbox previews.
- **Instant Search & Filtering:** Search across titles, URLs, descriptions, observations, categories, contacts, phone numbers, and tags.
- **Recycle Bin & Portable Backups:** Soft-delete links with restore support, plus one-click **JSON** and **YAML** export and import.

## Platform & Dependencies

LinkVault is built for **Debian 13 (Trixie)** and runs behind **lighttpd** on a local area network (LAN).

### System Packages
- `python3-flask` — Backend web framework and REST API
- `python3-gunicorn` & `gunicorn` — WSGI application server
- `python3-yaml` — YAML import/export support
- `lighttpd` — Reverse proxy and static asset server
- `sqlite3` — Embedded relational database

## Quick Installation

1. Download or clone the repository onto your Debian Trixie server.
2. Make the installer script executable and run it as `root`:

```bash
chmod +x install-linkvault.sh
bash install-linkvault.sh
```

3. Open the web interface from any device on your LAN:

```text
http://<SERVER_IP>/vault/
```

## Directory Layout

| Path | Purpose |
| :--- | :--- |
| `/var/www/html/vault/` | Application code (`app.py`), HTML templates, and static assets |
| `/var/lib/linkvault/linkvault.db` | SQLite database (stored outside the public web root) |
| `/var/lib/linkvault/uploads/` | Uploaded screenshot attachments |
| `/etc/systemd/system/linkvault.service` | Systemd service running Gunicorn on `127.0.0.1:8080` |
| `/etc/lighttpd/conf-available/50-linkvault.conf` | Reverse-proxy rules for `/vault/` |

## Database Backup

To safely back up the SQLite database while the service is running, use SQLite's online backup command:

```bash
sqlite3 /var/lib/linkvault/linkvault.db ".backup '/var/lib/linkvault/linkvault-backup-\$(date +%F).db'"
```

## Security Notes

- LinkVault is intended for **LAN-only** deployments and does not include user authentication.
- Gunicorn binds exclusively to `127.0.0.1:8080` and is reverse-proxied through `lighttpd` on port `80`.
- Direct HTTP access to `.py` source files and `/var/lib/linkvault/` is blocked.

## License

MIT License
