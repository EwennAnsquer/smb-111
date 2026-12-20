# Schémas du SI SMB-111

Ce dossier contient les **sources éditables** des schémas d'architecture et de
flux réseau. Les images exportées (SVG/PNG) ne sont **pas** versionnées dans le
dépôt : elles sont déposées dans `/root/work/smb-111-rendu/schemas/` pour le
rapport d'audit.

| Fichier | Contenu | Sources de vérité |
|---|---|---|
| `architecture-logique.mmd` | Architecture logique et fonctionnelle : hôtes Proxmox, 5 VMs K3s (3 servers/etcd + 2 agents), VIP, bordure, identité, stockage, observabilité, applications, zones réseau. | `README.md`, `docs/securite-reseau.md`, `terraform/terraform.tfvars.json`, `ansible/group_vars/all.yml` |
| `flux-reseau.mmd` | Flux principaux, sens des échanges, matrice simplifiée et exceptions. | `docs/securite-reseau.md` (sections « Matrice des flux » et « Exceptions et choix »), `README.md`, NetworkPolicy de `flux/` |

Les deux schémas sont écrits en **Mermaid** (`flowchart`). Ils se rendent
directement dans GitHub/GitLab, VS Code (extension Mermaid) ou avec la CLI
Mermaid.

## Légende de `architecture-logique.mmd`

### Formes et couleurs

| Notation | Signification |
|---|---|
| Rectangle | VM, service, composant ou namespace. |
| Cylindre | Stockage persistant (Redis/Valkey, export NFS). |
| Bordure rouge pointillée | Zone externe non maîtrisée (LAN utilisateurs, Internet, DNS interne, Tailscale admin). |
| Fond bleu | Zone LAN `192.168.1.0/24` et cluster K3s. |
| Fond orange | Bordure / ingress (VIP, Traefik, cert-manager). |
| Fond violet | Identité (Authelia, LLDAP). |
| Fond vert | Données (Longhorn, UI Longhorn). |
| Fond mauve | Observabilité (Grafana, VictoriaMetrics, vmalert, Alertmanager, Loki, Alloy). |
| Fond turquoise | Applications (Quinzo, Redis/Valkey). |
| Fond jaune | Sauvegarde NFS (`tank/backups`). |
| Fond gris | Hôtes Proxmox et VMs. |

### Types de flux

| Notation | Signification |
|---|---|
| Trait plein avec flèche | Flux applicatif autorisé, dans le sens de la flèche. |
| Trait pointillé | Résolution DNS, supervision, administration ou hébergement. |
| Trait épais | Flux de sauvegarde (NFS). |

### Zones de confiance

| Zone | Contenu | Confiance |
|---|---|---|
| Externe | Utilisateurs LAN/Internet, DNS `192.168.1.105`, ACME/OVH, admin Tailscale, notifications. | Non maîtrisée ; seul l'ingress publié est joignable. |
| LAN `192.168.1.0/24` | VIP `192.168.1.210`, hôtes Proxmox, VMs, API, ingress. | Réseau d'administration de confiance ; accès filtré par UFW. |
| Cluster K3s | Pods `10.42.0.0/16`, services `10.43.0.0/16`, namespaces isolés par NetworkPolicy. | Isolation par namespace, default-deny sauf exceptions documentées. |
| Stockage / sauvegarde | Longhorn, exports NFS de `pve` (`/tank/backups/longhorn`, `/etcd`, `/secrets`). | Données persistantes ; sauvegardes hors des VMs. |

## Légende de `flux-reseau.mmd`

### Formes, couleurs et flèches

| Notation | Signification |
|---|---|
| Rectangle | Composant, pod ou namespace. |
| Cylindre | Stockage (Redis, export NFS). |
| Trait plein | Flux explicitement autorisé par une NetworkPolicy ou par UFW. |
| Trait pointillé | DNS, supervision ou administration. |
| Trait épais | Sauvegarde vers NFS. |
| Rouge | Zone externe non maîtrisée. |
| Orange | Bordure / ingress. |
| Violet | Identité. |
| Turquoise | Applications. |
| Mauve | Observabilité. |
| Bleu | Système / control plane. |
| Vert | Stockage. |
| Jaune | Sauvegarde NFS. |

### Matrice simplifiée

Les lignes ci-dessous reprennent les flux de `docs/securite-reseau.md`. Le sens
indiqué est celui de la flèche (source → destination).

| Source | Destination | Port(s) | Statut |
|---|---|---|---|
| LAN / Internet | Pods Traefik, via `svclb-traefik` et kube-vip | `8000`, `8443` | Autorisé (ingress publié) |
| `traefik-system` | `authelia-system/authelia` | `80` → `9091` | Autorisé (ForwardAuth et portail) |
| `traefik-system` | `lldap-system/lldap` | `17170` | Autorisé (interface web) |
| `traefik-system` | `longhorn-system/longhorn-frontend` | `80` | Autorisé (pas de NetworkPolicy sur ce namespace) |
| `traefik-system` | `monitoring-system/grafana` | `80` → `3000` | Autorisé |
| `traefik-system` | `monitoring-system/vmsingle` | `8428` | Autorisé (vmui) |
| `traefik-system` | `monitoring-system/vmalert` | `8080` | Autorisé |
| `traefik-system` | `monitoring-system/alertmanager` | `9093` | Autorisé |
| `traefik-system` | `quinzo/quinzo` | `3000` | Autorisé (NetworkPolicy du chart) |
| `monitoring-system` | `traefik-system` | `9100` | Autorisé (métriques Traefik, si scrape activé) |
| `authelia-system` | `lldap-system/lldap` | `3890` | Autorisé (bind LDAP) |
| `lldap-system` (bootstrap) | `lldap-system/lldap` | `17170` | Autorisé (CronJob de bootstrap) |
| Namespaces isolés | `kube-system` (CoreDNS) | `53/UDP`, `53/TCP` | Autorisé (résolution DNS) |
| API server | `cert-manager-system` (webhooks) | `10250`, `8443` | Autorisé depuis l'IP du nœud (toutes sources sur ces ports) |
| `cert-manager-system` | `cert-manager-system` (controller, cainjector, webhooks) | tous | Autorisé (interne) |
| `cert-manager-system` | API Kubernetes | `6443` | Autorisé |
| `cert-manager-system` | DNS (CoreDNS et autoritatifs) | `53/UDP`, `53/TCP` | Autorisé (DNS-01) |
| `cert-manager-system` | Internet (ACME, API OVH) | `443` | Autorisé |
| `monitoring-system` | `cert-manager-system` | `9402` | Autorisé (métriques) |
| `monitoring-system` (vmagent) | API Kubernetes | `6443` | Autorisé |
| `monitoring-system` (vmagent) | kubelets | `10250` | Autorisé |
| `monitoring-system` (vmagent) | `node-exporter` | `9100` | Autorisé |
| `monitoring-system` (vmagent) | `kube-state-metrics` | `8080` | Autorisé |
| `monitoring-system` (vmagent) | CoreDNS | `9153` | Autorisé |
| `monitoring-system` (vmagent) | etcd / controller-manager | `2381` / `10257` | Autorisé |
| `monitoring-system` (vmagent) | `longhorn-system` | `9500` | Autorisé (`VMServiceScrape`) |
| `monitoring-system` (Alloy) | API Kubernetes, Loki | `6443`, `3100` | Autorisé |
| `monitoring-system` (Grafana) | vmsingle, Loki, Internet | `8428`, `3100`, `443` | Autorisé (plugin VictoriaMetrics) |
| `monitoring-system` (vmalert) | vmsingle, Alertmanager | `8428`, `9093` | Autorisé |
| `monitoring-system` (Alertmanager) | Internet | `443`, `587` | Autorisé (Discord / SMTP) |
| `monitoring-system` (role-sync) | Grafana | `80` | Autorisé (CronJob first-party) |
| API server | `monitoring-system` (opérateur VM) | `9443` | Autorisé (webhook d'admission) |
| `quinzo` (app) | `quinzo-redis` | `6379` | Autorisé (NetworkPolicy du chart) |
| `quinzo` | DNS | `53` | Autorisé (NetworkPolicy du chart) |
| `longhorn-system` | NFS `192.168.1.240:2049` | `2049` | Autorisé (egress ouvert) |
| etcd (masters) | NFS `192.168.1.240:2049` | `2049` | Autorisé (export `etcd_offsite`, 03:30) |
| `k3s-master-0` (secrets) | NFS `192.168.1.240:2049` | `2049` | Autorisé (archives, 03:45) |
| Admin LAN | SSH, API, ingress | `22`, `6443`, `80/443` | Autorisé depuis `192.168.1.0/24` (UFW) |
| Admin Tailscale | VIP / sous-réseau `192.168.1.210/32` | selon flux | Autorisé via l'operator et le connector |
| Pod isolé | Autre namespace sans règle explicite | — | Refusé (default-deny) |
| Internet | API Traefik `8080` ou métriques `9100` | — | Refusé |
| Internet | API Kubernetes `6443` | — | Non exposé (UFW limite au LAN) |
| Internet | NodePorts `30000-32767` | — | Désactivés par défaut |

### Exceptions et choix assumés

- **`monitoring-system`** : seul l'ingress est restreint ; l'egress reste ouvert
  pour les scrapes dynamiques, les plugins Grafana et Alertmanager.
- **`traefik-system`** : default-deny en ingress, autorisation explicite de
  `8000/8443` depuis toutes sources ; egress ouvert pour les backends
  dynamiques et l'API Kubernetes.
- **`longhorn-system`** : Longhorn crée ses propres NetworkPolicy ; pas de
  default-deny manuel. Seule la politique additive
  `longhorn-manager-allow-monitoring` est maintenue.
- **`kube-system`** : pas de NetworkPolicy (CoreDNS, kube-vip, klipper-lb,
  metrics-server ont des besoins host/réseau non exprimables simplement).
- **`tailscale-system`** : pods privilégiés, connectivité sortante large ;
  aucun port d'écoute n'est ouvert sur les nœuds.
- **Authelia** : profil PSA `baseline`, tourne en root dans ce lot ; son PVC
  `/config` appartient à root.
- Aucune CSP n'est posée par Traefik : Grafana, Longhorn et Quinzo utilisent
  des scripts inline.

## Maintenance

1. Modifier **uniquement** le fichier `.mmd` ; ne jamais éditer un SVG/PNG à la
   main.
2. Vérifier le changement contre les sources de vérité listées plus haut. Un
   flux ne doit être ajouté que s'il est autorisé par une NetworkPolicy, UFW ou
   documenté dans `docs/securite-reseau.md`.
3. Mettre à jour la légende et la matrice ci-dessus si un port, un namespace ou
   une exception change.
4. Contrôler qu'aucun secret, jeton ou valeur `.enc.*` n'est introduit : les
   schémas ne contiennent que des noms de composants, des adresses privées et
   des ports.
5. Valider le rendu Mermaid avant commit (voir ci-dessous), puis committer la
   source. Les exports restent hors dépôt.

## Rendu

Avec la CLI Mermaid (`@mermaid-js/mermaid-cli`, commande `mmdc`) :

```bash
mkdir -p /root/work/smb-111-rendu/schemas

mmdc -i docs/schemas/architecture-logique.mmd \
  -o /root/work/smb-111-rendu/schemas/architecture-logique.svg \
  -b transparent -t neutral

mmdc -i docs/schemas/flux-reseau.mmd \
  -o /root/work/smb-111-rendu/schemas/flux-reseau.svg \
  -b transparent -t neutral

# Variante PNG pour le rapport
mmdc -i docs/schemas/architecture-logique.mmd \
  -o /root/work/smb-111-rendu/schemas/architecture-logique.png \
  -b white -w 2400
```

Sans installation locale, avec Docker :

```bash
docker run --rm \
  -v "$PWD:/repo" \
  -v /root/work/smb-111-rendu:/out \
  minlag/mermaid-cli \
  -i /repo/docs/schemas/flux-reseau.mmd \
  -o /out/schemas/flux-reseau.svg \
  -b transparent -t neutral
```

Dans VS Code, ouvrir le `.mmd` avec l'extension *Markdown Preview Mermaid
Support* ou *Mermaid Preview*. GitHub et GitLab rendent les blocs Mermaid, mais
pas directement un fichier `.mmd` : pour une prévisualisation dans le dépôt,
coller temporairement le contenu dans un bloc ```` ```mermaid ```` d'un fichier
Markdown, sans committer ce fichier de test.

## Exports hors dépôt

Les versions SVG et PNG livrées pour le rapport sont dans
`/root/work/smb-111-rendu/schemas/` :

- `architecture-logique.svg` et `architecture-logique.png` ;
- `flux-reseau.svg` et `flux-reseau.png`.

Elles sont générées à partir de la même structure que les `.mmd`. En l'absence
de `mmdc` dans l'environnement d'audit, un rendu de secours local (Python,
`render_schemas.py` conservé hors dépôt avec les exports) a été utilisé ; il ne
remplace pas un rendu Mermaid natif. La vue SVG de `flux-reseau` regroupe les
cibles de scrape de `vmagent` dans un bloc unique pour rester lisible ; le
détail port par port figure dans `flux-reseau.mmd` et dans la matrice
ci-dessus. Les images ne sont jamais ajoutées au dépôt Git.

## Limites

- Les schémas décrivent l'état cible documenté du dépôt, pas l'état runtime
  observé sur le cluster.
- Les flux sont simplifiés : les ports indiqués sont ceux des Services ou des
  conteneurs selon la documentation ; le CNI peut appliquer les politiques
  avant ou après DNAT.
- Les adresses IPv6 des nœuds, les détails des règles UFW et les valeurs des
  secrets ne sont volontairement pas représentés.
