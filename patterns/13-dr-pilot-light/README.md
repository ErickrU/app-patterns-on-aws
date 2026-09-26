# 13. Disaster recovery: pilot light

`Pillars: Reliability · Cost Optimization` · `Complexity: medium-high` · `Cost tier: $$ (dev ≈ USD 260/month for both Regions, prod ≈ USD 1,300/month, of which the pilot light ≈ USD 300)`

The second rung of the DR ladder. The primary Region runs the whole application; the DR Region
keeps the *data* live (an Aurora Global Database secondary cluster replicating with sub-second lag)
and the *infrastructure* ready (VPC, security groups, load balancer, launch template, Auto Scaling
group) but at zero instances. Like the pilot light of a gas boiler, the flame is small and always
on, and the burners ignite in minutes when you turn the knob. One Systems Manager Automation
runbook turns the knob: promote the database, scale the fleet, flip DNS, notify.

## TL;DR

* Primary Region: VPC, ALB, Auto Scaling group (2 instances in dev, 3 in prod), Aurora MySQL
  Global Database primary cluster. DR Region: same VPC and ALB shape, Auto Scaling group with
  `MinSize 0 / DesiredCapacity 0 / MaxSize N`, Aurora secondary cluster with one reader instance.
* Storage-level replication between the clusters typically lags under a second and costs no
  database CPU. **RPO is seconds.** The fleet needs 5-10 minutes to boot and the promotion about
  a minute: **RTO is 15-30 minutes** end to end, most of it instance start-up.
* Failover is a runbook, not a wiki page: an SSM Automation document with four modes
  (`planned` switchover with zero data loss, `unplanned` managed failover, `detach` last resort,
  `switchback` for failback) that anyone on call can start with one command from the DR Region.
* Route 53 failover records (optional, the pattern does not need a real domain) route to the
  primary ALB while its health check passes and to the DR ALB otherwise; a planned failover
  inverts the health check to force the switch.
* Credentials travel with the data: the database secret is a Secrets Manager multi-Region secret
  readable in the DR Region even when the primary Region is gone. Instances discover the global
  writer endpoint at boot, so the same launch template works in both Regions.
* A DR readiness dashboard and a `DR-NOT-READY` composite alarm (replication lag, health check)
  live in the DR Region, where they still work during a primary outage.

## Problem and context

Backup and restore ([pattern 12](../12-dr-backup-restore/)) is cheap but slow: hours to rebuild
and restore. Many customer-facing workloads can tolerate half an hour of downtime in a Regional
disaster but not half a day, and cannot lose a day of orders. The database is almost always the
long pole: restoring a multi-hundred-GB database from a snapshot takes hours, while compute can be
recreated in minutes from a launch template. Pilot light spends money exactly where the RTO is
won, on the database, and nothing on idle compute.

The DR strategies ladder, with this pattern in context:

| Strategy | What runs in the DR Region | Typical RTO | Typical RPO | Relative cost | Pattern |
|---|---|---|---|---|---|
| Backup and restore | Nothing; data copies in a vault | Hours | Hours to minutes | $ | [12](../12-dr-backup-restore/) |
| **Pilot light** | Data replicated live, compute switched off | Tens of minutes | Seconds | $$ | this one |
| Warm standby | Scaled-down but fully functional copy | Minutes | Seconds | $$$ | [14](../14-dr-warm-standby/) |
| Multi-site active-active | Full capacity, serving traffic | Near zero | Near zero | $$$$ | [15](../15-multi-region-active-active/) |

Definitions: **RPO** is the data you may lose, measured in time; **RTO** is how long the service
may be down. The rule that organises the ladder: **RPO is improved by replication frequency, RTO by
capacity that is already running**. Pilot light replicates continuously (RPO seconds) but runs no
compute (RTO tens of minutes). Warm standby adds running compute to buy minutes.

HA is not DR: the primary Region's Multi-AZ Aurora and multi-AZ Auto Scaling group survive a data
centre failure automatically (pattern 01). Pilot light is for the failure of the Region itself, or
of a Regional service you depend on, and it needs a human decision to invoke.

## When to use it / when not to use it

Use it when:

* The business accepts an RTO of 15-60 minutes and needs an RPO of seconds.
* The data tier supports continuous cross-Region replication: Aurora Global Database (this
  pattern), DynamoDB global tables, S3 replication, ElastiCache Global Datastore.
* Compute is stateless and recreated from a launch template, AMI or container image, so a fleet at
  zero costs nothing and boots unattended.
* The DR budget is roughly a database replica plus a few idle load balancers: 20-30% of the
  primary Region's bill.

Do not use it when:

* The RTO is a few minutes or the standby must be validated with real traffic: go to
  [warm standby](../14-dr-warm-standby/).
* Instances take a long time to become useful (large caches to warm, JVMs with 10-minute
  start-ups, licences to activate): the RTO will be dominated by that, and warm standby is the fix.
* The data is in a store without cross-Region replication (self-managed databases on EBS): use
  [backup and restore](../12-dr-backup-restore/) or re-platform first.
* You cannot afford a memory-optimised Aurora instance in the DR Region: Aurora Global Database
  requires db.r* classes (or Serverless v2); a burstable secondary is not accepted.

## Architecture

```mermaid
flowchart LR
    Users([Users]) --> R53[Route 53 failover records<br/>health check on primary ALB]
    subgraph Primary["Primary Region (us-east-1) - full application"]
        ALB1[ALB]
        ASG1[Auto Scaling group<br/>desired 2 / 3 prod<br/>AL2023 Graviton]
        DB1[(Aurora MySQL<br/>global database PRIMARY cluster<br/>writer + reader in prod)]
        SEC1[Secrets Manager<br/>db secret]
        ALB1 --> ASG1 --> DB1
        ASG1 -.-> SEC1
    end
    subgraph DR["DR Region (us-west-2) - pilot light"]
        ALB2[ALB + target group<br/>already created]
        ASG2[Auto Scaling group<br/>min 0 / desired 0 / max N]
        DB2[(Aurora SECONDARY cluster<br/>1 reader, storage replication<br/>lag under 1 s)]
        SEC2[Secret replica<br/>same name]
        SSM[SSM Automation runbook<br/>promote - scale - flip DNS - notify]
        DASH[DR readiness dashboard<br/>DR-NOT-READY alarm]
        ALB2 -.-> ASG2 -.-> DB2
        ASG2 -.-> SEC2
    end
    R53 -->|PRIMARY| ALB1
    R53 -.->|SECONDARY| ALB2
    DB1 ==>|storage-level replication| DB2
    SEC1 ==>|multi-Region secret| SEC2
    SSM -->|FailoverGlobalCluster| DB2
    SSM -->|UpdateAutoScalingGroup| ASG2
    SSM -->|UpdateHealthCheck| R53
```

The pilot light in one sentence: everything that takes long to create (network, load balancer,
database with its data, credentials, runbook) exists; everything that is cheap to create (EC2
instances) does not.

## Components

| Service | Role in this pattern | Why this service | Alternatives |
|---|---|---|---|
| Amazon Aurora Global Database | One global cluster, a primary cluster in the primary Region, a secondary cluster in the DR Region. Replication happens in the storage layer with typical lag under 1 s; the secondary serves reads and is promoted to writer at failover. | Purpose-built cross-Region replication with managed switchover (zero data loss) and managed failover (re-syncs the old primary automatically). RPO seconds, promotion in about a minute. | RDS cross-Region read replica (logical replication, higher lag, manual promotion), DynamoDB global tables (pattern 15). |
| Aurora Serverless v2 (dev) / db.r7g (prod) | dev clusters run `db.serverless` (0.5-8 ACU) to keep two Regions affordable; prod uses memory-optimised provisioned instances as the global database requires. | Serverless v2 is accepted in global databases and scales to zero-ish cost; prod needs predictable performance. | Provisioned everywhere (dev ≈ USD 400/month more). |
| AWS Secrets Manager (multi-Region secret) | The database credentials, generated once, replicated to the DR Region with the same name. | Aurora's own managed password feature is not supported for global database members, and a secret in only one Region is unreadable when that Region is down. | Parameter Store with manual copies; baking credentials into AMIs (never). |
| Amazon EC2 Auto Scaling | Primary fleet at production size; DR fleet identical but at desired 0. | A group at zero is free and keeps the launch template, subnets and target group attached, so failover is a single `UpdateAutoScalingGroup`. | Stopped instances (paid EBS, stale patches), warm pools (paid). |
| Application Load Balancer | One per Region, always on, health checks on `/health`. | Creating an ALB takes minutes and needs DNS propagation; keeping the DR one warm costs about USD 20/month and removes both from the RTO. | Create at failover (adds 5-10 min and a DNS change). |
| Amazon Route 53 | Health check on the primary ALB, failover routing policy (PRIMARY/SECONDARY alias records) when a hosted zone is supplied. | Health-check-driven DNS failover is the simplest cross-Region traffic switch and needs no code. TTL is the ALB alias default (60 s). | Route 53 Application Recovery Controller routing controls (deterministic, no health-check dependency; see pattern 14), Global Accelerator (static IPs, TCP-level failover). |
| AWS Systems Manager Automation | The failover and failback runbook: promote (three variants), wait, scale out, wait for healthy targets, flip DNS, notify; switchback reverses it. | Runs in the DR Region with its own IAM role, needs no servers or code deployment, and every execution is logged step by step. | Step Functions state machine (more expressive, more moving parts), a shell script on a laptop (unrepeatable). |
| AWS KMS | One key per Region. Aurora encrypts the secondary's storage with the DR key. | A cross-Region secondary must use a key of its own Region; separate keys also limit blast radius. | AWS managed keys. |
| Amazon CloudWatch | `AuroraGlobalDBReplicationLag` alarm, DR reader CPU alarm, Route 53 health check widget, DR readiness dashboard, composite `DR-NOT-READY`. | The pilot light must be watched, or you find out it went out on the day you need it. | Third-party monitoring. |
| Amazon SNS | Alarm topic in each Region; the DR topic receives automation status and RDS global-failover events. | The DR topic keeps paging when the primary Region is unavailable. | EventBridge to an incident tool. |
| Amazon ECR replication (optional) / EC2 Image Builder | Keeps container images or AMIs present in the DR Region before you need them. | An image that only exists in the failed Region turns a 10-minute RTO into a rebuild. | Public AMIs (as this pattern uses), pulling images cross-Region at boot (slow, may fail). |

## Request and data flow

Normal operation:

1. Users resolve the application name. With a hosted zone configured, Route 53 returns the PRIMARY
   alias (primary ALB) because its health check (HTTP `/health` every 10 s from several checker
   Regions) passes. Without a hosted zone, users use the primary ALB name directly.
2. The primary ALB forwards to healthy instances; each instance read its configuration at boot:
   it called `describe-global-clusters` to find the **global writer endpoint** (a DNS name that
   always points at the current writer, in whichever Region), fetched the credentials from the
   secret and wrote `/etc/app.env`.
3. Writes go to the primary cluster; Aurora ships redo log records to the secondary cluster's
   storage in the DR Region asynchronously (`AuroraGlobalDBReplicationLag`, usually < 1,000 ms).
4. The DR reader instance applies the changes and can serve read-only queries (reports,
   analytics) from the DR Region if you wish; the DR ALB has no targets and returns 503.
5. Every minute the DR Region alarms evaluate replication lag; the dashboard shows lag, primary
   health check status, primary ALB traffic and the (zero) DR fleet.

Failover (the runbook, `Mode=unplanned`):

1. Someone on call decides the primary Region is down and starts the automation in the DR Region.
2. `PromoteDatabase` calls `FailoverGlobalCluster --allow-data-loss` on the secondary: within about
   a minute its reader is promoted to writer, the global writer endpoint now points at it, and the
   old primary is marked for re-synchronisation when its Region comes back.
3. `WaitForDrClusterAvailable` and `VerifyDrClusterIsWriter` poll until the cluster reports a writer.
4. `ScaleOutCompute` sets the DR group's `MinSize` and `DesiredCapacity` (2 dev, 3 prod);
   instances boot, run the same user data as in the primary Region, resolve the global writer
   endpoint (now local), read the secret replica and register with the DR ALB.
5. `WaitForHealthyTargets` waits until at least one target passes the ALB health check (3-5 min).
6. DNS: in an unplanned failover the primary health check is already failing, so Route 53 already
   answers with the SECONDARY record; nothing to do. In `Mode=planned` the automation inverts the
   primary health check to force the switch while the primary is still healthy.
7. `Notify` publishes to the DR alarm topic; EventBridge also reports the execution's final status.

## Well-Architected review

### Operational Excellence

* **OPS 4/OPS 8 (observability):** the readiness dashboard and `DR-NOT-READY` alarm live in the
  DR Region and pull cross-Region metrics, so the view survives the primary outage. Automation
  status changes are pushed to the DR topic by EventBridge.
* **OPS 5 (flow into production):** both Regions are deployed by one script from the same
  templates; the DR launch template differs from the primary only in Region-specific values, which
  is the main defence against configuration drift.
* **OPS 6/OPS 7 (deployment risk, readiness):** the failover is a versioned SSM document with
  explicit waits and a switchback mode; the Validation section rehearses it end to end. See
  [resilience testing](../17-resilience-testing/) for running it as a game day.
* **OPS 10 (events):** RDS event subscriptions in both Regions forward `global-failover`,
  `failover` and `failure` events to the alarm topics.

### Security

* **SEC 2/SEC 3 (identities, permissions):** the automation role is scoped to the two clusters,
  the global cluster, one Auto Scaling group, one health check and one topic; instance roles can
  read one secret and describe one global cluster; SSM Session Manager replaces SSH.
* **SEC 5 (network):** three subnet tiers per Region, security groups chained ALB → app → data,
  isolated data subnets without an internet route, non-overlapping CIDRs (10.0/16 and 10.1/16).
* **SEC 6 (compute):** IMDSv2 required, encrypted gp3 root volumes, latest AL2023 AMI resolved per
  Region at deploy time.
* **SEC 8 (data at rest):** Aurora storage encrypted with a customer-managed key per Region (the
  secondary re-encrypts with the DR key), secret encrypted with the primary key (replica with the
  DR Region's AWS managed Secrets Manager key), EBS and log groups encrypted.
* **SEC 9 (data in transit):** `require_secure_transport=ON` on both clusters, TLS 1.2+ listeners
  when a certificate is supplied, Aurora replication over the AWS backbone.
* **SEC 10 (incident response):** the failover runbook is also the security incident runbook for
  a compromised primary Region: detach mode isolates the DR cluster from the global database.

### Reliability

* **REL 2 (network topology):** two independent VPCs; nothing in the DR Region depends on the
  primary VPC at failover time.
* **REL 9 (backups):** Aurora automated backups in both Regions (7/35 days); pair with
  [backup and restore](../12-dr-backup-restore/) for logical-corruption protection, which
  replication does not give you (a `DROP TABLE` replicates in under a second).
* **REL 10 (fault isolation):** the Region is the isolation boundary; the DR Region has its own
  key, topic, secret replica, runbook and dashboard.
* **REL 11 (component failure):** inside each Region, Multi-AZ subnets, ELB health checks and
  Auto Scaling replace instances; prod adds an in-Region Aurora reader for ~30 s failover.
* **REL 12 (testing):** planned switchovers are non-destructive and reversible; run them
  quarterly. The switchback mode makes the drill symmetric.
* **REL 13 (DR):** strategy documented (pilot light), RTO 15-30 min / RPO seconds, failover and
  failback runbooks automated, cost known, DNS TTL considered.
* **REL 1 (quotas):** the DR Region needs EC2 vCPU and Aurora quotas at least equal to the
  primary's; request them in advance (pattern 14 automates the check).

### Performance Efficiency

* **PERF 2 (compute):** Graviton instances, target tracking on CPU in both Regions; the DR
  `MaxSize` equals the primary's so a failed-over fleet can absorb peak load.
* **PERF 3 (data):** the DR reader can take read-only workloads (reports, analytics) at no extra
  cost; write forwarding (not enabled) would let DR-Region clients write through the primary.
* **PERF 4 (network):** alias records with a 60 s TTL; the global writer endpoint avoids
  application reconfiguration after a switchover or failover.

### Cost Optimization

* **COST 5/COST 6:** the DR Region costs a database instance (Serverless v2 in dev), two ALBs'
  worth of hourly charges, NAT gateways and storage: roughly 20-30% of the primary Region.
* **COST 7:** the DR reader is a steady-state instance: Reserved Instances apply; the DR fleet is
  on-demand only during failover.
* **COST 8 (data transfer):** Aurora replication is billed per GB transferred cross-Region
  (about USD 0.02/GB of replicated write I/O); for most OLTP workloads this is tens of dollars.
* **COST 9:** capacity in the DR Region is provisioned by the runbook, not in advance.

### Sustainability

* **SUS 2:** zero idle compute; Serverless v2 in non-prod scales the database with demand.
* **SUS 5:** Graviton instance and database classes.

## Failure modes and resilience

| Failure | Blast radius | Detection | Mitigation (built in) |
|---|---|---|---|
| Primary Region unavailable | Full outage until failover | Route 53 health check fails (~30 s), `DR-NOT-READY` (lag metric disappears), AWS Health | Run the automation `Mode=unplanned`: RTO 15-30 min, RPO = last replication lag (seconds) |
| Primary Aurora cluster down, everything else healthy | Writes fail; `/health` still passes | 5xx alarms in primary, RDS events | Health check path stays shallow by design; either point `HealthCheckPath` at a deep check or fail over `planned`/`unplanned` manually |
| Replication lag grows (write burst, undersized secondary) | RPO grows from seconds to minutes | `aurora-global-replication-lag` alarm | Scale the DR reader class / ACUs; lag is visible before it matters |
| DR reader instance fails | Replication continues into storage; promotion needs an instance | RDS events, CPU/lag metrics | Aurora replaces the instance; the runbook waits for `available` |
| Failover attempted while primary is reachable (`unplanned` by mistake) | Split-brain risk | Automation logs | `planned` is the default in drills; `unplanned` requires an explicit parameter; document the decision rule |
| DR fleet cannot launch (quota, AMI missing, subnet full) | RTO blown | `WaitForHealthyTargets` fails, automation status Failed | Pre-request quotas (REL 1); AMI resolved per Region from SSM; drills catch it |
| Secret unreadable in DR | Instances boot without DB access | `db-check.txt` reports unreachable; 5xx | Multi-Region replica read from the local Region; instance role scoped to the replica ARN |
| Route 53 health check inverted and forgotten | Traffic stays on DR after failback | Dashboard health check widget | `switchback` mode restores `Inverted=false`; check `aws route53 get-health-check` in the failback checklist |
| Both Regions writable (detach used, primary recovers) | Divergent data | RDS events; application errors | After detach, the old primary must be treated as read-only or deleted; rebuild the global database from the DR cluster |

Recovery objectives as shipped: **RPO ≈ replication lag (typically < 1 s, alarmed at 1 s)**;
**RTO ≈ 15-30 minutes** (promotion ≈ 1-2 min, instance boot and health ≈ 5-10 min, DNS ≈ 1-2 min,
plus the human decision time, which is usually the largest term).

## Scaling and performance

* **Database.** The secondary must be sized to become the writer: use the same class as the
  primary writer in prod (it is the only prod instance in the DR Region). Serverless v2 in dev
  scales itself; the `ServerlessMaxCapacity` of the DR cluster must cover production load.
* **Compute.** The DR group's `MaxSize` equals the primary's. Target tracking on CPU takes over
  after the runbook sets the baseline. Scheduled actions in the primary group are not copied;
  add them to the DR group if you rely on them.
* **Boot time is the RTO.** Everything the instance installs at boot (packages, agents, the
  application itself) adds minutes. Bake an AMI with EC2 Image Builder and distribute it to the
  DR Region (a distribution configuration copies every new AMI automatically) to cut boot to
  under a minute; for containers, enable `EnableEcrReplication`.
* **Read scaling in DR.** Point reporting jobs at the DR cluster's reader endpoint; it costs
  nothing extra and keeps the DR database warm (buffer pool populated), which shortens the
  performance dip after promotion.

## Security controls

| Layer | Control |
|---|---|
| Network | Two VPCs with public / private-app / isolated-data subnets, flow logs, per-tier security groups, no SSH |
| Compute | IMDSv2, encrypted gp3, SSM Session Manager, least-privilege instance roles (one secret, one global cluster), same launch template shape in both Regions |
| Database | Storage encryption with a per-Region CMK, `require_secure_transport`, not publicly accessible, deletion protection in prod (cluster and global cluster), 35-day backups in prod, no credentials in templates (dynamic reference) |
| Secrets | Multi-Region secret, generated by Secrets Manager, encrypted, read by role at runtime |
| Automation | Dedicated IAM role with `aws:SourceArn` condition on the trust policy, actions scoped to named clusters, group, health check and topic; every step logged |
| DNS | Health-check-driven failover; health check on `/health` only (no admin paths exposed) |
| Audit | RDS event subscriptions, automation status events, CloudTrail for every RDS/Route 53 call |

Not included (deliberately): WAF and CloudFront (add [pattern 01](../01-three-tier-web-app/)'s
edge layer in front of the failover record), secret rotation (needs a rotation function that
updates the cluster and both secret Regions), AWS Config and GuardDuty ([security baseline](../20-security-baseline/)).

## Cost model

Indicative monthly cost, on-demand, `us-east-1` + `us-west-2`, excluding data transfer out.

| Component | dev (as shipped) | prod (as shipped) | Notes |
|---|---|---|---|
| Primary: EC2 fleet | 2 x t4g.small ≈ 25 | 3 x m7g.large ≈ 180 | Savings Plans apply |
| Primary: Aurora | Serverless v2 0.5-4 ACU ≈ 45-90 + storage | 2 x db.r7g.large ≈ 400 + storage + I/O | Global database requires r-class in prod |
| Primary: NAT, ALB, KMS, SNS, logs | ≈ 60 | ≈ 140 (3 NAT) | |
| **DR: Aurora secondary + reader** | Serverless v2 0.5 ACU ≈ 45 + storage | 1 x db.r7g.large ≈ 200 + storage | The pilot light's flame |
| **DR: replicated write I/O + transfer** | ≈ 2 | ≈ 20-50 | 0.02/GB transfer + replicated write I/O |
| **DR: ALB (idle), NAT, KMS, SNS** | ≈ 55 | ≈ 125 (3 NAT) | NAT gateways are the avoidable part: 1 in dev |
| **DR: EC2 fleet** | 0 | 0 | Only during failover or drills |
| Route 53 health check (fast interval) | ≈ 1 | ≈ 1 | + hosted zone 0.50 |
| CloudWatch (alarms, dashboard), SSM | ≈ 5 | ≈ 8 | Automation executions are free |
| **Total** | **≈ USD 240-290** | **≈ USD 1,100-1,400** | DR Region ≈ 100 (dev) / 300-380 (prod) |

Cost levers: one NAT gateway in the DR Region even in prod (accepting a single point of egress
failure during DR only), a headless secondary (no reader instance, ≈ 200/month saved, +10 min RTO to
create one at failover), Reserved Instances for the DR reader, and destroying dev at night with
`destroy.sh`.

## Observability

| Source | Metric | Healthy looks like | Alarm |
|---|---|---|---|
| AWS/RDS (DR cluster) | `AuroraGlobalDBReplicationLag` (ms) | < 1,000 | > threshold for 5 min; missing data breaching |
| AWS/RDS (DR cluster) | `AuroraGlobalDBReplicatedWriteIO`, `AuroraGlobalDBDataTransferBytes` | Follows primary write rate | Dashboard |
| AWS/RDS (DR cluster) | `CPUUtilization` | < 60% | > 80% for 15 min |
| AWS/Route53 (us-east-1) | `HealthCheckStatus` of the primary check | 1 | < 1 for 2 min (alarm only when DR Region is us-east-1) |
| AWS/AutoScaling (DR) | `GroupDesiredCapacity`, `GroupInServiceInstances` | 0 in steady state; equal after failover | Dashboard |
| AWS/ApplicationELB (DR) | `HealthyHostCount` | 0 idle; ≥ 1 after failover | Dashboard |
| AWS/ApplicationELB (primary) | `RequestCount`, 5xx | Business as usual | Primary Region alarms (add pattern 01 layer 50 if needed) |

**Composite alarm.** `<project>-<env>-DR-NOT-READY` in the DR Region = replication lag alarm (OR
health check alarm when available). Page on it: it means the pilot light cannot be relied upon.

**Events.** RDS event subscriptions (`global-failover`, `failover`, `failure`, `maintenance`) in
both Regions; SSM automation execution status (Success/Failed/TimedOut/Cancelled) via EventBridge in
the DR Region; every automation step is visible in Systems Manager → Automation with inputs and
outputs.

**Logs.** `/<project>/<env>/pilot-light/app` in each Region (nginx access/error, user data
including the endpoint discovery and the `db-check` result), `/<project>/<env>/vpc/flow-logs`,
Aurora `error` and `slowquery` logs exported to CloudWatch Logs.

**Dashboard.** `<project>-<env>-dr-readiness` (DR Region): replication lag with threshold line,
primary health check status (cross-Region), replicated write I/O, primary ALB traffic and 5xx
(cross-Region), DR fleet desired vs in service, DR ALB healthy targets, DR cluster CPU, alarms.

## Deployment

Prerequisites:

* AWS CLI v2, Python 3, permissions for IAM, KMS, RDS, EC2, ELB, Route 53, SSM in two Regions.
* Two Regions where Aurora MySQL 3 global databases are available (all large commercial Regions).
  Defaults `PRIMARY_REGION=us-east-1`, `DR_REGION=us-west-2`; prod needs three AZs in both.
* Optional: a Route 53 public hosted zone (`HostedZoneId`, `DomainName`) for failover records, and
  ACM certificates in **both** Regions if you want HTTPS listeners.
* Use a distinct `PROJECT_NAME` per pattern in the same account: export names would collide.
  Aurora cluster identifiers must also be unique across Regions (they are: `-aurora-primary` and
  `-aurora-dr`).

Stack order and Regions (the pattern ships its own `deploy.sh`; the generic script is single-Region):

| Layer | Region | Stack suffix | Creates | Typical time |
|---|---|---|---|---|
| `00-primary-network.yaml` | primary | `-00-primary-network` | VPC 10.0.0.0/16, subnets, NAT, S3 endpoint, flow logs | 3-4 min |
| `10-primary-app.yaml` | primary | `-10-primary-app` | KMS, SNS, SGs, multi-Region secret, global cluster + primary cluster + instances, ALB, launch template, ASG, optional ECR replication | 15-20 min |
| `20-dr-network.yaml` | DR | `-20-dr-network` | VPC 10.1.0.0/16 (same shape) | 3-4 min |
| `30-dr-pilot-light.yaml` | DR | `-30-dr-pilot-light` | KMS, SNS, SGs, secondary cluster + reader, ALB, launch template, ASG at 0 | 15-20 min |
| `40-dr-failover-automation.yaml` | DR | `-40-dr-failover-automation` | Route 53 health check (+ records), SSM document + role, alarms, dashboard, event rules | 2 min |

`deploy.sh` deploys the primary Region first, reads `GlobalClusterIdentifier`, `DbSecretName`,
`DbEngineVersion`, `DbClusterArn`, `AlbDnsName`, `AlbCanonicalHostedZoneId` and `AlbFullName` from
the primary app stack and passes them to the DR stacks. The secondary cluster can only be created
once the global cluster exists, which is why the order is fixed.

```bash
# dev, no domain (health check still created; use the ALB names to test)
patterns/13-dr-pilot-light/deploy.sh dev

# prod with failover records (edit parameters/prod/*.json: certificates, hosted zone, e-mail)
PRIMARY_REGION=us-east-1 DR_REGION=us-west-2 patterns/13-dr-pilot-light/deploy.sh prod

# one layer, one override
ONLY=40-dr-failover-automation patterns/13-dr-pilot-light/deploy.sh dev HealthCheckPath=/health
```

### Failover runbook

Decision first: is the primary Region really unavailable (AWS Health Dashboard, your canaries,
the `DR-NOT-READY` alarm), or is it a partial failure that Multi-AZ will absorb? Pilot light
failover costs 15-30 minutes of downtime and, in `unplanned` mode, up to a few seconds of data;
it should not be triggered by a single alarm.

```bash
DR=us-west-2; DOC=app-patterns-prod-dr-failover
# Planned (primary healthy): zero data loss, reversible - use this for drills and migrations.
aws ssm start-automation-execution --region $DR --document-name $DOC --parameters Mode=planned
# Unplanned (primary Region impaired): managed failover, Aurora re-adds the old primary later.
aws ssm start-automation-execution --region $DR --document-name $DOC --parameters Mode=unplanned
# Last resort (managed failover fails, e.g. engine versions diverged): detach and promote.
aws ssm start-automation-execution --region $DR --document-name $DOC --parameters Mode=detach
# Follow progress
aws ssm describe-automation-step-executions --region $DR --automation-execution-id <id> \
  --query 'StepExecutions[].[StepName,StepStatus]' --output table
```

What the three database modes mean for Aurora Global Database:

* **Planned switchover** (`SwitchoverGlobalCluster`, called in the primary Region): Aurora waits
  for the secondary to catch up, promotes it, and demotes the old primary to a secondary. No data
  loss, replication topology preserved, a few minutes of write unavailability. Requires both
  Regions healthy.
* **Managed failover** (`FailoverGlobalCluster --allow-data-loss`, called in the DR Region):
  promotes the secondary immediately; unreplicated transactions (the current lag) are lost. When
  the old primary Region recovers, Aurora rebuilds it as a secondary automatically, so failback is
  a switchover. Recommended for real disasters.
* **Detach and promote** (`RemoveFromGlobalCluster`): the secondary becomes a standalone cluster in
  about a minute and the global database is left behind. Use only when managed failover is not
  possible. Afterwards the old primary must never take writes again (delete it or keep it
  read-only), and a new global database must be created from the DR cluster to regain DR.

After the automation finishes: check `http://<dr-alb>/whoami` (`"role": "dr"`, `db_host` in the
DR Region), `/db-check.txt` (`db: ok`), and the application's own smoke tests; then communicate
the achieved RPO (last observed replication lag) to stakeholders.

### Failback runbook

1. Confirm the original Region is healthy and that its cluster has rejoined the global database as
   a secondary (`aws rds describe-global-clusters`: the old primary shows `IsWriter: false` and
   status `available`). After a managed failover Aurora does this by itself; after `detach` you
   must create a new global database from the DR cluster and add the original Region as a
   secondary (`create-global-cluster --source-db-cluster-identifier <dr-arn>`, then a new cluster
   in the original Region with `--global-cluster-identifier`).
2. Redeploy or verify the primary Region stacks (`ONLY=10-primary-app deploy.sh`); the fleet there
   is running but pointed, via the global writer endpoint, at the DR Region: latency is higher but
   it works, which is why failback is not urgent.
3. At a quiet time run `Mode=switchback`: `SwitchoverGlobalCluster` back to the original primary
   (zero data loss), restore the primary health check (`Inverted=false`), scale the DR fleet to 0.
4. Validate `/whoami` on the primary ALB (`db_host` back in the primary Region), watch replication
   lag settle in the DR Region, and close the incident with the measured RTO/RPO.

### DNS

Alias records inherit the ALB's 60 s TTL, so clients follow a failover within about a minute after
the health check flips. If you front the application with CloudFront (pattern 01), configure the
failover record as CloudFront's origin: users never see a DNS change. For deterministic control
that does not depend on health checkers reaching your endpoint, Route 53 Application Recovery
Controller routing controls replace the health check: pattern 14 implements them.

## Validation

Functional (dev):

```bash
P=us-east-1; D=us-west-2; PROJECT=app-patterns; ENV=dev
PRI_ALB=$(aws cloudformation describe-stacks --region $P --stack-name $PROJECT-$ENV-dr-pilot-light-10-primary-app \
  --query "Stacks[0].Outputs[?OutputKey=='AlbDnsName'].OutputValue" --output text)
DR_ALB=$(aws cloudformation describe-stacks --region $D --stack-name $PROJECT-$ENV-dr-pilot-light-30-dr-pilot-light \
  --query "Stacks[0].Outputs[?OutputKey=='AlbDnsName'].OutputValue" --output text)
curl -s http://$PRI_ALB/whoami        # role primary, db_host = global writer endpoint
curl -s http://$PRI_ALB/db-check.txt  # db: ok
curl -s -o /dev/null -w '%{http_code}\n' http://$DR_ALB/health   # 503: pilot light is off
aws cloudwatch get-metric-statistics --region $D --namespace AWS/RDS --metric-name AuroraGlobalDBReplicationLag \
  --dimensions Name=DBClusterIdentifier,Value=$PROJECT-$ENV-aurora-dr --statistics Maximum --period 60 \
  --start-time $(date -u -v-10M +%FT%TZ 2>/dev/null || date -u -d '10 min ago' +%FT%TZ) --end-time $(date -u +%FT%TZ)
```

Game day (the failure injection; dev first, then a prod drill in a maintenance window):

```bash
# 1. Planned failover: the whole runbook, zero data loss. Time it: this is your RTO.
ID=$(aws ssm start-automation-execution --region $D --document-name $PROJECT-$ENV-dr-failover \
  --parameters Mode=planned --query AutomationExecutionId --output text)
watch -n 15 "aws ssm describe-automation-step-executions --region $D --automation-execution-id $ID \
  --query 'StepExecutions[].[StepName,StepStatus]' --output table"
curl -s http://$DR_ALB/whoami          # role dr, db_host now in us-west-2
curl -s http://$DR_ALB/db-check.txt    # db: ok - written through the promoted cluster
# With a hosted zone: dig +short app.example.com now returns the DR ALB addresses.

# 2. Write in DR, read it back after failback to prove data flowed both ways (use the mysql
#    client from an instance via SSM Session Manager; credentials from the secret replica).

# 3. Failback.
aws ssm start-automation-execution --region $D --document-name $PROJECT-$ENV-dr-failover --parameters Mode=switchback
curl -s http://$PRI_ALB/whoami         # db_host back in us-east-1; DR fleet back to 0

# 4. Simulate a Regional outage of the primary application (not the database): scale the
#    primary fleet to 0 and watch the Route 53 health check fail within ~30 s and the DR-NOT-READY
#    dashboard widget drop to 0. Then run Mode=unplanned and observe the RPO (lag at that moment).
aws autoscaling update-auto-scaling-group --region $P --auto-scaling-group-name $PROJECT-$ENV-app-asg --min-size 0 --desired-capacity 0
```

Expected observations: test 1 completes in 15-25 minutes with every step `Success`; the DR ALB
serves the application with `db: ok`; replication lag in the *primary* Region now appears (roles
swapped). Test 3 returns to the original topology within ~10 minutes. Test 4 shows the health check
at 0 and, with records, DNS answering with the DR ALB before the automation even starts. Restore
the primary fleet afterwards (`--min-size 2 --desired-capacity 2`).

## Cleanup

```bash
patterns/13-dr-pilot-light/destroy.sh dev
```

The DR stacks are deleted first so the secondary cluster leaves the global database before the
primary cluster and the global cluster are removed. In prod, switch off deletion protection on both
clusters, the global cluster and the ALBs first; final snapshots and KMS keys (30-day window) are
retained by design. If a failover left the DR cluster as the writer, run `Mode=switchback` before
destroying.

## Variations and related patterns

* **Headless secondary:** remove `DrReaderInstance` to save the reader's cost; the runbook must
  then create an instance before promotion (+10 minutes RTO). Good for low-value environments.
* **Deep health check:** point `HealthCheckPath` at an endpoint that also checks the database
  (`SELECT 1`) so a database-only outage triggers automatic DNS failover; pair it with an alarm
  before you automate the promotion itself.
* **Baked AMIs:** an EC2 Image Builder pipeline with a distribution configuration to the DR
  Region removes package installation from boot time; containers use `EnableEcrReplication`.
* **Aurora PostgreSQL** works identically (engine `aurora-postgresql`, family `aurora-postgresql16`).
* **Climb the ladder:** [warm standby](../14-dr-warm-standby/) keeps a scaled-down fleet running,
  adds a canary against the DR ALB, scheduled drills and Route 53 Application Recovery Controller;
  [active-active](../15-multi-region-active-active/) serves from both Regions with DynamoDB global
  tables.
* **Foundation:** keep [backup and restore](../12-dr-backup-restore/) underneath for logical
  corruption; replication faithfully copies mistakes.
* **Decision guide:** [docs/decision-guides/disaster-recovery.md](../../docs/decision-guides/disaster-recovery.md).

## Real-world examples

* **E-commerce (mid-size):** storefront and order database; RTO 30 min accepted by the business
  because checkout downtime is expensive but a running second fleet is more expensive still.
  Quarterly planned switchovers during the lowest-traffic hour double as database maintenance drills.
* **Insurance / financial back office:** policy administration with strict RPO (seconds) and a
  regulator-mandated DR test each year; the switchover/switchback pair produces the evidence.
* **Healthcare SaaS:** patient scheduling with data residency in-country: primary and DR Regions
  within the same jurisdiction, pilot light chosen because the standby must exist but idle
  compute in a second Region is hard to justify per tenant.
* **Public sector:** citizen portals with predictable low traffic and a legal continuity plan;
  pilot light meets the 1-hour RTO in the plan at a fraction of an active standby.
* **Media / publishing:** CMS database replicated globally; the DR reader doubles as the
  analytics endpoint, so the "idle" replica earns its keep.

## References

* [AWS Well-Architected: Disaster recovery options in the cloud](https://docs.aws.amazon.com/whitepapers/latest/disaster-recovery-workloads-on-aws/disaster-recovery-options-in-the-cloud.html)
* [Amazon Aurora Global Database](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/aurora-global-database.html)
* [Aurora Global Database: configuration requirements (instance classes, naming)](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/aurora-global-database.configuration.requirements.html)
* [Aurora Global Database: switchover and failover](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/aurora-global-database-disaster-recovery.html)
* [Aurora Global Database: connecting and the global writer endpoint](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/aurora-global-database-connecting.html)
* [Aurora Global Database: monitoring replication lag](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/aurora-global-database-monitoring.html)
* [Aurora Serverless v2 with global databases](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/aurora-serverless-v2.requirements.html)
* [Password management with Aurora and Secrets Manager: limitations](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/rds-secrets-manager.html)
* [Secrets Manager: replicate a secret to other Regions](https://docs.aws.amazon.com/secretsmanager/latest/userguide/create-manage-multi-region-secrets.html)
* [Route 53 failover routing and health checks](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/dns-failover.html)
* [Route 53: inverting a health check](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/health-checks-creating-values.html)
* [Systems Manager Automation: aws:executeScript, aws:branch, aws:waitForAwsResourceProperty](https://docs.aws.amazon.com/systems-manager/latest/userguide/automation-actions.html)
* [Amazon ECR cross-Region replication](https://docs.aws.amazon.com/AmazonECR/latest/userguide/replication.html)
* [EC2 Image Builder distribution settings](https://docs.aws.amazon.com/imagebuilder/latest/userguide/manage-distribution-settings.html)
* [Route 53 Application Recovery Controller](https://docs.aws.amazon.com/r53recovery/latest/dg/what-is-route53-recovery.html)
