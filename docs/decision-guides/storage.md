# Decision guide: storage on AWS

`Related patterns: 04, 10, 12, 22` · `Related pillars: Performance Efficiency, Cost Optimization, Sustainability, Reliability`

This guide covers the three storage families on AWS (object, block, file), how to pick between them,
how to tier data by temperature, how to size block storage from measured IOPS and throughput, and
where the money goes (storage classes, retrieval, data transfer). It ends with a tiered-storage design
method for workloads that worry about I/O bottlenecks.

## 1. Three families

| Family | Service | Access model | Attaches to | Typical use |
|---|---|---|---|---|
| Object | Amazon S3 | HTTP API: PUT/GET whole objects by key; no in-place edits | Anything that can call an API | Static assets, backups, data lakes, media, logs, archives |
| Block | Amazon EBS, instance store | Raw block device formatted with a filesystem | One EC2 instance (EBS Multi-Attach for io1/io2 clusters) | Boot volumes, databases, anything needing a local filesystem |
| File | Amazon EFS, Amazon FSx | Network filesystem (NFS, SMB, Lustre) | Many instances, containers, Lambda at once | Shared content, home directories, HPC scratch, lift-and-shift Windows shares |

### S3 versus EBS versus EFS

```mermaid
flowchart TD
    A[How will the data be accessed?] --> B{Whole objects over an API, by key, from anywhere?}
    B -->|Yes| S3[Amazon S3]
    B -->|No| C{Needs a POSIX or SMB filesystem?}
    C -->|No| EBS[Amazon EBS attached to one instance]
    C -->|Yes| D{Shared by many instances or containers at once?}
    D -->|No| EBS
    D -->|Yes| E{Linux NFS, elastic, serverless?}
    E -->|Yes| EFS[Amazon EFS]
    E -->|No| F{Windows SMB and Active Directory?}
    F -->|Yes| FSXW[FSx for Windows File Server]
    F -->|No| G{HPC or ML scratch with very high throughput, linked to S3?}
    G -->|Yes| FSXL[FSx for Lustre]
    G -->|No| H{NetApp features: snapshots, SnapMirror, multi-protocol?}
    H -->|Yes| FSXO[FSx for NetApp ONTAP]
    H -->|No| FSXZ[FSx for OpenZFS]
```

Rules of thumb: if the application can be changed to use the S3 API, S3 wins on durability, cost and
scalability. EBS is the default for a single instance and for databases. EFS is the default for shared
Linux files. FSx is for specific filesystem semantics or performance profiles.

## 2. Amazon S3

S3 stores objects in buckets with eleven nines of durability, replicated across at least three AZs
(except the One Zone classes). It scales to any number of objects and to very high request rates per
prefix (3,500 PUT and 5,500 GET per second per prefix, and prefixes scale out automatically).

### Storage classes

| Class | For | Availability | Minimum duration | Retrieval | Relative cost per GB |
|---|---|---|---|---|---|
| S3 Standard | Frequently accessed data | 99.99% | None | Immediate | 1.0x (reference) |
| S3 Intelligent-Tiering | Unknown or changing access patterns | 99.9% | None | Immediate (archive tiers optional) | Standard price with a small monitoring fee; moves objects automatically |
| S3 Standard-IA | Infrequent access, still needs milliseconds | 99.9% | 30 days | Immediate, per-GB retrieval fee | about 0.55x storage plus retrieval |
| S3 One Zone-IA | Reproducible infrequent data | 99.5% (one AZ) | 30 days | Immediate, per-GB fee | about 0.4x |
| S3 Express One Zone | Very hot data needing single-digit ms latency | One AZ | None | Immediate | Higher storage, much lower request cost |
| S3 Glacier Instant Retrieval | Archive accessed about once a quarter | 99.9% | 90 days | Milliseconds, per-GB fee | about 0.18x |
| S3 Glacier Flexible Retrieval | Archive accessed once or twice a year | 99.99% after restore | 90 days | Expedited 1-5 min, Standard 3-5 h, Bulk 5-12 h (free) | about 0.16x |
| S3 Glacier Deep Archive | Compliance archive, rarely if ever read | 99.99% after restore | 180 days | Standard 12 h, Bulk 48 h | about 0.04x |

Prices are relative and indicative for `us-east-1`; check the pricing page. Retrieval fees and
minimum durations are where Glacier surprises people: moving data into Deep Archive and reading it back
next week costs more than leaving it in Standard.

### Lifecycle and protection

* **Lifecycle rules** transition objects between classes after N days and expire them (including
  noncurrent versions and incomplete multipart uploads, which otherwise cost money forever).
* **Intelligent-Tiering** is the safe default when you do not know the access pattern: it moves each
  object between frequent, infrequent and archive-instant tiers based on access, with no retrieval fees.
* **Versioning** keeps every version of an object; combine with lifecycle expiry of noncurrent versions.
* **Object Lock** (WORM) prevents deletion for a retention period; use it for backups and compliance.
* **Replication** (same-Region or cross-Region) copies objects to another bucket, optionally another
  account, for DR or latency. Replication Time Control gives a 15-minute SLA.
* **Block Public Access** at account level, `BucketOwnerEnforced` ownership, TLS-only bucket policies,
  SSE-KMS with a customer-managed key, access through CloudFront Origin Access Control only.
* **S3 Storage Lens** shows where the bytes are by class, bucket and prefix, and what is never read.

Patterns: [static website with CDN](../../patterns/04-static-website-cdn/),
[data lake and analytics](../../patterns/10-data-lake-analytics/),
[DR: backup and restore](../../patterns/12-dr-backup-restore/).

## 3. Amazon EBS

EBS volumes are network-attached block devices, replicated within one AZ, snapshotted incrementally to
S3. Choose the type by IOPS, throughput and latency requirement, not by size.

| Type | Baseline | Max IOPS per volume | Max throughput | Latency | For |
|---|---|---|---|---|---|
| gp3 | 3,000 IOPS and 125 MB/s at any size; provision up to 16,000 IOPS and 1,000 MB/s independently | 16,000 | 1,000 MB/s | Single-digit ms | Default for almost everything: boot, app, small and medium databases |
| gp2 | 3 IOPS per GB, burst to 3,000 | 16,000 (at 5.3 TB) | 250 MB/s | Single-digit ms | Legacy; migrate to gp3 (about 20% cheaper, IOPS decoupled from size) |
| io2 Block Express | Provisioned IOPS, 500 IOPS per GB | 256,000 | 4,000 MB/s | Sub-millisecond | Large relational databases, SAP HANA, anything needing sustained high IOPS with 99.999% durability |
| st1 | Throughput optimised HDD, 40 MB/s per TB, burst | 500 | 500 MB/s | Higher | Sequential big-data scans, log processing |
| sc1 | Cold HDD, 12 MB/s per TB | 250 | 250 MB/s | Highest | Infrequently accessed sequential data |

Things that bite:

* **Burst balance.** gp2 and st1/sc1 accumulate burst credits; when `BurstBalance` hits zero, the
  volume drops to baseline and the database "suddenly" slows. gp3 has no burst mechanics.
* **Instance limits.** The instance type caps total EBS IOPS and throughput. A large io2 volume on a
  small instance is throttled by the instance (`EBSIOBalance%`, `EBSByteBalance%` metrics).
* **Queue depth.** Databases need parallel I/O to reach provisioned IOPS; a single-threaded `dd` will
  not.
* **Snapshots** are incremental and stored in S3; use Data Lifecycle Manager or AWS Backup to
  schedule and expire them, and Fast Snapshot Restore when restored volumes must be fast immediately.
* **Encryption** is per volume with a KMS key; enable encryption by default at account level.

**Instance store** is NVMe or SSD physically attached to the host: the highest IOPS and lowest latency
available, but the data is lost when the instance stops or fails. Use it for scratch, caches, replicated
databases that handle node loss themselves (Cassandra, Kafka on EC2), and never as the only copy.

## 4. Amazon EFS and Amazon FSx

**Amazon EFS** is serverless NFS for Linux: elastic capacity, Regional (Multi-AZ) or One Zone,
mounted by thousands of instances, containers (ECS, EKS) and Lambda functions at once. Storage classes:
Standard and Infrequent Access with lifecycle management, plus Archive. Throughput modes:

| Mode | How it works | For |
|---|---|---|
| Elastic | Scales throughput automatically with the workload; pay per GB transferred | Spiky or unknown throughput (default recommendation) |
| Provisioned | You set MB/s independent of size | Steady high throughput on a small filesystem |
| Bursting | Throughput scales with stored size (50 KB/s per GB baseline), with burst credits | Large filesystems with moderate throughput |

Performance modes: General Purpose (lowest latency, up to 250,000 read IOPS with Elastic) is right for
almost all cases; Max I/O is legacy for very high parallelism on One Zone.

**Amazon FSx** offers four managed filesystems:

| FSx flavour | Protocol | For |
|---|---|---|
| FSx for Windows File Server | SMB, Active Directory integration, DFS namespaces, shadow copies | Windows applications, user shares, lift and shift of file servers |
| FSx for Lustre | Lustre (POSIX), links to an S3 bucket as a lazy-loaded repository | HPC, ML training, media rendering: hundreds of GB/s and millions of IOPS on scratch or persistent deployments |
| FSx for NetApp ONTAP | NFS, SMB, iSCSI, multi-protocol on the same data; snapshots, SnapMirror, FlexClone, deduplication and compression | Enterprises standardised on NetApp; hybrid replication; workloads that want storage efficiency features |
| FSx for OpenZFS | NFS (v3-v4.2), snapshots, clones, compression | Latency-sensitive Linux workloads that want ZFS features; lift and shift from ZFS or other NAS |

## 5. Deduplication versus compression

**Compression** reduces the size of each piece of data by encoding it more efficiently (gzip, zstd,
Parquet's columnar encodings). **Deduplication** finds identical blocks or files (by hash) across the
whole store and keeps one copy with references. Compression helps everywhere; deduplication helps when
many copies of the same content exist (VM images, backups, shared documents). FSx for ONTAP does both
inline; S3 does neither natively (compress before upload and use columnar formats in the lake; rely on
lifecycle and versioning rules to avoid keeping needless copies).

## 6. Data transfer and hidden costs

| Charge | When | How to reduce |
|---|---|---|
| Data transfer out to the internet | Serving files or API responses from S3, EC2, ALB | Put CloudFront in front; CloudFront to origin is free and CloudFront egress is cheaper. |
| Cross-AZ transfer | EC2 in AZ-a reading EBS-backed services or EFS mounts in AZ-b; database replicas | Use EFS mount targets in every AZ; keep chatty services AZ-aware. |
| NAT gateway processing | Private instances talking to S3 or DynamoDB through NAT | S3 and DynamoDB gateway endpoints (free). |
| S3 requests | Millions of small PUT/GET | Batch small objects; use larger objects; Express One Zone for very hot request-heavy data. |
| S3 retrieval fees | Reading from IA and Glacier classes | Do not move data that will be read soon; use Intelligent-Tiering when unsure. |
| Minimum storage duration | Deleting IA/Glacier objects early | Lifecycle rules that only move objects after they are truly cold. |
| Cross-Region replication | Every replicated byte | Replicate only the prefixes DR needs; compress. |
| Snapshot storage | Old snapshots never deleted | Data Lifecycle Manager retention rules. |
| EBS provisioned but idle | Volumes attached to stopped instances, unattached volumes | Compute Optimizer and Trusted Advisor idle volume checks; delete or snapshot then delete. |

## 7. Backup

Every data store needs a backup that survives the failure it protects against:

* **EBS**: snapshots, incremental, cross-Region and cross-account copy; Data Lifecycle Manager or AWS
  Backup schedules.
* **EFS**: AWS Backup (automatic backups on by default for new filesystems); EFS replication to another
  Region for DR.
* **FSx**: daily automatic backups plus user-initiated; AWS Backup integration; ONTAP SnapMirror.
* **S3**: versioning plus lifecycle, Object Lock for immutability, replication to another account and
  Region, AWS Backup for S3 (continuous or periodic).
* **Central policy**: AWS Backup plans with vaults in a separate account (vault lock), cross-Region
  copy rules, and restore testing. See [DR: backup and restore](../../patterns/12-dr-backup-restore/)
  and the [disaster recovery guide](disaster-recovery.md).

## 8. Designing tiered storage for I/O-bound workloads

When a new workload raises concerns about I/O bottlenecks, do not guess the storage; measure the
access pattern and match each tier of data to the storage that fits it.

**Step 1: characterise the I/O.** For each data set, find out: peak and sustained IOPS; throughput
(MB/s); read/write ratio; block or object size; random or sequential; latency target; durability
requirement; retention; growth rate. For an existing system, read `iostat -x 1` (`r/s`, `w/s`,
`rkB/s`, `wkB/s`, `await`, `%util`) on Linux or PerfMon `PhysicalDisk` counters on Windows over a
representative week, including month-end or batch windows.

**Step 2: simulate before you buy.** `fio` is the standard tool. A random-read IOPS test that resembles
a database:

```bash
# 4 KiB random reads, 16 parallel jobs, queue depth 32, 60 s, direct I/O (bypasses page cache)
fio --name=randread --rw=randread --bs=4k --iodepth=32 --numjobs=16 --size=10G \
    --runtime=60 --time_based --direct=1 --group_reporting --filename=/data/fio.test

# Sequential throughput (large blocks), write side
fio --name=seqwrite --rw=write --bs=1m --iodepth=16 --numjobs=4 --size=10G \
    --runtime=60 --time_based --direct=1 --group_reporting --filename=/data/fio.test
```

Read `IOPS=`, `BW=` and the latency percentiles (`clat percentiles`). Compare against the volume's
provisioned numbers and the instance's EBS limits; if `fio` cannot reach the provisioned IOPS, the
instance type or queue depth is the ceiling, not the volume.

**Step 3: map temperature to storage.**

| Tier | Characteristics | Storage | Typical retention |
|---|---|---|---|
| Hot | Active working set, random access, latency-sensitive | Instance store (replicated) or io2 Block Express for databases; gp3 for most; ElastiCache for the hottest keys; S3 Express One Zone for hot objects | Days to months |
| Warm | Read occasionally, sequential or batch, latency tolerant | gp3 or st1 volumes; EFS Infrequent Access; S3 Standard-IA or Intelligent-Tiering | Months |
| Cold | Rarely read, must be kept | S3 Glacier Instant or Flexible Retrieval; EFS Archive | Years |
| Archive | Compliance only | S3 Glacier Deep Archive with Object Lock | Years to decades |

Move data between tiers automatically: S3 lifecycle rules, EFS lifecycle management, Intelligent-Tiering,
partitioned tables in the lake where old partitions live in colder classes.

**Step 4: monitor and revisit.** Put `VolumeReadOps`, `VolumeWriteOps`, `VolumeQueueLength`,
`BurstBalance` (gp2/st1/sc1), `EBSIOBalance%`, EFS `PercentIOLimit` and `MeteredIOBytes`, and S3
Storage Lens on a dashboard. Re-run the `fio` baseline after major changes. Access patterns drift
weekly (batch windows), monthly (closing) and seasonally (campaigns); a tier that was right in March
may be wrong in November.

The [storage I/O bottleneck playbook](../playbooks/storage-io-bottleneck.md) applies this method to a
live incident.

## 9. Common mistakes

* gp2 volumes sized at 1 TB to get 3,000 IOPS; gp3 gives that at 10 GB for less money.
* Database on a volume that can do 16,000 IOPS attached to an instance that can do 6,000.
* Static assets served from EBS-backed instances instead of S3 and CloudFront.
* Lifecycle rules moving data to Glacier after 30 days when analysts read it monthly (retrieval fees
  exceed the saving).
* Versioning on with no expiry of noncurrent versions; the bucket triples in size silently.
* Incomplete multipart uploads never aborted.
* EFS in Bursting mode on a small filesystem, out of burst credits by noon.
* Instance store holding the only copy of anything.
* Backups in the same account as production, deletable by the same credentials.
* Cross-Region replication of an entire log bucket for DR when only one prefix matters.

## 10. Related material

* Patterns: [04 static website with CDN](../../patterns/04-static-website-cdn/),
  [10 data lake and analytics](../../patterns/10-data-lake-analytics/),
  [12 DR: backup and restore](../../patterns/12-dr-backup-restore/),
  [22 cost optimization](../../patterns/22-cost-optimization/).
* Playbooks: [storage I/O bottleneck](../playbooks/storage-io-bottleneck.md),
  [high CPU and memory](../playbooks/high-cpu-memory.md) (the `%iowait` discussion).
* Pillars: [performance efficiency](../well-architected/performance-efficiency.md),
  [cost optimization](../well-architected/cost-optimization.md),
  [sustainability](../well-architected/sustainability.md).

## References

* [Choosing an AWS storage service](https://docs.aws.amazon.com/decision-guides/latest/storage-on-aws-how-to-choose/choosing-aws-storage-service.html)
* [Amazon S3 storage classes](https://docs.aws.amazon.com/AmazonS3/latest/userguide/storage-class-intro.html)
* [Managing the lifecycle of S3 objects](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lifecycle-mgmt.html)
* [S3 Glacier retrieval options](https://docs.aws.amazon.com/AmazonS3/latest/userguide/restoring-objects-retrieval-options.html)
* [S3 Object Lock](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html)
* [S3 replication](https://docs.aws.amazon.com/AmazonS3/latest/userguide/replication.html)
* [S3 performance design patterns](https://docs.aws.amazon.com/AmazonS3/latest/userguide/optimizing-performance.html)
* [Amazon EBS volume types](https://docs.aws.amazon.com/ebs/latest/userguide/ebs-volume-types.html)
* [EBS-optimized instances and instance limits](https://docs.aws.amazon.com/ec2/latest/instancetypes/ebs-optimized.html)
* [Benchmarking EBS volumes with fio](https://docs.aws.amazon.com/ebs/latest/userguide/benchmark_procedures.html)
* [Amazon EBS snapshots and Data Lifecycle Manager](https://docs.aws.amazon.com/ebs/latest/userguide/snapshot-lifecycle.html)
* [Amazon EC2 instance store](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/InstanceStorage.html)
* [Amazon EFS performance and throughput modes](https://docs.aws.amazon.com/efs/latest/ug/performance.html)
* [Amazon EFS storage classes and lifecycle](https://docs.aws.amazon.com/efs/latest/ug/storage-classes.html)
* [Amazon FSx](https://docs.aws.amazon.com/fsx/)
* [AWS Backup developer guide](https://docs.aws.amazon.com/aws-backup/latest/devguide/whatisbackup.html)
* [Amazon S3 pricing](https://aws.amazon.com/s3/pricing/)
* [AWS data transfer pricing overview](https://aws.amazon.com/blogs/architecture/overview-of-data-transfer-costs-for-common-architectures/)
