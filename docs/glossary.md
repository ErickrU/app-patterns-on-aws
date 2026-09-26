# Glossary

Terms used across the patterns, decision guides and playbooks, in alphabetical order. Each entry is one
or two sentences; follow the links to the page that explains the concept in depth.

## A

* **ABAC (attribute-based access control).** Authorisation decided by comparing attributes (tags) on
  the principal with attributes on the resource, for example `aws:PrincipalTag/tenant` must equal
  `aws:ResourceTag/tenant`. Scales better than one policy per user or per resource; see
  [security](well-architected/security.md).
* **ACID.** The transaction guarantees of relational databases: atomic (all or nothing), consistent
  (invariants hold), isolated (concurrent transactions do not see each other's partial work), durable
  (committed data survives failure). Contrast with BASE; see [databases](decision-guides/databases.md).
* **Anti-corruption layer.** A translation layer between a new system and a legacy one so the new model
  is not polluted by the old one's data shapes and quirks; a building block of the
  [strangler fig migration](../patterns/26-strangler-fig-migration/).
* **Availability Zone (AZ).** One or more data centres with independent power, cooling and networking
  inside a Region, connected to the other AZs by low-latency links. The basic fault isolation boundary
  for high availability.

## B

* **Backpressure.** A mechanism by which a slow consumer signals producers to slow down (or a buffer
  absorbs the difference) instead of being overwhelmed; queues, bounded pools and throttling are forms
  of it. See [messaging](decision-guides/messaging-integration.md).
* **BASE.** Basically available, soft state, eventually consistent: the trade-off many distributed
  NoSQL stores make, favouring availability and horizontal scale over strict consistency.
* **Blast radius.** The set of customers, requests or components affected when a given thing fails. Fault
  isolation (AZs, Regions, cells, accounts) exists to make it small.
* **Blue/green deployment.** Run the new version (green) alongside the old (blue), switch all traffic
  at once, keep blue running for instant rollback. See [zero-downtime deployments](playbooks/zero-downtime-deployments.md).

* **Burn rate.** How fast a service is consuming its error budget relative to the rate that would
  exhaust it exactly at the end of the SLO window; a burn rate of 10 means the budget will be gone in a
  tenth of the window. Used for alerting.

## C

* **Cache-aside.** The application checks the cache first; on a miss it reads the database, writes the
  result into the cache with a TTL, and returns it. The default caching strategy; see
  [caching strategies](../patterns/24-caching-strategies/).
* **Canary deployment.** Send a small share of traffic (1-10%) to the new version, watch alarms for a
  bake period, then shift the rest or roll back automatically.
* **CAP theorem.** In the presence of a network partition, a distributed system must choose between
  consistency (every read sees the latest write) and availability (every request gets a response).
  Frames the strong-versus-eventual decision.
* **Cardinality.** The number of distinct values of a dimension (user id has high cardinality, HTTP
  status has low). High-cardinality dimensions in metrics create many time series and cost; they belong
  in logs or traces.
* **CDC (change data capture).** Reading a database's change log (binlog, WAL, DynamoDB Streams) to
  publish inserts, updates and deletes as events, avoiding dual writes.
* **CDN (content delivery network).** A network of edge locations that cache content near users and
  terminate connections there; CloudFront on AWS. Caches content, as opposed to a data cache such as
  ElastiCache which caches query results.
* **Cell.** In cell-based architecture, a complete, independent copy of the workload that serves a
  fixed subset of customers, so a failure or bad deployment is contained to one cell. See
  [cell-based architecture](../patterns/16-cell-based-architecture/).
* **Chaos engineering.** Deliberately injecting failures (stop an instance, add latency, throttle an
  API) in a controlled experiment to learn how the system behaves before a real failure does. AWS Fault
  Injection Service is the managed tool.
* **CIDR.** Classless Inter-Domain Routing notation for an address block: `10.0.0.0/16` fixes the first
  16 bits, leaving 65,536 addresses; `/24` gives 256, `/32` is one host. RFC 1918 defines the private
  ranges `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`. See [networking](decision-guides/networking.md).
* **Circuit breaker.** A client-side pattern that stops calling a failing dependency for a cooling
  period after repeated errors, returning a fallback instead, so the dependency can recover and the
  caller does not exhaust its own resources.
* **Cold start.** The extra latency when a serverless function or container must be initialised before
  handling its first request; see [compute](decision-guides/compute.md).
* **Columnar storage.** Storing table data column by column (Parquet, ORC, Redshift) so analytical
  queries read only the columns they need, with better compression; the opposite of row storage used by
  OLTP engines.
* **Compression.** Encoding data to occupy fewer bytes (gzip, zstd, Parquet encodings); reduces every
  copy. Compare deduplication.
* **Connection draining.** Letting in-flight requests on a target finish (for a configured
  deregistration delay) before removing it from a load balancer, so deployments and scale-in do not cut
  connections.
* **Container.** A process isolated by kernel namespaces and cgroups that shares the host kernel, starts
  in seconds and is packaged as an immutable image; compare virtual machine.
* **CQRS (command query responsibility segregation).** Separate models and often separate stores for
  writes (commands) and reads (queries), letting each be optimised and scaled independently. See
  [saga orchestration and CQRS](../patterns/11-saga-orchestration-cqrs/).
* **Customer-managed key (KMS CMK).** A KMS key you create and whose policy you control, with rotation,
  cross-account grants and a CloudTrail record of every use; contrast with AWS-managed keys.

## D

* **Dead-letter queue (DLQ).** A queue that receives messages that failed processing a configured number
  of times, isolating them so they do not block the main queue and can be inspected and redriven.
* **Deduplication.** Detecting identical blocks or files (by hash) across a data set and storing one
  copy with references; effective when many copies exist (backups, VM images). Compare compression.
* **Disaster recovery (DR).** Restoring a workload after a large failure (Region, corruption,
  destructive change) within stated RTO and RPO, usually from another Region or a point in time.
  Contrast high availability. See [disaster recovery](decision-guides/disaster-recovery.md).
* **Dual write.** Writing the same change to two systems from application code (database and cache,
  database and search index); fragile because the second write can fail. CDC or the outbox pattern
  avoids it.

## E

* **Embedded Metric Format (EMF).** A JSON log format that CloudWatch turns into metrics automatically,
  letting applications publish high-volume custom metrics without API calls.
* **Embedding.** A vector of numbers produced by a model that represents the meaning of a text, image or
  other item, so similar items are close together; the basis of semantic search in RAG.
* **Envelope encryption.** Encrypting data with a data key, then encrypting the data key with a root
  key held in KMS; one KMS call per object or volume rather than per byte. How every AWS service
  encrypts at rest.
* **Error budget.** The amount of unreliability an SLO permits (an SLO of 99.9% leaves 0.1% of requests
  or about 43 minutes per month); spending it deliberately on releases and experiments is the point.
* **Event sourcing.** Storing every state change as an immutable event and deriving current state by
  replaying them, giving a complete audit trail and the ability to rebuild views.
* **Eventual consistency.** Replicas converge to the same value after a delay (typically under a second)
  during which a read may return an older value; the price of availability and low latency across
  Regions.
* **Exponential backoff with jitter.** Retrying after increasing delays (1 s, 2 s, 4 s) with a random
  component so that many clients do not retry in lockstep and create a retry storm.

## F

* **Feature flag.** A runtime switch that turns a feature on or off for a cohort without redeploying,
  separating deployment from release; AWS AppConfig provides managed flags.
* **FinOps.** The practice of making engineering, finance and business jointly responsible for cloud
  spend: visibility, attribution, optimisation and forecasting. See
  [cost optimization](well-architected/cost-optimization.md).

## G

* **Game day.** A scheduled exercise in which a team injects a failure or simulates an incident against a
  realistic environment to test systems, runbooks and people.
* **Global Database (Aurora).** One primary Region (read/write) and up to ten secondary Regions
  (read-only) replicated at the storage layer with sub-second lag; secondaries can be promoted for DR
  and can forward writes to the primary.
* **Global Tables (DynamoDB).** A table replicated across Regions in which every replica accepts reads
  and writes (multi-active), with last-writer-wins or multi-Region strong consistency.
* **gp3.** The current general-purpose EBS SSD volume type: 3,000 IOPS and 125 MB/s at any size, with
  IOPS and throughput provisionable independently of capacity, about 20% cheaper than gp2.
* **Graviton.** AWS-designed arm64 processors offering roughly 40% better price-performance and up to
  60% less energy for the same work than comparable x86 instances; available for EC2, RDS, Aurora,
  ElastiCache, Lambda and Fargate.
* **Guardrail.** In generative AI, a policy layer (Amazon Bedrock Guardrails) that filters harmful
  content, denied topics and sensitive information in prompts and responses. In governance, a
  preventive control such as an SCP.

## H

* **Health check.** A periodic probe (HTTP path, TCP connect) that a load balancer, Auto Scaling group
  or Route 53 uses to decide whether a target may receive traffic; it should test dependencies, not only
  process liveness.
* **High availability (HA).** Surviving local failures (instance, node, AZ) with no or minimal downtime
  through redundancy inside a Region: Multi-AZ, Auto Scaling, load balancing. Contrast disaster recovery.
* **Horizontal scaling (scale out).** Adding more instances, tasks, shards or replicas to share load;
  requires stateless design or partitioning. Contrast vertical scaling.
* **Hot partition.** A partition or shard that receives a disproportionate share of traffic because of a
  poorly distributed key, becoming the bottleneck for the whole table or stream.

## I

* **Idempotency.** The property that performing an operation more than once has the same effect as
  performing it once, so retries and replays are safe; implemented with idempotency keys or conditional
  writes.
* **Identity federation.** Trusting an external identity provider (corporate directory) to authenticate
  users, who then receive temporary AWS credentials through SAML 2.0 or OIDC via IAM Identity Center;
  single sign-on without duplicating users.
* **IMDSv2.** Version 2 of the EC2 Instance Metadata Service, which requires a session token obtained
  with a PUT request, defeating the server-side request forgery attacks that stole instance credentials
  from IMDSv1.

* **Intelligent-Tiering.** An S3 storage class that moves each object between frequent, infrequent and
  archive access tiers based on observed access, with no retrieval fees; the default when access patterns
  are unknown.
* **IOPS.** Input/output operations per second; the measure of how many small random reads and writes a
  storage device sustains. Compare throughput.

## L

* **Last-writer-wins (LWW).** Conflict resolution in multi-active replication where, when two Regions
  write the same item concurrently, the write with the latest timestamp is kept and the other discarded.
* **Layer 4 / Layer 7 load balancing.** Layer 4 (Network Load Balancer) balances TCP/UDP connections by
  IP and port; Layer 7 (Application Load Balancer) understands HTTP and routes by host, path and headers,
  terminates TLS and integrates with WAF.

## M

* **Multi-AZ.** Deploying redundant copies of a resource in two or more Availability Zones with automatic
  failover (RDS standby, ElastiCache replicas, Auto Scaling across AZs), so the loss of an AZ does not
  cause an outage.
* **Multi-Region strong consistency (MRSC).** A DynamoDB Global Tables mode in which reads in any Region
  return the latest committed write from any Region, at the cost of higher write latency; the alternative
  to eventual consistency with last-writer-wins.

## N

* **NAT (network address translation).** Rewriting private source addresses to a public address so
  resources in private subnets can reach the internet without being reachable from it; a NAT gateway on
  AWS. IPv6 does not need it (an egress-only internet gateway plays the outbound-only role).

## O

* **OAC (Origin Access Control).** The CloudFront mechanism that signs requests to an S3 origin so the
  bucket can stay private and accept reads only from that distribution.
* **OLTP / OLAP.** Online transaction processing (many small, fast reads and writes with strong
  consistency; RDS, Aurora, DynamoDB) versus online analytical processing (few queries scanning huge
  volumes; Redshift, Athena). Separate them so reports never slow transactions.
* **OpenTelemetry.** The open standard and SDKs for traces, metrics and logs; the AWS Distro for
  OpenTelemetry exports to X-Ray and CloudWatch.

## P

* **p99.** The 99th percentile of a latency distribution: 99% of requests were faster than this value.
  Tail latency matters because a page with many calls will hit the tail often.
* **Partition key.** The attribute that decides which partition or shard stores an item (DynamoDB,
  Kinesis, Keyspaces); its cardinality and distribution determine whether the store scales or develops
  hot partitions.
* **Permissions boundary.** An IAM policy attached to a user or role that caps the maximum permissions
  it can have regardless of its identity policies; lets teams create roles without escalating beyond the
  boundary.
* **PITR (point-in-time recovery).** Restoring a database to any second within a retention window (up to
  35 days) from continuous backups; protects against logical errors that replication faithfully copies.

## R

* **RAG (retrieval-augmented generation).** Answering a question by first retrieving relevant documents
  (via embeddings and a vector store) and then asking a language model to answer using them, grounding
  the answer in your data. See [generative AI with RAG](../patterns/28-genai-rag-bedrock/).
* **Read replica.** An asynchronously (or, for Aurora, storage-level) replicated copy of a database that
  serves read queries, offloading the primary; reads from it may lag.
* **Region.** A geographic area with several isolated Availability Zones and its own instance of most
  AWS control planes; the boundary for disaster recovery and data residency.
* **Rolling update.** Replacing instances or tasks in batches behind a load balancer, waiting for health
  between batches; no extra capacity needed but old and new versions coexist during the roll.
* **RPO (recovery point objective).** The maximum acceptable data loss expressed as time; improved by
  replicating or backing up more frequently.
* **RTO (recovery time objective).** The maximum acceptable downtime after a disaster; improved by
  capacity that is already running and by automated failover.
* **RUM (real user monitoring).** Measuring performance and errors from real users' browsers or apps
  (CloudWatch RUM), as opposed to synthetic probes.

## S

* **Saga.** A sequence of local transactions across services, each with a compensating action, that
  together achieve a business transaction without a distributed lock; orchestrated (Step Functions) or
  choreographed (events).
* **Savings Plans.** A commitment to a USD-per-hour spend on compute for one or three years in exchange
  for discounts of up to 72%; Compute Savings Plans apply to EC2, Fargate and Lambda in any Region.
* **SCP (service control policy).** An AWS Organizations policy that sets the maximum permissions for
  every principal in an account or organisational unit; used for guard rails such as denying disabling
  CloudTrail or leaving approved Regions.
* **Security group / network ACL.** A security group is a stateful firewall on a network interface with
  allow rules that can reference other groups; a network ACL is a stateless firewall on a subnet with
  ordered allow and deny rules that must permit return traffic explicitly.
* **Serverless.** Services where you do not manage servers or capacity, that scale per event or request
  and bill per use (Lambda, Fargate, DynamoDB, S3, Aurora Serverless v2); watch for cold starts and for
  steady 24/7 loads where provisioned capacity is cheaper.
* **Sharding.** Splitting a data set across several database instances or partitions by key so writes
  scale horizontally; automatic in DynamoDB and Keyspaces, manual in classic relational engines.
* **Shield.** AWS DDoS protection: Shield Standard is automatic and free at CloudFront, Route 53 and
  Global Accelerator; Shield Advanced adds detection, response team engagement and cost protection.
* **SLI / SLO / SLA.** A service level indicator is a measurement (share of requests under 300 ms); a
  service level objective is the target for it (99.9% over 30 days); a service level agreement is the
  contractual promise with consequences, usually looser than the internal SLO.
* **Spot Instances.** Spare EC2 capacity at up to 90% discount that AWS can reclaim with a two-minute
  notice; for fault-tolerant, interruptible work.
* **Star schema.** A warehouse design with one central fact table (events, orders) joined to denormalised
  dimension tables (date, customer, product); simple joins, fast for BI. A snowflake schema normalises
  the dimensions further.
* **Static stability.** A system keeps working during a failure without having to make any changes
  (no API calls, no new resources), because the capacity and configuration to absorb the failure are
  already in place. See [reliability](well-architected/reliability.md).
* **Strangler fig.** Incrementally replacing a monolith by routing one capability at a time to a new
  implementation behind a facade until the old system can be retired. See
  [strangler fig migration](../patterns/26-strangler-fig-migration/).
* **Strong consistency.** Every read returns the most recent committed write; simpler to reason about,
  costlier in latency, hard across Regions.
* **Synthetics.** Scripted probes (CloudWatch Synthetics canaries) that exercise endpoints or user
  journeys on a schedule from outside, detecting failures before real users report them.

## T

* **Target tracking.** An Auto Scaling policy that adds or removes capacity to keep a metric (CPU,
  requests per target, queue depth per instance) at a target value.
* **Throughput.** The volume of data moved per unit of time (MB/s, requests per second); large
  sequential transfers are throughput-bound while small random operations are IOPS-bound.
* **Thundering herd.** Many clients or cache entries expiring or retrying at the same instant, producing
  a spike on the backend; mitigated with jittered TTLs and backoff.
* **Token (LLM).** The unit of text a language model reads and writes (roughly three quarters of a word
  in English); models have context limits in tokens and are billed per token.
* **TTL (time to live).** How long a cached item, DNS record or message remains valid before it expires;
  short TTLs give freshness and fast failover, long TTLs give higher hit ratios.

## U

* **Unit economics.** Cost per unit of business output (per order, per tenant, per thousand requests);
  the metric that shows whether a system gets more efficient as it grows.

## V

* **Vector store.** A database that stores embeddings and answers nearest-neighbour queries (OpenSearch
  Service, Aurora PostgreSQL with pgvector, Amazon S3 Vectors); the retrieval layer of RAG.
* **Vertical scaling (scale up).** Moving to a larger instance class; simple but with a ceiling and
  usually a restart. Contrast horizontal scaling.
* **Virtual machine.** A full emulated computer with its own kernel and operating system, isolated by a
  hypervisor, booting in minutes; an EC2 instance. Compare container.
* **VPC endpoint.** A private connection from a VPC to an AWS service or a PrivateLink service that keeps
  traffic off the internet and off NAT gateways; gateway endpoints (S3, DynamoDB) are free.

## W

* **WAF (web application firewall).** AWS WAF inspects HTTP requests at CloudFront, ALB or API Gateway
  and blocks, counts or challenges them by managed rule groups (SQL injection, known bad inputs, IP
  reputation), rate limits and custom rules.

## X

* **X-Ray.** The AWS distributed tracing service that records segments for each hop of a request so the
  slow or failing downstream call can be identified.
