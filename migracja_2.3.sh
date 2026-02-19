#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# MIGRACJA VM: vCenter -> Proxmox (v2.3 FINAL)
# - Zintegrowany pomiar prędkości na żywo (MB/s)
# - Zaawansowane dekodowanie nazw URL (%2f -> -)
# - WIERNE MAPOWANIE KART NIECIOWYCH 1:1 (VMware -> PVE)
# - Automatyczne USB Passthrough (Vendor/Product ID)
# ============================================================

# --- Parametry wywołania ---
VC_PATH="${1:?Podaj ścieżkę VM w vCenter}"
PVE_HOST="${2:?Podaj hostname/IP Proxmoxa}"
VMID="${3:?Podaj docelowy VMID}"
PVE_STORAGE="${4:?Podaj storage}"
PVE_BRIDGE="${5:?Podaj bridge}"
GUEST_OS="${6:-linux}"

# --- ENV ---
AUTO_YES="${AUTO_YES:-0}"
AUTO_CLEANUP="${AUTO_CLEANUP:-1}"
FORCE_IGNORE_WARNINGS="${FORCE_IGNORE_WARNINGS:-0}"
KEEP_ORIGINAL_MAC="${KEEP_ORIGINAL_MAC:-yes}"
PVE_SSH_USER="${PVE_SSH_USER:-root}"
LOG_FILE="${LOG_FILE:-}"
RETRIES="${RETRIES:-2}"
AUTO_FIX_INITRAMFS="${AUTO_FIX_INITRAMFS:-1}"
ENABLE_TRIM="${ENABLE_TRIM:-1}"
ACCELERATED_COPY="${ACCELERATED_COPY:-1}"
FAST_ESXI_HOST="${FAST_ESXI_HOST:-}"
ESXI_SSH_USER="${ESXI_SSH_USER:-root}"
ESXI_SSH_KEY="${ESXI_SSH_KEY:-/root/.ssh/id_esxi_rsa}"
ESXI_SSH_OPTS="${ESXI_SSH_OPTS:--o BatchMode=no -o StrictHostKeyChecking=accept-new}"
SRC_DS_OVERRIDE="${SRC_DS_OVERRIDE:-}"
DST_DS_OVERRIDE="${DST_DS_OVERRIDE:-}"
PVE_STAGE_BASE="/mnt/pve/${PVE_STORAGE}/_staging"
SSH_OPTS="-o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=60 -o ServerAliveCountMax=120"

# --- Helpery ---
say()  { printf "\n\033[1;34m[INFO]\033[0m %s\n" "$*"; }
ok()   { printf "\033[1;32m[OK]\033[0m %s\n" "$*"; }
warn() { printf "\033[1;33m[WARN]\033[0m %s\n" "$*"; }
err()  { printf "\033[1;31m[ERR]\033[0m %s\n" "$*" >&2; }
confirm() { if [[ "$AUTO_YES" == "1" ]]; then return 0; fi; read -r -p "$(printf "\033[1;36m[CONFIRM]\033[0m %s [y/N]: " "$*")" ans || true; [[ "${ans:-}" =~ ^[Yy]$ ]]; }
sshx() { ssh $SSH_OPTS "$@"; }
run_pve() { local cmd="$1"; if ! sshx "${PVE_SSH_USER}@${PVE_HOST}" "$cmd"; then err "Błąd PVE: $cmd"; exit 1; fi; }
try_pve() { local cmd="$1"; sshx "${PVE_SSH_USER}@${PVE_HOST}" "$cmd"; }
human() { local b="$1"; awk -v x="$b" 'BEGIN{split("B KB MB GB TB",u," ");i=1;while(x>=1024&&i<5){x/=1024;i++}printf("%.2f %s",x,u[i])}'; }
decode_json () { echo "$1" | base64 --decode | jq -r "$2"; }

# POPRAWIONE: Mapowanie modeli kart sieciowych 1:1 zgodnie z vCenter
map_nic_model() {
    local vc_type="$1"
    case "$vc_type" in
        "VirtualE1000e"*) echo "e1000e" ;;
        "VirtualE1000"*)  echo "e1000" ;;
        "VirtualVmxnet3"*) echo "vmxnet3" ;;
        "VirtualPCNet32"*) echo "pcnet" ;;
        *)                 [[ "$GUEST_OS" == "windows" ]] && echo "e1000e" || echo "virtio" ;;
    esac
}

if [[ -n "$LOG_FILE" ]]; then mkdir -p "$(dirname "$LOG_FILE")"; exec > >(tee -a "$LOG_FILE") 2>&1; fi

# --- Pre-check ---
say "Pobieram dane VM: $VC_PATH"
DC_NAME="$(awk -F'/' '{print $2}' <<< "$VC_PATH")"
[[ -z "${GOVC_DATACENTER:-}" && -n "$DC_NAME" ]] && export GOVC_DATACENTER="$DC_NAME"
VM_JSON="$(govc vm.info -json "$VC_PATH")" || { err "Błąd vCenter."; exit 1; }

# Sanitizacja nazwy
RAW_NAME=$(echo "$VM_JSON" | jq -r '.virtualMachines[0].name')
NAME_PVE=$(printf '%b' "${RAW_NAME//%/\\x}" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9-]+/-/g' | sed -E 's/^-+|-+$//g; s/-{2,}/-/g')
[[ "$NAME_PVE" =~ ^[a-z] ]] || NAME_PVE="vm-${NAME_PVE}"

FIRMWARE_RAW=$(echo "$VM_JSON" | jq -r '.virtualMachines[0].config.firmware')
CPU=$(echo "$VM_JSON" | jq -r '.virtualMachines[0].config.hardware.numCPU')
RAM_MB=$(echo "$VM_JSON" | jq -r '.virtualMachines[0].config.hardware.memoryMB')
PVE_STAGE_DIR="${PVE_STAGE_BASE}/migrate_${NAME_PVE}"

mapfile -t DISKS_INFO < <(echo "$VM_JSON" | jq -r '.virtualMachines[0].config.hardware.device[] | select(. | has("capacityInKB")) | {label:.deviceInfo.label, file:(.backing.fileName // ""), unit:(.unitNumber // 0), ctl:(.controllerKey // 0), sizeKB:(.capacityInKB // 0)} | @base64')
mapfile -t NICS_INFO < <(echo "$VM_JSON" | jq -r '.virtualMachines[0].config.hardware.device[] | select(.deviceInfo.label|test("Network")) | {label:.deviceInfo.label, net:(.backing.deviceName // .backing.network // ""), mac:(.macAddress // ""), type: .["@type"]} | @base64')
mapfile -t USB_INFO < <(echo "$VM_JSON" | jq -r '.virtualMachines[0].config.hardware.device[] | select(.deviceInfo.label | contains("USB")) | select(.backing.vendorId != null) | {label:.deviceInfo.label, summary:(.deviceInfo.summary // ""), vendor:.backing.vendorId, product:.backing.productId} | @base64' 2>/dev/null)

say "Plan migracji: $NAME_PVE ($CPU vCPU, $RAM_MB MB RAM)"
if ! confirm "Rozpocząć?"; then exit 0; fi

# --- Kopiowanie ---
accelerated_copy() {
    [[ -z "$FAST_ESXI_HOST" ]] && { err "ACCELERATED_COPY=1, ale FAST_ESXI_HOST jest puste."; exit 1; }
    local esxi_ssh="ssh -t ${ESXI_SSH_OPTS} "
    [[ -f "$ESXI_SSH_KEY" ]] && esxi_ssh+=" -i ${ESXI_SSH_KEY} "
    esxi_ssh+=" ${ESXI_SSH_USER}@${FAST_ESXI_HOST} "

    for i in "${!DISKS_SORTED[@]}"; do
        IFS=$'\t' read -r _ctl _unit sizeKB _label src <<< "${DISKS_SORTED[$i]}"
        DS=""; REL=""
        [[ "$src" =~ ^\[(.+)\][[:space:]](.+)$ ]] && { DS="${BASH_REMATCH[1]}"; REL="${BASH_REMATCH[2]}"; }
        [[ -n "$SRC_DS_OVERRIDE" ]] && DS="$SRC_DS_OVERRIDE"
        [[ -z "$DS" || -z "$REL" ]] && { err "Nie rozpoznano datastore/ścieżki dla dysku $i ($src)."; exit 1; }
        local dstds="${DST_DS_OVERRIDE:-$PVE_STORAGE}"
        local dst_vmdk="/vmfs/volumes/${dstds}/_staging/migrate_${NAME_PVE}/disk-${i}.vmdk"

        say "Klonuję dysk $((i+1))..."
        $esxi_ssh "mkdir -p '$(dirname "$dst_vmdk")'; vmkfstools -i '/vmfs/volumes/${DS}/${REL}' '$dst_vmdk' -d 2gbsparse" 2>&1 \
        | LC_NUMERIC=C awk -v total_bytes="$((sizeKB * 1024))" '
            BEGIN { last_time = systime(); last_p = -1; printf("    -> Postęp: 0 %%"); fflush(); }
            { gsub(/\r/, ""); if (match($0, /Clone: [0-9]+%/)) {
                p = substr($0, RSTART + 7, RLENGTH - 8) + 0;
                if (p > last_p) {
                    now = systime(); dt = now - last_time;
                    if (dt > 0) { speed = ((total_bytes * (p - last_p)) / 100) / dt / 1048576;
                    printf("\r    -> Postęp: %3d %% | Prędkość: %6.2f MB/s", p, speed); fflush(); }
                    last_time = now; last_p = p;
                }
            } } END { printf("\n"); }'
    done
}

# --- Proces Główny ---
say "Wyłączam VM..."; govc vm.power -off -wait=true "$VC_PATH" || true
run_pve "mkdir -p '$PVE_STAGE_DIR'"

# Sortowanie dysków
TMP_F="$(mktemp)"; for item in "${DISKS_INFO[@]}"; do
  printf '%s\t%s\t%s\t%s\t%s\n' "$(decode_json "$item" '.ctl')" "$(decode_json "$item" '.unit')" "$(decode_json "$item" '.sizeKB')" "$(decode_json "$item" '.label')" "$(decode_json "$item" '.file')" >> "$TMP_F"
done; sort -n -k1,1 -k2,2 "$TMP_F" > "${TMP_F}.sorted"; mapfile -t DISKS_SORTED < "${TMP_F}.sorted"; rm -f "$TMP_F" "${TMP_F}.sorted"

accelerated_copy

say "Tworzę VM..."; run_pve "qm create $VMID --name '$NAME_PVE' --memory $RAM_MB --cores $CPU --scsihw virtio-scsi-pci --agent enabled=1 --cpu host"
[[ "$FIRMWARE_RAW" == "efi" ]] && run_pve "qm set $VMID --bios ovmf --machine q35 --efidisk0 ${PVE_STORAGE}:0,pre-enrolled-keys=1"

# USB
usb_idx=0
for item in "${USB_INFO[@]}"; do
    (( usb_idx > 4 )) && { warn "Limit Proxmox usb0..usb4 osiągnięty, pomijam kolejne USB."; break; }
    v=$(printf "%04x" "$(decode_json "$item" '.vendor')"); p=$(printf "%04x" "$(decode_json "$item" '.product')")
    label="$(decode_json "$item" '.label')"
    summary="$(decode_json "$item" '.summary // \"\"')"
    if [[ "$summary" =~ [Dd]igi ]] || [[ "$summary" =~ [Aa]nywhere ]] || [[ "$label" =~ [Dd]igi ]] || [[ "$label" =~ [Aa]nywhere ]]; then
      say "Wykryto potencjalny Digi AnywhereUSB: ${label:-n/d} (${v}:${p})"
    fi
    run_pve "qm set $VMID --usb${usb_idx} host=$v:$p"
    usb_idx=$((usb_idx + 1))
done

# Import
get_unused_map() { run_pve "qm config $VMID" | awk -F': ' '/^unused[0-9]+: /{print $1"|"$2}'; }
for i in "${!DISKS_SORTED[@]}"; do
    BEFORE_MAP="$(get_unused_map || true)"
    run_pve "qm importdisk $VMID '${PVE_STAGE_DIR}/disk-${i}.vmdk' '$PVE_STORAGE' --format raw"
    AFTER_MAP="$(get_unused_map || true)"
    NEW_LINE="$(comm -13 <(echo "$BEFORE_MAP" | sort) <(echo "$AFTER_MAP" | sort) | tail -n1 || true)"
    [[ -z "$NEW_LINE" ]] && { err "Nie wykryłem nowego wolumenu po importdisk."; exit 1; }
    UNUSED_KEY="${NEW_LINE%%|*}"
    VOL="${NEW_LINE#*|}"
    [[ "$GUEST_OS" == "linux" && "$i" -eq 0 ]] && T="sata0" || T="scsi$i"
    run_pve "qm set $VMID --$T $VOL$( [[ "$ENABLE_TRIM" == "1" ]] && echo ',discard=on' ) --delete ${UNUSED_KEY}"
done

# Sieć (Mapowanie 1:1)
for i in "${!NICS_INFO[@]}"; do
    ntype=$(decode_json "${NICS_INFO[$i]}" '.type'); pve_model=$(map_nic_model "$ntype")
    mac=$(decode_json "${NICS_INFO[$i]}" '.mac')
    net_def="${pve_model},bridge=${PVE_BRIDGE}"
    [[ -n "$mac" ]] && net_def="${net_def},macaddr=$mac"
    run_pve "qm set $VMID --net$i ${net_def}"
done

run_pve "qm start $VMID"; ok "Zakończono."
