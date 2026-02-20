#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# MIGRACJA VM: vCenter -> Proxmox (z trybem przyspieszonym)
# - Wersja z fallbackiem do hasła dla hosta ESXi
# - Dodana opcja naprawy sieci przez reguły udev
# - Zintegrowany pomiar prędkości na żywo dla vmkfstools
# - Automatyczna korekta nazw VM (podkreślenie -> myślnik)
# - Utwardzona pod kątem błędów 'awk' w różnych środowiskach
# ============================================================

# --- Parametry wywołania ---
VC_PATH="${1:?Podaj ścieżkę VM w vCenter, np. '/DC1/vm/Prod/app01' }"
PVE_HOST="${2:?Podaj hostname/IP Proxmoxa (docelowy host VM)}"
VMID="${3:?Podaj docelowy VMID (np. 9001)}"
PVE_STORAGE="${4:?Podaj storage (np. PVE_STORAGE_MAIN)}"
PVE_BRIDGE="${5:?Podaj bridge (np. vmbr0)}"
GUEST_OS="${6:-linux}"  # linux | windows

# --- ENV (opcjonalne) ---
AUTO_YES="${AUTO_YES:-0}"
AUTO_CLEANUP="${AUTO_CLEANUP:-1}"
FORCE_IGNORE_WARNINGS="${FORCE_IGNORE_WARNINGS:-0}"
KEEP_ORIGINAL_MAC="${KEEP_ORIGINAL_MAC:-yes}"
PVE_SSH_USER="${PVE_SSH_USER:-root}"
LOG_FILE="${LOG_FILE:-}"
RETRIES="${RETRIES:-2}"
DRY_RUN="${DRY_RUN:-0}"

# Automatyzacja
AUTO_FIX_INITRAMFS="${AUTO_FIX_INITRAMFS:-1}" # 1 = włącz
AUTO_FIX_NET_NAMES="${AUTO_FIX_NET_NAMES:-1}" # 1 = włącz
AUTO_SAFE_BOOT_WINDOWS="${AUTO_SAFE_BOOT_WINDOWS:-1}" # 1 = pierwszy boot Windows z SATA0

# Pozostałe
EXPORT_MODE="${EXPORT_MODE:-datastore}"
IMPORT_MODE="${IMPORT_MODE:-direct}"
ACCELERATED_COPY="${ACCELERATED_COPY:-1}" # Domyślnie włączony tryb przyspieszony
FAST_ESXI_HOST="${FAST_ESXI_HOST:-}"
ESXI_SSH_USER="${ESXI_SSH_USER:-root}"
ESXI_SSH_KEY="${ESXI_SSH_KEY:-/root/.ssh/id_esxi_rsa}"
ESXI_SSH_OPTS="${ESXI_SSH_OPTS:--o BatchMode=no -o StrictHostKeyChecking=accept-new}"
SRC_DS_OVERRIDE="${SRC_DS_OVERRIDE:-}"
DST_DS_OVERRIDE="${DST_DS_OVERRIDE:-}"
FAST_CLONE_KEEP="${FAST_CLONE_KEEP:-0}"
NET_FIX_MODE="${NET_FIX_MODE:-agent}"
OLD_TO_NEW_MAP="${OLD_TO_NEW_MAP:-}"
PRE_VC_SNAPSHOT="${PRE_VC_SNAPSHOT:-1}"
SNAPSHOT_CLEANUP="${SNAPSHOT_CLEANUP:-0}"       # 1 = po sukcesie usuń snapshot
SECURE_BOOT="${SECURE_BOOT:-1}"                 # 1 = pre-enrolled-keys=1 dla OVMF
ENABLE_TRIM="${ENABLE_TRIM:-1}"                 # 1 = discard=on na scsiX
SSH_OPTS="-o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=60 -o ServerAliveCountMax=120"
STAGE_BASE_LOCAL="${STAGE_BASE_LOCAL:-/mnt/pve/${PVE_STORAGE}/_staging}"
PVE_STAGE_BASE="${PVE_STAGE_BASE:-/mnt/pve/${PVE_STORAGE}/_staging}"
NAME_SAFE_PLACEHOLDER="noname"
STAGE_DIR="${STAGE_DIR:-$STAGE_BASE_LOCAL/migrate_${NAME_SAFE_PLACEHOLDER}}"
PVE_STAGE_DIR="${PVE_STAGE_DIR:-$PVE_STAGE_BASE/migrate_${NAME_SAFE_PLACEHOLDER}}"

# --- Helpery & log ---
say()  { printf "\n\033[1;34m[INFO]\033[0m %s\n" "$*"; }
ok()   { printf "\033[1;32m[OK]\033[0m %s\n" "$*\n"; }
warn() { printf "\033[1;33m[WARN]\033[0m %s\n" "$*\n"; }
err()  { printf "\033[1;31m[ERR]\033[0m %s\n" "$*\n" >&2; }
confirm() {
  if [[ "$AUTO_YES" == "1" ]]; then say "AUTO_YES=1 → akceptuję: $*"; return 0; fi
  read -r -p "$(printf "\033[1;36m[CONFIRM]\033[0m %s [y/N]: " "$*")" ans || true
  [[ "${ans:-}" =~ ^[Yy]$ ]]
}
require_bin() { command -v "$1" >/dev/null 2>&1 || { err "Brak narzędzia: $1"; exit 1; }; }
sshx() { ssh $SSH_OPTS "$@"; }
run_pve() { local cmd="$1"; if ! sshx "${PVE_SSH_USER}@${PVE_HOST}" "$cmd"; then err "Błąd PVE: $cmd"; exit 1; fi; }
try_pve() { local cmd="$1"; sshx "${PVE_SSH_USER}@${PVE_HOST}" "$cmd"; } # nie kończy skryptu przy błędzie
is_dry_run() { [[ "$DRY_RUN" == "1" ]]; }
run_pve_mut() {
  local cmd="$1"
  if is_dry_run; then
    say "[DRY_RUN] qm/pve: $cmd"
    return 0
  fi
  run_pve "$cmd"
}
retry_cmd() { local tries="${2:-$RETRIES}" cmd="$1"; local i=0; until eval "$cmd"; do ((i++)); (( i>tries )) && return 1; warn "Próba $i/$tries nieudana, ponawiam za 5s…"; sleep 5; done; }
human() {
  local b="$1"
  if command -v numfmt >/dev/null 2>&1; then
    numfmt --to=iec --suffix=B --format='%.2f' "$b"
  else
    LC_NUMERIC=C awk -v x="$b" 'BEGIN{split("B KB MB GB TB PB EB",u," ");i=1;while(x>=1024&&i<7){x/=1024;i++}printf("%.2f %s",x,u[i])}'
  fi
}
fail_crit() { if [[ "$FORCE_IGNORE_WARNINGS" == "1" ]]; then warn "KRYTYCZNE: $1 — FORCE_IGNORE_WARNINGS=1 → kontynuuję."; else err "KRYTYCZNE: $1 — przerywam."; exit 1; fi; }

if [[ -n "$LOG_FILE" ]]; then mkdir -p "$(dirname "$LOG_FILE")"; exec > >(tee -a "$LOG_FILE") 2>&1; fi

TMP_FILE_UNSORT="$(mktemp /tmp/disks_unsorted.XXXXXX)"; TMP_FILE_SORT="$(mktemp /tmp/disks_sorted.XXXXXX)"
trap 'rm -f "$TMP_FILE_UNSORT" "$TMP_FILE_SORT"' EXIT

# --- Pre-check narzędzi ---
say "Pre-check: govc/jq/rsync/ssh/awk"; require_bin govc; require_bin jq; require_bin rsync; require_bin ssh; require_bin awk

# --- Odczyt VM z vCenter ---
say "Pobieram dane VM: $VC_PATH"
DC_NAME="$(awk -F'/' '{print $2}' <<< "$VC_PATH")"
[[ -z "${GOVC_DATACENTER:-}" && -n "$DC_NAME" ]] && export GOVC_DATACENTER="$DC_NAME"

VM_JSON="$(govc vm.info -json "$VC_PATH")" || { err "Nie udało się odczytać VM z vCenter."; exit 1; }

NAME=$(echo "$VM_JSON" | jq -r '.virtualMachines[0].name')
NAME_PVE="${NAME//_/-}" # Zamień wszystkie znaki '_' na '-'

FIRMWARE_RAW=$(echo "$VM_JSON" | jq -r '.virtualMachines[0].config.firmware')
CPU=$(echo "$VM_JSON" | jq -r '.virtualMachines[0].config.hardware.numCPU')
RAM_MB=$(echo "$VM_JSON" | jq -r '.virtualMachines[0].config.hardware.memoryMB')

[[ "$STAGE_DIR" == "$STAGE_BASE_LOCAL/migrate_${NAME_SAFE_PLACEHOLDER}"* ]] && STAGE_DIR="$STAGE_BASE_LOCAL/migrate_${NAME}"
[[ "$PVE_STAGE_DIR" == "$PVE_STAGE_BASE/migrate_${NAME_SAFE_PLACEHOLDER}"* ]] && PVE_STAGE_DIR="$PVE_STAGE_BASE/migrate_${NAME}"

mapfile -t DISKS_INFO < <(echo "$VM_JSON" | jq -r '.virtualMachines[0].config.hardware.device[] | select(. | has("capacityInKB")) | {label:.deviceInfo.label, file:(.backing.fileName // ""), unit:(.unitNumber // 0), ctl:(.controllerKey // 0), sizeKB:(.capacityInKB // 0)} | @base64')
mapfile -t NICS_INFO < <(echo "$VM_JSON" | jq -r '.virtualMachines[0].config.hardware.device[] | select(.deviceInfo.label|test("Network")) | {label:.deviceInfo.label, net:(.backing.deviceName // .backing.network // ""), mac:(.macAddress // ""), type:(."@type" // "")} | @base64')
mapfile -t USB_INFO < <(echo "$VM_JSON" | jq -r '
  .virtualMachines[0].config.hardware.device[]
  | select((.backing.vendorId? != null) and (.backing.productId? != null))
  | {
      label:(.deviceInfo.label // ""),
      summary:(.deviceInfo.summary // ""),
      vendor:(.backing.vendorId | tonumber? // .backing.vendorId),
      product:(.backing.productId | tonumber? // .backing.productId),
      type:(."@type" // "")
    }
  | @base64
')

decode_json () { echo "$1" | base64 --decode | jq -r "$2"; }

map_nic_model() {
  local vc_type="$1"
  case "$vc_type" in
    VirtualE1000e) echo "e1000e" ;;
    VirtualE1000)  echo "e1000" ;;
    VirtualVmxnet3) echo "vmxnet3" ;;
    VirtualPCNet32) echo "pcnet" ;;
    VirtualVmxnet2|VirtualVmxnet) echo "e1000" ;;
    "")            [[ "$GUEST_OS" == "windows" ]] && echo "e1000e" || echo "virtio" ;;
    *)             [[ "$GUEST_OS" == "windows" ]] && echo "e1000e" || echo "virtio" ;;
  esac
}

should_boot_via_sata0() {
  if [[ "$GUEST_OS" == "linux" && "$AUTO_FIX_INITRAMFS" == "1" ]]; then
    return 0
  fi
  if [[ "$GUEST_OS" == "windows" && "$AUTO_SAFE_BOOT_WINDOWS" == "1" ]]; then
    return 0
  fi
  return 1
}

apply_usb_passthrough() {
  local max_usb=5
  local idx=0
  local item label summary type v_raw p_raw v p
  if [[ "${#USB_INFO[@]}" -eq 0 ]]; then
    say "Brak urządzeń USB z vendorId/productId w definicji VM VMware."
    return 0
  fi
  say "Konfiguruję passthrough USB (${#USB_INFO[@]} urządzeń wykrytych w VMware)..."
  for item in "${USB_INFO[@]}"; do
    (( idx >= max_usb )) && { warn "Limit Proxmox usb0..usb4 osiągnięty, pomijam kolejne urządzenia USB."; break; }
    label="$(decode_json "$item" '.label')"
    summary="$(decode_json "$item" '.summary')"
    type="$(decode_json "$item" '.type')"
    v_raw="$(decode_json "$item" '.vendor')"
    p_raw="$(decode_json "$item" '.product')"
    if [[ -z "$v_raw" || -z "$p_raw" || "$v_raw" == "null" || "$p_raw" == "null" ]]; then
      warn "Pomijam USB bez vendor/product (label='${label:-n/d}', summary='${summary:-n/d}')."
      continue
    fi
    v="$(printf '%04x' "$v_raw" 2>/dev/null || true)"
    p="$(printf '%04x' "$p_raw" 2>/dev/null || true)"
    if [[ -z "$v" || -z "$p" ]]; then
      warn "Nie udało się przeliczyć vendor/product dla USB (label='${label:-n/d}')."
      continue
    fi
    if [[ "$summary" =~ [Dd]igi ]] || [[ "$summary" =~ [Aa]nywhere ]] || [[ "$label" =~ [Dd]igi ]] || [[ "$label" =~ [Aa]nywhere ]]; then
      say "Wykryto potencjalny Digi AnywhereUSB: label='${label:-n/d}', summary='${summary:-n/d}', id=${v}:${p}"
    fi
    run_pve_mut "qm set $VMID --usb${idx} host=${v}:${p}"
    ok "Dodano USB usb${idx}: ${v}:${p} (${type:-unknown}; ${label:-n/d})"
    idx=$((idx + 1))
  done
}

get_vlan_for_pg() {
  local pg="$1"
  if govc dvs.portgroup.info -json "$pg" >/dev/null 2>&1; then
    govc dvs.portgroup.info -json "$pg" | jq -r '.[0].Config.DefaultPortConfig.Vlan.VlanId // empty' 2>/dev/null || true; return
  fi
  if govc network.info -json "$pg" >/dev/null 2>&1; then
    govc network.info -json "$pg" | jq -r '.Networks[0].Config.DefaultPortConfig.Vlan.VlanId // .Networks[0].Spec.VlanId // empty' 2>/dev/null || true
  fi
}

if [[ "$FIRMWARE_RAW" == "efi" ]]; then FIRMWARE="uefi"; PVE_MACHINE="q35"; else FIRMWARE="bios"; PVE_MACHINE="i440fx"; fi
SNAPSHOT_NAME="pre-migration-$(date +%Y%m%d-%H%M%S)"
SNAPSHOT_CREATED=0

: > "$TMP_FILE_UNSORT"; total_kb=0
for item in "${DISKS_INFO[@]}"; do
  lbl=$(decode_json "$item" '.label'); fil=$(decode_json "$item" '.file')
  uni=$(decode_json "$item" '.unit'); ctl=$(decode_json "$item" '.ctl')
  siz=$(decode_json "$item" '.sizeKB'); total_kb=$(( total_kb + siz ))
  printf '%s\t%s\t%s\t%s\t%s\n' "$ctl" "$uni" "$siz" "$lbl" "$fil" >> "$TMP_FILE_UNSORT"
done
sort -n -k1,1 -k2,2 "$TMP_FILE_UNSORT" > "$TMP_FILE_SORT"
mapfile -t DISKS_SORTED < "$TMP_FILE_SORT"
TOTAL_BYTES=$(( total_kb * 1024 ))

declare -a VLAN_BY_NIC
for idx in "${!NICS_INFO[@]}"; do
  pg=$(decode_json "${NICS_INFO[$idx]}" '.net')
  vlan="$(get_vlan_for_pg "$pg" || true)"; [[ "$vlan" == "0" ]] && vlan=""
  if [[ -z "$vlan" && "$pg" =~ [Vv][Ll][Aa][Nn]([0-9]+) ]]; then
      vlan="${BASH_REMATCH[1]}"
      say "Wykryto VLAN ${vlan} z nazwy portgrupy '${pg}'"
  fi
  VLAN_BY_NIC[$idx]="$vlan"
done

VM_EXISTS=0
if sshx "${PVE_SSH_USER}@${PVE_HOST}" "qm status $VMID >/dev/null 2>&1"; then VM_EXISTS=1; fi

say "Plan migracji:"
echo "VM_NAME    : $NAME"
echo "CPU/RAM    : $CPU vCPU / ${RAM_MB} MB"
echo "VMID       : $VMID ($( [[ $VM_EXISTS -eq 1 ]] && echo 'JUŻ ISTNIEJE na PVE' || echo 'nowa' ))"
echo "Dyski (kolejność → scsiX):"
printf "  %-6s %-6s %-12s %-30s %s\n" "scsi#" "unit" "size(GB)" "Label" "VMDK(vCenter)"
for i in "${!DISKS_SORTED[@]}"; do
  IFS=$'\t' read -r ctl unit sizeKB label file <<< "${DISKS_SORTED[$i]}"; sizeGB=$(( (sizeKB + 1024*1024 - 1) / (1024*1024) ))
  printf "  %-6s %-6s %-12s %-30s %s\n" "scsi$i" "$unit" "$sizeGB" "$label" "$file"
done
echo "NIC (VirtIO, bridge $PVE_BRIDGE):"
for i in "${!NICS_INFO[@]}"; do
  nlabel=$(decode_json "${NICS_INFO[$i]}" '.label'); nmac=$(decode_json "${NICS_INFO[$i]}" '.mac'); npg=$(decode_json "${NICS_INFO[$i]}" '.net'); vlan="${VLAN_BY_NIC[$i]}"
  echo "  net$i : $nlabel | PG: $npg | MAC: ${nmac:-n/d} | VLAN: ${vlan:-'brak'}"
done
echo "Tryby: ACCELERATED_COPY=$ACCELERATED_COPY, AUTO_FIX_INITRAMFS=$AUTO_FIX_INITRAMFS, GUEST_OS=$GUEST_OS"
echo "DRY_RUN    : $DRY_RUN"
echo "Łączna pojemność dysków: $(human "$TOTAL_BYTES")"
if ! confirm "Użyć tej konfiguracji i kontynuować?"; then warn "Przerwano."; exit 0; fi

run_pve_mut "mkdir -p '$PVE_STAGE_DIR'"
say "Pre-flight wolne miejsce:"
free_pve_stage_bytes() { sshx "${PVE_SSH_USER}@${PVE_HOST}" "LC_ALL=C df --output=avail -B1 '$PVE_STAGE_DIR' | tail -n1"; }
free_pve_storage_bytes() { sshx "${PVE_SSH_USER}@${PVE_HOST}" "LC_ALL=C pvesm status 2>/dev/null | LC_NUMERIC=C awk -v s='${PVE_STORAGE}' '\$1==s && \$6!=\"\" {printf \"%.0f\\n\", \$6*1024; found=1} END{ if(!found) print 0 }'"; }
FL_PVE_STAGE="$(free_pve_stage_bytes)"; FL_PVE_STORE="$(free_pve_storage_bytes)"
REQUIRED_PVE_STORAGE_BYTES="$TOTAL_BYTES"; REQUIRED_PVE_STAGE_BYTES="$TOTAL_BYTES"
echo "  PVE staging :  $(human "$FL_PVE_STAGE") (min: $(human "$REQUIRED_PVE_STAGE_BYTES"))"
echo "  PVE storage :  $(human "$FL_PVE_STORE") (min: $(human "$REQUIRED_PVE_STORAGE_BYTES"))"
(( FL_PVE_STAGE < REQUIRED_PVE_STAGE_BYTES )) && fail_crit "Za mało miejsca na PVE staging (potrzebne $(human "$REQUIRED_PVE_STAGE_BYTES"))"
(( FL_PVE_STORE  < REQUIRED_PVE_STORAGE_BYTES )) && fail_crit "Za mało miejsca na docelowym storage (potrzebne $(human "$REQUIRED_PVE_STORAGE_BYTES"))"

if [[ "$PRE_VC_SNAPSHOT" == "1" ]]; then
  if confirm "Utworzyć snapshot w vCenter: '$SNAPSHOT_NAME'?"; then
    if is_dry_run; then
      say "[DRY_RUN] govc snapshot.create -vm '$VC_PATH' '$SNAPSHOT_NAME'"
      SNAPSHOT_CREATED=1
    else
      say "Tworzenie snapshotu…"; govc snapshot.create -vm "$VC_PATH" "$SNAPSHOT_NAME"; ok "Snapshot utworzony."; SNAPSHOT_CREATED=1
    fi
  else
    warn "Pominięto snapshot."
  fi
fi

POWER_STATE="$(govc object.collect -s "$VC_PATH" runtime.powerState || true)"
if confirm "Wyłączyć VM na vSphere (cold migration)?"; then
  if is_dry_run; then
    say "[DRY_RUN] govc vm.power -off -wait=true '$VC_PATH' (lub -force)"
  elif [[ "$POWER_STATE" == "poweredOff" ]]; then
    warn "VM już wyłączona — pomijam wyłączanie."
  else
    say "Wyłączam VM (czekam na wyłączenie)…"
    set +e; govc vm.power -off -wait=true "$VC_PATH" || govc vm.power -off -force -wait=true "$VC_PATH"; rc=$?; set -e
    [[ $rc -ne 0 ]] && warn "Nie udało się wyłączyć VM — wyłącz ręcznie i kontynuuj na własne ryzyko." || ok "VM wyłączona."
  fi
else
  warn "HOT migration – ryzyko niespójności."; if ! confirm "Na pewno kontynuować?"; then exit 1; fi
fi

split_ds_path() { local src="$1"; if [[ "$src" =~ ^\[(.+)\][[:space:]](.+)$ ]]; then printf '%s\t%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"; else printf '\t%s\n' "$src"; fi; }

accelerated_copy() {
    [[ -z "$FAST_ESXI_HOST" ]] && fail_crit "ACCELERATED_COPY=1, ale FAST_ESXI_HOST nie ustawiony."

    local esxi_ssh="ssh ${ESXI_SSH_OPTS} "
    # Użyj jawnie klucza, jeśli jest zdefiniowany
    if [[ -f "$ESXI_SSH_KEY" ]]; then
        esxi_ssh+=" -i ${ESXI_SSH_KEY} "
    fi
    esxi_ssh+=" ${ESXI_SSH_USER}@${FAST_ESXI_HOST} "

    say "PRZYSPIESZONE kopiowanie na ESXi przez vmkfstools -i (z pomiarem prędkości)"
    say "Jeśli klucz SSH nie zadziała, zostaniesz poproszony o hasło do hosta ESXi."

    # Pętla po wszystkich dyskach do sklonowania
    for i in "${!DISKS_SORTED[@]}"; do
        IFS=$'\t' read -r _ctl _unit sizeKB _label src <<< "${DISKS_SORTED[$i]}"

        read -r DS REL <<<"$(split_ds_path "$src")"
        [[ -n "$SRC_DS_OVERRIDE" ]] && DS="$SRC_DS_OVERRIDE"
        [[ -z "$DS" || -z "$REL" ]] && fail_crit "Nie rozpoznano datastore/ścieżki dla dysku $i ($src)."

        local src_path="/vmfs/volumes/${DS}/${REL}"

        local dstds="${DST_DS_OVERRIDE:-$PVE_STORAGE}"
        local dst_dir="/vmfs/volumes/$dstds/_staging/$(basename "$PVE_STAGE_DIR")"
        local dst_vmdk="$dst_dir/disk-${i}.vmdk"

        say "ESXi: klonuję [disk-$((i+1))/${#DISKS_SORTED[@]}] ${src_path} → ${dst_vmdk}"

        if is_dry_run; then
            say "[DRY_RUN] ssh ${ESXI_SSH_USER}@${FAST_ESXI_HOST} \"mkdir -p '$dst_dir'\""
            if [[ "$FAST_CLONE_KEEP" != "1" ]]; then
              say "[DRY_RUN] ssh ${ESXI_SSH_USER}@${FAST_ESXI_HOST} \"cleanup old disk-${i}*.vmdk in '$dst_dir'\""
            fi
            say "[DRY_RUN] ssh ${ESXI_SSH_USER}@${FAST_ESXI_HOST} \"vmkfstools -i '$src_path' '$dst_vmdk' -d 2gbsparse\""
            continue
        fi

        $esxi_ssh "mkdir -p '$dst_dir'" || fail_crit "Nie mogę utworzyć katalogu na ESXi/NAS."

        if [[ "$FAST_CLONE_KEEP" != "1" ]]; then
            $esxi_ssh "sh -lc 'd=\"${dst_dir}\"; b=\"disk-${i}\"; mkdir -p \"\$d\"; for f in \"\$d/\$b.vmdk\" \"\$d/\$b-\"*.vmdk; do [ -e \"\$f\" ] && rm -f \"\$f\" || true; done'" || true
        fi

        local disk_total_bytes=$((sizeKB * 1024))

        # Uwaga: bez 'stdbuf' – ESXi zwykle go nie ma
        local last_percent=0
        local last_transferred=""
        local spinner='|/-\'
        local spin_idx=0
        local cmd_rc=1
        local last_probe_ts=0

        exec 3< <( { $esxi_ssh "vmkfstools -i '$src_path' '$dst_vmdk' -d 2gbsparse"; printf "__RC:%s\n" "$?"; } 2>&1 )
        while true; do
            local line=""
            if IFS= read -r -t 1 line <&3; then
                line="${line//$'\r'/}"
                if [[ "$line" =~ __RC:([0-9]+)$ ]]; then
                    cmd_rc="${BASH_REMATCH[1]}"
                    break
                fi
                if [[ "$line" =~ ^transferred[[:space:]]+ ]]; then
                    if [[ "$line" != "$last_transferred" ]]; then
                        printf "\r    -> %s" "$line"
                        last_transferred="$line"
                    fi
                    continue
                fi
                if [[ "$line" =~ ([0-9]{1,3})% ]]; then
                    local p="${BASH_REMATCH[1]}"
                    (( p > 100 )) && p=100
                    if (( p > last_percent )); then
                        last_percent="$p"
                    fi
                    printf "\r    -> Postęp: %3d %% | źródło: vmkfstools          " "$last_percent"
                    continue
                fi
            else
                local now_ts
                now_ts="$(date +%s)"
                if (( now_ts - last_probe_ts >= 5 )); then
                    local approx_bytes approx_percent
                    approx_bytes="$($esxi_ssh "sh -lc 'du -k \"$dst_dir\"/disk-${i}*.vmdk 2>/dev/null | awk '\''{s+=\$1} END{print (s+0)*1024}'\'''" 2>/dev/null | tr -dc '0-9' || true)"
                    if [[ -n "$approx_bytes" && "$approx_bytes" =~ ^[0-9]+$ && "$disk_total_bytes" -gt 0 ]]; then
                        approx_percent=$(( approx_bytes * 100 / disk_total_bytes ))
                        (( approx_percent > 99 )) && approx_percent=99
                        if (( approx_percent > last_percent )); then
                            last_percent="$approx_percent"
                            printf "\r    -> Postęp: %3d %% | źródło: rozmiar plików      " "$last_percent"
                        fi
                    fi
                    last_probe_ts="$now_ts"
                fi
                local spin_char="${spinner:spin_idx:1}"
                spin_idx=$(( (spin_idx + 1) % 4 ))
                printf "\r    -> Postęp: %3d %% | kopiuję... [%s]             " "$last_percent" "$spin_char"
            fi
        done
        exec 3<&-
        if [[ "$cmd_rc" -ne 0 ]]; then
            printf "\n"
            fail_crit "vmkfstools -i nie powiodło się dla: $src_path"
        fi
        printf "\r    -> Postęp: 100 %% | Klonowanie zakończone.                 \n"

    done
    ok "Klonowanie na ESXi zakończone. Pliki są na NAS i widoczne w $PVE_STAGE_DIR"
}

if [[ "$ACCELERATED_COPY" == "1" ]]; then
  accelerated_copy
else
  err "Tryb nieprzyspieszony nie jest wspierany w tej wersji skryptu."; exit 1
fi

# Usuń ewentualne obce pliki ze stagingu PVE poza disk-*.vmdk
run_pve_mut "sh -lc 'set -e; d=\"${PVE_STAGE_DIR}\"; mkdir -p \"\$d\"; ts=\$(date +%Y%m%d-%H%M%S); garbage=\"\$d/._garbage_\$ts\"; mkdir -p \"\$garbage\"; expected=\"\"; for i in \$(seq 0 \$(( ${#DISKS_SORTED[@]} - 1 )) | xargs); do expected=\"\$expected disk-\$i.vmdk\"; done; for f in \"\$d\"/disk-*.vmdk; do [ -e \"\$f\" ] || continue; base=\$(basename \"\$f\"); echo \"\$base\" | grep -E -q \"(-s[0-9]{3}|-f[0-9]{3})\\.vmdk$\" && continue; echo \" \$expected \" | grep -q \" \$base \" || mv -f \"\$f\" \"\$garbage/\"; done; rmdir \"\$garbage\" 2>/dev/null || true'"

# --- Tworzenie/aktualizacja VM w PVE ---
ensure_efidisk() {
  # Tworzy efidisk0 gdy BIOS=OVMF i brak efidisk0
  if [[ "$FIRMWARE" != "uefi" ]]; then return 0; fi
  if sshx "${PVE_SSH_USER}@${PVE_HOST}" "qm config $VMID | grep -q '^efidisk0:'"; then
    say "efidisk0 już istnieje — pomijam tworzenie."
  else
    local opts="efitype=4m"
    [[ "$SECURE_BOOT" == "1" ]] && opts="${opts},pre-enrolled-keys=1"
    run_pve_mut "qm set $VMID --efidisk0 ${PVE_STORAGE}:0,${opts}"
    ok "Dodano efidisk0 (${opts})."
  fi
}

if [[ "$VM_EXISTS" -eq 1 ]]; then
  warn "VMID $VMID już istnieje na PVE — pominę tworzenie."
  if confirm "Użyć istniejącej VMID=$VMID i nadpisać jej parametry (name/mem/cores/scsihw/agent/UEFI)?"; then
    run_pve_mut "qm set $VMID --name '$NAME_PVE' --memory $RAM_MB --cores $CPU --scsihw virtio-scsi-pci --agent enabled=1"
    if [[ "$FIRMWARE" == "uefi" ]]; then
      run_pve_mut "qm set $VMID --bios ovmf --machine $PVE_MACHINE"
      ensure_efidisk
    fi
    ok "Zastosowano parametry na istniejącej VM $VMID."
  else
    err "Użytkownik nie wyraził zgody na użycie istniejącej VMID — przerywam."; exit 1
  fi
else
  if confirm "Utworzyć nową VM (VMID=$VMID, NAME=$NAME, CPU=$CPU, RAM=${RAM_MB}MB)?"; then
    run_pve_mut "qm create $VMID --name '$NAME_PVE' --memory $RAM_MB --cores $CPU --scsihw virtio-scsi-pci --agent enabled=1"
    if [[ "$FIRMWARE" == "uefi" ]]; then
      run_pve_mut "qm set $VMID --bios ovmf --machine $PVE_MACHINE"
      ensure_efidisk
    fi
    ok "VM utworzona."
  else
    err "Przerwano."; exit 1
  fi
fi

say "Ustawiam typ procesora na 'host'..."
run_pve_mut "qm set $VMID --cpu host"
ok "Typ procesora ustawiony."

# --- Podpinanie dysków po importdisk ---
attach_unused_as_scsi() {
  local scsi_idx="$1"; local unused_key="$2"; local vol="$3";
  if [[ "$ENABLE_TRIM" == "1" ]]; then
    run_pve_mut "qm set $VMID --scsi${scsi_idx} ${vol},discard=on"
  else
    run_pve_mut "qm set $VMID --scsi${scsi_idx} ${vol}"
  fi
  run_pve_mut "qm set $VMID --delete $unused_key"
}
attach_unused_as_sata0() { local unused_key="$1"; local vol="$2"; run_pve_mut "qm set $VMID --sata0 $vol"; run_pve_mut "qm set $VMID --delete $unused_key"; }
get_unused_map() { run_pve "qm config $VMID" | awk -F': ' '/^unused[0-9]+: /{print $1"|"$2}'; }

say "IMPORT_MODE=direct → importuję VMDK"
for i in "${!DISKS_SORTED[@]}"; do
  vmdk_path="${PVE_STAGE_DIR}/disk-${i}.vmdk"
  say "Import [$i]: $(basename "$vmdk_path") → $PVE_STORAGE"
  if is_dry_run; then
    say "[DRY_RUN] qm importdisk $VMID '$vmdk_path' '$PVE_STORAGE' --format raw"
    if should_boot_via_sata0 && [[ "$i" -eq 0 ]]; then
      say "[DRY_RUN] qm set $VMID --sata0 <imported-volume-$i> ; qm set $VMID --delete unusedX"
    else
      say "[DRY_RUN] qm set $VMID --scsi${i} <imported-volume-$i>$( [[ "$ENABLE_TRIM" == "1" ]] && echo ',discard=on' ) ; qm set $VMID --delete unusedX"
    fi
    continue
  fi
  BEFORE_MAP="$(get_unused_map || true)"
  run_pve_mut "qm importdisk $VMID '$vmdk_path' '$PVE_STORAGE' --format raw"
  AFTER_MAP="$(get_unused_map || true)"
  NEW_LINE="$(comm -1 -3 <(echo "$BEFORE_MAP" | sort) <(echo "$AFTER_MAP" | sort) | tail -n1 || true)"
  [[ -z "$NEW_LINE" ]] && fail_crit "Nie wykryłem nowego wolumenu po importdisk"
  UNUSED_KEY="${NEW_LINE%%|*}"; NEW_VOL="${NEW_LINE#*|}"

  if should_boot_via_sata0 && [[ "$i" -eq 0 ]]; then
    if [[ "$GUEST_OS" == "windows" ]]; then
      say "AUTO_SAFE_BOOT_WINDOWS: Podpinam dysk startowy tymczasowo jako SATA0..."
    else
      say "AUTO_FIX_INITRAMFS: Podpinam dysk startowy tymczasowo jako SATA0..."
    fi
    attach_unused_as_sata0 "$UNUSED_KEY" "$NEW_VOL"
  else
    say "Podpinam nowy wolumen jako scsi${i}: $NEW_VOL"
    attach_unused_as_scsi "$i" "$UNUSED_KEY" "$NEW_VOL"
  fi
done

if should_boot_via_sata0; then
  if [[ "$GUEST_OS" == "windows" ]]; then
    say "AUTO_SAFE_BOOT_WINDOWS: Ustawiam tymczasowy boot z SATA0."
  else
    say "AUTO_FIX_INITRAMFS: Ustawiam tymczasowy boot z SATA0."
  fi
  run_pve_mut "qm set $VMID --boot order=sata0"
else
  run_pve_mut "qm set $VMID --boot order=scsi0"
fi

# Bezpieczne ustawianie kart sieciowych (fallback bez MAC gdy kolizja)
safe_set_net() {
  local idx="$1"; shift
  local def="$*"
  if is_dry_run; then
    say "[DRY_RUN] qm set $VMID --net${idx} '$def'"
    return 0
  fi
  if try_pve "qm set $VMID --net${idx} '$def'"; then
    return 0
  fi
  if [[ "$def" =~ macaddr= ]]; then
    # przenośnie usuń segment macaddr=... z listy pól CSV
    local def_nomac
    def_nomac="$(awk -F',' -v OFS=',' '{
        out="";
        for(i=1;i<=NF;i++){
          gsub(/^ +| +$/,"",$i);
          if($i !~ /^macaddr=/) out = (out?out OFS:"") $i;
        }
        sub(/,+$/,"",out); print out
    }' <<<"$def")"
    warn "Nie udało się ustawić net${idx} z macaddr (kolizja?) – próbuję bez macaddr."
    try_pve "qm set $VMID --net${idx} '$def_nomac'" || { err "Nie udało się ustawić net${idx}."; return 1; }
  else
    err "Nie udało się ustawić net${idx}."; return 1
  fi
}

for i in "${!NICS_INFO[@]}"; do
  nmac=$(decode_json "${NICS_INFO[$i]}" '.mac'); vlan="${VLAN_BY_NIC[$i]}"
  ntype="$(decode_json "${NICS_INFO[$i]}" '.type')"
  pve_model="$(map_nic_model "$ntype")"
  netDef="${pve_model},bridge=${PVE_BRIDGE}"; [[ -n "$vlan" ]] && netDef="${netDef},tag=${vlan}"
  if [[ "$KEEP_ORIGINAL_MAC" == "yes" && -n "${nmac:-}" ]]; then netDef="${netDef},macaddr=${nmac}"; fi
  say "Dodaję net${i}: $netDef (VMware type: ${ntype:-unknown})"
  safe_set_net "$i" "$netDef"
done

apply_usb_passthrough

# --- QEMU Guest Agent helpers ---
agent_wait() {
  local timeout="${1:-180}" i
  for ((i=0;i<timeout;i++)); do
    if sshx "${PVE_SSH_USER}@${PVE_HOST}" "qm agent $VMID ping >/dev/null 2>&1"; then return 0; fi
    sleep 1
  done
  return 1
}
agent_exec() {
    local cmd="$1" json pid st out rc
    json="$(sshx "${PVE_SSH_USER}@${PVE_HOST}" "qm agent $VMID exec -- /bin/sh -lc $(printf %q "$cmd")")" || return 1
    pid="$(printf '%s' "$json" | jq -r '.pid // .PID // .pid')" || true
    [[ -z "$pid" || "$pid" == "null" ]] && return 1
    while :; do
      st="$(sshx "${PVE_SSH_USER}@${PVE_HOST}" "qm agent $VMID exec-status $pid")" || return 1
      if printf '%s' "$st" | jq -e '.exited == true' >/dev/null 2>&1; then
        rc="$(printf '%s' "$st" | jq -r '.exitcode // ."exit-code" // 0')"
        out="$(printf '%s' "$st" | jq -r '."out-data" // .out // ""' | base64 -d 2>/dev/null || true)"
        printf '%s' "$out"; return "$rc"
      fi
      sleep 1
    done
}

net_fix_by_udev() {
    say "Generuję reguły udev do mapowania MAC na stałe nazwy ethX..."
    local udev_rules_content=""
    local i
    for i in "${!NICS_INFO[@]}"; do
        local nmac
        nmac=$(decode_json "${NICS_INFO[$i]}" '.mac')
        if [[ -n "$nmac" ]]; then
            udev_rules_content+=$(printf 'SUBSYSTEM=="net", ACTION=="add", ATTR{address}=="%s", NAME="eth%s"\n' "$nmac" "$i")
        else
            warn "Brak MAC adresu dla net${i}, pomijam w regule udev."
        fi
    done

    if [[ -z "$udev_rules_content" ]]; then
        warn "Nie udało się wygenerować żadnych reguł udev (brak adresów MAC?)."
        return 1
    fi

    say "Gotowa zawartość dla /etc/udev/rules.d/70-persistent-net.rules:"
    echo "---"
    printf "%s" "$udev_rules_content"
    echo "---"

    local remote_script
    remote_script=$(cat <<EOF
set -e
echo "Tworzę plik /etc/udev/rules.d/70-persistent-net.rules..."
cat > /etc/udev/rules.d/70-persistent-net.rules <<'RULE_EOF'
$(printf "%s" "$udev_rules_content")
RULE_EOF

echo "Przeładowuję reguły udev..."
udevadm control --reload-rules

echo "Aktywuję nowe reguły dla interfejsów sieciowych..."
udevadm trigger --subsystem-match=net --action=add

echo "Zakończono."
exit 0
EOF
)

    if agent_exec "sh -lc $(printf %q "$remote_script")"; then
        ok "Reguły udev zostały pomyślnie utworzone i załadowane w VM."
        return 0
    else
        err "Wystąpił błąd podczas tworzenia reguł udev w VM."
        return 1
    fi
}

# --- Naprawa nazw sieci ---
net_fix_apply_map() {
  local map="$1"; [[ -z "$map" ]] && { err "Pusta mapa nazw."; return 1; }
  say "Wewnętrzna kopia zapasowa konfiguracji sieci…"
  agent_exec 'sh -lc '"'"'TS=$(date +%Y%m%d-%H%M%S); mkdir -p /root/netfix-backup-$TS; [ -d /etc/network ] && cp -a /etc/network /root/netfix-backup-$TS/ || true; [ -d /etc/netplan ] && cp -a /etc/netplan /root/netfix-backup-$TS/ || true; [ -d /etc/sysconfig/network-scripts ] && cp -a /etc/sysconfig/network-scripts /root/netfix-backup-$TS/ || true;'"'" || true
  local script='set -eu; MAP='"$(printf %q "$map")"';
apply_changes() { local old_name="$1"; local new_name="$2"; echo "Zmieniam $old_name -> $new_name";
if [ -f /etc/network/interfaces ]; then sed -i "s/\b${old_name}\b/${new_name}/g" /etc/network/interfaces; fi;
if [ -d /etc/network/interfaces.d ]; then sed -i "s/\b${old_name}\b/${new_name}/g" /etc/network/interfaces.d/* 2>/dev/null || true; if [ -f "/etc/network/interfaces.d/${old_name}" ]; then mv "/etc/network/interfaces.d/${old_name}" "/etc/network/interfaces.d/${new_name}"; fi; fi;
if [ -d /etc/netplan ]; then sed -i "s/\b${old_name}\b/${new_name}/g" /etc/netplan/*.yaml 2>/dev/null || true; fi;
if [ -d /etc/sysconfig/network-scripts ]; then local ifcfg_file="/etc/sysconfig/network-scripts/ifcfg-${old_name}"; if [ -f "$ifcfg_file" ]; then sed -i "s/^\(DEVICE=\).*/\1${new_name}/" "$ifcfg_file"; mv "$ifcfg_file" "/etc/sysconfig/network-scripts/ifcfg-${new_name}"; fi; fi; };
OIFS=$IFS; IFS=,; set -- $MAP; IFS=$OIFS; for pair in "$@"; do old="${pair%%=*}"; new="${pair#*=}"; [ -z "$old" ] || [ -z "$new" ] && continue; apply_changes "$old" "$new"; done;
echo "Przeładowuję konfigurację sieci...";
if command -v netplan >/dev/null 2>&1 && [ -d /etc/netplan ]; then netplan apply >/dev/null 2>&1 || true;
elif command -v nmcli >/dev/null 2>&1 && [ -d /etc/sysconfig/network-scripts ]; then nmcli connection reload >/dev/null 2>&1 || true;
elif systemctl is-active networking.service >/dev/null 2>&1; then systemctl restart networking || true; fi; exit 0'
  agent_exec "sh -lc $(printf %q "$script")" || { warn "Błąd podczas zdalnego wykonywania skryptu naprawy sieci."; return 1; }
  ok "Zastosowano mapę nazw interfejsów."
  return 0
}

net_fix_show_state() {
  say "Stan sieci wg QGA (network-get-interfaces):"
  sshx "${PVE_SSH_USER}@${PVE_HOST}" "qm agent $VMID network-get-interfaces" \
    | jq -r '.[] | select(.name != "lo") | "- \(.name)  MAC: \(.hardware-address // "n/d")"'
  say "Pliki/fragmenty konfiguracji w gościu:"
  agent_exec 'sh -lc "ls -1 /etc/network/interfaces.d 2>/dev/null || true"'
  agent_exec 'sh -lc "grep -E \"^(auto|allow-hotplug|iface) \" /etc/network/interfaces 2>/dev/null || true"'
  agent_exec 'sh -lc "ls -1 /etc/sysconfig/network-scripts/ifcfg-* 2>/dev/null || true"'
  agent_exec 'sh -lc "ls -1 /etc/netplan/*.yaml 2>/dev/null || true"'
}

net_fix_interactive() {
  local NEW OLD map_guess usermap
  NEW=$(sshx "${PVE_SSH_USER}@${PVE_HOST}" "qm agent $VMID network-get-interfaces" 2>/dev/null | jq -r '.[] | select(.name!="lo") | .name' | sort | xargs)
  OLD=$(agent_exec 'sh -lc '"'"'names=""; if [ -d /etc/network/interfaces.d ]; then names="$names $(ls -1 /etc/network/interfaces.d 2>/dev/null | tr "\n" " ")"; fi; if [ -f /etc/network/interfaces ]; then names="$names $(grep -E "^(auto|allow-hotplug|iface) " /etc/network/interfaces 2>/dev/null | awk "{print \$2}" | tr "\n" " ")"; fi; if [ -d /etc/sysconfig/network-scripts ]; then names="$names $(grep -E "^DEVICE=" /etc/sysconfig/network-scripts/ifcfg-* 2>/dev/null | cut -d= -f2 | tr -d "\"" | tr "\n" " ")"; fi; echo "$names"'"'" | tr -s " " | xargs | tr " " "\n" | grep -vE '^(lo|docker|veth|tap|virbr|br|bond|team|iface)' | sort -u | xargs)
  say "Wykryte NOWE nazwy (z 'ip a'): ${NEW:-<brak>}"
  say "Wykryte STARE nazwy (z plików konfig.): ${OLD:-<brak>}"
  net_fix_show_state
  map_guess=""
  read -r -a arrN <<<"$NEW"; read -a arrO <<<"$OLD"
  if [[ ${#arrN[@]} -eq ${#arrO[@]} && ${#arrN[@]} -gt 0 ]]; then
    for i in "${!arrO[@]}"; do map_guess+="${arrO[$i]}=${arrN[$i]},"; done; map_guess="${map_guess%,}"
  fi
  if [[ -n "${OLD_TO_NEW_MAP:-}" ]]; then
    say "Używam podanej mapy OLD_TO_NEW_MAP='$OLD_TO_NEW_MAP'"; net_fix_apply_map "$OLD_TO_NEW_MAP"; return $?
  fi
  say "Proponowana mapa: ${map_guess:-<brak>}"
  if [[ -n "$map_guess" ]] && confirm "Zastosować proponowaną mapę ($map_guess)?"; then
    net_fix_apply_map "$map_guess"
  else
    read -r -p "$(printf '\033[1;36m[CONFIRM]\033[0m Podaj własną mapę old=new,old2=new2: ')" usermap || true
    [[ -z "$usermap" ]] && { warn "Pominięto korektę nazw."; return 1; }
    net_fix_apply_map "$usermap"
  fi
}

# --- Start/automaty ---
if confirm "Uruchomić VM na Proxmox?"; then
  run_pve_mut "qm start $VMID"; ok "VM wystartowała."

  if is_dry_run; then
    say "[DRY_RUN] Pomijam działania runtime w gościu (initramfs, QGA net-fix, restarty VM)."
  else

    if [[ "$AUTO_FIX_INITRAMFS" == "1" && "$GUEST_OS" == "linux" ]]; then
      if confirm "Spróbować automatycznie naprawić initramfs (wymaga agenta)?"; then
        say "AUTO_FIX_INITRAMFS: Czekam na agenta w VM (do 180s)..."
        if agent_wait 180; then
          ok "Agent aktywny. Uruchamiam dracut/update-initramfs wewnątrz VM. To może potrwać kilka minut..."
          REBUILD_CMD="dracut --force --verbose 2>/dev/null || update-initramfs -u -k all 2>/dev/null || { echo 'Nie znaleziono ani dracut ani update-initramfs'; exit 1; }"

          if agent_exec "$REBUILD_CMD"; then
            ok "Initramfs przebudowany. Wyłączam VM, aby przełączyć dysk na VirtIO SCSI."
            run_pve_mut "qm shutdown $VMID --timeout 120"

          say "Czekam na wyłączenie VM..."
          for _ in $(seq 1 60); do if ! (sshx "${PVE_SSH_USER}@${PVE_HOST}" "qm status $VMID | grep -q running"); then break; fi; sleep 2; done
          if (sshx "${PVE_SSH_USER}@${PVE_HOST}" "qm status $VMID | grep -q running"); then
              warn "VM nie wyłączyła się w zadanym czasie. Używam 'stop'."
              run_pve_mut "qm stop $VMID"
          fi
          ok "VM wyłączona."

          say "Zmieniam dysk z SATA0 na scsi0..."
          disk_vol=$(sshx "${PVE_SSH_USER}@${PVE_HOST}" "qm config $VMID" | awk '/^sata0:/ {print $2}')
          [[ -z "$disk_vol" ]] && fail_crit "Nie udało się odczytać wolumenu z sata0."
          run_pve_mut "qm set $VMID --delete sata0"
          if [[ "$ENABLE_TRIM" == "1" ]]; then
            run_pve_mut "qm set $VMID --scsi0 ${disk_vol},discard=on"
          else
            run_pve_mut "qm set $VMID --scsi0 ${disk_vol}"
          fi
          run_pve_mut "qm set $VMID --boot order=scsi0"
          ok "Dysk przełączony na scsi0. Uruchamiam VM ponownie."
          run_pve_mut "qm start $VMID"
          ok "VM uruchomiona finalnie na VirtIO SCSI."
        else
          warn "Przebudowa initramfs nie powiodła się. Pozostawiam dysk na SATA i kontynuuję."
        fi
      else
        warn "Agent nie odpowiedział po 180s. Automatyczna naprawa initramfs niemożliwa."
        warn "VM pozostaje z dyskiem na SATA. Zaloguj się do konsoli i napraw ręcznie."
        fi
      fi
    fi

    if [[ "$AUTO_FIX_NET_NAMES" == "1" && "$NET_FIX_MODE" == "agent" ]]; then
      if confirm "Użyć QEMU Agenta do autokorekty nazw sieci?"; then
        say "Czekam na qemu-guest-agent w VM (do 180s)..."
        if agent_wait 180; then
          fix_applied=0
          net_fix_show_state

        if confirm "Dopasować nazwy w plikach konfiguracyjnych? (Metoda 1: sed)"; then
            if net_fix_interactive; then
                ok "Korekta nazw (metodą sed) zakończona."
                fix_applied=1
            else
                warn "Korekta nazw (metodą sed) nie została wykonana."
            fi
        elif confirm "Stworzyć regułę udev mapującą MAC na ethX? (Metoda 2: udev)"; then
            if net_fix_by_udev; then
                ok "Korekta nazw (metodą udev) zakończona."
                fix_applied=1
            else
                warn "Korekta nazw (metodą udev) nie została wykonana."
            fi
        fi

          if [[ "$fix_applied" -eq 1 ]] && confirm "Zrestartować VM, aby zmiany weszły w życie?"; then
              run_pve_mut "qm reboot $VMID" || { run_pve_mut "qm stop $VMID"; run_pve_mut "qm start $VMID"; }
              ok "VM zrestartowana."
          fi
        else
          warn "Agent nie odpowiedział po 180s. Automatyczna naprawa sieci została pominięta."
        fi
      fi
    fi
  fi
else
  warn "Pominięto start VM."
fi

# --- Sprzątanie stagingu ---
cleanup_staging() {
  say "Sprzątanie stagingu…"
  if [[ -d "$STAGE_DIR" && "$STAGE_DIR" != "$PVE_STAGE_DIR" ]]; then
    if is_dry_run; then
      say "[DRY_RUN] rm -rf --one-file-system -- '$STAGE_DIR'"
    else
      rm -rf --one-file-system -- "$STAGE_DIR" || true
    fi
  fi
  run_pve_mut "rm -rf --one-file-system -- '${PVE_STAGE_DIR}'" || true
  ok "Staging usunięty."
}

if [[ "$AUTO_CLEANUP" == "1" ]]; then
  cleanup_staging
else
  if confirm "Usunąć staging (LOKALNY: ${STAGE_DIR}) i (PVE: ${PVE_STAGE_DIR})?"; then
    cleanup_staging
  else
    warn "Pozostawiono staging (pamiętaj posprzątać ręcznie)."
  fi
fi

# --- Sprzątanie snapshotu w vCenter (opcjonalnie) ---
if [[ "$SNAPSHOT_CLEANUP" == "1" && "$SNAPSHOT_CREATED" == "1" ]]; then
  say "Usuwam snapshot '$SNAPSHOT_NAME' w vCenter…"
  if is_dry_run; then
    say "[DRY_RUN] govc snapshot.remove -vm '$VC_PATH' '$SNAPSHOT_NAME'"
  elif govc snapshot.remove -vm "$VC_PATH" "$SNAPSHOT_NAME"; then
    ok "Snapshot usunięty."
  else
    warn "Nie udało się usunąć snapshotu. Usuń ręcznie w vCenter."
  fi
fi

say "KONIEC."

