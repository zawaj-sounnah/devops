# Déploiements sans coupure

Un `git push` sur `develop` construit l'image, puis `deploy-rolling.yaml` met le service à
jour : la nouvelle version démarre à côté de l'ancienne, doit devenir saine, reçoit le
trafic, et seulement ensuite l'ancienne s'arrête. Si la nouvelle ne démarre pas,
l'ancienne reste en ligne et le workflow passe en rouge.

| Fichier | Rôle |
|---|---|
| `scripts/rolling-deploy.sh` | Le déploiement, exécuté sur le serveur via SSH |
| `.github/workflows/deploy-rolling.yaml` | Workflow partagé appelé par chaque dépôt |
| `scripts/watchdog.sh` | Relance automatique des services bloqués |
| `server/docker-compose.override.yaml` | Healthchecks et réglages, fusionnés avec le `docker-compose.yaml` du serveur |
| `server/prepare-server.sh` | Préparation d'un serveur, une seule fois |

`payment` est en `stop-first` (courte coupure) : ses tâches planifiées, dont le débit des
cartes, n'ont pas de verrou partagé. Ne pas le passer en `rolling` avant d'en avoir ajouté.

## Préparer un nouveau serveur (ex. la production)

Prérequis : Docker ≥ 25, Compose ≥ 2.24. Vérifier d'abord que les noms de services, les
ports et l'adresse `/health` de chaque image correspondent à l'override.

1. Lancer `prepare-server.sh` (commande en tête du fichier), puis attendre 6 minutes.
2. `rolling-deploy.sh authentification --no-pull` : à faire AVANT Traefik, qui a besoin de
   la nouvelle route d'authentification. Ne passer à l'étape 3 que si la commande finit par
   « ✅ » : sinon toutes les adresses protégées répondent 404.
3. `docker compose up -d --no-deps traefik` : coupure de quelques secondes, une seule fois.
4. `rolling-deploy.sh <service> --no-pull` pour chaque autre service
   (`--strategy stop-first` pour `payment`).

5. Installer la relance automatique (ci-dessous).

Le premier passage de chaque service peut provoquer une micro-coupure : l'ancien conteneur
n'a pas encore de healthcheck, donc pas de sortie progressive du trafic.

## Relance automatique

Chaque minute, `watchdog.sh` relance un service allumé mais bloqué depuis 2 minutes
(environ 7 minutes après un redémarrage du serveur, démarrage compris). Il ne fait rien
pendant un déploiement ni si Kafka est en panne, et s'arrête après 3 relances par heure.

Installation, sur le serveur :

```bash
mkdir -p ~/scripts/crons   # puis y copier watchdog.sh
(crontab -l; echo '* * * * * /bin/bash $HOME/scripts/crons/watchdog.sh') | crontab -
```

Journal : `~/.zs-watchdog/watchdog.log`. Pour l'arrêter : retirer la ligne avec `crontab -e`.

## Au quotidien

Les conteneurs s'appellent `zs-<service>-<numéro>` et le numéro change à chaque
déploiement. Utiliser le nom du service : `docker compose logs -f chat`.

## Revenir en arrière

Supprimer `docker-compose.override.yaml`, restaurer `traefik.yaml` depuis
`backups/rolling-<date>/`, puis `docker compose up -d`.
