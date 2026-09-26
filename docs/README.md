# Documentation index

This directory holds everything in the repository that is not a deployable pattern: the
Well-Architected pillar guidance the patterns refer to, decision guides for choosing services,
operational playbooks for common incidents and design requests, a glossary, and the conventions that
every pattern follows. The patterns themselves live in [`../patterns/`](../patterns/).

## Contents

### Repository conventions

| Document | What it is |
|---|---|
| [conventions.md](conventions.md) | Directory layout, CloudFormation style guide, mandatory parameters, export names, security and reliability defaults, and the README outline every pattern follows. |
| [AGENT_BRIEF.md](AGENT_BRIEF.md) | The author brief used while writing the patterns: ground rules, the catalog of pattern directory names, and the definition of done. Useful as a contributor checklist. |

### Well-Architected Framework

| Document | What it is |
|---|---|
| [well-architected/README.md](well-architected/README.md) | Pillar index, the question ids (OPS, SEC, REL, PERF, COST, SUS) used in every pattern review, the pattern/pillar emphasis matrix, and how to run a review. |
| [well-architected/operational-excellence.md](well-architected/operational-excellence.md) | Running and improving systems: observability, deployment safety, readiness, event management, learning from incidents. |
| [well-architected/security.md](well-architected/security.md) | Identity and federation, defence in depth by layer, encryption (KMS, envelope, TLS termination choices), detection, incident response. |
| [well-architected/reliability.md](well-architected/reliability.md) | HA versus DR, RTO/RPO, the DR strategy ladder, static stability, fault isolation boundaries (AZ, Region, cell), quotas, backups, testing. |
| [well-architected/performance-efficiency.md](well-architected/performance-efficiency.md) | Selection by access pattern, caching layers, right-sizing and Graviton, purpose-built databases, networking at the edge, load testing. |
| [well-architected/cost-optimization.md](well-architected/cost-optimization.md) | The five cost levers, pricing models, tagging and attribution, data transfer, unit economics. |
| [well-architected/sustainability.md](well-architected/sustainability.md) | Region selection, aligning resources to demand, data lifecycle, efficient hardware and managed services, where sustainability and cost disagree. |

### Decision guides

| Document | What it is |
|---|---|
| [decision-guides/compute.md](decision-guides/compute.md) | EC2, ECS and EKS (with or without Fargate), Lambda, App Runner and Batch: comparison table, container versus VM, cold starts, cost shape, decision tree, when to switch. |
| [decision-guides/databases.md](decision-guides/databases.md) | Purpose-built databases: RDS, Aurora, DynamoDB, ElastiCache, MemoryDB, DocumentDB, Keyspaces, Neptune, Timestream, Redshift; scaling, resilience, consistency (ACID/BASE, CAP), multi-Region active-active support and design rules, decision tree. |
| [decision-guides/messaging-integration.md](decision-guides/messaging-integration.md) | SQS, SNS, EventBridge, Kinesis Data Streams, MSK, Step Functions and Amazon MQ compared on ordering, fan-out, retention, replay, throughput, filtering and cost; common compositions; decision tree. |
| [decision-guides/storage.md](decision-guides/storage.md) | S3 classes and lifecycle, EBS volume types, EFS and FSx, instance store, backup, data transfer costs, and a tiered-storage design method with fio. |
| [decision-guides/networking.md](decision-guides/networking.md) | VPC layout, CIDR planning, security groups versus NACLs, ALB/NLB/GWLB, Route 53 policies, CloudFront versus Global Accelerator, peering/Transit Gateway/PrivateLink/Cloud WAN, VPN versus Direct Connect, hybrid DNS, IPv6, MTU. |
| [decision-guides/disaster-recovery.md](decision-guides/disaster-recovery.md) | HA versus DR, RTO/RPO, the four strategies with cost and fit, per-service DR mechanisms, failover and failback runbook skeleton, testing cadence, common mistakes. |

### Playbooks

| Document | What it is |
|---|---|
| [playbooks/README.md](playbooks/README.md) | Index, the universal troubleshooting framework (work backwards from the customer, gather data, decompose into dimensions, isolate, mitigate and fix, communicate), communication during an incident, post-incident review template. |
| [playbooks/slow-website.md](playbooks/slow-website.md) | The inherited two-tier site that gets slower every month. |
| [playbooks/high-volume-web-app-design.md](playbooks/high-volume-web-app-design.md) | Designing a distributed web application for very high volume. |
| [playbooks/high-cpu-memory.md](playbooks/high-cpu-memory.md) | High CPU or memory on Linux and Windows: tools, diagnosis, prevention. |
| [playbooks/network-slowness.md](playbooks/network-slowness.md) | "The network is slow": scoping, tools, MTU and window size, flow logs, Reachability Analyzer. |
| [playbooks/storage-io-bottleneck.md](playbooks/storage-io-bottleneck.md) | I/O bottlenecks and tiered storage design with fio, EBS types, EFS modes, S3 lifecycle. |
| [playbooks/database-cluster-outage.md](playbooks/database-cluster-outage.md) | A database cluster is down: metrics, slow query log, failover verification, HA versus DR. |
| [playbooks/database-connection-errors.md](playbooks/database-connection-errors.md) | "Error establishing a database connection": credentials, network, DNS, connection limits, failover, RDS Proxy. |
| [playbooks/delayed-etl-reports.md](playbooks/delayed-etl-reports.md) | Late or missing reports: pipeline diagnosis, OLTP versus OLAP, star versus snowflake, columnar storage. |
| [playbooks/ddos-security-event.md](playbooks/ddos-security-event.md) | The 3 a.m. page: triage, mitigate, communicate, remediate; attack vectors and defence in depth. |
| [playbooks/security-at-scale.md](playbooks/security-at-scale.md) | Keys, software-defined networking, DNS redundancy, encryption cost, central logging, MFA, bastion alternatives, TLS termination. |
| [playbooks/live-event-streaming.md](playbooks/live-event-streaming.md) | Live video for a rare, massive event: origin versus edge, HLS/DASH, adaptive bitrate, DRM, redundancy. |
| [playbooks/zero-downtime-deployments.md](playbooks/zero-downtime-deployments.md) | Blue/green, canary, DNS switching, CI/CD, golden images, connection draining, schema changes. |
| [playbooks/migration-sizing.md](playbooks/migration-sizing.md) | Migration and sizing: discovery, the seven Rs, ownership, right-sizing, cross-team coordination. |
| [playbooks/clickstream-analytics.md](playbooks/clickstream-analytics.md) | Tracking a million-plus users: client to stream to lake to warehouse to dashboards. |

### Reference

| Document | What it is |
|---|---|
| [glossary.md](glossary.md) | About a hundred terms used across the repository, from ABAC to X-Ray, one or two sentences each. |

## Suggested reading order for newcomers

If you are new to AWS architecture, or new to this repository, this order builds the vocabulary before
the detail.

1. **Start with one pattern.** Read the [three-tier web app](../patterns/01-three-tier-web-app/) README
   end to end. It is the reference implementation: every other pattern reuses its layers, its style and
   its vocabulary. Keep the [glossary](glossary.md) open beside it.
2. **Learn the framework the reviews use.** Read the
   [Well-Architected index](well-architected/README.md) for the question ids, then
   [reliability](well-architected/reliability.md) and [security](well-architected/security.md), which
   carry most of the design decisions in the patterns. Come back for the other four pillars as they
   become relevant.
3. **Understand how services were chosen.** Read the [compute](decision-guides/compute.md) and
   [databases](decision-guides/databases.md) guides; they explain the two decisions every workload
   makes. Then [networking](decision-guides/networking.md), because every pattern starts with a VPC.
4. **Read the troubleshooting framework.** The [playbooks index](playbooks/README.md) teaches the
   sequence used in every incident. Then read [slow website](playbooks/slow-website.md) and
   [database connection errors](playbooks/database-connection-errors.md); they exercise the framework
   on the two most common problems.
5. **Go wide.** Pick the patterns that match your work and read them with the relevant decision guide:
   [serverless web app](../patterns/02-serverless-web-app/) with [compute](decision-guides/compute.md);
   [event-driven architecture](../patterns/06-event-driven-architecture/) and
   [queue-based load leveling](../patterns/07-queue-based-load-leveling/) with
   [messaging and integration](decision-guides/messaging-integration.md);
   the DR patterns [12](../patterns/12-dr-backup-restore/) to [15](../patterns/15-multi-region-active-active/)
   with [disaster recovery](decision-guides/disaster-recovery.md);
   [data lake and analytics](../patterns/10-data-lake-analytics/) with [storage](decision-guides/storage.md).
6. **Before you operate anything.** Read the remaining playbooks for the scenarios your workload can
   meet, and run the failure injection in the pattern's Validation section in a staging stack.
7. **Before you contribute.** Read [conventions.md](conventions.md) and [AGENT_BRIEF.md](AGENT_BRIEF.md);
   they are what reviewers will hold your pattern to.

## How the pieces reference each other

* Patterns link to pillar pages instead of repeating framework text, to decision guides for service
  selection, and to playbooks for operational scenarios.
* Pillar pages link back to the two to four patterns that best illustrate each question.
* Decision guides end with a decision tree and a list of the patterns that implement each branch.
* Playbooks end with the pattern that removes the class of problem and the monitoring that catches it.
* The glossary is the shared vocabulary; when a term is unfamiliar anywhere in the repository, it should
  be there.
