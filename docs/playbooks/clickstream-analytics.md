# Playbook: tracking the activity of a million-plus users

`Dimensions: analytics, streaming, storage, database` · `Long-term fix: patterns 08, 10` · Back to the [playbook index](README.md).

## Symptom

Product and marketing want to understand what users do on a site with more than a million monthly
users: pages viewed, clicks, searches, funnels, sessions, conversions. Today there is a web analytics
tag that answers canned questions, or a nightly log-parsing script that takes longer every week and
cannot answer "what happened in the last five minutes".

## What is really being asked

Can you design a pipeline that captures events from clients at high volume without affecting the site,
lands them durably and cheaply, aggregates them for both real-time and historical questions, serves
analysts and dashboards, and respects privacy? The classic shape is client to stream (Kinesis or
Kafka) to lake (S3) to aggregation (Flink, Glue, Athena) to warehouse (Redshift) to BI (QuickSight).
The alternative for lower ambition is to process CDN and web server logs in batch.

## Data to collect first (requirements)

| Question | Why |
|---|---|
| Events per second at peak (users x events per session x sessions per day, with a peak factor) | Shard or partition count; on-demand versus provisioned |
| Event size and schema; how many event types; how often they change | Serialisation (JSON versus Avro/Protobuf), schema registry |
| Latency needs: real-time dashboards (seconds), near-real-time (minutes), daily reports | Whether Flink is needed or batch is enough |
| Retention: raw events, aggregates, per regulation | S3 lifecycle tiers; deletion for privacy requests |
| Privacy: PII in events, consent, geography | Hashing or tokenising identifiers at ingestion; data residency; deletion workflow |
| Consumers: analysts with SQL, product managers with dashboards, data scientists, ML features | Athena, Redshift, QuickSight, SageMaker |
| Existing sources: web, mobile apps, server-side events, CDN logs | SDKs and collectors |

Quick sizing: 1 million monthly users, 5 sessions each, 30 events per session, 1 KB per event is about
150 million events and 150 GB per month, averaging 60 events per second with peaks of 1,000-5,000 per
second. One Kinesis shard takes 1,000 records or 1 MB per second, so a handful of shards (or on-demand
mode) suffices; the design must still handle a 10x campaign day.

## Target architecture

```mermaid
flowchart LR
    W[Web and mobile clients<br/>SDK or beacon, batched events] --> API[API Gateway or ALB<br/>collector endpoint<br/>auth, validation, PII hashing]
    CDN[CloudFront real-time logs] --> KDS
    API --> KDS[Kinesis Data Streams<br/>or MSK<br/>partition key: session id]
    KDS --> FL[Managed Service for Apache Flink<br/>sessionisation, real-time aggregates]
    FL --> RT[(Real-time store<br/>DynamoDB / OpenSearch / Timestream)]
    RT --> DASH[Live dashboards]
    KDS --> FH[Kinesis Data Firehose<br/>buffer, convert to Parquet, partition]
    FH --> S3[(S3 data lake<br/>raw and curated zones)]
    S3 --> GLUE[Glue crawler and jobs<br/>catalog, dedup, enrich]
    GLUE --> S3
    S3 --> ATH[Athena<br/>ad hoc SQL]
    S3 --> RS[Redshift<br/>star schema: fact events, dims]
    RS --> QS[QuickSight<br/>funnels, cohorts, KPIs]
    ATH --> QS
```

1. **Capture.** A small SDK or beacon in the page batches events and sends them asynchronously to a
   collector (API Gateway with Lambda or an ALB with a Fargate service). The collector validates the
   schema, attaches server-side fields (timestamp, IP-derived geo, user agent), hashes or tokenises
   identifiers, honours consent, and writes to the stream. The site never waits on analytics. CloudFront
   real-time logs can feed the same stream for server-side page views.
2. **Stream.** Kinesis Data Streams (on-demand for unpredictable volume, provisioned when steady) or
   MSK if the organisation runs Kafka. Partition by session or user id so a session's events stay ordered
   in one shard. Retention of 24 hours to 7 days gives replay if a consumer breaks. See the
   [messaging guide](../decision-guides/messaging-integration.md).
3. **Real-time path.** Managed Service for Apache Flink reads the stream, sessionises, computes windowed
   aggregates (active users per minute, top pages, funnel steps) and writes to a low-latency store for
   live dashboards and to alerts (conversion rate drop after a deploy).
4. **Lake path.** Kinesis Data Firehose buffers the stream, converts JSON to Parquet with the Glue
   schema, partitions by date and hour (`dt=2025-06-01/hr=13/`) and writes to the raw zone in S3. Glue
   jobs deduplicate (client retries), enrich (device, campaign), and write the curated zone. Lifecycle
   rules move raw data to Infrequent Access and Glacier; curated stays hot.
5. **Warehouse.** Redshift loads curated data (or reads it via Spectrum) into a star schema: a fact
   table of events with sort key on time and distribution by user, dimensions for page, campaign,
   device, date. Materialised views for the common funnels and daily aggregates.
6. **Consumption.** QuickSight dashboards on Redshift (SPICE for speed) and Athena for ad hoc SQL over
   the lake; data scientists read Parquet directly.

The batch alternative: ship ALB and CloudFront logs to S3, crawl with Glue, aggregate nightly with Glue
or EMR (Spark), load Redshift. Simpler and cheaper, but no real-time, no client-side events (clicks that
do not hit the server), and coarser sessions.

## Dimensions to check

| Dimension | Concern | Design answer |
|---|---|---|
| Network | Collector endpoint as a target for abuse; egress from clients worldwide | CloudFront in front of the collector with WAF rate limits; small payloads; batch on the client |
| Compute | Collector and Flink scaling during campaigns | Lambda or Fargate autoscaling on request count; Flink autoscaling on parallelism; on-demand streams |
| Storage | Millions of small files; JSON scans | Firehose buffering (128 MB or 60-900 s), Parquet, partitioning, compaction |
| Database | Warehouse contention between loads and dashboards; hot partitions in the real-time store | Redshift WLM queues; Serverless or concurrency scaling; DynamoDB partition key with high cardinality |
| Operating system | Flink checkpoint storage and restarts | Checkpoints to S3; savepoints before upgrades |
| Application | Schema evolution breaking consumers; duplicate events from client retries; clock skew | Schema registry with compatibility rules; event id for deduplication; server timestamps |
| Privacy | PII and consent | Hash or tokenise at the collector; separate PII in a restricted bucket with Lake Formation permissions; deletion workflow keyed by user id |

## Likely failure points

| Failure | Detection | Prevention |
|---|---|---|
| Stream throttling (`ProvisionedThroughputExceeded`) on campaign day | `WriteProvisionedThroughputExceeded` > 0; collector errors | On-demand mode or shard autoscaling; batching with `PutRecords`; backpressure in the collector |
| Consumer falling behind | `GetRecords.IteratorAgeMilliseconds` rising | Enhanced fan-out; more Flink parallelism; alarm at 60 s |
| Small files and slow Athena | Query time and cost climbing | Firehose buffer sizing; Parquet; compaction job |
| Duplicates inflate metrics | Counts drift from the source of truth | Event ids and dedup in Glue or Flink |
| Late-arriving data | Yesterday's totals change today | Watermarks in Flink; reprocess the last N partitions in batch |
| Schema change breaks the pipeline | Firehose conversion failures land in the error prefix | Schema registry; backwards-compatible changes only |
| PII leak into the lake | Macie finding | Hash at ingestion; Macie scans; Lake Formation column permissions |

## Short-term mitigation (existing log-parsing script)

1. Ship logs to S3 and partition them by date; crawl with Glue; query with Athena instead of parsing
   on a single host.
2. Add CloudFront real-time logs to a Kinesis stream for the "last five minutes" questions.
3. Put the nightly aggregation on Glue or EMR Serverless so it scales with data.

## Long-term architecture fix

* Streaming ingestion, Flink real-time processing and Firehose to S3:
  [real-time streaming](../../patterns/08-real-time-streaming/).
* Lake zones, Glue catalog and jobs, Athena, Redshift, QuickSight, Lake Formation permissions and
  lifecycle tiering: [data lake and analytics](../../patterns/10-data-lake-analytics/).
* The concepts (OLTP versus OLAP, star schema, columnar) and the pipeline-reliability practices are in
  the [delayed ETL reports playbook](delayed-etl-reports.md).

## Automation and monitoring to add

* Alarms: Kinesis `WriteProvisionedThroughputExceeded`, `GetRecords.IteratorAgeMilliseconds` > 60 s;
  Firehose `DeliveryToS3.Success` < 99%, `DeliveryToS3.DataFreshness`; Flink `numRecordsInPerSecond`
  drop, `lastCheckpointDuration`, restarts; Redshift load failures; QuickSight ingestion failures.
* Data-quality checks: events per minute against a seasonal baseline (anomaly detection), share of
  events failing validation, duplicate rate.
* Freshness of the curated zone and of the warehouse as a metric with an SLA alarm.
* Cost per million events tracked monthly (shards, Firehose, S3, Glue DPU-hours, Redshift, Athena
  bytes scanned).
* Schema registry compatibility checks in the CI pipeline of the SDK and the collector.

## Level-of-depth notes

* **Basic:** Adds a third-party analytics tag or parses web logs with a script.
* **Solid:** Client events to Kinesis or Kafka, Firehose to S3 as Parquet, Glue and Athena for queries,
  Redshift with a star schema and QuickSight dashboards; or the log-based batch alternative with
  MapReduce/Spark aggregation.
* **Expert:** Adds real-time processing with Flink, partitioning by session for ordering, on-demand
  scaling for campaigns, deduplication and late-data handling, schema registry, privacy by design
  (hashing, consent, deletion, Lake Formation), lifecycle tiering, and cost per million events as a
  tracked metric.
