#!/usr/bin/env bash
# run.sh: re-run this article's tests. See the README's "Re-run" section.
#   run.sh list                 scenarios, what each changes, how long it takes
#   run.sh check                read-only preflight: tools, env, credentials, versions
#   run.sh <scenario> [--yes]   one scenario; --yes is required for scenarios that change shared state
#   run.sh all [--yes]          every scenario
# Results: repro/results/<date>-<scenario>/{run.log,summary.txt}. Verdict: PASS, CHANGED or ERROR.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
[[ -f $HERE/env ]] || { echo "ERROR: copy env.example to env and fill it in"; exit 2; }
# shellcheck source=/dev/null
source "$HERE/env"

# ---------------------------------------------------------------- framework (keep as is)
OUT= OBS=0 DIFF=0
CLEANUP=()
log()     { echo "$(date -u +%H:%M:%SZ) $*" | tee -a "$OUT/run.log"; }
mask()    { sed -E 's/[A-Za-z0-9+\/_=-]{24,}/<masked>/g'; }          # pipe anything that might carry a secret
fp()      { echo "len $(wc -c < "$1") tail $(tail -c3 "$1") sha $(sha256sum < "$1" | cut -c1-12)"; }  # a secret file, safely
need()    { for v; do [[ -n ${!v:-} ]] || { echo "ERROR: $v is empty in env"; exit 2; }; done; }
on_exit() { CLEANUP+=("$*"); }                                    # registered undo steps run in reverse, even on failure
expect()  { # expect "<what>" "<expected>" "<observed>"
  OBS=$((OBS+1)); if [[ $2 == "$3" ]]; then r=ok; else r=DIFF; DIFF=$((DIFF+1)); fi
  printf '%-4s %s: expected %s, observed %s\n' "$r" "$1" "$2" "$3" | tee -a "$OUT/summary.txt" | tee -a "$OUT/run.log"; }
cleanup() { local i; for ((i=${#CLEANUP[@]}-1; i>=0; i--)); do log "cleanup: ${CLEANUP[i]}"; eval "${CLEANUP[i]}" 2>&1 | mask | tee -a "$OUT/run.log"; done; CLEANUP=(); }
start()   { # start <scenario>
  local d=$HERE/results/$(date -u +%F) s=; for s in "" -b -c -d -e -f -g -h; do [[ -e $d$s-$1 ]] || break; done
  OUT=$d$s-$1; mkdir -p "$OUT"; chmod 700 "$OUT"; : > "$OUT/summary.txt"; OBS=0 DIFF=0
  { echo "scenario: $1"; echo "date: $(date -u +%FT%TZ)"; versions; } >> "$OUT/summary.txt"; trap 'cleanup; finish ERROR' EXIT; }
finish()  { trap - EXIT; cleanup
  local v=${1:-}; [[ -n $v ]] || { ((OBS == 0)) && v=ERROR || { ((DIFF)) && v=CHANGED || v=PASS; }; }
  echo "verdict: $v ($OBS observations, $DIFF differ)" | tee -a "$OUT/summary.txt"; echo "results: $OUT"; }
guard()   { [[ " ${ARGS[*]:-} " == *" --yes "* ]] || { echo "ERROR: $1 changes shared state ($2); re-run with --yes"; exit 2; }; }

# ---------------------------------------------------------------- article-specific
# Every scenario runs the case matrix in tests/cases.sh through tests/e2e.sh against an already deployed webhook (see the
# README's Deploy sections) and compares each case's outcome with the Findings. Outcomes: blocked (446 from the guardrail),
# edge (403 "error code: 1000" from the SaaS edge, before the gateway), passed (anything else: the guardrail let it through;
# without BEARER_FILE the provider then answers 401, which still counts as passed).
cd "$HERE/.." || exit 2
RUNID=$(date -u +%m%d%H%M%S)-$$
PREFIX=kbp-$RUNID-wh
STATE_DIR=$HOME/.local/state/aigw-webhook-guardrail/$PREFIX

versions() {
  echo "repo commit: $(git rev-parse --short HEAD 2>/dev/null || echo none)"
  echo "airs-cli: $(airs-cli --version 2>/dev/null | head -1 || echo unknown)"
  if [[ -n ${GATEWAY_NAMESPACE:-} && -n ${GATEWAY_DEPLOYMENT:-} ]]; then
    echo "aigw-image: $(kubectl ${KUBE_CONTEXT:+--context "$KUBE_CONTEXT"} -n "$GATEWAY_NAMESPACE" get deploy "$GATEWAY_DEPLOYMENT" \
      -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null | sed 's/.*://' || echo unknown)"
  else echo "aigw-image: unknown (GATEWAY_NAMESPACE/GATEWAY_DEPLOYMENT not set; SaaS exposes none)"; fi; }

check() {
  need WS TSG CLIENT_IP
  for t in airs-cli jq curl terraform; do command -v "$t" >/dev/null || { echo "ERROR: $t not installed"; exit 2; }; done
  airs-cli --quiet aigateway workspaces get "$WS" --output json 2>/dev/null | jq -e .id >/dev/null \
    || { echo "ERROR: airs-cli can't read workspace $WS (tenant selected? airs-cli doctor)"; exit 2; }
  echo "workspace $WS: found"
  if url=$(terraform -chdir=infra output -raw webhook_url 2>/dev/null) && [[ -n $url ]]; then
    code=$(curl -s -o /dev/null -w '%{http_code}' -m 10 -X POST "$url" -d '{}')
    echo "lambda webhook: unauthenticated POST -> $code (expect 401)"
    command -v aws >/dev/null || echo "WARN: aws CLI missing: the down/up cases of the lambda scenarios need it"
  else echo "lambda webhook: not deployed (saas-lambda and hybrid-lambda need terraform -chdir=infra apply)"; fi
  case ${CONTAINER:-k8s} in
    k8s) if kubectl ${KUBE_CONTEXT:+--context "$KUBE_CONTEXT"} -n "${K8S_NAMESPACE:-default}" get deploy "${NAME:-aigw-webhook-guardrail}" \
            >/dev/null 2>&1; then echo "k8s webhook: deployed"; else echo "k8s webhook: not found (hybrid-container needs k8s/webhook.sh deploy)"; fi ;;
    docker) if docker inspect "${NAME:-aigw-webhook-guardrail}" >/dev/null 2>&1; then echo "docker webhook: running"
            else echo "docker webhook: not found (hybrid-container needs docker/webhook.sh deploy)"; fi ;;
  esac
  versions; echo "check: ok"; }

outcome() { # outcome <code> <hook verdicts>
  case $1 in 446) echo blocked ;; 403) [[ -z $2 ]] && echo edge || echo passed ;; *) echo passed ;; esac; }

# run_matrix <gw url> <target> <ip header> <trusted hops> <expected table>
run_matrix() {
  local gw=$1 target=$2 iph=$3 hops=$4 table=$5 label exp got line
  WS_ID=$(airs-cli --quiet aigateway workspaces get "$WS" --output json | jq -r .id)
  [[ -n $WS_ID && $WS_ID != null ]] || { log "ERROR: workspace $WS not found"; return 1; }
  export GW_URL=$gw TARGET=$target PREFIX STATE=$STATE_DIR RUN=$PREFIX IP_HEADER=$iph TRUSTED_HOPS=$hops WS_ID TSG
  export CLIENT_IP CLIENT_CIDR=${CLIENT_CIDR:-$CLIENT_IP/32} K8S_NAMESPACE=${K8S_NAMESPACE:-default} KUBE_CONTEXT=${KUBE_CONTEXT:-}
  export UPSTREAM_HOST=${UPSTREAM_HOST:-}
  [[ -n ${BEARER_FILE:-} ]] && { BEARER=$(cat "$BEARER_FILE"); export BEARER; log "bearer: $(fp "$BEARER_FILE")"; }
  log "run $PREFIX: target $target, gateway $gw, ip header $iph, trusted_hops $hops"
  on_exit "rm -rf '$STATE_DIR'"
  on_exit "bash tests/e2e.sh teardown"
  bash tests/e2e.sh wire 2>&1 | mask | tee -a "$OUT/run.log"
  on_exit "bash tests/e2e.sh policy reset >/dev/null"
  [[ $target == lambda ]] && on_exit "bash tests/e2e.sh up >/dev/null 2>&1 || true"
  OUT=$OUT/cases bash tests/cases.sh all 2>&1 | mask >> "$OUT/run.log"
  while read -r label exp; do
    [[ -z $label || $label == \#* ]] && continue
    line=$(cat "$OUT"/cases/cases-*.tsv 2>/dev/null | awk -F'\t' -v l="$label" '$1==l' | tail -1)
    if [[ -z $line ]]; then got=missing; else got=$(outcome "$(cut -f3 <<<"$line")" "$(cut -f4 <<<"$line")"); fi
    expect "$label" "$exp" "$got"
  done <<<"$table"
  bash tests/e2e.sh logs 60m 2>&1 | mask > "$OUT/webhook.log" || true; }

# Expected outcomes, from the Findings (SaaS 2026-10-12, hybrid 2026-10-12 and 2026-10-13)
SAAS='allowed passed
header-deny blocked
header-other passed
spoof-x-forwarded-for passed
spoof-true-client-ip passed
spoof-x-real-ip passed
spoof-cf-connecting-ip edge
spoof-allowed edge
open-allowed passed
open-header-deny blocked
deny blocked
open-deny blocked
deny-spoof edge
notallowed blocked
notallowed-spoof edge
down blocked
open-down passed
open-down-header-deny passed
after-up passed'
HYBRID_LAMBDA=$(sed -e 's/^spoof-x-forwarded-for .*/spoof-x-forwarded-for blocked/' -e 's/^spoof-cf-connecting-ip .*/spoof-cf-connecting-ip passed/' \
  -e 's/^spoof-allowed .*/spoof-allowed passed/' -e 's/^deny-spoof .*/deny-spoof passed/' -e 's/^notallowed-spoof .*/notallowed-spoof passed/' <<<"$SAAS")
HYBRID_CONTAINER=$(sed -e 's/^spoof-cf-connecting-ip .*/spoof-cf-connecting-ip passed/' -e 's/^spoof-allowed .*/spoof-allowed passed/' \
  -e 's/^deny-spoof .*/deny-spoof blocked/' -e 's/^notallowed-spoof .*/notallowed-spoof blocked/' <<<"$SAAS")

SCENARIOS=(saas-lambda hybrid-container hybrid-lambda)
describe_saas-lambda() { echo "saas-lambda: SaaS gateway, webhook on the Lambda Function URL (ip header cf-connecting-ip): allow, deny, header rules, spoofed IP headers, webhook down with failOnError true/false. Changes: creates and deletes $PREFIX-* guardrails, configs, keys in WS; rewrites the Lambda's policy and sets its reserved concurrency to 0 for a minute, both restored. Needs --yes. About 5 min."; }
describe_hybrid-container() { echo "hybrid-container: hybrid gateway, webhook in a container (CONTAINER=k8s|docker; x-forwarded-for, trusted_hops 1): the same cases; a spoofed x-forwarded-for must not bypass IP rules. Changes: tenant objects as above; the container's policy, and it is scaled down and up. Needs --yes. About 6 min."; }
describe_hybrid-lambda() { echo "hybrid-lambda: hybrid gateway, webhook on the Lambda Function URL (x-forwarded-for, trusted_hops 0): shows the spoofing gap (deny-spoof and notallowed-spoof pass). Changes: as saas-lambda. Needs --yes. About 5 min."; }
scenario_saas-lambda() {
  guard saas-lambda "tenant objects, the Lambda's policy and concurrency"; need WS TSG CLIENT_IP SAAS_GW_URL
  start saas-lambda; run_matrix "$SAAS_GW_URL" lambda cf-connecting-ip 0 "$SAAS"; finish; }
scenario_hybrid-container() {
  guard hybrid-container "tenant objects, the webhook container"; need WS TSG CLIENT_IP HYBRID_GW_URL
  start hybrid-container; run_matrix "$HYBRID_GW_URL" "${CONTAINER:-k8s}" x-forwarded-for 1 "$HYBRID_CONTAINER"; finish; }
scenario_hybrid-lambda() {
  guard hybrid-lambda "tenant objects, the Lambda's policy and concurrency"; need WS TSG CLIENT_IP HYBRID_GW_URL
  start hybrid-lambda; run_matrix "$HYBRID_GW_URL" lambda x-forwarded-for 0 "$HYBRID_LAMBDA"; finish; }

# ---------------------------------------------------------------- dispatch (keep as is)
cmd=${1:-list}; shift || true; ARGS=("$@")
case $cmd in
  list)  for s in "${SCENARIOS[@]}"; do "describe_$s"; done ;;
  check) check ;;
  all)   for s in "${SCENARIOS[@]}"; do "scenario_$s"; done ;;
  *)     if declare -F "scenario_$cmd" >/dev/null; then "scenario_$cmd"; else sed -n '2,7p' "$0"; exit 2; fi ;;
esac
