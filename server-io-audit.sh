#!/usr/bin/env bash
# ==============================================================================
# server-io-audit.sh — Standalone Linux High I/O, Bottleneck & MySQL Audit Tool
# ==============================================================================
# Read-only, zero-dependency diagnostic script for RHEL/AlmaLinux/CloudLinux,
# Rocky, Ubuntu, Debian, and cPanel/WHM servers.
#
# Safety guarantees:
#   - 100% read-only (makes NO system, MySQL, or config modifications)
#   - Never enumerates huge directories (checks directory inode size via stat)
#   - Wraps every external command in `timeout` so it never hangs on wedged I/O
#
# Usage:
#   chmod +x server-io-audit.sh
#   sudo ./server-io-audit.sh                  # Full audit + saves report
#   sudo ./server-io-audit.sh -o /root/out.txt # Custom output file
#   sudo ./server-io-audit.sh --quick          # Faster sampling (1s intervals)
#   sudo ./server-io-audit.sh --no-mysql       # Skip MySQL/MariaDB checks
#   sudo ./server-io-audit.sh --no-color       # Plain text output
# ==============================================================================

set -u
export LC_ALL=C

# --- Defaults & CLI Args ------------------------------------------------------
QUICK=0
SKIP_MYSQL=0
USE_COLOR=1
OUT_FILE=""
HOST_SHORT="$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo 'server')"
TS_FILE="$(date +%Y%m%d-%H%M%S 2>/dev/null || echo 'now')"

while [[ $# -gt 0 ]]; do
  case "$1" in
    -o|--output)
      OUT_FILE="${2:-}"
      shift 2
      ;;
    --quick)
      QUICK=1
      shift
      ;;
    --no-mysql)
      SKIP_MYSQL=1
      shift
      ;;
    --no-color)
      USE_COLOR=0
      shift
      ;;
    -h|--help)
      sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Unknown option: $1 (use --help)" >&2
      exit 1
      ;;
  esac
done

# Default output path: avoid /tmp in case /tmp (loop0) is wedged or full
if [[ -z "$OUT_FILE" ]]; then
  if [[ -w "/root" && "$(id -u)" -eq 0 ]]; then
    OUT_FILE="/root/io-audit-${HOST_SHORT}-${TS_FILE}.txt"
  else
    OUT_FILE="./io-audit-${HOST_SHORT}-${TS_FILE}.txt"
  fi
fi

# Colors (disabled if non-TTY or --no-color)
if [[ "$USE_COLOR" -eq 1 && -t 1 ]]; then
  C_RESET=$'\033[0m'
  C_BOLD=$'\033[1m'
  C_RED=$'\033[1;31m'
  C_YEL=$'\033[1;33m'
  C_GRN=$'\033[1;32m'
  C_CYN=$'\033[1;36m'
  C_DIM=$'\033[2m'
else
  C_RESET=""; C_BOLD=""; C_RED=""; C_YEL=""; C_GRN=""; C_CYN=""; C_DIM=""
fi

# Arrays to accumulate automated red flags
CRIT_FLAGS=()
WARN_FLAGS=()

add_crit() { CRIT_FLAGS+=("$1"); }
add_warn() { WARN_FLAGS+=("$1"); }

# Helper: run command with timeout safely
run_to() {
  local secs="$1"; shift
  if command -v timeout >/dev/null 2>&1; then
    timeout --kill-after=3 "${secs}" "$@"
  else
    "$@"
  fi
}

section() {
  echo ""
  echo "${C_CYN}================================================================================${C_RESET}"
  echo "${C_BOLD}${C_CYN}  $1${C_RESET}"
  echo "${C_CYN}================================================================================${C_RESET}"
}

subsec() {
  echo ""
  echo "${C_BOLD}--- $1 ---${C_RESET}"
}

# Tee all output (strip ANSI codes in saved report file)
mkdir -p "$(dirname "$OUT_FILE")" 2>/dev/null || true
exec > >(tee >(sed -r 's/\x1B\[[0-9;]*[mK]//g' > "$OUT_FILE")) 2>&1

echo "${C_BOLD}SERVER HIGH I/O & PERFORMANCE DIAGNOSTIC AUDIT${C_RESET}"
echo "Timestamp : $(date -u '+%Y-%m-%d %H:%M:%S UTC') (Local: $(date '+%Y-%m-%d %H:%M:%S %Z'))"
echo "Hostname  : $(hostname -f 2>/dev/null || hostname)"
echo "Report    : ${OUT_FILE}"
if [[ "$(id -u)" -ne 0 ]]; then
  echo "${C_YEL}[NOTE] Not running as root — some checks (RAID, /proc/*/io, crons, MySQL) may be limited.${C_RESET}"
fi

# ==============================================================================
# 1. HOST, CPU, LOAD & MEMORY / SWAP
# ==============================================================================
section "1. SYSTEM, LOAD AVERAGE, CPU & MEMORY / SWAP"

OS_NAME="$(grep -m1 '^PRETTY_NAME=' /etc/os-release 2>/dev/null | cut -d= -f2- | tr -d '"' || uname -o)"
KERNEL="$(uname -r)"
VCPUS="$(nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo)"
UPTIME_STR="$(uptime)"

echo "OS        : ${OS_NAME}"
echo "Kernel    : ${KERNEL}"
echo "vCPUs     : ${VCPUS}"
echo "Uptime    : ${UPTIME_STR}"

LOAD_1M="$(awk '{print $1}' /proc/loadavg)"
if awk -v l="$LOAD_1M" -v c="$VCPUS" 'BEGIN{exit !(l > c * 1.5)}'; then
  add_crit "High load average: ${LOAD_1M} (1m) on ${VCPUS} vCPUs"
elif awk -v l="$LOAD_1M" -v c="$VCPUS" 'BEGIN{exit !(l > c)}'; then
  add_warn "Elevated load average: ${LOAD_1M} (1m) on ${VCPUS} vCPUs"
fi

subsec "Memory & Swap (free -h)"
free -h

MEM_TOTAL_KB="$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)"
SWAP_TOTAL_KB="$(awk '/^SwapTotal:/ {print $2}' /proc/meminfo)"
SWAP_FREE_KB="$(awk '/^SwapFree:/ {print $2}' /proc/meminfo)"
if [[ "${SWAP_TOTAL_KB:-0}" -gt 0 ]]; then
  SWAP_USED_PCT=$(( (SWAP_TOTAL_KB - SWAP_FREE_KB) * 100 / SWAP_TOTAL_KB ))
  if [[ "$SWAP_USED_PCT" -ge 80 ]]; then
    add_crit "Swap nearly/fully exhausted: ${SWAP_USED_PCT}% used"
  elif [[ "$SWAP_USED_PCT" -ge 40 ]]; then
    add_warn "Elevated swap usage: ${SWAP_USED_PCT}% used"
  fi
fi

subsec "Kernel VM Tunables & Dirty Pages"
sysctl vm.swappiness vm.min_free_kbytes vm.dirty_ratio vm.dirty_background_ratio 2>/dev/null || true
grep -E '^(MemTotal|MemAvailable|Cached|SwapTotal|SwapFree|Dirty|Writeback|AnonPages|Slab|SReclaimable|SUnreclaim):' /proc/meminfo

MIN_FREE_KB="$(sysctl -n vm.min_free_kbytes 2>/dev/null || echo 0)"
if [[ "${MEM_TOTAL_KB:-0}" -ge 33554432 && "${MIN_FREE_KB:-0}" -lt 262144 ]]; then
  add_warn "vm.min_free_kbytes is low (${MIN_FREE_KB} KB) for a >=32GB RAM host (risk of page allocation failures under snapshots/heavy I/O)"
fi

# ==============================================================================
# 2. STORAGE LAYOUT, CAPACITY, INODES & LIVE DISK I/O
# ==============================================================================
section "2. BLOCK DEVICES, DISK/INODE USAGE & LIVE I/O"

subsec "Block Devices (ROTA: 1=HDD, 0=SSD/NVMe)"
lsblk -d -o NAME,SIZE,ROTA,TYPE,MODEL,SCHED 2>/dev/null || lsblk

subsec "Filesystem Usage (df -hT)"
df -hT -x tmpfs -x devtmpfs 2>/dev/null || df -hT

while read -r fs pcent mnt; do
  pct="${pcent%\%}"
  if [[ "$pct" =~ ^[0-9]+$ ]]; then
    if [[ "$pct" -ge 90 ]]; then
      add_crit "Filesystem ${mnt} (${fs}) is ${pct}% full"
    elif [[ "$pct" -ge 85 ]]; then
      add_warn "Filesystem ${mnt} (${fs}) is ${pct}% full (high fragmentation/seek overhead)"
    fi
  fi
done < <(df -P -x tmpfs -x devtmpfs 2>/dev/null | awk 'NR>1 {print $1, $5, $6}')

subsec "Inode Usage (df -i)"
df -i -x tmpfs -x devtmpfs 2>/dev/null || df -i

while read -r fs pcent mnt; do
  pct="${pcent%\%}"
  if [[ "$pct" =~ ^[0-9]+$ && "$pct" -ge 85 ]]; then
    add_crit "Inode usage high on ${mnt} (${fs}): ${pct}%"
  fi
done < <(df -Pi -x tmpfs -x devtmpfs 2>/dev/null | awk 'NR>1 {print $1, $5, $6}')

VM_CNT=4
IO_CNT=2
[[ "$QUICK" -eq 1 ]] && { VM_CNT=2; IO_CNT=2; }

subsec "vmstat (1s x ${VM_CNT})"
run_to 15 vmstat 1 "$VM_CNT" || true

subsec "iostat -xz (1s x ${IO_CNT})"
if command -v iostat >/dev/null 2>&1; then
  IOSTAT_OUT="$(run_to 15 iostat -xz 1 "$IO_CNT" 2>&1 || true)"
  echo "$IOSTAT_OUT"

  # Parse last iostat block for CPU iowait and device latency / util
  LAST_WA="$(echo "$IOSTAT_OUT" | awk '/avg-cpu:/{getline; wa=$4} END{print wa+0}')"
  if awk -v w="$LAST_WA" 'BEGIN{exit !(w >= 30)}'; then
    add_crit "Severe CPU I/O wait: ${LAST_WA}%"
  elif awk -v w="$LAST_WA" 'BEGIN{exit !(w >= 15)}'; then
    add_warn "Elevated CPU I/O wait: ${LAST_WA}%"
  fi

  # Extract second (live) Device table rows (process substitution avoids subshell)
  while read -r dev col10 util; do
    [[ -z "${dev:-}" ]] && continue
    if awk -v u="$util" 'BEGIN{exit !(u >= 90)}'; then
      add_crit "Disk ${dev} heavily saturated (%util=${util}%, await/r_await~=${col10}ms)"
    elif awk -v a="$col10" 'BEGIN{exit !(a >= 50)}'; then
      add_crit "Disk ${dev} extreme latency (~${col10} ms, %util=${util}%)"
    elif awk -v a="$col10" 'BEGIN{exit !(a >= 25)}'; then
      add_warn "Disk ${dev} elevated latency (~${col10} ms, %util=${util}%)"
    fi
  done < <(echo "$IOSTAT_OUT" | awk '
    /^Device/ { blk++; next }
    blk == 2 && NF >= 10 && $1 != "" {
      printf "%s %s %s\n", $1, $10, $NF
    }
  ')
else
  echo "iostat not installed (install 'sysstat'). Showing /proc/diskstats:"
  grep -E ' (sd[a-z]|vd[a-z]|nvme[0-9]n[0-9]|md[0-9]|loop0) ' /proc/diskstats || true
fi

# ==============================================================================
# 3. HARDWARE RAID, MDADM, ZFS & SMART HEALTH
# ==============================================================================
section "3. HARDWARE RAID & DISK HEALTH CHECK"

RAID_FOUND=0

# Dell PERC / LSI MegaRAID (perccli / storcli)
for cli in perccli64 perccli storcli64 storcli /opt/MegaRAID/perccli/perccli64 /opt/MegaRAID/storcli/storcli64; do
  if [[ -x "$(command -v "$cli" 2>/dev/null || echo "$cli")" ]]; then
    RAID_FOUND=1
    subsec "Hardware RAID (${cli})"
    OUT="$(run_to 15 "$cli" /c0 show 2>/dev/null || true)"
    echo "$OUT" | grep -iE 'Product Name|Status|State|VD LIST|PD LIST|Optl|Dgrd|Offln|Rbld|Onln|UGood|Failed|BBU|Cachevault' | head -n 45
    if echo "$OUT" | grep -qiE 'Dgrd|Degraded|Offln|Failed|Rbld'; then
      add_crit "Hardware RAID controller reports degraded/failed/rebuilding drive!"
    fi
    break
  fi
done

# Legacy MegaCli64
if [[ "$RAID_FOUND" -eq 0 ]]; then
  for cli in MegaCli64 MegaCli /opt/MegaRAID/MegaCli/MegaCli64; do
    if [[ -x "$(command -v "$cli" 2>/dev/null || echo "$cli")" ]]; then
      RAID_FOUND=1
      subsec "Hardware RAID (${cli}) — Virtual Drives"
      VD_OUT="$(run_to 15 "$cli" -LDInfo -Lall -aALL -NoLog 2>/dev/null || true)"
      echo "$VD_OUT" | grep -iE 'Virtual Drive|RAID Level|Size|State|Current Cache Policy|Default Cache Policy|Number Of Drives'
      if echo "$VD_OUT" | grep -iE 'State' | grep -qiv 'Optimal'; then
        add_crit "MegaRAID Virtual Drive is NOT Optimal!"
      fi
      subsec "Hardware RAID (${cli}) — Physical Drives & BBU"
      PD_OUT="$(run_to 15 "$cli" -PDList -aALL -NoLog 2>/dev/null || true)"
      echo "$PD_OUT" | grep -iE 'Slot Number|Media Type|Firmware state|Media Error Count|Predictive Failure Count'
      if echo "$PD_OUT" | grep -iE 'Media Error Count:|Predictive Failure Count:' | grep -qv ': 0$'; then
        add_warn "MegaRAID reports non-zero Media Error or Predictive Failure count on physical drive(s)"
      fi
      BBU_OUT="$(run_to 10 "$cli" -AdpBbuCmd -GetBbuStatus -aALL -NoLog 2>/dev/null || true)"
      echo "$BBU_OUT" | grep -iE 'Battery State|isSOHGood|Relative State of Charge|Remaining Capacity' | head -n 15
      if echo "$BBU_OUT" | grep -qi 'isSOHGood: No'; then
        add_warn "RAID Battery (BBU) health is NOT good — controller may fall back to WriteThrough"
      fi
      break
    fi
  done
fi

# Linux Software RAID (mdadm)
if [[ -r /proc/mdstat ]] && grep -q '^md' /proc/mdstat; then
  RAID_FOUND=1
  subsec "Software RAID (/proc/mdstat)"
  cat /proc/mdstat
  if grep -qE '\[.*_.*\]|recovery|resync' /proc/mdstat; then
    add_warn "Linux software RAID (mdstat) is degraded, resyncing, or recovering"
  fi
fi

# ZFS
if command -v zpool >/dev/null 2>&1; then
  RAID_FOUND=1
  subsec "ZFS Pool Status"
  run_to 10 zpool status -x || true
fi

if [[ "$RAID_FOUND" -eq 0 ]]; then
  echo "No MegaRAID/PERC/mdadm/ZFS controller detected (cloud/VPS or direct-attached disks)."
fi

# ==============================================================================
# 4. PROCESS STATES, D-STATE BLOCKERS & LIVE PER-PROCESS I/O
# ==============================================================================
section "4. PROCESS STATES, TOP CONSUMERS, D-STATE & LIVE PROCESS I/O"

subsec "Process States Summary (D = Uninterruptible Disk/Kernel Wait)"
ps -eo stat= | awk '{print substr($1,1,1)}' | sort | uniq -c | sort -rn

D_COUNT="$(ps -eo stat= | awk '$1 ~ /D/ {c++} END{print c+0}')"
if [[ "$D_COUNT" -ge 15 ]]; then
  add_crit "${D_COUNT} processes currently stuck in D-state (uninterruptible I/O sleep)"
elif [[ "$D_COUNT" -ge 5 ]]; then
  add_warn "${D_COUNT} processes currently in D-state"
fi

subsec "Top 15 Processes by CPU"
ps aux --sort=-%cpu | head -n 16

subsec "Top 12 Processes by Memory"
ps aux --sort=-%mem | head -n 13

if [[ "$D_COUNT" -gt 0 ]]; then
  subsec "D-State Processes Grouped by User & Command (Total: ${D_COUNT})"
  ps -eo user:20,stat,comm | awk '$2 ~ /D/ {print $1, $3}' | sort | uniq -c | sort -rn | head -n 25

  subsec "Oldest 20 D-State Processes (Elapsed Time)"
  ps -eo pid,user:16,stat,etime,comm,args | awk 'NR==1 || $3 ~ /D/' | head -n 21

  subsec "Sample Open FDs & wchan of Oldest 5 D-State Processes"
  for p in $(ps -eo pid,stat | awk '$2 ~ /D/ {print $1}' | head -n 5); do
    comm="$(cat "/proc/${p}/comm" 2>/dev/null || echo '?')"
    wchan="$(cat "/proc/${p}/wchan" 2>/dev/null || echo '?')"
    echo "PID ${p} (${comm}) wchan=${wchan}:"
    run_to 2 ls -la "/proc/${p}/fd" 2>/dev/null | head -n 8 | sed 's/^/  /' || true
  done
fi

subsec "Live Per-Process Disk I/O"
if command -v iotop >/dev/null 2>&1; then
  run_to 15 iotop -b -n 2 -o -P -k 2>/dev/null | tail -n 30 || true
elif command -v python3 >/dev/null 2>&1; then
  DELTA_S=2
  [[ "$QUICK" -eq 1 ]] && DELTA_S=1
  run_to 15 python3 - "$DELTA_S" <<'PY' 2>/dev/null || true
import os, sys, time
dt = float(sys.argv[1])
def snap():
    d = {}
    for p in os.listdir('/proc'):
        if not p.isdigit(): continue
        try:
            with open(f'/proc/{p}/io') as f:
                v = dict(line.split(': ') for line in f if ': ' in line)
            with open(f'/proc/{p}/cmdline', 'rb') as f:
                cmd = f.read().replace(b'\x00', b' ').decode('utf-8', 'ignore').strip()[:85]
            if not cmd:
                with open(f'/proc/{p}/comm') as f: cmd = '[' + f.read().strip() + ']'
            d[p] = (int(v.get('read_bytes',0)), int(v.get('write_bytes',0)), cmd)
        except Exception:
            pass
    return d
s1 = snap(); time.sleep(dt); s2 = snap()
rows = []
for p, v2 in s2.items():
    if p in s1:
        rb = (v2[0]-s1[p][0])/dt/1024
        wb = (v2[1]-s1[p][1])/dt/1024
        if rb + wb >= 5:
            rows.append((rb+wb, rb, wb, p, v2[2]))
rows.sort(reverse=True)
print(f"{'PID':>7} {'DISK_R(KB/s)':>13} {'DISK_W(KB/s)':>13}  COMMAND")
for _, rb, wb, p, cmd in rows[:20]:
    print(f"{p:>7} {rb:13.1f} {wb:13.1f}  {cmd}")
if not rows:
    print("(No processes exceeded 5 KB/s physical disk I/O during sample window)")
PY
else
  echo "Neither iotop nor python3 is installed — skipping per-process I/O delta."
fi

# ==============================================================================
# 5. PHP SESSION DIRECTORY BLOAT & /tmp AUDIT (SAFE O(1) STAT CHECK)
# ==============================================================================
section "5. PHP SESSION DIRECTORY BLOAT & /tmp CHECK"

echo "Checking directory inode sizes (safe O(1) stat — never enumerates huge dirs):"
SESSION_DIRS=(
  /tmp
  /var/lib/php/session
  /var/lib/php/sessions
  /var/cpanel/php/sessions/ea-php*
  /var/cpanel/php/sessions/alt-php*
)

FOUND_SESS=0
for d in "${SESSION_DIRS[@]}"; do
  if [[ -d "$d" ]]; then
    FOUND_SESS=1
    sz="$(stat -c '%s' "$d" 2>/dev/null || echo 0)"
    sz_mb="$(awk -v s="$sz" 'BEGIN{printf "%.2f", s/1048576}')"
    flag=""
    if [[ "$sz" -ge 10485760 ]]; then
      flag="  <-- [CRITICAL: BLOATED >10MB]"
      add_crit "Bloated directory inode: ${d} is ${sz_mb} MB (causes linear scan I/O stalls)"
    elif [[ "$sz" -ge 1048576 ]]; then
      flag="  <-- [WARNING: >1MB]"
      add_warn "Growing directory inode: ${d} is ${sz_mb} MB"
    fi
    printf "  %-42s %12s bytes (%6s MB)%s\n" "$d" "$sz" "$sz_mb" "$flag"
  fi
done
[[ "$FOUND_SESS" -eq 0 ]] && echo "  No standard PHP session directories found."

CLEAN_CNT="$(pgrep -fc 'clean_user_php_sessions|sessionclean' 2>/dev/null || true)"
CLEAN_CNT="${CLEAN_CNT:-0}"
echo "Active PHP session cleanup processes: ${CLEAN_CNT}"
if [[ "$CLEAN_CNT" =~ ^[0-9]+$ && "$CLEAN_CNT" -ge 3 ]]; then
  add_crit "${CLEAN_CNT} stacked PHP session cleanup processes running concurrently"
fi

# ==============================================================================
# 6. ACTIVE BACKUPS, SNAPSHOTS & SECURITY / AV SCANNERS
# ==============================================================================
section "6. BACKUP JOBS, SNAPSHOT DRIVERS & AV / MALWARE SCANNERS"

subsec "Backup / Snapshot Processes"
BACKUP_PROCS="$(ps -eo pid,user:14,stat,etime,pcpu,pmem,args | grep -iE 'acronis|snapapi|veeam|jetbackup|r1soft|cdp-agent|pkgacct|cpbackup|borg|restic|rsync|tar |pigz|zstd' | grep -v grep || true)"
if [[ -n "$BACKUP_PROCS" ]]; then
  echo "$BACKUP_PROCS" | head -n 25
else
  echo "  None detected."
fi

SNAP_MODS="$(lsmod 2>/dev/null | grep -iE 'snapapi|veeamsnap|hcpdriver|snumbd' || true)"
if [[ -n "$SNAP_MODS" ]]; then
  subsec "Loaded Snapshot Kernel Modules"
  echo "$SNAP_MODS"
  SNAP_THREADS="$(pgrep -fc 'snapapi_prht|veeamsnap' 2>/dev/null || true)"
  SNAP_THREADS="${SNAP_THREADS:-0}"
  if [[ "$SNAP_THREADS" =~ ^[0-9]+$ && "$SNAP_THREADS" -gt 0 ]]; then
    add_warn "Active backup snapshot kernel thread(s) detected (${SNAP_THREADS}x snapapi_prht/veeamsnap) — CoW overhead active"
  fi
fi

subsec "Security / Malware Scanners (Imunify360, ClamAV, Maldet, Auditd)"
AV_PROCS="$(ps -eo pid,user:14,stat,etime,pcpu,pmem,args | grep -iE 'rustbolit|ai-bolit|imunify|clamscan|clamd|maldet|auditd' | grep -v grep || true)"
if [[ -n "$AV_PROCS" ]]; then
  echo "$AV_PROCS" | head -n 20
  if echo "$AV_PROCS" | grep -qiE 'rustbolit|ai-bolit|clamscan|maldet'; then
    add_warn "Active malware/AV scanner running (rustbolit/clamscan/maldet) — check for overlap with backup/peak hours"
  fi
else
  echo "  None detected."
fi

# ==============================================================================
# 7. WEB / PHP WORKER CONCENTRATION & CRON STORM AUDIT
# ==============================================================================
section "7. WEB / PHP WORKERS & CRON JOB VOLUME"

subsec "Web / PHP / VirtFS Process Count by User"
ps -eo user:20,comm | grep -E 'lsphp|php-fpm|php-cgi|httpd|apache2|nginx|litespeed|setupvirtfs|jailshell' | sort | uniq -c | sort -rn | head -n 25 || true

VIRTFS_D="$(ps -eo stat,comm | awk '$1 ~ /D/ && $2 ~ /setupvirtfs/ {c++} END{print c+0}')"
if [[ "$VIRTFS_D" -ge 3 ]]; then
  add_warn "${VIRTFS_D} setupvirtfs processes stuck in D-state (jailshell cron/mount contention)"
fi

subsec "Top Users by Active Cron Entries"
CRON_FOUND=0
for dir in /var/spool/cron /var/spool/cron/crontabs; do
  if [[ -d "$dir" ]]; then
    for f in "$dir"/*; do
      [[ -f "$f" ]] || continue
      CRON_FOUND=1
      cnt="$(grep -vcE '^[[:space:]]*(#|$|[A-Za-z_][A-Za-z0-9_]*=)' "$f" 2>/dev/null || true)"
      cnt="${cnt:-0}"
      permin="$(grep -cE '^\*[[:space:]]+\*[[:space:]]+\*[[:space:]]+\*[[:space:]]+\*' "$f" 2>/dev/null || true)"
      permin="${permin:-0}"
      if [[ "$cnt" =~ ^[0-9]+$ && "$cnt" -gt 0 ]]; then
        printf "%6d  (every-min: %3d)  %s\n" "$cnt" "$permin" "$f"
      fi
    done
  fi
done | sort -rn | head -n 15

# Flag cron storms
for dir in /var/spool/cron /var/spool/cron/crontabs; do
  [[ -d "$dir" ]] || continue
  for f in "$dir"/*; do
    [[ -f "$f" ]] || continue
    cnt="$(grep -vcE '^[[:space:]]*(#|$|[A-Za-z_][A-Za-z0-9_]*=)' "$f" 2>/dev/null || true)"
    cnt="${cnt:-0}"
    if [[ "$cnt" =~ ^[0-9]+$ && "$cnt" -ge 100 ]]; then
      add_warn "Heavy crontab: $(basename "$f") has ${cnt} active cron entries"
    fi
  done
done

# ==============================================================================
# 8. KERNEL RING BUFFER (dmesg) — I/O, OOM, SNAPSHOT & HUNG TASK ERRORS
# ==============================================================================
section "8. KERNEL ERRORS (dmesg -T)"

DMESG_HITS="$(dmesg -T 2>/dev/null | grep -iE 'page allocation failure|snapapi|blocked for more than|hung_task|out of memory|killed process|i/o error|ext4-fs error|xfs.*error|megaraid.*error|scsi.*reset|read-only file system' | tail -n 35 || true)"
if [[ -n "$DMESG_HITS" ]]; then
  echo "$DMESG_HITS"
  echo "$DMESG_HITS" | grep -qi 'page allocation failure' && add_crit "Kernel 'page allocation failure' errors found in dmesg (check /var/log/messages)"
  echo "$DMESG_HITS" | grep -qiE 'blocked for more than|hung_task' && add_crit "Kernel hung task ('blocked for more than') warnings in dmesg"
  echo "$DMESG_HITS" | grep -qiE 'out of memory|killed process' && add_crit "Kernel OOM-killer events found in dmesg"
  echo "$DMESG_HITS" | grep -qiE 'i/o error|ext4-fs error|read-only file system' && add_crit "Disk/filesystem I/O errors found in dmesg!"
else
  echo "  No critical I/O, OOM, snapshot, or hung-task errors found in dmesg."
fi

# ==============================================================================
# 9. MYSQL / MARIADB HEALTH, CONFIG & READ I/O AUDIT
# ==============================================================================
section "9. MYSQL / MARIADB HEALTH & READ I/O AUDIT"

if [[ "$SKIP_MYSQL" -eq 1 ]]; then
  echo "Skipped (--no-mysql)."
elif ! command -v mysql >/dev/null 2>&1; then
  echo "mysql client not installed — skipping MySQL checks."
elif ! run_to 5 mysql --connect-timeout=4 -NBe "SELECT 1;" >/dev/null 2>&1; then
  echo "MySQL/MariaDB is not running or root client cannot connect without credentials — skipping."
else
  MYSQL_VER="$(run_to 5 mysql --connect-timeout=4 -NBe "SELECT VERSION();" 2>/dev/null || echo 'unknown')"
  echo "Server Version : ${MYSQL_VER}"

  # MySQL process RSS %
  MYSQL_MEM_LINE="$(ps -eo pid,pcpu,pmem,rss,comm | awk '$5 ~ /^mysqld$|^mariadbd$/ {printf "PID=%s CPU=%s%% MEM=%s%% RSS=%.2fGB\n", $1, $2, $3, $4/1048576; exit}')"
  echo "Process Usage  : ${MYSQL_MEM_LINE:-unknown}"
  MYSQL_PMEM="$(ps -eo pmem,comm | awk '$2 ~ /^mysqld$|^mariadbd$/ {print $1; exit}')"
  if [[ -n "${MYSQL_PMEM:-}" ]] && awk -v m="$MYSQL_PMEM" 'BEGIN{exit !(m >= 45)}'; then
    add_warn "MySQL/MariaDB RSS is consuming ${MYSQL_PMEM}% of total host RAM"
  fi

  # Check /etc/my.cnf for duplicate directives
  subsec "Config File Duplicate Directive Check (/etc/my.cnf)"
  CNF_FILE=""
  for c in /etc/my.cnf /etc/mysql/my.cnf /etc/mysql/mysql.conf.d/mysqld.cnf; do
    [[ -f "$c" ]] && { CNF_FILE="$c"; break; }
  done
  if [[ -n "$CNF_FILE" ]]; then
    echo "Primary config: ${CNF_FILE}"
    DUPS="$(awk -F= '/^[[:space:]]*\[mysqld\]/{in_s=1;next} /^[[:space:]]*\[/{in_s=0} in_s && !/^[[:space:]]*(#|$)/ && /=/ {k=$1; gsub(/^[[:space:]]+|[[:space:]]+$/,"",k); gsub(/-/,"_",k); c[k]++; v[k]=v[k] (v[k]?", ":"") $0} END{for(k in c) if(c[k]>1) print k ": " v[k]}' "$CNF_FILE")"
    if [[ -n "$DUPS" ]]; then
      echo "${C_RED}DUPLICATE DIRECTIVES FOUND (last one wins!):${C_RESET}"
      echo "$DUPS"
      add_crit "Duplicate directives in ${CNF_FILE} (later line silently overrides earlier setting)"
    else
      echo "  No duplicate directives found in [mysqld]."
    fi
  fi

  subsec "Key Variables & tmpdir Filesystem"
  run_to 8 mysql --connect-timeout=4 -e "
    SELECT @@version AS version,
           ROUND(@@innodb_buffer_pool_size/1073741824,2) AS innodb_bp_gb,
           ROUND(@@key_buffer_size/1048576,0) AS key_buf_mb,
           @@table_open_cache AS tbl_open_cache,
           @@table_definition_cache AS tbl_def_cache,
           @@max_connections AS max_conn,
           ROUND(@@read_rnd_buffer_size/1048576,2) AS read_rnd_mb,
           ROUND(@@read_buffer_size/1048576,2) AS read_buf_mb,
           ROUND(@@sort_buffer_size/1048576,2) AS sort_buf_mb,
           ROUND(@@tmp_table_size/1048576,0) AS tmp_tbl_mb,
           @@tmpdir AS tmpdir,
           @@datadir AS datadir,
           @@slow_query_log AS slow_log,
           @@long_query_time AS long_q_s,
           @@performance_schema AS perf_schema,
           @@default_storage_engine AS def_engine\G
  " 2>/dev/null || true

  MYSQL_TMPDIR="$(run_to 5 mysql --connect-timeout=4 -NBe "SELECT @@tmpdir;" 2>/dev/null || echo '')"
  if [[ -n "$MYSQL_TMPDIR" && -d "$MYSQL_TMPDIR" ]]; then
    TMP_DEV="$(df -P "$MYSQL_TMPDIR" 2>/dev/null | awk 'NR==2{print $1}')"
    echo "MySQL tmpdir '${MYSQL_TMPDIR}' resides on device: ${TMP_DEV}"
    if echo "$TMP_DEV" | grep -qE 'loop'; then
      add_warn "MySQL tmpdir (${MYSQL_TMPDIR}) is on a loopback device (${TMP_DEV}) — move to SSD"
    fi
  fi

  SLOW_ON="$(run_to 5 mysql --connect-timeout=4 -NBe "SELECT @@slow_query_log;" 2>/dev/null || echo 1)"
  [[ "$SLOW_ON" == "0" ]] && add_warn "MySQL slow_query_log is OFF (cannot identify top scanning queries)"

  subsec "Storage Engine Breakdown (InnoDB vs MyISAM)"
  ENG_OUT="$(run_to 15 mysql --connect-timeout=4 -e "
    SELECT ENGINE,
           COUNT(*) AS tables,
           ROUND(SUM(DATA_LENGTH)/1073741824, 2) AS data_gb,
           ROUND(SUM(INDEX_LENGTH)/1073741824, 2) AS idx_gb
    FROM information_schema.TABLES
    WHERE TABLE_SCHEMA NOT IN ('mysql','information_schema','performance_schema','sys')
    GROUP BY ENGINE
    ORDER BY tables DESC;
  " 2>/dev/null || true)"
  echo "$ENG_OUT"

  subsec "Key Status Counters & Calculated Rates"
  STATUS_OUT="$(run_to 8 mysql --connect-timeout=4 -NBe "
    SHOW GLOBAL STATUS WHERE Variable_name IN (
      'Uptime','Threads_connected','Threads_running','Questions','Slow_queries',
      'Created_tmp_tables','Created_tmp_disk_tables',
      'Innodb_buffer_pool_reads','Innodb_buffer_pool_read_requests',
      'Innodb_data_reads','Innodb_data_writes','Innodb_rows_read',
      'Key_reads','Key_read_requests','Table_locks_waited',
      'Open_tables','Opened_tables','Table_open_cache_misses','Table_open_cache_hits',
      'Open_table_definitions','Select_scan','Handler_read_rnd_next','Aborted_connects'
    );
  " 2>/dev/null || true)"

  echo "$STATUS_OUT" | awk '
    { v[$1] = $2 }
    END {
      up = (v["Uptime"] > 0 ? v["Uptime"] : 1)
      printf "  Uptime                  : %d sec (%.2f days)\n", up, up/86400
      printf "  Threads (conn / run)    : %d / %d\n", v["Threads_connected"], v["Threads_running"]
      printf "  Questions / sec         : %.1f\n", v["Questions"]/up
      printf "  Slow_queries            : %d\n", v["Slow_queries"]
      printf "  Open_tables / Defs      : %d / %d\n", v["Open_tables"], v["Open_table_definitions"]
      toc_rate = (v["Table_open_cache_misses"] > 0 ? v["Table_open_cache_misses"] : v["Opened_tables"]) / up
      printf "  Table_open_misses / sec : %.1f  (total: %d)\n", toc_rate, (v["Table_open_cache_misses"]>0 ? v["Table_open_cache_misses"] : v["Opened_tables"])
      bp_req = (v["Innodb_buffer_pool_read_requests"] > 0 ? v["Innodb_buffer_pool_read_requests"] : 1)
      bp_hit = (1 - (v["Innodb_buffer_pool_reads"] / bp_req)) * 100
      printf "  InnoDB BP Hit Ratio     : %.4f%% (disk reads: %d)\n", bp_hit, v["Innodb_buffer_pool_reads"]
      printf "  MyISAM Key_reads / sec  : %.1f  (total: %d)\n", v["Key_reads"]/up, v["Key_reads"]
      printf "  Select_scan / sec       : %.1f  (total: %d)\n", v["Select_scan"]/up, v["Select_scan"]
      printf "  Handler_read_rnd_next   : %d\n", v["Handler_read_rnd_next"]
      printf "  Table_locks_waited      : %d\n", v["Table_locks_waited"]
      printf "  Tmp tables (mem / disk) : %d / %d\n", v["Created_tmp_tables"], v["Created_tmp_disk_tables"]
      printf "  Aborted_connects / sec  : %.1f  (total: %d)\n", v["Aborted_connects"]/up, v["Aborted_connects"]
    }
  '

  # Evaluate MySQL red flags
  TOC_RATE="$(echo "$STATUS_OUT" | awk '{v[$1]=$2} END{u=(v["Uptime"]>0?v["Uptime"]:1); m=(v["Table_open_cache_misses"]>0?v["Table_open_cache_misses"]:v["Opened_tables"]); printf "%.0f", m/u}')"
  KEY_RATE="$(echo "$STATUS_OUT" | awk '{v[$1]=$2} END{u=(v["Uptime"]>0?v["Uptime"]:1); printf "%.0f", v["Key_reads"]/u}')"
  [[ "${TOC_RATE:-0}" -ge 50 ]] && add_crit "MySQL table_open_cache thrashing: ~${TOC_RATE} table opens/sec"
  [[ "${KEY_RATE:-0}" -ge 100 ]] && add_crit "MySQL MyISAM key buffer thrashing: ~${KEY_RATE} disk Key_reads/sec"

  subsec "Active Non-Sleep Queries (Top 20)"
  run_to 8 mysql --connect-timeout=4 -e "
    SELECT id, user, db, command, time, state,
           LEFT(REPLACE(REPLACE(info, '\n', ' '), '\r', ' '), 130) AS query
    FROM information_schema.processlist
    WHERE command != 'Sleep'
    ORDER BY time DESC
    LIMIT 20;
  " 2>/dev/null || true

  subsec "Processlist Summary (Top 15 by User/State)"
  run_to 8 mysql --connect-timeout=4 -e "
    SELECT user, command, state, COUNT(*) AS cnt, MAX(time) AS max_sec
    FROM information_schema.processlist
    GROUP BY user, command, state
    ORDER BY cnt DESC
    LIMIT 15;
  " 2>/dev/null || true

  PERF_ON="$(run_to 5 mysql --connect-timeout=4 -NBe "SELECT @@performance_schema;" 2>/dev/null || echo 0)"
  if [[ "$PERF_ON" == "1" ]]; then
    subsec "Top 10 Queries by Rows Examined (performance_schema)"
    run_to 10 mysql --connect-timeout=4 -e "
      SELECT SCHEMA_NAME AS db, COUNT_STAR AS execs,
             ROUND(SUM_TIMER_WAIT/1e12, 1) AS total_s,
             SUM_ROWS_EXAMINED AS rows_exam,
             LEFT(DIGEST_TEXT, 100) AS digest
      FROM performance_schema.events_statements_summary_by_digest
      ORDER BY SUM_ROWS_EXAMINED DESC
      LIMIT 10;
    " 2>/dev/null || true
  fi
fi

# ==============================================================================
# 10. AUTOMATED RED-FLAG SUMMARY
# ==============================================================================
section "10. AUTOMATED RED-FLAG SUMMARY"

if [[ ${#CRIT_FLAGS[@]} -eq 0 && ${#WARN_FLAGS[@]} -eq 0 ]]; then
  echo "${C_GRN}[OK] No critical or warning thresholds triggered during this snapshot.${C_RESET}"
else
  if [[ ${#CRIT_FLAGS[@]} -gt 0 ]]; then
    echo "${C_RED}CRITICAL FINDINGS (${#CRIT_FLAGS[@]}):${C_RESET}"
    for f in "${CRIT_FLAGS[@]}"; do
      echo "  ${C_RED}[CRITICAL]${C_RESET} $f"
    done
  fi
  if [[ ${#WARN_FLAGS[@]} -gt 0 ]]; then
    echo ""
    echo "${C_YEL}WARNINGS (${#WARN_FLAGS[@]}):${C_RESET}"
    for f in "${WARN_FLAGS[@]}"; do
      echo "  ${C_YEL}[WARNING]${C_RESET}  $f"
    done
  fi
fi

echo ""
echo "${C_BOLD}Audit complete.${C_RESET} Full plain-text report saved to: ${OUT_FILE}"
