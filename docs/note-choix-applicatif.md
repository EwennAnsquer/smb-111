# Note de choix de l'applicatif — Quinzo

Cette note documente le choix de l'applicatif **Quinzo** au regard des sept
conditions du §1.1 du sujet SMB-111 (exigences EXG GEN 06 et EXG REN 02). Elle
distingue les faits vérifiables dans le dépôt des hypothèses et des limites
assumées. Elle est rédigée **a posteriori**, à partir de l'état du dépôt au
commit `f985d0c` (branche `main`).

## 1. Objet, méthode et statut des affirmations

Le sujet laisse le choix de l'applicatif mais impose que celui-ci satisfasse
l'ensemble des sept conditions du §1.1, et demande une note d'arbitrage
argumentée, non tautologique. La note ne se contente donc pas de décrire
Quinzo : elle vérifie chaque condition dans le dépôt, expose les options de
conception documentées, puis explicite les compromis et ce qui n'a **pas** été
étudié.

Trois niveaux sont utilisés dans la suite :

- **Fait vérifiable** : observable dans un fichier du dépôt (chemin cité) ou
  dans l'historique Git (commit cité) ;
- **Hypothèse** : raisonnement ou valeur non démontrée par le dépôt, à
  confirmer (par une mesure, un document ou le groupe) ;
- **Limite assumée** : écart connu et accepté par rapport à l'idéal, avec sa
  justification ou sa mesure d'atténuation.

## 2. Vérification des sept conditions du §1.1

| # | Condition | Ce que le dépôt établit (**fait vérifiable**) | Verdict et nuance |
|---|---|---|---|
| 1 | Conteneurisable, image reproductible (Dockerfile ou image officielle épinglée) | Image `azby/smb-111:1.0.1` (Docker Hub) épinglée par digest `sha256:f6ba4574…` dans `flux/apps/quinzo/helmrelease.yml` ; Redis/Valkey `8.1-alpine` épinglé par digest `sha256:bed06242…` dans le même fichier ; pods non-root, système de fichiers racine en lecture seule, `allowPrivilegeEscalation: false`, capacités supprimées, seccomp `RuntimeDefault`, jeton de ServiceAccount non monté (`values.yaml`, `templates/deployment.yaml`) | **Satisfaite pour le déploiement** (digest immuable), avec une nuance : le `Dockerfile` et le code de l'application ne sont **pas présents dans l'arbre courant**. Ils figuraient dans l'historique (`Dockerfile` au commit `1da2ebb`, supprimé au commit `34cc059`). La reproductibilité du **build** n'est donc pas démontrable depuis le dépôt seul ; seule l'image publiée est reproductible par son digest. |
| 2 | Licence autorisant l'usage (open source, domaine public, développement propre) | `LICENSE` à la racine : licence MIT, copyright 2026 EwennAnsquer ; l'application a été ajoutée au dépôt par le groupe (commit `a983fc7`, « Add Quinzo App ») ; le `package.json` historique (`1da2ebb`) est `"private": true` et ne déclare pas de champ `license` ; dépendances historiques open source (Express, Socket.IO, `@socket.io/redis-adapter`, ioredis, qrcode) ; le chart documente Valkey sous licence BSD (`flux/apps/quinzo/chart/README.md`) | **Satisfaite au titre du développement propre et de la licence MIT du dépôt.** Limite de traçabilité : il n'existe pas de fichier de licence propre à l'application dans l'arbre courant, puisque les sources n'y sont plus ; la preuve repose sur le dépôt et son historique. |
| 3 | État persistant (base de données ou volume) | État de partie, sessions d'administration et thèmes dans Redis (Valkey) avec AOF (`appendfsync everysec`, commentaires de `values.yaml`) et PVC Longhorn de 1 Gi (`templates/redis.yaml`, `templates/pvc.yaml`) ; le mode sans Redis conserve les thèmes sur un volume ; Redis Quinzo figure dans les volumes sauvegardés par le RecurringJob Longhorn `daily-backup` (14 backups, `docs/sauvegardes-restauration.md`) | **Satisfaite.** En mode multi-réplicas, Redis est le point unique de défaillance (pas de Sentinel, pas de PDB) : perte du pod = parties en cours interrompues, RPO ≤ 1 s par l'AOF ; perte du volume = RPO ≤ 24 h par la sauvegarde quotidienne. C'est une **limite assumée** documentée dans le chart. |
| 4 | Point d'intégration d'authentification (OIDC, SAML ou LDAP) | L'Ingress de `flux/apps/quinzo/helmrelease.yml` porte le middleware `authelia-system-forwardauth-authelia@kubernetescrd` en plus des en-têtes de sécurité ; Authelia s'authentifie sur l'annuaire LDAP lldap (`flux/infrastructure/controllers/authelia/helmrelease.yml`, backend `lldap`) ; les règles d'accès Authelia protègent `/host` et `/editor` pour le groupe `admin`, le reste de Quinzo en `one_factor` | **Satisfaite par délégation au reverse proxy**, expressément autorisée par le sujet (« Une délégation de l'authentification au reverse proxy est possible si nécessaire »). Nuance importante : Quinzo n'implémente **pas** lui-même OIDC/SAML/LDAP. Le client OIDC `kubernetes` d'Authelia sert l'API Kubernetes, pas l'application. La connexion locale de l'application (`admin.enabled`) existe mais reste désactivée par défaut et n'est pas activée dans le HelmRelease. |
| 5 | Au moins 2 profils d'usage distincts | Profil **joueur** : page d'accueil, code de partie, pseudo/avatar, réponses ; profil **hôte / administration** : écran hôte `/host` et éditeur de thèmes `/editor`. Authelia réserve `/host` et `/editor` au groupe `admin` (règle `subject: group:admin`, suivie d'une règle `deny` sur ces mêmes chemins) tandis que le reste du site est accessible en `one_factor` à tout compte authentifié ; l'application offre en plus un mot de passe admin optionnel (hash scrypt, sessions dans Redis) | **Satisfaite**, mais la séparation des deux profils est portée par le reverse proxy et l'annuaire, pas par un modèle de rôles interne à l'application. Limite : un pod du même namespace peut joindre le Service sans passer par Traefik (la NetworkPolicy du chart autorise aussi les pods du namespace pour les tests Helm) ; l'isolation repose donc sur le RBAC du namespace et sur le fait que les utilisateurs n'ont pas d'accès direct aux pods. |
| 6 | Exposable en HTTP/HTTPS derrière un reverse proxy, poids raisonnable (2 vCPU / 4 Go) | Ingress Traefik avec TLS Let's Encrypt via le certificat wildcard par défaut (`TLSStore` de `traefik-system`, géré par cert-manager), redirection HTTP→HTTPS forcée par Traefik ; WebSocket et sessions collantes configurés (`sticky.enabled: true`, cookie et `sessionAffinity: ClientIP`) ; ressources demandées : 2 réplicas × (50m CPU, 96 Mi) + Redis (25m CPU, 32 Mi), soit **125m CPU et 224 Mi de requêtes** au total, limites mémoire 256 Mi (appli) et 128 Mi (Redis) | **Satisfaite sur le dimensionnement déclaré** (environ 6 % des 2 vCPU et 5,5 % des 4 Gio en requêtes). Aucune mesure de charge réelle ni test de montée en charge n'est présent dans le dépôt : le « poids raisonnable » est un **fait de configuration**, pas une mesure. |
| 7 | Aucune dépendance à un service tiers propriétaire (SaaS payant, API non réplicable, composant GPU) | Dépendances d'exécution open source (Node.js, Express, Socket.IO, ioredis, qrcode d'après le `package.json` historique ; Valkey BSD pour l'état) ; génération du QR code localement ; aucun appel à un SaaS, aucune API propriétaire, aucun GPU dans le chart ni dans les manifests | **Satisfaite pour l'exécution de l'application.** Nuance : la chaîne d'exploitation dépend de services externes non propriétaires mais non maîtrisés (Docker Hub pour tirer l'image, Let's Encrypt et l'API OVH pour les certificats, DNS interne pour résoudre ces noms). Le chart documente l'import hors ligne de l'image (`k3s ctr images import -`) pour le cas d'un cluster sans registre. |

## 3. Options de conception documentées

### 3.1 Ce qui a été étudié pour l'architecture multi-réplicas

Un document d'architecture (`docs/ARCHITECTURE.md`) a existé dans l'historique
au commit `1da2ebb` (retiré de l'arbre au commit `34cc059`, comme les sources).
Il compare explicitement trois options pour tenir la répartition de charge et la
continuité :

| Option | Avantage | Inconvénient | Retenue |
|---|---|---|---|
| Rester à 1 réplica | Simple, aucun code à changer | Pas de haute disponibilité ni de répartition réelle | Non |
| Lancer 2 instances indépendantes | Aucun changement de code | Deux parties séparées : ce n'est pas la répartition d'une même application | Non |
| État dans Redis + adaptateur Socket.IO + sessions collantes | Réplicas interchangeables, bascule du leader, mises à jour sans coupure | Complexité accrue, dépendance Redis | Oui |

Les justifications techniques de ce choix sont vérifiables dans le code et le
chart actuels : Redis porte l'état, les sessions et les thèmes ; l'adaptateur
Redis relaie les messages entre pods ; un bail de leader dans Redis pilote les
échéances ; l'Ingress pose un cookie d'affinité. Le compromis est explicite :
Redis est une dépendance supplémentaire et un point unique de défaillance en
configuration par défaut (le chart prévoit `externalRedis.url` pour un Redis
externe ou managé).

### 3.2 Ce qui n'est pas documenté

Le dépôt ne contient **aucune comparaison avec d'autres applicatifs** : pas de
liste de candidats, pas de benchmark de poids ou de fonctionnalités, pas de
matrice de notation. Il n'existe pas non plus de document comparant Quinzo à
une solution tierce. Le choix est donc présenté comme un **arbitrage a
posteriori** : Quinzo est retenu parce qu'il satisfait les sept conditions avec
les compromis listés ci-dessous, et parce que le groupe en maîtrise le
développement (option « applicatif développé par vos soins »), et non parce
qu'une alternative applicative aurait été mesurée puis écartée. Toute
affirmation contraire serait non étayée.

## 4. Compromis acceptés et limites assumées

1. **Chaîne de build hors dépôt.** L'image est construite et publiée hors du
   dépôt actuel (`azby/smb-111:1.0.1` sur Docker Hub) et épinglée par digest.
   Le digest garantit que le cluster exécute toujours le même contenu, mais ne
   prouve pas que ce contenu est reconstruit à partir des sources versionnées.
   La procédure de publication (bump `appVersion` et digest ensemble) est
   documentée dans `flux/apps/quinzo/chart/README.md`.
2. **Redis mono-réplica.** Pas de Sentinel ni de réplication applicative : la
   continuité dépend de la rapidité de redémarrage du pod et de la sauvegarde
   quotidienne. Acceptable pour un quiz entre membres ; pas pour une charge
   critique. L'AOF limite la perte à environ une seconde d'écritures.
3. **Verrou global.** Les écritures sur l'état sont sérialisées par un verrou
   Redis unique. Le document d'architecture historique l'estime suffisant pour
   50 joueurs par partie et inadapté à des milliers de parties simultanées.
4. **Authentification déléguée.** La protection dépend de la disponibilité
   d'Authelia et de lldap ; une panne du portail bloque l'accès à l'application.
   Le compte administrateur local de l'application n'est pas activé dans le
   HelmRelease : la seule barrière est le ForwardAuth.
5. **Sessions collantes et horloges.** Le repli en long-polling exige le cookie
   d'affinité ; les échéances reposent sur des horodatages, donc sur des
   horloges de nœuds synchronisées (NTP), non vérifiées par ce dépôt.
6. **Poids non mesuré.** Les requêtes et limites sont des valeurs de chart,
   pas le résultat d'une campagne de mesure. L'hypothèse « tient sur 2 vCPU /
   4 Go » reste à confirmer par une observation de consommation réelle.
7. **Dépendances d'exposition.** Docker Hub, Let's Encrypt et l'API OVH sont
   des services tiers non propriétaires, nécessaires à l'approvisionnement de
   l'image et des certificats mais pas au fonctionnement interne d'une partie.

## 5. Hypothèses restant à confirmer

- **Charge cible** : `maxPlayers: 50` est une valeur par défaut du chart ;
  la charge réellement attendue et le comportement au-delà ne sont pas
  documentés dans l'arbre courant.
- **Licence de l'image publiée** : la licence MIT du dépôt est établie, mais
  l'image Docker Hub n'a pas de fichier de licence associé dans le dépôt.
- **Reconstruction de l'image** : à ce jour, un tiers ne peut pas reconstruire
  `1.0.1` à partir du dépôt seul ; il faut soit restaurer les sources et le
  `Dockerfile`, soit considérer le digest comme l'unique référence.
- **Accès direct au Service** : l'absence de contournement du ForwardAuth par
  un pod du namespace `quinzo` repose sur le RBAC et les pratiques
  d'exploitation, non sur une NetworkPolicy qui interdirait l'intra-namespace.

## 6. Conclusion

Le choix de Quinzo est défendable au regard du §1.1 : les sept conditions sont
couvertes par des éléments vérifiables du dépôt, avec deux réserves explicites
(l'authentification est déléguée à Authelia en ForwardAuth, et la chaîne de
build de l'image n'est pas dans l'arbre courant) et des compromis d'architecture
assumés (Redis unique, verrou global, absence de mesure de charge). Cette note
constitue la matière de la note de choix (EXG REN 02) à reprendre dans le
rapport PDF ; les références de fichiers et de commits permettent de la vérifier
ligne à ligne.
