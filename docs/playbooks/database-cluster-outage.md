# Playbook: database cluster outage

`Dimensions: database, storage, compute, application` · `Long-term fix: patterns 01, 12, 13, 14, 15, 24` · Back to the [playbook index](README.md).

## Symptom

The database cluster is down or unusable: connections time out, the application returns errors on
every page that touches data, or the primary has failed and the failover did not restore service.

## What is really being asked

Can you restore service quickly and safely (did the failover work? if not, why?), find the root cause
with metrics and logs rather than guesswork, and change the architecture and the operations so that
this class of outage cannot repeat? You are also expected to explain the difference between high
availability and disaster recovery and to place the failure on the RTO/RPO map.

## Data to collect first

```bash
DB=my-project-prod-mysql   # RDS instance id, or the cluster id for Aurora

# What does RDS say happened? Events tell you about failover, storage, maintenance, parameter changes
aws rds describe-events --source-identifier $DB --source-type db-instance --duration 720 \
  --query 'Events[].[Date,Message]' --output table

# Current state and configuration
aws rds describe-db-instances --db-instance-identifier $DB \
  --query 'DBInstances[0].[DBInstanceStatus,MultiAZ,AvailabilityZone,SecondaryAvailabilityZone,DBInstanceClass,AllocatedStorage,StorageType,Iops,Engine,EngineVersion]'
aws rds describe-db-clusters --db-cluster-identifier my-cluster \
  --query 'DBClusters[0].[Status,DBClusterMembers[*].[DBInstanceIdentifier,IsClusterWriter],GlobalWriteForwardingStatus]'

# Metrics around the incident
for m in CPUUtilization FreeableMemory FreeStorageSpace DatabaseConnections ReadLatency WriteLatency \
         DiskQueueDepth BurstBalance ReplicaLag SwapUsage; do
  aws cloudwatch get-metric-statistics --namespace AWS/RDS --metric-name $m \
    --dimensions Name=DBInstanceIdentifier,Value=$DB --statistics Average Maximum --period 60 \
    --start-time "$(date -u -v-2H +%FT%TZ)" --end-time "$(date -u +%FT%TZ)" \
    --query 'Datapoints|sort_by(@,&Timestamp)[-10:].[Timestamp,Maximum]' --output text | tail -3
done

# Logs: error log and slow query log (exported to CloudWatch Logs)
aws logs tail /aws/rds/instance/$DB/error --since 2h | egrep -i 'crash|abort|deadlock|too many|disk full|shutdown|recovery'
aws logs start-query --log-group-name /aws/rds/instance/$DB/slowquery --start-time $(date -u -v-3H +%s) --end-time $(date -u +%s) \
  --query-string 'parse @message /Query_time: (?<qt>[\d.]+).*Lock_time: (?<lt>[\d.]+).*Rows_examined: (?<rows>\d+)/ | stats count(), max(qt), max(lt), avg(rows) by bin(5m)'

# Performance Insights: top waits and SQL at the time (also in the console)
aws pi get-resource-metrics --service-type RDS --identifier db-ABCDEFGHIJKLMNOP --metric-queries '[{"Metric":"db.load.avg","GroupBy":{"Group":"db.wait_event"}}]' \
  --start-time "$(date -u -v-2H +%FT%TZ)" --end-time "$(date -u +%FT%TZ)" --period-in-seconds 60

# Did anyone change anything? Parameter groups, instance class, security groups, deletions
aws cloudtrail lookup-events --lookup-attributes AttributeKey=ResourceName,AttributeValue=$DB --max-results 20 \
  --query 'Events[].[EventTime,EventName,Username]' --output table

# From the application host: is the endpoint resolving to the new primary, and is the port open?
dig +short $DB.abcdefgh.us-east-1.rds.amazonaws.com
nc -zv -w 3 $DB.abcdefgh.us-east-1.rds.amazonaws.com 3306
```

For Aurora also look at `AuroraReplicaLag`, `VolumeBytesUsed`, `EngineUptime`, and for Global
Database `AuroraGlobalDBReplicationLag` and `AuroraGlobalDBRPOLag`.

## Dimensions to check

| Dimension | Check | Signal |
|---|---|---|
| Network | Endpoint DNS points to the current primary; security group and NACL unchanged; subnet route intact | Application still connecting to the old IP (cached DNS); REJECT in flow logs |
| Compute (database host) | CPU pegged, memory exhausted, swap in use, burstable class out of credits | `CPUUtilization` 100%; `FreeableMemory` near 0; `SwapUsage` rising |
| Storage | Disk full, IOPS ceiling, burst credits gone, queue depth high | `FreeStorageSpace` 0; `DiskQueueDepth` high; `BurstBalance` 0 |
| Database | Connection limit reached, long transactions and locks, crash and recovery, replication broken, parameter change requiring reboot, engine bug | `DatabaseConnections` at `max_connections`; deadlocks in error log; `ReplicaLag` growing |
| Operating system (managed) | Maintenance window applied, forced reboot for a patch, underlying host failure | RDS event "Multi-AZ failover started" or "DB instance restarted" |
| Application | Connection storm at startup, no reconnect logic, cached DNS, no timeouts, batch job at peak, deploy with a bad migration | Errors persist after the database is healthy; connections spike after each app restart |

**Did failover work?** In Multi-AZ RDS the standby becomes primary in 60-120 s and the endpoint name
stays the same but resolves to a new IP. If the application kept failing after that, the usual reasons
are: the JVM or driver cached the DNS answer (set the DNS cache TTL to 30 s or less), the connection
pool kept dead connections (enable validation on borrow), or the application had no retry logic. In
Aurora, a reader is promoted in under 30 s; the reader endpoint may briefly include the new writer.
If there was no standby (single-AZ instance), there was no failover to work, and the outage lasted as
long as the host repair or the restore.

## Likely root causes

| Cause | Confirm | Fix |
|---|---|---|
| Storage full | `FreeStorageSpace` at 0; error log "disk full" | Increase storage now; enable storage autoscaling; alarm at 10% |
| Connection exhaustion | `DatabaseConnections` at max; "Too many connections" | RDS Proxy; fix pool sizes; see [database connection errors](database-connection-errors.md) |
| Runaway query or lock pile-up | Performance Insights shows one SQL with lock waits; `InnoDB` history list growing | Kill the session; add index; move reporting to a replica |
| Underlying host or AZ failure | RDS event "failover started/completed" | Multi-AZ did its job; fix application reconnect if impact lasted longer than the failover |
| Maintenance reboot at a bad time | Event "applying modification/patch" | Set the maintenance window; prod uses Multi-AZ so patching fails over first |
| Parameter change requiring reboot applied immediately | CloudTrail `ModifyDBInstance` with `ApplyImmediately` | Change process; apply in maintenance window |
| Undersized instance or burst credits exhausted | CPU 100% or `CPUCreditBalance` 0 | Larger or non-burstable class; cache and replicas |
| Replication broken (replica-based read path) | `ReplicaLag` -1 or huge; replica errors | Recreate replica; move reads back temporarily |
| Bad migration or deploy | Timing matches a deploy; DDL on a huge table | Roll back; online schema change tools; test migrations on a clone |
| Accidental deletion or modification | CloudTrail `DeleteDBInstance`, `ModifyDBInstance` | Restore from PITR or snapshot; enable deletion protection; SCPs |

## Short-term mitigation

1. If the primary is unhealthy and Multi-AZ, force a failover: `aws rds reboot-db-instance
   --db-instance-identifier $DB --force-failover`. For Aurora: `aws rds failover-db-cluster`.
2. If storage is full, increase allocated storage (online) and delete what can be deleted (binary logs
   retention, temporary tables).
3. If connections are exhausted, kill idle sessions and restart the application tier in waves; put RDS
   Proxy in front as soon as possible.
4. If a query is the cause, kill it (`CALL mysql.rds_kill(id)`; `SELECT pg_terminate_backend(pid)`).
5. If data is corrupted or deleted, restore to a point in time to a new instance, verify, and repoint.
6. If the instance is gone, restore the latest automated backup or snapshot; measure the RPO.
7. Communicate: impact, what is known, next update time (see the [incident communication section](README.md#communication-during-an-incident)).

## Long-term architecture fix

* **High availability:** Multi-AZ with automatic failover, storage autoscaling, deletion protection,
  maintenance windows, and application reconnect logic with short DNS caching. This is the
  [three-tier web app](../../patterns/01-three-tier-web-app/) data tier.
* **Offload the primary:** ElastiCache cache-aside, read replicas for reports, RDS Proxy for
  connection pooling and faster failover: [caching strategies](../../patterns/24-caching-strategies/).
* **Aurora** for faster failover (seconds), shared-storage readers with millisecond lag, and Global
  Database for cross-Region recovery.
* **Disaster recovery by objective:** HA covers an AZ; DR covers a Region or a logical disaster.
  Backups with PITR copied cross-account and cross-Region
  ([backup and restore](../../patterns/12-dr-backup-restore/)), a replicated database with compute
  off ([pilot light](../../patterns/13-dr-pilot-light/)), a scaled-down live copy
  ([warm standby](../../patterns/14-dr-warm-standby/)), or two active Regions
  ([multi-Region active-active](../../patterns/15-multi-region-active-active/)). See the
  [disaster recovery guide](../decision-guides/disaster-recovery.md).
* **Change management:** migrations tested on a restored clone; parameter changes through
  CloudFormation in maintenance windows; canary deployments.

## Automation and monitoring to add

* Alarms: `FreeStorageSpace` < 10% and < 5 GiB; `DatabaseConnections` > 80% of max; `CPUUtilization`
  > 80% for 15 min; `FreeableMemory` < 5% of instance memory; `ReadLatency`/`WriteLatency` > 20 ms;
  `ReplicaLag` > 30 s; `DiskQueueDepth` > 10; `BurstBalance` < 20%.
* RDS event subscriptions (failover, failure, low storage, maintenance) to the alarm topic.
* Performance Insights enabled with 7-day retention minimum; weekly top-SQL review.
* Error and slow query logs exported to CloudWatch Logs with metric filters for "Too many
  connections", "deadlock", "disk full".
* A scheduled failover test in staging every quarter (`--force-failover`) that measures how long the
  application takes to recover, not just the database.
* AWS Backup restore testing monthly; record the restore time (this is your real RTO for logical
  disasters).
* Deletion protection and an SCP denying `rds:DeleteDBInstance` without a snapshot in production.

## Level-of-depth notes

* **Basic:** Restarts the database, hopes it comes back.
* **Solid:** Reads RDS events and metrics, finds storage, connections or a runaway query, mitigates,
  verifies the failover, and adds alarms.
* **Expert:** Explains why the application kept failing after a successful failover (DNS caching,
  pools, no retries), distinguishes HA from DR and places the incident on the RTO/RPO map, proposes
  Multi-AZ plus caching, replicas, RDS Proxy or Aurora, chooses a DR strategy by objective, and adds
  scheduled failover and restore tests so the recovery path is proven rather than assumed.
