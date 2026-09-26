# Playbook: delayed or missing reports from an ETL pipeline

`Dimensions: database, storage, compute, application` · `Long-term fix: patterns 10, 09, 06` · Back to the [playbook index](README.md).

## Symptom

A reporting environment (Tableau, MicroStrategy, QuickSight, Power BI) shows reports that arrive late,
are missing, or contain yesterday's numbers. The business notices on Monday morning; the pipeline ran
"successfully" according to the scheduler.

## What is really being asked

Can you understand the pipeline end to end (source systems, extraction, transformation, load, the
warehouse, the BI refresh), know which tool diagnoses each stage, find the stage that is late or
silently failing, restore trust in the numbers, and then redesign so that reporting never competes
with the transactional system and never fails silently?

## Data to collect first

Draw the pipeline first: every hop, its schedule, its owner, its expected duration and its dependency.
Then check each hop for the run in question.

```bash
# Orchestration: what ran, when, how long, what failed?
aws glue get-job-runs --job-name nightly-orders-etl --max-results 10 \
  --query 'JobRuns[].[StartedOn,CompletedOn,JobRunState,ExecutionTime,ErrorMessage]' --output table
aws stepfunctions list-executions --state-machine-arn arn:aws:states:us-east-1:123456789012:stateMachine:reporting \
  --status-filter FAILED --max-results 10
aws mwaa ...  # or the Airflow UI: DAG run durations, task retries, SLA misses
aws events list-rules --name-prefix reporting-      # scheduled triggers still enabled?

# Source extraction: replica lag and load on the source database
aws cloudwatch get-metric-statistics --namespace AWS/RDS --metric-name ReplicaLag \
  --dimensions Name=DBInstanceIdentifier,Value=orders-replica --statistics Maximum --period 300 \
  --start-time "$(date -u -v-1d +%FT%TZ)" --end-time "$(date -u +%FT%TZ)"
# CPU/IOPS on the source primary during the extraction window: is the ETL hurting production?

# Landing zone: did the files arrive, and how big are they compared with yesterday?
aws s3 ls s3://my-lake/raw/orders/dt=2025-06-01/ --recursive --summarize | tail -2
aws s3api list-objects-v2 --bucket my-lake --prefix raw/orders/dt=2025-06-01/ --query 'length(Contents)'

# Transformation: Glue/EMR/Spark logs for skew, OOM, throttling
aws logs tail /aws-glue/jobs/error --since 12h | egrep -i 'exception|OutOfMemory|Throttl|SlowDown|timeout' | tail
# Athena/Glue Data Catalog: partitions registered?
aws glue get-partitions --database-name lake --table-name orders --expression "dt='2025-06-01'" --query 'length(Partitions)'

# Warehouse load and queries
aws redshift-data execute-statement --cluster-identifier dw --database prod --sql "select * from stl_load_errors order by starttime desc limit 20"
aws redshift-data execute-statement --cluster-identifier dw --database prod --sql "select query, elapsed, aborted from stl_query where starttime > dateadd(hour,-12,getdate()) order by elapsed desc limit 20"
# WLM queue waits: stl_wlm_query; vacuum/analyze state: svv_table_info (unsorted, stats_off)

# BI layer: extract refresh schedules and failures in the BI tool's admin views; QuickSight SPICE refresh history
aws quicksight list-ingestions --aws-account-id 123456789012 --data-set-id abc --max-results 10
```

## Dimensions to check

| Dimension | Check | Signal |
|---|---|---|
| Network | Cross-Region or cross-account transfer slow; VPC endpoint or NAT saturation during bulk copy; JDBC through a VPN | Extraction time grows with data size faster than linear |
| Compute | Glue DPUs or EMR nodes undersized; Spark executor OOM; a single skewed partition; concurrency limits | Job duration creeping up nightly; retries |
| Storage | Millions of tiny files in S3; uncompressed CSV; no partitioning | Athena/Spark scan time and cost growing |
| Database (source) | Extraction runs against the production primary and fights with users; replica lag makes the extract miss late rows | Source CPU spike at extraction time; row counts lower than expected |
| Database (warehouse) | WLM queue waits; missing vacuum/analyze; bad distribution or sort keys; loads serialised; `COPY` errors | `stl_wlm_query` queue time; `stl_load_errors` rows |
| Operating system / scheduler | Cron on a single instance that was replaced or is in the wrong time zone; overlapping runs; DST change | Run missing entirely, or two runs overlapping |
| Application (ETL code) | Silent failures (`try/except: pass`), no idempotency so reruns duplicate rows, hard-coded dates, no data-quality checks | "Success" with zero rows loaded |

Concepts that shape the fix:

* **OLTP versus OLAP.** Transactional systems (RDS, Aurora, DynamoDB) are optimised for many small
  reads and writes with strong consistency; analytical systems (Redshift, Athena over S3) for few
  queries scanning huge volumes. Running reports on the OLTP primary slows customers and starves the
  reports; the fix is to separate them.
* **Star versus snowflake schema.** A star schema has one wide fact table (orders) joined directly to
  denormalised dimension tables (customer, product, date); simple joins, fast for BI. A snowflake
  schema normalises the dimensions into sub-tables; less redundancy, more joins. Warehouses usually
  favour star for query speed.
* **Columnar storage.** Redshift, Parquet and ORC store values column by column, so a query that reads
  three of fifty columns reads only those bytes, compressed by column. This is why the lake should be
  Parquet, partitioned by the predicates analysts use (date, Region).

## Likely root causes

| Cause | Confirm | Fix |
|---|---|---|
| Extraction against the primary throttled by production load | Source CPU high during the window; job duration correlates with traffic | Extract from a read replica or use zero-ETL / CDC |
| Replica lag skips late rows | `ReplicaLag` high at extraction; row counts short | Extract with a watermark and a lag buffer; CDC |
| Job silently failed or partially loaded | Success status but low row counts; `stl_load_errors` | Data-quality checks that fail the job; alert on row count deltas |
| Data growth outran fixed capacity | Duration trend rising month over month | Auto-scaling Glue, EMR managed scaling, Redshift Serverless or concurrency scaling; partition pruning |
| Small files and CSV | Millions of objects; slow scans | Compaction step; Parquet with partitioning |
| Warehouse maintenance neglected | `svv_table_info` unsorted and stale stats | Automatic vacuum/analyze; sort and distribution keys |
| Scheduler on a single host | Host replaced; cron gone; wrong time zone | EventBridge Scheduler or Step Functions; UTC everywhere |
| Dependency ordering wrong | Report refresh starts before load finishes | Orchestrate with Step Functions or Airflow with explicit dependencies |
| Reruns duplicate data | Double rows after a manual rerun | Idempotent loads (staging table + merge; overwrite by partition) |

## Short-term mitigation

1. Rerun the failed stage with an idempotent load (truncate and reload the partition, or merge), then
   trigger the BI refresh; tell the business which numbers are now correct and since when.
2. Move tonight's extraction to the read replica or off the peak window.
3. Add a row-count reconciliation between source and warehouse for the critical tables and page on a
   mismatch.
4. Raise capacity for the next run (Glue workers, Redshift concurrency scaling) while the redesign is
   planned.

## Long-term architecture fix

Separate transactional and analytical systems and make the pipeline observable and idempotent:

* **Source:** read from a read replica, or better, stream changes with CDC (DMS, DynamoDB Streams,
  Aurora zero-ETL integration with Redshift) so extraction never touches the primary and never misses
  rows.
* **Lake:** raw and curated zones in S3 as partitioned Parquet with lifecycle tiering; Glue Data
  Catalog; Athena for ad hoc queries; compaction jobs. See
  [data lake and analytics](../../patterns/10-data-lake-analytics/).
* **Warehouse:** Redshift (Serverless or RA3) with a star schema, sort and distribution keys, automatic
  maintenance, workload management with a queue for loads and a queue for BI, Spectrum for cold data.
* **Orchestration:** Step Functions or Managed Airflow with explicit dependencies, retries with
  backoff, timeouts, SLA alerts, and idempotent tasks; batch compute on Spot where appropriate
  ([batch processing](../../patterns/09-batch-processing/)); event-driven triggers instead of
  fixed cron where sources are event-based ([event-driven architecture](../../patterns/06-event-driven-architecture/)).
* **Data quality:** checks (row counts, null ratios, freshness) as pipeline steps that fail loudly;
  AWS Glue Data Quality or Deequ.
* **Consumption:** BI refresh triggered by pipeline completion (EventBridge) rather than by clock.

## Automation and monitoring to add

* Freshness metric per critical table (`now - max(updated_at)`) published to CloudWatch; alarm when it
  exceeds the SLA.
* Row-count and checksum reconciliation between source and target as a pipeline step; alarm on drift.
* Alarms on Glue `glue.driver.aggregate.numFailedTasks`, job duration over 1.5x the 30-day median,
  Step Functions `ExecutionsFailed` and `ExecutionsTimedOut`, Redshift `QueueLength` and
  `PercentageDiskSpaceUsed`, DMS `CDCLatencySource/Target`.
* A dashboard with the pipeline as a timeline: each stage's start, end and expected window.
* Dead-letter handling for failed records with a redrive procedure.
* A weekly report of duration trends so capacity is raised before the SLA is missed.

## Level-of-depth notes

* **Basic:** Reruns the job and asks the BI team to refresh.
* **Solid:** Maps the pipeline end to end, checks each stage with the right tool, finds the failing or
  slow stage, fixes it, and adds a freshness alarm and row-count reconciliation.
* **Expert:** Explains OLTP versus OLAP, star versus snowflake and columnar storage, moves extraction
  off the primary (replica or CDC), redesigns the lake and warehouse (Parquet, partitions, sort and
  distribution keys, WLM), makes every load idempotent, orchestrates with explicit dependencies and
  SLAs, and adds data-quality gates so a bad run fails loudly instead of publishing wrong numbers.
