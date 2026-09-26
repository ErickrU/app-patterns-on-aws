# 10. Data lake and analytics

`Pillars: Security · Performance · Cost · Sustainability` · `Complexity: high` · `Cost tier: $$$ (dev ≈ USD 50/month, prod ≈ USD 2,000-2,500/month with a busy warehouse)`

The analytics platform behind "how many users did X yesterday?": events stream in through
Amazon Data Firehose and land as Parquet in a raw S3 zone, AWS Glue catalogs and transforms them
into a curated zone, and Amazon Athena and Amazon Redshift Serverless answer the questions (with
QuickSight on top). Storage and compute are separate, every zone is encrypted with one key, and the
only servers are the ones AWS runs for you between the moment a query starts and ends.

## TL;DR

* **Ingest:** producers `PutRecord` JSON events to a Firehose stream. Firehose buffers, extracts
  `year/month/day/hour` from each event's own timestamp (dynamic partitioning), converts JSON to
  Parquet using the Glue table schema and writes to `s3://raw/clickstream/year=.../hour=.../`.
  Bad records go to an error prefix instead of disappearing.
* **Catalog:** a Glue database with a hand-written raw table (you own the schema) and a crawler that
  only registers new partitions (`CRAWL_NEW_FOLDERS_ONLY`, `UpdateBehavior: LOG`).
* **Transform:** a Step Functions workflow (crawler → wait → `glue:startJobRun.sync`) runs a PySpark
  job daily: job bookmarks read only new partitions; the job casts, cleans, deduplicates and writes
  date-partitioned Parquet to `s3://curated/`, registering the curated table itself.
* **Query:** an Athena workgroup with enforced encrypted results and a per-query scan cutoff for
  exploration; a Redshift Serverless namespace/workgroup (8 RPU dev, 32 prod, Secrets Manager
  password, private VPC) for dashboards, joins and Spectrum over the same curated files.
* **Govern:** four zones, four buckets, one CMK, versioning and lifecycle everywhere; optional
  Object Lock and S3 Inventory on raw. Lake Formation and QuickSight are described, not templated.
* Five layers (`00-storage` to `40-observability`). `Environment=prod` enables source-record backup,
  Glacier after a year, hourly-ish crawling, STANDARD (not Flex) Glue runs, 32/128 RPU, enhanced
  VPC routing with a Glue endpoint, 365-day retention and the "did the transform run?" alarm.

## Problem and context

The product team wants dashboards, the data scientists want raw events, finance wants a monthly
number that reconciles, and everybody wants it from the same source of truth. Yesterday's answer
was a report query on the production database: it slowed down checkout on Black Friday, it could
not join web clickstream with orders because the clickstream never made it into a database, and
every new question became a ticket for the DBA.

The pattern at the centre of modern analytics is to separate three things that a database
bundles: **storage** (S3, cheap and unlimited), **metadata** (the Glue Data Catalog: which files
are which table, in which shape) and **compute** (engines that read the files: Athena, Redshift,
Spark, QuickSight). Because compute is separate, an analyst running a 2 TB scan does not slow the
website down and you pay for that scan, not for a 24/7 cluster. Two vocabularies you will meet:

* **OLTP vs OLAP.** Transactional systems (OLTP: RDS, DynamoDB) serve millions of tiny reads and
  writes by key; analytical systems (OLAP: Athena, Redshift) scan billions of rows and aggregate a
  handful of columns. Sending OLAP queries to an OLTP database is the sin this pattern removes.
* **Schema-on-write vs schema-on-read.** A warehouse validates the shape when you load (write); a
  lake stores whatever arrived and applies a schema when you query (read). This pattern does both:
  raw is schema-on-read (keep everything, even the odd `event_time`), curated is schema-on-write
  (typed, deduplicated, rejected rows counted).

## When to use it / when not to use it

Use it when:

* Several teams need to query the same events with different tools (SQL, Spark, BI, notebooks).
* Data arrives continuously or in files and volume grows without bound; you want storage costs
  that follow S3 prices, not database node prices.
* Questions are analytical (aggregations, trends, funnels, cohorts) over months of history.
* You need an audit-grade copy of what was received before any cleaning (raw zone, Object Lock).

Do not use it when:

* You need sub-second answers for a user-facing feature (per-user counters, "people also
  bought"): that is a serving store, see [caching strategies](../24-caching-strategies/) or a
  DynamoDB projection in [saga orchestration and CQRS](../11-saga-orchestration-cqrs/).
* The questions are real-time ("what is happening in the last 60 seconds"): see
  [real-time streaming](../08-real-time-streaming/); this pattern is minutes-to-hours fresh.
* A single team owns one relational dataset of a few GB: a read replica and a BI tool are cheaper
  than a lake nobody else uses.

How to choose the query engine (all three read the same Parquet):

| Engine | Pricing | Sweet spot | Pain points |
|---|---|---|---|
| **Athena** | USD 5 per TB scanned, nothing idle | Exploration, ad-hoc SQL, occasional reports, engineers querying the lake directly | Every query rescans; no indexes; concurrency quotas; dashboards refreshing hourly get expensive |
| **Redshift Serverless** (this pattern) | Per RPU-second while queries run (≈ USD 0.36-0.375/RPU-hour) + managed storage | Dashboards, many small queries, joins of dimensions with lake facts (Spectrum), semi-predictable daily load | Minimum 60 s per query billing, base capacity sizing, warm-up on first query |
| Redshift provisioned (RA3) | Per node-hour, reserved discounts | 24/7 warehouses with steady heavy load, strict SLAs, fine-grained WLM | Capacity planning, paying while idle, maintenance windows |
| Glue / EMR Spark | Per DPU/vCPU-hour | Transformations, ML feature prep, non-SQL logic | Not interactive |

## Architecture

```mermaid
flowchart LR
    P[Producers<br/>web/app SDKs, pattern 08 consumers] -->|PutRecordBatch JSON| FH
    subgraph Ingest["Ingest (layer 10)"]
        FH[Data Firehose<br/>Direct PUT, KMS<br/>jq partition keys<br/>JSON to Parquet]
    end
    subgraph Store["S3 zones (layer 00, one CMK)"]
        RAW[(raw<br/>clickstream/year=/month=/day=/hour=<br/>IT then Glacier, Object Lock opt.)]
        ERR[(raw/clickstream-errors/)]
        CUR[(curated<br/>clickstream/event_date=<br/>Parquet, deduplicated)]
        ANA[(analytics<br/>athena-results/, unload/, gold/)]
        AST[(assets<br/>scripts/, temp/, spark-logs/)]
    end
    FH --> RAW
    FH -.->|bad records| ERR
    subgraph Catalog["Glue Data Catalog (layer 10)"]
        DB[database<br/>clickstream_raw · clickstream_curated]
        CR[crawler<br/>new folders only]
    end
    FH -.->|schema| DB
    CR -->|add partitions| DB
    RAW -.-> CR
    subgraph Transform["Transform (layer 20)"]
        SCH[Scheduler 03:30] --> SFN[Step Functions<br/>crawler → wait → job.sync]
        SFN --> JOB[Glue 5.0 PySpark<br/>bookmarks, auto scaling<br/>Flex in dev]
    end
    SFN --> CR
    JOB -->|read new partitions| RAW
    JOB -->|write + update catalog| CUR
    AST -.->|script| JOB
    subgraph Query["Query (layer 30)"]
        ATH[Athena workgroup<br/>enforced results, SSE-KMS<br/>bytes-scanned cutoff]
        subgraph VPC["Query VPC (3 private subnets, S3 + Glue endpoints)"]
            RS[Redshift Serverless<br/>8/32 RPU, Spectrum]
        end
    end
    DB --> ATH & RS
    CUR --> ATH & RS
    ATH --> ANA
    RS -->|UNLOAD| ANA
    ATH & RS --> QS[QuickSight / notebooks<br/>described, not templated]
    OBS[CloudWatch alarms + dashboard<br/>EventBridge Glue failure rules<br/>SNS] -.-> FH & JOB & SFN & ATH & RS
```

## Components

| Service | Role in this pattern | Why this service | Alternatives |
|---|---|---|---|
| Amazon Data Firehose | Ingestion front door: buffers `PutRecord` calls, extracts partition keys with jq, converts JSON to Parquet with the catalog schema, writes to raw with SSE-KMS, sends failures to an error prefix, optional GZIP backup of the source JSON. | Zero consumers to run; conversion and partitioning are configuration; at-least-once delivery with 24 h retries. | Kinesis Data Streams + Lambda/Flink ([real-time streaming](../08-real-time-streaming/)), Kafka Connect S3 sink, batch file drops. |
| Amazon S3 | Four zones: raw (bronze), curated (silver), analytics (gold, results, unloads), assets. Versioned, encrypted, TLS-only, lifecycle per zone, optional Object Lock and Inventory. | Durable, cheap, decoupled from every engine; storage classes match how each zone is read. | HDFS on EMR (coupled to cluster), a warehouse's own storage (coupled to one engine). |
| AWS Glue Data Catalog | Database, raw table (owned schema, partition keys), curated table (registered by the job). Shared by Firehose, Glue, Athena, Redshift Spectrum, QuickSight. | The one place every engine agrees on "what is a table"; Hive-compatible. | Hive metastore on EMR, per-engine definitions (drift). |
| AWS Glue crawler | Registers new `hour=` folders as partitions; never changes the schema. | Cheapest way to keep partitions current for Glue ETL and Athena. | Athena partition projection (no crawler needed for Athena-only tables), `ALTER TABLE ADD PARTITION` from the producer. |
| AWS Glue ETL (Spark) | Incremental raw → curated: type casting, cleaning, deduplication, date partitioning, compaction, catalog update. G.1X workers, auto scaling, bookmarks, Flex in dev. | Serverless Spark billed per DPU-second; bookmarks make incremental processing a flag. | EMR Serverless, Athena CTAS/INSERT INTO for SQL-only transforms, dbt on Redshift. |
| AWS Step Functions + EventBridge Scheduler | Daily orchestration: start crawler, poll until READY, run the job with `.sync`, notify on failure. Scheduler with retries and a DLQ. | One visual run per day with history; the same workflow later runs CTAS or COPY steps. | Glue Workflows and triggers, Amazon MWAA (Airflow). |
| Amazon Athena | Workgroup with enforced result location and SSE-KMS, engine v3, per-query scan cutoff, CloudWatch metrics; five named queries (daily events, top pages, funnel, data quality, gold CTAS). | SQL over the lake with no infrastructure; pay per byte scanned, which Parquet and partitioning minimise. | Redshift Spectrum for the same files, Trino on EMR. |
| Amazon Redshift Serverless | Namespace (database, KMS, managed admin secret, audit logs) and workgroup (RPUs, private subnets, SSL required, query timeout). Default IAM role for Spectrum, COPY and UNLOAD. | Warehouse performance for dashboards without node management; scales RPUs per query; Spectrum joins warehouse dimensions with lake facts. | Redshift provisioned RA3 (steady 24/7 load), Athena only (small teams). |
| Amazon VPC | Small private VPC (3 AZs, required by Redshift Serverless), S3 gateway endpoint, Glue interface endpoint in prod, flow logs, no internet route. Client security group for whoever connects. | The warehouse is not reachable from the internet, and in prod its S3/Glue traffic never leaves the VPC. | Public workgroup with IP allowlists (not recommended). |
| AWS KMS | One CMK for every bucket, Firehose in-flight encryption, Glue security configuration, Athena results, Redshift namespace and secret, SNS, logs. | Single audit trail and revocation point for all lake data. | AWS-managed keys per service. |
| Amazon CloudWatch + EventBridge + SNS | 14 alarms (Firehose, Glue, workflow, scheduler, Athena, Redshift), 2 Glue failure rules, composite alarm, dashboard from ingest to query. | Glue and Firehose failures are otherwise silent until someone opens a stale dashboard. | Third-party observability. |
| AWS Lake Formation, Amazon QuickSight | Described in *Security controls* and *Variations*: column/row-level permissions, and BI on top of Athena/Redshift. | Both change account-wide state (permission model, account subscription) that a self-contained stack should not own. | - |

## Request and data flow

1. A producer (the web/app SDK, or the consumer of [real-time streaming](../08-real-time-streaming/))
   calls `PutRecordBatch` with JSON events such as
   `{"event_id":"…","event_time":"2025-06-01T12:34:56Z","user_id":"u-1","event_type":"page_view",…}`.
   Records are encrypted with the CMK while they wait in the Firehose buffer.
2. Firehose runs the jq expression `{year: .event_time[0:4], …}` on each record to obtain partition
   keys, groups records by key, and converts each group to Parquet (SNAPPY, writer v2) using the
   columns of `clickstream_raw`. Buffers flush at 64 MB or 60 s (dev) / 300 s (prod).
3. Objects land at `s3://raw/clickstream/year=2025/month=06/day=01/hour=12/…parquet`, encrypted with
   the CMK. Records that are not JSON, do not match the schema, or lack `event_time` land under
   `clickstream-errors/<failure type>/…` and increment `FailedConversion.Records` (alarmed). With
   `BackupSourceRecords=true` the untouched JSON is also kept under `clickstream-source/`.
4. At 03:30 (plus a 0-15 minute flexible window) EventBridge Scheduler starts the transform
   workflow. `StartCrawler` registers the new `hour=` folders as partitions of `clickstream_raw`; the
   workflow polls `GetCrawler` every 60 s until `READY` and checks `LastCrawl.Status`.
5. `RunEtlJob` starts the Glue job with `.sync`. The job reads `clickstream_raw` from the catalog with
   a bookmark, so only partitions added since the last successful run are read.
6. The script casts `event_time` to a timestamp, normalises `event_type`/`country`/`device`, drops
   rows without `event_id`, `user_id` or a parseable timestamp (counted in the log), removes
   duplicate `event_id`s (keeping the earliest), and derives `event_date`.
7. It repartitions by `event_date` and writes Parquet to `s3://curated/clickstream/event_date=…/`
   through a Glue sink with `enableUpdateCatalog=True`: the first run creates `clickstream_curated`,
   later runs add partitions. `job.commit()` advances the bookmark only after a successful write.
8. Analysts open the Athena workgroup and run the named queries; results are written encrypted to
   `s3://analytics/athena-results/` and expire after 14/90 days. The scan cutoff cancels a runaway
   `SELECT *`.
9. Dashboards query Redshift Serverless (Query Editor v2, JDBC from inside the VPC, or the Data
   API). `CREATE EXTERNAL SCHEMA lake FROM DATA CATALOG …` exposes the same curated table through
   Spectrum; hot aggregates are `COPY`-ed into native tables, results `UNLOAD`-ed to `analytics/unload/`.
10. CloudWatch alarms watch each hop (delivery success, freshness, conversion failures, workflow
    failures, scan budget, RPUs); Glue job and crawler failures reach the alarm topic through
    EventBridge rules with a readable message.

## Well-Architected review

### Operational Excellence

* **OPS 4/OPS 8 (observability):** every hop has a health metric and an alarm; the dashboard is
  ordered like the data (ingest → transform → query); the transform is a Step Functions execution
  you can read, and the job's own summary lines (`[etl] rejected N`, `removed N duplicates`) are in
  a log group you own.
* **OPS 5/OPS 6 (change and deployment risk):** the ETL script is a versioned object in the assets
  bucket; a bad script fails loudly (SNS + alarm) and bookmarks make the re-run incremental. Schema
  changes go through the raw table definition in CloudFormation, not through a crawler's guess.
* **OPS 10 (events):** the "dashboards are stale" playbook starts from the composite alarm and the
  freshness widget (see [docs/playbooks](../../docs/playbooks/)).

### Security

* **SEC 2/SEC 3 (identities and permissions):** five service roles, each scoped to its zone and
  prefix (Firehose: write raw + read one table's schema; crawler: read `raw/clickstream/`; job: read
  raw, write curated, own database only; Redshift: read curated/raw, write `analytics/unload/`;
  workflow: one crawler, one job, one topic). No `glue:*`. Redshift admin credentials are generated
  and rotated by Secrets Manager.
* **SEC 4 (detection):** Redshift user/connection/activity logs exported, VPC flow logs, Firehose
  error logging, Step Functions history, CloudTrail (account).
* **SEC 5 (network):** the warehouse lives in a VPC with no internet route; 5439 is open only to the
  client security group; in prod enhanced VPC routing sends S3 and Glue traffic through endpoints.
* **SEC 7 (classification):** zones are the classification boundary: raw may contain anything
  producers sent (treat as sensitive), curated is what analysts may see, gold is aggregated. Tag
  tables and columns in the catalog and enforce with Lake Formation (below).
* **SEC 8/SEC 9 (data at rest and in transit):** one rotated CMK for buckets, Firehose buffer, Glue
  outputs/bookmarks/logs, Athena results, Redshift storage and secret; TLS-only bucket policies;
  `require_ssl` on the workgroup.

### Reliability

* **REL 4/REL 5 (distributed interactions):** Firehose retries S3 for 24 h and never drops a record
  silently (error prefix); the job is idempotent through bookmarks (uncommitted runs re-read the
  same partitions); the workflow retries API errors with backoff and tolerates an already-running
  crawler; the Scheduler retries and dead-letters.
* **REL 6/REL 7 (monitoring and demand):** freshness (`DeliveryToS3.DataFreshness`) is the lake's
  latency and is alarmed, "the transform did not run" is a dedicated prod alarm; Firehose scales
  with the quota, Glue auto scaling adds executors, Redshift adds RPUs up to `MaxCapacity`.
* **REL 9 (backups):** versioned buckets, optional raw JSON backup, Object Lock option, Redshift
  final snapshot in prod; the curated zone can always be rebuilt from raw by resetting the bookmark.
* **REL 10/REL 13 (isolation and DR):** three-AZ subnets; S3 durability across AZs; for Regional DR
  replicate raw with S3 CRR and redeploy the stacks ([DR: backup and restore](../12-dr-backup-restore/)).
  RPO = Firehose buffer (≤ 5 min); RTO ≈ 1 h to redeploy and re-run.

### Performance Efficiency

* **PERF 1/PERF 3 (selection and data):** columnar Parquet with SNAPPY, partitioning by the column
  queries filter on, compaction to hundreds-of-MB files, and a curated zone typed for the engine:
  the four levers that make Athena scans 10-100x smaller than JSON.
* **PERF 2/PERF 4 (compute and networking):** G.1X workers with auto scaling, Flex for non-urgent
  dev runs; base/max RPUs per environment; S3 gateway and Glue endpoints in the query VPC; Firehose
  writes large objects (64 MB buffers) rather than many small ones.
* **PERF 5 (process):** the data-quality named query compares raw vs curated row counts per day;
  the dashboard shows GB scanned per hour and job elapsed time so regressions are visible.

### Cost Optimization

* **COST 5 (service selection):** Athena for exploration (pay per scan), Redshift Serverless for
  dashboards (pay per RPU-second), Glue Flex for dev, Firehose instead of a consumer fleet.
* **COST 6 (size):** `BaseCapacity` 8 RPU in dev; `MaxCapacity` caps a runaway query; Athena
  `BytesScannedCutoffPerQuery` caps a runaway scan; crawler restricted to new folders.
* **COST 7/COST 9 (pricing models and demand):** no idle compute anywhere except the RPU minimum
  charge; storage tiers per zone; results and temp expire.
* **COST 3 (monitoring):** the daily Athena scan budget alarm and the Redshift capacity alarm are
  cost alarms disguised as health alarms; all resources are tagged for Cost Explorer.

### Sustainability

* **SUS 2 (align to demand):** serverless engines run only while queries or jobs run.
* **SUS 4 (data management):** Parquet (5-10x smaller than JSON), Intelligent-Tiering and Glacier
  for raw, expiry for derived data, deduplication in curated.
* **SUS 5 (hardware):** Glue G.1X/G.2X workers and Redshift Serverless run on AWS-managed,
  right-sized capacity; Flex uses spare capacity.

## Failure modes and resilience

| Failure | Blast radius | Detection | Mitigation (built in) |
|---|---|---|---|
| Producer sends malformed JSON or a field with the wrong type | Those records only | `FailedConversion.Records` alarm; objects in `clickstream-errors/format-conversion-failed/` | Records are kept, not dropped; fix the producer and replay from the error prefix (or from the source backup) |
| Events without `event_time` | Those records | `clickstream-errors/processing-failed/`; `PartitionCountExceeded` if garbage timestamps explode partitions | Same as above; the alarm names the cause |
| Firehose cannot write to raw (policy/KMS change) | All ingestion, retried 24 h | `DeliveryToS3.Success` < 1, freshness alarm | Fix permissions within 24 h and nothing is lost; freshness alarm fires long before |
| Producers exceed the stream quota | Rejected PutRecord calls | `ThrottledRecords` alarm | Producers batch and retry with backoff; request a quota increase or shard by stream |
| Crawler fails or is still running at 03:30 | Transform delayed | Crawler failed rule → SNS; workflow retries `CrawlerRunningException` for 15 min | Workflow waits; on failure it notifies and fails (curated stale, raw intact) |
| ETL job fails (bug, OOM, corrupt file) | Curated not updated that day | Glue job failed rule → SNS; `ExecutionsFailed` alarm; failed-tasks alarm | Bookmark not advanced: fix and re-run, the same partitions are reprocessed; MaxRetries=1 in prod |
| ETL job produces wrong data | Curated partitions for that run | Data-quality named query (raw vs curated counts) | Delete the affected `event_date=` partitions, reset the bookmark (`aws glue reset-job-bookmark`), re-run |
| Schema evolution (new field) | New field missing from Parquet | Field silently ignored by Firehose conversion (not in the table) | Add the column to `clickstream_raw` in layer 10 (new columns append at the end); Parquet is schema-evolution friendly; source backup lets you re-convert history |
| Runaway Athena query | Cost | `BytesScannedCutoffPerQuery` cancels it; daily scan budget alarm | Partition filters, gold tables for dashboards |
| Redshift query pinned at MaxCapacity | Cost, slower neighbours | `ComputeCapacity` alarm; `max_query_execution_time` kills it after 1 h | Lower `MaxCapacity`, add a usage limit (CLI), move the dashboard to a gold table |
| Someone deletes raw objects | Data loss | S3 versioning (soft delete), Object Lock if enabled | Restore versions; Object Lock GOVERNANCE/COMPLIANCE prevents deletion for the retention period |
| Regional outage | Whole platform | Everything alarms | Raw with CRR + redeploy in another Region (pattern 12) |

Recovery objectives as shipped: **RPO ≈ 1-5 minutes** for ingested events (Firehose buffer, then S3
durability); **RTO ≈ 30 min** to re-run a failed transform; **RTO ≈ 1-2 h** for a fresh Region.

## Scaling and performance

* **Ingestion.** A Firehose stream accepts 1,000 records/s, 1,000 requests/s and 1 MB/s (5 MB/s in
  the largest Regions) by default and scales to much more on request. Batch with `PutRecordBatch`
  (500 records or 4 MB per call). For millions of concurrent users, front Firehose with Kinesis Data
  Streams or use several streams by region/app (see the clickstream scenario in *Real-world examples*).
* **File size, count and partitioning.** Query engines pay per file open. Firehose's 64 MB buffer
  produces good files at moderate volume; at low volume you get many small hourly files, which is
  why the curated zone repartitions by day (target 128-512 MB files; tune with `repartition(n, col)`
  or `maxRecordsPerFile`). Partition by what queries filter on (date), never by high-cardinality
  columns (user id) that explode into millions of prefixes; Firehose's 500 active partitions per
  buffer window is a feature.
* **Athena.** Scans are parallel and scale with data; cost scales with bytes. Reduce bytes with
  Parquet, partition pruning, `SELECT` only needed columns, and gold tables (CTAS) for dashboards.
  Use `EXPLAIN` and `Data scanned` in the query history to find the offenders.
* **Redshift Serverless.** `BaseCapacity` is the floor every query starts at (8 RPU ≈ a small
  cluster); the workgroup scales to `MaxCapacity` for heavy queries and back. Raise base capacity if
  p90 query latency matters; lower `MaxCapacity` if a single analyst can spend the month's budget.
  For Spectrum, keep dimensions in native tables and facts in the lake.
* **Glue.** Auto scaling adds executors up to `NumberOfWorkers`; G.2X or R.* workers when executors
  OOM on wide joins; `--enable-spark-ui` event logs in `assets/spark-logs/` show the stages.
* **Load test.** Point a generator at the dev stream (see *Validation*) at 10x expected volume for
  an hour: watch `IncomingBytes`, `ThrottledRecords` and freshness, then run the transform and time
  it. Parquet sizes and job duration tell you the prod worker count.

## Security controls

| Layer | Control |
|---|---|
| Storage | Four private buckets: Block Public Access, BucketOwnerEnforced, versioning, SSE-KMS with bucket keys, TLS-only policies, lifecycle per zone; optional Object Lock (GOVERNANCE, default retention) and Inventory on raw |
| Ingestion | Firehose server-side encryption with the CMK, KMS-encrypted output, error prefix (nothing dropped), role with `sts:ExternalId` = account id |
| Catalog | Owned schema in CloudFormation; crawler cannot alter it (`UpdateBehavior: LOG`); Glue security configuration (SSE-KMS S3, encrypted logs, CSE-KMS bookmarks) |
| Transform | Job role scoped to raw read / curated write / own database; no `glue:*`; script versioned in the assets bucket; Spark logs encrypted |
| Query | Athena workgroup enforces result location, SSE-KMS and scan cutoff (clients cannot override); Redshift in private subnets, `require_ssl`, managed admin secret in Secrets Manager under the CMK, user/connection/activity logs, 1 h query timeout |
| Network | Query VPC with no internet gateway, S3 gateway endpoint, Glue interface endpoint (prod), enhanced VPC routing (prod), client security group, flow logs |
| Governance (described) | **Lake Formation** replaces bucket/IAM policies with table, column and row-level grants (`GRANT SELECT (event_id, event_type) ON TABLE …`), tag-based access control (LF-Tags such as `pii=true`), and cross-account sharing. It is not templated because enabling it flips the permission model for every database in the account (IAM-only access stops working until grants exist), which a self-contained pattern must not do to your account; the README of [security baseline](../20-security-baseline/) covers the account-level rollout. |
| PII | Keep raw locked down (few principals); hash or tokenise identifiers in the job before curated; tag PII columns in the catalog; Athena and Redshift support masking through views and dynamic data masking respectively |

## Cost model

Indicative monthly cost in `us-east-1`, on-demand pricing, excluding data transfer out and free-tier
credits. Use the [AWS Pricing Calculator](https://calculator.aws/) for your numbers. The prod column
assumes the clickstream scenario: 1M users, ~50 events/user/day, ~0.5 KB per event ≈ 25 GB JSON/day.

| Component | dev (as shipped) | prod (scenario) | Notes |
|---|---|---|---|
| Firehose (ingest + conversion + dynamic partitioning) | ≈ 2 (1 GB/day) | ≈ 55 (750 GB/month) | 0.029/GB ingested, 0.018/GB converted, 0.02/GB partitioned, per-object fee |
| S3 (raw + curated, Parquet ≈ 5x smaller than JSON) | ≈ 1 | ≈ 40-80 growing (≈ 150 GB/month new, Intelligent-Tiering) | Glacier after a year for raw in prod; results expire |
| Glue crawler | ≈ 1 (on demand from the workflow) | ≈ 20 (every 6 h, 10-min minimum, 2 DPU) | Hourly crawling would be ≈ 100; partition projection removes the need for Athena |
| Glue ETL job | ≈ 3 (2 workers, Flex 0.29/DPU-h, ~10 min/day) | ≈ 65 (10 G.1X, 0.44/DPU-h, ~30 min/day) | Auto scaling usually uses fewer than the maximum |
| Step Functions + Scheduler | < 1 | < 1 | ~20 transitions per run |
| Athena | ≈ 2 (10 GB/day) | ≈ 150 (1 TB/day scanned) | 5.00/TB; gold tables cut this dramatically |
| Redshift Serverless compute | ≈ 25 (8 RPU, ~20 min of queries/day) | ≈ 1,500-2,000 (32 RPU base, ~5-6 h of query time/day) | ≈ 0.36-0.375/RPU-hour, 60 s minimum per query, nothing while idle |
| Redshift managed storage | < 1 | ≈ 25 (1 TB) | 0.024/GB-month |
| VPC endpoints, flow logs | ≈ 1 | ≈ 25 (Glue endpoint in 3 AZs) | S3 gateway endpoint is free |
| CloudWatch (14 alarms, composite, dashboard, logs) | ≈ 8 | ≈ 20-30 | |
| KMS, SNS, SQS | ≈ 2 | ≈ 5 | Bucket keys keep KMS request costs low |
| QuickSight (not templated) | - | ≈ 24/author + 3/reader-session (capped 5) | Enterprise edition; SPICE capacity extra |
| **Total** | **≈ USD 50** | **≈ USD 2,000-2,500** | The warehouse dominates; Athena-only prod would be ≈ USD 400 |

Cost levers, from cheapest to hardest:

1. Add a partition filter to every query (the data-quality query shows which days exist); this is
   the difference between scanning 1 day and 365.
2. Materialise gold tables with CTAS/`INSERT INTO` for dashboards; QuickSight SPICE caches them.
3. Lower Redshift `BaseCapacity` for bursty use, or pause dashboards outside office hours; add a
   usage limit (`aws redshift-serverless create-usage-limit --usage-type serverless-compute
   --amount <RPU-hours> --period monthly --breach-action deactivate`; no CloudFormation support yet).
4. Replace the crawler with partition projection for Athena-only raw access, or run it only from
   the workflow.
5. Bigger Firehose buffers and daily compaction (fewer, larger files) reduce both S3 requests and
   scan overhead.
6. Compaction into Apache Iceberg tables (Glue and Athena support them) adds ACID updates and
   automatic small-file management at the cost of another concept to learn.

## Observability

**Metrics that matter, by hop**

| Hop | Metric | Healthy looks like | Alarm in layer 40 |
|---|---|---|---|
| Ingest | `AWS/Firehose DeliveryToS3.Success` | 1.0 | < 1 for 3 of 5 periods |
| Ingest | `DeliveryToS3.DataFreshness` | < buffer interval + 60 s | > 1,800 s |
| Ingest | `ThrottledRecords`, `FailedConversion.Records`, `PartitionCountExceeded` | 0 | > 0 |
| Ingest | `IncomingRecords`, `IncomingBytes`, `DeliveryToS3.Records` | steady | dashboard |
| Transform | `AWS/States ExecutionsFailed`, `ExecutionsTimedOut` | 0 | ≥ 1 |
| Transform | `AWS/States ExecutionsStarted` (24 h) | ≥ 1 | < 1 (prod) |
| Transform | `Glue glue.driver.aggregate.numFailedTasks` | 0 | > 0 |
| Transform | `Glue glue.driver.aggregate.elapsedTime`, `…numberAllExecutors` | stable per day | dashboard |
| Transform | Glue job/crawler state change events | SUCCEEDED | FAILED/TIMEOUT/ERROR → SNS |
| Query | `AWS/Athena ProcessedBytes` (SUCCEEDED, DML) | within budget | > budget GB/day |
| Query | `AWS/Athena TotalExecutionTime` SampleCount (FAILED) | ~0 | > 10/hour |
| Query | `AWS/Redshift-Serverless ComputeCapacity` | near base | ≥ 75% of max for 30 min |
| Query | `AWS/Redshift-Serverless DataStorage`, `DatabaseConnections` | growing slowly | > threshold GB |
| Plumbing | Scheduler DLQ depth | 0 | > 0 |

**Composite alarm.** `<project>-<env>-LAKE-PIPELINE-UNHEALTHY` = Firehose delivery failures OR
stale data OR conversion failures OR transform failed OR transform timed out OR scheduler DLQ.

**Logs.** `/<project>/<env>/lake/firehose` (delivery errors per stream), `/<project>/<env>/lake/etl`
(the job's `[etl]` lines), `/aws-glue/jobs/output|error` (Spark driver), `/aws-glue/crawlers`,
`/<project>/<env>/lake/transform-workflow`, Redshift `useractivitylog`/`connectionlog`/`userlog`
exports, `/<project>/<env>/vpc/query-flow-logs`.

```
# ETL run summary lines (rejected, duplicates, written)
fields @timestamp, @message | filter @message like /\[etl\]/ | sort @timestamp desc | limit 20

# Firehose delivery errors
fields @timestamp, errorCode, errorMessage | filter ispresent(errorCode) | sort @timestamp desc
```

**Traces.** X-Ray on the workflow (one segment per state, including the job's `.sync` wait). Spark
stages are in the Spark UI (event logs in `assets/spark-logs/`).

**Dashboard.** `<project>-<env>-data-lake`: Firehose records/bytes/freshness/success, workflow
outcomes, Glue elapsed time and executors, completed vs failed tasks, Athena GB scanned and query
counts with p90 runtime, Redshift RPUs/connections/storage, scheduler DLQ and the last ETL log lines.

## Deployment

Prerequisites:

* AWS CLI v2 with permissions to create the resources (admin in a sandbox account is simplest).
* A Region with at least three AZs (Redshift Serverless needs three subnets in three AZs).
* Redshift Serverless creates its service-linked role on first use; the deploying principal needs
  `iam:CreateServiceLinkedRole` once.

Stack order and what each layer creates:

| Layer | Stack suffix | Creates | Typical time |
|---|---|---|---|
| `00-storage.yaml` | `-00-storage` | KMS key, SNS topic, 4 buckets + policies | 2 min |
| `10-ingest-catalog.yaml` | `-10-ingest-catalog` | Glue database, raw table, security configuration, Firehose stream + role + logs, crawler + role | 3 min |
| `20-transform.yaml` | `-20-transform` | Glue job + role + log groups, workflow + role, schedule group, schedule, scheduler role, DLQ | 2 min |
| `30-query.yaml` | `-30-query` | Query VPC (3 subnets, endpoints, SGs, flow logs), Redshift role, namespace, workgroup, Athena workgroup, 5 named queries | 8-12 min |
| `40-observability.yaml` | `-40-observability` | 13 alarms (14 in prod), 2 EventBridge rules, composite alarm, dashboard | 2 min |

Deploy dev (transform schedule paused by the dev parameter file; crawler on demand only):

```bash
export AWS_REGION=us-east-1
export PROJECT_NAME=lake-demo            # distinct per pattern: exports collide within one account/Region
scripts/deploy-pattern.sh patterns/10-data-lake-analytics dev

# Upload the ETL script (once, and after every change). The job references this key.
ASSETS=$(aws cloudformation describe-stacks --stack-name $PROJECT_NAME-dev-data-lake-analytics-00-storage \
  --query "Stacks[0].Outputs[?OutputKey=='AssetsBucketName'].OutputValue" --output text)
aws s3 cp patterns/10-data-lake-analytics/scripts/clickstream_etl.py s3://$ASSETS/scripts/clickstream_etl.py
```

Deploy prod (edit `parameters/prod/*.json`: alarm e-mail, database name, capacities), or one layer:

```bash
scripts/deploy-pattern.sh patterns/10-data-lake-analytics prod
ONLY=30-query scripts/deploy-pattern.sh patterns/10-data-lake-analytics dev BaseCapacityDev=4
```

Notes:

* `GlueDatabaseName` is account-wide: deploy dev and prod in one account with different names (the
  prod parameter file uses `app_patterns_lake_prod`). Two patterns with the same `PROJECT_NAME`
  collide on export names; use a distinct `PROJECT_NAME`.
* Redshift Serverless is the slow resource (5-10 min). Its admin secret ARN is not exposed by
  CloudFormation; the `RedshiftAdminSecretLookup` output prints the CLI command that returns it.
* Object Lock (`EnableObjectLock=true`) can only be set when the raw bucket is created and blocks
  bucket deletion until every retention has expired. Confirm the alarm e-mail subscription.

## Validation

Functional: ingest a few events, run the transform, query with Athena and Redshift.

```bash
P=lake-demo; E=dev
STREAM=$P-$E-clickstream
RAW=$(aws cloudformation describe-stacks --stack-name $P-$E-data-lake-analytics-00-storage \
  --query "Stacks[0].Outputs[?OutputKey=='RawBucketName'].OutputValue" --output text)
SM=$(aws cloudformation describe-stacks --stack-name $P-$E-data-lake-analytics-20-transform \
  --query "Stacks[0].Outputs[?OutputKey=='TransformStateMachineArn'].OutputValue" --output text)

# 1. Send 100 events for the current hour (event 1 twice, on purpose), then wait for the 60 s buffer
H=$(date -u +%Y-%m-%dT%H)
for i in $(seq 1 100) 1; do
  TYPE=$( [ $((i % 10)) -eq 0 ] && echo purchase || ( [ $((i % 3)) -eq 0 ] && echo add_to_cart || echo page_view ) )
  aws firehose put-record --delivery-stream-name $STREAM --cli-binary-format raw-in-base64-out --record \
   "Data={\"event_id\":\"e-$i\",\"event_time\":\"$H:$(printf %02d $((i % 60))):00Z\",\"user_id\":\"u-$((i % 25))\",\"session_id\":\"s-$i\",\"event_type\":\"$TYPE\",\"page\":\"/product/$((i % 7))\",\"referrer\":\"https://example.com\",\"user_agent\":\"curl\",\"country\":\"es\",\"device\":\"mobile\",\"value\":$([ $TYPE = purchase ] && echo 19.99 || echo 0)}" >/dev/null
done
sleep 90; aws s3 ls --recursive s3://$RAW/clickstream/ | tail          # Parquet under year=/month=/day=/hour=

# 2. Run the transform by hand (crawler ~2 min + Flex job ~5-10 min) and read the job's summary
EXEC=$(aws stepfunctions start-execution --state-machine-arn $SM --input '{}' --query executionArn --output text)
watch -n 15 "aws stepfunctions describe-execution --execution-arn $EXEC --query status --output text"
aws logs tail /$P/$E/lake/etl --since 30m | grep '\[etl\]'     # read 101, rejected 0, removed 1 duplicate, wrote 100

# 3. Query with Athena (named queries are under Saved queries in the console; from the CLI:)
QID=$(aws athena start-query-execution --work-group $P-$E --query-string \
  "SELECT event_date, event_type, count(*) n FROM app_patterns_lake.clickstream_curated GROUP BY 1,2 ORDER BY 1,2" \
  --query QueryExecutionId --output text)
sleep 5; aws athena get-query-results --query-execution-id $QID --query 'ResultSet.Rows[].Data[].VarCharValue' --output text
aws athena get-query-execution --query-execution-id $QID --query 'QueryExecution.Statistics.DataScannedInBytes'   # a few KB

# 4. Query with Redshift Serverless through the Data API (no network path needed)
SECRET=$(aws redshift-serverless get-namespace --namespace-name $P-$E --query namespace.adminPasswordSecretArn --output text)
SID=$(aws redshift-data execute-statement --workgroup-name $P-$E --database analytics --secret-arn $SECRET --sql \
  "CREATE EXTERNAL SCHEMA IF NOT EXISTS lake FROM DATA CATALOG DATABASE 'app_patterns_lake' IAM_ROLE default; \
   SELECT event_type, count(*) FROM lake.clickstream_curated GROUP BY 1;" --query Id --output text)
sleep 15; aws redshift-data get-statement-result --id "$SID:2" --query 'Records' --output table
```

Failure injection (game day; do these in dev first):

```bash
# 1. Poison records: not JSON, and JSON without event_time. Both land in clickstream-errors/ within
#    ~2 min and trip <P>-<E>-firehose-conversion-failed (the composite alarm follows). Nothing is lost.
aws firehose put-record --delivery-stream-name $STREAM --cli-binary-format raw-in-base64-out --record 'Data=this is not json'
aws firehose put-record --delivery-stream-name $STREAM --cli-binary-format raw-in-base64-out --record 'Data={"event_id":"no-time","user_id":"u-1"}'
sleep 150; aws s3 ls --recursive s3://$RAW/clickstream-errors/

# 2. Break the ETL: upload a script with a syntax error and run the workflow. The execution ends
#    FAILED (TransformFailed), the Glue job failed rule e-mails the error, lake-transform-failed and the
#    composite alarm go to ALARM, and the bookmark does not move. Then repair the script.
echo 'this is not python' | aws s3 cp - s3://$ASSETS/scripts/clickstream_etl.py
aws stepfunctions start-execution --state-machine-arn $SM --input '{}'
aws s3 cp patterns/10-data-lake-analytics/scripts/clickstream_etl.py s3://$ASSETS/scripts/clickstream_etl.py

# 3. Runaway query: with the cutoff at its 10 MB minimum, the workgroup CANCELS a full scan of raw.
ONLY=30-query scripts/deploy-pattern.sh patterns/10-data-lake-analytics dev AthenaBytesScannedCutoffDev=10000000
aws athena start-query-execution --work-group $P-$E --query-string "SELECT * FROM app_patterns_lake.clickstream_raw"

# 4. Reprocess history: reset the bookmark and re-run; the job rewrites the same partitions (idempotent).
aws glue reset-job-bookmark --job-name $P-$E-clickstream-etl
aws stepfunctions start-execution --state-machine-arn $SM --input '{}'
```

## Cleanup

```bash
P=lake-demo; E=dev
aws glue delete-table --database-name app_patterns_lake --name clickstream_curated   # created by the job, not by CloudFormation
for Z in raw curated analytics assets; do aws s3 rm s3://$P-$E-$Z-<account>-<region> --recursive; done
scripts/destroy-pattern.sh patterns/10-data-lake-analytics dev
```

In prod the KMS key (30-day pending deletion), the four retained buckets and the Redshift final
snapshot stay behind by design. A raw bucket with Object Lock cannot be deleted until every
retention period has expired.

## Variations and related patterns

* **Streaming source instead of Direct PUT:** point Firehose at a Kinesis Data Stream
  (`KinesisStreamSourceConfiguration`) so the real-time consumers of
  [real-time streaming](../08-real-time-streaming/) and the lake share one stream.
* **Athena-only lake:** drop layer 30's Redshift resources (keep the workgroup); prod cost falls to a
  few hundred dollars. Add partition projection to `clickstream_raw` and delete the crawler.
* **Apache Iceberg tables:** create the curated table as Iceberg (Glue `--datalake-formats iceberg`,
  Athena `CREATE TABLE … TBLPROPERTIES ('table_type'='ICEBERG')`) for upserts, time travel and
  automatic compaction (Glue table optimizers); Redshift Spectrum reads Iceberg too.
* **Lake Formation governance:** register the raw and curated locations, switch the database to
  Lake Formation permissions, define LF-Tags (`zone`, `pii`) and grant analysts column-level SELECT
  on curated only; QuickSight and Athena honour the grants automatically.
* **QuickSight:** Enterprise edition, a VPC connection using the exported client security group for
  Redshift, an Athena data source for the workgroup, SPICE datasets on gold tables refreshed daily
  after the transform (trigger the refresh from the workflow with `quicksight:CreateIngestion`).
* **Glue Workflows and triggers** instead of Step Functions when everything is Glue and you want
  the visual DAG inside the Glue console.
* **dbt on Redshift** for the gold layer: dbt models replace CTAS named queries once SQL transforms
  outgrow a handful of files.
* **Batch file ingestion** (partner CSVs, database exports) lands directly in raw through
  [batch processing](../09-batch-processing/) or AWS Transfer Family, then follows the same
  crawler → job path.
* **Multi-Region:** S3 Cross-Region Replication of raw and the catalog re-created by the stacks;
  see [DR: backup and restore](../12-dr-backup-restore/).
* Background reading: [databases decision guide](../../docs/decision-guides/databases.md),
  [storage decision guide](../../docs/decision-guides/storage.md),
  [performance efficiency pillar](../../docs/well-architected/performance-efficiency.md).

Star vs snowflake, briefly, because the warehouse will ask: a **star schema** has one wide fact
table (events, orders) joined to a few denormalised dimension tables (users, products, dates); a
**snowflake schema** normalises the dimensions further (product → category → department). Columnar
engines prefer stars: fewer joins, and repeated dimension values compress almost for free. The
curated table here is a fact table; `users` and `pages` dimensions would be native Redshift tables.

## Real-world examples

* **Retail / e-commerce, "track 1M+ users' clickstream":** 1M daily users × 50 events ≈ 50M events
  and 25 GB JSON a day. SDKs post to Firehose (or to a Kinesis Data Stream shared with the
  real-time fraud and recommendation consumers of pattern 08). Raw Parquet is ≈ 5 GB/day; the
  nightly job dedupes and partitions; Athena answers funnel questions over a week for cents;
  Redshift Serverless serves the marketing dashboards and joins clickstream with the order
  dimension via Spectrum; QuickSight SPICE refreshes gold tables after the transform.
* **Banking / financial services:** transaction and audit events; raw with Object Lock in
  COMPLIANCE mode for regulatory retention, Lake Formation column grants so risk sees amounts but
  not customer names, Redshift for regulatory reporting, Athena for investigations.
* **Telco:** network probe and call detail records at very high volume; Firehose to Parquet, hourly
  partitions, Glue for sessionisation, Athena for network engineers, Redshift for the business.
* **Healthcare:** device telemetry and claims; PII tokenised in the job before curated, raw zone
  restricted to a break-glass role, QuickSight embedded dashboards for clinics.
* **Media / gaming and SaaS:** player or product telemetry to Firehose, daily active users and
  retention cohorts from curated, `tenant_id` partitions with Lake Formation row filters for
  customer-facing analytics, A/B analysis in notebooks reading the same Parquet through Athena.

## References

* [Amazon Data Firehose: dynamic partitioning](https://docs.aws.amazon.com/firehose/latest/dev/dynamic-partitioning.html)
* [Amazon Data Firehose: converting input record format (Parquet/ORC)](https://docs.aws.amazon.com/firehose/latest/dev/record-format-conversion.html)
* [Amazon Data Firehose: quotas](https://docs.aws.amazon.com/firehose/latest/dev/limits.html)
* [AWS Glue Data Catalog and crawlers](https://docs.aws.amazon.com/glue/latest/dg/catalog-and-crawler.html)
* [AWS Glue: incremental crawls (CRAWL_NEW_FOLDERS_ONLY)](https://docs.aws.amazon.com/glue/latest/dg/incremental-crawls.html)
* [AWS Glue: job bookmarks](https://docs.aws.amazon.com/glue/latest/dg/monitor-continuations.html)
* [AWS Glue: auto scaling, worker types and Flex](https://docs.aws.amazon.com/glue/latest/dg/auto-scaling.html)
* [AWS Glue: creating tables and partitions from ETL (enableUpdateCatalog)](https://docs.aws.amazon.com/glue/latest/dg/update-from-job.html)
* [AWS Glue: security configurations](https://docs.aws.amazon.com/glue/latest/dg/encryption-security-configuration.html)
* [Step Functions: Glue integration (startJobRun.sync)](https://docs.aws.amazon.com/step-functions/latest/dg/connect-glue.html)
* [Amazon Athena: workgroups and per-query data usage controls](https://docs.aws.amazon.com/athena/latest/ug/workgroups-setting-control-limits-cloudwatch.html)
* [Amazon Athena: partitioning and partition projection](https://docs.aws.amazon.com/athena/latest/ug/partition-projection.html)
* [Amazon Athena: top 10 performance tuning tips](https://aws.amazon.com/blogs/big-data/top-10-performance-tuning-tips-for-amazon-athena/)
* [Amazon Redshift Serverless: considerations (subnets, IPs)](https://docs.aws.amazon.com/redshift/latest/mgmt/serverless-known-issues.html)
* [Amazon Redshift Serverless: compute capacity (RPUs)](https://docs.aws.amazon.com/redshift/latest/mgmt/serverless-capacity.html)
* [Amazon Redshift Serverless: billing and usage limits](https://docs.aws.amazon.com/redshift/latest/mgmt/serverless-billing.html)
* [Amazon Redshift Spectrum: external schemas](https://docs.aws.amazon.com/redshift/latest/dg/c-spectrum-external-schemas.html)
* [Amazon Redshift Data API](https://docs.aws.amazon.com/redshift/latest/mgmt/data-api.html)
* [AWS Lake Formation: how it works and permissions model](https://docs.aws.amazon.com/lake-formation/latest/dg/how-it-works.html)
* [Amazon S3 Object Lock](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html) and [S3 Inventory](https://docs.aws.amazon.com/AmazonS3/latest/userguide/storage-inventory.html)
* [Amazon QuickSight: connecting to Redshift and Athena](https://docs.aws.amazon.com/quicksight/latest/user/working-with-data-sources.html)
* [AWS Well-Architected Data Analytics Lens](https://docs.aws.amazon.com/wellarchitected/latest/analytics-lens/analytics-lens.html)
