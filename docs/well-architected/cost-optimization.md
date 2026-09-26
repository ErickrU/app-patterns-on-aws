# Cost Optimization pillar

`Question ids: COST 1 - COST 11` · `Patterns that teach this pillar: 02, 04, 07, 09, 10, 12, 13, 22, 24, 25, 28`

Back to the [pillar index](README.md).

## What the pillar means

Cost Optimization is the ability to run a workload that delivers business value at the lowest price
point, and to keep doing so as the workload, the business and AWS pricing change. It is not about
spending as little as possible: a Multi-AZ database costs twice a single instance, and that is the
right decision for a system of record. It is about knowing what you spend, knowing what you get for
it, and choosing deliberately.

The cloud changes the cost conversation in three ways. Cost becomes *variable* (you pay for what runs,
so turning something off is a real saving, unlike a server you already bought). Cost becomes
*visible* per resource, per hour, per tag, which makes attribution possible. And cost becomes an
*engineering* concern, because an architect who chooses on-demand x86 instances sized for peak has
made a financial decision that no procurement team can undo later.

Every pattern in this repository shows two shapes of the same architecture: the dev shape (single
NAT, single-AZ database, burstable instances, short retention) and the prod shape (Multi-AZ, per-AZ
NAT, deletion protection, long retention), switched by one parameter. The cost table in each README
puts a number on both, so the price of resilience is explicit rather than discovered on the first
invoice.

## The five cost levers

Most savings come from five moves, roughly in order of effort:

| Lever | What it means | Typical saving | Where the patterns show it |
|---|---|---|---|
| 1. Right-size | Match instance, volume and database size to measured utilisation. | 10-30% on compute | Instance class parameters in 01; Compute Optimizer in [22](../../patterns/22-cost-optimization/) |
| 2. Increase elasticity | Turn off what is idle; scale with demand; destroy non-prod at night. | 20-50% on non-prod; peak-only costs in prod | Auto Scaling everywhere; scheduled scaling and instance scheduler in [22](../../patterns/22-cost-optimization/) |
| 3. Choose the right pricing model | Savings Plans and Reserved Instances for the baseline, Spot for interruptible work, on-demand for the rest. | 30-72% on covered compute | Savings Plans guidance in 01; Spot fleets in [09](../../patterns/09-batch-processing/) and [22](../../patterns/22-cost-optimization/) |
| 4. Optimise storage | Lifecycle to cheaper tiers, delete what nobody reads, gp2 to gp3, right retention on logs and backups. | 30-70% on storage | S3 lifecycle and Intelligent-Tiering in [04](../../patterns/04-static-website-cdn/) and [10](../../patterns/10-data-lake-analytics/) |
| 5. Measure, monitor and improve | Tags, budgets, anomaly detection, unit metrics, a monthly review. | Prevents drift; makes the other four repeatable | Budgets and anomaly detection in [22](../../patterns/22-cost-optimization/) |

A sixth, larger move sits above these: **change the architecture**. Serverless for spiky traffic,
managed services instead of self-managed clusters, a cache instead of a bigger database, CloudFront
instead of origin bandwidth. The [serverless web app](../../patterns/02-serverless-web-app/) and
[caching strategies](../../patterns/24-caching-strategies/) patterns are architecture-level cost
decisions.

## Design principles

| Principle | What it means in practice | One concrete AWS mechanism |
|---|---|---|
| Implement cloud financial management | Someone owns cost; there are processes, tools and skills for it, and engineers see their spend. | AWS Budgets with alerts per team; Cost Explorer access for engineers; a monthly cost review. |
| Adopt a consumption model | Pay for what you use, and stop using what you do not need. | Auto Scaling, Lambda, DynamoDB on-demand, Aurora Serverless v2, an instance scheduler for dev. |
| Measure overall efficiency | Track business output per unit of cost (cost per order, per tenant, per 1,000 requests). | Cost and Usage Report joined with business metrics in Athena; CloudWatch custom metrics for units. |
| Stop spending money on undifferentiated heavy lifting | Let AWS run databases, queues, and container orchestration. | RDS, SQS, Fargate, OpenSearch Service instead of self-managed equivalents. |
| Analyze and attribute expenditure | Know which team, product, environment and feature spent what. | Cost allocation tags (`Project`, `Environment`, `Pattern`), cost categories, split cost allocation for containers. |

## Best-practice areas and questions

### Practice cloud financial management

**COST 1 - How do you implement cloud financial management?**
Name an owner, give engineers visibility, set budgets with alerts, review monthly, and make cost part
of the architecture review. The [cost optimization](../../patterns/22-cost-optimization/) pattern
deploys AWS Budgets, Cost Anomaly Detection and a cost dashboard; every pattern's Cost model section
is a template for the conversation between engineers and finance.

### Expenditure and usage awareness

**COST 2 - How do you govern usage?**
Separate accounts per environment, service control policies that limit Regions and expensive instance
families in sandboxes, IAM conditions on instance types, and quotas as a soft budget.
[Security baseline](../../patterns/20-security-baseline/) provides the SCP structure;
[multi-tenant SaaS](../../patterns/25-multi-tenant-saas/) governs per-tenant usage with API Gateway
usage plans and tiered throttling.

**COST 3 - How do you monitor your cost and usage?**
Tagging is the foundation: every resource in this repository carries `Project`, `Environment`,
`Pattern` and `ManagedBy`, activated as cost allocation tags so Cost Explorer can split the bill by
tier and environment. Add the Cost and Usage Report (CUR 2.0) into S3 queried by Athena for anything
Cost Explorer cannot answer, and Cost Anomaly Detection for surprises. See
[cost optimization](../../patterns/22-cost-optimization/) and
[data lake and analytics](../../patterns/10-data-lake-analytics/) (which queries the CUR as one of
its example data sets).

**COST 4 - How do you decommission resources?**
Unattached EBS volumes, old snapshots, idle load balancers, stopped instances with volumes, unused
Elastic IPs, forgotten NAT gateways in empty VPCs, log groups with no retention. Automate detection
(Trusted Advisor, Compute Optimizer idle findings, Config rules) and deletion (Data Lifecycle Manager
for snapshots, lifecycle rules for logs). The [cost optimization](../../patterns/22-cost-optimization/)
pattern schedules a cleanup report; [DR: backup and restore](../../patterns/12-dr-backup-restore/)
shows backup retention that expires copies automatically.

### Cost-effective resources

**COST 5 - How do you evaluate cost when you select services?**
Compare total cost including operations, not list price: a self-managed Kafka cluster on EC2 looks
cheaper than MSK until you count the engineers. Compare architectures for the actual traffic shape.
[Serverless web app](../../patterns/02-serverless-web-app/) versus
[three-tier web app](../../patterns/01-three-tier-web-app/) is the canonical comparison (per-request
pricing wins at low and spiky volume, instances win at steady high volume);
[static website with CDN](../../patterns/04-static-website-cdn/) is the near-zero option when
content can be pre-rendered; [generative AI with RAG](../../patterns/28-genai-rag-bedrock/) compares
model and vector store options by cost per query.

**COST 6 - How do you meet cost targets when you select resource type, size and number?**
Right-size from metrics (Compute Optimizer, Performance Insights), prefer Graviton, use gp3 with
explicit IOPS, choose the smallest Multi-AZ database class that meets latency, and let Auto Scaling
set the number. [Three-tier web app](../../patterns/01-three-tier-web-app/) exposes every size as a
parameter; [batch processing](../../patterns/09-batch-processing/) picks instance families per job
queue; [caching strategies](../../patterns/24-caching-strategies/) shows a cache node that is cheaper
than the database capacity it replaces.

**COST 7 - How do you use pricing models to reduce cost?**

| Model | Best for | Commitment | Typical discount vs on-demand |
|---|---|---|---|
| On-demand | Unknown or short-lived workloads, the scaled-out portion | None | 0% |
| Compute Savings Plans | Steady baseline of EC2, Fargate and Lambda, any family, any Region | 1 or 3 years, USD/hour | Up to 66% |
| EC2 Instance Savings Plans | Steady baseline in one family and Region | 1 or 3 years | Up to 72% |
| Reserved Instances (RDS, ElastiCache, OpenSearch, Redshift) | Databases and caches that run 24/7 | 1 or 3 years | 30-60% |
| Spot Instances | Fault-tolerant, interruptible work: batch, CI, stateless scale-out, some containers | None; 2-minute interruption notice | Up to 90% |
| Serverless / pay-per-request | Spiky, low-duty-cycle, unpredictable | None | Depends on utilisation |

The pattern: cover the `MinSize` of every Auto Scaling group and the always-on databases with
Savings Plans or Reserved Instances, run the scale-out portion on Spot where interruptions are
tolerable and on-demand where not. [Cost optimization](../../patterns/22-cost-optimization/) shows a
mixed-instances policy; [batch processing](../../patterns/09-batch-processing/) runs entirely on Spot
with checkpointing; [three-tier web app](../../patterns/01-three-tier-web-app/) explains where the
Savings Plan applies.

**COST 8 - How do you plan for data transfer charges?**
Data transfer is the line item that surprises most teams. Inbound is free; outbound to the internet
costs per GB; cross-AZ traffic costs in both directions; NAT gateways charge per GB processed;
cross-Region replication costs per GB. Levers: CloudFront in front of origins (CloudFront to origin
transfer is free and CloudFront egress is cheaper than EC2 egress), VPC gateway endpoints for S3 and
DynamoDB (free, and traffic never touches the NAT), interface endpoints when their hourly cost is less
than the NAT processing they save, AZ-aware placement of chatty services, and compression.
[Static website with CDN](../../patterns/04-static-website-cdn/) is the CloudFront case;
[hub-and-spoke networking](../../patterns/18-hub-and-spoke-networking/) centralises NAT and
endpoints so they are paid once; [data lake and analytics](../../patterns/10-data-lake-analytics/)
keeps compute in the same Region as the data.

### Manage demand and supply resources

**COST 9 - How do you manage demand, and supply resources?**
Buffer demand with queues so you can process at a steady, cheaper rate; throttle at the entry point;
scale on demand rather than for peak; schedule non-prod environments off. See
[queue-based load leveling](../../patterns/07-queue-based-load-leveling/) (the queue is a cost
control: the consumer fleet is sized for average, not peak),
[batch processing](../../patterns/09-batch-processing/) (jobs wait for Spot capacity), and
[cost optimization](../../patterns/22-cost-optimization/) (instance scheduler for dev and staging).

### Optimize over time

**COST 10 - How do you evaluate new services?**
AWS releases cheaper options continuously: new instance generations, Valkey instead of Redis OSS,
gp3 instead of gp2, S3 Intelligent-Tiering, Aurora I/O-Optimized for I/O-heavy databases, Graviton
database classes. Keep a quarterly review of the biggest line items against the current price list.
The [caching strategies](../../patterns/24-caching-strategies/) pattern uses Valkey;
[cost optimization](../../patterns/22-cost-optimization/) includes a checklist of generation
upgrades.

**COST 11 - How do you evaluate the cost of effort?**
Engineering time is a cost. Automate what is repeated (the whole repository is one example), buy
managed services instead of building, and do not spend a week saving USD 20 a month. The cost tables
in each pattern round to orders of magnitude for this reason.

## Unit economics

Total spend tells you little; spend per unit of business output tells you whether you are getting
more efficient. Pick a unit that the business understands (orders, active users, tenants, API calls,
GB processed, minutes streamed), compute cost per unit monthly, and trend it.

```
cost per 1,000 requests  = monthly workload cost (tagged) / (monthly requests / 1,000)
cost per tenant          = shared pool cost x tenant share of consumption + dedicated resources
gross margin per tenant  = tenant revenue - cost per tenant
```

Practical steps: activate cost allocation tags, publish business counters as CloudWatch metrics or
into the data lake, join CUR data with the counters in Athena, and put the ratio on the same dashboard
as latency and error rate. [Multi-tenant SaaS](../../patterns/25-multi-tenant-saas/) shows tenant
metering; [cost optimization](../../patterns/22-cost-optimization/) shows the CUR-to-Athena join.

## Key AWS services for the pillar

| Service | What it gives you |
|---|---|
| AWS Cost Explorer | Interactive spend analysis by service, tag, account, Region; Savings Plans recommendations. |
| AWS Budgets | Alerts on actual and forecast spend or usage; budget actions (apply an SCP, stop instances). |
| AWS Cost Anomaly Detection | Machine-learning alerts on unusual spend per service or tag. |
| AWS Cost and Usage Report (Data Exports) | Line-item detail into S3 for Athena and QuickSight. |
| AWS Compute Optimizer | Right-sizing for EC2, Auto Scaling, EBS, Lambda, ECS Fargate, RDS. |
| AWS Trusted Advisor | Idle and underutilised resource checks. |
| Savings Plans and Reserved Instances | Commitment discounts. |
| Amazon EC2 Spot Instances | Spare capacity at deep discount with interruption notices. |
| AWS Instance Scheduler | Start/stop schedules for non-prod EC2 and RDS. |
| Amazon S3 Storage Lens and Intelligent-Tiering | Storage usage analytics and automatic tiering. |
| Amazon Data Lifecycle Manager | Snapshot and AMI retention automation. |
| AWS Pricing Calculator | Estimates before you build. |
| Cost allocation tags and AWS Cost Categories | Attribution to teams, products, environments. |

## Common anti-patterns

* No tags, so the bill is one number nobody owns.
* Dev and staging running 24/7 at production size.
* On-demand for a baseline that has not changed in two years.
* gp2 volumes at 1 TB "for the IOPS"; gp3 gives 3,000 IOPS at any size for 20% less.
* Every log group with infinite retention; CloudWatch Logs ingestion and storage quietly become a
  top-ten line item.
* NAT gateway processing charges for S3 and DynamoDB traffic that a free gateway endpoint would carry.
* Cross-AZ chatter between microservices that could be AZ-aware.
* Idle load balancers, unattached volumes, orphaned snapshots and Elastic IPs from deleted stacks.
* Provisioned DynamoDB capacity set to peak; or on-demand for a perfectly flat workload.
* Over-replicating: three Regions of warm standby for a workload whose RTO is a day.
* Buying a three-year Reserved Instance for a database you will migrate next year.
* Saving on Multi-AZ for a production system of record; the outage costs more than the standby.

## Review checklist

- [ ] Every resource carries the standard tags and they are activated as cost allocation tags.
- [ ] A budget with alerts exists per account and per major workload; someone receives the alerts.
- [ ] Cost Anomaly Detection is on.
- [ ] Non-production environments are scheduled off outside working hours or destroyed nightly.
- [ ] Compute Optimizer recommendations were reviewed in the last month.
- [ ] The steady baseline (Auto Scaling `MinSize`, 24/7 databases and caches) is covered by
      Savings Plans or Reserved Instances at 70% or more.
- [ ] Interruptible work (batch, CI, stateless scale-out) uses Spot.
- [ ] All volumes are gp3 (or io2 for measured need); no gp2 remains.
- [ ] S3 buckets have lifecycle rules or Intelligent-Tiering; noncurrent versions expire.
- [ ] Log groups and backups have explicit retention aligned to a requirement.
- [ ] S3 and DynamoDB traffic uses gateway endpoints; NAT processing charges are reviewed.
- [ ] CloudFront fronts internet-facing origins that serve significant bytes.
- [ ] Graviton is used wherever the runtime supports it.
- [ ] At least one unit-economics metric (cost per order, per tenant, per 1,000 requests) is tracked.
- [ ] The architecture's cost was compared with at least one alternative (serverless vs instances).
- [ ] Orphaned resources (volumes, snapshots, EIPs, load balancers) are swept monthly.

## Metrics and KPIs

| KPI | Why it matters | How to get it |
|---|---|---|
| Cost per unit of business output | Efficiency, not just spend. | CUR joined with business counters in Athena. |
| Savings Plans / RI coverage and utilisation | Are you paying on-demand for a flat baseline? Are you paying for commitments you do not use? | Cost Explorer Savings Plans reports. |
| Spot share of eligible compute | Discount capture on interruptible work. | Cost Explorer by purchase option. |
| Untagged spend | Money nobody owns. | Cost Explorer filter "no tag key". |
| Idle resource count | Waste in inventory. | Trusted Advisor and Compute Optimizer idle findings. |
| Non-prod spend outside business hours | Whether schedules are working. | Cost Explorer hourly granularity by `Environment` tag. |
| Data transfer and NAT processing spend | The surprise line items. | Cost Explorer usage types `DataTransfer-*`, `NatGateway-Bytes`. |
| Storage by class | Whether lifecycle policies move data down. | S3 Storage Lens. |
| Budget variance | Forecast accuracy. | AWS Budgets forecast vs actual. |
| Cost review cadence | Whether optimisation is a process or an event. | Team calendar. |

## References

* [Cost Optimization pillar whitepaper](https://docs.aws.amazon.com/wellarchitected/latest/cost-optimization-pillar/welcome.html)
* [AWS Cost Management user guide](https://docs.aws.amazon.com/cost-management/latest/userguide/what-is-costmanagement.html)
* [Using cost allocation tags](https://docs.aws.amazon.com/awsaccountbilling/latest/aboutv2/cost-alloc-tags.html)
* [AWS Budgets](https://docs.aws.amazon.com/cost-management/latest/userguide/budgets-managing-costs.html)
* [AWS Cost Anomaly Detection](https://docs.aws.amazon.com/cost-management/latest/userguide/manage-ad.html)
* [Savings Plans user guide](https://docs.aws.amazon.com/savingsplans/latest/userguide/what-is-savings-plans.html)
* [Amazon EC2 Spot Instances](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/using-spot-instances.html)
* [AWS Compute Optimizer](https://docs.aws.amazon.com/compute-optimizer/latest/ug/what-is-compute-optimizer.html)
* [Amazon EC2 data transfer pricing](https://aws.amazon.com/ec2/pricing/on-demand/#Data_Transfer)
* [VPC gateway endpoints](https://docs.aws.amazon.com/vpc/latest/privatelink/gateway-endpoints.html)
* [Amazon S3 storage classes and lifecycle](https://docs.aws.amazon.com/AmazonS3/latest/userguide/storage-class-intro.html)
* [Amazon EBS gp3 volumes](https://docs.aws.amazon.com/ebs/latest/userguide/general-purpose.html)
* [AWS Instance Scheduler](https://aws.amazon.com/solutions/implementations/instance-scheduler-on-aws/)
* [AWS Pricing Calculator](https://calculator.aws/)
