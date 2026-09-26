# 09. Batch processing

`Pillars: Cost · Sustainability` · `Complexity: medium` · `Cost tier: $ (dev ≈ USD 50/month, prod ≈ USD 250/month for ~500 jobs/night)`

Scheduled, embarrassingly-parallel work (nightly reports, ETL, rendering, scoring, reconciliation)
run as containers on AWS Batch with Fargate Spot, orchestrated by a Step Functions workflow that
runs one job per input object, notifies failures and fails the run when something is missing.
An EventBridge Scheduler cron starts it; nothing runs (or costs) between runs.

## TL;DR

* Files land under `incoming/` in an S3 input bucket. Every night EventBridge Scheduler starts a
  Step Functions Standard workflow that lists the prefix and runs one AWS Batch job per object
  through a bounded-concurrency Map state.
* Jobs are Fargate tasks on Graviton (arm64). The job queue tries the Fargate **Spot** compute
  environment first (up to 70% cheaper) and spills over to on-demand Fargate when Spot is full.
  Spot reclaims and infrastructure errors are retried by Batch; a deterministic application error
  (exit code 1) fails fast.
* Each job is idempotent: the output key is derived from the input key, a re-run overwrites the same
  report, and a retried attempt that finds its input already archived exits successfully.
* A failed job does not stop the run: the Map catches it, publishes an SNS notification with the
  key and the error, and continues with the other inputs. At the end the run fails (and alarms)
  if any item failed, so "partial success" is never silent.
* AWS Batch publishes no queue metrics, so a 60-line Lambda publishes queue depth, oldest RUNNABLE
  age and retried-job counts, and job state changes are archived to CloudWatch Logs for metric
  filters and forensics. Four layers (`00-network`, `10-batch`, `20-orchestration`,
  `30-observability`); `Environment=prod` switches on a NAT gateway per AZ, 3 AZs, 256 vCPU
  ceilings, archive storage tiers, 365-day retention and the "the run did not start" alarm.

## Problem and context

Most organisations have work that is naturally periodic and bulk: the end-of-day risk report, the
nightly warehouse load, invoice generation on the 1st, re-encoding a video catalogue, scoring every
customer with a new model, reconciling yesterday's payments against the bank file. It is **bursty**
(nothing for 23 hours, then 500 units of work due before 06:00), each unit is **independent** and
often **long** (minutes to hours, with native dependencies that are awkward to package as a Lambda
function), and correctness matters more than latency: each input must be processed exactly once,
and somebody must know by 07:00 if it was not.

The classic answer is a cron server: one EC2 instance (or a data centre box) with a crontab, shell
scripts and log files nobody reads. It fails in familiar ways: sized for the peak and idle 95% of
the time, a hung job blocks the next night's run, a silent failure goes unnoticed until the business
asks for the report, and scaling means a bigger instance. This pattern replaces the cron server with
managed, pay-per-second capacity and a workflow that makes success and failure explicit.

## When to use it / when not to use it

Use it when:

* Units of work take minutes to hours, need a container (own runtime, native tools, > 10 GB of
  temporary disk, multiple vCPUs) and can be described as "run this command with these arguments".
* Work is triggered by a schedule or by the arrival of a batch of files, and it is fine (even
  desirable) that nothing runs between batches.
* Jobs can be **retried safely**. Spot only pays off if an interruption costs you a retry, not a
  corrupted output.
* You want a cost ceiling: `MaxvCpus` on the compute environment is exactly that.

Do not use it when:

* Each unit finishes in seconds and needs little memory: Lambda is simpler and cheaper, and a
  Step Functions Distributed Map can fan out to 10,000 concurrent invocations. Below ~1 minute per
  item, Batch's scheduling latency (30-90 s per job on Fargate) dominates.
* The work is a continuous stream: go to [real-time streaming](../08-real-time-streaming/) or
  [queue-based load leveling](../07-queue-based-load-leveling/).
* The work *is* a SQL or Spark transformation over a data lake: AWS Glue or EMR Serverless give you
  the engine, the catalog and the shuffle for free; see [data lake and analytics](../10-data-lake-analytics/).
* Jobs depend on each other in a DAG with hundreds of nodes: Batch job dependencies work, but
  Step Functions (this pattern) or Amazon MWAA (Airflow) are built for that. How the options compare:

| Option | Unit of work | Max duration | Best at | Watch out for |
|---|---|---|---|---|
| Lambda (+ Distributed Map) | function, ≤ 10 GB RAM, 6 vCPU | 15 min | thousands of short items, no container to build | 15-minute limit, 10 GB ephemeral disk |
| **AWS Batch on Fargate** (this pattern) | container, ≤ 16 vCPU / 120 GB | unlimited (you set a timeout) | minutes-to-hours jobs, Spot, cost ceiling, no instances | 30-90 s scheduling latency per job |
| AWS Batch on EC2 / EC2 Spot | container on your instances, GPUs, > 120 GB RAM | unlimited | HPC, GPU, huge memory, custom AMIs | instance management, AMI updates |
| AWS Glue | Spark or Python shell job | 48 h (Spark) | ETL over the catalog, bookmarks | Spark tuning, DPU minimums |
| Amazon EMR / EMR Serverless | Spark, Hive, Presto clusters | unlimited | petabyte analytics, existing Spark code | cluster cost and tuning |
| Amazon MWAA | Airflow DAG | - | complex dependencies, many teams | it schedules, something else must run the work |

## Architecture

```mermaid
flowchart TB
    SCH[EventBridge Scheduler<br/>cron 02:00, flexible window,<br/>retries, DLQ] -->|StartExecution| SFN

    subgraph SFN["Step Functions Standard workflow (nightly-report-run)"]
        L[ListObjectsV2<br/>incoming/] --> C{objects?}
        C -->|0| OK0([Succeed])
        C -->|n| MAP[Map · MaxConcurrency 10<br/>one iteration per object]
        MAP --> SUB[Batch SubmitJob .sync]
        SUB -->|FAILED| NI[SNS notify item] --> REC[mark FAILED,<br/>continue]
        SUB -->|SUCCEEDED| OKI[mark SUCCEEDED]
        REC & OKI --> SUM{any failed?}
        SUM -->|no| OK([Succeed])
        SUM -->|yes| NR[SNS notify run] --> F([Fail])
    end

    subgraph BATCH["AWS Batch"]
        Q[Job queue<br/>1. Fargate Spot  2. Fargate on-demand<br/>cancel RUNNABLE > 1h]
        JD[Job definition<br/>arm64, 0.5 vCPU / 1 GB,<br/>3 attempts, 1 h timeout]
    end
    SUB --> Q
    Q --> JD

    subgraph VPC["VPC 10.9.0.0/16"]
        subgraph Priv["Private subnets (2-3 AZs)"]
            T1[Fargate Spot task]
            T2[Fargate Spot task]
            T3[Fargate task]
        end
        NAT[NAT gateway<br/>1 dev / per AZ prod]
        S3EP[S3 gateway endpoint]
    end
    JD --> T1 & T2 & T3
    T1 & T2 & T3 -->|get incoming/*| IN[(S3 input bucket<br/>Glacier IR 30/90d)]
    T1 & T2 & T3 -->|put reports/*| OUT[(S3 output bucket<br/>Intelligent-Tiering)]
    T1 & T2 & T3 -.->|image, packages| NAT
    IN & OUT -.- S3EP

    EB[EventBridge rule<br/>Batch Job State Change] -->|all states| LG[CloudWatch Logs<br/>job-events + metric filters]
    EB -->|FAILED| NT[SNS notification topic]
    LAM[Lambda queue-metrics<br/>every 5 min] --> CW[CloudWatch<br/>alarms · composite · dashboard]
    CW --> AT[SNS alarm topic]
    KMS[KMS CMK] -.-> IN & OUT & LG & NT & AT
```

## Components

| Service | Role in this pattern | Why this service | Alternatives |
|---|---|---|---|
| Amazon EventBridge Scheduler | Cron with a time zone, a 15-minute flexible start window, retry policy and a dead-letter queue; starts the state machine with a JSON input. | Purpose-built scheduler: time zones and DST, one-off `at()` schedules, at-least-once delivery with DLQ; an EventBridge rule with `cron()` has none of that. | EventBridge rule schedule, Amazon MWAA, a cron container. |
| AWS Step Functions (Standard) | The run: list inputs, fan out with a Map state, wait for each job with `.sync`, catch per-item failures, notify, decide the run outcome. Execution history and X-Ray traces. | Long-running (up to a year), exactly-once execution names, visual history of every night, SDK integrations mean no glue Lambda code. | Batch array jobs + a Lambda poller, Airflow, a "driver" job. |
| AWS Batch | Job queue with Spot-first placement, two managed Fargate compute environments, a job definition with retry strategy and timeout. Schedules, places and retries containers. | Queueing, placement, retries and Spot fallback are configuration, not code. `MaxvCpus` is a hard cost ceiling. | ECS RunTask from Step Functions (no queue, no retry policy), EKS Jobs, EC2 with a scheduler. |
| AWS Fargate (Spot and on-demand) | Runs each job as an isolated task with its own vCPU/memory, no instances to patch. arm64 (Graviton). | No cluster capacity to manage; Spot is up to 70% cheaper and batch work tolerates the 2-minute reclaim notice. | EC2 Spot fleets managed by Batch (GPUs, > 120 GB RAM, custom AMIs). |
| Amazon S3 | Input bucket (`incoming/` → `processed/`), output bucket (`reports/`). Versioned, KMS, lifecycle to Glacier Instant Retrieval, Deep Archive and Intelligent-Tiering. | Durable, cheap, decoupled hand-off between producers and jobs; storage classes match how often results are read. | EFS for shared scratch, a database for small results. |
| Amazon VPC | Public subnets for NAT only, private subnets for tasks, S3 gateway endpoint, optional ECR/Logs interface endpoints, flow logs. | Tasks are unreachable from the internet; the gateway endpoint keeps S3 bytes off the NAT bill. | Public subnets with public IPs (cheaper, worse posture). |
| Amazon EventBridge (rules) | Archives every Batch job state change to CloudWatch Logs and forwards FAILED jobs to the notification topic as a readable sentence. | Batch emits rich events and no metrics; events to Logs give an audit trail, Logs Insights and metric filters for free. | Poll DescribeJobs from the workflow, Batch console. |
| AWS Lambda | `queue-metrics` publishes `JobsRunnable`, `JobsRunning`, `OldestRunnableJobAgeSeconds`, `JobsRetried` every 5 minutes. | The one metric that matters for a queue (how long has the oldest job waited?) does not exist natively. | Container Insights (EC2 only), third-party agents. |
| Amazon CloudWatch | 12 alarms, a composite alarm, metric filters, a dashboard, log groups for jobs, execution history and events. | Native metrics for Step Functions and Scheduler; alarms on custom metrics for Batch. | Third-party observability platforms. |
| Amazon SNS | Two topics: alarms (on-call) and notifications (report owners). | Separating "something is broken" from "your report failed" keeps both audiences listening. | EventBridge to a ticketing system. |
| AWS KMS | One CMK for buckets, topics, queues and log groups. | Audit trail of decrypts, rotation, revocation. | AWS-managed keys. |
| Amazon SQS | Dead-letter queues for the scheduler and for the EventBridge rules. | An undelivered event is kept 14 days instead of vanishing; both queues are alarmed. | None (silent loss). |

## Request and data flow

1. Producers (an upstream system, a partner SFTP gateway, a Lambda) write files to
   `s3://<input>/incoming/`. Nothing happens yet: writing is cheap, and the run is scheduled.
2. At 02:00 in the schedule's time zone (plus 0-15 minutes of flexible window, so a hundred teams'
   02:00 jobs do not start on the same second), EventBridge Scheduler calls `StartExecution` with
   `{"prefix": "incoming/", "sleepSeconds": "0", "source": "scheduler"}`. If the call fails it
   retries for up to an hour, then parks the event in the scheduler DLQ.
3. `SetDefaults` and `MergeConfig` merge the caller's input over defaults with `States.JsonMerge`,
   so a manual `start-execution` with `{}` behaves like the schedule.
4. `ListInputs` calls S3 `ListObjectsV2` directly (SDK integration, no Lambda) and keeps up to
   `MaxInputsPerRun` objects. Zero objects is a normal outcome: the run ends in `NothingToProcess`.
5. `ProcessInputs` is an inline Map with `MaxConcurrency` iterations at once. Each iteration skips
   zero-byte folder markers, then calls Batch `SubmitJob` with the `.sync` suffix: Step Functions
   submits the job, subscribes to its completion event through a managed EventBridge rule, and
   pauses (no polling, no cost) until the job reaches `SUCCEEDED` or `FAILED`.
6. AWS Batch places the job in the first compute environment with free vCPUs: Fargate Spot, then
   Fargate on-demand when Spot is at `MaxvCpus`. Fargate pulls the image, starts the container in a
   private subnet with the job role's credentials, and streams stdout to the `batch/jobs` log group.
7. The job downloads `s3://<input>/<key>`, computes its report, writes
   `s3://<output>/reports/<key>.json` and finally moves the input to `processed/`. A key containing
   `poison` exits 1 on purpose; an input already archived while its report exists exits 0 (a retried
   attempt of a job that had actually finished).
8. If Spot reclaims the task (SIGTERM, 2 minutes, then SIGKILL), Batch evaluates the retry strategy:
   infrastructure reasons and non-1 exit codes go back to the **front** of the queue for another
   attempt (up to `JobAttempts`); exit code 1 fails the job immediately.
9. On job failure the iteration's `Catch` records `{status: FAILED, error, cause}`, publishes it to
   the notification topic and ends normally so the other iterations keep running. EventBridge
   independently archives the FAILED event and notifies the team with the job id and log stream.
10. After the Map, `Summarize` computes `hasFailures` with `States.ArrayContains`. Any failure
    publishes a "run failed" message and ends the execution in `RunFailed`, which trips the
    `ExecutionsFailed` and composite alarms. Otherwise the run succeeds and the reports are in the
    output bucket before the office opens.

## Well-Architected review

### Operational Excellence

* **OPS 4/OPS 8 (observability):** the run is a Step Functions execution you can read state by
  state; job stdout is in CloudWatch Logs with one stream per attempt; every job state change is
  archived; the dashboard reads top-to-bottom (schedule, runs, queue, jobs) and the composite alarm
  answers "will the reports be late?".
* **OPS 5/OPS 6 (flow and deployment risk):** four templates, one command, `dev` and `prod` differ
  by a parameter. Every change to the job definition creates a new revision that the workflow picks
  up by name at the next run; a bad revision fails jobs loudly (SNS + alarm) instead of silently
  producing wrong reports, and rolling back is deploying the previous template.
* **OPS 10 (events):** job failure notifications go to the owning team, infrastructure alarms go to
  on-call, and the "late report" playbook in [docs/playbooks](../../docs/playbooks/) starts from the
  dashboard's queue row.

### Security

* **SEC 2/SEC 3 (identities and permissions):** the execution role can only write the job log group
  and pull from the account's ECR; the job role can read `incoming/`, write `processed/` and
  `reports/` and use the KMS key only through S3; the orchestrator role can submit to one queue and
  one job definition, list one bucket and publish to one topic. Trust policies carry
  `aws:SourceAccount` conditions.
* **SEC 4 (detection):** VPC flow logs, the job-events archive (who ran what, when, with which exit
  code) and Step Functions execution history with X-Ray.
* **SEC 5/SEC 6 (network and compute protection):** private subnets, no public IPs, a security group
  with no ingress and HTTPS-only egress; Fargate means no hosts, no SSH and a fresh isolated task
  per job; the image reference is a parameter so you can pin a digest.
* **SEC 8/SEC 9 (data at rest and in transit):** buckets, topics, DLQs and log groups use the
  rotated CMK (bucket keys cut KMS calls); bucket policies deny non-TLS access.

### Reliability

* **REL 1 (quotas):** `MaxvCpus` per environment, `MaxConcurrency` on the Map (inline limit 40),
  `MaxInputsPerRun` (256 KB state limit) and the state-transition alarm make the relevant quotas
  visible in parameters rather than discovered at 03:00.
* **REL 4/REL 5 (distributed system interactions):** explicit retries with backoff and jitter
  (Batch API calls, SNS publishes), timeouts at three levels (job attempt, run, Scheduler event age),
  and idempotent jobs so any retry is safe.
* **REL 6 (monitoring):** queue depth and oldest-RUNNABLE age are published because "jobs are
  waiting and nothing is happening" is the most common batch failure and has no native metric.
* **REL 7 (adapt to demand):** Batch scales Fargate tasks from zero to `MaxvCpus` and back to zero;
  a bigger batch just takes longer, it never needs a bigger server.
* **REL 10/REL 11 (isolation and component failure):** 2-3 AZs and several Spot pools; one bad input
  fails one job, not the other 499. Spot reclaim → retry from the front of the queue; Spot exhausted
  → on-demand environment; job hung → attempt timeout; RUNNABLE for an hour → cancelled with a
  reason; schedule not delivered → DLQ and alarm.
* **REL 13 (DR):** inputs and outputs are versioned S3 objects; the pipeline is four stacks that
  redeploy in 15 minutes in another Region. RPO is "the last file written", RTO one deploy plus one
  manual run; Cross-Region Replication gives a warm copy, see [DR: backup and restore](../12-dr-backup-restore/).

### Performance Efficiency

* **PERF 1/PERF 2 (selection):** Fargate arm64 is ~20% cheaper per vCPU-hour than x86 and Graviton
  is faster for most workloads; job size (`JobVcpu`, `JobMemoryMb`) is a parameter so you right-size
  from the memory usage in the log stream.
* **PERF 3/PERF 4 (data and networking):** S3 through the gateway endpoint gives each task tens of
  MB/s without a shared file system; /24 private subnets per AZ hold 250 tasks each; interface
  endpoints are optional because the sample image is public.
* **PERF 5 (process):** the dashboard's run duration, oldest-RUNNABLE and retried-jobs widgets tell
  you whether a slow night was capacity, Spot churn or slower jobs.

### Cost Optimization

* **COST 5/COST 6 (service and size selection):** Fargate Spot first, on-demand only as overflow;
  small tasks (0.5 vCPU) so partial capacity is never idle; Graviton.
* **COST 7 (pricing models):** Spot for batch is the textbook case: an interruption costs a retry,
  and the retry strategy makes that automatic. Per-job cost math is in the cost model below.
* **COST 8 (data transfer):** the S3 gateway endpoint keeps input/output bytes off NAT processing
  charges; installing tooling at start-up through the NAT is the one avoidable charge left.
* **COST 9 (supply and demand):** capacity is zero between runs; `MaxvCpus` caps the nightly bill;
  jobs stuck RUNNABLE are cancelled after an hour instead of running late into the business day.
* **COST 3 (monitoring):** `PropagateTags` puts `RunId`, `Project` and `Environment` on every task,
  so Cost Explorer can show cost per run.

### Sustainability

* **SUS 2 (align to demand):** no idle cron server; compute exists only while jobs run, and the
  flexible start window spreads load instead of adding to the 02:00 peak.
* **SUS 4 (data management):** inputs move to Glacier Instant Retrieval and Deep Archive; outputs to
  Intelligent-Tiering; noncurrent versions expire; log retention is bounded.
* **SUS 5 (hardware):** Graviton (arm64) tasks; Spot uses capacity that would otherwise sit idle.

## Failure modes and resilience

| Failure | Blast radius | Detection | Mitigation (built in) |
|---|---|---|---|
| Fargate Spot reclaims a task mid-job | One job attempt (minutes of work) | `JobsRetried` metric rises; attempt `statusReason` in job events | Retry strategy sends the job back to the front of the queue; idempotent output means the retry overwrites, never duplicates |
| No Spot capacity for hours | Run is slow; jobs wait in RUNNABLE | `OldestRunnableJobAgeSeconds` alarm at 30 min | Queue spills to the on-demand environment when Spot is at `MaxvCpus`; jobs RUNNABLE > 1 h for capacity reasons are cancelled with a reason (and the item fails visibly) rather than running into the business day |
| Bad input file | One job | Job exits 1 → `FAILED` event → SNS notification with key and log stream | `EvaluateOnExit` exits without retrying; the Map records the item as FAILED and continues; the run ends FAILED so the gap is not silent |
| Bug in the job image (all jobs fail) | Whole run | `BatchJobsFailed` ≥ 3/hour alarm, `ExecutionsFailed`, composite alarm | Fix and redeploy layer 10 (new job definition revision), re-run manually; inputs still in `incoming/` because archiving happens after success |
| Job hangs (deadlock, stuck download) | One job | Attempt terminated at `JobTimeoutSeconds`; `RunDuration` alarm if many | Batch terminates the attempt and retries (a hang is not exit code 1); run timeout (6 h) is the backstop |
| Step Functions state transitions throttled | Run slows | `ExecutionThrottled` alarm | Lower `MaxConcurrency`; request a quota increase; move to Distributed Map for very large runs |
| Scheduler cannot start the state machine (IAM drift, deleted state machine) | The night's run does not happen | `TargetErrorCount` alarm, `SchedulerDlq` alarm, prod `RunMissing` alarm after 24 h | Scheduler retries for an hour, then dead-letters; replay with `start-execution` after fixing |
| NAT gateway down (dev, single NAT) or AZ outage | Jobs cannot start in that AZ (`Task failed to start`), capacity shrinks | `JobsRetried`, then `OldestRunnable` alarm | Prod has one NAT per AZ; Batch places retried tasks in surviving AZs; a baked image in ECR with interface endpoints removes the NAT dependency |
| Regional outage | No run | Everything alarms (or nothing reports: `RunMissing` in prod) | Redeploy the four stacks in another Region and run manually; inputs need cross-Region replication to be there (pattern 12) |

Recovery objectives as shipped: **RPO = last object written to `incoming/`** (S3 is 11 nines
durable and versioned; a job never deletes an input before its output is durable); **RTO ≈ 20 min**
to fix, redeploy one layer and re-run after a failed night; **RTO ≈ 30 min** for a fresh Region.

## Scaling and performance

* **Parallelism has three knobs.** `MaxConcurrency` (Map, per run, ≤ 40 inline) bounds jobs in
  flight; `MaxvCpus` (per compute environment) bounds vCPUs running; the Fargate account quota
  (tasks per Region) bounds everything. Start with `MaxConcurrency` = jobs you want running,
  `MaxvCpus` = that × vCPU per job, and raise both together.
* **More than a few hundred inputs per run:** switch the Map to Distributed mode (snippet in
  *Variations*): it reads the listing itself, runs up to 10,000 children, tolerates a failure
  percentage and writes results to S3 instead of the 256 KB state.
* **Job size.** Fargate offers 0.25-16 vCPU and 0.5-120 GB in fixed pairs and bills the pair you ask
  for, not what you use. Print `/sys/fs/cgroup/memory.peak` at the end of your script and pick the
  smallest pair that fits; for large files add `EphemeralStorage` (up to 200 GB) instead of memory.
* **Scheduling latency.** Fargate takes 30-90 s from RUNNABLE to RUNNING (image pull included). For
  thousands of tiny items, batch them (one job per 100 files) or use array jobs.
* **Checkpointing long jobs.** Spot's 2-minute notice is enough to flush a checkpoint to S3; write
  `checkpoints/<key>/<part>` as you go and resume from the last part when `AWS_BATCH_JOB_ATTEMPT`
  is greater than 1. Keep individual Spot jobs under ~30 minutes; split larger work.
* **Image start-up.** The lab image installs the AWS CLI on every start (about 15 s and 40 MB of NAT
  traffic per job); bake your tools into an image in ECR.
* **Load test the run.** Copy 500 small files into `incoming/load-test/` in a `staging` stack, start
  an execution with `{"prefix": "incoming/load-test/"}` and watch queue depth, oldest RUNNABLE and
  run duration before you trust the nightly SLA.

## Security controls

| Layer | Control |
|---|---|
| Network | Private subnets, no public IPs (`AssignPublicIp: DISABLED`); security group with no ingress and HTTPS-only egress; S3 gateway endpoint; optional ECR/Logs interface endpoints; flow logs 30/365 days |
| Compute | Fargate (no hosts to patch, no SSH); fresh task per job; image tag/digest as a parameter; arm64 `LATEST` platform version |
| Identity | Execution role (logs + ECR pull only), job role (prefix-scoped S3 + KMS via S3 only), orchestrator role (one queue, one job definition, one bucket list, one topic), scheduler role (`StartExecution` on one state machine), publisher role (read-only Batch + namespace-scoped `PutMetricData`); all trust policies carry `aws:SourceAccount` (and `aws:SourceArn` where the service supports it) |
| Data | SSE-KMS with a rotated CMK on both buckets, bucket keys, versioning, TLS-only bucket policies, Block Public Access, BucketOwnerEnforced; lifecycle to archive tiers |
| Messaging | KMS-encrypted SNS topics and SQS DLQs; topic and queue policies restricted to the account's CloudWatch, EventBridge and Scheduler principals |
| Logs | KMS-encrypted log groups for jobs, execution history, job events and the publisher; execution data excluded from logs in prod |
| Audit | Job-events archive (every state change with exit code and reason), Step Functions history, CloudTrail (account level) |

Not included, deliberately: AWS Config rules and Security Hub (see
[security baseline](../20-security-baseline/)), Amazon Inspector scanning of the job image (enable
it on your ECR repository), and a bucket policy denying uploads without `aws:kms` headers (default
bucket encryption already applies the CMK; the deny is a foot-gun for `aws s3 cp` users).

## Cost model

Indicative monthly cost in `us-east-1`, on-demand and Spot list prices, excluding data transfer out
and free-tier credits. Use the [AWS Pricing Calculator](https://calculator.aws/) for your numbers.
Per-job math first, because it drives everything: Fargate arm64 costs about USD 0.0324 per vCPU-hour
and USD 0.0036 per GB-hour on demand; Fargate Spot is roughly 70% less.

| Job shape | Duration | On-demand per job | Spot per job | 500 jobs/night, 30 nights |
|---|---|---|---|---|
| 0.5 vCPU / 1 GB (lab default) | 3 min | ≈ 0.0010 | ≈ 0.0003 | ≈ 15 on-demand / ≈ 5 Spot |
| 1 vCPU / 2 GB (prod parameters) | 20 min | ≈ 0.0132 | ≈ 0.0040 | ≈ 200 on-demand / ≈ 60 Spot |
| 4 vCPU / 8 GB | 60 min | ≈ 0.158 | ≈ 0.047 | ≈ 2,370 on-demand / ≈ 710 Spot |

| Component | dev (as shipped) | prod (as shipped) | Notes |
|---|---|---|---|
| Fargate Spot / on-demand | ≈ 5 (200 lab jobs/night) | ≈ 60-80 (500 × 20 min, mostly Spot) | Spot share depends on capacity; the on-demand environment is the overflow |
| NAT gateways | 1 × ≈ 33 + data | 3 × ≈ 33 = 99 + data | Largest fixed cost. Data: 40 MB/job for the lab's `dnf install` ≈ 20 GB/night ≈ 27/month in prod: bake the image |
| Step Functions Standard | ≈ 1 (≈ 1,200 transitions/run) | ≈ 3 (≈ 3,000 transitions/run) | 0.025 per 1,000 state transitions; `.sync` waiting is free |
| EventBridge Scheduler + rules | < 1 | < 1 | 1.00 per million schedule invocations; rule matches free for AWS events |
| S3 (inputs, outputs, versions) | ≈ 1 | ≈ 10-30 | Glacier IR 0.004/GB, Deep Archive 0.00099/GB, Intelligent-Tiering monitoring 0.0025 per 1,000 objects |
| CloudWatch (12 alarms, composite, 5 custom metrics, dashboard, logs) | ≈ 8 | ≈ 15-25 | Custom metrics 0.30 each; logs 0.50/GB ingested |
| Lambda queue-metrics | < 0.1 | < 0.1 | 8,640 invocations/month, ~1 s, 256 MB |
| KMS, SNS, SQS, flow logs | ≈ 2 | ≈ 5 | |
| **Total** | **≈ USD 50** | **≈ USD 250** | |

Cost levers, from cheapest to hardest:

1. Bake the image (removes NAT data processing and 15 s per job); push it to ECR and enable
   `CreateInterfaceEndpoints` only if Logs/ECR traffic exceeds the endpoint's own cost (~USD 22/month
   for three endpoints per AZ).
2. Right-size the vCPU/memory pair from the job log; Fargate bills the pair, not the usage.
3. Keep jobs under 30 minutes and idempotent so Spot stays viable; if `JobsRetried` is chronically
   high, add an EC2 Spot compute environment with diversified instance types.
4. In dev, set `ScheduleState=DISABLED` and run on demand; destroy the network layer (NAT) when the
   pattern is not in use.
5. Replace per-AZ NAT with a centralised egress VPC when you have many VPCs (see
   [hub-and-spoke networking](../18-hub-and-spoke-networking/)).
6. Compute Savings Plans cover Fargate on-demand (not Spot): worth it only if the on-demand
   environment carries a steady share.

## Observability

**Metrics that matter**

| Layer | Metric | Healthy looks like | Alarm in layer 30 |
|---|---|---|---|
| Schedule | `AWS/Scheduler TargetErrorCount`, `InvocationsSentToDeadLetterCount` | 0 | ≥ 1 |
| Schedule | `AWS/SQS ApproximateNumberOfMessagesVisible` (scheduler DLQ) | 0 | > 0 |
| Run | `AWS/States ExecutionsFailed`, `ExecutionsTimedOut`, `ExecutionThrottled` | 0 | ≥ 1 |
| Run | `AWS/States ExecutionTime` (max, via metric math in seconds) | well under the SLA | > 4 h (parameter) |
| Run | `AWS/States ExecutionsStarted` (24 h sum) | ≥ 1 | < 1, missing = breaching (prod) |
| Queue | `<project>/<env> OldestRunnableJobAgeSeconds` | < 120 s | > 1,800 s for 10 min |
| Queue | `<project>/<env> JobsRunnable`, `JobsRunning`, `JobsPending` | RUNNABLE drains within minutes | dashboard only |
| Jobs | `<project>/<env> JobsRetried` | 0-2 | ≥ 5 (parameter) |
| Jobs | `<project>/<env> BatchJobsFailed` (metric filter) | 0 | ≥ 3 per hour (parameter) |
| Jobs | `<project>/<env> BatchJobsSucceeded` (metric filter) | = inputs per night | dashboard only |
| Plumbing | `AWS/Lambda Errors` (queue-metrics), events DLQ depth | 0 | ≥ 1 / > 0 |

**Composite alarm.** `<project>-<env>-BATCH-PIPELINE-UNHEALTHY` = run failed OR run timed out OR
run too long OR jobs stuck RUNNABLE OR scheduler errors OR scheduler DLQ. Page on this one.

**Logs.** `/<project>/<env>/batch/jobs` (one stream per attempt: `report-job/<task id>`),
`/<project>/<env>/batch/state-machine` (execution history; full data in dev, errors in prod),
`/<project>/<env>/batch/job-events` (every Batch state change as JSON),
`/<project>/<env>/batch/queue-metrics`, `/<project>/<env>/vpc/flow-logs`.

Useful Logs Insights queries on the job-events group:

```
# Which inputs failed last night and why
fields @timestamp, detail.jobName, detail.statusReason, detail.container.exitCode, detail.container.logStreamName
| filter detail.status = "FAILED" | sort @timestamp desc
# Scheduling latency (submission to RUNNING)
fields detail.jobId | filter detail.status = "RUNNING"
| stats avg((detail.startedAt - detail.createdAt) / 1000) as avgSeconds, max((detail.startedAt - detail.createdAt) / 1000) as maxSeconds
```

**Traces.** X-Ray is enabled on the state machine: each execution is a trace with one segment per
state, including the `.sync` wait, so a slow night shows as a wide `SubmitJob` bar per item.

**Dashboard.** `<project>-<env>-batch-processing`: scheduler invocations and errors, runs by
outcome, run duration in minutes, queue depth by state, oldest RUNNABLE age with the alarm line,
retried jobs, jobs succeeded/failed per hour, DLQ depths, and a live table of the last failed jobs.

## Deployment

Prerequisites:

* AWS CLI v2 with permissions to create the resources (admin in a sandbox account is simplest); the
  deploying principal needs `iam:CreateServiceLinkedRole` the first time Batch is used in the account
  (`AWSServiceRoleForBatch` is created automatically).
* A Region with at least three AZs for `prod` (two are enough for `dev`). Nothing else: the sample
  job uses a public image and installs its own tooling.

Stack order and what each layer creates:

| Layer | Stack suffix | Creates | Typical time |
|---|---|---|---|
| `00-network.yaml` | `-00-network` | VPC, 4-6 subnets, NAT, routes, S3 endpoint, optional interface endpoints, flow logs | 3-4 min |
| `10-batch.yaml` | `-10-batch` | KMS key, 2 SNS topics, 2 buckets, security group, 2 IAM roles, log group, 2 compute environments, job queue, job definition | 3 min |
| `20-orchestration.yaml` | `-20-orchestration` | State machine + role + log group, schedule group, schedule, scheduler role, scheduler DLQ | 2 min |
| `30-observability.yaml` | `-30-observability` | Job-events log group + resource policy, 2 EventBridge rules, events DLQ, metric filters, queue-metrics Lambda, 11 alarms (12 in prod), composite alarm, dashboard | 2 min |

Deploy dev with defaults (schedule paused by the dev parameter file, run it by hand):

```bash
export AWS_REGION=us-east-1
export PROJECT_NAME=batch-demo          # different per pattern: exports collide within one account/Region
scripts/deploy-pattern.sh patterns/09-batch-processing dev
# or: make deploy PATTERN=patterns/09-batch-processing ENV=dev
```

Deploy prod (edit `parameters/prod/*.json` first: e-mail addresses, time zone, vCPU ceilings), or a
single layer with a parameter override:

```bash
scripts/deploy-pattern.sh patterns/09-batch-processing prod
ONLY=10-batch scripts/deploy-pattern.sh patterns/09-batch-processing dev JobTimeoutSeconds=1800
```

Notes:

* Two patterns deployed with the same `PROJECT_NAME` in the same account and Region collide on
  export names (`<project>-<env>-VpcId`, `-KmsKeyArn`, ...): use a distinct `PROJECT_NAME` per pattern.
* The job definition is exported by **name** and the workflow submits by name, so a new revision (any
  change to layer 10's `JobDefinition`) is picked up by the next run without touching layer 20.
* Confirm the two e-mail subscriptions from your inbox, or nothing is delivered. `RunMissingAlarm`
  (prod only) is in ALARM until the first run of the day has started.

## Validation

Functional: drop a few inputs, run, and read the reports.

```bash
P=batch-demo; E=dev
IN=$(aws cloudformation describe-stacks --stack-name $P-$E-batch-processing-10-batch \
  --query "Stacks[0].Outputs[?OutputKey=='InputBucketName'].OutputValue" --output text)
OUT=$(aws cloudformation describe-stacks --stack-name $P-$E-batch-processing-10-batch \
  --query "Stacks[0].Outputs[?OutputKey=='OutputBucketName'].OutputValue" --output text)
SM=$(aws cloudformation describe-stacks --stack-name $P-$E-batch-processing-20-orchestration \
  --query "Stacks[0].Outputs[?OutputKey=='StateMachineArn'].OutputValue" --output text)

# Three small CSV inputs, then a run by hand (same as the schedule would)
for i in 1 2 3; do printf 'id,amount\n1,10.5\n2,20\n3,%s\n' "$i" > /tmp/sales-$i.csv; \
  aws s3 cp /tmp/sales-$i.csv s3://$IN/incoming/sales-$i.csv; done
EXEC=$(aws stepfunctions start-execution --state-machine-arn $SM --input '{}' --query executionArn --output text)
watch -n 10 "aws stepfunctions describe-execution --execution-arn $EXEC --query status --output text"

# Reports under reports/incoming/, inputs moved to processed/, one log stream per attempt
aws s3 cp s3://$OUT/reports/incoming/sales-1.json - | python3 -m json.tool
aws s3 ls s3://$IN/incoming/; aws s3 ls s3://$IN/processed/
aws logs tail /$P/$E/batch/jobs --since 30m
```

Expected: the execution ends `SUCCEEDED` in 3-5 minutes (most of it Fargate start-up and the CLI
install); each report has `lines: 4`, `attempt: 1`; the dashboard shows 3 succeeded jobs.

Failure injection (game day; do these in dev first):

```bash
# 1. Poison input: the job exits 1, Batch does NOT retry (EvaluateOnExit), the item is marked FAILED
#    and notified, the other item still succeeds, and the RUN ends FAILED (RunFailed) -> alarms.
printf 'id,amount\n1,1\n' > /tmp/ok.csv
aws s3 cp /tmp/ok.csv s3://$IN/incoming/ok.csv
aws s3 cp /tmp/ok.csv s3://$IN/incoming/poison-report.csv
EXEC=$(aws stepfunctions start-execution --state-machine-arn $SM --input '{}' --query executionArn --output text)
sleep 240; aws stepfunctions describe-execution --execution-arn $EXEC --query '[status,error]' --output text
aws s3 ls s3://$OUT/reports/incoming/            # ok.json exists, poison-report.json does not
aws s3 rm s3://$IN/incoming/poison-report.csv     # still in incoming/ (archived only on success): remove it

# 2. Slow jobs: every job sleeps 5 minutes -> SUCCEEDED after ~6 min, and the run-duration alarm
#    fires if layer 30 was deployed with RunDurationThresholdSeconds=120.
aws s3 cp /tmp/ok.csv s3://$IN/incoming/slow.csv
aws stepfunctions start-execution --state-machine-arn $SM --input '{"sleepSeconds": "300"}'

# 3. Capacity starvation: MaxvCpus=1 on both environments (2 concurrent 0.5 vCPU jobs), 30 inputs.
#    JobsRunnable climbs to ~28 and OldestRunnableJobAgeSeconds crosses the alarm line
#    (lower StuckRunnableSeconds to 300 on layer 30 to see it sooner). Restore MaxVcpusDev afterwards.
ONLY=10-batch scripts/deploy-pattern.sh patterns/09-batch-processing dev MaxVcpusDev=1
for i in $(seq 1 30); do aws s3 cp /tmp/ok.csv s3://$IN/incoming/many-$i.csv; done
aws stepfunctions start-execution --state-machine-arn $SM --input '{"sleepSeconds": "120"}'

# 4. Scheduler dead letters: deny StartExecution to the scheduler role and let the schedule fire
#    (ScheduleExpression=rate(2 minutes) and ScheduleState=ENABLED on layer 20 for the test).
#    TargetErrorCount alarms within 5 min; after an hour the event lands in the scheduler DLQ.
aws iam put-role-policy --role-name $P-$E-batch-scheduler --policy-name deny-start \
  --policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Deny","Action":"states:StartExecution","Resource":"*"}]}'
aws iam delete-role-policy --role-name $P-$E-batch-scheduler --policy-name deny-start   # afterwards
```

Expected observations: the composite alarm goes to ALARM in tests 1, 2, 3 and 4 and returns to OK
when the condition clears; the notification topic receives one message per failed item and one per
failed run; `BatchJobsFailed` increments only in test 1; the job-events log group keeps every
transition for forensics.

## Cleanup

```bash
P=batch-demo; E=dev
# Empty the buckets (dev buckets are deleted with the stack; prod buckets are retained)
aws s3 rm s3://$P-$E-batch-input-<account>-<region> --recursive
aws s3 rm s3://$P-$E-batch-output-<account>-<region> --recursive
scripts/destroy-pattern.sh patterns/09-batch-processing dev   # destroys 30, 20 (schedule), 10, 00 in order
```

In prod the KMS key (30-day pending deletion) and the two retained buckets stay behind by design;
review and delete them manually when you are sure. Job definitions are deregistered, not deleted;
inactive revisions disappear from the console after 180 days.

## Variations and related patterns

* **Distributed Map for large runs.** Replace `ListInputs` + the inline Map with one Distributed Map
  that reads S3 directly, runs up to 10,000 children and tolerates partial failure:

  ```json
  "ProcessInputs": { "Type": "Map",
    "ItemReader": { "Resource": "arn:aws:states:::s3:listObjectsV2", "Parameters": { "Bucket": "<input bucket>", "Prefix.$": "$.config.prefix" } },
    "ItemProcessor": { "ProcessorConfig": { "Mode": "DISTRIBUTED", "ExecutionType": "STANDARD" }, "StartAt": "SubmitJob", "States": { "...": "same as now" } },
    "ItemSelector": { "inputKey.$": "$$.Map.Item.Value.Key" }, "MaxConcurrency": 500, "ToleratedFailurePercentage": 5,
    "ResultWriter": { "Resource": "arn:aws:states:::s3:putObject", "Parameters": { "Bucket": "<output bucket>", "Prefix": "run-results/" } },
    "Next": "Summarize" }
  ```

  The orchestrator role additionally needs `states:StartExecution` on itself,
  `states:DescribeExecution`/`StopExecution` on its child executions and `s3:PutObject` on the results prefix.
* **Array jobs instead of one submission per input:** one job with `ArrayProperties.Size = N`; each
  child gets `AWS_BATCH_JOB_ARRAY_INDEX` and picks its input from a manifest. Fewer state
  transitions, coarser failure handling.
* **EC2 Spot compute environment** (`Type: SPOT`, `AllocationStrategy: SPOT_PRICE_CAPACITY_OPTIMIZED`,
  diversified instance families) for GPUs, > 120 GB memory or thin Fargate Spot pools; keep Fargate
  on-demand as the overflow.
* **Event-driven instead of scheduled:** an S3 `ObjectCreated` EventBridge rule can start the state
  machine per file ([event-driven architecture](../06-event-driven-architecture/)), or an SQS queue
  can buffer arrivals for a Lambda that submits jobs ([queue-based load leveling](../07-queue-based-load-leveling/)).
* **Spark/SQL transformations:** when the job is "join these tables and write Parquet", run Glue or
  EMR Serverless from the same workflow (`glue:startJobRun.sync`); see
  [data lake and analytics](../10-data-lake-analytics/).
* **Approval gates** (release the report only after sign-off): a `waitForTaskToken` state, shown in
  [saga orchestration and CQRS](../11-saga-orchestration-cqrs/).
* **Multi-Region resilience for the inputs:** S3 Cross-Region Replication plus a second deployment
  of these four stacks ([DR: backup and restore](../12-dr-backup-restore/)).
* Background: [compute decision guide](../../docs/decision-guides/compute.md) and the
  [cost optimization pillar](../../docs/well-architected/cost-optimization.md).

## Real-world examples

* **Banking / financial services:** end-of-day position and risk reports, one job per portfolio
  or desk, must be on desks by 07:00. Spot for the bulk, on-demand overflow so a thin Spot night
  still meets the SLA; the `RunMissing` alarm is the control auditors ask about; 7-year Deep Archive
  retention on inputs.
* **Insurance:** monthly policy renewal pricing, thousands of policies scored by a pricing engine
  packaged as a container; array jobs per product line; idempotent outputs so a re-run after a
  pricing-table fix is safe.
* **Retail / e-commerce:** nightly recomputation of recommendations and search indexes per country,
  supplier invoice reconciliation from partner files landing in `incoming/`.
* **Media:** transcoding a back catalogue (one job per asset, 4 vCPU, GPU variant on EC2 Spot),
  checkpointed by segment so Spot reclaims cost minutes, not hours.
* **Healthcare / life sciences:** genomics secondary analysis and clinical report generation, where
  the audit trail of every job (who, when, which image digest, exit code) matters as much as the
  output; KMS and private-subnet defaults satisfy most compliance checklists out of the box.
* **Telco:** call detail record rating and settlement files from roaming partners, processed per
  partner per day, with late-arriving files picked up by the next run.

## References

* [AWS Batch user guide: compute environments](https://docs.aws.amazon.com/batch/latest/userguide/compute_environments.html)
* [AWS Batch: Fargate compute environments](https://docs.aws.amazon.com/batch/latest/userguide/fargate.html)
* [AWS Batch: job queues and compute environment order](https://docs.aws.amazon.com/batch/latest/userguide/job_queues.html)
* [AWS Batch: automated job retries and evaluateOnExit](https://docs.aws.amazon.com/batch/latest/userguide/job_retries.html)
* [AWS Batch: EC2 Spot best practices](https://docs.aws.amazon.com/batch/latest/userguide/bestpractice6.html)
* [AWS Batch: job timeouts](https://docs.aws.amazon.com/batch/latest/userguide/job_timeouts.html)
* [AWS Batch: job state change events](https://docs.aws.amazon.com/batch/latest/userguide/batch_job_events.html)
* [Step Functions: Run a Job (.sync) integration pattern](https://docs.aws.amazon.com/step-functions/latest/dg/connect-to-resource.html)
* [Step Functions: AWS Batch integration](https://docs.aws.amazon.com/step-functions/latest/dg/connect-batch.html)
* [Step Functions: Map state (inline and distributed)](https://docs.aws.amazon.com/step-functions/latest/dg/amazon-states-language-map-state.html)
* [Step Functions: intrinsic functions](https://docs.aws.amazon.com/step-functions/latest/dg/intrinsic-functions.html)
* [Step Functions: error handling, Retry and Catch](https://docs.aws.amazon.com/step-functions/latest/dg/concepts-error-handling.html)
* [EventBridge Scheduler: schedule types, flexible time windows](https://docs.aws.amazon.com/scheduler/latest/UserGuide/schedule-types.html)
* [EventBridge: CloudWatch Logs as a target (resource policy)](https://docs.aws.amazon.com/eventbridge/latest/userguide/eb-use-resource-based.html#eb-cloudwatchlogs-permissions)
* [Amazon S3 storage classes and lifecycle transitions](https://docs.aws.amazon.com/AmazonS3/latest/userguide/lifecycle-transition-general-considerations.html)
* [AWS Fargate task sizes (vCPU and memory pairs)](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/task_definition_parameters.html#task_size)
* [AWS Fargate Spot and interruption handling](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/fargate-capacity-providers.html#fargate-capacity-providers-spot)
* [Amazon VPC gateway endpoints for S3](https://docs.aws.amazon.com/vpc/latest/privatelink/vpc-endpoints-s3.html)
