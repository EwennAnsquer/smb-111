# Sécurité réseau et Pod Security Admission

Ce document décrit les profils Pod Security Admission (PSA) des namespaces, les
flux réseau autorisés entre namespaces, les droits RBAC OIDC et les exceptions
assumées. Il sert de référence avant toute modification d'une NetworkPolicy ou
d'un binding RBAC.

Les NetworkPolicies n'ont pas de mode « audit » : un default-deny mal réglé
coupe immédiatement le trafic. Les changements doivent donc être déployés par
lots, avec un test de connectivité après chaque lot.

## RBAC et identité OIDC

### Chaîne d'identité

k3s est configuré avec `oidc-username-claim=preferred_username`, les préfixes
`oidc-username-prefix=oidc:` et `oidc-groups-prefix=oidc:`, et
`oidc-groups-claim=groups`. Authelia ajoute `preferred_username` et `groups` à
l'id_token. Le sujet RBAC d'un utilisateur est donc `oidc:<id lldap>` et celui
d'un groupe `oidc:<groupe lldap>`. L'e-mail n'est jamais utilisé comme sujet.

### Correspondance lldap ↔ RBAC

| `id` lldap | Sujet RBAC | Groupes lldap | Droit Kubernetes |
|---|---|---|---|
| `ewennansquer` | `oidc:ewennansquer` | `admin`, `lldap_admin` | `cluster-admin` (secours) |
| `mathieucaudan` | `oidc:mathieucaudan` | `admin`, `lldap_admin` | `cluster-admin` (secours) |
| `bastiennizan` | `oidc:bastiennizan` | `admin`, `lldap_admin` | `platform-admin` via `oidc:admin` |
| `luciechartreau` | `oidc:luciechartreau` | `admin`, `lldap_admin` | `platform-admin` via `oidc:admin` |
| `ryangourdon` | `oidc:ryangourdon` | `admin`, `lldap_admin` | `platform-admin` via `oidc:admin` |
| `geraldcaudan` | `oidc:geraldcaudan` | `user` | aucun |
| `manoncaudan` | `oidc:manoncaudan` | `user` | aucun |
| `authelia` | `oidc:authelia` | `lldap_strict_readonly` | aucun (compte de service LDAP) |

`lldap_admin` est un groupe interne lldap ; il n'a pas de binding Kubernetes.
Le groupe `user` n'a plus de droit Kubernetes : l'ancien binding cluster-wide
vers la ClusterRole `view` a été supprimé.

### Rôles

- **`cluster-admin`** : réservé à 2 comptes nominatifs de secours. Le
  kubeconfig root des masters (`/etc/rancher/k3s/k3s.yaml`) reste le recours
  ultime si Authelia ou l'OIDC est indisponible.
- **`platform-admin`** : accordé au groupe `oidc:admin`. Les règles sont
  explicites, sans wildcard. Elles excluent les ressources cluster-scoped
  sensibles : RBAC (`clusterroles`, `clusterrolebindings`, `roles`,
  `rolebindings`), CRD, `nodes`, `persistentvolumes`, webhooks et politiques
  d'admission, `clusterissuers`, `storageclasses`, `ingressclasses`, ainsi que
  la création et la suppression de namespaces. Les namespaces sont en lecture
  seule ; leur cycle de vie reste piloté par Git/Flux. Les nœuds et PV ne sont
  plus visibles via ce rôle : utiliser la supervision ou un compte de secours.
- **`oidc:user`** : aucun droit. Pour un besoin ponctuel, créer un
  Role/RoleBinding namespace-scoped, par exemple dans `quinzo`, sans
  `configmaps`, `secrets` ni `nodes`.

### Renommer un compte lldap

`preferred_username` est dérivé de l'`id` lldap. Renommer cet `id` change le
sujet RBAC et casse donc les droits. Procédure : créer un nouvel `id`, l'ajouter
aux groupes, mettre à jour `rbac/oidc-groups.yml` dans le même commit, vérifier
la matrice d'accès, puis supprimer l'ancien compte. Ne jamais compter sur
l'e-mail pour l'identité Kubernetes.

### Limites assumées

`platform-admin` reste puissant : il peut créer des pods dans les namespaces
`privileged` (`kube-system`, `longhorn-system`, `tailscale-system`) et lire les
Secrets namespaced. Une isolation réelle demanderait des RoleBindings par
namespace et une politique d'admission, hors périmètre de la tâche 11.

Vérification :

```bash
kubectl kustomize flux/infrastructure/configs >/dev/null

kubectl get clusterrole platform-admin -o yaml
kubectl get clusterrolebinding oidc-platform-admin oidc-cluster-admin -o yaml

kubectl get clusterrolebinding oidc-user
# Attendu : NotFound

kubectl get clusterrolebinding oidc-cluster-admin \
  -o jsonpath='{range .subjects[*]}{.name}{"\n"}{end}'
# Attendu : oidc:ewennansquer et oidc:mathieucaudan

for q in \
  "create deployments.apps -n quinzo" \
  "get pods -n monitoring-system" \
  "create certificates.cert-manager.io -n quinzo" \
  "get namespaces" \
  "get pods/log -n quinzo" \
  "create clusterroles.rbac.authorization.k8s.io" \
  "create clusterrolebindings.rbac.authorization.k8s.io" \
  "create customresourcedefinitions.apiextensions.k8s.io" \
  "create mutatingwebhookconfigurations.admissionregistration.k8s.io" \
  "delete nodes" \
  "delete persistentvolumes" \
  "delete namespaces" \
  "create clusterissuers.cert-manager.io" \
  "create storageclasses.storage.k8s.io"; do
  printf '%-70s ' "$q"
  kubectl auth can-i $q --as=oidc:rbac-test --as-group=oidc:admin
done
# Attendu : yes pour les 5 premiers, no pour les suivants.
```

## Pod Security Admission

| Namespace | enforce | audit | warn | Justification |
|---|---|---|---|---|
| `quinzo` | `restricted` | `restricted` | `restricted` | app, initContainer et Redis conformes (UID non-root, seccomp, drop ALL) |
| `lldap-system` | `restricted` | `restricted` | `restricted` | Deployment et CronJob durcis (UID 1000, seccomp, drop ALL) |
| `authelia-system` | `baseline` | `restricted` | `restricted` | chart root, PVC `/config` root |
| `cert-manager-system` | `baseline` | `restricted` | `restricted` | webhook OVH et chart cert-manager |
| `traefik-system` | `baseline` | `restricted` | `restricted` | chart déjà hardened |
| `monitoring-system` | `privileged` | `baseline` | `baseline` | node-exporter `hostNetwork`/`hostPID`/`hostPath`, Alloy `/var/log` |
| `longhorn-system` | `privileged` | `privileged` | `privileged` | iSCSI, moteur, hostPath |
| `tailscale-system` | `privileged` | `privileged` | `privileged` | pods proxy privilégiés |
| `kube-system` | `privileged` | `privileged` | `privileged` | kube-vip, klipper-lb, CoreDNS, metrics-server |
| `flux-system` | `restricted` | `restricted` | `restricted` | contrôleurs Flux durcis (runAsNonRoot, seccomp, drop ALL) |
| `default` | `baseline` | `baseline` | `baseline` | namespace k3s, pods de debug ad hoc en root (netshoot) |

`monitoring-system` ne peut pas être en `baseline` : le DaemonSet
`prometheus-node-exporter` utilise `hostNetwork`, `hostPID` et monte `/proc`,
`/sys` et `/`, et Alloy monte `/var/log`. Le profil `privileged` est donc
nécessaire ; les autres pods du namespace restent conformes à `baseline`.

Le namespace `kube-system` est déclaré dans
`flux/infrastructure/controllers/kube/namespace.yml` avec l'annotation
`kustomize.toolkit.fluxcd.io/prune: disabled` pour éviter toute suppression
accidentelle par Flux.

Le namespace `flux-system` est créé par le bootstrap Flux
(`gotk-components.yaml`, fichier généré). Ses labels PSA sont complétés par
`flux/infrastructure/controllers/flux-system/namespace.yml`, également marqué
`prune: disabled`. Le namespace `default` (créé par k3s) est fixé en `baseline`
par `flux/infrastructure/controllers/kube/namespace-default.yml` : les pods de
debug ad hoc décrits plus bas tournent en root et seraient refusés en
`restricted`.

Les namespaces `quinzo` et `lldap-system` sont passés en `enforce=restricted` ;
après réconciliation, recréer leurs pods (Deployment, CronJob de bootstrap,
initContainer `wait-for-redis` et Redis) pour valider l'admission.

## DNS du cluster

CoreDNS embarqué par k3s est désactivé (`disable: coredns` dans
`/etc/rancher/k3s/config.yaml`, géré par le rôle Ansible `k3s_server`) : k3s ne
réconcilie donc plus le Deployment ni le ConfigMap au redémarrage ou lors d'une
montée de version. Lors d'un premier déploiement, Ansible applique
`flux/infrastructure/controllers/kube/coredns.yml` avant le bootstrap Flux,
car celui-ci doit résoudre `github.com` pour cloner le dépôt ; Flux réconcilie
ensuite ce même manifeste. CoreDNS est déployé avec :

- 2 réplicas sur des nœuds distincts (`podAntiAffinity` et
  `topologySpreadConstraints` par hostname en `DoNotSchedule`) ;
- un `PodDisruptionBudget` `coredns` en `minAvailable: 1`, avec
  `unhealthyPodEvictionPolicy: AlwaysAllow` ;
- un conteneur non-root (UID/GID `65532`, `runAsNonRoot: true`, identiques à
  l'utilisateur par défaut de l'image), qui conserve la capability
  `NET_BIND_SERVICE` pour écouter sur le port 53, et déclare les ports `8080`
  (`health`) et `8181` (`ready`) utilisés par les probes ;
- le Service `kube-dns` conservé avec la ClusterIP `10.43.0.10` ;
- le Corefile k3s et les upstreams actuels préservés à l'identique dans le
  ConfigMap `kube-system/coredns-config` (`forward . /etc/resolv.conf`,
  `dnsPolicy: Default`, `resolv-conf: /run/systemd/resolve/resolv.conf`).

Aucun `coredns-custom` n'est déployé : les sauvegardes utilisent l'adresse IP du
partage NFS (`192.168.1.240`) et ne dépendent plus d'un nom DNS MinIO. Si une
personnalisation devenait nécessaire, elle passerait uniquement par
`kube-system/coredns-custom` (clés `*.override` ou `*.server`) créé depuis Flux,
sans modifier le ConfigMap `kube-system/coredns-config`.

### Upstreams

Les nœuds utilisent systemd-resolved. `resolv-conf:
/run/systemd/resolve/resolv.conf` est fixé dans la configuration k3s (serveur
et agent) pour que kubelet et les pods CoreDNS (`dnsPolicy: Default`)
n'héritent jamais du stub `127.0.0.53`. Le seul résolveur réel est
`192.168.1.105` ; `192.168.1.220` a été retiré le 16/12/2026 car injoignable.

Terraform injecte `dns_servers` dans cloud-init (`initialization.dns`) pour
les VMs créées ou recréées, et le rôle Ansible `common` harmonise les nœuds
existants : retrait des résolveurs IPv4 non déclarés dans
`/etc/netplan/50-cloud-init.yaml`, désactivation des RDNSS IPv6 et contrôle
de `/run/systemd/resolve/resolv.conf`. La configuration DNS de CoreDNS reste
gérée par k3s et n'est pas modifiée par ces rôles.

### Dépendance DNS interne (OVH, ACME, images)

Le cluster utilise le DNS interne (`192.168.1.105`) pour
plusieurs usages critiques :

- **OVH / ACME** : cert-manager doit résoudre
  `acme-v02.api.letsencrypt.org` et `api.ovh.com` depuis ses pods pour les
  challenges DNS-01 et la mise à jour des enregistrements chez OVH. Aucune
  entrée `hosts` ne couvre ces noms : une panne DNS bloque l'émission et le
  renouvellement des certificats.
- **Images et charts** : Kubernetes, Flux et Helm résolvent les registres et
  dépôts publics depuis le cluster pour tirer images et charts.

Une panne DNS se propage en cascade : `ImagePullBackOff` sur Longhorn, volumes
`degraded`, échec des certificats, puis blocage de `infra-configs`/`apps`.
L'alerte `CoreDNSServfailRateHigh` couvre ce cas.

Vérification :

```bash
kubectl -n kube-system get deploy,pods -l k8s-app=kube-dns -o wide
kubectl -n kube-system get pdb
kubectl -n kube-system get cm coredns-config -o jsonpath='{.data.Corefile}'
kubectl -n kube-system get cm coredns-custom 2>/dev/null || echo "aucun coredns-custom"
kubectl -n kube-system run test-dns --rm -it --restart=Never --image=busybox:1.37 -- nslookup kubernetes.default
kubectl -n default run dnstest --rm -it --restart=Never --image=nicolaka/netshoot -- \
  sh -c 'nslookup charts.longhorn.io; nslookup acme-v02.api.letsencrypt.org; nslookup api.ovh.com'
```

## Matrice des flux

### Entrée externe et Ingress

| Source | Destination | Port | Remarque |
|---|---|---|---|
| LAN / Internet | `traefik-system` (pods Traefik) | `8000`, `8443` | via `svclb-traefik` (kube-system) et kube-vip |
| `traefik-system` | `authelia-system/authelia` | `80` → `9091` | ForwardAuth et portail |
| `traefik-system` | `lldap-system/lldap` | `17170` | interface web |
| `traefik-system` | `longhorn-system/longhorn-frontend` | `80` | pas de NetworkPolicy sur ce namespace |
| `traefik-system` | `monitoring-system/grafana` | `80` → `3000` | |
| `traefik-system` | `monitoring-system/vmsingle` | `8428` | vmui |
| `traefik-system` | `monitoring-system/vmalert` | `8080` | |
| `traefik-system` | `monitoring-system/alertmanager` | `9093` | |
| `traefik-system` | `quinzo/quinzo` | `3000` | NetworkPolicy du chart |
| `monitoring-system` | `traefik-system` | `9100` | métriques Traefik (si scrape activé) |

### En-têtes de sécurité (Traefik)

Le Middleware `traefik-system/headers-securite`
(`flux/infrastructure/controllers/traefik/middleware-headers.yml`) ajoute HSTS,
`X-Content-Type-Options: nosniff`, `X-Frame-Options: DENY`,
`Referrer-Policy: strict-origin-when-cross-origin` et `Permissions-Policy`.

Il est référencé par l'annotation `router.middlewares` de chaque Ingress,
**avant** le ForwardAuth Authelia : les en-têtes sont ainsi présents même sur
les `302`/`401` du portail d'authentification. Aucune CSP n'est posée :
Grafana, Longhorn et Quinzo utilisent des scripts inline.

HSTS : `forceSTSHeader: false` et `stsPreload: false`. Le navigateur ne reçoit
HSTS que sur les réponses TLS ; l'entrée `web` se contente de rediriger (`308`)
vers `websecure`, sans HSTS. `includeSubDomains` ne couvre que les
sous-domaines de l'hôte qui émet l'en-tête ; tous les domaines exposés sont en
HTTPS et aucun service interne HTTP ne passe par Traefik.

Le portail `auth` conserve en plus la chaîne `authelia-system-chain-authelia`
après le middleware commun : elle réapplique `Cache-Control: no-store` et
`Pragma: no-cache` sur la page de connexion, sans écraser les en-têtes communs
(le premier middleware de la liste est le plus externe).

`providers.kubernetesCRD.allowCrossNamespace` reste à `false` : aucun
`IngressRoute` n'existe et les annotations `router.middlewares` des Ingress
sont résolues par `kubernetesIngress` (`crossProviderNamespaces` non défini,
donc autorisé). Le repasser à `true` uniquement si un `IngressRoute` doit
référencer un Service ou un Middleware d'un autre namespace.

Vérification :

```bash
kubectl -n traefik-system get middleware headers-securite -o yaml
kubectl get ingress -A -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,MIDDLEWARES:.metadata.annotations.traefik\.ingress\.kubernetes\.io/router\.middlewares'

curl -sSI https://quinzo.smb-111.azby.fr | grep -iE '^(strict-transport-security|x-content-type-options|x-frame-options|referrer-policy|permissions-policy)'
curl -sSI https://auth.smb-111.azby.fr | grep -iE '^(strict-transport-security|x-content-type-options|x-frame-options|referrer-policy|permissions-policy)'
# HTTP seul : 308 vers https, sans strict-transport-security
curl -sSI http://quinzo.smb-111.azby.fr | grep -iE '^(HTTP/|location|strict-transport-security)'
```

### Authentification et annuaire

| Source | Destination | Port | Remarque |
|---|---|---|---|
| `authelia-system` | `lldap-system/lldap` | `3890` | bind LDAP |
| `lldap-system` (bootstrap) | `lldap-system/lldap` | `17170` | CronJob de bootstrap |
| Tous les namespaces isolés | `kube-system` (CoreDNS) | `53/UDP`, `53/TCP` | résolution DNS |

### Certificats

| Source | Destination | Port | Remarque |
|---|---|---|---|
| API server | `cert-manager-system` (webhooks) | `10250`, `8443` | appel depuis l'IP du nœud, donc toutes sources autorisées sur ces ports |
| `cert-manager-system` | `cert-manager-system` (interne) | tous | controller, cainjector et webhooks |
| `cert-manager-system` | API Kubernetes | `6443` | |
| `cert-manager-system` | DNS (CoreDNS et serveurs autoritatifs) | `53/UDP`, `53/TCP` | résolution et vérification DNS-01 (webhook OVH) |
| `cert-manager-system` | Internet | `443` | ACME Let's Encrypt et API OVH |
| `monitoring-system` | `cert-manager-system` | `9402` | métriques (scrape éventuel) |

### Monitoring et journaux

| Source | Destination | Port | Remarque |
|---|---|---|---|
| `monitoring-system` (vmagent) | API Kubernetes | `6443` | découverte de services |
| `monitoring-system` (vmagent) | kubelets | `10250` | cAdvisor, métriques kubelet |
| `monitoring-system` (vmagent) | `node-exporter` | `9100` | |
| `monitoring-system` (vmagent) | `kube-state-metrics` | `8080` | |
| `monitoring-system` (vmagent) | CoreDNS | `9153` | |
| `monitoring-system` (vmagent) | etcd / controller-manager | `2381` / `10257` | |
| `monitoring-system` (vmagent) | `longhorn-system` | `9500` | `VMServiceScrape` Longhorn |
| `monitoring-system` (Alloy) | API Kubernetes, Loki | `6443`, `3100` | |
| `monitoring-system` (Grafana) | vmsingle, Loki, Internet | `8428`, `3100`, `443` | plugin VictoriaMetrics |
| `monitoring-system` (vmalert) | vmsingle, Alertmanager | `8428`, `9093` | |
| `monitoring-system` (Alertmanager) | Internet | `443`, `587` | Discord / SMTP |
| `monitoring-system` (role-sync) | Grafana | `80` | CronJob first-party |
| API server | `monitoring-system` (opérateur VM) | `9443` | webhook d'admission des CRs |

### Applications

| Source | Destination | Port | Remarque |
|---|---|---|---|
| `quinzo` (app) | `quinzo-redis` | `6379` | NetworkPolicy du chart |
| `quinzo` | DNS | `53` | NetworkPolicy du chart |

### Sorties non restreintes dans ce lot

| Namespace | Sortie | Raison |
|---|---|---|
| `monitoring-system` | toutes | scrapes dynamiques, plugins Grafana, Alertmanager |
| `traefik-system` | toutes | backends dynamiques, API Kubernetes |
| `longhorn-system` | toutes | réplication, iSCSI, sauvegardes NFS `tank-backups` (`192.168.1.240:2049`) |
| `tailscale-system` | toutes | control plane Tailscale, proxy |

## Exceptions et choix

- **`traefik-system`** : default-deny ingress avec autorisation explicite de
  `8000/8443` depuis toutes sources. Le trafic externe est conservé par
  `svclb-traefik` (kube-system) et kube-vip. Les ports API `8080` et métriques
  `9100` ne sont plus joignables librement.
- **`monitoring-system`** : seul l'ingress est restreint. L'egress reste ouvert
  pour ne pas casser les scrapes (API, kubelets, etcd, CoreDNS, Longhorn, pods
  annotés) ni les téléchargements de plugins Grafana.
- **`longhorn-system`** : Longhorn crée lui-même ses NetworkPolicies
  (manager, instance-manager, webhook, recovery, backing-image). Un default-deny
  manuel casserait le moteur et l'iSCSI. Seule la politique additive
  `longhorn-manager-allow-monitoring` est maintenue.
- **`kube-system`** : pas de NetworkPolicy, car CoreDNS, kube-vip, klipper-lb et
  metrics-server ont des besoins host/réseau non exprimables simplement.
- **`tailscale-system`** : pods privilégiés et connectivité sortante large.
- **Authelia** : reste en `baseline` et tourne en root dans ce lot ; son PVC
  `/config` appartient à root. Un passage non-root nécessite un chown ou une
  recréation du volume, à traiter séparément.

## Stockage persistant

Longhorn (`longhorn`) est la cible pour toutes les données persistantes :
deux réplicas par volume et RecurringJob `daily-backup` (groupe `default`).
`local-path` (k3s) reste installée mais ne doit jamais recevoir de données :
volume local au nœud, ni répliqué ni sauvegardé.

### Garde-fou

Le `ValidatingAdmissionPolicy` `pvc-refuse-local-path`
(`flux/infrastructure/configs/storage/`) applique une liste blanche : à la
création, `storageClassName` doit valoir `longhorn`. Toute autre valeur
(`local-path`, `longhorn-static`, ...) est refusée, avec un message explicite.
`longhorn-static` n'est volontairement pas autorisée : aucun PVC statique
légitime n'existe dans le dépôt, et le test de restauration de
`docs/sauvegardes-restauration.md` utilise `longhorn`. Les PVC existants ne
sont pas modifiés : aucune migration de données n'est faite sans plan dédié.

`local-path` est annotée par défaut par k3s : elle n'est pas patchée depuis
Flux (même logique que le ConfigMap CoreDNS géré par k3s). Tant que
`persistence.defaultClass` reste `false` dans le HelmRelease Longhorn, un PVC
sans `storageClassName` est defaulté en `local-path` avant la VAP, puis refusé.
Tout nouveau PVC doit donc spécifier explicitement `storageClassName: longhorn`.

### Bascule de la classe par défaut

La bascule est prévue en trois temps :

1. garde-fou ci-dessus + alertes (immédiat) ;
2. augmentation des disques de 30 à 50 Go (minimum 40 Go), un nœud à la fois,
   sans déplacement de réplicas ;
3. `persistence.defaultClass: true` dans le HelmRelease Longhorn, une fois
   l'espace vérifié sur les cinq nœuds.

La bascule n'est pas nécessaire au garde-fou : la liste blanche impose déjà
`longhorn`. Si elle est faite, un PVC sans `storageClassName` sera defaulté en
`longhorn` avant la VAP et accepté : il utilisera bien Longhorn, mais le champ
ne sera plus explicitement requis. Pour conserver cette exigence, laisser
`persistence.defaultClass` à `false`.

### Capacité et décision

- 5 nœuds × 30 Go ; ~25 Gi de PVC × 2 réplicas = ~50 Gi de réplicas.
- `k3s-master-2` : 7 Gi disponibles sur 29 Gi (8,8 Gi réservés), sous le seuil
  Longhorn de 25 % : plus de nouvelles réplicas.
- Décision : disques à 50 Go (minimum 40 Go), sans migration. Le
  redimensionnement se fait via Terraform puis `growpart`/`resize2fs`, un
  nœud à la fois.
- **Masters non taintés** : ils hébergent 14 à 16 pods et une partie des
  réplicas Longhorn. Les workers (4 Go RAM, 30 Go) ne peuvent pas absorber
  cette charge ; un taint retirerait aussi les masters du scheduling Longhorn
  (sauf ajout de `taint-toleration`) et réduirait la capacité. À reconsidérer
  après augmentation RAM/disque des workers.
- **RAM** : master-0 à 77 % ; passage à 8 Go envisagé dans une fenêtre
  ultérieure, après vérification de la capacité de l'hôte Proxmox.

Alertes associées (groupe `smb-111.storage`) :

- `LonghornNodeStorageLow` / `LonghornNodeStorageCritical` : espace de
  scheduling Longhorn < 30 % / < 15 % ;
- `LonghornDiskUnschedulable` : disque Longhorn ne peut plus recevoir de
  réplicas ;
- `PersistentVolumeClaimSpaceHigh` : PVC utilisé à plus de 85 % ;
- `PersistentVolumeClaimNotBackedUp` : PVC existant encore sur `local-path`.

Vérification :

```bash
kubectl get sc
kubectl get validatingadmissionpolicy pvc-refuse-local-path
kubectl get validatingadmissionpolicybinding pvc-refuse-local-path \
  -o jsonpath='{.spec.validationActions}{"\n"}'
kubectl -n longhorn-system get nodes.longhorn.io
kubectl top nodes
```

### Test de la politique

Les tests suivants utilisent `--dry-run=server` : aucune ressource n'est créée.

```bash
# PVC local-path : refus attendu
kubectl apply --dry-run=server -n default -f - <<'EOF'
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: vap-test-local-path
spec:
  accessModes: ["ReadWriteOnce"]
  storageClassName: local-path
  resources:
    requests:
      storage: 1Gi
EOF

# PVC sans classe : refus attendu (defaulté en local-path)
kubectl apply --dry-run=server -n default -f - <<'EOF'
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: vap-test-no-class
spec:
  accessModes: ["ReadWriteOnce"]
  resources:
    requests:
      storage: 1Gi
EOF

# PVC longhorn : acceptation attendue
kubectl apply --dry-run=server -n default -f - <<'EOF'
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: vap-test-longhorn
spec:
  accessModes: ["ReadWriteOnce"]
  storageClassName: longhorn
  resources:
    requests:
      storage: 1Gi
EOF
```

## Vérification

```bash
# Construction des kustomizations
for d in \
  flux/infrastructure/controllers \
  flux/infrastructure/controllers/lldap \
  flux/infrastructure/controllers/authelia \
  flux/infrastructure/controllers/cert-manager \
  flux/infrastructure/controllers/monitoring \
  flux/infrastructure/controllers/traefik \
  flux/infrastructure/controllers/kube \
  flux/infrastructure/controllers/flux-system \
  flux/apps \
  flux/apps/quinzo; do
  kubectl kustomize "$d" >/dev/null || exit 1
done

# Chart Quinzo
helm lint flux/apps/quinzo/chart
helm template quinzo flux/apps/quinzo/chart -n quinzo \
  --show-only templates/networkpolicy.yaml

# Dry-run serveur (fichiers sans secrets)
kubectl apply --dry-run=server \
  -f flux/infrastructure/controllers/lldap/namespace.yml \
  -f flux/infrastructure/controllers/lldap/networkpolicy.yml \
  -f flux/infrastructure/controllers/lldap/deployment.yml \
  -f flux/infrastructure/controllers/lldap/bootstrap-cronjob.yml \
  -f flux/infrastructure/controllers/authelia/namespace.yml \
  -f flux/infrastructure/controllers/authelia/networkpolicy.yml \
  -f flux/infrastructure/controllers/cert-manager/namespace.yml \
  -f flux/infrastructure/controllers/cert-manager/networkpolicy.yml \
  -f flux/infrastructure/controllers/monitoring/namespace.yml \
  -f flux/infrastructure/controllers/monitoring/networkpolicy.yml \
  -f flux/apps/monitoring/grafana-role-sync-cronjob.yml \
  -f flux/infrastructure/controllers/traefik/namespace.yml \
  -f flux/infrastructure/controllers/traefik/networkpolicy.yml \
  -f flux/infrastructure/controllers/kube/namespace.yml \
  -f flux/infrastructure/controllers/kube/namespace-default.yml \
  -f flux/infrastructure/controllers/flux-system/namespace.yml \
  -f flux/apps/quinzo/namespace.yml \
  -f flux/apps/quinzo/networkpolicy.yml
```

```bash
# Labels PSA
kubectl get ns -o custom-columns='NAME:.metadata.name,ENFORCE:.metadata.labels.pod-security\.kubernetes\.io/enforce,AUDIT:.metadata.labels.pod-security\.kubernetes\.io/audit'

# Test de rejet (doit être refusé, quinzo est en restricted)
kubectl -n quinzo run psa-test --image=busybox:1.38.0 --restart=Never --dry-run=server \
  --overrides='{"spec":{"containers":[{"name":"psa-test","image":"busybox:1.38.0","securityContext":{"privileged":true}}]}}'
```

```bash
# Connectivité depuis un namespace sans politique : doit échouer après
kubectl -n default run netcheck --rm -it --restart=Never --image=nicolaka/netshoot -- \
  sh -c 'for t in lldap.lldap-system.svc:3890 lldap.lldap-system.svc:17170 authelia.authelia-system.svc:80 quinzo.quinzo.svc:3000 vm-stack-grafana.monitoring-system.svc:80; do h=${t%:*}; p=${t##*:}; nc -z -w 2 "$h" "$p" && echo "OK $t" || echo "KO $t"; done'

# Depuis Traefik : doit réussir
kubectl -n traefik-system run netcheck --rm -it --restart=Never --image=nicolaka/netshoot -- \
  sh -c 'for t in authelia.authelia-system.svc:80 lldap.lldap-system.svc:17170 quinzo.quinzo.svc:3000 longhorn-frontend.longhorn-system.svc:80; do h=${t%:*}; p=${t##*:}; nc -z -w 2 "$h" "$p" && echo "OK $t" || echo "KO $t"; done'

# Depuis Authelia : LDAP doit réussir
kubectl -n authelia-system run netcheck --rm -it --restart=Never --image=nicolaka/netshoot -- \
  nc -z -w 2 lldap.lldap-system.svc 3890
```

```bash
# Probes et métriques
kubectl get pods -A -o wide | grep -vE 'Running|Completed'
kubectl get events -A --field-selector reason=Unhealthy --sort-by=.lastTimestamp | tail -20

pod=$(kubectl -n monitoring-system get pod -l app.kubernetes.io/name=vmsingle -o jsonpath='{.items[0].metadata.name}')
kubectl -n monitoring-system exec "$pod" -- \
  wget -qO- 'http://127.0.0.1:8428/api/v1/query?query=count(up==0)'

pod=$(kubectl -n monitoring-system get pod -l app.kubernetes.io/name=vmagent -o jsonpath='{.items[0].metadata.name}')
kubectl -n monitoring-system exec "$pod" -c vmagent -- \
  wget -qO- http://127.0.0.1:8429/targets | grep -c 'health":"down'
```

```bash
# Réconciliation Flux
flux reconcile source git flux-system
flux reconcile kustomization infra-controllers --with-source
flux get kustomizations
flux get helmreleases -A
```

## Rollback

En urgence, supprimer la politique fautive (elle sera recréée au prochain
reconcile Flux) :

```bash
kubectl delete networkpolicy default-deny -n <namespace>
```

Puis corriger dans Git et réconcilier :

```bash
git revert <sha>
git push
flux reconcile source git flux-system
flux reconcile kustomization infra-controllers --with-source
flux reconcile kustomization apps --with-source
```
