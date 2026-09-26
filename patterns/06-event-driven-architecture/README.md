# 06. Event-driven architecture

`Pillars: Reliability · Sustainability` · `Complexity: medium` · `Cost tier: $ (dev ≈ USD 12/month, prod ≈ USD 40/month at the demo volume, ≈ USD 600/month at 100M events)`

Services that never call each other: producers publish facts ("an order was placed", "a payment
failed") to an Amazon EventBridge bus and forget about them; rules route by content to an SNS topic
that fans out to one SQS queue per consumer; small Lambda functions drain the queues, tolerate
duplicates and park what they cannot process. Adding a consumer is a subscription, not a code change
in the producer.

## TL;DR

* One **custom EventBridge bus** per domain (`<project>-<env>-domain-events`) with a resource policy
  (this account, or every account of an AWS Organization), an **archive** of every application event
  for replay, and a **schema registry** with a discoverer plus a hand-written `OrderPlaced` v1 contract.
* A demo **producer** (Python 3.12 on arm64) invoked every minute by EventBridge Scheduler publishes
  `OrderPlaced`, `PaymentFailed` and `OrderCancelled` events with a bus-wide envelope
  (`metadata` + `data`), retrying only the entries of a `PutEvents` batch that failed.
* A **rule with content filtering** (sources, detail-types, `eventVersion`, `orderId` prefix,
  `anything-but` synthetic customers) delivers to an **SNS fan-out topic**; three **subscription
  filter policies** on the message body pick what each queue wants, down to `total >= 500`.
* Three **SQS queues** (fulfillment, notifications, fraud review), each with its own DLQ, redrive
  policy, KMS key and a visibility timeout of 6x the consumer timeout. Consumers are **idempotent**
  (conditional `PutItem` on the `eventId` in a DynamoDB table with TTL) and report **partial batch
  failures** so one bad record never blocks nine good ones.
* An **EventBridge Pipe** enriches high-value orders through a risk-scoring Lambda and publishes
  `OrderRiskScored` back on the bus with no polling code; an optional **API destination** pushes
  high-risk orders to an external HTTPS webhook with an API key from Secrets Manager and a rate limit.
* Every rule target has a **retry policy and a dead-letter queue**; an audit rule taps every event
  into CloudWatch Logs; layer 20 ships 18 alarms, one composite alarm to page on and a dashboard.
* Three layers (`00-bus`, `10-consumers`, `20-observability`). `Environment=prod` switches to
  365-day log retention, an indefinite archive, error-only pipe logs and a 30-day KMS deletion window.

## Problem and context

A retailer's order service used to call inventory, notifications, fraud and analytics over HTTP
after every checkout. Each new downstream meant a code change, a deployment and a new way for
checkout to fail: when the e-mail provider was slow, checkout was slow; when fraud scoring was down,
orders were rejected. Traffic peaks hit every service at once because nothing buffered anything.
Nobody could answer "which systems know about order 1234?" without reading the order service.

Event-driven architecture inverts the dependency. The order service publishes one fact, `OrderPlaced`,
to a bus and is done in a few milliseconds. Interested services subscribe, each with its own queue
so it can be slow, be down, or be deployed without anyone else noticing; new consumers attach without
touching the producer. The price is a different set of problems: at-least-once delivery means
duplicates, no ordering by default, an undeliverable event has to go somewhere, and one business
transaction is spread over several services. This pattern shows the AWS building blocks that solve
each of those problems, with real numbers for timeouts, retries and retention.

## When to use it / when not to use it

Use it when:

* Several services react to the same business fact and none of them should be able to slow down
  or break the producer (checkout, sign-up, sensor reading, file uploaded).
* Consumers have different speeds, availability and scaling needs; each deserves its own buffer.
* You expect to add consumers over time, including other teams' accounts or SaaS partners.
* Eventual consistency of seconds is acceptable for the reacting systems.
* You need an audit trail and the ability to replay history into a new or repaired consumer.

Do not use it when:

* The caller needs the answer now (price a basket, authorise a card): use synchronous request/response
  behind [API Gateway](../02-serverless-web-app/) or a service mesh, and publish an event *after*.
* A multi-step transaction needs explicit state, compensation and a place to look up "where is order
  1234": that is orchestration, see [saga orchestration and CQRS](../11-saga-orchestration-cqrs/).
* Strict global ordering or exactly-once at very high throughput matters more than fan-out and
  content routing: [real-time streaming](../08-real-time-streaming/) with Kinesis keeps order per
  key and lets many consumers read the same log.
* There is a single producer and a single slow consumer: that is plain
  [queue-based load leveling](../07-queue-based-load-leveling/); a bus adds nothing.

## Architecture

```mermaid
flowchart LR
    SCH[EventBridge Scheduler<br/>rate 1 minute, retry 2, DLQ] --> PROD[Producer Lambda<br/>Python 3.12 arm64<br/>PutEvents, partial-failure retry]
    PROD -->|OrderPlaced / PaymentFailed / OrderCancelled<br/>source com.example.*| BUS

    subgraph EB["Amazon EventBridge (layer 00)"]
        BUS[Custom bus<br/>domain-events<br/>resource policy]
        ARC[(Archive<br/>replay)]
        REG[Schema registry<br/>discoverer + OrderPlaced v1]
        BUS --> ARC
        BUS -.-> REG
    end

    subgraph RULES["Rules (layer 10)"]
        R1[domain-events-to-sns<br/>content filter, retry 10 / 1 h]
        R2[audit-to-logs<br/>every com.example.* event]
        R3[high-risk-to-webhook<br/>riskScore >= 60, optional]
    end
    BUS --> R1
    BUS --> R2
    BUS --> R3
    R1 -.->|exhausted retries| RDLQ[(bus rule DLQ<br/>14 days)]
    R3 -.-> RDLQ
    R2 --> AUD[CloudWatch Logs<br/>/aws/events/...-bus-audit]

    R1 --> SNS[SNS topic order-events<br/>filter policies on body]
    SNS -->|OrderPlaced| Q1[(fulfillment<br/>VT 180 s, 3 receives)]
    SNS -->|OrderPlaced, PaymentFailed| Q2[(notifications<br/>VT 180 s, 5 receives)]
    SNS -->|OrderPlaced and total >= 500| Q3[(fraud-review<br/>VT 90 s, 3 receives)]
    Q1 -.-> D1[(DLQ 14 d)]
    Q2 -.-> D2[(DLQ 14 d)]
    Q3 -.-> D3[(DLQ 14 d)]

    Q1 --> F1[Fulfillment consumer<br/>batch 10, ReportBatchItemFailures]
    Q2 --> F2[Notifications consumer<br/>batch 5, MaximumConcurrency 10]
    Q3 --> PIPE[EventBridge Pipe<br/>SQS to risk scorer Lambda to bus]
    PIPE -->|OrderRiskScored| BUS
    F1 --> IDEM[(DynamoDB idempotency<br/>conditional PutItem, TTL)]
    F2 --> IDEM
    R3 --> API[API destination<br/>connection + API key secret<br/>10 req/s] --> WEB[External HTTPS webhook]
```

Every queue, the topic, the table, the secret and the log groups are encrypted with one KMS
customer-managed key; layer 20 adds alarms, a composite alarm and a dashboard on top of every hop.

## Components

| Service | Role in this pattern | Why this service | Alternatives |
|---|---|---|---|
| Amazon EventBridge (custom bus) | Receives every domain event; rules match on content and deliver to targets with retries and DLQs; resource policy controls publishers. | Content-based routing without code, 20+ AWS targets, SaaS and cross-account integration, archive and replay, schema discovery. Rule matching is free; you pay per published event. | SNS alone (no content routing on nested fields until recently, no archive), MSK/Kinesis (log semantics, consumer-side filtering). |
| EventBridge archive and replay | Immutable copy of every `com.example.*` event; replay a time window into a rule. | Rebuild a projection, feed a new consumer with history, reproduce an incident in staging. | Kinesis retention (max 365 days), your own S3 event store. |
| EventBridge Schemas | Registry with the published `OrderPlaced` contract; discoverer infers schemas from traffic and versions them. | Producers and consumers agree on a contract; code bindings can be generated; drift is visible. | AWS Glue Schema Registry (Kafka/Kinesis), a contracts repository. |
| EventBridge Scheduler | Invokes the demo producer every minute with a retry policy and a DLQ. | Time zones, one-off schedules, flexible windows, 1M schedules; retries and DLQ without a rule. | Scheduled EventBridge rules (300 per bus, no time zones), cron on a host. |
| Amazon SNS | Fan-out topic between the rule and the queues; filter policies on the message body select per subscriber. | A rule has at most 5 targets; a topic has millions of subscribers, filters for free, redrives failed deliveries to a DLQ, and can cross accounts. | One rule target per queue (fine up to 5 consumers), EventBridge to each queue directly. |
| Amazon SQS | One work queue plus one DLQ per consumer; the buffer that lets consumers be slow or down. | Retention up to 14 days, visibility timeout, redrive with `maxReceiveCount`, redrive-back API, cheap. | Kinesis (ordered, replayable, more to operate), direct Lambda targets (no buffer, 24 h of retries at most). |
| AWS Lambda | Consumers (fulfillment, notifications), Pipe enrichment (risk scorer), demo producer. Python 3.12 on arm64, inline. | Scales per queue, batches, partial batch failure reporting, `MaximumConcurrency` per event source. | ECS/EKS consumers polling SQS (long-running, needs backlog scaling, see [pattern 07](../07-queue-based-load-leveling/)). |
| EventBridge Pipes | Fraud-review queue to enrichment Lambda to the bus, with filtering, batching and execution logs. | Point-to-point integration without polling code or `PutEvents` boilerplate; enrichment step built in. | A Lambda consumer that reads SQS and calls `PutEvents` itself. |
| EventBridge API destination and connection | HTTPS webhook target with an API key held by EventBridge, invocation rate limit, retries, DLQ. | Call partners without a Lambda; credentials never touch code; back-pressure through the rate limit. | Lambda with `requests`, partner SDKs, Step Functions HTTP task. |
| Amazon DynamoDB | Idempotency table: `idempotencyKey = <consumer>#<eventId>`, conditional write, TTL. | Single-digit-millisecond conditional writes, TTL deletes old claims for free, on-demand billing. | Lambda Powertools idempotency utility (same table, more features), a unique constraint in the consumer's own database. |
| AWS Secrets Manager | The webhook API key (generated, encrypted with the pattern key). | The key is created and read by services, never typed or committed. | Parameter Store SecureString. |
| AWS KMS | One customer-managed key for SNS, every SQS queue, DynamoDB, Secrets Manager and log groups. | Messages sit at rest for minutes to days; audit trail and revocation per key. | AWS-managed keys (no key policy control; SNS-to-SQS with SSE-SQS is fine for low-sensitivity data). |
| Amazon CloudWatch | 18 alarms, a composite alarm, a dashboard, EMF custom metrics from consumers, audit log tap, pipe execution logs. | Native metrics for rules (`FailedInvocations`, `DeadLetterInvocations`), topics, queues (`ApproximateAgeOfOldestMessage`), functions and pipes. | Third-party observability platforms. |

## Request and data flow

1. Every minute EventBridge Scheduler invokes the producer with `{"count": 8}` (20 in prod). A
   failed invocation is retried twice within 60 s, then the invocation record goes to the schedule DLQ.
2. The producer builds events with the envelope convention: `Source` is the owning bounded context
   (`com.example.orders`, `com.example.payments`), `DetailType` the fact in past tense (`OrderPlaced`),
   `Detail` is `{"metadata": {eventId, eventVersion, correlationId, causationId, producer, occurredAt},
   "data": {...}}`. It calls `PutEvents` in batches of 10 and retries only the entries that returned
   an `ErrorCode`, because the API is not atomic.
3. The bus resource policy checks the caller (this account, or any principal in the configured
   organization) and the `events:source` condition (`com.example.*`), so a producer cannot publish
   under another domain's source. The archive stores the event; the discoverer updates the inferred
   schema in the `discovered-schemas` registry.
4. Rules run in parallel. `audit-to-logs` copies every `com.example.*` event to the audit log group.
   `domain-events-to-sns` matches orders and payments events of `eventVersion` `1` whose `orderId`
   starts with `ord-` and whose `customerId` does not start with `test-`, then publishes to the SNS
   topic. A failed delivery is retried with back-off up to 10 times within 1 hour, then lands in the
   bus rule DLQ with `ERROR_CODE`, `ERROR_MESSAGE`, `RULE_ARN` and `TARGET_ARN` attributes.
5. SNS evaluates each subscription's filter policy against the message *body* (raw delivery means the
   body is the EventBridge event itself): fulfillment gets `OrderPlaced`; notifications gets
   `OrderPlaced` and `PaymentFailed`; fraud review gets `OrderPlaced` with `detail.data.total >= 500`.
   Deliveries SNS cannot make (queue policy, KMS) go to that consumer's DLQ via the subscription
   redrive policy instead of vanishing.
6. The Lambda poller reads the fulfillment queue with long polling, up to 10 messages or 5 seconds of
   batching window. Each record is claimed as `fulfillment#<eventId>` with a conditional `PutItem`; a
   duplicate (SNS or SQS redelivery, Lambda retry, replay) fails the condition and is skipped and
   counted. If the business step throws, the claim is deleted so the retry is not mistaken for a
   duplicate, and the record's `messageId` is returned in `batchItemFailures`: the other records are
   deleted from the queue and only this one becomes visible again.
7. After `maxReceiveCount` failed receives (3 for fulfillment and fraud review, 5 for notifications,
   whose e-mail provider is the usual flaky part) SQS moves the message to the DLQ and the DLQ-depth
   alarm fires within 5 minutes. The queue keeps moving.
8. The notifications event source runs at most 10 concurrent invocations (`MaximumConcurrency`) to
   protect a rate-limited provider; excess messages wait in the queue and the backlog-age alarm says
   so once they wait longer than the SLO (300 s by default, 120 s in prod).
9. The Pipe polls the fraud-review queue in batches of 10, hands the batch as a JSON array to the risk
   scorer and publishes each returned element as an `OrderRiskScored` event (source `com.example.fraud`)
   on the same bus, carrying the original `correlationId` and the `OrderPlaced` `eventId` as `causationId`.
10. When `WebhookUrl` is set, `high-risk-to-webhook` matches `riskScore >= 60`, reshapes the event with
    an input transformer and POSTs it to the API destination at most 10 times per second with the
    `x-api-key` header from the connection; a dead endpoint is retried for an hour (8 attempts), then
    dead-lettered.
11. Consumers emit Embedded Metric Format lines (`EventsProcessed`, `DuplicatesSkipped`, `EventsFailed`
    per consumer); layer 20 charts them next to queue depth and age, and 18 alarms roll up into
    `EVENT-PIPELINE-UNHEALTHY`.

**Event design.** The envelope separates *who and when* from *what*: `metadata.eventId` is the
deduplication key, `correlationId` ties every event of one checkout together (query the audit log
group by it), `causationId` gives the causal chain, `eventVersion` is the major version of `data`.
Detail-types are nouns plus past-tense verbs (`OrderPlaced`, not `CreateOrder`); sources are
reverse-DNS bounded contexts. **Schema evolution:** add optional fields freely, never rename or
retype a field; a breaking change is a new `eventVersion` published side by side while consumers
migrate, and the fan-out rule pins the version it understands (`eventVersion: ['1']`) so a v2 event
never reaches a v1 consumer. The registry holds the promise; the discoverer shows what is really sent.

**Choreography vs orchestration.** This pattern is choreography: each consumer reacts and may emit
its own event (the Pipe turns `OrderPlaced` into `OrderRiskScored`); nobody owns the whole flow. That
is right for independent reactions (notify, fulfil, score, analyse). When steps depend on each other
and must be undone on failure (reserve stock, charge, ship), use
[saga orchestration](../11-saga-orchestration-cqrs/) and let the orchestrator publish domain events on
this bus when it finishes. Orchestrate inside a bounded context, choreograph between them.

## Well-Architected review

### Operational Excellence

* **OPS 4/OPS 8 (observability):** the dashboard reads left to right like an event; every hop has a
  metric that says whether it dropped, parked or delayed something; consumers publish business
  counters through EMF; the audit tap answers "did my event reach the bus?" in one `logs tail`.
* **OPS 5/OPS 6 (flow and deployment risk):** the schema registry makes the contract explicit and
  versioned; consumers deploy independently and a broken one fills only its own queue and DLQ;
  redrive after the fix, and replay the archive to verify a fix against yesterday's traffic.
* **OPS 10 (events):** DLQ messages carry the error code and the original event; alarm descriptions
  say which knob to look at first.

### Security

* **SEC 2/SEC 3 (identities and permissions):** one role per function scoped to its queue, the
  idempotency table and the key *via* SQS/DynamoDB only; the producer may publish only its own
  `events:source` values; the fan-out topic accepts `Publish` only from the fan-out rule's ARN; each
  queue accepts `SendMessage` only from the topic; the DLQs accept redrives only from their queue.
* **SEC 4 (detection):** the audit rule keeps a copy of every event with retention; Pipe execution
  logs carry payloads in dev only.
* **SEC 5/SEC 9 (network, transit):** no VPC is needed; every hop is an AWS API over TLS, queue
  policies deny non-TLS access and the API destination is HTTPS only. Add VPC endpoints when consumers
  run inside a VPC.
* **SEC 8 (data at rest):** SNS, all six queues, the idempotency table, the webhook secret and every
  log group use the pattern's rotating CMK, whose policy admits exactly the delivering services.
* **SEC 10 (incidents):** the archive is the forensic record; replay is the recovery tool.

### Reliability

* **REL 4/REL 5 (distributed-system interactions):** producers are decoupled from consumers by the
  bus and the queues; `PutEvents` partial failures are retried per entry; consumers are idempotent
  because every hop is at-least-once; retry policies with bounded age on every rule target;
  `MaximumConcurrency` and the API destination rate limit throttle fragile downstreams; a DLQ on
  every queue, subscription, rule, schedule and the bus itself.
* **REL 6 (monitoring):** 18 alarms and a composite; `ApproximateAgeOfOldestMessage` is the SLO
  signal, DLQ depth the correctness signal.
* **REL 7 (adapt to demand):** Lambda pollers scale with queue depth; SNS and EventBridge scale
  transparently; quotas to watch are `PutEvents` transactions per second and Lambda concurrency (REL 1).
* **REL 9 (backups):** the archive is a full copy of the event history; SQS retention of 4 days on
  work queues and 14 on DLQs is the time budget to fix a consumer.
* **REL 10 (fault isolation):** one queue per consumer means a poison message or an outage in
  fulfillment never touches notifications; the fraud path has its own DLQ and its own Pipe.
* **REL 13 (DR):** single-Region as shipped. For a Regional failure, producers publish to a bus in a
  second Region and rules forward across Regions; see the [DR patterns](../13-dr-pilot-light/).

### Performance Efficiency

* **PERF 1/PERF 2 (selection, compute):** EventBridge for routing (~0.5 s), SNS for cheap fan-out,
  SQS for buffering, Pipes for point-to-point with enrichment; arm64 Lambda at 256 MB with batch
  sizes tuned per consumer (10 with a 5 s window for throughput, 5 with no window for notifications).
* **PERF 3 (data):** filter early. Rule patterns and subscription filter policies mean consumers
  never receive (or pay for) events they do not want; DynamoDB on-demand with TTL for the claims.
* **PERF 5 (process):** the dashboard shows filtered-out counts, duplicates skipped and duration
  p50/p99 per consumer so tuning has data.

### Cost Optimization

* **COST 5/COST 6 (service and size):** rule matching, filter policies and SNS-to-SQS deliveries are
  free; the bill is per published event, per SQS request and per Lambda GB-second. The audit tap and
  the discoverer are the two optional costs and are easy to switch off in prod.
* **COST 7/COST 9 (pricing, supply and demand):** everything is pay per use; buffers mean consumers
  are sized for average, not peak; `MaximumConcurrency` caps spend per consumer.
* **COST 3 (monitoring):** all resources are tagged `Project`, `Environment`, `Pattern`.

### Sustainability

* **SUS 2/SUS 3 (demand, software patterns):** zero idle capacity; batching cuts invocations by an
  order of magnitude; asynchronous processing smooths peaks so nothing is sized for the worst minute.
* **SUS 4 (data management):** TTL on idempotency records, 7-day archive and 30-day logs in dev,
  audit tap kept short.
* **SUS 5 (hardware):** Graviton (arm64) for every function.

## Failure modes and resilience

| Failure | Blast radius | Detection | Mitigation (built in) |
|---|---|---|---|
| Producer cannot reach the bus (quota, policy, outage) | New events not published; nothing downstream affected | `producer-errors` alarm, schedule DLQ alarm | Per-entry `PutEvents` retry with back-off; Scheduler retries then dead-letters the invocation; the producer's own transaction (outbox in real life) keeps the fact until publish succeeds |
| Rule cannot deliver to SNS (topic policy, KMS) | All three consumers starve | `rule-fanout-failed-invocations`, `rule-fanout-dead-lettered`, `rule-dlq-not-empty` | Retry 10 times within 1 h, then park in the rule DLQ with error attributes; fix, then re-publish from the DLQ or replay from the archive |
| SNS cannot deliver to one queue | One consumer | `fanout-delivery-failed` | Subscription redrive to that consumer's DLQ; the other queues keep receiving |
| Consumer bug or downstream outage | One queue backs up | `<consumer>-backlog-age`, `<consumer>-errors`, EMF `EventsFailed` | Messages are retried after the visibility timeout; after 3-5 receives they park in the DLQ; 4-day retention gives the weekend to fix; redrive with `start-message-move-task` |
| Poison message (malformed, `cust-poison`) | One message, up to 5 wasted invocations | DLQ depth alarm | `ReportBatchItemFailures` isolates it from its batch; DLQ after `maxReceiveCount`; inspect and drop or fix |
| Duplicate deliveries (SNS/SQS at-least-once, Lambda retry, replay) | None | `DuplicatesSkipped` metric | Conditional `PutItem` on `<consumer>#<eventId>`; claim released on failure so retries still run |
| Consumer throttled (account concurrency, reserved concurrency 0) | Queue ages | `consumer-throttles`, backlog age | Messages stay in the queue and are retried; raise the limit; `MaximumConcurrency` never throttles, it waits |
| Pipe stopped or enrichment failing | Fraud scoring stops; orders still fulfilled | `pipe-execution-failed`, `risk-scorer-errors`, `fraud-review-backlog-age` | Pipe retries the batch; DLQ after 3 receives; `aws pipes start-pipe` |
| Webhook down for hours | Partner misses events; nothing else affected | `rule-dlq-not-empty` (webhook events carry the rule ARN) | Retry 8 times within 1 h, rate limit 10/s, DLQ; re-deliver from the DLQ when the partner is back |
| Consumer added after the fact needs history | None | - | Replay the archive window into the new rule; idempotency keys are per consumer so existing consumers skip the replay |
| Schema drift (producer adds a required field, changes a type) | Consumers throw on every event | Discovered schema gets a new version; consumer errors and DLQs | Version pinning in the rule (`eventVersion: ['1']`); publish v2 side by side |
| Regional outage | Everything | All alarms, no traffic | Not covered here; see DR patterns 12-15 |

Recovery objectives as shipped: **RPO ≈ 0** for delivered events (SQS stores messages redundantly
across AZs; the archive keeps a copy), **RTO ≈ visibility timeout** (90-180 s) for a transient
consumer failure and minutes for a redrive after a fix; work queues buffer 4 days, DLQs 14 days.

## Scaling and performance

* **Bus.** `PutEvents` has a Regional transactions-per-second quota (thousands, raisable) and a 256 KB
  event size limit; batch up to 10 entries per call. Rules are evaluated in parallel, so their number
  does not slow delivery; 300 rules per bus and 5 targets per rule is why fan-out goes through SNS.
* **Fan-out.** SNS scales to millions of deliveries per second with server-side filter policies. Body
  filtering is limited to 256 KB payloads and 150 filter values per policy; move large payloads to S3
  and publish a pointer (claim check).
* **Queues and batching.** Standard queues have nearly unlimited throughput. The Lambda poller starts
  with 5 concurrent pollers and adds up to 300 per minute; `MaximumConcurrency` (2 to 1,000) caps each
  event source without throttling. Visibility timeout = 6x function timeout (180 s for a 30 s function)
  so a slow invocation never hands the same message to a second one. `BatchSize` 10 with a 5 s window
  cuts the cost per event by an order of magnitude versus batch 1 and keeps latency under 6 s;
  notifications use batch 5 with no window because a customer is waiting.
* **Ordering.** EventBridge, standard SNS and standard SQS do not preserve order. If a consumer needs
  all events of one order in sequence, use the FIFO variant: an EventBridge rule targeting an SQS
  FIFO queue with `SqsParameters.MessageGroupId` set from the event (`$.detail.data.orderId`), or the
  producer publishing to an SNS FIFO topic subscribed by SQS FIFO queues. FIFO gives 300 messages per
  second per group (3,000 with batching, higher with high-throughput mode) and exactly-once
  *processing* inside a 5-minute deduplication window; idempotency is still needed beyond that
  window. See [pattern 07](../07-queue-based-load-leveling/) for the FIFO template.
* **Pipes.** One Pipe processes one source with a configurable batch; throughput follows the SQS
  poller model. Enrichment runs synchronously per batch (15 s timeout here), so keep it small.
* **Idempotency store.** DynamoDB on-demand absorbs any rate; the cost scales linearly with events,
  which is why the store becomes the biggest line item at 100M events (see Cost model). Move the
  claim into the consumer's own table (conditional write on the business key) when that happens.
* **Latency.** Producer to consumer is typically 1-3 s (EventBridge ~0.5 s, SNS ~0.1 s, SQS poll and
  batching window up to 5 s); for sub-100 ms reactions use Kinesis enhanced fan-out or direct invocation.

## Security controls

| Layer | Control |
|---|---|
| Bus | Resource policy limits `PutEvents` to this account (or one organization) and to `events:source` values under `com.example.`; producer role limited to its own sources; bus-level DLQ |
| Rules and targets | Target-specific roles only where a target needs one (API destination); DLQ on every target; input transformer sends the partner a minimal payload, not the whole event |
| Fan-out | Topic policy accepts `Publish` only from the fan-out rule ARN; raw delivery so consumers never parse an SNS envelope; filter policies mean consumers only see what they subscribed to |
| Queues | KMS encryption with the pattern key and a 1 h data-key reuse period; queue policies accept `SendMessage` only from the topic; DLQs accept redrives only from their source queue (`RedriveAllowPolicy: byQueue`); TLS enforced by policy |
| Consumers | One IAM role per function; queue, table and key permissions scoped by ARN, KMS only `ViaService` SQS and DynamoDB; X-Ray tracing; log groups encrypted with retention; JSON structured logs with no payloads in prod |
| Pipe | Execution role with read-source, invoke-enrichment and publish-target only; `aws:SourceAccount` on the trust policy; `IncludeExecutionData` only outside prod |
| Webhook | API key generated by Secrets Manager (40 chars), stored by EventBridge in a connection, sent as `x-api-key`; HTTPS enforced; invocation rate limit; rule role may invoke exactly one API destination |
| Scheduler | Execution role with `lambda:InvokeFunction` on one function and `sqs:SendMessage` on one DLQ; `aws:SourceAccount` on the trust policy |
| Audit | Every event copied to CloudWatch Logs with retention; the archive is immutable; CloudTrail (account level) records `PutEvents` callers |

Hardening not included, to keep the pattern deployable in a fresh account: a customer-managed key on
the bus itself (`KmsKeyIdentifier`, supported but incompatible with schema discovery and some
targets), VPC endpoints for EventBridge, SNS and SQS when consumers run in a VPC, and application-level
payload encryption for regulated data (the bus and SNS see the plaintext event).

## Cost model

Indicative monthly cost in `us-east-1`, on-demand pricing, excluding free tiers and data transfer.
Demo volume is 8 events/minute in dev (≈ 350k events/month) and 20 events/minute in prod (≈ 860k).
The last column scales prod to 100M events/month (≈ 40/s average) to show which lines grow.

| Component | dev (demo) | prod (demo) | prod at 100M events | Notes |
|---|---|---|---|---|
| EventBridge custom events | < 1 | ≈ 1 | ≈ 100 | 1.00 per million published; rule matching and AWS-service events are free |
| Archive and replay | < 1 | ≈ 1 | ≈ 15 + storage | Per GB archived and per GB replayed; storage accumulates with indefinite retention |
| Schema discoverer | 0 | 0 | ≈ 10 | Per million events ingested after the free tier; switch off in prod once contracts are stable |
| SNS | < 1 | < 1 | ≈ 50 | 0.50 per million publishes; deliveries to SQS are free; filtered-out messages are not billed |
| SQS (6 queues) | < 1 | ≈ 1 | ≈ 100 | 0.40 per million requests; long polling and batches of 10 keep receives low |
| Lambda (4 functions, arm64) | < 1 | ≈ 2 | ≈ 25 | Batching is the lever: 10 records per invocation |
| EventBridge Pipes | < 1 | < 1 | ≈ 2 | 0.40 per million requests (64 KB units); only high-value orders flow through |
| API destination | 0 | < 1 | ≈ 1 | 0.20 per million invocations |
| DynamoDB idempotency (on-demand) | < 1 | ≈ 2 | ≈ 220 | 1.25 per million writes; two consumers claim every event. Largest line at scale, see levers |
| Scheduler | 0 | 0 | 0 | 43k invocations/month, within the free tier |
| CloudWatch (18 alarms, composite, dashboard, logs) | ≈ 6 | ≈ 12 | ≈ 70 | Audit tap ingests every event (0.50 per GB); consumer logs; alarms 0.10 each |
| KMS | ≈ 1 | ≈ 1 | ≈ 5 | 1 per key + 0.03 per 10k requests; data-key reuse keeps SQS requests low |
| Secrets Manager | 0 | < 1 | < 1 | One secret when the webhook is enabled |
| **Total** | **≈ USD 12** | **≈ USD 40** | **≈ USD 600** | |

Cost levers, from cheapest to hardest:

1. Disable the audit rule and the schema discoverer in prod once the contracts are stable (`State:
   DISABLED`, or delete the discoverer); the archive remains the record.
2. Set `ArchiveRetentionDays` to what compliance needs (90-365) instead of forever.
3. Raise `BatchSize` and the batching window on throughput-oriented consumers; fewer invocations,
   fewer SQS receives.
4. Replace the shared idempotency table with a conditional write on the consumer's own business
   table (`attribute_not_exists(orderId)`), which you pay for anyway.
5. Provisioned capacity with auto scaling on the idempotency table at steady volume (roughly a third
   of on-demand at constant load).
6. Consolidate low-volume consumers behind one queue with a dispatch step only if their failure
   domains can be shared; otherwise the per-queue cost is worth the isolation.

## Observability

**Metrics that matter, by hop**

| Hop | Metric | Healthy looks like | Alarm in layer 20 |
|---|---|---|---|
| Producer | `AWS/Lambda Errors` | 0 | ≥ 1 in 5 min |
| Scheduler | schedule DLQ `ApproximateNumberOfMessagesVisible` | 0 | > 0 |
| Bus rule (fan-out) | `AWS/Events MatchedEvents`, `Invocations`, `FailedInvocations`, `DeadLetterInvocations` | Matched ≈ invocations, failed = 0 | Failed > 0; dead-lettered > 0 |
| Bus rule (audit) | `FailedInvocations` | 0 | > 0 |
| Rule DLQ | `ApproximateNumberOfMessagesVisible` | 0 | > 0 (covers the webhook too) |
| SNS | `NumberOfNotificationsDelivered`, `NumberOfNotificationsFilteredOut`, `NumberOfNotificationsFailed` | Failed = 0 | Failed > 0 |
| Work queues | `ApproximateAgeOfOldestMessage` | < 30 s | > 300 s for 3 of 5 min (parameter) |
| DLQs | `ApproximateNumberOfMessagesVisible` | 0 | > 0 |
| Consumers | `Errors`, `Throttles`, `Duration` p99, `ConcurrentExecutions` | Errors 0, throttles 0 | Errors ≥ 5 in 5 min (parameter); throttles > 0 |
| Consumers (EMF) | `<project>/<env> EventsProcessed`, `DuplicatesSkipped`, `EventsFailed` by `Consumer` | Failed 0, duplicates low and flat | Dashboard only |
| Pipe | `AWS/EventBridge/Pipes ExecutionFailed`, `ExecutionThrottled`, `EnrichmentStageDuration` | Failed 0 | Failed > 0 |

**Composite alarm.** `<project>-<env>-EVENT-PIPELINE-UNHEALTHY` = any rule failure, any DLQ with
messages, any backlog older than the SLO, SNS delivery failures or Pipe failures. Page on this one.

**Logs.** `/aws/events/<project>-<env>-bus-audit` (every event, 7/30 days),
`/<project>/<env>/event-driven/{producer,fulfillment,notifications,risk-scorer,pipes}` (30/365 days,
encrypted). Consumers print JSON lines with `orderId`, `correlationId` and `replay`, so one Logs
Insights query on the audit group follows a checkout across services:

```
fields @timestamp, `detail-type`, source, detail.data.orderId
| filter detail.metadata.correlationId = "REPLACE-CORRELATION-ID"
| sort @timestamp asc
```

**Traces.** X-Ray is active on every function; the producer's `PutEvents` and the consumers' DynamoDB
calls appear as subsegments. End-to-end tracing across the bus is described in
[observability stack](../21-observability-stack/).

**Dashboard.** `<project>-<env>-event-driven`: producer invocations, rule matched/failed/dead-lettered,
SNS published/delivered/filtered/failed, queue depth and age with the SLO line, DLQ depths, EMF
counters, concurrency, errors and throttles, duration percentiles, Pipe metrics, and a live table of
the last 20 events from the audit tap.

## Deployment

Prerequisites: AWS CLI v2 with permissions to create the resources (admin in a sandbox is simplest);
room under two per-Region quotas, 10 CloudWatch Logs resource policies (layer 10 creates one) and
300 rules per bus; optionally an HTTPS endpoint that accepts `POST` with an `x-api-key` header (a
request-bin service is fine for testing) to enable the API destination.

Stack order and what each layer creates:

| Layer | Stack suffix | Creates | Typical time |
|---|---|---|---|
| `00-bus.yaml` | `-00-bus` | KMS key, alarm topic, event bus and policy, archive, schema registry, discoverer, `OrderPlaced` schema, rule DLQ, producer function and log group, Scheduler group, schedule and DLQ | 2-3 min |
| `10-consumers.yaml` | `-10-consumers` | Log groups and audit resource policy, idempotency table, fan-out topic, 3 queues + 3 DLQs, subscriptions, 3 functions and roles, event source mappings, Pipe, rules, optional webhook connection, API destination and secret | 3-4 min |
| `20-observability.yaml` | `-20-observability` | 18 alarms, composite alarm, dashboard | 1-2 min |

Deploy dev with defaults (the producer starts publishing 8 events per minute immediately):

```bash
export AWS_REGION=us-east-1
scripts/deploy-pattern.sh patterns/06-event-driven-architecture dev
# or: make deploy PATTERN=patterns/06-event-driven-architecture ENV=dev
```

Deploy prod (edit `parameters/prod/*.json` first: alarm e-mail, webhook URL or empty string,
organization id if other accounts publish), enable the webhook in dev, or stop demo traffic:

```bash
scripts/deploy-pattern.sh patterns/06-event-driven-architecture prod
ONLY=10-consumers scripts/deploy-pattern.sh patterns/06-event-driven-architecture dev \
  WebhookUrl=https://REPLACE-WITH-YOUR-ENDPOINT.example.com/fraud
ONLY=00-bus scripts/deploy-pattern.sh patterns/06-event-driven-architecture dev ProducerEnabled=false
```

Notes:

* Two patterns deployed with the same `PROJECT_NAME` in the same account and Region collide on export
  names (`<project>-<env>-KmsKeyArn`, `-AlarmTopicArn`, ...). Use a different `PROJECT_NAME` per pattern.
* `ArchiveRetentionDays=0` keeps events forever (the dev parameter file sets 7); the archive is
  deleted with the stack.
* When `WebhookUrl` is set, read the generated key and configure the receiver:
  `aws secretsmanager get-secret-value --secret-id app-patterns/dev/webhook-api-key --query SecretString --output text`.
* Replay, DLQ redrive and schema code-binding downloads are API operations with no CloudFormation
  resource; the Validation section shows the CLI calls.

## Validation

Functional (dev, `PROJECT_NAME=app-patterns`):

```bash
BUS=app-patterns-dev-domain-events
# 1. Watch events flow: the audit tap shows every event within seconds
aws logs tail /aws/events/app-patterns-dev-bus-audit --follow --format short

# 2. Publish an event by hand with the envelope convention
EID=$(uuidgen | tr 'A-Z' 'a-z')
cat > /tmp/order.json <<EOF
[{"EventBusName":"$BUS","Source":"com.example.orders","DetailType":"OrderPlaced",
  "Detail":"{\"metadata\":{\"eventId\":\"$EID\",\"eventVersion\":\"1\",\"correlationId\":\"$EID\",\"producer\":\"cli\",\"occurredAt\":\"$(date -u +%FT%TZ)\"},\"data\":{\"orderId\":\"ord-cli-1\",\"customerId\":\"cust-0001\",\"total\":640,\"currency\":\"USD\",\"channel\":\"web\",\"country\":\"US\",\"items\":[{\"sku\":\"tv-980\",\"qty\":1,\"price\":640}]}}"}]
EOF
aws events put-events --entries file:///tmp/order.json      # FailedEntryCount must be 0

# 3. Idempotency: publish the same event again (same eventId). Consumers skip it.
aws events put-events --entries file:///tmp/order.json
aws dynamodb get-item --table-name app-patterns-dev-idempotency \
  --key "{\"idempotencyKey\":{\"S\":\"fulfillment#$EID\"}}"        # one claim, processedAt set
aws cloudwatch get-metric-statistics --namespace app-patterns/dev --metric-name DuplicatesSkipped \
  --dimensions Name=Consumer,Value=fulfillment --statistics Sum --period 300 \
  --start-time "$(date -u -v-10M +%FT%TZ 2>/dev/null || date -u -d '10 min ago' +%FT%TZ)" --end-time "$(date -u +%FT%TZ)"

# 4. Content filtering: total >= 500 reached the fraud-review queue, the Pipe scored it and an
#    OrderRiskScored event (source com.example.fraud) came back on the bus in the audit tail. An
#    event with customerId "test-..." shows in the audit tap but is never fanned out.
sed 's/cust-0001/test-0001/' /tmp/order.json > /tmp/test-order.json && aws events put-events --entries file:///tmp/test-order.json

# 5. Contracts: what the discoverer inferred (discovered-schemas registry) vs what was promised
aws schemas list-schemas --registry-name discovered-schemas --query 'Schemas[].SchemaName'
```

Resilience (game day; do these in dev first):

```bash
# 6. Poison message: customerId cust-poison makes the notifications consumer fail on purpose. SQS
#    redelivers it 5 times (about 5 x 180 s), then parks it in the DLQ; notifications-dlq-not-empty
#    and the composite alarm fire. Fulfillment is unaffected. Then redrive the DLQ into the work queue.
sed "s/cust-0001/cust-poison/; s/$EID/$(uuidgen | tr 'A-Z' 'a-z')/g" /tmp/order.json > /tmp/poison.json
aws events put-events --entries file:///tmp/poison.json
aws sqs get-queue-attributes --queue-url "$(aws sqs get-queue-url --queue-name app-patterns-dev-notifications-dlq --query QueueUrl --output text)" --attribute-names ApproximateNumberOfMessages
aws sqs start-message-move-task --source-arn arn:aws:sqs:$AWS_REGION:123456789012:app-patterns-dev-notifications-dlq \
  --destination-arn arn:aws:sqs:$AWS_REGION:123456789012:app-patterns-dev-notifications

# 7. Throttled consumer: reserved concurrency 0 stops the fulfillment poller. Depth and age grow,
#    consumer-throttles and fulfillment-backlog-age fire, nothing is lost; remove the limit and the
#    backlog drains within a minute. Stopping the Pipe (aws pipes stop-pipe) shows the same for fraud review.
aws lambda put-function-concurrency --function-name app-patterns-dev-fulfillment-consumer --reserved-concurrent-executions 0
sleep 420
aws lambda delete-function-concurrency --function-name app-patterns-dev-fulfillment-consumer

# 8. Replay the last hour into the fan-out rule. Replayed events carry a replay-name field and the
#    same eventId, so existing consumers skip them as duplicates (replay is safe by design). To
#    reprocess for real, deploy a new consumer (new idempotency prefix) or delete its claims first.
BUS_ARN=$(aws events describe-event-bus --name $BUS --query Arn --output text)
RULE_ARN=$(aws events describe-rule --name app-patterns-dev-domain-events-to-sns --event-bus-name $BUS --query Arn --output text)
aws events start-replay --replay-name "replay-$(date +%s)" --event-source-arn $BUS_ARN \
  --event-start-time "$(date -u -v-1H +%FT%TZ 2>/dev/null || date -u -d '1 hour ago' +%FT%TZ)" --event-end-time "$(date -u +%FT%TZ)" \
  --destination "{\"Arn\":\"$BUS_ARN\",\"FilterArns\":[\"$RULE_ARN\"]}"
```

Expected observations: the composite alarm goes to `ALARM` in tests 6 and 7 and back to `OK` a few
minutes after each fix; `DuplicatesSkipped` rises in test 3 and during the replay; the dashboard's
"filtered out" line rises with every `test-` or low-value event; no event is ever lost (compare
`MatchedEvents` on the fan-out rule with `NumberOfMessagesPublished` on the topic).

## Cleanup

```bash
# Optional: stop the producer first so the queues drain
ONLY=00-bus scripts/deploy-pattern.sh patterns/06-event-driven-architecture dev ProducerEnabled=false
scripts/destroy-pattern.sh patterns/06-event-driven-architecture dev
```

Queues are deleted even if they hold messages, the archive is deleted with its stack, and the
discovered schemas stay in the AWS-managed `discovered-schemas` registry until you delete them. The
KMS key is retained and scheduled for deletion after 7 days (30 in prod).

## Variations and related patterns

* **Ordered per entity:** replace a standard queue with an SQS FIFO queue targeted directly by a
  rule with `MessageGroupId` from `$.detail.data.orderId`; see the FIFO variant in
  [queue-based load leveling](../07-queue-based-load-leveling/).
* **Event sourcing and CQRS:** keep the archive as the source of truth and build read models by
  replaying; the projection side is shown in [saga orchestration and CQRS](../11-saga-orchestration-cqrs/).
* **Cross-account bus mesh:** each team owns a bus; rules forward selected events to a central bus
  (a bus is a valid rule target) and the central bus resource policy names the producer accounts. The
  `AllowedPublisherOrgId` parameter is the first step.
* **High-volume analytics feed:** add a rule target that writes every event to Amazon Data Firehose
  and on to the [data lake](../10-data-lake-analytics/), or switch the transport to
  [Kinesis](../08-real-time-streaming/) when you need ordered replay by key at tens of thousands of
  events per second.
* **Outbox pattern:** in production the producer writes the event in the same database transaction
  as the state change and a relay (DynamoDB Streams + Pipes, or a CDC tool) publishes it, so a crash
  between commit and `PutEvents` cannot lose an event.
* **Decision guide:** [messaging and integration](../../docs/decision-guides/messaging-integration.md)
  compares EventBridge, SNS, SQS, Kinesis, MSK and Step Functions and has the decision tree.

## Real-world examples

* **Retail / e-commerce:** `OrderPlaced` fans out to fulfillment, customer notifications, fraud
  scoring, loyalty points and the analytics lake; a new marketplace channel is one more producer, a
  new 3PL warehouse one more subscription with a filter on `country`.
* **Banking / financial services:** `PaymentFailed` and `TransactionPosted` drive dunning, fraud
  models, ledger projections and regulatory reporting; the archive and audit tap satisfy "show me
  every event about this account" requests; FIFO queues per account where order matters.
* **Telco:** network element alarms and provisioning events on a bus; API destinations push
  incidents to the ticketing SaaS; Pipes enrich with customer impact before routing to NOC queues.
* **Healthcare:** admission, discharge and transfer (ADT) events routed by content to billing,
  bed management and care teams; per-consumer queues mean the lab system being down never delays
  the pharmacy; encryption and audit logs are the compliance conversation.
* **Media and SaaS:** `AssetUploaded` triggers transcoding, moderation and search indexing in
  parallel, and replay rebuilds an index after a schema change; SaaS platforms publish tenant events
  to customers through cross-account rules or API-destination webhooks with per-partner rate limits.

## References

* [Amazon EventBridge user guide](https://docs.aws.amazon.com/eventbridge/latest/userguide/eb-what-is.html)
* [EventBridge event patterns and content filtering](https://docs.aws.amazon.com/eventbridge/latest/userguide/eb-event-patterns.html)
* [EventBridge archive and replay](https://docs.aws.amazon.com/eventbridge/latest/userguide/eb-archive.html)
* [EventBridge dead-letter queues and retry policies](https://docs.aws.amazon.com/eventbridge/latest/userguide/eb-rule-dlq.html)
* [EventBridge resource-based policies and cross-account events](https://docs.aws.amazon.com/eventbridge/latest/userguide/eb-use-resource-based.html)
* [EventBridge schema registry and discovery](https://docs.aws.amazon.com/eventbridge/latest/userguide/eb-schema.html)
* [EventBridge Pipes](https://docs.aws.amazon.com/eventbridge/latest/userguide/eb-pipes.html)
* [EventBridge API destinations](https://docs.aws.amazon.com/eventbridge/latest/userguide/eb-api-destinations.html)
* [EventBridge Scheduler](https://docs.aws.amazon.com/scheduler/latest/UserGuide/what-is-scheduler.html)
* [EventBridge quotas](https://docs.aws.amazon.com/eventbridge/latest/userguide/eb-quota.html)
* [Amazon SNS message filtering (attribute and payload based)](https://docs.aws.amazon.com/sns/latest/dg/sns-message-filtering.html)
* [Amazon SNS dead-letter queues for subscriptions](https://docs.aws.amazon.com/sns/latest/dg/sns-dead-letter-queues.html)
* [Amazon SQS visibility timeout](https://docs.aws.amazon.com/AWSSimpleQueueService/latest/SQSDeveloperGuide/sqs-visibility-timeout.html)
* [Amazon SQS dead-letter queues and redrive](https://docs.aws.amazon.com/AWSSimpleQueueService/latest/SQSDeveloperGuide/sqs-dead-letter-queues.html)
* [Using Lambda with Amazon SQS: batching, partial batch responses, maximum concurrency](https://docs.aws.amazon.com/lambda/latest/dg/with-sqs.html)
* [Making retries safe with idempotent APIs (Amazon Builders' Library)](https://aws.amazon.com/builders-library/making-retries-safe-with-idempotent-APIs/)
* [CloudWatch Embedded Metric Format](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/CloudWatch_Embedded_Metric_Format.html)
* [AWS Well-Architected Framework](https://docs.aws.amazon.com/wellarchitected/latest/framework/welcome.html)
