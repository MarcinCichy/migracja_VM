================================================================================
             INSTRUKCJA MIGRACJI: VMWARE -> PROXMOX (WERSJA 2.1)
================================================================================

AUTOR SKRYPTÓW: Marcin CichyT
AKTUALNA BAZA: `migracja_2.1.sh` + `start_migr_2.1.sh`
CEL: Automatyzacja migracji VM z vCenter do Proxmox (dyski, sieć, USB).

Najważniejsze cechy w 2.1:
- migracja dysków przez `vmkfstools` (accelerated copy),
- mapowanie modelu kart sieciowych VMware -> Proxmox,
- kopiowanie USB passthrough (w tym wykrywanie Digi AnywhereUSB),
- bezpieczny pierwszy boot Windows przez `sata0` (`AUTO_SAFE_BOOT_WINDOWS=1`),
- tryb testowy `DRY_RUN=1` (bez zmian na infrastrukturze, tylko plan i komendy).

================================================================================
[ 0 ] WYMAGANIA
================================================================================

Na hoście uruchamiającym skrypt:
- `govc`, `jq`, `ssh`, `awk`, `rsync`,
- dostęp SSH do Proxmox (`root@PVE_HOST`),
- dostęp SSH do ESXi (`root@ESXI_HOST`, klucz lub hasło).

Na Proxmox:
- dostępne `qm`, `pvesm`,
- storage docelowy, np. `PVE_STORAGE_MAIN`,
- bridge, np. `vmbr0`.

================================================================================
[ 1 ] KONFIGURACJA POŁĄCZENIA Z VCENTER (WYMAGANE)
================================================================================

W terminalu ustaw:

    export GOVC_URL='https://ADRES_IP_LUB_FQDN_VCENTER'
    export GOVC_USERNAME='VCENTER_USER'
    export GOVC_PASSWORD='TWOJE_HASLO'
    export GOVC_INSECURE=1

Sprawdzenie:

    govc about

================================================================================
[ 2 ] REKONESANS (ŚCIEŻKA INVENTORY VM)
================================================================================

Lista VM:

    govc find . -type m

Przykład ścieżki:

    /Datacenter1/vm/Produkcja/BazyDanych/SQL-01

================================================================================
[ 3 ] URUCHOMIENIE ZALECANE (WRAPPER 2.1)
================================================================================

Składnia:

    ./start_migr_2.1.sh "SCIEZKA_VM" NOWY_VMID IP_ESXI [linux|windows] [DRY_RUN]

Parametry:
- `SCIEZKA_VM` - pełna ścieżka inventory z vCenter,
- `NOWY_VMID` - docelowy VMID na Proxmox,
- `IP_ESXI` - host ESXi używany do `vmkfstools`,
- `[linux|windows]` - opcjonalnie, domyślnie `linux`,
- `[DRY_RUN]` - opcjonalnie `0` lub `1`, domyślnie `0`.

Przykład realnej migracji Windows:

    ./start_migr_2.1.sh "/DC/vm/AppSRV" 105 X.X.X.X windows 0

Przykład testu bez zmian (dry run):

    ./start_migr_2.1.sh "/DC/vm/AppSRV" 105 X.X.X.X windows 1

================================================================================
[ 4 ] URUCHOMIENIE RĘCZNE (ADVANCED/DEBUG)
================================================================================

1. Ustaw zmienne:

    export ACCELERATED_COPY=1
    export FAST_ESXI_HOST="X.X.X.X"
    export ESXI_SSH_USER="root"
    export ESXI_SSH_KEY="/root/.ssh/id_esxi_rsa"
    export SRC_DS_OVERRIDE="VMW_DATASTORE_MAIN"
    export DST_DS_OVERRIDE="PVE_STORAGE_MAIN"
    export STAGE_BASE_LOCAL="/mnt/pve/PVE_STORAGE_MAIN/_staging"
    export PVE_STAGE_BASE="/mnt/pve/PVE_STORAGE_MAIN/_staging"
    export AUTO_FIX_NET_NAMES=1
    export NET_FIX_MODE=agent
    export DRY_RUN=0   # ustaw 1 dla trybu testowego

2. Uruchom skrypt główny:

    /root/migracja_2.1.sh \
      "/DC1/vm/Discovered virtual machine/example-vm" \
      "127.0.0.1" \
      "124" \
      "PVE_STORAGE_MAIN" \
      "vmbr0" \
      "linux"

================================================================================
[ 5 ] CO ROBI DRY_RUN=1
================================================================================

`DRY_RUN=1`:
- pobiera metadane VM z vCenter,
- buduje plan migracji (dyski/NIC/USB),
- wypisuje komendy, które wykonałby na ESXi/PVE/vCenter,
- NIE wykonuje operacji mutujących (power-off, snapshot create/remove, import,
  create/set/start/stop VM, cleanup).

To tryb bezpieczny do walidacji przed produkcyjnym uruchomieniem.

================================================================================
[ 6 ] PROCEDURA AWARYJNA (SPRZĄTANIE / UNDO)
================================================================================

A. Usuń VM na Proxmox (jeśli powstała):

    qm stop <VMID> || true
    qm destroy <VMID> --purge

B. Wyczyść staging:

    rm -rf /mnt/pve/PVE_STORAGE_MAIN/_staging/migrate_<NAZWA_VM>

C. (Opcjonalnie) usuń snapshot w vCenter:

    govc snapshot.remove -vm "SCIEZKA_VM" "pre-migration-YYYYMMDD-HHMMSS"

================================================================================
[ 7 ] UWAGI DLA WINDOWS
================================================================================

- Skrypt stara się zachować model NIC zgodny z VMware.
- Przy problemach ze sterownikami dysku/sieci użyj `virtio-win.iso`.
- Jeśli guest nie startuje po migracji, uruchom tymczasowo z SATA i doinstaluj
  sterowniki (vioscsi, NetKVM, qemu-guest-agent), potem wróć do SCSI.

================================================================================

