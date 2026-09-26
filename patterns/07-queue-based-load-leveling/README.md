# 07. Queue-based load leveling

`Pillars: Reliability · Performance · Cost` · `Complexity: medium` · `Cost tier: $$ (dev ≈ USD 60/month, prod ≈ USD 140/month idle, ≈ USD 500/month at 50M jobs)`

A queue between the callers and the workers: API Gateway writes every request straight into an
Amazon SQS queue and answers `202 Accepted` in milliseconds, while two kinds of consumers (a Lambda
function with a concurrency ceiling and an ECS Fargate fleet that scales on backlog per task) drain
the queue at the pace the downstream can take. A burst of ten thousand requests in one minute
becomes a steady stream; nothing downstream ever sees more work than it asked for.

## TL;DR

* **Ingest without compute**: `POST /jobs` on a REST API is a direct **API Gateway to SQS
  `SendMessage` service integration**. There is no Lambda in the ingest path, nothing to cold-start,
  nothing to scale; a Velocity mapping template turns the JSON body into the SQS Query API call and
  the client gets `{"jobId": ..., "status": "accepted"}` with a 202.
* **The buffer**: a standard SQS queue with 4-day retention, 20-second long polling, a 360-second
  visibility timeout (6x the Lambda consumer timeout) and a redrive policy that parks a message in a
  **dead-letter queue** (14-day retention) after `MaxReceiveCount` (3) receives. An optional
  **FIFO pair** adds ordering per `groupId` and 5-minute deduplication by `requestId`.
* **Back-pressure made explicit**: the stage and the usage plan throttle at 100 requests/s (500 in
  prod) and the API returns `429` with a `Retry-After` header, so producers slow down instead of the
  queue growing without bound; SQS or KMS trouble becomes a `503` with `Retry-After: 5`.
* **Two consumer scaling models on one queue**: a Python 3.12 arm64 **Lambda** behind an event
  source mapping with `MaximumConcurrency` (5 dev / 50 prod), batches of 10, a 5-second batching
  window and partial batch failure reporting; and an **ECS Fargate** service on Graviton whose
  target-tracking policy keeps *messages visible / running tasks* near `BacklogPerTaskTarget`.
* **At-least-once made harmless**: both consumers write the outcome to a DynamoDB results table
  with a conditional `PutItem` on `jobId` (the SQS message id), so a duplicate delivery is skipped,
  counted and deleted. Poison jobs fail three times and land in the DLQ; `aws sqs
  start-message-move-task` redrives them once the consumer is fixed.
* **Observability that follows a job**: 12 alarms (14 with FIFO) on the API, the queue (age of the
  oldest message is the SLA signal, sustained depth the capacity signal), the DLQ and both consumer
  fleets; one composite alarm `QUEUE-PIPELINE-UNHEALTHY` to page on; a dashboard that reads left to
  right like a job.
* Four layers (`00-network`, `10-queue-ingest`, `20-consumers`, `30-observability`). Only the Fargate
  fleet needs the VPC. `Environment=prod` switches on 3 AZs with a NAT gateway per AZ, table
  retention with point-in-time recovery and deletion protection, 365-day logs and a 30-day KMS
  deletion window.

## Problem and context

An image-processing service receives uploads from a mobile app. Most of the day it handles a few
requests per second; at 9 am, when a marketing push lands, it receives 8,000 in a minute. The
service calls a resizing library that saturates a CPU for half a second per image and writes to a
database with a fixed connection pool. Every previous attempt to survive the burst has been the same:
add servers until the peak fits, then pay for them the other 23 hours. When the peak is bigger than
planned, the database connection pool runs dry, requests time out, the mobile app retries, and the
retries turn a spike into an outage.

The mistake is treating a burst of *work* as a burst of *requests that must be answered now*.
Nobody needs the thumbnail in 200 ms; they need a reliable promise that it will exist. Load balancing
spreads the same instantaneous load across more machines and still needs enough machines for the
peak. **Load leveling** changes the shape of the load instead: a queue absorbs the burst at the rate
it arrives and releases it at the rate the workers can sustain, and the only thing that grows during
the burst is the queue depth, which is cheap and has a known maximum age. The producer's experience
becomes "accepted in 30 ms" regardless of what happens behind the queue; the consumer's experience
becomes "never more than N jobs at a time", where N is a number you choose to protect the database,
the partner API or the GPU.

This pattern shows the AWS shape of that idea with real numbers: how to accept work without running
any code, how to size the visibility timeout and the receive count, how to keep the queue from
becoming an unbounded liability, how two very different consumer fleets decide how many of them to
run, and what to do with the message that will never succeed.

## When to use it / when not to use it

Use it when:

* Arrival rate and processing rate differ, and the difference is bursty rather than permanent
  (campaign launches, batch uploads at end of day, IoT devices reconnecting after an outage).
* The caller can accept "acknowledged, not done" and either polls for a result, receives a callback,
  or does not care (fire-and-forget telemetry, audit records, notification sends).
* A downstream has a hard capacity ceiling you must not exceed: database connections, a partner's
  rate limit, licensed seats, a GPU pool. `MaximumConcurrency` and `FargateMaxTasks` are that ceiling.
* Work must survive a consumer outage: a broken worker over a long weekend should lose nothing, so
  the 4-day retention and the DLQ are worth more than a faster path.
* Consumers need different runtimes for different jobs: seconds of work fits Lambda, minutes of work
  with large dependencies fits Fargate; both can drain the same queue.

Do not use it when:

* The caller needs the result in the response (price a basket, authorise a card, render a page):
  that is a synchronous tier, see the [three-tier web app](../01-three-tier-web-app/). Queue the
  side effects, not the answer.
* Several consumers need the *same* message and routing depends on its content: use a bus and
  fan-out, see [event-driven architecture](../06-event-driven-architecture/). SQS delivers each
  message to one consumer.
* You need replay, many independent readers of the same ordered log, or sub-second aggregation over
  a stream: that is [real-time streaming](../08-real-time-streaming/) with Kinesis.
* The work is scheduled, large and chunky (nightly reports, ML training): [batch processing](../09-batch-processing/)
  with AWS Batch or Step Functions Map manages jobs, retries and compute pools better than a queue.
* One request is a multi-step transaction with compensation and a place to ask "where is order
  1234?": [saga orchestration and CQRS](../11-saga-orchestration-cqrs/) keeps explicit state.

The [messaging and integration decision guide](../../docs/decision-guides/messaging-integration.md)
compares SQS, SNS, EventBridge, Kinesis and MQ side by side.

## Architecture

```mermaid
flowchart LR
    P([Producers<br/>mobile app, partners, other services]) -->|POST /jobs + x-api-key<br/>202 in ~30 ms, 429/503 + Retry-After| API

    subgraph INGEST["Layer 10 - queue and ingest (no VPC)"]
        API[API Gateway REST, regional<br/>request validation, usage plan<br/>100 req/s stage + per-key throttle]
        API -->|SQS SendMessage<br/>service integration, integration role| Q[(jobs queue - standard<br/>VT 360 s, retention 4 d<br/>long polling 20 s, 256 KB)]
        API -.->|POST /jobs/ordered<br/>optional FIFO variant| QF[(ordered-jobs.fifo<br/>MessageGroupId = groupId<br/>dedup by requestId, 5 min)]
        Q -.->|after 3 receives| DLQ[(jobs-dlq<br/>14 d retention<br/>redrive allow: jobs only)]
        QF -.->|after 3 receives| DLQF[(ordered-jobs-dlq.fifo)]
        KMS[KMS customer-managed key<br/>queues, table, topic, logs]
        LOG[API access log group<br/>JSON, 30 / 365 d]
        API -.-> LOG
    end

    subgraph CONSUMERS["Layer 20 - consumers"]
        ESM[Event source mapping<br/>batch 10, window 5 s<br/>MaximumConcurrency 5 / 50<br/>ReportBatchItemFailures]
        L[Lambda consumer<br/>Python 3.12 arm64, 256 MB, 60 s]
        ESM --> L
        subgraph VPC["Layer 00 - VPC 10.7.0.0/16, private app subnets, 2-3 AZs"]
            F[ECS Fargate service, Graviton<br/>0.25 vCPU / 512 MB per task<br/>min 1 / max 4 dev - min 2 / max 20 prod]
            NAT[NAT gateway<br/>1 in dev, 1 per AZ in prod]
        end
        AAS[Application Auto Scaling<br/>target tracking: visible / running tasks<br/>target 100, cooldown 60 s out / 300 s in]
        AAS -.->|desired count| F
    end

    Q -->|poll| ESM
    QF -.->|poll, one batch per group| ESM
    Q -->|ReceiveMessage, long poll<br/>via NAT| F
    L -->|conditional PutItem on jobId| T[(DynamoDB job-results<br/>on-demand, TTL 30 d<br/>PITR + deletion protection in prod)]
    F -->|conditional PutItem<br/>via gateway endpoint| T

    subgraph OBS["Layer 30 - observability"]
        AL[12-14 alarms<br/>+ composite QUEUE-PIPELINE-UNHEALTHY]
        DB[Dashboard<br/>ingest API, queue, consumers, DLQ]
    end
    AL --> SNS[SNS alarm topic<br/>KMS encrypted, optional e-mail]
```

The whole synchronous path is API Gateway and SQS. Everything to the right of the queue is
asynchronous and can be slow, throttled, redeployed or down without a producer noticing anything
other than a growing `ApproximateAgeOfOldestMessage` on the dashboard.

## Components

| Service | Role in this pattern | Why this service | Alternatives |
|---|---|---|---|
| Amazon API Gateway (REST, regional) | Accepts `POST /jobs` (and `/jobs/ordered`), validates the body against a JSON schema, meters and throttles per API key, calls SQS directly and maps the reply to a 202 | REST APIs support AWS service integrations, request validators, usage plans and gateway responses; HTTP APIs do not. Throttling with `Retry-After` is the back-pressure valve | HTTP API + Lambda proxy (cheaper per request, adds a function); ALB + app tier; SDK clients calling SQS directly with IAM |
| Amazon SQS standard queue | The buffer: 4-day retention, 20 s long polling, 360 s visibility timeout, redrive to the DLQ after 3 receives, KMS with hourly data-key reuse | Nearly unlimited throughput, no capacity to provision, per-message visibility control, native DLQ redrive, pay per request | SQS FIFO (ordering, 300 msg/s per group); Kinesis Data Streams (replay, many readers); Amazon MQ (AMQP/JMS compatibility) |
| Amazon SQS dead-letter queue | Parks messages that failed `MaxReceiveCount` times, 14-day retention, `RedriveAllowPolicy` limited to the jobs queue | Isolates poison messages without losing them; `start-message-move-task` redrives in bulk with a rate limit | Route failures to S3 or a database from the consumer; EventBridge Pipes with a DLQ |
| Amazon SQS FIFO queue pair (optional) | `POST /jobs/ordered`: order per `groupId`, deduplication by `requestId` or body hash for 5 minutes, high-throughput mode (`perMessageGroupId`) | The only SQS mode with ordering and exactly-once *enqueue*; the DLQ of a FIFO queue must itself be FIFO | Kinesis with a partition key; DynamoDB conditional writes for deduplication on a standard queue |
| AWS Lambda (Python 3.12, arm64) | Consumer 1: event source mapping polls the queue, batches 10 records or 5 s, `MaximumConcurrency` caps parallel invocations, `ReportBatchItemFailures` returns only the failed records | No poller to run, scales to the concurrency ceiling in seconds, pays only while processing; the ceiling protects a fixed-capacity downstream | Fargate only; EventBridge Pipes to any target; Step Functions for multi-step jobs |
| Amazon ECS on AWS Fargate (Graviton) | Consumer 2: long-running pollers (0.25 vCPU / 512 MB) in private subnets, SIGTERM-aware, heartbeat the visibility timeout on long jobs, exponential back-off on failure | Jobs of minutes, large dependencies, persistent connections or GPUs do not fit Lambda; a service keeps at least one poller alive | EC2 Auto Scaling group with the same backlog metric; EKS with KEDA's SQS scaler |
| Application Auto Scaling | Target tracking on metric math `IF(tasks > 0, visible / tasks, visible)` against `BacklogPerTaskTarget`; 60 s scale-out, 300 s scale-in cooldown | Backlog per task is the only metric that answers "are there enough of us"; CPU is meaningless for I/O-bound pollers | Step scaling on raw queue depth; scheduled scaling for predictable peaks |
| Amazon DynamoDB (on-demand) | `job-results` table keyed by `jobId`; the conditional `PutItem` is both the result record and the idempotency check; TTL after 30 days; PITR and deletion protection in prod | Bursty writes without capacity planning; conditional writes give first-writer-wins for free | Aurora/RDS results table; S3 objects per job; ElastiCache for short-lived idempotency keys |
| AWS KMS customer-managed key | Encrypts the queues, the DLQs, the results table, the alarm topic and every log group; yearly rotation; alias `alias/<project>-<env>` | Messages wait for seconds to days; one key with `kms:ViaService` conditions keeps the grant surface small | SQS-managed SSE (`SQS_MANAGED`) when key policy control is not required |
| Amazon CloudWatch + X-Ray | 12-14 alarms, one composite alarm, dashboard, EMF custom metrics (`JobsProcessed`, `DuplicatesSkipped`, `JobsFailed` per consumer), JSON access logs, Container Insights, traces of the API to SQS hop | Age of the oldest message and DLQ depth are native SQS metrics; EMF turns a log line into metrics with no API calls | Third-party APM; OpenTelemetry collector sidecar |
| Amazon VPC (layer 00) | Private app subnets, NAT gateway(s), S3 and DynamoDB gateway endpoints, flow logs; used only by the Fargate fleet | Fargate tasks need a network; the queue, the API and Lambda do not | Add an SQS interface endpoint when the fleet's SQS traffic exceeds the endpoint's hourly price |
| Amazon SNS alarm topic | Every alarm publishes here; optional e-mail subscription via `AlarmEmail` | Encrypted, one place to hang on-call integrations | EventBridge alarm state-change rule to a ticketing system |

## Request and data flow

1. A producer sends `POST https://<api-id>.execute-api.<region>.amazonaws.com/v1/jobs` with an
   `x-api-key` header and a JSON body such as `{"jobType": "resize", "payload": {...}, "durationMs": 500}`.
2. API Gateway checks the key against the usage plan (100 req/s, burst 200, 1M requests/month in dev;
   500 / 1,000 / 50M in prod). Over the rate: `429` with `Retry-After: 2`. Over the monthly quota:
   `429` with `Retry-After: 3600`. Then the request validator rejects any body that fails the `Job`
   model (`jobType` required, `durationMs` 0-30,000, no extra properties) with `400` and the
   validation message. Nothing has touched the queue yet.
3. The integration assumes `<project>-<env>-jobs-api-to-sqs`, a role that may only `sqs:SendMessage`
   to this pattern's queue(s) and use the KMS key through SQS. The Velocity template form-encodes
   `Action=SendMessage&MessageBody=<url-encoded body>` plus two message attributes: `jobType` (so a
   consumer can filter without parsing) and `requestId` (the API Gateway request id, for tracing).
4. SQS encrypts the message with the pattern's key (one data key per hour thanks to
   `KmsDataKeyReusePeriodSeconds`), stores it redundantly across AZs and returns the `MessageId`.
   API Gateway maps the reply to `202 {"jobId": "<MessageId>", "status": "accepted", "requestId": ...}`.
   A 4xx from SQS becomes `400`; a 5xx from SQS or KMS becomes `503` with `Retry-After: 5`. One JSON
   access-log line records the caller's key id, status, latency and integration latency.
5. The Lambda event source mapping long-polls the queue with the function's role. It assembles up to
   10 messages or waits up to 5 seconds, then invokes the consumer, never with more than
   `LambdaMaxConcurrency` invocations in flight. Received messages become invisible for 360 seconds.
6. The consumer checks it has enough time left for each job (`durationMs` + 3 s margin), does the
   work (the demo sleeps `durationMs`; `jobType: poison` always raises), then writes
   `{jobId, status, consumer, result, receiveCount, processedAt, expiresAt}` to the results table with
   `attribute_not_exists(jobId)`. A failed condition means a duplicate delivery: counted as
   `DuplicatesSkipped`, treated as success. Records that failed or ran out of time are returned in
   `batchItemFailures`; Lambda deletes the rest and only the failed ones become visible again.
7. Meanwhile the Fargate tasks poll the same queue with `ReceiveMessage(MaxNumberOfMessages=10,
   WaitTimeSeconds=20)`. Every minute Application Auto Scaling evaluates *visible messages / running
   tasks*; above the target of 100 it adds tasks proportionally (up to `FargateMaxTasks`), below it
   removes them after a 5-minute cooldown, never below 1 (dev) or 2 (prod). A task processes each
   message, heartbeats the visibility timeout for jobs longer than 20 s, records the result the same
   way, and deletes the batch. On failure it shortens the visibility to `min(15 × 2^receiveCount,
   360)` seconds so the retry happens in 30, 60, 120 s rather than after the full timeout.
8. Both consumers print one Embedded Metric Format line per batch, which CloudWatch turns into
   `JobsProcessed`, `DuplicatesSkipped` and `JobsFailed` under `<project>/<env>` with a `Consumer`
   dimension, without any `PutMetricData` call.
9. A message that has been received 3 times without being deleted is moved by SQS to `jobs-dlq` on
   the next receive attempt. The `jobs-dlq-not-empty` alarm fires within 5 minutes; an operator
   inspects it, fixes the consumer or drops the poison message, and runs
   `aws sqs start-message-move-task` to redrive the rest into the jobs queue at a chosen rate.
10. With the FIFO variant, `POST /jobs/ordered` sends `groupId` as `MessageGroupId` and, when present,
    `requestId` as `MessageDeduplicationId`. The FIFO event source mapping hands the Lambda one batch
    per group at a time; a failed record blocks its group (and comes back with everything after it
    in the batch) until it succeeds or lands in `ordered-jobs-dlq.fifo`.

## Well-Architected review

The [reliability pillar page](../../docs/well-architected/reliability.md) has the framework text;
this section lists what the templates actually do and which question each decision answers.

### Operational Excellence

* **OPS 4 (observability)**: the queue's `ApproximateAgeOfOldestMessage` is treated as the SLA
  ("an accepted job starts within `BacklogAgeThresholdSeconds`"), depth as capacity planning, DLQ
  depth as correctness. Consumers emit EMF metrics; the API writes structured JSON access logs with
  `integrationLatency` and `integrationStatus` so "is it us or SQS?" is a query, not a guess.
* **OPS 6 (deployment risks)**: the ECS service has the deployment circuit breaker with automatic
  rollback; `MinimumHealthyPercent` is 100 in prod. Because the queue buffers, dev accepts 0% during a
  deploy. The Lambda event source mapping can be disabled in one call to pause consumption.
* **OPS 8 / OPS 10**: one composite alarm routes to on-call; every alarm description says what to
  check first and which parameter to turn. The dashboard is laid out in the order a job travels.

### Security

* **SEC 3 (permissions)**: three narrow roles. The API integration role can only `SendMessage` to
  the pattern's queues and use the key `kms:ViaService: sqs`; consumer roles can receive, delete and
  change visibility on the queue, `PutItem` on the table, and use the key only via SQS and DynamoDB.
  Every role's trust policy pins `aws:SourceAccount`.
* **SEC 8 (data at rest)**: queues, DLQs, results table, alarm topic and all log groups use one
  customer-managed key with rotation; the key is retained if the stack is deleted.
* **SEC 9 (data in transit)**: the queue policy denies any `sqs:*` call with `aws:SecureTransport:
  false`; the consumer security group allows outbound 443 only and has no inbound rule at all.
* **SEC 4 (detection)**: VPC flow logs (30 / 365 days) and API access logs; `DataTraceEnabled` is
  off so job payloads never reach execution logs.
* Honest gap: `POST /jobs` uses `AuthorizationType: NONE`. The API key is metering, not
  authentication. Real callers need IAM authorization, a Cognito authorizer or a Lambda authorizer.

### Reliability

* **REL 4 (prevent failures in distributed systems)**: the producer path is idempotent from the
  client's point of view (a retry after a `503` at worst enqueues a duplicate, which the consumer's
  conditional write neutralises), the API returns `Retry-After` on every failure class, and the
  visibility timeout is 6x the Lambda timeout so a slow invocation never hands the same message to a
  second one.
* **REL 5 (withstand failures)**: retries with back-off (Fargate: 30 / 60 / 120 s; Lambda: after the
  visibility timeout), a bounded number of attempts (`MaxReceiveCount` 3) and a dead-letter queue.
  Long polling and batching keep the consumers from hammering an empty queue. 4-day retention means a
  consumer outage over a long weekend loses nothing.
* **REL 7 (adapt to demand)**: two independent scaling models, both bounded (`LambdaMaxConcurrency`,
  `FargateMaxTasks`), and a producer-side valve (`ApiThrottleRateLimit`). The `fargate-at-max-capacity`
  and `jobs-queue-depth-high` alarms say when the bounds are the bottleneck.
* **REL 1 (quotas)**: Fargate vCPU and Lambda account concurrency are the quotas to raise before
  raising the ceilings; the throttles alarm catches the Lambda one.
* **REL 9 / REL 10**: the results table has PITR and deletion protection in prod and is retained on
  stack deletion; the queue itself is Multi-AZ by construction, the fleet spans 2-3 AZs.

### Performance Efficiency

* **PERF 1 / PERF 2**: no compute on the synchronous path; API Gateway to SQS completes in tens of
  milliseconds regardless of consumer state. Lambda handles short jobs with sub-second scale-out,
  Fargate handles long ones; both run on Graviton.
* **PERF 3**: DynamoDB on-demand for bursty writes; `MaximumMessageSize` 256 KB with the S3 pointer
  convention for larger payloads.
* **PERF 4**: gateway endpoints keep DynamoDB and S3 traffic off the NAT gateway; SQS traffic goes
  through NAT until an interface endpoint pays for itself.

### Cost Optimization

* **COST 9 (manage demand and supply)**: this is the pattern's whole point. Capacity is sized for the
  *average*, the queue absorbs the *peak*, and the throttle caps what producers may ask for. The
  fleet scales in slower than it scales out to avoid oscillation, and scales to its minimum when idle.
* **COST 6 / COST 7**: 0.25 vCPU tasks (scale out, not up), arm64 everywhere, pay-per-request table,
  long polling (one request per 20 s per idle poller), hourly KMS data-key reuse, 5-second batching
  window for fewer and fuller Lambda invocations. One NAT gateway in dev.
* **COST 2 (govern usage)**: the usage plan's monthly quota is a hard budget per API key.

### Sustainability

* **SUS 2 (align resources to demand)**: nothing waits for work except one or two small pollers;
  the Lambda side is zero when the queue is empty, the Fargate side is at its minimum.
* **SUS 4 / SUS 5**: TTL deletes results after 30 days, log retention is 30 days outside prod, and
  Graviton (arm64) is used for both consumers.

## Failure modes and resilience

| Failure | Blast radius | Detection | Mitigation |
|---|---|---|---|
| Burst larger than the drain rate (e.g. 8,000 jobs in a minute) | None for producers (202 in ms); job latency grows | `jobs-backlog-age` (age > 300 s for 3 of 5 min), `jobs-queue-depth-high` (> 1,000 for 10 min), dashboard sent vs deleted | This is the pattern working. Lambda scales to `MaximumConcurrency` in seconds, Fargate adds tasks each minute; raise the ceilings if the downstream can take it, lower `ApiThrottleRateLimit` if it cannot |
| Runaway producer (bug, retry storm) | Would fill the queue and the downstream | `api-4xx-spike` (429s), access log by `apiKeyId` | Stage and per-key throttling return 429 + `Retry-After`; monthly quota stops the key; disable the key in the usage plan |
| Consumer bug: every job fails | Jobs are retried 3 times then parked; nothing lost | `lambda-consumer-errors` or `JobsFailed` EMF, then `jobs-dlq-not-empty` within 5 min | Fix and redeploy the consumer; redrive the DLQ with `start-message-move-task`; 14-day DLQ retention gives time |
| Poison message (one malformed job) | Standard queue: only that message. FIFO: its whole message group is blocked until it is parked | `JobsFailed` EMF with the `messageId` in the log line; DLQ alarm after 3 receives | `MaxReceiveCount` 3 bounds the cost; Fargate back-off shortens the retries; delete it from the DLQ rather than redriving it |
| Downstream outage (results table / KMS unavailable) | Consumers fail, messages return to the queue, age grows | Consumer errors alarm, backlog age alarm | Messages wait up to 4 days; after 3 attempts they park in the DLQ and are redriven after recovery |
| Lambda account concurrency exhausted by another workload | Lambda side stops draining; Fargate side unaffected | `lambda-consumer-throttles` (> 0) | Messages are safe in the queue; request a quota increase or reserve concurrency; the Fargate fleet keeps draining |
| Fargate tasks cannot start (image pull through NAT, pip install, Fargate quota) | Fargate side stops draining; Lambda side unaffected | `fargate-tasks-not-running` (desired - running > 0 for 10 min) | `aws ecs describe-tasks` stopped reason; bake a real image; per-AZ NAT in prod removes the single-NAT dependency |
| SQS or KMS unavailable on the ingest path | Producers get `503 + Retry-After: 5` | `api-5xx`, `api-latency-p99`, `integrationStatus` in the access log | Clients retry with back-off; nothing is lost that was acknowledged (SQS only returns 200 after durable storage) |
| Duplicate delivery (SQS at-least-once, visibility expired, batch retried) | One job processed twice | `DuplicatesSkipped` EMF | Conditional `PutItem` on `jobId` makes the second attempt a no-op |
| AZ failure | Prod: one of three NAT gateways and a third of the tasks; SQS, Lambda, API Gateway, DynamoDB are Multi-AZ services | Task gap alarm, backlog age | ECS relaunches tasks in the healthy AZs; per-AZ route tables mean survivors keep egress |
| Accidental stack deletion | Queue contents are lost (SQS has no snapshot); results table retained in prod | CloudFormation events | KMS key and prod table are `Retain`; the DLQ and queue are not: drain the queue before deleting |

**RTO / RPO.** Producers never see an outage of the consumers: the ingest path depends only on API
Gateway, SQS and KMS, all regional Multi-AZ services, so the producer-facing RTO for a consumer
failure is zero and the work simply ages. For the consumers, RTO is the time to fix and redeploy
(minutes for a Lambda code change, one `update-service` for Fargate) plus the drain time of the
accumulated backlog, which the dashboard shows as the gap between "sent" and "deleted". RPO for
acknowledged work is zero as long as the message is redriven within the queue's 4-day retention or the
DLQ's 14 days; an unacknowledged request (the client received a 429 or 503) is the client's to retry.
The results table in prod has point-in-time recovery, giving a 35-day window with a 5-minute RPO for
the record of what was processed.

## Scaling and performance

**Leveling, not balancing.** A load balancer divides the load that exists *right now* among the
workers that exist right now; if 8,000 requests arrive in a minute you need enough workers for 8,000
requests a minute, or you fail some. A queue moves work through time instead: the same 8,000 requests
are accepted in that minute and processed over the next ten at 13 per second. The design questions
change from "how many servers for the peak?" to "how long may a job wait?" and "how much may the
downstream take?". Those two numbers set everything below.

**Visibility timeout and receive count.** A received message is hidden for `VisibilityTimeout`
seconds; if it is not deleted by then it reappears and counts as another receive. The Lambda poller
may hold a batch for the function timeout plus the batching window and retry internally, so AWS
recommends at least 6x the function timeout: 60 s here, so 360 s (`QueueVisibilityTimeoutSeconds`).
Too short and a slow-but-healthy invocation hands the same message to a second one (a duplicate the
idempotency check must catch); too long and a crashed consumer delays the retry by that much. The
Fargate consumer handles this per message: for jobs over 20 s it calls `ChangeMessageVisibility` as a
heartbeat, and on failure it *shortens* the timeout to `min(15 × 2^receiveCount, 360)` so the retry
comes back in 30, 60 or 120 s. `MaxReceiveCount` 3 means a poison message costs at most three
attempts before it is parked; raise it for flaky downstreams, never below 2 for anything you retry.

**Consumer model 1: Lambda with `MaximumConcurrency`.** The event source mapping starts with five
concurrent pollers and adds up to 300 more per minute while messages keep arriving, but never runs
more than `MaximumConcurrency` invocations (5 in dev, 50 in prod). Unlike reserved concurrency it
never throttles the poller; it just stops taking batches, so the queue absorbs the excess. With
batch size 10 and jobs of 200 ms, one invocation drains about 10 jobs in 2 s, so 50 invocations
sustain roughly 250 jobs/s while opening at most 50 connections to whatever is downstream. Sizing
rule: `MaximumConcurrency = downstream capacity / connections per invocation`.

**Consumer model 2: Fargate on backlog per task.** Raw queue depth says nothing about whether the
fleet is big enough, and CPU says nothing about an I/O-bound poller. The scaling policy therefore
tracks `ApproximateNumberOfMessagesVisible / RunningTaskCount` against `BacklogPerTaskTarget`.
Derive the target from your latency goal:

```
acceptable queue delay      = 300 s      (a job must start within five minutes)
one task processes          = 2 msg/s    (measured: 0.25 vCPU, 500 ms per job)
BacklogPerTaskTarget        = 300 s × 2 msg/s = 600 messages per task
```

With that target and 6,000 messages visible the policy asks for 10 tasks; when the queue drains to
600 it sits at one. Target tracking adds tasks proportionally to the gap, not one at a time, and the
asymmetric cooldowns (60 s out, 300 s in) make it quick to grow and reluctant to shrink. The template
default is 100 (a 5 jobs/s task with a 20 s delay goal), and `FargateMaxTasks` (4 dev / 20 prod) is
the cost and downstream safety net, not the working size. The `IF(tasks > 0, ...)` guard avoids a
division by zero while the first task starts, which is also why `MinCapacity` is never 0: someone
has to notice the first message.

**Standard vs FIFO.** The standard queue has effectively unlimited throughput, best-effort ordering
and at-least-once delivery. The FIFO variant guarantees order within a `MessageGroupId` and rejects a
`MessageDeduplicationId` seen in the last 5 minutes, at a price: 300 messages/s per API action per
queue (3,000 with batching), lifted to 300 per *message group* by high-throughput mode
(`DeduplicationScope: messageGroup`, `FifoThroughputLimit: perMessageGroupId`, both set here). The
Lambda source takes one batch per group at a time, so parallelism equals the number of active groups:
a single hot `groupId` runs at the speed of one consumer, and one poison message in a group blocks
that group until it is parked. Use FIFO when order per key is a business rule (events per device,
commands per account), not as a general upgrade.

**At-least-once and idempotency.** Every SQS delivery can repeat: a visibility timeout expires
during a slow job, a batch is retried, a redrive replays. The pattern makes the *effect* idempotent
rather than the delivery: `PutItem` with `attribute_not_exists(jobId)` means the first writer wins and
the second attempt learns it lost, deletes its message and increments `DuplicatesSkipped`. Anything
with a side effect that cannot be made conditional (send an e-mail, charge a card) needs the same
trick around the side effect, keyed on the message id or a client-supplied request id.

**Why SQS here and not Kinesis or EventBridge.** Kinesis keeps an ordered, replayable log for many
readers but you provision shards (1 MB/s in each) and a slow consumer falls behind its 24-hour
window; there is one consumer type here and nobody needs to re-read history. EventBridge routes and
fans out but does not buffer for a slow consumer: it retries a failing target for up to 24 hours and
then drops or dead-letters it, and it cannot rate-limit delivery. SQS is the only one of the three
whose job is "hold work until someone asks for it, as long as four days, and tell me how old the
oldest item is". The [messaging decision guide](../../docs/decision-guides/messaging-integration.md)
has the full comparison.

## Security controls

| Control | Where | Detail |
|---|---|---|
| Least-privilege integration role | `10-queue-ingest` `ApiIntegrationRole` | `sqs:SendMessage` on the pattern's queue(s) only; `kms:GenerateDataKey` / `kms:Decrypt` only with `kms:ViaService: sqs.<region>.amazonaws.com`; trust policy pins `aws:SourceAccount` |
| Least-privilege consumer roles | `20-consumers` `LambdaConsumerRole`, `TaskRole`, `TaskExecutionRole` | Receive / delete / change visibility / get attributes on the jobs queue, `dynamodb:PutItem` on the results table, KMS via SQS and DynamoDB only; the execution role can read exactly one SSM parameter |
| Encryption at rest, one CMK | `10-queue-ingest` `KmsKey` | Queues (hourly data-key reuse), DLQs, results table (SSE-KMS), alarm topic, API access log group and both consumer log groups; rotation on; `Retain` on delete; 7-day (dev) / 30-day (prod) pending window |
| TLS only on the queues | `QueuePolicy` | `Deny sqs:*` when `aws:SecureTransport` is false, on every queue of the pattern |
| No inbound network path | `ConsumerSecurityGroup`, `AssignPublicIp: DISABLED`, private subnets | Tasks accept nothing; egress is TCP 443 only. The API, the queue and Lambda live outside the VPC |
| Input validation before enqueue | `RequestValidator`, `JobModel`, `OrderedJobModel` | `additionalProperties: false`, string lengths, `durationMs` bounds; rejected with 400 and the validation error string, never reaching SQS |
| Rate limiting and quotas | `ApiStage` method settings, `UsagePlan`, gateway responses | Stage-wide and per-key throttling, monthly quota, 429 with `Retry-After` |
| No payloads in logs | `ApiStage` `DataTraceEnabled: false`; consumers log `messageId` and error only | Job bodies are never written to execution logs |
| Audit trail | `ApiAccessLogGroup` (JSON), `FlowLogGroup` | Caller IP and API key id per request; VPC flow logs at 60 s aggregation; 30 / 365-day retention |
| Redrive containment | `RedriveAllowPolicy: byQueue` | Only the jobs queue may use `jobs-dlq` as a dead-letter target |
| Data lifecycle | `ResultsTable` TTL, `DeletionProtectionEnabled` and PITR in prod | Results expire after 30 days; the prod table cannot be deleted by accident |
| Known gap | `JobsPost` `AuthorizationType: NONE` | API keys identify a client for metering; add IAM, Cognito or a Lambda authorizer, and CloudFront + WAF for a public endpoint |

## Cost model

Indicative, `us-east-1`, on-demand, rounded. Dev is one poller idling most of the day with the demo
traffic from the Validation section; prod "idle" is the always-on floor, the 50M-jobs column assumes
50 million 1 KB jobs a month (the prod usage plan quota) drained mostly by Lambda in batches of 10.

| Item | Dev / month | Prod idle / month | Prod, 50M jobs / month | Lever |
|---|---|---|---|---|
| NAT gateway(s) | ≈ USD 35 (1) | ≈ USD 100 (3) | ≈ USD 105 | Bake an image so tasks stop pulling through NAT; SQS interface endpoint once traffic justifies it |
| Fargate tasks (0.25 vCPU / 0.5 GB, arm64) | ≈ USD 7 (1 task) | ≈ USD 15 (2 tasks) | ≈ USD 30 (bursts to 20) | Lower `MinCapacity`, raise `BacklogPerTaskTarget`, Fargate Spot for tolerant jobs |
| API Gateway REST requests | < USD 1 | ≈ 0 | ≈ USD 175 (USD 3.50 / M) | HTTP API + Lambda is 1/3 the request price but adds compute; batch several jobs per call |
| SQS requests | ≈ 0 (free tier) | ≈ 0 | ≈ USD 25 (≈ 60M requests at USD 0.40 / M) | Batching is already on; long polling already removes empty receives |
| Lambda (arm64, 256 MB) | < USD 1 | ≈ 0 | ≈ USD 35 (5M invocations × 2 s) | Bigger batches, smaller memory if CPU-light |
| DynamoDB on-demand writes | < USD 1 | ≈ 0 | ≈ USD 65 (50M writes) | Provisioned capacity with auto scaling above ~ 20M writes / month; shorter TTL |
| KMS (1 key + requests) | ≈ USD 2 | ≈ USD 2 | ≈ USD 5 | Hourly data-key reuse is already set |
| CloudWatch (alarms, dashboard, Container Insights, EMF metrics, logs) + X-Ray | ≈ USD 12 | ≈ USD 15 | ≈ USD 45 | Sampling rule for X-Ray, 30-day access-log retention, drop Container Insights if you scale on CPU |
| VPC flow logs | ≈ USD 1 | ≈ USD 2 | ≈ USD 3 | Deliver to S3 instead of CloudWatch Logs |
| **Total** | **≈ USD 60** | **≈ USD 140** | **≈ USD 490** | |

Two things dominate: the NAT gateways, which exist only so Fargate tasks can install `boto3` at
start-up and reach SQS, and API Gateway's per-request price at volume. Both disappear for internal
producers that can call SQS with the SDK directly (IAM authentication, no API layer) and a fleet with
a baked image behind an SQS interface endpoint. The queue itself is nearly free: a million messages
cost forty cents.

## Observability

Everything below is created by `30-observability.yaml`; alarm names are prefixed `<project>-<env>-`.

| Metric | Healthy looks like | Alarm |
|---|---|---|
| `AWS/SQS ApproximateAgeOfOldestMessage` (jobs) | Near 0 between bursts; below the SLA during one | `jobs-backlog-age`: max > `BacklogAgeThresholdSeconds` (300 dev / 600 prod) for 3 of 5 minutes. **Pages** |
| `AWS/SQS ApproximateNumberOfMessagesVisible` (jobs) | Spikes during a burst, then returns to 0 | `jobs-queue-depth-high`: average > `QueueDepthThreshold` (1,000 / 10,000) for 10 consecutive minutes. Warning only |
| `AWS/SQS ApproximateNumberOfMessagesVisible` (DLQ) | Exactly 0 | `jobs-dlq-not-empty`: max > 0 over 5 minutes. **Pages** |
| Same two metrics on the FIFO pair (optional) | As above | `ordered-jobs-backlog-age`, `ordered-jobs-dlq-not-empty`. **Page** |
| `AWS/ApiGateway 5XXError` | 0 | `api-5xx`: sum ≥ `Api5xxThreshold` (1 dev / 3 prod) in 5 minutes. **Pages** |
| `AWS/ApiGateway 4XXError` | A handful of 400s; 429s only during a burst | `api-4xx-spike`: sum > `Api4xxSpikeThreshold` (100 / 1,000) in 5 minutes. Warning |
| `AWS/ApiGateway Latency` p99 vs `IntegrationLatency` | Tens of ms, flat | `api-latency-p99`: > `ApiLatencyP99ThresholdMs` (1,000 / 800) for 3 of 5 minutes. Warning |
| `AWS/Lambda Errors` | 0 (partial batch failures are not errors) | `lambda-consumer-errors`: sum ≥ `ConsumerErrorThreshold` (1 / 3) in 5 minutes. **Pages** |
| `AWS/Lambda Throttles` | 0 | `lambda-consumer-throttles`: > 0 in 5 minutes. **Pages** |
| `AWS/Lambda Duration` p99 | Well under 48,000 ms | `lambda-consumer-near-timeout`: > 48 s (80 % of the timeout) for 2 × 5 minutes. Warning |
| `ECS/ContainerInsights DesiredTaskCount - RunningTaskCount` | 0 within a minute or two of a scale-out | `fargate-tasks-not-running`: > 0 for 10 consecutive minutes. **Pages** |
| `AWS/ECS CPUUtilization` | Low; pollers are I/O-bound | `fargate-cpu-high`: > 85 % for 2 × 5 minutes. Warning |
| `ECS/ContainerInsights RunningTaskCount` vs `FargateMaxTasks` | Below the ceiling | `fargate-at-max-capacity`: ≥ `FargateMaxTasks` for 3 × 5 minutes. Warning |
| `<project>/<env> JobsProcessed / DuplicatesSkipped / JobsFailed` by `Consumer` (EMF) | Processed tracks deleted; duplicates rare; failed 0 | No alarm; explains the others on the dashboard |

The composite alarm **`<project>-<env>-QUEUE-PIPELINE-UNHEALTHY`** is `ALARM(api-5xx) OR
ALARM(jobs-backlog-age) OR ALARM(jobs-dlq-not-empty) OR ALARM(lambda-consumer-errors) OR
ALARM(lambda-consumer-throttles) OR ALARM(fargate-tasks-not-running)` (plus the two FIFO alarms when
enabled). It is the only alarm meant for a pager; the warnings explain, they do not page. All alarms
and the composite publish to the encrypted SNS topic from layer 10.

Logs: `/<project>/<env>/load-leveling/api-access` (one JSON line per request with `apiKeyId`,
`status`, `integrationStatus`, `latency`, `integrationLatency`, `xrayTraceId`),
`/<project>/<env>/load-leveling/lambda-consumer` and `/fargate-consumer` (JSON `job_failed` events
and EMF lines), `/<project>/<env>/vpc/flow-logs`. Traces: X-Ray is active on the stage and the
function, so the API Gateway segment shows how long SQS took. The dashboard
`<project>-<env>-queue-load-leveling` puts the ingest API, the queue (sent vs received vs deleted,
visible vs in flight, age, DLQ), both consumer fleets, the backlog-per-task expression against its
target and the latest rejected requests from the access log on one page.

## Deployment

Prerequisites: AWS CLI v2 with credentials for the target account, `python3` (used by the deploy
script to merge parameters), permissions to create IAM roles, KMS keys, VPC resources, API Gateway,
SQS, Lambda, ECS and CloudWatch resources. The Fargate tasks pull `public.ecr.aws/docker/library/python:3.12-slim`
and install `boto3` from PyPI at start, so the account needs outbound internet through the NAT gateway
(created by layer 00). Nothing needs a domain name or a certificate.

| Order | Stack (`<project>-<env>-queue-based-load-leveling-<layer>`) | Creates | Depends on exports of |
|---|---|---|---|
| 1 | `00-network` | VPC 10.7.0.0/16, 2-3 AZs, public + private app subnets, 1 or 3 NAT gateways, S3 and DynamoDB gateway endpoints, flow logs | none |
| 2 | `10-queue-ingest` | KMS key + alias, SNS alarm topic, jobs queue + DLQ, optional FIFO pair, results table, REST API with SQS integration, stage, usage plan, API key | none (independent of the VPC) |
| 3 | `20-consumers` | Log groups, Lambda consumer + event source mapping(s), ECS cluster, security group, SSM code parameter, task definition, service, scalable target, backlog-per-task policy | `00-network`, `10-queue-ingest` |
| 4 | `30-observability` | 12-14 alarms, composite alarm, dashboard | `10-queue-ingest`, `20-consumers` |

```bash
# from the repository root; PROJECT_NAME defaults to app-patterns
scripts/deploy-pattern.sh patterns/07-queue-based-load-leveling dev

# prod: 3 AZs, per-AZ NAT, retained table with PITR, 500 req/s, MaximumConcurrency 50, 20 tasks
scripts/deploy-pattern.sh patterns/07-queue-based-load-leveling prod AlarmEmail=oncall@example.com

# a single layer, or an override on the command line (wins over the parameter files)
ONLY=20-consumers scripts/deploy-pattern.sh patterns/07-queue-based-load-leveling dev LambdaConsumerEnabled=false

# FIFO variant: the flag must be set on layers 10, 20 and 30
scripts/deploy-pattern.sh patterns/07-queue-based-load-leveling dev EnableFifoVariant=true
```

Parameter files under `parameters/<env>/` are merged per layer: dev lowers the alarm thresholds
(`ConsumerErrorThreshold` and `Api5xxThreshold` to 1) and the monthly quota to 100,000; prod raises
the throttle to 500 req/s (burst 1,000), the quota to 50M, `LambdaMaxConcurrency` to 50,
`FargateMaxTasks` to 20, the SLA to 600 s, the depth threshold to 10,000 and sets `AlarmEmail` (replace
the placeholder). Every template also deploys with its defaults plus `ProjectName` and `Environment`.

Notes:

* Two patterns deployed with the same `PROJECT_NAME` in the same account and Region collide on export
  names (`<project>-<env>-KmsKeyArn`, `-AlarmTopicArn`, `-VpcId`, ...). Use a different `PROJECT_NAME`
  per pattern, for example `PROJECT_NAME=qbll scripts/deploy-pattern.sh ...`.
* `ApiGatewayAccount` (the account-level CloudWatch role for API Gateway) is a singleton per account
  and Region. If another stack already manages it, remove that resource and the stage's `DependsOn`.
* After editing an API method, rename `ApiDeployment` (for example `ApiDeploymentV2`) or run
  `aws apigateway create-deployment`; CloudFormation only snapshots the API when the logical id changes.
* `QueueVisibilityTimeoutSeconds` and the Lambda `Timeout` move together (6x). The task definition's
  `VISIBILITY_TIMEOUT` environment variable is 360 too.

## Validation

Functional (dev, `PROJECT_NAME=app-patterns`). Resolve the endpoint, the key and the queue URLs from
the exports:

```bash
export P=app-patterns E=dev
exp() { aws cloudformation list-exports --query "Exports[?Name=='$P-$E-$1'].Value" --output text; }
API=$(exp JobsApiEndpoint); QUEUE_URL=$(exp JobsQueueUrl); DLQ_URL=$(exp JobsDlqUrl); DLQ_ARN=$(exp JobsDlqArn)
API_KEY=$(aws apigateway get-api-key --api-key "$(exp ProducerApiKeyId)" --include-value --query value --output text)

# 1. One job: expect 202 and a jobId (the SQS message id) in about 30 ms
curl -s -w '\n%{http_code} %{time_total}s\n' -X POST "$API" -H "x-api-key: $API_KEY" \
  -H 'content-type: application/json' -d '{"jobType":"resize","payload":{"image":"img-1.jpg"},"durationMs":500}'

# 2. Validation and metering: a bad body is a 400 before anything is queued, a missing key a 403
curl -s -o /dev/null -w '%{http_code}\n' -X POST "$API" -H "x-api-key: $API_KEY" -H 'content-type: application/json' -d '{"foo":1}'
curl -s -o /dev/null -w '%{http_code}\n' -X POST "$API" -H 'content-type: application/json' -d '{"jobType":"x"}'
```

Burst and drain (the point of the pattern):

```bash
# 3. 1,000 jobs of 2 s each, 50 in parallel: all 202 as long as you stay under 100 req/s
seq 1 1000 | xargs -P 50 -I{} curl -s -o /dev/null -w '%{http_code}\n' -X POST "$API" \
  -H "x-api-key: $API_KEY" -H 'content-type: application/json' \
  -d '{"jobType":"resize","payload":{"n":{}},"durationMs":2000}' | sort | uniq -c

# 4. Watch the backlog drain (the queue attribute is ApproximateNumberOfMessages; the CloudWatch
#    metric is ApproximateNumberOfMessagesVisible, one-minute resolution)
watch -n 5 "aws sqs get-queue-attributes --queue-url $QUEUE_URL \
  --attribute-names ApproximateNumberOfMessages ApproximateNumberOfMessagesNotVisible --output table"
aws cloudwatch get-metric-statistics --namespace AWS/SQS --metric-name ApproximateNumberOfMessagesVisible \
  --dimensions Name=QueueName,Value="$(exp JobsQueueName)" --statistics Maximum --period 60 \
  --start-time "$(date -u -v-15M +%FT%TZ)" --end-time "$(date -u +%FT%TZ)" --query 'sort_by(Datapoints,&Timestamp)[].[Timestamp,Maximum]' --output text

# 5. Watch the Fargate fleet react (disable the Lambda side first to see it clearly)
aws lambda update-event-source-mapping --uuid "$(exp JobsEventSourceMappingId)" --no-enabled
watch -n 15 "aws ecs describe-services --cluster $(exp ConsumerClusterName) --services $(exp ConsumerServiceName) \
  --query 'services[0].{desired:desiredCount,running:runningCount,pending:pendingCount}'"
aws lambda update-event-source-mapping --uuid "$(exp JobsEventSourceMappingId)" --enabled

# 6. Back-pressure: push past 100 req/s and expect a mix of 202 and 429 (Retry-After: 2)
seq 1 3000 | xargs -P 200 -I{} curl -s -o /dev/null -w '%{http_code}\n' -X POST "$API" \
  -H "x-api-key: $API_KEY" -H 'content-type: application/json' -d '{"jobType":"ping","durationMs":0}' | sort | uniq -c

# 7. Results: one item per job, first writer wins
aws dynamodb scan --table-name "$(exp ResultsTableName)" --select COUNT --query Count
```

On the dashboard the first row shows a spiky "sent" line next to a flat "received / deleted" line;
the depth widget below holds the difference and shrinks at the consumers' pace. Concurrent Lambda
executions never exceed 5 (`LambdaMaxConcurrency`).

Failure injection: a poison message.

```bash
# 8. jobType "poison" makes both consumers raise. It is retried 3 times (Fargate back-off 30 / 60 /
#    120 s, or 3 x 360 s if the Lambda poller holds it), then SQS parks it in the DLQ on the next receive.
curl -s -X POST "$API" -H "x-api-key: $API_KEY" -H 'content-type: application/json' \
  -d '{"jobType":"poison","payload":{"reason":"demo"}}'
aws logs tail "$(exp LambdaConsumerLogGroupName)" --follow --filter-pattern job_failed      # receiveCount 1, 2, 3

# 9. Within 4-20 minutes: the DLQ has one message and jobs-dlq-not-empty then the composite alarm are in ALARM
aws sqs get-queue-attributes --queue-url "$DLQ_URL" --attribute-names ApproximateNumberOfMessages
aws sqs receive-message --queue-url "$DLQ_URL" --attribute-names ApproximateReceiveCount \
  --message-attribute-names All --visibility-timeout 0 --wait-time-seconds 5
aws cloudwatch describe-alarms --alarm-types CompositeAlarm --alarm-names "$P-$E-QUEUE-PIPELINE-UNHEALTHY" --query 'CompositeAlarms[0].StateValue'

# 10. Redrive: move everything in the DLQ back to the source queue at 10 msg/s. A true poison message
#     will only fail three more times, so delete it (receive-message then delete-message) before redriving
aws sqs start-message-move-task --source-arn "$DLQ_ARN" --max-number-of-messages-per-second 10
aws sqs list-message-move-tasks --source-arn "$DLQ_ARN" --query 'Results[0].{status:Status,moved:ApproximateNumberOfMessagesMoved}'
```

The `jobs-dlq-not-empty` alarm returns to OK on the next 5-minute period after the DLQ is empty, and
the composite follows it. Sending the same burst to `POST /jobs/ordered` with a handful of `groupId`
values (FIFO variant) shows the Lambda concurrency capped by the number of active groups, and a poison
message in one group stalling only that group's later messages.

## Cleanup

```bash
scripts/destroy-pattern.sh patterns/07-queue-based-load-leveling dev
```

The script deletes the stacks in reverse order. Messages still in the jobs queue or the DLQ are lost
with the queues; drain or redrive first if they matter. In prod the results table (`Retain`, deletion
protection) and, in every environment, the KMS key (`Retain`, 7- or 30-day pending window) survive:
disable deletion protection and delete the table by hand, then
`aws kms schedule-key-deletion --key-id alias/<project>-<env> --pending-window-in-days 7`. The
`ApiGatewayAccount` setting is account-wide and is left as it was.

## Variations and related patterns

* **FIFO everywhere**: set `EnableFifoVariant=true` on all three layers and point producers at
  `/jobs/ordered`; keep `groupId` cardinality high (customer or device id, never a constant) or the
  queue degrades to a single-consumer pipeline.
* **Kinesis Data Streams instead of SQS** when several teams need the same jobs, order per key at
  high volume, or replay: see [real-time streaming](../08-real-time-streaming/). You give up per-message
  visibility control, the DLQ and the four-day "hold until asked" semantics.
* **EventBridge Pipes as the consumer**: an SQS source with filtering, optional enrichment and a
  target (Step Functions, ECS `RunTask`, an API destination) removes the polling code entirely and
  keeps batch size and concurrency as pipe settings. [Event-driven architecture](../06-event-driven-architecture/)
  shows a pipe in use.
* **Step Functions per job**: when one job is a multi-step workflow with human approval or
  compensation, have the consumer start an execution and keep the queue only for leveling; the
  state machine owns retries and state, see [saga orchestration and CQRS](../11-saga-orchestration-cqrs/).
* **Scheduled bulk work**: if jobs arrive as files or at fixed times, [batch processing](../09-batch-processing/)
  with AWS Batch or a Step Functions Distributed Map replaces the queue with a job scheduler.
* **Delay queues and message timers** (`DelaySeconds` up to 15 minutes) turn the same queue into a
  retry scheduler for outbound calls; **temporary queues** give request/response over SQS.
* **Large payloads**: store the object in S3 and send a pointer (the SQS Extended Client Library does
  this transparently up to 2 GB).

## Real-world examples

* **Media and e-commerce**: image and video transcoding after upload; product feed imports from
  sellers arriving in bursts; order confirmation e-mails queued so checkout never waits for the
  mail provider.
* **Financial services**: end-of-day statement generation, KYC document checks against a licensed
  provider with a fixed rate limit, payment webhook ingestion where every callback must be
  acknowledged in milliseconds and processed exactly once.
* **IoT and telematics**: fleets of devices reconnecting after a network outage and flushing hours of
  readings at once; firmware roll-out commands ordered per device with a FIFO group.
* **Healthcare**: HL7 / FHIR message ingestion from hospital systems, where the integration engine must
  never lose a message and the downstream EHR has a hard connection limit.
* **SaaS platforms**: per-tenant report exports and webhook deliveries to customers' endpoints, with
  the concurrency ceiling protecting shared databases from one tenant's burst.
* **Public sector**: application form submissions on deadline day (tax filing, university admissions),
  accepted instantly and processed over the following hours.

## References

* [Amazon SQS Developer Guide: visibility timeout](https://docs.aws.amazon.com/AWSSimpleQueueService/latest/SQSDeveloperGuide/sqs-visibility-timeout.html)
* [Amazon SQS Developer Guide: dead-letter queues and redrive](https://docs.aws.amazon.com/AWSSimpleQueueService/latest/SQSDeveloperGuide/sqs-dead-letter-queues.html)
* [Amazon SQS Developer Guide: FIFO queues, message groups and deduplication](https://docs.aws.amazon.com/AWSSimpleQueueService/latest/SQSDeveloperGuide/sqs-fifo-queues.html)
* [Amazon SQS Developer Guide: high throughput for FIFO queues](https://docs.aws.amazon.com/AWSSimpleQueueService/latest/SQSDeveloperGuide/high-throughput-fifo.html)
* [Amazon SQS Developer Guide: quotas](https://docs.aws.amazon.com/AWSSimpleQueueService/latest/SQSDeveloperGuide/sqs-quotas.html)
* [AWS Lambda Developer Guide: using Lambda with Amazon SQS (MaximumConcurrency, batching, partial batch responses)](https://docs.aws.amazon.com/lambda/latest/dg/with-sqs.html)
* [API Gateway Developer Guide: AWS service integrations for REST APIs](https://docs.aws.amazon.com/apigateway/latest/developerguide/getting-started-aws-proxy.html)
* [API Gateway Developer Guide: usage plans and API keys](https://docs.aws.amazon.com/apigateway/latest/developerguide/api-gateway-api-usage-plans.html)
* [Amazon ECS Developer Guide: target tracking scaling policies](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/service-autoscaling-targettracking.html)
* [Amazon EC2 Auto Scaling User Guide: scaling based on Amazon SQS (backlog per instance)](https://docs.aws.amazon.com/autoscaling/ec2/userguide/as-using-sqs-queue.html)
* [CloudWatch User Guide: Embedded Metric Format specification](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/CloudWatch_Embedded_Metric_Format_Specification.html)
* [AWS Well-Architected Framework: Reliability pillar](https://docs.aws.amazon.com/wellarchitected/latest/reliability-pillar/welcome.html)
* [AWS Prescriptive Guidance: queue-based load leveling pattern](https://docs.aws.amazon.com/prescriptive-guidance/latest/cloud-design-patterns/queue-based-load-leveling.html)
