# bckosprey

Backup script for the **osprey** Proxmox VM at the Cape Coral, FL property, with Zabbix monitoring integration.

## Overview

osprey is a critical infrastructure node running:

- **Home Assistant** (Docker) — home automation
- **Zabbix Proxy** (Docker) — relays monitoring data to the Zabbix server
- **cloudflared** — Cloudflare tunnel client
- **Mosquitto** (Docker, `~/projects/osprey-mqtt`) — MQTT broker bridged to the Naperville weewx feed
- **Tab5 weather dashboard** (Docker, `~/projects/esphomescwvue`) — ESPHome firmware and KTBW radar frames for the M5Stack Tab5
- **Dynamic DNS** — cronjob keeping `ddns.jackkozik.net` current
- **Dual-network bridge** — `ens18` (main LAN 192.168.0.x / Quantum Fiber) and `wls16` (IoT/Naboo 192.168.10.x via WiFi)

This script captures enough state to fully reconstruct the VM from scratch.

## What Gets Backed Up

| Path | Contents |
|---|---|
| `/home/jkozik/projects` | Docker Compose files, `.env` files, scripts |
| `/etc` | System and service configuration, network interfaces, cron |
| `/var/lib/zabbix` | Zabbix agent state (included if present) |
| `service_state_<timestamp>.txt` | Live snapshot of running containers, routes, crontabs, systemd status |

### Exclusions

Large or reconstructible files are excluded to keep archives small:

- `home-assistant_v2.db*` — HA recorder SQLite database (can be gigabytes)
- `deps/`, `__pycache__/`, `*.pyc` — Python dependencies
- `~/projects/esphomescwvue/config/.esphome` and `radar/www` — Tab5 firmware build output (over 1 GB) and radar frames, recreated automatically
- Standard system paths: `/tmp`, `/proc`, `/sys`, `/dev`, `/var/cache`, etc.

## Archive Storage

Archives are stored locally at `/home/jkozik/backups/osprey/` and rsynced to a **Synology RS820+ NAS** at `synology.kozik.net::NetBackup/osprey`. The last 5 local archives are retained; older ones are pruned automatically. Local archives contain passwords, so they are readable by root only (mode 600).

## Usage

```bash
# Full backup with Synology sync
sudo /home/jkozik/projects/bckosprey/bckosprey.sh

# Skip Synology sync (test archive creation only)
sudo /home/jkozik/projects/bckosprey/bckosprey.sh --no-sync

# Dry run (no files created)
sudo /home/jkozik/projects/bckosprey/bckosprey.sh --dry-run

# Custom exclusions
sudo /home/jkozik/projects/bckosprey/bckosprey.sh --exclude-file /path/to/excludes.txt
```

## Schedule

Runs daily via root crontab:

```
15 2 * * * /home/jkozik/projects/bckosprey/bckosprey.sh >> /var/log/bckosprey/cron.log 2>&1
```

To switch to **weekly** (Sunday 2:15 AM):

```
15 2 * * 0 /home/jkozik/projects/bckosprey/bckosprey.sh >> /var/log/bckosprey/cron.log 2>&1
```

## Logs

Timestamped logs are written to `/var/log/bckosprey/`. The last 10 log files are retained.

```bash
# View most recent log
ls -t /var/log/bckosprey/backup_*.log | head -1 | xargs tail -50
```

## Zabbix Monitoring

Two items monitor backup health on the `osprey` host (agent direct to Zabbix server via `ddns.jackkozik.net:10050`):

### UserParameters

Defined in `/etc/zabbix/zabbix_agent.d/bckosprey.conf`:

```
# Age in seconds of the newest backup archive
UserParameter=bckosprey.backup.age,find /home/jkozik/backups/osprey -maxdepth 1 -name "osprey.*.tar.gz" -printf "%T@\n" 2>/dev/null | sort -n | tail -1 | awk '{if ($1) printf "%d", systime()-$1; else print 999999}'

# Exit status of last backup run (0=success, 1=archive failed, 2=archive OK but Synology copy failed, 99=never ran)
UserParameter=bckosprey.backup.status,if [ -f /home/jkozik/backups/osprey/last_backup_status ]; then cat /home/jkozik/backups/osprey/last_backup_status; else echo 99; fi
```

### Items

| Name | Key | Type |
|---|---|---|
| Osprey backup age | `bckosprey.backup.age` | Numeric (unsigned), units: `s` |
| Osprey backup last exit status | `bckosprey.backup.status` | Numeric (unsigned) |

### Triggers

| Name | Expression | Severity |
|---|---|---|
| Osprey backup has not run in 25 hours | `last(/osprey/bckosprey.backup.age)>90000` | Average |
| Osprey backup last run failed | `last(/osprey/bckosprey.backup.status)<>0` | High |

**Status 2** (added 2026-12-27): the local archive is good but the copy to the Synology failed. The "last run failed" trigger fires on any non-zero value, so it needs no change. Before this, a failed copy left the old `0` in place. To troubleshoot, see the newest log in `/var/log/bckosprey/`.

**Switching to weekly monitoring:** change the age trigger threshold from `90000` (25 hours) to `608400` (169 hours).

## Files

```
/home/jkozik/projects/bckosprey/
└── bckosprey.sh          # Main backup script
└── README.md             # This file

/home/jkozik/backups/osprey/
├── osprey.YYYYMMDD.HHMMSS.tar.gz   # Backup archives (last 5 kept)
├── service_state_*.txt              # Live state snapshots (last 5 kept)
└── last_backup_status               # Exit status of last run (0, 1 or 2)

/var/log/bckosprey/
└── backup_YYYYMMDD_HHMMSS.log      # Run logs (last 10 kept)
```

## Dependencies

- `rsync` — Synology sync
- `ssh` key at `/home/jkozik/.ssh/id_rsaFromLinode5` — authentication to NAS (port 2200)
- `zabbix-agent` — monitoring
- `tar`, `find`, `du` — standard utils, present on all Debian systems
