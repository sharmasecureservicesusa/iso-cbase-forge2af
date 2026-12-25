#!/usr/bin/env python3
"""Boot a final ISO under QEMU/KVM and provision it over WinRM with pywinrm.

This replaces Packer's go-winrm communicator, which cannot authenticate against
the Negotiate listener in these Windows 11 Insider images. pywinrm's
`ntlm`/`negotiate` transport works with that listener. No Packer communicator
is involved: QEMU is launched directly, and PowerShell scripts from
packer/scripts are uploaded and run via WinRM.

Environment (all supplied by the workflow):
  ISO, DISK, OVMF_CODE, OVMF_VARS, WINRM_HOST_PORT, GUEST_USER, GUEST_PASSWORD,
  plus the PKR_* credential variables consumed by seal-credentials.ps1 and
  BAKE_LOCALADMIN_PASSWORD.
"""

import base64
import os
import socket
import subprocess
import sys
import time
from pathlib import Path

import winrm

ROOT = Path(__file__).resolve().parent
SCRIPTS = ROOT / "scripts"


def log(msg):
    print(f"[provision] {msg}", flush=True)


def run(cmd, **kwargs):
    log("exec: " + " ".join(str(c) for c in cmd[:12]))
    return subprocess.run(cmd, check=True, **kwargs)


def wait_for_port(port, timeout=3600):
    """Wait until QEMU host-forwarded WinRM accepts a TCP connection AND
    return an HTTP status (i.e. the guest's listener is actually up)."""
    import urllib.error
    import urllib.request
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=3):
                pass
        except OSError:
            time.sleep(10)
            continue
        try:
            req = urllib.request.Request(
                f"http://127.0.0.1:{port}/wsman",
                data=b"<s:Envelope/>",
                headers={"Content-Type": "application/soap+xml;charset=UTF-8"},
            )
            with urllib.request.urlopen(req, timeout=8):
                pass
        except urllib.error.HTTPError as exc:
            # 401 means WinRM is listening and challenging for auth.
            if exc.code == 401:
                log(f"WinRM listener up (401 challenge: "
                    f"{exc.headers.get('WWW-Authenticate', 'unknown')})")
                return True
        except Exception:
            pass
        time.sleep(10)
    return False


def upload_file(session, remote, data):
    """Write bytes to the guest in chunks.

    WinRM runs scripts through `powershell -encodedcommand`, whose command line
    is capped near 8191 chars, so a whole multi-KB script cannot go in one
    call. Append base64 chunks to a temp file, then decode once.
    """
    encoded = base64.b64encode(data).decode("ascii")
    tmp = remote + ".b64"
    r = session.run_ps(f"Set-Content -LiteralPath '{tmp}' -Value '' -NoNewline")
    if r.status_code != 0:
        raise RuntimeError(f"create {tmp} failed: {r.std_err.decode(errors='replace')}")
    # pywinrm sends scripts as `powershell -encodedcommand <UTF-16LE base64>`,
    # so a 1200-char chunk becomes ~3200 chars on the command line - safely
    # under Windows' 8191-char limit.
    chunk = 1200
    for i in range(0, len(encoded), chunk):
        piece = encoded[i:i + chunk]
        r = session.run_ps(
            f"Add-Content -LiteralPath '{tmp}' -Value '{piece}' -NoNewline"
        )
        if r.status_code != 0:
            raise RuntimeError(f"chunk upload failed: {r.std_err.decode(errors='replace')}")
    r = session.run_ps(
        f"[IO.File]::WriteAllBytes('{remote}', "
        f"[Convert]::FromBase64String((Get-Content -LiteralPath '{tmp}' -Raw))); "
        f"Remove-Item -LiteralPath '{tmp}' -Force"
    )
    if r.status_code != 0:
        raise RuntimeError(f"decode upload failed: {r.std_err.decode(errors='replace')}")


ENV_KEYS = [
    "BAKE_LOCALADMIN_PASSWORD",
    "PKR_TAILSCALE_OAUTH_CLIENT_ID",
    "PKR_TAILSCALE_OAUTH_CLIENT_SECRET",
    "PKR_TAILSCALE_SETUP_AUTH_KEY",
    "PKR_S4_ACCESS_KEY",
    "PKR_S4_SECRET_KEY",
    "PKR_S4_BUCKET",
    "PKR_S4_ENDPOINT",
]


def run_with_env(session, script):
    """Run PowerShell with the PKR_* variables supplied as shell env vars,
    avoiding long encoded command lines and service-restart requirements."""
    env = {k: os.environ[k] for k in ENV_KEYS if os.environ.get(k)}
    shell_id = session.protocol.open_shell(env_vars=env)
    try:
        # pywinrm's run_ps encodes the script; encode it ourselves so stdin is
        # not needed.
        script = "$ProgressPreference = 'SilentlyContinue'; " + script
        encoded = base64.b64encode(script.encode("utf-16-le")).decode("ascii")
        command_id = session.protocol.run_command(
            shell_id, f"powershell -encodedcommand {encoded}")
        result = session.protocol.get_command_output(shell_id, command_id)
        session.protocol.cleanup_command(shell_id, command_id)
        return winrm.Response(result)
    finally:
        session.protocol.close_shell(shell_id)


def main():
    iso = os.environ["ISO"]
    disk = os.environ["DISK"]
    code = os.environ["OVMF_CODE"]
    vars_template = os.environ["OVMF_VARS"]
    port = int(os.environ["WINRM_HOST_PORT"])
    user = os.environ.get("GUEST_USER", "Administrator")
    password = os.environ["GUEST_PASSWORD"]
    work = Path(disk).parent
    win11 = os.environ.get("WIN11", "false").lower() in ("1", "true", "yes")
    monitor = work / "mon.sock"
    serial = work / "serial.log"

    # Match the proven diagnose-specialize.yml / boot-to-desktop.sh config.
    run(["qemu-img", "create", "-f", "raw", disk, "40G"],
        stdout=subprocess.DEVNULL)
    run(["cp", "-f", vars_template, str(work / "OVMF_VARS.fd")])

    # The proven diagnose-specialize.yml / boot-to-desktop.sh setup starts a
    # swtpm unconditionally (Windows needs TPM 2.0 with Secure Boot enabled).
    tpm_dir = work / "tpm"
    tpm_dir.mkdir(exist_ok=True)
    sock = tpm_dir / "swtpm.sock"
    swtpm = subprocess.Popen(
        ["swtpm", "socket", "--tpm2", "--tpmstate", f"dir={tpm_dir}",
         "--ctrl", f"type=unixio,path={sock}",
         "--log", f"file={tpm_dir / 'swtpm.log'},level=20"],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    for _ in range(20):
        if sock.exists():
            break
        time.sleep(1)
    tpm_args = ["-chardev", f"socket,id=chrtpm,path={sock}",
                "-tpmdev", "emulator,id=tpm0,chardev=chrtpm",
                "-device", "tpm-tis,tpmdev=tpm0"]

    qemu = [
        "qemu-system-x86_64", "-machine", "q35,accel=kvm", "-cpu", "host",
        "-smp", "4", "-m", "8192",
        "-blockdev", f"driver=file,filename={disk},node-name=disk_file",
        "-blockdev", "driver=raw,file=disk_file,node-name=disk_img",
        "-device", "virtio-blk-pci,drive=disk_img,bootindex=0",
        "-blockdev", f"driver=file,filename={iso},node-name=iso_file,read-only=on",
        "-blockdev", "driver=raw,file=iso_file,node-name=iso_img,read-only=on",
        "-device", "ide-cd,drive=iso_img,bootindex=1",
        "-drive", f"if=pflash,format=raw,readonly=on,file={code}",
        "-drive", f"if=pflash,format=raw,file={work / 'OVMF_VARS.fd'}",
    ] + tpm_args + [
        "-netdev", f"user,id=n0,hostfwd=tcp::{port}-:5985",
        "-device", "virtio-net-pci,netdev=n0",
        "-vga", "std", "-serial", f"file:{serial}", "-display", "none",
        "-monitor", f"unix:{monitor},server,nowait",
        "-pidfile", str(work / "qemu.pid"), "-daemonize",
    ]

    log("launching QEMU")
    run(qemu)

    ok = False
    try:
        for _ in range(30):
            if monitor.exists():
                break
            time.sleep(1)

        log(f"waiting for WinRM on 127.0.0.1:{port}")
        if not wait_for_port(port):
            raise RuntimeError("WinRM port never opened; see serial.log")

        # pywinrm picks the Negotiate transport that the listener advertises.
        session = winrm.Session(
            f"http://127.0.0.1:{port}/wsman",
            auth=(user, password),
            transport="ntlm",
            server_cert_validation="ignore",
            # choco/scoop installs run for tens of minutes; WinRM Receive
            # calls long-poll, so the HTTP read timeout must exceed that.
            read_timeout_sec=3600,
            operation_timeout_sec=600,
            message_encryption="auto",
            proxy=None,
        )
        deadline = time.monotonic() + 1800
        while True:
            try:
                r = session.run_ps("echo WINRM_READY")
                if r.status_code == 0 and b"WINRM_READY" in r.std_out:
                    log("WinRM session established")
                    break
                log(f"not ready yet (status {r.status_code})")
            except Exception as exc:  # noqa: BLE001 - retry until deadline
                log(f"not ready yet ({type(exc).__name__}: {exc})")
            if time.monotonic() > deadline:
                raise RuntimeError("WinRM never authenticated")
            time.sleep(10)

        scripts = [
            "install-cloudbase-init.ps1",
            "bake-generalized.ps1",
            "seal-credentials.ps1",
        ]
        for name in scripts:
            body = (SCRIPTS / name).read_text(encoding="utf-8-sig")
            remote = f"C:\\Windows\\Temp\\{name}"
            upload_file(session, remote, body.encode("utf-8"))
            log(f"running {name}")
            r = run_with_env(
                session,
                f"Set-ExecutionPolicy Bypass -Scope Process -Force; "
                f"& '{remote}'"
            )
            out = r.std_out.decode(errors="replace").strip()
            err = r.std_err.decode(errors="replace").strip()
            if out:
                log(out[-4000:])
            if err:
                log("stderr: " + err[-4000:])
            if r.status_code != 0:
                raise RuntimeError(f"{name} exited {r.status_code}")

        # Ship the first-boot script for Cloudbase-Init's LocalScripts.
        fb = (SCRIPTS / "firstboot.ps1").read_text(encoding="utf-8-sig")
        cb_root = r"C:\Program Files\Cloudbase Solutions\Cloudbase-Init\LocalScripts"
        r = session.run_ps(f"New-Item -ItemType Directory -Force -Path '{cb_root}' | Out-Null")
        if r.status_code != 0:
            raise RuntimeError("LocalScripts dir creation failed")
        upload_file(session, cb_root + r"\01-winuuup-firstboot.ps1", fb.encode("utf-8"))

        # Sysprep /generalize, then shut down so the raw disk is clean.
        sysprep = (SCRIPTS / "sysprep.ps1").read_text(encoding="utf-8-sig")
        upload_file(session, r"C:\Windows\Temp\winuup-sysprep.ps1", sysprep.encode("utf-8"))
        log("running sysprep (guest will shut down)")
        encoded = base64.b64encode(
            ("Set-ExecutionPolicy Bypass -Scope Process -Force; "
             "& 'C:\\Windows\\Temp\\winuup-sysprep.ps1'"
             ).encode("utf-16-le")).decode("ascii")
        # Fire-and-forget: sysprep powers the guest down, so get_command_output
        # would poll forever. Start the command and instead wait for QEMU to exit.
        try:
            shell_id = session.protocol.open_shell()
            session.protocol.run_command(
                shell_id, f"powershell -encodedcommand {encoded}")
        except Exception as exc:
            log(f"sysprep launch: {type(exc).__name__}: {exc}")
        else:
            log("sysprep started; waiting for the guest to power down")

        # sysprep.ps1 calls sysprep /shutdown; Windows then ACPI-powers QEMU off.
        # Wait up to 30 min, then force QEMU to quit in the finally block.
        pidfile = work / "qemu.pid"
        deadline = time.monotonic() + 1800
        deadline_reached = True
        while time.monotonic() < deadline:
            try:
                os.kill(int(pidfile.read_text().strip()), 0)
            except (OSError, ValueError, FileNotFoundError):
                log("QEMU exited after sysprep")
                deadline_reached = False
                break
            time.sleep(10)
        if deadline_reached:
            log("guest did not power down in time; forcing QEMU quit")
        ok = True
    finally:
        # Stop QEMU (sysprep usually powers it down already).
        try:
            subprocess.run(
                ["socat", "-", f"UNIX-CONNECT:{monitor}"],
                input=b"quit\n", timeout=10, check=False,
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        except Exception:
            pass
        try:
            pid = int((work / "qemu.pid").read_text().strip())
            for _ in range(60):
                os.kill(pid, 0)
                time.sleep(2)
        except (OSError, ValueError, FileNotFoundError):
            pass
        if swtpm:
            swtpm.terminate()

    if not ok:
        sys.exit(1)
    log("provisioning complete")


if __name__ == "__main__":
    main()
