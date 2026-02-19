#!/usr/bin/env bash
# Uniwersalny skrypt startowy v2.3 (Wierne mapowanie NIC)

set -e

VM_PATH="${1:?Błąd: Podaj ścieżkę do VM}"
VM_ID="${2:?Błąd: Podaj VMID}"
ESXI_HOST="${3:?Błąd: Podaj IP ESXi}"
G_OS="${4:-linux}"

echo "--- Start Migracji v2.3 ---"
echo "  VM: $VM_PATH | ID: $VM_ID | OS: $G_OS"

export ACCELERATED_COPY=1
export ESXI_SSH_USER="root"
export ESXI_SSH_KEY="/root/.ssh/id_esxi_rsa"
export SRC_DS_OVERRIDE="VMW_DATASTORE_MAIN"
export DST_DS_OVERRIDE="PVE_STORAGE_MAIN"
export FAST_ESXI_HOST="$ESXI_HOST"

/root/migracja_2.3.sh "$VM_PATH" "127.0.0.1" "$VM_ID" "PVE_STORAGE_MAIN" "vmbr0" "$G_OS"
