#!/usr/bin/env bash
# ============================================================================
# rolling-deploy.sh — met à jour UN service docker compose sans coupure.
#
# S'exécute sur le serveur. La CI l'envoie par SSH (rien à installer) :
#   ssh serveur 'bash -s -- <service> --project-dir /home/abou/zs' < rolling-deploy.sh
#
# Stratégies :
#   rolling (défaut)  nouvelle instance -> saine -> l'ancienne sort de Traefik
#                     -> l'ancienne s'arrête. Échec : l'ancienne reste en ligne.
#   stop-first        l'ancienne s'arrête AVANT la nouvelle (courte coupure). Pour
#                     les services qui ne supportent pas deux instances (payment).
#                     Échec : l'image précédente est relancée.
#
# Prérequis : healthcheck sur le service et, en rolling, ni container_name ni port
# publié (cf. server/docker-compose.override.yaml).
# ============================================================================
set -Eeuo pipefail
# Une connexion SSH perdue ne doit pas laisser un déploiement à moitié fait.
trap '' HUP PIPE

SERVICE=""
STRATEGY="rolling"
PROJECT_DIR="$PWD"
PULL=1
HEALTH_TIMEOUT=300   # attente max. de la nouvelle instance (s)
DRAIN_TIMEOUT=60     # attente max. de la sortie du trafic de l'ancienne (s)
SETTLE=5             # délai de prise en compte par Traefik + requêtes en cours (s)
STOP_TIMEOUT=30      # arrêt propre avant SIGKILL (s)
MAX_RESTARTS=3

log() { echo "[$(date +%H:%M:%S)] $*" 2>/dev/null || true; }
die() { log "❌ $*"; exit 1; }

containers() { docker compose ps -aq "$SERVICE"; }
state()      { docker inspect -f '{{.State.Status}}' "$1" 2>/dev/null || echo absent; }
health()     { docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$1" 2>/dev/null || echo absent; }
restarts()   { docker inspect -f '{{.RestartCount}}' "$1" 2>/dev/null || echo 99; }

wait_healthy() {
  local id=$1 deadline=$((SECONDS + HEALTH_TIMEOUT)) h
  while ((SECONDS < deadline)); do
    h=$(health "$id")
    case "$h" in
      healthy) return 0 ;;
      none)    log "Aucun healthcheck défini pour $SERVICE."; return 1 ;;
      absent)  log "La nouvelle instance a disparu."; return 1 ;;
    esac
    if (($(restarts "$id") >= MAX_RESTARTS)); then
      log "La nouvelle instance redémarre en boucle."; return 1
    fi
    if [[ $(state "$id") == exited ]]; then
      log "La nouvelle instance s'est arrêtée."; return 1
    fi
    sleep 2
  done
  log "Toujours pas saine après ${HEALTH_TIMEOUT}s."
  return 1
}

show_logs() {
  log "--- derniers logs de la nouvelle instance ---"
  docker logs --tail 40 "$1" 2>&1 | cut -c1-300 || true
  log "---------------------------------------------"
}

# Fait échouer le healthcheck : Traefik n'envoie plus de requêtes, mais celles en
# cours se terminent.
drain() {
  local id=$1 deadline=$((SECONDS + DRAIN_TIMEOUT))
  [[ $(health "$id") == healthy ]] || return 0
  docker exec "$id" touch /tmp/drain || return 0
  while ((SECONDS < deadline)); do
    [[ $(health "$id") == healthy ]] || break
    sleep 1
  done
  sleep "$SETTLE"
}

undrain() { docker exec "$1" rm -f /tmp/drain 2>/dev/null || true; }

# Le tag (:develop / :latest) doit redésigner l'image qui fonctionne.
restore_tag() {
  if [[ -n "${OLD_IMAGE:-}" && -n "${IMAGE_REF:-}" ]]; then
    docker tag "$OLD_IMAGE" "$IMAGE_REF" || true
  fi
}

remember_current() {
  OLD_IMAGE=$(docker inspect -f '{{.Image}}' "$1")
  IMAGE_REF=$(docker inspect -f '{{.Config.Image}}' "$1")
}

rolling() {
  local -a old=()
  local id new="" total
  # Restes arrêtés d'un déploiement interrompu : compose les relancerait.
  for id in $(containers); do
    case "$(state "$id")" in
      exited|created|dead) docker rm "$id" >/dev/null; log "Ancien conteneur arrêté supprimé." ;;
      *) old+=("$id") ;;
    esac
  done

  # Référence de retour arrière : de préférence une instance saine.
  for id in ${old[@]+"${old[@]}"}; do
    remember_current "$id"
    [[ $(health "$id") == healthy ]] && break
  done

  if ((PULL)); then log "Téléchargement de l'image…"; docker compose pull -q "$SERVICE"; fi

  total=$((${#old[@]} + 1))
  log "Démarrage de la nouvelle instance (${#old[@]} en place)…"
  if ! docker compose up -d --no-deps --no-recreate --scale "$SERVICE=$total" "$SERVICE"; then
    for id in $(containers); do
      [[ " ${old[*]-} " == *" $id "* ]] || docker rm -f "$id" >/dev/null
    done
    restore_tag; die "La nouvelle instance n'a pas pu être créée. L'ancienne reste en ligne."
  fi
  for id in $(containers); do
    [[ " ${old[*]-} " == *" $id "* ]] || new=$id
  done
  [[ -n $new ]] || die "Nouvelle instance introuvable."

  if ! wait_healthy "$new"; then
    show_logs "$new"
    docker rm -f "$new" >/dev/null
    restore_tag
    die "Déploiement annulé. L'ancienne version de $SERVICE est restée en place."
  fi
  log "Nouvelle instance saine."
  sleep "$SETTLE"

  for id in ${old[@]+"${old[@]}"}; do
    log "Retrait de l'ancienne instance du trafic…"
    drain "$id"
    if [[ $(health "$new") != healthy ]]; then
      undrain "$id"
      show_logs "$new"
      docker rm -f "$new" >/dev/null
      restore_tag
      die "La nouvelle instance est tombée. L'ancienne est remise en ligne."
    fi
    docker stop -t "$STOP_TIMEOUT" "$id" >/dev/null
    docker rm "$id" >/dev/null
    log "Ancienne instance arrêtée."
  done
}

stop_first() {
  local id new
  id=$(containers | head -n1)
  [[ -z $id ]] || remember_current "$id"
  if ((PULL)); then log "Téléchargement de l'image…"; docker compose pull -q "$SERVICE"; fi
  log "Remplacement de l'instance (courte coupure)…"
  docker compose up -d --no-deps --force-recreate -t "$STOP_TIMEOUT" "$SERVICE" || true
  new=$(containers | head -n1)
  if [[ -z $new ]] || ! wait_healthy "$new"; then
    [[ -z $new ]] || show_logs "$new"
    [[ -n "${OLD_IMAGE:-}" ]] || die "Échec, et aucune version précédente à relancer."
    log "Retour à l'image précédente…"
    restore_tag
    docker compose up -d --no-deps --force-recreate -t "$STOP_TIMEOUT" "$SERVICE"
    new=$(containers | head -n1)
    wait_healthy "$new" || die "Échec, et l'image précédente ne redevient pas saine : intervention requise."
    die "Déploiement annulé. La version précédente de $SERVICE est relancée."
  fi
}

main() {
  while (($#)); do
    case "$1" in
      --strategy)    STRATEGY=$2; shift 2 ;;
      --project-dir) PROJECT_DIR=$2; shift 2 ;;
      --no-pull)     PULL=0; shift ;;
      -*)            die "Option inconnue : $1" ;;
      *)             SERVICE=$1; shift ;;
    esac
  done
  [[ -n $SERVICE ]] || die "Usage : rolling-deploy.sh <service> [--strategy rolling|stop-first] [--project-dir DIR] [--no-pull]"
  cd "$PROJECT_DIR"
  # Pas de « compose | grep -q » : avec pipefail, grep qui sort tôt ferait échouer compose (SIGPIPE).
  local services
  services=$(docker compose config --services 2>/dev/null) || die "Configuration Docker Compose invalide"
  grep -qx -- "$SERVICE" <<<"$services" || die "Service inconnu : $SERVICE"

  # Un seul service à la fois sur le serveur (mémoire, rééquilibrages Kafka).
  exec 9>"$HOME/.zs-deploy.lock"
  flock -n 9 || { log "Un autre déploiement est en cours, attente…"; flock -w 1500 9 || die "Verrou toujours pris après 25 min."; }

  log "▶ $SERVICE ($STRATEGY)"
  case "$STRATEGY" in
    rolling)    rolling ;;
    stop-first) stop_first ;;
    *)          die "Stratégie inconnue : $STRATEGY" ;;
  esac
  log "✅ $SERVICE est à jour."
}

# </dev/null : le script arrive par stdin, aucune commande ne doit le consommer.
main "$@" </dev/null
exit 0
