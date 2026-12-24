# HashiCorp Packer / QEMU builder: install a source ISO from MEGA S4,
# generalize it with Cloudbase-Init + Sysprep, and export a compressed raw
# image back to MEGA S4.
#
# The ISOs are already unattended (autounattend.xml + virtio drivers), so
# Windows Setup needs no boot_command: the disk-first boot order falls through
# to the CD on first power-on and Setup installs hands-off.
#
# Variables come from environment (PKR_VAR_*) set by the workflow; secrets
# never live in this file or in the Packer template on disk.

packer {
  required_plugins {
    qemu = {
      version = ">= 1.1.8"
      source  = "github.com/hashicorp/qemu"
    }
  }
}

variable "iso_path" {
  type = string
}

variable "iso_checksum" {
  type    = string
  default = "none"
}

variable "admin_password" {
  type      = string
  sensitive = true
}

variable "disk_size" {
  type    = string
  default = "40960M"
}

variable "memory" {
  type    = number
  default = 8192
}

variable "win11" {
  type    = bool
  default = false
}

variable "output_directory" {
  type    = string
  default = "output-cloudbase"
}

variable "ts_oauth_client_id" {
  type      = string
  default   = ""
  sensitive = true
}

variable "ts_oauth_client_secret" {
  type      = string
  default   = ""
  sensitive = true
}

variable "ts_setup_auth_key" {
  type      = string
  default   = ""
  sensitive = true
}

variable "s4_access_key" {
  type      = string
  default   = ""
  sensitive = true
}

variable "s4_secret_key" {
  type      = string
  default   = ""
  sensitive = true
}

variable "s4_bucket" {
  type      = string
  default   = ""
  sensitive = true
}

variable "s4_endpoint" {
  type    = string
  default = ""
}

variable "ovmf_code" {
  type    = string
  default = "/usr/share/OVMF/OVMF_CODE_4M.fd"
}

variable "ovmf_vars" {
  type    = string
  default = "/usr/share/OVMF/OVMF_VARS_4M.fd"
}

source "qemu" "windows" {
  iso_url          = var.iso_path
  iso_checksum     = var.iso_checksum
  output_directory = var.output_directory
  vm_name          = "cloudbase.raw"
  format           = "raw"
  accelerator      = "kvm"
  headless         = true
  disk_size        = var.disk_size
  disk_interface   = "virtio"
  net_device       = "virtio-net"
  cdrom_interface  = "ide"
  memory           = var.memory
  machine_type     = "q35"

  # UEFI, matching how the ISO was built (efisys_noprompt.bin). Win11 needs
  # the Secure Boot / MS-key OVMF variant and a TPM 2.0 device.
  efi_boot          = true
  efi_firmware_code = var.ovmf_code
  efi_firmware_vars = var.ovmf_vars
  efi_drop_efivars  = true
  vtpm              = var.win11

  # The default Packer command has no explicit boot order; OVMF then picks an
  # arbitrary CD, and the tiny answer-file CD is NOT bootable -> Setup never
  # starts (empty serial log). Force CD boot from the first IDE drive, which
  # Packer always assigns to the install ISO (index=0); the answer-file CD is
  # index=1. '-boot' does not clash with any Packer default, so all of the
  # builder's own -drive/-device/-netdev args are preserved.
  # Only .HTTPIP/.HTTPPort/.HTTPDir/.OutputDir/.Name/.SSHHostPort are available
  # as qemuargs template variables.
  qemuargs = concat(
    [
      ["-boot", "order=d,menu=on"],
      ["-smp", "4"],
      ["-cpu", "host"],
      ["-device", "virtio-net-pci,netdev=user0"],
      ["-netdev", "user,id=user0,hostfwd=tcp::{{ .SSHHostPort }}-:5985"],
      ["-serial", "file:{{ .OutputDir }}/serial.log"],
      ["-monitor", "unix:{{ .OutputDir }}/mon.sock,server,nowait"],
    ],
    var.win11 ? [["-device", "tpm-tis,tpmdev=tpm0"]] : []
  )

  # ISO is unattended; just give EFI a moment.
  boot_wait    = "5s"
  boot_command = []

  # The ISO's autounattend.xml enables PSRemoting from FirstLogonCommands;
  # that listener offers Negotiate, so use Packer's NTLM transport.
  communicator   = "winrm"
  winrm_username = "Administrator"
  winrm_password = var.admin_password
  winrm_port     = 5985
  winrm_use_ssl  = false
  winrm_insecure = true
  # The guest listener (created by Enable-PSRemoting in the ISO's answer file)
  # advertises WWW-Authenticate: Negotiate. go-winrm's default Basic transport
  # cannot use it (401 - invalid content type); NTLM uses a Negotiate/NTLM
  # transport, so no guest-side Basic auth reconfiguration is necessary.
  winrm_use_ntlm = true
  # The SDK only installs the NTLM transport decorator inside its
  # winrm_no_proxy branch, so this must be true for use_ntlm to take effect.
  winrm_no_proxy = true
  winrm_timeout  = "45m"

  # Sysprep /generalize /oobe /shutdown using Cloudbase-Init's Unattend.xml.
  # Packer invokes this over WinRM at the end of the build.
  shutdown_command = "powershell -NoProfile -ExecutionPolicy Bypass -File C:\\Windows\\Temp\\winuup-sysprep.ps1"
  shutdown_timeout = "30m"

  # Packer's default compaction/conversion is for qcow2; a raw output is
  # already in the final format.
  skip_compaction  = true
  disk_compression = false
}

build {
  sources = ["source.qemu.windows"]

  # The first-boot script is baked into Cloudbase-Init's LocalScripts by
  # bake-generalized.ps1; ship it into the guest first.
  provisioner "file" {
    source      = "${path.root}/scripts/firstboot.ps1"
    destination = "C:/Windows/Temp/firstboot.ps1"
  }

  # 1. Bake all machine-wide, generalizable setup. Secrets cross into the
  #    guest via env_vars only (never written into the template on the host).
  provisioner "powershell" {
    elevated_user     = "Administrator"
    elevated_password = var.admin_password
    environment_vars = [
      "BAKE_LOCALADMIN_PASSWORD=${var.admin_password}",
      "PKR_TAILSCALE_OAUTH_CLIENT_ID=${var.ts_oauth_client_id}",
      "PKR_TAILSCALE_OAUTH_CLIENT_SECRET=${var.ts_oauth_client_secret}",
      "PKR_TAILSCALE_SETUP_AUTH_KEY=${var.ts_setup_auth_key}",
      "PKR_S4_ACCESS_KEY=${var.s4_access_key}",
      "PKR_S4_SECRET_KEY=${var.s4_secret_key}",
      "PKR_S4_BUCKET=${var.s4_bucket}",
      "PKR_S4_ENDPOINT=${var.s4_endpoint}",
    ]
    scripts = [
      "${path.root}/scripts/install-cloudbase-init.ps1",
      "${path.root}/scripts/bake-generalized.ps1",
    ]
  }

  # DPAPI sealing MUST run as SYSTEM (machine scope), because Cloudbase-Init's
  # LocalScriptsPlugin also runs firstboot.ps1 as LocalSystem. A user-scoped
  # DPAPI blob created as Administrator would not unseal at first boot.
  provisioner "powershell" {
    elevated_user     = "SYSTEM"
    elevated_password = ""
    environment_vars = [
      "PKR_TAILSCALE_OAUTH_CLIENT_ID=${var.ts_oauth_client_id}",
      "PKR_TAILSCALE_OAUTH_CLIENT_SECRET=${var.ts_oauth_client_secret}",
      "PKR_TAILSCALE_SETUP_AUTH_KEY=${var.ts_setup_auth_key}",
      "PKR_S4_ACCESS_KEY=${var.s4_access_key}",
      "PKR_S4_SECRET_KEY=${var.s4_secret_key}",
      "PKR_S4_BUCKET=${var.s4_bucket}",
      "PKR_S4_ENDPOINT=${var.s4_endpoint}",
    ]
    scripts = [
      "${path.root}/scripts/seal-credentials.ps1",
    ]
  }

  # 2. Sysprep/generalize via the shutdown_command so Packer's SSH
  #    communicator does not try to reconnect to a shutting-down guest.
  #    (the sysprep script itself is installed into the guest by the file
  #    provisioner below and invoked from shutdown_command).
  provisioner "file" {
    source      = "${path.root}/scripts/sysprep.ps1"
    destination = "C:/Windows/Temp/winuup-sysprep.ps1"
  }

  provisioner "powershell" {
    elevated_user     = "Administrator"
    elevated_password = var.admin_password
    inline = [
      "Write-Host 'Image prepared; sysprep will run as the shutdown command.'",
    ]
  }
}
