# AGENTS.md

Guidance for coding agents running or changing this repo. Read README.md first: it explains the webhook, the policy format, the deploy path per gateway (SaaS: any public HTTPS endpoint, AWS Lambda as the worked example; hybrid: a container next to the gateway) and the test flow.

## What running this touches

- **AWS** (`terraform -chdir=infra apply`, the SaaS example): the webhook Lambda, its IAM role, CloudWatch log group and a **public** Function URL (`authorization_type = "NONE"`; the shared token is the only protection). With `mcp_server = true`, the same set again for the probe MCP server (also public, protected by `x-mcp-token`). Terraform state holds the webhook and MCP tokens. A plain `apply` without the variables used last time can change what's deployed: check `terraform plan` first. `tests/e2e.sh down` sets the Lambda's reserved concurrency to 0; `up` removes it.
- **Kubernetes** (`k8s/webhook.sh`, `k8s/mcp.sh`): a Deployment, Service, Secret (`$NAME`, the token) and ConfigMaps (`$NAME-code`, `$NAME-policy`) for the webhook, and a Deployment, Service and ConfigMap (`$NAME-code`) for the probe server, in `$K8S_NAMESPACE`. `delete` removes exactly those. Check that `NAME` doesn't clash with something already in the namespace. `down` scales the webhook to 0.
- **Docker** (`docker/webhook.sh`, `docker/mcp.sh`): one container each, with network aliases on the gateway's Compose network. `docker/webhook.sh` keeps its token in `~/.local/state/aigw-webhook-guardrail/docker-<NAME>.token` (0600). Check `NAME` against existing containers.
- **SCM tenant** (`tests/e2e.sh wire`, `repro/run.sh`): guardrails, configs and service keys named `$PREFIX-closed` / `$PREFIX-open` (default prefix `byo-probe`; `repro/run.sh` uses `kbp-<run id>-wh`) in the workspace. Their ids and key secrets go to `$STATE` (default `~/.local/state/aigw-webhook-guardrail`), which `teardown` reads; don't delete it before teardown. The MCP steps create MCP integrations, guardrails and mappings by hand; name them `kbp-*` or `*-test-*`.
- **Gateway and organisation settings:** a private webhook or MCP host only works once it is on the organisation's SCM egress allowlist (to save) and in the hybrid gateway's `TRUSTED_CUSTOM_HOSTS` (to call). Both are shared: get the operator's go-ahead first and revert them afterwards. Mapping a guardrail to an MCP server, or setting a workspace default, changes behaviour for everyone using that server or workspace; the same applies.

## Rules

- **Secrets.**
  - Never print, log or commit the webhook token, MCP token, SCM credentials, gateway keys, provider bearers or JWTs. `terraform output -raw webhook_token`, `k8s/webhook.sh token` and `docker/webhook.sh token` go into a variable, not the terminal.
  - When inspecting JSON from a CLI or API that may carry secrets, select known-safe fields (`jq '{id, name}'`, or `jq 'keys'` first). Don't rely on deleting the field names you expect: the secret field may be named differently.
  - `LOG_PAYLOAD` / `log_payload` logs prompts and tool content: testing only.
- **Tenant data stays out of git.** `infra/terraform.tfvars`, `infra/backend.tf`, `*.auto.tfvars`, state files, `repro/env`, `repro/results/` and `gateway-key.json` are gitignored; keep deployment facts there. Don't add tenant or TSG IDs, workspace or org UUIDs, account numbers, gateway or Function URLs, real IPs, profile names or customer names to tracked files. Use placeholders (`<gateway>`, `<workspace uuid>`) and documentation IPs (RFC 5737).
- **Only touch what you created.** `e2e.sh teardown` deletes the objects recorded in `$STATE`. Never delete guardrails, integrations, keys or allowlist entries you didn't create; other people's objects may be in the same workspace.
- **Hybrid MCP mapping cache.** After mapping or unmapping a guardrail on an MCP server, re-save the MCP integration, or the old mapping keeps running. Don't report a mapping change as tested until you've done that.
- **Report what you observe.** A result counts only if the webhook log or the gateway response shows it. If a claim comes from docs or code reading rather than a run, say so. The SaaS platforms other than AWS Lambda, and `docker/webhook.sh`, are untested: keep them marked as such unless a run shows otherwise.

## Cleanup (always finish with this)

1. Remove MCP guardrail mappings you set and re-save the integration (hybrid). Restore any workspace defaults you changed.
2. `bash tests/e2e.sh teardown` (same `PREFIX`, `STATE` and `MODES` as `wire`); delete any MCP integrations, guardrails and keys you created by hand. `repro/run.sh` tears down its own objects on exit, including on failure.
3. `bash tests/e2e.sh policy reset` if you applied a test policy (`repro/run.sh` does this itself).
4. Revert `TRUSTED_CUSTOM_HOSTS` and SCM allowlist entries if you added them.
5. `bash k8s/webhook.sh delete`, `bash k8s/mcp.sh delete`, `bash docker/webhook.sh delete`, `bash docker/mcp.sh delete` and/or `terraform -chdir=infra destroy`, unless the operator wants them kept.

## Changing the code

- `webhook/` and `mcp/` are stdlib-only Python; shell scripts are bash with `set -euo pipefail` (`tests/cases.sh` and `repro/run.sh` deliberately use `set -uo pipefail`). Keep it that way: no new dependencies, so the Lambda zip and the ConfigMap stay plain source files.
- A new file under `webhook/` has to be added in three places: the `archive_file` sources in `infra/main.tf`, the code ConfigMap in `k8s/webhook.sh` (`docker/webhook.sh` mounts the whole folder), and the README's file table.
- New webhook settings go in env, documented in the module docstring, `infra/variables.tf`, `k8s/webhook.sh`, `docker/webhook.sh` and the README.
- Run `python3 -m unittest discover -s tests` before committing; no test calls the network.
- Expected outcomes in `repro/run.sh` (`SAAS`, `HYBRID_LAMBDA`, `HYBRID_CONTAINER`) must match the README's Findings; change both together. A `CHANGED` verdict is a finding (update the article with the new date and version), not a reason to edit the expectations.
