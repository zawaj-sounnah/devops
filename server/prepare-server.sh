#!/usr/bin/env bash
# ============================================================================
# prepare-server.sh — prépare UN serveur aux déploiements sans coupure (une fois).
# Relançable sans risque. Ne redémarre AUCUN conteneur.
#
#   scp server/docker-compose.override.yaml serveur:/tmp/
#   ssh serveur 'bash -s -- /home/abou/zs /tmp/docker-compose.override.yaml' < server/prepare-server.sh
# ============================================================================
set -Eeuo pipefail

main() {
  local dir=${1:?dossier du projet} override=${2:?fichier override} backup regex n
  local -a topics
  cd "$dir"
  docker compose -f docker-compose.yaml -f "$override" config -q 2>/dev/null \
    || { echo "❌ L'override n'est pas compatible avec ce docker-compose.yaml."; exit 1; }

  backup="backups/rolling-$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$backup"
  cp -p docker-compose.yaml traefik.yaml "$backup/"
  [[ ! -f docker-compose.override.yaml ]] || cp -p docker-compose.override.yaml "$backup/"
  echo "Sauvegarde : $dir/$backup"

  # Entrée interne de Traefik (non publiée) pour la vérification des tokens.
  # « insecure » : garder les X-Forwarded-* posés par Traefik lui-même.
  if ! grep -qE '^  internal:' traefik.yaml; then
    sed -i '/^entryPoints:/a\  internal:\n    address: ":83"\n    forwardedHeaders:\n      insecure: true' traefik.yaml
    echo "traefik.yaml : entrée « internal » ajoutée."
  fi

  cp "$override" docker-compose.override.yaml
  docker compose config -q 2>/dev/null
  echo "Override installé."

  # Une instance Kafka ne reçoit les réponses que si elle possède une partition du
  # topic .reply : avec une seule partition, la 2e instance échouerait.
  mapfile -t topics < <(docker compose exec -T kafka-zawaj kafka-topics --bootstrap-server localhost:29092 --describe 2>/dev/null \
    | awk '/PartitionCount: 1[^0-9]/ && $2 ~ /\.reply$/ {print $2}')
  n=${#topics[@]}
  if ((n)); then
    # --topic accepte une expression régulière : un seul appel pour tous.
    regex=$(IFS='|'; echo "${topics[*]//./\\.}")
    docker compose exec -T kafka-zawaj kafka-topics --bootstrap-server localhost:29092 \
      --alter --topic "$regex" --partitions 3 2>/dev/null
  fi
  echo "Topics .reply passés à 3 partitions : $n"
  if ((n)); then echo "⏳ Attendre 6 minutes avant le premier déploiement (cache Kafka des services)."; fi
}

main "$@" </dev/null
exit 0
