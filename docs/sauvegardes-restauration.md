# Sauvegardes et restauration

Ce document décrit la politique de sauvegarde du cluster, l'export hors site
des snapshots etcd et les procédures de test de restauration. Une sauvegarde
non testée n'est pas une sauvegarde : le test trimestriel est obligatoire.

## Politique

Toutes les sauvegardes du cluster sont écrites dans le pool ZFS `tank/backups`
de l'hôte Proxmox `pve` (`192.168.1.240`). Chaque usage dispose d'un export NFS
dédié, limité strictement aux nœuds nécessaires :

| Export sur `pve` | Clients autorisés | Usage |
|---|---|---|
| `/tank/backups/longhorn` | `192.168.1.205`–`209` (les 5 nœuds) | Backups Longhorn (pods schedulables partout) |
| `/tank/backups/etcd` | `192.168.1.205`–`207` (les 3 masters) | Export etcd hors site |
| `/tank/backups/secrets` | `192.168.1.205` (`k3s-master-0`) | Archives de secrets chiffrées age escrow |

L'export parent `/tank/backups` n'est plus exposé. Les exports gardent
`rw,sync,no_subtree_check,no_root_squash,sec=sys` : les rôles Ansible écrivent
en root avec des répertoires `0700` et Longhorn monte la cible depuis ses pods
root. `root_squash` casserait ces opérations sans protéger contre un root
compromis avec `sec=sys`, qui peut de toute façon usurper un UID autorisé ; les
exports séparés limitent surtout la casse en cas de compromission d'un nœud.
Des snapshots ZFS automatiques (`tank/backups@auto-*`, rétention 30) permettent
de restaurer des données supprimées ou altérées via NFS.

> ⚠️ Le partage est hébergé sur l'hôte Proxmox `pve`, qui porte aussi
> `k3s-master-2` et `k3s-worker-1`. Une panne matérielle de `pve` entraîne donc
> la perte simultanée des VMs qu'il héberge et des sauvegardes ; ce risque n'est
> pas couvert par le durcissement des exports.
>
> ℹ️ La copie NFS sur `pve` est une copie secondaire hors cluster mais sur le
> même site. Aucune copie hors site géographiquement distincte n'est financée
> (pas de budget disponible) : ce risque résiduel est accepté et ne conditionne
> pas les tests de restauration ci-dessous.

| Donnée | Mécanisme | Fréquence | Rétention | Emplacement |
|---|---|---|---|---|
| Volumes Longhorn (lldap, Authelia, Grafana, VictoriaMetrics, Alertmanager (2 PVC RWO), Loki, Redis Quinzo) | RecurringJob `daily-backup` (groupe `default`) | Tous les jours à 02:00 | 14 backups par volume (~2 semaines) | Cible NFS `nfs://192.168.1.240:/tank/backups/longhorn`, sans identifiant S3 |
| etcd | `etcd-snapshot-schedule-cron` de K3s | Tous les jours à 03:00 | 14 snapshots par master | `/var/backups/k3s-etcd` sur chaque master |
| Snapshots etcd hors site | `rclone` via `etcd-offsite-export.timer` (rôle Ansible `etcd_offsite`) | Tous les jours à 03:30 | 30 jours (`rclone delete --min-age`) | `/mnt/backups/etcd/<master>/` sur `tank-backups` (`pve`) |
| Clé de chiffrement des Secrets K3s (`encryption-config.json`, `encryption-state.json`) | Copie scellée avec le jeton etcd | À l'activation et à chaque rotation | — | Coffre hors ligne (jamais `tank-backups`, jamais Git) |
| Secrets générés (`authelia-oidc`, `sops-age`) | `secrets-backup.timer` (rôle Ansible `secrets_backup`) : archive chiffrée age escrow | Tous les jours à 03:45 | 90 jours | `/mnt/backups/secrets/k8s/` sur `tank-backups` (`pve`) |
| Clé age de secours (escrow) | Copie manuelle scellée, hors ligne | À chaque rotation | — | Coffre séparé, deux lieux physiques |
| Sauvegardes NFS (toutes) | Snapshots ZFS automatiques sur `pve` (`snapshot-tank-backups.timer`) | Quotidien à 04:30 | 30 snapshots `auto-*` | `tank/backups@auto-*` sur `pve` |

Le RecurringJob `daily-backup` appartient au groupe `default` : Longhorn
l'applique automatiquement à tout volume qui n'a pas de `recurringJobSelector`
explicite. C'est le cas de tous les PVC applicatifs (StorageClass `longhorn`).

La rétention `retain: 14` ne concerne que les backups créés par ce job. Les
backups sont incrémentaux : chaque occurrence n'envoie que les blocs modifiés
depuis le backup précédent. Surveiller l'espace libre du pool ZFS
`tank/backups` (`zfs list tank/backups`, ~900 Go disponibles initialement) pour
conserver cette rétention.

Les snapshots etcd restent sur le disque racine des VM (30 Go, pas de disque
dédié) : ils protègent d'une erreur de manipulation ou d'un reset du datastore,
pas de la perte d'un nœud. **L'export hors site est la seule protection réelle.**
Le répertoire actif est `/var/backups/k3s-etcd` ; l'ancien emplacement par
défaut de K3s, `/var/lib/rancher/k3s/server/db/snapshots`, peut encore contenir
des snapshots historiques à nettoyer manuellement (voir
[Ancien répertoire de snapshots](#ancien-répertoire-de-snapshots)).

## Disponibilité des services critiques

Les services à mono-réplica (Authelia, LLDAP, Redis Quinzo) ne sont pas couverts
par un PodDisruptionBudget : un `minAvailable: 1` bloquerait indéfiniment les
drains, et un `maxUnavailable: 1` n'apporterait aucune protection. Leur
indisponibilité est donc assumée et encadrée par la fenêtre de maintenance
ci-dessous. Quinzo, Traefik et Alertmanager conservent leur PDB
`minAvailable: 1`.

Alertmanager est déployé en 2 réplicas avec anti-affinité stricte de pod : les
deux pods sont sur deux nœuds distincts, chacun avec son propre PVC Longhorn
RWO (volumeClaimTemplate du StatefulSet). Le gossip Alertmanager (`:9094`)
relie les deux réplicas, et vmalert notifie les deux URLs de pods. Si un nœud
tombe ou si le pod d'un réplica reste bloqué `Terminating` avec son
`VolumeAttachment` sur le nœud mort, l'autre réplica continue de recevoir les
alertes et d'envoyer les notifications. Limite restante : la perte simultanée
des deux nœuds, un volume Longhorn bloqué affectant les deux réplicas ou une
panne de la chaîne de notification (Discord/SMTP) restent des points de
défaillance non couverts ; dans ces cas, au moins un PVC ou VolumeAttachment
peut nécessiter une intervention manuelle (suppression forcée du pod ou
nettoyage du VolumeAttachment après récupération du nœud).

RPO = perte de données maximale ; RTO = délai cible de retour au service. Les
RTO supposent Longhorn sain et une capacité de scheduling disponible : pendant
un incident Longhorn ou DNS, ils ne sont pas garantis.

| Service | RPO | RTO cible | Comportement pendant un drain |
|---|---|---|---|
| Authelia | 0 pour un redémarrage de pod ; ≤ 24 h pour une perte de volume | ≤ 5 min (pod) ; ≤ 30 min (restauration) | Coupure de 1 à 3 min : portail et ForwardAuth indisponibles ; la base SQLite et les sessions sont conservées sur le PVC |
| LLDAP | 0 pour un redémarrage de pod ; ≤ 24 h pour une perte de volume | ≤ 5 min (pod) ; ≤ 30 min (restauration) | Coupure de 1 à 3 min : authentification Authelia et interface LLDAP indisponibles |
| Redis Quinzo | ≤ 1 s (AOF `everysec`) ; ≤ 24 h pour une perte de volume | ≤ 3 min (pod) ; ≤ 30 min (restauration) | Coupure de 1 à 3 min : `/readyz` échoue sur tous les pods Quinzo, parties en cours interrompues, leader réélu au retour |
| Quinzo | 0 (état dans Redis) | 0 | Transparent avec 2 réplicas et le PDB `minAvailable: 1` |
| Traefik | N/A | 0 | Transparent avec 2 réplicas et le PDB `minAvailable: 1` |
| Alertmanager | 0 pour un redémarrage de pod ; silences/nflog répliqués par gossip ; ≤ 24 h pour une perte de volume | ≤ 2 min (bascule sur le réplica survivant) ; ≤ 30 min (restauration) | Transparent avec 2 réplicas sur deux nœuds distincts et PDB `minAvailable: 1` ; un réplica bloqué sur un nœud mort n'empêche pas l'autre de notifier |

### Fenêtre de maintenance

Un drain évince immédiatement les pods sans PDB : le pod est recréé sur un autre
nœud, mais le volume RWO doit d'abord être détaché puis rattaché par Longhorn.
Appliquer la procédure suivante, un nœud à la fois :

1. vérifier qu'aucun volume Longhorn n'est `degraded` ou `faulted` et qu'aucun
   incident DNS/Longhorn n'est en cours ;
2. repérer les pods critiques et leur nœud :

   ```bash
   kubectl get pods -A -o wide | grep -E 'authelia|lldap|quinzo-redis'
   ```

3. annoncer la fenêtre, puis drainer un seul nœud :

   ```bash
   kubectl drain <node> --ignore-daemonsets --delete-emptydir-data --timeout=300s
   ```

4. attendre que les pods soient `Running` et `Ready`, puis vérifier les volumes
   Longhorn avant de remettre le nœud en service :

   ```bash
   kubectl get pods -A -o wide | grep -E 'authelia|lldap|quinzo'
   kubectl -n longhorn-system get volumes.longhorn.io
   kubectl uncordon <node>
   ```

Ne jamais drainer simultanément deux nœuds portant Authelia, LLDAP ou Redis. Si
ces trois pods sont sur le même nœud, la coupure est groupée : la prévoir dans
la fenêtre et vérifier le retour de l'authentification avant de poursuivre.

### Redis Quinzo : AOF, pas de Sentinel

Le chart active déjà AOF (`appendonly yes`, `appendfsync everysec`) : un
redémarrage de pod recharge l'état depuis le PVC, avec au plus une seconde de
perte. La perte du volume est couverte par le RecurringJob `daily-backup`
(RPO ≤ 24 h). Sentinel n'est pas retenu pour l'instant : il ajouterait trois
Redis et trois sentinelles pour un service dont l'interruption pendant un drain
est déjà acceptée. Cette décision est à réexaminer si les parties doivent
survivre à la perte d'un pod sans interruption.

### Sondes et ressources

Les sondes et ressources sont cohérentes avec ces services :

- Authelia : sondes `startup`/`readiness`/`liveness` du chart, 50m/128Mi en
  requête et 512Mi en limite mémoire (argon2) ;
- LLDAP : sondes TCP `startup`/`readiness`/`liveness` sur `17170`, 25m/64Mi en
  requête et 256Mi en limite mémoire ;
- Redis : sondes TCP `readiness`/`liveness`, complétées par un `startupProbe`
  pour absorber le chargement AOF, 25m/32Mi en requête et 128Mi en limite
  mémoire ; surveiller la consommation si le jeu de données grossit ;
- Quinzo : sondes HTTP `startup`/`readiness`/`liveness` et `preStop`, 50m/96Mi
  en requête et 256Mi en limite mémoire.

## Vérifications courantes

```bash
# Jobs et backups Longhorn
kubectl -n longhorn-system get recurringjob
kubectl -n longhorn-system get backups.longhorn.io
kubectl -n longhorn-system get volumes.longhorn.io -o json   # labels de groupe

# Dernier backup réussi par volume (métrique VictoriaMetrics)
kubectl -n monitoring-system port-forward svc/vmsingle-vm-stack-victoria-metrics-k8s-stack 8428:8428 &
curl -s 'http://localhost:8428/api/v1/query?query=longhorn_volume_last_backup_at'

# Snapshots etcd sur un master
ssh root@<master> 'k3s etcd-snapshot list && ls -lh /var/backups/k3s-etcd'

# Intégrité d'un snapshot etcd (BoltDB brut, sans extension)
ssh root@<master> 'f=$(ls -1t /var/backups/k3s-etcd/etcd-snapshot-* | head -1); file "$f"; etcdutl snapshot status "$f" -w table'
```

Les snapshots K3s ne sont pas compressés : ce sont des fichiers BoltDB bruts,
sans extension. `unzip -t` ne s'applique qu'aux snapshots compressés
(`etcd-snapshot-compress: true`).

Alertes associées (groupe `smb-111.backups`) :

- `LonghornBackupFailed` : un Backup est passé en erreur (état 4) récemment.
- `LonghornBackupTooOld` : aucun backup réussi depuis plus de 26 h pour un
  volume (ou volume jamais sauvegardé).
- `LonghornVolumeNeverBackedUp` : la série `longhorn_volume_last_backup_at`
  est absente pour un volume (couvre le cas où `LonghornBackupTooOld` reste
  silencieuse).
- `LonghornBackupTargetUnavailable` : la cible NFS `tank-backups` est
  indisponible depuis plus de 10 minutes.
- `LonghornBackupMetricsMissing` : les métriques de backup Longhorn ne sont
  plus scrapées.
- `EtcdSnapshotTooOld` : le snapshot etcd local le plus récent a plus de 26 h.
- `EtcdSnapshotMetricsMissing` : la métrique d'âge du snapshot etcd n'est plus
  exposée par le collecteur textfile.
- `EtcdOffsiteExportFailed` : le dernier export rclone hors site a échoué.
- `EtcdOffsiteExportTooOld` : aucun export hors site réussi depuis plus de 26 h.
- `EtcdOffsiteMetricsMissing` : les métriques d'export ne sont plus scrapées.

## Durcissement de l'export NFS sur `pve` (hors dépôt)

Les exports sont définis dans `/etc/exports.d/tank-backups.exports` (ou
`/etc/exports`), sans exporter le parent `/tank/backups` :

```text
/tank/backups/longhorn 192.168.1.205(rw,sync,no_subtree_check,no_root_squash,sec=sys) 192.168.1.206(rw,sync,no_subtree_check,no_root_squash,sec=sys) 192.168.1.207(rw,sync,no_subtree_check,no_root_squash,sec=sys) 192.168.1.208(rw,sync,no_subtree_check,no_root_squash,sec=sys) 192.168.1.209(rw,sync,no_subtree_check,no_root_squash,sec=sys)
/tank/backups/etcd 192.168.1.205(rw,sync,no_subtree_check,no_root_squash,sec=sys) 192.168.1.206(rw,sync,no_subtree_check,no_root_squash,sec=sys) 192.168.1.207(rw,sync,no_subtree_check,no_root_squash,sec=sys)
/tank/backups/secrets 192.168.1.205(rw,sync,no_subtree_check,no_root_squash,sec=sys)
```

- Aucune sauvegarde existante n'est déplacée : les sous-répertoires restent à
  leur emplacement dans `tank/backups`, seuls les exports sont séparés.
- Les montages des nœuds utilisent NFSv4.1 (`vers=4.1`) ; le pare-feu de `pve`
  doit autoriser TCP `2049` uniquement depuis `192.168.1.205`–`209` et bloquer
  `rpcbind`/`mountd` (111/20048) depuis les nœuds, en gardant l'accès
  d'administration nécessaire à `showmount` si cet outil est utilisé. Sur `pve`,
  la table nftables dédiée `inet nfs_backups` dans `/etc/nftables.conf` applique
  ces règles sans modifier SSH ni l'interface Proxmox.
- Activer les snapshots ZFS avant toute modification et planifier leur création
  quotidienne sur `pve`, par exemple avec un timer systemd :

  ```bash
  sudo zfs snapshot "tank/backups@auto-$(date +%Y%m%d-%H%M%S)"
  sudo zfs list -t snapshot -o name,creation,used tank/backups
  ```

  Ne purger que les snapshots `tank/backups@auto-*` au-delà de la rétention
  choisie (30 par défaut) ; ne jamais supprimer les snapshots manuels.

- Migration : sauvegarder la configuration actuelle et l'appliquer hors créneau
  de sauvegarde (`02:00`/`03:30`/`03:45`). Ajouter d'abord les trois exports
  enfants en conservant temporairement le parent, déployer le rôle
  `backup_mount` sur les nœuds (il démonte l'ancien `/mnt/backups` puis monte
  `/mnt/backups/etcd` et `/mnt/backups/secrets`), vérifier que plus aucun client
  n'utilise l'export parent, puis retirer `/tank/backups` et faire
  `sudo exportfs -ra`. Après le retrait du parent, remonter les sous-exports sur
  les nœuds pour éviter les *stale file handles* :

  ```bash
  ansible -i ansible/inventory.ini masters -become -m systemd \
    -a 'name=mnt-backups-etcd.mount state=restarted daemon_reload=true'
  ansible -i ansible/inventory.ini k3s-master-0 -become -m systemd \
    -a 'name=mnt-backups-secrets.mount state=restarted daemon_reload=true'
  ```

  Le rechargement peut couper brièvement les montages NFS ; vérifier aussitôt
  Longhorn et les rôles.

### Vérification reproductible de l'export NFS

`showmount -e` interroge `mountd` : si le pare-feu le bloque depuis le poste
d'administration, l'exécuter autorisé depuis l'admin ou faire foi avec
`exportfs -v` sur `pve`.

```bash
# Sur pve : exports, snapshots ZFS et ports NFS ouverts
exportfs -v
zfs list -t snapshot -o name,creation,used tank/backups
sudo ss -lntup | grep -E ':(111|2049|20048)\b'

# Liste des exports vue par un client autorisé pour showmount
showmount -e 192.168.1.240

# Sur chaque master : montage dédié etcd et écriture/lecture bénigne
findmnt /mnt/backups/etcd
p="/mnt/backups/etcd/.verif-$(hostname -s)-$(date +%s)"
echo ok | sudo tee "$p" >/dev/null && sudo cat "$p" && sudo rm -f "$p"

# Sur k3s-master-0 uniquement : montage dédié secrets et test bénin
findmnt /mnt/backups/secrets
p="/mnt/backups/secrets/.verif-$(hostname -s)-$(date +%s)"
echo ok | sudo tee "$p" >/dev/null && sudo cat "$p" && sudo rm -f "$p"

# Sur n'importe quel nœud : test bénin de l'export Longhorn
sudo mkdir -p /mnt/verif-longhorn
sudo mount -t nfs4 -o vers=4.1 192.168.1.240:/tank/backups/longhorn /mnt/verif-longhorn
p="/mnt/verif-longhorn/.verif-$(hostname -s)-$(date +%s)"
echo ok | sudo tee "$p" >/dev/null && sudo cat "$p" && sudo rm -f "$p"
sudo umount /mnt/verif-longhorn
sudo rmdir /mnt/verif-longhorn

# Tests négatifs : ces deux montages doivent être refusés selon le nœud testé
sudo mkdir -p /mnt/verif-refus
# Sur un worker (ex. k3s-worker-0) ou un serveur non listé : refus attendu
sudo mount -t nfs4 -o vers=4.1 192.168.1.240:/tank/backups/etcd /mnt/verif-refus
# Sur un master autre que k3s-master-0 (ex. k3s-master-1) : refus attendu
sudo mount -t nfs4 -o vers=4.1 192.168.1.240:/tank/backups/secrets /mnt/verif-refus
sudo rmdir /mnt/verif-refus
```

## Export hors site des snapshots etcd

L'export est automatisé sur chaque master par le rôle Ansible `etcd_offsite` :
le timer systemd `etcd-offsite-export.timer` s'exécute à 03:30, 30 minutes après
le snapshot K3s de 03:00. Le rôle `backup_mount` monte au préalable l'export
dédié `192.168.1.240:/tank/backups/etcd` sur `/mnt/backups/etcd`. Le script
`etcd-offsite-export` :

1. vérifie que `/mnt/backups/etcd` est bien un point de montage NFS (refuse
   d'écrire dans le répertoire local sinon) ;
2. sélectionne le snapshot le plus récent terminé dans `/var/backups/k3s-etcd` ;
3. vérifie son intégrité avec `etcdutl snapshot status` ;
4. le copie vers `/mnt/backups/etcd/<master>/` avec `rclone copy` ;
5. purge les fichiers de plus de 30 jours avec `rclone delete --min-age 30d`.

Les snapshots K3s ne sont pas compressés (`etcd-snapshot-compress` désactivé) :
ce sont des fichiers BoltDB **sans extension**, pas des archives zip. Le filtre
`rclone` porte donc sur `etcd-snapshot-*`, jamais sur `*.zip`.

### Prérequis (hors dépôt)

- export NFS dédié `/tank/backups/etcd` actif sur `pve`, limité aux IP des
  masters (`192.168.1.205`–`207`), avec
  `rw,sync,no_subtree_check,no_root_squash,sec=sys` ;
- répertoires `/tank/backups/etcd` (créé par Ansible) et
  `/tank/backups/longhorn` sur le pool ZFS `tank/backups` de `pve` ;
- snapshots ZFS `tank/backups@auto-*` actifs et rétention vérifiée ;
- variables `backup_nfs_server`, `backup_nfs_export_etcd`,
  `backup_nfs_mount_path` et `backup_nfs_mount_etcd` dans
  `ansible/group_vars/all.yml`. Aucun identifiant S3/MinIO n'est requis.

### Déploiement et contrôles

```bash
# Appliquer le rôle sur les masters (après résolution d'un incident en cours)
ansible-playbook -i ansible/inventory.ini ansible/playbook.yml --tags etcd_offsite

# Simulation sans écriture distante
sudo DRY_RUN=1 /usr/local/sbin/etcd-offsite-export

# Logs et planification
sudo journalctl -u etcd-offsite-export.service -n 50 --no-pager
sudo tail -n 20 /var/log/rclone-etcd.log
sudo systemctl list-timers etcd-offsite-export.timer

# Contenu du partage et fichiers expirés
findmnt /mnt/backups/etcd
sudo ls -lh /mnt/backups/etcd/$(hostname -s)/
sudo find /mnt/backups/etcd/$(hostname -s)/ -name 'etcd-snapshot-*' -mtime +30
```

En cas de perte d'un master, récupérer le snapshot depuis `tank-backups` puis
le placer dans `/var/backups/k3s-etcd` avant la restauration :

```bash
sudo cp /mnt/backups/etcd/<master>/<snapshot> /var/backups/k3s-etcd/<snapshot>
```

### Ancien répertoire de snapshots

Avant la configuration de `etcd-snapshot-dir`, K3s écrivait ses snapshots dans
`/var/lib/rancher/k3s/server/db/snapshots`. Ce répertoire n'est plus alimenté,
mais le rôle `k3s_server` ne supprime pas les fichiers existants : ils peuvent
encore occuper le disque. **Le nettoyage n'est pas automatisé.**

1. vérifier qu'un snapshot récent existe dans le nouveau répertoire et que
   l'export hors site a réussi :

   ```bash
   ssh root@<master> 'k3s etcd-snapshot list'
   ssh root@<master> 'ls -lh /var/backups/k3s-etcd /var/lib/rancher/k3s/server/db/snapshots'
   ```

2. supprimer uniquement les fichiers de snapshots confirmés dans l'ancien
   répertoire, un par un, sans jamais supprimer `/var/lib/rancher/k3s/server/db`
   (qui contient le datastore etcd) :

   ```bash
   ssh root@<master> 'ls -1 /var/lib/rancher/k3s/server/db/snapshots/'
   ssh root@<master> 'rm /var/lib/rancher/k3s/server/db/snapshots/<snapshot>'
   ```

3. contrôler ensuite que le nouveau répertoire contient bien les snapshots
   attendus (rétention 14) et que le timer d'export reste actif.

## Chiffrement des secrets K3s

K3s chiffre les Secrets au repos avec AES-CBC (`secrets-encryption: true`) :
la clé est générée au premier démarrage et stockée dans
`/var/lib/rancher/k3s/server/cred/encryption-config.json`. L'état de rotation
(stage courant) est dans `encryption-state.json`. Sans ces fichiers, un snapshot
etcd contenant des Secrets chiffrés est inutilisable.

La clé est locale à chaque master et synchronisée par le datastore : après un
redémarrage, `k3s secrets-encrypt status` doit afficher `All hashes match` sur
les trois serveurs.

> ⚠️ La clé ne doit **jamais** être déposée dans `tank-backups` (ni dans
> `/mnt/backups/etcd`, `/mnt/backups/secrets` ou `/mnt/backups/longhorn`) : un
> snapshot chiffré et sa clé au même endroit annulent la protection. Elle est
> conservée dans le coffre hors ligne, comme la clé age escrow.

### Sauvegarde de la clé

À faire à l'activation, après chaque rotation et avant toute restauration :

1. copier le jeton, la clé et l'état de rotation dans un répertoire `0700` :

   ```bash
   sudo install -d -m 0700 /root/k3s-encryption-backup-<date>
   sudo install -m 0600 /var/lib/rancher/k3s/server/token \
     /root/k3s-encryption-backup-<date>/token
   sudo install -m 0600 /var/lib/rancher/k3s/server/cred/encryption-config.json \
     /root/k3s-encryption-backup-<date>/encryption-config.json
   sudo install -m 0600 /var/lib/rancher/k3s/server/cred/encryption-state.json \
     /root/k3s-encryption-backup-<date>/encryption-state.json
   sudo sha256sum /root/k3s-encryption-backup-<date>/* \
     | sudo tee /root/k3s-encryption-backup-<date>/sha256
   ```

2. comparer l'empreinte de `encryption-config.json` sur les autres masters
   (elle doit être identique) ;
3. copier le répertoire dans le coffre hors ligne (par exemple `scp` vers le
   poste opérateur, puis support scellé), en notant la date, le nom du snapshot
   etcd associé et l'empreinte ;
4. supprimer la copie temporaire du master.

Conserver **l'ancienne clé** lors d'une rotation tant que les snapshots qu'elle
protège existent (14 snapshots locaux, 30 jours hors site) : un snapshot
antérieur à la rotation ne se relit qu'avec la clé de l'époque.

### Activation sur un cluster existant

Un simple redémarrage avec le flag ne chiffre que les nouveaux Secrets : les
Secrets existants restent en clair dans etcd et dans les snapshots. Suivre la
procédure HA de K3s, dans une fenêtre planifiée, après stabilisation d'un
incident :

1. vérifier que le chiffrement est désactivé sur les trois masters :

   ```bash
   sudo k3s secrets-encrypt status
   # Encryption Status: Disabled, no configuration file found
   ```

2. créer un snapshot etcd de sécurité et l'exporter hors site ;
3. sauvegarder le jeton etcd (aucune clé active à ce stade) ;
4. sur le premier master uniquement : `sudo k3s secrets-encrypt enable` ;
5. redémarrer les serveurs un par un (S1, puis S2, S3) avec le flag
   `secrets-encryption: true`, en vérifiant `/healthz` et `/healthz/etcd` entre
   chaque redémarrage. L'application du rôle
   (`ansible-playbook -i ansible/inventory.ini ansible/playbook.yml --tags k3s_server`)
   suffit : le play des masters est en `serial: 1` ;
6. vérifier le stage `start` et l'alignement des hashes (le chiffrement n'est
   pas encore actif, les Secrets existants ne sont pas réchiffrés) :

   ```bash
   sudo k3s secrets-encrypt status
   # Encryption Status: Disabled
   # Current Rotation Stage: start
   # Server Encryption Hashes: All hashes match
   ```

7. sur le premier master : `sudo k3s secrets-encrypt rotate-keys`, puis attendre
   `reencrypt_finished` (K3s réchiffre environ 5 Secrets par seconde ; suivre
   `sudo journalctl -u k3s -f`) ;
8. redémarrer S1, puis S2 et S3, un par un ;
9. vérifier `Enabled`, `reencrypt_finished` et `All hashes match` sur les trois
   serveurs, puis sauvegarder la nouvelle clé (première sauvegarde : voir
   « Sauvegarde de la clé »).

Les passages suivants du rôle sont idempotents : le flag est déjà présent dans
`/etc/rancher/k3s/config.yaml`.

### Rotation de la clé

Procédure HA (S1 = premier master) :

1. snapshot etcd de sécurité (`sudo k3s etcd-snapshot save --name pre-rotate-<date>`)
   et export hors site ;
2. copier la clé **active** dans le coffre avant rotation : elle reste
   nécessaire pour relire les snapshots antérieurs ;
3. `sudo k3s secrets-encrypt rotate-keys` sur S1 ;
4. attendre `reencrypt_finished` dans `sudo k3s secrets-encrypt status` ;
5. redémarrer S1, puis S2 et S3, un par un ;
6. vérifier `All hashes match`, puis sauvegarder la nouvelle clé.

Ne jamais interrompre une rotation : un état de stage incohérent entre serveurs
(`hash does not match`) se corrige en redémarrant les serveurs dans l'ordre, pas
en relançant la commande.

### Restauration

L'ordre est impératif : **snapshot, puis clé, puis démarrage**.

1. restaurer le snapshot (`--cluster-reset`, voir « Restauration complète ») ;
2. sur le master restauré, après le `--cluster-reset` et avant le premier
   `systemctl start k3s`, déposer le jeton et la clé issus de la **même**
   sauvegarde (les autres masters la récupèrent du datastore) :

   ```bash
   sudo install -d -m 0700 /var/lib/rancher/k3s/server/cred
   sudo install -m 0600 /root/backup/token /var/lib/rancher/k3s/server/token
   sudo install -m 0600 /root/backup/encryption-config.json \
     /var/lib/rancher/k3s/server/cred/encryption-config.json
   sudo install -m 0600 /root/backup/encryption-state.json \
     /var/lib/rancher/k3s/server/cred/encryption-state.json
   ```

3. démarrer K3s et vérifier (`k3s secrets-encrypt status`, lecture d'un Secret
   connu, `kubectl get --raw /healthz/etcd`) ;
4. si la clé est perdue, les Secrets chiffrés sont illisibles : il faut les
   recréer (dont `authelia-oidc` et `sops-age`, voir les sections dédiées). Les
   Secrets restés en clair dans un snapshot antérieur au chiffrement restent
   lisibles, puis sont chiffrés à la rotation suivante.

Le test complet se fait sur un cluster jetable, avec la clé réellement
sauvegardée (jamais une clé régénérée), et se consigne dans le journal.

### Contrôles

```bash
# Statut sur chaque master
sudo k3s secrets-encrypt status

# Preuve de chiffrement au repos : Secret canary, snapshot, recherche du clair
canary="canary-$(date +%s)-$RANDOM"
encoded=$(printf %s "$canary" | base64 -w0)
sudo k3s kubectl create secret generic encryption-canary -n default \
  --from-literal=canary="$canary"
sudo k3s etcd-snapshot save --name verify-secrets-encryption
snap=$(ls -1t /var/backups/k3s-etcd/*verify-secrets-encryption* | head -1)
sudo grep -a -c 'k8s:enc:aescbc:v1:' "$snap"   # > 0 attendu
sudo grep -a -F -c "$canary" "$snap" || true   # 0 attendu (stockage protobuf)
sudo grep -a -F -c "$encoded" "$snap" || true  # 0 attendu (stockage JSON)
sudo k3s kubectl delete secret encryption-canary -n default
```

## Secrets non versionnés

`authelia-oidc` (JWKS RSA 4096 + clé HMAC OIDC) et `sops-age` (clé age
utilisée par Flux) sont créés par Ansible et ne sont pas versionnés dans Git.
S'ils sont supprimés, ils sont recréés avec de nouvelles valeurs : les
sessions OIDC sont invalidées et les fichiers SOPS deviennent illisibles pour
Flux. Ils sont donc sauvegardés automatiquement, chiffrés avec une clé age de
secours (escrow) conservée hors ligne.

### Inventaire

| Secret | Namespace | Contenu | Recréable sans perte ? | Sauvegarde |
|---|---|---|---|---|
| `authelia-oidc` | `authelia-system` | JWKS RSA 4096, clé HMAC OIDC | Non (sessions OIDC invalidées) | Archive `secrets_backup` |
| `sops-age` | `flux-system` | Clé privée age primaire | Non (déchiffrement Flux cassé) | Archive `secrets_backup` |
| Clé age primaire | hors cluster | Déchiffrement SOPS local et CI | Non | Coffre local + `sops-age` sauvegardé |
| Clé age escrow | hors cluster | Déchiffrement de secours | Non | Coffre hors ligne, deux copies scellées |

### Sauvegarde automatique

Le rôle `secrets_backup` (playbook Ansible, tag `secrets_backup`) installe
`secrets-backup.timer` sur `masters[0]`. À 03:45, le script :

1. exporte les secrets listés dans `secrets_backup_items` avec
   `kubectl get secret -o yaml` dans un répertoire temporaire `0700` ;
2. archive le tout en `tar.gz` ;
3. chiffre l'archive avec la **clé publique escrow uniquement** ;
4. envoie `secrets-<timestamp>.tar.gz.age` et son `.sha256` vers
   `/mnt/backups/secrets/k8s/` avec `rclone` ;
5. purge les archives de plus de 90 jours.

La clé privée escrow n'est jamais présente sur le cluster : la sauvegarde est
donc inutilisable sans le coffre hors ligne, et une compromission du partage ne
suffit pas à lire les secrets.

Prérequis (hors dépôt) :

- export NFS dédié `/tank/backups/secrets` actif sur `pve`, limité à
  `192.168.1.205` (`k3s-master-0`), et monté sur `/mnt/backups/secrets` par le
  rôle `backup_mount` (répertoire `/tank/backups/secrets/k8s` créé par
  Ansible) ;
- `sops_escrow_recipient` dans `ansible/group_vars/all.yml`, identique au
  second destinataire de `.sops.yaml`. Aucun identifiant S3/MinIO n'est requis.

Contrôles :

```bash
findmnt /mnt/backups/secrets
sudo DRY_RUN=1 /usr/local/sbin/secrets-backup
sudo systemctl start secrets-backup.service
sudo journalctl -u secrets-backup.service -n 50 --no-pager
sudo systemctl list-timers secrets-backup.timer
sudo ls -lh /mnt/backups/secrets/k8s/ | tail
```

### Coffre escrow

La clé escrow se génère sur un poste hors ligne, jamais sur un nœud du
cluster :

```bash
age-keygen -o /media/coffre/age-escrow.txt
chmod 600 /media/coffre/age-escrow.txt
age-keygen -y /media/coffre/age-escrow.txt   # clé publique à reporter dans .sops.yaml
```

Conserver deux copies scellées dans deux lieux distincts, avec la date de
création et l'empreinte SHA-256 de la clé publique. Ne jamais la copier sur le
cluster, dans GitHub (`SOPS_AGE_KEY` ne contient que la clé primaire), ni dans
le dépôt. Tester le déchiffrement d'une archive au moins une fois par an.

La rotation de l'escrow suit le même mécanisme que la clé primaire : générer
une nouvelle clé hors ligne, ajouter sa clé publique dans `.sops.yaml` et dans
`sops_escrow_recipient`, exécuter `sops updatekeys`, puis `sops rotate`, avant
de retirer l'ancienne clé et de refaire `sops updatekeys`. Conserver l'ancienne
clé tant que les archives qu'elle protège n'ont pas expiré (90 jours).

### Restauration de `authelia-oidc` (test)

Le test se fait dans un namespace jetable, sans toucher à la production.

```bash
export ESCROW_KEY=/media/coffre/age-escrow.txt
work=$(mktemp -d); chmod 700 "$work"

sudo cp /mnt/backups/secrets/k8s/secrets-<timestamp>.tar.gz.age* "$work/"
(cd "$work" && sha256sum -c secrets-<timestamp>.tar.gz.age.sha256)
age -d -i "$ESCROW_KEY" -o "$work/secrets.tar.gz" "$work/secrets-<timestamp>.tar.gz.age"
tar -xzf "$work/secrets.tar.gz" -C "$work"

# Contrôle de la clé RSA sans afficher le secret
yq -r '.data["oidc.jwks.rsa.4096.pem"]' \
  "$work/secrets/authelia-system/authelia-oidc/secret.yaml" \
  | base64 -d | openssl rsa -check -noout
```

Le fichier exporté est un manifeste Secret complet. Recréer le secret dans le
namespace de test en remplaçant uniquement le namespace :

```bash
kubectl create namespace authelia-restore-test --dry-run=client -o yaml | kubectl apply -f -
sed 's/^  namespace: authelia-system$/  namespace: authelia-restore-test/' \
  "$work/secrets/authelia-system/authelia-oidc/secret.yaml" | kubectl apply -f -
```

Vérifier que les valeurs sont identiques à la production, sans les afficher :

```bash
diff \
  <(kubectl -n authelia-system get secret authelia-oidc -o go-template='{{index .data "oidc.jwks.rsa.4096.pem"}}') \
  <(kubectl -n authelia-restore-test get secret authelia-oidc -o go-template='{{index .data "oidc.jwks.rsa.4096.pem"}}')
kubectl -n authelia-restore-test get secret authelia-oidc \
  -o go-template='{{index .data "identity_providers.oidc.hmac.key"}}' | base64 -d | wc -c   # 64
```

Vérifier le rendu Authelia avec le chart réellement déployé :

```bash
yq '.spec.values' flux/infrastructure/controllers/authelia/helmrelease.yml > "$work/values.yaml"
helm repo add authelia https://charts.authelia.com >/dev/null 2>&1 || true
helm repo update authelia >/dev/null
helm template authelia authelia/authelia --version 0.11.22 -f "$work/values.yaml" \
  --namespace authelia-restore-test \
  --set persistence.enabled=false --set ingress.enabled=false > "$work/authelia-rendered.yaml"
grep -A3 'authelia-oidc' "$work/authelia-rendered.yaml"
kubectl apply --dry-run=server -f "$work/authelia-rendered.yaml" >/dev/null
```

Nettoyage :

```bash
kubectl delete namespace authelia-restore-test --ignore-not-found
rm -rf "$work"
```

### Restauration de `authelia-oidc` (production)

Appliquer le manifeste sauvegardé dans `authelia-system`, puis redémarrer
Authelia pour recharger le secret monté. Si les clés restaurées sont celles
d'origine, les sessions existantes redeviennent valides.

```bash
kubectl apply -f "$work/secrets/authelia-system/authelia-oidc/secret.yaml"
kubectl -n authelia-system rollout restart deployment/authelia
kubectl -n authelia-system rollout status deployment/authelia --timeout=5m
```

Le rôle `flux_bootstrap` refuse désormais de régénérer silencieusement
`authelia-oidc` sur un cluster déjà initialisé. Pour une restauration pendant
un bootstrap, déposer les deux fichiers (`oidc.jwks.rsa.4096.pem` et
`identity_providers.oidc.hmac.key`, `0600`) dans un répertoire `0700` du
master et passer `flux_bootstrap_authelia_oidc_restore_dir=/chemin` avec les
autres variables du playbook (`sops_age_key` est injectée par `deploy.sh`).
Sans ce paramètre, forcer la régénération avec
`flux_bootstrap_allow_oidc_regeneration=true` invalide les sessions OIDC.

### Restauration de `sops-age`

```bash
kubectl apply -f "$work/secrets/flux-system/sops-age/secret.yaml"
kubectl -n flux-system rollout restart deployment/source-controller
kubectl -n flux-system rollout status deployment/source-controller --timeout=5m
flux reconcile source git flux-system
flux reconcile kustomization infra-controllers --with-source
```

### Rotation des identifiants de sauvegarde

Les sauvegardes n'utilisent plus d'identifiants MinIO/S3 : Longhorn monte
l'export NFS dédié `nfs://192.168.1.240:/tank/backups/longhorn` sans secret et
les rôles Ansible écrivent sur les exports dédiés montés dans
`/mnt/backups/etcd` et `/mnt/backups/secrets`. Il n'y a donc plus de clés
`minio-backup-secret`, `minio_etcd_*` ou `minio_secrets_*` à faire tourner.

Si l'accès au partage change (nouvelle IP ou nouvel export), mettre à jour
`backup_nfs_server` et les variables `backup_nfs_export_*` /
`backup_nfs_mount_*` dans `ansible/group_vars/all.yml`, l'URL dans
`flux/infrastructure/configs/longhorn/backup-target.yml`, puis réconcilier
Flux et relancer les rôles `backup_mount`, `etcd_offsite` et `secrets_backup`.
Vérifier ensuite un backup Longhorn et un export etcd.

Ne jamais utiliser `sops set '["..."]' "valeur"` : la valeur apparaîtrait dans
l'historique du shell et les arguments du processus. Utiliser `sops edit` ou
`age` avec stdin.

La rotation de la clé age est décrite dans le README (section « Rotation de la
clé age »).

## Destruction volontaire des VMs (fresh install)

Une destruction de VMs supprime les volumes Longhorn et les données qu'ils
contiennent (Loki, Grafana, base SQLite d'Authelia…). Elle passe exclusivement
par `./destroy.sh` (voir README, « Protection contre la destruction ») : le
script sauvegarde le state, affiche le plan de destruction, retire
temporairement `prevent_destroy` puis le restaure et vérifie l'identique. Ne
jamais lancer `terraform destroy` ni retirer `prevent_destroy` à la main.

Avant de lancer le script, vérifier que les sauvegardes sont exploitables :

```bash
# Derniers backups Longhorn et job quotidien
kubectl -n longhorn-system get recurringjob
kubectl -n longhorn-system get backups.longhorn.io

# Dernier export etcd hors site (sur un master)
ssh root@<master> 'ls -lh /mnt/backups/etcd/$(hostname -s)/ | tail'

# Dernières archives de secrets (sur k3s-master-0)
ssh root@k3s-master-0 'sudo ls -lh /mnt/backups/secrets/k8s/ | tail'
```

Le state Terraform est sauvegardé automatiquement par `destroy.sh` dans
`/root/backups/smb-111-terraform-state-<date>-pre-destroy/`. Sans sauvegarde
exploitable, la destruction n'est pas réversible.

## Test de restauration Longhorn

Objectif : prouver qu'un backup est lisible et contient les données attendues,
sans jamais toucher au PVC de production. Restaurer dans un volume **neuf**.

1. Choisir un volume peu critique pour le test (par exemple Grafana, 1 Gi).
2. Dans l'UI Longhorn (`https://longhorn.smb-111.azby.fr`) : **Backup** →
   sélectionner le dernier backup du volume → **Restore** → nommer le volume
   `restore-test-<volume>` → laisser l'option de restauration depuis le backup.
3. Attendre que le volume `restore-test-<volume>` soit créé et détaché
   (`State: detached`, `Robustness: healthy`).
4. Enregistrer le manifeste suivant dans `restore-test-grafana.yml` (adapter le
   nom et la taille à ceux du volume restauré), puis l'appliquer :

```yaml
---
apiVersion: v1
kind: PersistentVolume
metadata:
  name: restore-test-grafana
spec:
  capacity:
    storage: 1Gi
  accessModes:
    - ReadWriteOnce
  persistentVolumeReclaimPolicy: Retain
  storageClassName: longhorn
  csi:
    driver: driver.longhorn.io
    fsType: ext4
    volumeHandle: restore-test-grafana
    volumeAttributes:
      numberOfReplicas: "2"
      staleReplicaTimeout: "2880"
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: restore-test-grafana
  namespace: default
spec:
  accessModes:
    - ReadWriteOnce
  storageClassName: longhorn
  volumeName: restore-test-grafana
  resources:
    requests:
      storage: 1Gi
```

5. Monter le volume dans un pod temporaire et vérifier les données :

```bash
kubectl apply -f restore-test-grafana.yml

kubectl run restore-test-grafana \
  --image=busybox:1.38.0 --restart=Never \
  --overrides='{
    "spec": {
      "containers": [{
        "name": "restore-test-grafana",
        "image": "busybox:1.38.0",
        "command": ["sh", "-c", "ls -la /data && du -sh /data && sleep 300"],
        "volumeMounts": [{"name": "data", "mountPath": "/data"}]
      }],
      "volumes": [{"name": "data", "persistentVolumeClaim": {"claimName": "restore-test-grafana"}}]
    }
  }'

kubectl logs restore-test-grafana
```

Vérifier au minimum la présence des fichiers attendus (`grafana.db` pour
Grafana, `auth.sqlite` pour Authelia, etc.) et une taille cohérente.

6. Nettoyage complet :

```bash
kubectl delete pod restore-test-grafana --ignore-not-found
kubectl delete pvc restore-test-grafana --ignore-not-found
kubectl delete pv restore-test-grafana --ignore-not-found
kubectl -n longhorn-system delete volumes.longhorn.io restore-test-grafana
```

Ne jamais restaurer directement sur le PVC de production : le backup crée un
nouveau volume, la bascule se fait ensuite en connaissance de cause.

## Test de restauration etcd

La restauration etcd est **destructive et cluster-wide**. Le test complet se fait
sur un cluster jetable (ou pendant un incident réel), jamais sur la production
sans raison. Le test trimestriel peut se limiter au contrôle d'intégrité.

### Contrôle d'intégrité (non destructif)

```bash
# Sur un master : le snapshot est un fichier BoltDB brut, sans extension.
f=$(ls -1t /var/backups/k3s-etcd/etcd-snapshot-* | head -1)
file "$f"
sudo etcdutl snapshot status "$f" -w table
```

`etcdutl` est installé par le rôle `etcd_offsite` (version épinglée, alignée sur
l'etcd embarqué par K3s). `unzip -t` ne s'applique qu'aux snapshots compressés
(`etcd-snapshot-compress: true`) : dans ce cas, extraire `snapshot.db` de
l'archive avant `etcdutl snapshot status`.

Lors d'une montée de version de K3s, aligner `etcd_offsite_etcdutl_version`
(dans `ansible/roles/etcd_offsite/defaults/main.yml`) sur l'etcd embarqué. En cas
d'incompatibilité, l'export échoue volontairement plutôt que d'envoyer un
snapshot non vérifié.

### Prérequis de restauration

- sauvegarder `/var/lib/rancher/k3s/server/token` : il dérive la clé qui chiffre
  les données sensibles du snapshot et est **obligatoire** pour restaurer sur un
  nouvel hôte ;
- sauvegarder `/var/lib/rancher/k3s/server/cred/encryption-config.json` et
  `/var/lib/rancher/k3s/server/cred/encryption-state.json` : le cluster chiffre
  les Secrets au repos (`secrets-encryption: true`, voir « Chiffrement des
  secrets K3s »). Sans cette clé, les Secrets du snapshot sont illisibles ;
  vérifier avec `sudo k3s secrets-encrypt status` ;
- restaurer le jeton et la clé sur le master restauré **après le
  `--cluster-reset` et avant `systemctl start k3s`** ; les autres masters
  récupèrent la configuration en rejoignant le datastore (voir l'ordre exact
  dans « Chiffrement des secrets K3s »).

### Restauration complète (cluster jetable)

1. Récupérer le snapshot depuis `tank-backups` (sur un master où
   `/mnt/backups/etcd` est monté) et vérifier son intégrité :

```bash
sudo cp /mnt/backups/etcd/<master>/<snapshot> \
  /var/backups/k3s-etcd/<snapshot>
sudo etcdutl snapshot status /var/backups/k3s-etcd/<snapshot> -w table
```

2. Sur tous les nœuds, arrêter K3s et les processus de pods :

```bash
sudo /usr/local/bin/k3s-killall.sh
```

3. Sur **un seul** master, restaurer le snapshot (opération destructive) :

```bash
sudo k3s server --cluster-reset \
  --cluster-reset-restore-path=/var/backups/k3s-etcd/<snapshot>
# Sur un nouvel hôte, ajouter le jeton d'origine :
#   --token=<valeur-de-/var/lib/rancher/k3s/server/token>
sudo systemctl start k3s
```

4. Sur les autres masters, supprimer l'état etcd local, puis redémarrer :

```bash
sudo rm -rf /var/lib/rancher/k3s/server/db
sudo systemctl start k3s
```

5. Vérifier la reprise :

```bash
kubectl get --raw /healthz
kubectl get --raw /healthz/etcd
kubectl get nodes
kubectl -n longhorn-system get pods
sudo k3s secrets-encrypt status   # Enabled + All hashes match
```

Consigner le test dans le journal ci-dessous.

### Fenêtre dédiée et retour arrière (test complet)

Le test complet n'est pas exécuté sur la production : il exige un cluster K3s
jetable (ou des VMs isolées avec snapshots Proxmox) et l'accès au coffre hors
ligne contenant le jeton et `encryption-config.json`. Checklist avant la
fenêtre :

- [ ] créer un cluster jetable avec la même version de K3s et de `etcdutl` ;
- [ ] y copier un snapshot local et sa copie NFS, puis vérifier les deux avec
      `etcdutl snapshot status` ;
- [ ] déposer le jeton et la clé de chiffrement issus de la même sauvegarde
      scellée (jamais depuis `tank-backups`) ;
- [ ] exécuter la restauration `--cluster-reset` uniquement sur le cluster
      jetable et vérifier `/healthz`, `/healthz/etcd`, `kubectl get nodes`,
      Longhorn et `k3s secrets-encrypt status` ;
- [ ] détruire le cluster jetable et consigner la date, le snapshot et le
      résultat dans le journal.

Sur la production, ne jamais lancer cette procédure hors fenêtre planifiée. Le
retour arrière consiste à conserver le répertoire etcd existant
(`/var/lib/rancher/k3s/server/db`) et à restaurer le snapshot Proxmox de la VM
avant toute modification ; en cas d'échec, revenir au snapshot VM plutôt que de
répéter `--cluster-reset` sur des données déjà modifiées.

## Tester les alertes et les notifications

Une alerte non reçue n'est pas une alerte : après toute modification des règles,
vérifier leur chargement puis injecter une alerte synthétique. Ne pas exécuter ce
test pendant un incident en cours (le canal Discord et la boîte email sont déjà
sollicités).

Prérequis : `vmsingle`, `vmalert` et Alertmanager doivent être `Running` pour
vérifier le chargement des règles. Le test direct d'Alertmanager ci-dessous ne
dépend que d'Alertmanager, mais il ne prouve pas l'évaluation des règles.

La configuration Alertmanager est portée par le Secret `alertmanager-config`
(référencé par le HelmRelease) : ce cluster n'expose pas de CRD
`AlertmanagerConfig`. Contrôle sans afficher les valeurs sensibles :

```bash
kubectl -n monitoring-system get secret alertmanager-config
kubectl -n monitoring-system exec \
  statefulset/vmalertmanager-vm-stack-victoria-metrics-k8s-stack \
  -c alertmanager -- \
  amtool check-config /etc/alertmanager/config/alertmanager.yaml
```

```bash
kubectl -n monitoring-system get pod \
  -l app.kubernetes.io/name=vmsingle
kubectl -n monitoring-system get pod | grep -E 'vmalert|vmalertmanager'
# Doit afficher 2 pods vmalertmanager Running 2/2 sur deux nœuds différents.
kubectl -n monitoring-system get pod \
  -l app.kubernetes.io/name=vmalertmanager -o wide
kubectl -n monitoring-system get pdb | grep vmalertmanager
kubectl -n monitoring-system get pvc | grep vmalertmanager
```

### Vérifier le chargement des règles

```bash
kubectl get vmrule -A
kubectl -n monitoring-system get vmrule smb-111-custom-alerts \
  -o jsonpath='{.status.updateStatus}{"\n"}'

kubectl -n monitoring-system port-forward \
  svc/vmalert-vm-stack-victoria-metrics-k8s-stack 8080:8080 &
curl -s http://127.0.0.1:8080/api/v1/rules \
  | jq '[.data.groups[].rules[] | select(.lastError != "")]'
curl -s http://127.0.0.1:8080/api/v1/alerts | jq '.data.alerts'
```

Le premier `jq` doit renvoyer `[]` (aucune erreur de parsing). Le statut de la
VMRule doit être `operational`.

### Injecter une alerte de test

L'API Alertmanager v2 permet de tester la chaîne de notification sans attendre
une vraie panne. La route par défaut envoie vers le récepteur `admins`
(Discord + email) ; les alertes `Watchdog`, `InfoInhibitor`, `KubeSchedulerDown`,
`KubeControllerManagerDown` et `KubeProxyDown` sont volontairement filtrées.

```bash
kubectl -n monitoring-system port-forward \
  svc/vmalertmanager-vm-stack-victoria-metrics-k8s-stack 9093:9093 &

END=$(date -u -d '+5 minutes' +%Y-%m-%dT%H:%M:%SZ)
curl -sS -X POST http://127.0.0.1:9093/api/v2/alerts \
  -H 'Content-Type: application/json' \
  -d "[{\"labels\":{\"alertname\":\"TestNotification\",\"severity\":\"warning\",\"instance\":\"manual-test\"},\"annotations\":{\"summary\":\"Test manuel des notifications\"},\"endsAt\":\"$END\"}]"

curl -s http://127.0.0.1:9093/api/v2/alerts \
  | jq '.[] | {alertname: .labels.alertname, status: .status.state}'
```

Attendre au moins `group_wait` (voir la configuration Alertmanager) puis vérifier
la réception du message dans le canal Discord et dans la boîte email configurés.
L'alerte est ensuite résolue automatiquement à `endsAt` ; pour la clôturer tout
de suite, réinjecter la même alerte avec un `endsAt` passé.

Si `amtool` est disponible, l'équivalent est :

```bash
amtool --alertmanager.url=http://127.0.0.1:9093 \
  alert add alertname=TestNotification severity=warning
```

Consigner le résultat dans le journal ci-dessous.

## Journal des tests

Consigner chaque test (date, environnement, volume/snapshot, résultat) :

| Date | Type | Cible | Résultat | Opérateur |
|---|---|---|---|---|
| 2026-12-19 | Longhorn | `backup-d277f81faaf74965` (Grafana) → `restore-test-grafana-20261219` | OK : volume restauré, `grafana.db` présent (324,7 Mo), ressources de test supprimées, production intacte | OpenCode |
| 2026-12-19 | Notifications | `TestNotification` (Discord + email) | OK : routée vers `admins`, compteurs Discord/email 29→30, 0 échec, alerte résolue | OpenCode |
| 2026-12-19 | etcd | 3 snapshots locaux + 3 copies NFS | OK : `etcdutl snapshot status` valide, SHA-256 identiques local/copie | OpenCode |
| 2026-12-19 | etcd | Restauration complète | Non exécutée : procédure et checklist de fenêtre jetable documentées | OpenCode |
| 2026-12-25 | Alertmanager HA | 2 réplicas + 2 PVC + gossip + PDB | OK : pods `Running 2/2` sur `k3s-master-0` et `k3s-master-1`, 2 PVC `Bound`, gossip `ready` avec 2 peers, PDB `minAvailable: 1`, vmalert configuré avec 2 notifiers | OpenCode |
| 2026-12-25 | Notifications | `TestNotification` (Discord + email) | OK : compteurs Discord/email incrémentés sur le réplica ayant traité l'alerte, 0 échec, alerte résolue | OpenCode |
| | Secrets | `authelia-oidc` (namespace de test) | | |
| | Secrets | `sops-age` | | |
| | Secrets | Déchiffrement archive avec clé escrow | | |
| | Secrets | Chiffrement au repos (Secret canary) | | |
| | etcd | Restauration avec la clé `encryption-config.json` | | |

### Détail des vérifications du 2026-12-19

Contrôle d'intégrité etcd (`etcdutl snapshot status`, etcd 3.7.0) : chaque
snapshot local et sa copie NFS sur `/mnt/backups/etcd/<master>/` sont lisibles
et strictement identiques (même SHA-256).

| Master | Snapshot | SHA-256 | Révision | Clés | Taille |
|---|---|---|---|---|---|
| `k3s-master-0` | `etcd-snapshot-k3s-master-0-1797649201` | `751a82712dc554e6c48a2887af0f8ff5088a41b1bc786af07aa8ca25aa1ec7cd` | 1701570 | 1688 | 42 MB |
| `k3s-master-1` | `etcd-snapshot-k3s-master-1-1797649202` | `df1454eb59ce1336ddf257f3bc87cb25daa0790470ed8eb2cc1b4351194d544b` | 1701601 | 1698 | 42 MB |
| `k3s-master-2` | `etcd-snapshot-k3s-master-2-1797649201` | `f0a9f12902519b494a6f4f26f3e6adc5eafb9395efe9846f6aff78fa06bada6a` | 1701585 | 1694 | 42 MB |

Restauration Longhorn : le dernier backup Grafana du 2026-12-19 a été restauré
dans un volume neuf monté par un PVC et un pod temporaires ; `grafana.db` et
les répertoires de données étaient présents, sans attachement ni modification
du PVC de production. Le pod, le PVC, le PV, le namespace de test et le volume
restauré ont été supprimés ; le backup et le volume Grafana d'origine sont
conservés.

Notifications : une seule alerte `TestNotification` a été injectée dans
Alertmanager puis résolue. La route l'a envoyée au receiver `admins` ; les
métriques `alertmanager_notifications_total` Discord et email sont passées de
29 à 30 avec `alertmanager_notifications_failed_total` à 0.

Aucune copie hors site payante n'a été créée ou testée : seule la copie NFS
secondaire existante sur `pve` a été contrôlée.
