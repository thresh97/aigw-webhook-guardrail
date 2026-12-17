#!/usr/bin/env bash
# docker/webhook.sh: the webhook (webhook/server.py) as a Docker container on a stock python image (no image build), for a
# hybrid gateway running in Docker (for example with the airs-ai-gateway-docker installer). Run from the repo root.
# Not run against a gateway for this article (the tested container path is k8s/webhook.sh); same code, same rules.
#
#   bash docker/webhook.sh deploy [policy.tfvars]   # (re)create; policy defaults to infra/terraform.tfvars, else allow-all
#   bash docker/webhook.sh policy <file.tfvars>|reset   # recreate with another policy (same token)
#   bash docker/webhook.sh url | token              # what the guardrail needs (capture the token, don't print it)
#   bash docker/webhook.sh down | up                # stop (connection refused) | start again
#   bash docker/webhook.sh logs | delete
#
# Env: NAME (default aigw-webhook-guardrail), DOCKER_NETWORK (default airs-ai-gateway-docker_default: Compose's network for a default clone of github.com/PaloAltoNetworks/airs-ai-gateway-docker, i.e. <clone dir>_default; it must be the
# gateway's network), WEBHOOK_HOST (default $NAME.default.svc, a dot-separated alias on that network, the same shape as
# the in-cluster form), IMAGE (default python:3.12-slim), TOKEN_FILE (default ~/.local/state/aigw-webhook-guardrail/
# docker-<NAME>.token, mode 0600, created on first deploy).
# The gateway resolves the alias to a private address: put WEBHOOK_HOST in the gateway's TRUSTED_CUSTOM_HOSTS (to call it)
# and on the SCM egress allowlist (to save the guardrail); see article aigw-private-hosts.
set -euo pipefail
NAME=${NAME:-aigw-webhook-guardrail}
NET=${DOCKER_NETWORK:-airs-ai-gateway-docker_default}
WEBHOOK_HOST=${WEBHOOK_HOST:-$NAME.default.svc}
IMAGE=${IMAGE:-python:3.12-slim}
TOKEN_FILE=${TOKEN_FILE:-$HOME/.local/state/aigw-webhook-guardrail/docker-$NAME.token}

policy_json() {  # same conversion as k8s/webhook.sh: tfvars -> POLICY JSON with infra/variables.tf defaults
  local f=${1:-} d
  [ -z "$f" ] && [ -f infra/terraform.tfvars ] && f=infra/terraform.tfvars
  [ -z "$f" ] && { echo '{}'; return; }
  d=$(mktemp -d); cp infra/variables.tf "$d/"
  echo 'output "policy" { value = jsonencode(var.policy) }' > "$d/out.tf"
  terraform -chdir="$d" init -input=false -no-color >/dev/null
  terraform -chdir="$d" apply -input=false -auto-approve -no-color -var-file="$(realpath "$f")" >/dev/null
  terraform -chdir="$d" output -raw policy; rm -rf "$d"
}

case ${1:-} in
  deploy)
    mkdir -p "$(dirname "$TOKEN_FILE")"
    [ -s "$TOKEN_FILE" ] || (umask 077; head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 40 > "$TOKEN_FILE")
    POLICY=$(policy_json "${2:-}")
    docker rm -f "$NAME" >/dev/null 2>&1 || true
    # TOKEN and POLICY are passed by name from this shell's environment, so they don't show up in the process list.
    TOKEN=$(cat "$TOKEN_FILE") POLICY=$POLICY docker run -d --name "$NAME" --restart unless-stopped --network "$NET" \
      --network-alias "$NAME" --network-alias "$WEBHOOK_HOST" -v "$PWD/webhook:/app:ro" \
      -e PYTHONDONTWRITEBYTECODE=1 -e TOKEN -e POLICY --read-only --cap-drop ALL --user 65534:65534 \
      "$IMAGE" python -u /app/server.py >/dev/null
    for _ in $(seq 20); do
      docker exec "$NAME" python -c 'import urllib.request as u; u.urlopen("http://localhost:8080/healthz", timeout=2)' \
        >/dev/null 2>&1 && break; sleep 0.5
    done
    echo "webhook URL for the guardrail: http://$WEBHOOK_HOST:8080/" ;;
  policy) case ${2:?file or reset} in reset) "$0" deploy ;; *) "$0" deploy "$2" ;; esac ;;
  url) echo "http://$WEBHOOK_HOST:8080/" ;;
  token) cat "$TOKEN_FILE" ;;
  down) docker stop "$NAME" >/dev/null && echo down ;;
  up) docker start "$NAME" >/dev/null && echo up ;;
  logs) docker logs "$NAME" ;;
  delete) docker rm -f "$NAME"; rm -f "$TOKEN_FILE" ;;
  *) sed -n '2,17p' "$0"; exit 1 ;;
esac
