# Playbook: storage I/O bottleneck and tiered storage design

`Dimensions: storage, compute, database` · `Long-term fix: patterns 01, 10, 22` · Back to the [playbook index](README.md).

## Symptom

Either a live system where latency climbs while CPU stays low and the disk queue grows, or a new
workload where the team worries about I/O bottlenecks and asks how to pick the right storage for each
kind of data.

## What is really being asked

Can you characterise the I/O pattern (IOPS, throughput, latency, block size, random or sequential,
read or write, durability, retention), measure it instead of guessing, match each temperature of data
to the storage that fits it, and keep validating as the pattern changes over weeks and seasons?

## Data to collect first

### Live system

```bash
# Is it really I/O? iowait, blocked processes, device saturation
vmstat 1 10                       # b (blocked), wa (iowait)
iostat -xz 1 10                   # per device: r/s w/s rkB/s wkB/s aqu-sz await r_await w_await %util
# await well above the volume's expected latency (gp3 ~1-3 ms, io2 <1 ms) with %util near 100 = saturated
sudo iotop -oPa                   # which process does the I/O
df -h; df -i                      # full disk or inode exhaustion masquerading as slowness
cat /sys/block/nvme1n1/queue/nr_requests   # queue depth available to the device

# EBS metrics for the volume
VOL=vol-0123456789abcdef0
for m in VolumeReadOps VolumeWriteOps VolumeReadBytes VolumeWriteBytes VolumeQueueLength VolumeTotalReadTime VolumeTotalWriteTime BurstBalance; do
  aws cloudwatch get-metric-statistics --namespace AWS/EBS --metric-name $m --dimensions Name=VolumeId,Value=$VOL \
    --statistics Average Maximum --period 300 --start-time "$(date -u -v-3H +%FT%TZ)" --end-time "$(date -u +%FT%TZ)" \
    --query 'Datapoints|sort_by(@,&Timestamp)[-1]'
done
# IOPS = (ReadOps + WriteOps) / period seconds; latency = TotalReadTime / ReadOps
aws ec2 describe-volumes --volume-ids $VOL --query 'Volumes[0].[VolumeType,Size,Iops,Throughput]'

# Is the instance the ceiling rather than the volume? (Nitro instances)
aws cloudwatch get-metric-statistics --namespace AWS/EC2 --metric-name EBSIOBalance% \
  --dimensions Name=InstanceId,Value=i-0123456789abcdef0 --statistics Minimum --period 300 \
  --start-time "$(date -u -v-3H +%FT%TZ)" --end-time "$(date -u +%FT%TZ)"
# also EBSByteBalance%; and the instance type's max EBS IOPS/throughput in the instance types table

# EFS
aws cloudwatch get-metric-statistics --namespace AWS/EFS --metric-name PercentIOLimit \
  --dimensions Name=FileSystemId,Value=fs-0123456789abcdef0 --statistics Maximum --period 300 \
  --start-time "$(date -u -v-3H +%FT%TZ)" --end-time "$(date -u +%FT%TZ)"
# also BurstCreditBalance (Bursting mode), MeteredIOBytes, TotalIOBytes

# RDS storage
# ReadIOPS, WriteIOPS, ReadLatency, WriteLatency, DiskQueueDepth, BurstBalance (gp2), FreeStorageSpace
```

### New workload

Run `fio` against the candidate storage with a profile that matches the application:

```bash
# Database-like: 4 KiB random, 70/30 read/write, deep queue
fio --name=db --rw=randrw --rwmixread=70 --bs=4k --iodepth=32 --numjobs=8 --direct=1 \
    --size=20G --runtime=120 --time_based --group_reporting --filename=/data/fio.test
# Log or stream-like: 1 MiB sequential writes
fio --name=seq --rw=write --bs=1m --iodepth=8 --numjobs=2 --direct=1 \
    --size=20G --runtime=120 --time_based --group_reporting --filename=/data/fio.test
# Read: IOPS, BW, and clat percentiles (p99 is the number users feel)
```

Compare the result to the volume's provisioned numbers and the instance's EBS limits. If `fio` cannot
reach the provisioned IOPS with a deep queue, the instance type or the filesystem is the ceiling.

## Dimensions to check

| Dimension | Check | Signal |
|---|---|---|
| Network | EFS and EBS are network storage; instance network allowance and cross-AZ mount targets matter | ENA allowance exceeded; EFS mount in another AZ |
| Compute | Instance EBS bandwidth limit; too few vCPUs for the I/O threads | `EBSIOBalance%` dropping; `%sy` high |
| Storage | Volume type, burst balance, provisioned IOPS vs used, queue length, throughput vs limit, filesystem and mount options | `BurstBalance` at zero; `VolumeQueueLength` high; `await` high |
| Database | Buffer pool too small so every read goes to disk; checkpoint storms; missing indexes causing scans | `ReadIOPS` proportional to queries; low buffer hit ratio |
| Operating system | I/O scheduler, readahead, `noatime`, huge log writes, swap on the same device | `iotop` shows kernel threads or the logger |
| Application | Synchronous fsync per write, tiny unbatched writes, reading whole files for small lookups, temporary files on the data volume | Write IOPS very high with low throughput (small blocks) |

## Likely root causes

| Cause | Confirm | Fix |
|---|---|---|
| gp2 burst credits exhausted | `BurstBalance` falls to 0 at peak; latency spikes then | Migrate to gp3 (online) and set IOPS |
| Volume IOPS or throughput ceiling | Used IOPS equals provisioned; queue length high | Raise gp3 IOPS/throughput or move to io2 Block Express |
| Instance EBS ceiling | `EBSIOBalance%`/`EBSByteBalance%` at 0 while volume metrics look fine | Larger or EBS-optimised instance; spread over volumes on more instances |
| Wrong volume type for the pattern | st1/sc1 with random I/O; gp3 with sequential multi-GB/s scans | Match type to pattern (table below) |
| EFS throughput mode | Bursting credits exhausted or provisioned MB/s too low | Elastic throughput; or higher provisioned |
| Database buffer pool undersized | Hit ratio < 95%; `ReadIOPS` grows with data size | Larger instance class (memory); cache; indexes |
| Small synchronous writes | Thousands of write IOPS at a few KB each | Batch and group commit; larger blocks; write-behind |
| Disk or inodes full | `df -h`/`df -i` at 100% | Clean up; lifecycle; larger volume; separate log volume |
| Hot data on cold storage | Analysts read Glacier-tiered data; retrieval delays and fees | Re-tier; Intelligent-Tiering |

## Short-term mitigation

1. Modify the volume online: gp2 to gp3, raise IOPS and throughput (no downtime; one modification per
   six hours per volume).
2. Move logs or temporary files to a separate volume; free space.
3. For EFS, switch to Elastic throughput.
4. Add memory to the database (larger class) so more reads hit the buffer pool.
5. Throttle or reschedule the batch job competing for I/O.

## Long-term architecture fix: tiered storage design

Design storage by temperature, then automate movement between tiers:

| Tier | Access pattern | Storage choice | Retention and movement |
|---|---|---|---|
| Hot | Random, latency-sensitive, working set | Instance store (with replication) or io2 Block Express for the busiest databases; gp3 with provisioned IOPS for most; ElastiCache for the hottest keys; S3 Express One Zone for hot objects | Days to months; keep small |
| Warm | Occasional reads, batch, sequential | gp3 or st1 volumes; EFS Infrequent Access; S3 Standard-IA or Intelligent-Tiering | Months; lifecycle rules move it here after 30-90 days |
| Cold | Rare reads, must keep | S3 Glacier Instant or Flexible Retrieval; EFS Archive | Years; lifecycle after 90-180 days |
| Archive | Compliance | S3 Glacier Deep Archive with Object Lock | Years to decades; expire when the requirement ends |

Steps: (1) inventory data sets and label each with IOPS, throughput, latency, durability, retention and
growth; (2) map each to a tier; (3) implement lifecycle automation (S3 lifecycle, EFS lifecycle,
Intelligent-Tiering, Data Lifecycle Manager for snapshots); (4) put the metrics above on a dashboard and
revisit monthly and before seasonal peaks. Access patterns drift; a tier that is right today may be
wrong at month end.

Patterns: [data lake and analytics](../../patterns/10-data-lake-analytics/) (S3 tiers and columnar
formats), [three-tier web app](../../patterns/01-three-tier-web-app/) (gp3 for RDS, S3 for assets),
[cost optimization](../../patterns/22-cost-optimization/) (idle volume and snapshot cleanup). The
[storage decision guide](../decision-guides/storage.md) has the full volume and class tables.

## Automation and monitoring to add

* Alarms: `BurstBalance` < 20% (gp2, st1, sc1, RDS gp2); `VolumeQueueLength` > number of vCPUs;
  computed latency > 10 ms (metric math on `VolumeTotalReadTime / VolumeReadOps`);
  `EBSIOBalance%` < 20%; EFS `PercentIOLimit` > 80% and `BurstCreditBalance` falling;
  RDS `DiskQueueDepth` > 10, `FreeStorageSpace` < 10%.
* CloudWatch agent `diskio` and `disk` metrics per instance (`io_time`, `iops_in_progress`,
  `used_percent`, `inodes_free`).
* Compute Optimizer EBS recommendations reviewed monthly; Trusted Advisor idle volumes.
* S3 Storage Lens dashboards for class distribution and never-read data; lifecycle rules in the
  templates, not the console.
* A recurring `fio` baseline in staging after major changes, with results stored for comparison.

## Level-of-depth notes

* **Basic:** "Buy faster disks."
* **Solid:** Measures with `iostat`, `vmstat` and EBS metrics, distinguishes IOPS, throughput and
  latency, finds burst exhaustion or a volume or instance ceiling, and fixes the type and size.
* **Expert:** Runs `fio` profiles that match the application, understands instance-level EBS limits
  and queue depth, designs hot/warm/cold/archive tiers with lifecycle automation and cost awareness
  (retrieval fees, minimum durations), and sets up the monitoring and periodic re-validation that
  keeps the design honest as access patterns change.
