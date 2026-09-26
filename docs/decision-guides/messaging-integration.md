# Decision guide: messaging and integration

`Related patterns: 06, 07, 08, 11` · `Related pillars: Reliability, Performance Efficiency, Sustainability`

This guide compares the AWS services that move messages and events between components: Amazon SQS,
Amazon SNS, Amazon EventBridge, Amazon Kinesis Data Streams, Amazon MSK, AWS Step Functions and
Amazon MQ. It explains the vocabulary (queue versus topic versus bus versus stream), compares the
services on the dimensions that matter (ordering, fan-out, retention, replay, throughput, consumers,
filtering, cost) and ends with a decision tree.

## 1. Why decouple at all

In a synchronous call chain, if the consumer is slow or down, the producer fails too, and a traffic
spike at the front becomes an overload at the back. Putting a queue or an event bus between producer
and consumer changes the failure mode: the producer hands off the message and moves on; the message
waits safely until a consumer is ready; consumers scale on their own schedule; a peak becomes a backlog
that drains rather than an outage. This is the foundation of elastic scalability and the reason almost
every pattern in this repository has a queue or an event bus somewhere.

The vocabulary:

* A **queue** holds messages until exactly one consumer processes each one (point-to-point). SQS.
* A **topic** pushes each message to every subscriber (publish/subscribe, fan-out). SNS.
* An **event bus** routes events to targets by matching rules against the event's content, across
  services and even SaaS providers. EventBridge.
* A **stream** is an ordered, durable log that many consumers read independently at their own
  position and can replay. Kinesis Data Streams, MSK (Apache Kafka).
* An **orchestrator** coordinates a multi-step workflow with state, retries, branching and timeouts.
  Step Functions.
* A **message broker** speaks standard protocols (AMQP, MQTT, JMS, STOMP) for applications that
  already use them. Amazon MQ (ActiveMQ, RabbitMQ).

## 2. The services

**Amazon SQS** is a fully managed queue. Standard queues offer nearly unlimited throughput, at-least-once
delivery and best-effort ordering; FIFO queues guarantee exactly-once processing and strict ordering
per message group at up to 300 messages per second per group (3,000 with batching, higher with
high-throughput mode). Key settings: visibility timeout (how long a message is hidden while a consumer
works on it; set it to about six times the consumer's timeout when using Lambda), message retention
(up to 14 days), dead-letter queue with `maxReceiveCount`, long polling, delay queues. Consumers pull.
Pattern: [queue-based load leveling](../../patterns/07-queue-based-load-leveling/).

**Amazon SNS** is a fully managed pub/sub topic. Publishers send a message once; SNS pushes it to all
subscribers: SQS queues, Lambda functions, HTTP endpoints, e-mail, SMS, mobile push, Kinesis Data
Firehose. Subscription filter policies select messages by attributes or payload. FIFO topics preserve
order into FIFO queues. There is no retention: if there is no subscriber, the message is gone, which is
why the canonical pattern is SNS fanning out to several SQS queues, one per consumer. Pattern:
[event-driven architecture](../../patterns/06-event-driven-architecture/).

**Amazon EventBridge** is a serverless event bus. Events are JSON; rules match on any field and route
to over twenty target types (Lambda, SQS, SNS, Step Functions, ECS tasks, API destinations for external
HTTP APIs, other buses in other accounts). It receives AWS service events automatically (S3 object
created, EC2 state change, GuardDuty finding), SaaS partner events, and your own custom events. Extras:
schema registry, archive and replay, EventBridge Pipes (point-to-point with filtering and enrichment),
EventBridge Scheduler (cron and one-time schedules at scale). Throughput is lower than a stream and
latency is around half a second, so it is for events, not for high-volume data. Pattern:
[event-driven architecture](../../patterns/06-event-driven-architecture/).

**Amazon Kinesis Data Streams** is a managed, ordered, replayable stream. Data is written to shards;
each shard gives 1 MB/s or 1,000 records/s in and 2 MB/s out (per consumer with enhanced fan-out);
records are retained 24 hours by default, up to 365 days. Consumers (Lambda, KCL applications, Managed
Service for Apache Flink, Firehose) track their own position and can re-read. On-demand mode scales
shards automatically. Best for clickstreams, logs, IoT telemetry and change data capture where order
per key and replay matter. Pattern: [real-time streaming](../../patterns/08-real-time-streaming/).

**Amazon MSK** is managed Apache Kafka (and MSK Serverless). Same concepts as Kinesis (topics,
partitions, consumer groups, retention, replay) with the Kafka protocol, ecosystem (Kafka Connect,
Schema Registry, Flink, Debezium) and no hard per-partition throughput ceiling beyond broker capacity.
Choose it when the team or the vendor software already speaks Kafka, when you need very long retention
or compacted topics, or when you need Kafka-specific features (transactions, exactly-once semantics
across topics). It is more to operate than Kinesis, even in Serverless mode.

**AWS Step Functions** is a serverless workflow orchestrator. You define a state machine (Amazon
States Language) with tasks, choices, parallel branches, map over collections, wait states, retries
and catch blocks; Step Functions executes it, keeps the state, and shows every execution visually.
Standard workflows run up to a year with exactly-once semantics; Express workflows run up to five
minutes at high volume and lower cost. Use it for sagas, approval flows, ETL coordination and any
process where "what step are we on?" matters. Pattern:
[saga orchestration and CQRS](../../patterns/11-saga-orchestration-cqrs/).

**Amazon MQ** is a managed message broker for Apache ActiveMQ and RabbitMQ. It exists for applications
that already use JMS, AMQP, MQTT, OpenWire or STOMP and cannot be changed quickly. For new
applications prefer SQS/SNS/EventBridge: they scale without brokers and cost less to operate.

## 3. Comparison table

| Dimension | SQS Standard | SQS FIFO | SNS | EventBridge | Kinesis Data Streams | MSK (Kafka) | Step Functions | Amazon MQ |
|---|---|---|---|---|---|---|---|---|
| Model | Queue | Queue | Topic (push) | Bus with rules | Stream (log) | Stream (log) | Workflow | Broker (queues and topics) |
| Ordering | Best effort | Strict per message group | None (FIFO topics per group) | None guaranteed | Per shard (per partition key) | Per partition | Sequential by definition | Per queue |
| Delivery | At least once | Exactly-once processing | At least once per subscriber | At least once | At least once | At least once (exactly-once with transactions) | Exactly-once (Standard) | At least once |
| Fan-out | No (one consumer per message) | No | Yes, up to millions of subscribers | Yes, up to 5 targets per rule, many rules | Yes, many consumers read independently (enhanced fan-out: 20 registered) | Yes, consumer groups | Not applicable | Topics yes |
| Retention | Up to 14 days | Up to 14 days | None (delivery retries only) | None on bus; archive optional | 24 h default, up to 365 days | Configurable, unlimited with tiered storage | Execution history 90 days | Until consumed |
| Replay | No (once deleted, gone) | No | No | Yes, from archive | Yes, within retention | Yes, within retention | Redrive from failure (Standard) | No |
| Throughput | Nearly unlimited | 300 msg/s per group; 3,000 with batching; higher with high-throughput mode | Very high | Default quotas in the thousands of events/s per Region, raisable | 1 MB/s in, 2 MB/s out per shard; on-demand scales | Broker-bound; very high | Standard: 2,000 starts/s and rate limits; Express: 100,000+/s | Broker-bound |
| Consumers | Pull (long polling), Lambda event source | Pull, Lambda | Push to endpoints | Push to targets | Pull (KCL, Lambda, Flink, Firehose) | Pull (Kafka clients, Lambda, Connect) | Service integrations | Protocol clients |
| Filtering | None (consumer decides) | None | Subscription filter policies | Content-based rules on any field | Consumer-side | Consumer-side (or Flink) | Choice states | Selectors (JMS) |
| Typical latency | ms to tens of ms | ms to tens of ms | ms | around 500 ms | 200 ms to seconds (70 ms with enhanced fan-out) | ms | ms per state | ms |
| Payload | 256 KB (1 MB with extended client) | 256 KB | 256 KB | 256 KB | 1 MB per record | 1 MB default, configurable | 256 KB state | Configurable |
| Cost basis | Per million requests | Per million requests (slightly more) | Per million publishes and deliveries | Per million custom events; AWS events free | Per shard-hour and PUT payload unit, or on-demand per GB | Per broker-hour and storage, or Serverless per cluster-hour and GB | Per state transition (Standard) or per request and duration (Express) | Per broker-hour and storage |
| Best for | Work queues, buffering, load leveling | Ordered processing per entity, deduplication | Fan-out notifications, alarms | Choreography between services, SaaS integration, scheduling | Real-time analytics, log and clickstream ingestion, CDC | Kafka ecosystems, very long retention | Sagas, multi-step processes, human approval | Legacy protocol compatibility |

## 4. Common compositions

| Need | Composition | Why |
|---|---|---|
| One event, several independent consumers, each with its own retries | SNS topic (or EventBridge rule) fanning out to one SQS queue per consumer | Each consumer gets buffering, a DLQ and independent scaling; SNS alone has no retention. |
| Order processing where events for one order must be in sequence | SQS FIFO with `MessageGroupId = orderId`, or Kinesis with `PartitionKey = orderId` | Per-key ordering without serialising everything. |
| Buffer a spike for a slow backend | Producer to SQS Standard; consumers in an Auto Scaling group scaled on backlog per instance | Classic load leveling; see [pattern 07](../../patterns/07-queue-based-load-leveling/). |
| Distributed transaction across services | Step Functions saga with compensating steps; services publish domain events to EventBridge | Orchestrator holds the state and runs compensation; see [pattern 11](../../patterns/11-saga-orchestration-cqrs/). |
| Clickstream or IoT at scale to a lake | Producers to Kinesis Data Streams; Firehose to S3 in Parquet; Flink for real-time aggregates | Ordered, replayable ingestion; see [pattern 08](../../patterns/08-real-time-streaming/) and the [clickstream playbook](../playbooks/clickstream-analytics.md). |
| React to changes in a database | DynamoDB Streams or Kinesis (or Debezium on MSK) to Lambda or EventBridge Pipes | Change data capture without dual writes. |
| Cross-account, cross-team event sharing | EventBridge bus per account with rules forwarding to a central bus | Loose coupling with schema registry and access policies. |
| Scheduled and delayed work | EventBridge Scheduler; SQS delay queues for short delays | Millions of schedules without cron hosts. |
| Poison messages | Every SQS consumer gets a DLQ with `maxReceiveCount` 3-5 and an alarm on DLQ depth | Isolates failures; enables redrive after a fix. |

## 5. Design rules that apply everywhere

1. **Idempotent consumers.** Every service here delivers at least once (or effectively once with
   caveats). Store a processed-message id (DynamoDB conditional put with TTL) or make the operation
   naturally idempotent.
2. **Dead-letter queues and alarms.** A message that fails repeatedly must leave the main path. Alarm
   on DLQ depth greater than zero; build a redrive procedure.
3. **Visibility timeout and retries sized together.** For SQS with Lambda, visibility timeout of at
   least six times the function timeout; for other consumers, longer than the worst-case processing
   time plus a margin.
4. **Backpressure.** Scale consumers on backlog per consumer (queue depth divided by consumer count),
   not on CPU. Cap producer rate at the entry point with API Gateway throttling if consumers cannot
   keep up.
5. **Schema discipline.** Version events; add fields, never repurpose them; keep a schema registry
   (EventBridge Schema Registry or AWS Glue Schema Registry for Kafka/Kinesis).
6. **Encrypt and restrict.** SSE with a KMS key on every queue, topic and stream; resource policies
   that name the producer and consumer roles.
7. **Observe the pipeline.** Age of oldest message (`ApproximateAgeOfOldestMessage`), iterator age
   (`GetRecords.IteratorAgeMilliseconds`), failed invocations, DLQ depth and Step Functions
   `ExecutionsFailed` are the metrics that page.

## 6. Decision tree

```mermaid
flowchart TD
    A[What are you connecting?] --> B{Coordinating a multi-step process with state, retries and compensation?}
    B -->|Yes| SF[Step Functions]
    B -->|No| C{Existing application speaking AMQP, MQTT, JMS or STOMP that cannot change?}
    C -->|Yes| MQ[Amazon MQ]
    C -->|No| D{High-volume ordered data that several consumers read and replay?}
    D -->|Yes| E{Team or tooling already on Kafka, or retention beyond a year, or Kafka-only features?}
    E -->|Yes| MSK[Amazon MSK]
    E -->|No| KDS[Kinesis Data Streams]
    D -->|No| F{Routing events by content to many targets, AWS or SaaS events, scheduling?}
    F -->|Yes| EB[EventBridge, with SQS in front of each consumer that needs buffering]
    F -->|No| G{One message to many subscribers?}
    G -->|Yes| SNS[SNS fanning out to SQS queues]
    G -->|No| H{Strict ordering or deduplication per entity required?}
    H -->|Yes| FIFO[SQS FIFO with MessageGroupId]
    H -->|No| STD[SQS Standard]
```

## 7. Common mistakes

* Using SNS without SQS behind it and losing messages when the subscriber is down.
* Choosing Kinesis for a work queue: shards are the wrong unit, and one slow record blocks the shard.
* Choosing SQS for analytics ingestion: no replay, no ordering, and each consumer needs its own copy.
* FIFO queues with a single message group id, which serialises everything to 300 messages per second.
* Consumers without idempotency, then "we lost money on duplicate payments" after a retry.
* No dead-letter queue, so a malformed message is retried forever and blocks real work.
* EventBridge rules with `"source": [{"prefix": ""}]` catching everything and invoking Lambda for each.
* Kafka on EC2 because "we know it", operated by nobody, unpatched for two years.
* Step Functions Standard for millions of short executions (Express is far cheaper), or Express for
  workflows longer than five minutes.
* Large payloads in messages instead of a pointer to S3 (claim-check pattern).

## 8. Related material

* Patterns: [06 event-driven architecture](../../patterns/06-event-driven-architecture/),
  [07 queue-based load leveling](../../patterns/07-queue-based-load-leveling/),
  [08 real-time streaming](../../patterns/08-real-time-streaming/),
  [11 saga orchestration and CQRS](../../patterns/11-saga-orchestration-cqrs/).
* Playbooks: [clickstream analytics](../playbooks/clickstream-analytics.md),
  [delayed ETL reports](../playbooks/delayed-etl-reports.md).
* Pillar: [reliability](../well-architected/reliability.md) (REL 4, REL 5).
* [Glossary](../glossary.md): backpressure, DLQ, idempotency, saga, CQRS, event sourcing, CDC.

## References

* [Choosing an AWS messaging service](https://docs.aws.amazon.com/decision-guides/latest/messaging-on-aws-how-to-choose/choosing-aws-messaging-service.html)
* [Amazon SQS developer guide](https://docs.aws.amazon.com/AWSSimpleQueueService/latest/SQSDeveloperGuide/welcome.html)
* [SQS FIFO queues](https://docs.aws.amazon.com/AWSSimpleQueueService/latest/SQSDeveloperGuide/sqs-fifo-queues.html)
* [SQS dead-letter queues](https://docs.aws.amazon.com/AWSSimpleQueueService/latest/SQSDeveloperGuide/sqs-dead-letter-queues.html)
* [Amazon SNS developer guide](https://docs.aws.amazon.com/sns/latest/dg/welcome.html)
* [SNS message filtering](https://docs.aws.amazon.com/sns/latest/dg/sns-message-filtering.html)
* [Amazon EventBridge user guide](https://docs.aws.amazon.com/eventbridge/latest/userguide/eb-what-is.html)
* [EventBridge archive and replay](https://docs.aws.amazon.com/eventbridge/latest/userguide/eb-archive.html)
* [EventBridge Pipes](https://docs.aws.amazon.com/eventbridge/latest/userguide/eb-pipes.html)
* [Amazon Kinesis Data Streams developer guide](https://docs.aws.amazon.com/streams/latest/dev/introduction.html)
* [Kinesis Data Streams quotas and limits](https://docs.aws.amazon.com/streams/latest/dev/service-sizes-and-limits.html)
* [Amazon MSK developer guide](https://docs.aws.amazon.com/msk/latest/developerguide/what-is-msk.html)
* [AWS Step Functions developer guide](https://docs.aws.amazon.com/step-functions/latest/dg/welcome.html)
* [Step Functions Standard vs Express workflows](https://docs.aws.amazon.com/step-functions/latest/dg/concepts-standard-vs-express.html)
* [Amazon MQ developer guide](https://docs.aws.amazon.com/amazon-mq/latest/developer-guide/welcome.html)
* [Lambda with SQS: scaling and visibility timeout](https://docs.aws.amazon.com/lambda/latest/dg/with-sqs.html)
