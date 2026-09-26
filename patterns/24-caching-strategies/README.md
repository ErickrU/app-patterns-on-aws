# 24. Caching strategies

`Pillars: Performance · Cost · Sustainability` · `Complexity: medium-high` · `Cost tier: $$$ (dev ≈ USD 140/month, prod ≈ USD 1,900/month, dominated by DAX nodes and the Valkey working set)`

A read that reaches the database is a read that five cheaper layers declined to answer. This pattern
builds the whole funnel and instruments every step: the browser cache, CloudFront (Origin Shield in
prod), the API Gateway stage cache, a cache-aside application cache on ElastiCache Serverless for Valkey,
and two database-side layers, DynamoDB Accelerator (DAX) in front of DynamoDB and RDS Proxy in front of
RDS for MySQL. A DynamoDB Streams consumer evicts keys whenever an item changes by any path, and a
dashboard shows how many requests each layer absorbed before the database saw them.

## TL;DR

* **Six layers; each one only sees what the previous one let through**: browser (`Cache-Control:
  public, max-age=60`, `ETag`) → CloudFront (cache policy: path plus the `v` query string, no cookies,
  no headers, normalised `Accept-Encoding`, TTL 0 / 60 / 3,600 s, Origin Shield in prod) → API Gateway
  REST stage cache (0.5 GB dev, 1.6 GB prod, encrypted, 60 / 120 s, key = `{id}` + `v`) → Lambda +
  Valkey (cache-aside, 300 s + 0-60 s jitter dev, 600 s + 0-120 s prod) → DAX or RDS Proxy → DynamoDB
  or RDS for MySQL.
* **Cache-aside done properly in about 90 lines of standard-library Python**: `GET` the key; on a
  miss take a 5-second `SET NX` lock so one caller rebuilds while the others wait 100 ms and re-read;
  read DynamoDB; `SET ... EX ttl+jitter`; negatively cache unknown ids for 30 s; fail *open* when the
  cache is unreachable. `PUT` writes DynamoDB then `SET`s (`WriteMode=write-through`) or `DEL`s
  (`WriteMode=invalidate`) the key.
* **Event-driven invalidation**: the items table streams `NEW_AND_OLD_IMAGES`; a second function
  `DEL`s the keys of every changed item within about a second, whoever changed it (console, batch
  import, DMS). It fails *closed*: five retries, bisecting, then a 14-day dead-letter queue with an alarm.
* **Database-side caching without application code**: a DAX cluster (1 × `dax.t3.small` dev,
  3 × `dax.r5.large` prod, TLS, 5-minute item and query TTLs) that speaks the DynamoDB API, and an RDS
  Proxy (IAM authentication and TLS required, 90 % of `max_connections` pooled, 120 s borrow timeout,
  `EXCLUDE_VARIABLE_SETS`) in front of a MySQL 8 instance that accepts the proxy and nothing else.
* **Observability per layer**: hit-ratio alarms for CloudFront, the API cache, the application cache
  (the function's own Embedded Metric Format counters) and DAX, each with a minimum-sample floor;
  eviction and throttling alarms for Valkey and DAX; pinning, pool-size and borrow-latency alarms for
  RDS Proxy; one composite alarm `APPLICATION-UNHEALTHY` for on-call; a dashboard shaped as the funnel.
* Five layers (`00-network`, `10-data`, `20-cache`, `30-edge-api`, `40-observability`), one command.
  `Environment=prod` switches on a NAT gateway per AZ, three DAX nodes, Multi-AZ RDS with Performance
  Insights, Origin Shield, `PriceClass_All`, longer TTLs, 365-day logs, snapshots and deletion protection.

## Problem and context

A product catalogue API serves the same few thousand items to millions of sessions a day. Reads
outnumber writes a thousand to one, a price changes a few times a day, and yet every page view runs the
same `SELECT` or `GetItem`. The database sits at 80 % CPU serving answers it gave a millisecond ago, p99
latency follows database load, and a bigger instance or a read replica buys a quarter of relief at twice
the price. When a marketing e-mail lands, a few hundred Lambda environments open a connection each and
the database spends its time handshaking instead of querying.

Caching is the obvious fix and the usual source of the next incident: customers see yesterday's price
for ten minutes after a change (no invalidation); a popular key expires and a thousand concurrent
requests rebuild it against the database at once (a stampede); a scraper appends a random query string
and the CDN hit ratio drops to zero (key fragmentation); a per-user response is cached at a shared layer
and one customer sees another's basket. And an application that treats a cache error as a request error
has made itself *less* available.

This pattern is the answer to "our database is at 80 % CPU serving the same thousand items". It places
a cache at every layer where a request can be answered early, chooses a strategy per layer (read-through
where the service can do it, cache-aside where the application must, event-driven invalidation where
staleness has a business cost), treats hit ratio as a first-class metric with an alarm per layer, and
shows what *not* to cache and how a cache outage becomes a slower afternoon rather than an outage.

## When to use it / when not to use it

Use it when:

* The workload is read-heavy (roughly 10:1 or more) and a small set of keys receives most reads:
  catalogues, configuration, reference data, rendered fragments, feature flags, sessions.
* Consumers tolerate bounded staleness and you can name the bound: "a price change is visible
  everywhere within two minutes" is a requirement this pattern meets; "never show a stale price" is not.
* The origin is expensive per read, rate limited or far away: a database at capacity, a partner API
  billed per call, a cross-Region call.
* Many short-lived clients (Lambda, containers scaling to hundreds) open database connections; RDS
  Proxy turns that connection storm into a queue.

Do not use it when:

* Reads need strong consistency: balances, inventory decrements, anything read right after its own
  write by another client. Cache the surrounding data, not the number, or read through DAX with
  `ConsistentRead=true` (which bypasses the item cache) for those calls only.
* The response depends on the caller: personalised pages, baskets, anything with a session cookie.
  Such data may live in the application cache keyed by user, never at CloudFront or in the stage cache;
  this pattern's edge and API layers cache anonymous `GET`s only.
* Keys are unique per request (free-text search, arbitrary date ranges): every request is a miss that
  now costs a cache round trip too.
* Writes dominate and every write invalidates: the cache churns and the invalidation pipeline becomes
  the bottleneck. Buffer the writes instead ([queue-based load leveling](../07-queue-based-load-leveling/)).

If the question is really "which store, and does it need a cache at all", start with the
[databases decision guide](../../docs/decision-guides/databases.md). The [serverless web app](../02-serverless-web-app/)
is the same API without the caching layers; the [static website with CDN](../04-static-website-cdn/)
covers CloudFront for static objects, which this pattern only touches for API responses.

## Architecture

```mermaid
flowchart LR
    U([Browser or API client<br/>honours Cache-Control and ETag])

    subgraph EDGE["Layer 30 - CloudFront, global"]
        CFF[CloudFront Function<br/>viewer-request: keep only v,<br/>lower-case, sort query string]
        CF[Distribution<br/>cache policy: path + v, no cookies<br/>gzip and br normalised<br/>TTL min 0 / default 60 / max 3600 s<br/>Origin Shield in prod<br/>404 cached 10 s, 5xx 1 s]
        CFF --> CF
    end

    subgraph REGION["Deployment Region"]
        subgraph API["Layer 30 - API Gateway REST, regional"]
            STAGE[Stage v1<br/>stage cache 0.5 GB dev / 1.6 GB prod, encrypted<br/>GET /items/id cached 60 / 120 s, key = id + v<br/>PUT and DELETE need SigV4, never cached<br/>throttle 200/400 dev, 2000/4000 prod]
        end
        subgraph VPC["Layer 00 - VPC 10.24.0.0/16, 2 AZs"]
            subgraph APPSUB["Private app subnets"]
                FN[cache-api Lambda<br/>Python 3.12 arm64, 512 MB, 10 s<br/>cache-aside, NX lock, jitter, negative cache<br/>write-through or invalidate on PUT]
                INV[cache-invalidator Lambda<br/>256 MB, 30 s, fails closed<br/>DEL every changed key]
            end
            subgraph DATASUB["Isolated data subnets - no internet route"]
                VK[(ElastiCache Serverless for Valkey 8<br/>limits 5 GB and 5k ECPU/s dev<br/>100 GB and 100k ECPU/s prod<br/>TLS 6379, CMK, daily snapshot)]
                DAX[(DAX cluster<br/>1 x dax.t3.small dev<br/>3 x dax.r5.large prod<br/>TLS 9111, item and query TTL 300 s)]
                PROXY[RDS Proxy<br/>IAM auth + TLS required<br/>pool 90 % of max_connections<br/>borrow timeout 120 s]
                RDS[(RDS for MySQL 8<br/>db.t4g.micro dev<br/>db.m7g.large Multi-AZ prod<br/>accepts the proxy only)]
            end
        end
        DDB[(DynamoDB items table<br/>on-demand, CMK, PITR in prod<br/>stream NEW_AND_OLD_IMAGES)]
        DLQ[(invalidator DLQ<br/>SQS, 14 days, CMK)]
    end

    U -->|GET /items/id| CFF
    CF -->|miss| STAGE
    STAGE -->|miss| FN
    FN -->|GET, SET EX, DEL over TLS| VK
    FN -->|miss: GetItem via gateway endpoint| DDB
    FN -.->|drop-in DAX client, see Variations| DAX
    DAX -.-> DDB
    FN -.->|MySQL 3306 with IAM token, see Variations| PROXY
    PROXY -->|3306 TLS, pooled| RDS
    DDB -->|stream, batch 100, 1 s window| INV
    INV -->|DEL keys| VK
    INV -.->|after 5 retries| DLQ
```

## Components

| Service | Role in this pattern | Why this service | Alternatives |
|---|---|---|---|
| Amazon CloudFront + CloudFront Functions | Edge cache for anonymous `GET /items/{id}`; the viewer-request function drops every query parameter except `v`, lower-cases and sorts the rest so `?V=2&utm_source=x` and `?v=2` are one object; Origin Shield in prod; 404 cached 10 s, 5xx 1 s | Hundreds of edge locations, a cache policy that defines the key explicitly (no cookies, no headers, query allowlist), Brotli/gzip normalisation at the edge, `CacheHitRate` as a metric | Global Accelerator (no cache), a third-party CDN, an API Gateway EDGE endpoint (a CloudFront you cannot configure) |
| Amazon API Gateway (REST, regional) | Stage `v1` with a dedicated encrypted stage cache; `GET /items/{id}` cached with key `{id}` + `v`; `PUT`/`DELETE` require SigV4 and are never cached; per-entry invalidation via `Cache-Control: max-age=0` for principals holding `execute-api:InvalidateCache` | Only REST APIs have a built-in response cache with per-method TTL and cache key parameters; it absorbs misses from every edge location before Lambda runs | HTTP API (cheaper, no cache: rely on CloudFront + Valkey), ALB in front of containers |
| AWS Lambda (`cache-api`) | Cache-aside read path, write-through or invalidate-on-write, negative caching, stampede lock, EMF hit/miss metrics, `Cache-Control`/`ETag`/`Vary` headers | Per-request billing suits a workload where most requests never reach it; the function shows the cache client is a 20-line RESP speaker, not a framework | ECS Fargate or EC2 with `redis-py`/`valkey-glide` from a layer, the same logic in any language |
| Amazon ElastiCache Serverless for Valkey | Application cache: item JSON keyed `item:<id>`, negative entries, the `:lock` keys; storage and ECPU/s ceilings cap the bill; CMK at rest, TLS in transit, daily snapshots | No nodes to size or fail over, Multi-AZ by default, billed on GB-hours and ECPUs so a dev cache costs single-digit dollars; Valkey is open source and about a third cheaper than the Redis OSS engine | Node-based ElastiCache (cheaper at a steady large working set, see the decision table below), Memcached, in-process cache |
| AWS Lambda (`cache-invalidator`) + DynamoDB Streams + Amazon SQS | Consumes every table change (batch 100, 1 s window) and `DEL`s the matching keys; retries 5 times, bisects, 1 h max record age, `ReportBatchItemFailures`, then a 14-day encrypted dead-letter queue | The stream sees writes from *every* path, so coherence does not depend on the writer remembering to invalidate; a lost invalidation is stale data for a whole TTL, so the queue makes it visible and replayable | EventBridge Pipes, Kinesis Data Streams for DynamoDB, application-side invalidation only |
| Amazon DynamoDB (`items` table) | System of record for the demo API: `pk` string key, on-demand, CMK, PITR and deletion protection in prod, `NEW_AND_OLD_IMAGES` stream | Single-digit-millisecond reads at any scale; on-demand billing makes the hit-ratio economics visible per request | Aurora, RDS (the pattern includes MySQL for the RDS Proxy layer) |
| Amazon DynamoDB Accelerator (DAX) | Read-through and write-through cache in front of the table: item cache and query cache with 5-minute TTLs, TLS endpoint on 9111, 1 node dev / 3 nodes prod, alarm topic for cluster events | Drop-in for the DynamoDB client: microsecond reads with zero per-key code; the service role holds the table permissions | Cache-aside on Valkey (what the function does today), no cache with on-demand reads |
| Amazon RDS for MySQL 8 | Relational system of record: `db.t4g.micro` single-AZ dev, `db.m7g.large` Multi-AZ prod, gp3 with storage autoscaling, 7 / 35-day backups, RDS-managed admin secret, enhanced monitoring, slow-query log, `require_secure_transport` | The connection-storm and failover problems RDS Proxy solves are relational-database problems | Aurora MySQL (own connection handling, faster failover), Aurora Serverless v2 |
| Amazon RDS Proxy + AWS Secrets Manager | Connection pool outside the application: `MaxConnectionsPercent` 90, `MaxIdleConnectionsPercent` 50, `ConnectionBorrowTimeout` 120 s, IAM authentication `REQUIRED`, TLS required, `EXCLUDE_VARIABLE_SETS` pinning filter; the proxy role is the only reader of the RDS-managed admin secret | Multiplexes hundreds of client connections onto a bounded pool, keeps clients connected across a Multi-AZ failover, removes passwords from the application (RDS generates and rotates the admin password itself; none ever appears in a template) | PgBouncer/ProxySQL on EC2 (you run it), Aurora Data API, an in-application pool with reserved concurrency |
| AWS KMS | One customer-managed key with rotation for DynamoDB, Valkey, RDS, the secret, SQS, SNS and every log group; DAX uses an AWS-owned key (no CMK support) | Single audit point for who decrypted what | AWS-managed keys (no cross-service policy control) |
| Amazon CloudWatch + AWS X-Ray + Amazon SNS | 19 alarms (17 outside us-east-1), composite alarm, funnel dashboard, EMF metrics `CacheHits`/`CacheMisses`/`CacheInvalidations`, structured API access logs, active tracing on both functions and the stage, encrypted alarm topic | Hit ratio per layer is the pattern's success metric and needs metric math with a sample floor | Third-party observability on top of the same metrics |
| Amazon VPC | Public, private-app and isolated-data subnets in 2 AZs; 1 or 2 NAT gateways; S3 and DynamoDB gateway endpoints; flow logs; five security groups that only accept the layer in front | Lambda, Valkey, DAX, the proxy and the database all need a network; the gateway endpoints keep DynamoDB traffic off the NAT | Lambda outside the VPC (then no Valkey, DAX or proxy) |

Which cache engine, when:

| Engine | Choose it when | Watch out for |
|---|---|---|
| ElastiCache Serverless for Valkey (this pattern) | Variable or unknown load, many small environments, you want ceilings instead of node sizing, dev/test stacks | GB-hour price at a large steady working set (a node-based `cache.r7g` cluster is cheaper past a few tens of GB); the 100 MB minimum and ECPU pricing per command |
| ElastiCache node-based, Valkey or Redis OSS | Steady, large working set; you need cluster mode sharding of your own design, specific parameter groups (`maxmemory-policy`), reserved-node pricing | You size and fail over nodes; scaling is a resharding event |
| Redis OSS engine | Existing Redis-specific modules or tooling dependencies | Higher price than Valkey for the same API; Valkey is the default for new caches |
| ElastiCache for Memcached | Pure key/value with multithreaded simple gets, no persistence or replication wanted, very large object counts | No replication, no snapshots, no data structures, no pub/sub, no TLS-free failover story |
| DAX | The data is in DynamoDB and the read pattern is "the same keys, very often"; you want zero cache code | DynamoDB only; item cache only sees writes made through DAX; eventually consistent reads only; nodes to size |

## Request and data flow

A read of `GET /items/42` on a fully cold system, then warm:

1. The browser has nothing cached and calls the CloudFront domain. The viewer-request function reduces
   the query string to `{}` (or `{v: ...}`) so the cache key is `/items/42` (`/v1/items/42` at the origin).
2. CloudFront misses (`X-Cache: Miss from cloudfront`), Origin Shield misses in prod, and the request
   reaches the regional API Gateway endpoint with the `AllViewerExceptHostHeader` origin request policy.
3. The stage cache misses (`CacheMissCount` increments, `integrationLatency` is non-zero in the access
   log) and API Gateway invokes `cache-api`.
4. The function `GET`s `item:42` from Valkey over TLS, finds nothing, wins `SET item:42:lock 1 NX EX 5`,
   reads DynamoDB through the gateway endpoint, writes `SET item:42 <json> EX 300+rand(0,60)` and returns
   `200` with `X-App-Cache: MISS`, `Cache-Control: public, max-age=60`, `ETag`, `Vary: Accept-Encoding`
   and an EMF line `CacheMisses=1`. A concurrent caller that lost the lock sleeps 100 ms, re-reads and
   finds the value: one database read per key per expiry, however many callers arrive.
5. API Gateway stores the response for 60 s under `{id}=42, v=<absent>`; CloudFront stores it for
   `max-age=60` (capped by `MaxTTL` 3,600 s), compresses it and returns it; the browser keeps it 60 s.
6. Reload within a minute: browser cache, no network. Another user nearby: `X-Cache: Hit from cloudfront`,
   about 10 ms. Another continent: CloudFront miss, stage cache hit, no Lambda, about 50 ms. After the API
   TTL: Lambda runs, Valkey hit (`X-App-Cache: HIT`), no DynamoDB read, about 20 ms of integration latency.
7. An unknown id stores the sentinel `__miss__` for 30 s and answers `404`, which CloudFront caches for
   10 s: a scraper walking ids costs one DynamoDB read per id per 30 s.

A write of `PUT /items/42` (SigV4-signed, sent to the regional API URL, not through CloudFront):

8. API Gateway authorises the caller with IAM, skips the cache and invokes the function, which `PutItem`s
   to DynamoDB and then `SET`s the new JSON with a fresh jittered TTL (`WriteMode=write-through`) or `DEL`s
   the key (`invalidate`). `DELETE` always `DEL`s.
9. The table stream delivers the change to `cache-invalidator` within about a second, which `DEL`s
   `item:42` again: redundant for an API write, essential for a console, batch or DMS write and for an
   `INSERT` that must evict a `__miss__` sentinel. Worst case is one stale read between the write and the `DEL`.
10. The edge and API caches keep the old response until their TTLs expire (60 s dev, 120 s prod) unless a
    principal with the `api-cache-invalidation` policy sends a signed `GET` with `Cache-Control: max-age=0`
    or the client changes `?v=`. That is the staleness contract: `EdgeMaxAge + ApiCacheTtl` for anonymous
    readers, about a second for the application cache.

The strategies used, and the ones deliberately not used:

| Strategy | How it works | Used here | Pros | Cons |
|---|---|---|---|---|
| Cache-aside (lazy loading) | Application reads cache; on miss reads the store and writes the cache | `cache-api` on Valkey | Only requested data is cached; cache failure degrades to the store; any store, any shape | Miss penalty (two round trips); application owns key naming, TTL and invalidation; stampedes without a lock |
| Read-through | The cache itself fetches from the store on a miss | DAX item cache; CloudFront and the API stage cache are read-through HTTP caches | Zero application code; consistent key derivation | Only for stores the cache understands; cache outage is on the request path |
| Write-through | Every write goes to the store and then the cache | DAX writes; `WriteMode=write-through` in the function | Reads after writes are hits; cache is rarely stale for writes through this path | Write latency includes the cache; writes to never-read keys waste space; other writers bypass it |
| Invalidate on write | Write the store, delete the key | `WriteMode=invalidate`; the stream invalidator | Simple; no double-write ordering bugs; less churn for write-heavy keys | Next read is a miss (and a stampede candidate) |
| Write-behind (write-back) | Write the cache, flush to the store asynchronously | Not implemented | Lowest write latency, batches writes | Data loss if the cache dies before the flush; needs a durable queue (SQS) and idempotent replays to be safe |
| Refresh-ahead | Re-fetch popular keys shortly before they expire | Not implemented; probabilistic early expiration is described under Scaling | No miss penalty on hot keys | Guesswork about which keys deserve it; wasted refreshes |

## Well-Architected review

The [performance efficiency pillar page](../../docs/well-architected/performance-efficiency.md) has the
framework text; this section records how the pattern answers the questions.

### Operational excellence

* **OPS 4, OPS 8**: every layer publishes a hit ratio (CloudFront `CacheHitRate`, API
  `CacheHitCount`/`CacheMissCount`, the function's EMF counters, DAX `ItemCacheHits`/`Misses`) and the
  dashboard shows them in funnel order, so "why is the database busy" is a one-screen question.
* **OPS 10**: one composite alarm pages; hit-ratio, eviction and pinning alarms are efficiency signals.
  The access log records `latency` and `integrationLatency`, so a stage cache hit is distinguishable
  from a fast miss.

### Security

* **SEC 2, SEC 3**: writes require SigV4; the proxy requires IAM tokens and holds the only copy of the
  database password; one role per function scoped to one table, stream and queue with KMS `ViaService`
  conditions; cache invalidation is a separate managed policy.
* **SEC 5, SEC 7**: five security groups chain Lambda → Valkey/DAX/proxy → database, data subnets have
  no internet route, and only anonymous public responses are cached at shared layers.
* **SEC 8, SEC 9**: one rotating CMK for the table, cache, database, secret, queue, topic and logs; TLS
  on every hop (Valkey, DAX, proxy plus `require_secure_transport`, `https-only` origin, `redirect-to-https`
  viewers); the stage cache is encrypted.

### Reliability

* **REL 5**: the read function fails open (a cache error is a miss), the invalidator fails closed
  (retries, bisect, DLQ); `MinTTL 0` lets the origin opt out with `no-store`; 5xx are cached 1 s only;
  the NX lock and the proxy's borrow queue are back-pressure mechanisms.
* **REL 6, REL 9, REL 11**: 19 alarms with sample-size floors and one composite; RDS backups (35 days
  prod), PITR on the table, daily Valkey snapshots for a warm restart; Multi-AZ RDS behind the proxy,
  three DAX nodes, Multi-AZ serverless cache, two AZs of Lambda subnets, a NAT gateway per AZ in prod.

### Performance efficiency

* **PERF 1, PERF 3**: a strategy per layer according to who knows the keys: HTTP semantics at the edge
  and API, cache-aside where the application does, read/write-through where the service can (DAX);
  TTL plus jitter, negative caching and stampede protection bound the miss rate; DAX and RDS Proxy
  shield the stores from repeated reads and connection churn.
* **PERF 4**: `http2and3`, Brotli and gzip at the edge, Origin Shield in prod, gateway endpoints,
  `MinimumCompressionSize` on the API.

### Cost optimization

* **COST 5, COST 6, COST 7**: every layer is priced against the origin cost it removes (see the
  hit-ratio economics); the stage cache is optional (`ApiCacheEnabled`); serverless Valkey with ceilings
  instead of nodes, `dax.t3.small`, `db.t4g.micro`, on-demand DynamoDB, arm64 Lambda, `PriceClass_100`.
* **COST 9**: caches shape demand so the origin is sized for misses, not traffic; `CacheMaxEcpuPerSecond*`,
  `CacheMaxStorageGb*` and stage throttling keep a traffic spike from becoming a bill spike.

### Sustainability

* **SUS 2, SUS 3**: an edge hit avoids compute, a database read and the network between them; moving
  from 90 % to 99 % hits removes 90 % of the remaining origin work; serverless caching follows the
  working set rather than a provisioned peak.
* **SUS 4, SUS 5**: TTLs and eviction keep only live data in memory, 30-day logs in dev; Graviton
  wherever offered (`arm64` Lambda, `db.t4g`/`db.m7g`).

## Failure modes and resilience

| Failure | Blast radius | Detection | Mitigation |
|---|---|---|---|
| Valkey unreachable or throttled (ECPU ceiling) | Every read becomes a DynamoDB read; latency rises ~10 ms; no errors | `valkey-throttled`, `app-cache-hit-ratio-low`, `db-cpu-high` if RDS were the store; `/health` reports `cache: down` | Fail-open client; edge and API caches keep absorbing most traffic; raise `CacheMaxEcpuPerSecond*`; the invalidator DLQ collects missed invalidations to replay |
| Working set exceeds the storage ceiling | Evictions, hit ratio falls, origin load rises | `valkey-evictions`, `dax-evictions` | Raise `CacheMaxStorageGb*` or shorten TTLs; check for unbounded key spaces (per-request keys) |
| Hot key expiry under load (stampede) | One key, but potentially thousands of concurrent origin reads | Spike in `CacheMisses` with flat `Invocations`; DynamoDB throttles | `SET NX` lock with 5 s expiry and 100 ms wait; jitter spreads expiries; edge and API TTLs collapse most concurrency before Lambda |
| Stream invalidator failing (cache unreachable, bad record) | Stale application-cache entries for up to `CacheTtlSeconds` + jitter | `invalidator-errors`, `invalidator-dlq` | Bisect, 5 retries, 1 h max record age, DLQ with 14-day retention; flush or `DEL` the parked keys, then redrive |
| Write made outside the API (console, batch, DMS) | One stale read per key until the stream `DEL` lands (~1 s) | `CacheInvalidations` metric rises without API writes | The invalidator is exactly for this; edge/API caches still hold the old response until TTL: keep `ApiCacheTtlSeconds` and `EdgeMaxAgeSeconds` at the staleness you can sell |
| Cache key too wide (cookies, headers, random query strings) | Edge hit rate collapses; origin sees unique requests | `edge-hit-rate-low`, `api-cache-hit-ratio-low` | Query allowlist `[v]`, no cookies, no headers, viewer-request normalisation; 404 negative caching against id scanning |
| RDS Multi-AZ failover | Applications connected through the proxy see a few seconds of queued queries instead of 60-120 s of connection errors | RDS event to the alarm topic; `proxy-borrow-latency` blip | RDS Proxy holds client connections and reconnects to the new primary; `ConnectionBorrowTimeout` 120 s queues rather than fails |
| Connection storm from Lambda scaling | Without the proxy: `Too many connections`, database CPU spent on handshakes | `proxy-db-connections-high`, `proxy-borrow-latency`, `ClientConnections` vs `DatabaseConnections` on the dashboard | The pool is capped at 90 % of `max_connections`; excess clients queue up to 120 s; raise `max_connections` or reduce concurrency |
| Session pinning defeats multiplexing | The pool behaves like one connection per client | `proxy-pinned-sessions` (> 5) | Remove `SET` statements, temp tables, `LOCK TABLES`, prepared statements over 16 KB; `EXCLUDE_VARIABLE_SETS` covers benign variable sets |
| DAX node loss | dev: cache gone until the node returns (reads fall through to DynamoDB); prod: two nodes keep serving | `dax-faults`, cluster events on the alarm topic | `ReplicationFactor 3` in prod across the data subnets' AZs; the DAX client retries on the remaining nodes |
| AZ loss | Lambda ENIs, Valkey, DAX replicas, RDS standby and one NAT gateway remain in the other AZ | Composite alarm, `edge-5xx-rate` | Every layer is in two AZs; prod has a NAT gateway per AZ; the isolated data tier needs no NAT. A Region loss is out of scope: CloudFront keeps serving cached objects until they expire |

RTO and RPO. The caches hold no data of record, so their RPO is irrelevant and their RTO is the time to
warm: seconds for the edge and API caches, one `CacheTtlSeconds` for the application cache from cold, near
zero when ElastiCache restores the last daily snapshot. The stores set the real numbers: DynamoDB with PITR
gives an RPO of seconds and an RTO of a table restore (minutes to hours by size); RDS Multi-AZ gives an RPO
of zero and an RTO of one to two minutes for an instance or AZ failure, which the proxy hides from clients
as a pause of a few seconds.

## Scaling and performance

**Choosing TTLs.** A TTL is a staleness budget, not a performance knob: start from "how long may a reader
see the old value" and subtract the invalidation you can rely on. The application cache is invalidated by
the stream within a second, so its TTL (300 s dev, 600 s prod) is only a safety net and can be long. The
edge and API caches have no invalidation path except an authorised `max-age=0` or a new `?v=`, so their
TTLs (60 s dev, 120 s prod, `EdgeMaxTtlSeconds` as the ceiling) *are* the staleness contract. Keep TTLs
increasing towards the origin (browser ≤ edge ≤ API ≤ application) so a refill at an inner layer is a hit,
and add **jitter**: `CacheTtlJitterSeconds` (about 20 % of the TTL) spreads the expiry of keys written together.

**Stampedes (thundering herd).** When a popular key expires, every concurrent reader misses at once.
Defences, in the order applied here: the edge and API caches collapse concurrent misses per location and
per stage (Origin Shield collapses them across all edges into one origin request, which is why it exists);
the function takes a `SET item:<id>:lock 1 NX EX 5` **lock** so exactly one caller rebuilds while the
others wait 100 ms and re-read (the 5 s expiry means a crashed rebuilder cannot wedge the key); where even
one slow rebuild per expiry is too many, **probabilistic early expiration** (store the write time and fetch
cost with the value, recompute when `now - beta * cost * ln(random()) >= expiry`) refreshes the key just
before it would expire, with no lock; and in-process **request coalescing** (one in-flight fetch per key
per environment) suits long-running servers more than Lambda.

**Hot keys.** A serverless cache shards automatically, but one key still lives on one shard and a very hot
key can throttle it while the rest idles. Read hot keys from the reader endpoint (port 6380, eventually
consistent), replicate them under N suffixes (`item:42#0..7`) and pick one at random, or memoise them in
the Lambda environment for a few seconds. The edge and API layers already turn a globally hot item into
one request per TTL per location, the cheapest mitigation of all.

**Sizing and eviction.** Size for the working set, not the data set: 100 k items of 2 KB is 200 MB,
well inside the 5 GB dev ceiling. At `DataStorage.Maximum` a serverless cache evicts least-recently-used
keys that carry a TTL and rejects writes with out-of-memory errors if none does, so every key here has
one, including locks and negative entries. On a node-based cluster the same choice is `maxmemory-policy`:
`allkeys-lru` for a pure cache, `volatile-lru` when the cluster also holds keys that must survive
(sessions without TTL, rate-limit counters), `noeviction` only for a datastore. Any eviction fires
`valkey-evictions` / `dax-evictions`: the hit ratio falls below what the TTLs promise and the shortfall
becomes origin load.

**Sessions.** Sessions are the one cache whose loss users notice. Keep them in the application cache under
their own prefix with a sliding TTL (`EXPIRE` on every request), never at CloudFront or in the stage cache,
and in a busy shop in a second cache so a catalogue import cannot evict them.

**HTTP cache headers.** Successful reads carry `Cache-Control: public, max-age=60` (`no-store` on writes,
health and errors), an `ETag` so clients and CloudFront revalidate with `If-None-Match` and get `304 Not
Modified`, and `Vary: Accept-Encoding` because the edge compresses. `public` lets shared caches store the
response; personalised responses carry `private, no-store`. `s-maxage` keeps objects longer in shared
caches than in browsers; `stale-while-revalidate` and `stale-if-error` (both honoured by CloudFront) hide
refreshes and origin outages. Never emit `Vary: Cookie` or `Vary: User-Agent` at a CDN: every variant is a
separate object and the hit ratio goes to zero.

**RDS Proxy.** Lambda scaling is the connection storm in its purest form: 500 concurrent environments are
500 connections opened and torn down as environments churn, and MySQL spends its time on handshakes. The
proxy multiplexes them onto at most 90 % of `max_connections` (90 in dev, 1,800 in prod), keeps 50 % warm
and queues borrowers for up to 120 s, so a burst becomes latency instead of `Too many connections`. On a
Multi-AZ failover it keeps client sockets open and reconnects to the new primary itself, cutting the
visible outage from 60-120 s to a few seconds. The trade-off is **pinning**: a session that changes
connection state (`SET` variables, temp tables, `LOCK TABLES`, prepared statements, queries over 16 KB) is
pinned to its database connection until disconnect and stops sharing; `EXCLUDE_VARIABLE_SETS` declares
variable sets safe, and `DatabaseConnectionsCurrentlySessionPinned` shows when the application defeats the
pool anyway.

## Security controls

* **Cache only what everybody may see.** The edge and API layers cache anonymous `GET /items/{id}`; the
  cache policy forwards no cookies and keys on no headers, so per-user data or PII behind this policy
  would be served to the next visitor. Authenticated reads must bypass the shared caches (`no-store`, a
  behaviour with `CachingDisabled`) or carry the identity in the key; this pattern keeps them out. The
  `AllViewerExceptHostHeader` policy forwards `Authorization` to the origin without keying on it: never
  put an authenticated `GET` behind that combination.
* **Writes are signed and never cached.** `PUT` and `DELETE` use `AWS_IAM` and go to the regional API
  URL; CloudFront only allows `GET`, `HEAD` and `OPTIONS`.
* **Invalidation is a permission.** Per-entry invalidation requires `execute-api:InvalidateCache` (the
  `api-cache-invalidation` managed policy); an unauthorised `max-age=0` is served from the cache with a
  header saying so. A full flush is `apigateway:DELETE` on the stage's `cache/data` resource.
* **Network chain.** Lambda ENIs may reach Valkey (6379-6380), DAX (9111) and the proxy (3306) and nothing
  else; the database accepts the proxy SG only; the caches' egress is a loopback rule; data subnets have
  no internet route; flow logs land in an encrypted log group.
* **Identity and secrets.** One role per function scoped to one table, stream, queue and KMS `ViaService`
  condition; the DAX service role holds the table permissions; the proxy role reads one secret and
  requires IAM tokens (`rds-db:connect`); the database password is generated and rotated by RDS in Secrets
  Manager and never leaves it.
* **Encryption.** One rotating CMK for DynamoDB, the cache, RDS storage and Performance Insights, the
  secret, the DLQ, the topic and every log group; DAX uses an AWS-owned key with TLS on the endpoint; the
  stage cache is encrypted; `require_secure_transport=1` on MySQL.
* **Abuse resistance.** Stage throttling (200/400 dev, 2,000/4,000 prod), query-string normalisation
  against cache fragmentation, negative caching against id enumeration, `DataTraceEnabled: false` so
  bodies never reach the logs, the managed `SecurityHeadersPolicy`.

## Cost model

Indicative monthly figures for `us-east-1`, on-demand pricing, rounded: the shape of the bill and its
levers, not a quote. Prod assumes 100 M edge requests a month, a 5 GB Valkey working set and 90 % hits at every layer.

| Item | dev | prod | Notes |
|---|---|---|---|
| NAT gateways | 35 | 70 | 1 vs 2 gateways plus a little data; DynamoDB and S3 use free gateway endpoints |
| DAX | 30 | 1,000 | 1 × `dax.t3.small` vs 3 × `dax.r5.large`; the largest line and the first lever |
| RDS for MySQL | 15 | 280 | `db.t4g.micro` single-AZ, 20 GB vs `db.m7g.large` Multi-AZ, 100 GB, 35-day backups |
| RDS Proxy | 22 | 22 | Priced per vCPU of the instance (2 vCPU minimum) |
| ElastiCache Serverless for Valkey | 7 | 310 | 100 MB minimum at ~USD 0.084/GB-hour vs 5 GB stored plus ECPUs (~USD 0.0023 per million) |
| API Gateway | 15 | 65 | 0.5 GB stage cache (~USD 15) vs 1.6 GB (~USD 28) plus 10 M requests at USD 3.50/M |
| CloudFront | 3 | 140 | Additional metrics only vs 100 M HTTPS requests, ~200 GB out, CloudFront Functions, Origin Shield on the misses |
| Lambda, DynamoDB, SQS | 1 | 10 | 1 M invocations and 100 k table reads a month after the caches |
| CloudWatch, X-Ray, KMS, Secrets Manager, flow logs | 12 | 30 | 19 alarms, composite alarm, dashboard, logs at 30 vs 365 days, 3 custom EMF metrics |
| **Total** | **≈ 140** | **≈ 1,900** | |

**Hit-ratio economics.** A cache is paid per hour, a miss per request, so the number that matters is the
*miss* rate: going from 90 % to 99 % hits is not a 10 % improvement but a tenfold cut in origin work. Take
100 M anonymous reads a month. A request past CloudFront costs about USD 3.50 per million at API Gateway;
one past the stage cache adds roughly USD 0.60 per million for Lambda (512 MB, ~50 ms) and, if it also
misses Valkey, USD 0.125 per million read units at DynamoDB.

| Edge hit ratio | Requests reaching API Gateway | API Gateway cost | Reaching Lambda (API cache 90 %) | Lambda + DynamoDB cost |
|---|---|---|---|---|
| 90 % | 10 M | USD 35 | 1 M | ≈ USD 0.75 |
| 99 % | 1 M | USD 3.50 | 100 k | ≈ USD 0.08 |

Per-request stores show the saving on the bill; a provisioned database shows it as capacity. At
1,000 reads/s, a 90 % application-cache hit ratio sends 100 reads/s to MySQL and 99 % sends 10: the first
needs the `db.m7g.large` (USD 280 Multi-AZ), the second runs on a `db.t4g.medium` (about USD 100) with the
same headroom. The nine points between 90 and 99 are worth more than the previous ninety.

Levers, largest first: DAX node type and count (or no DAX when the application cache already covers the
table); `CacheMaxStorageGb*` and TTLs (storage is the Valkey bill); a node-based `cache.r7g` cluster past a
few tens of GB; `ApiCacheEnabled=false` in dev; `PriceClass_100`; the RDS class once the hit ratio is proven.

## Observability

Every hit-ratio alarm uses `IF(hits + misses < MinimumSampleSize, 1, hits / (hits + misses))` (50 requests
per 5 minutes in dev, 500 in prod) so a quiet cache reads as healthy, not as noise. Alarm names are prefixed `<project>-<env>-`.

| Layer | Metric (namespace) | Alarm | Fires when |
|---|---|---|---|
| Edge | `CacheHitRate` (AWS/CloudFront, us-east-1 only) | `edge-hit-rate-low` | < 70 % (80 % prod) for 3 × 5 min |
| Edge | `5xxErrorRate` | `edge-5xx-rate` | > 5 % for 3 of 5 min; part of the composite |
| API | `CacheHitCount` / `CacheMissCount` (AWS/ApiGateway) | `api-cache-hit-ratio-low` | ratio < 0.7 (0.8 prod) for 3 × 5 min |
| API | `5XXError`, `Latency` p99 | `api-5xx`, `api-latency-p99` | > 10/min, > 1,000 ms (500 ms prod); both in the composite |
| Application | `CacheHits` / `CacheMisses` (`<project>/<env>`, Layer=application, EMF) | `app-cache-hit-ratio-low` | ratio < 0.7 (0.8 prod); the number the application team owns |
| Application | `CacheHits` / `CacheMisses`, `Evictions`, `ThrottledCmds` (AWS/ElastiCache, `clusterId`) | `valkey-hit-ratio-low`, `valkey-evictions`, `valkey-throttled` | ratio < 0.7; any eviction; any throttled command for 2 of 3 min |
| DAX | `ItemCacheHits` / `ItemCacheMisses`, `EvictedSize`, `FaultRequestCount` (AWS/DAX, `ClusterId`) | `dax-hit-ratio-low`, `dax-evictions`, `dax-faults` | ratio < 0.7; any eviction; any fault for 3 of 5 min |
| RDS Proxy | `DatabaseConnectionsCurrentlySessionPinned`, `DatabaseConnections`, `DatabaseConnectionsBorrowLatency` (AWS/RDS, `ProxyName`) | `proxy-pinned-sessions`, `proxy-db-connections-high`, `proxy-borrow-latency` | > 5 pinned; > 80 connections (1,600 prod); > 1 s average borrow |
| Database | `CPUUtilization` (AWS/RDS) | `db-cpu-high` | > 80 % for 15 min: the caches are not absorbing enough |
| Functions | `Errors` (AWS/Lambda) | `cache-api-errors`, `invalidator-errors` | > 5 in 3 of 5 min; any error (the invalidator fails closed) |
| Invalidation | `ApproximateNumberOfMessagesVisible` (AWS/SQS) | `invalidator-dlq` | any parked batch |

`APPLICATION-UNHEALTHY` is the composite alarm to route to on-call: `api-5xx OR api-latency-p99 OR
cache-api-errors`, plus `edge-5xx-rate` in us-east-1 (CloudFront metrics only exist there, so
`40-observability` creates the two edge alarms under an `IsUsEast1` condition and pins the dashboard's
CloudFront widgets to that Region). Hit-ratio, eviction and pinning alarms are efficiency signals, not pages.

The dashboard `<project>-<env>-caching` shows the four hit ratios side by side, then one row per layer in
request order: edge requests, hit rate, origin latency and error rates; API hits vs misses and `Latency`
vs `IntegrationLatency` (the gap is what the stage cache served); the function's EMF counters and Lambda
errors; Valkey ECPUs, bytes and p99 latency; DAX item and query caches; proxy client vs database vs pinned
connections, borrow latency and RDS CPU. The JSON access log (`/<project>/<env>/caching/api-access`)
records `latency` and `integrationLatency` per request; responses carry `X-App-Cache: HIT|MISS` and
CloudFront adds `X-Cache`, so one `curl -I` shows which layer answered. Both functions and the stage have
X-Ray active tracing.

## Deployment

Prerequisites: AWS CLI v2 with credentials for the target account, Python 3 (the deploy script merges
parameters with it), `cfn-lint`, two AZs, and no `AWS::ApiGateway::Account` managed by another stack (see
the notes). CloudFront alarms are only created in `us-east-1`; everything else deploys in any Region that
offers ElastiCache Serverless, DAX and RDS Proxy.

| Order | Stack (`<project>-<env>-caching-strategies-<layer>`) | Creates | Depends on exports of |
|---|---|---|---|
| 1 | `00-network` | VPC 10.24.0.0/16, 6 subnets in 2 AZs, 1-2 NAT gateways, S3 and DynamoDB gateway endpoints, 5 security groups, KMS key + alias, SNS alarm topic (+ e-mail), VPC flow logs | none |
| 2 | `10-data` | DynamoDB `items` table with stream, DAX role/subnet group/parameter group/cluster, RDS subnet and parameter groups, MySQL instance with managed secret, RDS Proxy role/proxy/target group | `00-network` |
| 3 | `20-cache` | Log groups, ElastiCache Serverless for Valkey, invalidator DLQ, two roles, `cache-api` and `cache-invalidator` functions, stream event source mapping | `00-network`, `10-data` |
| 4 | `30-edge-api` | Access log group, REST API, resources and methods, deployment, account CloudWatch role, stage with cache, invalidation policy, CloudFront cache policy, function, distribution, monitoring subscription | `00-network`, `20-cache` |
| 5 | `40-observability` | 19 alarms (17 outside us-east-1), composite alarm, dashboard | `00-network`, `10-data`, `20-cache`, `30-edge-api` |

```bash
# from the repository root; PROJECT_NAME defaults to app-patterns
scripts/deploy-pattern.sh patterns/24-caching-strategies dev

# prod: per-AZ NAT, 3 DAX nodes, Multi-AZ RDS, Origin Shield, PriceClass_All, longer TTLs and retention
scripts/deploy-pattern.sh patterns/24-caching-strategies prod AlarmEmail=oncall@example.com

# a single layer, or a command-line override (wins over the parameter files); ApiCacheEnabled=false drops the stage cache
ONLY=20-cache scripts/deploy-pattern.sh patterns/24-caching-strategies dev WriteMode=invalidate
```

Parameter files under `parameters/<env>/` are merged per layer. dev only sets `30-edge-api`
(`ApiCacheEnabled=true`, `ApiCacheTtlSeconds=60`, `EdgeDefaultTtlSeconds=60`). prod sets `AlarmEmail`
(replace the placeholder), `dax.r5.large`, `db.m7g.large` with 100 GB, `ProxyIamAuth=REQUIRED`, a
100 GB / 100,000 ECPU/s cache with `CacheTtlSeconds=600` and `CacheTtlJitterSeconds=120`, a 1.6 GB stage
cache with a 120 s TTL, 2,000/4,000 req/s throttling, `EdgeMaxTtlSeconds=86400`, `PriceClass_All`, and
raises the alarm floors (`HitRatioThreshold=0.8`, `CloudFrontHitRateThresholdPercent=80`,
`MinimumSampleSize=500`, `ApiLatencyP99ThresholdMs=500`, `DbPoolConnectionsThreshold=1600`).

Notes:

* Two patterns deployed with the same `PROJECT_NAME` in the same account and Region collide on export
  names (`<project>-<env>-KmsKeyArn`, `-AlarmTopicArn`, `-VpcId`, `-TableName`, ...). Use a different
  `PROJECT_NAME` per pattern, for example `PROJECT_NAME=cache24 scripts/deploy-pattern.sh ...`.
* `10-data` uses `Transform: AWS::LanguageExtensions` for conditional deletion policies; the deploy
  script passes `CAPABILITY_AUTO_EXPAND`. It takes 15-25 minutes (RDS, then the proxy); `30-edge-api`
  another 5-10 for CloudFront.
* `ApiGatewayAccount` is a singleton per account and Region; if another stack manages it, remove the
  resource and the stage's `DependsOn`. After changing a method, rename `ApiDeployment`.
* The DAX cluster has no fixed name (20-character limit); the `DaxClusterName` export carries the
  generated one. `OriginShieldRegion` only matters in prod, in Regions without Origin Shield.

## Validation

Functional (dev, `PROJECT_NAME=app-patterns`). Signed requests use [`awscurl`](https://github.com/okigan/awscurl)
(`pip install awscurl`), which handles session tokens; resolve the endpoints from the exports first:

```bash
P=app-patterns-dev
ex() { aws cloudformation list-exports --query "Exports[?Name=='$P-$1'].Value" --output text; }
CDN=$(ex DistributionDomainName); API=$(ex ApiUrl); TABLE=$(ex TableName)

# 1. seed an item: writes are SigV4-signed and go to the regional API, never through CloudFront
awscurl --service execute-api -X PUT -d '{"name":"Widget","price":"9.99"}' "$API/items/42"

# 2. miss, then hit, through every layer: the headers tell you which layer answered
for i in 1 2 3; do curl -s -D - -o /dev/null -w 'total %{time_total}s\n' "https://$CDN/items/42" \
  | grep -i -E '^(x-cache|x-app-cache|age|cache-control|etag|total)'; echo; done
#   1st: X-Cache: Miss from cloudfront, X-App-Cache: MISS, ~300-600 ms (cold function + DynamoDB)
#   2nd: X-Cache: Hit from cloudfront, Age: n, ~10-30 ms; no X-App-Cache because Lambda did not run

# 3. the API stage cache alone: call the regional URL twice; a hit has an empty integrationLatency in the access log
curl -s -D - -o /dev/null -w 'total %{time_total}s\n' "$API/items/42" | grep -i -E '^(x-app-cache|total)'
aws logs tail "/app-patterns/dev/caching/api-access" --since 5m --format short | tail -2

# 4. per-entry invalidation: signed GET with Cache-Control: max-age=0 (needs the api-cache-invalidation policy);
#    unsigned, the header is ignored and the response comes from the cache with a Cache-Control header saying so
awscurl --service execute-api -H 'Cache-Control: max-age=0' "$API/items/42"

# 5. event-driven invalidation: change the item outside the API, watch the DEL land, read the new value
aws dynamodb put-item --table-name "$TABLE" \
  --item '{"pk":{"S":"item:42"},"id":{"S":"42"},"name":{"S":"Widget v2"},"price":{"S":"10.99"}}'
aws logs tail "/app-patterns/dev/caching/invalidator" --since 2m --format short   # "CacheInvalidations": 1, "keys": ["item:42"]
curl -s "$API/items/42?v=2"    # new edge/API key, app cache DELeted: a MISS that returns "Widget v2"

# 6. hit metrics per layer, last 30 min (GNU date; on macOS use: date -u -v-30M +%FT%TZ)
S=$(date -u -d '-30 min' +%FT%TZ); E=$(date -u +%FT%TZ)
for m in CacheHits CacheMisses; do aws cloudwatch get-metric-statistics --namespace app-patterns/dev --metric-name $m \
  --dimensions Name=Layer,Value=application --statistics Sum --period 1800 --start-time $S --end-time $E \
  --query 'Datapoints[0].Sum' --output text; done
aws cloudwatch get-metric-statistics --namespace AWS/ElastiCache --metric-name CacheHits \
  --dimensions Name=clusterId,Value=$(ex CacheName) --statistics Sum --period 1800 --start-time $S --end-time $E
aws cloudwatch get-metric-statistics --namespace AWS/DAX --metric-name ItemCacheHits \
  --dimensions Name=ClusterId,Value=$(ex DaxClusterName) --statistics Sum --period 1800 --start-time $S --end-time $E
#   DAX stays at zero until a client uses its endpoint (the demo function reads DynamoDB directly, see Variations)

# 7. RDS Proxy with an IAM token, from a CloudShell VPC environment or an instance holding the app security group;
#    the caller needs rds-db:connect on arn:aws:rds-db:<region>:123456789012:dbuser:<proxy prx- id>/dbadmin
PROXY=$(ex ProxyEndpoint); TOKEN=$(aws rds generate-db-auth-token --hostname "$PROXY" --port 3306 --username dbadmin)
mysql -h "$PROXY" -u dbadmin --password="$TOKEN" --ssl-mode=REQUIRED --enable-cleartext-plugin -e 'SELECT @@hostname'
aws cloudwatch get-metric-statistics --namespace AWS/RDS --metric-name DatabaseConnectionsCurrentlySessionPinned \
  --dimensions Name=ProxyName,Value=$(ex ProxyName) --statistics Maximum --period 60 --start-time $S --end-time $E
#   `SET @x = 1` or `CREATE TEMPORARY TABLE` in the session raises the pinned count; SELECTs alone keep it at 0
```

Failure injection: cut the function off from Valkey and prove that reads still succeed (fail open) while
invalidations queue up (fail closed). Warm environments may keep an already-tracked connection for a
while; the effect is immediate for new environments and for the invalidator's next batch. Then load test
the funnel with any HTTP tool against `https://$CDN/items/42` and watch the dashboard: requests pile up at
the edge, `Invocations` stays flat, and a `?v=$RANDOM` variant moves them one layer down.

```bash
CSG=$(ex CacheSecurityGroupId); ASG=$(ex AppSecurityGroupId)
aws ec2 revoke-security-group-ingress --group-id "$CSG" --protocol tcp --port 6379-6380 --source-group "$ASG"
curl -s "$API/health"                                            # {"status": "ok", "cache": "down"} after the 2 s socket timeout
curl -s -D - -o /dev/null "$API/items/42?v=3" | grep -i -E '^(http|x-app-cache)'   # HTTP/2 200, X-App-Cache: MISS
aws dynamodb put-item --table-name "$TABLE" --item '{"pk":{"S":"item:7"},"id":{"S":"7"}}'   # invalidator-errors, then invalidator-dlq
aws ec2 authorize-security-group-ingress --group-id "$CSG" --protocol tcp --port 6379-6380 --source-group "$ASG"
```

## Cleanup

```bash
scripts/destroy-pattern.sh patterns/24-caching-strategies dev     # reverse order, 40 -> 00; CloudFront takes 10-15 min
```

In prod, switch deletion protection off on the table and the database first; the table is retained and
the database leaves a final snapshot, both to delete by hand. The KMS key is retained in every environment:
schedule its deletion (`PendingWindowInDays` 7 dev / 30 prod). `30-edge-api` deletes the IAM role that the
account-level API Gateway logging setting points at; if other APIs in the account log through it, point
the setting at another role first.

## Variations and related patterns

* **Use DAX from the function.** Grant `dax:GetItem`, `dax:PutItem`, `dax:DeleteItem` on the cluster ARN
  to `ApiFunctionRole`, pass the `DaxEndpointUrl` export as an environment variable, ship
  `amazon-dax-client` in a layer and swap `boto3.resource("dynamodb")` for the DAX client: the cache-aside
  code disappears, reads become read-through with a 300 s item TTL, writes write-through.
* **Use RDS Proxy from the function.** Ship `pymysql` in a layer, grant `rds-db:connect` on the proxy's
  `dbuser` ARN, call `generate-db-auth-token` per connection and connect to the `ProxyEndpoint` export
  with TLS; one connection per environment, no `SET` statements, to stay unpinned.
* **HTTP API instead of REST** (no stage cache, about a third of the price per request; CloudFront and
  Valkey carry the caching); **node-based ElastiCache** (`cache.r7g`, cluster mode, `allkeys-lru`, reserved
  nodes) once the working set is large and steady; **write-behind** through SQS only with idempotent writes
  and a tolerance for losing the queue; `stale-while-revalidate` and `stale-if-error` at the edge.
* Related: the [three-tier web app](../01-three-tier-web-app/) (ElastiCache as a session store behind
  EC2), the [serverless web app](../02-serverless-web-app/) (the same API without caches), the
  [static website with CDN](../04-static-website-cdn/) (CloudFront for objects rather than APIs),
  [queue-based load leveling](../07-queue-based-load-leveling/) and the [databases decision guide](../../docs/decision-guides/databases.md).

## Real-world examples

* **Retail**: product and price endpoints at the edge with a 60-120 s TTL; stock levels `no-store`, read
  through DAX with consistent reads at checkout only.
* **Media and publishing**: article and feed APIs with long edge TTLs invalidated per URL on publish;
  Origin Shield so a breaking story is one origin request, not one per continent.
* **Gaming**: leaderboards and profiles in Valkey sorted sets and hashes, sessions with sliding TTLs.
* **Financial services**: reference data (instruments, FX rates, holidays) cached for minutes; balances
  never cached at shared layers; RDS Proxy in front of the ledger for Lambda-based APIs.
* **SaaS**: tenant configuration and feature flags with stream-driven invalidation, visible in about a
  second across hundreds of environments.
* **Travel**: fare searches cached 30-60 s under a normalised query key, one supplier call a minute.

## References

* [Database caching strategies using Redis (AWS whitepaper)](https://docs.aws.amazon.com/whitepapers/latest/database-caching-strategies-using-redis/welcome.html) and [caching best practices](https://aws.amazon.com/caching/best-practices/)
* [Amazon ElastiCache Serverless](https://docs.aws.amazon.com/AmazonElastiCache/latest/dg/WhatIs.html) and [caching strategies](https://docs.aws.amazon.com/AmazonElastiCache/latest/dg/Strategies.html)
* [Amazon DynamoDB Accelerator (DAX)](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/DAX.html) and [DynamoDB Streams with Lambda](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/Streams.Lambda.html)
* [Amazon RDS Proxy](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/rds-proxy.html) and [avoiding pinning](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/rds-proxy-pinning.html)
* [API Gateway caching](https://docs.aws.amazon.com/apigateway/latest/developerguide/api-gateway-caching.html)
* [CloudFront cache key and cache policies](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/controlling-the-cache-key.html), [managing expiration](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/Expiration.html), [Origin Shield](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/origin-shield.html), [CloudFront Functions](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/cloudfront-functions.html)
* [CloudWatch Embedded Metric Format](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/CloudWatch_Embedded_Metric_Format_Specification.html)
* [RFC 9111: HTTP Caching](https://www.rfc-editor.org/rfc/rfc9111)
* [Well-Architected performance efficiency pillar](https://docs.aws.amazon.com/wellarchitected/latest/performance-efficiency-pillar/welcome.html)
