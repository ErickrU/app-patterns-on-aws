"""
app-patterns-on-aws | 10 Data lake and analytics | Glue ETL job: raw -> curated.

Reads the new event-time partitions of the raw clickstream table (job bookmarks remember what was
already processed), cleans and types the records, removes duplicate events, and writes Parquet
partitioned by event_date to the curated zone, registering the table and its partitions in the
Glue Data Catalog on the way (no crawler needed for curated).

Job arguments (set in cloudformation/20-transform.yaml DefaultArguments, overridable per run):
  --source_database   Glue database of the raw table
  --source_table      raw table name (clickstream_raw)
  --target_database   Glue database for the curated table (same database, different table)
  --target_table      curated table name (clickstream_curated)
  --target_path       s3://<curated bucket>/clickstream/
  --run_id            free text written to the logs (the Step Functions execution name)

Upload: aws s3 cp scripts/clickstream_etl.py s3://<assets bucket>/scripts/clickstream_etl.py
"""
import sys

from awsglue.context import GlueContext
from awsglue.dynamicframe import DynamicFrame
from awsglue.job import Job
from awsglue.utils import getResolvedOptions
from pyspark.context import SparkContext
from pyspark.sql import Window
from pyspark.sql import functions as F

REQUIRED = ["JOB_NAME", "source_database", "source_table", "target_database", "target_table", "target_path"]
OPTIONAL = [a for a in ("run_id",) if f"--{a}" in sys.argv]
args = getResolvedOptions(sys.argv, REQUIRED + OPTIONAL)

sc = SparkContext()
glue = GlueContext(sc)
spark = glue.spark_session
job = Job(glue)
job.init(args["JOB_NAME"], args)   # job.init + job.commit are what make bookmarks work
print(f"[etl] run_id={args.get('run_id', 'manual')} source={args['source_database']}.{args['source_table']} "
      f"target={args['target_database']}.{args['target_table']} path={args['target_path']}")

# Compaction knobs. Athena and Spectrum like files of 128-512 MB; thousands of tiny files (the natural
# output of hourly Firehose buffers) are the most common cause of slow, expensive queries.
spark.conf.set("spark.sql.files.maxRecordsPerFile", "2000000")   # split oversized outputs
spark.conf.set("spark.sql.parquet.compression.codec", "snappy")

# ---------------------------------------------------------------------------------------------
# 1. Read only what the bookmark has not seen yet. transformation_ctx is the bookmark key: the same
#    name on every run, or Glue will happily re-read everything.
# ---------------------------------------------------------------------------------------------
raw = glue.create_dynamic_frame.from_catalog(
    database=args["source_database"],
    table_name=args["source_table"],
    transformation_ctx="raw_source",
)
df = raw.toDF()
if df.rdd.isEmpty():
    print("[etl] no new partitions since the last bookmark; nothing to do")
    job.commit()
    sys.exit(0)
print(f"[etl] read {df.count()} raw records from new partitions")

# ---------------------------------------------------------------------------------------------
# 2. Type, clean and derive. Raw keeps event_time as a string on purpose (see the table comment);
#    curated is where schema-on-write happens: bad timestamps and missing ids are dropped and counted.
# ---------------------------------------------------------------------------------------------
typed = (
    df.withColumn("event_ts", F.to_timestamp(F.col("event_time")))
      .withColumn("event_type", F.lower(F.trim(F.col("event_type"))))
      .withColumn("country", F.upper(F.trim(F.col("country"))))
      .withColumn("device", F.lower(F.trim(F.col("device"))))
      .withColumn("value", F.coalesce(F.col("value").cast("double"), F.lit(0.0)))
      .withColumn("event_date", F.date_format(F.col("event_ts"), "yyyy-MM-dd"))   # partition column (string)
      .drop("year", "month", "day", "hour", "event_time")                          # raw partition columns are replaced by event_date
)
clean = typed.filter(F.col("event_ts").isNotNull() & F.col("event_id").isNotNull() & F.col("user_id").isNotNull())
rejected = typed.count() - clean.count()
print(f"[etl] rejected {rejected} records (null event_id/user_id or unparseable event_time)")

# ---------------------------------------------------------------------------------------------
# 3. Deduplicate. Producers retry, Firehose is at-least-once: the same event_id can arrive twice.
#    Keep the earliest copy. Window over event_id is exact; approx_count_distinct is NOT.
# ---------------------------------------------------------------------------------------------
earliest_first = Window.partitionBy("event_id").orderBy(F.col("event_ts").asc())
deduped = (clean.withColumn("rn", F.row_number().over(earliest_first))
                .filter(F.col("rn") == 1)
                .drop("rn"))
print(f"[etl] removed {clean.count() - deduped.count()} duplicate events")

# ---------------------------------------------------------------------------------------------
# 4. Lay the data out for the readers: one partition per event_date, few large files per partition.
#    repartition by the partition column so each Spark task writes into one date folder.
# ---------------------------------------------------------------------------------------------
final = (deduped.select("event_id", "event_ts", "user_id", "session_id", "event_type", "page",
                        "referrer", "user_agent", "country", "device", "value", "event_date")
                .repartition(F.col("event_date")))

# ---------------------------------------------------------------------------------------------
# 5. Write Parquet and update the catalog in the same step. enableUpdateCatalog registers the table
#    on the first run and adds new event_date partitions on every run, so Athena, Spectrum and
#    QuickSight see the data as soon as the job commits. glueparquet is the optimised Parquet writer
#    that also computes the schema for the catalog.
# ---------------------------------------------------------------------------------------------
sink = glue.getSink(
    connection_type="s3",
    path=args["target_path"],
    enableUpdateCatalog=True,
    updateBehavior="UPDATE_IN_DATABASE",
    partitionKeys=["event_date"],
    transformation_ctx="curated_sink",
)
sink.setCatalogInfo(catalogDatabase=args["target_database"], catalogTableName=args["target_table"])
sink.setFormat("glueparquet", compression="snappy")
sink.writeFrame(DynamicFrame.fromDF(final, glue, "curated"))
print(f"[etl] wrote {final.count()} curated records to {args['target_path']}")

# Commit moves the bookmark forward. If anything above raised, the bookmark stays put and the next
# run reprocesses the same partitions: the job is safe to retry.
job.commit()
