# Projet SMB-111 — Déploiement d'un Cluster K3s sur Proxmox VE

Ce projet provisionne automatiquement des machines virtuelles sur **plusieurs hôtes Proxmox VE indépendants** avec **Terraform**, puis configure un cluster **K3s** et **FluxCD** via **Ansible**. Flux déploie ensuite toute la stack d'infrastructure (ingress, certificats, SSO, stockage, monitoring) en GitOps.

Les secrets de configuration (variables Terraform, secrets Ansible et Kubernetes) sont chiffrés avec **SOPS** et **age**, ce qui permet de les stocker en toute sécurité dans le dépôt Git. Les secrets générés au runtime (`authelia-oidc`, `sops-age`) ne sont pas versionnés : ils sont sauvegardés chiffrés sur le partage NFS `tank-backups` hébergé par l'hôte Proxmox `pve` (voir `docs/sauvegardes-restauration.md`).

---

## 🧱 CE QUI EST DÉPLOYÉ

| Composant | Rôle | Namespace |
|---|---|---|
| **Traefik** | Ingress controller | `traefik-system` |
| **cert-manager** + **webhook OVH** | Certificats Let's Encrypt (DNS-01 via OVH) | `cert-manager-system` |
| **Authelia** | SSO / portail d'authentification (ForwardAuth, OIDC) | `authelia-system` |
| **lldap** | Annuaire LDAP utilisé par Authelia | `lldap-system` |
| **Longhorn** | Stockage persistant distribué (StorageClass `longhorn`) | `longhorn-system` |
| **Tailscale operator** | Accès au cluster via Tailscale | `tailscale-system` |
| **VictoriaMetrics k8s stack** | Métriques, Grafana, vmalert, Alertmanager | `monitoring-system` |
| **Loki** + **Alloy** | Stockage et collecte des logs | `monitoring-system` |

Les services sont exposés sous `*.smb-111.azby.fr` (ex. `longhorn.smb-111.azby.fr`, `auth.smb-111.azby.fr`) et protégés par Authelia.

Le code source de l'application Quinzo est versionné dans [`apps/quinzo`](apps/quinzo) et sert à construire l'image `azby/smb-111:1.0.1`, épinglée par digest dans le `HelmRelease`. Son déploiement est décrit dans [`flux/apps/quinzo/chart/README.md`](flux/apps/quinzo/chart/README.md).

### Documentation technique et conformité

- **Choix de l'applicatif** : [docs/note-choix-applicatif.md](docs/note-choix-applicatif.md) — vérification des sept conditions du §1.1 pour Quinzo, options de conception, compromis et limites.
- **Évolutions du SI** : [docs/evolutions-si.md](docs/evolutions-si.md) — hybride, multicloud, edge computing et IaC, appuyés sur des sources externes datées.
- **RGPD et journalisation** : [docs/rgpd-journalisation.md](docs/rgpd-journalisation.md) — chaîne Traefik/Alloy/Loki, base légale, minimisation, rétention de 7 jours, chiffrement des Secrets et limites actuelles.
- **Analyse Green IT** : [docs/green-it.md](docs/green-it.md) — PUE estimé, consommation annuelle, coût électrique, comparaison OVHcloud et limites de mesure.
- **Audit de l'API Kubernetes** : [docs/audit-api-k3s.md](docs/audit-api-k3s.md) — politique minimisée, collecte Alloy vers Loki, rétention, application en fenêtre maîtrisée et retour arrière.
- **Schémas du SI** : [docs/schemas/README.md](docs/schemas/README.md) — schémas logique et réseau Mermaid, légendes de notation et rendu des exports.

### Ordre de réconciliation Flux

Les `Kustomization` Flux s'enchaînent par dépendances :

```
infra-controllers  →  infra-configs  →  apps
(HelmReleases)        (ClusterIssuer…)   (Ingress, applications)
```

Si `infra-controllers` échoue, les deux suivantes restent en attente (`dependency ... is not ready`).

### Sécurité réseau et Pod Security Admission

Les namespaces portent des labels PSA (`baseline` pour les applications,
`privileged` pour les composants système) et les flux inter-namespaces sont
restreints par des NetworkPolicies. La matrice des flux, les exceptions
(monitoring, Longhorn, Traefik, Tailscale) et les commandes de vérification sont
décrites dans [docs/securite-reseau.md](docs/securite-reseau.md).

### Dépendance DNS interne

Le cluster utilise le DNS interne (`192.168.1.105`) comme résolveur pour :

- `acme-v02.api.letsencrypt.org` et `api.ovh.com` : émission des certificats
  par cert-manager (ACME / API OVH) ;
- les images et charts tirés depuis Internet par Kubernetes, Flux et Helm.

Les sauvegardes n'utilisent plus MinIO ni de nom DNS dédié : Longhorn, l'export
etcd et la sauvegarde des secrets écrivent directement sur des exports NFS
dédiés de `192.168.1.240` (`/tank/backups/longhorn`, `/tank/backups/etcd`,
`/tank/backups/secrets`), limités aux seuls nœuds nécessaires dans le pool ZFS
`tank/backups` de `pve`. Le CoreDNS embarqué k3s est désactivé au profit d'un
déploiement hautement disponible (2 réplicas sur des nœuds distincts,
anti-affinité et PDB), avec le Corefile et les upstreams k3s conservés. Lors
d'un premier déploiement, Ansible applique ce manifeste avant le bootstrap Flux
(qui a besoin de résoudre `github.com` pour cloner le dépôt) ; Flux en assure
ensuite la réconciliation. Aucun `coredns-custom` n'est déployé.

Une panne DNS provoque des `ImagePullBackOff`, des volumes Longhorn `degraded`
et l'échec des certificats. Détails et vérifications :
[docs/securite-reseau.md](docs/securite-reseau.md).

---

## 🛠️ OUTILS ET PRÉREQUIS

Avant de commencer, assurez-vous d'avoir installé les outils suivants sur votre machine d'administration (`devops`) :

- **[Proxmox VE](https://www.proxmox.com/en/proxmox-virtual-environment/overview)** : Hyperviseur cible (accès réseau et compte administrateur requis).
- **[Terraform](https://www.terraform.io/)** (>= 1.10, CI sur `1.17.2`) : Pour le provisioning des VMs (state local dans `terraform/terraform.tfstate`).
- **[Ansible](https://www.ansible.com/)** (validé avec `ansible-core` 2.21) : Pour le déploiement et l'automatisation du cluster.
- **Collections Ansible** : `community.general` (ufw) et `community.sops` (déchiffrement des variables), versions épinglées dans `ansible/requirements.yml` (`13.5.1` et `2.5.1`) et installées par `deploy.sh` (accès réseau requis si elles sont absentes). Installation manuelle : `ansible-galaxy collection install -r ansible/requirements.yml`.
- **[jq](https://jqlang.github.io/jq/)** : Vérification du plan Terraform avant application.
- **`nc`** (`netcat-openbsd`) : Tests de connectivité réseau utilisés dans [docs/securite-reseau.md](docs/securite-reseau.md).
- **[K3s](https://k3s.io/)** : Distribution Kubernetes légère, version épinglée `v1.37.2+k3s1` dans `ansible/group_vars/all.yml`.
- **[kubectl](https://kubernetes.io/docs/tasks/tools/)** : CLI officielle de Kubernetes, alignée sur la version du cluster (écart maximal d'une mineure ; CI : `v1.37.2`).
- **[k9s](https://k9scli.io/)** : Interface TUI pour gérer le cluster.
- **[FluxCD](https://fluxcd.io/)** (CLI `flux`, version `2.10.1` via `flux_version`) : Outil de déploiement continu GitOps.
- **[SOPS](https://github.com/getsops/sops)** : Outil de chiffrement de fichiers de configuration (YAML, JSON).
- **[age](https://github.com/FiloSottile/age)** : Outil de chiffrement à clé publique utilisé par SOPS.
- **[pre-commit](https://pre-commit.com/)** et **[gitleaks](https://github.com/gitleaks/gitleaks)** : Contrôle des secrets avant chaque commit (voir étape 4).
- **[kubelogin](https://github.com/int128/kubelogin)** (plugin `kubectl oidc-login`) : Uniquement pour l'accès au cluster avec authentification OIDC (voir étape 7).
- Un compte **[GitHub](https://github.com/)** avec un token d'accès personnel (PAT) pour FluxCD.
- Un nom de domaine géré chez **[OVH](https://www.ovh.com/)** pour la génération automatique de certificats SSL Let's Encrypt (DNS-01).

- **State Terraform** : aucun backend distant n'est requis. Le state est conservé localement dans `terraform/terraform.tfstate` (ignoré par Git, permissions `0600`) et sauvegardé avant toute opération sensible ; voir [State Terraform local](#state-terraform-local).

**Prérequis sur les nœuds** (normalement gérés par le playbook Ansible) : `open-iscsi` (service `iscsid` actif) et `nfs-common`, nécessaires à Longhorn.

---

## 🔑 ÉTAPE 1 : Configuration de la clé age pour SOPS

Les secrets du projet sont chiffrés avec une clé **age**. Pour pouvoir déployer l'infrastructure, vous devez disposer de la clé privée correspondante sur votre machine.

1. Créez le dossier de configuration SOPS s'il n'existe pas :
   ```bash
   mkdir -p ~/.config/sops/age
   ```
2. Placez votre clé privée `age` dans le fichier `keys.txt` :
   ```bash
   nano ~/.config/sops/age/keys.txt
   ```
3. Vérifiez les permissions du fichier :
   ```bash
   chmod 600 ~/.config/sops/age/keys.txt
   ```

> ⚠️ La clé privée ne doit **jamais** être stockée dans le dépôt. `.gitignore` bloque `*.agekey` et `age.agekey`, mais ces règles ne protègent pas d'un `git add -f`.

Un **second destinataire age** (escrow) est déclaré dans `.sops.yaml` pour
permettre le déchiffrement de secours. Sa clé privée est conservée hors ligne
dans un coffre séparé (deux copies scellées) et n'est jamais présente sur le
cluster, dans GitHub ni dans la CI. Seule sa clé publique figure dans
`.sops.yaml` et dans `sops_escrow_recipient` (`ansible/group_vars/all.yml`).
La procédure de sauvegarde et de restauration est décrite dans
`docs/sauvegardes-restauration.md`.

---

## 🔑 ÉTAPE 2 : Configuration des clés SSH sur Proxmox

Pour que Terraform et Ansible puissent configurer les VMs via Cloud-Init et SSH, une clé SSH publique doit être présente sur **chacun des trois hôtes Proxmox VE indépendants** (`dell`, `asus`, `pve`).

### 1. Vérifier ou créer votre clé SSH sur la machine `devops`
```bash
ls -la ~/.ssh/smb-111.pub
```
Si vous n'en avez pas, générez une nouvelle paire de clés :
```bash
ssh-keygen -t ed25519 -f ~/.ssh/smb-111 -C "admin-smb111"
```

### 2. Ajouter la clé sur l'environnement Proxmox
- Copiez le contenu de votre clé publique (`cat ~/.ssh/smb-111.pub`).
- Sur l'interface Proxmox VE, rendez-vous dans **Datacenter** -> **Users** -> sélectionnez votre utilisateur -> **Edit** -> collez votre clé dans le champ **SSH Public Key**.

### 3. Variables SSH utilisées par Terraform

Terraform n'embarque aucun secret SSH : les deux variables ci-dessous sont des chemins locaux, surchargeables dans `terraform/terraform.tfvars.json` ou via `TF_VAR_*`.

| Variable | Défaut | Usage |
|---|---|---|
| `ssh_private_key_path` | `~/.ssh/smb-111` | Clé privée du provider Proxmox (`ssh.private_key`) et chemin `ansible_ssh_private_key_file` écrit dans `ansible/inventory.ini`. |
| `ssh_public_key_path` | `~/.ssh/smb-111.pub` | Clé publique injectée par cloud-init dans le compte `debian` des VMs. |

La clé publique doit correspondre à la clé privée et être autorisée sur chaque hôte Proxmox. Les exemples ci-dessus utilisent les chemins par défaut (`~/.ssh/smb-111` et `~/.ssh/smb-111.pub`) ; si vous utilisez une autre paire, renseignez `ssh_private_key_path` et `ssh_public_key_path` dans `terraform/terraform.tfvars.json` ou via `TF_VAR_*`.

---

## 🎟️ ÉTAPE 3 : Token API Proxmox

Chaque hôte Proxmox indépendant possède son propre token API et son propre endpoint. Les hôtes configurés dans `terraform/terraform.tfvars.json` sont :

| Clé logique | Nœud Proxmox | Endpoint |
|---|---|---|
| `dell` | `dell-optiplex-3000-micro` | `https://192.168.1.200:8006` |
| `asus` | `asus-x540la` | `https://192.168.1.150:8006` |
| `pve` | `pve` | `https://192.168.1.240:8006` |

Les certificats Proxmox étant auto-signés, `insecure = true` est activé pour ces endpoints directs. Si vous mettez en place des noms DNS et des certificats de confiance, repassez `insecure` à `false`.

Sur **chaque** hôte :

1. Connectez-vous à l'interface Web Proxmox.
2. Allez dans **Datacenter** -> **Permissions** -> **API Tokens**.
3. Cliquez sur **Add** :
   - Sélectionnez votre utilisateur.
   - Entrez un **Token ID** (ex: `smb-111`).
   - **Décochez impérativement** la case **"Privilege Separation"**.
4. Les tokens sont stockés chiffrés dans `terraform/secrets.enc.tfvars.json` sous forme de map `proxmox_api_tokens`, avec les mêmes clés logiques que `proxmox_hosts` (`dell`, `asus`, `pve`), au format `user@realm!tokenid=secret`.

---

## ⚙️ ÉTAPE 4 : Gestion des Secrets avec SOPS

Les secrets de configuration sont versionnés directement dans le dépôt sous forme chiffrée. **Aucun fichier de modèle `.example` n'est nécessaire.**

Les secrets générés par le cluster (`authelia-oidc`, `sops-age`) ne peuvent pas être versionnés : ils sont exportés chaque nuit par le rôle `secrets_backup`, chiffrés avec la clé age de secours et copiés sur l'export NFS dédié `tank-backups/secrets` de `pve` (monté sur `/mnt/backups/secrets`, archives dans `k8s/`). Leur restauration est décrite dans `docs/sauvegardes-restauration.md`.

### Fichiers de secrets du projet :
- **Terraform :** `terraform/secrets.enc.tfvars.json` (Contient les tokens API Proxmox par hôte et les accès).
- **Ansible :** `ansible/group_vars/secrets.enc.yml` (Contient le token GitHub pour FluxCD).
- **Kubernetes / Flux :** Les secrets Kubernetes (identifiants OVH pour cert-manager, secrets Authelia, etc.) sont chiffrés avec SOPS dans le répertoire `flux/` et déchiffrés par Flux au moment de l'application.

Si vous devez modifier un fichier de secrets chiffré, utilisez SOPS :
```bash
sops terraform/secrets.enc.tfvars.json
sops ansible/group_vars/secrets.enc.yml
```

### Contrôle des secrets avant commit

Les fichiers en clair (`.yml`, `.tfvars.json`, `inventory.ini`, clés `age`) sont ignorés par `.gitignore`, mais cette protection reste contournable. Un hook **gitleaks** bloque les commits contenant un secret détectable :

```bash
pipx install pre-commit      # ou : pip install --user pre-commit
pre-commit install
pre-commit run --all-files
```

Le hook officiel compile gitleaks à la première exécution (Go requis). À défaut, installer le binaire gitleaks et remplacer l'id `gitleaks` par `gitleaks-system` dans `.pre-commit-config.yaml`.

Contrôle manuel (gitleaks installé séparément, voir les releases GitHub) :

```bash
gitleaks detect --no-git --source . --config .gitleaks.toml   # arborescence courante
gitleaks detect --source . --config .gitleaks.toml            # historique Git
```

Les fichiers `*.enc.*` sont exclus dans `.gitleaks.toml` (contenu SOPS en base64). Ne jamais utiliser `git commit --no-verify` pour contourner le hook.

> ⚠️ Un ancien secret Longhorn (basic auth), supprimé depuis, subsiste dans l'historique Git (commit `139722f`). Il est explicitement allowlisté dans `.gitleaks.toml` car l'historique n'est pas réécrit ici. Régénérer ce basic auth s'il est encore utilisé et envisager une réécriture d'historique (`git filter-repo`) dans une tâche dédiée.

### Intégration continue

Le workflow `.github/workflows/ci.yml` s'exécute sur chaque pull request et sur `main` :

- `terraform fmt -check -recursive`, `terraform validate` (`init -backend=false`) et `tflint` ;
- `kubectl kustomize` sur les quatre racines Flux (`clusters/prod`, `infrastructure/controllers`, `infrastructure/configs`, `apps`) ;
- `kubeconform` sur les manifestes rendus, avec les schémas Kubernetes et des CRD Flux/Traefik/Longhorn/VictoriaMetrics ;
- `kube-linter` sur ces mêmes manifestes (RBAC, NetworkPolicy, CronJob, sécurité des pods) ;
- `helm lint` et `helm template` de chaque chart/HelmRelease ;
- `yamllint`, `ansible-lint`, `ansible-playbook --syntax-check`, `shellcheck` et `actionlint` ;
- déchiffrement `sops -d` de chaque fichier `.enc.*`, sans afficher les valeurs ;
- `gitleaks`.

La CI garantit ainsi le formatage et la validité Terraform, les bonnes pratiques TFLint, la conformité des manifestes Kubernetes/Flux à leurs schémas, le respect des contrôles kube-linter, la cohérence des charts Helm avec leurs values, la qualité des playbooks Ansible, des scripts shell et du workflow GitHub Actions, ainsi que l'absence de secrets en clair. Les métadonnées `sops` sont retirées du rendu avant `kubeconform` : aucun secret n'est déchiffré pour ce contrôle.

Le contrôle SOPS utilise le secret GitHub `SOPS_AGE_KEY`, qui contient la clé privée age. Il se crée une seule fois :

```bash
gh secret set SOPS_AGE_KEY < ~/.config/sops/age/keys.txt
```

Les PR issues de forks ne reçoivent pas ce secret. Sur une PR sans `SOPS_AGE_KEY`, le déchiffrement est ignoré avec un avertissement ; `gitleaks` continue de s'exécuter. Sur `main`, le secret reste obligatoire et son absence fait échouer le job.

### Mises à jour automatisées (Renovate)

`renovate.json` configure Renovate pour les charts Helm des `HelmRelease`, les images Kubernetes (`lldap`, `python`, `busybox`), les GitHub Actions, Terraform et les collections Ansible. L'application Renovate doit être activée sur le dépôt.

Renovate **ouvre des PR mais ne merge jamais** (`automerge` et `platformAutomerge` désactivés) : chaque changement est relu puis mergé manuellement. Les composants critiques demandent en plus une approbation explicite dans le Dependency Dashboard avant l'ouverture de la PR :

| Composant | Packages | Politique |
|---|---|---|
| Stockage | `longhorn` | approbation + 7 jours de stabilisation |
| Control plane | `k3s-io/k3s`, `fluxcd/flux2` | approbation + 7 jours, mise à jour manuelle |
| Ingress | `traefik` | approbation + 3 jours |
| Certificats | `cert-manager`, `cert-manager-webhook-ovh` | approbation + 3 jours |
| Monitoring | `victoria-metrics-k8s-stack`, `victoria-metrics-operator`, `alloy`, `loki` | approbation + 3 jours |

Les mises à jour mineures des autres composants sont regroupées dans « mises à jour mineures (non critiques) » ; les majeures restent soumises à approbation. Les alertes de vulnérabilité (`vulnerabilityAlerts`) restent actives et ignorent l'approbation et le délai de stabilisation : un correctif de sécurité n'attend pas. `gotk-components.yaml` reste géré manuellement et n'est pas proposé par Renovate.

#### Images épinglées par digest

Les images d'infrastructure des manifestes Flux sont épinglées par digest d'index (`tag@sha256:…`) : un tag republié ne peut donc pas changer le contenu réellement déployé. Le tag reste présent pour la lisibilité, et Renovate met à jour le tag **et** le digest ensemble (le manager `kubernetes` couvre `/flux/**`). CoreDNS (`flux/infrastructure/controllers/kube/coredns.yml`, image `rancher/mirrored-coredns-coredns`) suit la même règle et est couvert par ce manager.

Le Redis intégré du chart Quinzo (`flux/apps/quinzo/chart/values.yaml`) suit la même règle via `redis.image.digest`, renseigné dans `flux/apps/quinzo/helmrelease.yml` : le template rend `repository:tag@sha256:…`. Renovate ne sait pas associer un digest séparé du tag dans un HelmRelease (les managers `helm-values` et `flux` n'extraient que `repository`/`tag`) : la dépendance `valkey/valkey` est donc désactivée dans `renovate.json` et se met à jour manuellement, tag et digest dans le même commit.

Pour retrouver le digest d'une image (index multi-arch, donc valable amd64 et arm64) :

```bash
docker buildx imagetools inspect lldap/lldap:v0.6.3 | grep '^Digest'
# ou : skopeo inspect --format '{{.Digest}}' docker://lldap/lldap:v0.6.3
```

Lors d'une mise à jour manuelle, remplacer **le tag et le digest dans le même commit**. Un digest qui ne correspond pas au tag fait échouer le tirage (`ImagePullBackOff`) : contrôler le rendu (`helm template`, `kubectl kustomize`) avant de merger.

kube-vip suit la même règle hors Flux : son image est épinglée par digest d'index dans `ansible/roles/kube_vip/defaults/main.yml` (`kube_vip_version` + `kube_vip_digest`). Le rôle Ansible dépose le manifeste dans `/var/lib/rancher/k3s/server/manifests/kube-vip.yaml`, que k3s réconcilie comme `Addon` `kube-system/kube-vip` ; kube-vip n'est donc pas fourni par le binaire k3s et sa version n'est pas liée à `k3s_version`. Ne jamais modifier ce manifeste à la main sur un nœud (`Ansible` est la source de vérité) et ne pas compter sur Renovate pour cette image : la mise à jour se fait manuellement dans le rôle, tag et digest ensemble, puis par application du rôle. Une modification du manifeste déclenche un rolling update du DaemonSet : avant de l'appliquer, vérifier que les 3 pods kube-vip sont prêts et qu'un leader existe, et ne jamais redémarrer les pods simultanément (plan de continuité de l'API). La procédure d'application sur un cluster existant est décrite dans [`docs/operations-ansible.md`](docs/operations-ansible.md).

La CLI Flux n'est plus installée par `curl | bash` : le rôle `flux_bootstrap` télécharge `flux_<version>_linux_<arch>.tar.gz`, vérifie son SHA-256 contre le fichier `flux_<version>_checksums.txt` publié par la release, puis installe le binaire. Échouer sur une empreinte absente ou incorrecte est volontaire. Seul `flux_version` (`ansible/group_vars/all.yml`) est à mettre à jour.

#### Ordre de mise à jour

Mettre à jour **un composant à la fois**, dans cet ordre :

1. **DNS / CoreDNS** (résolveurs et Corefile k3s) ;
2. **stockage** : Longhorn ;
3. **ingress** : Traefik, puis certificats (cert-manager) ;
4. **monitoring** : VictoriaMetrics, Alloy, Loki ;
5. **apps** : Quinzo, LLDAP, etc.

Avant chaque mise à jour : lire les release notes et les breaking changes, vérifier la compatibilité avec Kubernetes 1.37 et les CRDs, et pour Longhorn vérifier que tous les volumes sont `healthy` et qu'un snapshot récent existe. Ne jamais enchaîner deux composants critiques dans la même fenêtre.

Procédure :

1. approuver la mise à jour dans le Dependency Dashboard (composants critiques) ;
2. relire la PR et vérifier la CI (Terraform, manifestes, Helm, lint, `sops`, `gitleaks`) ;
3. merger, puis forcer la réconciliation :
   ```bash
   flux reconcile kustomization infra-controllers --with-source
   flux reconcile kustomization infra-configs --with-source
   flux reconcile kustomization apps --with-source
   ```
4. contrôler le `HelmRelease` concerné (`kubectl -n <namespace> get helmrelease <nom>`) ainsi que les volumes Longhorn, et revenir en arrière si l'état passe `degraded`.

### Rotation de la clé age

Deux opérations distinctes sont souvent confondues :

- **ajouter ou retirer un destinataire** : `sops updatekeys` modifie seulement
  la liste des clés qui protègent la clé de données ; les valeurs ne sont pas
  réchiffrées ;
- **rotation réelle** : `sops rotate` génère une nouvelle clé de données et
  réchiffre toutes les valeurs. C'est l'opération à utiliser après une perte
  ou une compromission.

À réaliser sur une machine disposant de l'ancienne clé. La clé privée ne doit
jamais être commitée ni affichée.

1. Générer la nouvelle clé primaire et noter sa clé publique :
   ```bash
   age-keygen -o ~/.config/sops/age/keys.new.txt
   chmod 600 ~/.config/sops/age/keys.new.txt
   age-keygen -y ~/.config/sops/age/keys.new.txt
   ```
2. Ajouter cette clé publique aux trois règles `age:` de `.sops.yaml`, **en
   conservant** la clé primaire actuelle et la clé escrow. Les règles couvrent
   `ansible/`, `terraform/secrets.enc.tfvars.json` et `flux/**/*.enc.*`.
3. Autoriser la nouvelle clé à déchiffrer les fichiers (avec l'ancienne clé
   toujours disponible) :
   ```bash
   for f in $(find . -path ./.git -prune -o -name '*.enc.*' -print); do
     sops --config .sops.yaml updatekeys --yes "$f" </dev/null || exit 1
   done
   ```
4. Effectuer la rotation réelle des clés de données avec la nouvelle clé :
   ```bash
   export SOPS_AGE_KEY_FILE=~/.config/sops/age/keys.new.txt
   for f in $(find . -path ./.git -prune -o -name '*.enc.*' -print); do
     sops --config .sops.yaml rotate --in-place "$f" </dev/null || exit 1
   done
   ```
5. Retirer l'ancienne clé publique de `.sops.yaml`, puis resynchroniser les
   destinataires :
   ```bash
   for f in $(find . -path ./.git -prune -o -name '*.enc.*' -print); do
     sops --config .sops.yaml updatekeys --yes "$f" </dev/null || exit 1
   done
   ```
6. Vérifier le déchiffrement avec la nouvelle clé seule, et avec la clé escrow
   seule :
   ```bash
   for f in $(find . -path ./.git -prune -o -name '*.enc.*' -print); do
     SOPS_AGE_KEY_FILE=~/.config/sops/age/keys.new.txt sops -d "$f" >/dev/null || exit 1
     SOPS_AGE_KEY_FILE=/media/coffre/age-escrow.txt sops -d "$f" >/dev/null || exit 1
   done
   ```
7. Remplacer l'ancienne clé locale :
   ```bash
   mv ~/.config/sops/age/keys.new.txt ~/.config/sops/age/keys.txt
   ```
8. Mettre à jour le secret `sops-age` consommé par Flux, sans exposer la clé
   en argument :
   ```bash
   kubectl -n flux-system create secret generic sops-age \
     --from-file=age.agekey="$HOME/.config/sops/age/keys.txt" \
     --dry-run=client -o yaml | kubectl apply -f -
   kubectl -n flux-system rollout restart deployment/source-controller
   flux reconcile source git flux-system
   ```
9. Mettre à jour le secret GitHub utilisé par la CI :
   ```bash
   gh secret set SOPS_AGE_KEY < ~/.config/sops/age/keys.txt
   ```
10. Vérifier la réconciliation Flux, puis supprimer les sauvegardes de
    l'ancienne clé.

> ⚠️ La rotation ne réécrit pas l'historique Git : les anciens chiffrés restent
> déchiffrables avec l'ancienne clé. En cas de compromission réelle, envisager
> une réécriture d'historique (`git filter-repo`) dans une tâche dédiée.

Si la clé primaire est perdue, utiliser la clé escrow pour déchiffrer, générer
une nouvelle clé primaire, puis reprendre la procédure ci-dessus. Ne jamais
supprimer la clé escrow après une rotation : elle reste le destinataire de
secours.

Les sauvegardes n'utilisent plus d'identifiants MinIO/S3 : Longhorn monte
l'export NFS dédié `tank-backups/longhorn` sans secret, et les rôles Ansible
écrivent sur les montages dédiés `/mnt/backups/etcd` et `/mnt/backups/secrets`.
Seules la clé age primaire et la clé escrow doivent être conservées et tournées
selon les procédures ci-dessus et dans `docs/sauvegardes-restauration.md`.

### Visibilité du dépôt et rotation des jetons

Le dépôt doit rester **privé** (GitHub → Settings → General → Danger Zone → Change visibility). Visibilité constatée lors de l'audit : **publique**, à corriger. Vérification :

```bash
gh repo view EwennAnsquer/smb-111 --json visibility
```

Les jetons Proxmox et GitHub ont circulé en clair sur disque : les régénérer après assainissement du poste (Proxmox → Datacenter → Permissions → API Tokens, GitHub → Settings → Developer settings → Personal access tokens).

---

## 🚀 ÉTAPE 5 : Déploiement

Le script `deploy.sh` vérifie que l'arbre Git est propre et synchronisé avec GitHub, déchiffre temporairement les secrets dans des fichiers supprimés à la fin de l'exécution, provisionne les VMs Proxmox via Terraform, vérifie les collections Ansible, attend la disponibilité du SSH, puis déploie K3s et FluxCD via Ansible. Enfin, il attend que les kustomizations Flux soient réconciliées et que tous les certificats cert-manager soient `Ready` (émission DNS-01 OVH comprise) avant de rendre la main.

Flux déploie depuis GitHub : si l'arbre Git contient des modifications non poussées, le script s'arrête. Commitez et poussez vos changements, ou relancez avec `--allow-dirty` en sachant que ces changements locaux ne seront **pas** appliqués par Flux.

`flux/clusters/prod/kustomization.yml` est statique : il liste les manifestes du dossier de synchronisation et remplace le `kustomization.yaml` généré par Flux. Après le bootstrap, `deploy.sh` aplatit les `gotk-*` de `flux-system/` vers la racine puis supprime ce sous-dossier, sans toucher à la kustomization statique. Tout nouveau manifeste ajouté dans `flux/clusters/prod` doit être référencé dans ce fichier, sinon le `prune` de la Kustomization `flux-system` le supprimerait.

### State Terraform local

Le backend S3/MinIO a été abandonné (MinIO n'est plus disponible). Le state
Terraform est stocké localement dans `terraform/terraform.tfstate`, ignoré par
Git (`.gitignore` racine, motif `*.tfstate*`) et initialisé par `deploy.sh` via
`terraform init -input=false` ; il est ensuite créé ou mis à jour par
`terraform plan` et `terraform apply`.

Le state peut contenir des valeurs sensibles même lorsque les secrets sont
fournis par `secrets.enc.tfvars.json` : le conserver sur un poste de confiance,
avec des permissions `0600`, et **jamais dans Git**. Appliquer également `0600`
à `terraform/terraform.tfstate.backup` et à `terraform/terraform.tfvars.json`
(ce dernier est versionné, mais Git ne conserve pas les permissions locales).
Avant toute opération sensible (mise à jour, rebuild, changement de provider),
en conserver une copie hors dépôt :

```bash
cd terraform
install -d -m 0700 "/root/backups/smb-111-terraform-state-$(date +%F)"
install -m 0600 terraform.tfstate terraform.tfstate.backup \
  "/root/backups/smb-111-terraform-state-$(date +%F)/"
terraform state list
```

Vérifier les permissions locales avec :

```bash
stat -c '%a %n' terraform.tfstate terraform.tfstate.backup terraform.tfvars.json
```

Les applications utilisent `-lock-timeout=5m` pour attendre un verrou concurrent.
`deploy.sh` refuse un plan qui supprime des ressources, sauf avec
`--allow-destructive-plan` (ou l'ancienne variable `ALLOW_DESTRUCTIVE_PLAN=1`).

> ⚠️ Un changement d'image Debian remplace le fichier téléchargé (et, selon l'état, les disques) : le fichier est recréé à partir de la nouvelle URL datée. Le garde-fou de `deploy.sh` bloque par défaut tout plan destructif ; ne le contournez qu'après sauvegarde et validation du rebuild.

### Durcissement Terraform

#### Protection contre la destruction

Les VMs sont protégées par `lifecycle { prevent_destroy = true }` dans `terraform/main.tf` (`proxmox_virtual_environment_vm.k3s_nodes` pour `dell`, `.k3s_nodes_asus` pour `asus` et `.k3s_nodes_pve` pour `pve`). Les disques étant des blocs `disk` imbriqués dans la VM, cette protection couvre aussi les disques : Terraform refuse tout plan qui détruirait ou remplacerait une VM. Elle ne protège pas d'une suppression manuelle dans Proxmox (`qm destroy`) ni d'une perte du state : conserver les sauvegardes hors dépôt du state local.

La destruction volontaire (fresh install, rebuild complet) passe exclusivement par `./destroy.sh`. Le script exige un dépôt propre et synchronisé, sauvegarde le state hors dépôt, affiche le plan de destruction, retire temporairement les blocs `prevent_destroy`, puis les restaure automatiquement et vérifie l'identique. Ne jamais modifier `main.tf` à la main pour contourner la protection.

```bash
# Interactif : taper DESTRUIRE après relecture du plan
./destroy.sh --confirm-destroy smb-111

# Non interactif (procédure tracée uniquement)
./destroy.sh --confirm-destroy smb-111 --assume-yes
```

#### Image Debian datée

L'URL de l'image pointe sur un répertoire daté (`trixie/20261116-2664`) et non sur `latest`. Pour mettre à jour l'image :

1. Choisir un répertoire daté sur <https://cloud.debian.org/images/cloud/trixie/>.
2. Récupérer le fichier `SHA512SUMS` de ce répertoire et y lire l'empreinte de `debian-13-genericcloud-amd64.qcow2`.
3. Modifier `url` et `checksum` ensemble dans `terraform/main.tf`.

Une URL `latest` change à chaque build Debian : le checksum épinglé devient faux et le téléchargement échoue volontairement.

#### Placement multi-Proxmox et stockage

Les trois Proxmox sont **indépendants** (pas de cluster Corosync). Chaque VM est placée sur un hôte via le champ `proxmox_host` de son entrée dans `masters` ou `workers` (`dell`, `asus` ou `pve`). Chaque hôte a son propre provider Terraform, son endpoint et son token API, et télécharge l'image cloud Debian dans son datastore `local` (les datastores `local` et `local-lvm` sont locaux à chaque nœud).

| Hôte logique | Nœud Proxmox | IP | RAM | VMs cibles |
|---|---|---|---|---|
| `dell` | `dell-optiplex-3000-micro` | `192.168.1.200` | 32 Go | `k3s-master-0` (5 Go), `k3s-worker-0` (4 Go) |
| `asus` | `asus-x540la` | `192.168.1.150` | 8 Go | `k3s-master-1` (4 Go) |
| `pve` | `pve` | `192.168.1.240` | 16 Go (13 Go visibles) | `k3s-master-2` (5 Go), `k3s-worker-1` (4 Go) |

- Tous les disques de VMs et de cloud-init sont sur `local-lvm` (stockage local rapide). L'ancien datastore NFS `nfs-smb-111` a été supprimé ; un bloc `check` dans `terraform/main.tf` avertit si un datastore NFS est réintroduit.
- L'hôte `asus` ne dispose que de 8 Go de RAM et héberge déjà les LXC `devops` (2 Go) et `technitiumdns` (0,5 Go) : le master y est donc limité à 4 Go. Surveiller la mémoire de cet hôte.
- Avant le premier plan/apply, vérifier l'espace libre du datastore `local` sur **chaque** hôte (`pvesm status`) : l'image cloud Debian (~330 Mo) y est téléchargée. `local-lvm` doit aussi avoir assez d'espace pour les disques de 30 Go.

### Stockage et dimensionnement

- Tous les disques de VMs sont sur `local-lvm` : Longhorn écrit ses réplicas dans `/var/lib/longhorn` sur des disques locaux rapides, sans dépendance au serveur NFS.
- Chaque VM dispose de 30 Go et de 4 à 5 Go de RAM pour toute la stack (Longhorn, monitoring VictoriaMetrics/Loki, Authelia…). Surveiller l'usage disque et mémoire et augmenter `size`/`ram` dans `terraform/terraform.tfvars.json` avant saturation.
- Le pool `local-lvm` de `dell` est actuellement bien rempli par les anciennes VMs ; la migration vers la topologie cible libère les disques des anciens masters avant de recréer les workers sur `local-lvm`.

#### Topologie déployée et rebuild

La topologie cible est celle du tableau ci-dessus : cinq VMs réparties sur les
trois hôtes, avec tous les disques sur `local-lvm`. L'ancienne topologie (toutes
les VMs sur `dell`, disques workers sur le NFS `asus`) a été détruite et le
state Terraform archivé hors dépôt. Pour un rebuild complet volontaire :

1. sauvegarder le state local hors dépôt et sauvegarder/vérifier les données à
   conserver si nécessaire (voir [docs/sauvegardes-restauration.md](docs/sauvegardes-restauration.md)) ;
2. détruire les VMs et archiver le state avec la procédure dédiée :

   ```bash
   ./destroy.sh --confirm-destroy smb-111
   ```

   Le script sauvegarde le state, affiche le plan de destruction et restaure
   automatiquement `prevent_destroy`. Si le state est perdu, supprimer les VMs
   avec `qm destroy <id> --purge 1 --destroy-unreferenced-disks 1` sur chaque
   hôte, puis repartir d'un state vide ;
3. lancer un déploiement neuf (`./deploy.sh --fresh-install --assume-yes`) :
   `deploy.sh` refuse ce mode tant qu'une VM reste dans le state Terraform.

Ne jamais retirer `prevent_destroy` à la main : la destruction volontaire est
tracée par `destroy.sh`.

### Déploiement standard
```bash
chmod +x deploy.sh
./deploy.sh
```

### Installation neuve du cluster (fresh install)

`--fresh-install` prépare un nouveau bootstrap Flux : Ansible réinstalle Flux, le bootstrap régénère `flux-system/gotk-*`, puis l'aplatissement remplace les copies racine par la version générée. Les `gotk-*` existants sont conservés pendant le bootstrap pour que la kustomization statique de `flux/clusters/prod` reste constructible. Une confirmation interactive est demandée ; `--assume-yes` la désactive (usage non interactif uniquement).

Ce mode **ne détruit pas le cluster** : il ne supprime ni les VMs, ni les volumes Longhorn, ni les données. Pour repartir réellement de zéro, sauvegardez le state local hors dépôt, détruisez les VMs et archivez l'ancien state avec `./destroy.sh` (voir « Protection contre la destruction » et « Topologie déployée et rebuild »), puis lancez le déploiement neuf :

```bash
# Après destruction des VMs et archivage de terraform.tfstate par destroy.sh
./deploy.sh --fresh-install --assume-yes
```

> ⚠️ **Attention** : `destroy.sh` supprime les VMs et donc les volumes Longhorn et les données qu'ils contiennent (Loki, Grafana, base SQLite d'Authelia…). À n'utiliser que si vous acceptez de tout perdre. Le script sauvegarde le state et restaure automatiquement `prevent_destroy` ; ne jamais éditer `main.tf` à la main.

Le script vérifie aussi que Flux n'est plus actif sur le cluster avant un bootstrap neuf ; sinon il s'arrête pour éviter d'écraser une installation en cours. L'ancienne variable `FRESH_CLUSTER=1` reste acceptée comme alias déprécié de `--fresh-install` / `FRESH_INSTALL=1`.

Pour limiter les pics de connexions réseau pendant la création (Livebox), l'option `--serial` (ou `SERIALIZE=1`) sérialise Terraform et Ansible :

```bash
./deploy.sh --serial
```

Options de `deploy.sh` (`./deploy.sh --help` affiche cette liste) :

| Option | Variable équivalente | Défaut | Effet |
|---|---|---|---|
| `--fresh-install` | `FRESH_INSTALL=1` | `0` | Force un nouveau bootstrap Flux ; les `gotk-*` sont rafraîchis à l'aplatissement (confirmation demandée). |
| `--assume-yes` | `ASSUME_YES=1` | `0` | Désactive la confirmation du mode fresh. |
| `--allow-dirty` | `ALLOW_DIRTY=1` | `0` | Autorise un arbre Git sale ; les changements locaux ne seront pas déployés par Flux. |
| `--allow-destructive-plan` | `ALLOW_DESTRUCTIVE_PLAN=1` | `0` | Autorise un plan Terraform qui supprime des ressources (VMs, disques). |
| `--serial` | `SERIALIZE=1` | `0` | Sérialise Terraform (`-parallelism=1`) et Ansible (un hôte à la fois). |
| `--ssh-wait-timeout <sec>` | `SSH_WAIT_TIMEOUT=<sec>` | `300` | Délai d'attente SSH en secondes, par hôte. |
| `--cert-wait-timeout <sec>` | `CERT_WAIT_TIMEOUT=<sec>` | `1200` | Attente maximale de la réconciliation Flux et de l'émission des certificats en fin de déploiement. |

Les variables d'environnement historiques restent acceptées comme alias rétrocompatibles pour les scripts existants ; les options CLI ont la priorité.

Options de `destroy.sh` (`./destroy.sh --help` affiche cette liste) :

| Option | Variable équivalente | Effet |
|---|---|---|
| `--confirm-destroy smb-111` | `CONFIRM_DESTROY=smb-111` | Confirmation explicite obligatoire. |
| `--assume-yes` | `ASSUME_YES=1` | Désactive la saisie interactive (`DESTRUIRE`). |

Les variables d'environnement `CONFIRM_DESTROY` et `ASSUME_YES` restent acceptées comme alias rétrocompatibles ; les options CLI ont la priorité.

### Sécurité des nœuds (Ansible)

Le playbook applique le durcissement **avant** l'installation de K3s, afin que le pare-feu soit actif dès le premier démarrage du cluster. L'accès reste limité au réseau local ; Tailscale passe par les pods de l'operator et n'ouvre aucun port sur les nœuds.

Flux entrants UFW :

- `22/tcp` : administration SSH depuis `hardening_admin_sources` (`192.168.1.0/24` par défaut) ;
- `80/443/tcp` : Ingress Traefik (klipper-lb) depuis le réseau local uniquement ;
- `6443/tcp` : API Kubernetes sur les masters depuis le réseau local ;
- trafic inter-nœuds : API 6443, kubelet 10250, etcd 2379/2380, VXLAN 8472/UDP, iSCSI Longhorn 3260, métriques ;
- CIDR pods/services K3s (`10.42.0.0/16`, `10.43.0.0/16`) ;
- NodePorts `30000-32767` désactivés par défaut (`hardening_nodeport_enabled`).

kube-vip est en mode ARP (`vip_arp=true`) : les annonces ARP ne sont pas filtrées par UFW et VRRP n'est pas utilisé. Les mises à jour utilisent `upgrade: safe` sans redémarrage automatique ; les correctifs de sécurité sont appliqués par `unattended-upgrades`, et les redémarrages requis (`/var/run/reboot-required` ou nouveau noyau) sont planifiés un nœud à la fois avec `maintenance.yml` (drain, reboot, uncordon), avec un contrôle avant et après la fenêtre.

Les clés d'hôte SSH sont relevées par `preflight.yml` (TOFU, `ssh-keyscan`) : les entrées obsolètes sont supprimées avant le scan (sauvegarde `known_hosts.old`), puis la vérification reste stricte (`host_key_checking = True`). La procédure de remplacement d'une VM avec la même IP est décrite dans [`docs/operations-ansible.md`](docs/operations-ansible.md). k9s et kubelogin sont épinglés par version et empreinte SHA-256 dans `ansible/roles/kubeconfig_local/defaults/main.yml`.

### Suivre le déploiement Flux

Une fois le script terminé, Flux déploie la stack en plusieurs minutes (Longhorn, Loki et la stack VictoriaMetrics sont les plus longs) :

```bash
flux get kustomizations
flux get helmreleases -A
```

Tout doit passer à `READY True`. Pour forcer une réconciliation après un `git push` :

```bash
flux reconcile source git flux-system
flux reconcile kustomization infra-controllers --with-source
```

---

## 🔍 ÉTAPE 6 : Connexion au Cluster et Lancement de K9s

### Vérifier le cluster
```bash
kubectl --kubeconfig ~/.kube/config-k3s get nodes -o wide
```

### Vérifier les certificats SSL Let's Encrypt (OVH)
```bash
kubectl get clusterissuer
kubectl get certificate -A
```

Un **unique certificat wildcard** est émis dans `traefik-system` pour couvrir tous les services (`azby.fr`, `*.azby.fr`, `*.smb-111.azby.fr`). Il est déclaré dans `flux/infrastructure/configs/cert-manager/certificate.yml` et servi par défaut par Traefik via le `TLSStore` de `traefik-system`. Les `Ingress` ne demandent plus de certificat individuel à cert-manager : ils activent TLS via l'annotation Traefik et utilisent ce wildcard.

```bash
kubectl get certificate -n traefik-system
kubectl get secret wildcard-azby-fr-tls -n traefik-system
```

`deploy.sh` attend que ce certificat (et tous les autres certificats cert-manager) soit `Ready` avant de terminer. En cas de vérification manuelle :

```bash
kubectl wait --for=condition=Ready certificate/wildcard-azby-fr \
  -n traefik-system --timeout=20m
```

Si un ancien Secret `wildcard-azby-fr-tls` existe dans le namespace `default`, le supprimer une seule fois : Flux ne nettoie pas les Secrets créés par cert-manager.
```bash
kubectl delete secret wildcard-azby-fr-tls -n default --ignore-not-found
```

Sur un cluster existant migré depuis les certificats par service, les anciens `Certificate` et Secrets `*-tls` (hors `wildcard-azby-fr-tls` et certificats internes de `cert-manager-system`) peuvent être supprimés une fois le wildcard vérifié.

### Lancer K9s
Pour administrer votre cluster avec k9s :
```bash
k9s --kubeconfig ~/.kube/config-k3s
```

---

## 🔐 ÉTAPE 7 : Accès au cluster avec authentification OIDC (optionnel)

Deux kubeconfig sont disponibles. Le choix se fait simplement avec la variable `KUBECONFIG` :

| Fichier | Usage |
|---|---|
| `~/.kube/config-k3s` | Accès **sans authentification** (certificat d'administration, comme à l'étape 6). |
| `~/.kube/config-k3s-oidc` | Accès **authentifié via Authelia** (OIDC), les utilisateurs viennent de lldap. |

### Activer l'authentification OIDC
```bash
export KUBECONFIG=~/.kube/config-k3s-oidc
kubectl get nodes
```
Au premier appel, `kubelogin` ouvre le navigateur sur le portail Authelia (`https://auth.smb-111.azby.fr`). Après connexion, le jeton est mis en cache dans `~/.kube/cache/oidc-login` et réutilisé jusqu'à son expiration.

Le client OIDC `kubernetes` est déclaré dans le HelmRelease d'Authelia : client public avec PKCE (`S256`), redirections vers `http://localhost:8000` et `http://localhost:18000`, scopes `openid profile email groups`. Ces ports locaux doivent donc être libres au moment de la connexion. Les groupes lldap sont transmis dans le jeton : les droits dans le cluster dépendent des `RBAC` (bindings sur ces groupes ou utilisateurs).

### Connexion depuis un poste distant : port forwarding sur le port 8000

`kubectl` tourne sur la machine `devops`, mais le navigateur est sur votre poste. Après l'authentification, Authelia redirige le navigateur vers `http://localhost:8000`, où `kubelogin` attend le retour. Sans redirection de port, `localhost:8000` pointe vers votre poste et non vers `devops`, et la connexion échoue.

Il faut donc ouvrir la session SSH avec un `LocalForward` sur le port 8000. Exemple de `~/.ssh/config` sur votre poste :

```
Host devops
    HostName 192.168.1.87
    User root
    IdentityFile ~/Desktop/ssh_keys/devops
    LocalForward 8000 127.0.0.1:8000
```

Ou ponctuellement, sans modifier la config :
```bash
ssh -L 8000:127.0.0.1:8000 root@192.168.1.87
```

Déroulé :
1. Connectez-vous en SSH à `devops` (le forwarding est actif tant que la session est ouverte).
2. Sur `devops`, lancez `export KUBECONFIG=~/.kube/config-k3s-oidc` puis `kubectl get nodes`.
3. Ouvrez dans le navigateur de votre poste l'URL de connexion affichée par `kubelogin` (si aucun navigateur ne peut s'ouvrir sur `devops`).
4. Authentifiez-vous sur Authelia : le retour sur `localhost:8000` traverse le tunnel jusqu'à `kubelogin`.

Notes :
- Le port 8000 doit être libre sur votre poste. S'il est déjà utilisé, le forwarding échoue (le port 18000, déclaré aussi dans Authelia, peut servir de secours avec un `LocalForward 18000` équivalent).
- Une seule session SSH à la fois peut détenir le forward sur le port 8000.
- Si le jeton est encore valide dans le cache, aucune connexion navigateur n'est nécessaire.

### Revenir à l'accès sans authentification
```bash
export KUBECONFIG=~/.kube/config-k3s
```

### Se déconnecter (supprimer le jeton OIDC)
```bash
./logout.sh
```
Le script supprime le cache `~/.kube/cache/oidc-login` ; la prochaine commande kubectl en mode OIDC redemandera une connexion. Il ne supprime que le jeton local : la session ouverte sur le portail Authelia reste active dans le navigateur, et la reconnexion peut donc être immédiate. Pour la fermer, déconnectez-vous du portail.

---

## 💾 SAUVEGARDES ET RESTAURATION

- **Emplacement commun** : pool ZFS `tank/backups` de l'hôte Proxmox `pve` (`192.168.1.240`), avec des exports NFS dédiés et séparés : `/tank/backups/longhorn` pour les 5 nœuds (`192.168.1.205`–`209`, Longhorn), `/tank/backups/etcd` pour les 3 masters (`205`–`207`) et `/tank/backups/secrets` pour `k3s-master-0` (`205`). L'export parent `/tank/backups` n'est pas exposé ; les sauvegardes existantes ne sont pas déplacées. Des snapshots ZFS automatiques `tank/backups@auto-*` (rétention 30) sont prévus sur `pve`. Détails et justification de `no_root_squash` : [docs/sauvegardes-restauration.md](docs/sauvegardes-restauration.md#durcissement-de-lexport-nfs-sur-pve-hors-dépôt).
- **Longhorn** : RecurringJob `daily-backup` à 02:00 sur tous les volumes du groupe `default`, 14 backups quotidiens incrémentaux par volume sur l'export NFS dédié `nfs://192.168.1.240:/tank/backups/longhorn` (aucun secret S3).
- **etcd** : snapshot automatique à 03:00 sur chaque master (14 conservés dans `/var/backups/k3s-etcd`), export automatisé à 03:30 par le rôle Ansible `etcd_offsite` vers `/mnt/backups/etcd/<master>/` (export NFS dédié, rétention 30 jours, copie vérifiée avec `etcdutl`). L'ancien répertoire `/var/lib/rancher/k3s/server/db/snapshots` peut encore contenir des snapshots historiques : son nettoyage est **manuel** (voir [docs/sauvegardes-restauration.md](docs/sauvegardes-restauration.md#ancien-répertoire-de-snapshots)).
- **Secrets Kubernetes** : chiffrés au repos dans etcd (`secrets-encryption: true`, AES-CBC). La clé `encryption-config.json` est sauvegardée avec le jeton etcd dans le coffre hors ligne, jamais dans `tank-backups` ni dans Git ; sans elle, un snapshot ne permet pas de relire les Secrets. Activation, rotation et restauration : [docs/sauvegardes-restauration.md](docs/sauvegardes-restauration.md).
- **Secrets générés** (`authelia-oidc`, `sops-age`) : archive chiffrée age escrow envoyée à 03:45 sur `/mnt/backups/secrets/k8s/` (export NFS dédié, rétention 90 jours).
- Alertes de sauvegarde dans le groupe `smb-111.backups` : `LonghornBackupFailed`,
  `LonghornBackupTooOld`, `LonghornVolumeNeverBackedUp`,
  `LonghornBackupTargetUnavailable`, `LonghornBackupMetricsMissing`,
  `EtcdSnapshotTooOld`, `EtcdSnapshotMetricsMissing`, `EtcdOffsiteExportFailed`,
  `EtcdOffsiteExportTooOld` et `EtcdOffsiteMetricsMissing`.
- Procédure d'export hors site et **test de restauration pas à pas** : [docs/sauvegardes-restauration.md](docs/sauvegardes-restauration.md).

---

## 🩺 DÉPANNAGE

### `dry-run failed ... spec.interval: Required value`
Tout `HelmRelease` doit avoir un `spec.interval` **au niveau de `spec`**. L'`interval` de `chart.spec` est un autre champ (fréquence de vérification des nouvelles versions du chart). Pour repérer les oublis :
```bash
grep -rl "kind: HelmRelease" flux/ | xargs grep -L "^  interval:"
```

### `Helm install failed ... timeout waiting for ...`
Avec un `timeout` trop court (1 min), Helm déclare l'échec avant que le volume Longhorn soit attaché. Avec `install.remediation.retries: -1`, Flux désinstalle puis réinstalle en boucle. Recommandation pour les charts avec stockage (Longhorn, Loki, vm-stack) :
```yaml
spec:
  interval: 10m
  timeout: 10m
  install:
    remediation:
      retries: 3
```

### Longhorn bloqué en `unable to determine state for release with status 'uninstalling'`
Longhorn refuse d'être désinstallé tant que le réglage `deleting-confirmation-flag` n'est pas à `true`. Sur une installation neuve sans données :
```bash
kubectl -n longhorn-system patch settings.longhorn.io deleting-confirmation-flag \
  --type=merge -p '{"value":"true"}'
```
Si cela reste bloqué, supprimer l'état Helm et relancer :
```bash
kubectl -n longhorn-system delete secret -l owner=helm,name=longhorn-release
flux reconcile helmrelease longhorn-release -n longhorn-system --force
```

### Le navigateur affiche `MOZILLA_PKIX_ERROR_SELF_SIGNED_CERT`
Le certificat wildcard n'est pas encore émis : Traefik sert son certificat par défaut auto-signé pendant l'attente DNS-01 OVH (2 à 5 minutes après une installation neuve). Vérifier l'état du certificat wildcard :
```bash
kubectl get certificate -n traefik-system
kubectl describe certificate wildcard-azby-fr -n traefik-system
kubectl get certificate,certificaterequest,order,challenge -A
```
Attendre qu'il soit `Ready=True` :
```bash
kubectl wait --for=condition=Ready certificate/wildcard-azby-fr \
  -n traefik-system --timeout=20m
```
Normalement `deploy.sh` effectue déjà cette attente. Si Firefox conserve une erreur après émission, vider le cache/état TLS du site ou relancer le navigateur.

Si le certificat wildcard est `Ready` mais qu'un nom reste en erreur, vérifier que le `TLSStore` `default` de `traefik-system` référence bien `wildcard-azby-fr-tls` et que l'`Ingress` concerné porte l'annotation `traefik.ingress.kubernetes.io/router.tls: "true"` (sans bloc `spec.tls` ni certificat par service).
