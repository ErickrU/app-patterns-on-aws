# Performance Efficiency pillar

`Question ids: PERF 1 - PERF 5` · `Patterns that teach this pillar: 01, 02, 04, 07, 08, 10, 15, 19, 24, 27, 28`

Back to the [pillar index](README.md).

## What the pillar means

Performance Efficiency is about using computing resources to meet requirements, and continuing to do
so as demand grows and as AWS releases new instance families, storage classes and managed services.
The pillar has two halves. The first is *selection*: choosing the right compute, storage, database
and network option for each part of the workload, because a relational database used as a queue or a
general-purpose instance used for a memory-bound job will never be fast no matter how large you make
it. The second is *process*: measuring, load testing and reviewing on a schedule, because a choice that
was right two years ago (x86, gp2, a self-managed cache) is probably not the best choice today.

For newcomers the most useful mental model is the request path. A request touches DNS, an edge cache,
a load balancer, compute, a data cache, a database and storage. Each hop has a latency budget and a
saturation point; the slow hop moves as you fix things. The pattern dashboards in this repository are
laid out in that order for exactly this reason, and the [slow website playbook](../playbooks/slow-website.md)
walks the path hop by hop.

Performance is also where the purpose-built philosophy of AWS shows most clearly: there is no
universal database, no universal instance type and no universal storage class. The
[databases](../decision-guides/databases.md), [compute](../decision-guides/compute.md) and
[storage](../decision-guides/storage.md) decision guides exist to make those selections.

## Design principles

| Principle | What it means in practice | One concrete AWS mechanism |
|---|---|---|
| Democratize advanced technologies | Consume complex technology as a managed service instead of building the expertise in-house. | Amazon Bedrock for foundation models; OpenSearch Service for search; Redshift Serverless for a warehouse. |
| Go global in minutes | Deploy in several Regions with a few commands to give users lower latency. | CloudFront for edge caching; Route 53 latency routing; the multi-Region `deploy.sh` scripts in patterns 12-15. |
| Use serverless architectures | Remove the operational burden of servers and pay per request, which usually also removes idle capacity. | Lambda, Fargate, DynamoDB, Aurora Serverless v2, S3 and CloudFront serving static content directly. |
| Experiment more often | Virtual resources make A/B testing of instance types, storage and configurations cheap. | Launch a second Auto Scaling group with a different instance family and compare with CloudWatch metrics; destroy it afterwards. |
| Consider mechanical sympathy | Match the technology to how it will be used: access patterns, data shape, consistency needs. | Purpose-built databases (DynamoDB for key-value, Neptune for graphs); Graviton for scale-out workloads; gp3 with independent IOPS. |

## Best-practice areas and questions

### Architecture selection

**PERF 1 - How do you select appropriate cloud resources and architecture for your workload?**
Start from requirements (latency target, throughput, data shape, consistency, budget), evaluate
options with data, and prefer managed services. The
[three-tier web app](../../patterns/01-three-tier-web-app/) explains every service choice with an
alternatives column; the [serverless web app](../../patterns/02-serverless-web-app/) shows when
paying per request beats running servers; the [static website with CDN](../../patterns/04-static-website-cdn/)
shows the fastest architecture of all, which is having no compute in the request path; the
[generative AI with RAG](../../patterns/28-genai-rag-bedrock/) pattern shows choosing a vector store
and a model by latency and cost rather than by fashion.

### Compute and hardware

**PERF 2 - How do you select and use compute resources in your workload?**
Choose the compute model (instances, containers, functions), then the family (compute, memory,
storage or accelerator optimised), then the size, then keep right-sizing from metrics. Graviton
(arm64) instances give roughly 40% better price-performance for most scale-out workloads and are the
default in this repository. Use Compute Optimizer recommendations monthly, burstable instances for
low-duty-cycle workloads, and scaling policies rather than oversized instances.
[Three-tier web app](../../patterns/01-three-tier-web-app/) parameterises the instance class for
right-sizing; [queue-based load leveling](../../patterns/07-queue-based-load-leveling/) sizes
consumers on backlog; [live video streaming](../../patterns/27-live-video-streaming/) uses managed
transcoding instead of GPU instances; the [compute decision guide](../decision-guides/compute.md)
has the decision tree and cold-start discussion.

### Data management

**PERF 3 - How do you store, manage, and access data in your workload?**
Pick the store by access pattern (see [databases](../decision-guides/databases.md)), then add
caching layers where reads repeat. The layers, from the user inward:

| Layer | What it caches | Typical hit latency | Pattern |
|---|---|---|---|
| Browser / client | Static assets, API responses with `Cache-Control` | 0 ms (no request) | [04](../../patterns/04-static-website-cdn/) |
| CDN edge (CloudFront) | Static assets, HTML fragments, API GET responses, video segments | 1-10 ms | [04](../../patterns/04-static-website-cdn/), [27](../../patterns/27-live-video-streaming/) |
| API layer (API Gateway cache) | Whole responses per key | < 10 ms | [02](../../patterns/02-serverless-web-app/) |
| Application cache (ElastiCache, DAX) | Query results, sessions, rendered fragments, rate limits | < 1 ms | [24](../../patterns/24-caching-strategies/), [01](../../patterns/01-three-tier-web-app/) |
| Database buffer pool | Hot pages | µs | Sized by instance memory |
| Read replicas | Whole read workload | ms | [01](../../patterns/01-three-tier-web-app/), [15](../../patterns/15-multi-region-active-active/) |

Storage selection follows the same logic: gp3 for general-purpose block storage with IOPS decoupled
from size, io2 Block Express for databases that need sustained six-figure IOPS, EFS when many
instances need a shared POSIX filesystem, S3 for objects and data lakes with columnar formats
(Parquet) partitioned by query predicates. [Data lake and analytics](../../patterns/10-data-lake-analytics/)
shows Parquet partitioning and Athena; [real-time streaming](../../patterns/08-real-time-streaming/)
shows Kinesis shard sizing; [caching strategies](../../patterns/24-caching-strategies/) covers
cache-aside, write-through, TTL choices and the thundering-herd problem.

### Networking and content delivery

**PERF 4 - How do you select and configure networking resources in your workload?**
Move bytes to the edge (CloudFront), keep traffic inside AWS (VPC endpoints, PrivateLink), pick the
load balancer by layer (ALB for HTTP routing, NLB for raw TCP/UDP throughput and static IPs), use
Global Accelerator for TCP/UDP applications that need anycast IPs, enable enhanced networking and
placement groups for latency-sensitive clusters, and choose the Region near users.
[Static website with CDN](../../patterns/04-static-website-cdn/) and
[live video streaming](../../patterns/27-live-video-streaming/) push everything to the edge;
[multi-Region active-active](../../patterns/15-multi-region-active-active/) uses latency-based
routing; [hybrid connectivity](../../patterns/19-hybrid-connectivity/) compares Direct Connect
bandwidth and latency with VPN; the [networking decision guide](../decision-guides/networking.md)
covers L4 versus L7 and CloudFront versus Global Accelerator.

### Process and culture

**PERF 5 - What process do you use to support more performance efficiency for your workload?**
Define performance SLIs (p50/p99 latency, throughput, cache hit ratio), load test at production scale
before every major event in a disposable staging stack, review Compute Optimizer and Trusted Advisor
monthly, and keep a performance backlog. The dashboards in
[observability stack](../../patterns/21-observability-stack/) put p99 latency next to database
latency and cache hit ratio; [three-tier web app](../../patterns/01-three-tier-web-app/) includes a
load test in its Validation section; [caching strategies](../../patterns/24-caching-strategies/)
shows how to read a hit-ratio graph and decide what to change.

## Load testing

Load testing is the only way to know the saturation point before customers find it.

* Test in a stack deployed from the same templates as production (`Environment=staging`), sized like
  production, then destroy it.
* Use realistic traffic: recorded request mixes, think times, session behaviour. A test that hits one
  URL finds one bottleneck.
* Ramp up in steps and hold each step long enough for scaling to react (5-10 minutes). Record the step
  at which p99 latency or error rate crosses the target: that is your capacity.
* Watch every tier while testing: the bottleneck is wherever a metric flattens first (ALB LCU, EC2
  CPU or network, database CPU/IOPS/connections, cache CPU, NAT bandwidth).
* Tools: [Distributed Load Testing on AWS](https://aws.amazon.com/solutions/implementations/distributed-load-testing-on-aws/)
  (managed Fargate-based JMeter/Locust), `hey`, `k6`, Locust, JMeter, Gatling.
* Pre-warm what needs it (Lambda provisioned concurrency, cache, database buffer pool) if the real
  event will also be pre-warmed; otherwise test cold.

## Key AWS services for the pillar

| Service | What it gives you |
|---|---|
| Amazon EC2 (Graviton, instance families) | Compute, memory, storage, network and accelerator optimised families; arm64 price-performance. |
| AWS Compute Optimizer | Right-sizing recommendations for EC2, Auto Scaling groups, EBS, Lambda and ECS Fargate from observed metrics. |
| AWS Lambda | Per-request scaling; SnapStart and provisioned concurrency to control cold starts. |
| Amazon ECS / EKS with Fargate | Container scheduling without node management; scale by task. |
| Amazon CloudFront | Edge caching, HTTP/3, Origin Shield, CloudFront Functions and Lambda@Edge. |
| AWS Global Accelerator | Anycast IPs and the AWS backbone for TCP/UDP applications. |
| Amazon ElastiCache and DAX | Sub-millisecond caching in front of databases. |
| Amazon Aurora and RDS | Read replicas, Aurora Serverless v2, Performance Insights, Optimized Reads. |
| Amazon DynamoDB | Single-digit millisecond latency at any scale; adaptive capacity. |
| Amazon EBS (gp3, io2 Block Express) | IOPS and throughput provisioned independently of size. |
| Amazon S3 (Express One Zone, Transfer Acceleration) | Object storage tuned for throughput; single-digit millisecond class for hot data. |
| Amazon Kinesis Data Streams / MSK | Streaming ingestion with shard or partition-based parallelism. |
| Amazon CloudWatch (Application Signals, RUM, Synthetics) | Latency SLIs from the server, the browser and synthetic probes. |
| AWS X-Ray | Trace segments per downstream call to find the slow hop. |

## Common anti-patterns

* Scaling up the database instance every quarter instead of adding a cache or a read replica; the
  bill doubles, the query plan does not change.
* A relational database used as a queue, a session store or a full-text search engine.
* Sticky sessions holding state on instances, which defeats horizontal scaling and slows replacement.
* gp2 volumes sized large just to get IOPS; gp3 decouples the two.
* Serving static assets from application instances through the load balancer instead of from
  S3 and CloudFront.
* Lambda functions with the default 128 MB memory because "it is cheaper", while the CPU allocated
  with that memory makes each invocation slower and more expensive overall.
* Chatty APIs: dozens of sequential calls per page render; each call adds a round trip.
* No connection pooling: a new TLS handshake and database connection per request.
* Load testing only the happy path, only once, only with one URL.
* Choosing the Region by habit rather than by where the users are.
* Cache with no TTL strategy: either everything expires at once (thundering herd) or nothing ever
  does (stale data).
* x86 by default when the workload would run unchanged on Graviton.

## Review checklist

- [ ] Latency and throughput targets are written down as SLIs (p50, p99) per critical path.
- [ ] Each data store was chosen from the access pattern, not from familiarity.
- [ ] Static content is served from S3 through CloudFront with long TTLs and versioned filenames.
- [ ] A caching layer exists between the application and the database for repeated reads.
- [ ] Cache hit ratio is on the dashboard and above 80% for the intended keys.
- [ ] Read-heavy relational workloads use read replicas or Aurora readers.
- [ ] Instances are Graviton where the runtime supports it; families match the workload profile.
- [ ] Compute Optimizer recommendations are reviewed monthly and acted on.
- [ ] EBS volumes are gp3 or io2 with IOPS/throughput set from measured need, not from size.
- [ ] Lambda memory has been tuned with Power Tuning or equivalent; cold starts are measured.
- [ ] Connection pooling is in place (application pool, RDS Proxy, or both).
- [ ] The Region is chosen for proximity to users and required services.
- [ ] A production-scale load test has been run since the last major change.
- [ ] Traces exist for the critical path so the slow hop can be identified.
- [ ] Data in the lake is columnar and partitioned by the common query predicates.

## Metrics and KPIs

| KPI | Why it matters | How to get it |
|---|---|---|
| p50 / p99 latency per endpoint | The user experience and its tail. | ALB `TargetResponseTime`, API Gateway `Latency`, Application Signals. |
| Throughput at target latency | Real capacity. | Load test result; `RequestCount` at the step where p99 crossed the target. |
| Cache hit ratio | Whether the cache does its job. | CloudFront `CacheHitRate`; ElastiCache `CacheHits / (CacheHits + CacheMisses)`. |
| Database latency and IOPS headroom | The most common bottleneck. | RDS `ReadLatency`, `WriteLatency`, `ReadIOPS`, `WriteIOPS`, Performance Insights DB load. |
| CPU utilisation of the fleet | Under 30% means oversized; over 80% means no headroom. | EC2 `CPUUtilization` averaged per Auto Scaling group. |
| Lambda duration and init duration | Cold start share and per-invocation cost. | Lambda `Duration`, `InitDuration` from logs, `ConcurrentExecutions`. |
| Graviton share of compute | Progress on price-performance. | Cost Explorer grouped by instance type. |
| Compute Optimizer savings and performance risk | Right-sizing backlog. | Compute Optimizer dashboard. |
| Time since last load test | Whether capacity numbers are current. | Team calendar. |

## References

* [Performance Efficiency pillar whitepaper](https://docs.aws.amazon.com/wellarchitected/latest/performance-efficiency-pillar/welcome.html)
* [Amazon EC2 instance types](https://docs.aws.amazon.com/ec2/latest/instancetypes/instance-types.html)
* [AWS Graviton processors](https://aws.amazon.com/ec2/graviton/)
* [AWS Compute Optimizer](https://docs.aws.amazon.com/compute-optimizer/latest/ug/what-is-compute-optimizer.html)
* [Lambda performance: memory and cold starts](https://docs.aws.amazon.com/lambda/latest/dg/configuration-memory.html)
* [Lambda SnapStart](https://docs.aws.amazon.com/lambda/latest/dg/snapstart.html)
* [Amazon EBS volume types](https://docs.aws.amazon.com/ebs/latest/userguide/ebs-volume-types.html)
* [Amazon ElastiCache caching strategies](https://docs.aws.amazon.com/AmazonElastiCache/latest/dg/Strategies.html)
* [Amazon RDS Performance Insights](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/USER_PerfInsights.html)
* [CloudFront: optimizing caching and availability](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/ConfiguringCaching.html)
* [AWS Global Accelerator](https://docs.aws.amazon.com/global-accelerator/latest/dg/what-is-global-accelerator.html)
* [Athena performance tuning: partitioning and columnar formats](https://docs.aws.amazon.com/athena/latest/ug/performance-tuning.html)
* [Distributed Load Testing on AWS](https://aws.amazon.com/solutions/implementations/distributed-load-testing-on-aws/)
* [CloudWatch Application Signals](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/CloudWatch-Application-Monitoring-Sections.html)
