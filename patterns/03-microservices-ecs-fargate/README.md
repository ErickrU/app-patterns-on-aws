# 03. Microservices on Amazon ECS with AWS Fargate

`Pillars: Operational Excellence · Reliability` · `Complexity: medium-high` · `Cost tier: $$ (dev ≈ USD 190/month, prod ≈ USD 950/month)`

Two independently deployable services ("orders" and "catalog") running as containers on ECS with
Fargate, each owning its own datastore (DynamoDB and Aurora PostgreSQL Serverless v2), reached from
the internet through one Application Load Balancer with path-based routing and talking to each other
through ECS Service Connect. No EC2 instances, no cluster capacity to manage, no service mesh
control plane to run.

## TL;DR

* An internet-facing ALB routes `/orders*` and `/catalog*` to two ECS services in private subnets.
  Each service is a Fargate task definition (arm64, read-only root filesystem, non-root image,
  container health check, JSON logs) with its own task role and its own datastore.
* Orders calls catalog by name (`http://catalog:8080`) through ECS Service Connect: a sidecar proxy
  that ECS injects, which does service discovery, load balancing, retries and per-request metrics
  without a mesh to operate.
* Deployments are rolling with a circuit breaker: if new tasks keep failing health checks, ECS stops
  the deployment and rolls back to the previous task definition by itself.
* Capacity is Fargate Spot in dev (up to 70% cheaper) and a base of on-demand tasks plus Spot in
  prod. Target tracking scales each service on CPU and on requests per target.
* The VPC has interface endpoints for ECR, CloudWatch Logs, Secrets Manager and SSM, so image pulls,
  logs, secrets and ECS Exec sessions never cross the NAT gateway. The cost trade-off is explicit.
* Five layers (`00-network` to `40-observability`): 19 alarms, a composite alarm, a dashboard with
  one row per service. `Environment=prod` adds a third AZ, per-AZ NAT, an Aurora reader, on-demand
  base capacity, enhanced Container Insights, deletion protection and longer retention.

## Problem and context

A monolith has grown to the point where one team's release blocks another's, one bug takes the whole
site down, and the database schema is a negotiation. The organisation wants to split it along
business capabilities (orders, catalog, payments, ...) so that each service can be built, deployed,
scaled and fixed by one team, in its own language and with its own data model.

Microservices trade one kind of complexity for another. You gain independent deployment, isolated
failure domains and team autonomy. You pay with distributed systems problems: network calls that
fail or time out, no cross-service transactions (a "place order" that touches two datastores is now a
saga, not a `COMMIT`), a fleet of pipelines instead of one, and observability that must correlate
requests across services. Most teams that regret microservices skipped the second half of that
sentence. This pattern is deliberately small (two services) so the mechanics are visible without the
sprawl, and it leans on managed building blocks (Fargate, Service Connect, ALB, ECR, managed
databases) so the operational bill stays proportional to the number of services rather than the
number of servers.

## When to use it / when not to use it

Use it when:

* Several teams need to release independently and the domain splits cleanly into bounded contexts
  with their own data (orders, catalog, customers, payments).
* Services have different scaling profiles or runtimes (a Java catalog, a Go pricing engine, a
  Python recommender) and you want containers, not Lambda's execution model.
* You want Kubernetes-like outcomes (declarative services, rolling deployments, service discovery)
  with far less to operate; ECS has no control plane to upgrade and Fargate has no nodes to patch.
* Traffic is steady enough that always-on tasks beat per-request pricing (roughly above tens of
  millions of requests per month per service).

Do not use it when:

* One team, one codebase, one database. A well-structured monolith on
  [pattern 01](../01-three-tier-web-app/) or a single ECS service deploys faster and debugs easier.
  Split when the pain is real, not in anticipation.
* Traffic is bursty and mostly idle: the [serverless web app](../02-serverless-web-app/) scales to
  zero and has nothing running at night.
* You need the Kubernetes ecosystem (operators, Helm charts, CRDs, multi-cloud portability, a
  platform team that already knows it): go to [containers on EKS](../05-containers-eks/).
* Workloads need GPUs, more than 16 vCPU / 120 GB per task, privileged containers or specific
  kernels: use the ECS EC2 launch type or EKS managed nodes instead of Fargate.

## Architecture

```mermaid
flowchart TB
    User([Clients]) -->|HTTPS| ALB[Application Load Balancer<br/>path rules: /orders* /catalog*<br/>access logs, TLS 1.3]

    subgraph VPC["VPC 10.1.0.0/16 - 2 AZs (3 in prod)"]
        subgraph Public["Public subnets"]
            ALB
            NAT[NAT gateways<br/>1 in dev, 1 per AZ in prod]
        end
        subgraph App["Private app subnets"]
            ORD[orders service<br/>Fargate arm64, 2-3 tasks<br/>Service Connect proxy]
            CAT[catalog service<br/>Fargate arm64, 2-3 tasks<br/>Service Connect proxy]
            EP[Interface endpoints<br/>ecr.api, ecr.dkr, logs<br/>secretsmanager, ssm, ssmmessages]
        end
        subgraph Data["Isolated data subnets"]
            AUR[(Aurora PostgreSQL<br/>Serverless v2<br/>writer + reader in prod)]
        end
    end

    ALB -->|/orders*| ORD
    ALB -->|/catalog*| CAT
    ORD -->|http://catalog:8080<br/>Service Connect| CAT
    ORD -->|IAM, table-scoped| DDB[(DynamoDB<br/>orders table)]
    CAT -->|TLS 5432, secret from<br/>Secrets Manager| AUR
    ORD -.-> EP
    CAT -.-> EP
    ORD -.->|public.ecr.aws image pull| NAT
    CM[AWS Cloud Map namespace] -.-> ORD
    CM -.-> CAT
    ECR[ECR repositories<br/>scan on push, immutable tags] -.->|via endpoints| EP
    KMS[KMS key] -.-> AUR
    KMS -.-> DDB
    KMS -.-> ECR
    CW[CloudWatch<br/>Container Insights, alarms, dashboard] -.-> SNS[SNS alarm topic]
```

## Components

| Service | Role in this pattern | Why this service | Alternatives |
|---|---|---|---|
| Amazon ECS | Orchestrator: keeps the desired number of tasks running per service, replaces failed tasks, rolls out new task definitions, integrates with the ALB and auto scaling. | Fully managed control plane at no charge; simplest way to run containers on AWS with production semantics. | Amazon EKS (Kubernetes API, richer ecosystem, more to operate), App Runner (simpler, less control). |
| AWS Fargate (+ Fargate Spot) | Serverless compute for the tasks: each task gets its own kernel, vCPU/memory slice and ENI. Spot for interruptible capacity. | No instances to patch, size or bin-pack; pay per task-second; strong task isolation. | ECS on EC2 (cheaper at very high utilisation, needed for GPUs/daemons/large tasks). |
| ECS Service Connect + AWS Cloud Map | Service-to-service discovery (`catalog` resolves inside the task), client-side load balancing, retries, connection draining, HTTP metrics per service. | The mesh benefits that matter most, with zero infrastructure to run; configured per service in the task definition. | App Mesh (deprecated for new customers), an internal ALB per service, Cloud Map DNS only. |
| Application Load Balancer | Single public entry point; path-based routing to target groups; health checks; TLS; access logs. | One load balancer for N services keeps cost flat as services multiply; ALB understands HTTP, so routing and health are per path. | API Gateway in front (auth, throttling), one ALB per service (cost), NLB (non-HTTP). |
| Amazon ECR | Private image registries (one per service): scan on push, immutable tags, lifecycle expiry, KMS encryption. | Pulls stay inside AWS (through the endpoints); scanning catches CVEs before deploy; immutable tags mean `v1.2.3` is always the same bytes. | Docker Hub / GitHub Container Registry (rate limits, internet egress). |
| Amazon DynamoDB | Orders datastore: single table, on-demand, PITR, TTL, GSI, streams for future events. | Orders are written once and read by key; on-demand scales with traffic; no connections to manage from an autoscaling fleet. | Aurora (relational orders model), DocumentDB. |
| Amazon Aurora PostgreSQL Serverless v2 | Catalog datastore: relational model with constraints and joins. Writer + reader in prod, pauses to 0 ACU in dev, password in Secrets Manager, Data API on. | Real PostgreSQL that scales capacity in half-ACU steps in seconds; nothing to size upfront; failover in ~30 s. | RDS PostgreSQL (fixed size, cheaper at steady load), DynamoDB (if access patterns are key-based). |
| AWS Secrets Manager | RDS-managed database password, injected into the catalog container at start. | Secrets never appear in task definitions or templates; rotation is built in. | Parameter Store SecureString (no rotation). |
| Amazon VPC | Public, private and isolated tiers; NAT; S3 gateway endpoint; six interface endpoints; flow logs. | Tasks in private subnets with no public IP; AWS API traffic stays on the AWS network. | Public subnets with public IPs (simpler, worse). |
| AWS KMS | One CMK for Aurora, DynamoDB, ECR, ECS Exec sessions, SNS, log groups. | Audit trail, rotation, revocation. | AWS-managed keys. |
| Amazon CloudWatch | Container Insights, 19 alarms, composite alarm, dashboard, log groups (per service, Service Connect, ECS Exec, flow logs). | Native metrics for ECS, ALB, Aurora and DynamoDB; Container Insights adds running/desired task counts. | Prometheus + Grafana, third-party APM. |
| AWS Systems Manager (ECS Exec) | Interactive shell into a running task over SSM, logged and encrypted. | Debug a container without SSH, bastions or open ports. | Redeploy with more logging (slower). |

## Request and data flow

1. A client calls `https://<alb>/orders/123`. The ALB terminates TLS (when a certificate is
   configured; HTTP in the lab), writes an access log line, and matches the listener rule
   `/orders*` to the orders target group.
2. The ALB forwards to a healthy orders task (IP target, `least_outstanding_requests`). Health is
   `/health` every 15 s; three failures remove the task and ECS launches a replacement.
3. The orders container handles the request with its task role: it can read and write the orders
   table (and nothing else). DynamoDB encrypts with the pattern's key on its behalf.
4. To enrich the order, orders calls `http://catalog:8080/catalog/items`. The name `catalog` is
   resolved by the Service Connect proxy in the orders task (from the Cloud Map namespace), which
   picks a healthy catalog task, opens the connection, retries a failed attempt once and records
   latency and status metrics under `AWS/ECS` (Service Connect dimensions).
5. The catalog container queries Aurora over TLS on port 5432 using `DB_USERNAME`/`DB_PASSWORD`,
   which the task *execution* role fetched from Secrets Manager when the task started. The security
   group of the data tier only admits the service security group.
6. Logs from every container go to CloudWatch Logs through the `awslogs` driver in non-blocking
   mode (through the `logs` interface endpoint); Service Connect proxies log to their own group.
7. When you deploy a new task definition, ECS starts new tasks alongside the old ones (up to 200%),
   waits for ALB health checks, then drains the old tasks (15 s deregistration delay, 30 s stop
   timeout for in-flight requests). If new tasks fail repeatedly, the circuit breaker rolls back.
8. Target tracking watches average CPU (60%) and requests per target (500/min); Application Auto
   Scaling changes the desired count, and ECS places tasks across AZs and capacity providers
   according to the service's strategy (all Spot in dev; two on-demand then 2:1 on-demand:Spot in prod).

## Well-Architected review

### Operational Excellence

* **OPS 4/OPS 8 (observability):** Container Insights (enhanced in prod), per-service alarms on the
  four signals that matter (errors, latency, health, capacity), JSON access logs from every task,
  ALB access logs in S3, Service Connect HTTP metrics between services, ECS Exec session logs.
* **OPS 5 (flow into production):** the unit of deployment is an immutable image tag in ECR plus a
  task definition revision. Dev and prod use the same templates; `Environment` drives shape.
  Deploying a service is a one-parameter stack update (`OrdersImage=...`).
* **OPS 6 (deployment risk):** rolling deployments keep 100% healthy capacity, the circuit breaker
  rolls back automatically, and `HealthCheckGracePeriodSeconds` gives slow starters time. Blue/green
  with CodeDeploy is the next step (see [CI/CD pipeline](../23-ci-cd-pipeline/)).
* **OPS 7 (readiness):** ECS Exec gives on-call a shell into any task in seconds; the Validation
  section rehearses task loss, a bad deployment and a database failover.
* **OPS 10 (events):** every alarm publishes to one SNS topic; the composite alarm is the pager.

### Security

* **SEC 2/SEC 3 (identities and permissions):** execution roles (start the task) and task roles
  (run the app) are separate; each service's task role is scoped to its own datastore. Humans reach
  containers through ECS Exec, authorised by IAM and recorded, never through SSH.
* **SEC 4 (detection):** VPC flow logs, ALB access logs, container logs, ECS Exec session logs and
  CloudTrail (account level).
* **SEC 5 (network protection):** tasks in private subnets with no public IP; ALB → service → data
  security group chain; the data tier has no route to the internet; AWS API traffic stays private
  through interface endpoints; the endpoint security group only admits HTTPS from the VPC.
* **SEC 6 (compute protection):** Fargate patches the host; images are scanned on push; containers
  run as non-root with a read-only root filesystem and an `init` process; tags are immutable.
* **SEC 8 (data at rest):** Aurora, DynamoDB, ECR, log groups, SNS and Exec sessions use the CMK.
* **SEC 9 (data in transit):** TLS 1.3 policy on the ALB (with a certificate), `rds.force_ssl=1`
  on Aurora, HTTPS-only egress from tasks, S3 bucket policy denies non-TLS.
* **SEC 10 (incident response):** stop a compromised task with one API call; revoke its task role;
  ECS Exec logs show what an operator did.

### Reliability

* **REL 1 (quotas):** Fargate has a Regional vCPU quota (on-demand and Spot separately); the
  `tasks-below-desired` alarm is the first sign you hit it. Aurora Serverless v2 caps at
  `DbMaxCapacityAcu`; the ACU alarm fires at 90%.
* **REL 2 (network topology):** every tier spans two AZs (three in prod); prod has a NAT gateway
  per AZ and an Aurora reader in another AZ.
* **REL 4/REL 5 (distributed system interactions):** Service Connect retries transient failures
  and drains connections on task stop; timeouts are set per request (15 s) and idle (60 s); the
  ALB health check and container health check together decide who receives traffic.
* **REL 6 (monitoring):** per-service 5xx, p99 latency, unhealthy targets and running-vs-desired
  gap; data store saturation (ACU, connections, throttles).
* **REL 7 (adapt to demand):** target tracking on two metrics per service; Aurora scales ACU in
  seconds; DynamoDB on-demand follows traffic.
* **REL 8 (change):** rolling deployment with circuit breaker and rollback; task definitions are
  immutable revisions, so "roll back" means "point the service at the previous revision".
* **REL 9 (backups):** Aurora continuous backups (7 days dev, 35 prod) and final snapshot in prod;
  DynamoDB PITR; ECR retains the last 30 images.
* **REL 10/REL 11 (fault isolation):** a service's failure is contained to its path: `/catalog`
  down does not take `/orders` down (except the enrichment call, which has a 2 s connect timeout).
  Tasks are spread across AZs and rebalanced when an AZ recovers; a lost task is replaced in ~1 min.
* **REL 13 (DR):** single Region as shipped. Aurora Global Database and DynamoDB global tables are
  the multi-Region path; see [DR: warm standby](../14-dr-warm-standby/).

### Performance Efficiency

* **PERF 2 (compute):** arm64 Fargate (Graviton) for ~20% better price-performance; task size is
  a parameter; Fargate places each task on dedicated capacity, so there is no noisy neighbour.
* **PERF 3 (data):** each service picks the datastore that fits its access pattern (key-value for
  orders, relational for catalog); Aurora's reader endpoint takes read traffic in prod.
* **PERF 4 (networking):** Service Connect calls are task-to-task inside the VPC through a local
  proxy (no extra load balancer hop); interface endpoints keep AWS API latency low and predictable.
* **PERF 5 (process):** the dashboard puts both services side by side, so a slow catalog showing
  up as slow orders is a one-glance diagnosis.

### Cost Optimization

* **COST 5/COST 6 (selection and sizing):** Fargate Spot for all of dev; on-demand base plus Spot
  in prod; Aurora that pauses when idle in dev; single NAT in dev.
* **COST 7 (pricing models):** Compute Savings Plans cover Fargate on-demand; Spot covers the rest.
* **COST 8 (data transfer):** the S3 gateway endpoint (free) carries ECR layers; interface endpoints
  replace NAT data processing for the chattiest traffic. The break-even is explained in the cost
  section: below ~2 TB/month the NAT is cheaper, above it the endpoints are.
* **COST 3/COST 9 (monitoring, supply and demand):** tags per service (`Service=orders`) split the
  bill; auto scaling minimums are the only fixed compute cost.

### Sustainability

* **SUS 2 (align to demand):** auto scaling per service, Aurora scales to zero in dev, Spot uses
  spare capacity that would otherwise idle.
* **SUS 5 (hardware):** Graviton tasks and Aurora Serverless (Graviton-based) consume up to 60% less
  energy for the same work (AWS figures); Fargate bin-packs tasks at fleet level.

## Failure modes and resilience

| Failure | Blast radius | Detection | Mitigation (built in) |
|---|---|---|---|
| A task crashes or hangs | 1/N of one service for ~1 min | Container health check, ALB health check (45 s), `unhealthy-targets` alarm | ALB stops routing; ECS replaces the task; Service Connect drains the proxy |
| Bad image or config in a deployment | None if caught | Deployment circuit breaker after repeated task failures; `tasks-below-desired` if it persists | Automatic rollback to the previous task definition; old tasks kept serving (100% minimum healthy) |
| Fargate Spot interruption | Some tasks of a service (dev: possibly all of them) | Task stopped reason `SPOT_INTERRUPTION`, `RunningTaskCount` dips | 2-minute SIGTERM warning; ECS relaunches on available capacity; prod keeps 2 on-demand tasks per service |
| Whole AZ unavailable | 1/2 (dev) or 1/3 (prod) of tasks; Aurora writer failover if it was there | Unhealthy targets, task count gap, RDS failover event | ECS launches in healthy AZs and rebalances later; Aurora promotes the reader (~30 s, prod); per-AZ NAT in prod |
| Catalog down or slow | `/catalog*` returns 5xx; orders' enrichment call fails after 2 s | `catalog-5xx`, `catalog-latency-p99`, Service Connect metrics from orders' proxy | Orders keeps serving its own routes; retries and timeouts bound the damage |
| Aurora writer failure | Catalog writes fail for ~30 s (prod) or until restart (dev) | `catalog-5xx`, RDS event | Reader promoted in prod; DNS endpoint unchanged; the app reconnects |
| Aurora at max ACU | Catalog latency rises | `catalog-db-acu-high` | Raise `DbMaxCapacityAcu` (online); fix the query |
| Connection leak in catalog | New connections refused | `catalog-db-connections-high` | Fix the pool; add RDS Proxy (see [caching strategies](../24-caching-strategies/)) |
| Hot key in orders table | Throttled requests for one customer | `orders-table-throttles` | SDK retries; redesign keys if persistent |
| Image pull failure (registry down, wrong tag, missing endpoint route) | New tasks cannot start | Service events, `tasks-below-desired` | Old tasks keep running; circuit breaker rolls back a deployment |
| NAT gateway failure (dev) | Tasks lose access to public registries and third-party APIs; AWS APIs still work through endpoints | Task start failures for public images, app errors | Single NAT is a documented dev trade-off; prod has one per AZ |
| Regional outage | Full outage | Everything alarms | Not covered here: see DR patterns 12-15 |

Recovery objectives as shipped: **RPO ≈ 0** for AZ failure (Aurora storage is replicated across three
AZs; DynamoDB is multi-AZ), **RPO ≤ 5 minutes** for logical corruption (Aurora PITR, DynamoDB PITR),
**RTO ≈ 1 minute** for task failure, **≈ 30 seconds** for Aurora failover in prod, **≈ 10-15 minutes**
for a full redeploy of a service from a known-good image.

## Scaling and performance

* **Fargate vs EC2 launch type.** Fargate: no capacity planning, per-task isolation, per-second
  billing, up to 16 vCPU / 120 GB per task, no daemons, no GPUs, no privileged containers, ~20-30%
  premium over EC2 at very high utilisation. EC2: you manage the ASG, AMIs, bin-packing and
  patching, but you can use Reserved Instances, GPUs, large instances, host networking and
  daemon sets. Start on Fargate; move a service to EC2 only when a hard requirement forces it.
* **Task sizing.** Fargate allows fixed CPU/memory pairs (0.25 vCPU / 0.5-2 GB up to 16 vCPU / 32-120
  GB). Service Connect's proxy takes roughly 0.25 vCPU / 64 MB out of the task, so the minimum
  sensible task with Service Connect is 0.5 vCPU / 1 GB. Use Container Insights `CpuReserved` vs
  `CpuUtilized` to right-size.
* **Auto scaling.** Two target tracking policies per service: CPU at 60% (compute-bound work) and
  500 requests per target per minute (I/O-bound work). Scale-out cooldown is 60 s, scale-in 300 s.
  Fargate tasks start in 30-60 s (image size matters: keep images small, use arm64 alpine/distroless
  bases). `MaxCountProd` is the safety net; raise it with your Fargate vCPU quota.
* **Service Connect vs alternatives.** *ALB-only*: every service call goes through an internal ALB
  (extra hop, extra cost per service, no retries). *App Mesh*: full Envoy mesh with mTLS and traffic
  shaping, but a control plane to run and now deprecated for new customers. *Service Connect*: the
  Envoy proxy managed by ECS, discovery through Cloud Map, retries, connection draining, metrics,
  configured per service; no mTLS or fine-grained traffic policies. For most teams Service Connect
  is the right default; move to a mesh (or EKS) when you need mTLS between services.
* **Database scaling.** Aurora Serverless v2 scales in 0.5 ACU steps within seconds; the reader in
  prod takes read traffic through the reader endpoint; readers scale independently. DynamoDB
  on-demand handles the orders table; watch for hot keys. Neither needs a maintenance window to grow.
* **Load testing.** `hey -z 5m -c 100 http://<alb>/orders` in a `staging` stack; watch
  `RunningTaskCount` climb, p99 stay flat, and ACU follow the catalog calls.

## Security controls

| Layer | Control |
|---|---|
| Edge | ALB with TLS 1.3 policy (certificate parameter), drop invalid headers, access logs, deletion protection in prod; add CloudFront + WAF from [pattern 01](../01-three-tier-web-app/) for public APIs |
| Network | Public/app/data subnets; security groups chained ALB → service → data, service-to-service on the container port only; no public IPs on tasks; interface endpoints with their own security group; flow logs |
| Compute | Fargate (AWS patches hosts); arm64 non-root images; `ReadonlyRootFilesystem`; writable `/tmp` volume only; `InitProcessEnabled`; container health checks; immutable ECR tags; scan on push; task and execution roles separated and scoped by ARN |
| Service-to-service | Service Connect names inside the namespace only; retries and timeouts; security group rules; (add mTLS via a mesh if required) |
| Data | Aurora: encrypted with the CMK, `rds.force_ssl`, isolated subnets, Secrets Manager managed password, deletion protection and 35-day backups in prod; DynamoDB: CMK, PITR, deletion protection in prod |
| Secrets | Injected by the execution role at task start from Secrets Manager; never in the task definition, environment defaults or logs |
| Operations | ECS Exec instead of SSH: IAM-authorised, KMS-encrypted, every session logged to CloudWatch |
| Audit | Flow logs, ALB access logs, container JSON logs, Service Connect logs, Exec logs, CloudTrail |

Not included, deliberately: AWS WAF and CloudFront in front of the ALB (copy from pattern 01),
GuardDuty ECS runtime monitoring, Inspector for ECR (see [security baseline](../20-security-baseline/)),
mTLS between services, and an application database user with limited grants (create it as a
migration; the admin secret is for administration).

## Cost model

Indicative monthly cost in `us-east-1`, on-demand pricing, excluding data transfer out. Dev runs 4
Spot tasks (0.5 vCPU / 1 GB); prod averages 10 tasks (1 vCPU / 2 GB, 4 on-demand + 6 Spot) across
both services. Use the [AWS Pricing Calculator](https://calculator.aws/) for your numbers.

| Component | dev (as shipped) | prod (as shipped) | Notes |
|---|---|---|---|
| Fargate tasks | 4 x Spot ≈ 18 | 4 x on-demand ≈ 115 + 6 x Spot ≈ 50 | arm64; Spot ≈ 70% off; Savings Plans cut on-demand ~30% |
| NAT gateways | 1 x ≈ 33 + data | 3 x ≈ 100 + data | Public image pulls and third-party calls only |
| Interface endpoints (6) | 2 AZs ≈ 88 + 0.01/GB | 3 AZs ≈ 131 + 0.01/GB | The biggest fixed cost in dev; see the trade-off below |
| ALB | ≈ 20 + LCUs | ≈ 25 + LCUs | One ALB for all services |
| Aurora Serverless v2 | ≈ 15 (pauses; ~8 h/day at 0.5 ACU) | 2 instances x 2 ACU min ≈ 350 + peaks + 50 GB ≈ 5 | USD 0.12 per ACU-hour; the reader doubles the baseline |
| DynamoDB | ≈ 1 | ≈ 20 | On-demand, PITR |
| ECR | ≈ 1 | ≈ 5 | 0.10/GB-month; lifecycle keeps 30 images |
| CloudWatch (Container Insights, alarms, logs, dashboard) | ≈ 10 | ≈ 50 | Enhanced Container Insights in prod is billed per observation |
| KMS, Secrets Manager, SNS | ≈ 3 | ≈ 3 | |
| **Total** | **≈ USD 190** | **≈ USD 850-1,000** | ≈ USD 100 in dev with `CreateInterfaceEndpoints=false` |

Interface endpoints vs NAT: an endpoint costs about USD 7.30/month per AZ plus USD 0.01/GB; NAT
processing costs USD 0.045/GB. Six endpoints in two AZs (USD 88) pay for themselves at roughly
2 TB/month of image pulls, logs and secrets traffic, or immediately if the security review requires
that this traffic never leaves the VPC. For a lab, `CreateInterfaceEndpoints=false` is fine.

Cost levers, from cheapest to hardest:

1. `CreateInterfaceEndpoints=false` in dev (saves ≈ USD 88).
2. Destroy dev at night: everything is a stack, Aurora keeps a snapshot.
3. Compute Savings Plan for the on-demand base tasks in prod.
4. Lower the prod Aurora minimum to 0.5 ACU per instance if latency on scale-up is acceptable
   (≈ USD 90 instead of 350 baseline), or drop the reader if 30 s failover is not required.
5. Right-size tasks from Container Insights reserved-vs-utilised metrics.
6. Consolidate small services' egress in a shared VPC ([hub-and-spoke networking](../18-hub-and-spoke-networking/)).

## Observability

**Metrics that matter, per service**

| Signal | Metric | Healthy looks like | Alarm in layer 40 |
|---|---|---|---|
| Errors | `AWS/ApplicationELB HTTPCode_Target_5XX_Count` per target group | ~0 | > 10/min for 3 of 5 min |
| Latency | `TargetResponseTime` p99 per target group | < 200 ms | > 1 s (parameter; 0.5 s in prod params) |
| Health | `UnHealthyHostCount` per target group | 0 | ≥ 1 for 3 min |
| Capacity | `ECS/ContainerInsights DesiredTaskCount - RunningTaskCount` | 0 | > 0 for 10 min |
| Saturation | `AWS/ECS CPUUtilization`, `MemoryUtilization` per service | < 60% / < 70% | > 85% for 10 min |
| Dependencies | `AWS/ECS` Service Connect `RequestCount`, `HTTPCode_Target_5XX_Count`, `TargetResponseTime` (DiscoveryName dimension) | Match the callee's own metrics | Dashboard / ad hoc |
| Aurora | `ACUUtilization`, `ServerlessDatabaseCapacity`, `DatabaseConnections`, `CPUUtilization`, `CommitLatency` | ACU well below max, connections ≈ tasks x pool size | ACU > 90% for 15 min; connections > 200 (dev) / 800 (prod); CPU > 80% |
| DynamoDB | `ReadThrottleEvents + WriteThrottleEvents` | 0 | > 0 |
| ALB | `HTTPCode_ELB_5XX_Count` | ~0 | > 10/min for 3 of 5 min |

**Composite alarm.** `<project>-<env>-PLATFORM-UNHEALTHY` = ALB 5xx, or any service's 5xx, latency,
unhealthy targets or task gap. Page on this one; the others explain why.

**Logs.** `/<project>/<env>/ecs/orders` and `/ecs/catalog` (one JSON line per request from nginx:
`service`, `method`, `uri`, `status`, `duration`, `upstream`, `task`), `/ecs/service-connect`
(proxy access logs, useful for retries and upstream errors), `/ecs/exec` (every interactive
session), `/vpc/flow-logs`, ALB access logs in S3 (query with Athena), Aurora `postgresql` log
(slow statements over 1 s, connections).

Useful Logs Insights queries:

```
# Orders: p99 per route over the last hour
fields @timestamp, uri, status, duration
| stats pct(duration, 99) as p99, count() as n by uri | sort p99 desc

# Which orders task returned 5xx, and what did the catalog call say?
fields @timestamp, task, uri, status, upstream
| filter status >= 500 | sort @timestamp desc | limit 50
```

**Traces.** Not included (nginx sample). For real services add the AWS Distro for OpenTelemetry
collector as a sidecar container and propagate `X-Amzn-Trace-Id`; see
[observability stack](../21-observability-stack/).

**Dashboard.** `<project>-<env>-microservices`: requests, 5xx and p99 per service on the first row;
one row per service (running vs desired, CPU/memory, healthy/unhealthy targets); Aurora ACU,
connections, commit latency and DynamoDB capacity/throttles on the last row.

## Deployment

Prerequisites:

* AWS CLI v2 configured with permissions to create the resources (admin in a sandbox is simplest).
* A Region with at least three AZs for `prod`.
* Optional: an ACM certificate in the deployment Region for HTTPS on the ALB.
* Fargate and Application Auto Scaling service-linked roles are created automatically on first use.

Stack order and what each layer creates:

| Layer | Stack suffix | Creates | Typical time |
|---|---|---|---|
| `00-network.yaml` | `-00-network` | VPC, subnets, NAT, routes, S3 endpoint, 6 interface endpoints, flow logs | 4-6 min |
| `10-platform.yaml` | `-10-platform` | KMS key, SNS topic, security groups, ECS cluster, Cloud Map namespace, ALB + listeners + logs bucket, 2 ECR repositories | 3-4 min |
| `20-data.yaml` | `-20-data` | DynamoDB orders table, Aurora Serverless v2 cluster + writer (+ reader in prod) | 10-15 min |
| `30-services.yaml` | `-30-services` | Log groups, IAM roles, 2 task definitions, 2 target groups + rules, 2 services with Service Connect, auto scaling | 5-8 min |
| `40-observability.yaml` | `-40-observability` | 19 alarms, composite alarm, dashboard | 2 min |

Deploy dev with defaults (public sample images, HTTP only):

```bash
export AWS_REGION=us-east-1
scripts/deploy-pattern.sh patterns/03-microservices-ecs-fargate dev
# or: make deploy PATTERN=patterns/03-microservices-ecs-fargate ENV=dev
```

Deploy prod (edit `parameters/prod/*.json` first: alarm e-mail, certificate ARN, image URIs):

```bash
scripts/deploy-pattern.sh patterns/03-microservices-ecs-fargate prod
```

Ship your own service image and roll it out (the circuit breaker protects you):

```bash
REPO=$(aws cloudformation describe-stacks --stack-name app-patterns-dev-microservices-ecs-fargate-10-platform \
  --query "Stacks[0].Outputs[?OutputKey=='OrdersRepositoryUri'].OutputValue" --output text)
aws ecr get-login-password | docker login --username AWS --password-stdin "${REPO%%/*}"
docker buildx build --platform linux/arm64 -t "$REPO:1.0.0" --push ./orders-service
ONLY=30-services scripts/deploy-pattern.sh patterns/03-microservices-ecs-fargate dev "OrdersImage=$REPO:1.0.0"
```

Notes:

* The default images come from `public.ecr.aws`, which is *not* reachable through the ECR interface
  endpoints, so the first pull goes through the NAT gateway. Images in the pattern's private ECR
  repositories are pulled through `ecr.api`/`ecr.dkr`/S3 endpoints without touching the NAT.
* The Service Connect proxy is injected by ECS; it does not appear in the task definition. Its
  logs are in `/<project>/<env>/ecs/service-connect`.
* The catalog admin credentials are in Secrets Manager (`<project>-<env>-DbSecretArn` export).
  Create an application user with limited grants as your first migration, for example through the
  Data API: `aws rds-data execute-statement --resource-arn <cluster-arn> --secret-arn <secret> --database catalog --sql "CREATE ROLE ..."`.
* Two patterns deployed with the same `PROJECT_NAME` in the same account and Region collide on
  export names. Use a different `PROJECT_NAME` per pattern.

## Validation

Functional:

```bash
STACK=app-patterns-dev-microservices-ecs-fargate
BASE=$(aws cloudformation describe-stacks --stack-name $STACK-10-platform \
  --query "Stacks[0].Outputs[?OutputKey=='ServiceBaseUrl'].OutputValue" --output text)
curl -s "$BASE/orders/123"              # {"service":"orders","table":"app-patterns-dev-orders",...,"task":"ip-10-1-3-..."}
curl -s "$BASE/catalog/items"           # [{"sku":"ITEM-1",...}]
curl -s "$BASE/orders/catalog-check"    # the catalog items, fetched by orders through Service Connect
curl -s -o /dev/null -w '%{http_code}\n' "$BASE/payments"   # 404 from the ALB: no rule matches

# Database reachable with the managed secret, no VPC access needed (Data API)
CLUSTER=$(aws cloudformation describe-stacks --stack-name $STACK-20-data \
  --query "Stacks[0].Outputs[?OutputKey=='DbClusterArn'].OutputValue" --output text)
SECRET=$(aws cloudformation describe-stacks --stack-name $STACK-20-data \
  --query "Stacks[0].Outputs[?OutputKey=='DbSecretArn'].OutputValue" --output text)
aws rds-data execute-statement --resource-arn $CLUSTER --secret-arn $SECRET --database catalog \
  --sql "select version()"             # first call after a pause takes ~15 s in dev

# Shell into a task with ECS Exec (no SSH, session logged and encrypted)
CLUSTER_NAME=app-patterns-dev
TASK=$(aws ecs list-tasks --cluster $CLUSTER_NAME --service-name orders --query 'taskArns[0]' --output text)
aws ecs execute-command --cluster $CLUSTER_NAME --task $TASK --container orders --interactive --command "/bin/sh"
# inside: env | grep -E 'ORDERS_TABLE|CATALOG_URL'; wget -qO- http://catalog:8080/health; exit
```

Resilience (game day; do these in dev first):

```bash
# 1. Kill a task: the ALB stops routing within ~45 s and ECS launches a replacement in ~1 min.
aws ecs stop-task --cluster $CLUSTER_NAME --task $TASK --reason "game day"
watch -n 5 "curl -s -o /dev/null -w '%{http_code}\n' $BASE/orders/1"

# 2. Bad deployment: a tag that does not exist. Tasks fail to start, the circuit breaker rolls back,
#    the old tasks never stop serving. Watch the service events, then check the stack rolled back.
ONLY=30-services scripts/deploy-pattern.sh patterns/03-microservices-ecs-fargate dev \
  "CatalogImage=public.ecr.aws/nginx/nginx-unprivileged:does-not-exist" || true
aws ecs describe-services --cluster $CLUSTER_NAME --services catalog \
  --query 'services[0].deployments[].[status,rolloutState,rolloutStateReason]' --output table

# 3. Take the catalog away: scale it to 0 and watch orders keep serving its own routes while
#    /orders/catalog-check returns 502 quickly (2 s connect timeout) instead of hanging.
aws ecs update-service --cluster $CLUSTER_NAME --service catalog --desired-count 0
curl -s -o /dev/null -w '%{http_code} %{time_total}s\n' "$BASE/orders/catalog-check"
aws ecs update-service --cluster $CLUSTER_NAME --service catalog --desired-count 2

# 4. Aurora failover (prod only): writer and reader swap roles in ~30 s; the endpoint name stays.
aws rds failover-db-cluster --db-cluster-identifier app-patterns-prod-catalog

# 5. Load: 100 concurrent clients for 5 minutes; watch RunningTaskCount grow and p99 stay flat.
hey -z 5m -c 100 "$BASE/orders/1"      # https://github.com/rakyll/hey
```

Expected: test 1 briefly raises `orders-unhealthy-targets` and clears; test 2 never affects users and
leaves the service on the previous task definition; test 3 raises the catalog alarms and the composite
alarm, while `/orders/*` stays 200; test 5 scales out within 2-3 minutes and back in after 5.

## Cleanup

```bash
aws s3 rm s3://app-patterns-dev-alb-logs-<account>-<region> --recursive
scripts/destroy-pattern.sh patterns/03-microservices-ecs-fargate dev
```

In prod the KMS key (30-day pending deletion), the final Aurora snapshot, the orders table, the ECR
repositories (with images) and the logs bucket are retained by design. Disable Aurora and DynamoDB
deletion protection before deleting them manually.

## Variations and related patterns

* **Add a service:** copy the catalog resources in layer 30 (log group, task role, task definition,
  target group, rule with a new priority, service, scaling), add an ECR repository in layer 10 and
  alarms in layer 40. The ALB, cluster and namespace are shared; the datastore is the new service's own.
* **API Gateway or CloudFront + WAF in front:** put the edge layer of [pattern 01](../01-three-tier-web-app/)
  in front of the ALB, or use API Gateway with a VPC link for authentication and throttling.
* **Blue/green deployments:** CodeDeploy with two target groups and a test listener; see
  [CI/CD pipeline](../23-ci-cd-pipeline/).
* **Events instead of calls:** publish `OrderPlaced` from the orders table stream to EventBridge and
  let catalog/inventory subscribe; see [event-driven architecture](../06-event-driven-architecture/)
  and [saga orchestration and CQRS](../11-saga-orchestration-cqrs/) for the distributed transaction.
* **EC2 capacity provider:** add an Auto Scaling group capacity provider for GPU or very large tasks
  and keep Fargate for the rest.
* **Kubernetes:** the same services on EKS with Ingress, HPA and Pod Identity; see
  [containers on EKS](../05-containers-eks/).
* **Multi-tenant SaaS:** one cluster, one service per tier or per tenant with separate task roles;
  see [multi-tenant SaaS](../25-multi-tenant-saas/).

## Real-world examples

* **Retail / e-commerce:** orders, catalog, cart and pricing as separate services; catalog reads
  scale independently from order writes; Black Friday adds tasks, not servers.
* **Financial services:** payments, ledger and notifications split so the ledger (Aurora, strict
  consistency) evolves separately from notifications (DynamoDB, high volume); every service has its
  own IAM boundary for the audit.
* **Media:** ingestion, transcoding orchestration and metadata services; the transcoding service
  moves to an EC2 capacity provider for GPUs while the rest stays on Fargate.
* **Logistics:** tracking, routing and billing services with Service Connect between them; Spot for
  the batch-like routing service, on-demand for customer-facing tracking.
* **Public sector:** citizen-facing portal split by department, each team owning its service and
  data, sharing the cluster, ALB and observability.

## References

* [Amazon ECS developer guide](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/Welcome.html)
* [AWS Fargate task definitions: CPU and memory combinations](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/task_definition_parameters.html#task_size)
* [Amazon ECS task definitions for 64-bit ARM workloads](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/ecs-arm64.html)
* [ECS Service Connect](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/service-connect.html)
* [ECS deployment circuit breaker](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/deployment-circuit-breaker.html)
* [ECS service auto scaling: target tracking](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/service-autoscaling-targettracking.html)
* [AWS Fargate Spot](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/fargate-capacity-providers.html)
* [ECS task execution IAM role](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/task_execution_IAM_role.html)
* [Passing Secrets Manager secrets to containers](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/secrets-envvar-secrets-manager.html)
* [Using ECS Exec for debugging](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/ecs-exec.html)
* [Amazon ECR interface VPC endpoints](https://docs.aws.amazon.com/AmazonECR/latest/userguide/vpc-endpoints.html)
* [ECR lifecycle policies](https://docs.aws.amazon.com/AmazonECR/latest/userguide/LifecyclePolicies.html)
* [Container Insights metrics for Amazon ECS](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/Container-Insights-metrics-ECS.html)
* [Aurora Serverless v2: capacity and scaling](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/aurora-serverless-v2.setting-capacity.html)
* [Aurora Serverless v2: scaling to zero (automatic pause)](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/aurora-serverless-v2-auto-pause.html)
* [Aurora Data API](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/data-api.html)
* [RDS: password management with Secrets Manager](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/rds-secrets-manager.html)
* [Application Load Balancer: listener rules](https://docs.aws.amazon.com/elasticloadbalancing/latest/application/listener-update-rules.html)
* [Amazon ECS best practices guide](https://docs.aws.amazon.com/AmazonECS/latest/bestpracticesguide/intro.html)
