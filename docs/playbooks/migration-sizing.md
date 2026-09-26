# Playbook: migration, deployment and sizing

`Dimensions: all` · `Long-term fix: patterns 26, 01, 19, 22` · Back to the [playbook index](README.md).

## Symptom

An environment must be migrated (from a data centre, another cloud or an old AWS account) or a new one
deployed, and someone has to decide how big to make it. Afterwards the question is usually "did we size
it right, and how did we know?". Under-sizing causes launch-day incidents; over-sizing is the most common
reason cloud bills disappoint.

## What is really being asked

Can you run a migration as a data-driven project: gather the facts about the existing workload, choose a
migration strategy per component, size from measurements rather than from the old hardware, keep clear
ownership across the teams involved (application, database, network, security, finance), and then
right-size continuously after cut-over instead of once?

## Data to collect first

Discovery is most of the work. For each application and server:

| Data | Why | How |
|---|---|---|
| Inventory: servers, OS, versions, databases, dependencies between them | Wave planning; nothing moves alone | AWS Application Discovery Service (agent or agentless), CMDB exports, network flow analysis |
| Utilisation over at least four weeks including a month end: CPU p95, memory p95, disk IOPS and throughput, network | Right-size from actual use, not from the box | Discovery Service agent, existing monitoring, `sar`/PerfMon exports; Migration Evaluator for a business case |
| Storage: capacity used, growth rate, I/O pattern, backup size and window | Volume types, S3 tiers, transfer time | `df`, database size queries, backup catalogues |
| Data gravity: how much data must move, how fast it changes, acceptable cut-over window | Transfer method (online replication, Snowball, DataSync, DMS) | Byte counts and change rates |
| Licences | Some are per core or tied to hardware; BYOL vs licence-included | Procurement, vendor terms |
| Network: bandwidth to AWS, latency requirements between components, IP dependencies | Direct Connect or VPN sizing; what breaks if IPs change | Network team, flow logs, hard-coded IPs in configuration |
| Compliance and data residency | Region choice, encryption, audit | Security and legal |
| Business: peak seasons, SLA, RTO/RPO, cost targets | Sizing headroom, DR strategy, budget | Owners |

```bash
# Application Discovery Service: what did the agents find?
aws discovery describe-configurations --configuration-ids d-server-0123456789abcdef
aws discovery list-configurations --configuration-type SERVER --max-results 100
# Migration Hub: wave status
aws mgh list-migration-tasks --progress-update-stream my-stream
# Post-migration: what does the fleet actually use?
aws compute-optimizer get-ec2-instance-recommendations --query 'instanceRecommendations[].[instanceArn,currentInstanceType,finding,recommendationOptions[0].instanceType,recommendationOptions[0].savingsOpportunity.estimatedMonthlySavings.value]' --output table
aws compute-optimizer get-ebs-volume-recommendations --query 'volumeRecommendations[].[volumeArn,finding,volumeRecommendationOptions[0].configuration.volumeType]' --output table
aws ce get-cost-and-usage --time-period Start=2025-06-01,End=2025-07-01 --granularity MONTHLY --metrics UnblendedCost --group-by Type=TAG,Key=Project
```

## Choose a strategy per component: the seven Rs

| Strategy | What it means | When | Effort |
|---|---|---|---|
| **Retire** | Turn it off; nobody uses it | Discovery shows no traffic or no owner | Lowest |
| **Retain** | Leave it where it is for now | Not ready, regulated, or being replaced soon | None |
| **Rehost** (lift and shift) | Move the server as is to EC2 | Fast exit from a data centre; time pressure; legacy applications | Low; AWS Application Migration Service (MGN) replicates the server and launches it |
| **Relocate** | Move VMware or containers without changing them | VMware Cloud on AWS; Kubernetes to EKS | Low |
| **Replatform** (lift, tinker and shift) | Small changes to use managed services | Database to RDS; web tier to a load balancer and Auto Scaling; files to EFS or S3 | Medium; the [three-tier web app](../../patterns/01-three-tier-web-app/) is the typical target |
| **Repurchase** | Replace with SaaS | Commodity systems (mail, CRM, HR) | Medium (data migration) |
| **Refactor / re-architect** | Rewrite for the cloud | Business-critical, changing often, scaling badly; do it incrementally with the [strangler fig](../../patterns/26-strangler-fig-migration/) | High |

Most programmes mix them: rehost the long tail quickly to close the data centre, replatform the
databases to RDS, and refactor the two applications that carry the business.

## Dimensions to check when sizing

| Dimension | Sizing input | Guidance |
|---|---|---|
| Network | Bandwidth for the migration and for steady state; latency between tiers if some stay on premises | Direct Connect for large volumes and hybrid steady state; VPN for small or temporary; DataSync or Snowball for bulk data; see [hybrid connectivity](../../patterns/19-hybrid-connectivity/) |
| Compute | p95 CPU and memory, not peak of peaks; growth; burst profile | Pick the family by profile (compute, memory, general), Graviton where possible, one size smaller than the old box plus Auto Scaling; burstable for low duty cycle |
| Storage | Used capacity plus growth; IOPS and throughput measured; hot/warm/cold split | gp3 sized for IOPS not capacity; S3 with lifecycle for files and backups; instance store only for scratch; see [storage guide](../decision-guides/storage.md) |
| Database | Connections, IOPS, memory for the buffer pool, read/write ratio, engine version compatibility | RDS or Aurora one class larger than measured for the cut-over week, then right-size; read replicas for reporting; DMS for online migration with CDC; Schema Conversion Tool for engine changes |
| Operating system | Supported versions on AWS; agents; licensing | Upgrade before or during; SSM agent and CloudWatch agent in the image |
| Application | Hard-coded IPs and hostnames, local state, clock or locale assumptions, third-party callbacks allowlisted by IP | Parameterise; move state out; use Elastic IPs or NAT with fixed addresses for callbacks |
| Operations | Monitoring, backup, patching, access | Replace with CloudWatch, AWS Backup, Patch Manager, Session Manager from day one |

Sizing rules of thumb: size for p95 with 30% headroom, then let Auto Scaling handle the rest; never
copy the on-premises core count (servers there were sized for a five-year peak); run a load test at
expected peak in the new environment before cut-over; plan to right-size at two weeks and at two
months.

## Ownership and cross-team coordination

A migration touches every team. Make ownership explicit:

* **Programme owner** holds the wave plan, the cut-over calendar and the risk register.
* **Application owners** own functional testing and the go/no-go for their application.
* **Database team** owns replication, cut-over and rollback of data.
* **Network team** owns connectivity, DNS changes, firewall rules and IP allowlists with partners.
* **Security** owns account baseline, IAM, encryption and the compliance sign-off.
* **Finance/FinOps** owns the budget, tagging standard and the post-migration cost review.
* **Operations** owns monitoring, backup, patching and the runbooks before the first workload lands.

Each wave has a runbook: pre-checks, replication status, cut-over steps with timings, verification
tests, rollback criteria and steps, communication plan. A rollback path that has not been tested is not
a rollback path.

## Likely failure points

| Failure | Cause | Prevention |
|---|---|---|
| Launch-day saturation | Sized from averages or from one quiet week | Four weeks of data including peaks; load test; Auto Scaling |
| Bill 2-3x the estimate | Copied on-premises sizes; no scheduling; data transfer ignored | Right-size from p95; schedule non-prod; model egress and NAT; tags and budgets from day one |
| Application breaks after cut-over | Hard-coded IPs, DNS TTLs, time zone, locale, missing dependency | Discovery of dependencies; parameterised configuration; TTL lowered days before |
| Data loss or drift at cut-over | Replication lag not zero; writes continued on the source | Freeze writes; verify lag; reconcile row counts; keep the source read-only until verified |
| Nobody owns the problem at 2 a.m. | Ownership unclear across teams | RACI per wave; one incident commander per cut-over |
| Security regression | Rehosted servers with public IPs and open ports "like before" | Landing zone baseline first ([security baseline](../../patterns/20-security-baseline/)); no direct public exposure |
| Licence surprise | Per-core licences on large instances | Licence Manager; dedicated hosts where required; right-size before licensing |

## Short-term (cut-over) and long-term (optimise)

Short term: rehost or replatform in waves with MGN and DMS, one size larger than measured, monitoring
and backups in place before traffic, low DNS TTLs, a tested rollback, hypercare for two weeks.

Long term: right-size with Compute Optimizer at two weeks and two months, buy Savings Plans after the
shape stabilises (not before), move the long tail to the [cost optimization](../../patterns/22-cost-optimization/)
practices (schedules, Spot, storage tiering), then refactor the applications that matter with the
[strangler fig migration](../../patterns/26-strangler-fig-migration/) toward the
[three-tier web app](../../patterns/01-three-tier-web-app/), containers or serverless as fits.

## Automation and monitoring to add

* Tags (`Project`, `Environment`, `Owner`, `Wave`, `CostCenter`) enforced by SCP or Config from the
  first resource; budgets per wave.
* CloudWatch agent in every image; dashboards per application before cut-over; alarms on CPU, memory,
  disk, 5xx and latency.
* Compute Optimizer and Trusted Advisor reviews on a calendar; findings turned into tickets.
* DMS `CDCLatencySource/Target` and MGN replication lag alarms during the migration.
* Post-migration cost report comparing estimate versus actual per application; unit cost where possible.
* A retrospective per wave feeding the next wave's runbook.

## Level-of-depth notes

* **Basic:** Copies the servers with the same sizes and hopes.
* **Solid:** Runs discovery, measures utilisation, chooses a strategy per component, sizes from p95
  with headroom, sets ownership, tests and cuts over in waves with a rollback plan.
* **Expert:** Adds the business case (Migration Evaluator), load testing before cut-over, DMS with CDC
  for near-zero-downtime database moves, a landing zone before the first workload, right-sizing and
  commitment purchases timed after stabilisation, unit-cost tracking, and a plan that turns rehosted
  systems into managed and modern ones incrementally.
