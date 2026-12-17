# aigw-webhook-guardrail

A bring-your-own webhook guardrail for the Prisma AIRS AI Gateway (Portkey-based; [webhook guardrail docs](https://portkey.ai/docs/integrations/guardrails/bring-your-own-guardrails)). It blocks requests based on metadata the built-in guardrails can't match: the client IP (CIDR allow and deny lists) and request headers (regex require or deny rules). It works on **LLM requests** and on **MCP tool calls**, on the **SaaS** and the **hybrid** gateway. It comes with a probe MCP server (`mcp/server.py`, with a `whoami` tool that returns the headers it received) for testing MCP guardrails. Tested between 2026-10-09 and 2026-12-09; see [Findings](#findings).

> **Disclaimer:** This is a simple, art-of-the-possible example of a bring-your-own guardrail. It is **not** an official Palo Alto Networks or Portkey project, it is **not** a recommended or supported production design, and it comes with **no support**. Use it at your own risk, under the [MIT License](LICENSE).

```
client ──► AI Gateway (SaaS or hybrid) ──► LLM provider / MCP server
               │ default.webhook check (beforeRequestHook, and afterRequestHook on MCP),
               │ static header x-guardrail-token, forwardHeaders: the client headers to judge
               ▼
         webhook (webhook/handler.py)  →  {"verdict": true|false}
```

## Which deploy path for which gateway

| Gateway | Where the webhook runs | Notes |
|---|---|---|
| **SaaS** | **Any public HTTPS endpoint**: AWS Lambda, Google Cloud Run, Azure Functions or Container Apps, or a publicly exposed container. Pick the platform you already use | A SaaS gateway runs outside your network, so there's no cluster to put the webhook next to: it must be able to reach the webhook over the internet. **AWS Lambda with a Function URL** (`infra/`, Terraform) is the worked example here only because of the author's familiarity with AWS; any public serverless or container platform works. The other platforms are **untested here**; `webhook/server.py` is the generic HTTP entry point for a container, and the handler is plain stdlib Python |
| **Hybrid** | **Container next to the gateway** (`k8s/webhook.sh` on Kubernetes, tested; `docker/webhook.sh` for a Docker install, not tested) | A private URL, and the only tested path where IP rules can't be spoofed behind a load balancer: the webhook gets the full `x-forwarded-for` chain and reads the entry your load balancer added (`trusted_hops`). Needs the webhook's host on the SCM egress allowlist (to save the guardrail) and in the gateway's `TRUSTED_CUSTOM_HOSTS` (to call it); see article `aigw-private-hosts` |
| Hybrid | A public endpoint also works | Tested with the Lambda Function URL on LLM requests (2026-10-12) and MCP tool calls (2026-10-14). Header rules are fine, but **IP rules can be spoofed** there: the Function URL keeps only the client-controlled leftmost `x-forwarded-for` entry (see [Findings](#hybrid-gateway-behind-an-alb)) |

| Path | What |
|---|---|
| `webhook/handler.py` | The webhook (Python stdlib only). Policy from env `POLICY`, gateway authentication with a shared token in `x-guardrail-token`, logs the headers it received (auth values redacted). Optional per-server MCP tool allowlist from the guardrail's static header `x-tool-policy` (see the docstring). `LOG_PAYLOAD=1` (`log_payload = true`) also logs the request and response objects (prompt and tool content; testing only) |
| `webhook/server.py` | The same handler as a plain HTTP server for containers. Unlike a Function URL it passes the full `x-forwarded-for` chain through |
| `infra/` | Terraform for the SaaS example: the Lambda, its Function URL, IAM, the log group and the token. `infra/mcp.tf`: the probe MCP server as a second Lambda (`mcp_server = true`) |
| `k8s/webhook.sh`, `docker/webhook.sh` | The webhook as a container on a stock python image, code mounted from a ConfigMap or the repo (no image build) |
| `mcp/server.py` | Probe MCP server: Streamable HTTP, stateless; tools `echo`, `get_canary`, `danger`, `whoami`, `get_page`, `fetch`, `add`; `/a/mcp`, `/b/mcp`, ... act as separate servers; optional static header `x-mcp-token`; optional test modes in the docstring. Deployed by `infra/mcp.tf`, `k8s/mcp.sh` or `docker/mcp.sh` |
| `tests/` | `python3 -m unittest discover -s tests` (no cloud access); `e2e.sh` (wire, ask, policy, down/up, logs, teardown through a real gateway), `cases.sh` (the case matrix behind the Findings), `mcp-probe.sh` (MCP tool calls through the gateway) |
| `repro/` | `run.sh`: the case matrix per data plane, self-judging (see [Re-run](#re-run)) |

## What you need

- [`airs-cli`](https://www.npmjs.com/package/@cdot65/prisma-airs-cli) with a tenant selected (`airs-cli doctor` all green), `jq`, `curl`, Terraform ≥ 1.5 (also used by the container scripts to convert policy files).
- SaaS, with the Lambda example: AWS credentials.
- Hybrid: `kubectl` access to the gateway's cluster (or Docker on the gateway's host), and the rights to change the gateway's `TRUSTED_CUSTOM_HOSTS` and the organisation's SCM egress allowlist.

## 1. Write the policy

```bash
cp infra/terraform.tfvars.example infra/terraform.tfvars   # gitignored; set allow_cidrs, deny_cidrs, header_rules
```

Pick `ip_headers` and `trusted_hops` for your gateway:

| Gateway | `ip_headers` | `trusted_hops` |
|---|---|---|
| SaaS | `["cf-connecting-ip"]` (set by the edge; a client can't forge it) | `0` |
| Hybrid, container webhook, one load balancer that appends `x-forwarded-for` | `["x-forwarded-for"]` | `1` (the number of proxies you trust) |
| Hybrid, webhook on a Lambda Function URL | don't use IP rules; header rules only | |

Both deploy paths read the same file. Allow the whole egress range of your clients: an egress IP can rotate within a NAT pool from one request to the next.

## 2. Deploy: SaaS gateway (public endpoint; example: AWS Lambda)

On another platform, run `webhook/server.py` (or call `handler.handler` from the platform's HTTP entry point) with env `TOKEN` and `POLICY` (the JSON form of the policy; see the handler's docstring) behind HTTPS, and continue at step 3 with its URL and token. That's untested here. The worked example on AWS:

```bash
cp infra/backend.tf.example infra/backend.tf               # optional: remote state
terraform -chdir=infra init
terraform -chdir=infra apply
URL=$(terraform -chdir=infra output -raw webhook_url)
TOKEN=$(terraform -chdir=infra output -raw webhook_token)  # into a variable, never the terminal
```

Smoke test:

```bash
curl -s -X POST "$URL" -d '{}'                             # {"error": "unauthorized"}  (401)
curl -s -X POST "$URL" -d '{}' -H 'cf-connecting-ip: 192.0.2.10' -H @<(printf 'x-guardrail-token: %s\n' "$TOKEN")
# {"verdict": true, ...} if 192.0.2.10 is in allow_cidrs
```

To change the policy later, edit `terraform.tfvars` and `apply` again. Nothing changes on the gateway side. In our October 2026 runs SCM saved any webhook URL; since then SCM checks webhook URLs, public ones included, against the organisation's egress allowlist (article `aigw-private-hosts`), so add the webhook's host there if the guardrail won't save.

## 2. Deploy: hybrid gateway (container next to the gateway)

Kubernetes, in the gateway's cluster:

```bash
K8S_NAMESPACE=<namespace> bash k8s/webhook.sh deploy       # policy from infra/terraform.tfvars
URL=$(K8S_NAMESPACE=<namespace> bash k8s/webhook.sh url)   # http://aigw-webhook-guardrail.<namespace>.svc/
TOKEN=$(K8S_NAMESPACE=<namespace> bash k8s/webhook.sh token)
```

Docker, on the gateway's Compose network (not tested against a gateway): `bash docker/webhook.sh deploy`, then `url` and `token` as above (`http://aigw-webhook-guardrail.default.svc:8080/`).

Then make the URL usable (details and the host forms that work: article `aigw-private-hosts`):

1. Add the host (`aigw-webhook-guardrail.<namespace>.svc`) to the organisation's SCM egress allowlist, so the guardrail can be saved.
2. Add the same host to the gateway's `TRUSTED_CUSTOM_HOSTS` and redeploy the gateway, so it calls the webhook. This changes a shared data plane: agree it with its operator.
3. Use the `<svc>.<ns>.svc` form. The gateway refuses `*.svc.cluster.local` webhook URLs even when trusted (see [Findings](#hybrid-gateway-behind-an-alb)).

Change the policy with `bash k8s/webhook.sh policy <file.tfvars>` (or `docker/webhook.sh policy <file>`). Logs: `bash k8s/webhook.sh logs`.

## 3. Wire it into a gateway workspace: LLM requests

Same for both paths, with `URL` and `TOKEN` from step 2:

```bash
TSG=<tsg-id>                    # airs-cli tenant list
WS=<workspace-slug>             # airs-cli aigateway workspaces list
WS_ID=$(airs-cli --quiet aigateway workspaces get "$WS" --output json | jq -r .id)

# Guardrail: webhook check. The token goes in the check's static headers. failOnError makes it fail closed.
# forwardHeaders: every client header a rule reads (cf-connecting-ip on SaaS, x-forwarded-for on hybrid, plus x-app).
CHECKS=$(jq -cn --arg u "$URL" --arg t "$TOKEN" '[{id: "default.webhook", parameters: {
  webhookURL: $u, headers: {"x-guardrail-token": $t},
  forwardHeaders: ["cf-connecting-ip", "x-forwarded-for", "x-app"], timeout: 3000, failOnError: true}}]')
ACTIONS='{"deny":true,"async":false,
  "on_success":{"feedback":{"value":1,"weight":1,"metadata":""}},
  "on_fail":{"feedback":{"value":-1,"weight":1,"metadata":""}}}'
GR=$(airs-cli --quiet aigateway guardrails create --workspace "$WS_ID" --name webhook-guardrail \
  --checks "$CHECKS" --actions "$ACTIONS" --output json)
GR_ID=$(jq -r .id <<<"$GR"); GR_SLUG=$(jq -r .slug <<<"$GR")

# Config: Anthropic passthrough. The client's own Authorization bearer is forwarded; there is no stored provider key.
CONFIG=$(jq -cn --arg g "$GR_SLUG" '{provider: "anthropic", retry: {attempts: 1},
  forward_headers: ["authorization", "anthropic-beta"], input_guardrails: [$g]}')
CFG_ID=$(airs-cli --quiet aigateway configs create --workspace "$WS_ID" --name webhook-guardrail-config \
  --set "config=$CONFIG" --output json | jq -r .id)

# Service key with that config as default. The secret goes once to gateway-key.json (gitignored): {id, key}.
(umask 077; airs-cli --quiet aigateway api-keys service create --type workspace --workspace "$WS_ID" \
  --organisation-id "$TSG" --name webhook-guardrail-key --scopes completions.write,logs.write \
  --set "defaults={\"config_id\":\"$CFG_ID\"}" --secret-output gateway-key.json --output json >/dev/null)
KEY_ID=$(jq -r .id gateway-key.json)
```

Two gotchas: `airs-cli` rejects `actions` unless every `feedback` object has a `metadata` field. And a header a rule reads has to be listed in `forwardHeaders`: the default payload has no client headers.

## 4. Test: LLM requests

```bash
GATEWAY=https://aigw.portkey.ai     # SaaS; hybrid: https://<your gateway>
ask() {  # ask [extra curl args...] -> HTTP status + start of body
  curl -s -m 60 -w '\nHTTP %{http_code}\n' "$GATEWAY/v1/messages" \
    -H 'content-type: application/json' -H 'anthropic-version: 2023-06-01' -H 'anthropic-beta: oauth-2025-04-20' \
    -H @<(printf 'x-portkey-api-key: %s\nauthorization: Bearer %s\n' "$(jq -r .key gateway-key.json)" "$CLAUDE_CODE_OAUTH_TOKEN") \
    "$@" -d '{"model":"claude-haiku-4-5","max_tokens":10,"messages":[{"role":"user","content":"Reply with one word: ok"}]}' \
    | cut -c1-200
}
ask                                     # 200 from an allowed client IP
ask -H 'x-app: probe-blockme'           # 446 (header deny rule)
ask -H 'x-forwarded-for: 192.0.2.10'    # SaaS: no effect (the policy reads cf-connecting-ip). Hybrid container: ignored (trusted_hops 1)
ask -H 'cf-connecting-ip: 192.0.2.10'   # SaaS: 403 "error code: 1000" from the edge. Hybrid: forwarded, no effect on an x-forwarded-for policy
```

The block reason is in the response body, not in the gateway's `explanation`:

```bash
# jq '.hook_results.before_request_hooks[0].checks[0].data.responseData'
#   -> {"reason": "x-app matches deny 'blockme'", "stage": "policy", "elapsed_ms": 0}
```

To prove IP enforcement from an allowed network, add your own egress range to `deny_cidrs`, apply the policy again, and re-run `ask`: 446 with `<header>=<your ip> in deny_cidrs`. The webhook's log (`aws logs tail "$(terraform -chdir=infra output -raw log_group)"`, or `k8s/webhook.sh logs`) records every verdict and the headers it received: the quickest way to see what the gateway forwards.

## 5. MCP tool calls

The same webhook works as an MCP guardrail. On SaaS it didn't run in our test (see [Findings](#saas-mcp-guardrails)); use a hybrid gateway.

1. **Upstream MCP server.** Any server works; the probe server shows what reaches the upstream. Hybrid: `bash k8s/mcp.sh deploy` (URL `http://byo-probe-mcp.<ns>.svc.cluster.local:8080/<server>/mcp`; the host needs the same allowlist and `TRUSTED_CUSTOM_HOSTS` entries as the webhook) or `bash docker/mcp.sh deploy`. Public (AWS example): `mcp_server = true` in `terraform.tfvars`, then `terraform -chdir=infra output -raw mcp_url` and `mcp_token` (send it as the integration's static header `x-mcp-token`).
2. **MCP integration** in SCM, granted to the workspace. Static upstream headers go in `configurations.headers` with `auth_type: headers` (see [Findings](#static-upstream-headers)). The workspace's MCP server object is created when the integration is granted, with the integration's slug.
3. **List the tools once** through the gateway (`tests/mcp-probe.sh a-list`): a server's capabilities exist only after the first `tools/list`, and mapping needs them.
4. **Guardrail** with `target: mcp_tools` (it can't be changed later), one `default.webhook` check as in step 3 (with `forwardHeaders: ["x-forwarded-for", "x-app"]` for MCP), `actions.deny: true`.
5. **Map it** to the workspace MCP server: `PUT /ai_gw/v2/guardrails/<id>/mcp-servers`, body `{"mcp_servers": {"<mcp server id>": {"run_on": ["input","output"]}}}`. Leave out `mcp_integration_capability_ids` so the mapping covers every tool, including ones added later. The call replaces the whole set.
6. **Hybrid: re-save the MCP integration** (its unchanged `configurations`, for example `airs-cli aigateway mcp integrations update <id> --file <same config>`). Without it the gateway keeps its cached mappings: the new one doesn't run, and a removed one keeps blocking.
7. **Probe**: `GW=https://<gateway>/m/<workspace-slug> KEY=<key with mcp.invoke> A=<server slug> bash tests/mcp-probe.sh` (one fresh MCP session per case, with and without `x-app: blockme`), and read the webhook log.

## 6. Teardown

```bash
airs-cli --quiet aigateway api-keys service delete "$KEY_ID" --force
airs-cli --quiet aigateway configs delete "$CFG_ID" --force
airs-cli --quiet aigateway guardrails delete "$GR_ID" --force
rm -f gateway-key.json
terraform -chdir=infra destroy                                    # SaaS example (AWS Lambda)
K8S_NAMESPACE=<namespace> bash k8s/webhook.sh delete              # hybrid (or docker/webhook.sh delete)
```

Also remove any MCP mappings (and re-save the integration on hybrid), MCP integrations and probe servers (`k8s/mcp.sh delete`, `docker/mcp.sh delete`) you created, and revert `TRUSTED_CUSTOM_HOSTS` and allowlist entries you added.

## Re-run

`repro/run.sh` runs the LLM case matrix (`tests/cases.sh`: allowed, header deny, each IP header spoofed, deny and allowlist with a spoofed header, webhook down with `failOnError` true and false) against a webhook you've already deployed (step 2), and compares every case with the Findings. MCP findings are re-run by hand with step 5.

1. Prerequisites: step 2 done for the path you test; `airs-cli`, `jq`, `curl`, `terraform`; `aws` for the Lambda scenarios, `kubectl` or `docker` for the container one.
2. `cp repro/env.example repro/env` and fill it in.
3. `repro/run.sh check` (read-only preflight).
4. Per data plane:
   - SaaS: `repro/run.sh saas-lambda --yes` (the AWS Lambda example; a webhook on another platform isn't covered by the scripts).
   - Hybrid: `repro/run.sh hybrid-container --yes` and, optionally, `repro/run.sh hybrid-lambda --yes` (shows the Function URL spoofing gap).
   Each takes about 5 minutes. It creates guardrails, configs and keys named `kbp-<run id>-wh-*` in the workspace and deletes them on exit; it rewrites the webhook's policy and takes the webhook down for about a minute, then restores both (`policy reset` goes back to `infra/terraform.tfvars`). That's why it needs `--yes`: don't run it against a webhook other people use.
5. Read `repro/results/<date>-<scenario>/summary.txt`. `PASS`: matches Findings. `CHANGED`: some case got another outcome (blocked, edge or passed) than the Findings say: the gateway's header handling or `failOnError` behaviour changed; re-test and update the article. `ERROR`: the run broke; fix the environment, not the scripts.

## Findings

LLM requests: tested 2026-10-09 and 2026-10-12 on the SaaS gateway (no version exposed), and 2026-10-12 and 2026-10-13 on a hybrid gateway (image 2.27.0, chart airs-gw-1.2.0, EKS behind an AWS ALB), with the webhook on a Lambda Function URL and, on 2026-10-13, in the gateway's cluster (`k8s/webhook.sh`). MCP tool calls: SaaS 2026-10-13 (webhook check) and 2026-10-30 (built-in checks); hybrid 2.27.0 on 2026-10-13 and 2026-10-14, 2.29.0 on 2026-10-19, 2.34.2 on 2026-12-02, 2.35.0 on 2026-12-09. Behavior may change in later releases.

### LLM requests: both gateways

- Allow and deny CIDR rules and header rules behave as described: 200 when allowed, 446 when blocked.
- On a block, the gateway's `explanation` says "Webhook request failed" even though the webhook returned 200 with `verdict:false`. The real reason is in `responseData`.
- **`failOnError: true` fails closed**: when the webhook errors (tested with HTTP 429 and, in the cluster, with no endpoints: `Webhook error: fetch failed`), the request gets a 446. With `failOnError: false` it goes through and **no rule runs at all, header rules included**. A webhook *timeout*, as opposed to an error, wasn't tested.
- The default payload has `requestType` (`messages`), `provider` (`anthropic`), `metadata` (from `x-portkey-metadata`) and the request body. It has no client IP unless you list the header in `forwardHeaders`.
- An egress IP can rotate within a NAT pool from one request to the next. Allowlist the whole range.
- A client `x-portkey-trace-id` comes back unchanged in the response headers, and `x-portkey-metadata` reaches the webhook payload's `metadata` as sent. The trace id itself isn't in the webhook payload or headers. Both are client-supplied.

### SaaS gateway

What the webhook receives when the client sends each header:

| Client sends | Reaches webhook as | Trust |
|---|---|---|
| nothing | `cf-connecting-ip` = client egress IP, set by the Cloudflare edge (there's a `cf-worker` header). `x-forwarded-for` = the same IP | ✅ (`cf-connecting-ip`) |
| spoofed `cf-connecting-ip` | request rejected at the edge: HTTP 403 `error code: 1000` | ✅ unforgeable |
| spoofed `x-forwarded-for` | the client's value **replaces** the edge's, it isn't appended to | ❌ client-controlled |
| spoofed `true-client-ip` | forwarded unchanged | ❌ client-controlled |
| `x-real-ip` | not forwarded (dropped) | n/a |
| custom header (`x-app`) | forwarded unchanged | client-controlled; fine for deny rules on cooperative clients |

Use `ip_headers = ["cf-connecting-ip"]` on SaaS.

### Hybrid gateway behind an ALB

What a webhook on a Lambda Function URL receives (the ALB in its default `append` XFF mode):

| Client sends | Reaches webhook as | Trust |
|---|---|---|
| nothing | `x-forwarded-for` = client IP (set by the ALB) | ✅ only while the client sends none |
| spoofed `x-forwarded-for` | **only the client's value**: the ALB appends the real IP, but the Function URL keeps just the leftmost entry | ❌ client-controlled |
| spoofed `cf-connecting-ip` / `true-client-ip` / `x-real-ip` | forwarded unchanged | ❌ client-controlled |

- The Lambda Function URL itself keeps only the leftmost `x-forwarded-for` entry: a direct request with `x-forwarded-for: 192.0.2.10, 198.51.100.7` reaches the handler as `192.0.2.10`. No handler logic can recover the load balancer's entry.
- So with the webhook on a Function URL and `ip_headers = ["x-forwarded-for"]`, a client **bypasses a deny rule** and **passes an allowlist** by sending `x-forwarded-for: <an allowed IP>`. Header rules are unaffected.
- **With the webhook in the gateway's cluster** (`webhook/server.py`, which keeps the chain) and `trusted_hops = 1` behind one ALB, a client sending `x-forwarded-for: 192.0.2.10` reached the webhook as `192.0.2.10, <client IP>`, and the handler used the client IP. Deny and allowlist rules both gave 446 despite the spoofed header. This closes the gap.
- Other options, not tested here: enforce client IPs at your own load balancer (security group, listener rules, WAF), or overwrite the client IP header in a proxy you run in front of the gateway. An ALB alone can't: its XFF modes are append, preserve and remove, and with `remove` the Function URL fills in the gateway's own egress IP.
- To reach an in-cluster webhook, use `http://<svc>.<ns>.svc/` with that exact host in `TRUSTED_CUSTOM_HOSTS`. The gateway refuses `http://<svc>.<ns>.svc.cluster.local/` with `Webhook error: webhookURL rejected by SSRF policy`, even with an exact or wildcard `TRUSTED_CUSTOM_HOSTS` entry, and never calls the webhook (446 with `failOnError: true`, 200 with no rule run with `false`). An untrusted `.svc` URL fails with `Webhook error: fetch failed`, the same error as a webhook that's down. Private hosts in general, and the SCM allowlist that later became required to save such a URL: article `aigw-private-hosts`.

### MCP: what reaches the webhook (hybrid)

Hybrid 2.27.0, unified mode, 2026-10-13 and 2026-10-14.

- Only `tools/call` of mapped tools reaches the guardrail: once before the call (`beforeRequestHook`) and once after (`afterRequestHook`). `tools/list` and unmapped tools don't. A deny on input stops the call, so there's no after hook.
- The MCP URL is `https://<gateway>/m/<workspace-slug>/<server-slug>/mcp`; the server slug is the integration's slug.
- The payload has `requestType: "mcpToolCall"` and `provider: "mcp"`. `request.json` is `{name, arguments}`, `request.text` the arguments as JSON, and `response.json` the tool result (empty on before; `statusCode` 200 on after). `metadata` is the client's `x-portkey-metadata` plus `mcpServerId` (server slug), `mcpWorkspaceId` (workspace slug) and `mcpToolName`.
- **No verified identity reaches the webhook.** With JWT validation and claims forwarding on the MCP integration, the metadata has no JWT claims, and the gateway-built `X-User-Claims` header didn't reach the webhook even with `x-user-claims` in `forwardHeaders`. A **client-sent** `x-user-claims` did. So a webhook must not authorize on a forwarded claims header: the client controls it. The upstream MCP server still got the gateway's real `X-User-Claims`, not the client's (`whoami` on the probe server). A client JWT sent in a custom header listed in `forwardHeaders` arrives in full (the webhook would have to verify it itself).
- Without `forwardHeaders` the webhook sees only the gateway's own headers and the check's static `headers`: `user-agent: node`, `x-forwarded-for` = the gateway's egress IP, no trace id.
- **Deny:** HTTP 200 with JSON-RPC error `-32446` "Request blocked by guardrail", `data: {guardrail_id, reason, check_id}`. For a webhook `verdict: false` the reason is "default.webhook: Webhook request failed", not the webhook's reason (as on LLM requests). Log your reason in the webhook.

### MCP: forwardHeaders (hybrid)

- The control plane refuses some names with error AB01 "header '<name>' cannot be forwarded": `authorization`, `x-portkey-api-key`, `x-portkey-metadata`, `x-portkey-config`, `x-api-key`, `cookie`. It accepts `x-portkey-trace-id`, `user-agent`, `x-forwarded-for`, `mcp-session-id` and custom names.
- Forwarded headers arrive on both hooks. Forwarding `x-forwarded-for` gives the webhook the client's address instead of the gateway's (behind a load balancer that sets it), and `user-agent` gives it the client's. So a client-IP rule needs `x-forwarded-for` in `forwardHeaders` for MCP.
- `mcp-session-id` only arrives if the upstream server uses sessions.
- Never list `x-tool-policy` in `forwardHeaders`: a client could then send its own tool allowlist.

### MCP: actions and check parameters (hybrid)

| Setting | LLM-guardrail meaning | Observed on MCP tool calls (2.27.0) |
|---|---|---|
| mapping `run_on: ["output"]` | output only | Output only, once the integration has been re-saved (see below) |
| `actions.sequential: true` | run checks one after another | **Doesn't stop at the first failing check**: with two failing checks both run, and the reason lists both, joined with "; ". Looks the same as `false` |
| `actions.sequential: false` | run in parallel | Both checks run; reason lists both in check order; `check_id` is the first check's |
| `actions.soft_deny_200: true` | deny with HTTP 200 | **No difference**: a deny is already HTTP 200 with the JSON-RPC error |
| `actions.async: true` | check without blocking | Nothing blocked; both hooks still called, even after a failing input check |
| `actions.deny: false` | report, don't block | Nothing blocked; both hooks called; no hook results in the client's response |
| `failOnError: false`, webhook down | fail open | Call goes through |
| `failOnError: true`, webhook down | fail closed | Blocked; the reason shows the real cause, e.g. "default.webhook: Webhook error: HTTP error! status: 429" |

A webhook can also act on `eventType` (return `verdict: true` for `beforeRequestHook`), so an output-only check can't block on input even if a stale mapping still runs it there.

### MCP: when mapping changes take effect (hybrid)

- Check and action changes reached the gateway in about a minute (2.27.0); they change the guardrail's `version_id`.
- Mapping changes through `PUT .../mcp-servers` don't change `version_id` and **don't take effect** until the gateway's cached data for that MCP server is invalidated. An update to the MCP integration does that (the gateway logs "Invalidating capabilities cache for MCP server …"); guardrail check edits don't. On 2.27.0 a new mapping on an already used server didn't run for over 7 minutes, then ran right after the integration was re-saved; a tool switched to `run_on: ["output"]` kept both hooks until the re-save.
- Retested 2026-12-02 on 2.34.2 (built-in `contains` check, probes at about 1, 3, 7 and 15 minutes), despite the 2.31.0 release note about immediate cache sync: a new mapping on a used server wasn't applied at any probe, a removed mapping kept blocking for 15 minutes, a remap wasn't applied at 7 minutes. After a re-save the cache invalidation was logged after 19 s to about 2 minutes and the change applied. The cached server record had a TTL of about 7 days.

### MCP: what a mapping covers (hybrid)

Tested 2026-10-14 on 2.27.0, with several MCP servers on one upstream, a webhook `x-tool-policy` allowlist, two workspaces A and B, and a re-save after each mapping change.

| Case | Observed |
|---|---|
| Server with no mapping | Every tool runs, no webhook call |
| Mapping with explicit capability IDs; the upstream then adds a tool | The new tool runs with no webhook call, even where the server's capabilities had been narrowed to one tool |
| Same, remapped without capability IDs | New tool denied; a tool added after that was denied too |
| Integration granted to workspace B as well | B gets its own server object, unmapped: every tool runs |
| Guardrail from A mapped to B's server (the API accepts it) | Not guarded; a guardrail created in B and mapped there works |
| Guardrail created without `target`, then updated to `target: mcp_tools` | Update reports success, target stays unset; mappings refused |

So: map without capability IDs, map every workspace server an integration is granted to (with a guardrail from that workspace), and treat an unmapped server as unguarded.

Organisation-level guardrails (2.29.0, 2026-10-19): one can be created with `target: mcp_tools` (`/ai_gw/admin/v2/guardrails`), but the admin `.../mcp-servers` mapping routes in the published API spec returned 404 `Cannot PUT`, and unmapped it didn't run on MCP tool calls in any workspace. Use workspace guardrails mapped per server.

### SaaS: MCP guardrails

- On 2026-10-13 the webhook check didn't run on MCP tool calls at all: mapped to a server (all tools or one, before or after the server's first use) or as the workspace's default MCP guardrail, calls that should have been blocked returned 200, and the webhook got no call in over an hour (a direct call in the same window was logged). Not retested with the webhook since.
- On 2026-10-30 some built-in checks did run on SaaS (`contains`, `regexMatch`, `wordCount` with both bounds) when mapped before the server's first call; mappings made after it, workspace defaults and metadata checks didn't. For Prisma AIRS on MCP tool calls through the native check, with newer SaaS results, see article `aigw-mcp-native-guardrails`.
- MCP is on `https://mcp-aigw.portkey.ai/<workspace-slug>/<server-slug>/mcp` (`/<server-slug>/mcp` works too), with `x-portkey-api-key` (scope `mcp.invoke`). `aigw.portkey.ai/m/<server>/mcp` returned 404. An upstream the SaaS gateway can't reach (for example a cluster-internal URL) gets 502.

### Static upstream headers

- Put static headers in `configurations.headers` (`auth_type: headers`), as in the gateway's [custom auth docs](https://portkey.ai/docs/aigw/product/mcp-gateway/authentication/custom-auth). `configurations.custom_headers`, the field name in the published CreateMcpIntegration schema, was stored and read back but never sent upstream (SaaS, 2026-10-13). When the upstream then rejects the call with 401, the client sees HTTP 500 with JSON-RPC error -32000 "Failed to restore session. Please reinitialize."
- Fixing the header on an integration the gateway had already used: on SaaS (2026-10-13) it didn't take effect for at least 100 minutes, and only a new integration worked. On hybrid 2.35.0 (2026-12-09) an update took effect without recreating anything: the gateway invalidated its cache 5 to 62 s after the save and the next request carried the header. The CLI shows header values as `[withheld]` on read, so write the full `configurations` with real values, not a read-back copy.
- What the upstream receives (SaaS, `whoami`): the static headers, `mcp-protocol-version`, `user-agent: node-fetch` and `x-forwarded-for` (the gateway's egress IP). No client headers, no `x-portkey-*` headers and no trace id.

## License

[MIT](LICENSE). Provided as-is, with no support and no warranty. This is an example, not an official or recommended product.
