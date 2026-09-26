# 14. Disaster recovery: warm standby

`Pillars: Reliability` · `Complexity: high` · `Cost tier: $$$ (dev ≈ USD 330/month for both Regions, prod ≈ USD 1,700/month, of which the standby ≈ USD 550; add ≈ 1,850 with ARC)`

The third rung of the DR ladder. The DR Region runs a scaled-down but complete copy of the
application: the same templates, the same launch template, the same configuration, a live Aurora
Global Database secondary, and a small Auto Scaling group that answers real requests every day. A
canary proves it works every few minutes, a monthly drill scales it to full size and back, and
Route 53 (health checks, or Application Recovery Controller routing controls) moves users in about
a minute. Failover is a runbook that finishes in minutes, not tens of minutes.

## TL;DR

* Primary Region: full application (pattern 01 shape with Aurora). DR Region: identical stacks
  with the Auto Scaling group at 1 instance (2 in prod), an Aurora secondary with a reader sized to
  become the writer, an ALB that is healthy right now. **RPO seconds, RTO 5-10 minutes.**
* The standby is exercised, not parked: a CloudWatch Synthetics canary in the DR Region hits the
  standby ALB directly (`/health` and `/whoami`) every few minutes, and an EventBridge Scheduler
  drill scales the standby to production size once a month, validates it and scales back down
  without touching the database or DNS. A standby nobody talks to rots.
* One SSM Automation runbook, five modes: `drill`, `planned` (switchover, zero data loss),
  `unplanned` (managed failover), `detach` (last resort), `switchback` (failback). It scales
  compute *before* promoting the database because the two are independent and both take minutes,
  and it checks the EC2 vCPU quota in the DR Region first.
* Two ways to move traffic: Route 53 failover records driven by endpoint health checks (default),
  or, with `EnableArc=true`, Route 53 Application Recovery Controller routing controls with a
  safety rule and readiness checks: a deterministic switch that does not depend on health checkers
  reaching your endpoints.
* Configuration travels with the data: database credentials and an application configuration
  document are Secrets Manager multi-Region secrets, read locally in each Region.

## Problem and context

Pilot light ([pattern 13](../13-dr-pilot-light/)) keeps the data live but the compute off, so the
RTO is dominated by instance boot time and by discovering, under pressure, that something in the
DR Region no longer works: an AMI that was never copied, a security group nobody updated, a quota
that was never raised. Warm standby fixes both problems by keeping a small fleet running: RTO drops
to minutes because capacity only has to grow, not appear, and the standby is validated continuously
because it serves requests. The price is idle compute, typically 20-40% of the production bill.

The DR strategies ladder, with this pattern in context:

| Strategy | What runs in the DR Region | Typical RTO | Typical RPO | Relative cost | Pattern |
|---|---|---|---|---|---|
| Backup and restore | Nothing; data copies in a vault | Hours | Hours to minutes | $ | [12](../12-dr-backup-restore/) |
| Pilot light | Data replicated live, compute switched off | Tens of minutes | Seconds | $$ | [13](../13-dr-pilot-light/) |
| **Warm standby** | Scaled-down but fully functional copy | Minutes | Seconds | $$$ | this one |
| Multi-site active-active | Full capacity, serving traffic | Near zero | Near zero | $$$$ | [15](../15-multi-region-active-active/) |

**RPO** (data you may lose, in time) is a function of replication frequency; **RTO** (how long you
may be down) is a function of capacity already running. Warm standby and pilot light share the
same RPO because they share the same replication (Aurora Global Database); they differ in RTO
because one has compute running and one does not. Active-active goes further by having *full*
capacity running and taking traffic in both Regions, which changes the data tier (conflict
resolution, global tables) and the application (idempotency, routing by user). Warm standby is
the last rung where the application does not need to know it is multi-Region.

HA versus DR still applies: Multi-AZ inside each Region handles a data centre; this pattern handles
a Region, and it is invoked by a person (or an alarm you have decided to trust).

## When to use it / when not to use it

Use it when:

* The RTO is measured in single-digit minutes and the RPO in seconds, and a few seconds of
  possible data loss in an unplanned failover is acceptable (or you always switch over planned).
* The application is stateless behind a load balancer with a replicated data tier, so "scale up"
  is the whole failover on the compute side.
* Regulators, customers or your own risk appetite require regular *evidence* that the standby
  works: the canary, the drill and the readiness checks produce it automatically.
* You can afford 20-40% of production running idle in another Region.

Do not use it when:

* Near-zero RTO/RPO is required and the application can be made active-active: see
  [multi-Region active-active](../15-multi-region-active-active/).
* The budget only covers the database replica: [pilot light](../13-dr-pilot-light/) has the same
  RPO for a third of the standby cost.
* The workload is not stateless or not behind a load balancer (long-lived sessions on instances,
  licensed singletons): fix that first, or the standby will not be "fully functional".

## Architecture

```mermaid
flowchart LR
    Users([Users]) --> R53[Route 53 failover records<br/>health checks or ARC routing controls]
    subgraph Primary["Primary Region (us-east-1) - full size"]
        ALB1[ALB]
        ASG1[Auto Scaling group<br/>desired 2 / 3 prod]
        DB1[(Aurora global database<br/>PRIMARY cluster)]
        SEC1[Secrets Manager<br/>db + app-config]
        ALB1 --> ASG1 --> DB1
        ASG1 -.-> SEC1
    end
    subgraph DR["DR Region (us-west-2) - warm standby"]
        ALB2[ALB - healthy]
        ASG2[Auto Scaling group<br/>desired 1 / 2 prod<br/>max = primary]
        DB2[(Aurora SECONDARY cluster<br/>reader sized as writer)]
        SEC2[Secret replicas]
        CAN[Synthetics canary<br/>/health + /whoami]
        RB[SSM runbook<br/>drill / planned / unplanned / detach / switchback]
        SCH[EventBridge Scheduler<br/>monthly drill]
        ARC[ARC cluster + routing controls<br/>safety rule, readiness checks<br/>optional]
        ALB2 --> ASG2 --> DB2
        ASG2 -.-> SEC2
        CAN --> ALB2
        SCH --> RB
    end
    R53 -->|PRIMARY| ALB1
    R53 -->|SECONDARY| ALB2
    DB1 ==>|storage replication under 1 s| DB2
    SEC1 ==>|multi-Region secrets| SEC2
    RB -->|promote| DB2
    RB -->|scale| ASG2
    RB -->|flip| ARC
    ARC -.-> R53
```

The difference from pilot light is visible in three places: the standby group has instances, the
canary and the drill exist, and DNS has a second, deterministic control path (ARC).

## Components

| Service | Role in this pattern | Why this service | Alternatives |
|---|---|---|---|
| Amazon Aurora Global Database | Primary cluster + DR secondary with a reader sized like the primary writer; storage-level replication (< 1 s lag); managed switchover/failover. | The database is where RPO is won; Aurora's replication needs no application change and promotion takes about a minute. | RDS cross-Region replica, DynamoDB global tables (pattern 15). |
| Amazon EC2 Auto Scaling | Primary at production size; standby at 1 (dev) / 2 (prod) instances with `MaxSize` equal to the primary's. Same launch template shape in both Regions. | Scale-up from a running baseline takes 3-5 minutes and proves the AMI/configuration daily. | ECS/EKS services with a small desired count (same idea). |
| Application Load Balancer | One per Region, both with healthy targets; the standby ALB is the canary's and the SECONDARY record's target. | Both DNS answers are known-good; failover is only a routing change. | Global Accelerator (static anycast IPs, TCP failover in seconds). |
| Amazon Route 53 health checks + failover records | HTTP checks on both ALBs (`/health`, 10 s interval); PRIMARY/SECONDARY alias records when a hosted zone is supplied. | Simplest automatic cross-Region traffic switch, no code. | Latency or weighted routing (active-active). |
| Route 53 Application Recovery Controller (optional) | Cluster (5-Region data plane), control panel, one routing control per Region, safety rule "at least one Region on", RECOVERY_CONTROL health checks, readiness checks across two cells. | Deterministic failover independent of endpoint health; readiness checks audit quotas/config across Regions. Costs ~USD 2.50/hour, so off by default. | Health-check failover (default here), manual record updates. |
| CloudWatch Synthetics | Canary in the DR Region probing the standby ALB directly every 5 minutes (1 in prod): `/health` must be 2xx and `/whoami` must report `role: dr`. | Continuous validation of the standby end to end; the alarm pages when the standby rots. | Load-test jobs on a schedule (heavier, less frequent). |
| AWS Systems Manager Automation | The runbook: capacity check, pre-scale, promote (planned/unplanned/detach), wait, flip DNS (ARC or inverted health check), notify; drill and switchback modes. | Versioned, logged, parameterised, runs in the DR Region with its own role; no servers. | Step Functions; scripts. |
| Amazon EventBridge Scheduler | Monthly cron that starts the runbook in `drill` mode. | The drill only happens if nobody has to remember it. | Manual game days only. |
| AWS Secrets Manager (multi-Region) | Database credentials and an application configuration document replicated to the DR Region. | Configuration drift between Regions is the classic standby killer; one document read locally in both Regions removes a whole class of it. | Parameter Store + copy jobs; AppConfig with multi-Region deployments. |
| Service Quotas (via the runbook) | `CheckCapacity` compares the DR Region's EC2 On-Demand vCPU quota with the failover need before scaling. | A quota is the most common silent DR failure (REL 1); check it every drill. | Quota alarms on `AWS/Usage` metrics. |
| AWS KMS, Amazon SNS, CloudWatch alarms and dashboard | Per-Region keys and topics; replication lag, canary, healthy-host and CPU alarms; composite `DR-STANDBY-UNHEALTHY`; standby dashboard. | Same reasoning as pattern 13; the DR Region must be observable on its own. | Third-party monitoring. |

## Request and data flow

Steady state:

1. Route 53 answers with the PRIMARY record (primary ALB) while its health check, or the primary
   routing control with ARC, says healthy. A small share of *synthetic* traffic (the canary) and
   any read-only workloads you point there hit the standby ALB directly.
2. Instances in both Regions boot from the same user data: resolve the global writer endpoint,
   read the database secret and the app-config document from the local Secrets Manager Region,
   start nginx, register with their ALB. `/whoami` reports Region, role and database host.
3. Writes reach the primary cluster; storage replication ships them to the DR secondary in well
   under a second; the DR reader serves the standby's reads (and the canary's `db-check` at boot).
4. Every 5 minutes the canary calls the standby; every minute alarms evaluate replication lag,
   canary success and healthy standby targets; once a month the scheduler runs the drill.

Drill (`Mode=drill`, monthly, unattended):

1. `CheckCapacity` reads the EC2 vCPU quota in the DR Region and the vCPUs in use; it fails the
   step (and reports) if the failover size would not fit.
2. `ScaleOutCompute` raises the standby to the primary's baseline; `DrillWaitForHealthyTargets`
   waits until that many instances are healthy behind the standby ALB (this is the measured
   compute RTO).
3. `DrillHold` keeps it there for `DrillHoldMinutes` (run a load test against the standby ALB in
   that window if you want a real rehearsal); `ScaleInToStandby` returns to steady state; `Notify`.

Failover (`Mode=planned` or `unplanned`):

1. `CheckCapacity`, then `ScaleOutCompute` immediately: instances start booting while the database
   is promoted, instead of after it.
2. `PromoteDatabase`: `SwitchoverGlobalCluster` (planned, zero data loss, called in the primary
   Region) or `FailoverGlobalCluster --allow-data-loss` (unplanned, called in the DR Region) or
   `RemoveFromGlobalCluster` (detach). `WaitForDrClusterAvailable` and `VerifyDrClusterIsWriter`
   confirm the promotion; the global writer endpoint now resolves to the DR cluster.
3. `WaitForHealthyTargets` (usually already satisfied by the pre-scale).
4. `BranchDns`: with ARC, `FlipRoutingControlsToDr` sets DR **On** and primary **Off** in one call
   through whichever of the five cluster endpoints answers first; without ARC, a planned failover
   inverts the primary health check, and an unplanned one relies on the already-failing check.
5. `Notify` on the DR topic; EventBridge reports the execution status as well.

## Well-Architected review

### Operational Excellence

* **OPS 4/OPS 8 (observability):** canary, replication lag, healthy hosts and CPU alarms roll up
  into `DR-STANDBY-UNHEALTHY`; the dashboard shows both Regions from the DR Region.
* **OPS 5 (flow into production):** one script deploys both Regions from the same templates; the
  DR launch template differs only in Region-specific values. Put `deploy.sh` in your CI pipeline
  so every release lands in both Regions ([CI/CD pipeline](../23-ci-cd-pipeline/)): a standby that
  is one release behind is drift.
* **OPS 7 (readiness):** the monthly drill and the canary are the readiness checks; ARC readiness
  checks add quota and configuration comparisons. See [resilience testing](../17-resilience-testing/).
* **OPS 10 (events):** runbook status, RDS global-failover events and canary failures are all
  events on the DR topic.

### Security

* **SEC 2/SEC 3:** automation role scoped to the named clusters, group, health check, routing
  controls and topic; scheduler role limited to starting this document and passing this role;
  canary role limited to its bucket and namespace; no SSH anywhere.
* **SEC 5:** two VPCs with non-overlapping CIDRs, per-tier security groups, isolated data subnets.
* **SEC 6:** IMDSv2, encrypted volumes, current AL2023 AMI per Region.
* **SEC 8/SEC 9:** per-Region customer-managed keys for Aurora, EBS, logs and secrets;
  `require_secure_transport`; TLS listeners when certificates are provided; replication over the
  AWS backbone.
* **SEC 10:** the runbook doubles as the incident procedure; ARC's safety rule prevents a
  panicked operator from turning both Regions off.

### Reliability

* **REL 1 (quotas):** `CheckCapacity` in every drill; ARC readiness checks compare quotas between
  cells; request DR Region quotas with Service Quotas request templates (Organizations) so every
  new account or Region starts with the right limits.
* **REL 6 (monitoring):** the standby is monitored as if it were production, because one day it is.
* **REL 8 (change):** same templates both Regions; rolling updates with signals in both groups.
* **REL 9 (backups):** Aurora backups in both Regions; keep [pattern 12](../12-dr-backup-restore/)
  underneath for logical corruption.
* **REL 10 (fault isolation):** Region boundary; DR Region self-sufficient (key, topic, secrets,
  runbook, dashboard, canary).
* **REL 11:** Multi-AZ in each Region; prod standby runs 2 instances across 2 AZs.
* **REL 12 (testing):** scheduled drills, quarterly planned switchovers, `switchback` for symmetry.
* **REL 13 (DR):** documented strategy, RTO 5-10 min / RPO seconds, runbooks, cost, DNS plan,
  ARC as the deterministic option.

### Performance Efficiency

* **PERF 2:** the standby's `MaxSize` and instance type match production; target tracking takes
  over after the pre-scale.
* **PERF 3:** the DR reader is sized as the future writer, so promotion does not change
  performance; its buffer pool is warm because the standby uses it.
* **PERF 4:** alias records (60 s TTL); ARC flips propagate as fast as health-check changes
  without waiting for a failure to be detected.

### Cost Optimization

* **COST 5/COST 6:** the standby is sized at the minimum that is still "fully functional" (one
  instance per AZ in prod) and scaled only when needed.
* **COST 7:** Reserved Instances / Savings Plans for the standby baseline and the DR reader.
* **COST 8:** cross-Region replication traffic (~USD 0.02/GB) and canary requests are small.
* **COST 10 (new services):** ARC is worth ~USD 1,850/month only when failover decisions must be
  deterministic and audited; the parameter default is off for that reason.

### Sustainability

* **SUS 2:** standby at 20-40% of production, scaled up only for drills and disasters; Serverless
  v2 databases in non-prod.

## Failure modes and resilience

| Failure | Blast radius | Detection | Mitigation (built in) |
|---|---|---|---|
| Primary Region unavailable | Full outage until failover | Primary health check fails (~30 s), `DR-STANDBY-UNHEALTHY` lag metric missing, AWS Health | DNS moves automatically (health checks) or on the ARC flip; runbook `unplanned` promotes and scales: RTO 5-10 min |
| Standby rots (bad AMI update, expired certificate, config drift) | Failover would fail | Canary alarm within 10 min, `standby-no-healthy-hosts`, drill fails | Fix in the DR Region; the same template change applies to both Regions |
| Standby too small for production load after failover | Degraded performance | Drill measures scale-out time; `CheckCapacity` measures quota | `MaxSize` equals production; quotas requested in advance |
| Replication lag grows | RPO grows | `aurora-global-replication-lag` alarm | Size the DR reader like the writer; investigate write bursts |
| Health checkers cannot reach the endpoint (network partition) but users can | Spurious DNS failover | Health check alarm, canary fine | Use ARC routing controls (`EnableArc=true`): humans decide, health checkers only inform |
| Both routing controls set to Off by mistake | Total outage | ARC rejects the change | Safety rule `at-least-one-region-on` |
| Drill runs during an incident | Extra capacity, extra cost | Runbook status events | The drill never touches the database or DNS; disable the schedule during change freezes |
| Quota too low in the DR Region | Scale-out fails | `CheckCapacity` step fails in the drill | Request the increase before the next drill |
| Both Regions writable after a `detach` | Divergent data | RDS events | Detach is last resort; old primary must be isolated; rebuild the global database from the DR cluster |

Recovery objectives as shipped: **RPO ≈ replication lag (< 1 s typical, alarmed at 1 s)**;
**RTO ≈ 5-10 minutes** (promotion 1-2 min in parallel with scale-out 3-5 min, DNS ~1 min) plus the
decision time; a `drill` measures the scale-out component every month.

## Scaling and performance

* **Standby size.** 1-2 instances is the minimum that is still a real deployment. If production
  runs 20 instances, run 4-6 in the standby (20-30%): enough to absorb the first wave while target
  tracking catches up, and cheap enough to justify.
* **Pre-scale then promote.** The runbook scales compute first; total RTO is `max(boot, promotion)`
  instead of `boot + promotion`. Baked AMIs (EC2 Image Builder with a distribution to the DR
  Region) or ECR replication shave further minutes off boot.
* **Database.** The DR reader must be the writer's class in prod. Serverless v2 in dev scales
  itself; `ServerlessMaxCapacity` in the DR cluster must cover production.
* **Real traffic.** Consider routing a small share of read-only or internal traffic to the standby
  permanently (weighted records for a reporting hostname): nothing validates a standby like users.
* **Load-test the drill window.** During `DrillHold`, run a production-shaped load test against
  the standby ALB and compare p99 latency with production.

## Security controls

| Layer | Control |
|---|---|
| Network | Two VPCs (10.0/16, 10.1/16), three subnet tiers, flow logs, security groups chained ALB → app → data, no SSH |
| Compute | IMDSv2, encrypted gp3, SSM Session Manager, instance roles limited to two secrets and one global cluster, identical launch template shape in both Regions |
| Database | Per-Region CMK, `require_secure_transport`, private, deletion protection in prod, backups in both Regions |
| Secrets and configuration | Multi-Region secrets (credentials, app-config), generated or set once, read locally, encrypted |
| Automation | SSM role with `aws:SourceArn` trust condition and resource-scoped actions; scheduler role limited to `StartAutomationExecution` on this document; canary role limited to its bucket |
| DNS / ARC | Health checks on `/health` only; ARC safety rule; routing control changes are IAM-controlled and logged in CloudTrail |
| Audit | Runbook step logs, EventBridge status events, RDS event subscriptions, CloudTrail |

Not included: WAF/CloudFront in front of the failover record ([pattern 01](../01-three-tier-web-app/)
edge layer), secret rotation, AWS Config/GuardDuty ([security baseline](../20-security-baseline/)).

## Cost model

Indicative monthly cost, on-demand, `us-east-1` + `us-west-2`, excluding data transfer out.

| Component | dev (as shipped) | prod (as shipped) | Notes |
|---|---|---|---|
| Primary Region (fleet, Aurora, NAT, ALB, misc.) | ≈ 130-180 | ≈ 720-900 | As in pattern 13 |
| **Standby: EC2 fleet** | 1 x t4g.small ≈ 12 | 2 x m7g.large ≈ 120 | The "warm" part |
| **Standby: Aurora secondary + reader** | Serverless v2 0.5 ACU ≈ 45 + storage | 1 x db.r7g.large ≈ 200 + storage | Sized as the writer |
| **Standby: replication I/O + transfer** | ≈ 2 | ≈ 20-50 | |
| **Standby: ALB, NAT, KMS, SNS** | ≈ 55 | ≈ 125 (3 NAT) | Single NAT in dev |
| Canary (5 min / 1 min) | ≈ 10 | ≈ 52 | 0.0012 per run |
| Route 53 health checks (2, fast interval) | ≈ 2 | ≈ 2 | |
| Drill (monthly, 15-30 min at full size) | < 1 | ≈ 1 | |
| CloudWatch alarms, dashboard, Scheduler, SSM | ≈ 6 | ≈ 10 | |
| ARC (optional): cluster + readiness checks | 0 | ≈ 1,850 (2.50/h) + ≈ 65 (2 checks) | Only with `EnableArc=true` |
| **Total** | **≈ USD 300-350** | **≈ USD 1,600-1,800 (≈ 3,500 with ARC)** | Standby ≈ 30-35% of the primary |

Cost levers: fewer standby instances (never zero, or you are back at pilot light), Reserved
Instances for the standby baseline and DR reader, one NAT gateway in the DR Region, a 5-minute
canary in prod if 1 minute is not required, and ARC only when the decision process needs it.

## Observability

| Source | Metric | Healthy looks like | Alarm |
|---|---|---|---|
| AWS/RDS (DR cluster) | `AuroraGlobalDBReplicationLag` (ms) | < 1,000 | > threshold for 5 min; missing = breaching |
| CloudWatchSynthetics | `SuccessPercent` (standby canary) | 100 | < 90% for 10 min; missing = breaching |
| AWS/ApplicationELB (standby) | `HealthyHostCount` | ≥ 1 (≥ 2 prod) | < 1 for 3 min |
| AWS/ApplicationELB (standby) | `UnHealthyHostCount` | 0 | ≥ 1 for 3 min |
| AWS/RDS (DR cluster) | `CPUUtilization` | < 60% | > 80% for 15 min |
| AWS/Route53 (us-east-1) | `HealthCheckStatus` (primary, standby) | 1, 1 | Primary < 1 (alarm only when the DR Region is us-east-1); dashboard otherwise |
| AWS/AutoScaling (standby) | `GroupDesiredCapacity`, `GroupInServiceInstances` | Standby size; full size during drills | Dashboard |
| ARC (optional) | Readiness status (`get-recovery-group-readiness-summary`) | READY | Poll in the drill or the console |

**Composite alarm.** `<project>-<env>-DR-STANDBY-UNHEALTHY` = replication lag OR canary failed OR
no healthy standby hosts. Page on it.

**Events.** Runbook execution status (drills included) and RDS `global-failover` events on the DR
topic; canary run artefacts (HAR files, logs, screenshots) in the DR canary bucket for 31 days.

**Logs.** `/<project>/<env>/warm-standby/app` in each Region, VPC flow logs, Aurora error and
slow-query logs; runbook step inputs/outputs in Systems Manager → Automation.

**Dashboard.** `<project>-<env>-dr-warm-standby` (DR Region): replication lag, canary success,
both Route 53 health checks, primary and standby ALB traffic and 5xx, standby fleet vs healthy
targets, DR cluster CPU/connections, alarm widget.

## Deployment

Prerequisites:

* AWS CLI v2, Python 3, permissions for IAM, KMS, RDS, EC2, ELB, Route 53, Synthetics, SSM,
  Scheduler (and ARC when enabled) in two Regions.
* Two Regions with Aurora MySQL 3 global database support; defaults `PRIMARY_REGION=us-east-1`,
  `DR_REGION=us-west-2`. **With `EnableArc=true` the DR Region must be us-east-1 or us-west-2**:
  the ARC CloudFormation resource types are published only there (the ARC cluster itself is
  global). cfn-lint is told to skip its Region-availability check for those resources.
* Optional: hosted zone + record name for failover records; ACM certificates in both Regions.
* Distinct `PROJECT_NAME` per pattern in the same account (export names and canary names collide).
* EC2 vCPU quota in the DR Region ≥ production peak (`CheckCapacity` will tell you); Service Quotas
  request templates in AWS Organizations pre-approve this for new accounts.

Stack order and Regions:

| Layer | Region | Stack suffix | Creates | Typical time |
|---|---|---|---|---|
| `00-primary-network.yaml` | primary | `-00-primary-network` | VPC 10.0.0.0/16 | 3-4 min |
| `10-primary-app.yaml` | primary | `-10-primary-app` | KMS, SNS, SGs, two multi-Region secrets, global + primary cluster, ALB, ASG, optional ECR replication | 15-20 min |
| `20-dr-network.yaml` | DR | `-20-dr-network` | VPC 10.1.0.0/16 | 3-4 min |
| `30-dr-warm-standby.yaml` | DR | `-30-dr-warm-standby` | KMS, SNS, SGs, secondary cluster + reader, ALB, ASG at standby size | 15-20 min |
| `40-dr-routing-automation.yaml` | DR | `-40-dr-routing-automation` | Health checks, records, optional ARC, canary, runbook + role, drill schedule, alarms, dashboard | 3 min (+5 with ARC) |

```bash
# dev: health-check failover, canary every 10 min, monthly drill, no ARC
patterns/14-dr-warm-standby/deploy.sh dev

# prod (edit parameters/prod/*.json first): records, ARC, 1-minute canary
PRIMARY_REGION=us-east-1 DR_REGION=us-west-2 patterns/14-dr-warm-standby/deploy.sh prod

# one layer, override
ONLY=40-dr-routing-automation patterns/14-dr-warm-standby/deploy.sh dev EnableScheduledDrill=false
```

With ARC enabled, routing controls are created **Off**. Turn the primary one on once (the safety
rule then guarantees at least one stays on):

```bash
CLUSTER=$(aws cloudformation describe-stacks --region us-west-2 --stack-name app-patterns-prod-dr-warm-standby-40-dr-routing-automation \
  --query "Stacks[0].Outputs[?OutputKey=='ArcClusterArn'].OutputValue" --output text)
PRIMARY_RC=$(aws cloudformation describe-stacks --region us-west-2 --stack-name app-patterns-prod-dr-warm-standby-40-dr-routing-automation \
  --query "Stacks[0].Outputs[?OutputKey=='ArcRoutingControlPrimaryArn'].OutputValue" --output text)
# the ARC data plane has five endpoints; use any that answers (control-plane API is in us-west-2)
EP=$(aws route53-recovery-control-config describe-cluster --region us-west-2 --cluster-arn $CLUSTER \
  --query 'Cluster.ClusterEndpoints[0].[Endpoint,Region]' --output text)
aws route53-recovery-cluster update-routing-control-state --routing-control-arn $PRIMARY_RC \
  --routing-control-state On --endpoint-url ${EP%	*} --region ${EP#*	}
```

### Route 53 Application Recovery Controller, in depth

Health-check failover asks "can Route 53's checkers reach your endpoint?" and acts on the answer.
That is usually right, but it fails in two ways: checkers may not see what users see (partial
network partitions, a health endpoint that lies), and it cannot express a *decision* ("we are
failing over at 14:00 whatever the checks say"). ARC separates the decision from the observation:

* A **cluster** is a set of five Regional endpoints that store routing control states with a
  99.99% availability SLA; the data plane keeps working when any Region, including the one you
  are failing away from, is down.
* A **routing control** is a boolean switch. A Route 53 health check of type `RECOVERY_CONTROL`
  reports healthy exactly when the switch is On, so the PRIMARY/SECONDARY records follow the
  switches.
* **Safety rules** are assertions evaluated on every change: this pattern's rule requires at
  least one Region On, so "both Off" is rejected. Gating rules can require an approval switch.
* **Readiness checks** continuously compare resource sets across cells (here: the two ALBs and
  the two clusters): instance counts, quotas, configuration, and report READY / NOT_READY per
  cell. They are an audit of the standby, not a trigger.
* Changing a routing control is an IAM-controlled API call, logged in CloudTrail; this is what
  the runbook does in `FlipRoutingControlsToDr` (DR On and primary Off in one atomic update,
  trying each cluster endpoint until one answers, which is the documented best practice).

Cost is the trade-off: the cluster bills about USD 2.50/hour whether or not you fail over. Use it
when failover must be a deliberate, auditable decision, when several applications share the
control plane (one cluster serves many control panels), or when regulators ask how you prevent
split-brain routing.

### Failover runbook

```bash
DR=us-west-2; DOC=app-patterns-prod-dr-runbook
aws ssm start-automation-execution --region $DR --document-name $DOC --parameters Mode=planned     # drills, migrations
aws ssm start-automation-execution --region $DR --document-name $DOC --parameters Mode=unplanned   # primary Region impaired
aws ssm start-automation-execution --region $DR --document-name $DOC --parameters Mode=detach      # managed failover impossible
aws ssm describe-automation-step-executions --region $DR --automation-execution-id <id> \
  --query 'StepExecutions[].[StepName,StepStatus]' --output table
```

Planned switchover, managed failover and detach have the same semantics as in
[pilot light](../13-dr-pilot-light/): zero data loss versus seconds of loss versus a standalone
cluster that abandons the global database. After the run, verify `/whoami` on the failover record
(or the standby ALB) reports `role: dr` and a DR-Region `db_host`, check the canary stays green,
and record the achieved RPO (last observed lag) and RTO (execution duration).

### Failback runbook

1. Confirm the original primary cluster has rejoined the global database as a secondary (managed
   failover does this automatically once the Region recovers; after `detach`, recreate the global
   database from the DR cluster and add the original Region as a new secondary).
2. Redeploy or verify the primary Region stacks (`ONLY=10-primary-app deploy.sh`). Its fleet keeps
   working against the DR writer through the global writer endpoint (higher latency), so failback
   can wait for a quiet window.
3. Run `Mode=switchback`: `SwitchoverGlobalCluster` back to the original primary (zero data loss),
   routing controls back to primary On / DR Off (or health check un-inverted), standby fleet back
   to its steady-state size.
4. Validate `/whoami` on the primary, watch lag settle, close the incident with measured numbers.

### DNS

Alias records inherit the ALB's 60 s TTL. Put CloudFront in front (pattern 01, layer 40) with the
failover record as its origin if you want users to see no DNS change at all. ARC flips are
authoritative within seconds; health-check flips need three failed checks (~30 s) plus TTL.

## Validation

Functional (dev):

```bash
P=us-east-1; D=us-west-2; PROJECT=app-patterns; ENV=dev
DR_ALB=$(aws cloudformation describe-stacks --region $D --stack-name $PROJECT-$ENV-dr-warm-standby-30-dr-warm-standby \
  --query "Stacks[0].Outputs[?OutputKey=='AlbDnsName'].OutputValue" --output text)
curl -s http://$DR_ALB/whoami        # {"region": "us-west-2", "role": "dr", ..., "db_host": <global writer in us-east-1>}
curl -s http://$DR_ALB/db-check.txt  # db: ok (read through the secondary; writes would be refused)
aws synthetics get-canary-runs --region $D --name $PROJECT-$ENV --query 'CanaryRuns[0].Status.State'   # PASSED
aws secretsmanager get-secret-value --region $D --secret-id $PROJECT/$ENV/app-config --query SecretString --output text   # the replicated config
```

Game day (the failure injections):

```bash
# 1. Drill: scale to full size, validate, hold, scale back. Time the healthy-target step = compute RTO.
ID=$(aws ssm start-automation-execution --region $D --document-name $PROJECT-$ENV-dr-runbook \
  --parameters Mode=drill,DrillHoldMinutes=5 --query AutomationExecutionId --output text)
watch -n 15 "aws ssm describe-automation-step-executions --region $D --automation-execution-id $ID \
  --query 'StepExecutions[].[StepName,StepStatus]' --output table"

# 2. Rot the standby on purpose: block the ALB -> instance path and watch the canary and the
#    standby-no-healthy-hosts alarm fire within ~10 minutes, then repair by redeploying layer 30.
SG=$(aws cloudformation describe-stacks --region $D --stack-name $PROJECT-$ENV-dr-warm-standby-30-dr-warm-standby \
  --query "Stacks[0].Outputs[?OutputKey=='AppSecurityGroupId'].OutputValue" --output text)
ALB_SG=$(aws cloudformation describe-stacks --region $D --stack-name $PROJECT-$ENV-dr-warm-standby-30-dr-warm-standby \
  --query "Stacks[0].Outputs[?OutputKey=='AlbSecurityGroupId'].OutputValue" --output text)
aws ec2 revoke-security-group-ingress --region $D --group-id $SG --protocol tcp --port 80 --source-group $ALB_SG
ONLY=30-dr-warm-standby patterns/14-dr-warm-standby/deploy.sh dev     # repair (CloudFormation restores the rule)

# 3. Planned failover and failback (zero data loss): the full runbook both ways.
aws ssm start-automation-execution --region $D --document-name $PROJECT-$ENV-dr-runbook --parameters Mode=planned
# ... verify /whoami via the failover record or the standby ALB, then:
aws ssm start-automation-execution --region $D --document-name $PROJECT-$ENV-dr-runbook --parameters Mode=switchback

# 4. Simulate the primary application dying (database intact): scale the primary fleet to 0 and
#    watch DNS move on its own (health checks) within ~1 min; restore with --min-size 2 --desired-capacity 2.
aws autoscaling update-auto-scaling-group --region $P --auto-scaling-group-name $PROJECT-$ENV-app-asg --min-size 0 --desired-capacity 0
```

Expected observations: the drill reaches the expected healthy count in 3-6 minutes and returns to
standby size after the hold; test 2 turns `DR-STANDBY-UNHEALTHY` to ALARM and back to OK after the
repair; test 3 completes in 5-10 minutes each way with `db: ok` on the promoted side; test 4 shows
the primary health check at 0 and the SECONDARY record answering, with no runbook involved.

## Cleanup

```bash
EMPTY_BUCKETS=true patterns/14-dr-warm-standby/destroy.sh dev
```

DR stacks first (the secondary must leave the global database), then the primary. In prod, switch
off deletion protection on the clusters, the global cluster and the ALBs; final snapshots and KMS
keys are retained. If ARC was enabled, deleting the stack deletes the cluster and its hourly
charge; if a failover left the DR cluster as writer, run `switchback` first.

## Variations and related patterns

* **Active-passive versus active-active.** Warm standby is active-passive: one writer, one
  Region serving. If you need both Regions to serve users (latency, near-zero RTO) the data tier
  changes: DynamoDB global tables or Aurora with write forwarding, conflict handling, idempotent
  writes, latency-based routing. That is [multi-Region active-active](../15-multi-region-active-active/);
  choose it only when the application can be made to tolerate it.
* **Global Accelerator** instead of DNS failover: two static anycast IPs, health-based traffic
  dials, failover in seconds without TTL concerns; combine with ARC for deterministic control.
* **Containers:** replace the Auto Scaling groups with ECS services (desired count 1-2 in the
  standby) from [microservices on ECS Fargate](../03-microservices-ecs-fargate/) and enable
  `EnableEcrReplication`.
* **Read traffic to the standby:** a `reports.example.com` weighted record to both ALBs sends
  real users to the standby every day.
* **Cell-based architecture:** ARC's cells and readiness checks generalise to N cells per Region;
  see [cell-based architecture](../16-cell-based-architecture/).
* **Down the ladder:** [pilot light](../13-dr-pilot-light/) when idle compute is not justified;
  [backup and restore](../12-dr-backup-restore/) underneath everything for logical corruption.
* **Decision guide:** [docs/decision-guides/disaster-recovery.md](../../docs/decision-guides/disaster-recovery.md).

## Real-world examples

* **Retail checkout and payments:** minutes of downtime are measurable revenue; standby at 30% of
  production, monthly drills during the lowest-traffic hour, ARC because the failover decision
  involves the payment provider and must be auditable.
* **Banking core services:** regulator-mandated RTO in minutes with annual evidence; readiness
  checks and drill reports are the evidence pack; planned switchovers double as major-upgrade
  rehearsals.
* **Healthcare (clinical systems):** clinicians cannot wait for a pilot light to boot; a warm
  standby with a deep `/health` (database round trip) and a 1-minute canary.
* **SaaS with an SLA:** 99.95% commitments leave ~22 minutes of downtime a month; a 5-minute
  Regional failover keeps a bad month inside the budget.
* **Telecom customer portals:** bill-day traffic peaks; the standby `MaxSize` and quotas are
  sized for peak, and the drill is scheduled the week before billing runs.

## References

* [AWS Well-Architected: Disaster recovery options in the cloud](https://docs.aws.amazon.com/whitepapers/latest/disaster-recovery-workloads-on-aws/disaster-recovery-options-in-the-cloud.html)
* [AWS Well-Architected reliability pillar: REL 13 plan for disaster recovery](https://docs.aws.amazon.com/wellarchitected/latest/reliability-pillar/plan-for-disaster-recovery-dr.html)
* [Amazon Aurora Global Database: switchover and failover](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/aurora-global-database-disaster-recovery.html)
* [Aurora Global Database writer endpoint](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/aurora-global-database-connecting.html)
* [Route 53 Application Recovery Controller developer guide](https://docs.aws.amazon.com/r53recovery/latest/dg/what-is-route53-recovery.html)
* [ARC: routing control, safety rules and best practices for cluster endpoints](https://docs.aws.amazon.com/r53recovery/latest/dg/routing-control.html)
* [ARC: readiness checks](https://docs.aws.amazon.com/r53recovery/latest/dg/recovery-readiness.html)
* [Route 53 failover routing and health checks](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/dns-failover.html)
* [CloudWatch Synthetics canaries](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/CloudWatch_Synthetics_Canaries.html)
* [Systems Manager Automation actions reference](https://docs.aws.amazon.com/systems-manager/latest/userguide/automation-actions.html)
* [EventBridge Scheduler: universal targets](https://docs.aws.amazon.com/scheduler/latest/UserGuide/managing-targets-universal.html)
* [Secrets Manager multi-Region secrets](https://docs.aws.amazon.com/secretsmanager/latest/userguide/create-manage-multi-region-secrets.html)
* [Service Quotas: request templates](https://docs.aws.amazon.com/servicequotas/latest/userguide/organization-templates.html)
* [EC2 On-Demand instance quotas (vCPU-based)](https://docs.aws.amazon.com/ec2/latest/instancetypes/ec2-instance-quotas.html)
* [AWS Global Accelerator](https://docs.aws.amazon.com/global-accelerator/latest/dg/what-is-global-accelerator.html)
