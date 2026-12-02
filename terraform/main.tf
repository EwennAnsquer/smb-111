locals {
  # L'image téléchargée est un qcow2, mais Proxmox la convertit en raw à
  # l'import : raw est plus performant sur LVM et évite une couche de
  # conversion supplémentaire. Le format est donc uniforme pour tous les nœuds.
  all_nodes = merge(
    { for k, v in var.masters : k => merge(v, {
      datastore   = var.master_datastore
      file_format = "raw"
    }) },
    { for k, v in var.workers : k => merge(v, {
      datastore   = var.worker_datastore
      file_format = "raw"
    }) },
  )
}

# Avertissement non bloquant : les workers sont encore sur un datastore NFS
# faute de capacité locale. Longhorn écrit ses réplicas dans /var/lib/longhorn,
# ce qui ajoute la latence NFS et rend le stockage distribué dépendant du
# serveur NFS. À migrer vers local-lvm lors d'un rebuild si possible.
check "worker_datastore_non_nfs" {
  assert {
    condition     = !can(regex("(?i)nfs", var.worker_datastore))
    error_message = "Datastore workers NFS détecté (${var.worker_datastore}) : Longhorn écrit dans /var/lib/longhorn, ce qui ajoute latence et dépendance NFS. Prévoir local-lvm lors d'un rebuild."
  }
}

resource "proxmox_download_file" "debian_cloud_image" {
  content_type = "iso"
  datastore_id = "local"
  node_name    = var.proxmox_node_name
  # Image datée plutôt que "latest" : Debian republie "latest" à chaque build,
  # ce qui invalide le checksum et fait échouer le téléchargement. Pour mettre
  # à jour : choisir un répertoire daté sur
  # https://cloud.debian.org/images/cloud/trixie/, récupérer le SHA512 de
  # debian-13-genericcloud-amd64.qcow2 dans SHA512SUMS, puis modifier url et
  # checksum ensemble.
  url       = "https://cloud.debian.org/images/cloud/trixie/20261116-2664/debian-13-genericcloud-amd64.qcow2"
  file_name = "debian-13-genericcloud-amd64.img"

  # Empreinte officielle publiée dans SHA512SUMS (Debian ne fournit pas de
  # SHA256SUMS pour ses images cloud). Elle doit correspondre exactement à
  # l'image du répertoire daté ci-dessus.
  checksum           = "37cb32b320820417eb04b335afcf489bfb4cecce4a957190d09cb2bffbe02b56a1cadd62d78c6ead92aa7839d5ea65e4260f994bbb4b54490df59fdf11ee1d97"
  checksum_algorithm = "sha512"
}

resource "proxmox_virtual_environment_vm" "k3s_nodes" {
  for_each  = local.all_nodes
  name      = each.key
  node_name = var.proxmox_node_name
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
    datastore_id = each.value.datastore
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
