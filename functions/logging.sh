#!/bin/bash

LOG_DIR="${PROJECT_DIR:-/opt/vps-installer}/logs"
mkdir -p "$LOG_DIR"

LOG_FILE="$LOG_DIR/install-$(date +%Y%m%d-%H%M%S).log"

exec > >(tee -a "$LOG_FILE") 2>&1

log_info() {
    echo "[INFO]  $(date '+%F %T') $*"
}

log_warn() {
    echo "[WARN]  $(date '+%F %T') $*"
}

log_error() {
    echo "[ERROR] $(date '+%F %T') $*" >&2
}
