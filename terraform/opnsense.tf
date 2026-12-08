# Pare-feu du réseau de lab : OPNsense entre le réseau de la maison (vmbr0, WAN) et un pont
# isolé sans port physique (vmbr1, LAN du lab). Installé depuis l'ISO puis configuré à la
# console (docs/opnsense.md) : hors var.vms, pas de cloud-init, pas d'agent Teleport (FreeBSD).
variable "opnsense" {
  type = object({
    iso       = string # ISO déjà présente sur le stockage Proxmox
    cores     = number
    memory    = number # Mo
    disk_size = number # Go
    # WAN débranché tant que le LAN n'a pas reçu son adresse définitive : par défaut, OPNsense
    # sert 192.168.1.1 et du DHCP, ce qui perturberait le réseau de la maison.
    wan_connected = bool
  })
  default = {
    iso           = "local:iso/OPNsense-26.1.6-dvd-amd64.iso"
    cores         = 2
    memory        = 4096
    disk_size     = 20
    wan_connected = false
  }
}

resource "proxmox_virtual_environment_vm" "opnsense" {
  name      = "opnsense"
  node_name = var.node_name
  on_boot   = true

  # Pas de bloc startup (ordre de démarrage) : Proxmox exige Sys.Modify sur / pour le régler,
  # droit volontairement absent du jeton Terraform.

  agent {
    enabled = false
  }

  operating_system {
    type = "other"
  }

  cpu {
    cores = var.opnsense.cores
    type  = "host"
  }

  memory {
    dedicated = var.opnsense.memory
  }

  scsi_hardware = "virtio-scsi-single"

  disk {
    datastore_id = var.datastore_id
    interface    = "scsi0"
    size         = var.opnsense.disk_size
    file_format  = "raw"
  }

  cdrom {
    file_id   = var.opnsense.iso
    interface = "ide2"
  }

  # Disque vide au premier démarrage : le BIOS passe à l'ISO. Une fois installé, le disque démarre.
  boot_order = ["scsi0", "ide2"]

  # vtnet0 = LAN du lab, en premier : une affectation par défaut reste sur le pont isolé
  network_device {
    bridge = "vmbr1"
    model  = "virtio"
  }

  # vtnet1 = WAN, sur le réseau de la maison
  network_device {
    bridge       = "vmbr0"
    model        = "virtio"
    disconnected = !var.opnsense.wan_connected
  }
}
