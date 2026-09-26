# Reliability pillar

`Question ids: REL 1 - REL 13` · `Patterns that teach this pillar: 01, 03, 06, 07, 11, 12, 13, 14, 15, 16, 17, 18, 19, 21, 25, 26, 27`

Back to the [pillar index](README.md).

## What the pillar means

Reliability is the ability of a workload to do what it is supposed to do, correctly and consistently,
and to recover when something breaks. "Something" includes a disk, an instance, an Availability Zone,
a Region, a dependency, a bad deployment, a traffic spike and a human typing the wrong command. The
pillar covers how you design for those failures, how you detect them, how you recover, and how you
prove that recovery works before you need it.

Two words dominate the vocabulary. **High availability (HA)** is surviving a *local* failure (an
instance, a node, an AZ) with no or minimal downtime, typically with synchronous replication inside a
Region: Multi-AZ RDS, an Auto Scaling group across three AZs, an ALB. **Disaster recovery (DR)** is
recovering from a *large* failure (a Region, a corrupted database, a destructive change) within stated
objectives, typically with asynchronous replication or backups to another Region. HA is a property of
the running system; DR is a plan you execute. Every pattern here has HA; patterns 12 to 15 are about DR.

The objectives that make DR measurable are **RTO** (recovery time objective: how long the workload may
be down) and **RPO** (recovery point objective: how much data, measured in time, you may lose). A rule
of thumb from the source material of this repository: *replication frequency improves RPO; capacity
that is already running improves RTO*. Both cost money, which is why the DR strategies form a ladder.

## Design principles

| Principle | What it means in practice | One concrete AWS mechanism |
|---|---|---|
| Automatically recover from failure | Monitor KPIs, trigger recovery when thresholds are crossed, and where possible anticipate the failure. | Auto Scaling health checks replace unhealthy instances; RDS Multi-AZ fails over without a human; Route 53 health checks move traffic. |
| Test recovery procedures | Use automation to simulate failures and rehearse recovery, because cloud makes it cheap. | AWS Fault Injection Service experiments; the failure injection test in every pattern's Validation section. |
| Scale horizontally to increase aggregate workload availability | Many small resources instead of one large one, so one failure is a small fraction of capacity. | Auto Scaling groups over three AZs; DynamoDB partitions; SQS consumers; ECS services with several tasks. |
| Stop guessing capacity | Watch demand and let the platform add or remove capacity so you neither saturate nor idle. | Target tracking scaling policies; DynamoDB on-demand; Aurora Serverless v2; Lambda concurrency. |
| Manage change through automation | Changes to infrastructure go through automation that can be reviewed, tested and rolled back. | CloudFormation change sets; CodeDeploy canary deployments with alarm-based rollback. |

## Best-practice areas and questions

### Foundations

**REL 1 - How do you manage service quotas and constraints?**
Every account has quotas (EC2 vCPUs per family, Lambda concurrency, ENIs, EIPs, RDS instances,
CloudFormation stacks) and every service has hard constraints (S3 key prefix throughput, Kinesis shard
limits, ALB target group size). Check the quota for the *scaled-out* shape, not the idle one, and check
it in the DR Region too. Use Service Quotas to see current values, request increases in code, and
alarm at 80% of a quota with CloudWatch usage metrics. The
[cost optimization](../../patterns/22-cost-optimization/) pattern includes quota alarms;
[DR: pilot light](../../patterns/13-dr-pilot-light/) and [DR: warm standby](../../patterns/14-dr-warm-standby/)
list the quotas that must be pre-raised in the recovery Region;
[multi-tenant SaaS](../../patterns/25-multi-tenant-saas/) shows per-tenant throttling so one tenant
cannot consume the shared quota.

**REL 2 - How do you plan your network topology?**
Every tier spans at least two AZs (three in prod), subnets have room to grow, CIDRs do not overlap
with other VPCs or on-premises ranges, and there is more than one path to the internet and to the
data centre. See [three-tier web app](../../patterns/01-three-tier-web-app/) for per-AZ NAT gateways,
[hub-and-spoke networking](../../patterns/18-hub-and-spoke-networking/) for Transit Gateway with
non-overlapping CIDR planning, [hybrid connectivity](../../patterns/19-hybrid-connectivity/) for
Direct Connect with a VPN backup, and the [networking decision guide](../decision-guides/networking.md).

### Workload architecture

**REL 3 - How do you design your workload service architecture?**
Service-oriented or microservice architectures with clear API contracts, where a failure in one
service does not cascade. [Microservices on ECS Fargate](../../patterns/03-microservices-ecs-fargate/)
shows independent services with their own data stores;
[saga orchestration and CQRS](../../patterns/11-saga-orchestration-cqrs/) handles transactions that
span services without distributed locks; [strangler fig migration](../../patterns/26-strangler-fig-migration/)
shows how to get there from a monolith one capability at a time.

**REL 4 - How do you design interactions in a distributed system to prevent failures?**
Idempotent operations (a retried request does no harm), loose coupling through queues and events,
and constant work patterns that do not spike when something recovers.
[Event-driven architecture](../../patterns/06-event-driven-architecture/) and
[queue-based load leveling](../../patterns/07-queue-based-load-leveling/) put a buffer between
producer and consumer so a slow consumer does not fail the producer; the
[saga pattern](../../patterns/11-saga-orchestration-cqrs/) uses idempotency keys and compensating
transactions.

**REL 5 - How do you design interactions in a distributed system to mitigate or withstand failures?**
Graceful degradation (serve stale cache instead of an error), retries with exponential backoff and
jitter, circuit breakers, timeouts on every call, bulkheads, throttling at the entry point, dead-letter
queues for messages that keep failing. [Caching strategies](../../patterns/24-caching-strategies/)
shows stale-while-revalidate; [queue-based load leveling](../../patterns/07-queue-based-load-leveling/)
shows visibility timeouts sized to six times the consumer timeout and a DLQ with an alarm;
[cell-based architecture](../../patterns/16-cell-based-architecture/) is the bulkhead pattern applied
to a whole deployment.

### Change management

**REL 6 - How do you monitor workload resources?**
Health checks at several levels (target group, Auto Scaling, external canary), alarms on the golden
signals (latency, traffic, errors, saturation), logs with retention, and a dashboard ordered like a
request. [Observability stack](../../patterns/21-observability-stack/) is the complete version;
[three-tier web app](../../patterns/01-three-tier-web-app/) is the compact one;
[live video streaming](../../patterns/27-live-video-streaming/) shows monitoring a real-time pipeline
where "late" is the same as "down".

**REL 7 - How do you design your workload to adapt to changes in demand?**
Target tracking on the metric that actually saturates (CPU for compute-bound, requests per target for
I/O-bound, queue depth per consumer for workers), scheduled scaling for known peaks, and headroom for
the minutes a new instance needs. [Queue-based load leveling](../../patterns/07-queue-based-load-leveling/)
scales consumers on backlog per instance; [serverless web app](../../patterns/02-serverless-web-app/)
scales per request with nothing to configure; [three-tier web app](../../patterns/01-three-tier-web-app/)
combines two target-tracking policies.

**REL 8 - How do you implement change?**
Every change goes through a pipeline, deploys to a small slice first, watches alarms, and rolls back
automatically. Immutable infrastructure (new AMI or image, never patch in place) makes rollback a
redeploy. See [CI/CD pipeline](../../patterns/23-ci-cd-pipeline/) for blue/green and canary with
CodeDeploy, [cell-based architecture](../../patterns/16-cell-based-architecture/) for cell-by-cell
rollout (one cell, then 10%, then all), and the
[zero-downtime deployments playbook](../playbooks/zero-downtime-deployments.md).

### Failure management

**REL 9 - How do you back up data?**
Identify every data store (including the ones people forget: parameter stores, secrets, queues with
retention, S3 buckets with the only copy of a file), back each one up automatically with a retention
that matches the requirement, encrypt the backups, copy them to another account and Region, and test
restores on a schedule. [DR: backup and restore](../../patterns/12-dr-backup-restore/) uses AWS
Backup with cross-account, cross-Region copies and a scheduled restore test;
[data lake and analytics](../../patterns/10-data-lake-analytics/) covers S3 versioning, replication
and Object Lock; [three-tier web app](../../patterns/01-three-tier-web-app/) shows RDS automated
backups with 35-day point-in-time recovery in prod.

**REL 10 - How do you use fault isolation to protect your workload?**
Fault isolation boundaries are lines a failure should not cross:

| Boundary | What it isolates | How to use it |
|---|---|---|
| Availability Zone | Power, cooling, network of one data centre group | Spread every tier over 2-3 AZs; keep AZ-local traffic AZ-local (zonal endpoints, AZ affinity) where you can. |
| Region | Regional control planes and services | DR Region for recovery; multi-Region active-active for the highest availability. |
| Cell | A copy of the whole stack serving a subset of customers | Shard customers over cells so a bad deployment or poison request hurts one cell; see [cell-based architecture](../../patterns/16-cell-based-architecture/). |
| Account | IAM, quotas, billing | Separate accounts per environment and per large workload so a quota exhaustion or credential leak is contained. |
| Control plane vs data plane | The API that creates resources vs the resources serving traffic | Design recovery paths that need only the data plane (static stability, below). |

**Static stability** means the workload keeps working during a failure *without* having to make any
changes: the capacity to absorb an AZ loss is already running, the DNS answer already points to both
Regions, the replica is already promoted-ready. A system that must call an API (launch instances,
create a replica, update a record) to survive a failure depends on that API working during the
failure, which is exactly when it may not. The practical rules: pre-provision for N+1 AZs, prefer
data-plane operations (health-check-driven DNS, Auto Scaling replacing what already exists) over
control-plane operations in the recovery path, and keep recovery Regions warm enough that promotion is
a data-plane step. [Multi-Region active-active](../../patterns/15-multi-region-active-active/) is the
statically stable extreme; [DR: warm standby](../../patterns/14-dr-warm-standby/) is the pragmatic
middle.

**REL 11 - How do you design your workload to withstand component failures?**
Stateless compute behind a load balancer, Multi-AZ data stores with automatic failover, cache
failover, connection draining, health checks that test the dependency chain (not just "process is
running"), and clients that reconnect. Every pattern's "Failure modes and resilience" table is the
answer to this question for that pattern; start with
[three-tier web app](../../patterns/01-three-tier-web-app/),
[microservices on ECS Fargate](../../patterns/03-microservices-ecs-fargate/) and
[hybrid connectivity](../../patterns/19-hybrid-connectivity/) (the failure mode there is the link to
the data centre).

**REL 12 - How do you test reliability?**
Game days, chaos experiments, load tests at production scale, and testing the *runbooks*, not only the
system. [Resilience testing](../../patterns/17-resilience-testing/) uses AWS Fault Injection Service
scenarios (AZ power interruption, API throttling, instance stop) with stop conditions tied to the
composite alarm; every other pattern's Validation section includes at least one failure injection.

**REL 13 - How do you plan for disaster recovery (DR)?**
Define RTO and RPO per workload with the business, pick the cheapest strategy that meets them, and
test it. The four strategies, from cheapest to most resilient:

| Strategy | What runs in the recovery Region | Typical RTO | Typical RPO | Relative cost | Pattern |
|---|---|---|---|---|---|
| Backup and restore | Nothing; backups are copied there | Hours | Minutes to hours (backup frequency) | Lowest | [12](../../patterns/12-dr-backup-restore/) |
| Pilot light | Data replicated live; compute defined but off | Tens of minutes | Seconds to minutes | Low | [13](../../patterns/13-dr-pilot-light/) |
| Warm standby | A scaled-down but fully functional copy | Minutes | Seconds | Medium | [14](../../patterns/14-dr-warm-standby/) |
| Multi-site active-active | Full capacity serving traffic | Near zero | Near zero (eventual consistency) | Highest | [15](../../patterns/15-multi-region-active-active/) |

Each rung buys shorter RTO and RPO for more standing cost and more operational complexity (data
consistency, deployment to two Regions, quotas in both). The
[disaster recovery decision guide](../decision-guides/disaster-recovery.md) has the per-service DR
mechanisms table and a failover runbook skeleton.

## Key AWS services for the pillar

| Service | What it gives you |
|---|---|
| Amazon EC2 Auto Scaling | Replaces unhealthy instances, spreads them over AZs, scales on metrics or schedule. |
| Elastic Load Balancing | Health checks, cross-zone balancing, connection draining, zonal shift support. |
| Amazon Route 53 and Application Recovery Controller | Health-check-driven DNS failover, readiness checks, routing controls that are data-plane only. |
| Amazon RDS / Aurora | Multi-AZ failover, automated backups, PITR, cross-Region replicas, Aurora Global Database. |
| Amazon DynamoDB | Three-AZ replication by design, PITR, on-demand backups, Global Tables. |
| Amazon S3 | Eleven nines durability, versioning, cross-Region replication, Object Lock. |
| AWS Backup | Central backup policies, cross-account and cross-Region copies, restore testing. |
| Amazon SQS / Amazon EventBridge | Buffers and asynchronous coupling; dead-letter queues; archive and replay. |
| AWS Fault Injection Service | Controlled experiments with stop conditions. |
| Service Quotas | See and request quotas; alarm on usage. |
| AWS Elastic Disaster Recovery | Continuous block-level replication of servers into a recovery Region. |
| Amazon CloudWatch | Alarms, composite alarms, Synthetics canaries, Application Signals. |
| AWS Systems Manager | Runbooks (Automation documents) for recovery procedures. |

## Common anti-patterns

* A single database instance with backups but no standby: "we have DR" when the actual RTO is a day.
* Multi-AZ RDS with an application tier in one AZ, or an ALB that only has targets in one AZ.
* Health checks that return 200 as long as the process runs, so the load balancer keeps sending
  traffic to instances that cannot reach the database.
* Retries without backoff or jitter, so a brief blip becomes a self-inflicted outage (retry storm).
* No timeouts on outbound calls; one slow dependency exhausts every thread.
* Recovery that depends on control-plane calls in the failing Region ("we will launch the instances
  when we need them").
* Backups never restored; the first restore attempt discovers the KMS key is not in the DR Region.
* DR Region quotas at defaults; the failover fails on "vCPU limit exceeded".
* DNS TTL of 24 hours on the record you plan to fail over.
* Consumers without a dead-letter queue, so one poison message blocks the queue forever.
* Scaling policies on CPU for an I/O-bound application; CPU stays at 20% while latency explodes.
* Testing failover once at launch and never again; three years of drift later it does not work.

## Review checklist

- [ ] RTO and RPO are written down for the workload and agreed with the business.
- [ ] Every tier is in at least two AZs; production is in three where the Region allows it.
- [ ] Stateful services are Multi-AZ with automatic failover, and failover has been triggered on
      purpose at least once.
- [ ] The workload survives the loss of one AZ with the capacity that is already running (N+1).
- [ ] Health checks verify dependencies, not just process liveness.
- [ ] Every outbound call has a timeout; retries use exponential backoff with jitter and a cap.
- [ ] Every queue consumer has a dead-letter queue with an alarm.
- [ ] Idempotency is designed in for every operation that can be retried.
- [ ] Scaling policies use the metric that saturates first; there is headroom for boot time.
- [ ] Service quotas are checked for the scaled-out shape, in the primary and the DR Region.
- [ ] All data stores are inventoried and backed up automatically with encryption.
- [ ] Backups are copied to another account and Region and a restore has been tested this quarter.
- [ ] DNS TTLs on failover records are 60 seconds or less.
- [ ] The DR strategy matches the RTO/RPO and has been exercised end to end, including failback.
- [ ] Deployments use canary or blue/green with automatic rollback on alarm.
- [ ] A game day or chaos experiment has been run in the last quarter.

## Metrics and KPIs

| KPI | Why it matters | How to get it |
|---|---|---|
| Availability (successful requests / total) | The headline SLI. | ALB `HTTPCode_Target_5XX_Count` vs `RequestCount`; API Gateway `5XXError`. |
| Error budget burn rate | How fast you are consuming the allowed unreliability. | Application Signals SLOs or a CloudWatch metric math expression. |
| p99 latency per tier | Saturation shows here first. | ALB `TargetResponseTime`, RDS `ReadLatency`/`WriteLatency`. |
| Measured RTO and RPO from the last drill | The only real numbers. | Game day report; compare with the objective. |
| Time since last successful restore test | Backups you have not restored are hopes. | AWS Backup restore testing job history. |
| Failed health checks / unhealthy hosts | Component failures happening now. | ALB `UnHealthyHostCount`; Route 53 health check status. |
| DLQ depth | Messages the system could not process. | SQS `ApproximateNumberOfMessagesVisible` on the DLQ. |
| Replication lag | Your live RPO. | RDS `ReplicaLag`, Aurora `AuroraGlobalDBReplicationLag`, DynamoDB `ReplicationLatency`. |
| Quota utilisation | Headroom before the next scale-out fails. | Service Quotas usage metrics in CloudWatch. |
| Change failure rate | Deployments that caused incidents. | Pipeline history joined with incident records. |

## References

* [Reliability pillar whitepaper](https://docs.aws.amazon.com/wellarchitected/latest/reliability-pillar/welcome.html)
* [Disaster recovery options in the cloud](https://docs.aws.amazon.com/whitepapers/latest/disaster-recovery-workloads-on-aws/disaster-recovery-options-in-the-cloud.html)
* [Static stability using Availability Zones (Builders' Library)](https://aws.amazon.com/builders-library/static-stability-using-availability-zones/)
* [Timeouts, retries and backoff with jitter (Builders' Library)](https://aws.amazon.com/builders-library/timeouts-retries-and-backoff-with-jitter/)
* [Fault isolation boundaries whitepaper](https://docs.aws.amazon.com/whitepapers/latest/aws-fault-isolation-boundaries/abstract-and-introduction.html)
* [Service Quotas user guide](https://docs.aws.amazon.com/servicequotas/latest/userguide/intro.html)
* [Amazon RDS Multi-AZ deployments](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/Concepts.MultiAZ.html)
* [Aurora Global Database](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/aurora-global-database.html)
* [DynamoDB global tables](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/GlobalTables.html)
* [AWS Backup developer guide](https://docs.aws.amazon.com/aws-backup/latest/devguide/whatisbackup.html)
* [Route 53 Application Recovery Controller](https://docs.aws.amazon.com/r53recovery/latest/dg/what-is-route53-recovery.html)
* [AWS Fault Injection Service](https://docs.aws.amazon.com/fis/latest/userguide/what-is.html)
* [AWS Elastic Disaster Recovery](https://docs.aws.amazon.com/drs/latest/userguide/what-is-drs.html)
* [Amazon SQS dead-letter queues](https://docs.aws.amazon.com/AWSSimpleQueueService/latest/SQSDeveloperGuide/sqs-dead-letter-queues.html)
