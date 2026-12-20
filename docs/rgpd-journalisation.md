# RGPD et journalisation

Ce document décrit la chaîne de journalisation du SMB-111 et les mesures de
protection des données prévues par le dépôt. Il est destiné à fournir le
paragraphe dédié attendu par l'exigence EXG TEC 03 (journalisation des accès et
conformité RGPD : base légale, minimisation, chiffrement au repos). Les valeurs
citées sont celles du dépôt au commit `f985d0c`.

> **Reprise dans le rapport PDF.** Le paragraphe de synthèse ci-dessous et les
> tableaux de cet document devront être repris dans le rapport PDF (exigence
> EXG TEC 03 : « un paragraphe dédié dans le rapport »). Ce fichier Markdown
> est la source technique détaillée ; le rapport en présente la synthèse.

## 1. Synthèse pour le rapport PDF

Le SMB-111 collecte les journaux des pods du cluster via Alloy, qui lit les
fichiers `/var/log/pods` de chaque nœud et les envoie à Loki. Les journaux
d'accès HTTP de Traefik sont émis en JSON sur la sortie standard, puis collectés
par la même chaîne. Les journaux sont conservés 7 jours dans Loki
(`retention_period: 168h`) avec compaction et suppression activées. La base
légale proposée pour les journaux de connexion et de sécurité est l'intérêt
légitime (article 6.1.f du RGPD), à valider par le responsable de traitement ;
les données sont minimisées (pas de corps de requête ni d'en-tête HTTP
journalisé par configuration, journaux limités à une semaine) et ne servent ni
au profilage ni à la prospection. Les Secrets Kubernetes sont chiffrés au repos
dans etcd par K3s (`secrets-encryption: true`, AES-CBC), et les secrets de
configuration du dépôt sont chiffrés avec SOPS et age. L'accès aux interfaces
d'administration et aux journaux passe par Authelia en ForwardAuth, avec un
rôle Grafana par défaut en lecture seule (Viewer). Les limites assumées sont
l'absence de registre RGPD formalisé dans le dépôt, une rétention unique de
7 jours sans anonymisation, la présence des journaux dans les sauvegardes
Longhorn et l'absence de chiffrement des volumes persistants par la
configuration du dépôt.

## 2. Chaîne de journalisation : Traefik, Alloy et Loki

**Faits vérifiables :**

- **Traefik** (`flux/infrastructure/controllers/traefik/helmrelease.yml`) est
  déployé en deux réplicas avec `--accesslog=true` et
  `--accesslog.format=json`. Le journal d'accès est écrit sur la sortie
  standard des pods. Aucune option `accesslog.fields` n'est définie : seuls les
  champs par défaut de Traefik sont émis (adresse IP source, horodatage,
  méthode, chemin, code de statut, durée), sans configuration d'en-têtes HTTP.
- **Alloy** (`flux/infrastructure/controllers/monitoring/alloy-helmrelease.yml`,
  chart `alloy` 1.16.0) tourne en DaemonSet sur tous les nœuds, y compris les
  control-plane (tolération dédiée), avec `/var/log` monté. Il découvre les pods
  du nœud courant via l'API Kubernetes, construit le chemin
  `/var/log/pods/*<uid>/<conteneur>/*.log`, lit les fichiers, applique
  `stage.cri` pour analyser le format CRI, puis pousse vers
  `http://loki.monitoring-system.svc.cluster.local:3100/loki/api/v1/push`.
  Aucun filtre de namespace ni aucune règle de suppression ou d'anonymisation
  n'est configuré : les journaux de tous les pods du nœud sont collectés
  (Quinzo, Traefik, Authelia, lldap, monitoring, etc.).
- **Loki** (`flux/infrastructure/controllers/monitoring/loki-helmrelease.yml`,
  chart `loki` 18.17.1) est en mode monolithique, un réplica, stockage
  `filesystem` sur un PVC Longhorn de 10 Gi, `auth_enabled: false`, sans
  Ingress. La rétention est fixée à `retention_period: 168h` (7 jours) avec
  `compactor.retention_enabled: true` et
  `delete_request_store: filesystem`. Le commentaire du manifeste indique que
  cette durée est « à ajuster selon l'espace disque ».
- **Grafana** (`flux/infrastructure/controllers/monitoring/helmrelease.yml`,
  `grafana-loki-datasource.yml`) expose Loki comme source de données en accès
  proxy vers le service interne, non éditable (`editable: false`).
- **Métriques** : VictoriaMetrics (`vmsingle`) conserve les métriques 7 jours
  (`retentionPeriod: '7d'`), comme les journaux ; ce n'est pas un journal.

**Conséquence pratique.** Les journaux ne sortent pas du cluster : Loki n'a pas
d'Ingress et la NetworkPolicy de `monitoring-system` n'autorise Traefik que sur
les ports de Grafana, vmui, vmalert et Alertmanager, pas sur le port 3100 de
Loki. Seuls les pods du namespace `monitoring-system` (Grafana, Alloy, autres
pods internes) peuvent joindre Loki.

## 3. Base légale proposée

Le SI traite des données rattachées à des comptes membres (annuaire lldap,
authentification Authelia) et des journaux techniques de connexion (adresses IP,
requêtes HTTP, événements d'authentification). Aucun traitement de prospection,
de publicité ou de profilage n'apparaît dans le dépôt.

**Proposition argumentée, à valider par le responsable de traitement :**

- pour les journaux de connexion et de sécurité, la base envisageable est
  l'**intérêt légitime** (article 6.1.f du RGPD) : assurer la sécurité et la
  disponibilité du SI, détecter les accès abusifs et diagnostiquer les
  incidents ;
- pour la gestion des comptes et des droits d'accès (annuaire, rôles), le
  traitement est nécessaire à l'accès au SI et à sa sécurité ; la qualification
  exacte (intérêt légitime ou exécution d'un contrat/ mesure précontractuelle
  selon le cadre du projet) doit être arrêtée par le responsable de traitement ;
- les principes de limitation des finalités, de minimisation (article 5.1.b et
  c) et de limitation de la conservation (article 5.1.e) encadrent la rétention
  de 7 jours ; l'article 32 impose des mesures de sécurité appropriées, dont le
  chiffrement des secrets et la restriction des accès.

Cette qualification est une **hypothèse de travail** : le dépôt ne contient ni
registre des traitements, ni analyse d'impact, ni mention d'un délégué à la
protection des données.

## 4. Minimisation des données

| Catégorie | Contenu collecté ou stocké | Localisation | Remarques de minimisation |
|---|---|---|---|
| Journaux d'accès HTTP | IP source, horodatage, méthode, chemin, code, durée | Stdout Traefik → Alloy → Loki | Pas de corps de requête ni d'en-tête configuré ; les chaînes de requête présentes dans l'URL ne sont pas filtrées |
| Journaux applicatifs et d'authentification | Événements des pods (dont Authelia, lldap, Quinzo) | Stdout des pods → Alloy → Loki | Aucun filtrage par namespace ni rédaction ; les événements d'authentification peuvent contenir identifiant et IP |
| Données de jeu | Pseudo, avatar, score, état de partie, sessions | Redis (Valkey), volume Longhorn 1 Gi | Pas d'e-mail ni d'identité civile demandés par l'application ; sessions administratives stockées sous forme d'empreinte et expirées (12 h selon le document d'architecture historique) |
| Comptes et groupes | Identifiants et appartenance aux groupes `admin` / `user` | lldap, PVC Longhorn | Limités aux comptes nécessaires au SI ; groupe `user` sans droit Kubernetes |
| Secrets | Mots de passe, clés, jetons | Secrets Kubernetes chiffrés dans etcd ; fichiers SOPS | Non journalisés ; voir section 5 |

**Limites de minimisation.** La collecte Alloy est globale (tous les pods de
chaque nœud) et la rétention est unique : il n'existe pas de politique par
source, pas de pseudonymisation des adresses IP et pas de purge sélective. Les
journaux de Traefik en JSON contiennent par construction l'IP du client et
l'URL demandée ; si une URL contenait un identifiant ou un jeton, il serait
journalisé. Aucun contrôle de ce type n'est en place dans le dépôt.

## 5. Rétention et chiffrement au repos

### 5.1 Rétention

- **Loki** : 7 jours (`retention_period: 168h`), suppression par le compactor.
- **Sauvegardes Longhorn** : le RecurringJob `daily-backup`
  (`flux/infrastructure/configs/longhorn/backup-cronjob.yml`) sauvegarde
  quotidiennement à 02:00 les volumes du groupe `default`, dont le PVC de Loki
  et celui de VictoriaMetrics, avec `retain: 14`. Les journaux peuvent donc
  subsister dans les sauvegardes au-delà des 7 jours de Loki (jusqu'à
  14 backups quotidiens, et snapshots ZFS `tank/backups@auto-*` prévus avec
  une rétention de 30 sur `pve`, voir `docs/sauvegardes-restauration.md`).
- **Journaux locaux des nœuds** : la rotation des fichiers `/var/log/pods`
  n'est pas paramétrée dans le dépôt ; elle relève des réglages par défaut du
  kubelet (hypothèse non vérifiée par ce dépôt).
- **Sessions d'administration** : expiration 12 h selon le document
  d'architecture historique ; le code correspondant n'est pas dans l'arbre
  courant.
- **Sauvegardes etcd** : 14 snapshots locaux et 30 jours d'export hors site
  (`docs/sauvegardes-restauration.md`) ; ils contiennent les Secrets chiffrés.

### 5.2 Chiffrement des Secrets au repos

- **Secrets Kubernetes (etcd)** : K3s est configuré avec
  `secrets-encryption: true` (`ansible/roles/k3s_server/defaults/main.yml`,
  `templates/k3s-config.yaml.j2`), chiffrement AES-CBC documenté dans
  `docs/sauvegardes-restauration.md`. La clé
  (`/var/lib/rancher/k3s/server/cred/encryption-config.json`) est conservée
  hors ligne avec le jeton etcd, jamais dans le partage de sauvegarde ni dans
  Git ; sans elle, un snapshot etcd ne permet pas de relire les Secrets. La
  documentation prévoit rotation et sauvegarde de la clé.
- **Secrets du dépôt Git** : `.sops.yaml` définit le chiffrement SOPS avec deux
  destinataires age par règle (clé primaire et clé de secours escrow conservée
  hors ligne) pour `ansible/group_vars/secrets.enc.yml`,
  `terraform/secrets.enc.tfvars.json` et les fichiers `flux/**/*.enc.yml`
  (restreints aux clés `data`/`stringData`). La CI déchiffre sans afficher les
  valeurs et gitleaks bloque les secrets en clair.
- **Secrets générés au runtime** : `authelia-oidc` et `sops-age` ne sont pas
  versionnés ; le rôle `secrets_backup` produit chaque nuit à 03:45 une archive
  chiffrée avec la clé age escrow, déposée sur l'export NFS dédié et purgée
  après 90 jours.
- **Limite importante** : aucune configuration de chiffrement des volumes
  persistants au repos n'est présente dans `terraform/` ni dans le chart
  Longhorn. Les volumes Longhorn (base SQLite d'Authelia, AOF Redis, journaux
  Loki, données VictoriaMetrics) ne sont donc pas chiffrés par le dépôt :
  leur protection dépend du support sous-jacent des hôtes Proxmox, qui n'est
  pas documenté ici. Le chiffrement TLS de Traefik protège les flux externes,
  pas les données stockées.

## 6. Accès d'administration aux journaux et aux interfaces

- **Authentification web** : Authelia (backend LDAP lldap) protège les Ingress
  par ForwardAuth. Les règles `access_control` du HelmRelease Authelia
  imposent `group:admin` pour `lldap`, `longhorn`, `vmui`, `vmalert` et
  `alertmanager` ; `grafana` est accessible en `one_factor` aux comptes
  authentifiés, avec un rôle `Viewer` par défaut
  (`GF_USERS_AUTO_ASSIGN_ORG_ROLE: "Viewer"`), et les comptes listés dans
  `grafana-admins` sont promus `Admin` par le CronJob `grafana-role-sync`.
- **Grafana** : formulaire de connexion local désactivé
  (`GF_AUTH_DISABLE_LOGIN_FORM: "true"`), authentification par en-têtes
  transmis par Traefik après validation Authelia. La source de données Loki est
  en lecture seule et non éditable.
- **Kubernetes** : l'API est protégée par OIDC (Authelia) ; le groupe `admin`
  donne le rôle `platform-admin` et deux comptes nominatifs de secours portent
  `cluster-admin` (`docs/securite-reseau.md`).
- **Limites d'accès** : Authelia fonctionne en `one_factor` dans le dépôt
  (aucune configuration TOTP/WebAuthn) ; Loki n'a pas d'authentification propre
  (`auth_enabled: false`) et repose sur l'isolation réseau ; aucun journal
  d'audit dédié des consultations de journaux dans Grafana n'est configuré.

## 7. Limites actuelles et actions à porter au rapport

1. Base légale, registre des traitements et information des personnes à
   formaliser par le responsable de traitement ; le dépôt ne contient aucun
   document RGPD.
2. Rétention unique de 7 jours pour tous les journaux ; absence de
   pseudonymisation et de filtrage (notamment des URL et des événements
   d'authentification).
3. Les sauvegardes Longhorn (`retain: 14`) et les snapshots ZFS (`rétention
   30`) peuvent conserver des journaux au-delà de la rétention Loki : la durée
   réelle de conservation doit être présentée comme supérieure à 7 jours tant
   que les volumes de logs ne sont pas exclus de la sauvegarde ou traités
   séparément.
4. Volumes persistants non chiffrés par la configuration du dépôt ; seul le
   stockage des Secrets dans etcd et les secrets Git sont chiffrés au repos.
5. Absence de seconde authentification sur Authelia et absence d'audit des
   consultations de journaux.
6. La rotation locale des logs de conteneurs sur les nœuds n'est pas configurée
   dans le dépôt.
