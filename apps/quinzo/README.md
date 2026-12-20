# Quinzo — code source de l'application

Quinzo est un quiz multijoueur en réseau local : un écran hôte affiche les
questions, les joueurs répondent depuis leur navigateur ou leur téléphone.
Cette application est déployée dans le cluster derrière l'Ingress
`quinzo.smb-111.azby.fr`.

## Origine du code

Ces fichiers proviennent de l'historique Git du dépôt. Ils étaient stockés dans
`flux/apps/quinzo/chart/` et ont été supprimés de `HEAD` au commit `34cc059`
(« Moving HelmChart files in chart dir »). Ils sont restaurés **à l'identique**
depuis le parent de ce commit, `1da2ebb`, sans modification fonctionnelle.

N'ont pas été restaurés : `node_modules/`, l'ancien sous-chart `helm/quinzo/`
(remplacé par le chart Flux actuel), les lanceurs Windows `.bat` et les scripts
de confort propres à un poste de travail.

## Contenu

| Chemin | Rôle |
|---|---|
| `server.js` | point d'entrée Express + Socket.IO, API, pages hôte / éditeur / joueurs |
| `lib/` | logique de jeu, scoring, thèmes, persistance (mémoire ou Redis), authentification admin |
| `public/` | interface web (HTML, CSS, JavaScript) |
| `themes/` | 10 thèmes et leurs questions, embarqués dans l'image |
| `package.json` / `package-lock.json` | dépendances Node.js (Node >= 18) |
| `Dockerfile` / `.dockerignore` / `docker-entrypoint.sh` | image de production |
| `docs/ARCHITECTURE.md` | choix d'architecture (état dans Redis, multi-réplicas, leader) |

Les données de runtime (`/data` : thèmes personnalisés, `admin.json`) ne sont
**pas** versionnées. Aucun secret n'est présent dans ce répertoire : le mot de
passe administrateur et le mot de passe Redis sont fournis par Kubernetes
(Secret) ou par l'environnement au lancement.

## Image et déploiement

L'image publiée est `azby/smb-111:1.0.1` (Docker Hub). Elle est épinglée par
digest dans `flux/apps/quinzo/helmrelease.yml`, avec `appVersion: "1.0.1"` dans
le chart.

Construire l'image **depuis la racine du dépôt** (le contexte de build est
`apps/quinzo`, pas la racine) :

```bash
docker build -t azby/smb-111:1.0.1 apps/quinzo
docker push azby/smb-111:1.0.1
```

Sans registre, importer l'image sur chaque nœud k3s :

```bash
docker save azby/smb-111:1.0.1 | sudo k3s ctr images import -
```

Le déploiement est géré par le chart Helm
[`flux/apps/quinzo/chart`](../../flux/apps/quinzo/chart) via le `HelmRelease`
Flux (`flux/apps/quinzo/helmrelease.yml`). Voir le
[README du chart](../../flux/apps/quinzo/chart/README.md) pour les valeurs, le
mode multi-réplicas et Redis.

## Développement local

```bash
cd apps/quinzo
npm ci
npm start          # http://localhost:3000
```

Variables utiles : `PORT`, `DATA_DIR`, `PUBLIC_HOST`, `ADMIN_PASSWORD`,
`REDIS_URL`. Sans `REDIS_URL`, l'application fonctionne en mode une instance
avec un état en mémoire ; avec `REDIS_URL`, elle passe en mode multi-réplicas.
Le détail est décrit dans [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md).
