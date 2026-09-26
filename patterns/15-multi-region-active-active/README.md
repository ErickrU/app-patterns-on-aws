# 15. Multi-Region active-active

`Pillars: Reliability · Performance` · `Complexity: high` · `Cost tier: $$ (dev ≈ USD 50/month, prod ≈ USD 350/month + traffic, two Regions)`

Two Regions, both live, both taking reads and writes. Each Region runs an identical serverless
stack (API Gateway, Lambda, a replica of one DynamoDB global table) and Route 53 sends every user to
the closest healthy Region. When a Region fails, its users move to the other one in about a minute
with no human action and no data restore, because the data was already there.

## TL;DR

* One `AWS::DynamoDB::GlobalTable` with a replica in each Region: every replica accepts writes and
  changes replicate in about a second (eventual consistency, last-writer-wins) or synchronously
  (multi-Region strong consistency, MRSC, with a witness Region) as a parameter.
* One regional stack deployed twice: regional REST API behind AWS WAF, Python 3.12 / arm64 Lambda,
  per-Region KMS key, SNS topic, Parameter Store configuration and a Secrets Manager secret replicated
  from the primary Region. Nothing in a Region depends on the other Region at request time.
* Route 53 health checks probe `/health` in each Region from outside; latency-based (or failover)
  alias records on an optional custom domain move traffic automatically. A CloudFront distribution
  with origin failover and a Global Accelerator (for ALB/NLB variants) are optional alternatives.
* A Parameter Store "drain switch" per Region makes `/health` fail on demand, so you can move a
  Region out of service (or run the failover game day) without breaking anything.
* Per-Region alarms plus a global dashboard with cross-Region widgets, created in both Regions.
* Four templates and a pattern-local `deploy.sh` that deploys the global table once, the regional
  stack in both Regions, the routing layer once and the observability layer in both Regions.

## Problem and context

A company sells to customers on two continents, or has a regulator that asks "what happens when the
Region is gone?", or has lived through a regional service event that took the product down for hours
while the runbook said "restore the backup in another Region". The classic disaster recovery
strategies ([backup and restore](../12-dr-backup-restore/), [pilot light](../13-dr-pilot-light/),
[warm standby](../14-dr-warm-standby/)) all share two properties: the second Region is idle until
the day it matters, and *somebody has to decide* to fail over. That decision is the slowest and most
error-prone step of any DR plan, and the idle Region is the least tested part of the system.

Active-active removes both. Both Regions serve production traffic all day, so both are known to
work; routing is decided by health checks, so failover is a DNS answer rather than a meeting. The
price is data: the application must be built for a data store that is written in two places at
once, and that shapes the API, the data model and the way conflicts are handled. This pattern shows
the full serverless version of that trade, with the choices written down.

## When to use it / when not to use it

Use it when:

* Recovery objectives are minutes, not hours: RTO of about one minute (health check plus DNS TTL)
  and RPO of about one second (replication lag), with no operator in the loop.
* Users are geographically spread and latency matters: each user talks to the closest Region for
  reads *and* writes.
* The data fits a key/value or document model where an entity (a customer, a tenant, an order) can
  be given a home Region, or where last-writer-wins is acceptable. DynamoDB global tables, MemoryDB
  Multi-Region and Amazon Keyspaces support multiple active writers; see the
  [database decision guide](../../docs/decision-guides/databases.md).
* The team can deploy to two Regions from CI on every release and is willing to keep them in
  lockstep.

Do not use it when:

* The system of record is relational with cross-entity transactions. Aurora Global Database is
  single-writer (secondary Regions can *forward* writes to the primary, but they do not commit them),
  so the honest architecture is [warm standby](../14-dr-warm-standby/) with a fast promotion.
* Data residency rules forbid replicating personal data out of a jurisdiction. You can still run
  two Regions, but with two *separate* datasets and geolocation routing (see Variations), which is a
  different pattern.
* The budget or the team is small. Running two Regions costs roughly twice the compute and adds
  replication charges, and every deployment, alarm, quota and secret exists twice. Start with
  [pilot light](../13-dr-pilot-light/) and grow into this pattern when the business case is clear.
* You only need availability inside one Region: the three-tier or serverless patterns with
  Multi-AZ already survive a data centre failure.

## Architecture

```mermaid
flowchart TB
    User([Users]) -->|DNS query| R53[Route 53<br/>latency or failover records<br/>health check per Region]
    R53 -.->|probes /health| HC1[Health checkers]
    User -->|HTTPS, closest healthy Region| API1
    User -->|HTTPS, closest healthy Region| API2

    subgraph Primary["Primary Region - us-east-1"]
        API1[API Gateway REST<br/>regional endpoint + WAF] --> FN1[Lambda<br/>Python 3.12 arm64]
        FN1 --> DDB1[(DynamoDB replica<br/>PITR, streams)]
        FN1 -.-> SSM1[Parameter Store<br/>mode = active or draining]
        FN1 -.-> SEC1[Secrets Manager<br/>primary secret]
        KMS1[KMS regional key] -.-> SEC1
        CW1[CloudWatch alarms<br/>+ global dashboard] -.-> SNS1[SNS alarms]
    end

    subgraph Secondary["Secondary Region - us-west-2"]
        API2[API Gateway REST<br/>regional endpoint + WAF] --> FN2[Lambda<br/>same code, same revision]
        FN2 --> DDB2[(DynamoDB replica<br/>PITR, streams)]
        FN2 -.-> SSM2[Parameter Store<br/>mode = active or draining]
        FN2 -.-> SEC2[Secrets Manager<br/>replica secret]
        KMS2[KMS regional key] -.-> CW2
        CW2[CloudWatch alarms<br/>+ global dashboard] -.-> SNS2[SNS alarms]
    end

    DDB1 <-->|global table replication<br/>~1 s, last-writer-wins| DDB2
    SEC1 -.->|secret replication| SEC2
    CF[Optional CloudFront<br/>origin group: primary then secondary] -.-> API1
    CF -.-> API2
```

Text version of the two things that matter most, the request path and the data path:

```
Request path                                  Data path
------------                                  ---------
user ─► Route 53 (latency record, health ok?) put_item in us-east-1 ──► replica us-east-1
     ─► api.example.com in the chosen Region        │ stream + replication (~1 s)
     ─► API Gateway (regional) ─► WAF               ▼
     ─► Lambda ─► local DynamoDB replica        replica us-west-2 (same item, LWW on updatedAt)
     ◄─ 200 + X-Served-Region: us-east-1
```

## Components

| Service | Role in this pattern | Why this service | Alternatives |
|---|---|---|---|
| Amazon DynamoDB global tables | System of record with one replica per Region; every replica takes writes; PITR and deletion protection per replica; TTL; optional MRSC with a witness Region. | The only AWS database in this repository where multi-Region *writes* are a managed feature rather than an application project. Single-digit millisecond local latency, replication in about a second. | MemoryDB Multi-Region (in-memory, active-active), Amazon Keyspaces (Cassandra API, multi-Region writes), Aurora Global Database (single writer with write forwarding), ElastiCache Global Datastore (active-passive). |
| Amazon API Gateway (REST, regional) | The regional front door: throttling, access logs, X-Ray, WAF association, optional custom domain per Region. | Regional endpoints expose one hostname per Region, which is exactly what Route 53 health checks and latency records need. REST (not HTTP API) for WAF and usage plans. | HTTP API (cheaper, no WAF), ALB + Lambda, ALB + containers (then use Global Accelerator). |
| AWS Lambda | Business logic, identical in both Regions; reads the drain switch from Parameter Store; writes idempotently and with optimistic locking. | No servers to keep in sync between Regions; scales to the doubled traffic of a failover without pre-provisioning (provisioned concurrency in prod removes the cold-start cliff). | ECS Fargate, EC2 Auto Scaling (see [microservices on ECS Fargate](../03-microservices-ecs-fargate/)). |
| Amazon Route 53 | Health checks per Region (HTTPS string match on `/health`), a calculated "any Region healthy" check, latency-based or failover alias records, health check alarms. | Health checkers run from many AWS locations outside both Regions; DNS is the only layer that is *above* a Region. Alias records are free and health-aware. | AWS Global Accelerator (below), CloudFront origin failover (below), a third-party GSLB. |
| Amazon CloudFront (optional) | One global hostname with an origin group: primary API first, secondary on 5xx or timeout. | Single TLS certificate and hostname without a Route 53 zone; DDoS absorption at the edge. Failover per *request*, but only for GET/HEAD/OPTIONS. | Route 53 records (per resolver instead of per request), Global Accelerator. |
| AWS Global Accelerator (optional) | Two static anycast IPs in front of ALBs or NLBs in both Regions, TCP-level failover in seconds. | For the ALB/NLB variant of the pattern: no DNS caching problems, client IP preservation, traffic dials to drain a Region gradually. API Gateway is not a supported endpoint, hence optional here. | Route 53 latency records with short TTLs. |
| AWS Secrets Manager | Application secret created in the primary Region and replicated to the secondary; the code reads it by name from its own Region. | Replicated secrets have the same name and value everywhere and rotate together; no cross-Region API call at cold start. | Parameter Store SecureString copied by CI (no native replication). |
| AWS Systems Manager Parameter Store | Per-Region configuration: Region role, table name and the `mode` drain switch. | Regional by nature, which is what per-Region behaviour needs; cached by the function for 30 s; changed with one CLI call. | AppConfig (feature flags with validation and gradual rollout). |
| AWS KMS | One customer-managed key per Region for logs, SNS and the primary secret; optional customer-managed keys per replica for the table. | Keys never leave their Region, so multi-Region means one key per Region (multi-Region key pairs when the same key material must decrypt in both). | AWS managed keys (`aws/dynamodb`, `aws/secretsmanager`), used by default for the table and the replica secret. |
| AWS WAF | Regional web ACL per Region: rate limit per IP, IP reputation list, common rule set. Count mode in dev, block mode in prod. | An active-active API doubles the attack surface; WAF is regional, so it is part of the regional stack. | CloudFront-scope WAF when CloudFront is the entry point (must be created in us-east-1). |
| Amazon CloudWatch | Per-Region alarms (API 5xx, p99 latency, Lambda errors and throttles, DynamoDB replication latency, throttles, system errors), composite alarm per Region, global dashboard with cross-Region widgets in both Regions. | Dashboards can render metrics from any Region; alarms cannot, so alarms are regional and dashboards are global. | Third-party observability platforms fed by CloudWatch. |
| Amazon SNS | Alarm topic per Region. | Alerting must not depend on the failed Region. | EventBridge to an incident tool. |

## Request and data flow

1. A client resolves `api.example.com`. Route 53 answers with the alias of the Region that has the
   lowest measured latency to the client's resolver *and* a passing health check. Without a custom
   domain the client calls a Region's `execute-api` hostname directly (the lab setup).
2. The request reaches the regional API Gateway endpoint, is evaluated by WAF (rate limit, IP
   reputation, common rules), throttled at the stage level, logged (one JSON line) and traced.
3. Lambda handles it with the local replica only. Every response carries `X-Served-Region`.
4. `POST /items` is idempotent: the client sends an `Idempotency-Key`; the conditional put turns a
   retry (against either Region) into a no-op that returns the original item.
5. `PUT /items/{id}` uses optimistic locking: the client sends the `version` it read and gets a 409
   if it is stale. That prevents lost updates inside a Region; across Regions two concurrent
   updates of the same item are resolved by DynamoDB with last-writer-wins on the update time.
6. The write appears in the replica's stream and is replicated to the other Region in about a
   second (`ReplicationLatency` metric). With `ConsistencyMode=STRONG` the write is instead
   acknowledged by a quorum of Regions before step 3 returns.
7. `GET /health` reads the `mode` parameter (cached 30 s). `active`: perform a consistent
   `GetItem` on the local replica and answer `{"status": "ok", "region": ...}`. `draining`: answer
   503. Route 53 checkers look for the literal string `"status": "ok"`.
8. When a Region fails three consecutive checks (about 30 s in prod, 90 s in dev) Route 53 stops
   returning its record. Resolvers that cached the alias (60 s TTL) follow within a minute. Nothing
   is promoted, restored or re-pointed: the other Region was already serving writes.

## Well-Architected review

### Operational Excellence

* **OPS 4/OPS 8 (observability):** every Region has the same alarms and its own copy of the global
  dashboard, so the on-call sees both Regions from whichever console still works. Replication
  latency is on the dashboard next to API latency because "why is my write not in the other
  Region?" is the first question after a failover.
* **OPS 5 (flow into production):** one template deployed twice with the same `CodeRevision`.
  The deploy script is the CI job: it refuses to run with `PRIMARY_REGION == SECONDARY_REGION` and
  passes hostnames between Regions, so nobody copies outputs by hand.
* **OPS 6 (deployment risk):** the alias is the deployment unit; the version description carries
  the revision. Roll out one Region, watch its composite alarm, then the other. If Region B is
  broken by a release, drain it (`mode=draining`) and Region A carries the load while you roll back.
* **OPS 7 (readiness):** the Validation section is the game day: drain a Region, watch DNS move,
  un-drain it. Run it every quarter; a failover that has never been exercised does not exist.

### Security

* **SEC 2/SEC 3 (identities and permissions):** the function role in each Region can only touch
  the local replica (ARN built from the Region), the local parameters and the local secret. A
  compromised Region cannot reach the other Region's resources through this role.
* **SEC 5 (network protection):** WAF per Region with rate limiting; API Gateway throttling per
  stage; TLS 1.2 minimum on custom domains.
* **SEC 8 (data at rest):** DynamoDB encrypted (AWS managed key by default, customer-managed keys
  per replica as a parameter), log groups and SNS encrypted with the regional key, secrets encrypted
  by Secrets Manager in both Regions.
* **SEC 9 (data in transit):** HTTPS only (API Gateway has no plaintext listener); DynamoDB and
  Secrets Manager replication travel encrypted on the AWS backbone.
* **SEC 10 (incident response):** the drain switch is also a security lever: a Region under
  attack or suspected of compromise can be taken out of rotation in one call while it is
  investigated. The `/items` routes are unauthenticated in this lab; add a Cognito or IAM authoriser
  (see [serverless web app](../02-serverless-web-app/)) before real data is stored.

### Reliability

* **REL 1 (quotas):** a failover doubles the surviving Region's traffic within a minute. Lambda
  concurrency, API Gateway account throttles and DynamoDB on-demand table limits must be sized
  for 100% of the traffic in *each* Region, not 50%. The Lambda throttles alarm is the tripwire.
* **REL 4/REL 5 (distributed interactions):** idempotent writes, optimistic locking, timeouts
  well below the API Gateway limit, no cross-Region calls on the request path.
* **REL 6 (monitoring):** three viewpoints: Route 53 health checks (outside-in), the composite
  alarm per Region (inside-out), replication latency (between).
* **REL 7 (adapt to demand):** serverless in both Regions; provisioned concurrency in prod for
  the traffic step of a failover.
* **REL 8 (change):** lockstep deployments; the same revision in both Regions; feature flags in
  Parameter Store rather than half-deployed code.
* **REL 9 (backups):** PITR on every replica. Replication copies mistakes too (a bad `DELETE`
  reaches both Regions in a second), so PITR is the only protection against logical corruption.
* **REL 10 (fault isolation):** the Region is the fault boundary; each Region is *statically
  stable*, that is, it keeps working when the other Region is unreachable because it never needed
  it (local replica, local secret, local parameters, local alarms). See
  [reliability](../../docs/well-architected/reliability.md).
* **REL 11 (withstand component failure):** Multi-AZ is implicit in every regional service used.
* **REL 13 (DR):** RTO about 1 minute, RPO about 1 second (EVENTUAL) or zero (STRONG), no
  operator action. See the [disaster recovery decision guide](../../docs/decision-guides/disaster-recovery.md).

### Performance Efficiency

* **PERF 1/PERF 2 (selection):** Graviton Lambda, regional API endpoints (an edge-optimised
  endpoint would add a CloudFront hop per Region and hide the Region from the health checks).
* **PERF 3 (data):** reads and writes are local in both Regions; single-table design with the
  tenant as partition key keeps an entity's items in one partition and one home Region.
* **PERF 4 (networking):** latency-based routing sends each resolver to the closest Region; the
  health check `MeasureLatency` flag shows what the world sees from each checker location.
* **PERF 5 (process):** the dashboard puts both Regions' p99 side by side; a Region drifting
  from the other is visible at a glance.

### Cost Optimization

* **COST 5/COST 6 (service and size selection):** everything is pay-per-request, so the second
  Region is not "idle capacity": when traffic splits 50/50, each Region bills half. The genuine
  duplicates are fixed costs (WAF, keys, alarms, dashboards) and replication.
* **COST 7 (pricing models):** none needed in dev; in prod, provisioned concurrency is cheaper
  than on-demand above roughly 60% utilisation.
* **COST 8 (data transfer):** replicated writes are billed as replicated write units in the
  receiving Region plus cross-Region transfer. Write-heavy tables pay this twice; read-heavy tables
  hardly notice.
* **COST 3 (monitoring):** tags per Region (`RegionRole`) split the bill in Cost Explorer.

### Sustainability

* **SUS 1 (Region selection):** two Regions means two carbon footprints; pick Regions with low
  carbon intensity when latency allows.
* **SUS 2 (align to demand):** serverless in both Regions; no idle standby fleet.
* **SUS 5 (hardware):** arm64 Lambda.

## Failure modes and resilience

| Failure | Blast radius | Detection | Mitigation (built in) |
|---|---|---|---|
| Regional API Gateway or Lambda outage in one Region | Users routed to that Region get errors for up to ~1 min | Health check fails 3x; `region-unhealthy-<region>` alarm; API 5xx alarm | Route 53 stops returning the record; resolvers move within the TTL; other Region takes 100% |
| DynamoDB event in one Region | Writes and reads fail in that Region | `ddb-system-errors`, `/health` fails (it reads the table) | Same DNS failover; data already present in the other replica |
| Replication lag grows (network event between Regions) | Users switching Regions see stale data; RPO grows | `ddb-replication-latency` alarm | Both Regions keep serving; when the link recovers, replication catches up and LWW resolves overlaps |
| Two Regions write the same item at the same moment | One update is overwritten (LWW) | `writtenIn` attribute shows the winner; application audit trail | Home-Region affinity per tenant makes this rare; optimistic locking catches it within a Region; STRONG mode removes it |
| Bad deployment in one Region | That Region's users | Composite alarm in that Region | Drain the Region (`mode=draining`), roll back, un-drain; the other Region carries the load |
| Bad data change (bug deletes items) | Both Regions within ~1 s | Business metrics, customer reports | PITR restore of one replica to a new table, repair, re-import; replication does not protect against this |
| Route 53 health checkers cannot reach a healthy Region (partition) | That Region is pulled from DNS although it works | Health check alarm without an internal alarm | Traffic still served by the other Region; investigate before overriding (Route 53 `Inverted`/ARC routing controls are the manual lever) |
| Both Regions unhealthy | Full outage | `ALL-REGIONS-UNHEALTHY` (calculated health check) | Page immediately; this is the "the bug is in our code" signal, not an infrastructure one |
| Lambda concurrency quota too small for 2x traffic | Throttles after a failover | `lambda-throttles` alarm | Quota sized for 100% per Region (REL 1); provisioned concurrency in prod |
| Health check flapping (slow `/health`) | Traffic oscillates | Health check status graph | `FailureThreshold` 3, `/health` does one cheap consistent read only |
| Secret replication fails | Secondary cold starts cannot read the secret | Function errors in the secondary | Replica exists from the first deploy; rotation updates both; check `ReplicationStatus` |

Recovery objectives as shipped: **RTO ≈ 60-90 s** for a Regional failure (three failed checks at
10 s intervals in prod plus the 60 s alias TTL), **RPO ≈ 1 s** with `EVENTUAL`, **RPO = 0** with
`STRONG` (at the cost of cross-Region write latency), **RPO ≤ 5 min / RTO ≈ 30-60 min** for
logical corruption via PITR.

## Scaling and performance

* **Compute.** Lambda scales per Region. Plan concurrency for the whole load in each Region: if
  peak is 400 concurrent requests globally, each Region needs headroom for 400, not 200. In prod the
  alias carries provisioned concurrency so a failover does not start with a wall of cold starts.
* **API.** Stage throttles (`ThrottleRateLimit`/`ThrottleBurstLimit`) are per Region and should be
  set to the global peak. The account-level limit (10,000 rps default) is also per Region.
* **Data.** On-demand capacity scales per replica independently. Hot partitions are the limit that
  survives: one partition key cannot exceed 1,000 WCU / 3,000 RCU in *any* Region, and a
  replicated write consumes write units in the receiving Region too. Spread big tenants over
  several partition keys (write sharding) before they hit the wall.
* **Consistency versus latency.** `EVENTUAL` gives local write latency (single-digit ms) and
  eventual convergence. `STRONG` adds a cross-Region round trip to every write (tens of ms between
  us-east-1 and us-west-2, more between continents) and requires a third Region as witness; reads
  with `ConsistentRead=true` then never return stale data in either Region.
* **Routing choice.** Latency routing optimises the median user; geolocation routing pins
  countries to Regions (data residency, predictable placement); weighted routing lets you shift 5%,
  20%, 50% of traffic into a new Region or a new version. All three combine with health checks.
* **Load testing.** Test with one Region drained: the surviving Region must pass the load test on
  its own. That is the only load test that proves the failover.

## Security controls

| Layer | Control |
|---|---|
| Edge | Route 53 alias records (no IPs to leak), optional CloudFront (TLS 1.2+, HTTP/3), optional Global Accelerator with client IP preservation |
| API | Regional WAF (rate limit, IP reputation, common rule set; block mode in prod), stage throttling, access logs with redacted bodies, X-Ray, custom domain TLS 1.2 policy, execute-api HTTPS only |
| Compute | Function role per Region limited to the local replica ARN, local parameters and local secret; no cross-Region permissions; JSON logs with retention; encrypted log groups |
| Data | DynamoDB encrypted at rest (AWS managed or customer-managed key per replica), PITR, deletion protection in prod, TTL for data minimisation; replication encrypted in transit |
| Secrets and configuration | Secrets Manager with replication and KMS; Parameter Store values are non-secret (mode, role, table name) |
| Keys | One customer-managed key per Region with rotation; key policies scoped to CloudWatch Logs, SNS and the account |
| Audit | API access logs and WAF logs per Region, CloudTrail (account level) shows who flipped the drain switch |

Not included, deliberately: authentication on `/items` (add Cognito, IAM or a Lambda authoriser;
see [serverless web app](../02-serverless-web-app/)), CloudFront-scope WAF (must be created in
us-east-1), Shield Advanced, GuardDuty and Security Hub (see
[security baseline](../20-security-baseline/)), and Route 53 Application Recovery Controller
routing controls for a manual, highly available failover switch.

## Cost model

Indicative monthly cost in `us-east-1` + `us-west-2`, on-demand pricing, excluding data transfer
out and free-tier credits. Use the [AWS Pricing Calculator](https://calculator.aws/) for your numbers.

| Component | dev (as shipped) | prod (as shipped, before traffic) | Notes |
|---|---|---|---|
| API Gateway REST requests | 2 x ≈ 5 (health checkers alone: ~1.4M requests/month per Region at 30 s) | 2 x ≈ 15 (10 s interval) + 3.50 per million user requests | Health checkers from ~16 locations are a real traffic source |
| Lambda | 2 x ≈ 1 | 2 x ≈ 30 (5 provisioned environments of 512 MB) + invocations | Provisioned concurrency is the fixed part of the prod bill |
| DynamoDB global table | ≈ 1 (health reads) | ≈ 1.25 per million writes in each Region + 1.875 per million replicated writes + storage x 2 | Every write is billed twice (local + replicated) |
| Route 53 health checks | 3 x ≈ 2.50 (HTTPS + string match + latency) | 3 x ≈ 3.50 (fast interval) | Calculated check ≈ 0.50 |
| Route 53 hosted zone + queries | ≈ 0.50 + 0.40 per million | ≈ 0.50 + queries | Latency records are billed as standard queries; alias to API Gateway is free |
| AWS WAF | 2 x ≈ 9 (ACL + 3 rules + requests) | 2 x ≈ 10 + 0.60 per million | Largest fixed cost of the pattern |
| KMS, Secrets Manager, Parameter Store | ≈ 3 | ≈ 3 | Replica secret 0.40; standard parameters are free |
| CloudWatch (alarms, dashboards, logs) | ≈ 6 | ≈ 15 | 7 alarms + 1 composite per Region, 2 dashboards (first 3 free) |
| CloudFront (optional, dev default on) | ≈ 1 | traffic dependent | No caching; billed per request and GB |
| **Total** | **≈ USD 45-55** | **≈ USD 150 + traffic (≈ 350 at 50M requests/month)** | Roughly 2x a single-Region serverless API plus replication |

Cost levers:

1. Health check interval 30 s instead of 10 s in prod trades 60 s of RTO for a third of the
   health-check and API request cost.
2. Drop WAF managed rule groups you do not need (each rule group is a fixed monthly fee per Region).
3. Right-size provisioned concurrency from the `ProvisionedConcurrencyUtilization` metric; keep it
   only in the Region that would receive the failover traffic if your traffic is very asymmetric.
4. Use TTL to expire data that does not need to live in two Regions forever (storage is billed twice).
5. For very write-heavy tables, batch or coalesce writes before they reach DynamoDB (each replicated
   write is billed again in the other Region).

## Observability

**Metrics that matter, by viewpoint**

| Viewpoint | Metric | Healthy looks like | Alarm |
|---|---|---|---|
| Outside-in | `AWS/Route53 HealthCheckStatus` per Region and calculated | 1 | `region-unhealthy-<region>` (2 min), `ALL-REGIONS-UNHEALTHY` (1 min) (us-east-1 only) |
| Outside-in | `AWS/Route53 TimeToFirstByte` per checker Region | Stable, close to the Region's real latency | Dashboard only |
| API | `AWS/ApiGateway 5XXError`, `Latency` p99 per Region | ~0, p99 < 1.5 s | > 10/min for 3 of 5 min; p99 > threshold |
| Compute | `AWS/Lambda Errors`, `Throttles`, `Duration` per Region | ~0, 0, stable | > 5/min (prod) for 3 of 5 min; any throttle |
| Data | `AWS/DynamoDB ReplicationLatency` (TableName, ReceivingRegion) | < 1,000 ms | > 5 s for 3 of 5 min |
| Data | `WriteThrottleEvents` + `ReadThrottleEvents`, `SystemErrors` | 0 | Any, 3 min |
| Security | `AWS/WAFV2 BlockedRequests` per Region | Low, flat | Dashboard only (add an alarm as in pattern 01) |

**Composite alarm.** `<project>-<env>-REGION-UNHEALTHY-<region>` = API 5xx OR p99 latency OR
Lambda errors OR DynamoDB system errors, one per Region. Page on it. If it fires in one Region
and the Route 53 alarm for that Region fires too, the system is doing its job; if the Route 53
alarm does *not* fire, `/health` is lying (it passes while users fail) and needs a deeper check.

**Dashboard.** `<project>-<env>-active-active`, created in both Regions, with each series
labelled by Region: health check status and latency from the checkers, requests, 5xx and p99 per
Region, Lambda invocations, errors, throttles and duration per Region, replication latency in both
directions, consumed write units and throttles per Region.

**Logs.** `/<project>/<env>/active-active/api-function` (JSON, one line per request with `region`,
`route`, `status`, `ms`), `/<project>/<env>/active-active/api-access` (API Gateway access log with
integration latency), `aws-waf-logs-<project>-<env>`, all per Region.

```
# Which Region served my tenant's writes in the last hour, and how fast
fields @timestamp, region, route, status, ms
| filter route = "/items" and status = 201
| stats count() as writes, pct(ms, 99) as p99 by region
```

**Traces.** X-Ray is enabled on API Gateway and Lambda in both Regions; a trace shows the DynamoDB
call to the local replica. Cross-Region requests never happen by design, so a trace that shows a
call to another Region is a bug.

## Deployment

Prerequisites:

* AWS CLI v2 and Python 3 (the scripts merge parameter files with a small Python snippet).
* Permissions to create the resources in both Regions (admin in a sandbox account is simplest).
* Optional, for the custom domain and DNS records: a public Route 53 hosted zone, and an ACM
  certificate for the API hostname **in each Region** (regional API endpoints need a regional
  certificate; DNS validation on the same zone works for both).
* Optional, for `ConsistencyMode=STRONG`: a third Region as witness (default `us-east-2`).

Stack order and what each layer creates (stack names are
`<project>-<env>-multi-region-active-active-<layer>`, the same name in both Regions):

| Layer | Regions | Creates | Typical time |
|---|---|---|---|
| `00-global-table.yaml` | primary only | DynamoDB global table with a replica in both Regions, streams, PITR, TTL | 3-5 min |
| `10-regional-stack.yaml` | primary, then secondary | KMS key, SNS topic, Parameter Store (role, mode, table name), replicated secret (primary), log groups, function + alias, REST API + stage, WAF, optional custom domain | 3-4 min each |
| `20-routing.yaml` | primary only | 3 health checks, health alarms (us-east-1), latency or failover records (with a domain), optional CloudFront, optional Global Accelerator | 2 min (10-15 with CloudFront) |
| `30-observability.yaml` | both | 7 alarms + composite per Region, global dashboard in each Region | 1 min each |

The generic `scripts/deploy-pattern.sh` deploys into one Region, so this pattern ships its own
script that runs the order above and passes outputs between Regions:

```bash
# dev in us-east-1 + us-west-2 with defaults (CloudFront entry point enabled by parameters/dev)
patterns/15-multi-region-active-active/deploy.sh dev

# other Regions
PRIMARY_REGION=eu-west-1 SECONDARY_REGION=eu-central-1 patterns/15-multi-region-active-active/deploy.sh dev

# prod with a custom domain: edit parameters/prod/*.json first (hosted zone id, api.example.com,
# one certificate ARN per Region in 10-regional-stack.<region>.json, optional CMK ARNs)
patterns/15-multi-region-active-active/deploy.sh prod

# redeploy a single layer everywhere it belongs, or override a parameter
ONLY=10-regional-stack patterns/15-multi-region-active-active/deploy.sh dev CodeRevision=2
patterns/15-multi-region-active-active/deploy.sh dev RoutingPolicy=failover
```

Notes:

* Use a `PROJECT_NAME` that no other pattern uses in the same account and Regions: export names
  (`<project>-<env>-ApiId`, `-KmsKeyArn`, `-AlarmTopicArn`, ...) would collide.
* `CodeRevision` must be bumped in both Regions together; the script does that for you. Deploying
  a new revision to one Region only is a legitimate canary step, but do it on purpose (`ONLY=` and
  a temporary parameter file), and watch that Region's composite alarm.
* The `AWS::ApiGateway::Account` resource (CloudWatch role for API Gateway logs) is a singleton per
  account and Region. If another stack already manages it, remove that resource from layer 10.
* Route 53 health check metrics and their alarms live in us-east-1. With a different primary Region
  the health checks still work; the three health alarms are simply not created.
* `ConsistencyMode` is a create-time decision for the table; switching later means a new table.

## Validation

Functional (replace the Regions if you changed them):

```bash
P=us-east-1; S=us-west-2; STACK=app-patterns-dev-multi-region-active-active-10-regional-stack
URL_P=$(aws cloudformation describe-stacks --region $P --stack-name $STACK --query "Stacks[0].Outputs[?OutputKey=='ApiUrl'].OutputValue" --output text)
URL_S=$(aws cloudformation describe-stacks --region $S --stack-name $STACK --query "Stacks[0].Outputs[?OutputKey=='ApiUrl'].OutputValue" --output text)

curl -s "$URL_P/health"; echo                       # {"status": "ok", "region": "us-east-1"}
curl -s "$URL_S/health"; echo                       # {"status": "ok", "region": "us-west-2"}

# Write in the primary, read in the secondary a second later: replication in action
curl -s -X POST "$URL_P/items" -H 'Idempotency-Key: demo-1' -H 'X-Tenant-Id: acme' -d '{"name":"first"}'; echo
sleep 2
curl -s "$URL_S/items/demo-1" -H 'X-Tenant-Id: acme'; echo   # same item, "writtenIn": "us-east-1"

# Idempotency: the same key again (against the OTHER Region) returns 200 with the original item, not a duplicate
curl -s -w ' %{http_code}\n' -X POST "$URL_S/items" -H 'Idempotency-Key: demo-1' -H 'X-Tenant-Id: acme' -d '{"name":"retry"}'

# Optimistic locking: update with the version you read (1), then repeat with the stale version -> 409
curl -s -X PUT "$URL_S/items/demo-1" -H 'X-Tenant-Id: acme' -d '{"name":"second","version":1}'; echo
curl -s -w ' %{http_code}\n' -X PUT "$URL_P/items/demo-1" -H 'X-Tenant-Id: acme' -d '{"name":"stale","version":1}'

# Which Region answered? (with a custom domain, run this from two locations and compare)
curl -s -D - -o /dev/null "$URL_P/items" -H 'X-Tenant-Id: acme' | grep -i x-served-region
```

Resilience (game day; do this in dev first, then in prod during business hours, on purpose):

```bash
# 1. Drain the primary Region: /health returns 503 within 30 s (parameter cache), Route 53 marks the
#    Region unhealthy after 3 failed checks, and the "region-unhealthy-us-east-1" alarm fires.
aws ssm put-parameter --region $P --name /app-patterns/dev/region/mode --value draining --overwrite
watch -n 10 "curl -s -o /dev/null -w '%{http_code}\n' $URL_P/health"          # 200 -> 503

# 2. Watch DNS move (custom domain only): answers switch to the secondary alias within ~1-2 min.
watch -n 15 "dig +short api.example.com; curl -s https://api.example.com/health"

# 3. Keep writing during the drain: writes land in the secondary, nothing is lost.
curl -s -X POST "https://api.example.com/items" -H 'Idempotency-Key: during-drain' -H 'X-Tenant-Id: acme' -d '{"name":"failover write"}'

# 4. Recover: flip the switch back. The health check passes again and latency routing resumes.
aws ssm put-parameter --region $P --name /app-patterns/dev/region/mode --value active --overwrite

# 5. Harder variant: break the Region for real by removing the function's table permission (dev only).
#    /health fails because the GetItem fails; the same failover happens without a switch.
#    Redeploy layer 10 to repair: ONLY=10-regional-stack patterns/15-multi-region-active-active/deploy.sh dev

# 6. Replication lag: write 1,000 items into one Region and watch ReplicationLatency on the dashboard.
for i in $(seq 1 1000); do curl -s -o /dev/null -X POST "$URL_S/items" -H "Idempotency-Key: bulk-$i" -H 'X-Tenant-Id: load' -d '{"name":"x"}' & done; wait
```

Expected observations: the composite alarm of the drained Region does **not** fire (draining is
not an error, the function still answers), the Route 53 alarm for that Region does; writes made
during the drain are visible in the primary a second after it comes back; the item written in test
3 shows `"writtenIn": "us-west-2"`.

## Cleanup

```bash
patterns/15-multi-region-active-active/destroy.sh dev
```

In prod, the global table has deletion protection on both replicas and `DeletionPolicy: Retain`;
disable protection in both Regions (`aws dynamodb update-table --no-deletion-protection-enabled`)
and delete it by hand when you are sure. The KMS keys wait out their pending-deletion window. If
the primary regional stack refuses to delete the replicated secret, remove the replica first
(`aws secretsmanager remove-regions-from-replication`).

## Variations and related patterns

* **Active-passive on the same infrastructure:** `RoutingPolicy=failover` sends everything to the
  primary until its health check fails. Simpler reasoning (one writer Region at a time), same data
  layer, but the secondary is idle. That is [warm standby](../14-dr-warm-standby/) built from
  active-active parts.
* **Home-Region affinity and geolocation routing:** replace latency records with geolocation
  records so each tenant's users always land in the tenant's home Region; writes for a tenant then
  never conflict. With separate tables per Region instead of a global table you get data
  residency, at the price of no failover for data.
* **Strong consistency:** `ConsistencyMode=STRONG` with a witness Region. Write latency rises by a
  cross-Region round trip; stale reads disappear. Use it for balances, inventory and anything a
  user reads back right after writing from another Region.
* **Containers and Global Accelerator:** replace API Gateway + Lambda with an ALB + ECS service
  per Region ([microservices on ECS Fargate](../03-microservices-ecs-fargate/)) and pass the ALB
  ARNs to layer 20 (`PrimaryAlbArn`/`SecondaryAlbArn`): Global Accelerator gives two static anycast
  IPs, TCP-level failover in seconds and traffic dials per Region.
* **More Regions:** add a replica to the global table, deploy layer 10 and 30 there, and add a
  health check and record in layer 20; the templates are Region-agnostic.
* **Cell-based inside each Region:** partition each Region into cells to bound the blast radius of
  a bad tenant or a bad deployment; see [cell-based architecture](../16-cell-based-architecture/).
* **Test it for real:** AWS Fault Injection Service experiments against one Region, with the
  health-check alarms as stop conditions; see [resilience testing](../17-resilience-testing/).
* **Databases that can and cannot do this:** DynamoDB global tables, MemoryDB Multi-Region and
  Amazon Keyspaces are multi-active; Aurora Global Database is single-writer with write forwarding;
  ElastiCache Global Datastore is active-passive. See the
  [database decision guide](../../docs/decision-guides/databases.md).

## Real-world examples

* **Payments / fintech:** authorisation APIs that must answer in under 100 ms on two continents;
  idempotency keys on every payment request are not optional here, and balances use `STRONG` mode or
  a home-Region ledger.
* **Gaming:** player profiles and inventories in global tables, matchmaking per Region; a Region
  failing during a launch weekend is a latency blip, not a headline.
* **Retail / e-commerce:** carts and sessions in global tables with latency routing; orders committed
  to a single-writer system in the home Region (Aurora) with the cart as the active-active edge.
* **Media and streaming:** playback entitlements and watch history read from the closest Region;
  writes are naturally per user, so conflicts do not occur.
* **SaaS platforms:** tenant-pinned home Regions (geolocation routing) for residency plus global
  tables for shared metadata; see [multi-tenant SaaS](../25-multi-tenant-saas/).
* **Healthcare:** patient-facing apps where a Region outage during a clinic day is unacceptable,
  combined with strict PITR and audit requirements.

## References

* [Amazon DynamoDB global tables: how it works](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/globaltables_HowItWorks.html)
* [DynamoDB multi-Region strong consistency](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/multi-region-strong-consistency-gt.html)
* [AWS::DynamoDB::GlobalTable resource](https://docs.aws.amazon.com/AWSCloudFormation/latest/UserGuide/aws-resource-dynamodb-globaltable.html)
* [Route 53 health checks: types and how they work](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/health-checks-types.html)
* [Route 53 routing policies (latency, failover, geolocation, weighted)](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/routing-policy.html)
* [Configuring DNS failover with Route 53](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/dns-failover-configuring.html)
* [API Gateway regional custom domain names](https://docs.aws.amazon.com/apigateway/latest/developerguide/apigateway-regional-api-custom-domain-create.html)
* [Secrets Manager: replicate secrets to other Regions](https://docs.aws.amazon.com/secretsmanager/latest/userguide/replicate-secrets.html)
* [KMS multi-Region keys](https://docs.aws.amazon.com/kms/latest/developerguide/multi-region-keys-overview.html)
* [CloudFront origin groups and origin failover](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/high_availability_origin_failover.html)
* [AWS Global Accelerator: how it works](https://docs.aws.amazon.com/global-accelerator/latest/dg/introduction-how-it-works.html)
* [Cross-Region dashboards in CloudWatch](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/cloudwatch_xaxr_dashboard.html)
* [Amazon Builders' Library: Static stability using Availability Zones](https://aws.amazon.com/builders-library/static-stability-using-availability-zones/)
* [AWS Well-Architected: Disaster Recovery of Workloads on AWS](https://docs.aws.amazon.com/whitepapers/latest/disaster-recovery-workloads-on-aws/disaster-recovery-workloads-on-aws.html)
* [Aurora Global Database write forwarding](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/aurora-global-database-write-forwarding.html)
