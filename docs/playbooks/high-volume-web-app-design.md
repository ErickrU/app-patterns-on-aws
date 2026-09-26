# Playbook: designing a high-volume distributed web application

`Dimensions: all` · `Long-term fix: patterns 01, 02, 04, 07, 15, 16, 24` · Back to the [playbook index](README.md).

## Symptom

This is a design request rather than an incident: "We are building a web application that must serve
very high volume, possibly worldwide. What are you worried about, and how would you architect it for
massive scale?"

## What is really being asked

Can you identify the single points of failure and the bottlenecks in each layer *before* they are
built, and design so that every layer scales horizontally, fails independently and degrades
gracefully? The expected answer moves from a solid baseline (load balancer, Auto Scaling, caching,
clustered database with read replicas) to the additions that make it truly high-volume (CDN,
multi-Region, cross-Region replicas, global routing, queues, serverless where it fits, CI/CD), and it
explains *why* each element is there.

## Data to collect first

Design decisions need numbers. Gather or estimate:

| Question | Why it matters | Where it comes from |
|---|---|---|
| Peak requests per second and daily volume; ratio of peak to average | Sizes the compute tier and decides serverless versus instances | Analytics of the existing product, marketing forecasts, comparable launches |
| Read/write ratio and data size and growth | Decides caching, replicas, and whether a relational store will hold | Existing database statistics or the data model |
| Geography of users and latency target (p99) | Decides Regions, CDN, and routing policy | Analytics, product requirements |
| Consistency requirements per data type | Decides which data can be eventually consistent (multi-active) and which cannot | Domain experts: money and inventory are strict; sessions and carts are not |
| Availability and recovery objectives (SLO, RTO, RPO) | Decides Multi-AZ versus multi-Region and the DR strategy | Business owners |
| Payload sizes and static/dynamic split | Decides how much the CDN removes | Front-end team |
| Compliance and data residency | Constrains Regions and encryption | Legal and security |
| Budget and team size | Constrains complexity (multi-Region active-active needs an operations team) | Sponsor |

Then run a production-scale load test in a disposable stack before launch; see the
[performance efficiency pillar](../well-architected/performance-efficiency.md).

## Dimensions to check (areas of concern)

Walk the request path and, at each hop, ask "what happens when this fails, and what happens at 10x?".

| Dimension | Concern | Design answer |
|---|---|---|
| Network and edge | DNS as a single point of failure; TLS cost; origin bandwidth; DDoS; users far from the origin | Route 53 with health checks and latency routing; CloudFront for static and cacheable dynamic content with WAF and Shield; Global Accelerator for non-cacheable APIs needing instant Regional failover |
| Compute | Stateful servers; one AZ; slow scaling; deployment downtime | Stateless tier (sessions in ElastiCache or tokens) in Auto Scaling groups or ECS services across three AZs; target tracking on requests per target; blue/green or canary deployments |
| Storage | Static files on instances; shared filesystem bottleneck | S3 for objects behind CloudFront; EFS only where shared POSIX is unavoidable |
| Database | Single writer as bottleneck and single point of failure; hot rows; connection storms | Multi-AZ; read replicas or Aurora readers; cache-aside; RDS Proxy; DynamoDB for key-value at scale; sharding by tenant when writes outgrow one writer |
| Asynchronous work | Synchronous calls to slow dependencies; spikes overwhelming back ends | SQS between producer and consumer; EventBridge for fan-out; Step Functions for multi-step flows |
| Operating system and runtime | Patching at scale; configuration drift | Immutable images or containers; Fargate or Lambda to remove hosts |
| Application | N+1 queries; no timeouts; retry storms; no idempotency | Timeouts and backoff with jitter on every call; idempotency keys; circuit breakers; feature flags |
| Operations | No visibility; manual deployments | Composite alarms, dashboards per tier, traces; CI/CD with automatic rollback |

## Target architecture

```mermaid
flowchart TB
    U([Users worldwide]) --> R53[Route 53<br/>latency + failover routing]
    R53 --> CF[CloudFront + WAF + Shield<br/>static assets, cacheable API responses]
    CF --> S3[(S3 assets)]
    CF --> GA[Global Accelerator<br/>optional, for non-cacheable APIs]
    subgraph RegionA["Region A (primary)"]
        ALBA[ALB] --> ASGA[Stateless compute<br/>ASG / ECS / Lambda, 3 AZs]
        ASGA --> CACHEA[(ElastiCache)]
        ASGA --> DBA[(Aurora writer + readers<br/>or DynamoDB)]
        ASGA --> QA[SQS / EventBridge] --> WA[Workers]
    end
    subgraph RegionB["Region B (active or warm standby)"]
        ALBB[ALB] --> ASGB[Stateless compute]
        ASGB --> CACHEB[(ElastiCache)]
        ASGB --> DBB[(Aurora Global secondary<br/>or DynamoDB Global Table)]
    end
    GA --> ALBA
    GA --> ALBB
    CF --> ALBA
    CF --> ALBB
    DBA <-.->|replication| DBB
```

Layer by layer:

1. **Edge.** Route 53 health checks and latency-based routing; CloudFront with long TTLs on versioned
   assets and short TTLs or origin-side caching for HTML and GET APIs; WAF managed rules and rate
   limits; Shield Standard (Advanced for Tier 0). Removes most bytes and a large share of requests from
   the origin. Patterns [04](../../patterns/04-static-website-cdn/) and [01](../../patterns/01-three-tier-web-app/).
2. **Compute.** Stateless services in Auto Scaling groups, ECS Fargate or Lambda across three AZs;
   scaling on requests per target with headroom; connection draining and canary deployments. Patterns
   [01](../../patterns/01-three-tier-web-app/), [02](../../patterns/02-serverless-web-app/),
   [03](../../patterns/03-microservices-ecs-fargate/).
3. **Caching.** ElastiCache for sessions, hot objects and rendered fragments; DAX for DynamoDB;
   cache-aside with jittered TTLs to avoid thundering herds. Pattern [24](../../patterns/24-caching-strategies/).
4. **Data.** Aurora with Multi-AZ writer and readers (or DynamoDB with on-demand capacity for
   key-value access at scale); RDS Proxy; PITR; the right store per access pattern. See the
   [databases decision guide](../decision-guides/databases.md).
5. **Asynchrony.** Anything not needed in the response (e-mails, invoices, analytics, third-party
   calls) goes to SQS or EventBridge and is processed by workers that scale on backlog. Patterns
   [07](../../patterns/07-queue-based-load-leveling/) and [06](../../patterns/06-event-driven-architecture/).
6. **Multi-Region.** Start with a second Region as warm standby with Aurora Global Database and
   Route 53 failover; graduate to active-active with DynamoDB Global Tables for the data that tolerates
   eventual consistency and a home-Region rule for the rest. Patterns [14](../../patterns/14-dr-warm-standby/)
   and [15](../../patterns/15-multi-region-active-active/).
7. **Blast radius.** At very large scale, partition customers into cells so that a bad deployment or a
   poison request affects a fraction of users. Pattern [16](../../patterns/16-cell-based-architecture/).
8. **Delivery and operations.** CI/CD with automated tests, canary deployments and alarm-driven
   rollback; composite alarms; dashboards per tier; traces. Patterns [23](../../patterns/23-ci-cd-pipeline/)
   and [21](../../patterns/21-observability-stack/).

## Likely failure points if ignored

| Missed element | What happens at scale |
|---|---|
| Stateful web tier | Cannot scale in without logging users out; cannot replace a bad instance |
| Single database, no cache | Database CPU and IOPS climb linearly with traffic; first outage is a connection storm |
| No CDN | Origin egress bill and latency for remote users; every image is a request to your servers |
| Synchronous everything | A slow third party (payment provider) takes the site down |
| Scaling on CPU only | I/O-bound tier saturates at 30% CPU |
| Single Region | Regional event is a full outage; no answer to "what is your RTO?" |
| No idempotency | Retries after a timeout create duplicate orders |
| Manual deployments | Every release is a risk; rollback takes as long as deployment |

## Short-term (launch) priorities

If time is short, do these first: stateless compute behind an ALB in three AZs with Auto Scaling;
CloudFront in front; Multi-AZ database with a read replica and RDS Proxy; ElastiCache for sessions and
hot reads; a queue for non-critical work; alarms on 5xx, p99 latency, database connections and CPU.
This is the [three-tier web app](../../patterns/01-three-tier-web-app/) with a queue added, and it
handles most "high volume" before a second Region is needed.

## Automation and monitoring to add

* Composite alarm on customer impact (5xx rate, p99 latency, canary failure) that pages; per-tier
  alarms for diagnosis.
* Dashboards ordered like the request: edge hit ratio, ALB latency, compute utilisation, cache hit
  ratio, database latency and connections, queue depth and age.
* Load test in the pipeline before production for every release that touches the hot path.
* Scheduled scaling ahead of known peaks; quota alarms at 80%.
* Game days: kill an AZ, fail over the database, fail over the Region.

## Level-of-depth notes

* **Basic:** Load balancer plus several servers plus a database.
* **Solid:** Adds Auto Scaling, Multi-AZ, caching, read replicas, and identifies the single points of
  failure in each layer.
* **Expert:** Adds CDN and edge security, asynchronous decoupling with queues, serverless where the
  traffic shape fits, multi-Region with cross-Region replication and global routing, cell-based
  partitioning for blast radius, CI/CD with canaries, and explains for each element *which failure or
  bottleneck it removes*. Also states the trade-offs: eventual consistency in active-active, cost of
  standing capacity, operational complexity of two Regions.
