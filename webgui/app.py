import json
import os
import shlex
import shutil
import subprocess
import threading
import time
import uuid
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Optional

from flask import Flask, jsonify, redirect, render_template, request, url_for


BASE_DIR = Path(__file__).resolve().parent
DATA_DIR = BASE_DIR / "data"
RUNS_FILE = DATA_DIR / "runs.json"
LOGS_DIR = DATA_DIR / "logs"

DEFAULT_PVE_HOST = os.getenv("PVE_HOST", "")
DEFAULT_PVE_USER = os.getenv("PVE_USER", "root")
DEFAULT_PVE_PORT = int(os.getenv("PVE_PORT", "22"))
DEFAULT_PVE_KEY = os.getenv("PVE_SSH_KEY", "")

DEFAULT_SCRIPT_21 = os.getenv("MIGR_SCRIPT_21", "/root/start_migr_2.1.sh")
DEFAULT_SCRIPT_23 = os.getenv("MIGR_SCRIPT_23", "/root/start_migr_2.3.sh")

MAX_LOG_BYTES = 1024 * 1024

app = Flask(__name__)


def _ensure_dirs() -> None:
    DATA_DIR.mkdir(parents=True, exist_ok=True)
    LOGS_DIR.mkdir(parents=True, exist_ok=True)
    if not RUNS_FILE.exists():
        RUNS_FILE.write_text("[]", encoding="utf-8")


@dataclass
class RunRecord:
    run_id: str
    created_at: int
    status: str
    script_version: str
    vm_path: str
    vm_id: str
    esxi_host: str
    guest_os: str
    dry_run: bool
    auto_yes: bool
    proxmox_host: str
    proxmox_user: str
    proxmox_port: int
    script_path: str
    log_file: str
    pid: Optional[int] = None
    return_code: Optional[int] = None


run_lock = threading.Lock()
active_process: Optional[subprocess.Popen] = None
active_run_id: Optional[str] = None


def _read_runs() -> list[dict]:
    return json.loads(RUNS_FILE.read_text(encoding="utf-8"))


def _write_runs(items: list[dict]) -> None:
    RUNS_FILE.write_text(json.dumps(items, indent=2), encoding="utf-8")


def _append_run(record: RunRecord) -> None:
    with run_lock:
        items = _read_runs()
        items.insert(0, asdict(record))
        _write_runs(items)


def _update_run(run_id: str, **changes: object) -> None:
    with run_lock:
        items = _read_runs()
        for item in items:
            if item["run_id"] == run_id:
                item.update(changes)
                break
        _write_runs(items)


def _get_run(run_id: str) -> Optional[dict]:
    with run_lock:
        for item in _read_runs():
            if item["run_id"] == run_id:
                return item
    return None


def _default_script_path(version: str) -> str:
    return DEFAULT_SCRIPT_23 if version == "2.3" else DEFAULT_SCRIPT_21


def _build_remote_command(script_path: str, script_version: str, vm_path: str, vm_id: str, esxi_host: str, guest_os: str, dry_run: bool, auto_yes: bool) -> str:
    args = [script_path, vm_path, vm_id, esxi_host, guest_os]
    if script_version == "2.1":
        args.append("1" if dry_run else "0")
    env_vars = [f"DRY_RUN={'1' if dry_run else '0'}", f"AUTO_YES={'1' if auto_yes else '0'}"]
    return " ".join(env_vars + [shlex.join(args)])


def _build_ssh_command(proxmox_host: str, proxmox_user: str, proxmox_port: int, ssh_key: str, remote_command: str) -> list[str]:
    cmd = [
        "ssh",
        "-p",
        str(proxmox_port),
        "-o",
        "BatchMode=yes",
        "-o",
        "StrictHostKeyChecking=accept-new",
    ]
    if ssh_key:
        cmd += ["-i", ssh_key]
    remote_exec = f"bash -lc {shlex.quote(remote_command)}"
    cmd += [f"{proxmox_user}@{proxmox_host}", remote_exec]
    return cmd


def _spawn_worker(run_id: str, command: list[str], log_path: Path) -> None:
    def worker() -> None:
        global active_process, active_run_id
        with open(log_path, "ab", buffering=0) as lf:
            proc = subprocess.Popen(command, stdout=lf, stderr=subprocess.STDOUT)
            with run_lock:
                active_process = proc
                active_run_id = run_id
            _update_run(run_id, status="running", pid=proc.pid)
            code = proc.wait()
            status = "success" if code == 0 else "failed"
            _update_run(run_id, status=status, return_code=code)
            with run_lock:
                active_process = None
                active_run_id = None

    threading.Thread(target=worker, daemon=True).start()


@app.get("/")
def index():
    _ensure_dirs()
    return render_template(
        "index.html",
        runs=_read_runs(),
        default_script_21=DEFAULT_SCRIPT_21,
        default_script_23=DEFAULT_SCRIPT_23,
        default_pve_host=DEFAULT_PVE_HOST,
        default_pve_user=DEFAULT_PVE_USER,
        default_pve_port=DEFAULT_PVE_PORT,
        default_pve_key=DEFAULT_PVE_KEY,
    )


@app.get("/favicon.ico")
def favicon():
    return redirect(url_for("static", filename="favicon.svg"), code=302)


@app.post("/api/runs")
def create_run():
    _ensure_dirs()

    if shutil.which("ssh") is None:
        return jsonify({"error": "ssh binary not found on this machine"}), 500

    payload = request.get_json(force=True)

    vm_path = (payload.get("vm_path") or "").strip()
    vm_id = str(payload.get("vm_id") or "").strip()
    esxi_host = (payload.get("esxi_host") or "").strip()
    guest_os = (payload.get("guest_os") or "linux").strip()
    script_version = (payload.get("script_version") or "2.1").strip()
    dry_run = bool(payload.get("dry_run", True))
    auto_yes = bool(payload.get("auto_yes", True))

    proxmox_host = (payload.get("proxmox_host") or DEFAULT_PVE_HOST).strip()
    proxmox_user = (payload.get("proxmox_user") or DEFAULT_PVE_USER).strip()
    proxmox_port = int(payload.get("proxmox_port") or DEFAULT_PVE_PORT)
    ssh_key = (payload.get("ssh_key") or DEFAULT_PVE_KEY).strip()

    script_path_override = (payload.get("script_path") or "").strip()
    script_path = script_path_override or _default_script_path(script_version)

    if not vm_path or not vm_id or not esxi_host:
        return jsonify({"error": "vm_path, vm_id and esxi_host are required"}), 400
    if not proxmox_host or not proxmox_user:
        return jsonify({"error": "proxmox_host and proxmox_user are required"}), 400
    if script_version not in {"2.1", "2.3"}:
        return jsonify({"error": "script_version must be 2.1 or 2.3"}), 400
    if guest_os not in {"linux", "windows"}:
        return jsonify({"error": "guest_os must be linux or windows"}), 400

    with run_lock:
        if active_process is not None and active_process.poll() is None:
            return jsonify({"error": "another migration is already running"}), 409

    remote_cmd = _build_remote_command(
        script_path=script_path,
        script_version=script_version,
        vm_path=vm_path,
        vm_id=vm_id,
        esxi_host=esxi_host,
        guest_os=guest_os,
        dry_run=dry_run,
        auto_yes=auto_yes,
    )
    command = _build_ssh_command(
        proxmox_host=proxmox_host,
        proxmox_user=proxmox_user,
        proxmox_port=proxmox_port,
        ssh_key=ssh_key,
        remote_command=remote_cmd,
    )

    run_id = uuid.uuid4().hex[:12]
    log_path = LOGS_DIR / f"{run_id}.log"

    record = RunRecord(
        run_id=run_id,
        created_at=int(time.time()),
        status="queued",
        script_version=script_version,
        vm_path=vm_path,
        vm_id=vm_id,
        esxi_host=esxi_host,
        guest_os=guest_os,
        dry_run=dry_run,
        auto_yes=auto_yes,
        proxmox_host=proxmox_host,
        proxmox_user=proxmox_user,
        proxmox_port=proxmox_port,
        script_path=script_path,
        log_file=str(log_path),
    )
    _append_run(record)
    _spawn_worker(run_id, command, log_path)

    return jsonify({"run_id": run_id})


@app.get("/api/runs")
def list_runs():
    _ensure_dirs()
    return jsonify(_read_runs())


@app.get("/api/runs/<run_id>")
def get_run(run_id: str):
    _ensure_dirs()
    item = _get_run(run_id)
    if item is None:
        return jsonify({"error": "run not found"}), 404
    return jsonify(item)


@app.get("/api/runs/<run_id>/log")
def get_run_log(run_id: str):
    _ensure_dirs()
    item = _get_run(run_id)
    if item is None:
        return jsonify({"error": "run not found"}), 404

    offset = int(request.args.get("offset", 0))
    log_file = Path(item["log_file"])
    if not log_file.exists():
        return jsonify({"offset": 0, "chunk": "", "done": item["status"] in {"success", "failed"}})

    size = log_file.stat().st_size
    if size > MAX_LOG_BYTES and offset == 0:
        offset = max(0, size - MAX_LOG_BYTES)

    with open(log_file, "rb") as fh:
        fh.seek(offset)
        chunk = fh.read(64 * 1024)
        new_offset = fh.tell()

    done = item["status"] in {"success", "failed"}
    return jsonify({"offset": new_offset, "chunk": chunk.decode("utf-8", errors="replace"), "done": done})


@app.post("/api/runs/<run_id>/stop")
def stop_run(run_id: str):
    global active_process
    with run_lock:
        proc = active_process if active_run_id == run_id else None
    if proc is None or proc.poll() is not None:
        return jsonify({"error": "run is not active"}), 409

    proc.terminate()
    return jsonify({"ok": True})


if __name__ == "__main__":
    _ensure_dirs()
    host = os.getenv("WEBGUI_BIND", "127.0.0.1")
    port = int(os.getenv("WEBGUI_PORT", "8088"))
    app.run(host=host, port=port, debug=False)
