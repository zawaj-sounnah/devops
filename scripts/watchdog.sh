#!/usr/bin/env bash
# Relance les services bloqués : conteneur allumé mais « unhealthy » (ex. parti avant
# Kafka après un redémarrage du serveur). Docker, seul, ne relance pas dans ce cas.
# Lancé chaque minute par cron ; n'écrit dans son journal que lorsqu'il agit.
#
# Installation (sur le serveur, avec l'utilisateur qui déploie) : voir server/README.md
set -uo pipefail

PROJECT=${PROJECT:-zs}
SERVICES=" authentification profile chat notification parameters payment realtime-gateway content-query "
MIN_FAILURES=12      # échecs d'affilée avant d'agir (un toutes les 10 s : 2 min)
MAX_PER_HOUR=3       # au-delà, le problème n'est pas un simple blocage : on n'insiste pas
STATE="$HOME/.zs-watchdog"
LOG="$STATE/watchdog.log"

mkdir -p "$STATE"
log() { echo "$(date '+%F %T') $*" >>"$LOG"; }

# Même verrou que rolling-deploy.sh : ne jamais intervenir pendant un déploiement.
exec 9>"$HOME/.zs-deploy.lock"
flock -n 9 || exit 0

mapfile -t stuck < <(docker ps -q --filter "label=com.docker.compose.project=$PROJECT" --filter health=unhealthy)
((${#stuck[@]})) || exit 0

# Sans Kafka, relancer les services ne servirait à rien.
[[ -n $(docker ps -q --filter "label=com.docker.compose.project=$PROJECT" \
  --filter label=com.docker.compose.service=kafka-zawaj --filter health=healthy) ]] || exit 0

for id in "${stuck[@]}"; do
  read -r service failures < <(docker inspect -f \
    '{{index .Config.Labels "com.docker.compose.service"}} {{.State.Health.FailingStreak}}' "$id" 2>/dev/null) || continue
  [[ $SERVICES == *" $service "* ]] || continue
  ((failures >= MIN_FAILURES)) || continue

  # Relances de ce service pendant la dernière heure.
  history="$STATE/$service"
  now=$(date +%s)
  touch "$history"
  recent=$(awk -v min=$((now - 3600)) '$1 > min' "$history")
  count=$(grep -c . <<<"$recent")
  if ((count >= MAX_PER_HOUR)); then
    if [[ ! -e $history.stop ]]; then
      log "⛔ $service : toujours bloqué après $count relances en une heure. Intervention humaine requise."
      touch "$history.stop"
    fi
    continue
  fi
  rm -f "$history.stop"
  { [[ -z $recent ]] || echo "$recent"; echo "$now"; } >"$history"

  # Un déploiement interrompu peut laisser le marqueur de sortie du trafic.
  docker exec "$id" rm -f /tmp/drain 2>/dev/null
  if docker restart -t 30 "$id" >/dev/null 2>&1; then
    log "🔁 $service relancé ($failures contrôles de santé ratés d'affilée)."
  else
    log "❌ $service : la relance a échoué."
  fi
done
exit 0
