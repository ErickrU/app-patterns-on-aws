# App Patterns on AWS

[![lint](https://github.com/ErickrU/app-patterns-on-aws/actions/workflows/lint.yml/badge.svg)](https://github.com/ErickrU/app-patterns-on-aws/actions/workflows/lint.yml)
![patterns](https://img.shields.io/badge/patterns-28-232f3e)
![cloudformation](https://img.shields.io/badge/CloudFormation-YAML-ff9900)
![well-architected](https://img.shields.io/badge/Well--Architected-6%20pillars-1a476f)
![license](https://img.shields.io/badge/license-MIT-green)

A catalogue of 28 production-shaped AWS architecture patterns, each one a set of deployable
CloudFormation templates plus a long-form README that explains every service in the design, why it
is there, how it fails, what it costs and how it maps to the
[AWS Well-Architected Framework](https://docs.aws.amazon.com/wellarchitected/latest/framework/welcome.html).

The goal is simple: someone who has never used the services should be able to read a pattern,
understand what each component does, deploy it into a sandbox account with one command, break
something on purpose and watch the architecture recover.

## What you get

* **28 patterns** from the classic three-tier web app to cell-based architectures, multi-Region
  active-active, chaos engineering and RAG on Bedrock (catalogue below).
* **110+ CloudFormation templates** organised in numbered layers (network, security, data,
  compute, edge, observability), all passing `cfn-lint`, all following one style guide, all
  deployable into a fresh account with defaults.
* **Two shapes in one template.** `Environment=dev` gives you the cheapest working version
  (single NAT, single-AZ database, count-mode WAF); `Environment=prod` switches on Multi-AZ,
  per-AZ NAT, read replicas, deletion protection, blocking WAF rules and longer retention. The
  trade-offs are conditions you can read, not tribal knowledge.
* **A Well-Architected review in every pattern**, pillar by pillar, referencing the framework's
  question ids (REL 10, SEC 5, COST 7...), plus failure-mode tables with RTO/RPO, cost tables for dev
  and prod, observability designs with alarms and dashboards, and a validation section with a
  deliberate failure injection.
* **Cross-cutting documentation**: six pillar guides, six service decision guides (compute,
  databases, messaging, storage, networking, disaster recovery), fourteen operational playbooks
  (slow site, database connection errors, DDoS at 3 a.m., late reports...) and a glossary.

## Quick start

```bash
git clone https://github.com/ErickrU/app-patterns-on-aws.git
cd app-patterns-on-aws

# Lint every template (installs cfn-lint into .venv on first run)
make lint

# Deploy the reference pattern in its cheap shape (≈ USD 120/month, ~30 minutes)
export AWS_REGION=us-east-1
scripts/deploy-pattern.sh patterns/01-three-tier-web-app dev

# ...break it, watch it recover (see the pattern's Validation section), then remove it
scripts/destroy-pattern.sh patterns/01-three-tier-web-app dev
```

Prerequisites: AWS CLI v2 with credentials for a **sandbox** account (administrator is simplest),
Python 3 (used by the scripts to merge parameters), `make`. Patterns that span two Regions ship
their own `deploy.sh` inside the pattern directory.

> Everything here creates billable resources. Every README has a cost table for dev and prod
> and a Cleanup section. Use a sandbox account, deploy `dev` first, and destroy what you are not
> using.

## Pattern catalogue

Pillars marked with ● are the pattern's teaching focus; every pattern reviews all six.
Cost tiers are indicative monthly figures for `us-east-1`, dev shape, on-demand pricing.

### Application architectures

| # | Pattern | What it teaches | Core services | Focus | Cost (dev) |
|---|---|---|---|---|---|
| 01 | [Three-tier web app](patterns/01-three-tier-web-app/) | The reference: presentation, application and data tiers that scale, fail and are secured independently | Route 53, CloudFront, WAF, ALB, EC2 Auto Scaling, RDS Multi-AZ, ElastiCache, Secrets Manager, KMS | REL ● SEC ● PERF ● | ≈ 120 |
| 02 | [Serverless web app](patterns/02-serverless-web-app/) | Pay-per-request web application: SPA, authenticated API, single-table data, async side effects | CloudFront, Cognito, API Gateway, Lambda, DynamoDB + Streams, SQS, WAF | PERF ● COST ● SUS ● | ≈ 25 |
| 03 | [Microservices on ECS Fargate](patterns/03-microservices-ecs-fargate/) | Independently deployable services with their own datastores, service discovery and circuit-breaker deployments | ECS Fargate (+ Spot), Service Connect, ALB, ECR, Aurora Serverless v2, DynamoDB, VPC endpoints | OPS ● REL ● | ≈ 190 |
| 04 | [Static website with CDN](patterns/04-static-website-cdn/) | Files in a private bucket served from the edge with security headers, clean URLs and origin failover | S3, CloudFront + OAC, CloudFront Functions, ACM, Route 53, WAF | SEC ● PERF ● COST ● SUS ● | ≈ 10 |
| 05 | [Containers on EKS](patterns/05-containers-eks/) | A production-shaped Kubernetes platform: hardened nodes, Pod Identity, Karpenter, ALB controller, Container Insights | EKS, managed node groups, Pod Identity, Karpenter, EBS CSI, CloudWatch | OPS ● SEC ● | ≈ 200 |

### Integration and data

| # | Pattern | What it teaches | Core services | Focus | Cost (dev) |
|---|---|---|---|---|---|
| 06 | [Event-driven architecture](patterns/06-event-driven-architecture/) | Decoupling producers and consumers with a bus, fan-out, filtering, replay, idempotent consumers and dead-letter queues | EventBridge (bus, archive, schema registry, Pipes), SNS, SQS, Lambda, DynamoDB | REL ● SUS ● | ≈ 15 |
| 07 | [Queue-based load leveling](patterns/07-queue-based-load-leveling/) | Absorbing bursts with a queue between an API and workers that scale on backlog per worker | API Gateway → SQS, Lambda, ECS Fargate, Application Auto Scaling, DynamoDB | REL ● PERF ● COST ● | ≈ 60 |
| 08 | [Real-time streaming](patterns/08-real-time-streaming/) | Clickstream ingestion at scale: shards, enhanced fan-out consumers, windowed aggregation, delivery to a queryable lake | Kinesis Data Streams, Lambda, Data Firehose, S3, Glue, Athena | PERF ● | ≈ 40 |
| 09 | [Batch processing](patterns/09-batch-processing/) | Scheduled bulk work on Spot containers with retries, per-item failure handling and a cost ceiling | AWS Batch on Fargate Spot, Step Functions, EventBridge Scheduler, S3 | COST ● SUS ● | ≈ 50 |
| 10 | [Data lake and analytics](patterns/10-data-lake-analytics/) | Ingest → store → catalog → transform → query: zones, Parquet, partitions, and two query engines | Data Firehose, S3, Glue (catalog, crawler, ETL), Step Functions, Athena, Redshift Serverless | SEC ● PERF ● COST ● SUS ● | ≈ 50 |
| 11 | [Saga orchestration and CQRS](patterns/11-saga-orchestration-cqrs/) | Distributed transactions without 2PC: compensations, idempotency, human approval, and a read model fed by change streams | Step Functions, Lambda, DynamoDB + Streams, API Gateway direct integrations, EventBridge | OPS ● REL ● | ≈ 10 |

### Resilience and disaster recovery

| # | Pattern | What it teaches | Core services | Focus | Cost (dev) |
|---|---|---|---|---|---|
| 12 | [DR: backup and restore](patterns/12-dr-backup-restore/) | The first rung of the DR ladder: tagged backups, cross-Region copies, immutable vaults, audited and test-restored | AWS Backup (plans, vaults, Vault Lock, Audit Manager, restore testing), S3 CRR, KMS | REL ● COST ● | ≈ 15 |
| 13 | [DR: pilot light](patterns/13-dr-pilot-light/) | Data live in a second Region, compute off; a runbook promotes the database and scales the fleet in minutes | Aurora Global Database, Auto Scaling at zero, Route 53 failover, SSM Automation, Secrets Manager replicas | REL ● COST ● | ≈ 260 (2 Regions) |
| 14 | [DR: warm standby](patterns/14-dr-warm-standby/) | A scaled-down live copy that is exercised continuously, with deterministic failover via ARC | Aurora Global Database, Auto Scaling, Route 53 ARC (optional), Synthetics, SSM Automation, EventBridge Scheduler | REL ● | ≈ 330 (2 Regions) |
| 15 | [Multi-Region active-active](patterns/15-multi-region-active-active/) | Both Regions serving reads and writes; consistency models, home-Region affinity, health-based routing | DynamoDB Global Tables, API Gateway, Lambda, Route 53 latency routing, Global Accelerator (optional) | REL ● PERF ● | ≈ 50 (2 Regions) |
| 16 | [Cell-based architecture](patterns/16-cell-based-architecture/) | Shrinking blast radius to 1/N with isolated cells, a thin router and deployment waves; shuffle-sharding math | API Gateway, Lambda, DynamoDB, KMS per cell, CloudWatch EMF | OPS ● REL ● | ≈ 25 |
| 17 | [Resilience testing](patterns/17-resilience-testing/) | Chaos engineering with guardrails: steady-state alarms as stop conditions, five experiments, game-day runbook | AWS FIS, CloudWatch Synthetics, SSM, ARC zonal autoshift, EventBridge Scheduler | OPS ● REL ● | ≈ 150 |

### Cross-cutting foundations

| # | Pattern | What it teaches | Core services | Focus | Cost (dev) |
|---|---|---|---|---|---|
| 18 | [Hub-and-spoke networking](patterns/18-hub-and-spoke-networking/) | Transit Gateway segmentation, centralised inspection and egress, hybrid DNS, DNS Firewall | Transit Gateway, Network Firewall, NAT, Route 53 Resolver, VPC endpoints | SEC ● REL ● | ≈ 400 |
| 19 | [Hybrid connectivity](patterns/19-hybrid-connectivity/) | Site-to-Site VPN with BGP, Direct Connect resiliency models, hybrid DNS in both directions | VPN, Transit Gateway, Direct Connect (documented), Route 53 Resolver endpoints | SEC ● REL ● PERF ● | ≈ 150 |
| 20 | [Security baseline](patterns/20-security-baseline/) | Account-level detective and preventive controls: audit trail, config rules, threat detection, guardrails and SCPs | CloudTrail, AWS Config, GuardDuty, Security Hub, IAM Access Analyzer, KMS, EventBridge | OPS ● SEC ● | ≈ 30 |
| 21 | [Observability stack](patterns/21-observability-stack/) | Logs, metrics, traces, synthetics and RUM wired into SLOs, burn-rate alarms and page/ticket routing | CloudWatch (Logs, alarms, Contributor Insights, Synthetics, RUM, Application Signals), X-Ray, Firehose, OAM | OPS ● REL ● | ≈ 35 |
| 22 | [Cost optimization](patterns/22-cost-optimization/) | The FinOps loop as code: budgets and anomaly detection, Spot fleets, schedules, storage tiering, waste metrics | Budgets, Cost Anomaly Detection, Config, Auto Scaling mixed instances, EventBridge Scheduler, S3 Intelligent-Tiering, DLM | OPS ● COST ● SUS ● | ≈ 60 |
| 23 | [CI/CD pipeline](patterns/23-ci-cd-pipeline/) | Reviewed infrastructure deployments, ECS blue/green and Lambda canary releases with automatic rollback | CodePipeline V2, CodeBuild, CodeDeploy, CodeConnections, ECR, GitHub OIDC (optional) | OPS ● SEC ● | ≈ 75 |
| 24 | [Caching strategies](patterns/24-caching-strategies/) | Caching at every layer: CDN, API stage cache, application cache-aside, DAX, RDS Proxy; TTLs, stampedes, invalidation | CloudFront, API Gateway caching, ElastiCache Serverless, DAX, RDS Proxy | PERF ● COST ● SUS ● | ≈ 120 |
| 25 | [Multi-tenant SaaS](patterns/25-multi-tenant-saas/) | Pooled tenancy with tenant-scoped IAM session policies, tiering, onboarding automation and metering | Cognito, API Gateway usage plans, Lambda + STS, DynamoDB, Step Functions, AppConfig, EventBridge | SEC ● REL ● COST ● | ≈ 25 |
| 26 | [Strangler fig migration](patterns/26-strangler-fig-migration/) | Incremental monolith decomposition: weighted routing, feature flags, CDC-based database migration | ALB weighted target groups, Lambda, AppConfig, DMS, RDS, DynamoDB, EventBridge | OPS ● REL ● | ≈ 160 |

### Specialised workloads

| # | Pattern | What it teaches | Core services | Focus | Cost (dev) |
|---|---|---|---|---|---|
| 27 | [Live video streaming](patterns/27-live-video-streaming/) | Encode, package and deliver a one-off event to a million viewers; redundancy, latency classes, the CDN egress bill | MediaLive, MediaPackage v2, CloudFront + OAC, EventBridge Scheduler | REL ● PERF ● COST ● | ≈ 10 idle |
| 28 | [Generative AI with RAG](patterns/28-genai-rag-bedrock/) | Question answering over your documents: ingestion, embeddings, retrieval, guardrails, citations, token economics | Bedrock (Knowledge Bases, Guardrails, Claude), S3 Vectors, Lambda, API Gateway, Cognito | SEC ● PERF ● COST ● | ≈ 15 + tokens |

## How a pattern is built

Every pattern has the same shape ([docs/conventions.md](docs/conventions.md) is the full style guide):

```
patterns/NN-pattern-name/
├── README.md                 # 18 sections, same order everywhere (TL;DR ... References)
├── cloudformation/
│   ├── 00-network.yaml       # Layers deploy in lexical order and destroy in reverse
│   ├── 10-security.yaml
│   ├── 20-data.yaml
│   ├── 30-compute.yaml
│   └── 50-observability.yaml
└── parameters/
    ├── dev/*.json            # Optional per-layer overrides
    └── prod/*.json           # Realistic prod values with REPLACE-... placeholders
```

* Layers talk to each other through CloudFormation exports named
  `${ProjectName}-${Environment}-<Thing>` (`VpcId`, `PrivateAppSubnetIds`, `KmsKeyArn`,
  `AlarmTopicArn`, `DbSecretArn`...). Because the names are shared across patterns, you can compose
  the network layer of one pattern with the data layer of another. Deploy patterns that share an
  account and Region under different `PROJECT_NAME`s so their exports do not collide.
* Every template declares `ProjectName` and `Environment`, tags every resource, encrypts everything
  at rest with a customer-managed key, has no SSH and no `0.0.0.0/0` except on public entry points,
  creates its log groups explicitly with retention, and puts a dead-letter queue behind every
  asynchronous consumer.
* `Environment=prod` flips the `IsProd` condition: Multi-AZ, third AZ and per-AZ NAT, deletion
  protection, snapshots on delete, WAF in block mode, 365-day retention.
* Observability layers ship alarms for every tier, one composite alarm to page on, a dashboard that
  reads like a request, and (where it fits) a Synthetics canary that probes from outside.

Deploy any single-Region pattern with the shared scripts:

```bash
scripts/deploy-pattern.sh patterns/03-microservices-ecs-fargate dev          # all layers
ONLY=30-services scripts/deploy-pattern.sh patterns/03-microservices-ecs-fargate dev   # one layer
scripts/deploy-pattern.sh patterns/01-three-tier-web-app prod RestrictToCloudFront=true  # override
scripts/destroy-pattern.sh patterns/03-microservices-ecs-fargate dev
```

Patterns 12-16 span two Regions or loop over cells and ship a `deploy.sh`/`destroy.sh` of their own.

## Well-Architected alignment

Each README has a "Well-Architected review" with one sub-heading per pillar that states the concrete
decision taken and the framework question it answers. The pillar guides in
[docs/well-architected/](docs/well-architected/) do the reverse: for every question they point at the
two to four patterns that illustrate it best.

| Pillar | Guide | Patterns that teach it best |
|---|---|---|
| Operational Excellence | [operational-excellence.md](docs/well-architected/operational-excellence.md) | 03, 05, 11, 16, 17, 20, 21, 22, 23, 26 |
| Security | [security.md](docs/well-architected/security.md) | 01, 04, 05, 10, 18, 19, 20, 23, 25, 28 |
| Reliability | [reliability.md](docs/well-architected/reliability.md) | 01, 03, 06, 07, 11, 12, 13, 14, 15, 16, 17, 18, 19, 21, 25, 26, 27 |
| Performance Efficiency | [performance-efficiency.md](docs/well-architected/performance-efficiency.md) | 01, 02, 04, 07, 08, 10, 15, 19, 24, 27, 28 |
| Cost Optimization | [cost-optimization.md](docs/well-architected/cost-optimization.md) | 02, 04, 07, 09, 10, 12, 13, 22, 24, 25, 28 |
| Sustainability | [sustainability.md](docs/well-architected/sustainability.md) | 02, 04, 06, 09, 10, 22, 24 |

The full question-id reference and the pattern/pillar matrix are in
[docs/well-architected/README.md](docs/well-architected/README.md).

## Documentation

| | |
|---|---|
| [Decision guides](docs/decision-guides/) | [Compute](docs/decision-guides/compute.md) · [Databases](docs/decision-guides/databases.md) · [Messaging and integration](docs/decision-guides/messaging-integration.md) · [Storage](docs/decision-guides/storage.md) · [Networking](docs/decision-guides/networking.md) · [Disaster recovery](docs/decision-guides/disaster-recovery.md) |
| [Playbooks](docs/playbooks/) | The universal troubleshooting framework plus 14 scenarios: [slow website](docs/playbooks/slow-website.md), [database connection errors](docs/playbooks/database-connection-errors.md), [DDoS and security event](docs/playbooks/ddos-security-event.md), [delayed ETL reports](docs/playbooks/delayed-etl-reports.md), [zero-downtime deployments](docs/playbooks/zero-downtime-deployments.md), [live event streaming](docs/playbooks/live-event-streaming.md), [clickstream analytics](docs/playbooks/clickstream-analytics.md) and more |
| [Glossary](docs/glossary.md) | About a hundred terms, from ABAC and blast radius to RPO, saga, shuffle sharding and X-Ray |
| [Conventions](docs/conventions.md) | The style guide every template and README follows |
| [Docs index](docs/README.md) | Everything above plus a suggested reading order for newcomers |

## Choosing a pattern

```mermaid
flowchart TD
    A[What are you building?] --> B{Request/response web app or API?}
    B -->|Spiky or low traffic| P02[02 Serverless web app]
    B -->|Steady traffic, need the OS| P01[01 Three-tier web app]
    B -->|Many teams, many services| C{Kubernetes ecosystem needed?}
    C -->|No| P03[03 Microservices on ECS Fargate]
    C -->|Yes| P05[05 Containers on EKS]
    B -->|Just files| P04[04 Static website with CDN]
    A --> D{Asynchronous work?}
    D -->|React to business events| P06[06 Event-driven]
    D -->|Smooth bursts to workers| P07[07 Queue-based load leveling]
    D -->|Continuous high-volume stream| P08[08 Real-time streaming]
    D -->|Scheduled bulk jobs| P09[09 Batch processing]
    D -->|Multi-step transaction| P11[11 Saga and CQRS]
    A --> E{Analytics over history?} --> P10[10 Data lake and analytics]
    A --> F{Survive a Region loss?}
    F -->|Hours RTO is fine| P12[12 Backup and restore]
    F -->|Tens of minutes| P13[13 Pilot light]
    F -->|Minutes| P14[14 Warm standby]
    F -->|Near zero| P15[15 Active-active]
    A --> G{Shrink blast radius / prove resilience?}
    G --> P16[16 Cells] & P17[17 Resilience testing]
    A --> H{Foundations for many workloads?}
    H --> P18[18 Hub-and-spoke] & P19[19 Hybrid] & P20[20 Security baseline] & P21[21 Observability] & P22[22 Cost] & P23[23 CI/CD]
```

## Repository layout

```
.
├── README.md                     # this file
├── CONTRIBUTING.md
├── LICENSE                       # MIT
├── Makefile                      # make lint | deploy | destroy | list
├── .cfnlintrc.yaml               # lint configuration (3 Regions, strict)
├── .github/workflows/lint.yml    # cfn-lint, shellcheck, relative-link check on every push
├── scripts/
│   ├── deploy-pattern.sh         # deploy all layers of a pattern in order
│   ├── destroy-pattern.sh        # delete them in reverse order
│   └── lint.sh                   # cfn-lint wrapper (creates .venv if needed)
├── docs/                         # conventions, Well-Architected guides, decision guides, playbooks, glossary
└── patterns/                     # 28 patterns, one directory each
```

## Contributing

Read [CONTRIBUTING.md](CONTRIBUTING.md) and [docs/conventions.md](docs/conventions.md). The bar for
a pattern: a newcomer can read it, deploy it, break it and watch it recover. Run `make lint` before
opening a pull request; CI runs the same checks.

## Disclaimer

These templates are reference implementations for learning and as starting points. Review IAM
policies, network exposure, retention periods and costs against your own requirements before using
them in production. Prices, quotas and service capabilities change; every pattern links to the
official AWS documentation so you can check the current values.

## License

[MIT](LICENSE)
