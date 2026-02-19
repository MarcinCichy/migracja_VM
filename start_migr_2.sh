#!/usr/bin/env bash
#
# Uniwersalny skrypt do uruchamiania migracji VM
# Przyjmuje 3 parametry: Ścieżka_VM, Nowy_VMID, Host_ESXi
#

set -e # Zatrzymuje skrypt, jeśli którekolwiek polecenie się nie powiedzie

# --- Sprawdzenie, czy podano wszystkie 3 wymagane parametry ---
VM_PATH="${1:?Błąd: Podaj pełną ścieżkę do VM jako pierwszy parametr}"
VM_ID="${2:?Błąd: Podaj docelowy VMID jako drugi parametr}"
ESXI_HOST="${3:?Błąd: Podaj adres IP hosta ESXi jako trzeci parametr}"

echo "--- Rozpoczynam migrację ---"
echo "  VM: $VM_PATH"
echo "  Nowy VMID: $VM_ID"
echo "  Host ESXi: $ESXI_HOST"
echo "--------------------------"

# --- Stałe ustawienia środowiskowe ---
export ACCELERATED_COPY=1
export ESXI_SSH_USER="root"
export ESXI_SSH_KEY="/root/.ssh/id_esxi_rsa"
export SRC_DS_OVERRIDE="VMW_DATASTORE_MAIN"
export DST_DS_OVERRIDE="PVE_STORAGE_MAIN"
export STAGE_BASE_LOCAL="/mnt/pve/PVE_STORAGE_MAIN/_staging"
export PVE_STAGE_BASE="/mnt/pve/PVE_STORAGE_MAIN/_staging"
export AUTO_FIX_NET_NAMES=1
export NET_FIX_MODE=agent

# --- Ustawienie hosta ESXi na podstawie trzeciego parametru ---
export FAST_ESXI_HOST="$ESXI_HOST"

# --- Uruchomienie głównego skryptu migracyjnego ---
# Skrypt używa parametrów $VM_PATH i $VM_ID
/root/migracja_2.sh \
  "$VM_PATH" \
  "127.0.0.1" \
  "$VM_ID" \
  "PVE_STORAGE_MAIN" \
  "vmbr0" \
  "linux"

echo "--------------------------"
echo "Zlecenie migracji zostało wysłane."
