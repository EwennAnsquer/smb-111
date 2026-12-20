# Audit de l'API Kubernetes (SMB-111 / TEC03)

Ce document décrit l'activation du journal d'audit de `kube-apiserver` sur les
masters K3s, sa collecte par Alloy vers Loki et les vérifications associées.
Il complète `docs/rgpd-journalisation.md` (lien à ajouter dans ce document et
dans `README.md`, non modifiés dans ce lot pour éviter les conflits de fusion).

## Principe

K3s est configuré via `/etc/rancher/k3s/config.yaml` (template Ansible
`ansible/roles/k3s_server/templates/k3s-config.yaml.j2`) pour passer à
`kube-apiserver` :

- `audit-policy-file=/etc/rancher/k3s/audit-policy.yaml` ;
- `audit-log-path=/var/log/k3s-audit/audit.log` ;
- `audit-log-maxage=30`, `audit-log-maxbackup=10`, `audit-log-maxsize=100`.

Le journal est écrit sur le disque de chaque master, sous `/var/log`, déjà monté
dans le conteneur Alloy (`mounts.varlog: true`). Le pod Alloy de chaque nœud lit
uniquement ses propres fichiers ; les workers n'ayant pas ce fichier, le glob
Alloy ne produit aucune cible sur eux.

La politique est déposée par le rôle `ansible/roles/k3s_server`
(`files/audit-policy.yaml`) avec les permissions `root:root` / `0600`. Le
répertoire `/var/log/k3s-audit` est créé en `root:root` / `0700`. Alloy tourne
en root dans le chart actuel et lit `/var/log` en lecture seule ; si Alloy est
durci en non-root, il faudra ajuster le groupe/les permissions du répertoire
ou monter uniquement le fichier.

Un changement de `config.yaml` **ou** de la politique d'audit déclenche un
redémarrage de `k3s` dans le rôle. Le play des masters est en `serial: 1` : les
masters redémarrent un par un.

## Politique d'audit

La politique est volontairement minimisée (`ansible/roles/k3s_server/files/audit-policy.yaml`) :

- **niveau par défaut `Metadata`** : utilisateur, groupe, verbe, ressource,
  namespace, statut, horodatage, sans corps de requête ;
- **`RequestResponse` ciblé** pour les écritures d'administration sensibles :
  - RBAC (`roles`, `rolebindings`, `clusterroles`, `clusterrolebindings`) ;
  - admission (`admissionregistration.k8s.io`), CRD, demandes de certificat
    (`certificatesigningrequests` et sous-ressources) ;
  - objets cluster-scoped (`nodes`, `namespaces`, `persistentvolumes`,
    `serviceaccounts`) et stockage (`storageclasses`, `csidrivers`) ;
  - workloads (`deployments`, `daemonsets`, `statefulsets`, `jobs`, `cronjobs`) ;
  - accès interactifs et proxys (`pods/exec`, `pods/attach`,
    `pods/portforward`, `pods/proxy`, `services/proxy`) ;
- **Secrets et jetons `serviceaccounts/token` maintenus en `Metadata`** : leur
  contenu n'est jamais journalisé, même en écriture ;
- **bruit exclu (`None`)** : `events` (`""` et `events.k8s.io`), `leases`
  (`coordination.k8s.io`) et sondes non-ressources (`/healthz*`, `/livez*`,
  `/readyz*`, `/metrics`, `/version`) ;
- `omitStages: [RequestReceived]` pour n'enregistrer qu'une ligne par requête.

## Collecte Alloy

Dans `flux/infrastructure/controllers/monitoring/alloy-helmrelease.yml`, un flux
River dédié lit `/var/log/k3s-audit/audit*.log` (fichier courant et fichiers
rotés par `kube-apiserver`) :

- `local.file_match "k3s_audit"` construit la cible avec les labels
  `job="k3s-audit"` et `node="<nom du nœud>"` (`HOSTNAME` est injecté par le
  chart Alloy depuis `spec.nodeName`) ;
- `loki.source.file "k3s_audit"` envoie directement vers `loki.write.default`,
  sans `stage.cri` (le journal est du JSON, pas du format CRI) et sans toucher
  au flux `/var/log/pods` des logs applicatifs ;
- sur un worker, le répertoire n'existe pas : `local.file_match` ne renvoie
  aucune cible et ne génère pas d'erreur.

Les lignes restent brutes (JSON Kubernetes) ; les labels Loki sont limités à
`job` et `node` pour éviter une explosion de cardinalité. L'analyse des champs
(`user.username`, `verb`, `objectRef`, `responseStatus`) se fait à la requête
dans Grafana/Loki.

## Rétention et limites

- **Rotation locale kube-apiserver** : 100 Mo par fichier, 10 fichiers de
  sauvegarde, purge au-delà de 30 jours (plafond indicatif ~1,1 Go par master).
  Les valeurs sont configurables dans `ansible/roles/k3s_server/defaults/main.yml`.
- **Loki** : la rétention globale actuelle est de **7 jours**
  (`retention_period: 168h` dans `loki-helmrelease.yml`), soit la limite réelle
  de consultation centralisée. Augmenter la rétention Loki (ou ajouter une
  rétention par flux) est un changement séparé à valider selon l'espace disque
  du PVC Longhorn ; les fichiers locaux des masters conservent au mieux 30 jours.
- **Pas de sauvegarde hors site** des journaux locaux d'audit dans ce lot : la
  collecte centralisée dans Loki est la seule copie agrégée.

## Vérifications en lecture seule

Depuis un poste disposant du kubeconfig administrateur :

```bash
# Configuration et processus des masters (exemple sur un master)
sudo grep -n "audit-" /etc/rancher/k3s/config.yaml
sudo ls -lh /var/log/k3s-audit/
ps -ef | grep '[k]ube-apiserver' | tr ' ' '\n' | grep '^--audit'

# Dernières entrées d'audit, résumées sans afficher les corps de requête
sudo tail -n 5 /var/log/k3s-audit/audit.log \
  | jq -r '[.stageTimestamp, .user.username, .verb, .objectRef.resource, .objectRef.namespace, .responseStatus.code] | @tsv'

# État du DaemonSet Alloy et de ses journaux
kubectl --kubeconfig ~/.kube/config-k3s -n monitoring-system get ds alloy
kubectl --kubeconfig ~/.kube/config-k3s -n monitoring-system get pods \
  -l app.kubernetes.io/name=alloy -o wide
kubectl --kubeconfig ~/.kube/config-k3s -n monitoring-system logs ds/alloy --tail=50

# Rétention Loki et HelmRelease
kubectl --kubeconfig ~/.kube/config-k3s -n monitoring-system get helmrelease alloy loki
flux get helmrelease -n monitoring-system alloy
```

Dans Grafana (datasource Loki), vérifier la présence des deux labels et
l'absence de doublon avec les logs de pods :

```logql
{job="k3s-audit"}
{job="k3s-audit", node="k3s-master-0"}
```

Une action de lecture anodine (`kubectl --kubeconfig ~/.kube/config-k3s get nodes`)
doit générer un événement `Metadata` visible avec `job="k3s-audit"`. Les
`events`, `leases` et sondes de santé ne doivent pas apparaître. Pour contrôler
une action d'administration réelle, préférer une opération légitime dans un
namespace de test plutôt qu'une écriture sur un objet de production.

## Application en fenêtre maîtrisée

Prérequis : pas d'incident Longhorn (`volumes` sains), quorum etcd et trois
masters `Ready`, sauvegarde etcd récente. Ne jamais redémarrer deux masters
simultanément.

1. Relire le diff et vérifier le rendu à blanc (aucune modification) :

   ```bash
   cd ansible
   ansible-playbook -i inventory.ini playbook.yml --tags k3s_server \
     --limit masters --check --diff
   ```

2. Appliquer en fenêtre de maintenance. Le play est en `serial: 1` et ne
   redémarre `k3s` que sur les masters où `config.yaml` ou la politique a changé :

   ```bash
   ansible-playbook -i inventory.ini playbook.yml --tags k3s_server \
     --limit masters --diff
   ```

3. Après chaque master, attendre `Ready` et vérifier les pods système avant de
   passer au suivant :

   ```bash
   kubectl --kubeconfig ~/.kube/config-k3s get nodes -o wide
   kubectl --kubeconfig ~/.kube/config-k3s -n kube-system get pods
   ```

4. Laisser Flux appliquer la modification Alloy (fusion sur `main`), puis
   vérifier la collecte Loki avec les requêtes ci-dessus. Comparer le nombre de
   flux de logs de pods avant/après pour confirmer l'absence de duplication.

## Retour arrière

Le dépôt (Ansible + Flux) reste la source de vérité ; ne pas éditer
`/etc/rancher/k3s/config.yaml` à la main sur les nœuds.

1. Revertir le commit (ou retirer les cinq arguments `audit-*` du template et
   la tâche de dépôt de la politique), puis relancer le même playbook
   `--tags k3s_server --limit masters --diff` : le changement de template
   redéclenche le redémarrage sérialisé des masters.
2. Pour arrêter uniquement la collecte, revertir la partie Alloy et laisser Flux
   réconcilier ; les logs locaux restent alors sur disque sans être ingérés.
3. Après confirmation que plus aucune écriture d'audit n'est attendue et que
   les journaux ont été conservés si nécessaire, supprimer
   `/var/log/k3s-audit` sur les masters. Ne supprimer la politique
   `/etc/rancher/k3s/audit-policy.yaml` qu'après retrait des arguments.
4. Vérifier enfin `kubectl get nodes`, les pods système et l'état de Longhorn.
