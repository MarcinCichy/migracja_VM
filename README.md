![Web GUI screenshot](./screenshots/main.png)

# migracja_VM

## Polska wersja
Zestaw skryptów Bash do migracji VM z VMware/vCenter do Proxmox oraz lekkie WebGUI uruchamiane lokalnie (zdalne wykonanie po SSH na hoście Proxmox).

### Najważniejsze elementy
- `migracja_2.1.sh` + `start_migr_2.1.sh` - aktualna baza robocza
- `webgui/` - panel WWW (Flask) do uruchamiania migracji i podglądu logów
- `INSTRUKCJA.md` - szczegółowa instrukcja operacyjna

### Szybki start (CLI)
```bash
./start_migr_2.1.sh "SCIEZKA_VM" NOWY_VMID IP_ESXI [linux|windows] [DRY_RUN]
```

Przykład testowy (bez zmian):
```bash
./start_migr_2.1.sh "/DC/vm/AppSRV" 105 X.X.X.X windows 1
```

### Szybki start (WebGUI)
WebGUI uruchamiasz na swoim komputerze. Skrypt wykonuje się na Proxmoxie przez SSH.

```powershell
cd C:\Users\Administrator\PycharmProjects\migracja_VM\webgui
python -m venv .venv
.\.venv\Scripts\Activate.ps1
pip install -r requirements.txt
python app.py
```

Następnie otwórz:
- `http://127.0.0.1:8088`

W formularzu ustaw m.in.:
- `Proxmox host` (np. `PROXMOX_HOST_OR_IP`)
- `Proxmox user` (`root`)
- `SSH key path` (np. `C:\Users\Administrator\.ssh\id_ed25519`)
- `DRY_RUN=1` dla pierwszego testu

### Bezpieczeństwo
- Nie commituj danych wrażliwych: haseł, kluczy prywatnych, realnych IP/hostname.
- Do publikacji używaj wersji zanonimizowanej plików.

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
./start_migr_2.1.sh "/DC/vm/AppSRV" 105 X.X.X.X windows 1
```

### Quick Start (Web GUI)
Run the GUI on your workstation. The migration script runs on Proxmox over SSH.

```powershell
cd C:\Users\Administrator\PycharmProjects\migracja_VM\webgui
python -m venv .venv
.\.venv\Scripts\Activate.ps1
pip install -r requirements.txt
python app.py
```

Then open:
- `http://127.0.0.1:8088`

In the form, set at least:
- `Proxmox host` (for example `PROXMOX_HOST_OR_IP`)
- `Proxmox user` (`root`)
- `SSH key path` (for example `C:\Users\Administrator\.ssh\id_ed25519`)
- `DRY_RUN=1` for the first validation run

### Security
- Do not commit secrets: passwords, private keys, real IPs/hostnames.
- Publish only sanitized file versions.
