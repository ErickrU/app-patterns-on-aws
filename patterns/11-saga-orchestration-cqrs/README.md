# 11. Saga orchestration and CQRS

`Pillars: Operational Excellence · Reliability` · `Complexity: medium-high` · `Cost tier: $ (dev ≈ USD 10/month, prod ≈ USD 60/month at 100k orders, ≈ USD 450/month at 1M orders)`

How to keep an order consistent when inventory, payments and shipping are three services with
three databases and no shared transaction: a Step Functions **saga** orchestrates the steps and runs
compensating transactions when one fails, every step is idempotent, and a DynamoDB Streams
projection builds a denormalised **read model** so the UI never queries the write side (CQRS). No
Lambda in the API path: API Gateway starts the saga and reads the read model directly.

## TL;DR

* `POST /orders` calls Step Functions `StartExecution` straight from API Gateway with the order id
  as the execution name: a duplicate submission is rejected by the service itself (409). The saga
  records the order as `PENDING`, reserves stock, charges the card, creates the shipment, marks the
  order `COMPLETED` and publishes `OrderCompleted` on an EventBridge bus.
* Every step is a small Lambda that writes to **its own** table with a conditional write keyed on
  the order id, so a retried step is a no-op instead of a double charge. Business failures are
  exceptions with names (`OutOfStock`, `PaymentDeclined`, `CarrierUnavailable`) that the saga
  catches by name.
* On failure the saga runs the compensations in reverse order (`RefundPayment`, then
  `ReleaseInventory`), marks the order `FAILED` with the reason, publishes `OrderFailed` and ends
  **successfully**: a compensated order is a consistent system. Only a compensation that itself
  fails after 8 retries alerts on-call and fails the execution.
* Orders above a threshold pause on a task token parked in an SQS queue until a human calls
  `SendTaskSuccess`/`SendTaskFailure` (or the 24 h timeout compensates them).
* The Orders table stream feeds a projector that upserts an `OrderSummary` row (status, totals,
  payment and shipment ids, failure reason, the full status timeline) guarded by a version number,
  so replays and out-of-order records are harmless. `GET /orders/{id}` reads that row; `GET
  /orders/{id}/execution` shows the orchestrator's view.
* Four layers (`00-data`, `10-saga`, `20-cqrs-projection`, `30-observability`); `Environment=prod`
  enables deletion protection, 365-day retention, error-only execution logs and a 365-day event archive.

## Problem and context

An order touches three bounded contexts. In the monolith they were three tables in one database
and `BEGIN … COMMIT` made "reserve stock, take payment, create shipment" atomic. After splitting
into services, each with its own datastore (as [microservices on ECS Fargate](../03-microservices-ecs-fargate/)
recommends), that transaction no longer exists. What happens when payment succeeds and shipping
fails? Without a plan you get charged customers with no parcel, reserved stock that is never
released, and a Slack channel called `#order-reconciliation`.

The textbook answer, two-phase commit (2PC), needs every participant to hold locks until a
coordinator says commit. It does not survive a participant being a third-party payment API, it
couples availability (the slowest participant blocks everybody) and no managed AWS service will
join your XA transaction. The **saga** pattern trades atomicity for a sequence of local transactions,
each with a **compensating transaction** that semantically undoes it. Consistency becomes
eventual, and a failed saga ends in a well-defined compensated state instead of a half-committed one.

Two ways to run a saga:

* **Choreography:** each service reacts to the previous service's event and emits its own
  ([event-driven architecture](../06-event-driven-architecture/)). No central brain, but the flow is
  implicit, spread across N services, and "where is order 1234?" needs a detective.
* **Orchestration** (this pattern): one workflow calls each step, decides the next one, and owns
  the compensation logic. The flow is explicit, testable, visible per execution, and the services
  stay dumb. Step Functions is that orchestrator without writing one.

The second problem is reads. The write model is normalised per service (an order row, a payment
row, a shipment row, a reservation row) and an order page would need four lookups and a join. **CQRS**
(Command Query Responsibility Segregation) keeps that write model for commands and maintains a
separate read model shaped for the queries (one denormalised row, indexes by customer and status),
kept in sync asynchronously from the write model's change stream.

## When to use it / when not to use it

Use it when:

* A business operation spans several services or data stores and needs to end in a consistent
  state even when a step fails half-way.
* Steps can be **compensated** (refund, release, cancel) rather than needing to be truly atomic.
* You need to see, per order, exactly which step happened when, and to retry or intervene safely.
* Read patterns (order history per customer, all failed orders, dashboards) differ from the write
  pattern and would otherwise strain the transactional tables.

Do not use it when:

* Everything lives in one database: a local transaction is simpler and stronger.
* A step cannot be compensated at all (sending an e-mail, an irreversible physical action): put it
  last, after every reversible step, or make it a separate downstream reaction to `OrderCompleted`.
* Latency must be tens of milliseconds end to end: a Standard workflow adds ~50-100 ms per state
  transition; use an Express workflow (below) or an in-process saga.
* You have thousands of services and event flows and a central orchestrator would become the
  bottleneck team: choreography with a schema registry scales organisationally better.

Standard vs Express workflows, because the choice matters here:

| | Standard (this pattern) | Express |
|---|---|---|
| Max duration | 1 year | 5 minutes |
| Semantics | exactly-once execution names, at-most-once state execution | at-least-once (sync at-most-once) |
| Task token / callbacks, `.sync` | yes | no |
| History | full, 90 days, per execution in the console | CloudWatch Logs only |
| Pricing | USD 0.025 per 1,000 state transitions | per request + duration and memory |
| Good for | sagas with human steps, long waits, auditability | high-volume, short, idempotent pipelines |

## Architecture

```mermaid
flowchart TB
    C[Client] -->|POST /orders| APIGW[API Gateway REST<br/>request validation, IAM auth]
    C -->|GET /orders/id| APIGW
    APIGW -->|StartExecution name=orderId| SFN
    APIGW -->|GetItem| RM[(OrderSummary<br/>read model + GSIs)]
    APIGW -->|DescribeExecution| SFN
    subgraph SFN["Step Functions Standard: order saga"]
        direction TB
        REC[RecordOrderPending<br/>putItem cond.] --> RES[ReserveInventory]
        RES --> APP{total > threshold?}
        APP -->|yes| WAIT[WaitForApproval<br/>task token on SQS]
        APP -->|no| PAY[ChargePayment]
        WAIT --> PAY
        PAY --> SHIP[CreateShipment]
        SHIP --> DONE[MarkOrderCompleted<br/>PublishOrderCompleted]
        RES -.->|fail| REL[ReleaseInventory]
        WAIT -.->|timeout / rejected| REL
        PAY -.->|fail| REF[RefundPayment]
        SHIP -.->|fail| REF
        REF --> REL
        REL --> FAIL[MarkOrderFailed<br/>PublishOrderFailed]
    end
    RES & REL --> INV[(Inventory<br/>SKU# and RES# rows)]
    PAY & REF --> PAYT[(Payments<br/>paymentId = orderId)]
    SHIP --> SHPT[(Shipments)]
    REC & DONE & FAIL --> ORD[(Orders<br/>write model, stream)]
    ORD -->|DynamoDB Streams| PROJ[Projector Lambda<br/>version-guarded upsert]
    PROJ --> RM
    PROJ -.->|poison| DLQ[SQS DLQ]
    DONE & FAIL -->|OrderCompleted / OrderFailed| BUS[EventBridge bus<br/>+ archive]
    BUS --> DOWN[Downstream consumers<br/>pattern 06]
    WAIT -.-> AQ[Approval queue] -.->|SendTaskSuccess| WAIT
    OBS[CloudWatch alarms, dashboard,<br/>X-Ray, SNS] -.-> SFN & PROJ & APIGW
```

## Components

| Service | Role in this pattern | Why this service | Alternatives |
|---|---|---|---|
| Amazon API Gateway (REST) | `POST /orders` → `states:StartExecution` (VTL mapping, execution name = orderId, 202/400/409), `GET /orders/{id}` → `dynamodb:GetItem` on the read model, `GET /orders/{id}/execution` → `states:DescribeExecution`. JSON schema validation, IAM auth, throttling, access logs, X-Ray. | Direct service integrations remove a Lambda hop, its cold start and its bill from the request path; validation and dedup happen before any code runs. | HTTP API + Lambda, AppSync (GraphQL over the read model), ALB + containers ([pattern 03](../03-microservices-ecs-fargate/)). |
| AWS Step Functions (Standard) | The saga: 23 states with Retry/Catch, DynamoDB and EventBridge SDK integrations, `sqs:sendMessage.waitForTaskToken` for approval, compensations in reverse order, SNS alert on inconsistency. Logged and traced. | Orchestration as configuration with per-execution history; Standard gives exactly-once execution names, callbacks and year-long waits. | Express workflows (short, high volume), Temporal/Camunda on containers, hand-written orchestrator service. |
| AWS Lambda (5 saga steps) | `reserve-inventory`, `release-inventory`, `charge-payment`, `refund-payment`, `create-shipment`: Python 3.12 arm64, one role per service, conditional/transactional writes keyed by orderId, named business exceptions. | Each step is a few lines of business logic that must be idempotent; Lambda keeps them small and independently deployable. | ECS services behind Service Connect, direct DynamoDB integrations (for steps with no logic). |
| Amazon DynamoDB (5 tables) | Orders (write model, stream), Inventory (SKU stock + reservations), Payments, Shipments, OrderSummary (read model with `byCustomer` and `byStatus` indexes). On-demand, CMK, PITR. | Conditional writes and transactions give idempotency per service; streams give the change log for the projection; on-demand fits bursty order flow. | Aurora per service with outbox tables, a single relational DB (then you do not need a saga). |
| DynamoDB Streams + Lambda projector | Turns every Orders change into a version-guarded upsert of the summary row (denormalised, timeline appended). Bisect, partial batch failures, DLQ. | Change data capture without touching the write path; the projector is the only writer of the read model. | Kinesis Data Streams for fan-out to many projections, OpenSearch for full-text queries (see *Variations*). |
| Amazon EventBridge | Custom bus for `OrderCompleted`/`OrderFailed` with a replayable archive; a rule archives events to CloudWatch Logs for business metrics. | Downstream teams subscribe without the saga knowing them; the archive lets a new consumer replay history. | SNS topic fan-out, Kafka/MSK. |
| Amazon SQS | Approval inbox (task tokens) and the projector DLQ, both KMS-encrypted. | A durable place to park a token for hours; a DLQ that keeps failed records replayable for 14 days. | Step Functions Activities, a ticketing system integration. |
| AWS KMS | One CMK for tables, queues, topic, logs. | One audit trail and revocation point. | AWS-managed keys. |
| Amazon CloudWatch + SNS + X-Ray | 13 alarms, composite alarm, metric filters for orders completed/failed, dashboard, traces from API Gateway through the saga to each Lambda. | The saga's health has three layers (workflow, steps, projection) that each need their own signal. | Third-party observability. |

## Request and data flow

1. A client `POST`s `{"orderId": "o-1001", "customerId": "cust-1", "total": 59.98, "items":
   [{"sku": "BOOK-1", "quantity": 2}]}`. API Gateway validates it against the `Order` JSON schema
   (400 on failure, no backend touched) and, with the integration role, calls `StartExecution` with
   `name = orderId`. If an execution with that name exists, Step Functions answers
   `ExecutionAlreadyExists` and the mapping template turns it into **409**. Otherwise **202**
   `{"orderId", "executionArn", "statusPath": "/orders/o-1001"}`.
2. `Normalise`/`MergeInput` default optional fields; `ValidateOrder` re-checks the essentials.
   `RecordOrderPending` writes the Orders row with `attribute_not_exists(orderId)`, `version = 1`
   and the execution ARN. A duplicate id from a direct caller ends in `DuplicateOrder` (Succeed).
3. `ReserveInventory` runs one DynamoDB transaction per SKU: create `RES#<orderId>#<sku>` (fails if
   present → this is a retry, count it as done) and decrement `SKU#<sku>.available` (fails if too
   low → `OutOfStock`). Then `UpdateOrderReserved` sets `status = RESERVED`, `version = 2`.
4. `NeedsApproval`: totals above `ApprovalThreshold` go to `WaitForApproval`, which sends the task
   token to the approval queue and pauses (no cost) for up to 24 h. `SendTaskSuccess` resumes,
   `SendTaskFailure --error ApprovalRejected` or the timeout enters the compensation chain.
5. `ChargePayment` reads `Payments[orderId]` first (a retry after a timeout replays the recorded
   outcome), otherwise records `CHARGED` (or `DECLINED` when `simulate = payment-failure`) with a
   conditional put; `PaymentDeclined` is raised by name. `UpdateOrderPaid` stores the payment id.
6. `CreateShipment` conditionally puts the shipment (`CarrierUnavailable` when simulated, retried
   twice), `MarkOrderCompleted` sets `COMPLETED` + shipment id, `PublishOrderCompleted` puts the
   domain event on the bus. The execution succeeds.
7. Failure anywhere after a side effect enters the chain at the right point: after `ChargePayment`
   or `CreateShipment` → `RefundPayment` → `ReleaseInventory`; after `ReserveInventory`,
   `UpdateOrderReserved` or approval → `ReleaseInventory`. Both compensations are idempotent
   no-ops when their forward step never completed. `MarkOrderFailed` writes `FAILED` + reason,
   `PublishOrderFailed` emits the event, `SagaCompensated` succeeds.
8. Every Orders write is a stream record. The projector upserts the `OrderSummary` row with
   `ConditionExpression: version < :v`, appends `{status, at}` to `timeline`, copies payment and
   shipment ids and the failure reason. Records that fail are retried, bisected, then dead-lettered.
9. `GET /orders/o-1001` returns the summary (or 404 with a hint while the projection catches up,
   typically under a second). `GET /orders/o-1001/execution` returns `RUNNING`/`SUCCEEDED`/
   `FAILED` and timestamps from the orchestrator, never the payload.
10. Alarms watch failed/timed-out/throttled executions, compensation errors, projector lag and
    dead letters, API 5xx and latency, DynamoDB throttling and the business failure rate.

## Well-Architected review

### Operational Excellence

* **OPS 4/OPS 8 (observability):** every order is an execution you can open and read step by step,
  with X-Ray tracing from the API call through each Lambda; the read model carries a timeline; the
  dashboard is ordered API → saga → steps → read model → business; domain events are archived and
  turned into `OrdersCompleted`/`OrdersFailed` metrics.
* **OPS 5/OPS 6 (change and deployment risk):** the workflow is versioned in the template; steps
  are independent functions with their own roles and log groups, so a change to shipping cannot
  break payments; a new step version only affects executions started after the deploy.
* **OPS 10 (events):** a saga that cannot compensate raises a human-readable SNS alert with the
  execution ARN; the "orders stuck" playbook in [docs/playbooks](../../docs/playbooks/) starts from
  the composite alarm and the approval queue depth.

### Security

* **SEC 2/SEC 3 (identities and permissions):** three service roles (inventory, payment, shipping)
  scoped to their own table; the orchestrator can invoke five functions and write one table; the API
  role can start one state machine, describe its executions and read one table; KMS use is
  restricted with `kms:ViaService`. IAM authorisation on the API by default.
* **SEC 4 (detection):** API access logs (caller, status, latency), execution history, function
  logs, CloudTrail (account).
* **SEC 6/SEC 7 (compute and data classification):** no servers; order payloads are classified as
  customer data, so execution data is excluded from logs in prod, `DataTraceEnabled` is off and
  the execution endpoint returns status only.
* **SEC 8/SEC 9 (data at rest and in transit):** every table, queue, topic and log group uses the
  rotated CMK; API Gateway is TLS-only; all service calls are TLS.

### Reliability

* **REL 4 (interactions that prevent failure):** idempotency everywhere - execution name = orderId,
  conditional writes keyed by orderId, payment replay from the recorded outcome, version-guarded
  projection; timeouts on every task and on the saga.
* **REL 5 (interactions that withstand failure):** explicit Retry with backoff and jitter per error
  class (transient Lambda/DynamoDB errors vs business errors), Catch into compensations,
  compensations retried 8 times, partial batch responses and bisecting on the stream.
* **REL 6 (monitoring):** iterator age (read-model lag), compensation errors and dead letters are
  first-class alarms, not just execution failures.
* **REL 7 (adapt to demand):** on-demand tables, Lambda concurrency, Step Functions scales per
  execution; `ParallelizationFactor` raises projection throughput without breaking correctness.
* **REL 9/REL 10 (backups and isolation):** PITR on every table, DynamoDB is multi-AZ by design, the
  read model is disposable (rebuild from the stream or a table scan); one service's failure never
  corrupts another's table.
* **REL 11/REL 13 (component failure and DR):** a step outage stalls or compensates orders but never
  loses them; for Regional DR use global tables for the write model and redeploy the saga
  ([DR: warm standby](../14-dr-warm-standby/)). RPO ≈ 0 for committed steps, RTO ≈ minutes.

### Performance Efficiency

* **PERF 1/PERF 2 (selection and compute):** no Lambda in the read path (API Gateway → DynamoDB);
  arm64 functions of 256 MB finish in tens of milliseconds; Standard workflow overhead (~50-100 ms
  per transition) is acceptable for a multi-second business process.
* **PERF 3 (data):** one GetItem per order page instead of four lookups and a join; GSIs for the two
  list queries; DynamoDB transactions only where atomicity is required (inventory).
* **PERF 4/PERF 5 (networking and process):** regional API endpoint; the dashboard shows saga
  duration p50/p99 next to step invocations so a slow payment provider is visible immediately.

### Cost Optimization

* **COST 5/COST 6 (service and size):** the saga costs fractions of a cent per order; Lambda at
  256 MB; on-demand tables (no idle capacity); Standard rather than Express because approvals and
  exactly-once matter more than the per-transition price here.
* **COST 7/COST 9 (pricing models and demand):** everything is pay-per-use and scales to zero;
  Express workflows are the lever if volume grows into millions of short sagas without human steps.
* **COST 3 (monitoring):** business metrics (completed vs failed) sit next to infrastructure
  metrics; tags on every resource for Cost Explorer.

### Sustainability

* **SUS 2/SUS 3 (align to demand, software patterns):** serverless throughout; asynchronous
  projection instead of synchronous fan-out reads; no polling loops (task tokens and `.sync`).
* **SUS 5 (hardware):** Graviton (arm64) functions.

## Failure modes and resilience

| Failure | Blast radius | Detection | Mitigation (built in) |
|---|---|---|---|
| Client retries a POST (network timeout) | One order | 409 from the API | Execution name = orderId: Step Functions rejects the duplicate; the conditional put covers direct callers |
| Out of stock / card declined / carrier down | One order, business failure | Read model `FAILED` + reason; `OrdersFailed` metric; alarm only above a rate | Compensations run in reverse, order marked `FAILED`, `OrderFailed` published, execution ends in `SagaCompensated` |
| Lambda times out after writing (payment charged, response lost) | One order | Step retried by the workflow | The retry replays the recorded outcome (`Payments[orderId]`), no double charge; if retries are exhausted, `RefundPayment` undoes the charge |
| Payment provider outage (all charges fail) | Many orders compensated | `saga-step-errors` rate alarm, `orders-failed-rate` alarm | Orders fail cleanly and can be resubmitted with the same id later (after 90 days) or a new id; nothing is left half-done |
| Compensation itself fails after 8 retries (table unavailable, bug) | One order, possibly inconsistent | `AlertOperators` SNS message with the full state; `ExecutionsFailed`, `saga-compensation-errors` alarms | Execution ends `SagaInconsistent`; reconcile from the execution history (every step's input/output is there) |
| Approval never arrives | One order held up to 24 h | Approval queue depth on the dashboard | `TimeoutSeconds` on the wait → `ReleaseInventory` → `FAILED` with reason `States.Timeout` |
| Projector bug or poison record | Read model stale for affected orders; write model unaffected | `projector-errors`, then `projector-dlq-not-empty`; `IteratorAge` if a shard is blocked | Bisect isolates the record, retries 3 times, dead-letters it; fix and replay from the DLQ; the version guard makes replays safe |
| Stream burst larger than the projector keeps up with | Read model lags | `projector-iterator-age` alarm | Raise `ParallelizationFactor` (correctness preserved by the version guard) |
| DynamoDB hot key (a viral SKU) | Reservations for that SKU throttle | `dynamodb-write-throttles` alarm | Step retries with backoff; long-term: shard the SKU counter or move to reservations-only accounting |
| Step Functions quota exceeded (StartExecution or transitions) | New orders get 502 | `saga-executions-throttled`, `orders-api-5xx` alarms | Clients retry with the same orderId (safe); request a quota increase |
| Regional outage | Whole pattern | Everything alarms | Global tables + redeploy in another Region (pattern 14); in-flight executions do not fail over: reconcile from the write model |

Recovery objectives as shipped: **RPO ≈ 0** (every committed step is durable in DynamoDB before
the saga moves on); **RTO ≈ seconds** for step failures (automatic retry/compensation),
**minutes** for a stuck read model (replay the DLQ), **hours** for an inconsistent order (manual
reconciliation from the execution history).

## Scaling and performance

* **Throughput.** Step Functions Standard handles thousands of `StartExecution` calls per second
  per account and millions of state transitions per second are not the bottleneck at typical order
  volumes; the quotas to watch are `StartExecution` (default 1,300 burst) and state transitions
  (5,000/s) - both raisable. The API stage throttles at 50 rps (500 in prod) so a client bug cannot
  consume them.
* **Latency.** A happy-path saga takes 1-3 s (13 transitions plus five short Lambda calls). The
  client sees 202 in ~100 ms and polls; do not make the client wait for completion.
* **Read model freshness.** `MaximumBatchingWindowSeconds` (2 s dev, 1 s prod) plus stream
  propagation gives a read model that is typically under a second behind. Show `PENDING` and the
  timeline in the UI instead of hiding the lag.
* **Idempotency at scale.** Conditional writes are the cheapest idempotency store there is (no extra
  table); `paymentId = orderId` is the natural idempotency key for the provider call too.
* **Hot inventory keys.** A single SKU counter is one DynamoDB item and one item takes ~1,000 WCU/s.
  Flash sales need sharded counters or reservation-only accounting with periodic reconciliation.
* **Long sagas.** Task-token waits and the saga itself can run for a year; the only cost while
  waiting is the 25 KB history limit (25,000 events) which a saga with 23 states never approaches.
* **Load test.** Fire 1,000 orders with distinct ids from a small script (SigV4 with `awscurl` or the
  SDK) and watch saga duration p99, projector iterator age and DynamoDB throttles on the dashboard.

## Security controls

| Layer | Control |
|---|---|
| API | IAM (SigV4) authorisation by default (`ApiAuthorization=NONE` only for a lab), JSON schema validation with `additionalProperties: false`, restricted `orderId` charset (it becomes an execution name), stage throttling, access logs without bodies, TLS-only, regional endpoint |
| Orchestrator | Role limited to five `lambda:InvokeFunction` ARNs, `PutItem`/`UpdateItem` on Orders, `SendMessage` on the approval queue, `PutEvents` on one bus, `Publish` on one topic; execution data excluded from logs in prod |
| Steps | One role per service scoped to its table; no cross-table access; named business exceptions instead of shared error codes |
| Data | Five tables SSE-KMS with the CMK, PITR, deletion protection in prod; read model rebuildable; conditional writes prevent replay attacks (a replayed request cannot re-charge or re-reserve) |
| Events | Custom bus (no default-bus sprawl), archive encrypted, consumers need explicit rules |
| Queues | KMS-encrypted approval queue and DLQ; only the orchestrator can send to the approval queue; approvers need `states:SendTaskSuccess` on the state machine, not queue access |
| Audit | Execution history (90 days), domain-events archive, API access logs, CloudTrail |

Not included, deliberately: AWS WAF on the API (see [serverless web app](../02-serverless-web-app/)
for the web ACL to attach), Cognito user authorisation (same pattern), and Step Functions
customer-managed KMS encryption of execution data (`EncryptionConfiguration`), which adds key policy
statements for `states.amazonaws.com` and is worth it when payloads hold regulated data.

## Cost model

Indicative monthly cost in `us-east-1`, on-demand pricing, excluding data transfer out and free-tier
credits. Use the [AWS Pricing Calculator](https://calculator.aws/) for your numbers. A happy-path
order is 13 state transitions, 5 Lambda invocations, ~20 DynamoDB write units (transactions count
double), 3-4 stream records and 3 API calls (one POST, two GETs).

| Component | dev (≈ 1,000 orders) | prod (≈ 100k orders) | prod (≈ 1M orders) | Notes |
|---|---|---|---|---|
| Step Functions Standard | < 0.1 | ≈ 35 | ≈ 350 | 0.025 per 1,000 transitions; the dominant cost; Express would be ≈ 1 per million requests + duration |
| Lambda (5 steps + projector) | < 0.1 | ≈ 0.5 | ≈ 5 | arm64, 256 MB, ~100 ms; 0.20 per million requests |
| DynamoDB (5 tables, on-demand) | < 0.1 | ≈ 3 | ≈ 30 | 1.25 per million WRU, 0.25 per million RRU, 0.25/GB-month; streams reads free for Lambda |
| API Gateway REST | < 0.1 | ≈ 1 | ≈ 10 | 3.50 per million requests |
| EventBridge (custom bus + archive) | < 0.1 | ≈ 0.2 | ≈ 2 | 1.00 per million events; archive 0.10/GB-month |
| CloudWatch (13 alarms, composite, 2 custom metrics, dashboard, logs) | ≈ 8 | ≈ 15 | ≈ 40 | Execution logging at ALL in dev is the log-volume driver |
| X-Ray | < 0.1 | ≈ 1 | ≈ 10 | 5.00 per million traces; sample in prod |
| KMS, SQS, SNS | ≈ 2 | ≈ 3 | ≈ 6 | DynamoDB caches data keys; KMS requests stay low |
| **Total** | **≈ USD 10** | **≈ USD 60** | **≈ USD 450** | |

Cost levers, from cheapest to hardest:

1. Set execution logging to `ERROR` and sample X-Ray in prod (both are the default prod shape).
2. Merge the three DynamoDB status updates into the step Lambdas' own writes to cut transitions
   from 13 to 10 (at the price of the write model living in more than one role).
3. Move high-volume, short, human-free sagas to an **Express** workflow (roughly 10x cheaper at a
   million orders) and keep Standard for the approval path.
4. Drop the read model's `byStatus` GSI if nobody queries it; each GSI doubles the write cost of
   its projected attributes.

## Observability

**Metrics that matter**

| Layer | Metric | Healthy looks like | Alarm in layer 30 |
|---|---|---|---|
| API | `AWS/ApiGateway 5XXError` | 0 | ≥ 5 per 5 min |
| API | `AWS/ApiGateway Latency` p99 | < 300 ms | > 2,000 ms (parameter) |
| API | `4XXError` | validation rejects and 409s | dashboard only |
| Saga | `AWS/States ExecutionsFailed`, `ExecutionsTimedOut`, `ExecutionThrottled` | 0 | ≥ 1 |
| Saga | `AWS/States ExecutionTime` p50/p99 | 1-3 s (excluding approvals) | dashboard only |
| Steps | `AWS/Lambda Errors` (release + refund) | 0 | ≥ 1 |
| Steps | `AWS/Lambda Errors` (all five) | business rejections only | > 10 per 5 min (parameter) |
| Steps | `AWS/Lambda Throttles` | 0 | ≥ 1 |
| Read model | `AWS/Lambda IteratorAge` (projector) | < 5,000 ms | > 60,000 ms for 3 of 5 min |
| Read model | projector `Errors`, DLQ depth | 0 | ≥ 1 / > 0 |
| Data | `AWS/DynamoDB WriteThrottleEvents` (5 tables) | 0 | ≥ 1 |
| Business | `<project>/<env> OrdersCompleted`, `OrdersFailed` | failed ≪ completed | failed > 10/hour (parameter) |
| Approvals | approval queue `ApproximateNumberOfMessagesVisible` | 0-few | dashboard only |

**Composite alarm.** `<project>-<env>-SAGA-UNHEALTHY` = executions failed OR timed out OR throttled
OR compensation errors OR projector iterator age OR projector DLQ OR API 5xx. Page on this one.

**Logs.** `/<project>/<env>/saga/state-machine` (execution history; full data in dev, errors in
prod), one group per function under `/<project>/<env>/saga/`, `/<project>/<env>/saga/api-access`,
`/<project>/<env>/saga/domain-events` (every `OrderCompleted`/`OrderFailed`). Function logs are
JSON: `{"event": "charged", "orderId": ..., "status": ...}`.

```
# Why did orders fail today?
fields detail.orderId, detail.reason, detail.total | filter detail.outcome = "FAILED" | stats count() by detail.reason

# Payment replays (a retry that found the recorded outcome): should be rare
fields @timestamp, message.orderId | filter message.event = "replayed" | sort @timestamp desc
```

**Traces.** X-Ray joins the API Gateway segment, the Step Functions execution (one subsegment per
state) and each Lambda invocation into one trace per order, so a slow provider shows up as a wide
`ChargePayment` bar.

**Dashboard.** `<project>-<env>-order-saga`: API requests/errors/latency, sagas by outcome,
duration p50/p99, step invocations and errors per function, projector iterator age and errors,
write units of write vs read model, DLQ and approval queue depth, orders completed vs failed per
hour, and a table of the latest failed orders with reasons.

## Deployment

Prerequisites:

* AWS CLI v2 with permissions to create the resources (admin in a sandbox account is simplest).
* Any Region with Step Functions, DynamoDB Streams and API Gateway (all commercial Regions).
* To call the API with IAM auth from a shell: `pip install awscurl`, or use
  `aws apigateway test-invoke-method` as the Validation section does.

Stack order and what each layer creates:

| Layer | Stack suffix | Creates | Typical time |
|---|---|---|---|
| `00-data.yaml` | `-00-data` | KMS key, SNS topic, event bus + archive, 5 DynamoDB tables (Orders streamed, OrderSummary with 2 GSIs) | 3 min |
| `10-saga.yaml` | `-10-saga` | 7 log groups, approval queue, 3 service roles, 5 functions, orchestrator role, state machine, API role, REST API (model, validator, 3 methods, deployment, stage) | 3 min |
| `20-cqrs-projection.yaml` | `-20-cqrs-projection` | Projector function + role + log group, DLQ, event source mapping | 1 min |
| `30-observability.yaml` | `-30-observability` | Domain-events log group + resource policy + rule + metric filters, 13 alarms, composite alarm, dashboard | 2 min |

Deploy dev with defaults:

```bash
export AWS_REGION=us-east-1
export PROJECT_NAME=saga-demo            # distinct per pattern: exports collide within one account/Region
scripts/deploy-pattern.sh patterns/11-saga-orchestration-cqrs dev
```

Deploy prod (edit `parameters/prod/*.json`: alarm e-mail, approval threshold, throttles), or one layer:

```bash
scripts/deploy-pattern.sh patterns/11-saga-orchestration-cqrs prod
ONLY=10-saga scripts/deploy-pattern.sh patterns/11-saga-orchestration-cqrs dev ApprovalThreshold=100
```

Notes:

* `ApiAuthorization=NONE` makes the API public; keep `AWS_IAM` unless you are testing from a
  throwaway account for an hour.
* `AWS::ApiGateway::Account` is a per-account/Region singleton; if another stack (for example
  [pattern 02](../02-serverless-web-app/)) already sets it, remove the resource and the `DependsOn`.
* After changing API methods, rename `ApiDeployment` (for example `ApiDeployment2`) or the stage
  keeps serving the old deployment.
* Two patterns with the same `PROJECT_NAME` collide on exports (`-KmsKeyArn`, `-StateMachineArn`, ...).

## Validation

Functional: submit an order, watch it complete, read both views.

```bash
P=saga-demo; E=dev
API=$(aws cloudformation describe-stacks --stack-name $P-$E-saga-orchestration-cqrs-10-saga \
  --query "Stacks[0].Outputs[?OutputKey=='ApiId'].OutputValue" --output text)
ORDERS=$(aws apigateway get-resources --rest-api-id $API --query "items[?path=='/orders'].id" --output text)
ORDER=$(aws apigateway get-resources --rest-api-id $API --query "items[?path=='/orders/{orderId}'].id" --output text)
EXEC=$(aws apigateway get-resources --rest-api-id $API --query "items[?path=='/orders/{orderId}/execution'].id" --output text)
post() { aws apigateway test-invoke-method --rest-api-id $API --resource-id $ORDERS --http-method POST --body "$1" --query '[status,body]' --output text; }
get()  { aws apigateway test-invoke-method --rest-api-id $API --resource-id $ORDER --http-method GET --path-with-query-string "/orders/$1" --query '[status,body]' --output text; }
# (test-invoke-method bypasses IAM auth; with awscurl: awscurl --service execute-api -X POST -d '...' $URL/orders)

# 1. Happy path: 202, then COMPLETED with a 4-step timeline within a few seconds
post '{"orderId":"o-1001","customerId":"cust-1","total":59.98,"items":[{"sku":"BOOK-1","quantity":2}]}'
sleep 5; get o-1001
aws apigateway test-invoke-method --rest-api-id $API --resource-id $EXEC --http-method GET \
  --path-with-query-string /orders/o-1001/execution --query body --output text          # executionStatus SUCCEEDED

# 2. Idempotency: the same order again is refused by Step Functions itself
post '{"orderId":"o-1001","customerId":"cust-1","total":59.98,"items":[{"sku":"BOOK-1","quantity":2}]}'   # 409

# 3. Validation at the edge: negative total never reaches the saga
post '{"orderId":"o-bad","customerId":"cust-1","total":-1,"items":[]}'                                     # 400

# 4. The write model vs the read model
aws dynamodb get-item --table-name $P-$E-orders --key '{"orderId":{"S":"o-1001"}}' --query Item.status.S
aws dynamodb get-item --table-name $P-$E-inventory --key '{"pk":{"S":"SKU#BOOK-1"}}' --query Item.available.N   # 98
```

Failure injection (game day; do these in dev first):

```bash
# 1. Declined card: ReserveInventory succeeded, ChargePayment raises PaymentDeclined, RefundPayment is a
#    no-op, ReleaseInventory returns the 2 units, the order ends FAILED with reason PaymentDeclined, the
#    execution ends SUCCEEDED (SagaCompensated) and OrderFailed is on the bus. No alarm: this is business as usual.
post '{"orderId":"o-1002","customerId":"cust-1","total":59.98,"simulate":"payment-failure","items":[{"sku":"BOOK-1","quantity":2}]}'
sleep 6; get o-1002                                                                                   # status FAILED, reason PaymentDeclined
aws dynamodb get-item --table-name $P-$E-inventory --key '{"pk":{"S":"SKU#BOOK-1"}}' --query Item.available.N   # back to 98

# 2. Carrier down: payment was CHARGED, so the compensation chain refunds it, then releases stock.
post '{"orderId":"o-1003","customerId":"cust-1","total":20,"simulate":"shipment-failure","items":[{"sku":"BOOK-1","quantity":1}]}'
sleep 20; get o-1003                                                                                  # FAILED, reason CarrierUnavailable
aws dynamodb get-item --table-name $P-$E-payments --key '{"paymentId":{"S":"o-1003"}}' --query Item.status.S    # REFUNDED

# 3. Out of stock: 500 > 100 available, nothing to compensate, still a clean FAILED.
post '{"orderId":"o-1004","customerId":"cust-1","total":5000,"items":[{"sku":"BOOK-2","quantity":500}]}'

# 4. Human approval: total 2500 > 1000 parks a task token; approve it (or reject with send-task-failure).
post '{"orderId":"o-1005","customerId":"cust-1","total":2500,"items":[{"sku":"BOOK-1","quantity":5}]}'
sleep 3; MSG=$(aws sqs receive-message --queue-url $(aws sqs get-queue-url --queue-name $P-$E-order-approvals --query QueueUrl --output text) --query 'Messages[0].Body' --output text)
TOKEN=$(echo "$MSG" | python3 -c 'import json,sys; print(json.load(sys.stdin)["taskToken"])')
aws stepfunctions send-task-success --task-token "$TOKEN" --task-output '{"approvedBy":"game-day"}'
sleep 5; get o-1005                                                                                   # COMPLETED (rejecting: --error ApprovalRejected)

# 5. Poison projection: the order completes (write model is fine) but the projector fails on this customer,
#    bisects, retries, dead-letters. GET stays 404, projector-errors then projector-dlq-not-empty alarm.
post '{"orderId":"o-1006","customerId":"cust-poison","total":10,"items":[{"sku":"BOOK-1","quantity":1}]}'
sleep 60; get o-1006; aws sqs get-queue-attributes --queue-url $(aws sqs get-queue-url --queue-name $P-$E-order-projector-dlq --query QueueUrl --output text) --attribute-names ApproximateNumberOfMessages

# 6. Compensation failure: deny the inventory role its table, then fail a payment. ReleaseInventory retries
#    8 times (~13 min), AlertOperators e-mails on-call, the execution ends FAILED (SagaInconsistent) and
#    saga-executions-failed plus the composite alarm fire. Remove the deny afterwards and re-run ReleaseInventory
#    by hand (aws lambda invoke) to finish the compensation.
aws iam put-role-policy --role-name $P-$E-inventory-service --policy-name deny-table --policy-document \
  '{"Version":"2012-10-17","Statement":[{"Effect":"Deny","Action":"dynamodb:*","Resource":"*"}]}'
post '{"orderId":"o-1007","customerId":"cust-1","total":20,"simulate":"payment-failure","items":[{"sku":"BOOK-1","quantity":1}]}'
aws iam delete-role-policy --role-name $P-$E-inventory-service --policy-name deny-table   # after the alert
```

Expected observations: tests 1-4 never trip the composite alarm (business outcomes are successful
executions); test 5 trips the projector alarms while the saga alarms stay OK, which is the CQRS
decoupling in action; test 6 trips `saga-compensation-errors`, then `saga-executions-failed` and the
composite alarm, and the SNS message contains the full state for reconciliation.

## Cleanup

```bash
P=saga-demo; E=dev
aws sqs purge-queue --queue-url $(aws sqs get-queue-url --queue-name $P-$E-order-approvals --query QueueUrl --output text) 2>/dev/null || true
scripts/destroy-pattern.sh patterns/11-saga-orchestration-cqrs dev
```

Running executions (orders waiting for approval) are stopped when the state machine is deleted. In
prod the KMS key (30-day pending deletion) and the four retained service tables stay behind by
design; the read model is deleted (it is derived data).

## Variations and related patterns

* **Choreography instead of orchestration:** each service subscribes to the previous event on the
  bus and publishes its own; see [event-driven architecture](../06-event-driven-architecture/). Mix
  both: orchestrate the core saga, choreograph the downstream reactions (this pattern already does).
* **Express workflow** for high-volume sagas without human steps: change `StateMachineType` to
  `EXPRESS`, drop the task-token state, call `StartSyncExecution` from the API for a synchronous
  200 with the result, and make every step idempotent (at-least-once semantics).
* **Event sourcing:** instead of updating the Orders row in place, append every event
  (`OrderPlaced`, `StockReserved`, `PaymentCharged`, ...) as an item and derive state by replaying
  them. The projector then is one of many read models over the event log, and the event archive
  becomes the source of truth. DynamoDB Streams and the read model here are the first step.
* **OpenSearch read model:** point a second stream consumer at Amazon OpenSearch Service for
  free-text search over orders (customer name, SKU, address) while DynamoDB keeps the key lookups.
* **Outbox pattern:** when a service must both write its table and publish an event, write both in
  one DynamoDB transaction and let a stream consumer publish; the saga sidesteps this because the
  orchestrator publishes.
* **More steps, more compensations:** `CreateShipment` is last here, so it has no compensation. If
  you add a step after it (loyalty points, invoice), add `CancelShipment` to the chain first; every
  step with a side effect that is not last needs an idempotent inverse.
* **Containers instead of Lambda steps:** steps as ECS services with Service Connect
  ([microservices on ECS Fargate](../03-microservices-ecs-fargate/)) called through
  `ecs:runTask.sync` or HTTP tasks; the saga does not change.
* **Cognito or WAF on the API:** see [serverless web app](../02-serverless-web-app/) for both.
* **Multi-Region:** DynamoDB global tables for the service tables and Route 53 failover for the API,
  with executions that started in the failed Region reconciled by hand ([DR: warm standby](../14-dr-warm-standby/)).
* Background: [messaging and integration decision guide](../../docs/decision-guides/messaging-integration.md),
  [reliability pillar](../../docs/well-architected/reliability.md).

## Real-world examples

* **Retail / e-commerce:** checkout as a saga (reserve, pay, allocate warehouse, book carrier), with
  fraud review as the human-approval step for high-value baskets; the read model powers "my orders"
  and the customer-service console.
* **Banking / financial services:** money transfer between two ledgers plus a sanctions check:
  debit, screen (task token to a compliance queue), credit, with reversal as compensation; the
  execution history is the audit trail regulators ask for.
* **Travel:** trip booking across flight, hotel and car providers, each with its own cancellation
  API as compensation and different timeouts; partial success (flight booked, hotel failed) is
  exactly the case sagas were invented for.
* **Insurance:** policy issuance (underwriting rules, payment, document generation, notification),
  where document generation cannot be undone and therefore runs after every reversible step.
* **Telco:** number porting and SIM activation across billing, network provisioning and CRM, with
  manual approval for fraud-flagged requests and a read model for the retail app's "activation
  status" screen.

## References

* [AWS Step Functions: Standard vs Express workflows](https://docs.aws.amazon.com/step-functions/latest/dg/concepts-standard-vs-express.html)
* [Step Functions: error handling, Retry and Catch](https://docs.aws.amazon.com/step-functions/latest/dg/concepts-error-handling.html)
* [Step Functions: wait for a callback with the task token](https://docs.aws.amazon.com/step-functions/latest/dg/connect-to-resource.html#connect-wait-token)
* [Step Functions: DynamoDB, SQS, SNS and EventBridge service integrations](https://docs.aws.amazon.com/step-functions/latest/dg/connect-supported-services.html)
* [Step Functions: execution names and idempotency](https://docs.aws.amazon.com/step-functions/latest/dg/concepts-state-machine-executions.html)
* [API Gateway: setting up REST API integrations with AWS services](https://docs.aws.amazon.com/apigateway/latest/developerguide/setup-integration.html)
* [API Gateway: mapping template transformations and $context.responseOverride](https://docs.aws.amazon.com/apigateway/latest/developerguide/apigateway-override-request-response-parameters.html)
* [DynamoDB: condition expressions and transactions](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/transaction-apis.html)
* [DynamoDB Streams and Lambda: event source mappings, bisect, partial batch responses](https://docs.aws.amazon.com/lambda/latest/dg/with-ddb.html)
* [EventBridge: custom event buses and archives](https://docs.aws.amazon.com/eventbridge/latest/userguide/eb-archive.html)
* [Saga pattern (AWS Prescriptive Guidance)](https://docs.aws.amazon.com/prescriptive-guidance/latest/cloud-design-patterns/saga.html)
* [CQRS pattern (AWS Prescriptive Guidance)](https://docs.aws.amazon.com/prescriptive-guidance/latest/cloud-design-patterns/cqrs.html)
* [Event sourcing pattern (AWS Prescriptive Guidance)](https://docs.aws.amazon.com/prescriptive-guidance/latest/cloud-design-patterns/event-sourcing.html)
* [Transactional outbox pattern (AWS Prescriptive Guidance)](https://docs.aws.amazon.com/prescriptive-guidance/latest/cloud-design-patterns/transactional-outbox.html)
* [Making retries safe with idempotent APIs (Amazon Builders' Library)](https://aws.amazon.com/builders-library/making-retries-safe-with-idempotent-APIs/)
