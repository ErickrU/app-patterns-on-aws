# 22. Cost optimization toolkit

`Pillars: Cost Optimization · Operational Excellence · Sustainability` · `Complexity: medium` · `Cost tier: $ (dev ≈ USD 60/month, prod ≈ USD 420/month; the toolkit itself ≈ USD 10)`

Cost optimization is not a project, it is a loop: see where the money goes, act on the biggest
lever, put a guardrail in place so the problem does not come back. This pattern deploys one
concrete instance of every part of that loop, on top of a small sample workload (a Spot fleet, a
database, a bucket, a table) so the levers can be watched working.

## TL;DR

* **Visibility:** Cost Anomaly Detection, three kinds of AWS Budget (cost, environment by tag,
  usage in hours), a Cost Category that maps tags to teams, the classic `EstimatedCharges` alarm,
  an optional CUR 2.0 data export for Athena chargeback, and a dashboard with billing metrics,
  Spot share, storage classes and live waste counters.
* **Governance:** an AWS Config recorder limited to cost-relevant resource types, a required-tags
  rule (Project, Environment, Owner, CostCenter), rules for unattached volumes, long-stopped
  instances, idle Elastic IPs and buckets without lifecycle, and an optional Budgets *action* that
  attaches a deny policy to the developer role when the dev budget is exhausted.
* **Compute:** an Auto Scaling group with a mixed instances policy (on-demand base + Spot,
  price-capacity-optimized over eight Graviton types, capacity rebalancing, a 2-minute
  interruption handler), office-hours scheduled scaling, and EventBridge Scheduler stopping and
  starting the RDS instance at night with SDK universal targets: no Lambda.
* **Storage and data:** S3 Intelligent-Tiering with archive tiers plus lifecycle rules by prefix
  and by tag, Storage Lens, Data Lifecycle Manager snapshots with retention, Infrequent Access log
  groups with retention, DynamoDB on-demand in dev and provisioned with auto scaling in prod, and
  free gateway endpoints so S3 and DynamoDB traffic never touches the NAT gateway.
* Everything is tagged with the four cost allocation tags; the README explains the FinOps loop,
  the five levers, unit economics, commitments (Savings Plans vs Reserved Instances vs Spot),
  decommissioning and where each pattern in this repository makes a cost trade-off.

## Problem and context

The bill arrives once a month and nobody can explain it. Engineers spin up environments and forget
them; a load test runs for a weekend; a NAT gateway quietly moves ten terabytes to S3; a database
sized for Black Friday runs all year; snapshots of volumes deleted two years ago are still billed.
Finance asks which team spent what and the answer is "it depends how you count". Nobody owns
cost, so nobody optimises it, so the bill grows 30% a year while traffic grows 10%.

FinOps names the fix: give engineers cost visibility in near real time, make cost a non-functional
requirement like latency, and put guardrails in place so waste is caught by a machine, not by an
invoice. AWS provides the tooling (Budgets, Cost Explorer, Anomaly Detection, Cost Categories,
Compute Optimizer, Trusted Advisor, Storage Lens, the Cost and Usage Report); this pattern shows
how to wire it into a deployable, repeatable baseline, and pairs each tool with the architectural
lever it informs.

## When to use it / when not to use it

Use it when:

* Your monthly AWS bill is above a few thousand dollars and nobody can attribute it by team or
  environment.
* Non-production environments run 24x7 although engineers work 8x5.
* Steady-state workloads run on-demand with no commitments, or fault-tolerant workloads run
  without Spot.
* You want a starting point for a FinOps practice in a single account before scaling it to an
  AWS Organization.

Do not use it when:

* You have an organisation-wide FinOps platform already (Cloud Intelligence Dashboards, a
  third-party tool): keep the compute and storage layers as reference implementations, skip the
  governance layer to avoid duplicate budgets and rules.
* The account is a Control Tower / landing-zone member account with AWS Config already recording:
  deploy layer 00 with `ConfigSetup=rules` (do not create a second recorder).
* The workload is latency-critical and stateful with no tolerance for interruption: Spot is not for
  it (Savings Plans are); the rest of the toolkit still applies.

## Architecture

```mermaid
flowchart TB
    subgraph Visibility["Visibility (layer 00 + 30)"]
        CE[Cost Explorer /<br/>Cost Anomaly Detection<br/>per-service monitor]
        BUD[AWS Budgets<br/>cost 80/100/forecast<br/>environment by tag - usage hours]
        CC[Cost Category<br/>Owner tag -> team]
        CUR[(CUR 2.0 data export<br/>Parquet in S3 - Athena)]
        DASH[Cost dashboard<br/>billing, Spot share,<br/>storage classes, waste]
        INV[Inventory function<br/>hourly waste metrics]
    end

    subgraph Governance["Governance (layer 00)"]
        CFG[AWS Config recorder<br/>cost-relevant types only]
        RULES[Rules: required tags,<br/>EIP attached, volume in use,<br/>stopped instance, S3 lifecycle]
        ACT[Budget action<br/>deny policy on developer role]
        BILL[EstimatedCharges alarm<br/>us-east-1]
    end

    subgraph Compute["Compute levers (layer 10)"]
        VPC[VPC 2 AZs - 1 NAT in dev<br/>S3 + DynamoDB gateway endpoints]
        ASG[Auto Scaling group<br/>on-demand base + Spot<br/>8 Graviton types, rebalancing]
        SCHED1[Scheduled actions<br/>07:00 up / 20:00 down Mon-Fri]
        RDS[(RDS MySQL<br/>t4g.micro dev / m7g.large prod)]
        SCHED2[EventBridge Scheduler<br/>rds:stopDBInstance / startDBInstance]
    end

    subgraph Storage["Storage levers (layer 20)"]
        S3[(S3 bucket<br/>Intelligent-Tiering + archive tiers<br/>lifecycle by prefix and tag)]
        LENS[S3 Storage Lens]
        DLM[Data Lifecycle Manager<br/>daily snapshots, retain 7/30]
        DDB[(DynamoDB<br/>on-demand dev / provisioned + autoscaling prod)]
        LOGS[Log group<br/>Infrequent Access, retention]
    end

    TOPIC[SNS FinOps topic<br/>e-mail / chat / tickets]
    BUD --> TOPIC
    CE --> TOPIC
    BILL --> TOPIC
    RULES -->|EventBridge NON_COMPLIANT| TOPIC
    INV --> DASH
    INV -->|waste alarms| TOPIC
    BUD -->|100% of dev budget| ACT
    CFG --> RULES
    SCHED1 --> ASG
    SCHED2 --> RDS
    ASG --> VPC
    RDS --> VPC
    DLM -.->|volumes tagged Backup=daily| ASG
    LENS -.-> S3
```

## Components

| Service | Role in this pattern | Why this service | Alternatives |
|---|---|---|---|
| AWS Budgets | Monthly cost budget (80% actual, 100% actual, 100% forecast), environment budget filtered by the `Environment` tag, EC2 running-hours usage budget; optional budget action. | The only AWS tool that can *act* (attach an IAM/SCP policy, stop instances) when a threshold is crossed; free for the first two budgets, USD 0.02/day after. | Billing alarms (metric only, slow), third-party FinOps tools. |
| AWS Cost Anomaly Detection | One DIMENSIONAL monitor per service; immediate SNS alerts above USD 50 or 20% of expected spend. | Machine learning finds spend that changes shape days before a budget would; free. | Cost Explorer daily review (human, slow). |
| AWS Cost Categories | Maps `Owner` tag values and shared services to teams, default `unallocated`. | A billing-side dimension that Cost Explorer, Budgets and the CUR all understand; the "unallocated" bucket is the KPI of tagging hygiene. | Tag-only reporting (breaks on untaggable resources). |
| Amazon CloudWatch (billing) | `EstimatedCharges` alarm (us-east-1) and the cost dashboard; waste metrics from the inventory function. | Metrics make cost composable with the rest of the observability stack. | Budgets only. |
| AWS Config | Recorder restricted to nine resource types; rules `REQUIRED_TAGS`, `EIP_ATTACHED`, `EC2_VOLUME_INUSE_CHECK`, `EC2_STOPPED_INSTANCE`, `S3_LIFECYCLE_POLICY_CHECK`; non-compliance events to SNS. | Continuous evaluation with a compliance timeline; the tagging rule is the foundation of every chargeback report. | Tag policies in AWS Organizations (prevent, do not detect), custom scripts. |
| AWS Billing and Cost Management Data Exports | Optional CUR 2.0 export (hourly, resource ids, Parquet) to S3 with a lifecycle rule. | Line-item truth for chargeback, Athena SQL, QuickSight or the Cloud Intelligence Dashboards. | Cost Explorer API (aggregated, 13 months). |
| Amazon EC2 Auto Scaling | Mixed instances policy: on-demand base + Spot, `price-capacity-optimized`, eight Graviton types with weights, capacity rebalancing, target tracking, scheduled actions for office hours. | The one place where elasticity, pricing model and instance diversification are configured together. | EC2 Fleet / Spot Fleet (no scaling policies), Karpenter on EKS. |
| Amazon EventBridge Scheduler | Cron schedules that call `rds:StopDBInstance` / `rds:StartDBInstance` directly (universal targets). | No Lambda to write or patch; time zone aware; retries built in. | Lambda + EventBridge rule (more code), Instance Scheduler on AWS solution (multi-account). |
| Amazon RDS for MySQL | The sample database: t4g.micro single-AZ in dev, m7g.large Multi-AZ in prod, storage autoscaling, stopped at night in non-prod. | Shows the database levers: Graviton, right-sizing by environment, stop/start, storage autoscaling. | Aurora Serverless v2 (scales to a fraction of an instance, cannot be stopped but can idle at 0.5 ACU). |
| Amazon S3 | Bucket with Intelligent-Tiering archive tiers, lifecycle rules by prefix and by tag, housekeeping for versions and multipart uploads; Storage Lens configuration. | Storage class choice is the single biggest S3 lever; Storage Lens shows where the bytes are. | Manual `aws s3` audits. |
| Amazon Data Lifecycle Manager | Daily snapshots of volumes tagged `Backup=daily`, retain 7 (dev) / 30 (prod), tags copied. | Snapshots with a retain count can never become orphans; free service. | AWS Backup (cross-service, vaults, compliance), cron scripts. |
| Amazon DynamoDB | `PAY_PER_REQUEST` in dev, `PROVISIONED` with target-tracking auto scaling (70%) in prod, TTL, gateway endpoint. | The two capacity modes are the DynamoDB pricing lesson: on-demand for unknown or spiky, provisioned for predictable. | On-demand everywhere (simplest, up to 6x the price at steady load). |
| Amazon CloudWatch Logs | Infrequent Access log group class with retention. | Retention and log class are the two log cost levers; IA halves ingestion for query-only logs. | Standard class everywhere. |
| AWS Lambda | Hourly inventory function publishing Spot/on-demand counts, stopped instances, unattached volumes, idle IPv4, gp2 volumes, estimated waste. | Describe APIs are free; a few lines of Python turn them into metrics, alarms and a dashboard. | Trusted Advisor (Business/Enterprise Support), Compute Optimizer (recommendations, not counters). |
| Amazon SNS | FinOps topic receiving budgets, anomalies, billing alarm, Config non-compliance and waste alarms. | One channel for the weekly review. | Separate channels per tool. |
| AWS KMS | CMK for the topic, the database, the bucket, the table and log groups. | Encryption everywhere is a convention of this repository; Budgets and Anomaly Detection need the key policy statements shown in layer 00. | AWS-managed keys. |

## Request and data flow

This pattern has no user-facing request path; the flows are the FinOps loop:

1. **Tag at creation.** Every resource in layers 10-20 carries `Project`, `Environment`, `Owner`,
   `CostCenter`. The Config rule flags anything that does not (within minutes of creation).
2. **Meter.** AWS meters usage; Cost Explorer and the CUR receive it with a 24-hour delay; the
   `EstimatedCharges` metric refreshes several times a day; Anomaly Detection evaluates daily
   spend per service.
3. **Detect.** Budgets compare actual and forecast spend with the limits; Anomaly Detection
   compares with the model; the inventory function counts waste hourly; Config rules evaluate on
   change and every 24 hours. All notifications land on the FinOps topic.
4. **Act automatically where safe.** Scheduled actions and Scheduler stop non-prod compute and the
   database outside office hours; Auto Scaling replaces on-demand with Spot within the policy and
   rebalances before interruptions; S3 tiers objects; DLM expires snapshots; TTL deletes items; the
   optional budget action denies new expensive resources when the dev budget is spent.
5. **Act manually where judgement is needed.** The weekly review (text widget on the dashboard)
   walks through Cost Explorer by Cost Category, Compute Optimizer, Trusted Advisor, Savings Plans
   coverage/utilization and the open tickets, and closes the loop with a change to the templates.
6. **Report.** The CUR export feeds Athena/QuickSight for chargeback by Cost Category; the
   `unallocated` value trends towards zero as tagging improves.

## Well-Architected review

### Cost Optimization

* **COST 1 (cloud financial management):** a FinOps topic with an owner, budgets with forecast
  alerts, a Cost Category for team attribution and a dashboard reviewed weekly are the minimum
  practice; the CUR export is the foundation for anything more sophisticated.
* **COST 2 (govern usage):** required-tags Config rule, Budgets action that denies expensive
  resource creation in dev when the budget is exhausted (the SCP variant does the same
  organisation-wide), waste rules for volumes, IPs, stopped instances and untiered buckets.
* **COST 3 (monitor cost and usage):** Cost Anomaly Detection, three budget types, billing alarm,
  hourly waste metrics; the Environment tag makes per-environment budgets possible once activated
  as a cost allocation tag.
* **COST 4 (decommission):** stopped-instance rule, unattached-volume rule and alarm, idle
  database alarm, DLM retention, TTL, lifecycle expiry. Decommissioning is automated where a
  machine can decide and ticketed where a human must.
* **COST 5 / COST 6 (service and resource selection):** Graviton everywhere (EC2, RDS), gp3 not
  gp2, t4g in dev, DynamoDB on-demand in dev; Compute Optimizer for right-sizing after two weeks
  of metrics.
* **COST 7 (pricing models):** Spot for interruption-tolerant capacity with diversification and
  rebalancing; the on-demand base is the candidate for a Compute Savings Plan; RDS Reserved
  Instances for the prod database. The decision table below.
* **COST 8 (data transfer):** gateway endpoints for S3 and DynamoDB, a NAT data-processing alarm,
  a single NAT in dev; cross-AZ traffic explained.
* **COST 9 (manage demand and supply):** target tracking, scheduled scaling, RDS stop/start,
  DynamoDB auto scaling: capacity follows demand and the clock.
* **COST 10 / COST 11 (evaluate new services and effort):** the toolkit costs about USD 10/month;
  every lever here is configuration, not code, so the effort is small and the review cadence
  (weekly) keeps it that way.

### Operational Excellence

* **OPS 4 / OPS 8 (observability):** cost is a first-class signal on a dashboard next to
  utilisation, and waste is a metric with an alarm, not a quarterly audit.
* **OPS 6 (deployment risk):** scheduled scale-in and database stop are declared in templates
  and visible in change sets; the on-demand base protects prod from Spot interruptions.

### Sustainability

* **SUS 2 (align to demand):** office-hours schedules turn off 61% of non-prod compute hours;
  target tracking and Spot use spare capacity that would otherwise sit idle in AWS data centres.
* **SUS 4 (data management):** Intelligent-Tiering, lifecycle expiry, snapshot retention, TTL and
  log retention keep only the data that has a use.
* **SUS 5 (hardware):** Graviton instances and database classes use up to 60% less energy for the
  same work (AWS figures). Cheaper and greener are the same lever.

### Security

* **SEC 3 (permissions):** the Budgets action role can only attach and detach one specific policy
  to one specific role; the Scheduler role can only stop and start one database; the inventory
  function can only describe and publish to one namespace.
* **SEC 8 (data at rest):** CMK on the topic, database, bucket, table and logs; Config and CUR
  buckets use SSE-S3 (the delivery services write with their own credentials) with TLS-only
  policies.
* **SEC 6 (compute):** IMDSv2, encrypted gp3 root volumes, SSM Session Manager, no inbound rules.

### Reliability

* **REL 7 (adapt to demand):** target tracking plus a mixed fleet; `CapacityRebalance` replaces
  Spot capacity proactively; `OnDemandBaseCapacity` guarantees a floor in prod.
* **REL 9 (backups):** DLM snapshots, RDS automated backups (7/35 days), DynamoDB point-in-time
  recovery in prod, S3 versioning.
* **REL 8 (change):** stop/start schedules retry with a maximum event age; the environment budget
  action denies creation, never deletes.

### Performance Efficiency

* **PERF 2 (compute selection):** the mixed instances policy spans compute-, general- and
  memory-optimised Graviton families of two generations; weights let larger types count as two.
* **PERF 3 (data):** gp3 IOPS independent of size, DynamoDB auto scaling targets 70% utilisation
  so bursts have headroom.

## Failure modes and resilience

| Failure | Blast radius | Detection | Mitigation (built in) |
|---|---|---|---|
| Spot capacity reclaimed | One instance at a time, 2-minute notice | Interruption warning on EventBridge (FinOps topic), `spot-drain` log line | Rebalance recommendation launches a replacement early; diversification over 16 pools; on-demand base in prod; the handler drains work |
| No Spot capacity in any pool | Scale-out stalls | `GroupDesiredCapacity` > `GroupInServiceInstances` on the dashboard, target tracking alarms | `price-capacity-optimized` falls back to other pools; raise `OnDemandPercentageAboveBaseCapacity` or add types; Auto Scaling retries |
| Scheduled scale-in during an evening incident | Non-prod only | Someone notices dev is off | Non-prod by design; `aws autoscaling set-desired-capacity` overrides until the next schedule |
| RDS stop fails (instance modifying, Multi-AZ conversion) | Database keeps running (costs) | Scheduler retries 5 times over an hour; failures visible in Scheduler metrics | `RetryPolicy`; the morning start is idempotent |
| RDS auto-restarts after 7 days stopped | Costs resume | Idle-database alarm, `DatabaseConnections` = 0 | Weekday start/stop schedule cycles it before the 7-day limit; alarm tickets a truly abandoned database |
| Budget action locks out developers | dev environment creation blocked | Budgets notification on the topic | Existing resources keep running; detach the policy (`aws budgets execute-budget-action --execution-type REVERSE_ACTION`) or wait for the next period |
| Tag missing at creation | Cost lands in `unallocated` | `REQUIRED_TAGS` non-compliance event to SNS | Tag propagation from launch templates and ASG; Cost Category default value shows the gap |
| Cost Anomaly Detection false positive | A notification | Anomaly summary with root cause candidates | Thresholds (absolute OR percentage) tune sensitivity; mark as expected in the console |
| Intelligent-Tiering monitoring fee on tiny objects | Small overhead | Storage Lens object count by class | Lifecycle rule excludes objects under 128 KB; use `STANDARD_IA` for known-cold data |
| NAT data processing spike | Bill | NAT GB/day alarm | Gateway endpoints already remove S3/DynamoDB; add interface endpoints for the service found in flow logs |
| Config recorder already exists | Layer 00 deployment fails | CloudFormation error | Deploy with `ConfigSetup=rules` |
| AWS Config cost from recording | Bill | AWSConfig on the by-service widget | Recorder limited to nine resource types; no global resources |

Recovery objectives: this pattern's stateful parts (RDS, DynamoDB, S3) keep the repository's
defaults (RDS PITR 7/35 days, DynamoDB PITR in prod, S3 versioning), so **RPO ≤ 5 minutes** for the
database and **RTO ≈ 30 minutes** for a restore. The FinOps tooling itself is stateless
configuration and redeploys in minutes.

## Scaling and performance

* **Fleet.** Capacity units, not instances: a `c7g.xlarge` counts 2. Target tracking on CPU 60%
  scales the units; Auto Scaling picks the cheapest pools with the most spare capacity. Add
  instance types generously (10-15 is normal for Spot-heavy fleets) and keep them within one
  performance class so the application does not care which one it lands on. For containers, the
  same policy applies to ECS capacity providers and to Karpenter node pools on EKS.
* **Attribute-based selection.** Replace the `Overrides` list with `InstanceRequirements`
  (`VCpuCount`, `MemoryMiB`, `CpuManufacturers: [amazon-web-services]`) to include every matching
  type, including families launched after the template was written.
* **Database.** Right-size from Performance Insights and Compute Optimizer after two weeks;
  storage autoscaling covers growth; move bursty non-prod databases to Aurora Serverless v2.
* **DynamoDB.** On-demand handles any spike up to twice the previous peak instantly; provisioned
  auto scaling needs minutes to react, so target 70% and set `MaxCapacity` to the real peak.
* **S3.** Intelligent-Tiering costs USD 0.0025 per 1,000 objects monitored per month: negligible
  for large objects, meaningful for millions of tiny ones (use lifecycle rules for those).
* **Inventory function.** Describe calls are paginated; an account with tens of thousands of
  volumes takes seconds. Publish per-Region if you run the function in several Regions.

## Security controls

| Layer | Control |
|---|---|
| Identity | Developer role requires MFA; Budgets action role limited to attach/detach one policy on one role; Scheduler role limited to stop/start one DB ARN; DLM and Config use AWS managed service-role policies; inventory function scoped to Describe + one metric namespace |
| Network | No inbound rules on instances (SSM only); database reachable from the worker security group only; no internet route from the private subnets except via NAT; gateway endpoints keep S3/DynamoDB traffic private |
| Compute | IMDSv2 required, hop limit 1; encrypted gp3 root volumes with the CMK; latest AL2023 arm64 AMI resolved at deploy time |
| Data | RDS encrypted with the CMK, password managed by Secrets Manager, not public, deletion protection in prod; DynamoDB SSE-KMS, PITR and deletion protection in prod; S3 SSE-KMS with bucket keys, versioning, TLS-only policy, block public access |
| Governance | Config compliance timeline for tags and waste; Budgets action as a spend guardrail; all topics encrypted with the CMK and restricted to the publishing services of this account |
| Audit | Config history in a versioned bucket (1-2 years), CUR export versioned, inventory function logs in JSON |

Not included (see [security baseline](../20-security-baseline/)): organisation-wide tag policies
and SCPs (the org-level version of the required-tags rule and the budget action), GuardDuty and
Security Hub.

## Cost model

Indicative monthly cost in `us-east-1`, on-demand pricing unless noted, for the sample workload as
shipped. Two numbers matter: what the toolkit costs, and what the sample workload costs *with and
without* the levers.

| Component | dev (as shipped) | prod (as shipped) | Without the levers |
|---|---|---|---|
| EC2 fleet | 1 x m7g.large-class Spot (~70% off) x 65 h/week ≈ 8 | 2 on-demand + ~2 Spot m7g.large ≈ 120 + 50 = 170 | dev 24x7 on-demand ≈ 60; prod 4 on-demand ≈ 240 |
| NAT gateway | 1 x 32 + data | 2 x 32 + data ≈ 70 | Same; endpoints remove S3/DynamoDB GB from the data line |
| RDS for MySQL | db.t4g.micro ≈ 13 x 65/168 h ≈ 5 + 20 GB gp3 ≈ 2 | db.m7g.large Multi-AZ ≈ 260 + storage ≈ 10 + backups | dev 24x7 ≈ 15; prod with a 1-year no-upfront RI ≈ 165 |
| DynamoDB | on-demand, idle ≈ 0 | provisioned 10 RCU/WCU auto scaling ≈ 6 + storage | on-demand at steady 50 req/s ≈ 25 |
| S3 data bucket | ≈ 1 | 1 TB tiered ≈ 12 (vs 23 all Standard) + IT monitoring | 23 |
| EBS snapshots (DLM) | 7 x incremental ≈ 1 | 30 x incremental ≈ 5 | Orphans accumulate forever |
| CloudWatch Logs (IA class) | ≈ 0.5 | ≈ 3 | 2x for Standard class |
| **Toolkit:** Budgets (3, first 2 free) | ≈ 0.6 | ≈ 0.6 | |
| Cost Anomaly Detection, Cost Categories, Compute Optimizer, Trusted Advisor core checks | free | free | |
| AWS Config (9 resource types, ~200 items/month + 5 rules) | ≈ 1 + 5 x 1 = 6 | ≈ 8 | Recording all types in a busy account: 50-500 |
| CUR 2.0 export + S3 | - | ≈ 1 | |
| Inventory function + 8 metrics + 5 alarms + dashboard | ≈ 3 | ≈ 3 | |
| Storage Lens advanced (prod) | free tier | ≈ 0.2 per million objects | |
| KMS, SNS | ≈ 1 | ≈ 1 | |
| **Total** | **≈ USD 60** | **≈ USD 420-550** | dev ≈ 110, prod ≈ 620 |

Pricing model decision table (COST 7):

| Question | Savings Plans | Reserved Instances | Spot |
|---|---|---|---|
| What is committed | USD/hour of compute for 1 or 3 years (Compute SP: any Region, family, OS, Fargate, Lambda; EC2 Instance SP: one family in one Region, deeper discount) | A specific instance class in a Region (RDS, ElastiCache, OpenSearch, Redshift; EC2 RIs are superseded by SPs) | Nothing; you bid up to on-demand for spare capacity |
| Discount | Up to 66% (Compute) / 72% (EC2 Instance) | Up to ~60% (RDS 1-year no upfront ≈ 30-40%) | 60-90%, varies by pool |
| Right for | The steady-state floor (on-demand base, minimum capacity, prod databases) | Databases and caches that cannot use SPs | Interruption-tolerant workloads: batch, CI, stateless web behind an ALB, containers with replicas |
| Risk | Under-utilisation if usage drops; start with 1-year no-upfront covering ~70% of the floor and raise coverage quarterly | Instance class lock-in | Interruption; mitigate with diversification, rebalancing, checkpoints |
| Where in this pattern | `OnDemandBaseCapacity` and `MinSize` in prod | The prod RDS instance | Everything above the base; all of dev |

Cost levers, from cheapest to hardest:

1. Turn off what is idle: schedules for non-prod (this pattern), delete unattached volumes and
   idle IPs (waste alarms), TTL and lifecycle (automatic).
2. Right-size with data: Compute Optimizer after 14 days, Performance Insights for RDS, Storage
   Lens for S3, DynamoDB consumed vs provisioned on the dashboard.
3. Change the pricing model: Spot for the elastic part, a Compute Savings Plan for the floor, RIs
   for databases.
4. Change the architecture: Graviton, gp3, Intelligent-Tiering, gateway endpoints, serverless for
   spiky workloads (see the pattern links below).
5. Change the process: tag enforcement, budget actions, a weekly review with an owner.

## Observability

**Cost signals, by layer**

| Signal | Source | Where it shows | Action |
|---|---|---|---|
| Spend vs budget (actual, forecast) | AWS Budgets | FinOps topic | Review, raise or cut |
| Spend anomaly per service | Cost Anomaly Detection | FinOps topic (immediate) | Root cause in the anomaly details (account, Region, usage type) |
| Month-to-date charges, by service | `AWS/Billing EstimatedCharges` (us-east-1) | Dashboard row 1, alarm in layer 00 | Compare with the budget |
| Spot share, stopped instances | Inventory function (`<project>/<env>/cost`) | Dashboard row 2 | Raise Spot share in non-prod; terminate stopped instances |
| Capacity following the clock | `AWS/AutoScaling GroupDesiredCapacity` | Dashboard row 2 | Verify schedules actually fire |
| Right-sizing | `AWS/EC2 CPUUtilization`, `AWS/RDS CPUUtilization`, `DatabaseConnections` | Dashboard row 2, idle-database alarm | Compute Optimizer, downsize, stop |
| Data transfer | `AWS/NATGateway BytesInFromSource + BytesOutToDestination` | Dashboard row 3, NAT alarm | Endpoints, architecture change |
| Storage classes | `AWS/S3 BucketSizeBytes` by `StorageType`, Storage Lens | Dashboard row 3, Storage Lens console | Lifecycle rules, Intelligent-Tiering |
| Capacity mode fit | `AWS/DynamoDB ConsumedReadCapacityUnits / PERIOD` vs `ProvisionedReadCapacityUnits` | Dashboard row 3 | Switch mode, adjust targets |
| Waste counters | Inventory function | Dashboard row 4, waste alarms | Delete, snapshot, migrate gp2 to gp3 |
| Tag and lifecycle compliance | AWS Config rules | EventBridge to FinOps topic, Config console | Fix the resource, fix the template |

**Alarms** all route to the FinOps topic and none page: cost is never a 3 a.m. problem (the
exception, a compromised account mining crypto, is caught by Anomaly Detection and belongs to the
security incident process). **Logs:** the inventory function writes one JSON summary per run;
Scheduler and Budgets actions are visible in CloudTrail. **Chargeback** comes from the CUR export:
`SELECT cost_category['<project>-<env>-team'], SUM(line_item_unblended_cost) ... GROUP BY 1` in
Athena over the Parquet files, or the Cloud Intelligence Dashboards (CUDOS, KPI) for the full
QuickSight experience.

Two things worth knowing about unit economics: the numbers that matter to the business are cost
per order, per active customer, per thousand requests, not cost per month. Divide the Cost
Category total by the business metric (from the observability stack's EMF metrics, see
[observability stack](../21-observability-stack/)) and trend it; a rising unit cost is the signal
to optimise, a falling one is the proof it worked. And tagging strategy: four mandatory tags
(`Project`, `Environment`, `Owner`, `CostCenter`), lower-case keys agreed once, applied by
templates (never by hand), activated as cost allocation tags, enforced by Config in every account
and by a tag policy at the organisation level.

## Deployment

Prerequisites:

* AWS CLI v2 with permissions to create the resources (admin in a sandbox account is simplest).
* Billing preferences: enable **Receive Billing Alerts** (for `EstimatedCharges`) and, for the
  environment budget to see anything, activate the cost allocation tags once per payer account:

```bash
aws ce update-cost-allocation-tags-status --cost-allocation-tags-status \
  TagKey=Project,Status=Active TagKey=Environment,Status=Active \
  TagKey=Owner,Status=Active TagKey=CostCenter,Status=Active
```

* Opt in to Compute Optimizer once (no CloudFormation support):

```bash
aws compute-optimizer update-enrollment-status --status Active
```

* Budgets, Cost Categories and Anomaly Detection are global (billing) resources: deploy layer 00
  **in one Region only**. `EstimatedCharges` alarm and the CUR export are created only when that
  Region is `us-east-1`.
* If the account already has an AWS Config recorder, deploy layer 00 with `ConfigSetup=rules`.

Stack order and what each layer creates:

| Layer | Stack suffix | Creates | Typical time |
|---|---|---|---|
| `00-governance.yaml` | `-00-governance` | KMS key, FinOps topic, 3 budgets (+ optional action, developer role, deny policy), anomaly monitor + subscription, Cost Category, Config bucket/role/recorder/channel + 2 rules, billing alarm (us-east-1), optional CUR export | 3 min |
| `10-compute.yaml` | `-10-compute` | VPC (2 AZs, NAT, S3 endpoint), security groups, instance role, launch template, mixed-instances ASG, scaling policy, 2 scheduled actions (non-prod), Spot interruption rule, RDS instance, Scheduler group + 2 schedules (non-prod) | 10-15 min (RDS) |
| `20-storage-data.yaml` | `-20-storage-data` | S3 bucket + policy, Storage Lens, DLM role + policy, 3 Config rules, IA log group, DynamoDB table (+ 2 scalable targets and policies in prod), DynamoDB gateway endpoint | 2 min |
| `30-observability.yaml` | `-30-observability` | Inventory function + schedule, 4 alarms, Config non-compliance rule, cost dashboard | 2 min |

Deploy dev with defaults (dev enables the budget action through `parameters/dev/00-governance.json`):

```bash
export AWS_REGION=us-east-1
scripts/deploy-pattern.sh patterns/22-cost-optimization dev
# or: make deploy PATTERN=patterns/22-cost-optimization ENV=dev
```

Deploy prod (edit `parameters/prod/*.json` first: budgets, e-mail, capacity):

```bash
scripts/deploy-pattern.sh patterns/22-cost-optimization prod
```

Useful overrides:

```bash
# Account already records with AWS Config
scripts/deploy-pattern.sh patterns/22-cost-optimization dev ConfigSetup=rules
# Central European office hours with an early start
ONLY=10-compute scripts/deploy-pattern.sh patterns/22-cost-optimization dev \
  ScheduleTimeZone=Europe/Madrid 'OfficeStartCron=0 6 * * 1-5'
# Attribute-based selection instead of the explicit type list: edit the Overrides block, see comments
```

Notes:

* Two patterns deployed with the same `PROJECT_NAME` in one account and Region collide on export
  names (`-VpcId`, `-KmsKeyArn`, `-AlarmTopicArn`...). Use a different `PROJECT_NAME` per pattern.
* Confirm the FinOps e-mail subscription from the inbox; Budgets and Anomaly Detection deliver
  through it.
* The Scheduler cron expressions in layer 10 are fixed at 20:00 / 06:45 in the chosen time zone;
  the Auto Scaling schedules take the `OfficeStartCron` / `OfficeEndCron` parameters.

## Validation

Visibility and governance:

```bash
# Budgets and their current spend
aws budgets describe-budgets --account-id $(aws sts get-caller-identity --query Account --output text) \
  --query 'Budgets[].[BudgetName,BudgetLimit.Amount,CalculatedSpend.ActualSpend.Amount]' --output table

# Cost Category and anomaly monitor exist
aws ce list-cost-category-definitions --query 'CostCategoryReferences[].Name'
aws ce get-anomaly-monitors --query 'AnomalyMonitors[].[MonitorName,MonitorType]'

# Tag compliance: create an untagged volume and watch the rule flag it within minutes
VOL=$(aws ec2 create-volume --availability-zone ${AWS_REGION}a --size 1 --volume-type gp3 --encrypted \
  --query VolumeId --output text)
sleep 300
aws configservice get-compliance-details-by-config-rule \
  --config-rule-name app-patterns-dev-required-cost-tags --compliance-types NON_COMPLIANT \
  --query 'EvaluationResults[].EvaluationResultIdentifier.EvaluationResultQualifier.ResourceId'
# The FinOps topic receives "Config rule ...: AWS::EC2::Volume vol-... is NON_COMPLIANT".
# The same volume is also unattached: the inventory function counts it within the hour and the
# unattached-volumes alarm fires after 24 h. Clean up:
aws ec2 delete-volume --volume-id $VOL
```

Compute levers:

```bash
ASG=app-patterns-dev-mixed-asg
# Which lifecycle and instance types did Auto Scaling choose?
aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names $ASG \
  --query 'AutoScalingGroups[0].Instances[].[InstanceId,InstanceType,AvailabilityZone]' --output table
aws ec2 describe-instances --filters Name=tag:aws:autoscaling:groupName,Values=$ASG \
  --query 'Reservations[].Instances[].[InstanceId,InstanceType,InstanceLifecycle]' --output table
# Spot interruption handler is running on Spot instances
ID=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names $ASG \
  --query 'AutoScalingGroups[0].Instances[0].InstanceId' --output text)
aws ssm send-command --instance-ids $ID --document-name AWS-RunShellScript \
  --parameters 'commands=["pgrep -fa spot-drain || echo on-demand instance, no handler"]'

# Schedules: run the evening action now and watch capacity go to 0, then the morning one
aws autoscaling put-scheduled-update-group-action --auto-scaling-group-name $ASG \
  --scheduled-action-name manual-test --start-time $(date -u -v+2M +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '+2 min' +%Y-%m-%dT%H:%M:%SZ) \
  --min-size 0 --desired-capacity 0
aws autoscaling delete-scheduled-action --auto-scaling-group-name $ASG --scheduled-action-name manual-test  # after it fires

# Failure injection: stop the database the way the schedule does, then start it back
aws rds stop-db-instance --db-instance-identifier app-patterns-dev-mysql
aws rds describe-db-instances --db-instance-identifier app-patterns-dev-mysql --query 'DBInstances[0].DBInstanceStatus'
aws rds start-db-instance --db-instance-identifier app-patterns-dev-mysql
# Scheduler history: which schedule ran, and whether it succeeded
aws scheduler list-schedules --group-name app-patterns-dev-office-hours --query 'Schedules[].[Name,State]'
```

Storage levers:

```bash
BUCKET=app-patterns-dev-data-<account>-<region>
# Objects under datasets/ move to Intelligent-Tiering on day 0; tagged objects expire in 14 days
aws s3 cp /etc/hosts s3://$BUCKET/datasets/sample.txt
aws s3api put-object --bucket $BUCKET --key scratch/tmp.txt --body /etc/hosts --tagging 'Retention=short'
aws s3api get-bucket-lifecycle-configuration --bucket $BUCKET --query 'Rules[].[ID,Status]'
# A day later: storage class per object and the BucketSizeBytes by StorageType widget
aws s3api list-objects-v2 --bucket $BUCKET --query 'Contents[].[Key,StorageClass]'
# DLM policy state and the snapshots it created (tagged CreatedBy=dlm)
aws dlm get-lifecycle-policies --query 'Policies[].[PolicyId,State,Description]'
aws ec2 describe-snapshots --owner-ids self --filters Name=tag:CreatedBy,Values=dlm --query 'Snapshots[].[SnapshotId,StartTime]'
```

Budget action (dev, `EnableBudgetAction=true`): the action fires when the environment budget
passes 100%. To rehearse without spending, lower `EnvironmentBudgetUsd` to 1, wait for Budgets to
evaluate (a few hours), then check that `app-patterns-dev-developer` carries the deny policy and
`aws ec2 run-instances` with that role is denied. Reverse it:

```bash
ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
ACTION=$(aws budgets describe-budget-actions-for-budget --account-id $ACCOUNT \
  --budget-name app-patterns-dev-environment-cost --query 'Actions[0].ActionId' --output text)
aws budgets execute-budget-action --account-id $ACCOUNT --budget-name app-patterns-dev-environment-cost \
  --action-id $ACTION --execution-type REVERSE_ACTION
```

Expected observations: the dashboard's Spot share widget shows 100% Spot in dev; the capacity
widget shows the daily step down at 20:00 and up at 07:00; the waste widget counts the test volume
until it is deleted; the FinOps topic receives the Config non-compliance message and, once the
volume is 24 hours old, the unattached-volumes alarm.

## Cleanup

```bash
# Retained buckets: empty them first (Config history, data bucket, optional CUR export)
aws s3 rm s3://app-patterns-dev-data-<account>-<region> --recursive
aws s3 rm s3://app-patterns-dev-config-<account>-<region> --recursive
scripts/destroy-pattern.sh patterns/22-cost-optimization dev
aws s3 rb s3://app-patterns-dev-data-<account>-<region>
aws s3 rb s3://app-patterns-dev-config-<account>-<region>
```

Retained on purpose: the KMS key (pending deletion), the DynamoDB table and the data bucket
(`Retain`), DLM snapshots (delete them with `aws ec2 delete-snapshot` once the policy is gone), and
in prod the final RDS snapshot. Budgets, the Cost Category and the anomaly monitor are deleted with
layer 00.

## Variations and related patterns

* **Organisation-wide.** Move the required-tags rule to a Config conformance pack deployed from
  the delegated administrator account, replace the IAM budget action with an SCP action
  (`APPLY_SCP_POLICY`) on the sandbox OU, create the Cost Category and Anomaly monitors in the
  payer account, and run the CUR export once for the whole organisation. See
  [security baseline](../20-security-baseline/) for the account structure.
* **Attribute-based instance selection.** Swap `Overrides` for `InstanceRequirements`; combine
  with `ExcludedInstanceTypes` for types your software cannot use.
* **Containers.** The same mixed-instances policy backs an ECS capacity provider (see
  [microservices on ECS Fargate](../03-microservices-ecs-fargate/), Fargate Spot for tasks) or
  a Karpenter node pool on EKS with `capacity-type: spot`.
* **Batch.** Spot is the natural home of batch jobs; [batch processing](../09-batch-processing/)
  shows AWS Batch compute environments with `SPOT_PRICE_CAPACITY_OPTIMIZED` and checkpointing.
* **Serverless instead of servers.** For spiky or low-traffic workloads the cheapest instance is
  none: [serverless web app](../02-serverless-web-app/) pays per request and idles at zero.
* **Caching as a cost lever.** A cache in front of the database often lets you drop an instance
  size or a read replica; [caching strategies](../24-caching-strategies/) quantifies it.
* **The three-tier baseline.** [Three-tier web app](../01-three-tier-web-app/) shows the dev/prod
  shape switch (single NAT, single-AZ database, burstable instances) that this pattern's
  governance layer would monitor.
* **Scheduling at scale.** Instance Scheduler on AWS (an AWS Solution) applies tag-driven
  schedules across accounts and Regions when a few Scheduler rules are no longer enough.

## Real-world examples

* **Software company, 40 developers:** dev/test accounts run 8x5 through schedules and budget
  actions; the on-demand base of prod is covered by a 1-year Compute Savings Plan at 70% coverage;
  unit cost per active user reviewed monthly. Typical result: 35-45% lower bill in the first quarter.
* **Retail:** Spot for the image-processing and search-indexing fleets (checkpointed, interruption
  tolerant), on-demand plus Savings Plans for the storefront; Cost Categories by product line
  feed the P&L.
* **Media:** petabytes of assets in S3 Intelligent-Tiering with Deep Archive tier; Storage Lens
  finds the buckets with incomplete multipart uploads (often terabytes); lifecycle rules by tag
  for transcoding scratch space.
* **Financial services:** required-tags rule and Cost Categories give cost centre chargeback the
  auditors accept; RDS Reserved Instances for the regulated databases; budgets per business unit
  with forecast alerts to the controllers.
* **Public sector / education:** research workloads on Spot with checkpoints; term-time schedules
  for teaching environments; DynamoDB on-demand for unpredictable enrolment peaks.
* **Startup:** everything serverless and on-demand until traffic is predictable; this pattern's
  visibility layer first, commitments only when Cost Explorer shows a flat floor for 3 months.

## References

* [AWS Well-Architected: Cost Optimization pillar](https://docs.aws.amazon.com/wellarchitected/latest/cost-optimization-pillar/welcome.html)
* [AWS Well-Architected: Sustainability pillar](https://docs.aws.amazon.com/wellarchitected/latest/sustainability-pillar/sustainability-pillar.html)
* [AWS Budgets and budget actions](https://docs.aws.amazon.com/cost-management/latest/userguide/budgets-controls.html)
* [AWS Cost Anomaly Detection](https://docs.aws.amazon.com/cost-management/latest/userguide/manage-ad.html)
* [AWS Cost Categories](https://docs.aws.amazon.com/awsaccountbilling/latest/aboutv2/manage-cost-categories.html)
* [Activating user-defined cost allocation tags](https://docs.aws.amazon.com/awsaccountbilling/latest/aboutv2/activating-tags.html)
* [Data Exports and the CUR 2.0 table dictionary](https://docs.aws.amazon.com/cur/latest/userguide/what-is-data-exports.html)
* [Cloud Intelligence Dashboards (CUDOS, KPI, TAO)](https://docs.aws.amazon.com/guidance/latest/cloud-intelligence-dashboards/)
* [AWS Config managed rules: REQUIRED_TAGS, EC2_VOLUME_INUSE_CHECK, EIP_ATTACHED, EC2_STOPPED_INSTANCE, S3_LIFECYCLE_POLICY_CHECK](https://docs.aws.amazon.com/config/latest/developerguide/managed-rules-by-aws-config.html)
* [Auto Scaling groups with multiple instance types and purchase options](https://docs.aws.amazon.com/autoscaling/ec2/userguide/ec2-auto-scaling-mixed-instances-groups.html)
* [Spot allocation strategies and capacity rebalancing](https://docs.aws.amazon.com/autoscaling/ec2/userguide/ec2-auto-scaling-capacity-rebalancing.html)
* [Spot Instance interruption notices](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/spot-instance-termination-notices.html)
* [Scheduled scaling for Auto Scaling groups](https://docs.aws.amazon.com/autoscaling/ec2/userguide/ec2-auto-scaling-scheduled-scaling.html)
* [EventBridge Scheduler universal targets](https://docs.aws.amazon.com/scheduler/latest/UserGuide/managing-targets-universal.html)
* [Stopping an Amazon RDS DB instance temporarily](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/USER_StopInstance.html)
* [Savings Plans overview and recommendations](https://docs.aws.amazon.com/savingsplans/latest/userguide/what-is-savings-plans.html)
* [AWS Compute Optimizer](https://docs.aws.amazon.com/compute-optimizer/latest/ug/what-is-compute-optimizer.html)
* [AWS Trusted Advisor cost optimization checks](https://docs.aws.amazon.com/awssupport/latest/user/cost-optimization-checks.html)
* [AWS Graviton](https://aws.amazon.com/ec2/graviton/)
* [S3 Intelligent-Tiering and archive access tiers](https://docs.aws.amazon.com/AmazonS3/latest/userguide/intelligent-tiering.html)
* [S3 lifecycle configuration elements (prefix, tag and size filters)](https://docs.aws.amazon.com/AmazonS3/latest/userguide/intro-lifecycle-rules.html)
* [S3 Storage Lens metrics](https://docs.aws.amazon.com/AmazonS3/latest/userguide/storage_lens_metrics_glossary.html)
* [Amazon Data Lifecycle Manager](https://docs.aws.amazon.com/ebs/latest/userguide/snapshot-lifecycle.html)
* [DynamoDB read/write capacity modes](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/HowItWorks.ReadWriteCapacityMode.html)
* [CloudWatch Logs log classes](https://docs.aws.amazon.com/AmazonCloudWatch/latest/logs/CloudWatch_Logs_Log_Classes.html)
* [VPC endpoints and NAT gateway pricing](https://aws.amazon.com/vpc/pricing/)
* [FinOps Foundation framework](https://www.finops.org/framework/)
