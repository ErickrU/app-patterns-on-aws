# Decision guide: disaster recovery

`Related patterns: 12, 13, 14, 15, 17` · `Related pillars: Reliability, Cost Optimization`

This guide explains how to choose and build a disaster recovery (DR) strategy on AWS: the difference
between high availability and DR, how to set RTO and RPO, the four strategies and what each costs, the
DR mechanism each AWS service offers, a runbook skeleton for failover and failback, how often to test,
and the mistakes that make DR plans fail on the day.

## 1. High availability versus disaster recovery

**High availability (HA)** keeps the workload running through *local* failures: an instance, a disk, a
process, one Availability Zone. It is built into the running architecture: Multi-AZ databases with
synchronous standbys, Auto Scaling groups across AZs, load balancers that stop routing to failed
targets, caches that promote replicas. HA is automatic, happens in seconds to a couple of minutes, and
loses no committed data. Every pattern in this repository is highly available.

**Disaster recovery (DR)** restores the workload after a *large* failure that HA cannot absorb: an
entire Region impaired, a corrupted or deleted database, a ransomware event, a destructive deployment,
loss of the account. DR is a plan you execute (even if automation executes it for you), it typically
involves another Region or a point in time, and it is measured against two objectives.

## 2. RTO and RPO

* **Recovery Time Objective (RTO):** the maximum acceptable time between the disaster and the workload
  serving customers again. Improved by having capacity already running and by automating the failover.
* **Recovery Point Objective (RPO):** the maximum acceptable data loss, measured as time. If the last
  usable copy of the data is from 15 minutes before the disaster, RPO was 15 minutes. Improved by
  replicating or backing up more often.

Rule of thumb: *replication frequency improves RPO; running capacity improves RTO*. Each improvement
costs money, so set the objectives with the business, per workload, from the cost of downtime and the
cost of lost data, and then pick the cheapest strategy that meets them. A workload rarely has one RTO:
the customer-facing API may need 15 minutes while the reporting warehouse can wait a day.

Write them down with the tier: "Tier 1 (payments): RTO 15 min, RPO 1 min. Tier 2 (catalogue): RTO 4 h,
RPO 1 h. Tier 3 (analytics): RTO 24 h, RPO 24 h."

## 3. The four strategies

| Strategy | What runs in the recovery Region | Typical RTO | Typical RPO | Relative cost | Fits when |
|---|---|---|---|---|---|
| **Backup and restore** | Nothing; backups (snapshots, AWS Backup copies, S3 replication) land there | Hours (restore data, deploy stacks, repoint DNS) | Minutes to hours, equal to backup frequency (continuous for PITR-capable stores) | Lowest: storage only | Tier 3 workloads; anything where a day of downtime is tolerable; also the *floor* for every workload as protection against corruption |
| **Pilot light** | Data replicated live (Aurora Global, cross-Region replica, Global Tables, S3 CRR); compute and load balancers defined in templates but not running or at zero | Tens of minutes (scale out compute, promote the database, switch DNS) | Seconds to minutes (replication lag) | Low: database replica plus storage | Tier 2 and cost-sensitive Tier 1; the most common enterprise choice |
| **Warm standby** | A complete but scaled-down copy serving no or little traffic; data replicated live | Minutes (scale up, promote, switch DNS) | Seconds | Medium: a small copy of everything, always on | Tier 1 where minutes matter but active-active complexity is not justified; allows continuous testing because the stack is live |
| **Multi-site active-active** | Full capacity in two or more Regions, all serving traffic | Near zero (health checks shift traffic) | Near zero for multi-active stores; seconds for single-writer stores with promotion | Highest: two or more full deployments plus data replication egress | Tier 0: payments, authentication, anything global and latency-sensitive; also when the business wants no visible failover |

Each rung buys shorter RTO and RPO for more standing cost and more operational complexity: two Regions
to deploy to, quotas in both, data consistency to reason about, and a failover procedure that must be
rehearsed. The [reliability pillar](../well-architected/reliability.md) has the framework view;
patterns [12](../../patterns/12-dr-backup-restore/), [13](../../patterns/13-dr-pilot-light/),
[14](../../patterns/14-dr-warm-standby/) and [15](../../patterns/15-multi-region-active-active/)
implement one rung each.

### Choosing

```mermaid
flowchart TD
    A[What are the RTO and RPO for this tier?] --> B{RTO of hours and RPO of hours acceptable?}
    B -->|Yes| BR[Backup and restore, pattern 12]
    B -->|No| C{RTO of tens of minutes acceptable?}
    C -->|Yes| PL[Pilot light, pattern 13]
    C -->|No| D{RTO of minutes acceptable, and cost of a scaled-down copy acceptable?}
    D -->|Yes| WS[Warm standby, pattern 14]
    D -->|No| E{Can the data tier be multi-active or tolerate eventual consistency?}
    E -->|Yes| AA[Multi-site active-active, pattern 15]
    E -->|No| WSX[Warm standby at near-full capacity with automated promotion, and revisit the data model]
```

Whatever the answer, keep backups too: replication faithfully copies a `DROP TABLE` to every Region.

## 4. DR mechanisms per service

| Service | Mechanism | RPO it gives | Notes |
|---|---|---|---|
| Amazon RDS | Cross-Region read replica (asynchronous); automated backup replication to another Region; manual snapshot copy | Seconds to minutes (replica); backup frequency (copies) | Promotion of a replica is a control-plane call and takes minutes; new endpoint, so the application must repoint. Multi-AZ is HA, not DR. |
| Amazon Aurora | Aurora Global Database (storage-level replication to up to 10 Regions, typical lag under 1 s); managed planned failover and unplanned switchover; cross-Region snapshot copy | Under 1 s | Secondary promotion in about a minute; write forwarding lets secondaries accept writes. |
| Amazon DynamoDB | Global Tables (multi-active); PITR (35 days); on-demand backups; AWS Backup cross-Region and cross-account copy | Sub-second (Global Tables); continuous (PITR) | Global Tables give near-zero RTO; PITR protects against logical corruption in any Region. |
| Amazon S3 | Cross-Region Replication (CRR), optionally with Replication Time Control (15-minute SLA); versioning; Object Lock; AWS Backup for S3 | Minutes (CRR) | Replicates deletes only if configured; versioning plus Object Lock protects against ransomware. |
| Amazon EBS | Snapshots (incremental), cross-Region and cross-account copy; Data Lifecycle Manager policies; AWS Backup | Snapshot frequency (hourly at best in practice) | Restore is a new volume in the DR Region; use Fast Snapshot Restore if it must be fast immediately. |
| Amazon EFS | EFS replication to another Region (RPO in minutes); AWS Backup | Minutes | Replica is read-only until failover; failback requires reversing replication. |
| Amazon FSx | Backups with cross-Region copy; ONTAP SnapMirror | Backup frequency; minutes with SnapMirror | |
| Amazon ElastiCache | Global Datastore (active-passive, sub-second lag) | Under 1 s | Cache can also be rebuilt from the source database; decide whether it is worth replicating. |
| Amazon MemoryDB | Multi-Region clusters (active-active) | Sub-second | |
| Amazon Redshift | Cross-Region snapshot copy; Multi-AZ RA3 for HA | Snapshot frequency | Restore takes time proportional to data size. |
| Amazon OpenSearch Service | Cross-cluster replication; manual snapshots to S3 with cross-Region copy | Seconds (replication); snapshot frequency | |
| Amazon Route 53 | Health checks with failover records; Application Recovery Controller (readiness checks, routing controls, zonal shift) | - | The switch that moves users; keep TTLs at 60 s or less. |
| AWS Backup | Central plans, cross-Region and cross-account copy rules, vault lock, restore testing | Backup frequency | Covers EBS, RDS, Aurora, DynamoDB, EFS, FSx, S3, EC2 AMIs, Storage Gateway, DocumentDB, Neptune, Redshift, SAP HANA, VMware. |
| AWS Elastic Disaster Recovery (DRS) | Continuous block-level replication of physical, virtual or EC2 servers into a low-cost staging area; launch recovery instances in minutes | Seconds | The tool for servers you cannot re-architect; supports failback. |
| Secrets Manager, Parameter Store, KMS | Secrets Manager cross-Region replication of secrets; multi-Region KMS keys; Parameter Store must be copied by automation | - | Forgotten most often; see mistakes below. |
| CloudFormation | The same templates deployed in the DR Region; StackSets for multi-Region | - | Infrastructure as code is the DR mechanism for everything stateless. |

## 5. Failover and failback runbook skeleton

Adapt this to the workload and keep it in version control next to the templates. Every step names an
owner, a command or console action, an expected result, and a verification.

### Failover (primary Region impaired)

1. **Declare.** Incident commander confirms the trigger (composite alarm in ALARM for N minutes plus AWS
   Health event, or a business decision), records the time, opens the incident channel and the status
   page. Decide: wait for AWS recovery or fail over? Write the decision down with the reasoning.
2. **Freeze the primary.** Stop deployments, disable schedulers and consumers in the primary Region if
   reachable, to avoid split-brain writes after the data tier is promoted.
3. **Promote data.** Aurora Global: managed failover (planned) or detach-and-promote (unplanned).
   RDS: promote the cross-Region replica. DynamoDB Global Tables: nothing to do. S3 CRR: nothing to do.
   ElastiCache Global Datastore: promote the secondary. Record the promotion time (this fixes your RPO).
4. **Bring up compute.** Pilot light: set Auto Scaling desired capacity or ECS desired count from zero
   to production values; warm standby: scale up. Verify targets healthy in the load balancer.
5. **Repoint configuration.** Update secrets and parameters that hold the database endpoint if the
   application does not use a Region-agnostic name; restart or roll tasks so they pick it up.
6. **Switch traffic.** Route 53 failover or Application Recovery Controller routing control; or lower
   the weight of the primary to zero. Watch resolver behaviour: TTL plus client caches.
7. **Verify.** Synthetic canary in the DR Region green; business transaction test (place an order, log
   in); error rate and latency within SLO; queues draining; scheduled jobs running.
8. **Communicate.** Status page and stakeholders: what happened, current state, what is degraded (for
   example reports disabled), next update time.
9. **Stabilise.** Raise capacity if the DR Region is now carrying all traffic; watch quotas.

### Failback (primary Region healthy again)

1. **Decide when.** Not during peak; after the primary has been stable for a defined period.
2. **Re-establish replication in reverse.** Aurora Global: add the old primary Region as a secondary
   and let it catch up. RDS: create a replica of the new primary in the old Region. DRS: start failback
   replication. S3: reverse CRR rules. Wait until lag is near zero.
3. **Deploy or update stacks in the old primary** to the same version as DR (drift happens during
   incidents).
4. **Planned switchover.** Freeze writes briefly, promote the old primary (Aurora managed switchover
   keeps RPO at zero), scale compute, switch DNS back, verify as in failover step 7.
5. **Scale the DR Region back down** to its pilot-light or warm-standby shape.
6. **Post-incident review.** Measured RTO and RPO versus objectives, what surprised you, action items.

## 6. Testing cadence

| Test | What it proves | Suggested frequency |
|---|---|---|
| Restore test | Backups are usable and the restore time is known | Monthly, automated with AWS Backup restore testing |
| Tabletop exercise | The team knows the runbook and the decision criteria | Quarterly |
| Component failover | Database promotion, cache promotion, DNS switch, each in isolation in staging | Quarterly |
| Full DR game day | End-to-end failover and failback of a production-like environment; measured RTO/RPO | Twice a year for Tier 1; yearly for Tier 2 |
| Chaos experiment | Behaviour under partial Regional impairment (API throttling, AZ loss) | Continuous in staging with AWS Fault Injection Service |
| Production failover | The real thing; the only proof that counts | Yearly for active-active and warm standby; some organisations rotate the primary Region every quarter |

The [resilience testing](../../patterns/17-resilience-testing/) pattern provides Fault Injection
Service experiments and a game-day template. Record every test: date, scenario, measured RTO and RPO,
issues, fixes.

## 7. Common mistakes

* **Untested backups.** The snapshot exists but the KMS key it is encrypted with is not in the DR
  Region, or the restore takes nine hours against a two-hour RTO.
* **DNS TTL too long.** A 24-hour TTL turns a two-minute switch into a day of split traffic.
* **Quotas in the DR Region at defaults.** Failover fails on vCPU, ENI, EIP or Lambda concurrency
  limits that were raised in the primary years ago.
* **Configuration drift.** The DR stacks were deployed once; the primary has had 200 changes since.
  Deploy to both Regions from the same pipeline on every change.
* **Secrets and parameters not replicated.** The application starts in DR and cannot find its database
  credential or API key. Use Secrets Manager replication and multi-Region KMS keys.
* **Hard-coded Region or endpoints** in code, environment variables or Route 53 records.
* **Dependencies that live only in the primary Region.** An identity provider, a licence server, a
  third-party webhook allowlisted to one NAT IP, a CI/CD pipeline that itself runs in the failed Region.
* **AMIs and container images not copied.** ECR cross-Region replication and AMI copy are steps
  people forget until the Auto Scaling group cannot launch.
* **No decision criteria.** Teams lose an hour debating whether to fail over. Write the trigger down.
* **Replication as the only copy.** Corruption replicates faster than you can react; keep PITR and
  immutable backups.
* **Split brain.** Both Regions accept writes to a single-writer database after a hasty promotion.
  Freeze first.
* **Never failing back.** The "temporary" DR Region becomes production with none of the hardening,
  monitoring or cost controls of the original.
* **Testing only failover, never failback.** Failback is the harder half.

## 8. Related material

* Patterns: [12 DR: backup and restore](../../patterns/12-dr-backup-restore/),
  [13 DR: pilot light](../../patterns/13-dr-pilot-light/),
  [14 DR: warm standby](../../patterns/14-dr-warm-standby/),
  [15 multi-Region active-active](../../patterns/15-multi-region-active-active/),
  [17 resilience testing](../../patterns/17-resilience-testing/).
* Guides: [databases](databases.md) (multi-Region support per store), [storage](storage.md) (backup
  per storage service), [networking](networking.md) (Route 53 policies).
* Playbooks: [database cluster outage](../playbooks/database-cluster-outage.md),
  [zero-downtime deployments](../playbooks/zero-downtime-deployments.md).
* Pillar: [reliability](../well-architected/reliability.md) (REL 9, REL 10, REL 13).
* [Glossary](../glossary.md): RTO, RPO, HA, DR, PITR, static stability, MRSC, LWW.

## References

* [Disaster recovery options in the cloud (AWS whitepaper)](https://docs.aws.amazon.com/whitepapers/latest/disaster-recovery-workloads-on-aws/disaster-recovery-options-in-the-cloud.html)
* [Reliability pillar: plan for disaster recovery](https://docs.aws.amazon.com/wellarchitected/latest/reliability-pillar/plan-for-disaster-recovery-dr.html)
* [AWS Backup developer guide](https://docs.aws.amazon.com/aws-backup/latest/devguide/whatisbackup.html)
* [AWS Backup restore testing](https://docs.aws.amazon.com/aws-backup/latest/devguide/restore-testing.html)
* [AWS Elastic Disaster Recovery](https://docs.aws.amazon.com/drs/latest/userguide/what-is-drs.html)
* [Amazon Aurora Global Database](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/aurora-global-database.html)
* [Aurora Global Database failover and switchover](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/aurora-global-database-disaster-recovery.html)
* [RDS cross-Region read replicas](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/USER_ReadRepl.XRgn.html)
* [RDS cross-Region automated backups](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/USER_ReplicateBackups.html)
* [DynamoDB global tables](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/GlobalTables.html)
* [DynamoDB point-in-time recovery](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/PointInTimeRecovery.html)
* [S3 replication and Replication Time Control](https://docs.aws.amazon.com/AmazonS3/latest/userguide/replication.html)
* [EBS snapshot copy across Regions](https://docs.aws.amazon.com/ebs/latest/userguide/ebs-copy-snapshot.html)
* [Amazon EFS replication](https://docs.aws.amazon.com/efs/latest/ug/efs-replication.html)
* [ElastiCache global datastores](https://docs.aws.amazon.com/AmazonElastiCache/latest/dg/Redis-Global-Datastore.html)
* [Route 53 DNS failover](https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/dns-failover.html)
* [Route 53 Application Recovery Controller](https://docs.aws.amazon.com/r53recovery/latest/dg/what-is-route53-recovery.html)
* [Secrets Manager cross-Region replication](https://docs.aws.amazon.com/secretsmanager/latest/userguide/create-manage-multi-region-secrets.html)
* [KMS multi-Region keys](https://docs.aws.amazon.com/kms/latest/developerguide/multi-region-keys-overview.html)
* [ECR cross-Region replication](https://docs.aws.amazon.com/AmazonECR/latest/userguide/replication.html)
* [AWS Fault Injection Service](https://docs.aws.amazon.com/fis/latest/userguide/what-is.html)
