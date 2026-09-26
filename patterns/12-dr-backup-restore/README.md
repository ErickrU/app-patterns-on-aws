# 12. Disaster recovery: backup and restore

`Pillars: Reliability · Cost Optimization` · `Complexity: low-medium` · `Cost tier: $ (dev ≈ USD 15/month, prod ≈ USD 150/month + storage)`

The first rung of the disaster recovery ladder: nothing runs in the second Region until you need
it. AWS Backup takes daily (and point-in-time) recovery points of everything tagged `Backup=daily`,
copies each one to a locked vault in the DR Region, audits that it happened and restores a sample
every week to prove the copies are usable. Application data in S3 is replicated continuously.
When the primary Region is lost you rebuild the infrastructure from this repository's templates and
restore the data next to it.

## TL;DR

* Two Regions, two backup vaults, two KMS keys. Recovery points are created in the primary Region
  and copied to the DR Region by the same backup plan (`CopyActions`), re-encrypted with the DR key.
* One backup plan, two rules: `daily` (35-day retention in prod, 7 in dev, continuous backup /
  PITR where the service supports it) and `weekly-cold` (moved to cold storage after 30 days,
  kept a year in prod). Resources join the plan by carrying a tag, or by ARN.
* Vault Lock (governance or compliance mode) makes the copies immutable: a ransomware operator
  with admin credentials in the primary Region still cannot delete the DR recovery points.
* Backup Audit Manager evaluates eight controls continuously ("is everything tagged actually
  protected?", "is there a recovery point younger than a day?", "is it copied cross-Region?") and
  writes daily job and compliance reports to S3.
* A restore testing plan restores the newest DynamoDB and RDS recovery points every Sunday and
  deletes them two hours later; failed restores page you before you need the backup for real.
* Application data example: an S3 bucket with Cross-Region Replication (optional RTC SLA) and a
  DynamoDB table with PITR, both also protected by the backup plan.
* Achieved objectives: **RPO 24 h** for snapshot-only resources, **minutes** with continuous
  backup or replication; **RTO hours** (rebuild + restore). Cheapest DR strategy; the price is the RTO.

## Problem and context

Every workload needs an answer to "what if the Region is gone?", but most workloads cannot justify
a second copy of production running idle. Backup and restore is the answer for the long tail:
internal tools, reporting systems, batch platforms, the 80% of applications whose business owners
accept a day of downtime once a decade in exchange for a DR bill that rounds to zero.

The Well-Architected reliability pillar describes four DR strategies on a ladder of decreasing
recovery time and increasing cost:

| Strategy | What runs in the DR Region | Typical RTO | Typical RPO | Relative cost | Pattern |
|---|---|---|---|---|---|
| **Backup and restore** | Nothing; data copies in a vault | Hours | Hours (24 h) to minutes (PITR / replication) | $ | this one |
| Pilot light | Data replicated live, compute switched off | Tens of minutes | Seconds | $$ | [13 pilot light](../13-dr-pilot-light/) |
| Warm standby | Scaled-down but fully functional copy | Minutes | Seconds | $$$ | [14 warm standby](../14-dr-warm-standby/) |
| Multi-site active-active | Full capacity, serving traffic | Near zero | Near zero | $$$$ | [15 active-active](../15-multi-region-active-active/) |

Two definitions everything else depends on:

* **RPO (recovery point objective)**: how much data, measured in time, you may lose. It is set by
  how often a copy leaves the failing Region. Daily snapshots give a 24-hour RPO; S3 replication
  and continuous backup give minutes.
* **RTO (recovery time objective)**: how long the service may be down. It is set by how much
  infrastructure is already running when you need it. Backup and restore has the longest RTO
  because it has nothing running.

The rule of thumb this repository repeats in all four DR patterns: **RPO is improved by
replication frequency, RTO by capacity that is already running**. This pattern spends on the
first and nothing on the second.

Also keep high availability and disaster recovery apart. Multi-AZ (pattern 01's synchronous
standby, multi-AZ Auto Scaling) is HA: it survives a data centre failure with no human involved.
DR is for the loss of a whole Region, of the account, or of data integrity; HA does not protect
against a dropped table or a ransomware run, a backup with retention does.

## When to use it / when not to use it

Use it when:

* The business accepts an RTO of hours and an RPO of up to a day (or minutes for the data stores
  that support PITR or replication).
* The DR budget is a small percentage of the production bill. A running standby would cost more
  than the outage it prevents.
* You need protection against logical failures as much as Regional ones: deleted tables,
  corrupted data, ransomware. Retained, immutable copies are the only cure for those, and every
  higher rung of the ladder still needs this one underneath it.
* Compliance requires demonstrable, audited backups with retention (financial records, health
  data, contractual retention periods).

Do not use it when:

* The RTO is measured in minutes: go to [pilot light](../13-dr-pilot-light/) (database replicated
  live, compute created on demand) or [warm standby](../14-dr-warm-standby/).
* The workload cannot lose the last day of writes and the data store has no PITR or replication
  option. Fix the data tier first; a snapshot schedule cannot be made faster than the service
  allows.
* You have never restored anything. The pattern includes restore testing because a backup plan
  without restores is a compliance artefact, not a recovery capability.

## Architecture

```mermaid
flowchart LR
    subgraph Primary["Primary Region (us-east-1)"]
        APP[Application resources<br/>tag Backup=daily<br/>RDS, EC2, DynamoDB, EFS, S3...]
        PLAN[AWS Backup plan<br/>daily + PITR / weekly cold]
        VAULT1[(Backup vault<br/>KMS key A<br/>Vault Lock)]
        AUDIT[Backup Audit Manager<br/>8 controls, reports to S3]
        RT[Restore testing plan<br/>weekly, auto-delete]
        S3A[(S3 data bucket<br/>versioned, KMS)]
        DDB[(DynamoDB table<br/>PITR)]
        OBS[CloudWatch alarms<br/>EventBridge rules<br/>dashboard] --> SNS1[SNS alarms]
    end
    subgraph DR["DR Region (us-west-2)"]
        VAULT2[(DR backup vault<br/>KMS key B<br/>Vault Lock)]
        S3B[(S3 replica bucket<br/>KMS key B)]
        SNS2[SNS DR events]
        REBUILD[Rebuilt stacks<br/>only during recovery]
    end
    APP -->|selection by tag / ARN| PLAN
    DDB --> PLAN
    S3A --> PLAN
    PLAN -->|backup jobs| VAULT1
    VAULT1 -->|copy jobs, re-encrypted| VAULT2
    PLAN -.-> RT
    AUDIT -.->|evaluates| PLAN
    S3A -->|Cross-Region Replication<br/>RTC optional| S3B
    VAULT2 -.->|restore jobs| REBUILD
    S3B -.-> REBUILD
    VAULT2 -.-> SNS2
```

Text version of the protection path: tagged resources → backup job → vault A → copy job → vault B
(key B, Vault Lock); S3 data bucket → replication (RTC optional) → replica bucket (key B). At
recovery time: restore jobs from vault B and the replica bucket feed stacks rebuilt from this
repository's templates.

## Components

| Service | Role in this pattern | Why this service | Alternatives |
|---|---|---|---|
| AWS Backup | Central policy engine: plan (schedule, lifecycle, copy), selections (tag / ARN), vaults, cross-Region copy, restore jobs, restore testing. | One policy for RDS, Aurora, EC2/EBS, DynamoDB, EFS, FSx, S3, DocumentDB, Neptune, Redshift, SAP HANA, VMware, instead of one script per service. Copies and lifecycles are managed, audited and lockable. | Per-service snapshots + Lambda schedulers (more code, no central audit); third-party backup software. |
| AWS Backup Vault Lock | Write-once-read-many retention on the vault: minimum/maximum retention enforced; compliance mode is irreversible after a cooling-off period. | The only control that stops a fully compromised account from deleting its own backups. | S3 Object Lock on exported snapshots (more work, fewer services). |
| AWS Backup Audit Manager | Framework of controls evaluated as AWS Config rules; report plans deliver daily CSV/JSON to S3. | Turns "we have backups" into evidence: coverage, frequency, retention, encryption, cross-Region copy, vault lock. | Custom Config rules; manual audits. |
| AWS Backup restore testing | Scheduled restores of the newest recovery point per resource type, deleted after a validation window. | A restore that has never been exercised is the most common DR failure. Automates the exercise. | Manual quarterly restore drills. |
| AWS KMS | Two customer-managed keys, one per Region. Vault A and the data bucket use key A; vault B and the replica bucket use key B. | Copies are re-encrypted in the DR Region, so a leaked key in one Region does not expose both copies. Key policies scope AWS Backup, SNS, EventBridge. | AWS managed keys (no policy control; cross-Region copy still works but with less isolation). |
| Amazon S3 Cross-Region Replication | Asynchronous object replication from the data bucket to the DR bucket, re-encrypted with key B, optional Replication Time Control (15-minute SLA), replication metrics. | Continuous RPO for object data without a backup window; the replica is directly usable by the rebuilt application. Delete markers are not replicated so a mass delete does not propagate. | AWS Backup S3 continuous backup only (restore needed before use); S3 Batch Replication for backfills. |
| Amazon DynamoDB (demo) | Example protected resource with PITR, on-demand billing, KMS encryption. | Costs nothing idle, restores in minutes, shows the plan working on day one. | Global tables (that is pattern 15's data tier). |
| Amazon EventBridge | Rules on `aws.backup` events: failed/expired backup jobs, failed copy jobs, restore job completion, restore test validation failures. | Job-level detail (which resource, which message) that metrics cannot carry. | Vault notifications only (less filtering). |
| Amazon CloudWatch | Alarms on AWS Backup metrics (failed, expired, no completion in 24 h, restore failures) and S3 replication metrics (latency, failed operations); composite alarm; dashboard. | Numbers over time: are we protected right now, and trend of recovery points. | Third-party monitoring fed by the same metrics. |
| Amazon SNS | One alarm topic per Region (encrypted). | Decouples alarms from the paging channel; the DR Region topic keeps working when the primary Region is down. | EventBridge to an incident tool. |
| AWS CloudFormation (this repository) | The infrastructure "backup": every pattern is a template, so the DR Region is a `deploy.sh` away. | Rebuilding from code is faster and more reliable than restoring AMIs of servers nobody remembers. | Golden AMIs of everything (pattern 13 discusses AMI distribution). |

## Request and data flow

There is no user request path in this pattern; the flows are protection flows and a recovery flow.

Protection (every day):

1. 05:00 UTC: the `daily` rule starts a backup job for every resource with the `Backup=daily`
   tag (and every explicit ARN). AWS Backup assumes the service role, snapshots the resource
   (or, for RDS/Aurora/S3/DynamoDB with `EnableContinuousBackup`, keeps the continuous log going)
   and stores the recovery point in the primary vault encrypted with key A.
2. When the backup job completes, a copy job ships the recovery point to the DR vault, decrypting
   with key A and re-encrypting with key B (AWS Backup needs both keys in its key policies). Copies
   of continuous backups are point-in-time snapshots.
3. Sunday 06:00 UTC: the `weekly-cold` rule takes a second snapshot with a long lifecycle; after
   30 days it moves to cold storage (about 20% of the warm price) and it is deleted after 365 days
   in prod. Cold storage has a 90-day minimum, hence 120 days minimum retention in dev.
4. Continuously: every object written to the S3 data bucket is replicated to the DR bucket (with
   RTC, 99.99% within 15 minutes). Replication metrics report latency and failures.
5. Continuously: Backup Audit Manager evaluates the controls (via AWS Config) and at 00:00 UTC the
   report plans write yesterday's job list and control compliance to the reports bucket.
6. Sunday 08:00 UTC: the restore testing plan restores the newest DynamoDB and RDS recovery points
   into temporary resources, waits two hours for validation and deletes them.
7. Every failed job, expired job, failed copy or failed restore reaches the alarm topic within
   minutes through EventBridge; hourly and daily alarms catch what silently did not happen.

Recovery (the day you need it) is the reverse flow: rebuild the infrastructure in the DR Region
from templates, restore data from the DR vault next to it, point the application at the S3
replica, cut DNS over. The step-by-step runbook, with commands, is in the Deployment section.

## Well-Architected review

### Operational Excellence

* **OPS 4/OPS 8/OPS 10 (observability, events):** layer 30 turns protection into signals: job
  failures within the hour with resource ARN and message (EventBridge), "no backup completed in
  24 h" (silence is the failure mode that matters), replication latency and failed operations, a
  composite alarm to page on, and a dashboard with recovery point counts trending.
* **OPS 5 (flow into production):** the whole DR posture is five templates and one script. A new
  resource is protected by adding one tag; the audit control `BACKUP_RESOURCES_PROTECTED_BY_BACKUP_PLAN`
  catches the ones somebody forgot.
* **OPS 7 (readiness):** restore testing runs every week without a human; the Validation section is
  a full recovery drill you run in dev. See [resilience testing](../17-resilience-testing/) for the
  game-day format.

### Security

* **SEC 3 (permissions):** the AWS Backup service role uses the four AWS managed service policies
  plus a `PassRole` scoped to itself; the S3 replication role can read one bucket, write one bucket
  and use two keys, each with `kms:ViaService` and encryption-context conditions.
* **SEC 8 (data at rest):** vault A, data bucket and demo table use key A; vault B and the replica
  use key B; recovery points are re-encrypted on copy; rotation is on. The reports bucket uses
  SSE-S3 because its writer (the Audit Manager service-linked role) does not exist until the first
  report plan is created and cannot be named in a key policy earlier.
* **SEC 9 (data in transit):** all buckets deny non-TLS access; AWS Backup and S3 replication move
  data over the AWS backbone with TLS.
* **SEC 10 (incident response):** Vault Lock and the vault access policy (prod) are the ransomware
  controls; the runbook in Deployment is the incident procedure. For a stronger blast-radius
  boundary, copy to a vault in a separate backup account (see Variations).

### Reliability

* **REL 9 (backups):** this is the pattern for REL 9. Automated, tagged-in, tested, audited,
  retained, copied cross-Region, immutable in prod.
* **REL 10 (fault isolation):** the DR Region has its own key, vault, topic and bucket, and nothing
  in it depends on the primary Region at recovery time.
* **REL 12 (test reliability):** restore testing weekly; drills quarterly (Validation section).
* **REL 13 (DR):** strategy chosen and documented (backup and restore), RTO/RPO stated per resource
  class, runbook for failover and failback, cost of the strategy known.
* **REL 6 (monitoring):** alarms on the absence of success, not only on the presence of failure.

### Performance Efficiency

* **PERF 3 (data):** restores are the performance concern. Cold storage is cheap but restores take
  hours to start, so the RPO-defining `daily` rule stays warm. RDS restores are lazy-loaded (the
  instance is available quickly, I/O is slow until blocks arrive from S3): warm it up before cutover.
* **PERF 5 (process):** measure the actual restore time in every drill and record it next to the RTO.

### Cost Optimization

* **COST 5/COST 6:** the cheapest DR strategy. You pay for storage (warm, cold, replica) and a few
  dollars of alarms; nothing computes in the DR Region.
* **COST 7:** cold storage after 30 days for the long-retention rule; Intelligent-Tiering on the
  replica bucket.
* **COST 8 (data transfer):** cross-Region copies and replication are billed per GB transferred
  (about USD 0.02/GB). Daily incremental snapshots keep this small; the first copy of a large volume
  is the expensive one.
* **COST 4 (decommission):** lifecycles delete recovery points and noncurrent versions
  automatically; nothing is kept "just in case" without an expiry.

### Sustainability

* **SUS 2 (align to demand):** zero idle compute in the DR Region.
* **SUS 4 (data management):** cold storage tier, Intelligent-Tiering, lifecycle expiry, and a
  35-day rather than "forever" retention default.

## Failure modes and resilience

| Failure | Blast radius | Detection | Mitigation (built in) |
|---|---|---|---|
| Primary Region unavailable | Full outage until rebuilt | Application alarms; AWS Health | DR vault + S3 replica in another Region; runbook rebuilds and restores (RTO hours) |
| Ransomware / malicious deletion in primary Region | Data in primary Region | Sudden delete markers, `NumberOfRecoveryPointsExpired` spike, copy failures | Vault Lock, DR vault access policy, delete markers not replicated, noncurrent versions retained, PITR |
| Table / database dropped by a bad deployment | One data store | Application errors | PITR restore (RDS, Aurora, DynamoDB, S3) to a minute before the change |
| Backup job fails (permissions, quota, resource busy) | One recovery point missing | EventBridge rule within minutes, `NumberOfBackupJobsFailed` alarm | Next scheduled run; fix and start an on-demand job |
| Backup job never starts (plan disabled, selection empty, role deleted) | All recovery points | `no-backup-completed-24h` alarm, `BACKUP_LAST_RECOVERY_POINT_CREATED` control | Alarm treats missing data as breaching, so silence pages |
| Copy job fails (KMS policy, Vault Lock retention outside min/max) | DR Region missing recovery points | Copy job EventBridge rule, `NumberOfCopyJobsFailed`, `BACKUP_RESOURCES_PROTECTED_BY_CROSS_REGION` control | Fix and re-copy with `start-copy-job` |
| S3 replication stalls or fails | Replica behind | `ReplicationLatency`, `OperationsFailedReplication` alarms | Fix cause; S3 Batch Replication re-drives failed objects |
| Recovery point corrupt or unrestorable | Discovered too late | Weekly restore test, `RestoreTestingValidation` rule | Restore test fails -> investigate while you still have older points |
| KMS key A deleted or disabled | Everything encrypted with it unreadable | KMS alarms (account baseline) | Key retained on stack deletion; 30-day pending window; DR copies use key B |
| Vault Lock in compliance mode set with wrong retention | Cannot shorten; storage cost | Review during 3-day cooling-off | Deploy compliance mode in prod only after a governance-mode trial |

Recovery objectives as shipped: **RPO 24 h** for resources that only support snapshots (EC2/EBS,
EFS, FSx), **RPO minutes** for RDS/Aurora/DynamoDB/S3 with continuous backup and for objects in the
replicated bucket (15 minutes with RTC); **RTO 2-8 hours** depending on data volume: 30-60 minutes to
deploy templates, 30-120 minutes for database restores, plus validation and DNS.

## Scaling and performance

* **Number of resources.** Tag-based selection scales to thousands of resources; AWS Backup has a
  per-account concurrent job limit, and jobs that cannot start within `StartWindowMinutes` expire
  (alarmed). Spread large estates across several rules with different start times.
* **Data volume.** Snapshots are incremental; the first backup and the first cross-Region copy of a
  volume transfer everything. Budget the first copy of a multi-TB database over a weekend.
* **Restore time.** EBS and RDS restores are lazy-loaded; DynamoDB restores scale with table size
  (hours for TB tables) and land in a new table name; cold-storage restores take hours to start.
  For large S3 datasets the replica is already there, which is why both mechanisms are used.
* **Replication throughput.** S3 replication scales automatically; RTC gives the SLA; multi-GB
  objects dominate latency.

## Security controls

| Layer | Control |
|---|---|
| Vaults | Customer-managed keys per Region, Vault Lock (governance in prod parameters, compliance as a one-way option), vault access policy denying recovery point deletion except to a break-glass role (prod), notifications on modification |
| Backup plan | Service role with AWS managed service policies only, `aws:SourceAccount` on the trust policy, recovery point tags for attribution |
| S3 | Block public access, bucket owner enforced, versioning, SSE-KMS with bucket keys, TLS-only policies, delete markers not replicated, replication role with `kms:ViaService` and encryption-context conditions |
| DynamoDB | SSE-KMS with key A, PITR, deletion protection in prod |
| Reports | SSE-S3 bucket, bucket policy limited to the Audit Manager service-linked role with `bucket-owner-full-control`, TLS-only |
| Notifications | Encrypted SNS topics, topic policies limited to CloudWatch, EventBridge and AWS Backup from this account |
| Audit | Backup Audit Manager controls + daily reports; AWS Backup and S3 API calls in CloudTrail |

Not included by design: a separate backup account (AWS Organizations, cross-account copy) which is
the recommended blast-radius boundary for serious ransomware protection; AWS Config recorder set-up
(account baseline, required by Audit Manager); the break-glass role referenced by the vault policy.
See [security baseline](../20-security-baseline/).

## Cost model

Indicative monthly cost in `us-east-1`, on-demand pricing, for a small estate (one 100 GB RDS
instance, one 50 GB EC2 root volume, a 20 GB DynamoDB table, a 200 GB S3 bucket). Backup storage is
billed per GB-month of recovery points, copies again in the DR Region, transfer per GB.

| Component | dev (as shipped) | prod (as shipped) | Notes |
|---|---|---|---|
| Warm backup storage, primary vault | ≈ 5 (7-day retention, small data) | ≈ 40 (35 days of daily incrementals ≈ 400 GB at 0.05-0.10/GB) | RDS snapshot storage 0.095/GB; EBS 0.05/GB |
| Warm + cold storage, DR vault (copies) | ≈ 5 | ≈ 50 (warm) + ≈ 10 (weekly in cold at 0.01/GB) | Cold storage ≈ 80% cheaper, 90-day minimum |
| Cross-Region transfer | ≈ 1 | ≈ 10-30 | 0.02/GB; incremental after the first copy |
| S3 replica storage + replication | ≈ 5 | ≈ 5 (200 GB) + 0.02/GB transfer + RTC 0.015/GB | RTC only in prod |
| S3 continuous backup of the data bucket | ≈ 1 | ≈ 10-20 | Billed per GB of backup storage; skip the tag if the replica is enough |
| DynamoDB PITR + backups | < 1 | ≈ 4 (0.20/GB PITR) | |
| Restore testing | ≈ 2 (weekly db.t4g restore, 2 h) | ≈ 8 | Restored resources are billed while they exist |
| Backup Audit Manager + AWS Config | 0 (off in dev) | ≈ 5-10 (Config item recording) | Config recording of Backup resource types |
| CloudWatch (9 alarms, dashboard), EventBridge, SNS, KMS (2 keys) | ≈ 4 | ≈ 6 | |
| **Total** | **≈ USD 15-25** | **≈ USD 150-200** | Scales with data volume, not with compute |

For the same workload, pilot light adds a replicated database (≈ USD 250+/month), warm standby
adds idle compute on top, and active-active doubles production. Cost levers, cheapest first:

1. Only tag resources that need the daily rule; archival-only data goes on the weekly rule (or an
   extra monthly rule) with cold storage.
2. Keep daily retention at what compliance requires (35 days is the PITR maximum, not a requirement).
3. Skip S3 continuous backup on buckets that are already replicated unless you need point-in-time
   restore of the bucket; enable RTC only where the 15-minute SLA has a business owner.
4. Delete dev stacks at night: `destroy.sh` with `DELETE_RECOVERY_POINTS=true` (dev only).

## Observability

**Metrics that matter**

| Source | Metric | Healthy looks like | Alarm |
|---|---|---|---|
| AWS/Backup (vault A) | `NumberOfBackupJobsCompleted` per day | ≥ number of protected resources | `< 1` in 24 h (missing data = breaching) |
| AWS/Backup | `NumberOfBackupJobsFailed`, `NumberOfBackupJobsExpired` | 0 | `> 0` in 1 h |
| AWS/Backup | `NumberOfCopyJobsFailed` | 0 | `> 0` in 1 h |
| AWS/Backup | `NumberOfRestoreJobsFailed` | 0 | `> 0` in 1 h |
| AWS/Backup | `NumberOfRecoveryPointsCompleted`, `...Cold`, `...Expired` | Flat or growing with retention | Dashboard only |
| AWS/S3 (rule) | `ReplicationLatency` (s) | < 900 | `> 900` for 2 of 3 x 5 min |
| AWS/S3 (rule) | `OperationsFailedReplication` | 0 | `> 0` |
| AWS/S3 (rule) | `OperationsPendingReplication`, `BytesPendingReplication` | Near zero | Dashboard only |

**Composite alarm.** `<project>-<env>-DATA-PROTECTION-DEGRADED` = failed OR expired backup jobs OR
failed copy jobs OR no backup in 24 h OR failed replication. Page on this one.

**Events.** EventBridge rules deliver `Backup Job State Change` (FAILED/ABORTED/EXPIRED), `Copy Job
State Change` (FAILED), `Restore Job State Change` (COMPLETED/FAILED/ABORTED) and restore-test
validation failures to the alarm topic with the resource ARN and status message. The DR vault
publishes its own events (copy arrived, restore completed) to the DR Region topic.

**Reports.** `s3://<project>-<env>-backup-reports-<account>-<region>/backup-jobs/`, `copy-jobs/`
and `compliance/` (when the framework is enabled), one CSV/JSON per day. Query them with Athena or
attach them to the monthly compliance pack.

**Logs.** AWS Backup does not emit logs; job details are in the console and the reports. Restore
testing results appear in the AWS Backup console under Restore testing.

**Dashboard.** `<project>-<env>-dr-backup-restore`: jobs per day, copies per day, recovery point
counts, restore jobs, replication latency and pending/failed operations, plus the alarm widget.

## Deployment

Prerequisites:

* AWS CLI v2, Python 3 (used by the scripts to merge parameters), permissions to create IAM roles,
  KMS keys, AWS Backup and S3 resources in two Regions.
* For `EnableAuditFramework=true`: AWS Config recording turned on in the primary Region, including
  the types `AWS::Backup::BackupPlan`, `BackupSelection`, `BackupVault`, `RecoveryPoint`,
  `AWS::Config::ConfigurationRecorder` and the protected resource types. Without it the framework
  creation fails; the pattern therefore defaults to `false` (prod parameters set `true`).
* Two Regions. Defaults: `PRIMARY_REGION=us-east-1`, `DR_REGION=us-west-2`.
* Use a distinct `PROJECT_NAME` per pattern in the same account: exports are named
  `<project>-<env>-<Thing>` and two patterns with the same prefix in the same Region collide.

The generic `scripts/deploy-pattern.sh` deploys into one Region, so this pattern ships its own
scripts. Stack order (file names carry the Region):

| Layer | Region | Stack suffix | Creates | Typical time |
|---|---|---|---|---|
| `00-dr-region-vault.yaml` | DR | `-00-dr-region-vault` | KMS key B, DR vault (Vault Lock optional), SNS topic, restore-event rule | 2 min |
| `05-dr-region-s3-destination.yaml` | DR | `-05-dr-region-s3-destination` | Replica bucket (KMS B, versioned) | 1 min |
| `10-primary-region-backup.yaml` | primary | `-10-primary-region-backup` | KMS key A, alarm topic, vault A, plan, selections, service role, framework, report plans, restore testing | 3 min |
| `20-primary-region-s3-replication.yaml` | primary | `-20-primary-region-s3-replication` | Data bucket + CRR, replication role, demo DynamoDB table | 2 min |
| `30-primary-region-observability.yaml` | primary | `-30-primary-region-observability` | EventBridge rules, alarms, composite alarm, dashboard | 1 min |

`deploy.sh` deploys the DR Region first, reads `DrBackupVaultArn`, `DrKmsKeyArn`, `ReplicaBucketArn`
and `ReplicaBucketName` from the DR stacks with `describe-stacks` and passes them as parameters to
the primary stacks. Parameter files in `parameters/<env>/` and `Key=Value` arguments are merged like
the generic script does.

```bash
# dev, defaults (no Vault Lock, audit framework off, restore testing on)
patterns/12-dr-backup-restore/deploy.sh dev

# prod: edit parameters/prod/*.json first (e-mail, explicit ARNs), then
PRIMARY_REGION=us-east-1 DR_REGION=us-west-2 patterns/12-dr-backup-restore/deploy.sh prod

# update one layer, override a parameter
ONLY=10-primary-region-backup patterns/12-dr-backup-restore/deploy.sh dev VaultLockMode=governance
```

Protect a resource: add the tag `Backup=daily` (key and value are parameters) or list its ARN in
`ExplicitResourceArns`. To start a backup immediately instead of waiting for 05:00 UTC, use
`aws backup start-backup-job` as shown in the Validation section.

### Recovery runbook (failover to the DR Region)

Run these from a workstation with credentials for the account; every command targets `$DR_REGION`.

1. **Declare and freeze.** Decide that the primary Region is not coming back within the RTO. If any
   part of it still works, stop writers (scale the ASG to zero, revoke application credentials) so
   the two Regions cannot diverge.
2. **Pick the recovery points.** List what the DR vault holds; note the newest completion time per
   resource. That time is your actual RPO.
   ```bash
   aws backup list-recovery-points-by-backup-vault --region $DR_REGION \
     --backup-vault-name app-patterns-prod-dr-vault \
     --query 'sort_by(RecoveryPoints,&CompletionDate)[].[ResourceType,ResourceArn,CompletionDate,RecoveryPointArn]' --output table
   ```
3. **Rebuild the infrastructure.** Deploy the application pattern's network, security and compute
   layers into the DR Region (for example pattern 01 layers `00`, `10`, `30`, `40`, `50`; skip the
   data layer, you will restore it). `AWS_REGION=$DR_REGION scripts/deploy-pattern.sh
   patterns/01-three-tier-web-app prod`. Certificates and hosted zone parameters must already exist
   in the DR Region (ACM certificates are Regional; request them in both Regions in advance).
4. **Restore the relational database.** An RDS restore needs a subnet group, a parameter group and
   a security group in the DR Region; the rebuilt data layer's exports give you all three. Restore
   into a new identifier, then repoint the application (or update the `DbEndpoint` export).
   ```bash
   aws backup start-restore-job --region $DR_REGION \
     --recovery-point-arn arn:aws:rds:us-west-2:123456789012:snapshot:awsbackup:job-REPLACE \
     --iam-role-arn arn:aws:iam::123456789012:role/app-patterns-prod-backup-service \
     --metadata '{"DBInstanceIdentifier":"app-patterns-prod-mysql-dr","DBSubnetGroupName":"app-patterns-prod-db-subnets","VpcSecurityGroupIds":"sg-REPLACE","DBParameterGroupName":"app-patterns-prod-mysql8","MultiAZ":"true","PubliclyAccessible":"false"}'
   aws backup describe-restore-job --region $DR_REGION --restore-job-id <id>   # until COMPLETED
   ```
   The restored instance is available in 15-40 minutes but lazy-loads blocks from S3; run a warm-up
   query (full table scan of the hot tables) before opening traffic.
5. **Restore DynamoDB tables.** Restores land in a new table name; restore with the original name
   if the rebuilt stack did not create the table, otherwise restore to `<name>-restored` and swap
   in the application configuration.
   ```bash
   aws backup start-restore-job --region $DR_REGION --recovery-point-arn <ddb-recovery-point> \
     --iam-role-arn arn:aws:iam::123456789012:role/app-patterns-prod-backup-service \
     --metadata '{"targetTableName":"app-patterns-prod-orders","encryptionType":"KMS","kmsMasterKeyArn":"<key B arn>"}'
   ```
6. **Restore EC2 instances that hold state** (most do not: pattern 01 instances are stateless and
   are recreated by the ASG). An EC2 recovery point restores to a new instance from the backed-up
   AMI and volumes; pass `InstanceType`, `SubnetId`, `SecurityGroupIds`, `IamInstanceProfileName`
   in `--metadata`. For fleets, restore one, create an AMI from it, update the launch template.
7. **Promote the S3 replica.** Point the application at
   `<project>-<env>-data-replica-<account>-<dr-region>` (output `ReplicaBucketName`). It already
   holds every replicated version. If the primary Region is permanently lost, later create a new
   replication rule from this bucket to a new DR bucket. If you need objects deleted before the
   disaster (delete markers are not replicated) they are still there; if you need a point in time,
   restore from the S3 continuous backup in the DR vault instead.
8. **Cut over DNS.** Update the Route 53 records to the rebuilt load balancer / distribution
   (alias record change; lower the TTL to 60 s in advance if you use non-alias records). With
   Route 53 Application Recovery Controller (described in [warm standby](../14-dr-warm-standby/))
   this would be a routing-control flip; for backup and restore a record change is proportionate.
9. **Validate and communicate.** Run the application's Validation section against the DR Region,
   check the data timestamp against the RPO you noted in step 2, tell stakeholders what was lost.
10. **Protect the new primary.** Deploy this pattern again with the Regions swapped
    (`PRIMARY_REGION=us-west-2 DR_REGION=us-east-1`, or a third Region) so the recovered workload
    has backups from day one.

### Failback (return to the original Region)

Failback is a planned migration, not an emergency, so take the time to do it cleanly:

1. Confirm the original Region is healthy (AWS Health, your own canaries) and that its stacks are
   deleted or frozen; never let two writers coexist.
2. Redeploy the infrastructure in the original Region from templates.
3. Move the data back: fresh backups taken in the DR Region now copy to the original Region (step
   10 above); restore them there at a quiet time. The S3 replication rule from step 7 has been
   copying continuously.
4. Freeze writes in the DR Region, take a final backup and copy, restore the delta (or accept the
   small loss), switch DNS back, validate.
5. Return the DR Region to "backup only": delete the rebuilt compute stacks, keep the vault and
   replica bucket, redeploy this pattern with the original Region mapping.

DNS TTLs: alias records to ALB/CloudFront follow the target's TTL (60 s). For non-alias records
set the TTL to 60 s permanently; a 24-hour TTL turns a one-hour RTO into a one-day RTO.

## Validation

Functional (dev, both Regions):

```bash
PROJECT=app-patterns; ENV=dev; P=us-east-1; D=us-west-2
TABLE=$(aws cloudformation describe-stacks --region $P --stack-name $PROJECT-$ENV-dr-backup-restore-20-primary-region-s3-replication \
  --query "Stacks[0].Outputs[?OutputKey=='DemoTableName'].OutputValue" --output text)
BUCKET=$(aws cloudformation describe-stacks --region $P --stack-name $PROJECT-$ENV-dr-backup-restore-20-primary-region-s3-replication \
  --query "Stacks[0].Outputs[?OutputKey=='DataBucketName'].OutputValue" --output text)
REPLICA=$(aws cloudformation describe-stacks --region $D --stack-name $PROJECT-$ENV-dr-backup-restore-05-dr-region-s3-destination \
  --query "Stacks[0].Outputs[?OutputKey=='ReplicaBucketName'].OutputValue" --output text)

# 1. Write data, watch it replicate (usually < 1 min without RTC)
aws dynamodb put-item --region $P --table-name $TABLE --item '{"pk":{"S":"order#1"},"sk":{"S":"2025-01-01"},"total":{"N":"42"}}'
echo "hello dr" > /tmp/hello.txt && aws s3 cp /tmp/hello.txt s3://$BUCKET/hello.txt
sleep 60; aws s3 ls s3://$REPLICA/ --region $D          # hello.txt appears

# 2. On-demand backup + copy: the job completes in minutes and a copy job follows automatically
ROLE=$(aws cloudformation describe-stacks --region $P --stack-name $PROJECT-$ENV-dr-backup-restore-10-primary-region-backup \
  --query "Stacks[0].Outputs[?OutputKey=='BackupServiceRoleArn'].OutputValue" --output text)
JOB=$(aws backup start-backup-job --region $P --backup-vault-name $PROJECT-$ENV-vault \
  --resource-arn arn:aws:dynamodb:$P:$(aws sts get-caller-identity --query Account --output text):table/$TABLE \
  --iam-role-arn $ROLE --lifecycle DeleteAfterDays=7 --query BackupJobId --output text)
aws backup describe-backup-job --region $P --backup-job-id $JOB --query State
aws backup list-copy-jobs --region $P --by-resource-type DynamoDB --query 'CopyJobs[0].State'
aws backup list-recovery-points-by-backup-vault --region $D --backup-vault-name $PROJECT-$ENV-dr-vault --query 'RecoveryPoints[].ResourceArn'

# 3. Restore the copy in the DR Region into a new table and read the item back (the real drill)
RP=$(aws backup list-recovery-points-by-backup-vault --region $D --backup-vault-name $PROJECT-$ENV-dr-vault \
  --query 'RecoveryPoints[0].RecoveryPointArn' --output text)
aws backup start-restore-job --region $D --recovery-point-arn $RP --iam-role-arn $ROLE \
  --metadata "{\"targetTableName\":\"$TABLE-drill\"}"
aws dynamodb get-item --region $D --table-name $TABLE-drill --key '{"pk":{"S":"order#1"},"sk":{"S":"2025-01-01"}}'   # after COMPLETED
```

Failure injection (dev):

```bash
# 4. Ransomware rehearsal: delete every object in the primary bucket. The replica keeps them
#    (delete markers are not replicated) and the versions survive in the primary too.
aws s3 rm s3://$BUCKET --recursive
aws s3 ls s3://$REPLICA/ --region $D                     # still lists hello.txt

# 5. Break replication: remove the EncryptReplicaObjects statement from the replication role's
#    inline policy, upload an object, wait 5-10 min for OperationsFailedReplication > 0 and the
#    composite alarm, then repair by redeploying layer 20:
ONLY=20-primary-region-s3-replication patterns/12-dr-backup-restore/deploy.sh dev

# 6. Silence alarm: delete the by-tag selection in the console and confirm
#    no-backup-completed-24h goes to ALARM the next day; redeploy layer 10 to repair.
```

Expected observations: test 1 shows the object in the replica within a minute; tests 2-3 produce a
completed backup job, a completed copy job, a recovery point in the DR vault and a restored table
containing the item (the pattern's RTO measured end to end: note the time); test 4 shows the
replica untouched; tests 5-6 fire `DATA-PROTECTION-DEGRADED`. Clean up the drill table with
`aws dynamodb delete-table --region $D --table-name $TABLE-drill`. Run tests 2-3 quarterly in prod
against a restore of the production database into an isolated VPC and record the measured time
against the RTO; the weekly restore testing plan does the small version for you.

## Cleanup

```bash
# dev: empty the buckets and delete every recovery point first (both are irreversible), then the stacks
EMPTY_BUCKETS=true DELETE_RECOVERY_POINTS=true patterns/12-dr-backup-restore/destroy.sh dev
```

In prod the vaults, buckets, demo table and both KMS keys are retained on purpose, and a vault with
Vault Lock in compliance mode cannot be deleted until its last recovery point expires. Review and
delete the retained resources manually when you are sure (KMS keys wait 30 days).

## Variations and related patterns

* **Separate backup account (recommended for prod).** Create the DR vault in a dedicated account
  managed by AWS Organizations, allow the source account in the vault access policy and use
  cross-account `CopyActions`. A compromised production account then has no path to its backups.
  AWS Backup also supports organisation-wide backup policies that push this plan to every account.
* **Logically air-gapped vault.** `AWS::Backup::LogicallyAirGappedBackupVault` is an AWS-owned,
  always-locked vault that can be shared with other accounts through AWS RAM for recovery; use it
  as the DR vault when the threat model includes the loss of the account itself.
* **Monthly rule with multi-year retention** for regulatory archives: a third rule with
  `MoveToColdStorageAfterDays: 30`, `DeleteAfterDays: 2555`, and a higher `VaultMaxRetentionDays`.
* **Climb the ladder.** Keep this pattern as the foundation and add [pilot light](../13-dr-pilot-light/)
  (replicated database, compute at zero) when the RTO must drop to tens of minutes, or
  [warm standby](../14-dr-warm-standby/) for minutes. [Multi-Region active-active](../15-multi-region-active-active/)
  still needs backups for logical corruption.
* **Infrastructure as the backup.** Every pattern here is CloudFormation; pair this pattern with
  [CI/CD pipeline](../23-ci-cd-pipeline/) so the DR Region deployment is a pipeline stage you have
  already run, not a first-time deployment under pressure.
* **Test regularly.** [Resilience testing](../17-resilience-testing/) covers game days and AWS Fault
  Injection Service; the Validation section above is the backup-and-restore game day.
* **Decision guide.** [docs/decision-guides/disaster-recovery.md](../../docs/decision-guides/disaster-recovery.md)
  compares the four strategies against RTO/RPO and budget.

## Real-world examples

* **Retail back office:** ERP integration databases and reporting warehouses with an accepted
  one-day RTO; daily rule with PITR on RDS, weekly cold copies for year-end audits, restore test
  every Sunday. The storefront itself sits on warm standby.
* **Financial services:** regulatory retention (7 years) with Vault Lock in compliance mode in a
  separate backup account; Backup Audit Manager reports are the evidence handed to auditors.
* **Healthcare:** imaging archives in S3 with Cross-Region Replication and Object Lock, patient
  portal database with continuous backup; restore drills documented for the compliance programme.
* **Public sector / education:** hundreds of small applications, none justifying a standby; one
  organisation-wide backup policy with tag-based selection protects all of them.
* **Media:** rendered assets in S3 replicated with RTC (publishing delayed by minutes in an
  outage); the CMS database is restored from backup because editors can wait an hour.

## References

* [AWS Well-Architected: Disaster recovery options in the cloud](https://docs.aws.amazon.com/whitepapers/latest/disaster-recovery-workloads-on-aws/disaster-recovery-options-in-the-cloud.html)
* [AWS Well-Architected Framework: REL 13 plan for disaster recovery](https://docs.aws.amazon.com/wellarchitected/latest/reliability-pillar/plan-for-disaster-recovery-dr.html)
* [AWS Backup developer guide](https://docs.aws.amazon.com/aws-backup/latest/devguide/whatisbackup.html)
* [AWS Backup: creating backup plans, lifecycle and cold storage](https://docs.aws.amazon.com/aws-backup/latest/devguide/creating-a-backup-plan.html)
* [AWS Backup: continuous backups and point-in-time recovery](https://docs.aws.amazon.com/aws-backup/latest/devguide/point-in-time-recovery.html)
* [AWS Backup: cross-Region backup (copy actions)](https://docs.aws.amazon.com/aws-backup/latest/devguide/cross-region-backup.html)
* [AWS Backup Vault Lock](https://docs.aws.amazon.com/aws-backup/latest/devguide/vault-lock.html)
* [AWS Backup Audit Manager controls](https://docs.aws.amazon.com/aws-backup/latest/devguide/controls-and-remediation.html)
* [AWS Backup: creating report plans](https://docs.aws.amazon.com/aws-backup/latest/devguide/create-report-plan-console.html)
* [AWS Backup: restore testing](https://docs.aws.amazon.com/aws-backup/latest/devguide/restore-testing.html)
* [AWS Backup: restoring RDS, DynamoDB and EC2 recovery points (restore metadata)](https://docs.aws.amazon.com/aws-backup/latest/devguide/restoring-a-backup.html)
* [AWS Backup: monitoring with CloudWatch and EventBridge](https://docs.aws.amazon.com/aws-backup/latest/devguide/monitoring.html)
* [Amazon S3 replication and Replication Time Control](https://docs.aws.amazon.com/AmazonS3/latest/userguide/replication.html)
* [Amazon S3: replicating objects encrypted with SSE-KMS](https://docs.aws.amazon.com/AmazonS3/latest/userguide/replication-config-for-kms-objects.html)
* [Amazon S3 Batch Replication](https://docs.aws.amazon.com/AmazonS3/latest/userguide/s3-batch-replication-batch.html)
* [Amazon DynamoDB point-in-time recovery](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/PointInTimeRecovery.html)
* [Route 53 Application Recovery Controller](https://docs.aws.amazon.com/r53recovery/latest/dg/what-is-route53-recovery.html)
