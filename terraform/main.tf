locals {
  # L'image téléchargée est un qcow2, mais Proxmox la convertit en raw à
  # l'import : raw est plus performant sur LVM et évite une couche de
  # conversion supplémentaire. Le format est donc uniforme pour tous les nœuds.
  all_nodes = merge(
    { for k, v in var.masters : k => merge(v, { file_format = "raw" }) },
    { for k, v in var.workers : k => merge(v, { file_format = "raw" }) },
  )

  nodes_by_host = {
    for host in keys(var.proxmox_hosts) : host => {
      for name, node in local.all_nodes : name => node if node.proxmox_host == host
    }
  }

  # Image datée plutôt que "latest" : Debian republie "latest" à chaque build,
  # ce qui invalide le checksum et fait échouer le téléchargement. Pour mettre
  # à jour : choisir un répertoire daté sur
  # https://cloud.debian.org/images/cloud/trixie/, récupérer le SHA512 de
  # debian-13-genericcloud-amd64.qcow2 dans SHA512SUMS, puis modifier url et
  # checksum ensemble.
  debian_image = {
    url       = "https://cloud.debian.org/images/cloud/trixie/20261116-2664/debian-13-genericcloud-amd64.qcow2"
    file_name = "debian-13-genericcloud-amd64.img"

    # Empreinte officielle publiée dans SHA512SUMS (Debian ne fournit pas de
    # SHA256SUMS pour ses images cloud). Elle doit correspondre exactement à
    # l'image du répertoire daté ci-dessus.
    checksum           = "37cb32b320820417eb04b335afcf489bfb4cecce4a957190d09cb2bffbe02b56a1cadd62d78c6ead92aa7839d5ea65e4260f994bbb4b54490df59fdf11ee1d97"
    checksum_algorithm = "sha512"
  }
}

# Avertissement non bloquant : Longhorn écrit ses réplicas dans
# /var/lib/longhorn. Un disque de VM sur NFS ajoute latence et dépendance au
# serveur NFS ; les disques des VMs doivent rester sur local-lvm.
check "vm_datastore_non_nfs" {
  assert {
    condition     = !can(regex("(?i)nfs", var.vm_datastore))
    error_message = "Datastore VMs NFS détecté (${var.vm_datastore}) : Longhorn écrit dans /var/lib/longhorn, ce qui ajoute latence et dépendance NFS. Utiliser local-lvm."
  }
}

# L'image cloud est locale à chaque nœud Proxmox : un téléchargement par hôte.
# La ressource historique (sans suffixe) correspond à l'hôte dell afin de
# conserver son adresse dans le state Terraform.
resource "proxmox_download_file" "debian_cloud_image" {
  provider     = proxmox.dell
  content_type = "iso"
  datastore_id = "local"
  node_name    = var.proxmox_hosts["dell"].node_name
  url          = local.debian_image.url
  file_name    = local.debian_image.file_name
  checksum     = local.debian_image.checksum

  checksum_algorithm = local.debian_image.checksum_algorithm
}

resource "proxmox_download_file" "debian_cloud_image_asus" {
  provider     = proxmox.asus
  content_type = "iso"
  datastore_id = "local"
  node_name    = var.proxmox_hosts["asus"].node_name
  url          = local.debian_image.url
  file_name    = local.debian_image.file_name
  checksum     = local.debian_image.checksum

  checksum_algorithm = local.debian_image.checksum_algorithm
}

resource "proxmox_download_file" "debian_cloud_image_pve" {
  provider     = proxmox.pve
  content_type = "iso"
  datastore_id = "local"
  node_name    = var.proxmox_hosts["pve"].node_name
  url          = local.debian_image.url
  file_name    = local.debian_image.file_name
  checksum     = local.debian_image.checksum

  checksum_algorithm = local.debian_image.checksum_algorithm
}

# Ressource historique pour les VMs de l'hôte dell : l'adresse reste
# proxmox_virtual_environment_vm.k3s_nodes pour éviter un déplacement de state.
resource "proxmox_virtual_environment_vm" "k3s_nodes" {
  provider  = proxmox.dell
  for_each  = local.nodes_by_host["dell"]
  name      = each.key
  node_name = var.proxmox_hosts["dell"].node_name
  vm_id     = each.value.id

  # Empêche la destruction ou le remplacement accidentel des VMs. Les disques
  # sont des blocs "disk" imbriqués : cette protection les couvre aussi. Pour
  # un destroy volontaire (fresh install, rebuild), retirer temporairement ce
  # bloc, puis le restaurer avant commit (voir README).
  lifecycle {
    prevent_destroy = true
  }

  cpu {
    cores = each.value.cores
    type  = "host"
  }

  memory {
    dedicated = each.value.ram
  }

  disk {
    datastore_id = var.vm_datastore
    file_id      = proxmox_download_file.debian_cloud_image.id
    file_format  = each.value.file_format
    interface    = "scsi0"
    size         = each.value.size
  }

  network_device {
    bridge = "vmbr0"
  }

  initialization {
    datastore_id = var.cloudinit_datastore

    ip_config {
      ipv4 {
        address = "${each.value.ip}/24"
        gateway = var.gateway
      }
    }
    user_account {
      username = "debian"
      keys     = [file(var.ssh_public_key_path)]
    }
  }
}

resource "proxmox_virtual_environment_vm" "k3s_nodes_asus" {
  provider  = proxmox.asus
  for_each  = local.nodes_by_host["asus"]
  name      = each.key
  node_name = var.proxmox_hosts["asus"].node_name
  vm_id     = each.value.id

  lifecycle {
    prevent_destroy = true
  }

  cpu {
    cores = each.value.cores
    type  = "host"
  }

  memory {
    dedicated = each.value.ram
  }

  disk {
    datastore_id = var.vm_datastore
    file_id      = proxmox_download_file.debian_cloud_image_asus.id
    file_format  = each.value.file_format
    interface    = "scsi0"
    size         = each.value.size
  }

  network_device {
    bridge = "vmbr0"
  }

  initialization {
    datastore_id = var.cloudinit_datastore

    ip_config {
      ipv4 {
        address = "${each.value.ip}/24"
        gateway = var.gateway
      }
    }
    user_account {
      username = "debian"
      keys     = [file(var.ssh_public_key_path)]
    }
  }
}

resource "proxmox_virtual_environment_vm" "k3s_nodes_pve" {
  provider  = proxmox.pve
  for_each  = local.nodes_by_host["pve"]
  name      = each.key
  node_name = var.proxmox_hosts["pve"].node_name
  vm_id     = each.value.id

  lifecycle {
    prevent_destroy = true
  }

  cpu {
    cores = each.value.cores
    type  = "host"
  }

  memory {
    dedicated = each.value.ram
  }

  disk {
    datastore_id = var.vm_datastore
    file_id      = proxmox_download_file.debian_cloud_image_pve.id
    file_format  = each.value.file_format
    interface    = "scsi0"
    size         = each.value.size
  }

  network_device {
    bridge = "vmbr0"
  }

  initialization {
    datastore_id = var.cloudinit_datastore

    ip_config {
      ipv4 {
        address = "${each.value.ip}/24"
        gateway = var.gateway
      }
    }
    user_account {
      username = "debian"
      keys     = [file(var.ssh_public_key_path)]
    }
  }
}

resource "local_file" "ansible_inventory" {
  filename = "${path.module}/../ansible/inventory.ini"
  content  = <<-EOF
  [masters]
  %{for name, node in var.masters~}
  ${name} ansible_host=${node.ip} ansible_user=debian
  %{endfor~}

  [workers]
  %{for name, node in var.workers~}
  ${name} ansible_host=${node.ip} ansible_user=debian
  %{endfor~}

  [k3s_cluster:children]
  masters
  workers

  [k3s_cluster:vars]
  ansible_ssh_private_key_file=${var.ssh_private_key_path}
  EOF
}
