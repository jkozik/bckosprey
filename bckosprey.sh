#!/bin/bash

################################################################################
# bckosprey.sh - Backup script for osprey VM
#
# Description: Creates compressed tar backup of critical directories on the
#              osprey Proxmox VM (192.168.0.28) at the Cape Coral, FL property.
#
#              Services covered:
#                - Home Assistant (Docker, ~/projects/homeassistant)
#                - Zabbix Proxy (Docker, ~/projects/zabbixproxy)
#                - cloudflared tunnel client configuration
#                - Dynamic DNS cronjob/scripts
#                - System config (/etc) including network (ens18, wls16/Naboo IoT)
#                - Zabbix agent configuration
#                - Mosquitto (Docker, ~/projects/osprey-mqtt)
#                - Tab5 weather dashboard (Docker, ~/projects/esphomescwvue)
#
#              Backed-up directories:
#                /home/jkozik/projects   - Docker Compose files, .env, scripts
#                /etc                    - System and service configuration
#                /var/lib/zabbix         - Zabbix agent state (if present)
#
#              Archives are stored locally then rsynced to Synology RS820+ NAS.
#
# Usage: sudo ./bckosprey.sh [options]
#
# Options:
#   --exclude-file <file>  File containing patterns to exclude (one per line)
#   --no-sync             Skip rsync to Synology
#   --dry-run             Show what would be backed up without creating archive
#   -h, --help            Show this help message
#
# Cron example (daily at 2:15 AM):
#   15 2 * * * root /home/jkozik/projects/bckosprey/bckosprey.sh >> /var/log/bckosprey/cron.log 2>&1
#
################################################################################

# Exit on error
set -e

# Configuration
BACKUP_NAME="osprey"
BACKUP_BASE_DIR="/home/jkozik/backups/osprey"
BACKUP_DIRS="/home/jkozik/projects /etc"
LOG_DIR="/var/log/bckosprey"
STATUS_FILE="/home/jkozik/backups/osprey/last_backup_status"

# Optional: include Zabbix agent state if directory exists
ZABBIX_DIR="/var/lib/zabbix"

# Synology rsync configuration
# Using rsync daemon syntax with custom SSH key and port
SYNOLOGY_USER="rsync"
SYNOLOGY_HOST="synology.kozik.net"
SYNOLOGY_MODULE="NetBackup/osprey"
SSH_KEY="/home/jkozik/.ssh/id_rsaFromLinode5"
SSH_PORT="2200"
# Command format: rsync -av -e "ssh -i <key> -p <port>" file user@host::module

# Default options
EXCLUDE_FILE=""
NO_SYNC=false
DRY_RUN=false

# Color output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

################################################################################
# Functions
################################################################################

log_msg() {
    local level=$1
    shift
    local msg="$@"
    local timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    echo "[${timestamp}] [${level}] ${msg}" | tee -a "${LOG_FILE}"
}

log_info() {
    echo -e "${GREEN}[INFO]${NC} $@"
    log_msg "INFO" "$@"
}

log_warn() {
    echo -e "${YELLOW}[WARN]${NC} $@"
    log_msg "WARN" "$@"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $@"
    log_msg "ERROR" "$@"
}

show_help() {
    grep "^#" "$0" | grep -v "^#!/bin/bash" | sed 's/^# \?//'
    exit 0
}

check_root() {
    if [[ $EUID -ne 0 ]]; then
        log_error "This script must be run as root (use sudo)"
        exit 1
    fi
}

check_directories() {
    log_info "Checking backup directories..."
    local missing=()

    for dir in $BACKUP_DIRS; do
        if [[ ! -d "$dir" ]]; then
            log_warn "Directory $dir does not exist and will be skipped"
            missing+=("$dir")
        else
            local size=$(du -sh "$dir" 2>/dev/null | cut -f1)
            log_info "  $dir - Size: $size"
        fi
    done

    # Optionally include Zabbix agent state directory
    if [[ -d "$ZABBIX_DIR" ]]; then
        local zsize=$(du -sh "$ZABBIX_DIR" 2>/dev/null | cut -f1)
        log_info "  $ZABBIX_DIR - Size: $zsize (Zabbix agent state, included)"
        BACKUP_DIRS="$BACKUP_DIRS $ZABBIX_DIR"
    else
        log_warn "  $ZABBIX_DIR not found, skipping Zabbix state directory"
    fi

    # Remove missing directories from backup list
    for miss in "${missing[@]}"; do
        BACKUP_DIRS=${BACKUP_DIRS//$miss/}
    done
}

snapshot_service_state() {
    local state_file="$1"

    log_info "Snapshotting running service state to $state_file..."

    {
        echo "# osprey service state snapshot"
        echo "# Generated: $(date '+%Y-%m-%d %H:%M:%S')"
        echo ""

        echo "## Hostname / Network"
        hostname -f 2>/dev/null || hostname
        echo ""

        echo "## Network Interfaces"
        ip -brief addr show 2>/dev/null || ifconfig 2>/dev/null || echo "(ip/ifconfig not available)"
        echo ""

        echo "## Routing Table"
        ip route show 2>/dev/null || route -n 2>/dev/null || echo "(routing info not available)"
        echo ""

        echo "## Docker Compose Projects"
        if command -v docker &>/dev/null; then
            docker compose ls 2>/dev/null || docker-compose ls 2>/dev/null || echo "(docker compose ls failed)"
            echo ""
            echo "## Running Containers"
            docker ps --format "table {{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}" 2>/dev/null || echo "(docker ps failed)"
        else
            echo "(docker not found)"
        fi
        echo ""

        echo "## Systemd Service Status (key services)"
        for svc in cloudflared zabbix-agent2 zabbix-agent cron docker; do
            echo "--- $svc ---"
            systemctl is-active "$svc" 2>/dev/null && systemctl status "$svc" --no-pager -l 2>/dev/null | head -10 || echo "  (not found or inactive)"
        done
        echo ""

        echo "## Crontabs"
        echo "-- root --"
        crontab -l 2>/dev/null || echo "  (no root crontab)"
        echo "-- jkozik --"
        crontab -u jkozik -l 2>/dev/null || echo "  (no jkozik crontab)"
        echo ""

        echo "## /etc/cron.d entries"
        ls -la /etc/cron.d/ 2>/dev/null && cat /etc/cron.d/* 2>/dev/null || echo "  (none)"

    } > "$state_file" 2>&1

    log_info "Service state snapshot written."
}

build_tar_excludes() {
    local -a exclude_opts=()

    # Standard system exclusions
    exclude_opts+=(--exclude=/tmp/*)
    exclude_opts+=(--exclude=/proc/*)
    exclude_opts+=(--exclude=/sys/*)
    exclude_opts+=(--exclude=/dev/*)
    exclude_opts+=(--exclude=/run/*)
    exclude_opts+=(--exclude=/mnt/*)
    exclude_opts+=(--exclude=/media/*)
    exclude_opts+=(--exclude='*.iso')
    exclude_opts+=(--exclude='*.img')
    exclude_opts+=(--exclude=/var/cache/*)
    exclude_opts+=(--exclude=/var/tmp/*)

    # osprey-specific exclusions — skip Home Assistant database and large recorder DB
    exclude_opts+=(--exclude='home-assistant_v2.db')
    exclude_opts+=(--exclude='home-assistant_v2.db-shm')
    exclude_opts+=(--exclude='home-assistant_v2.db-wal')
    exclude_opts+=(--exclude='*.db-journal')

    # Skip large Docker volumes/overlays if accidentally pulled in
    exclude_opts+=(--exclude=/home/jkozik/projects/homeassistant/deps/*)
    exclude_opts+=(--exclude='__pycache__')
    exclude_opts+=(--exclude='*.pyc')

    # Tab5 weather dashboard (~/projects/esphomescwvue): ESPHome build output (1+ GB, recreated by every
    # compile) and radar frames (replaced every few minutes). Its YAML, secrets.yaml and .env are backed up.
    exclude_opts+=(--exclude='home/jkozik/projects/esphomescwvue/config/.esphome')
    exclude_opts+=(--exclude='home/jkozik/projects/esphomescwvue/radar/www')

    # Add custom exclusions from file
    if [[ -n "$EXCLUDE_FILE" && -f "$EXCLUDE_FILE" ]]; then
        log_info "Loading exclusions from $EXCLUDE_FILE" >&2
        while IFS= read -r pattern; do
            [[ -z "$pattern" || "$pattern" =~ ^# ]] && continue
            exclude_opts+=(--exclude="$pattern")
            log_info "  Excluding: $pattern" >&2
        done < "$EXCLUDE_FILE"
    fi

    printf '%s\n' "${exclude_opts[@]}"
}

create_backup() {
    local backup_file="$1"
    local state_file="$2"

    log_info "Creating backup archive: $backup_file"
    log_info "Directories to backup: $BACKUP_DIRS"

    local -a exclude_opts=()
    mapfile -t exclude_opts < <(build_tar_excludes)

    # Warn about large files
    log_info "Scanning for large files (>100MB)..."
    for dir in $BACKUP_DIRS; do
        if [[ -d "$dir" ]]; then
            find "$dir" -type f -size +100M 2>/dev/null | while read -r file; do
                local size=$(du -sh "$file" 2>/dev/null | cut -f1)
                log_warn "  Large file: $file ($size)"
            done
        fi
    done

    if [[ "$DRY_RUN" == true ]]; then
        log_info "DRY RUN - Would create backup with following command:"
        echo "tar czf $backup_file ${exclude_opts[*]} -C / $BACKUP_DIRS $state_file"
        return 0
    fi

    log_info "Starting compression (this may take a while)..."

    # The archive holds passwords (.env, secrets.yaml, /etc/shadow): create it readable by root only.
    # The directory and status file stay readable, because the Zabbix agent checks them.
    install -m 600 /dev/null "$backup_file"

    tar czf "$backup_file" \
        "${exclude_opts[@]}" \
        --transform "s,^$(dirname "$state_file" | sed 's|^/||'),," \
        -C / \
        --warning=no-file-changed \
        $(echo "$BACKUP_DIRS" | sed 's|^/||g' | tr ' ' '\n' | sed 's|^|/|' | xargs -I{} echo {} | tr '\n' ' ') \
        "$state_file" 2>&1 | tee -a "${LOG_FILE}" | grep -v "file changed as we read it" || true

    # Validate archive was created and is non-trivially sized
    if [[ -f "$backup_file" && $(stat -c%s "$backup_file" 2>/dev/null) -gt 1000000 ]]; then
        local backup_size=$(du -sh "$backup_file" | cut -f1)
        log_info "Backup created successfully!"
        log_info "  File: $backup_file"
        log_info "  Size: $backup_size"
        return 0
    else
        log_error "Backup creation failed! File is missing or too small."
        if [[ -f "$backup_file" ]]; then
            log_error "File size: $(stat -c%s "$backup_file" 2>/dev/null) bytes"
        fi
        return 1
    fi
}

sync_to_synology() {
    local backup_file="$1"

    if [[ "$NO_SYNC" == true ]]; then
        log_info "Skipping sync to Synology (--no-sync specified)"
        return 0
    fi

    if [[ ! -f "$SSH_KEY" ]]; then
        log_error "SSH key not found: $SSH_KEY"
        log_error "Please ensure SSH key exists or update SSH_KEY in the script."
        return 1
    fi

    log_info "Syncing to Synology NAS..."
    log_info "  Destination: ${SYNOLOGY_USER}@${SYNOLOGY_HOST}::${SYNOLOGY_MODULE}"
    log_info "  Using SSH key: $SSH_KEY (port $SSH_PORT)"

    if [[ "$DRY_RUN" == true ]]; then
        log_info "DRY RUN - Would sync with following command:"
        echo "rsync -av --progress -e \"ssh -i $SSH_KEY -p $SSH_PORT\" $backup_file ${SYNOLOGY_USER}@${SYNOLOGY_HOST}::${SYNOLOGY_MODULE}"
        return 0
    fi

    # --chmod: local archives are root-only (600); keep the NAS copies' mode as it always was
    rsync -av --progress --chmod=F644 \
        -e "ssh -i $SSH_KEY -p $SSH_PORT -o StrictHostKeyChecking=no" \
        "$backup_file" \
        "${SYNOLOGY_USER}@${SYNOLOGY_HOST}::${SYNOLOGY_MODULE}" 2>&1 | tee -a "${LOG_FILE}"

    local rsync_status=${PIPESTATUS[0]}

    if [[ $rsync_status -eq 0 ]]; then
        log_info "Sync to Synology completed successfully!"
        return 0
    else
        log_error "Sync to Synology failed! (exit code: $rsync_status)"
        log_warn "Check that:"
        log_warn "  1. SSH key permissions are correct: chmod 600 $SSH_KEY"
        log_warn "  2. Synology host is reachable: ssh -i $SSH_KEY -p $SSH_PORT ${SYNOLOGY_USER}@${SYNOLOGY_HOST}"
        log_warn "  3. Rsync daemon module '${SYNOLOGY_MODULE}' exists on the NAS"
        return 1
    fi
}

cleanup_old_backups() {
    log_info "Cleaning up old backups (keeping last 5)..."

    cd "$BACKUP_BASE_DIR"
    ls -t ${BACKUP_NAME}.*.tar.gz 2>/dev/null | tail -n +6 | while read -r old_backup; do
        log_info "  Removing old backup: $old_backup"
        rm -f "$old_backup"
    done

    # Archives made before 2027-01-01 were world-readable
    chmod 600 ${BACKUP_NAME}.*.tar.gz

    log_info "Cleaning up old logs (keeping last 10)..."
    cd "$LOG_DIR"
    ls -t backup_*.log 2>/dev/null | tail -n +11 | while read -r old_log; do
        log_info "  Removing old log: $old_log"
        rm -f "$old_log"
    done

    log_info "Cleaning up old state snapshots (keeping last 5)..."
    cd "$BACKUP_BASE_DIR"
    ls -t service_state_*.txt 2>/dev/null | tail -n +6 | while read -r old_state; do
        log_info "  Removing old snapshot: $old_state"
        rm -f "$old_state"
    done
}

################################################################################
# Main
################################################################################

# Parse command line arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        --exclude-file)
            EXCLUDE_FILE="$2"
            shift 2
            ;;
        --no-sync)
            NO_SYNC=true
            shift
            ;;
        --dry-run)
            DRY_RUN=true
            shift
            ;;
        -h|--help)
            show_help
            ;;
        *)
            log_error "Unknown option: $1"
            show_help
            ;;
    esac
done

# Must run as root to read /etc and system directories
check_root

# Create necessary directories
mkdir -p "$BACKUP_BASE_DIR"
mkdir -p "$LOG_DIR"
touch "$STATUS_FILE" && chmod 644 "$STATUS_FILE"

# Setup timestamped filenames
BACKUP_DATE=$(date +%Y%m%d)
BACKUP_TIME=$(date +%H%M%S)
BACKUP_FILENAME="${BACKUP_NAME}.${BACKUP_DATE}.${BACKUP_TIME}.tar.gz"
BACKUP_FILE="${BACKUP_BASE_DIR}/${BACKUP_FILENAME}"
STATE_FILE="${BACKUP_BASE_DIR}/service_state_${BACKUP_DATE}_${BACKUP_TIME}.txt"
LOG_FILE="${LOG_DIR}/backup_${BACKUP_DATE}_${BACKUP_TIME}.log"

# Banner
log_info "=========================================="
log_info "Starting backup process for ${BACKUP_NAME}"
log_info "  Host:    $(hostname -f 2>/dev/null || hostname)"
log_info "  Date:    $(date '+%Y-%m-%d %H:%M:%S')"
log_info "  Archive: $BACKUP_FILENAME"
log_info "  Log:     $LOG_FILE"
log_info "=========================================="

# Inventory and validate source directories
check_directories

# Capture live service/network state as a supplemental text artifact
snapshot_service_state "$STATE_FILE"

# Create the tar.gz archive (includes state snapshot)
if create_backup "$BACKUP_FILE" "$STATE_FILE"; then

    # Push archive to Synology NAS. A failed copy must not stop the script here
    # (set -e), or the status file would keep yesterday's 0 and Zabbix would see "OK".
    SYNC_OK=true
    sync_to_synology "$BACKUP_FILE" || SYNC_OK=false

    # Rotate old archives and logs
    cleanup_old_backups

    if [[ "$SYNC_OK" != true ]]; then
        log_error "Local archive is OK, but the Synology copy FAILED for ${BACKUP_NAME}!"
        log_error "  Archive: $BACKUP_FILE"
        log_error "  See log: $LOG_FILE"
        echo "2" > "$STATUS_FILE"
        exit 2
    fi

    log_info "=========================================="
    log_info "Backup completed successfully!"
    log_info "  Archive: $BACKUP_FILE"
    log_info "  Size:    $(du -sh "$BACKUP_FILE" 2>/dev/null | cut -f1)"
    log_info "  Log:     $LOG_FILE"
    log_info "=========================================="
    echo "0" > "$STATUS_FILE"
    exit 0

else
    log_error "=========================================="
    log_error "Backup FAILED for ${BACKUP_NAME}!"
    log_error "  See log: $LOG_FILE"
    log_error "=========================================="
    echo "1" > "$STATUS_FILE"
    exit 1
fi
