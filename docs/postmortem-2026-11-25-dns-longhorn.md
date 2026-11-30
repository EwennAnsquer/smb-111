# Post-mortem — DNS du cluster et blocage de la montée de version Longhorn

- **Date de l'incident** : 25 novembre 2026
- **Durée** : ~45 min pour le retour du DNS et de Longhorn (19:10 → 19:54 UTC)
- **Sévérité** : critique (stockage et GitOps indisponibles)
- **Incident secondaire** : 28 novembre 2026, arrêt des deux workers (traité en fin de document)

## Résumé

La montée de version Longhorn 1.12.1 → 1.13.0 (commit `b12be6f`, Renovate) a
échoué car le DNS du cluster ne résolvait plus les noms externes. Les images
`longhorn-manager` et `longhorn-instance-manager` n'ont pas pu être récupérées,
le DaemonSet est resté `InProgress`, puis la remédiation Helm a tenté un
**rollback vers 1.12.1**. Or Longhorn avait déjà enregistré
`current-longhorn-version=v1.13.0` : le manager 1.12.1 refuse de démarrer
(`downgrading from v1.13.0 to v1.12.1 is not supported`). Le webhook
d'admission Longhorn n'ayant plus d'endpoints, les `kustomize-controller`
dry-run de Flux ont échoué en cascade (`infra-controllers` → `infra-configs` →
`apps`).

## Impact

| Composant | État pendant l'incident |
|---|---|
| CoreDNS | Toutes les requêtes externes en timeout vers `8.8.8.8` |
| Longhorn | Manager/driver en `CrashLoopBackOff`, webhook sans endpoints |
| Volumes | `pvc-7fdc…` (Redis Quinzo) et `pvc-b221…` (VictoriaMetrics) `degraded` |
| Flux | `infra-controllers` `False`, `infra-configs`/`apps` bloqués |
| Applications | Quinzo indisponible (Redis), métriques VictoriaMetrics dégradées |

Aucune perte de données : toutes les répliques saines ont été conservées et les
backups quotidiens sont restés `Completed` (dernier backup Redis :
`backup-debf8b25c14b4787`, 28/11 02:00).

## Chronologie (UTC)

| Heure | Événement |
|---|---|
| 25/11 19:10 | Merge de `b12be6f` (Longhorn 1.13.0), Flux applique la révision |
| 19:19 | CoreDNS : `dial udp 8.8.8.8:53: i/o timeout`, `network is unreachable` (IPv6) |
| 19:20 | `longhorn-driver-deployer` recrée les composants CSI ; pulls en échec |
| ~19:35 | Helm : `timeout waiting for DaemonSet longhorn-manager status: InProgress` |
| 19:35 → 19:46 | 4 tentatives de rollback Helm (rév. 12 à 15), toutes `failed` |
| ~19:47 | Les pods Longhorn repassent en 1.12.1 ; manager en `CrashLoopBackOff` |
| 19:48 | Diagnostic : `spec.nodeID`/images 1.12.1 vs `current-longhorn-version=1.13.0` |
| 19:50 | Gel de Flux (`infra-controllers`, `infra-configs`) et du HR Longhorn |
| 19:51 | CoreDNS : upstreams explicites `192.168.1.105` / `192.168.1.220` |
| 19:52 | Résolution externe validée depuis un pod (`charts.longhorn.io`) |
| 19:53 | Reprise **vers l'avant** en 1.13.0 (`helm upgrade`, rév. 17) |
| 19:54 | 5/5 `longhorn-manager` en 1.13.0 ; Redis Quinzo redevient `healthy` |

## Cause racine

1. **DNS** — CoreDNS est déployé par k3s avec `dnsPolicy: Default` : il hérite
   du `resolv.conf` du nœud, qui contenait des résolveurs publics (`8.8.8.8`,
   `2001:4860:4860::8888`) injoignables depuis le réseau du cluster. Le
   `Corefile` en dépôt utilisait `forward . /etc/resolv.conf` : rien ne
   garantissait des upstreams internes joignables.
2. **Montée de version stateful** — la remédiation `strategy: rollback` du
   `HelmRelease` a transformé un simple échec de pull en **downgrade
   impossible**, Longhorn ayant déjà persisté la version cible dans le cluster.
3. **Effet de bord GitOps** — sans webhook Longhorn, les dry-runs Kustomize
   échouent ; Flux ne peut plus réconcilier, donc il ne peut pas corriger le
   `Corefile` non plus. La panne DNS et la panne Longhorn se verrouillent
   mutuellement.

## Actions correctives

- `flux/infrastructure/controllers/kube/coredns-configmap.yml` : upstreams
  explicites `192.168.1.105` et `192.168.1.220` (`policy sequential`), commit
  `cc26412`, aligné live/Git avant reprise de Flux.
- `HelmRelease longhorn-release` remis en 1.13.0 (mise à jour avant uniquement)
  au lieu d'insister sur le rollback 1.12.1.
- `infra-controllers` / `infra-configs` suspendus pendant l'intervention, puis
  repris dans l'ordre des dépendances.

## Prévention

### Session 16 — Ansible / k3s

- Ajouter `resolv-conf: /run/systemd/resolve/resolv.conf` dans
  `ansible/roles/k3s_server/templates/k3s-config.yaml.j2` (et l'équivalent
  agent) pour que les pods `hostNetwork` ne voient jamais le stub
  `127.0.0.53`.
- Ajouter un smoke test en fin de playbook : résolution externe **via
  CoreDNS** (`nslookup github.com` depuis un pod) et non seulement depuis le
  nœud, qui masquait le problème.
- Pre-pull des images Longhorn (`longhorn-manager`, `longhorn-instance-manager`,
  `longhorn-engine`) avant tout bump majeur, avec échec explicite si le
  registry est injoignable.

### Session 17 — Monitoring / process

- Alertes : taux d'erreur CoreDNS (`plugin/errors`), `ImagePullBackOff`,
  `CrashLoopBackOff`, volume Longhorn `degraded`, `Node NotReady > 5 min`,
  fraîcheur du dernier backup par volume.
- Pour les composants **stateful**, désactiver le rollback automatique
  (`upgrade.remediation.retries: 0`) : un rollback ne doit être déclenché
  qu'après vérification que la version précédente est toujours supportée.
- Documenter le réglage `node-down-pod-deletion-policy: do-nothing` : il
  empêche Longhorn de détacher seul les volumes d'un nœud mort ; la reprise
  est manuelle (voir runbook ci-dessous).

## Runbook — volume bloqué en `attaching` après perte de nœud

1. Confirmer que le nœud est bien mort (`ping`, `ip neigh`, `kubectl get nodes`).
2. Vérifier qu'une réplique saine existe sur un autre nœud :
   `kubectl -n longhorn-system get replicas.longhorn.io`.
3. Redémarrer les VMs si possible ; sinon détacher le volume
   (`spec.nodeID: ""`) **uniquement** si une réplique saine subsiste.
4. Si `ReplicaSchedulingFailure: insufficient storage`, vérifier
   `storage-minimal-available-percentage` (25 % par défaut) avant de le
   baisser temporairement, puis le rétablir.

## Incident secondaire du 28/11

Les deux workers (`k3s-worker-0`, `k3s-worker-1`) ont cessé de poster leur
statut le 28/11 à 15:17 (nœuds `NotReady`, VMs injoignables). Le DNS et
Longhorn n'étaient pas en cause. Après redémarrage des VMs (VMID 6003 et
6004) le 30/11, les volumes se sont réattachés seuls. Seul
`pvc-b221…` (VictoriaMetrics) restait `degraded` : le rebuild de la seconde
réplique était refusé faute de place (`insufficient storage`). La réserve
`storage-minimal-available-percentage` a été abaissée à 10 % le temps du
rebuild (10 Gi), puis rétablie à 25 % une fois le volume `healthy`.

## Vérifications

```bash
kubectl get hr -A
kubectl get ks -A
kubectl -n longhorn-system get volumes.longhorn.io
kubectl -n longhorn-system get backups.longhorn.io
kubectl -n kube-system exec deploy/coredns -- nslookup charts.longhorn.io 2>/dev/null || true
```

## État final (30/11/2026)

- `kubectl get ks -A` : les 4 Kustomizations `True` sur `main@sha1:bcb7a1a`.
- `kubectl get hr -A` : tous les `HelmRelease` `True`.
- Longhorn : 7/7 volumes `healthy`, 14 répliques, manager et
  instance-managers en `v1.13.0`.
- Les **engines** de volume tournent encore en `v1.12.1` (image par défaut
  `v1.13.0`) : la bascule se fait automatiquement au prochain détachement du
  volume. Aucune action manuelle nécessaire.
- `victoria-metrics-k8s-stack` repiné en `0.95.0` : l'upgrade `0.99.0` reste
  à investiguer (rolling-update Grafana / PVC RWO).

## Suites à traiter

1. Investiguer le blocage Grafana en `0.99.0` (stratégie de déploiement
   `Recreate` ou passage du PVC en RWX).
2. Décider du maintien de `node-down-pod-deletion-policy: do-nothing` : il
   impose une reprise manuelle à chaque perte de nœud.
3. Surveiller la consommation disque des workers après le rebuild de 10 Gi
   (worker-1 est passé sous la réserve de 25 %).
