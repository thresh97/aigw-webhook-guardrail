---
id: aigw-webhook-guardrail
title: "Bring-your-own webhook guardrail for the AI Gateway: client IP and header rules on LLM requests and MCP tool calls (SaaS and hybrid)"
area: aigw
type: guide            # guide | behavior | capability | limitation | workaround | position
status: verified          # verified | reported | stale | superseded | retracted
visibility: public        # internal | public
verified: 2026-12-09      # YYYY-MM-DD: date of the newest private evidence folder; empty if never tested
versions:                 # component: version, as confirmed by that evidence
  aigw-saas: as of 2026-10-30 (no version exposed)
  aigw-image: 2.27.0          # LLM path (hybrid) and MCP basics
  aigw-image-org-guardrails: 2.29.0   # organisation guardrails on MCP only
  aigw-image-mapping-cache: 2.34.2    # MCP mapping cache retest only
  aigw-image-static-headers: 2.35.0   # MCP static-header fix only
  aigw-chart: airs-gw-1.2.0
source:
related: [aigw-private-hosts, aigw-mcp-jwt-validation, aigw-mcp-native-guardrails]
supersedes: []
superseded_by:
tags: [guardrail, webhook, byo-guardrail, mcp, lambda, terraform, kubernetes, docker, client-ip, headers, x-forwarded-for, saas, hybrid]
internal_refs: []         # public only, recorded exceptions with `why`: README → Private references
---
Metadata for this article, read by `kb`, Obsidian Dataview and agents. The content is in [README.md](README.md).
