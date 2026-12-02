# winuup — UUP to virtio ISO builder

End-to-end Windows ISO factory:

1. Download UUP files for a Windows build from [UUP Dump](https://uupdump.net).
2. Convert them to an installable `install.wim`/`boot.wim` with the native
   Windows UUP converter.
3. Slipstream [virtio-win](https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/)
   drivers into both boot and install images.
4. Rebuild a bootable UEFI ISO with an `autounattend.xml` that wipes disk 0,
   installs the chosen edition, and auto-logs on as Administrator.

## Quick start

Requires **Windows**, **PowerShell 5.1 or 7**, and an **elevated** shell
(`buildall.ps1` uses DISM and ADK tools).

```powershell
# Defaults to the newest Windows Server amd64/en-us UUP set, all editions.
.\buildall.ps1 -OutputIso D:\WinServer-virtio.iso

# Choose a specific edition to install unattended.
.\buildall.ps1 -OutputIso D:\WinServer-virtio.iso -InstallEdition SERVERSTANDARD

# Build Windows 11 instead.
.\buildall.ps1 -OutputIso D:\Win11-virtio.iso -Search 'Windows 11'

# Dry run: describe the UUP download without downloading anything.
.\buildall.ps1 -OutputIso D:\out.iso -DryRun
```

The script is self-contained for the converter: if you don't supply
`-ConverterDir` or `-ConverterUrl`, it downloads the upstream
`uup-converter-wimlib-v129.7z` package and extracts it with 7-Zip (or the
upstream `7zr.exe` if 7-Zip is not installed).

## Edition selection

The UUP converter produces a multi-edition `install.wim`. Image index 1 is
frequently a **Core** edition (no desktop), so the default of "install index 1"
may not be what you want.

Use `-InstallEdition` to pick by name. Matching is whole-word aware, so
`SERVERSTANDARD` resolves to the Desktop Experience image and does **not**
collide with `SERVERSTANDARDCORE`.

```powershell
.\buildall.ps1 -OutputIso D:\out.iso -InstallEdition SERVERSTANDARD
```

Or use `-InstallIndex` for an explicit index, or `-EditionIndex` to drop
unwanted editions from the final image.

## Product key (licensing)

Windows Server 2025 and newer show an interactive "choose a licensing method"
screen when Setup runs without a product key, which stalls any unattended
install. The generated `autounattend.xml` therefore carries a Generic Volume
License Key (Microsoft's published "KMS client setup key") matching the
selected edition — it pins the edition family and skips the licensing screen,
but does **not** activate Windows. Pass `-ProductKey` to use a real key
instead.

## Command reference

| Script | Purpose |
|--------|---------|
| `buildall.ps1` | Orchestrates the whole pipeline. |
| `dluup.ps1`    | Queries the UUP Dump API and downloads the UUP file set in parallel. |
| `mkiso.ps1`    | Takes a staged ISO/sources tree, injects virtio drivers, builds the final ISO. |

### Useful `buildall.ps1` switches

- `-UupDir <path>` — reuse a previously downloaded UUP set.
- `-ConverterUupMode copy|move|direct` — how UUP files are exposed to the converter.
  - `copy` (default): safest for re-runs, duplicates ~17 GiB.
  - `move`: fastest, consumes the original `-UupDir`.
  - `direct`: passes `-UupDir` in place; `dluup.ps1` can resume files the
    converter moves into `Original\`.
- `-ConverterAutoStart 1|2|3|4` — converter mode. Default `1` = AIO `install.wim`.
- `-VirtioSource <path>` — use a local virtio-win ISO/directory instead of
  downloading.
- `-VirtioUrl <url>` — override the virtio-win ISO URL used by `-VirtioSource auto`
  (the upstream mirror has moved before).
- `-OscdimgPath <path>` — use a specific `oscdimg.exe` instead of letting
  `mkiso.ps1` find it via the ADK.
- `-WimCompression fast|max|none` — default `max`.
- `-SkipIntegrityCheck` — faster builds in CI.
- `-KeepWork` — preserve the scratch directory for debugging.

## GitHub Actions

`.github/workflows/verify-autoboot.yml` runs the full pipeline:

1. **test** — parses all scripts, verifies 7-Zip extraction through
   PowerShell's native argument binder, confirms DISM `/Export-Image` appends
   to an existing WIM, and validates edition→index resolution.
2. **build** — on a Blacksmith Windows runner, downloads UUPs, runs the
   converter, slipstreams virtio, and verifies the ISO is autoboot-ready.
3. **boot** — on a Blacksmith Linux KVM runner, boots the ISO in QEMU and waits
   for the desktop.

Trigger manually from the Actions tab. For a Server Desktop Experience build:

```text
os: windows-server
install_edition: SERVERSTANDARD
```

For Windows 11, leave `install_edition` blank or set an edition such as
`Enterprise`.

## Disk space

A full Server build needs roughly:

- UUP files: ~18 GiB
- Converter output / staging: ~10–15 GiB
- Final ISO: ~5–7 GiB

Use a machine with at least **60 GiB** free. The CI workflow uses Blacksmith
Windows runners for this reason.

## Troubleshooting

- **"No converter entry point"** — `buildall.ps1` needs an extracted package
  with `convert-UUP.cmd`, or a working internet connection to download the
  default `.7z`.
- **"Edition X was not found"** — run `mkiso.ps1 -ListEditions` against the
  converter output to see the exact image names, then adjust `-InstallEdition`.
- **Boot stalls at "press any key"** — `mkiso.ps1` prefers
  `efi\microsoft\boot\efisys_noprompt.bin` when present. The QEMU boot test
  also sends a Return keystroke as a safety net.
