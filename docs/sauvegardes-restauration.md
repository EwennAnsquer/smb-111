# Sauvegardes et restauration

Ce document décrit la politique de sauvegarde du cluster, l'export hors site
des snapshots etcd et les procédures de test de restauration. Une sauvegarde
non testée n'est pas une sauvegarde : le test trimestriel est obligatoire.

## Politique

| Donnée | Mécanisme | Fréquence | Rétention | Emplacement |
|---|---|---|---|---|
| Volumes Longhorn (lldap, Authelia, Grafana, VictoriaMetrics, Alertmanager, Loki, Redis Quinzo) | RecurringJob `daily-backup` (groupe `default`) | Tous les jours à 02:00 | 14 backups par volume (~2 semaines) | Cible S3 `s3://smb-111@us-east-1/` (MinIO), secret `minio-backup-secret` |
| etcd | `etcd-snapshot-schedule-cron` de K3s | Tous les jours à 03:00 | 14 snapshots par master | `/var/backups/k3s-etcd` sur chaque master |
| Snapshots etcd hors site | `rclone` via `etcd-offsite-export.timer` (rôle Ansible `etcd_offsite`) | Tous les jours à 03:30 | 30 jours (`rclone delete --min-age`) | Bucket MinIO `smb-111-etcd`, préfixe `etcd/<master>/` |
| Secrets générés (`authelia-oidc`, `sops-age`) | `secrets-backup.timer` (rôle Ansible `secrets_backup`) : archive chiffrée age escrow | Tous les jours à 03:45 | 90 jours | Bucket MinIO `smb-111-secrets`, préfixe `k8s/` |
| Clé age de secours (escrow) | Copie manuelle scellée, hors ligne | À chaque rotation | — | Coffre séparé, deux lieux physiques |

Le RecurringJob `daily-backup` appartient au groupe `default` : Longhorn
l'applique automatiquement à tout volume qui n'a pas de `recurringJobSelector`
explicite. C'est le cas de tous les PVC applicatifs (StorageClass `longhorn`).

La rétention `retain: 14` ne concerne que les backups créés par ce job. Les
backups sont incrémentaux : chaque occurrence n'envoie que les blocs modifiés
depuis le backup précédent. La durée de vie côté MinIO (versioning, lifecycle,
réplication) doit être alignée sur cette politique.

Les snapshots etcd restent sur le disque racine des VM (30 Go, pas de disque
dédié) : ils protègent d'une erreur de manipulation ou d'un reset du datastore,
pas de la perte d'un nœud. **L'export hors site est la seule protection réelle.**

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
- `EtcdSnapshotTooOld` : le snapshot etcd local le plus récent a plus de 26 h.
- `EtcdOffsiteExportFailed` : le dernier export rclone hors site a échoué.
- `EtcdOffsiteExportTooOld` : aucun export hors site réussi depuis plus de 26 h.
- `EtcdOffsiteMetricsMissing` : les métriques d'export ne sont plus scrapées.

## Export hors site des snapshots etcd

L'export est automatisé sur chaque master par le rôle Ansible `etcd_offsite` :
le timer systemd `etcd-offsite-export.timer` s'exécute à 03:30, 30 minutes après
le snapshot K3s de 03:00. Le script `etcd-offsite-export` :

1. sélectionne le snapshot le plus récent terminé dans `/var/backups/k3s-etcd` ;
2. vérifie son intégrité avec `etcdutl snapshot status` ;
3. le copie vers `s3://smb-111-etcd/etcd/<master>/` avec `rclone copy` ;
4. purge les objets de plus de 30 jours avec `rclone delete --min-age 30d`.

Les snapshots K3s ne sont pas compressés (`etcd-snapshot-compress` désactivé) :
ce sont des fichiers BoltDB **sans extension**, pas des archives zip. Le filtre
`rclone` porte donc sur `etcd-snapshot-*`, jamais sur `*.zip`.

### Prérequis (hors dépôt)

- bucket MinIO dédié `smb-111-etcd` et utilisateur dédié, avec accès
  lecture/écriture/suppression limité à ce bucket ;
- identifiants ajoutés dans `ansible/group_vars/secrets.enc.yml` avec
  `sops ansible/group_vars/secrets.enc.yml` : `minio_etcd_access_key` et
  `minio_etcd_secret_key`. Ils ne sont jamais commités en clair ; le fichier
  généré reste en `0600 root:root` sur les masters (`/etc/rclone/rclone.conf`).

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

# Contenu du bucket et objets expirés
sudo rclone --config /etc/rclone/rclone.conf lsf minio:smb-111-etcd/etcd/$(hostname -s)/ | tail
sudo rclone --config /etc/rclone/rclone.conf lsf minio:smb-111-etcd/etcd/$(hostname -s)/ --min-age 30d
```

En cas de perte d'un master, récupérer le snapshot depuis MinIO puis le placer
dans `/var/backups/k3s-etcd` avant la restauration :

```bash
sudo rclone --config /etc/rclone/rclone.conf copyto \
  minio:smb-111-etcd/etcd/<master>/<snapshot> \
  /var/backups/k3s-etcd/<snapshot>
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
| `minio-backup-secret` | `longhorn-system` | Identifiants MinIO des backups Longhorn | Oui côté MinIO, mais requis pour relire les backups | Fichier SOPS dans Git |
| `minio_etcd_access_key` / `minio_etcd_secret_key` | hors cluster | Identifiants MinIO de l'export etcd | Oui côté MinIO | Fichier SOPS dans Git |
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
   `s3://smb-111-secrets/k8s/` avec `rclone` ;
5. purge les archives de plus de 90 jours.

La clé privée escrow n'est jamais présente sur le cluster : la sauvegarde est
donc inutilisable sans le coffre hors ligne, et une compromission du bucket ne
suffit pas à lire les secrets.

Prérequis (hors dépôt) :

- bucket MinIO `smb-111-secrets` **indépendant du cluster** (MinIO externe,
  NAS ou coffre opérateur). Un bucket hébergé dans le cluster ne protégerait
  pas d'une perte totale de celui-ci ;
- utilisateur MinIO dédié, limité à ce bucket, avec lecture/écriture/
  suppression ;
- identifiants `minio_secrets_access_key` et `minio_secrets_secret_key` dans
  `ansible/group_vars/secrets.enc.yml` (via
  `sops ansible/group_vars/secrets.enc.yml`) ;
- `sops_escrow_recipient` dans `ansible/group_vars/all.yml`, identique au
  second destinataire de `.sops.yaml`.

Contrôles :

```bash
sudo DRY_RUN=1 /usr/local/sbin/secrets-backup
sudo systemctl start secrets-backup.service
sudo journalctl -u secrets-backup.service -n 50 --no-pager
sudo systemctl list-timers secrets-backup.timer
sudo rclone --config /etc/rclone/rclone-secrets.conf lsf minio-secrets:smb-111-secrets/k8s/ | tail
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

sudo rclone --config /etc/rclone/rclone-secrets.conf copy \
  minio-secrets:smb-111-secrets/k8s/ "$work/" \
  --include 'secrets-<timestamp>.tar.gz.age*'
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

### Rotation des identifiants MinIO

Rotation de `minio-backup-secret` (backups Longhorn) :

1. créer une nouvelle clé d'accès MinIO, limitée au bucket `smb-111`, sans
   révoquer l'ancienne ;
2. éditer le fichier chiffré **sans valeur en argument** :
   ```bash
   sops flux/infrastructure/controllers/longhorn/backup-secret.enc.yml
   ```
   remplacer `AWS_ACCESS_KEY_ID` et `AWS_SECRET_ACCESS_KEY`, enregistrer ;
3. commiter, puis réconcilier et vérifier :
   ```bash
   flux reconcile kustomization infra-controllers --with-source
   kubectl -n longhorn-system get backupTarget default -o yaml
   kubectl -n longhorn-system get backups.longhorn.io
   ```
4. déclencher un backup manuel et vérifier qu'il passe `Completed` ;
5. seulement ensuite, désactiver l'ancienne clé dans MinIO.

Restauration de `minio-backup-secret` (par exemple sur un cluster neuf avant
la réconciliation Flux) :

```bash
sops -d flux/infrastructure/controllers/longhorn/backup-secret.enc.yml \
  | kubectl -n longhorn-system apply -f -
kubectl -n longhorn-system get backupTarget default
```

Rotation de `minio_etcd_access_key` / `minio_etcd_secret_key` :

```bash
sops ansible/group_vars/secrets.enc.yml   # remplacer les deux valeurs
ansible-playbook -i ansible/inventory.ini ansible/playbook.yml --tags etcd_offsite
sudo DRY_RUN=1 /usr/local/sbin/etcd-offsite-export   # sur un master
```

Rotation de `minio_secrets_access_key` / `minio_secrets_secret_key` :

```bash
sops ansible/group_vars/secrets.enc.yml   # remplacer les deux valeurs
ansible-playbook -i ansible/inventory.ini ansible/playbook.yml --tags secrets_backup
sudo systemctl start secrets-backup.service
sudo journalctl -u secrets-backup.service -n 50 --no-pager
```

Ne jamais utiliser `sops set '["..."]' "valeur"` : la valeur apparaîtrait dans
l'historique du shell et les arguments du processus. Utiliser `sops edit` ou
`age` avec stdin.

La rotation de la clé age est décrite dans le README (section « Rotation de la
clé age »).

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
- si le chiffrement des secrets est activé (`secrets-encryption: true`),
  sauvegarder aussi `/var/lib/rancher/k3s/server/cred/encryption-config.json` et
  `/var/lib/rancher/k3s/server/cred/encryption-state.json`. Vérifier avec
  `sudo k3s secrets-encrypt status` ;
- sur le cluster actuel, le chiffrement des secrets n'est pas activé : le
  contrôle doit néanmoins être refait après tout changement de configuration.

### Restauration complète (cluster jetable)

1. Récupérer le snapshot depuis MinIO et vérifier son intégrité :

```bash
sudo rclone --config /etc/rclone/rclone.conf copyto \
  minio:smb-111-etcd/etcd/<master>/<snapshot> \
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
sudo k3s secrets-encrypt status   # si le chiffrement est activé
```

Consigner le test dans le journal ci-dessous.

## Journal des tests

Consigner chaque test (date, environnement, volume/snapshot, résultat) :

| Date | Type | Cible | Résultat | Opérateur |
|---|---|---|---|---|
| | Longhorn | | | |
| | etcd | | | |
| | Secrets | `authelia-oidc` (namespace de test) | | |
| | Secrets | `sops-age` | | |
| | Secrets | Déchiffrement archive avec clé escrow | | |
