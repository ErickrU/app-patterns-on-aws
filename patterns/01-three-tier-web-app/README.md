# 01. Three-tier web application

`Pillars: Reliability · Security · Performance` · `Complexity: medium` · `Cost tier: $$ (dev ≈ USD 120/month, prod ≈ USD 1,100/month)`

The classic architecture that most other patterns start from: a presentation tier (CloudFront + ALB),
an application tier (stateless EC2 instances in an Auto Scaling group) and a data tier (RDS for
MySQL + ElastiCache). Each tier scales, fails and is secured independently.

## TL;DR

* Users hit CloudFront, which serves static assets from a private S3 bucket and forwards dynamic
  requests to an Application Load Balancer protected by AWS WAF.
* The ALB spreads traffic over Graviton EC2 instances in private subnets across two AZs (three in
  prod). Instances are stateless: sessions and hot data live in ElastiCache, durable data in RDS.
* RDS for MySQL runs Multi-AZ with a synchronous standby and a read replica in prod. Passwords are
  generated and rotated by Secrets Manager; nothing is ever typed into a template.
* Every tier has its own security group and only accepts traffic from the tier in front of it. The
  data subnets have no route to the internet at all.
* One composite CloudWatch alarm tells on-call whether users are affected; fourteen underlying alarms
  and a dashboard tell them why. A Synthetics canary probes the site from outside AWS.
* Six CloudFormation layers (`00-network` to `50-observability`), deployable with one command, with
  `Environment=prod` switching on Multi-AZ, per-AZ NAT gateways, deletion protection, WAF blocking
  mode and longer retention.

## Problem and context

A team runs a customer-facing web application: an online shop, an internet banking portal, a
self-service customer site, an internal HR tool exposed to the internet. The application has a UI, a
layer of business logic and a relational database. The team needs the site to stay up when a server
or a whole data centre fails, to absorb seasonal peaks (Black Friday, payroll days, a marketing
campaign) without paying for peak capacity all year, and to pass a security review.

The two-tier setup most teams inherit (two web servers behind a load balancer talking to one database
server) fails all three goals: the database is a single point of failure, the servers hold session
state so they cannot be replaced freely, and the database is exposed to the same network as the web
servers. This pattern is the answer to "our two-tier site is getting slower every month and we are
afraid to touch it".

## When to use it / when not to use it

Use it when:

* The application is a conventional request/response web app or API with a relational data model.
* You need control over the runtime (specific OS packages, agents, long-lived connections,
  languages or frameworks that are awkward in Lambda).
* Traffic is steady enough that running at least two instances 24/7 is cheaper than paying per
  request. As a rule of thumb, above a few million requests per day EC2 wins on cost.
* You are migrating an existing application with minimal code changes (lift and shift, then
  modernise tier by tier).

Do not use it when:

* Traffic is spiky or near zero most of the day: the [serverless web app](../02-serverless-web-app/)
  is cheaper and has nothing to patch.
* The application is already split into independently deployable services: go to
  [microservices on ECS Fargate](../03-microservices-ecs-fargate/).
* The content is static or can be pre-rendered: [static website with CDN](../04-static-website-cdn/)
  removes the compute tier completely.
* You need multi-Region active-active from day one: start with
  [multi-Region active-active](../15-multi-region-active-active/), whose data tier choices differ.

## Architecture

```mermaid
flowchart TB
    User([Users]) -->|HTTPS| R53[Route 53<br/>DNS alias]
    R53 --> CF[CloudFront<br/>edge cache + TLS]
    CF -->|/assets/*| S3[(S3 assets bucket<br/>private, OAC)]
    CF -->|dynamic + X-Origin-Verify header| WAF[AWS WAF<br/>managed rules + rate limit]
    WAF --> ALB

    subgraph VPC["VPC 10.0.0.0/16"]
        subgraph Public["Public subnets (2-3 AZs)"]
            ALB[Application Load Balancer<br/>TLS termination, health checks]
            NAT[NAT gateways<br/>1 in dev, 1 per AZ in prod]
        end
        subgraph App["Private app subnets"]
            ASG[Auto Scaling group<br/>Graviton EC2, AL2023<br/>min 2 / max 4 dev - min 3 / max 12 prod]
        end
        subgraph Data["Isolated data subnets (no internet route)"]
            RDS[(RDS for MySQL<br/>Multi-AZ primary + standby<br/>read replica in prod)]
            CACHE[(ElastiCache Valkey<br/>primary + replica in prod)]
        end
    end

    ALB -->|HTTP :80 app port| ASG
    ASG -->|3306 TLS| RDS
    ASG -->|6379 TLS| CACHE
    ASG -.->|patches, AWS APIs| NAT
    ASG -.->|S3 gateway endpoint| S3

    SM[Secrets Manager<br/>DB credentials, origin header] -.-> ASG
    SM -.-> RDS
    KMS[KMS customer-managed key] -.-> RDS
    KMS -.-> CACHE
    KMS -.-> S3
    CW[CloudWatch<br/>alarms, dashboard, logs, canary] -.-> SNS[SNS alarm topic]
```

Text version of the request path:

```
Internet
  │
  ▼
Route 53 ──► CloudFront ──► (/assets/*) S3 bucket (private, Origin Access Control)
                 │
                 ▼ X-Origin-Verify: <secret>
              AWS WAF ──► ALB (public subnets, 2-3 AZs)
                            │ health check /health every 15s
                            ▼
                    Auto Scaling group (private app subnets)
                     EC2 ── EC2 ── EC2      stateless, IMDSv2, SSM only
                       │        │
                       ▼        ▼
                RDS MySQL     ElastiCache Valkey   (isolated data subnets)
              primary+standby  primary+replica
                 read replica
```

## Components

| Service | Role in this pattern | Why this service | Alternatives |
|---|---|---|---|
| Amazon Route 53 | Public DNS; alias record to the CloudFront distribution (A + AAAA). | Alias records are free, health-aware and work at the zone apex. Same service later does latency/failover routing for multi-Region. | Any DNS provider with CNAME (loses apex support and health checks). |
| Amazon CloudFront | Edge termination of TLS, caching of `/assets/*`, HTTP/2 and HTTP/3, compression, security response headers, first line of DDoS absorption. | Moves static bytes and TLS handshakes to 600+ edge locations; cuts origin load and latency; integrates with WAF and Shield. | Serve directly from the ALB (higher latency, more origin load, no edge caching). |
| AWS WAF | Managed rule groups (IP reputation, common/OWASP, known bad inputs, SQLi) plus a per-IP rate limit. Count mode in dev, block mode in prod. | Blocks the boring 90% of attacks before they reach your code; rate limit stops credential stuffing and scrapers. | Third-party WAF appliances; application-level filtering only. |
| Application Load Balancer | Layer-7 load balancing, health checks, connection draining, TLS 1.2/1.3 policy, access logs, listener rule that only forwards requests carrying the CloudFront secret header. | Path/host routing, native WAF integration, target health drives Auto Scaling replacement. | NLB (layer 4, when you need static IPs or non-HTTP protocols). |
| Amazon EC2 + Auto Scaling | Application tier: Amazon Linux 2023 on Graviton, launched from a launch template, spread over AZs, scaled by CPU and requests-per-target, rolled out with signals. | Full control of the runtime; horizontal scaling is automatic; unhealthy instances are replaced without a human. | ECS/EKS (containers), Elastic Beanstalk (managed EC2), Lambda (serverless). |
| AWS Systems Manager | Session Manager for shell access (no SSH, no bastion, no port 22), Parameter Store for the latest AMI id. | Access is IAM-controlled and logged; no key pairs to leak. | Bastion host + SSH (more to secure and patch). |
| Amazon RDS for MySQL | System of record. Multi-AZ synchronous standby, storage autoscaling, automated backups (35 days in prod), Performance Insights, slow query log, TLS enforced. Read replica in prod. | Managed patching, backups, failover in 60-120 s. Same MySQL the application already speaks. | Aurora MySQL (higher throughput, 15 replicas, Global Database), DynamoDB (if the access pattern is key/value). |
| Amazon ElastiCache (Valkey) | Session store and cache-aside for hot queries and rendered fragments. Encrypted in transit and at rest; automatic failover in prod. | Removes session state from instances (so they can be replaced) and removes most reads from the database. Valkey is Redis-compatible and ~20% cheaper. | Memcached (no replication/persistence), DAX (DynamoDB only), MemoryDB (durable primary store). |
| Amazon S3 | Static assets (CSS, JS, images) served via CloudFront; ALB access logs. Private, versioned, encrypted, lifecycle to Intelligent-Tiering. | 11 nines durability, pennies per GB, no servers to serve files. | Serve assets from the instances (wastes compute), EFS (when instances must write shared files). |
| AWS Secrets Manager | RDS-managed admin password (auto-rotated), the `X-Origin-Verify` header value. | Secrets never appear in templates, parameters or logs; rotation is built in. | Parameter Store SecureString (no native rotation). |
| AWS KMS | One customer-managed key for RDS, ElastiCache, S3 assets, EBS, SNS and log groups. | Audit trail of every decrypt in CloudTrail, key rotation, ability to revoke. | AWS-managed keys (no policy control, no cross-account use). |
| Amazon CloudWatch | Metrics, 14 alarms + 1 composite, dashboard, log groups (nginx, user-data, WAF, flow logs), Synthetics canary. | Native metrics for every service in the pattern; composite alarms cut paging noise. | Third-party observability platforms (usually fed by CloudWatch anyway). |
| Amazon SNS | Alarm fan-out (e-mail in the example; chat/pager integrations in real life). | Decouples alarms from the notification channel. | EventBridge to an incident tool. |
| Amazon VPC | Three subnet tiers per AZ, NAT gateways, S3 gateway endpoint, data-tier NACL, flow logs. | Network isolation is the foundation every other control sits on. | - |

## Request and data flow

1. The browser resolves `shop.example.com` through Route 53 to the nearest CloudFront edge.
2. CloudFront terminates TLS. Requests for `/assets/*` are served from the edge cache; on a miss
   CloudFront signs a request (SigV4, Origin Access Control) to the private S3 bucket and caches the
   object for 24 hours (managed `CachingOptimized` policy).
3. Every other request is forwarded to the ALB with caching disabled, all headers, cookies and query
   strings intact, plus a secret `X-Origin-Verify` header read from Secrets Manager at deploy time.
4. AWS WAF evaluates the request against the rate-based rule and four managed rule groups. In prod a
   match is blocked; in dev it is only counted so you can tune before blocking.
5. The ALB listener rule checks the `X-Origin-Verify` header (when `RestrictToCloudFront=true`).
   Requests without it get a 403, so nobody can bypass CloudFront and WAF by hitting the ALB DNS name.
6. The ALB forwards to the healthy target with the fewest outstanding requests, in any AZ. Health is
   `/health` every 15 s; three failures remove the instance and Auto Scaling replaces it.
7. The instance reads its configuration from `/etc/app.env` (written at boot from stack exports),
   checks ElastiCache for the session and cached data, and only on a miss queries RDS over TLS
   using credentials fetched from Secrets Manager with its instance role.
8. Writes go to the RDS primary; the Multi-AZ standby acknowledges synchronously before the commit
   returns. Reports and heavy reads (prod) go to the read replica endpoint.
9. Access logs land in S3 (ALB) and CloudWatch Logs (CloudFront, nginx, WAF, VPC flow logs). Metrics
   feed the alarms and dashboard; the canary repeats step 1-6 every few minutes from outside.

## Well-Architected review

### Operational Excellence

* **OPS 4/OPS 8 (observability):** layer 50 ships alarms for every tier, a composite alarm for
  paging, a dashboard ordered like a request, and structured logs with retention. Alarms carry
  descriptions that say what to look at first.
* **OPS 5 (flow into production):** the whole environment is six templates deployed by one script;
  dev and prod differ by a parameter, not by hand-made changes. Templates pass `cfn-lint` in CI.
* **OPS 6 (deployment risk):** rolling updates replace one instance at a time, wait for
  `cfn-signal` from the new instance and keep `MinInstancesInService` serving. A failed signal rolls
  the stack back automatically.
* **OPS 7 (readiness):** the Validation section doubles as a game-day script (kill an instance, fail
  the database over, block the ALB) so the team has seen the recovery before customers do.

### Security

* **SEC 2/SEC 3 (identities and permissions):** instances use an IAM role scoped to one secret, one
  KMS key (via Secrets Manager only) and one bucket. Humans use SSM Session Manager, which is
  IAM-authorised and logged; there is no SSH port anywhere.
* **SEC 4 (detection):** VPC flow logs, WAF logs, ALB access logs, CloudFront logs and CloudTrail
  (assumed at account level) give a full picture of who talked to what.
* **SEC 5 (network protection):** three subnet tiers, security groups that reference each other
  instead of CIDRs, a NACL on the data tier, no internet route from data subnets, WAF at the edge
  and at the ALB, and the origin-verify header so the ALB is not a bypass.
* **SEC 6 (compute protection):** IMDSv2 required (kills the classic SSRF credential theft), EBS
  encrypted, latest AL2023 AMI resolved at every deploy, no inbound management ports.
* **SEC 8 (data at rest):** RDS, ElastiCache, EBS, S3, SNS and log groups all use the pattern's CMK
  with rotation enabled.
* **SEC 9 (data in transit):** TLS 1.2+ at CloudFront and the ALB (`ELBSecurityPolicy-TLS13-1-2-2021-06`),
  `require_secure_transport=1` on MySQL, `TransitEncryptionEnabled` on the cache, S3 bucket policies
  deny non-TLS.
* **SEC 10 (incident response):** the WAF blocked-requests alarm and WAF logs with redacted
  `authorization`/`cookie` headers support the "3 a.m. DDoS" playbook in
  [docs/playbooks](../../docs/playbooks/).

### Reliability

* **REL 2 (network topology):** every tier spans at least two AZs; prod adds a third AZ and a NAT
  gateway per AZ so egress does not depend on another AZ.
* **REL 6 (monitoring):** health checks at three levels (ALB target health, Auto Scaling ELB
  health, external canary) plus resource alarms.
* **REL 7 (adapt to demand):** target tracking on CPU (60%) and requests per target (1000). Two
  policies because CPU lags for I/O-bound workloads.
* **REL 8 (change):** rolling updates with signals, `PauseTime`, suspended scaling processes during
  the roll, automatic rollback.
* **REL 9 (backups):** automated RDS backups with point-in-time recovery (7 days dev, 35 prod),
  final snapshot on deletion in prod, cache snapshots, versioned S3 buckets.
* **REL 10 (fault isolation):** AZ is the isolation boundary. Losing an AZ costs at most a third of
  capacity in prod; RDS fails over to the standby, ElastiCache promotes the replica, the ALB stops
  routing to the dead AZ.
* **REL 11 (withstand component failure):** stateless instances are disposable; the ALB and Auto
  Scaling replace them. Multi-AZ RDS and cache handle node loss. Connection draining protects
  in-flight requests.
* **REL 13 (DR):** this pattern is single-Region. RPO is seconds (synchronous standby) and RTO
  1-2 minutes for AZ failure. For Regional failure, extend with
  [pilot light](../13-dr-pilot-light/) or [warm standby](../14-dr-warm-standby/).

### Performance Efficiency

* **PERF 1/PERF 2 (selection):** Graviton (t4g/m7g) for ~40% better price-performance; burstable
  in dev, general purpose in prod; instance type is a parameter so you can right-size from
  Compute Optimizer recommendations.
* **PERF 3 (data):** cache-aside with ElastiCache keeps the database for what only it can do;
  gp3 storage gives a 3,000 IOPS baseline independent of size; a read replica takes reporting
  traffic away from the primary in prod.
* **PERF 4 (networking):** CloudFront moves static bytes to the edge and keeps persistent
  connections to the origin; the S3 gateway endpoint keeps bucket traffic off the NAT; the ALB
  uses least-outstanding-requests to avoid slow-instance pile-ups.
* **PERF 5 (process):** the dashboard shows p50/p99 latency next to DB latency and cache hit ratio,
  so a regression can be attributed to a tier in one look.

### Cost Optimization

* **COST 5/COST 6 (service and size selection):** the same template deploys a USD ~120/month dev
  environment (single NAT, single-AZ RDS, one cache node, burstable instances) and a production
  shape, so cost trade-offs are explicit in the conditions, not tribal knowledge.
* **COST 7 (pricing models):** the steady-state instances (MinSize) are ideal for Compute Savings
  Plans; the scaled-out part stays on-demand. See [cost optimization](../22-cost-optimization/) for
  Spot in the fleet.
* **COST 8 (data transfer):** CloudFront-to-origin transfer is free, the S3 gateway endpoint avoids
  NAT processing charges, and `PriceClass_100` limits edge locations in dev.
* **COST 9 (supply and demand):** Auto Scaling means paying for peak only during the peak; storage
  autoscaling means not pre-buying disk.
* **COST 3 (monitoring):** all resources are tagged `Project`, `Environment`, `Pattern`, so Cost
  Explorer can split the bill by tier and environment.

### Sustainability

* **SUS 2 (align to demand):** Auto Scaling with target tracking, single NAT in non-prod, one cache
  node in non-prod.
* **SUS 4 (data management):** S3 lifecycle to Intelligent-Tiering, log retention limits, noncurrent
  version expiry.
* **SUS 5 (hardware):** Graviton instances and Graviton database/cache node classes consume
  roughly 60% less energy for the same work than comparable x86 instances (AWS figures).

## Failure modes and resilience

| Failure | Blast radius | Detection | Mitigation (built in) |
|---|---|---|---|
| One EC2 instance crashes or hangs | 1/N of capacity for < 1 min | ALB health check fails 3x (45 s), `UnHealthyHostCount` alarm | ALB stops routing; Auto Scaling terminates and launches a replacement; no session loss (sessions in cache) |
| Bad deployment (new AMI/user data broken) | None if caught by signal | `cfn-signal` never arrives; stack update fails | Rolling update stops after the first instance and rolls back; `MinInstancesInService` kept serving |
| Whole AZ unavailable | 1/2 (dev) or 1/3 (prod) of capacity, seconds of DB failover | Unhealthy hosts, RDS failover event, 5xx alarm briefly | ALB routes to surviving AZs; Auto Scaling launches in healthy AZs; RDS promotes standby (60-120 s); Valkey promotes replica (< 30 s); per-AZ NAT means egress survives |
| RDS primary instance failure | Writes fail for 60-120 s | `HTTPCode_Target_5XX`, RDS event | Multi-AZ automatic failover; DNS endpoint unchanged; app reconnects |
| Database storage full | Writes fail | `FreeStorageSpace` alarm at 5 GiB | Storage autoscaling up to `MaxAllocatedStorage` |
| Connection storm / leak | New connections rejected | `DatabaseConnections` alarm at 80% of `max_connections` | Fix pool size; add RDS Proxy (see [caching strategies](../24-caching-strategies/)) |
| Cache node failure | Cache misses spike, DB load rises | Evictions/CPU alarms, `CacheMisses` on dashboard | prod: automatic failover to replica; dev: cache rebuilt from DB (degraded, not down) |
| Cache too small | Hit ratio drops | `Evictions > 0` alarm | Scale node type or add shards |
| Traffic spike (campaign) | Latency rises | p99 latency alarm, `RequestCountPerTarget` | Target tracking adds instances up to `MaxSize`; CloudFront absorbs static traffic; WAF rate limit caps abusive clients |
| DDoS / scraping | Origin overload | WAF `BlockedRequests` alarm, CloudFront metrics | Shield Standard at the edge, WAF rate limit and managed rules, only CloudFront can reach the ALB |
| NAT gateway failure (dev) | Instances lose outbound internet (patches, AWS APIs) | SSM agent goes offline, user-data failures | Single NAT is a documented dev trade-off; prod has one per AZ |
| Regional outage | Full outage | Canary fails, everything alarms | Not covered here: see DR patterns 12-15 |

Recovery objectives for this pattern as shipped: **RPO ≈ 0** for AZ failure (synchronous standby),
**RPO ≤ 5 minutes** for logical corruption (point-in-time recovery from transaction logs), **RTO ≈ 2
minutes** for AZ or instance failure, **RTO ≈ 30-60 minutes** for a restore from snapshot.

## Scaling and performance

* **Application tier.** Two target-tracking policies. CPU at 60% leaves headroom for the 3-5
  minutes a new instance needs to boot and warm up; requests-per-target at 1,000/min reacts to
  I/O-bound load that barely moves CPU. `MaxSize` is the safety net; raise it together with your
  EC2 vCPU quota (REL 1). Add scheduled actions for known peaks (payroll days, 9 a.m. login storm).
* **Database.** Vertical scaling (change `DbInstanceClassProd`, ~minutes of downtime, or none with
  Multi-AZ because the standby is modified first). Horizontal read scaling with up to 15 replicas.
  Storage autoscaling. If writes are the bottleneck, the next steps are Aurora (6-way storage
  replication, faster failover) or sharding by tenant.
* **Cache.** Start with cache-aside for sessions and the top 20 queries. Watch `CacheHitRate`; below
  80% either TTLs are too short or the key space is too wide. Scale node type first, then add shards
  (cluster mode) when a single primary's CPU is the limit.
* **Edge.** Long TTLs on versioned asset filenames (`app.3f2a1.js`), short TTLs or none on HTML.
  Enable Origin Shield when many edge locations request the same objects from a single origin.
* **Load testing.** Run a production-sized load test in a fresh `staging` stack (same templates)
  before a campaign; the pattern is cheap to create and destroy.

## Security controls

| Layer | Control |
|---|---|
| Edge | CloudFront TLS 1.2+, HTTP/3, managed security headers (HSTS, X-Frame-Options, X-Content-Type-Options, Referrer-Policy); CloudFront-scope WAF with rate limit and IP reputation (us-east-1); Shield Standard |
| Load balancer | Regional WAF (rate limit, IP reputation, common rule set, known bad inputs, SQLi); TLS 1.3 policy; drop invalid headers; access logs; `X-Origin-Verify` listener rule; deletion protection in prod |
| Network | Public/app/data subnet tiers; security groups chained ALB→app→data/cache; data NACL allows only VPC CIDR; no internet route in data subnets; flow logs |
| Compute | IMDSv2 required, hop limit 1; encrypted gp3 root volume; latest AL2023 AMI; SSM Session Manager instead of SSH; least-privilege instance role; CloudWatch agent for audit of nginx logs |
| Data | RDS: encrypted (CMK), `require_secure_transport`, not publicly accessible, Secrets Manager managed password, deletion protection in prod, 35-day backups; ElastiCache: at-rest and in-transit encryption; S3: block public access, bucket owner enforced, versioning, TLS-only policy, OAC-only read |
| Secrets | Admin password and origin header generated by Secrets Manager, encrypted with the CMK, read at runtime by role |
| Keys | One CMK, rotation on, key policy scoped to CloudWatch Logs, SNS, CloudFront OAC and the account |
| Audit | VPC flow logs (30/365 days), WAF logs with redacted auth headers, ALB access logs, CloudFront standard logs v2, nginx access logs |

Hardening steps not included in the templates (deliberately, to keep them deployable in a fresh
account): AWS Shield Advanced, GuardDuty/Security Hub/Config (see
[security baseline](../20-security-baseline/)), Amazon Inspector on the instances, RDS IAM
authentication instead of passwords, a dedicated application database user instead of the admin
user (create it in a migration step), and AWS Network Firewall for egress filtering (see
[hub-and-spoke networking](../18-hub-and-spoke-networking/)).

## Cost model

Indicative monthly cost in `us-east-1`, on-demand pricing, excluding data transfer out and free-tier
credits. Use the [AWS Pricing Calculator](https://calculator.aws/) for your numbers.

| Component | dev (as shipped) | prod (as shipped) | Notes |
|---|---|---|---|
| EC2 application tier | 2 x t4g.small ≈ 25 | 3 x m7g.large ≈ 180 (baseline, before scale-out) | Savings Plans cut the baseline ~30-40% |
| NAT gateways | 1 x ≈ 33 + data | 3 x ≈ 100 + data | Largest avoidable cost in dev; S3 endpoint reduces GB processed |
| ALB | ≈ 20 + LCUs | ≈ 25 + LCUs | LCUs scale with new connections and bytes |
| RDS for MySQL | db.t4g.micro single-AZ ≈ 13 + 20 GB gp3 ≈ 3 | db.r7g.large Multi-AZ ≈ 400 + replica ≈ 200 + 100 GB storage ≈ 25 + backups | Multi-AZ doubles instance cost; that is the price of RPO 0 |
| ElastiCache | cache.t4g.micro ≈ 12 | 2 x cache.r7g.large ≈ 250 | Valkey nodes are ~20% cheaper than Redis OSS |
| CloudFront | ≈ 1-5 | ≈ 50-200 (traffic dependent) | First TB/month free; PriceClass_100 in dev |
| AWS WAF | ≈ 5 (ACL) + 4 x 1 (rules) + requests | ≈ 10-15 + requests | 0.60 per million requests |
| S3 (assets + logs) | ≈ 1 | ≈ 5-20 | Intelligent-Tiering after day 0 |
| CloudWatch (alarms, logs, dashboard, canary) | ≈ 10 | ≈ 40-80 | Canary at 1-minute rate ≈ 0.0012 x 43,200 runs ≈ 52 |
| KMS, Secrets Manager, SNS | ≈ 3 | ≈ 3 | |
| **Total** | **≈ USD 120** | **≈ USD 1,100-1,400** | |

Cost levers, from cheapest to hardest:

1. Destroy dev environments at night (the whole pattern is a `make destroy` away; RDS snapshot to
   keep data).
2. Compute Savings Plan for the `MinSize` instances and reserved instances for RDS/ElastiCache in
   prod (1-year, no upfront ≈ 30-40% off).
3. Spot instances for the scale-out portion via a mixed instances policy (see
   [cost optimization](../22-cost-optimization/)).
4. Right-size monthly with Compute Optimizer; Graviton was the first step.
5. Replace per-AZ NAT gateways with a centralised egress VPC when you have many VPCs (see
   [hub-and-spoke networking](../18-hub-and-spoke-networking/)).
6. Move the read replica to Aurora Serverless v2 if reporting is bursty.

## Observability

**Metrics that matter, by tier**

| Tier | Metric | Healthy looks like | Alarm in layer 50 |
|---|---|---|---|
| Canary | `CloudWatchSynthetics/SuccessPercent` | 100 | < 90% for 10 min |
| Edge/WAF | `AWS/WAFV2/BlockedRequests` | Low, flat | > 1,000 in 5 min |
| ALB | `HTTPCode_Target_5XX_Count`, `HTTPCode_ELB_5XX_Count` | ~0 | > 10/min for 3 of 5 min |
| ALB | `TargetResponseTime` p99 | < 500 ms | > 1.5 s (parameter) |
| ALB | `UnHealthyHostCount` | 0 | ≥ 1 for 3 min |
| App | `AWS/EC2/CPUUtilization` (ASG avg) | 40-60% | > 85% for 10 min |
| App | `mem_used_percent` (CloudWatch agent) | < 70% | > 85% for 10 min |
| RDS | `CPUUtilization`, `DatabaseConnections`, `FreeStorageSpace`, `FreeableMemory`, `Read/WriteLatency`, `ReplicaLag` | CPU < 60%, connections < 50% of max, latency < 10 ms | CPU > 80%/15 min; connections > 80% max; storage < 5 GiB; memory < 256 MiB; lag > 30 s |
| Cache | `CacheHits`/`CacheMisses`, `Evictions`, `EngineCPUUtilization`, `DatabaseMemoryUsagePercentage` | Hit ratio > 80%, 0 evictions | Evictions > 0; CPU > 80%; memory > 80% |

**Composite alarm.** `<project>-<env>-APPLICATION-UNHEALTHY` = any of {target 5xx, ALB 5xx, p99
latency, unhealthy hosts, canary}. Page on this one; the others are for diagnosis.

**Logs.** `/<project>/<env>/three-tier/app` (nginx access/error, user-data), `aws-waf-logs-<project>-<env>`,
`/<project>/<env>/vpc/flow-logs`, `/<project>/<env>/three-tier/cloudfront` (us-east-1), ALB access
logs in S3 (query with Athena), RDS `error` and `slowquery` logs exported to CloudWatch Logs.

Useful Logs Insights queries:

```
# Top client IPs hitting nginx in the last hour
fields @timestamp, @message
| parse @message /^(?<ip>[\d.]+) /
| stats count() as hits by ip | sort hits desc | limit 20

# WAF: which rule blocked what
fields @timestamp, httpRequest.clientIp, terminatingRuleId, httpRequest.uri
| filter action = "BLOCK"
| stats count() by terminatingRuleId, httpRequest.uri | sort count desc
```

**Traces.** Not included (nginx sample app). For a real application add the X-Ray daemon or the
OpenTelemetry collector to the launch template; see [observability stack](../21-observability-stack/).

## Deployment

Prerequisites:

* AWS CLI v2 configured with permissions to create the resources (admin in a sandbox account is
  simplest).
* A Region with at least three AZs if you deploy `prod` (us-east-1, us-west-2, eu-west-1 and most
  large Regions qualify).
* Optional for HTTPS on a custom domain: a Route 53 hosted zone, an ACM certificate in the
  deployment Region (for the ALB) and one in `us-east-1` (for CloudFront).

Stack order and what each layer creates:

| Layer | Stack suffix | Creates | Typical time |
|---|---|---|---|
| `00-network.yaml` | `-00-network` | VPC, subnets, NAT, routes, S3 endpoint, NACL, flow logs | 3-4 min |
| `10-security.yaml` | `-10-security` | KMS key, security groups, SNS topic, WAF ACL + logging, origin secret | 2 min |
| `20-data.yaml` | `-20-data` | RDS (+ replica in prod), ElastiCache, S3 buckets | 12-20 min |
| `30-compute.yaml` | `-30-compute` | IAM role, launch template, ALB, target group, listeners, WAF association, ASG, scaling policies | 6-8 min |
| `40-edge.yaml` | `-40-edge` | CloudFront distribution, OAC, bucket policy, optional DNS/WAF/logs | 5-10 min |
| `50-observability.yaml` | `-50-observability` | Alarms, composite alarm, canary, dashboard | 3 min |

Deploy dev with defaults:

```bash
export AWS_REGION=us-east-1
scripts/deploy-pattern.sh patterns/01-three-tier-web-app dev
# or: make deploy PATTERN=patterns/01-three-tier-web-app ENV=dev
```

Deploy prod with a custom domain (edit `parameters/prod/*.json` first, replacing the placeholder
certificate ARNs, hosted zone id and domain):

```bash
scripts/deploy-pattern.sh patterns/01-three-tier-web-app prod
```

Deploy or update a single layer:

```bash
ONLY=30-compute scripts/deploy-pattern.sh patterns/01-three-tier-web-app dev
```

Override any parameter on the command line:

```bash
scripts/deploy-pattern.sh patterns/01-three-tier-web-app dev RestrictToCloudFront=true
```

Notes:

* `RestrictToCloudFront=true` on layer 30 makes the ALB return 403 to direct requests. Deploy
  layer 40 before enabling it, or the site is unreachable until CloudFront exists.
* The RDS admin password lives in Secrets Manager under the ARN exported as
  `<project>-<env>-DbSecretArn`. Create an application user with limited grants as your first
  migration; the admin user is for administration.
* The ALB access-log bucket policy uses a per-Region mapping of ELB account ids; if your Region is
  not in the `ElbAccountId` mapping of `20-data.yaml`, add it from the
  [ALB access logs documentation](https://docs.aws.amazon.com/elasticloadbalancing/latest/application/enable-access-logging.html).

## Validation

Functional:

```bash
# CloudFront URL from the edge stack
URL=$(aws cloudformation describe-stacks --stack-name app-patterns-dev-three-tier-web-app-40-edge \
  --query "Stacks[0].Outputs[?OutputKey=='SiteUrl'].OutputValue" --output text)
curl -s "$URL" | grep -o 'instance <code>[^<]*' # run 4-5 times: instance id and AZ rotate
curl -s "${URL}health"                             # ok
curl -s "${URL}db-check.txt"                       # db: ok (TLS connection to RDS succeeded at boot)

# Direct ALB access is refused when RestrictToCloudFront=true
ALB=$(aws cloudformation describe-stacks --stack-name app-patterns-dev-three-tier-web-app-30-compute \
  --query "Stacks[0].Outputs[?OutputKey=='AlbDnsName'].OutputValue" --output text)
curl -s -o /dev/null -w '%{http_code}\n' "http://$ALB/"   # 403

# WAF: a request that looks like SQL injection is counted (dev) or blocked (prod)
curl -s -o /dev/null -w '%{http_code}\n' "$URL?id=1%27%20OR%201%3D1--"
```

Resilience (game day; do these in dev first):

```bash
# 1. Kill an instance: the ALB stops routing within ~45 s and Auto Scaling replaces it in ~3 min.
ASG=app-patterns-dev-app-asg
ID=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names $ASG \
  --query 'AutoScalingGroups[0].Instances[0].InstanceId' --output text)
aws ec2 terminate-instances --instance-ids $ID
watch -n 5 "curl -s -o /dev/null -w '%{http_code}\n' $URL"

# 2. Force an RDS failover (prod / Multi-AZ only): writes pause ~60-120 s, endpoint DNS flips.
aws rds reboot-db-instance --db-instance-identifier app-patterns-prod-mysql --force-failover

# 3. Load: 200 concurrent users for 5 minutes, watch the ASG grow and the p99 alarm stay OK.
#    (hey: https://github.com/rakyll/hey)
hey -z 5m -c 200 "$URL"
aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names $ASG \
  --query 'AutoScalingGroups[0].[DesiredCapacity,MinSize,MaxSize]'

# 4. Break the health check on one instance via SSM and watch it get replaced.
aws ssm send-command --instance-ids $ID --document-name AWS-RunShellScript \
  --parameters 'commands=["systemctl stop nginx"]'
```

Expected observations: the composite alarm goes to ALARM only in test 4 (unhealthy host) and returns
to OK once the replacement is in service; the dashboard shows the instance count dip and recover;
the canary never fails in tests 1-3 (it may see one failed run in test 4).

## Cleanup

```bash
# Empty buckets first if they contain objects (dev buckets are deleted with the stacks)
aws s3 rm s3://app-patterns-dev-assets-<account>-<region> --recursive
aws s3 rm s3://app-patterns-dev-alb-logs-<account>-<region> --recursive
aws s3 rm s3://app-patterns-dev-canary-<account>-<region> --recursive
scripts/destroy-pattern.sh patterns/01-three-tier-web-app dev
```

In prod the KMS key (30-day pending deletion), the final RDS snapshot and the retained buckets stay
behind by design; review and delete them manually when you are sure.

## Variations and related patterns

* **Aurora MySQL instead of RDS MySQL:** swap the `Database` resource for an `AWS::RDS::DBCluster`
  with two instances; you gain 15 low-lag replicas, faster failover (~30 s) and Global Database for
  DR. The application does not change.
* **Containers instead of EC2:** keep layers 00-20 and 40-50, replace 30 with the ECS Fargate
  service from [microservices on ECS Fargate](../03-microservices-ecs-fargate/).
* **Private application (intranet):** make the ALB `internal`, drop CloudFront/WAF, and reach it over
  [hybrid connectivity](../19-hybrid-connectivity/).
* **Blue/green deployments:** two target groups and a CodeDeploy deployment group, see
  [CI/CD pipeline](../23-ci-cd-pipeline/).
* **Multi-Region:** add a cross-Region read replica and a second copy of layers 00-50, then Route 53
  failover records; see [DR: warm standby](../14-dr-warm-standby/).
* **Add RDS Proxy** between the app and the database to survive connection storms and speed up
  failover; see [caching strategies](../24-caching-strategies/).

## Real-world examples

* **Retail / e-commerce:** storefront on the ALB tier, product images and JS via CloudFront + S3,
  catalogue and orders in MySQL, carts and sessions in Valkey. Scheduled scaling before a sale,
  target tracking during it.
* **Banking / financial services:** internet banking portal; prod shape with three AZs, WAF in block
  mode, 35-day backups for regulatory retention, read replica for statement generation so reporting
  never slows down transactions.
* **Telco:** self-service customer portal (bills, top-ups) with month-end peaks; requests-per-target
  scaling and ElastiCache absorb the billing-day login storm.
* **Healthcare:** patient portal; encryption everywhere, isolated data subnets, no SSH and full audit
  logs are the parts the compliance review asks about first.
* **SaaS (single-tenant per stack):** deploy the pattern once per large customer with a different
  `ProjectName`; see [multi-tenant SaaS](../25-multi-tenant-saas/) for the pooled version.

## References

* [AWS Well-Architected Framework](https://docs.aws.amazon.com/wellarchitected/latest/framework/welcome.html)
* [Amazon VPC user guide: subnets, NAT gateways, gateway endpoints](https://docs.aws.amazon.com/vpc/latest/userguide/)
* [Application Load Balancer: health checks](https://docs.aws.amazon.com/elasticloadbalancing/latest/application/target-group-health-checks.html)
* [Application Load Balancer: access logs and ELB account ids](https://docs.aws.amazon.com/elasticloadbalancing/latest/application/enable-access-logging.html)
* [Restricting access to an ALB origin with a custom header](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/restrict-access-to-load-balancer.html)
* [CloudFront managed cache, origin request and response headers policies](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/using-managed-cache-policies.html)
* [CloudFront Origin Access Control for S3](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/private-content-restricting-access-to-s3.html)
* [AWS WAF managed rule groups](https://docs.aws.amazon.com/waf/latest/developerguide/aws-managed-rule-groups-list.html)
* [Amazon EC2 Auto Scaling: target tracking scaling policies](https://docs.aws.amazon.com/autoscaling/ec2/userguide/as-scaling-target-tracking.html)
* [CloudFormation UpdatePolicy: AutoScalingRollingUpdate](https://docs.aws.amazon.com/AWSCloudFormation/latest/UserGuide/aws-attribute-updatepolicy.html)
* [Amazon RDS Multi-AZ deployments](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/Concepts.MultiAZ.html)
* [RDS: password management with Secrets Manager](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/rds-secrets-manager.html)
* [Amazon ElastiCache for Valkey](https://docs.aws.amazon.com/AmazonElastiCache/latest/dg/WhatIs.html)
* [CloudWatch Synthetics canaries](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/CloudWatch_Synthetics_Canaries.html)
* [CloudWatch composite alarms](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/Create_Composite_Alarm.html)
* [Instance Metadata Service v2](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/configuring-instance-metadata-service.html)
* [AWS Graviton performance and sustainability](https://aws.amazon.com/ec2/graviton/)
