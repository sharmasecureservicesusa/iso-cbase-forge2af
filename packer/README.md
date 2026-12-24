# Generalized Cloudbase-Init images

`build-cloudbase-images.yml` converts each `winuup/win-*.iso` object in MEGA S4
into a generalized, compressed raw disk image using HashiCorp Packer's
QEMU/KVM builder on `ubuntu-24.04-16core` (16 vCPU / 64 GB / 600 GB SSD).

Packer uses the **WinRM communicator** with Basic auth. The install ISO's
`autounattend.xml` enables PSRemoting and configures WinRM Basic/unencrypted
from `FirstLogonCommands` — an offline diagnostic proved those execute
(`AUTOBOOT_OK` reaches COM1) while specialize `RunSynchronousCommand`s did not.
Without that, the listener offers only `Negotiate` and Packer's Basic-only
go-winrm client gets `401 - invalid content type`. OpenSSH Server cannot be
installed offline at first logon, so the SSH communicator is not used. No floppy
scripts or answer-file overrides.

## What is baked (generalizable)

From `servercoredeploy.ps1`, `winssh.ps1` and `tailscale.ps1`:

- Cloudbase-Init with `NoCloudConfigDriveService` / `ConfigDriveService` and
  `EmptyMetadataService` fallback, `LocalScriptsPlugin` and `UserDataPlugin`;
  `cloudbase-init-unattend.conf` for the Sysprep phase.
- First-boot script installed into `...\Cloudbase-Init\LocalScripts`.
- Local admin accounts, RDP, power plan, PSRemoting, TLS/execution policy,
  firewall port set, NuGet/PSGallery.
- Chocolatey and Scoop themselves plus a **minimal** toolchain: `rclone`,
  `RedHat.VirtIO`, `SoftwareFreedomConservancy.QEMUGuestAgent`, `7zip`, and
  OpenSSH server with locked-down `administrators_authorized_keys`.
  The bulk of `servercoredeploy.ps1`'s choco/scoop packages are deliberately
  **not** baked — they are installed by `firstboot.ps1` on each deployed node
  (idempotent, guarded by `C:\ProgramData\winuup\tools-installed.txt`) so the
  image build stays short.
- Tailscale **MSI only** (no `tailscale up`; that is instance-specific).
- AES-sealed credential store at `C:\ProgramData\winuup\credentials.xml`
  containing the Tailscale OAuth client id/secret, setup key and the MEGA S4
  keys. ACL is SYSTEM + Administrators only.

The image is generalized with `sysprep /generalize /oobe /shutdown` using
Cloudbase-Init's `Unattend.xml`.

## What runs at first boot (not generalizable)

`firstboot.ps1` (via `LocalScriptsPlugin`) reads the sealed store and:

- Brings up Tailscale with `--hostname=$env:COMPUTERNAME` and the sealed
  auth key, `--accept-routes --advertise-exit-node`.
- Optionally fetches an S4 object named in `C:\ProgramData\winuup\userdata.json`.
- Exits `1002` on failure so Cloudbase-Init retries on the next boot.

## Deployment contract

DPAPI cannot survive Sysprep, so the store is AES-encrypted with a 32-byte key
derived as `SHA256(S4_SECRET_KEY)`. Supply **`WINUUP_CREDENTIAL_KEY`** (the same
S4 secret key) through Cloudbase-Init userdata/metadata at deploy time. Without
it, the first-boot script logs the error and retries without leaking secrets.

GUI/IDE packages from `wingetapps.ps1` are deliberately **not** baked — install
those from userdata for desktop deployments.
