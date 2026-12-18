variable "proxmox_hosts" {
  description = "Hôtes Proxmox VE indépendants indexés par nom logique (dell, asus, pve). Le champ proxmox_host des nœuds référence ces clés."
  type = map(object({
    endpoint  = string
    node_name = string
    insecure  = optional(bool, false)
  }))

  validation {
    condition = (
      length(keys(var.proxmox_hosts)) == 3 &&
      alltrue([for host in ["dell", "asus", "pve"] : contains(keys(var.proxmox_hosts), host)]) &&
      alltrue([for h in values(var.proxmox_hosts) : can(regex("^https://", h.endpoint)) && length(h.node_name) > 0])
    )
    error_message = "proxmox_hosts doit définir exactement les hôtes dell, asus et pve, avec un endpoint https:// et un node_name non vide."
  }
}

variable "proxmox_api_tokens" {
  description = "Tokens API Proxmox par hôte logique (mêmes clés que proxmox_hosts), au format user@realm!tokenid=secret."
  type        = map(string)
  sensitive   = true

  validation {
    condition = (
      length(keys(var.proxmox_api_tokens)) == length(keys(var.proxmox_hosts)) &&
      alltrue([for host in keys(var.proxmox_hosts) : contains(keys(var.proxmox_api_tokens), host)]) &&
      alltrue([for token in values(var.proxmox_api_tokens) : length(token) > 0])
    )
    error_message = "proxmox_api_tokens doit fournir un token non vide pour chaque hôte de proxmox_hosts."
  }
}

variable "gateway" { type = string }

variable "dns_servers" {
  description = "Résolveurs DNS IPv4 injectés par cloud-init dans les VMs (192.168.1.220 retiré car injoignable)"
  type        = list(string)

  validation {
    condition = (
      length(var.dns_servers) > 0 &&
      alltrue([for server in var.dns_servers : can(regex("^([0-9]{1,3}\\.){3}[0-9]{1,3}$", server))])
    )
    error_message = "dns_servers doit contenir au moins une adresse IPv4 valide."
  }
}

variable "ssh_private_key_path" {
  description = "Clé privée SSH utilisée par le provider Proxmox et l'inventaire Ansible (chemin local, non secret)"
  type        = string
  default     = "~/.ssh/smb-111"
}

variable "ssh_public_key_path" {
  description = "Clé publique SSH injectée par cloud-init dans le compte debian des VMs (chemin local, non secret)"
  type        = string
  default     = "~/.ssh/smb-111.pub"
}

variable "masters" {
  description = "Dictionnaire des nœuds maîtres : un par hôte Proxmox (30 Go et 4 à 5 Go de RAM chacun : surveiller l'espace pour Longhorn, le monitoring et les logs)"
  type = map(object({
    id           = number
    ip           = string
    ram          = number
    cores        = number
    size         = number
    proxmox_host = string
  }))

  validation {
    condition = alltrue([
      for node in values(var.masters) : contains(["dell", "asus", "pve"], node.proxmox_host)
    ])
    error_message = "proxmox_host doit référencer un hôte présent dans proxmox_hosts (dell, asus ou pve)."
  }
}

variable "workers" {
  description = "Dictionnaire des nœuds workers (30 Go et 4 Go de RAM chacun : surveiller l'espace pour Longhorn, le monitoring et les logs)"
  type = map(object({
    id           = number
    ip           = string
    ram          = number
    cores        = number
    size         = number
    proxmox_host = string
  }))

  validation {
    condition = alltrue([
      for node in values(var.workers) : contains(["dell", "asus", "pve"], node.proxmox_host)
    ])
    error_message = "proxmox_host doit référencer un hôte présent dans proxmox_hosts (dell, asus ou pve)."
  }
}

variable "vm_datastore" {
  description = "Datastore Proxmox local des disques des VMs (local-lvm recommandé, jamais NFS pour les workers/Longhorn)"
  type        = string
  default     = "local-lvm"
}

variable "cloudinit_datastore" {
  description = "Datastore Proxmox des disques cloud-init (local-lvm recommandé)"
  type        = string
  default     = "local-lvm"
}
