# 26. Strangler fig migration (monolith to serverless behind one ALB)

`Pillars: Reliability · Operational Excellence · Cost Optimization` · `Complexity: high` · `Cost tier: $$ (dev ≈ USD 160/month, prod ≈ USD 480/month while DMS runs)`

A migration pattern rather than a runtime pattern: a legacy monolith (nginx on EC2 in an Auto
Scaling group, RDS for MySQL) and its replacement (a Lambda function in an ALB Lambda target group,
DynamoDB) live behind the same internet-facing Application Load Balancer. Listener rules move one
route at a time from the old process to the new one, by weight and with stickiness, while AWS DMS
copies and then continuously replicates the data. Rolling back is a parameter change; when the last
route has moved, the monolith is deleted and the load balancer, alarms and dashboard stay.

## TL;DR

* One ALB is the facade. Its default action still forwards everything to the monolith; layer 30
  adds rules in front of it: priority 50 sends `/api/orders*` with `X-Canary: true` to the new
  service, priority 100 splits `/api/orders*` 90/10 (dev) or 100/0 (prod) between the two target
  groups with a sticky `AWSALBTG` cookie, priority 200 pins `/api/customers*` to the monolith.
* The first extracted capability is orders: a Python 3.12 arm64 Lambda function as an ALB target,
  backed by a single-table DynamoDB design (`PK=ORDER#<id>`, `SK=META`, GSI `byCustomer`). Every
  response says who answered (`X-Served-By` header, `source` field).
* Data follows the code: a DMS full load copies `legacy.orders`, then change data capture from the
  MySQL binary log keeps it current (`origin=legacy-cdc` items). The monolith owns writes until the
  `orders-write-to-new-service` AppConfig flag flips; an EventBridge bus records every migration event.
* Observability is side by side: the same ALB metrics for both target groups, a metric-math
  divergence alarm (new-service 5xx rate minus legacy 5xx rate), DMS CDC latency alarms and one
  composite `<project>-<env>-CUTOVER-UNHEALTHY` alarm to page on.
* Rollback: `ONLY=30-routing-cutover scripts/deploy-pattern.sh patterns/26-strangler-fig-migration
  <env> LegacyWeight=100 NewWeight=0`. Traffic moves on the next request; nothing is redeployed.
  Six CloudFormation layers (`00-network` to `50-observability`); `prod` adds Multi-AZ RDS and DMS,
  per-AZ NAT gateways, a 30-minute AppConfig roll-out with bake time and retained data stores.

## Problem and context

A team owns a monolith that still makes money and still changes every week: an order-management
application, a billing engine, the back office of a marketplace. Everybody agrees it should become
smaller services on managed infrastructure; nobody agrees on how to get there without a freeze. The
obvious plan, rewrite it in a new stack and switch over on a Saturday night, has a poor track record:
the rewrite chases a moving target for a year, feature parity is never quite reached, the big-bang
cutover has no partial rollback, and the data migration is a one-shot script never run at production
volume.

Martin Fowler named the alternative after the strangler fig, a plant that germinates in the canopy
of a host tree, sends roots down around its trunk and stands on its own once the host has rotted
away. The new system grows around the old one, capability by capability, taking over one entry point
at a time, until the old system receives no traffic and can be removed. The monolith is never frozen;
it simply gets smaller, and every step is small enough to be reversed the same afternoon.

The pattern rests on three legs, and this repository builds all three:

1. **A routing facade.** Users must not notice which system answers. Here the facade is the ALB
   the monolith already sits behind; listener rules carve routes out of its default action, split
   them by weight, keep a user on one side for a session and let testers force the new side with a
   header. The facade is also the one place where both sides are measured with identical metrics.
2. **Incremental service extraction.** One capability at a time, starting with a clear boundary and
   moderate risk. Orders goes first; customers is deliberately pinned to the monolith so the second
   wave is already visible in the rule list.
3. **Data migration with change data capture, then decommission.** DMS does a full load, then
   streams every insert, update and delete from the MySQL binary log into DynamoDB while the
   monolith keeps owning writes. Once the new service owns reads and writes for a route, the CDC
   task stops and the monolith route is deleted; when the last route is gone, the Auto Scaling group
   and the database follow.

## When to use it / when not to use it

Use it when:

* A monolith with real traffic must be replaced or modernised and a freeze or big-bang cutover is
  not acceptable to the business.
* The monolith is reached over HTTP through a load balancer (or can be put behind one), so routes
  are a natural unit of extraction, and capabilities have identifiable boundaries in the URL space
  or the data model (orders, customers, invoices) even if the code is tangled.
* You want every step to have a measured rollback and the option of stopping half way with a
  stable, if hybrid, system. Data must move without stopping writes and CDC is acceptable.

Do not use it when:

* The monolith is being retired outright and its users move to a different product: a rehost or a
  plain cutover is simpler.
* There is no request/response entry point to route (a batch job, a desktop client speaking a
  binary protocol); strangle at the data or messaging layer instead, see
  [event-driven architecture](../06-event-driven-architecture/).
* One capability's reads and writes cannot be separated from the rest of the schema at all: fix the
  data model first, or the CDC target becomes a copy of the whole database.
* The team cannot run two systems at once; the pattern doubles dashboards, alarms and on-call
  knowledge for the duration of the migration.
* You only need to move the same application to new infrastructure with no code change: use
  [three-tier web application](../01-three-tier-web-app/) as the landing zone and the
  [migration sizing playbook](../../docs/playbooks/migration-sizing.md).

## Architecture

```mermaid
flowchart TB
    Users([Users and testers]) -->|HTTP :80| L[ALB HTTP listener<br/>the shared front door, layer 10]

    subgraph Rules["Listener rules, layer 30, evaluated by priority"]
        R50["50: /api/orders* AND X-Canary: true"]
        R100["100: /api/orders* weighted<br/>90/10 legacy/new, sticky AWSALBTG cookie 1 h"]
        R200["200: /api/customers* pinned to legacy"]
        RD["default action: everything else"]
    end
    L --> R50 & R100 & R200 & RD

    subgraph VPC["VPC 10.26.0.0/16, layer 00"]
        subgraph Legacy["Legacy monolith, layer 10"]
            TGL[LegacyTargetGroup<br/>instance targets, /legacy health check]
            ASG[AutoScalingGroup<br/>nginx on EC2, 1 dev / 2 prod, IMDSv2, SSM only]
            RDS[(DbInstance: RDS for MySQL 8.0<br/>row-based binlog, Multi-AZ in prod)]
            TGL --> ASG --> RDS
        end
        DMS[ReplicationInstance, layer 40<br/>DMS full load + CDC]
        RDS -->|binlog| DMS
    end

    subgraph New["New orders service, layer 20"]
        TGN[OrdersTargetGroup<br/>lambda target, /health every 35 s]
        FN[OrdersFunction<br/>Python 3.12 arm64, 512 MB, 10 s]
        DDB[(OrdersTable: DynamoDB on-demand<br/>PK ORDER#id, SK META, GSI byCustomer)]
        TGN --> FN --> DDB
    end
    DMS -->|PutItem origin=legacy-cdc| DDB

    R50 --> TGN
    R100 -->|weight 90| TGL
    R100 -->|weight 10| TGN
    R200 --> TGL
    RD --> TGL

    AC[AppConfig feature flags<br/>orders-read / orders-write / customers-read] -.->|extension, local cache| FN
    AC -.-> ASG
    EB[EventBridge MigrationEventBus<br/>archive + migration-events log group] -.- FN
    EB -.- ASG
    SSM[SSM parameters<br/>legacy-weight / new-weight] -.- R100

    subgraph Obs["Observability, layer 50"]
        AL[Paired alarms legacy vs new<br/>divergence metric math, DMS CDC latency]
        CA{{CUTOVER-UNHEALTHY<br/>composite alarm}}
        AL --> CA --> SNS[SNS AlarmTopic]
    end
```

The migration is a sequence of waves; every step forward and every rollback is a parameter change:

```mermaid
stateDiagram-v2
    direction LR
    state "Wave 0 shadow - weights 100/0, new service receives health checks only" as W0
    state "Wave 1 canary - testers send X-Canary true, DMS full load and CDC run" as W1
    state "Wave 2 ramp - 90/10, then 50/50, then 0/100, new sessions only" as W2
    state "Wave 3 pin - plain forward to the new service, write flag on" as W3
    state "Decommission - stop DMS, delete monolith route, scale ASG to 0" as W4
    [*] --> W0
    W0 --> W1: canary tests pass
    W1 --> W2: divergence alarm quiet
    W2 --> W3: CDC lag near zero, reconciliation clean
    W3 --> W4: last route moved
    W4 --> [*]
    W2 --> W0: rollback = NewWeight 0, effective on the next request
    W3 --> W2: rollback = redeploy layer 30 with weights
```

Prod starts in wave 0 (`parameters/prod/30-routing-cutover.json` sets 100/0) so the new service is
deployed, health-checked and alarmed before it sees a real request; dev starts in wave 2 at 90/10.

## Components

### Layer 00 - network (`00-network.yaml`)

| Resource | Purpose | Key settings |
|---|---|---|
| `Vpc`, `PublicSubnetA/B`, `PrivateAppSubnetA/B`, `PrivateDataSubnetA/B` | Three subnet tiers in two AZs shared by monolith, DMS and (if ever needed) the function | `VpcCidr` 10.26.0.0/16 split into six /24; data subnets have no internet route |
| `NatGatewayA`, `NatGatewayB` | Egress for instances and the DMS replication instance (DynamoDB, package repos) | one NAT in dev, one per AZ in prod (`IsProd`) |
| `S3GatewayEndpoint`, `SecretsManagerEndpoint`, `SsmEndpoint`, `SsmMessagesEndpoint`, `Ec2MessagesEndpoint`, `EndpointSecurityGroup` | Free path to S3 (AL2023 repositories); Secrets Manager and Session Manager without leaving the VPC, no SSH anywhere | gateway endpoint on app and data route tables; interface endpoints with private DNS, 443 from the VPC CIDR |
| `VpcFlowLog`, `FlowLogGroup`, `FlowLogRole` | Network audit trail | 30 days dev / 365 prod |

### Layer 10 - legacy monolith (`10-legacy-monolith.yaml`)

| Resource | Purpose | Key settings |
|---|---|---|
| `KmsKey`, `KmsKeyAlias` | One CMK for RDS storage, the RDS-managed secret, EBS, SNS, log groups, later DynamoDB and DMS | rotation on, `Retain`, alias `alias/<project>-<env>-strangler-fig` |
| `AlarmTopic`, `AlarmTopicPolicy`, `AppLogGroup` | Destination of every alarm in layer 50; nginx access/error and user-data logs of the instances | topic encrypted with the CMK, publish allowed to CloudWatch from this account; `/<project>/<env>/strangler-fig/monolith`, 30/365 days |
| `AlbSecurityGroup`, `InstanceSecurityGroup`, `DbSecurityGroup` (+ egress rules) | Tier chaining: internet → ALB :80/443 → instances :80 → MySQL :3306 | DB also accepts 3306 from the VPC CIDR for the DMS instance created later; DB egress denied |
| `Alb`, `HttpListener` | The shared facade; default action forwards to the monolith and is never edited | idle timeout 60 s, drop invalid header fields, deletion protection in prod, HTTP :80 (lab) |
| `LegacyTargetGroup` | Instance target group of the monolith | `/legacy` every 15 s, 3 unhealthy / 2 healthy, 30 s draining, `lb_cookie` stickiness 24 h |
| `LaunchTemplate`, `InstanceRole`, `InstanceProfile` | AL2023 x86_64 image from SSM, nginx stand-in answering JSON with `X-Served-By: monolith` | IMDSv2 required, encrypted gp3 root, Session Manager, read one secret |
| `AutoScalingGroup`, `CpuTargetTrackingPolicy` | The fleet being strangled; shrinks as routes leave | min 1 / max 4, `DesiredCapacity` 1 dev / 2 prod, ELB health checks, rolling update with `cfn-signal`, CPU 60 % |
| `DbInstance`, `DbSubnetGroup`, `DbParameterGroup`, `DbMonitoringRole` | System of record and DMS source | MySQL 8.0, `DbInstanceClass` db.t3.small/medium, Multi-AZ in prod, RDS-managed admin secret, `binlog_format=ROW`, `binlog_row_image=FULL`, `binlog_checksum=NONE`, backups 1/7 days, error + slowquery logs |

### Layer 20 - new service (`20-new-service.yaml`)

| Resource | Purpose | Key settings |
|---|---|---|
| `OrdersTable` | Single-table store of the orders capability | on-demand, `PK`/`SK`, GSI `byCustomer` (`GSI1PK`/`GSI1SK`), stream `NEW_AND_OLD_IMAGES`, PITR, CMK, deletion protection and `Retain` in prod |
| `OrdersFunction`, `OrdersFunctionRole`, `OrdersFunctionLogGroup` | `GET/POST /api/orders`, `GET /api/orders/{id}`, `/health`; writes `origin=new-service` | python3.12 arm64, `LambdaMemoryMb` 512, timeout 10 s, X-Ray active, optional `ReservedConcurrency`, least-privilege table/index/KMS access, outside the VPC |
| `OrdersFunctionAlbPermission`, `OrdersTargetGroup` | Lets Elastic Load Balancing invoke the function and registers it as the only target | `TargetType: lambda`, `/health` every 35 s, 2/2 thresholds, single-value headers |

### Layer 30 - routing cutover (`30-routing-cutover.yaml`)

| Resource | Purpose | Key settings |
|---|---|---|
| `OrdersCanaryHeaderRule` | Priority 50: testers and synthetic checks force the new service | `/api/orders`, `/api/orders/*` AND `CanaryHeaderName: CanaryHeaderValue` (`X-Canary: true`); `EnableCanaryHeaderRule` |
| `OrdersWeightedRule` | Priority 100: the strangler. Forward action with two weighted target groups | `LegacyWeight`/`NewWeight` (90/10 default, 100/0 prod), `TargetGroupStickinessConfig` for `StickinessDurationSeconds` (3600) |
| `CustomersLegacyRule` | Priority 200: `/api/customers*` pinned to the monolith, the next wave's placeholder | plain forward to `LegacyTargetGroup` |
| `AppConfigApplication`, `AppConfigEnvironment`, `FeatureFlagsProfile`, `FeatureFlagsVersion`, `LinearDeploymentStrategy`, `FeatureFlagsDeployment` | Fine-grained switches both processes consult: `orders-read-from-new-service` (on), `orders-write-to-new-service` (off), `customers-read-from-new-service` (off) | hosted `AWS.AppConfig.FeatureFlags` profile; linear 10 % steps, 20 min + 10 min bake in prod, 1 min in dev; stack waits for COMPLETE |
| `MigrationEventBus`, `MigrationEventBusPolicy`, `MigrationEventArchive`, `MigrationEventsToLogsRule`, `MigrationEventsLogGroup`, `MigrationEventsLogPolicy` | Audit trail of the migration: `order.created`, `cutover.weights-changed`, `dms.task-state` from either side or the CLI | source prefix `<project>.migration`, archive 30/365 days, copy of every event in `/<project>/<env>/strangler-fig/migration-events` |
| `LegacyWeightParameter`, `NewWeightParameter` | Published cutover state | `/<project>/<env>/migration/orders/legacy-weight` and `new-weight`, only changed by this stack |

### Layer 40 - database migration (`40-database-migration.yaml`)

| Resource | Purpose | Key settings |
|---|---|---|
| `DmsVpcRole`, `DmsCloudWatchLogsRole` | The two fixed-name account roles DMS insists on (`dms-vpc-role`, `dms-cloudwatch-logs-role`) | created only with `CreateDmsVpcRole`/`CreateDmsCloudWatchLogsRole=true` |
| `ReplicationSecurityGroup`, `ReplicationSubnetGroup`, `ReplicationInstance` | The DMS engine, in the private app subnets | egress only (3306 to the DB, 443 to AWS APIs), `ReplicationInstanceClass` dms.t3.medium, 50 GiB, Multi-AZ in prod, CMK, not public |
| `DmsSourceSecret`, `DmsSecretsAccessRole`, `SourceEndpoint` | MySQL source reading credentials from Secrets Manager | copy of the RDS secret plus host/port, regional `dms.<region>.amazonaws.com` principal, `SslMode: require`, 5 s binlog poll |
| `DmsDynamoDbRole`, `TargetEndpoint` | DynamoDB target through a service role | write access to `OrdersTable` and the two `awsdms_*_exceptions` control tables only |
| `ReplicationTask` | `full-load-and-cdc` of `SourceSchemaName.SourceTableName` (`legacy.orders`) with object mapping to the single-table keys | `TargetTablePrepMode: DO_NOTHING`, 4 parallel load threads / sub-tasks, commit rate 1000, limited LOB mode, data errors logged, table errors suspend, created stopped |
| `DmsEventsKey`, `DmsEventsTopic`, `DmsEventsTopicPolicy`, `DmsEventsRule`, `DmsEventsEmailSubscription` | Task and instance state changes (started, stopped, FAILED, failover) to a topic and optionally `AlarmEmail` | EventBridge rule on `aws.dms` scoped to this task and instance; `DeployDms=false` deploys an empty layer |

### Layer 50 - observability (`50-observability.yaml`)

| Resource | Purpose | Key settings |
|---|---|---|
| `LegacyTargetGroup5xxAlarm`, `NewServiceTargetGroup5xxAlarm`, `LegacyTargetGroupLatencyAlarm`, `NewServiceLatencyAlarm` | The same two metrics on both sides of the weighted rule | legacy > 10/min 3 of 5; new > 5/min 2 of 3 (a canary must fail fast); p99 > 1.5 s |
| `NewServiceUnhealthyHostAlarm`, `Alb5xxAlarm`, `OrdersFunctionErrorsAlarm`, `OrdersFunctionThrottlesAlarm`, `OrdersTableThrottlesAlarm` | The new path and the balancer itself | any unhealthy Lambda target, ELB 5xx > 10, function errors/throttles > 0, read + write throttles > 0 (metric math) |
| `MonolithCpuAlarm`, `DbCpuAlarm`, `DbFreeStorageAlarm` | The legacy side (diagnosis, not rollback) | CPU > 80 %, free storage < `DbFreeStorageThresholdBytes` (2 GiB) |
| `DmsCdcLatencySourceAlarm`, `DmsCdcLatencyTargetAlarm`, `DmsCpuAlarm` | Replication lag and engine pressure | `MonitorDms`, > `DmsCdcLatencyThresholdSeconds` (60) 3 of 3, CPU > 85 % |
| `MigrationDivergenceAlarm` | New-service 5xx % minus legacy 5xx % on the same route | > `NewServiceErrorRateDivergencePercent` (2 points) 3 of 5; quiet when both sides fail together |
| `CutoverUnhealthyAlarm` | The one to page on and roll back from | composite of new-service 5xx, unhealthy hosts, function errors, divergence, ALB 5xx |
| `Dashboard` | Read top to bottom: the split, the new service, the monolith, the replication | `<project>-<env>-strangler-fig`, DMS widgets empty when no task exists |

## Request and data flow

**(a) A normal user request during the ramp**

1. The client calls `GET http://<AlbDnsName>/api/orders`. Rule 50 does not match (no canary
   header); rule 100 matches the path.
2. No `AWSALBTG` cookie yet, so the ALB picks a target group by weight (90 % legacy, 10 % new in
   dev) and sets `AWSALBTG` for `StickinessDurationSeconds` (1 h).
3. Legacy side: a healthy instance (the target group's own `lb_cookie` keeps a user on one instance
   because the monolith holds sessions in memory) answers `X-Served-By: monolith`. New side: the ALB
   invokes `OrdersFunction` synchronously with the request as a JSON event; it scans or queries
   `OrdersTable` and answers `X-Served-By: new-service`.
4. Every later request in the session carries `AWSALBTG` and goes to the same target group, so a
   user never sees a legacy order list followed by a new-service order detail. Weight changes only
   affect new sessions; a ramp takes a session length to be fully visible.

**(b) A tester's request with `X-Canary: true`**

1. Rule 50 matches path and header and forwards straight to `OrdersTargetGroup`, whatever the
   weights are (including 100/0 in prod).
2. This is how the team, a CI job or a synthetic check exercises the new path with zero public
   exposure, and how Validation proves writes work.

**(c) A write during coexistence**

1. `POST /api/orders` follows the same rule as the reads: the side the rule (or the cookie) chose
   receives the write, as a MySQL row or as a DynamoDB item with `origin=new-service`.
2. That is the dual-write hazard: two systems of record, each missing the other's writes, with no
   transaction across them. The pattern keeps write ownership on one side at a time: while
   `orders-write-to-new-service` is off (the shipped flag document), the monolith owns writes and
   DMS replicates them one way, legacy → new, so the new service reads a complete copy.
3. When the flag flips (a new `FeatureFlagsVersion` rolled out with the linear strategy), the new
   service owns writes, the monolith's order code path forwards or refuses, and the CDC task is
   stopped so it cannot overwrite new-service items. The flag is the write switch; the listener
   weight only decides who answers.

**(d) DMS full load and CDC**

1. `ReplicationTask` is created stopped; the `StartTaskCommand` output starts it with
   `--start-replication-task-type start-replication`.
2. Full load reads `legacy.orders` in 4 parallel threads and writes one item per row through the
   object-mapping rule: `PK=ORDER#<order_id>`, `SK=META`, `GSI1PK=CUSTOMER#<customer_id>`,
   `GSI1SK=<created_at>`, string copies `orderId`/`customerId`/`createdAt`, native `total` (N) and
   `status` (S), constant `origin=legacy-cdc`. Rejected rows land in `awsdms_full_load_exceptions`.
3. CDC then tails the binary log (`binlog_format=ROW`, full row images) from the position captured
   at the start of the load, applying inserts, updates and deletes row by row; `CDCLatencySource`
   and `CDCLatencyTarget` measure how far behind it is.
4. The function's `_item()` reads back-filled and native items alike; `created_at` arrives as
   `YYYY-MM-DD HH:MM:SS` while the function writes ISO-8601, both sort correctly in `GSI1SK`.

**(e) Rollback**

1. An alarm fires (or a tester reports a wrong response). On-call redeploys layer 30 with
   `LegacyWeight=100 NewWeight=0`; CloudFormation updates `OrdersWeightedRule` in place in a minute.
2. New sessions go 100 % to the monolith on the next request. Sticky sessions already on the new
   side keep their cookie for up to 1 h; shorten `StickinessDurationSeconds` before a risky wave.
3. Nothing else changes: the function still answers canary requests and health checks, DMS keeps
   replicating, the SSM parameters show `100`/`0`, the flag document is untouched.

## Well-Architected review

### Operational excellence

| Question | How the pattern answers it | Where in the templates |
|---|---|---|
| OPS 4 - how do you implement observability? | Identical metrics for both halves of the route, a divergence alarm that only fires when the new side is worse, one composite alarm, a dashboard ordered like the migration | layer 50: `MigrationDivergenceAlarm`, `CutoverUnhealthyAlarm`, `Dashboard` |
| OPS 5/OPS 6 - how do you reduce deployment risk? | Cutover steps are parameter changes with a documented rollback; flags roll out linearly with a bake time in prod; the migration state is published to SSM and to an event bus with replay | layer 30: `OrdersWeightedRule`, `LinearDeploymentStrategy`, `LegacyWeightParameter`, `MigrationEventArchive` |
| OPS 7 - are you ready to operate the workload? | The Validation section is a game day: force the new path, break it, watch the composite alarm, roll back | this README |

### Security

| Question | How the pattern answers it | Where in the templates |
|---|---|---|
| SEC 2/SEC 3 - identities and permissions | Instance role reads one secret; function role reads/writes one table and one index; DMS roles are split (secret reader, DynamoDB writer) and trust the regional DMS principal with `aws:SourceAccount` | `InstanceRole`, `OrdersFunctionRole`, `DmsSecretsAccessRole`, `DmsDynamoDbRole` |
| SEC 5 - network protection | Tier-chained security groups, isolated data subnets, interface endpoints for SSM and Secrets Manager, no SSH, DMS egress only | layer 00 endpoints, layer 10 security groups, `ReplicationSecurityGroup` |
| SEC 8/SEC 9 - data at rest and in transit | One CMK for RDS, EBS, DynamoDB, SNS, logs and DMS; TLS on the DMS source endpoint; RDS-managed admin secret, never a password parameter | `KmsKey`, `OrdersTable.SSESpecification`, `SourceEndpoint.SslMode`, `DbInstance` |

### Reliability

| Question | How the pattern answers it | Where in the templates |
|---|---|---|
| REL 8 - how do you implement change? | Traffic moves by weight to new sessions only, with stickiness; testers go first through a header; rollback is one parameter, and weight 0 keeps a target group health-checked so it can be re-enabled instantly | `OrdersCanaryHeaderRule`, `OrdersWeightedRule` |
| REL 10/REL 11 - fault isolation and component failure | Two AZs for every tier; Multi-AZ RDS and DMS in prod (CDC resumes from its checkpoint after failover); the function is Regional; a failing new service is pulled out by its own health check within ~70 s | `DbInstance.MultiAZ`, `ReplicationInstance.MultiAZ`, `OrdersTargetGroup` |
| REL 13 - backup and DR | RDS backups (1/7 days) double as the binlog source; DynamoDB PITR; retained table and final snapshot in prod | `DbInstance.BackupRetentionPeriod`, `OrdersTable.PointInTimeRecoverySpecification` |

### Performance efficiency

| Question | How the pattern answers it | Where in the templates |
|---|---|---|
| PERF 2/PERF 3 - compute and data selection | Request/response handler on arm64 Lambda with 512 MB; on-demand DynamoDB because the traffic share ramps from 0 to 100 %; `byCustomer` GSI serves the one query pattern | `OrdersFunction`, `OrdersTable` |
| PERF 5 - monitor to make trade-offs | p50/p99 on both target groups side by side, function duration, consumed capacity, DMS rows/s | `Dashboard` widgets |

### Cost optimization

| Question | How the pattern answers it | Where in the templates |
|---|---|---|
| COST 5/COST 6 - pricing model and resource type | The monolith scales down as routes leave (CPU target tracking); DMS is a switch (`DeployDms`) because the instance bills while idle; single NAT in dev | `CpuTargetTrackingPolicy`, `DeployDmsCondition`, `NatGatewayB` condition |
| COST 10 - evaluate new services | The real saving is decommissioning: the pattern makes it safe to reach that step | Decommission step in Deployment |

### Sustainability

| Question | How the pattern answers it | Where in the templates |
|---|---|---|
| SUS 2/SUS 4 - align to demand, data patterns | Graviton Lambda that idles at zero replaces always-on instances; on-demand DynamoDB; log retention 30 days in dev; replication instance deleted when not migrating | `OrdersFunction.Architectures`, `LogRetentionDays`, `DeployDms` |

## Failure modes and resilience

Alarm names are the layer 50 ones with `<project>-<env>-` in front (`app-patterns-dev-CUTOVER-UNHEALTHY`).

| Failure | Impact | Detection | Mitigation |
|---|---|---|---|
| New service returns 5xx (bug, bad table name, IAM change) | `NewWeight` % of new sessions on `/api/orders*` fail | `new-service-tg-5xx` (2 of 3 min), `new-service-error-divergence`, both members of `CUTOVER-UNHEALTHY` | Roll back to 100/0; canary header keeps the broken path testable while you fix it |
| Lambda throttling (account concurrency exhausted or `ReservedConcurrency` too low) | ALB gets invocation errors, answers 502 | `orders-function-throttles`, `alb-5xx` (in the composite) | Raise reserved/account concurrency; roll back weights meanwhile |
| DynamoDB throttles (hot partition during full load or a burst) | Function returns 500 for affected keys, DMS retries with back-off | `orders-table-throttles`, DMS `CDCLatencyTarget` climbs | On-demand absorbs most bursts; spread `CommitRate`/`ParallelLoadThreads`; check key design |
| DMS CDC lag | New store is stale by the lag; readers on the new side see old data | `dms-cdc-latency-source` / `dms-cdc-latency-target` > 60 s 3 of 3 | Bigger `ReplicationInstanceClass` (CDC is memory-bound), fewer concurrent tasks; do not flip the write flag while lag is non-zero |
| DMS task fails or stops; binary logs purged before CDC read them | Replication stops (no user impact while the monolith owns writes); after a purge the task cannot resume and needs a new full load | `DmsEventsRule` → `DmsEventsTopic` (FAILED/stopped), lag alarms go to INSUFFICIENT_DATA, `SOURCE_CAPTURE` errors in the task log | `--start-replication-task-type resume-processing`, check `awsdms_apply_exceptions`; set `binlog retention hours` (24-72) before starting; `reload-target` restarts the load |
| Hot legacy database (CDC reads + monolith load) | Monolith latency up on every route | `db-cpu` > 80 %, `legacy-tg-latency-p99`, slow query log | Move more reads to the new side, scale `DbInstanceClass`, schedule full loads off-peak |
| ALB has no healthy targets in one group | Requests routed to that group get 503 | `new-service-unhealthy-hosts`, `alb-5xx`; ASG replaces instances on the legacy side | The other target group keeps serving; weight 0 the sick side |
| Split-brain writes (both sides accept `POST` for the same capability) | Orders missing on one side, reconciliation needed | Not directly alarmed: compare counts by `origin`, replay `MigrationEventArchive` | Design rule: one write owner per route at a time; flag `orders-write-to-new-service` is the switch; stop CDC before flipping |
| Stale or half-rolled AppConfig deployment | Some clients read new flag values, others old, for the roll-out duration | AppConfig deployment state; attach `CutoverUnhealthyAlarm` as an environment monitor to auto-roll-back | Linear strategy with bake time in prod; flags default to the safe side (writes off) |
| Stickiness pins users to a bad target group | Rollback is invisible to sessions already on the new side for up to 1 h | Divergence alarm stays in ALARM after the weight change | Shorten `StickinessDurationSeconds` before risky waves; tighter new-side thresholds catch problems before many sessions are pinned |

Recovery objectives: routing rollback **RTO ≈ 1 minute** (stack update) plus the sticky-cookie tail;
**RPO of the new store = CDC lag** while the monolith owns writes (seconds when healthy); monolith
database **RPO ≤ 5 minutes** via point-in-time recovery.

## Scaling and performance

* **Two scaling models behind one rule.** The monolith adds an instance when average CPU passes
  60 % and needs minutes to boot; the function scales per request up to the account's concurrency
  (or `ReservedConcurrency`). Moving weight to the new side lets the ASG shrink towards `MinSize`.
* **ALB Lambda target limits.** The request arrives as a JSON event (body up to 1 MB) and the
  response body must be at most 1 MB; larger responses become a 502. The invocation is synchronous
  and must finish within the ALB idle timeout (60 s here); the 10 s function timeout keeps a hung
  handler from stalling clients for a minute. Health checks are real invocations (≈ 5,000/day).
* **DynamoDB on-demand** absorbs the ramp without capacity planning; watch consumed write capacity
  during the full load and keep `PK` high-cardinality (order ids are).
* **DMS.** `ParallelLoadThreads: 4`, `MaxFullLoadSubTasks: 4` and `CommitRate: 1000` drive the full
  load. CDC applies row by row to DynamoDB (`BatchApplyEnabled: false`), so the ceiling is the source
  change rate; if `CDCLatencyTarget` grows, move to `dms.r6i.large` (CDC is memory-bound).
* **RDS binlog impact.** Row-based full-image logging adds write I/O on the source; gp3 gives a 3000
  IOPS baseline and `MaxAllocatedStorage` covers log growth during retention. **Cold starts** at
  512 MB arm64 stay under a second; add provisioned concurrency for the ramp days only if p99 matters.

## Security controls

| Layer | Control |
|---|---|
| Access | No SSH or key pairs; Session Manager through `SsmEndpoint`/`SsmMessagesEndpoint`/`Ec2MessagesEndpoint`; IMDSv2 required with hop limit 1 |
| Network | Internet reaches only the ALB (80/443); instances accept :80 from the ALB security group only; MySQL accepts :3306 from the instance security group and from the VPC CIDR (for the DMS instance, tighten to `ReplicationSecurityGroup` for long migrations); DMS is egress-only; data subnets have no internet route |
| Encryption | One CMK (`KmsKey`) for RDS storage and Performance Insights, EBS root volumes, DynamoDB, log groups, SNS, the DMS instance storage and both DMS endpoints; separate `DmsEventsKey` because EventBridge must be trusted by the key that encrypts the DMS topic |
| Secrets | RDS generates and rotates the admin password in Secrets Manager (no password parameter anywhere); DMS needs `host`/`port` in the secret, so `DmsSourceSecret` is a copy assembled with dynamic references at deploy time. After RDS rotates (7 days), refresh it with `SourceSecretRefreshToken=$(date +%s)`; for long CDC runs create a dedicated replication user with its own secret |
| IAM | Function role: items on one table, `Query` on its indexes, KMS via DynamoDB only. DMS: `DmsSecretsAccessRole` (one secret, KMS via Secrets Manager, regional `dms.<region>.amazonaws.com` principal) and `DmsDynamoDbRole` (orders table plus the two `awsdms_*` control tables). Fixed-name DMS service roles created only on request |
| Load balancer | `routing.http.drop_invalid_header_fields.enabled`, TLS version/cipher header, deletion protection in prod; the lab listener is HTTP :80 so the pattern deploys with no certificate |
| Audit | VPC flow logs, nginx access logs, function JSON lines, migration events archive and log group, DMS task logs, CloudTrail for every KMS decrypt |

Not included on purpose: TLS on the listener (add an ACM certificate, a :443 listener with the same
rules and a redirect on :80, then point `HttpListenerArn` at it), AWS WAF and CloudFront in front of
the ALB (see Variations), GuardDuty/Security Hub, and `require_secure_transport` on MySQL (legacy
clients rarely speak TLS; the DMS endpoint enforces it on its own connection).

## Cost model

Indicative monthly cost in `us-east-1`, on-demand pricing, excluding data transfer out and free
tier. Use the [AWS Pricing Calculator](https://calculator.aws/) for your numbers.

| Component | dev (as shipped) | prod (as shipped, during the migration) | Notes |
|---|---|---|---|
| Monolith EC2 | 1 x t3.micro ≈ 8 | 2 x t3.small ≈ 30 | Shrinks with the routes; stand-in sizes, real monoliths are bigger |
| NAT gateways | 1 x ≈ 33 + data | 2 x ≈ 66 + data | DMS writes to DynamoDB through NAT; a DynamoDB gateway endpoint would make that free |
| Interface endpoints (4 x 2 AZs) | ≈ 58 | ≈ 58 | The price of "no SSH"; the largest fixed cost in dev |
| ALB | ≈ 18 + LCUs | ≈ 25 + LCUs | Weighted rules and Lambda targets cost nothing extra |
| RDS for MySQL | db.t3.small single-AZ ≈ 25 + 20 GB gp3 ≈ 3 | db.t3.medium Multi-AZ ≈ 100 + storage ≈ 6 + 7-day backups | Multi-AZ doubles instance and storage |
| DMS | 0 (`DeployDms=false`); ≈ 65 while the exercise runs | dms.t3.medium Multi-AZ ≈ 120 + 2 x 50 GiB ≈ 12 | Billed while idle; delete it after cutover |
| Lambda + DynamoDB | ≈ 1 (health checks, a few requests) | ≈ 5-30, traffic dependent | On-demand table, arm64 function |
| CloudWatch (18 alarms, dashboard, logs) | ≈ 8 | ≈ 15-25 | Metric-math and composite alarms cost more than standard ones |
| AppConfig, EventBridge, SSM, KMS, Secrets Manager, SNS | ≈ 4 | ≈ 6-9 | Two keys and two secrets when DMS is deployed; flag requests and events are fractions of a cent per thousand |
| **Total** | **≈ USD 160 (≈ 225 with DMS on)** | **≈ USD 450-500** | Drops to ≈ 300 once DMS is deleted and to well under 100 when the monolith is gone |

Cost levers, from cheapest to most valuable:

1. `DeployDms=false` (and `MonitorDms=false`) between exercises: the replication instance is the
   only DMS charge and it bills while idle. Keep dev on one NAT and one instance (as shipped).
2. Right-size after each wave: fewer monolith instances, then a smaller `DbInstanceClass`, then a
   smaller replication instance for CDC only.
3. Decommission. The strangler fig pays for itself only when the monolith's instances, database and
   licences are gone; everything above is bridge cost.

## Observability

**Dashboard** `<project>-<env>-strangler-fig`, read top to bottom like the migration:

1. *The split*: `RequestCount` per target group (the weights made visible), 5xx per target group
   and ALB-generated 5xx, p50/p99 `TargetResponseTime` for both groups on the same axes.
2. *The new service*: invocations, errors, throttles, duration p50/p99, `OrdersTable` consumed
   capacity and throttles.
3. *The monolith*: fleet CPU, database CPU and connections, free storage.
4. *The replication*: `CDCLatencySource` / `CDCLatencyTarget`, `FullLoadThroughputRowsTarget` /
   `CDCThroughputRowsTarget`, instance CPU and freeable memory (empty until a task exists).
5. An alarm-status widget with `CUTOVER-UNHEALTHY` first.

**Paired alarms.** Each request-path metric exists twice, `legacy-tg-*` and `new-service-*`, with the
same thresholds (`LatencyP99ThresholdSeconds`) but tighter evaluation on the new side (`NewService5xxThreshold`
5/min over 2 of 3 minutes versus 10/min over 3 of 5): a canary must fail fast, before stickiness pins more users to it.

**Divergence metric math** (`new-service-error-divergence`):
`newRate = IF(FILL(newReq,0) > 0, 100 * FILL(new5xx,0) / FILL(newReq,0), 0)`, the same for the
legacy side, and `divergence = newRate - legacyRate` in percentage points. `FILL` keeps the expression
defined at `NewWeight=0`; a shared failure (database down, both sides at 100 %) does not fire it.

**Composite alarm.** `CUTOVER-UNHEALTHY` = `new-service-tg-5xx` OR `new-service-unhealthy-hosts` OR
`orders-function-errors` OR `new-service-error-divergence` OR `alb-5xx`. Legacy-side and DMS alarms
are deliberately not members: they call for scaling or a task restart, not for a rollback. Its
description contains the rollback command; `CutoverUnhealthyAlarmArn` is exported for automation.

**DMS metrics** (`AWS/DMS`, dimensions `ReplicationInstanceIdentifier` and the task's external
resource id, exported as `ReplicationTaskResourceId`): `CDCLatencySource` (reader behind the binlog),
`CDCLatencyTarget` (applier behind the reader), `FullLoadThroughputRowsTarget`, `CDCThroughputRowsTarget`,
`CPUUtilization`, `FreeableMemory`. Task logs land in `dms-tasks-<instance>` (`SOURCE_CAPTURE`, `TARGET_APPLY`).

**State and logs.** SSM `/<project>/<env>/migration/orders/legacy-weight` and `new-weight` hold the
deployed weights; `/<project>/<env>/strangler-fig/migration-events` receives a copy of every event
published to `MigrationEventBus` (source prefix `<project>.migration`) and the archive keeps them
replayable; `/<project>/<env>/strangler-fig/monolith` has nginx access logs; the function log group
has one JSON line per request (`method`, `path`, `status`, `ms`). For verification, `X-Served-By` and
the `source` field tell you which side answered without opening a log.

## Deployment

Prerequisites:

* AWS CLI v2 with permissions to create the resources (admin in a sandbox account is simplest), a
  Region with two AZs, `python3` for the deploy script.
* DMS needs two fixed-name IAM roles in the account: check `aws iam get-role --role-name dms-vpc-role`
  and `aws iam get-role --role-name dms-cloudwatch-logs-role`. If missing, deploy layer 40 once with
  `CreateDmsVpcRole=true CreateDmsCloudWatchLogsRole=true`, then keep the defaults (`false`) so a stack
  delete never removes roles other DMS deployments rely on.

Stack names are `${PROJECT_NAME}-${ENVIRONMENT}-strangler-fig-migration-<layer>` (the script strips
the `26-` prefix), for example `app-patterns-dev-strangler-fig-migration-10-legacy-monolith`.

| Layer | Creates | Typical time |
|---|---|---|
| `00-network.yaml` | VPC, six subnets, NAT, S3 gateway endpoint, SSM/Secrets Manager interface endpoints, flow logs | 3-4 min |
| `10-legacy-monolith.yaml` | CMK, alarm topic, security groups, ALB + HTTP listener, legacy target group, launch template, ASG, RDS MySQL with CDC parameter group | 15-20 min (RDS) |
| `20-new-service.yaml` | DynamoDB table, orders function, Lambda target group | 2 min |
| `30-routing-cutover.yaml` | Listener rules, AppConfig flags + deployment, event bus, archive, log group, SSM weights | 2 min dev, ≈ 30 min prod (AppConfig bake) |
| `40-database-migration.yaml` | DMS instance, endpoints, task, events topic (empty layer when `DeployDms=false`) | 1 min dev, 10-15 min with DMS |
| `50-observability.yaml` | 17 alarms, composite alarm, dashboard | 2 min |

Deploy dev (25-30 minutes end to end, weights 90/10, no DMS):

```bash
export AWS_REGION=us-east-1
P=patterns/26-strangler-fig-migration
scripts/deploy-pattern.sh $P dev
```

Post-deploy steps on the monolith database (one-time, no CloudFormation property exists for either).
Open a shell on a monolith instance with Session Manager; the instance role can read the secret:

```bash
ID=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names app-patterns-dev-monolith-asg \
  --query 'AutoScalingGroups[0].Instances[0].InstanceId' --output text)
aws ssm start-session --target $ID
# --- on the instance ---
source /etc/app.env
PASS=$(aws secretsmanager get-secret-value --secret-id $DB_SECRET_ARN --query SecretString --output text | jq -r .password)
mysql --ssl -h $DB_HOST -P $DB_PORT -u admin_user -p"$PASS" $DB_NAME
```

```sql
-- 1. keep binary logs long enough for a CDC task that starts later or falls behind (48-72 h in real migrations)
CALL mysql.rds_set_configuration('binlog retention hours', 24);
-- 2. seed the legacy schema the DMS task expects (columns are referenced by name in the object mapping)
CREATE TABLE IF NOT EXISTS customers (customer_id INT PRIMARY KEY, name VARCHAR(80) NOT NULL);
CREATE TABLE IF NOT EXISTS orders (order_id INT PRIMARY KEY, customer_id INT NOT NULL,
  total DECIMAL(10,2) NOT NULL, status VARCHAR(32) NOT NULL, created_at DATETIME NOT NULL);
INSERT INTO customers VALUES (7, 'Ada'), (42, 'Grace');
INSERT INTO orders VALUES (1001, 42, 59.90, 'SHIPPED', '2024-05-01 10:15:00'),
  (1002, 42, 120.00, 'CREATED', '2024-05-02 09:00:00'), (1003, 7, 15.25, 'CANCELLED', '2024-05-02 18:30:00');
```

Run the DMS exercise (dev keeps it off by default), then ramp one wave at a time, watching the alarms:

```bash
ONLY=40-database-migration scripts/deploy-pattern.sh $P dev DeployDms=true
ONLY=50-observability scripts/deploy-pattern.sh $P dev MonitorDms=true
# CloudFormation creates the task stopped; the StartTaskCommand output is the exact command to run
$(aws cloudformation describe-stacks --stack-name app-patterns-dev-strangler-fig-migration-40-database-migration \
  --query "Stacks[0].Outputs[?OutputKey=='StartTaskCommand'].OutputValue" --output text)
ONLY=30-routing-cutover scripts/deploy-pattern.sh $P dev LegacyWeight=50 NewWeight=50
ONLY=30-routing-cutover scripts/deploy-pattern.sh $P dev LegacyWeight=0  NewWeight=100
ONLY=30-routing-cutover scripts/deploy-pattern.sh $P dev LegacyWeight=100 NewWeight=0   # rollback
```

Prod notes: `parameters/prod` starts at 100/0 with DMS and its alarms on, `dms.t3.medium` Multi-AZ,
`db.t3.medium` (the smallest class with Performance Insights) and two instances; the first deploy of
layer 30 takes about 30 minutes while CloudFormation waits for the AppConfig roll-out and bake. After
RDS rotates the admin secret, refresh the DMS copy with
`ONLY=40-database-migration scripts/deploy-pattern.sh $P prod SourceSecretRefreshToken=$(date +%s)`.
Wave 3 (pinning the route) is a template edit: replace the forward config of `OrdersWeightedRule`
with a plain forward to `OrdersTargetGroupArn` and publish a new `FeatureFlagsVersion` with
`orders-write-to-new-service` on, after stopping the DMS task.

Parameters (`ProjectName` and `Environment` are passed to every layer by the script):

| Layer | Parameter | Default | dev | prod | Notes |
|---|---|---|---|---|---|
| 00 | `VpcCidr` | 10.26.0.0/16 | default | default | /16 to /20; six /24 subnets |
| 10 | `LatestAmiId` | AL2023 x86_64 SSM path | default | default | resolved at deploy time |
| 10 | `InstanceType` | t3.micro | t3.micro | t3.small | x86_64 to match the AMI |
| 10 | `DesiredCapacity` | 2 | 1 | 2 | min 1, max 4; two gives one per AZ |
| 10 | `DbInstanceClass` | db.t3.small | db.t3.small | db.t3.medium | PI skipped on micro/small |
| 10 | `DbEngineVersion`, `DbName` | 8.0, legacy | default | default | `DbName` must match `SourceSchemaName` |
| 20 | `LambdaMemoryMb`, `ReservedConcurrency`, `LogRetentionDays` | 512, 0 (none), 30 | default | default | CPU scales with memory; a reservation caps the blast radius; 365+ days in prod |
| 30 | `LegacyWeight` / `NewWeight`, `StickinessDurationSeconds` | 90 / 10, 3600 | 90 / 10 | 100 / 0 | relative weights, rollback = 100 / 0; stickiness 1 s to 7 days |
| 30 | `EnableCanaryHeaderRule`, `CanaryHeaderName`, `CanaryHeaderValue` | true, X-Canary, true | default | default | set `false` to drop rule 50 |
| 40 | `DeployDms` | true | false | true | false = empty layer, no charge |
| 40 | `CreateDmsVpcRole`, `CreateDmsCloudWatchLogsRole` | false | false | default | true once, only if the roles are missing |
| 40 | `ReplicationInstanceClass`, `ReplicationInstanceStorageGb` | dms.t3.medium, 50 | default | dms.t3.medium | Multi-AZ follows `IsProd` |
| 40 | `MigrationType` | full-load-and-cdc | default | default | `cdc` alone resumes a copied table |
| 40 | `SourceSchemaName`, `SourceTableName` | legacy, orders | default | default | columns referenced by the mapping |
| 40 | `SourceSecretRefreshToken`, `AlarmEmail` | initial, (empty) | default | default | change the token after an RDS rotation; e-mail subscription to DMS events |
| 50 | `LegacyTargetGroup5xxThreshold` / `NewService5xxThreshold` | 10 / 5 | default | default | per minute |
| 50 | `NewServiceErrorRateDivergencePercent` | 2 | default | default | percentage points |
| 50 | `LatencyP99ThresholdSeconds` | 1.5 | default | default | both target groups |
| 50 | `DbFreeStorageThresholdBytes` | 2147483648 | default | default | 2 GiB |
| 50 | `MonitorDms`, `DmsCdcLatencyThresholdSeconds` | true, 60 | false | true | must follow `DeployDms`; seconds, source and target alarms |

## Validation

```bash
S=app-patterns-dev-strangler-fig-migration
ALB=$(aws cloudformation describe-stacks --stack-name $S-10-legacy-monolith \
  --query "Stacks[0].Outputs[?OutputKey=='AlbDnsName'].OutputValue" --output text)
curl -s http://$ALB/legacy                         # {"source":"monolith",...,"az":"us-east-1a"}
# The split: no cookie jar, so every request is a new session -> roughly 18 monolith / 2 new-service
for i in $(seq 1 20); do curl -s -D - -o /dev/null http://$ALB/api/orders | grep -i '^x-served-by'; done | sort | uniq -c
# Stickiness: with a cookie jar all 20 answers come from the same side
for i in $(seq 1 20); do curl -s -c jar -b jar -D - -o /dev/null http://$ALB/api/orders | grep -i '^x-served-by'; done | sort | uniq -c
curl -s -H 'X-Canary: true' http://$ALB/api/orders            # always "source":"new-service"
curl -s http://$ALB/api/customers                             # always "source":"monolith"
# Write through the new service, then read it back
OID=$(curl -s -X POST -H 'X-Canary: true' -H 'Content-Type: application/json' \
  -d '{"customerId":"42","total":19.99}' http://$ALB/api/orders | jq -r .orderId)
curl -s -H 'X-Canary: true' http://$ALB/api/orders/$OID       # origin new-service
# Cutover state and the alarm you would page on
aws ssm get-parameters-by-path --path /app-patterns/dev/migration/orders --query 'Parameters[].[Name,Value]' --output table
aws cloudwatch describe-alarms --alarm-names app-patterns-dev-CUTOVER-UNHEALTHY --alarm-types CompositeAlarm \
  --query 'CompositeAlarms[0].[StateValue,AlarmRule]'
```

Data migration (after the DMS exercise started):

```bash
TASK=$(aws cloudformation describe-stacks --stack-name $S-40-database-migration \
  --query "Stacks[0].Outputs[?OutputKey=='ReplicationTaskArn'].OutputValue" --output text)
aws dms describe-replication-tasks --filters Name=replication-task-arn,Values=$TASK --query 'ReplicationTasks[0].[Status,ReplicationTaskStats]'
aws dms describe-table-statistics --replication-task-arn $TASK --query 'TableStatistics[].[TableName,FullLoadRows,Inserts,Updates,Deletes]'
aws dynamodb scan --table-name app-patterns-dev-orders --select COUNT \
  --filter-expression 'origin = :o' --expression-attribute-values '{":o":{"S":"legacy-cdc"}}'   # 3 after the seed
# Insert a row in MySQL (Session Manager shell), then within seconds:
aws dynamodb get-item --table-name app-patterns-dev-orders --key '{"PK":{"S":"ORDER#1004"},"SK":{"S":"META"}}'
# Record the wave on the migration bus and see it in the log group
aws events put-events --entries '[{"EventBusName":"app-patterns-dev-migration","Source":"app-patterns.migration.cutover","DetailType":"cutover.weights-changed","Detail":"{\"route\":\"/api/orders\",\"legacy\":50,\"new\":50}"}]'
aws logs tail /app-patterns/dev/strangler-fig/migration-events --since 5m
```

Failure injection and rollback (dev): point the function at a table that does not exist, send canary
traffic for three minutes, watch `new-service-tg-5xx` then `CUTOVER-UNHEALTHY` go to ALARM, roll
back, repair, confirm 100 % legacy.

```bash
aws lambda update-function-configuration --function-name app-patterns-dev-orders --environment 'Variables={TABLE_NAME=does-not-exist}'
for i in $(seq 1 200); do curl -s -o /dev/null -H 'X-Canary: true' http://$ALB/api/orders; sleep 1; done
aws cloudwatch describe-alarms --alarm-name-prefix app-patterns-dev- --state-value ALARM --query 'MetricAlarms[].AlarmName'
ONLY=30-routing-cutover scripts/deploy-pattern.sh $P dev LegacyWeight=100 NewWeight=0
aws lambda update-function-configuration --function-name app-patterns-dev-orders --environment 'Variables={TABLE_NAME=app-patterns-dev-orders}'
for i in $(seq 1 20); do curl -s -D - -o /dev/null http://$ALB/api/orders | grep -i '^x-served-by'; done | sort | uniq -c   # 20 monolith
```

Expected: the composite alarm returns to OK a few minutes after the repair; the dashboard shows the
split move to 100/0 and the new-service 5xx line drop to zero; canary requests work again.

## Cleanup

```bash
# Stop the DMS task first if it is running (a running task blocks deletion of layer 40)
aws dms stop-replication-task --replication-task-arn $TASK && aws dms wait replication-task-stopped --replication-task-arn $TASK
scripts/destroy-pattern.sh patterns/26-strangler-fig-migration dev     # 50 -> 00, reverse order
```

In prod the RDS final snapshot, the DynamoDB `OrdersTable` (`Retain`; disable deletion protection
first) and the KMS keys (30-day pending deletion) stay behind by design. The fixed-name
`dms-vpc-role` / `dms-cloudwatch-logs-role` are deleted only if this stack created them.

## Variations and related patterns

* **Branch by abstraction inside the code:** when a route cannot be split at the URL, put an
  interface in front of the capability inside the monolith and switch implementations with the
  same AppConfig flags; the ALB rules move whole routes later.
* **API Gateway as the facade:** stage canary settings and Lambda integrations give the same
  weighted split plus auth, throttling and usage plans; keep the ALB for the monolith. **Route 53
  weighted records** between two load balancers suit a whole-site cutover instead of a route at a time.
* **Dual writes with reconciliation:** both sides write and a consumer of `OrdersTableStreamArn`
  compares against MySQL and reports drift; more code, no CDC dependency.
* **Rehost first (AWS MGN), then strangle:** land the monolith unchanged behind the ALB of
  [three-tier web application](../01-three-tier-web-app/), then start this pattern. **Aurora MySQL as
  the interim target** when the new service keeps a relational model; see the
  [databases decision guide](../../docs/decision-guides/databases.md).
* **Containers instead of Lambda:** [microservices on ECS Fargate](../03-microservices-ecs-fargate/)
  plugs into the same weighted rule. **Events instead of CDC** for the next wave:
  [event-driven architecture](../06-event-driven-architecture/).
* **Automate the waves** with a pipeline stage per weight gated by the composite alarm:
  [CI/CD pipeline](../23-ci-cd-pipeline/). Add WAF and CloudFront in front of the ALB as in pattern
  01 for internet-facing production. Repository conventions: [conventions](../../docs/conventions.md).

## Real-world examples

* **E-commerce monolith extraction.** Storefront and order management share one code base and one
  MySQL schema. Orders is carved out first (clearest boundary, highest scaling pressure on sale
  days); catalogue and customer routes stay pinned while the team learns to run two systems, then
  follow one wave each.
* **Bank core replacement with facade routing.** A core system cannot be frozen or switched in one
  night. The facade takes over account-inquiry routes first (read-only, low risk), with CDC feeding
  the new ledger store in shadow mode for months before any write moves; every wave has a pre-agreed
  rollback and an audit trail of who changed which weight when.
* **SaaS moving from a single Rails application to services.** Tenant-facing API routes move one
  resource at a time behind the same load balancer; flags let large tenants stay on the old path
  longer while the long tail migrates, and the flag document becomes the migration status page.

## References

* [Martin Fowler: StranglerFigApplication](https://martinfowler.com/bliki/StranglerFigApplication.html)
* [AWS Prescriptive Guidance: strangler fig pattern](https://docs.aws.amazon.com/prescriptive-guidance/latest/cloud-design-patterns/strangler-fig.html)
* [Application Load Balancer listener rules and weighted forward actions](https://docs.aws.amazon.com/elasticloadbalancing/latest/application/load-balancer-listeners.html)
* [Application Load Balancer target group stickiness](https://docs.aws.amazon.com/elasticloadbalancing/latest/application/sticky-sessions.html)
* [Lambda functions as ALB targets](https://docs.aws.amazon.com/elasticloadbalancing/latest/application/lambda-functions.html)
* [AWS DMS: using a MySQL-compatible database as a source (binary log prerequisites)](https://docs.aws.amazon.com/dms/latest/userguide/CHAP_Source.MySQL.html)
* [AWS DMS: using DynamoDB as a target (object mapping)](https://docs.aws.amazon.com/dms/latest/userguide/CHAP_Target.DynamoDB.html)
* [AWS DMS monitoring and metrics](https://docs.aws.amazon.com/dms/latest/userguide/CHAP_Monitoring.html)
* [RDS for MySQL stored procedures: binlog retention](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/mysql-stored-proc-configuring.html)
* [AWS AppConfig feature flags](https://docs.aws.amazon.com/appconfig/latest/userguide/what-is-appconfig.html)
* [AWS AppConfig Lambda extension](https://docs.aws.amazon.com/appconfig/latest/userguide/appconfig-integration-lambda-extensions.html)
* [EventBridge archive and replay](https://docs.aws.amazon.com/eventbridge/latest/userguide/eb-archive.html)
* [CloudWatch composite alarms](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/Create_Composite_Alarm.html)
* [AWS Well-Architected Framework](https://docs.aws.amazon.com/wellarchitected/latest/framework/welcome.html)
