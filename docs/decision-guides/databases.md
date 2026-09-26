# Decision guide: databases on AWS

`Related patterns: 01, 02, 03, 10, 15, 24` · `Related pillars: Reliability, Performance Efficiency, Cost Optimization`

This guide explains how to choose a data store on AWS: what each managed database is for, how it
scales, how it survives failure, what it offers across Regions, and what consistency guarantees you
get. It ends with a decision tree and the design rules for multi-Region active-active data.

## 1. The purpose-built philosophy

There is no universal database. A relational engine tuned for joins and transactions makes a poor
key-value store at a hundred million items; a key-value store makes a poor analytics warehouse; a
warehouse makes a terrible session cache. Instead of forcing every workload onto one engine, AWS
offers databases specialised for one access pattern each. Choosing well reduces cost, complexity and
latency; choosing by habit means paying for capability you do not use and lacking the one you need.

The guiding question is not "which database do we like?" but "**how does the application access its
data?**":

| Access pattern | Category | Service |
|---|---|---|
| Relationships, joins, complex ACID transactions, referential integrity | Relational | RDS, Aurora |
| Lookups by key at massive scale with constant latency | Key-value | DynamoDB |
| Flexible JSON documents whose shape varies per record | Document | DocumentDB |
| Microsecond reads and writes, sessions, counters, leaderboards | In-memory | ElastiCache, MemoryDB |
| Highly connected data: fraud rings, recommendations, knowledge graphs | Graph | Neptune |
| Massive write ingestion with Cassandra semantics | Wide-column | Keyspaces |
| Timestamped measurements queried by time range | Time series | Timestream |
| Analytical queries scanning terabytes to petabytes | Data warehouse | Redshift |

One application can, and usually should, use several of these at once (polyglot persistence): orders
in Aurora, the cart in DynamoDB, sessions in ElastiCache, the product graph in Neptune, reporting in
Redshift. The [microservices on ECS Fargate](../../patterns/03-microservices-ecs-fargate/) pattern
gives each service its own store for exactly this reason.

## 2. Categories at a glance

| Category | Service | Data model | Exists to... |
|---|---|---|---|
| Relational | RDS (MySQL, PostgreSQL, MariaDB, Oracle, SQL Server, Db2) | Tables, rows, SQL, ACID | Run existing relational databases without operating the engine |
| Relational, cloud-native | Aurora (MySQL and PostgreSQL compatible) | Tables, SQL, ACID | Deliver high-end throughput and availability on distributed storage |
| Key-value | DynamoDB | Items addressed by key | Scale almost without limit at single-digit millisecond latency |
| In-memory cache | ElastiCache (Valkey, Redis OSS, Memcached) | Data structures in RAM | Speed up reads to microseconds and offload the primary database |
| In-memory durable | MemoryDB | Valkey/Redis in RAM plus a transaction log | Be a primary database with in-memory speed and Multi-AZ durability |
| Document | DocumentDB (MongoDB compatible) | JSON/BSON documents | Flexible schema for catalogues, profiles, content |
| Wide-column | Keyspaces (Cassandra compatible) | Wide rows, CQL | Serverless Cassandra for very high write volumes |
| Graph | Neptune | Nodes and edges | Traverse deep relationships that would need many SQL joins |
| Time series | Timestream | Timestamped points | Ingest IoT and metrics at volume, query by time range |
| Data warehouse | Redshift | Columnar, MPP, OLAP | Analytics over petabytes, not transactions |

OLTP versus OLAP: RDS, Aurora, DynamoDB and DocumentDB serve transactional workloads (many small,
fast operations). Redshift serves analytical workloads (few queries that scan enormous amounts of
data). They do not compete; they complement each other, and the
[data lake and analytics](../../patterns/10-data-lake-analytics/) pattern shows how data flows from
one to the other.

## 3. Service by service

### Amazon RDS

| Aspect | Detail |
|---|---|
| Main difference | The traditional relational engines (MySQL, PostgreSQL, MariaDB, Oracle, SQL Server, Db2) with AWS handling patching, backups, failover and monitoring. You keep the engine you know; AWS removes the operational load. |
| Reason to exist | Move existing relational databases to the cloud without rewriting the application or staffing routine DBA work. |
| Key configuration | Multi-AZ (synchronous standby with automatic failover, or Multi-AZ DB cluster with two readable standbys), read replicas (up to 15), instance class, gp3 or io2 storage, backup window and retention (PITR up to 35 days), parameter groups, Performance Insights, `ManageMasterUserPassword` for Secrets Manager. |
| Scaling | Vertical by changing the instance class (minutes; near-zero downtime in Multi-AZ because the standby is modified first). Reads through replicas. Storage autoscaling. Writes are not distributed: one writer. |
| Resilience | Multi-AZ failover in roughly 60-120 seconds with the same DNS endpoint. Automated backups plus manual snapshots. PITR to any second within retention. |
| Multi-Region | Cross-Region read replicas (asynchronous). Not active-active: for DR you promote the replica manually or through automation. Cross-Region snapshot copy. |
| Consistency | Strong on the writer. Replicas lag by replication delay, so reads from them are eventually consistent. |
| Industry example | Financial services: a core banking system on Oracle on-premises moves to RDS for Oracle Multi-AZ, keeps its PL/SQL and application unchanged, meets regulatory retention with automated backups, and sends reporting to read replicas so it never slows transactions. |

Pattern: [three-tier web app](../../patterns/01-three-tier-web-app/).

### Amazon Aurora

| Aspect | Detail |
|---|---|
| Main difference | A relational engine redesigned for the cloud. Compute is separated from storage; data lives in a distributed volume that keeps six copies across three AZs. MySQL and PostgreSQL compatible with higher throughput and availability than standard RDS. |
| Reason to exist | Commercial-grade performance and durability at open-source prices, without customers managing storage or replication. |
| Key configuration | Writer and reader endpoints, up to 15 readers on the same storage (millisecond lag), Aurora Serverless v2 (capacity in ACUs), Global Database, Backtrack (MySQL), I/O-Optimized versus Standard pricing, Aurora Limitless Database for horizontal write scaling, zero-ETL integration with Redshift. |
| Scaling | Reads: up to 15 replicas without copying data. Compute: Serverless v2 scales in fractions of an ACU within seconds. Storage grows automatically to 128 TiB. Writes: one writer per cluster unless you use Limitless Database. |
| Resilience | Six copies in three AZs; tolerates the loss of an AZ with no data loss. Failover to a reader in seconds, typically under 30. Continuous backup to S3. |
| Multi-Region | Aurora Global Database: one primary Region (read/write) plus up to ten secondary Regions (read-only), storage-level replication with typical lag under a second. Write forwarding lets secondaries accept writes and forward them to the primary. Managed planned failover and unplanned switchover. |
| Consistency | Strong on the primary. Global secondaries are eventually consistent (sub-second lag). |
| Industry example | Gaming or global SaaS: players in the Americas, Europe and Asia use Aurora Global Database; writes go to the primary Region, each Region reads locally with millisecond latency, and a Regional outage is handled by promoting a secondary in about a minute. |

Patterns: [multi-Region active-active](../../patterns/15-multi-region-active-active/) (Global
Database as the relational tier), [microservices on ECS Fargate](../../patterns/03-microservices-ecs-fargate/).

### Amazon DynamoDB

| Aspect | Detail |
|---|---|
| Main difference | Fully serverless NoSQL with single-digit millisecond latency regardless of table size. No servers, no capacity to size; scales horizontally and transparently by partitioning on the key. |
| Reason to exist | Born from Amazon.com needing a store that would scale without limit and with predictable latency on the busiest shopping days. For massive scale and unpredictable traffic where a relational database saturates. |
| Key configuration | Partition key design (the critical decision), sort key, on-demand versus provisioned capacity with auto scaling, global and local secondary indexes, DAX (microsecond cache), TTL, Streams, Global Tables, PITR, transactions, single-table design. |
| Scaling | Automatic and horizontal by partition. On-demand absorbs spikes without planning. Practically unlimited if the partition key distributes well; a hot key is the failure mode. |
| Resilience | Replicated across three AZs by design. Continuous backups with PITR up to 35 days. On-demand backups. Global Tables designed for 99.999% availability. |
| Multi-Region | Global Tables: true multi-active. Write in any Region and the change replicates to the others. The simplest active-active data store to operate on AWS. |
| Consistency | Within a Region: eventually consistent reads by default or strongly consistent per request. Across Regions: multi-Region eventual consistency (MREC) with last-writer-wins by default, or multi-Region strong consistency (MRSC) for tables that need it. |
| Industry example | Retail: the cart and catalogue of an e-commerce site with seasonal peaks. On-demand mode absorbs the traffic without provisioning, DAX serves the catalogue in microseconds, and Global Tables keep sessions and carts available if a Region fails. |

Patterns: [serverless web app](../../patterns/02-serverless-web-app/),
[multi-Region active-active](../../patterns/15-multi-region-active-active/).

### Amazon ElastiCache

| Aspect | Detail |
|---|---|
| Main difference | An in-memory store (RAM) with microsecond latency, used mostly as a cache in front of another database to speed up repeated reads and offload the primary. Engines: Valkey, Redis OSS, Memcached. |
| Reason to exist | Stop hitting the primary database for every read. Caching, sessions, rate limiting, leaderboards, pub/sub, lightweight queues: anything that needs an immediate answer. |
| Key configuration | Engine (Valkey/Redis versus Memcached), cluster mode (sharding), read replicas, caching strategy (cache-aside, write-through, write-behind), TTL, eviction policy, Global Datastore, Serverless mode. |
| Scaling | Valkey/Redis: sharding with cluster mode plus replicas per shard. Memcached: add nodes. Vertical by node type. Serverless mode scales automatically. |
| Resilience | Multi-AZ with automatic failover (Valkey/Redis). Memcached has no replication or persistence: it is a pure cache. |
| Multi-Region | Global Datastore is active-passive: one primary Region accepts writes and replicates to read-only secondaries, typically in under a second. |
| Consistency | As a cache, data can be stale relative to the source database; manage with TTL and invalidation. Cross-Region: eventual. |
| Industry example | Media and streaming: content metadata and user sessions cached in ElastiCache; the catalogue is served in microseconds and the relational database is only queried on a cache miss, sustaining millions of concurrent requests. |

Pattern: [caching strategies](../../patterns/24-caching-strategies/),
[three-tier web app](../../patterns/01-three-tier-web-app/).

### Amazon MemoryDB

| Aspect | Detail |
|---|---|
| Main difference | Like ElastiCache but durable: writes go to a Multi-AZ transaction log, so it can be the primary database rather than a cache. Microsecond reads, single-digit millisecond writes. |
| Reason to exist | Redis speed without losing data on failure. Avoids running Redis (cache) plus another database (durability): one system does both. |
| Key configuration | Shards and replicas per shard, node type, snapshots, Multi-Region clusters, ACLs, vector search. |
| Scaling | Horizontal by sharding, read replicas per shard, vertical by node type. |
| Resilience | Distributed Multi-AZ transaction log gives database-grade durability with fast failover. |
| Multi-Region | MemoryDB Multi-Region: managed active-active across Regions, designed for up to 99.999% availability, with local microsecond reads and single-digit millisecond writes. |
| Consistency | Within a Region: strongly consistent on the shard primary. Across Regions: eventual. |
| Industry example | Fintech and payments: a real-time fraud engine reads and updates per-user state in microseconds on every transaction and cannot lose that state when a node fails. MemoryDB gives memory speed with durability without a second database. |

### Amazon DocumentDB

| Aspect | Detail |
|---|---|
| Main difference | A document database (JSON/BSON) compatible with the MongoDB API, built on the same separated compute and distributed storage architecture as Aurora. |
| Reason to exist | Run MongoDB workloads as a managed service with scaling and durability, without operating MongoDB clusters. Flexible schema for data whose shape changes. |
| Key configuration | Primary plus up to 15 replicas, auto-scaling storage, Global Clusters, indexes, Elastic Clusters for sharded collections. |
| Scaling | Reads with up to 15 replicas; storage grows automatically; vertical by instance class; Elastic Clusters for horizontal writes. |
| Resilience | Six copies across three AZs; automatic failover. |
| Multi-Region | Global Clusters: one write primary plus read-only secondaries (the Aurora Global pattern, not active-active). |
| Consistency | Strong on the primary; replicas lag. |
| Industry example | Retail catalogues: each product has different attributes (clothing versus electronics), modelled as flexible documents instead of dozens of nullable columns in a rigid relational schema. |

### Amazon Keyspaces

| Aspect | Detail |
|---|---|
| Main difference | Serverless wide-column database compatible with Apache Cassandra (CQL). Scales without managing nodes or the heavy operational upkeep of a Cassandra cluster. |
| Reason to exist | Move Cassandra workloads to a managed, serverless model; ideal for very high write volumes (event ingestion, telemetry). |
| Key configuration | On-demand versus provisioned capacity, PITR, multi-Region replication, TTL, CQL. |
| Scaling | Automatic and serverless by throughput; no node planning. |
| Resilience | Three-AZ replication; PITR. |
| Multi-Region | Multi-Region replication at table level: active-active in spirit, similar to Global Tables. |
| Consistency | Configurable per request (`LOCAL_QUORUM`, `LOCAL_ONE`); eventual across Regions. |
| Industry example | Telecom and IoT: an operator ingesting millions of network records per minute uses Keyspaces to absorb the write volume without hand-operating Cassandra. |

### Amazon Neptune

| Aspect | Detail |
|---|---|
| Main difference | A graph database of nodes and relationships. Traverses deep connections (friends of friends, routes, shared devices) that would need very expensive joins in SQL. |
| Reason to exist | Cases where the relationship is the key data: fraud detection, recommendations, social networks, knowledge graphs, identity resolution. |
| Key configuration | Query languages (Gremlin, openCypher, SPARQL), read replicas, Neptune Serverless, Global Database, Neptune Analytics for in-memory graph algorithms. |
| Scaling | Up to 15 read replicas; Serverless scales compute automatically. |
| Resilience | Six copies across three AZs (Aurora-style storage); automatic failover. |
| Multi-Region | Global Database (primary plus read-only secondaries). |
| Consistency | Strong on the primary. |
| Industry example | Fintech anti-fraud: detecting fraud rings by relating accounts, devices, IP addresses and cards to find connection patterns a relational model cannot reveal efficiently. |

### Amazon Timestream

| Aspect | Detail |
|---|---|
| Main difference | Optimised for time series: timestamped data arriving in volume and queried by time range. Recent data lives in memory, older data moves to cheaper storage automatically. |
| Reason to exist | IoT, application and DevOps metrics, industrial telemetry, where a relational database becomes expensive and inefficient at billions of points. |
| Key configuration | Memory store versus magnetic store retention, built-in time functions (interpolation, smoothing), scheduled queries. Two flavours: Timestream for LiveAnalytics and Timestream for InfluxDB. |
| Scaling | Serverless; ingestion and query scale automatically. |
| Resilience | Managed replication and automatic storage tiering. |
| Multi-Region | No native multi-Region replication; replicate at the ingestion layer if required. |
| Consistency | Eventually consistent reads after write. |
| Industry example | Manufacturing: plant sensors emit millions of readings per hour; Timestream ingests them and answers hourly or daily trend queries without manual partitioning. |

### Amazon Redshift

| Aspect | Detail |
|---|---|
| Main difference | A columnar analytical warehouse. Not for transactions; for queries that scan petabytes (aggregations, BI, reporting). Column storage and massively parallel processing make it fast for analytics. |
| Reason to exist | Large-scale analytics over historical data consolidated from many sources, where an OLTP database would collapse. |
| Key configuration | Redshift Serverless or RA3 nodes with managed storage, distribution and sort keys, Spectrum (query S3), data sharing, concurrency scaling, zero-ETL from Aurora and DynamoDB, Redshift ML. |
| Scaling | Serverless or by node count; concurrency scaling for query bursts; RA3 separates compute from storage. |
| Resilience | Automated snapshots to S3; Multi-AZ deployments for RA3; cross-Region snapshot copy. |
| Multi-Region | Cross-Region snapshot copy; data sharing across Regions. |
| Consistency | Snapshot isolation; ACID within the warehouse. |
| Industry example | Corporate BI in any industry: consolidating sales, inventory and marketing from all sources for executive dashboards and models, fed from the OLTP systems (Aurora, DynamoDB) through ETL or zero-ETL. |

Pattern: [data lake and analytics](../../patterns/10-data-lake-analytics/).

A note on ledgers: Amazon QLDB has been announced for end of support. For verifiable immutability
consider alternatives (append-only tables with hashing, S3 Object Lock, or a purpose-built ledger
library); do not choose QLDB for new designs.

## 4. How to scale

| Strategy | How it works | Where it applies | Limits |
|---|---|---|---|
| Vertical (scale up) | Larger instance class. | RDS, Aurora, DocumentDB, Neptune, ElastiCache nodes | Has a ceiling; usually a restart (minimised by Multi-AZ). |
| Read replicas | Copies that serve reads. | RDS (up to 15 copies), Aurora/DocumentDB/Neptune (up to 15 on shared storage) | Do not help writes; replicas lag. |
| Horizontal / sharding | Split writes across partitions by key. | DynamoDB and Keyspaces do it automatically; Aurora Limitless and DocumentDB Elastic Clusters do it managed; manual in classic relational | Cross-shard queries and transactions become application problems. |
| Caching | Serve repeated reads from memory. | ElastiCache or DAX in front of any store | Staleness; cache invalidation is a design task. See [caching strategies](../../patterns/24-caching-strategies/). |
| Serverless | AWS adjusts capacity to traffic. | Aurora Serverless v2, DynamoDB on-demand, Redshift/Keyspaces/Timestream/Neptune Serverless, ElastiCache Serverless | Per-unit price is higher than well-utilised provisioned capacity. |
| Connection management | Pool and multiplex connections so the database is not overwhelmed by clients. | RDS Proxy, application pools | Adds a hop (about a millisecond). |

Rule of thumb: if reads are the bottleneck, add replicas or a cache; if writes at scale are the
bottleneck, use a horizontally partitioned store (DynamoDB); if traffic is unpredictable, use a
serverless mode.

## 5. Resilience

**Multi-AZ inside a Region.** A Region has several Availability Zones, physically separate data
centre groups. Multi-AZ replicates data across AZs so the loss of one AZ does not lose data or
availability: RDS keeps a synchronous standby that takes over automatically; Aurora, DocumentDB and
Neptune keep six copies across three AZs by default; DynamoDB, Keyspaces and Timestream replicate
across three AZs transparently; ElastiCache and MemoryDB place replicas in other AZs and fail over.

**Backups and point-in-time recovery.** Automated backups let you restore to any second within the
retention window (up to 35 days on RDS, Aurora, DynamoDB, DocumentDB, Keyspaces). Snapshots are
manual copies that can be shared across accounts and copied across Regions. Backups protect against
what replication cannot: a `DELETE` without a `WHERE`, a bad migration, ransomware. Copy them to a
separate account (AWS Backup vault) so a compromised production account cannot delete them; see
[DR: backup and restore](../../patterns/12-dr-backup-restore/).

**Global Database and cross-Region replicas.** For Regional failure: Aurora Global Database,
DocumentDB and Neptune Global Clusters, RDS cross-Region read replicas, DynamoDB Global Tables,
ElastiCache Global Datastore, MemoryDB Multi-Region. The [disaster recovery decision guide](disaster-recovery.md)
maps each to RTO and RPO.

## 6. Consistency

Consistency is the central trade-off of any distributed system, framed by the CAP theorem: when a
network partition happens, a system must choose between staying consistent (refusing some requests)
and staying available (answering with possibly stale data).

| Model | What it means | Advantage | Cost |
|---|---|---|---|
| Strong | Every read sees the most recent write. | Total correctness; no surprises. | Higher latency; hard across Regions. |
| Eventual | Replicas converge "eventually", typically in under a second. | High availability and low local latency. | You may read a slightly old value. |
| Read-after-write (read your own writes) | You see your own write immediately; others may not yet. | Good user experience without global coordination. | Does not guarantee seeing other writers' changes instantly. |

**ACID versus BASE.** Relational databases offer ACID transactions (atomic, consistent, isolated,
durable): the natural fit for money, inventory and anything with invariants across rows. Many NoSQL
stores offer BASE (basically available, soft state, eventually consistent), trading strict consistency
for availability and horizontal scale. DynamoDB blurs the line: it supports ACID transactions across
items within a Region while remaining horizontally scalable.

How each service behaves:

* RDS and Aurora: strong on the writer; replicas lag, so replica reads are eventually consistent.
* DynamoDB: choose per read (eventual or strong) inside a Region; across Regions eventual with
  last-writer-wins (MREC) or strong (MRSC).
* ElastiCache: the cache may be stale relative to its source; TTL and invalidation define how stale.
* MemoryDB: strong on the shard primary; eventual across Regions.
* Keyspaces: tunable per request; eventual across Regions.
* Multi-Region active-active almost always means eventual consistency, because demanding global strong
  consistency sacrifices latency and availability.

**Conflicts in active-active.** If two Regions write the same key at the same moment, someone has to
resolve it. DynamoDB and MemoryDB use last-writer-wins (LWW) based on timestamps, which means one of
the two writes is silently discarded. The ideal active-active design therefore makes writes idempotent
and prevents two Regions from editing the same item at the same time.

## 7. Multi-Region active-active

Active-active means several Regions serving reads and writes at once. It gives the lowest latency to a
global user base and the highest availability (if one Region fails, the others keep writing). The
price is eventual consistency and conflict management.

| Service | Multi-Region pattern | Active-active? | Cross-Region consistency |
|---|---|---|---|
| DynamoDB Global Tables | Native multi-active | Yes, the simplest | Eventual (MREC, last-writer-wins) or strong (MRSC) |
| MemoryDB Multi-Region | In-memory active-active | Yes | Eventual |
| Keyspaces multi-Region replication | Table-level replication | Yes | Eventual (`LOCAL_QUORUM` locally) |
| Aurora Global Database | One writer plus read-only secondaries | Partial (write forwarding) | Strong on primary; secondaries eventual |
| DocumentDB / Neptune Global Clusters | One writer plus read-only secondaries | No | Strong on primary; secondaries eventual |
| ElastiCache Global Datastore | One active primary plus read-only secondaries | No, active-passive | Eventual |
| RDS cross-Region read replica | Asynchronous copy, manual promotion | No | Eventual |

Practical recommendations:

* Best general-purpose active-active store: **DynamoDB Global Tables**. Native multi-active, serverless,
  last-writer-wins conflict resolution, unlimited scale. Ideal for sessions, carts, profiles,
  catalogues, feature flags and state.
* Extreme speed active-active: **MemoryDB Multi-Region** for microsecond reads with durability in
  several Regions (global leaderboards, real-time user state).
* Relational multi-Region: **Aurora Global Database**. Not pure active-active (one Region writes), but
  excellent for global reads and DR with low RTO and RPO. Use write forwarding only for occasional
  writes from secondary Regions.
* Global cache: **ElastiCache Global Datastore** is active-passive; use it to speed up cross-Region
  reads, not for distributed writes. If you need writes in several Regions, move to MemoryDB Multi-Region.

Design rules for active-active data:

1. **Make writes idempotent.** Retries and replays must not double-charge or double-count. Use
   idempotency keys and conditional writes.
2. **Give each entity a home Region.** Route a user, tenant or order to one Region for writes
   (partition by geography or by hashing the id), so two Regions rarely edit the same item. Keep the
   other Regions as read-and-failover targets for that entity.
3. **Accept last-writer-wins, or design around it.** Where LWW would lose data (counters, sets),
   model the data so concurrent writes commute: append events instead of overwriting state, use atomic
   counters per Region and sum on read.
4. **Assume eventual consistency and design the user experience to tolerate sub-second lag.** Show the
   user their own write immediately (read-after-write locally); do not promise that another user in
   another Region sees it in the same instant.
5. **Test failover regularly.** Shift traffic between Regions on a schedule with Route 53 or
   Application Recovery Controller; measure replication lag and the number of conflicts; check that
   IAM roles, KMS keys, secrets and quotas exist in every Region.

The [multi-Region active-active](../../patterns/15-multi-region-active-active/) pattern implements
these rules with Global Tables, latency-based routing and health checks.

## 8. Decision tree

```mermaid
flowchart TD
    A[What is the dominant access pattern?] --> B{Analytics over very large data sets?}
    B -->|Yes| RS[Redshift, with Athena on S3 for ad hoc]
    B -->|No| C{Timestamped measurements queried by time range?}
    C -->|Yes| TS[Timestream]
    C -->|No| D{Relationships are the data: traversals, fraud rings, recommendations?}
    D -->|Yes| NP[Neptune]
    D -->|No| E{Need microsecond latency?}
    E -->|Yes| F{Must survive node loss without losing data?}
    F -->|Yes| MDB[MemoryDB]
    F -->|No, it is a cache| EC[ElastiCache in front of the primary store]
    E -->|No| G{Complex joins, multi-row ACID, existing SQL application?}
    G -->|Yes| H{Need cloud-native throughput, fast failover or Global Database?}
    H -->|Yes| AU[Aurora, Serverless v2 if traffic varies]
    H -->|No, keep the engine as is| RDS[RDS with the same engine]
    G -->|No| I{Records are flexible JSON documents with MongoDB semantics?}
    I -->|Yes| DDB[DocumentDB]
    I -->|No| J{Existing Cassandra application or extreme write ingestion with CQL?}
    J -->|Yes| KS[Keyspaces]
    J -->|No| DY[DynamoDB, with DAX if reads need microseconds]
```

A few refinements after the tree:

* If the answer is relational and you also need multi-Region active-active writes, reconsider: move
  the multi-Region part of the data (sessions, carts, profiles) to DynamoDB Global Tables and keep the
  transactional core in Aurora Global Database with a single writer.
* If the answer is DynamoDB and the team has never designed a partition key, spend the time on access
  pattern modelling first; a hot partition is the most common DynamoDB incident.
* If you are unsure between RDS and Aurora and the engine is MySQL or PostgreSQL, Aurora usually wins
  on failover time, replica lag and storage management; RDS wins on engine choice (Oracle, SQL Server,
  Db2, MariaDB) and on the smallest instance sizes.
* Always add a cache before adding database capacity for read-heavy workloads; see the
  [slow website playbook](../playbooks/slow-website.md).

## 9. Related material

* Patterns: [01 three-tier web app](../../patterns/01-three-tier-web-app/) (RDS, ElastiCache),
  [02 serverless web app](../../patterns/02-serverless-web-app/) (DynamoDB),
  [03 microservices on ECS Fargate](../../patterns/03-microservices-ecs-fargate/) (database per service),
  [10 data lake and analytics](../../patterns/10-data-lake-analytics/) (Redshift, Athena),
  [15 multi-Region active-active](../../patterns/15-multi-region-active-active/) (Global Tables, Aurora Global),
  [24 caching strategies](../../patterns/24-caching-strategies/) (ElastiCache, DAX, RDS Proxy).
* Playbooks: [database cluster outage](../playbooks/database-cluster-outage.md),
  [database connection errors](../playbooks/database-connection-errors.md),
  [delayed ETL reports](../playbooks/delayed-etl-reports.md).
* Pillars: [reliability](../well-architected/reliability.md), [performance efficiency](../well-architected/performance-efficiency.md).
* [Glossary](../glossary.md) for ACID, BASE, CAP, LWW, MRSC, PITR, OLTP/OLAP.

## References

* [Choosing an AWS database service](https://docs.aws.amazon.com/decision-guides/latest/databases-on-aws-how-to-choose/databases-on-aws-how-to-choose.html)
* [Amazon RDS user guide](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/Welcome.html)
* [Amazon RDS Multi-AZ deployments](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/Concepts.MultiAZ.html)
* [Amazon Aurora user guide](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/CHAP_AuroraOverview.html)
* [Using Amazon Aurora Global Database](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/aurora-global-database.html)
* [Write forwarding in an Aurora global database](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/aurora-global-database-write-forwarding.html)
* [Aurora Serverless v2](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/aurora-serverless-v2.html)
* [Amazon DynamoDB developer guide](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/Introduction.html)
* [DynamoDB global tables](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/GlobalTables.html)
* [How DynamoDB global tables work (MREC and MRSC)](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/V2globaltables_HowItWorks.html)
* [DynamoDB read consistency](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/HowItWorks.ReadConsistency.html)
* [Amazon ElastiCache user guide](https://docs.aws.amazon.com/AmazonElastiCache/latest/dg/WhatIs.html)
* [ElastiCache global datastores](https://docs.aws.amazon.com/AmazonElastiCache/latest/dg/Redis-Global-Datastore.html)
* [Amazon MemoryDB developer guide](https://docs.aws.amazon.com/memorydb/latest/devguide/what-is-memorydb-for-redis.html)
* [MemoryDB Multi-Region](https://docs.aws.amazon.com/memorydb/latest/devguide/multi-region.html)
* [Amazon DocumentDB developer guide](https://docs.aws.amazon.com/documentdb/latest/developerguide/what-is.html)
* [Amazon Keyspaces developer guide](https://docs.aws.amazon.com/keyspaces/latest/devguide/what-is-keyspaces.html)
* [Amazon Neptune user guide](https://docs.aws.amazon.com/neptune/latest/userguide/intro.html)
* [Amazon Timestream developer guide](https://docs.aws.amazon.com/timestream/latest/developerguide/what-is-timestream.html)
* [Amazon Redshift management guide](https://docs.aws.amazon.com/redshift/latest/mgmt/welcome.html)
* [Amazon RDS Proxy](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/rds-proxy.html)
* [AWS Backup developer guide](https://docs.aws.amazon.com/aws-backup/latest/devguide/whatisbackup.html)
