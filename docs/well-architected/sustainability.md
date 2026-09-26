# Sustainability pillar

`Question ids: SUS 1 - SUS 6` · `Patterns that teach this pillar: 02, 04, 06, 09, 10, 22, 24`

Back to the [pillar index](README.md).

## What the pillar means

The Sustainability pillar addresses the environmental impact of running workloads in the cloud,
mainly energy consumption and the carbon emissions that follow from it, and secondarily the embodied
impact of the hardware that runs them. The shared responsibility model applies here as well: AWS is
responsible for sustainability *of* the cloud (data centre efficiency, water, renewable energy
procurement, hardware lifecycle), and you are responsible for sustainability *in* the cloud (how
much compute, storage and network you provision and how well you use it).

The good news for engineers is that most sustainability improvements are the same moves as cost and
performance improvements. Idle capacity burns electricity for nothing; oversized instances,
never-deleted data, unread logs and x86 where Graviton would do are all waste in every sense. If you
have done the work in the [cost optimization](cost-optimization.md) and
[performance efficiency](performance-efficiency.md) pillars, you are most of the way here. What the
pillar adds is a different unit of measurement (carbon and energy rather than dollars), a few
decisions that only matter for sustainability (Region choice by grid carbon intensity), and the habit
of asking "do we need this at all?" before asking "how do we make it cheaper?".

In this repository the pillar shows up as Graviton by default, Auto Scaling with target tracking,
single-node non-prod shapes, S3 lifecycle rules, log retention limits, serverless where traffic is
spiky, and event-driven designs that do nothing when nothing happens.

## Design principles

| Principle | What it means in practice | One concrete AWS mechanism |
|---|---|---|
| Understand your impact | Measure the footprint of the workload and model how it changes with usage. | AWS Customer Carbon Footprint Tool; a proxy metric such as vCPU-hours or GB-months per unit of business output. |
| Establish sustainability goals | Set long-term targets per workload (compute per transaction, storage per user) and review them. | Track a "resources per unit" KPI next to cost per unit in the same dashboard. |
| Maximize utilization | Right-size and scale so that provisioned resources are busy; eliminate idle. | Auto Scaling target tracking at 60-70% CPU; consolidate small workloads onto Fargate or shared clusters. |
| Anticipate and adopt new, more efficient hardware and software offerings | Move to newer instance generations and managed services as they arrive. | Graviton instances and Graviton database and cache node classes; Lambda on arm64. |
| Use managed services | Shared infrastructure runs at higher utilisation than what a single team can achieve. | S3, DynamoDB, Lambda, Fargate, SQS instead of dedicated servers for the same job. |
| Reduce the downstream impact of your cloud workloads | Fewer bytes to the client, less client processing, longer device life. | CloudFront compression and image optimisation; efficient APIs; support older devices. |

## Best-practice areas and questions

### Region selection

**SUS 1 - How do you select Regions for your workload?**
Choose Regions close to your users (fewer network hops, less energy per request) and, among those that
meet latency, compliance and service requirements, prefer Regions where AWS reports a higher share of
renewable energy or a lower grid carbon intensity. The decision is a table, not a feeling: list
candidate Regions, mark data-residency constraints, latency from the user base, the services you
need, and the published sustainability information, then choose. The multi-Region patterns
([DR: backup and restore](../../patterns/12-dr-backup-restore/),
[multi-Region active-active](../../patterns/15-multi-region-active-active/)) let you place the
recovery or second Region with this table in mind; [static website with CDN](../../patterns/04-static-website-cdn/)
shows that with an edge network the origin Region matters less for latency, freeing you to pick it
for other reasons.

### Alignment to demand

**SUS 2 - How do you align cloud resources to your demand?**
Scale to demand, stop what is idle, and smooth peaks so that infrastructure is provisioned for the
average rather than the maximum. Concretely: target tracking and scheduled scaling; instance
schedulers for non-prod; queues that let consumers run at a steady rate; serverless for spiky or
occasional work; a single NAT gateway and single-node data stores in dev.
[Serverless web app](../../patterns/02-serverless-web-app/) uses nothing when nobody calls it;
[queue-based load leveling](../../patterns/07-queue-based-load-leveling/) sizes the consumer fleet
for average throughput; [event-driven architecture](../../patterns/06-event-driven-architecture/)
replaces polling loops with events; [cost optimization](../../patterns/22-cost-optimization/) adds
schedulers and idle detection.

### Software and architecture

**SUS 3 - How do you take advantage of software and architecture patterns to support your sustainability goals?**
Asynchronous and scheduled processing (batch at off-peak, or when carbon intensity is lower), removing
or refactoring components with low utilisation, efficient code and data formats, and caching so that
the same work is not done twice. [Batch processing](../../patterns/09-batch-processing/) runs jobs
when capacity is spare; [caching strategies](../../patterns/24-caching-strategies/) turns repeated
database work into a memory lookup; [static website with CDN](../../patterns/04-static-website-cdn/)
pre-renders once and serves millions of times; [event-driven architecture](../../patterns/06-event-driven-architecture/)
avoids polling.

### Data

**SUS 4 - How do you take advantage of data management policies and patterns to support your sustainability goals?**
Data has a lifecycle: hot, warm, cold, deleted. Classify it, move it down the S3 storage classes
automatically, expire what has no retention requirement, deduplicate and compress, use columnar
formats so queries read less, and keep only the copies a requirement demands. Logs are the usual
offender: set retention on every log group and sample verbose logs.
[Data lake and analytics](../../patterns/10-data-lake-analytics/) uses Parquet, partitioning,
lifecycle to Glacier tiers and expiry of raw data after curation;
[static website with CDN](../../patterns/04-static-website-cdn/) expires noncurrent object versions;
[cost optimization](../../patterns/22-cost-optimization/) audits retention across accounts. The
[storage decision guide](../decision-guides/storage.md) has the storage class ladder.

### Hardware and services

**SUS 5 - How do you select and use cloud hardware and services in your architecture to support your sustainability goals?**
Use the minimum hardware for the job and the most efficient generation available. Graviton processors
use up to 60% less energy for the same performance than comparable x86 instances (AWS figure); newer
generations of every family are more efficient than the previous one; managed and serverless services
share hardware across many customers at higher utilisation than a dedicated fleet; GPU and other
accelerators should be used only for the work that needs them, and shut down otherwise.
[Three-tier web app](../../patterns/01-three-tier-web-app/) uses Graviton for compute, database and
cache; [serverless web app](../../patterns/02-serverless-web-app/) runs Lambda on arm64;
[generative AI with RAG](../../patterns/28-genai-rag-bedrock/) uses Bedrock rather than a dedicated
GPU fleet for inference; [containers on EKS](../../patterns/05-containers-eks/) bin-packs pods with
Karpenter onto right-sized Graviton nodes.

### Process and culture

**SUS 6 - How do your organizational processes support your sustainability goals?**
Make sustainability a review item alongside cost, test with realistic but not wasteful environments
(destroy staging after the test), keep development environments small, and measure the effect of
improvements. The `Environment` parameter in every pattern exists partly for this reason: the dev
shape is deliberately minimal. [Cost optimization](../../patterns/22-cost-optimization/) and
[CI/CD pipeline](../../patterns/23-ci-cd-pipeline/) show ephemeral environments created per change
and destroyed afterwards.

## Where sustainability and cost disagree

Most of the time the two pillars point the same way. The exceptions are worth knowing so you can make
them consciously:

| Decision | Cheapest option | Lowest-impact option | How to decide |
|---|---|---|---|
| Region | The Region with the lowest list prices | The Region with the cleanest grid near the users | If latency and compliance allow both, the difference in price is usually small; pick the cleaner one. |
| Reserved capacity | Three-year commitment on the current generation | Freedom to move to the next generation as soon as it ships | Compute Savings Plans apply to any family, so you keep the discount and the freedom. |
| Storage tiers | Glacier Deep Archive for anything cold | Deleting what has no retention requirement | Deletion is both cheaper and cleaner; archive only what a requirement says to keep. |
| Spot instances | Spot for everything interruptible | Spot is spare capacity already powered on, so it is also efficient | No conflict; use it. |
| Multi-Region redundancy | One Region | One Region | Add Regions for RTO/RPO or latency reasons, not by default. |

## Key AWS services for the pillar

| Service | What it gives you |
|---|---|
| AWS Customer Carbon Footprint Tool | Estimated emissions per account, Region and service; trend over time. |
| AWS Graviton (EC2, RDS, Aurora, ElastiCache, Lambda arm64, Fargate arm64) | Better performance per watt for most workloads. |
| Amazon EC2 Auto Scaling and Application Auto Scaling | Provision for demand rather than peak. |
| AWS Lambda and AWS Fargate | No idle servers; shared hardware at high utilisation. |
| Amazon S3 storage classes and lifecycle | Move cold data to lower-energy storage; expire it. |
| S3 Intelligent-Tiering | Automatic tiering when access patterns are unknown. |
| Amazon CloudFront | Serve from the edge; compress; cut origin work and network distance. |
| AWS Compute Optimizer | Find oversized and idle resources. |
| AWS Instance Scheduler | Turn off non-prod outside working hours. |
| Amazon EventBridge Scheduler and AWS Batch | Shift flexible work to off-peak windows. |
| Karpenter (on EKS) | Right-sized, consolidated nodes; scale to zero. |
| Amazon Athena and columnar formats | Scan less data per query. |

## Common anti-patterns

* Provisioning for a peak that happens two days a year and leaving it on all year.
* Development and test environments that are copies of production, running around the clock.
* Log groups and buckets that grow forever because nobody set retention.
* Polling loops (a cron job checking a database table every 10 seconds) where an event would do.
* x86 instance families chosen out of habit for code that runs unchanged on arm64.
* Keeping the previous instance generation because "it works"; the new one does the same work with
  less energy and usually costs less.
* Storing uncompressed row-oriented files (CSV, JSON) in a data lake and scanning them fully for
  every query.
* Three copies of every backup in three Regions for data with a one-week retention requirement.
* A dedicated GPU instance running 24/7 for an inference workload that gets ten requests an hour.
* Shipping 5 MB of JavaScript and unoptimised images to every mobile client.

## Review checklist

- [ ] The Region was chosen with latency, compliance and sustainability information side by side.
- [ ] Every compute tier scales with demand; nothing runs at a fixed size "just in case".
- [ ] Non-prod environments are scheduled off or destroyed when not in use.
- [ ] Compute is Graviton or arm64 wherever the runtime allows; exceptions are documented.
- [ ] Instance generations are current (no generation more than one behind the latest).
- [ ] Average fleet CPU utilisation is above 40% in production; idle resources are removed.
- [ ] Serverless or managed services are used where traffic is spiky or the job is standard.
- [ ] Every S3 bucket has a lifecycle rule or Intelligent-Tiering; noncurrent versions expire.
- [ ] Every log group has retention; verbose logs are sampled or aggregated.
- [ ] Data lake data is compressed, columnar and partitioned.
- [ ] Backup copies and retention match a written requirement, not "keep everything".
- [ ] Flexible batch work runs in off-peak windows.
- [ ] Client payloads are compressed and images optimised at the edge.
- [ ] A sustainability proxy KPI (vCPU-hours or GB-months per business unit) is tracked.
- [ ] The Customer Carbon Footprint Tool is reviewed at least quarterly.

## Metrics and KPIs

| KPI | Why it matters | How to get it |
|---|---|---|
| Estimated carbon emissions per month | The headline number. | AWS Customer Carbon Footprint Tool. |
| vCPU-hours per 1,000 requests (or per order, per tenant) | Compute intensity of the business. | CUR `UsageQuantity` for compute joined with business counters. |
| Average CPU utilisation of the fleet | Low utilisation is idle energy. | EC2 `CPUUtilization` by Auto Scaling group; ECS `CPUUtilization` by service. |
| Graviton / arm64 share of compute hours | Adoption of efficient hardware. | Cost Explorer by instance type; Lambda architecture in configuration. |
| GB-months by storage class | Whether data moves down the ladder. | S3 Storage Lens. |
| Log ingestion GB per day | Verbosity and retention discipline. | CloudWatch `IncomingBytes` per log group. |
| Non-prod hours running outside working hours | Whether schedules work. | Cost Explorer hourly by `Environment` tag. |
| Bytes served from edge vs origin | Network and origin work avoided. | CloudFront `BytesDownloaded`, `CacheHitRate`. |
| Idle resource count | Waste inventory. | Compute Optimizer idle findings; Trusted Advisor. |
| Payload size per page view | Downstream device impact. | CloudWatch RUM; CloudFront logs. |

## References

* [Sustainability pillar whitepaper](https://docs.aws.amazon.com/wellarchitected/latest/sustainability-pillar/sustainability-pillar.html)
* [Shared responsibility model for sustainability](https://docs.aws.amazon.com/wellarchitected/latest/sustainability-pillar/the-shared-responsibility-model.html)
* [AWS Customer Carbon Footprint Tool](https://docs.aws.amazon.com/awsaccountbilling/latest/aboutv2/what-is-ccft.html)
* [AWS Graviton processors](https://aws.amazon.com/ec2/graviton/)
* [Amazon S3 storage classes](https://docs.aws.amazon.com/AmazonS3/latest/userguide/storage-class-intro.html)
* [Managing the lifecycle of S3 objects](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lifecycle-mgmt.html)
* [CloudWatch Logs retention](https://docs.aws.amazon.com/AmazonCloudWatch/latest/logs/Working-with-log-groups-and-streams.html)
* [AWS Compute Optimizer](https://docs.aws.amazon.com/compute-optimizer/latest/ug/what-is-compute-optimizer.html)
* [AWS Instance Scheduler](https://aws.amazon.com/solutions/implementations/instance-scheduler-on-aws/)
* [Karpenter documentation](https://karpenter.sh/docs/)
* [Amazon CloudFront compression](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/ServingCompressedFiles.html)
* [AWS sustainability](https://sustainability.aboutamazon.com/products-services/aws-cloud)
