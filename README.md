![Web GUI screenshot](./screenshots/main.png)

# migracja_VM

## Polska wersja
Zestaw skryptow Bash do migracji VM z VMware/vCenter do Proxmox oraz lekkie WebGUI uruchamiane lokalnie (zdalne wykonanie po SSH na hoscie Proxmox).

### Najwazniejsze elementy
- `migracja_2.1.sh` + `start_migr_2.1.sh` - aktualna baza robocza
- `webgui/` - panel WWW (Flask) do uruchamiania migracji i podgladu logow
- `INSTRUKCJA.md` - szczegolowa instrukcja operacyjna

### Szybki start (CLI)
```bash
./start_migr_2.1.sh "SCIEZKA_VM" NOWY_VMID IP_ESXI [linux|windows] [DRY_RUN]
```

Przyklad testowy (bez zmian):
```bash
./start_migr_2.1.sh "/DC/vm/VM_NAME" 105 X.X.X.X windows 1
```

### Szybki start (WebGUI)
WebGUI uruchamiasz na swoim komputerze. Skrypt wykonuje sie na Proxmoxie przez SSH.

```powershell
cd C:\path\to\migracja_VM\webgui
python -m venv .venv
.\.venv\Scripts\Activate.ps1
pip install -r requirements.txt
python app.py
```

Nastepnie otworz:
- `http://localhost:8088`

W formularzu ustaw m.in.:
- `Proxmox host` (np. `PROXMOX_HOST_OR_IP`)
- `Proxmox user` (np. `PROXMOX_USER`)
- `SSH key path` (np. `C:\Users\USERNAME\.ssh\id_ed25519`)
- `DRY_RUN=1` dla pierwszego testu

### Bezpieczenstwo
- Nie commituj danych wrazliwych: hasel, kluczy prywatnych, realnych IP/hostname.
- Do publikacji uzywaj wersji zanonimizowanej plikow.

---

## English Version
Bash scripts for migrating VMs from VMware/vCenter to Proxmox, plus a lightweight local Web GUI (remote execution over SSH on the Proxmox host).

### Main Components
- `migracja_2.1.sh` + `start_migr_2.1.sh` - current baseline
- `webgui/` - Flask-based web panel to start migrations and view logs
- `INSTRUKCJA.md` - detailed operational runbook

### Quick Start (CLI)
```bash
./start_migr_2.1.sh "VM_PATH" NEW_VMID ESXI_IP [linux|windows] [DRY_RUN]
```

Dry-run example (no infrastructure changes):
```bash
./start_migr_2.1.sh "/DC/vm/VM_NAME" 105 X.X.X.X windows 1
```

### Quick Start (Web GUI)
Run the GUI on your workstation. The migration script runs on Proxmox over SSH.

```powershell
cd C:\path\to\migracja_VM\webgui
python -m venv .venv
.\.venv\Scripts\Activate.ps1
pip install -r requirements.txt
python app.py
```

Then open:
- `http://localhost:8088`

In the form, set at least:
- `Proxmox host` (for example `PROXMOX_HOST_OR_IP`)
- `Proxmox user` (for example `PROXMOX_USER`)
- `SSH key path` (for example `C:\Users\USERNAME\.ssh\id_ed25519`)
- `DRY_RUN=1` for the first validation run

### Security
- Do not commit secrets: passwords, private keys, real IPs/hostnames.
- Publish only sanitized file versions.

