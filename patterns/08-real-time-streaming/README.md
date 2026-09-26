# 08. Real-time streaming

`Pillars: Performance · Reliability` · `Complexity: medium` · `Cost tier: $$ (dev ≈ USD 140/month, prod ≈ USD 330/month at 1.5 billion events/month)`

An ordered, replayable log between the producers of a clickstream and everything that wants to read
it: Amazon Kinesis Data Streams ingests events partitioned by `user_id`, a Lambda consumer on
enhanced fan-out aggregates them in tumbling windows within seconds, and Amazon Data Firehose lands
the same records in S3 partitioned by event time, where Athena queries them with SQL minutes later.
Both readers see every record, at their own pace, and can be replayed from the stream.

## TL;DR

* **One stream, many readers.** A Kinesis Data Stream (`<project>-<env>-clickstream`) is the single
  source of truth: `ON_DEMAND` in dev (no capacity planning, scales by doubling), `PROVISIONED` with
  4 shards in prod (deterministic, 2-3x cheaper for steady traffic). Retention 24 h dev / 168 h prod,
  encrypted with the pattern's customer-managed KMS key. Each shard takes 1 MB/s or 1,000 records/s
  in and serves 2 MB/s out to shared readers plus a dedicated 2 MB/s per enhanced fan-out consumer.
* **Producer that demonstrates the pattern.** An EventBridge Scheduler schedule (`rate(1 minute)`,
  UTC) invokes a Python 3.12 arm64 Lambda that writes 100 (dev) or 1,000 (prod) synthetic events per
  run with `PutRecords` in batches of 500, partition key = `user_id`, retrying the failed subset of
  each batch. `{"count": N, "poison": M}` turns it into a load and failure-injection tool.
* **Fast path: enhanced fan-out consumer.** A registered consumer (`<project>-<env>-analytics`) gives
  the Lambda consumer its own 2 MB/s per shard pushed over HTTP/2 (~70 ms). The event source mapping
  batches 100 (200 prod) records with a 5 s window, runs 1 (4 prod) concurrent batches per shard while
  keeping per-key order, bisects failing batches, retries 3 times, gives up on records older than 1 h
  and parks the metadata of skipped batches in an SQS on-failure queue. 60 s tumbling windows carry
  the running aggregate in Lambda-managed state; Embedded Metric Format lines become
  `EventsProcessed`, `Purchases` and `DistinctUsers`.
* **Slow path: Firehose to S3.** A delivery stream reads the same stream on shared throughput,
  buffers 64 MiB / 60 s (128 MiB / 300 s prod), extracts `year/month/day/hour` from `event_time` with
  JQ (dynamic partitioning by *event* time) and writes GZIP JSON Lines under Hive-style keys. A Glue
  table with partition projection and an Athena workgroup with three saved queries and a 10 GiB scan
  cap make it queryable without a crawler, `MSCK REPAIR` or a consumer fleet.
* **Observability that follows a record.** 14 alarms on ingest throttling and failed `PutRecords`,
  lag from three vantage points, producer and consumer errors, the failure queue, Firehose success,
  freshness and throttling, plus two "silence is failure" alarms; one composite `STREAMING-UNHEALTHY`
  to page on; a dashboard that reads ingest, consume, deliver, failures top to bottom.
* Four layers (`00-stream`, `10-processing`, `20-delivery-analytics`, `30-observability`), one command
  to deploy. `Environment=prod` switches to provisioned shards, 7-day retention, retained stream and
  buckets, 365-day logs, `ParallelizationFactor` 4, longer Firehose buffers and tighter thresholds.

## Problem and context

A retail site with a million active users emits 50 events per user per day: page views, searches,
clicks, add-to-cart, purchases. Marketing wants a dashboard of purchases and active users that
updates within a minute. Analysts want SQL over months of raw events for funnels and cohorts. Data
science wants to re-read yesterday's events with a new feature-extraction model and, when the model is
wrong, re-read them again. Today the events are application logs parsed by a nightly script: the
dashboard is a day late, the SQL runs over text files nobody trusts, and a replay means asking the
platform team to restore a backup.

A queue does not fit: SQS delivers each message to one consumer and deletes it, so the aggregator and
the archive would need separate queues and nothing can be re-read. A database does not fit either:
580 writes per second on average and 6,000 at peak into a relational table so that three readers can
poll it is the expensive way to build a log. What the three teams need is exactly a **log**: an
append-only, time-ordered sequence of records that many independent readers walk at their own
position, that stays readable for a retention window regardless of who has read it, and whose
capacity is a number you can reason about (bytes and records per second per shard).

This pattern is that log on AWS with the two canonical readers attached: a low-latency consumer that
computes something per window and a buffered delivery into object storage for everything that wants
SQL and can wait a few minutes. Along the way it settles the decisions that make or break streaming
systems: the partition key, enhanced fan-out, how Lambda turns a shard into ordered invocations, the
record that always fails, small files in S3, and replay.

## When to use it / when not to use it

Use it when:

* Several independent consumers need the *same* ordered records and each must be able to fall behind
  or start over without affecting the others (dashboard, archive, ML features, fraud scoring).
* You need replay: a new consumer back-fills from the last 24 h or 7 days, a downstream store is
  rebuilt from the stream, a bug is fixed and yesterday is reprocessed.
* Ordering per entity matters (user, device, session) and the consumer computes stateful aggregates
  over windows of seconds to minutes.
* Volume is high and continuous (hundreds to hundreds of thousands of records per second) and
  latency from event to metric must be seconds, not the minutes of a batch job or hours of an ETL.

Do not use it when:

* Each message is a *task* for exactly one worker that must be retried and acknowledged
  individually: [queue-based load leveling](../07-queue-based-load-leveling/) with SQS gives per
  message visibility timeouts, dead-letter queues and consumer concurrency limits a shard cannot.
* Consumers should be chosen by the *content* of the event: an
  [event-driven architecture](../06-event-driven-architecture/) with EventBridge rules fits, and its
  archive and replay cover the occasional re-delivery.
* You only need the records in S3 and nobody consumes them in real time: Firehose with Direct PUT
  (no Kinesis Data Stream in front) is cheaper; see the decision table in
  [Scaling and performance](#scaling-and-performance).
* The work is a periodic, chunky job over data at rest (nightly reports, model training):
  [batch processing](../09-batch-processing/) manages it with AWS Batch or Step Functions.
* You need the Kafka API, transactions, compacted topics or broker retention in years: Amazon MSK.
* The end state is a governed lake with curated Parquet tables and a warehouse: this pattern is the
  ingestion half of [data lake and analytics](../10-data-lake-analytics/), not a replacement for it.

The [messaging and integration decision guide](../../docs/decision-guides/messaging-integration.md)
compares SQS, SNS, EventBridge, Kinesis and MQ side by side.

## Architecture

```mermaid
flowchart LR
    P(["Real producers<br/>web and mobile SDKs, API Gateway,<br/>Kinesis Agent, KPL"]) -.->|PutRecords| KDS
    SCH["EventBridge Scheduler<br/>rate(1 minute), UTC, retry 1"] -->|"count = 100 dev / 1,000 prod"| PROD["Producer Lambda<br/>Python 3.12 arm64, 256 MB, 50 s<br/>PutRecords in batches of 500<br/>partition key = user_id"]
    PROD -->|PutRecords + retry of failed subset| KDS

    subgraph L00["Layer 00 - stream"]
        KDS[("Kinesis Data Stream: clickstream<br/>ON_DEMAND dev / 4 PROVISIONED shards prod<br/>retention 24 h dev / 168 h prod<br/>SSE-KMS, retained in prod")]
        FQ[("SQS consumer-failures<br/>14 d retention, KMS<br/>batch metadata, not records")]
        KMS["KMS customer-managed key<br/>rotation on, alias/&lt;project&gt;-&lt;env&gt;"]
        SNS["SNS alarm topic<br/>encrypted, optional e-mail"]
    end

    subgraph L10["Layer 10 - processing"]
        EFO["Enhanced fan-out consumer: analytics<br/>dedicated 2 MB/s per shard<br/>SubscribeToShard over HTTP/2"]
        ESM["Event source mapping<br/>LATEST, batch 100 / 200, window 5 s<br/>ParallelizationFactor 1 / 4<br/>bisect on error, 3 retries, max age 1 h<br/>tumbling window 60 s, ReportBatchItemFailures"]
        CONS["Consumer Lambda<br/>Python 3.12 arm64, 256 MB, 60 s<br/>window state, EMF metrics"]
    end

    subgraph L20["Layer 20 - delivery and analytics"]
        FH["Data Firehose: clickstream-to-s3<br/>GetRecords (shared throughput)<br/>buffer 64 MiB / 60 s dev, 128 MiB / 300 s prod<br/>JQ: year, month, day, hour from event_time<br/>GZIP, SSE-KMS, error prefix"]
        S3[("S3 landing bucket<br/>clickstream/year=/month=/day=/hour=/<br/>clickstream-errors/<br/>Intelligent-Tiering, versioned")]
        GLUE["Glue Data Catalog<br/>&lt;project&gt;_&lt;env&gt;_clickstream.clickstream_raw<br/>OpenX JSON SerDe, partition projection"]
        ATH["Athena workgroup: clickstream<br/>engine v3, 10 GiB scan cap<br/>3 named queries"]
        RES[("S3 Athena results<br/>SSE-KMS, 30 d expiry")]
    end

    subgraph L30["Layer 30 - observability"]
        CW["CloudWatch<br/>14 alarms + STREAMING-UNHEALTHY<br/>dashboard, EMF business metrics"]
    end

    KDS -->|"push, ~70 ms"| EFO --> ESM --> CONS
    CONS -.->|"metadata of batches that exhausted retries"| FQ
    KDS -->|poll| FH -->|".gz objects, one hour of events each"| S3
    GLUE -.->|storage.location.template| S3
    AN(["Analysts, QuickSight,<br/>Redshift Spectrum, Spark"]) --> ATH --> GLUE
    ATH --> RES
    CW --> SNS
```

## Components

| Service | Role in this pattern | Why this service | Alternatives |
|---|---|---|---|
| Amazon Kinesis Data Streams | The log: `<project>-<env>-clickstream`, on-demand (dev) or 4 provisioned shards (prod), 24 h / 168 h retention, SSE-KMS, retained on stack deletion in prod | Ordered per partition key, replayable for the retention window, many independent readers, capacity expressed in shards you can reason about; no brokers to run | Amazon MSK (Kafka API, longer retention, compaction), Firehose Direct PUT (no real-time readers), SQS FIFO (one consumer per group, no replay) |
| AWS Lambda (producer) | Scheduled synthetic clickstream: Pareto-distributed `user_id`, funnel mix of event types, `PutRecords` in batches of 500 with one retry of the failed subset, `poison` injection | Stands in for real producers so the pattern demonstrates itself; shows the `PutRecords` partial-failure contract | Web/mobile SDKs behind API Gateway, Kinesis Agent, Kinesis Producer Library, Firehose Direct PUT |
| Amazon EventBridge Scheduler | `rate(1 minute)` schedule in UTC, exact window, one retry within 60 s, `ENABLED`/`DISABLED` by `EnableProducer` | First-class schedules with time zones, retries and a DLQ option; scales to millions of schedules | EventBridge rules with a cron expression, Step Functions Wait loops |
| Kinesis enhanced fan-out consumer | `<project>-<env>-analytics`, registered on the stream; the event source mapping points at its ARN | Dedicated 2 MB/s per shard and HTTP/2 push (~70 ms) so the Lambda consumer never competes with Firehose for the shared read pipe | Shared-throughput mapping on the stream ARN (cheaper, ~200 ms polling, 2 MB/s shared by all readers) |
| AWS Lambda (consumer) + event source mapping | Aggregates per 60 s tumbling window, keeps state in the mapping, reports partial batch failures, prints EMF metrics; mapping: batch 100/200, 5 s window, `ParallelizationFactor` 1/4, bisect, 3 retries, 1 h max age, SQS on-failure | No checkpoint store, no consumer fleet: Lambda manages shard discovery, checkpoints, retries and windows | Kinesis Client Library on ECS/EC2 (long-lived state, custom checkpointing), Managed Service for Apache Flink (SQL/Java over windows, exactly-once) |
| Amazon SQS (on-failure queue) | `<project>-<env>-consumer-failures`: metadata (shard, sequence range, error) of batches that exhausted retries; 14 days, KMS | Cheap, durable parking spot an operator can drain and replay from; longer than stream retention so losses stay visible | SNS topic or EventBridge as the on-failure destination, Lambda destinations to another function |
| Amazon Data Firehose | `<project>-<env>-clickstream-to-s3`: reads the stream, buffers 64 MiB / 60 s (128 MiB / 300 s prod), dynamic partitioning by `event_time` via JQ, GZIP, SSE-KMS, error prefix, delivery logs | Fully managed buffered delivery that scales with the stream; nothing to size or checkpoint | KCL or Flink writing Parquet to S3, Kafka Connect S3 sink (MSK) |
| Amazon S3 | Landing bucket (Hive-style `clickstream/year=/month=/day=/hour=/`, `clickstream-errors/`, Intelligent-Tiering from day 0, versioning, 30-day noncurrent expiry) and Athena results bucket (30-day expiry) | Durable, cheap raw zone every analytics engine reads | Amazon Redshift (direct streaming ingestion), OpenSearch, Timestream |
| AWS Glue Data Catalog | Database `<project>_<env>_clickstream`, table `clickstream_raw` with all-string columns, OpenX JSON SerDe, `ignore.malformed.json`, partition projection for 2024-2030 | Schema for Athena, Spark, Redshift Spectrum and QuickSight without a crawler or `MSCK REPAIR` | Glue crawler on a schedule, Lambda adding partitions per delivery, Iceberg table (pattern 10) |
| Amazon Athena | Workgroup `<project>-<env>-clickstream`: enforced results location and SSE-KMS, engine v3, 10 GiB per-query cutoff, CloudWatch metrics, three named queries | Serverless SQL over S3 billed per TB scanned; the cutoff caps the bill of an ad-hoc endpoint | Redshift Serverless / Spectrum, EMR Spark, QuickSight direct query |
| AWS KMS | One customer-managed key with rotation for the stream, queue, topic, log groups and both buckets; grants delegated to IAM with `kms:ViaService` | Audit trail in CloudTrail, revocable access, one key policy for the whole pattern | AWS-managed keys (no rotation control, no revocation) |
| Amazon CloudWatch + AWS X-Ray | 14 alarms, `STREAMING-UNHEALTHY` composite, dashboard, encrypted log groups with 30 / 365-day retention, EMF business metrics, active tracing on both functions | Every metric this pattern alarms on is published natively by Kinesis, Lambda, SQS and Firehose | Pattern 21 observability stack (OpenSearch, Grafana) |
| Amazon SNS | `<project>-<env>-alarms` topic, encrypted, optional e-mail subscription | Fan-out to e-mail, chat, PagerDuty or a Lambda | EventBridge alarm state-change events |

## Request and data flow

1. **Schedule fires.** Every minute EventBridge Scheduler assumes `<project>-<env>-producer-scheduler`
   (confused-deputy guarded with `aws:SourceAccount`) and invokes the producer with
   `{"count": 100}` (dev) or `{"count": 1000}` (prod). If the invocation fails it retries once
   within the same minute; after that it waits for the next tick.
2. **Producer writes.** The function builds events (`event_id`, `event_time` in ISO 8601 UTC,
   `user_id`, `session_id`, `event_type`, `page`, `country`, `device`), one newline-terminated JSON
   object per record, and calls `PutRecords` in batches of up to 500 records / 5 MB with
   `PartitionKey = user_id`. Kinesis MD5-hashes the key and the hash range picks the shard, so a
   user's events land on one shard in order. `PutRecords` is not atomic: the response carries a
   per-record `ErrorCode` and the producer re-sends only the failed subset after 200 ms. Records are
   encrypted with the CMK before they are written (`kms:GenerateDataKey` `ViaService` Kinesis).
3. **Stream stores.** Each shard appends the record with a sequence number and keeps it for the
   retention period (24 h dev, 168 h prod) no matter who reads it. In dev the on-demand stream splits
   shards itself as traffic grows; in prod the 4 shards give 4 MB/s or 4,000 records/s in.
4. **Enhanced fan-out pushes.** The Lambda poller subscribes to every shard through the registered
   consumer (`SubscribeToShard`, HTTP/2); records arrive ~70 ms after they are written, on a pipe that
   Firehose and ad-hoc readers cannot slow down.
5. **Event source mapping batches.** Per shard, up to 100 (200 prod) records or 5 s, whichever comes
   first. `ParallelizationFactor` 4 (prod) runs up to four concurrent invocations per shard, each
   partition key routed to exactly one of them, so per-user order holds. The batch travels with the
   window `state` returned by the previous invocation for that shard and window.
6. **Consumer aggregates.** The function decodes each record, increments `events` and the per
   `event_type` counters, adds the `user_id` to a bounded set (5,000 ids, well below the 1 MB state
   cap) and returns `{"state": ..., "batchItemFailures": [...]}`. A record that fails (the injected
   `poison` type) is reported by sequence number; Lambda retries from it up to 3 times (bisecting the
   batch when the function itself throws), then sends the batch metadata to the SQS failure queue and
   moves on. Records older than 1 h are dropped the same way rather than blocking the shard.
7. **Window closes.** On the invocation flagged `isFinalInvokeForWindow` the function prints one
   Embedded Metric Format line; CloudWatch turns it into `EventsProcessed`, `Purchases` and
   `DistinctUsers` in the `<project>/<env>` namespace (dimension `Service = stream-consumer`). Nothing
   calls `PutMetricData`. Because retried records are redelivered, window counts are at-least-once.
8. **Firehose polls.** In parallel, the delivery stream reads the same shards with `GetRecords` on
   the shared 2 MB/s pipe (it is the only shared-throughput reader), decrypting with its delivery
   role (`kms:Decrypt` `ViaService` Kinesis, `sts:ExternalId` = account id on the trust policy).
9. **Dynamic partitioning buffers.** The JQ expression
   `{year: .event_time[0:4], month: .event_time[5:7], day: .event_time[8:10], hour: .event_time[11:13]}`
   gives every record a partition key; Firehose keeps one buffer per active key and flushes at 64 MiB
   (128 prod) or 60 s (300 prod). Records whose `event_time` cannot be parsed go to
   `clickstream-errors/processing-failed/...`; S3 delivery is retried for 300 s before that.
10. **Objects land.** Each flush writes one GZIP object of newline-delimited JSON under
    `clickstream/year=YYYY/month=MM/day=DD/hour=HH/`, SSE-KMS with bucket keys (one KMS call per
    bucket-key rotation, not per object). Delivery failures go to `/<project>/<env>/streaming/firehose`.
11. **Athena queries.** A named query filters on `year`, `month`, `day`; partition projection turns
    that into exactly 24 prefixes, the OpenX SerDe reads the objects and `ignore.malformed.json` turns
    a broken line into NULLs instead of a failed query. Results land encrypted in the results bucket
    and expire after 30 days; a query that would scan more than 10 GiB is cancelled.
12. **Alarms watch every hop.** Kinesis, Lambda, SQS and Firehose publish the metrics; layer 30 turns
    them into 14 alarms and the `STREAMING-UNHEALTHY` composite on the encrypted SNS topic. X-Ray
    traces every `PutRecords` call and every consumer invocation.

## Well-Architected review

Pillar guidance lives in [docs/well-architected/](../../docs/well-architected/); this pattern is
primarily a teaching example for [Performance Efficiency](../../docs/well-architected/performance-efficiency.md).

### Operational Excellence

* **OPS 4 (observability):** every hop has a lag alarm and an error alarm, plus two "silence is
  failure" alarms (`stream-no-incoming-records`, `consumer-no-events-processed`) that treat missing
  data as breaching, because a stopped pipeline emits no errors. Business metrics come from EMF
  lines, JSON logs carry `CODE_REVISION` to tie a log line to a deployment, and one composite alarm
  is the only thing routed to on-call.

### Security

* **SEC 3 (permissions):** every role is scoped to this pattern's ARNs and actions: the producer can
  only `PutRecord(s)`, the consumer can only read the stream and `SubscribeToShard` on its consumer
  ARN, Firehose can only read the stream and write the landing bucket. KMS grants use `kms:ViaService`
  (kinesis, sqs, s3) so no role calls KMS directly; `aws:SourceAccount` on the scheduler role and
  `sts:ExternalId` on the Firehose role are confused-deputy guards.
* **SEC 8 (data at rest):** one customer-managed key with rotation encrypts the stream, the failure
  queue, the alarm topic, the log groups, both buckets (bucket keys on) and Athena results; buckets
  block public access, enforce bucket-owner ownership and are versioned.
* **SEC 9 (data in transit):** `aws:SecureTransport` deny statements on the queue, the topic and both
  buckets; every service endpoint involved is TLS only.

### Reliability

* **REL 1 (quotas):** the parameters encode the limits that matter (1 MB/s and 1,000 records/s per
  shard, 500 shards, `ParallelizationFactor` 10, windows up to 900 s, buffers 64-128 MiB, `PutRecords`
  500 records / 5 MB) and the two `*ProvisionedThroughputExceeded` alarms say when one is hit.
* **REL 4 (prevent failures in distributed interactions):** the producer retries only the failed
  subset of a `PutRecords` batch; the consumer reports failures per record instead of failing the
  batch; window state stays under the 1 MB cap by bounding the user set.
* **REL 5 (mitigate failures):** `BisectBatchOnFunctionError`, `MaximumRetryAttempts: 3`,
  `MaximumRecordAgeInSeconds: 3600` and the SQS on-failure destination turn a poison record into a
  few extra invocations and a parked message instead of a stalled shard; Firehose retries S3 for
  300 s, then uses the error prefix, and keeps retrying delivery for up to 24 h.
* **REL 6 (monitor):** lag is watched from three vantage points (`GetRecords.IteratorAgeMilliseconds`
  for Firehose, `SubscribeToShardEvent.MillisBehindLatest` for the EFO consumer, Lambda `IteratorAge`
  including poller queueing) with thresholds far below retention so records never expire unread.
* **REL 7 (adapt to demand):** on-demand scales shards automatically in dev; in prod
  `UpdateShardCount` or Application Auto Scaling on `IncomingBytes` adds shards and
  `ParallelizationFactor` scales the consumer without touching the stream; 7-day retention lets a
  consumer be down for hours and catch up.

### Performance Efficiency

* **PERF 1 (select architecture):** a log rather than a queue or a database, chosen because there
  are several readers, replay and per-key ordering; the decision table in
  [Scaling and performance](#scaling-and-performance) records the alternatives considered.
* **PERF 3 (data access):** the fast path reads pushed records within ~70 ms; the slow path stores
  raw JSON partitioned by event hour so queries touch only the partitions they filter on, partition
  projection removes the catalog round-trip and 64-128 MiB buffers limit the small-file penalty.
  Parquet is left to [pattern 10](../10-data-lake-analytics/) so the raw zone stays lossless.
* **PERF 4 (networking):** enhanced fan-out replaces ~200 ms polling with an HTTP/2 push on a
  dedicated pipe, so the consumer never contends with Firehose for the shared 2 MB/s.

### Cost Optimization

* **COST 5 (evaluate cost when selecting services):** Firehose delivery instead of a consumer fleet,
  Lambda instead of a KCL cluster, Athena instead of a warehouse for ad-hoc SQL; on-demand shards in
  dev where traffic is unknown, provisioned in prod where it is steady and 2-3x cheaper.
* **COST 6 (right size):** shard count, batch size and Firehose buffers are parameters; the Athena
  workgroup cancels queries above `AthenaBytesScannedCutoffBytes`; Intelligent-Tiering demotes cold
  partitions automatically; Athena results expire in 30 days.
* **COST 8 (data transfer):** one Region; Firehose reads over the shared pipe (no EFO surcharge);
  objects are GZIP-compressed 5-10x before they are stored and scanned; bucket keys cut KMS requests.

### Sustainability

* **SUS 2 (align to demand):** serverless end to end (on-demand shards in dev, Lambda only when
  records arrive, Firehose scaling with the stream, no idle fleet); `EnableProducer=false` and
  `ExpectContinuousTraffic=false` pause synthetic traffic and its alarms.
* **SUS 4 (data management):** compressed objects, Intelligent-Tiering from day 0, expiring versions,
  results and dev logs, and a single copy of the raw data (`S3BackupMode: Disabled`).

## Failure modes and resilience

| Failure | Blast radius | Detection | Mitigation |
|---|---|---|---|
| Hot shard: one partition key (bot, shared anonymous id) exceeds 1 MB/s or 1,000 records/s on its shard while the others idle | That key's producers get `ProvisionedThroughputExceededException` per record; other keys unaffected; on-demand cannot help because a single shard never grows | `stream-write-throttled`, `stream-put-failed-records`, producer log `retried`/`lost` counters | Producer retries the failed subset; fix the key: higher cardinality, random suffix (`user#0-9`) when per-user order is not needed, aggregation (KPL); in prod split the shard (`SplitShard`) or add shards |
| Consumer falling behind: function slower than the incoming rate or stuck retrying | Metrics arrive late, then records approach retention and expire unread | `efo-consumer-lag`, `consumer-iterator-age`, `consumer-errors`, dashboard lag panel | Raise `ParallelizationFactor` (up to 10), increase batch size, shorten processing, add shards; retention (7 d prod) buys time to fix |
| Poison record: a record the consumer can never process | Without bisect, the whole batch is retried 3 times and the shard stalls; with bisect, a handful of extra invocations, then one SQS message | `consumer-errors`, `consumer-failure-queue-not-empty` (immediate), composite | `BisectBatchOnFunctionError` + `ReportBatchItemFailures` isolate the record; after 3 retries its metadata is parked in SQS; operator replays that sequence range once the code is fixed |
| Firehose delivery failure: bucket policy or KMS grant broken, bucket deleted | No new objects in S3; Athena data goes stale; Firehose buffers and retries for up to 24 h, then data is lost | `firehose-delivery-failing` (success ratio < 1), `firehose-data-freshness`, `/streaming/firehose` log stream | Fix the permission; Firehose drains its backlog; if past 24 h, reprocess from the stream (records still in retention) with a temporary consumer |
| Producer throttled: stream under-provisioned (prod) or on-demand doubling not yet caught up | Failed records inside `PutRecords`; a producer that does not retry loses them silently | `stream-put-failed-records`, `stream-write-throttled` | `UpdateShardCount` (prod, twice per 24 h), or switch to on-demand; producers back off and retry with jitter; buffer locally (KPL) |
| Retention expiry: a reader is down longer than the retention window | Records the reader never saw are gone for that reader (Firehose copy in S3 may still exist) | Lag alarms fire long before (60 s / 30 s thresholds versus 24 h / 168 h retention); `stream-iterator-age` | Prod keeps 7 days; extend up to 365 days when a consumer may be down for long; treat lag alarms as data-loss warnings |
| Consumer silently stopped: schedule disabled, mapping disabled, concurrency set to 0 | No errors anywhere, no metrics | `stream-no-incoming-records`, `consumer-no-events-processed` (missing data = breaching) | Re-enable; keep `ExpectContinuousTraffic=true` wherever traffic is continuous |
| Regional outage | The whole pipeline in the Region stops; producers buffer or drop | Composite alarm plus AWS Health | Kinesis is Regional; for cross-Region resilience run a second stream in another Region and dual-write or replicate (see Variations); S3 landing bucket can use Cross-Region Replication |

**RTO / RPO.** Within the Region there is nothing to fail over: Kinesis replicates each record across
three AZs before acknowledging, Lambda, Firehose, SQS and S3 are Regional, and a dead consumer is
resumed by the event source mapping from its checkpoint. RPO for the stream is zero once `PutRecords`
has succeeded; for the *producer* it is whatever it buffers while throttled. Consumer RTO is fix time
plus lag drain, bounded by retention (24 h dev, 7 days prod); Firehose RTO after a broken permission
is the fix time, with a backlog bounded by its 24 h of retries. For a Regional failure, as deployed,
RPO is the unbuffered events produced during the outage and RTO is redeploying the four stacks
elsewhere (about 15 minutes) plus client reconfiguration; the S3 copy survives if replicated.

## Scaling and performance

**Worked capacity example.** 1,000,000 users × 50 events/day = 50M events/day ≈ 580 events/s on
average; at ~500 bytes per JSON event that is ≈ 0.3 MB/s and ≈ 750 GB/month. One shard takes 1 MB/s
*or* 1,000 records/s, whichever is hit first, so the average fits in 1 shard and 2 give headroom. A
10x evening peak is 5,800 events/s ≈ 2.9 MB/s: 3 shards by bytes but **6 by record count**, the
binding limit for small events, so provision 6-8 shards or let on-demand grow. The prod parameter
file starts at 4 (`ProvisionedShardCount`), sized for ~7x the average; `stream-write-throttled` tells
you when to add more. Downstream: the consumer at `ParallelizationFactor` 4 runs at most
`shards × 4` concurrent invocations (32 for 8 shards); Firehose needs nothing; S3 receives 12
objects an hour per active partition; Athena scans ≈ 3 GB (GZIP) per day queried.

**Shards and partition keys.** Capacity is linear in shards only if keys spread evenly. `user_id` is
the key because per-user order is what the funnel logic needs and a million users hash evenly. A key
written far more than the others (a bot, a shared "anonymous" id, a tenant with 40% of the traffic)
makes a hot shard that throttles at 1 MB/s while its neighbours idle, and no number of shards fixes
it. When per-key order is not required, add a suffix (`f"{user}#{random.randint(0, 9)}"`, shown in
the producer): the user then lives on up to 10 shards. Or aggregate small records with the KPL, or
use a finer key (`session_id`) when order within a session is enough.

**On-demand versus provisioned.** On-demand bills per GB in and out plus a per-stream hour, starts
at 4 MB/s and grows shards to accommodate up to **double** the peak write rate of the previous 30
days; a burst beyond that within 15 minutes is throttled until it catches up (ceiling 200 MB/s,
raisable). Provisioned bills per shard-hour and per million 25 KB PUT payload units, is roughly 2-3x
cheaper for steady traffic and deterministic, but you call `UpdateShardCount` (up to 10 times per
rolling 24 h, doubling or halving at most) or attach Application Auto Scaling to `IncomingBytes`.
Switching modes is in place, twice per 24 h. On-demand until you know the traffic, then provisioned.

**Enhanced fan-out versus shared throughput.** Shared readers poll `GetRecords` (5 calls/s and 2 MB/s
per shard, shared by all of them, ~200 ms propagation). Each EFO consumer gets its own 2 MB/s per
shard pushed over HTTP/2 (~70 ms), up to 20 consumers per stream, at USD 0.015 per consumer-shard-hour
plus USD 0.013/GB. The Lambda consumer uses EFO because latency matters and it must not compete with
Firehose; Firehose stays on the shared pipe because it buffers for a minute anyway.

**Consumer levers, in order.** (1) `ParallelizationFactor` up to 10: more concurrent batches per
shard, per-key order kept because Lambda routes each key to one batch. (2) `BatchSize` and
`MaximumBatchingWindowInSeconds`: fewer, larger invocations (6 MB cap per batch). (3) Function
duration. (4) More shards. `IteratorAge` growing while `Errors` stays flat means throughput; both
growing means a poison record or a dead dependency.

**Tumbling windows and counting semantics.** Windows are contiguous, clock-aligned intervals up to
15 minutes; Lambda carries the `state` object between invocations of the same shard and window (1 MB
cap) and flags the last one. Records after a reported failure are redelivered, so counts are
at-least-once. Exactly-once is a property of the sink: write idempotently (a conditional put keyed by
window + shard, a `MERGE` by `event_id`) and deduplicate in Athena with `count(DISTINCT event_id)` or
a `row_number() OVER (PARTITION BY event_id)` filter.

**Firehose buffering and the small-file problem.** Firehose keeps one buffer per active partition key
and flushes at `BufferSizeMb` or `BufferIntervalSeconds`, whichever comes first. Low-traffic streams
always hit the interval, so hourly partitions yield 3600/interval objects per hour: 60 in dev, 12 in
prod. Athena pays a fixed cost per object it opens, so a year of 60 s flushes (~525k objects) queries
noticeably slower than the same bytes in 12 objects an hour; the sweet spot is 128 MiB-1 GiB per
object. Grow interval and size first, then compact and convert to Parquet in
[pattern 10](../10-data-lake-analytics/). Partitioning by `event_time` rather than the `!{timestamp}`
delivery time means late and replayed records land in the hour they happened.

**Partition projection versus crawler.** Projection computes partition locations from the WHERE clause
and the declared ranges: no crawler DPU-hours, no `MSCK REPAIR TABLE`, no Lambda adding partitions,
no `GetPartitions` throttling. Two rules: always filter on `year`/`month`/`day` (otherwise Athena
enumerates ~62k prefixes for 2024-2030) and widen `projection.year.range` before 2031.

**JSON + GZIP versus Parquet.** The raw zone keeps records exactly as produced, compressed 5-10x, with
no schema at delivery time (a new field is one `ALTER TABLE ADD COLUMNS`). The price is paid at query
time: JSON is row-oriented, so Athena reads whole objects for two columns. Inline Parquet conversion
(`DataFormatConversionConfiguration`, ≈ USD 0.018/GB) typically cuts scanned bytes another 5-10x; the
delivery role already holds the `glue:GetTable*` permission for that switch.

**Choosing the transport.**

| Need | Kinesis Data Streams | Amazon MSK | SQS | Firehose only (Direct PUT) |
|---|---|---|---|---|
| Several readers of the same ordered records | Yes (20 EFO consumers) | Yes (consumer groups) | No (one consumer per message) | No readers, S3/Redshift/OpenSearch sink only |
| Replay | Retention 24 h to 365 d | Retention unlimited, compaction | No | No |
| Ordering | Per partition key | Per partition | FIFO per group (300-3,000 msg/s) | Not guaranteed |
| Per-message retry, visibility timeout, DLQ | Per batch via Lambda ESM | Client-side | Native | Error prefix only |
| Kafka API, Connect, Schema Registry, transactions | No | Yes | No | No |
| Operations | Serverless, shards | Clusters or MSK Serverless | Serverless | Serverless |
| Latency to consumer | ~70 ms (EFO) / ~200 ms | ~10 ms | ~10 ms-seconds | 60-900 s buffer |
| Cost shape | Shard-hours or per GB | Broker-hours or per GB | Per request | Per GB |

Details in the [messaging and integration decision guide](../../docs/decision-guides/messaging-integration.md).

**The clickstream scenario end to end.** For a million-plus users the reference shape is client →
Kinesis Data Streams → Firehose → S3 (raw, then Parquet) → Athena for ad-hoc SQL and Redshift for the
star schema → QuickSight, with the EFO consumer (or Flink) producing the "last five minutes" numbers.
This pattern is the ingestion and raw zone of that picture; the
[clickstream analytics playbook](../../docs/playbooks/clickstream-analytics.md) covers requirements,
sizing and failure points of the whole thing.

## Security controls

| Control | Where | Notes |
|---|---|---|
| Least-privilege roles per actor | `10-processing`, `20-delivery-analytics` | Producer: `kinesis:PutRecord(s)` on the stream only. Consumer: read on the stream, `SubscribeToShard` on its consumer ARN, `sqs:SendMessage` on the failure queue. Firehose: read stream, write landing bucket, log stream, `glue:GetTable*` on one table. Scheduler: `lambda:InvokeFunction` on the producer. |
| Customer-managed KMS key, rotation on | `00-stream` | Encrypts stream records, failure queue, alarm topic, log groups, both buckets, Athena results. `PendingWindowInDays` 30 in prod, 7 in dev. |
| KMS grants only through a service | IAM policies | `kms:GenerateDataKey`/`kms:Decrypt` with `kms:ViaService` = kinesis, sqs or s3; no principal can call KMS directly. |
| Confused-deputy guards | `10-processing`, `20-delivery-analytics` | `aws:SourceAccount` on the scheduler role trust policy, `sts:ExternalId` = account id on the Firehose role, `aws:SourceAccount` on the SNS topic policy. |
| TLS only | Queue, topic, both buckets | `aws:SecureTransport = false` deny statements. |
| S3 hardening | `20-delivery-analytics` | Block Public Access, `BucketOwnerEnforced`, versioning, SSE-KMS with bucket keys, lifecycle expiry of noncurrent versions and incomplete uploads. |
| Athena guard-rails | `20-delivery-analytics` | `EnforceWorkGroupConfiguration`: results location, SSE-KMS and the 10 GiB scan cutoff cannot be overridden per query. |
| Logs encrypted with retention | All layers | Explicit log groups, CMK, 30 days dev / 365 prod; Lambda never creates an unencrypted never-expiring group. |
| Retain on delete in prod | `00-stream`, `20-delivery-analytics` | Stream, landing bucket and results bucket survive an accidental stack deletion; the key always does. |
| PII discipline | Producer contract | Partition keys are **not** encrypted by SSE (only the data blob is) and appear in metrics and failure metadata: use pseudonymous ids, never e-mail addresses. Hash or drop PII before it enters the stream; the raw zone lives for years. |
| Network | None required | All endpoints are public AWS APIs over TLS with IAM auth. Producers inside a VPC can use interface endpoints for Kinesis and Firehose to keep traffic off the internet. |

## Cost model

Indicative `us-east-1` on-demand list prices, rounded; check the pricing pages. Dev is the pattern as
deployed (100 synthetic events per minute ≈ 4.4M records and ≈ 2 GB/month). Prod is the 4-shard
deployment carrying the worked example (≈ 580 events/s, 1.5 billion records and ≈ 750 GB/month).

| Line | Dev (on-demand) | Prod (4 provisioned shards) |
|---|---|---|
| Stream capacity | USD 0.04 per stream-hour ≈ 29 + USD 0.08/GB in, 0.04/GB out ≈ 1 → **≈ 30** | 4 shard-hours × 730 h × USD 0.015 ≈ 44; extended retention (hours 25-168) 4 × 730 × 0.02 ≈ 58 → **≈ 102** |
| PUT payload units (25 KB) | Included in per-GB pricing | 1.5B units × USD 0.014/M → **≈ 21** |
| Enhanced fan-out | Consumer-shard-hours on the 4 shards behind the stream ≈ 44 + USD 0.05/GB retrieved → **≈ 44** | 4 × 730 × USD 0.015 ≈ 44 + 750 GB × 0.013 ≈ 10 → **≈ 54** |
| Lambda (producer + consumer, arm64) | Mostly free tier → **≈ 2** | ≈ 7.8M consumer invocations, ≈ 200k GB-s → **≈ 6** |
| Firehose | USD 0.029/GB (records rounded up to 5 KB) ≈ 1; dynamic partitioning USD 0.02/GB + 0.005 per 1,000 objects (44k) ≈ 0.3; JQ processing ≈ USD 0.07/h ≈ 51 → **≈ 52** | 750 GB × 0.029 ≈ 22; partitioning 750 × 0.02 ≈ 15 + 9k objects; JQ ≈ 51 → **≈ 88** |
| S3 (GZIP, Intelligent-Tiering) | **< 1** | ≈ 100 GB/month added → **≈ 3**, growing ≈ 2.5 per month retained |
| Athena (USD 5/TB, 10 MB minimum per query) | A few queries a day → **< 1** | 50 queries/day × 3 GB ≈ 4.5 TB → **≈ 20** |
| KMS (key + requests) | **≈ 2** | **≈ 3** |
| CloudWatch + X-Ray | 14 alarms × 0.10 + composite 0.50 + 3 custom metrics + dashboard + logs → **≈ 6** | Same plus 365-day logs and sampled traces → **≈ 25** |
| **Total** | **≈ USD 140/month** | **≈ USD 320-330/month** |

Levers, biggest first: JQ dynamic partitioning is a near-fixed ≈ USD 51/month per delivery stream
(partition by delivery time with `!{timestamp:...}` to drop it, at the price of late records landing
in the wrong hour); enhanced fan-out doubles the per-shard cost (use a shared mapping when the Lambda
consumer is the only reader and 200 ms is fine); extended retention costs more than the shards (keep
24 h where nothing needs replay); on-demand is ≈ 2-3x more per GB at steady load but cheaper below a
few MB/s of spiky traffic; Parquet conversion (≈ USD 0.018/GB) pays for itself in Athena scans within
weeks. Delete dev when idle: the stream-hour, EFO and JQ charges accrue with zero traffic.

## Observability

| Metric | Healthy looks like | Alarm (`30-observability.yaml`) |
|---|---|---|
| `AWS/Kinesis IncomingRecords` / `IncomingBytes` | Steady ≈ 100/min (dev) or the producer rate; never zero while traffic is expected | `stream-no-incoming-records` (< 1 in 15 min, missing = breaching; only when `ExpectContinuousTraffic`) |
| `AWS/Kinesis PutRecords.FailedRecords` | 0 | `stream-put-failed-records` (> 0, 3 of 5 minutes) - in composite |
| `AWS/Kinesis WriteProvisionedThroughputExceeded` | 0 | `stream-write-throttled` (> 0, 3 of 5) - hot key or too few shards |
| `AWS/Kinesis ReadProvisionedThroughputExceeded` | 0 | `stream-read-throttled` (> 0, 3 of 5) - shared readers competing |
| `AWS/Kinesis GetRecords.IteratorAgeMilliseconds` | Low thousands (Firehose polls once a second) | `stream-iterator-age` (> 60,000 ms dev / 30,000 prod, 3 of 5) - in composite |
| `AWS/Kinesis SubscribeToShardEvent.MillisBehindLatest` (ConsumerName = analytics) | < 1,000 ms | `efo-consumer-lag` (> threshold, 3 of 5) |
| `AWS/Lambda IteratorAge` (consumer) | A few seconds (5 s batching window) | `consumer-iterator-age` (> threshold, 3 of 5) |
| `AWS/Lambda Errors` (consumer / producer) | 0 | `consumer-errors` (in composite), `producer-errors` |
| `<project>/<env> EventsProcessed` (EMF, Service = stream-consumer) | ≈ records produced per window, `Purchases` ≈ 9% of events, `DistinctUsers` a few hundred | `consumer-no-events-processed` (< 1 in 15 min, missing = breaching) |
| `AWS/SQS ApproximateNumberOfMessagesVisible` (failure queue) | 0 | `consumer-failure-queue-not-empty` (> 0, 1 minute) - in composite |
| `AWS/Firehose DeliveryToS3.Success` | 1.0 | `firehose-delivery-failing` (average < 1 over 5 min, 3 of 5) - in composite |
| `AWS/Firehose DeliveryToS3.DataFreshness` | ≈ buffer interval (60 s dev, 300 s prod) | `firehose-data-freshness` (> 900 s dev / 600 prod) |
| `AWS/Firehose ThrottledRecords` | 0 | `firehose-throttled` (> 0, 3 of 5) |
| Composite `<project>-<env>-STREAMING-UNHEALTHY` | OK | `stream-iterator-age` OR `consumer-errors` OR `consumer-failure-queue-not-empty` OR `firehose-delivery-failing` OR `stream-put-failed-records`; the only alarm routed to on-call |

Logs: `/<project>/<env>/streaming/producer` (JSON summary per run: `events`, `retried`, `lost`),
`/streaming/consumer` (EMF lines plus one `ERROR` line per rejected record with its sequence number),
`/streaming/firehose` (delivery failures only). Traces: X-Ray active on both functions. Dashboard
`<project>-<env>-streaming`: ingest, consume, deliver, failures, thresholds drawn as annotations.

## Deployment

Prerequisites: AWS CLI v2 and `python3` (the deploy script merges parameter files), credentials
allowed to create IAM roles, KMS keys, Kinesis, Lambda, Scheduler, Firehose, S3, Glue, Athena and
CloudWatch resources, a Region where Data Firehose dynamic partitioning is available, and the shard
quota for prod (`ProvisionedShardCount` 4 by default, 500 max). No VPC is needed.

| Order | Stack (`<project>-<env>-real-time-streaming-*`) | Creates | Typical time |
|---|---|---|---|
| 1 | `00-stream` | KMS key + alias, SNS alarm topic (+ e-mail), Kinesis Data Stream, SQS failure queue, 8 exports | 2-3 min |
| 2 | `10-processing` | 2 log groups, producer role + function, Scheduler role + schedule, EFO consumer, consumer role + function, event source mapping | 2-3 min |
| 3 | `20-delivery-analytics` | Landing and results buckets, Firehose log group/stream, delivery role, delivery stream, Glue database + table, Athena workgroup + 3 named queries | 3-5 min |
| 4 | `30-observability` | 14 alarms (12 if `ExpectContinuousTraffic=false`), composite alarm, dashboard | 1-2 min |

```bash
# from the repository root; PROJECT_NAME defaults to app-patterns
scripts/deploy-pattern.sh patterns/08-real-time-streaming dev
scripts/deploy-pattern.sh patterns/08-real-time-streaming prod AlarmEmail=oncall@example.com
ONLY=10-processing scripts/deploy-pattern.sh patterns/08-real-time-streaming dev CodeRevision=2
```

Parameters that matter (`parameters/<env>/*.json` override the template defaults; command-line
`Key=Value` overrides both):

| Parameter | Layer | dev | prod | Effect |
|---|---|---|---|---|
| `ProvisionedShardCount` | 00 | ignored (ON_DEMAND) | 4 | Shards, 1 MB/s or 1,000 records/s each |
| `RetentionHoursDev` / `RetentionHoursProd` | 00 | 24 | 168 | Replay window; hours 25-168 billed per shard-hour |
| `ProducerEventsPerRun` / `ProducerSchedule` / `EnableProducer` | 10 | 100, `rate(1 minute)`, true | 1000 | Synthetic load; set `EnableProducer=false` to pause |
| `ConsumerBatchSize` / `ParallelizationFactor*` / `TumblingWindowSeconds` | 10 | 100 / 1 / 60 | 200 / 4 / 60 | Consumer throughput and window length |
| `BufferIntervalSeconds*` / `BufferSizeMb` | 20 | 60 / 64 | 300 / 128 | Object count versus data latency in S3 |
| `AthenaBytesScannedCutoffBytes` | 20 | 10 GiB | 10 GiB | Per-query scan cap |
| `IteratorAgeThresholdMs` / `DataFreshnessThresholdSeconds` | 30 | 60000 / 900 | 30000 / 600 | Lag and freshness alarm thresholds |
| `ExpectContinuousTraffic` | 30 | true | true | Enables the two "silence is failure" alarms |

Notes:

* Two patterns deployed with the same `PROJECT_NAME` in the same account and Region collide on export
  names (`<project>-<env>-KmsKeyArn`, `-AlarmTopicArn`, ...). Use a different `PROJECT_NAME` per
  pattern (`PROJECT_NAME=rts scripts/deploy-pattern.sh ...`), 15 characters or less so the bucket
  names stay under 63 characters.
* `BufferSizeMb` must be at least 64 MiB: dynamic partitioning keeps one buffer per partition key and
  rejects smaller buffers, so low-traffic streams always flush on the interval, never on size.
* `DataFreshnessThresholdSeconds` must stay above the Firehose buffer interval, or the freshness
  alarm fires during normal buffering. Changing `StartingPosition` replaces the event source mapping
  (see Validation). Bump `CodeRevision` whenever you edit the inline function code.

## Validation

Functional (dev, `PROJECT_NAME=app-patterns`). Resolve names from the stack outputs first; your
identity needs `kms:Decrypt` on the pattern key (the key policy delegates it to IAM) to read records.

```bash
PROJECT=app-patterns; ENV=dev
out() { aws cloudformation describe-stacks --stack-name "$PROJECT-$ENV-real-time-streaming-$1" \
          --query "Stacks[0].Outputs[?OutputKey=='$2'].OutputValue" --output text; }
STREAM=$(out 00-stream StreamName);                    FAILQ=$(out 00-stream ConsumerFailureQueueUrl)
PRODUCER=$(out 10-processing ProducerFunctionName);    ESM=$(out 10-processing EventSourceMappingId)
BUCKET=$(out 20-delivery-analytics LandingBucketName); WG=$(out 20-delivery-analytics AthenaWorkGroupName)
DB=$(out 20-delivery-analytics GlueDatabaseName)
since() { date -u -d "-$1 min" +%FT%TZ 2>/dev/null || date -u -v-"$1"M +%FT%TZ; }   # GNU or macOS date

# 1. Produce a burst of 2,000 events on top of the scheduled traffic. Expect {"events": 2000, "retried": 0, "lost": 0}.
aws lambda invoke --function-name "$PRODUCER" --cli-binary-format raw-in-base64-out \
  --payload '{"count": 2000}' /dev/stdout

# 2. Watch them arrive: IncomingRecords per minute should show the burst.
aws cloudwatch get-metric-statistics --namespace AWS/Kinesis --metric-name IncomingRecords \
  --dimensions Name=StreamName,Value="$STREAM" --statistics Sum --period 60 \
  --start-time "$(since 10)" --end-time "$(date -u +%FT%TZ)" --query 'Datapoints[].Sum'

# 3. Read the EMF business metrics once the 60 s window closes (the raw EMF line is in the log group).
aws cloudwatch get-metric-statistics --namespace "$PROJECT/$ENV" --metric-name EventsProcessed \
  --dimensions Name=Service,Value=stream-consumer --statistics Sum --period 60 \
  --start-time "$(since 10)" --end-time "$(date -u +%FT%TZ)" --query 'Datapoints[].Sum'
aws logs tail "/$PROJECT/$ENV/streaming/consumer" --since 10m --filter-pattern '"_aws"' | tail -1

# 4. Inspect records on a shard from the oldest retained one (TRIM_HORIZON); data is base64.
SHARD=$(aws kinesis list-shards --stream-name "$STREAM" --query 'Shards[0].ShardId' --output text)
IT=$(aws kinesis get-shard-iterator --stream-name "$STREAM" --shard-id "$SHARD" \
       --shard-iterator-type TRIM_HORIZON --query ShardIterator --output text)
aws kinesis get-records --shard-iterator "$IT" --limit 3 --query 'Records[].Data' --output text \
  | tr '\t' '\n' | while read -r d; do echo "$d" | base64 --decode; done

# 5. Failure injection: 5 poison events. The consumer reports them, Lambda retries from the first one
#    3 times, then parks the batch metadata (shard, sequence range, error) in the failure queue.
aws lambda invoke --function-name "$PRODUCER" --cli-binary-format raw-in-base64-out \
  --payload '{"count": 50, "poison": 5}' /dev/stdout
sleep 90
aws sqs receive-message --queue-url "$FAILQ" --max-number-of-messages 5 --query 'Messages[].Body' --output text | head -c 800
aws cloudwatch describe-alarms --alarm-types CompositeAlarm --alarm-names "$PROJECT-$ENV-STREAMING-UNHEALTHY" \
  --query 'CompositeAlarms[0].StateValue'
aws sqs purge-queue --queue-url "$FAILQ"    # after inspecting; the composite returns to OK within a minute

# 6. Wait 60-120 s for the first Firehose object, then read two lines of it.
aws s3 ls "s3://$BUCKET/clickstream/" --recursive | tail -3
KEY=$(aws s3 ls "s3://$BUCKET/clickstream/" --recursive | tail -1 | awk '{print $4}')
aws s3 cp "s3://$BUCKET/$KEY" - | gunzip | head -2

# 7. Run a named query for today (the saved ones carry a fixed date; swap it) and print the rows.
QID=$(aws athena list-named-queries --work-group "$WG" --query 'NamedQueryIds[0]' --output text)
SQL=$(aws athena get-named-query --named-query-id "$QID" --query 'NamedQuery.QueryString' --output text \
  | sed "s/year = '2026' AND month = '09' AND day = '25'/year = '$(date -u +%Y)' AND month = '$(date -u +%m)' AND day = '$(date -u +%d)'/")
QX=$(aws athena start-query-execution --work-group "$WG" --query-execution-context Database="$DB" \
       --query-string "$SQL" --query QueryExecutionId --output text)
sleep 10; aws athena get-query-results --query-execution-id "$QX" --query 'ResultSet.Rows[].Data[].VarCharValue' --output text

# 8. Replay: where does the consumer currently read from?
aws lambda get-event-source-mapping --uuid "$ESM" --query '{position:StartingPosition,state:State,last:LastProcessingResult}'
```

What to expect: step 5 flips `consumer-failure-queue-not-empty` and therefore `STREAMING-UNHEALTHY`
to `ALARM`; `consumer-errors` stays quiet because the function returned a partial batch response
instead of throwing (bisect and the `Errors` metric apply when it crashes or times out). Each SQS
message carries `KinesisBatchInfo` with `shardId`, `startSequenceNumber` and `endSequenceNumber`: the
slice to re-read with `get-shard-iterator --shard-iterator-type AT_SEQUENCE_NUMBER`. Step 7 returns
the per-type counts and, if the poison run landed in the same hour, a `poison` row: Firehose delivers
every record regardless of what the consumer thinks of it.

To replay the retention window through the consumer, set `StartingPosition: TRIM_HORIZON` (or
`AT_TIMESTAMP` plus `StartingPositionTimestamp`) in `10-processing.yaml` and redeploy that layer
(`ONLY=10-processing ... CodeRevision=2`): CloudFormation replaces the mapping, `IteratorAge` starts
near 24 h and falls as the consumer catches up, and window metrics are re-emitted (at-least-once, so
sinks must be idempotent). Switch back to `LATEST` only once the lag is gone: the replacement mapping
starts at the tip and skips whatever arrived in between. Firehose cannot be rewound (a new delivery
stream starts at the tip), so a lost S3 window is rebuilt by reprocessing from the stream, for
example a temporary mapping with `AT_TIMESTAMP` writing the same key layout, while the records are
still within retention.

## Cleanup

Both buckets are versioned, so `s3 rm` alone leaves delete markers and noncurrent versions that block
stack deletion. Empty them, then delete the stacks in reverse order (`30`, `20`, `10`, `00`):

```bash
RESULTS=$(out 20-delivery-analytics AthenaResultsBucketName)
for b in "$BUCKET" "$RESULTS"; do
  aws s3 rm "s3://$b" --recursive
  aws s3api list-object-versions --bucket "$b" --output json \
    --query '{Objects: [Versions[].{Key:Key,VersionId:VersionId}, DeleteMarkers[].{Key:Key,VersionId:VersionId}][]}' > /tmp/v.json
  grep -q VersionId /tmp/v.json && aws s3api delete-objects --bucket "$b" --delete file:///tmp/v.json   # repeat if > 1,000 versions
done
scripts/destroy-pattern.sh patterns/08-real-time-streaming dev
```

In prod the stream (with its 7 days of records) and both buckets are retained and must be deleted by
hand; the KMS key is always retained and only enters its 7-day (dev) or 30-day (prod) pending-deletion
window when you schedule it. The Athena workgroup deletes with its query history. Dev costs accrue
while idle (stream-hour, enhanced fan-out, JQ partitioning), so do not leave dev running by accident.

## Variations and related patterns

* **Managed Service for Apache Flink instead of the Lambda consumer** for SQL or Java over sliding
  and session windows, event-time watermarks for late data, stream joins and exactly-once sinks with
  checkpointing. Lambda tumbling windows cover counts and sums per fixed window; Flink the rest.
* **Amazon MSK** when producers or consumers speak Kafka or you need Kafka Connect, a schema registry,
  transactions, compacted topics or retention in years. MSK Serverless removes broker sizing and the
  Lambda event source mapping works against it too.
* **Other sinks.** Firehose also delivers to OpenSearch (live dashboards), Redshift or Snowflake;
  Redshift streaming ingestion reads the stream straight into a materialized view; Timestream or
  DynamoDB hold per-window results the consumer writes instead of only emitting metrics.
* **Parquet at delivery.** Enable `DataFormatConversionConfiguration` with the Glue table as schema,
  or keep this raw zone and build curated Parquet or Iceberg tables with compaction in
  [data lake and analytics](../10-data-lake-analytics/).
* **Cross-account and cross-Region.** A resource policy on the stream lets consumers in another
  account read it (enhanced fan-out and Lambda included); Firehose can deliver to another account's
  bucket. Kinesis does not replicate across Regions: dual-write or run a replicating consumer, and
  enable S3 Cross-Region Replication on the landing bucket.
* **Producers.** API Gateway with a Kinesis service integration (no Lambda), the Kinesis Producer
  Library (aggregates small records into one PUT payload unit), the Kinesis Agent for files, or
  Firehose Direct PUT when nothing needs the real-time path.
* Related: [event-driven architecture](../06-event-driven-architecture/) for content-based routing,
  [queue-based load leveling](../07-queue-based-load-leveling/) for tasks with per-message retry,
  [batch processing](../09-batch-processing/) for chunky scheduled work over what landed in S3.

## Real-world examples

* **Retail and e-commerce:** clickstream and cart events keyed by user or session feed minute-level
  conversion dashboards and abandoned-cart triggers; the raw zone feeds funnels, cohorts and
  recommendation models trained on last week's sessions.
* **Fintech:** card authorisations keyed by account are fraud-scored within a few hundred
  milliseconds by a consumer keeping per-account velocity features in windows; the Firehose copy is
  the immutable audit trail regulators ask for.
* **IoT and industrial telemetry:** millions of devices publish readings keyed by device id; the
  consumer detects threshold breaches and downsamples into a time-series store, the lake keeps raw
  readings for warranty analysis and model retraining.
* **Gaming:** player actions keyed by player id keep leaderboards and matchmaking statistics current
  in seconds; replaying a match day after a scoring bug is a change of starting position.
* **Advertising technology:** bid requests, impressions and clicks at hundreds of thousands per
  second drive budget pacing over one-minute windows; the S3 copy reconciles billing with partners.
* **Media and operations:** CloudFront real-time logs and application logs stream in for live
  error-rate dashboards, with the raw copy queryable for post-incident analysis.

## References

* Kinesis Data Streams: [developer guide](https://docs.aws.amazon.com/streams/latest/dev/introduction.html),
  [quotas and limits](https://docs.aws.amazon.com/streams/latest/dev/service-sizes-and-limits.html),
  [capacity modes](https://docs.aws.amazon.com/streams/latest/dev/how-do-i-size-a-stream.html),
  [data retention](https://docs.aws.amazon.com/streams/latest/dev/kinesis-extended-retention.html),
  [enhanced fan-out](https://docs.aws.amazon.com/streams/latest/dev/enhanced-consumers.html),
  [server-side encryption](https://docs.aws.amazon.com/streams/latest/dev/server-side-encryption.html),
  [CloudWatch metrics](https://docs.aws.amazon.com/streams/latest/dev/monitoring-with-cloudwatch.html),
  [pricing](https://aws.amazon.com/kinesis/data-streams/pricing/)
* Lambda: [using Lambda with Kinesis](https://docs.aws.amazon.com/lambda/latest/dg/with-kinesis.html),
  [error handling and retries](https://docs.aws.amazon.com/lambda/latest/dg/services-kinesis-errors.html),
  [tumbling windows](https://docs.aws.amazon.com/lambda/latest/dg/services-kinesis-windows.html),
  [CreateEventSourceMapping](https://docs.aws.amazon.com/lambda/latest/api/API_CreateEventSourceMapping.html),
  [Embedded Metric Format](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/CloudWatch_Embedded_Metric_Format_Specification.html)
* Data Firehose: [dynamic partitioning](https://docs.aws.amazon.com/firehose/latest/dev/dynamic-partitioning.html),
  [custom S3 prefixes](https://docs.aws.amazon.com/firehose/latest/dev/s3-prefixes.html),
  [record format conversion](https://docs.aws.amazon.com/firehose/latest/dev/record-format-conversion.html),
  [CloudWatch metrics](https://docs.aws.amazon.com/firehose/latest/dev/monitoring-with-cloudwatch-metrics.html),
  [pricing](https://aws.amazon.com/firehose/pricing/)
* Athena: [partition projection](https://docs.aws.amazon.com/athena/latest/ug/partition-projection.html),
  [workgroups and cost control](https://docs.aws.amazon.com/athena/latest/ug/manage-queries-control-costs-with-workgroups.html),
  [OpenX JSON SerDe](https://docs.aws.amazon.com/athena/latest/ug/openx-json-serde.html)
* [Amazon EventBridge Scheduler](https://docs.aws.amazon.com/scheduler/latest/UserGuide/what-is-scheduler.html),
  [Streaming Data Solutions on AWS](https://docs.aws.amazon.com/whitepapers/latest/streaming-data-solutions-amazon-kinesis/welcome.html)
  (whitepaper), [Data Analytics Lens](https://docs.aws.amazon.com/wellarchitected/latest/analytics-lens/analytics-lens.html)
* Repository: [performance efficiency pillar](../../docs/well-architected/performance-efficiency.md),
  [messaging and integration decision guide](../../docs/decision-guides/messaging-integration.md),
  [clickstream analytics playbook](../../docs/playbooks/clickstream-analytics.md)
