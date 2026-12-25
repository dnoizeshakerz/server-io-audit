# server-io-audit

A standalone, read-only, zero-dependency Bash diagnostic script for troubleshooting **high disk I/O, load spikes, D-state stalls, RAID/storage latency, PHP session bloat, cron storms, and MySQL/MariaDB read bottlenecks** on Linux servers.

Designed to run safely on heavily overloaded production servers (RHEL / AlmaLinux / CloudLinux / Rocky / Ubuntu / Debian, including cPanel/WHM hosts) without hanging or making any system modifications.

---

## Features

- **100% Read-Only & Production-Safe** — Makes zero file, config, service, or database changes.
- **Non-Hanging by Design** — Every external tool (`iostat`, `iotop`, `MegaCli64`, `perccli`, `mysql`, `/proc/<pid>/fd`) is wrapped with `timeout`.
- **Safe O(1) Session Bloat Detection** — Checks PHP session directory inode byte sizes via `stat` instead of running `ls`/`find` on multi-million-file ext4 directories.
- **Automated Red-Flag Triage** — Prints a prioritized `[CRITICAL]` / `[WARNING]` summary at the bottom and automatically saves a clean, ANSI-stripped report file.
- **Graceful Fallbacks** — Works out of the box even when `iostat`, `iotop`, or RAID tools aren't installed (falls back to `/proc/diskstats` and Python3 `/proc/<pid>/io` delta sampling).

---

## Quick Start

### Run directly over SSH (no upload needed)
```bash
ssh root@<server-ip> "bash -s" < server-io-audit.sh
```
*(With a custom SSH port, add `-p <port>`.)*

### Or download and run on the server
```bash
curl -fsSLO https://raw.githubusercontent.com/dnoizeshakerz/server-io-audit/main/server-io-audit.sh
chmod +x server-io-audit.sh
sudo ./server-io-audit.sh
```

---

## CLI Options

| Flag | Description |
|---|---|
| `-o, --output <path>` | Custom path for the saved report *(defaults to `/root/io-audit-<host>-<timestamp>.txt` to avoid writing to a potentially wedged `/tmp`)* |
| `--quick` | Faster sampling intervals (1s) for severely overloaded servers |
| `--no-mysql` | Skip Section 9 (MySQL/MariaDB audit) |
| `--no-color` | Disable ANSI colors in terminal output |
| `-h, --help` | Show usage information |

### Examples
```bash
# Standard full audit (saves to /root/io-audit-<host>-<timestamp>.txt)
sudo ./server-io-audit.sh

# Fast snapshot on a struggling host, saved to a custom file
sudo ./server-io-audit.sh --quick -o /root/incident-snapshot.txt

# Skip MySQL checks (e.g., web-only or non-MySQL server)
sudo ./server-io-audit.sh --no-mysql
```

---

## What It Audits (10 Sections)

1. **System, Load Average, CPU & Memory / Swap**
   - OS/kernel, vCPU count, uptime/load average, `free -h`, swap exhaustion %, `vm.swappiness`, `vm.min_free_kbytes`, and `/proc/meminfo` (`Dirty`, `Writeback`, `Slab`, `AnonPages`).
2. **Block Devices, Capacity, Inodes & Live Disk I/O**
   - `lsblk` (rotational HDD vs. SSD/NVMe & I/O scheduler), `df -hT`, `df -i`, `vmstat`, and `iostat -xz` (or `/proc/diskstats` fallback).
3. **Hardware & Software RAID Health**
   - Auto-detects `perccli`/`storcli`, legacy `MegaCli64` (Virtual Drive state, WriteBack cache policy, physical media/predictive errors, BBU/SOH status), Linux `mdadm` (`/proc/mdstat`), and `zpool`.
4. **Process States, D-State Deep Dive & Live Per-Process I/O**
   - Process state counts (`R`/`S`/`D`/`Z`), top CPU/memory consumers, D-state processes grouped by user & command, oldest blocked processes with `wchan` and sample open file descriptors, plus `iotop` (or Python3 `/proc/<pid>/io` 2s delta fallback).
5. **PHP Session Directory Bloat & `/tmp` Audit**
   - Instant `stat` directory inode check across `/tmp`, `/var/lib/php/session*`, and `/var/cpanel/php/sessions/*` (flags directories > 1 MB / > 10 MB) + counts stacked `clean_user_php_sessions` / `sessionclean` processes.
6. **Active Backups, Snapshot Drivers & Malware Scanners**
   - Detects Acronis (`snapapi_prht` / `snapapi26`), Veeam (`veeamsnap`), JetBackup, R1Soft/Idera (`hcpdriver`), cPanel backups, `rsync`/`tar`/`borg`/`restic`, Imunify360 (`rustbolit`, `imunify-realtime-av`), ClamAV, Maldet, and `auditd`.
7. **Web / PHP Worker Concentration & Cron Storm Audit**
   - Counts `lsphp`, `php-fpm`, `php-cgi`, `httpd`/`apache2`, `nginx`, `litespeed`, `jailshell`, and `setupvirtfs` by user, and ranks crontabs by total active entries and per-minute (`* * * * *`) schedules.
8. **Kernel Ring Buffer Errors (`dmesg -T`)**
   - Scans for `page allocation failure`, `snapapi`, `blocked for more than` / `hung_task`, OOM-killer events, SCSI/MegaRAID resets, and ext4/XFS I/O errors.
9. **MySQL / MariaDB Health & Read I/O Audit**
   - Detects **duplicate directives in `/etc/my.cnf`** (where a later line silently overrides an earlier value).
   - Verifies `tmpdir` backing device (flags loopback `/dev/loop*` mounts).
   - Summarizes InnoDB vs. MyISAM table count, data GB, and index GB.
   - Calculates live rates: `Table_open_cache_misses/sec`, MyISAM `Key_reads/sec`, InnoDB buffer pool hit ratio, `Select_scan/sec`, `Table_locks_waited`, and `Aborted_connects/sec`.
   - Captures active non-Sleep queries, processlist summary, and top `performance_schema` digests (if enabled).
10. **Automated Red-Flag Summary**
    - Consolidates all `[CRITICAL]` and `[WARNING]` findings into an immediate triage list at the end of the report.

---

## Requirements

- **Required:** `bash` 4+, standard GNU coreutils / `procps` (`ps`, `vmstat`, `free`, `df`, `lsblk`, `dmesg`).
- **Recommended (auto-detected if present):** `sysstat` (`iostat`), `iotop` (or `python3`), `mysql` client, and vendor RAID CLI (`perccli64` / `storcli64` / `MegaCli64`).
- **Privileges:** Run as `root` (or via `sudo`) for full visibility into RAID controllers, `/proc/<pid>/io`, `/proc/<pid>/fd`, crontabs, and local MySQL socket authentication.

---

## License

MIT
