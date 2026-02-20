# Web GUI (Remote SSH Mode)

This GUI runs on your workstation and starts migration scripts on Proxmox over SSH.

## Architecture
- GUI host (your PC): Flask app, run history, log viewer
- Proxmox host: only migration shell scripts (`start_migr_2.1.sh`, `migracja_2.1.sh`, etc.)
- Communication: SSH from GUI host to Proxmox

No Flask/systemd/pip installation is required on Proxmox.

## Requirements on GUI host
- Python 3.10+
- OpenSSH client (`ssh`) available in PATH
- SSH access to Proxmox (key auth recommended)

## Quick start (Windows PowerShell)
```powershell
cd C:\Users\Administrator\PycharmProjects\migracja_VM\_local_work\webgui
python -m venv .venv
.\.venv\Scripts\Activate.ps1
pip install -r requirements.txt
$env:WEBGUI_BIND='127.0.0.1'
$env:WEBGUI_PORT='8088'
python app.py
```

Open: `http://127.0.0.1:8088`

## Optional defaults via env vars
```powershell
$env:PVE_HOST='10.0.0.10'
$env:PVE_USER='root'
$env:PVE_PORT='22'
$env:PVE_SSH_KEY='C:\Users\you\.ssh\id_ed25519'
$env:MIGR_SCRIPT_21='/root/start_migr_2.1.sh'
$env:MIGR_SCRIPT_23='/root/start_migr_2.3.sh'
python app.py
```

## Notes
- Only one migration can run at a time.
- `AUTO_YES=1` and `DRY_RUN` are passed to the remote script from GUI form values.
- Logs are stored locally in `data/logs/` on the GUI host.
- If `ssh` is missing, the API returns `ssh binary not found on this machine`.
