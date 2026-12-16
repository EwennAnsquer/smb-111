terraform {
  required_version = ">= 1.10.0"

  # State local dans terraform/terraform.tfstate (ignoré par Git, voir
  # .gitignore). L'ancien backend S3/MinIO (minio-backend.azby.fr) n'est plus
  # disponible ; conserver une copie de sauvegarde du state (voir README,
  # section « State Terraform local »).

  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = "~> 0.123"
    }
    local = {
      source  = "hashicorp/local"
      version = "~> 2.9"
    }
  }
}

# Les trois Proxmox sont des hôtes indépendants (pas de cluster Corosync) :
# chaque hôte a son propre provider, son endpoint et son token API.
provider "proxmox" {
  alias     = "dell"
  endpoint  = var.proxmox_hosts["dell"].endpoint
  api_token = var.proxmox_api_tokens["dell"]
  insecure  = var.proxmox_hosts["dell"].insecure

  ssh {
    agent       = false
    username    = "root"
    private_key = file(var.ssh_private_key_path)
  }
}

provider "proxmox" {
  alias     = "asus"
  endpoint  = var.proxmox_hosts["asus"].endpoint
  api_token = var.proxmox_api_tokens["asus"]
  insecure  = var.proxmox_hosts["asus"].insecure

  ssh {
    agent       = false
    username    = "root"
    private_key = file(var.ssh_private_key_path)
  }
}

provider "proxmox" {
  alias     = "pve"
  endpoint  = var.proxmox_hosts["pve"].endpoint
  api_token = var.proxmox_api_tokens["pve"]
  insecure  = var.proxmox_hosts["pve"].insecure

  ssh {
    agent       = false
    username    = "root"
    private_key = file(var.ssh_private_key_path)
  }
}
