# Évolutions possibles du SI

Ce document répond à l'exigence EXG REN 05 : présenter une section argumentée
sur les évolutions possibles du SI (hybride, multicloud, edge computing, IaC),
reliée aux tendances du cours et appuyée sur au moins une source externe fiable
et datée. Il ne décrit pas un plan engagé : il part de l'état réel du dépôt au
commit `f985d0c` et n'avance aucun chiffre propre au SMB-111 qui ne serait pas
vérifiable.

## 1. Point de départ : ce que le SI actuel permet déjà

**Faits vérifiables dans le dépôt :**

- Cinq VMs K3s (trois masters `k3s-master-0..2`, deux workers
  `k3s-worker-0..1`, `terraform/terraform.tfvars.json`) réparties sur trois
  hôtes Proxmox indépendants (`dell`, `asus`, `pve`), provisionnées par
  Terraform (`bpg/proxmox`).
- Configuration des nœuds et du cluster par Ansible (durcissement, K3s,
  kube-vip, kubeconfig OIDC, maintenance), avec secrets chiffrés SOPS/age.
- Déploiement continu GitOps : Flux réconcilie les HelmReleases et les
  Kustomizations depuis Git ; les images sont épinglées par digest et Renovate
  met à jour certaines d'entre elles.
- Exposition : Traefik + TLS Let's Encrypt via cert-manager et le webhook OVH
  (DNS-01), authentification Authelia sur l'annuaire lldap.
- Données : Longhorn sur disques locaux des hôtes Proxmox ; sauvegardes
  quotidiennes Longhorn, snapshots etcd et archives de secrets écrits sur des
  exports NFS du pool ZFS `tank/backups` de l'hôte `pve`.
- Observabilité : VictoriaMetrics, Grafana, Loki et Alloy dans le cluster.
- Accès distant : opérateur Tailscale.

**Limite structurante déjà documentée** (`docs/sauvegardes-restauration.md`) :
`pve` héberge à la fois `k3s-master-2`, `k3s-worker-1` et la cible des
sauvegardes. Une panne matérielle de cet hôte emporte donc des nœuds du cluster
**et** le support de sauvegarde. C'est le point de départ le plus pertinent pour
raisonner les évolutions ci-dessous.

## 2. Hybride : garder le socle local, externaliser une partie critique

**Tendance.** Dans l'enquête annuelle CNCF 2024 (Linux Foundation, rapport de
mars 2025 publié le 1er avril 2025, 750 répondants interrogés en novembre et
décembre 2024), 59 % des répondants déclarent utiliser un datacenter on-premise
et 59 % un cloud public ; 39 % déclarent un cloud hybride (combinaison
on-premise et cloud public) et 11 % prévoient d'en utiliser un (figure 4). Le
rapport note que l'hybride est particulièrement attractif pour les
organisations qui planifient l'avenir. Ces chiffres décrivent un panel large,
pas le SMB-111 : ils servent à situer la démarche, pas à la justifier par
imitation.

**Application au SMB-111.** Le SI est aujourd'hui strictement on-premise. Une
évolution hybride réaliste ne consisterait pas à déplacer le cluster, mais à
externaliser d'abord ce qui dépend d'un seul hôte : la cible de sauvegarde.
Longhorn accepte une cible compatible S3 ou un autre export ; aujourd'hui
`flux/infrastructure/configs/longhorn/backup-target.yml` pointe sur un export
NFS de `pve`. Déporter les sauvegardes vers un stockage objet ou un site
distinct supprimerait la perte simultanée des données et de leurs copies, sans
changer l'exploitation quotidienne. Un second palier serait un second
environnement Kubernetes (par exemple managé) pour un site de secours ou des
tests, alimenté par les mêmes charts Helm et le même dépôt Git.

**Prérequis et limites.** Il faudrait gérer la latence et l'ouverture réseau
entre les deux sites, répliquer ou rendre accessible l'identité (Authelia et
lldap vivent aujourd'hui dans le cluster), et sortir les clés age du seul poste
d'administration. Tailscale fournit déjà un socle de connectivité pour un accès
d'administration, mais pas une interconnexion de cluster à haute disponibilité.
Aucun coût ni gain n'est chiffré ici : le dépôt ne contient pas de données de
facturation ni de mesure de bande passante.

## 3. Multicloud : portabilité des charges, pas des fondations

**Tendance.** Toujours dans l'enquête CNCF 2024, 37 % des répondants utilisent
deux fournisseurs de cloud et 26 % en utilisent trois (figure 5), en hausse par
rapport à 2023. Le multicloud est donc une pratique établie, mais il concerne
d'abord des organisations qui ont déjà plusieurs environnements cloud.

**Application au SI actuel.** Le SMB-111 ne dépend d'aucun fournisseur cloud
pour héberger ses charges : il utilise OVH pour l'API DNS des certificats,
Docker Hub pour les images et Tailscale pour l'accès distant. Les éléments
**portables** sont les manifests Kubernetes, les charts Helm, les valeurs et
les pipelines GitOps : un autre cluster Kubernetes pourrait les reconcilier.
Les éléments **non portables** sont la couche d'infrastructure : le provider
Terraform `bpg/proxmox`, kube-vip en annonce L2 sur le réseau local, Longhorn
sur disques locaux et les exports NFS de `pve`. Un déploiement multicloud
demanderait donc de remplacer ces briques par des équivalents managés (stockage
objet, répartiteur de charge, DNS externe) et d'adapter l'identité et les
sauvegardes. Ce n'est pas une évolution proportionnée à un cluster de cinq VMs
pour un projet de cours ; elle est en revanche cohérente comme cible si le SI
devait héberger des charges plus critiques ou plusieurs sites.

## 4. Edge computing : étendre la collecte là où sont les usagers

**Tendance et définition.** Le glossaire CNCF définit l'edge computing comme
une approche de système distribué qui déplace une partie du stockage et du
calcul du datacenter vers la source des données, afin de traiter localement
avec une latence réduite (entrée « Edge Computing », dernière modification du
8 mars 2024).

**Application au SI actuel.** K3s est une distribution Kubernetes légère,
adaptée à des nœuds de faible puissance, et le SI sait déjà déployer des nœuds
agents par Ansible. Un cas d'usage crédible serait un nœud K3s sur un petit
équipement local (par exemple une salle de cours ou un site distant) pour y
collecter des journaux ou servir une instance de quiz à proximité des joueurs,
tout en remontant métriques et logs vers le cluster central. Les contraintes
sont réelles : le plan de contrôle et l'annuaire restent centraux, donc une
coupure de liaison rend le nœud dépendant du réseau ; Longhorn et Redis
supposent un stockage et une latence que l'on ne retrouve pas sur un équipement
modeste ; la supervision Alloy suppose un accès à Loki. Une telle évolution
exigerait de définir un mode dégradé local (stockage local, bufferisation des
logs, reconnexion) et ne serait pas un simple ajout de nœud. Le SI actuel, avec
cinq VMs sur trois hôtes Proxmox, n'est pas un déploiement edge : c'est un
cluster centralisé dont K3s faciliterait l'extension.

## 5. IaC : consolider et étendre ce qui est déjà en place

**Tendance.** L'enquête CNCF 2024 indique que 77 % des répondants déclarent que
tout ou partie de leurs pratiques et outils de déploiement adhèrent aux
principes GitOps (figure 30). Le SI est déjà aligné sur cette pratique : Flux
réconcilie l'état du cluster depuis Git, Terraform décrit les VMs, Ansible
configure les nœuds, et la CI vérifie le formatage, la validité des manifests
et l'absence de secrets en clair.

**Évolutions réalistes.** L'effort restant porte moins sur l'outillage que sur
la couverture : ajouter des tests unitaires de charts (par exemple
`helm-unittest`) et des scénarios de restauration automatisés, étendre les
contrôles de politique (kyverno ou Gatekeeper) au-delà de kube-linter, détecter
les dérives entre le dépôt et le cluster, et généraliser la mise à jour par
digest déjà amorcée. Un point précis reste ouvert côté applicatif : la chaîne
de build de l'image Quinzo n'est pas dans l'arbre courant (voir
`docs/note-choix-applicatif.md`), ce qui limite la reproductibilité complète du
SI par un tiers. Réintégrer les sources et le `Dockerfile` dans le dépôt, avec
une construction reproductible, serait l'évolution IaC la plus directement
utile.

## 6. Synthèse et conditions de faisabilité

| Évolution | Point d'appui dans le SI actuel | Prérequis principaux | Pertinence à court terme |
|---|---|---|---|
| Hybride | Charts Helm, Flux, Tailscale, sauvegardes documentées | Cible de sauvegarde hors `pve`, identité joignable, gestion des clés | **Élevée** pour la sauvegarde hors site ; faible pour un second cluster |
| Multicloud | Manifests et charts portables | Remplacer stockage, réseau, DNS, identité liés à Proxmox | Faible : disproportionné pour cinq VMs |
| Edge computing | K3s léger, agents Ansible, Alloy | Connectivité, mode dégradé local, stockage local | Faible à moyen : cas d'usage à définir avant tout déploiement |
| IaC | Terraform, Ansible, Flux, SOPS, CI | Tests de charts, politiques, sources de l'image dans le dépôt | **Élevée** : prolonge l'existant sans rupture |

Ces évolutions ne sont pas exclusives : la plus directement utile est de
supprimer la dépendance des sauvegardes à l'hôte `pve` (hybride) et de compléter
la chaîne IaC, sans engager de refonte multicloud ou edge.

## Sources externes

1. Cloud Native Computing Foundation / Linux Foundation, *Cloud Native 2024:
   Approaching a Decade of Code, Cloud, and Change*, mars 2025, publié le
   1er avril 2025 — <https://www.cncf.io/reports/cncf-annual-survey-2024/>
   (PDF : <https://www.cncf.io/wp-content/uploads/2025/04/cncf_annual_survey24_031225a.pdf>).
   Chiffres cités : figures 4 (usage cloud/datacenter/hybride), 5 (nombre de
   fournisseurs cloud) et 30 (GitOps). Enquête menée en novembre–décembre 2024
   auprès de 750 répondants.
2. Cloud Native Computing Foundation, glossaire, entrée « Edge Computing »,
   dernière modification du 8 mars 2024 —
   <https://glossary.cncf.io/edge-computing/>.
