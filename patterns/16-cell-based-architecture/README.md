# 16. Cell-based architecture

`Pillars: Reliability · Operational Excellence` · `Complexity: high` · `Cost tier: $ (dev ≈ USD 25/month with 2 cells, prod ≈ USD 150/month with 10 cells + traffic)`

Instead of one big copy of the service that every customer shares, run N small, identical,
fully isolated copies ("cells"), assign each customer to one cell, and put the thinnest possible
router in front. A bad deployment, a poison request, a hot tenant or a full table then hurts the
tenants of one cell, 1/N of the customer base, and nobody else.

## TL;DR

* A **cell** (`10-cell.yaml`) is a complete stack: its own API Gateway, Lambda, DynamoDB table, KMS
  key, alarms and dashboard, with a hard cap on tenants and a request-rate quota. Deploy it N times
  with a different `CellId`; nothing is shared between cells.
* A **control plane** (`00-control-plane.yaml`) holds the only shared state: a mapping table
  (tenant to cell, cell to endpoint and status), a registry function that cells call as a
  CloudFormation custom resource to register themselves, and an onboarding function that assigns a
  tenant to the least-loaded (or hashed) cell and migrates tenants between cells in one transaction.
* A **router** (`20-router.yaml`) resolves `X-Tenant-Id` to a cell from a cached copy of the
  mapping, falls back to a consistent hash for unknown tenants, skips cells marked unhealthy or
  tripping its circuit breaker, and proxies the request over HTTPS adding `X-Cell-Id`. It has no
  business logic and never writes.
* Every request in every cell emits one Embedded Metric Format line with a `CellId` dimension, so
  the **fleet dashboard** (`30-observability.yaml`) shows one line per cell with no per-cell setup.
* `deploy.sh` deploys the cells one at a time (deployment waves), waits for each cell's health
  check and optionally bakes; a fault switch per cell lets you break one cell and watch the blast
  radius stay at 1/N.

## Problem and context

A multi-tenant service grows. Every tenant shares the same API, the same fleet, the same database.
One day a tenant sends a request shape nobody tested and the function crashes for everyone. Another
day a deployment with a subtle bug reaches 100% of traffic in twenty minutes because that is how
rolling deployments work. Another day one tenant's batch job saturates the table and the small
tenants time out. In each case the blast radius is *every customer*, and the post-incident review
says "add more tests" because there is nothing structural to change.

Cell-based architecture is the structural change. It is how the largest AWS services themselves are
built (the Amazon Builders' Library describes it in detail): partition the fleet into cells that
share nothing, assign customers to cells, and keep the shared layer (the router) so small that it
can be made almost boringly reliable. Every one of the failures above becomes a *one-cell* failure,
and "which tenants are affected" has an answer in one table lookup.

## When to use it / when not to use it

Use it when:

* The service is multi-tenant (or multi-workload) and tenants can be assigned to a partition
  without needing each other's data on the request path.
* The cost of a full outage is high enough that running N copies of the control-plane-free stack is
  cheap by comparison; a payment API, an identity provider, an EHR, a trading platform.
* Deployments scare you. Cells give you real deployment waves (one cell, bake, next cell) with a
  real blast radius, not a rolling update with a rollback button.
* You need per-tenant or per-tier capacity guarantees: a cell's quota is a quota, not a hope.

Do not use it when:

* The product is small enough that one well-built regional stack with Multi-AZ meets the
  availability target. Cells add a router hop, a control plane and N times the alarms.
* Requests routinely need data from many tenants at once (cross-tenant search, global leaderboards,
  aggregated reporting on the request path). Cells make those hard by design; see "cross-cell
  concerns" below.
* You cannot give the router a stable tenant identifier (header, token claim, hostname). Without a
  partition key there is nothing to route on.
* The failure you fear is a Regional one: that is [multi-Region active-active](../15-multi-region-active-active/).
  Cells and Regions compose (see Variations), but they solve different problems.

## Architecture

```mermaid
flowchart TB
    User([Tenant clients<br/>X-Tenant-Id header]) -->|HTTPS| RAPI[Router API Gateway<br/>WAF, fleet-wide throttle]
    RAPI --> RFN[Router Lambda<br/>thin: resolve, check, forward, count]
    RFN -.->|GetItem tenant, Query cells<br/>cached 60 s| MAP[(Mapping table<br/>TENANT -> cellId<br/>CELL -> endpoint, status, count)]

    subgraph CP["Control plane (deployed once)"]
        MAP
        REG[Cell registry Lambda<br/>CloudFormation custom resource]
        ONB[Onboarding Lambda<br/>assign / migrate, one transaction]
        SNS[SNS: alarms + events]
        CKMS[KMS control-plane key]
    end
    REG -->|register / deregister| MAP
    ONB -->|assign, migrate| MAP
    ONB -.-> SNS

    subgraph C1["cell-01 (isolated)"]
        A1[API Gateway<br/>quota 50 rps] --> F1[Lambda] --> T1[(DynamoDB<br/>own KMS key)]
        F1 -.-> P1[SSM fault switch]
        AL1[alarms + dashboard]
    end
    subgraph C2["cell-02 (isolated)"]
        A2[API Gateway<br/>quota 50 rps] --> F2[Lambda] --> T2[(DynamoDB<br/>own KMS key)]
        F2 -.-> P2[SSM fault switch]
        AL2[alarms + dashboard]
    end
    subgraph CN["cell-NN ..."]
        AN[API Gateway] --> FN[Lambda] --> TN[(DynamoDB)]
    end

    RFN -->|HTTPS + X-Cell-Id| A1
    RFN -->|HTTPS + X-Cell-Id| A2
    RFN -->|HTTPS + X-Cell-Id| AN
    C1 -.->|Custom::CellRegistration| REG
    C2 -.->|Custom::CellRegistration| REG
    AL1 -.-> SNS
    AL2 -.-> SNS
    FLEET[Fleet dashboard<br/>SEARCH by CellId] -.-> C1
    FLEET -.-> C2
```

The important shape, in one line: **tenant → router → exactly one cell → that cell's data**. The
router is the only shared component on the request path, and the mapping table is the only shared
state, read through a cache.

## Components

| Service | Role in this pattern | Why this service | Alternatives |
|---|---|---|---|
| Amazon DynamoDB (mapping table) | The control plane's state: `TENANT#<id>` → `cellId`; `CELL` → per-cell endpoint, status (`healthy`, `draining`, `unhealthy`), tenant count and cap. PITR, KMS, deletion protection in prod. | Two access patterns (one GetItem, one Query) at any scale, on-demand, no servers. The router only needs it on a cold start or a cache miss. | Parameter Store or AppConfig (fine for tens of cells and tenants), Route 53 hostname-per-tenant routing, ElastiCache. |
| AWS Lambda (cell registry, custom resource) | Called by every cell stack on create/update/delete to register endpoint and capacity, refusing to deregister a cell that still has tenants. | Infrastructure registers itself; no operator step, no drift between "cells that exist" and "cells the router knows". | Deploy script writing the item after each stack (works, but drifts). |
| AWS Lambda (onboarding) | The only writer of tenant assignments: picks the least-loaded or hashed healthy cell, pins or migrates on request, all in one `TransactWriteItems`. | Placement is a control-plane decision with invariants (cap never exceeded, tenant never in two cells); a transaction enforces them. | Step Functions workflow when onboarding has more steps (billing, DNS, data seeding). |
| Amazon API Gateway + AWS Lambda (router) | Public entry point: WAF, fleet-wide throttle; the function resolves tenant → cell, applies circuit breaking, forwards with `urllib`, emits EMF metrics. Provisioned concurrency in prod. | The router must be the simplest, most available thing in the system; a 4 KB function with a read-only dependency and an in-memory cache is close to that. | ALB with Lambda target, CloudFront Functions / Lambda@Edge, Envoy on ECS, a per-tenant hostname resolved by DNS straight to the cell (no router at all). |
| Amazon API Gateway (per cell) | The cell's front door with the cell's quota (`ThrottlingRateLimit`), access logs and metrics. | Stage throttling is the cheapest hard cap on a cell's load; per-cell metrics come for free. | Application-level rate limiting; per-cell ALB. |
| AWS Lambda (per cell) | The service itself, one copy per cell, tagged and named with the cell id, emitting EMF metrics by `CellId` and `TenantId`. | Cells can be deployed one at a time, each is small enough to test at full scale, and they scale independently. | ECS services per cell, an Auto Scaling group per cell (see [three-tier web app](../01-three-tier-web-app/)). |
| Amazon DynamoDB (per cell) | The cell's data. Nothing outside the cell reads it. Streams enabled for cross-cell reporting. | A hot tenant exhausts *its cell's* table capacity, a bad migration corrupts *one* table, a restore is *one* table. | RDS/Aurora per cell (higher fixed cost per cell, which pushes toward fewer, bigger cells). |
| AWS KMS | One key per cell plus one for the control plane. | Encryption is part of the isolation boundary: a key policy mistake or a disabled key affects one cell. | One shared key (cheaper, weaker isolation). |
| AWS Systems Manager Parameter Store | Per-cell fault switch (`none`, `error`, `slow`, `unhealthy`) for chaos tests. | A deliberate, reversible way to break exactly one cell and observe the blast radius. | FIS experiments against the cell's resources; see [resilience testing](../17-resilience-testing/). |
| Amazon CloudWatch | Per-cell alarms and dashboard (in the cell stack), router alarms, fleet dashboard built from `SEARCH` over the `CellId` dimension. | EMF turns one log line per request into per-cell metrics with no API calls; `SEARCH` widgets pick up new cells automatically. | Third-party observability platforms fed by CloudWatch. |
| AWS WAF | On the router only. Rate limit per IP, IP reputation, common rule set. | The cells are behind the router; one ACL protects the fleet. | Per-cell ACLs (more cost, more to manage). |
| Amazon SNS | Alarm and control-plane event topic (tenant onboarded, migrated). | Decouples alarms and events from the channel. | EventBridge bus for control-plane events. |

## Request and data flow

1. A client calls `https://<router>/v1/items` with `X-Tenant-Id: acme`. WAF and the fleet-wide
   throttle apply.
2. The router function checks its in-memory cache (60 s) for `acme`. On a miss it does one
   `GetItem` on `TENANT#acme`. If the tenant was onboarded, the item says `cellId = cell-02`.
3. If the tenant is unknown, the router hashes the tenant id (SHA-256) over the sorted list of
   healthy cells and picks one deterministically. The onboarding function uses the same rule in
   `hash` mode, so onboarding later does not move the tenant. No write happens on the request path.
4. The router looks up `cell-02` in its cached cell list (one `Query` on `pk = CELL`, cached 60 s).
   If the cell's `status` is not `healthy`, or the router's circuit breaker for that cell is open
   (3 consecutive 5xx/timeouts within this execution environment), it answers `503` with
   `Retry-After` immediately: fail fast, do not queue on a sick cell, do **not** move the tenant.
5. Otherwise it forwards the request to `https://<cell-02 API>/v1/items` with the original method,
   body, selected headers and two added ones: `X-Tenant-Id` and `X-Cell-Id`. Timeout 5 s.
6. The cell's API applies the cell quota (50 rps by default), then the cell's function serves the
   request from the cell's table, partitioned by tenant (`pk = TENANT#acme`). It emits one EMF line:
   `Requests`, `Errors`, `LatencyMs` with `CellId` and `CellId`+`TenantId` dimensions.
7. The router returns the cell's status and body, adds `X-Cell-Id: cell-02`, and emits its own EMF
   line (`RoutedRequests`, `RouterErrors`, `CellUnavailable` by `CellId`).
8. Control-plane flow, out of band: `aws lambda invoke ... '{"tenantId":"acme"}'` assigns a tenant
   (least-loaded healthy cell with free capacity, or hash, or a pinned cell). A migration
   (`{"action":"migrate","tenantId":"acme","toCellId":"cell-03"}`) repoints the mapping and adjusts
   both counters in one transaction; the router picks it up within the cache TTL.

## Well-Architected review

### Operational Excellence

* **OPS 4/OPS 8 (observability):** every metric carries `CellId`. The fleet dashboard answers
  "is it everyone or one slice?" in one glance; the cell dashboard answers "which tenant inside
  the slice?" (`SEARCH` by `TenantId`). Alarm names carry the cell id, so the page already says
  which tenants are affected.
* **OPS 5 (flow into production):** one template per role (cell, router, control plane); N cells
  come from one template and a loop, so cells cannot drift from each other.
* **OPS 6 (deployment risk):** `deploy.sh` is the wave engine: deploy `cell-01`, wait for its
  health check, bake (`BAKE_SECONDS`), then `cell-02`. A bad revision hits one cell's tenants and
  stops there. Roll back one cell by redeploying it with the previous `CodeRevision`.
* **OPS 7 (readiness):** the fault switch makes the "one cell is broken" drill a two-command
  exercise. Run it before the first real tenant is onboarded, and every time the router changes.
* **OPS 11 (evolve operations):** the onboarding function encodes placement policy; changing the
  policy (strategy, caps) is a control-plane change, not a fleet redeploy.

### Security

* **SEC 2/SEC 3 (identities and permissions):** a cell's function role can reach its own table,
  its own fault parameter and its own log group, and nothing else. The router role is read-only on
  the mapping table. The registry role can only touch the `CELL` partition
  (`dynamodb:LeadingKeys`); the onboarding role is the only writer of tenant items.
* **SEC 5 (network protection):** WAF and throttling on the router; the cells accept traffic on
  their `execute-api` hostnames (see Security controls for how to close that).
* **SEC 7/SEC 8 (data classification and at rest):** one KMS key per cell means tenant data of
  different cells is encrypted under different keys, a useful story for compliance reviews ("your
  data is encrypted under a key no other cell's function can use"). Mapping table, logs and topic
  under the control-plane key. PITR everywhere.
* **SEC 9 (in transit):** HTTPS from client to router and from router to cell; DynamoDB over TLS.
* **SEC 10 (incident response):** containment is built in: mark a cell `unhealthy` in the mapping
  table and the router stops sending to it within the cache TTL, without touching the cell.

### Reliability

* **REL 1 (quotas):** each cell's API stage throttle *is* the cell's quota. Lambda concurrency
  and DynamoDB limits are per account/Region, so N cells still share them; cap cells so their sum
  fits the account, and use [account-per-cell](#variations-and-related-patterns) when it does not.
* **REL 3 (service architecture):** the cell is the unit of deployment, scaling, failure and
  capacity planning. The router is a separate, deliberately smaller service.
* **REL 4/REL 5 (distributed interactions):** the router fails fast on unhealthy cells (circuit
  breaker, `Retry-After`), uses a short timeout, caches everything it needs and never retries a
  non-idempotent request to a second cell on its own.
* **REL 6 (monitoring):** per-cell composite alarm, router composite alarm, `CellUnavailable`
  metric from the router's point of view.
* **REL 8 (change):** deployment waves with health check and bake time; the cell that is being
  deployed is the blast radius of the deployment.
* **REL 10 (fault isolation):** this is the pattern's reason to exist. A cell is a fault isolation
  boundary: no shared compute, data, key, quota or alarm. The blast radius of any cell-level failure
  is the tenants of that cell, 1/N of the fleet. See [reliability](../../docs/well-architected/reliability.md).
* **REL 11 (withstand component failure):** every managed service used is Multi-AZ; the router
  keeps routing from cache when the mapping table is unavailable (*static stability*: it does not
  need the control plane to keep doing what it was doing).
* **REL 13 (DR):** each cell's table has PITR and can be restored on its own; the mapping table
  is small and also has PITR. Cross-Region is a per-cell decision (Variations).

### Performance Efficiency

* **PERF 1/PERF 2 (selection):** arm64 Lambda everywhere; the router adds one HTTPS hop (tens of
  ms) which is the price of the isolation; provisioned concurrency keeps it flat in prod.
* **PERF 3 (data):** small tables per cell keep partitions cool and restores fast; a hot tenant
  competes only with its cell mates.
* **PERF 4 (networking):** regional API endpoints; the router talks to cells inside the Region.
* **PERF 5 (process):** the per-cell latency widget makes "one slow cell" obvious and the
  per-tenant widget makes "one slow tenant" obvious.

### Cost Optimization

* **COST 5/COST 6 (service and size selection):** everything is pay-per-request, so N cells cost
  roughly the same *variable* money as one big stack. The fixed cost per cell is a KMS key, five
  alarms, one composite alarm and one dashboard (about USD 5-6/month per cell after the free tier).
* **COST 7 (pricing models):** provisioned concurrency on the router only; cells stay on demand.
* **COST 3 (monitoring):** every resource is tagged `CellId`, so Cost Explorer can show the cost
  per cell and, with the tenant count, the cost per tenant.

### Sustainability

* **SUS 2 (align to demand):** serverless cells scale to zero individually; an empty cell costs
  only its fixed observability.
* **SUS 3 (software patterns):** cells small enough to be tested at full scale avoid over-sized
  staging environments.
* **SUS 5 (hardware):** arm64 Lambda.

## Failure modes and resilience

| Failure | Blast radius | Detection | Mitigation (built in) |
|---|---|---|---|
| Bug or bad deployment in one cell | Tenants of that cell (1/N) | `CELL-UNHEALTHY-cell-NN` composite alarm; one red line on the fleet dashboard | Wave stops at that cell (`deploy.sh` health check); roll back that cell; other cells keep the previous revision |
| Poison request from one tenant crashes the function | Tenants of that cell | Same, plus `Requests` by `TenantId` on the cell dashboard | Contain: migrate the tenant to a quarantine cell (`action: migrate`), or mark the cell `draining` |
| Hot tenant saturates a cell | Tenants of that cell get 429s | `cell-NN-api-throttled` (sustained rate at quota), `cell-NN-table-errors` | The stage throttle protects everyone else; migrate the tenant or raise the cap deliberately |
| Cell table throttled or in error | That cell | `cell-NN-table-errors` | On-demand capacity absorbs most bursts; no other cell touches the table |
| Cell's API/Lambda outage | That cell; router returns 5xx for its tenants | Cell alarms; router breaker opens after 3 failures per execution environment | Router fails fast (503 + `Retry-After`) instead of piling up timeouts; mark the cell `unhealthy` to stop even trying |
| Mapping table unavailable | New tenants and cold starts fail; warm routers keep working | Router function errors alarm (only on cold starts / cache misses) | 60 s cache; raise `MappingCacheSeconds`; PITR for the table |
| Mapping data wrong (tenant points at a deleted cell) | That tenant | `CellUnavailable` metric, 503 for that tenant | Registry refuses to deregister cells with tenants (`ForceDelete` needed); fix the item, TTL applies |
| Router function bug or throttling | Every tenant | `ROUTER-UNHEALTHY` composite alarm | Router is tiny and rarely changes; deploy it after the cells with its own revision; provisioned concurrency in prod |
| Router deployed with a bad revision | Every tenant | Same | Alias rollback to the previous version (one parameter) |
| Control plane down (onboarding, registry) | No new tenants, no migrations; existing traffic unaffected | Function errors in the control-plane log groups | Control plane is off the request path by design |
| Regional outage | Every cell in the Region | Everything | Not covered here: deploy cells in a second Region (Variations) or see [multi-Region active-active](../15-multi-region-active-active/) |

**Blast radius math.** With one shared stack a failure affects 100% of tenants. With N equal cells
and one tenant per cell assignment, a cell-level failure affects 1/N: 50% with 2 cells (the dev
default), 10% with 10, 5% with 20. The failure *rate* does not change; the *impact* per failure does,
and so does the time to diagnose, because "which cell" is one dimension on every metric.

**Shuffle sharding.** Assign each tenant to k cells instead of one (the router tries the second if
the first fails) and pick the k cells pseudo-randomly. With n cells and k per tenant there are
C(n, k) = n! / (k! (n-k)!) distinct combinations. Example: n = 8, k = 2 gives C(8, 2) = 28
combinations. A poison tenant takes down its two cells; the only tenants that lose *both* their
cells are those with the identical pair, 1/28 ≈ 3.6% of tenants, instead of 1/8 = 12.5% with plain
sharding, and tenants sharing one cell still succeed on retry. With n = 16, k = 2 it is 1/120 ≈ 0.8%.
This pattern implements single-cell assignment with a hash fallback; extending the mapping item to a
list of k cells and the router to a retry-on-second-cell is the natural next step, and the math above
tells you what it buys.

Recovery objectives as shipped: **RTO for a cell failure ≈ 1-3 min** (router breaker opens within
seconds per environment; marking the cell `unhealthy` takes effect within `MappingCacheSeconds`),
**RPO ≈ 0** inside a cell (DynamoDB), **RTO ≈ 30-60 min** to restore one cell's table from PITR.

## Scaling and performance

* **Scale out by adding cells, not by growing cells.** `CELL_COUNT=5 deploy.sh` adds cells that
  register themselves; the onboarding function starts filling them; existing tenants do not move.
  A cell's size is fixed on purpose: its `MaxTenantsPerCell` and `CellRateLimit` are the numbers you
  load-tested in staging with a full cell.
* **Cell sizing.** Small enough that one cell can be tested at 100% of its capacity in a staging
  account (that is what "test at production scale" means here). Big enough that the fixed cost per
  cell (key, alarms, dashboard, minimum provisioned resources) is small per tenant. Serverless cells
  can be small (tens to hundreds of tenants); container or database-backed cells tend to be bigger.
* **Router.** Stateless, 512 MB, 5 s cell timeout, 8 s function timeout, provisioned concurrency
  in prod. Its cost per request is one cache lookup and one HTTPS call; its capacity is the fleet's
  capacity, so size its concurrency for the sum of all cells (REL 1).
* **Mapping cache.** 60 s by default. Longer caches mean fewer DynamoDB reads and more resilience
  to a control-plane outage; shorter caches mean migrations and drains take effect sooner. The
  router's `/health` also tells you how many cells it currently knows.
* **Account limits are shared.** Lambda concurrency (1,000 default per Region) and API Gateway
  account throttles are shared by all cells in the account; N cells of 50 rps each is a 50 × N rps
  account. The account-per-cell variant removes this coupling.
* **Latency.** One extra hop (router → cell) adds roughly 20-40 ms inside a Region. If that is too
  much, route at DNS instead: one hostname per tenant (`acme.api.example.com`) resolving directly to
  the cell, with the control plane managing Route 53 records instead of a table.

## Security controls

| Layer | Control |
|---|---|
| Edge | WAF on the router (rate limit, IP reputation, common rule set; block mode in prod); fleet-wide stage throttle; HTTPS only |
| Router | Read-only IAM on the mapping table; forwards only selected headers (`Content-Type`, `Accept`, `Idempotency-Key`, `Authorization`) plus `X-Tenant-Id` and `X-Cell-Id`; no writes; encrypted logs |
| Cells | One IAM role per cell scoped to that cell's table, fault parameter and log group; one KMS key per cell with rotation; per-cell stage throttle; PITR; deletion protection in prod; X-Ray |
| Control plane | Registry role limited to the `CELL` partition via `dynamodb:LeadingKeys`; onboarding role is the only tenant-item writer; mapping table under the control-plane key with PITR |
| Audit | Access logs on the router and every cell (with `cell` field), EMF request lines with `TenantId`, WAF logs, CloudTrail for control-plane invocations (who onboarded or migrated whom) |

Not included, deliberately: **router-to-cell authentication**. The cells' `execute-api` hostnames
are reachable without going through the router. In production add one of: a shared header secret
(as pattern 01 does between CloudFront and the ALB, resolved from Secrets Manager), IAM
authorisation on the cell APIs with SigV4 signing in the router, or a private API per cell behind an
interface endpoint. Also not included: end-user authentication (a Cognito or Lambda authoriser on
the router; see [serverless web app](../02-serverless-web-app/)), which is what makes `X-Tenant-Id`
trustworthy (derive it from the token, never from a client-supplied header, in real systems).

## Cost model

Indicative monthly cost in `us-east-1`, on-demand pricing, excluding data transfer out and
free-tier credits. Use the [AWS Pricing Calculator](https://calculator.aws/) for your numbers.

| Component | dev (2 cells, as shipped) | prod (10 cells, before traffic) | Notes |
|---|---|---|---|
| Per cell: KMS key | 2 x 1 | 10 x 1 | Isolation costs USD 1/month per cell |
| Per cell: alarms (5 metric + 1 composite) | 2 x 1 | 10 x 1 | 0.10 per metric alarm, 0.50 per composite |
| Per cell: dashboard | 0 (first 3 free) | ≈ 8 x 3 = 24 | Largest fixed cost at scale; see levers |
| Per cell: API Gateway, Lambda, DynamoDB | ≈ 0 + traffic | ≈ 3.50 per million requests + Lambda + DynamoDB | Same variable cost as a single stack, split by cell |
| Router: Lambda provisioned concurrency | 0 | ≈ 60 (10 environments of 512 MB) | The router's fixed cost |
| Router: API Gateway, WAF | ≈ 9 (WAF ACL + 3 rules) | ≈ 10 + 0.60 per million | One WAF for the fleet |
| Control plane: table, functions, key, topic | ≈ 2 | ≈ 3 | Almost idle |
| Fleet observability: alarms, dashboard, logs | ≈ 3 | ≈ 15 | EMF logs are billed as log ingestion (≈ 0.50 per GB) |
| **Total** | **≈ USD 20-30** | **≈ USD 150 + traffic** | Roughly: one stack's variable cost + USD 5-6 fixed per cell |

Cost levers:

1. Drop the per-cell dashboards in prod (`SEARCH` on the fleet dashboard already shows every cell)
   or keep them only for cells under investigation; USD 3 per dashboard per month adds up.
2. Fewer, bigger cells reduce fixed cost; more, smaller cells reduce blast radius. Choose the cell
   size by blast radius first, then check the fixed cost per tenant.
3. Share one KMS key across cells if the compliance story does not need per-cell keys.
4. Reduce EMF volume by sampling non-error requests (keep every error line).
5. Right-size router provisioned concurrency from `ProvisionedConcurrencyUtilization`.

## Observability

**Metrics that matter**

| Level | Metric (namespace) | Healthy looks like | Alarm |
|---|---|---|---|
| Fleet | `AWS/ApiGateway 5XXError`, `Latency` p99 on the router | ~0, p99 < 1.5 s | `router-5xx`, `router-latency-p99` |
| Fleet | `AWS/Lambda Errors`, `Throttles` on the router | 0 | `router-function-errors`, `router-throttles` |
| Fleet | `<project>/<env> CellUnavailable` (Service=router) | 0 outside planned drains | `router-cell-unavailable` (> 5/min) |
| Cell | `<project>/<env> Requests`, `Errors`, `LatencyMs` by `CellId` (EMF) | Errors ~0, p99 < 2 s | via API Gateway/Lambda alarms per cell |
| Cell | `AWS/ApiGateway 5XXError`, `Latency` p99, `Count`/60 vs quota | ~0, < 2 s, < quota | `cell-NN-api-5xx`, `cell-NN-latency-p99`, `cell-NN-api-throttled` |
| Cell | `AWS/Lambda Errors`; DynamoDB throttles + system errors | 0 | `cell-NN-function-errors`, `cell-NN-table-errors` |
| Tenant | `Requests`, `LatencyMs` by `CellId`+`TenantId` (EMF) | No single tenant dominates | Dashboard only (add per-tenant alarms for VIPs) |

**Composite alarms.** `ROUTER-UNHEALTHY` is the fleet-wide page. `CELL-UNHEALTHY-cell-NN` is the
per-slice page; its description names the cell, and `aws dynamodb query` on `pk = CELL` plus a
query on the tenant partition tells you exactly which tenants are inside.

**Dashboards.** `<project>-<env>-cell-fleet`: router row (requests, 5xx, latency, cells reported
unavailable by cell) and cell rows built with `SEARCH('{<ns>,CellId} MetricName="Requests"', ...)`
so a new cell appears automatically. `<project>-<env>-cell-NN`: the cell's requests, errors, latency,
top tenants, API and function health, table capacity.

**Logs.** `/<project>/<env>/cells/<cell>/app` (EMF request lines with `TenantId` and `status`),
`/<project>/<env>/cells/<cell>/api-access` (with a `cell` field), `/<project>/<env>/cells/router/*`,
`/<project>/<env>/cells/control-plane/*` (every onboarding and migration), `aws-waf-logs-<project>-<env>-router`.

```
# Which tenants in this cell produced errors in the last hour?
fields @timestamp, TenantId, status
| filter Errors > 0
| stats count() as errors by TenantId | sort errors desc

# Router: how often was each cell skipped as unavailable?
fields @timestamp, CellId
| filter CellUnavailable > 0
| stats count() by CellId, bin(5m)
```

**Traces.** X-Ray is on for the router and every cell; a trace shows router → cell API → cell
function → table, with the cell id in the segment names.

## Deployment

Prerequisites:

* AWS CLI v2, Python 3 (parameter merging) and `curl` (cell health checks in `deploy.sh`).
* Permissions to create the resources (admin in a sandbox account is simplest).
* One Region. The pattern is single-Region by design; see Variations for Region-per-cell.

Stack order and what each layer creates (stack names are
`<project>-<env>-cell-based-architecture-<layer>`, cells add `-<cell-id>`):

| Layer | Deployed | Creates | Typical time |
|---|---|---|---|
| `00-control-plane.yaml` | once | KMS key, topic, mapping table, registry and onboarding functions, API Gateway account role | 2-3 min |
| `10-cell.yaml` | once per cell, sequentially | Cell key, table, fault switch, function + alias, REST API + stage, registration, 5 alarms + composite, dashboard | 3-4 min per cell |
| `20-router.yaml` | once | Router function + alias (provisioned concurrency in prod), REST API `{proxy+}`, WAF | 3 min |
| `30-observability.yaml` | once | Router alarms + composite, fleet dashboard | 1 min |

The generic `scripts/deploy-pattern.sh` deploys each template once and cannot loop over cells, so
this pattern ships its own script:

```bash
# dev: control plane, cell-01 and cell-02, router, observability
export AWS_REGION=us-east-1
patterns/16-cell-based-architecture/deploy.sh dev

# more cells, or one specific cell (adding a cell registers it automatically)
CELL_COUNT=4 patterns/16-cell-based-architecture/deploy.sh dev
CELLS="cell-05" ONLY=10-cell patterns/16-cell-based-architecture/deploy.sh dev

# prod: edit parameters/prod/*.json, then deploy in waves with 5 minutes of bake time per cell
BAKE_SECONDS=300 patterns/16-cell-based-architecture/deploy.sh prod

# a new application revision, one cell at a time (the wave stops if a cell does not become healthy)
BAKE_SECONDS=600 ONLY=10-cell patterns/16-cell-based-architecture/deploy.sh prod CodeRevision=8
```

Onboard tenants (the control plane is invoked, never called from the request path):

```bash
FN=app-patterns-dev-onboarding
aws lambda invoke --function-name $FN --cli-binary-format raw-in-base64-out \
  --payload '{"tenantId":"acme"}' /dev/stdout                     # least-loaded healthy cell
aws lambda invoke --function-name $FN --cli-binary-format raw-in-base64-out \
  --payload '{"tenantId":"globex","cellId":"cell-02"}' /dev/stdout  # pinned
aws lambda invoke --function-name $FN --cli-binary-format raw-in-base64-out \
  --payload '{"action":"migrate","tenantId":"acme","toCellId":"cell-02"}' /dev/stdout
```

Notes:

* Use a `PROJECT_NAME` that no other pattern uses in the same account and Region: export names
  (`<project>-<env>-KmsKeyArn`, `-AlarmTopicArn`, ...) would collide.
* Per-cell parameter overrides go in `parameters/<env>/10-cell.<cell-id>.json` (for example a
  bigger quota for a cell that hosts large tenants).
* **Cell drain / decommission procedure:** (1) set the cell's `status` to `draining` in the mapping
  table so no new tenant is assigned; (2) migrate each tenant with `action: migrate` (and copy its
  data between cell tables: an export/import or a Streams-fed copy, outside this pattern's scope);
  (3) when `tenantCount` is 0, delete the cell stack. The registry refuses to deregister a cell
  that still has tenants unless the stack is updated with `ForceDelete=true`.
* The `AWS::ApiGateway::Account` resource lives in the control plane (singleton per account and
  Region). If another stack already manages it, remove it from `00-control-plane.yaml`.

## Validation

Functional:

```bash
BASE=app-patterns-dev-cell-based-architecture
ROUTER=$(aws cloudformation describe-stacks --stack-name $BASE-20-router --query "Stacks[0].Outputs[?OutputKey=='RouterUrl'].OutputValue" --output text)

curl -s "$ROUTER/health"; echo                                   # {"router": "ok", "cells": 2}
curl -s -i "$ROUTER/items" -H 'X-Tenant-Id: acme' | grep -i -E 'x-cell-id|^HTTP'   # routed, X-Cell-Id: cell-0N
curl -s -X POST "$ROUTER/items" -H 'X-Tenant-Id: acme' -d '{"name":"first"}'; echo   # "cell": "cell-0N"
curl -s "$ROUTER/items" -H 'X-Tenant-Id: globex' -i | grep -i x-cell-id           # possibly another cell
curl -s -o /dev/null -w '%{http_code}\n' "$ROUTER/items"                            # 400: header required

# Where is everybody? (control-plane view)
aws dynamodb query --table-name app-patterns-dev-cell-map \
  --key-condition-expression 'pk = :p' --expression-attribute-values '{":p":{"S":"CELL"}}' \
  --query 'Items[].[sk.S,status.S,tenantCount.N,maxTenants.N]' --output table
```

Resilience (game day; the point is to *see* the blast radius):

```bash
# 1. Break cell-01 completely: every request routed to it returns 500. Tenants on cell-02 are unaffected.
aws ssm put-parameter --name /app-patterns/dev/cells/cell-01/fault --value error --overwrite
for t in acme globex initech umbrella; do
  printf '%-10s ' $t; curl -s -o /dev/null -w '%{http_code} ' "$ROUTER/items" -H "X-Tenant-Id: $t"
  curl -s -D - -o /dev/null "$ROUTER/items" -H "X-Tenant-Id: $t" | grep -i x-cell-id
done
# Expected: tenants on cell-01 -> 500 then 503 (breaker opens after 3 failures per environment), others -> 200.
# CELL-UNHEALTHY-cell-01 fires; ROUTER-UNHEALTHY does NOT (the router is passing errors through).

# 2. Contain it from the control plane: mark the cell unhealthy so the router fails fast for it everywhere.
aws dynamodb update-item --table-name app-patterns-dev-cell-map \
  --key '{"pk":{"S":"CELL"},"sk":{"S":"cell-01"}}' \
  --update-expression 'SET #s = :u' --expression-attribute-names '{"#s":"status"}' \
  --expression-attribute-values '{":u":{"S":"unhealthy"}}'
# Within 60 s (cache) every request for cell-01 tenants is 503 + Retry-After; CellUnavailable rises on the dashboard.

# 3. Move a VIP tenant out of the sick cell (mapping only; its data stays in cell-01's table in this lab).
aws lambda invoke --function-name app-patterns-dev-onboarding --cli-binary-format raw-in-base64-out \
  --payload '{"action":"migrate","tenantId":"acme","toCellId":"cell-02"}' /dev/stdout

# 4. Repair and restore.
aws ssm put-parameter --name /app-patterns/dev/cells/cell-01/fault --value none --overwrite
aws dynamodb update-item --table-name app-patterns-dev-cell-map --key '{"pk":{"S":"CELL"},"sk":{"S":"cell-01"}}' \
  --update-expression 'SET #s = :h' --expression-attribute-names '{"#s":"status"}' --expression-attribute-values '{":h":{"S":"healthy"}}'

# 5. Latency instead of errors: "slow" makes cell-01 take 3 s; the cell's p99 alarm fires, the router's may too.
aws ssm put-parameter --name /app-patterns/dev/cells/cell-01/fault --value slow --overwrite

# 6. Noisy tenant: 300 requests in a burst against a 20 rps dev cell; the tenant gets 429s, its cell mates slow down, other cells do not notice.
for i in $(seq 1 300); do curl -s -o /dev/null -w '%{http_code}\n' "$ROUTER/items" -H 'X-Tenant-Id: noisy' & done | sort | uniq -c
```

Expected observations: on the fleet dashboard exactly one line turns red in tests 1 and 5; the
`CellUnavailable` widget shows only `cell-01` in test 2; the `Requests by cell` widget shows the
burst of test 6 in one cell only.

## Cleanup

```bash
patterns/16-cell-based-architecture/destroy.sh dev
# cells that still have tenants assigned refuse to deregister; migrate them first or force it:
FORCE_DELETE=true patterns/16-cell-based-architecture/destroy.sh dev
```

In prod, every table (mapping and per cell) is retained with deletion protection, and the KMS keys
wait out their pending-deletion window. Review and delete them by hand when you are sure.

## Variations and related patterns

* **Account-per-cell.** Deploy `10-cell.yaml` into a separate account per cell (or per group of
  cells) and keep the control plane and router in a shared account. You gain hard quota isolation
  (Lambda concurrency, API Gateway limits, KMS request rates are per account) and a blast radius
  that includes IAM and billing. The registry function then needs a cross-account role, and the
  router's `endpoint` field already works across accounts because it is a public HTTPS URL.
* **Region-per-cell.** Put cells in different Regions (or every cell in two Regions) and let the
  router pick by tenant home Region; combine with
  [multi-Region active-active](../15-multi-region-active-active/) for the cells that need it. The
  control plane's mapping table becomes a global table.
* **Shuffle sharding.** Store k cells per tenant in the mapping item; the router tries the second
  cell when the first fails on an idempotent request. See the math in Failure modes.
* **Bigger cells.** Replace the cell's Lambda + DynamoDB with the ECS service and Aurora of
  [microservices on ECS Fargate](../03-microservices-ecs-fargate/) or the EC2 tier of
  [three-tier web app](../01-three-tier-web-app/); the router and control plane do not change.
* **Router in DNS.** One hostname per tenant resolving to its cell (Route 53 records managed by the
  control plane) removes the router hop and the router as a shared component; you lose per-request
  circuit breaking and central WAF.
* **Cells inside a SaaS tiering model.** Premium tenants in dedicated (silo) cells, standard
  tenants pooled in shared cells; see [multi-tenant SaaS](../25-multi-tenant-saas/).
* **Break it for real.** Use AWS Fault Injection Service against one cell's resources with the
  cell's composite alarm as stop condition; see [resilience testing](../17-resilience-testing/).

## Real-world examples

* **Payments / fintech:** merchants assigned to cells; a malformed webhook payload from one
  merchant's integration crashes one cell, and the on-call sees exactly which merchants to notify.
* **Healthcare SaaS (EHR):** hospitals as tenants, one cell per group of hospitals, per-cell keys
  for the compliance narrative, deployment waves aligned with hospital maintenance windows.
* **Identity / authentication providers:** the router is the OIDC discovery endpoint's neighbour;
  cells hold user pools per customer group; a bad rules deployment never locks out every customer.
* **B2B SaaS (CRM, HR, ERP):** thousands of small tenants pooled into cells of a few hundred, VIP
  tenants pinned to dedicated cells, migrations used to rebalance as tenants grow.
* **Telco and IoT platforms:** device fleets sharded by cell so a firmware bug's reconnect storm
  exhausts one cell's quota rather than the platform.
* **Gaming:** game shards as cells; a hot shard's player surge is contained by the cell quota.

## References

* [Amazon Builders' Library: Workload isolation using shuffle-sharding](https://aws.amazon.com/builders-library/workload-isolation-using-shuffle-sharding/)
* [AWS Well-Architected: Reducing the scope of impact with cell-based architecture (whitepaper)](https://docs.aws.amazon.com/wellarchitected/latest/reducing-scope-of-impact-with-cell-based-architecture/reducing-scope-of-impact-with-cell-based-architecture.html)
* [Amazon Builders' Library: Static stability using Availability Zones](https://aws.amazon.com/builders-library/static-stability-using-availability-zones/)
* [Amazon Builders' Library: Automating safe, hands-off deployments](https://aws.amazon.com/builders-library/automating-safe-hands-off-deployments/)
* [DynamoDB transactions (TransactWriteItems)](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/transaction-apis.html)
* [IAM condition dynamodb:LeadingKeys](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/specifying-conditions.html)
* [CloudFormation custom resources](https://docs.aws.amazon.com/AWSCloudFormation/latest/UserGuide/template-custom-resources.html)
* [CloudWatch Embedded Metric Format specification](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/CloudWatch_Embedded_Metric_Format_Specification.html)
* [CloudWatch metrics search expressions](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/search-expression-syntax.html)
* [API Gateway throttling per stage and method](https://docs.aws.amazon.com/apigateway/latest/developerguide/api-gateway-request-throttling.html)
* [Lambda provisioned concurrency](https://docs.aws.amazon.com/lambda/latest/dg/provisioned-concurrency.html)
* [Circuit breaker pattern (AWS Prescriptive Guidance)](https://docs.aws.amazon.com/prescriptive-guidance/latest/cloud-design-patterns/circuit-breaker.html)
