# Playbook: the website gets slower every month

`Dimensions: all` · `Long-term fix: patterns 01, 24, 04` · Back to the [playbook index](README.md).

## Symptom

You inherit a web application: two web servers behind a load balancer and a single database server.
The owner says it loads more slowly every month. Nobody has changed the code recently. Traffic has
grown a little. Nobody knows where the time goes.

## What is really being asked

Not "which service would you buy?" but: can you find where the time is spent, layer by layer, prove it
with data, relieve it now, and then change the architecture so the site stops degrading as it grows?
The two-tier layout has three structural problems (a single database that is both a bottleneck and a
single point of failure, stateful web servers that cannot be replaced freely, and no caching anywhere),
and the diagnosis should end by naming them.

## Data to collect first

Measure where the time goes before guessing.

```bash
# 1. End-to-end timing from outside: DNS, TCP, TLS, first byte, total
curl -s -o /dev/null -w 'dns %{time_namelookup}s  tcp %{time_connect}s  tls %{time_appconnect}s  ttfb %{time_starttransfer}s  total %{time_total}s  size %{size_download}B\n' https://www.example.com/

# 2. Load balancer view: latency and errors over the last 30 days vs 6 months ago
aws cloudwatch get-metric-statistics --namespace AWS/ApplicationELB \
  --metric-name TargetResponseTime --dimensions Name=LoadBalancer,Value=app/my-alb/abc123 \
  --statistics p50 p99 --period 86400 --start-time 2025-01-01T00:00:00Z --end-time 2025-07-01T00:00:00Z

# 3. Database: CPU, connections, latency, IOPS, storage headroom
for m in CPUUtilization DatabaseConnections ReadLatency WriteLatency ReadIOPS WriteIOPS FreeStorageSpace FreeableMemory; do
  aws cloudwatch get-metric-statistics --namespace AWS/RDS --metric-name $m \
    --dimensions Name=DBInstanceIdentifier,Value=mydb --statistics Average Maximum --period 3600 \
    --start-time "$(date -u -v-7d +%FT%TZ)" --end-time "$(date -u +%FT%TZ)" --query 'Datapoints|sort_by(@,&Timestamp)[-3:]'
done

# 4. Slow query log (RDS MySQL, exported to CloudWatch Logs)
aws logs start-query --log-group-name /aws/rds/instance/mydb/slowquery \
  --start-time $(date -u -v-1d +%s) --end-time $(date -u +%s) \
  --query-string 'parse @message /Query_time: (?<qt>[\d.]+).*Rows_examined: (?<rows>\d+)/ | stats count(), avg(qt), max(qt), avg(rows) by bin(1h)'

# 5. On each web server (Linux)
uptime; nproc                                # load average vs cores
vmstat 1 5                                   # r (run queue), b (blocked), si/so (swap), wa (iowait)
iostat -x 1 5                                # await, %util per device
free -m; ss -s; ss -tan state established | wc -l
sudo tail -n 200 /var/log/nginx/access.log | awk '{print $NF}' | sort -n | tail  # upstream response times if logged
```

Also pull: the Auto Scaling or instance history (are these the same two instances since 2019?), the
database instance class and storage type (gp2 running out of burst?), table sizes and index usage,
application logs for the slowest endpoints, and whether sessions are stored on the web servers.

## Dimensions to check

| Dimension | Questions | Signals of a problem |
|---|---|---|
| Network | Is DNS slow? TLS handshake slow (no session resumption, large chains)? Is the load balancer healthy in all AZs? Are static assets served from the origin across the internet? | `time_namelookup` or `time_appconnect` over 100 ms; `HTTPCode_ELB_5XX`; large `ProcessedBytes` from origin |
| Compute | Are the two servers saturated? Burstable instance out of CPU credits? Load average above core count? | `CPUUtilization` over 70%; `CPUCreditBalance` at zero; run queue over cores |
| Storage | Is the database volume out of burst credits or IOPS-bound? Are logs filling the disk? | `BurstBalance` near zero; `VolumeQueueLength` over 1 per vCPU; `df -h` over 85% |
| Database | Growing table scans, missing indexes, connection count near the limit, lock waits, storage full, no read offloading | `ReadIOPS` growing with data size; slow query log full of `Rows_examined` in the millions; `DatabaseConnections` near `max_connections` |
| Operating system | Swap in use, OOM kills, out-of-date kernel, cron jobs (backups, log rotation) at peak time | `si/so` non-zero; `dmesg` OOM messages; spikes at fixed times |
| Application | N+1 queries, no query cache, sessions on local disk, synchronous calls to third parties, large uncompressed responses, no HTTP caching headers | p99 much higher than p50; `Rows_examined` far above `Rows_sent`; `size_download` large; no `Cache-Control` |

The typical finding for this scenario: the database is the bottleneck. Data grew, queries that were
fast on small tables now scan millions of rows, the single instance serves every read and write, and
nothing is cached.

## Likely root causes

| Cause | How to confirm | Fix |
|---|---|---|
| Missing indexes or queries that scan growing tables | Slow query log `Rows_examined` far above `Rows_sent`; `EXPLAIN` shows full scans; Performance Insights top SQL | Add indexes; rewrite the query; archive old rows |
| Database instance undersized for current data | `CPUUtilization` high, `FreeableMemory` low, buffer pool hit ratio falling | Scale the instance class (short term); add cache and replicas (long term) |
| gp2 storage out of burst credits | `BurstBalance` at zero during peaks; `ReadLatency` spikes | Move to gp3 with provisioned IOPS |
| Connection exhaustion or a leak | `DatabaseConnections` at the limit; application errors | Fix pool sizing; RDS Proxy |
| All reads hit the single database | No cache, no replica; read/write ratio 10:1 in the logs | ElastiCache cache-aside; read replica |
| Static assets served by the web servers | Access logs dominated by `.js`, `.css`, `.png`; high `ProcessedBytes` | S3 and CloudFront |
| Sessions stored on the web servers | Files in `/var/lib/php/sessions` or equivalent; sticky sessions on the LB | Session store in ElastiCache |
| No compression, no caching headers | Response sizes; missing `Content-Encoding` and `Cache-Control` | Enable compression at CloudFront and the web server; set cache headers |
| Scheduled jobs on the database at peak | Latency spikes at fixed times | Move to a replica or off-peak |

## Short-term mitigation

1. Add the missing indexes found in the slow query log (the most common single fix; minutes to hours).
2. Scale the database instance one size up and move gp2 to gp3 (a short maintenance window or none
   with Multi-AZ).
3. Enable compression and set `Cache-Control` headers on static responses.
4. Move scheduled jobs off peak.
5. If the web servers are saturated, add a third behind the load balancer.

## Long-term architecture fix

Move from two tiers to the [three-tier web app](../../patterns/01-three-tier-web-app/):

* Static assets to S3 served by CloudFront (removes bytes and connections from the origin; see the
  [static website with CDN](../../patterns/04-static-website-cdn/) pattern for the pure version).
* Web servers made stateless (sessions in ElastiCache) and placed in an Auto Scaling group across two
  or three AZs behind an ALB with health checks.
* Cache-aside with ElastiCache for the top queries and rendered fragments; a hit ratio above 80% removes
  most reads from the database. See [caching strategies](../../patterns/24-caching-strategies/).
* Database to Multi-AZ (removes the single point of failure) with a read replica for reports and heavy
  reads; RDS Proxy for connection pooling; gp3 storage.
* Observability layer: alarms on database latency, connections, burst balance, p99 latency, plus a
  dashboard ordered by tier, so the next degradation is visible in weeks rather than months.

If writes remain the bottleneck after caching and replicas, the next steps are Aurora (faster failover,
15 low-lag readers) and eventually sharding by tenant; see the
[databases decision guide](../decision-guides/databases.md).

## Automation and monitoring to add

* Alarms: RDS `CPUUtilization` > 80% for 15 min; `DatabaseConnections` > 80% of `max_connections`;
  `ReadLatency`/`WriteLatency` > 20 ms; `BurstBalance` < 20%; `FreeStorageSpace` < 10%; ALB
  `TargetResponseTime` p99 > target; `HTTPCode_Target_5XX_Count` > threshold.
* Performance Insights on the database with a weekly review of top SQL.
* Slow query log exported to CloudWatch Logs with a Logs Insights query saved for `Rows_examined`.
* A Synthetics canary that loads the home page and one transaction every five minutes and records
  timing; alarm on duration trend, not just failure.
* A dashboard with p50/p99 latency, database latency, cache hit ratio, connections and IOPS on one
  screen. The [observability stack](../../patterns/21-observability-stack/) pattern has the template.
* Monthly capacity review: data growth, query plan drift (Performance Insights), instance right-sizing.

## Level-of-depth notes

* **Basic:** "Add a bigger server or a bigger database." One dimension, no data.
* **Solid:** Collects latency per layer, checks network, compute, storage, database, OS and
  application against a baseline, finds the slow queries and the missing cache, fixes indexes and
  resizes storage, and proposes moving static content to a CDN.
* **Expert:** Everything above, plus names the structural causes (single database as bottleneck and
  single point of failure, stateful web tier, no caching), proposes the three-tier architecture with
  caching, read replicas, Auto Scaling and Multi-AZ, quantifies the expected effect (cache hit ratio,
  bytes removed from origin), and adds the alarms and dashboards that turn a monthly complaint into a
  weekly metric.
