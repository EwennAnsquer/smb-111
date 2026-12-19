# Opérations Ansible

Ce document décrit le préflight SSH, la fenêtre de maintenance et la procédure
de remplacement d'une VM. Les commandes supposent que l'on se trouve dans
`ansible/` et que `inventory.ini` est présent (fichier local, non versionné).

## Préflight SSH et known_hosts

`preflight.yml` applique un modèle TOFU (Trust On First Use) :

- `ansible.cfg` conserve `host_key_checking = True` pour tous les playbooks ;
- avant chaque scan, les entrées existantes du nœud sont supprimées avec
  `ssh-keygen -R` (sauvegarde dans `~/.ssh/known_hosts.old`) ;
- `ssh-keyscan` relève ensuite les clés et le module `known_hosts` les
  enregistre ;
- le port utilisé est `ansible_port` (22 par défaut), avec la forme
  `[adresse]:port` dans `known_hosts` si le port est non standard.

Une VM recréée avec la même IP ne provoque donc plus
`REMOTE HOST IDENTIFICATION HAS CHANGED`.

La suppression avant scan fait confiance à la clé présentée. Après la
recréation d'une VM, toujours comparer l'empreinte avec celle lue sur la
console Proxmox avant de lancer le playbook :

```bash
# Sur la VM, via la console Proxmox
ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub

# Depuis la machine de déploiement
ssh-keyscan -t ed25519 192.168.1.205 | ssh-keygen -lf -
```

L'ancienne empreinte reste consultable dans `~/.ssh/known_hosts.old` après un
remplacement.

## Remplacement d'une VM avec la même IP

À ne pas faire si des volumes Longhorn sont dégradés : attendre la reconstruction
des réplicas avant de détruire la VM. Ne jamais remplacer deux nœuds du control
plane en même temps. Pour un master, vérifier le quorum etcd et retirer l'ancien
membre avant la recréation (procédure K3s) ; sinon le nouveau nœud peut perturber
le cluster.

`prevent_destroy` bloque volontairement tout plan Terraform qui détruirait ou
remplacerait une VM : ne jamais retirer ce bloc. Le remplacement se fait en
supprimant l'ancienne VM hors Terraform, puis en synchronisant le state.
`destroy.sh` détruit tout le cluster : il ne sert pas au remplacement d'un seul
nœud.

1. Retirer proprement le nœud du cluster s'il est encore joignable :

   ```bash
   kubectl --kubeconfig ~/.kube/config-k3s drain <node> \
     --ignore-daemonsets --delete-emptydir-data --timeout=300s
   kubectl --kubeconfig ~/.kube/config-k3s delete node <node>
   ```

2. Vérifier que les volumes Longhorn ne dépendent plus de ce nœud :

   ```bash
   kubectl --kubeconfig ~/.kube/config-k3s -n longhorn-system \
     get volumes.longhorn.io
   ```

3. Supprimer l'ancienne VM dans Proxmox (sur l'hôte qui l'héberge), puis
   synchroniser le state Terraform avant de recréer :

   ```bash
   qm destroy <id> --purge 1 --destroy-unreferenced-disks 1

   cd terraform
   terraform state rm '<adresse_ressource>'
   terraform apply
   ```

   L'adresse d'une ressource `for_each` inclut la clé, par exemple
   `proxmox_virtual_environment_vm.k3s_nodes["k3s-master-0"]`.

4. Attendre la fin de cloud-init et l'ouverture de SSH, puis relever
   l'empreinte sur la console Proxmox et la comparer à celle du scan (voir
   ci-dessus).

5. Lancer le préflight limité au nœud, puis le playbook complet :

   ```bash
   ansible-playbook -i inventory.ini preflight.yml --limit <node>
   ansible-playbook -i inventory.ini playbook.yml
   ```

6. Vérifier le retour du nœud et l'état du stockage :

   ```bash
   kubectl --kubeconfig ~/.kube/config-k3s get nodes -o wide
   kubectl --kubeconfig ~/.kube/config-k3s -n longhorn-system \
     get volumes.longhorn.io
   ```

Si l'IP est réutilisée par une autre machine alors que l'ancienne existe
encore, il s'agit d'un conflit d'adresse : ne pas lancer le préflight, corriger
d'abord l'inventaire ou l'adressage Proxmox.

## Mise à jour de kube-vip (épinglage par digest)

L'image de kube-vip est épinglée par digest d'index dans
`roles/kube_vip/defaults/main.yml` (`kube_vip_version` + `kube_vip_digest`). Le
rôle dépose le manifeste dans
`/var/lib/rancher/k3s/server/manifests/kube-vip.yaml` sur chaque master ; k3s le
réconcilie ensuite comme Addon `kube-system/kube-vip`. Ne jamais éditer ce
fichier à la main sur un nœud : Ansible est la source de vérité.

Avant d'appliquer, vérifier que les 3 pods sont prêts, qu'un leader existe
(lease `plndr-cp-lock`) et que la VIP répond :

```bash
kubectl --kubeconfig ~/.kube/config-k3s -n kube-system get pods \
  -l app.kubernetes.io/name=kube-vip -o wide
kubectl --kubeconfig ~/.kube/config-k3s -n kube-system get lease plndr-cp-lock
timeout 3 bash -c 'echo > /dev/tcp/192.168.1.210/6443' && echo VIP-OK
```

Appliquer uniquement le rôle, sans relancer `k3s_server` :

```bash
cd ansible
ansible-playbook -i inventory.ini playbook.yml --tags kube_vip --limit masters --diff
```

Le play est en `serial: 1` et le DaemonSet en `maxUnavailable: 1` : un seul pod
est redémarré à la fois. La bascule du lease peut interrompre brièvement l'API :
surveiller la VIP pendant l'opération. Vérifier ensuite le manifeste sur disque,
l'Addon et le DaemonSet :

```bash
kubectl --kubeconfig ~/.kube/config-k3s -n kube-system \
  get ds kube-vip -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
kubectl --kubeconfig ~/.kube/config-k3s -n kube-system \
  get addon kube-vip -o yaml | grep checksum
sudo grep -n "image:" /var/lib/rancher/k3s/server/manifests/kube-vip.yaml
```

## Fenêtre de maintenance

`maintenance.yml` importe `preflight.yml`, puis :

- contrôle `/var/run/reboot-required` sur tous les nœuds **avant** la fenêtre ;
- applique les mises à jour avec `upgrade: safe` (jamais `dist`) ;
- ne lance pas `autoremove` par défaut (`apt_autoremove: false`) et ne purge
  jamais les fichiers de configuration ;
- redémarre un nœud si `/var/run/reboot-required` existe ou si un noyau plus
  récent est installé ;
- procède en rolling : drain, reboot, attente `Ready`, uncordon, attente de la
  reconstruction Longhorn ;
- vérifie **après** la fenêtre qu'aucun nœud n'attend encore un redémarrage.

```bash
ansible-playbook -i inventory.ini maintenance.yml
```

Pour activer explicitement le nettoyage des dépendances orphelines après
vérification de l'espace disque :

```bash
ansible-playbook -i inventory.ini maintenance.yml -e apt_autoremove=true
```

Ne pas lancer cette fenêtre pendant un incident Longhorn ou si des volumes sont
`degraded`/`faulted`.

En cas d'interruption après le drain et avant l'uncordon, remettre le nœud en
service une fois qu'il est `Ready` :

```bash
kubectl --kubeconfig ~/.kube/config-k3s uncordon <node>
```
