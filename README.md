# HomeLab Infrastructure and Private Cloud

A modular, self-hosted infrastructure setup designed for Debian ARM64 environments. This repository combines bare-metal networking, power management, backups, and alerting with Docker Compose orchestration to run a private family cloud on low-power hardware.

[![Status](https://img.shields.io/badge/status-stable-green?style=flat-square)](https://github.com/iago-fernandez/homelab/releases)
[![Platform](https://img.shields.io/badge/platform-Docker-yellow.svg)](https://www.docker.com/)
[![License](https://img.shields.io/badge/license-MIT-orange?style=flat-square)](LICENSE)

> **Disclaimer:** This repository is a sanitized snapshot of a live production environment. All private domains, device IPs, passwords, tokens, and cryptographic keys have been redacted. Generic placeholders and `.example` templates are provided so the stack can be replicated cleanly without exposing secrets.

## Architecture Overview

The host follows a hybrid layout: latency-sensitive networking, printing, power management, backups, and alerting run directly on Debian bare metal, while user-facing services run in isolated Docker containers behind a single reverse proxy.

* **Orchestration:** Docker Compose managing an isolated internal bridge network (`proxy_net`) with zero database ports exposed on the host.
* **Networking:** WireGuard VPN running in the host kernel as the sole externally reachable port (`51820/udp`).
* **Security:** Uncomplicated Firewall (UFW) with default deny incoming policy, SSH hardening (`PermitRootLogin no`, `X11Forwarding no`), automated Debian security updates via `unattended-upgrades` (without automatic reboots), and strict `600` permissions on environment secret files.
* **Routing and TLS:** Nginx Proxy Manager terminating Let's Encrypt wildcard HTTPS (DNS-01) for all internal services, with its admin port bound strictly to `127.0.0.1:81` for emergency SSH-tunnel recovery.
* **Hardware Management:** Network UPS Tools (NUT) monitoring the UPS over USB and executing a graceful `docker compose down` before host shutdown on low battery.
* **Network Printing:** CUPS and Avahi (mDNS) providing driverless IPP and AirPrint printing across LAN and VPN subnets.
* **Backups:** Automated nightly encrypted Restic snapshots via `systemd` timers capturing hot PostgreSQL and MariaDB dumps, service data, `.env` files, and host `/etc` configurations, paired with an on-demand incremental SFTP off-site pull script.
* **Notifications:** Severity-based Telegram alerting (`CRITICAL`, `WARNING`, and silent `INFO`) wired into NUT power events, nightly Restic backups, off-site pull reminders, IPP and SNMP Printer-MIB (RFC 2790 and RFC 3805) printer monitoring, boot telemetry, and Beszel thresholds.

### Core Services

* **Homepage:** Local dashboard with tabbed views (`Applications` and `System`), Docker container status indicators, and `customapi` widgets displaying printer consumable levels from a read-only JSON export.
* **Beszel:** Lightweight host and container telemetry dashboard communicating with `beszel-agent` over a shared local Unix socket.
* **Seafile:** Private cloud storage, file synchronization, and WebDAV server backed by a dedicated MariaDB instance and Memcached.
* **Vaultwarden:** Lightweight Rust password manager compatible with official Bitwarden clients.
* **Stirling PDF:** Self-hosted PDF toolkit (`ultra-lite` image) with a strict memory cap for merging, splitting, compressing, and signing documents locally.
* **Home Library System:** Full-stack home book catalog (Rust/Axum API and SvelteKit SPA) backed by an isolated PostgreSQL 16 instance.
* **Nginx Proxy Manager:** Internal reverse proxy and automatic wildcard certificate renewal.

## Deployment Environment

* **Hardware:** Raspberry Pi 4 Model B (ARM64, 4 GB LPDDR4 RAM) booting from an external USB 3.0 SSD.
* **Power Protection:** USB-connected UPS monitored by `nut-monitor`, configured for graceful container shutdown on critical battery and automatic recovery on power restoration.

## Repository Structure

```text
.
├── baremetal
│   ├── backup                   # Restic nightly backup script, systemd units, and SFTP pull client
│   ├── notifications            # Severity-based Telegram alerting, printer monitor, and systemd timers
│   ├── nut                      # Sanitized Network UPS Tools configuration templates
│   └── wireguard                # WireGuard interface template and client management scripts
├── docker
│   ├── docker-compose.yml       # Container stack definition
│   ├── .env.example             # Environment variable template
│   └── homepage                 # Dashboard layout, widgets, and styling
├── .gitignore                   # Strict boundary for volumes, secrets, and runtime data
└── README.md                    # Project documentation
```

## Bare-Metal Configuration

### Firewall Policy (UFW)

All incoming traffic is denied by default. Only WireGuard is exposed externally; all other services are restricted to the LAN (`192.168.1.0/24`), WireGuard VPN (`10.8.0.0/24`), or internal Docker bridge (`172.18.0.0/16`).

```bash
# Default policies
sudo ufw default deny incoming
sudo ufw default allow outgoing

# External ingress (VPN only)
sudo ufw allow 51820/udp comment 'WireGuard VPN'

# Internal LAN and VPN access
sudo ufw allow from 192.168.1.0/24 to any port 22 proto tcp comment 'SSH LAN'
sudo ufw allow from 10.8.0.0/24 to any port 22 proto tcp comment 'SSH VPN'
sudo ufw allow from 192.168.1.0/24 to any port 80,443 proto tcp comment 'NPM HTTPS LAN'
sudo ufw allow from 10.8.0.0/24 to any port 80,443 proto tcp comment 'NPM HTTPS VPN'
sudo ufw allow from 192.168.1.0/24 to any port 631 proto tcp comment 'CUPS LAN'
sudo ufw allow from 10.8.0.0/24 to any port 631 proto tcp comment 'CUPS VPN'
sudo ufw allow from 192.168.1.0/24 to any port 5353 proto udp comment 'mDNS LAN'
sudo ufw allow from 10.8.0.0/24 to any port 5353 proto udp comment 'mDNS VPN'

# Internal Docker proxy bridge to host services
sudo ufw allow from 172.18.0.0/16 to any port 3000 proto tcp comment 'Docker bridge to Homepage'
sudo ufw allow from 172.18.0.0/16 to any port 631 proto tcp comment 'Docker bridge to CUPS'

sudo ufw enable
```

### Installing Bare-Metal Scripts and Timers

1. Copy the scripts from `baremetal/backup/` and `baremetal/notifications/` into `/usr/local/sbin/`:
   * Root-only scripts (`homelab-backup.sh`, `check-offsite-backup.sh`, `check-printers.sh`): `chmod 750`, owned by `root:root`.
   * NUT-callable scripts (`notify-telegram.sh`, `nut-notify.sh`): `chmod 755`, owned by `root:root`.
2. Create `/etc/homelab-backup.env` (`chmod 600 root:root`) and `/etc/homelab-notify.env` (`chmod 640 root:nut`) from their `.example` templates.
3. Install the `systemd` `.service` and `.timer` unit files into `/etc/systemd/system/`, reload, and enable them:

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now homelab-backup.timer homelab-offsite-check.timer homelab-printer-check.timer
sudo systemctl enable homelab-boot-notify.service
```

### CUPS Behind Reverse Proxy

When exposing the CUPS web interface through Nginx Proxy Manager over HTTPS, add these two directives to `/etc/cups/cupsd.conf` so host header validation and admin/cancel actions work without TLS upgrade errors:

```text
ServerAlias *
DefaultEncryption IfRequested
```

## Quick Start

### Prerequisites

* Debian-based host system (Raspberry Pi OS or Debian Bookworm/Trixie).
* Docker Engine, Docker Compose plugin, and `restic`.
* WireGuard kernel module support.

### Initialization

1. Clone the repository with submodules:

```bash
git clone --recurse-submodules https://github.com/iago-fernandez/homelab.git
cd homelab/docker
```

2. Create `.env` from the template and lock down its permissions:

```bash
cp .env.example .env
chmod 600 .env
nano .env
```

3. Start the containerized stack:

```bash
docker compose up -d
```

4. Configure proxy hosts in Nginx Proxy Manager (accessible initially via SSH tunnel `ssh -L 8181:127.0.0.1:81 <host>` on `http://localhost:8181`, then over HTTPS once the wildcard certificate is issued).

## Backup and Disaster Recovery

Nightly backups run at `03:30` via `homelab-backup.timer` and store encrypted, deduplicated snapshots in a local Restic repository with GFS retention (`7 daily`, `4 weekly`, `6 monthly`) and automatic 5% data integrity checks. Every snapshot captures:

* Hot SQL dumps of PostgreSQL and MariaDB.
* Container application state (`vaultwarden_data`, `nginx_data`, `beszel_data`, `home-library-api/uploads`) and `.env` files.
* Host bare-metal configuration (`/etc/wireguard`, `/etc/nut`, `/etc/cups`, `/etc/ufw`, `/etc/ssh/sshd_config`, `/etc/ssh/sshd_config.d`, `/etc/homelab-backup.env`, `/etc/homelab-notify.env`).

Off-site replication is performed on demand from a secondary desktop machine via `baremetal/backup/pull-offsite-backup.ps1` using `rclone` over read-only SFTP (`sftp-server -R`) with MD5 verification, syncing both the encrypted Restic repository and large Seafile storage. To rebuild on a fresh host, clone this repository, restore `/etc` configs, `.env` files, and SQL dumps from the off-site Restic snapshot using `RESTIC_PASSWORD`, restore the Seafile data directory, and run `docker compose up -d`.

## Contributing

Contributions regarding infrastructure hardening or automation efficiency are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md) for guidelines.

## License

This project is licensed under the MIT License. See [LICENSE](LICENSE) for details.
