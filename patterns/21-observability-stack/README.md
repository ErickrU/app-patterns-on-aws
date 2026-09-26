# 21. Observability stack

`Pillars: Operational Excellence · Reliability` · `Complexity: medium` · `Cost tier: $ (dev ≈ USD 35/month, prod ≈ USD 250/month + volume)`

Logs, metrics, traces, synthetic probes and real-user data for one service, wired so that the
right person hears about the right thing at the right time. The pattern ships a tiny sample API to
observe, but every piece (log pipeline, alarm patterns, SLOs, dashboards) is meant to be copied into
the other patterns of this repository.

## TL;DR

* One structured logging contract (JSON, correlation id, request id, trace id) feeds everything:
  metric filters, saved Logs Insights queries, Contributor Insights, anomaly detection, an S3 archive.
* Metrics come from three places and cost differently: service metrics (free), Embedded Metric
  Format lines in the logs (no API calls, dimensions kept low-cardinality) and metric filters.
* One example of every alarm pattern: static threshold, metric-math rate, anomaly-detection band,
  log-derived, Contributor Insights top talker, and a composite alarm with a maintenance suppressor.
* Two SNS topics implement the alerting philosophy: **page** on symptoms and SLO fast burn,
  **ticket** on causes, capacity and slow burn. Optional Slack channel.
* X-Ray group with Insights, sampling rules that never trace health checks, CloudWatch RUM for the
  browser side, two Synthetics canaries (API probe, heartbeat / broken links).
* Application Signals SLOs (availability 99.9%, latency) plus multi-window multi-burn-rate error
  budget alarms written in plain metric math so the arithmetic is visible.
* Three dashboards ordered like a request (service RED view, infrastructure, SLO / error budget),
  and optional cross-account observability (OAM sink / link) for a central monitoring account.

## Problem and context

A team runs a service and finds out about outages from customers. When they open the console they
have logs in five formats, forty alarms nobody trusts (most page at 3 a.m. for a CPU spike that
hurt no one), no way to follow one request across API Gateway, the function and the database, and
a CloudWatch bill that grew faster than traffic because someone added a `userId` dimension to a
metric. Post-incident reviews end with "we should have seen it coming"; nobody can say what
"healthy" means in numbers.

Observability is the property of being able to answer new questions about a system from the
telemetry it already emits. This pattern shows the minimum set of decisions that get you there:
what to log and in which shape, which metrics to derive and how to keep their cardinality bounded,
when to trace, how to probe from outside, how to define "healthy" as an SLO with an error budget,
and how to route signals so that alarms are believed.

## When to use it / when not to use it

Use it when:

* You own a customer-facing API or web application and want to define health in terms users feel
  (availability and latency), not in terms of servers.
* On-call fatigue is real: many alarms, few actionable, no distinction between "wake me up" and
  "look at it tomorrow".
* You need to answer "what happened to request X" across services, or "who is hammering the API".
* You are consolidating several accounts into one monitoring account (OAM).

Do not use it when:

* You already run a full observability platform (Datadog, Grafana Cloud, Dynatrace...) and the
  question is only how to ship data to it: use the CloudWatch metric stream / Firehose export and
  the OpenTelemetry collector instead of duplicating alarms here.
* The workload is a batch job; batch observability is about job success, duration and data quality
  (see [batch processing](../09-batch-processing/)), not RED metrics.
* You need security event detection (GuardDuty, Security Hub, CloudTrail analysis): that is the
  [security baseline](../20-security-baseline/).

## Architecture

```mermaid
flowchart TB
    User([Users / canaries]) -->|HTTPS| APIGW[API Gateway REST<br/>access logs, X-Ray, metrics]
    APIGW --> FN[Lambda sample API<br/>JSON logs + EMF + traces]
    Browser([Browsers]) -->|PutRumEvents via Cognito guest role| RUM[CloudWatch RUM<br/>page loads, web vitals, JS errors]

    subgraph Logs["Logs (layer 00)"]
        LG[(Log groups<br/>KMS, retention, field indexes<br/>data protection: mask e-mail / cards)]
        MF[Metric filters<br/>ERROR count, latency by route]
        QD[Saved Logs Insights queries]
        AD[Log anomaly detector]
        LG --> MF
        LG --> QD
        LG --> AD
        LG -->|subscription filter| FH[Amazon Data Firehose<br/>decompress + extract + newline]
        FH --> S3[(S3 log archive<br/>GZIP JSON, Glacier after 90 d)]
    end

    subgraph Metrics["Metrics and alarms (layer 10)"]
        CI[Contributor Insights<br/>top IPs, top failing routes]
        AL[Alarms: static, rate,<br/>anomaly band, log-derived]
        COMP[Composite SERVICE-IMPAIRED<br/>+ maintenance suppressor]
        AL --> COMP
    end

    subgraph Traces["Traces and probes (layer 20)"]
        XR[X-Ray group + sampling rules<br/>Insights -> EventBridge]
        CAN[Synthetics canaries<br/>API probe, heartbeat / links]
    end

    subgraph SLO["SLOs and dashboards (layer 30)"]
        AS[Application Signals SLOs<br/>availability 99.9%, latency]
        BR[Burn-rate alarms<br/>1h/5m fast, 6h/30m slow]
        DB[Dashboards<br/>service RED, infrastructure, SLO]
        OAM[OAM sink / link<br/>monitoring account]
    end

    FN --> LG
    APIGW --> LG
    LG --> CI
    APIGW --> AL
    FN --> XR
    APIGW --> XR
    CAN --> APIGW
    COMP -->|page| PAGE[SNS page topic]
    BR -->|fast burn: page| PAGE
    BR -->|slow burn: ticket| TICKET[SNS ticket topic]
    AL -->|ticket| TICKET
    XR -.->|insight| TICKET
    PAGE --> Slack[Slack / e-mail / pager]
    TICKET --> Slack
```

The layers depend on each other in order: logging creates the log groups and the metric namespace,
the sample workload writes into them, tracing and canaries probe the workload, and SLOs and
dashboards read everything.

## Components

| Service | Role in this pattern | Why this service | Alternatives |
|---|---|---|---|
| Amazon CloudWatch Logs | Centralised log groups with retention, KMS encryption, field indexes, a data protection policy (audit + mask e-mail and card numbers), metric filters, saved queries, anomaly detector. | The one place every AWS service can write to natively; Logs Insights answers ad-hoc questions without an indexing cluster. | OpenSearch (full-text at scale, higher cost), third-party log platforms. |
| Amazon Data Firehose | Subscription-filter destination that decompresses the CloudWatch Logs envelope, extracts messages, appends newlines and writes GZIP JSON to S3 by hour. | Serverless, no Lambda transformer needed since the built-in CloudWatch Logs processors exist; buffers to large objects. | Logs export tasks (manual, 1 at a time), Lambda subscription (code to maintain). |
| Amazon S3 | Long-term log archive, lifecycle to Glacier Flexible Retrieval, 400 days (dev) / 7 years (prod). | 10x cheaper than keeping logs hot in CloudWatch; Athena queries the newline-delimited JSON directly. | Keep everything in CloudWatch (simplest, expensive at scale). |
| AWS KMS | One customer-managed key for log groups, the archive bucket and both SNS topics. | Audit trail of decrypts, rotation, ability to revoke; required by most compliance frameworks for logs that may contain personal data. | AWS-managed keys. |
| Amazon CloudWatch metrics | Service metrics (API Gateway, Lambda), Embedded Metric Format custom metrics by route, metric-filter metrics, anomaly detection model, Contributor Insights rules. | Native, no agent; EMF means metrics cost nothing to emit and never block the request path. | Prometheus / Amazon Managed Prometheus (Kubernetes-native), StatsD via the CloudWatch agent. |
| Amazon CloudWatch alarms | Static, metric-math rate, anomaly band, log-derived, `INSIGHT_RULE_METRIC`, composite with `ActionsSuppressor`. | Alarms are the only thing that wakes people up; every pattern that reduces false pages is worth having. | EventBridge rules on metric streams, third-party alerting. |
| Amazon SNS | `page` and `ticket` topics, encrypted, subscribed by e-mail and optionally by the Slack channel configuration. | Fan-out decouples alarms from channels; PagerDuty/Opsgenie/Jira all consume SNS. | EventBridge to an incident platform API destination. |
| AWS Chatbot (Amazon Q Developer in chat applications) | Optional Slack channel that renders both topics with a metric graph and a link to the alarm. | Alarms in the channel where the team already talks; read-only role with a guardrail policy. | Slack webhooks from a Lambda (more code, no graphs). |
| AWS X-Ray | Active tracing on API Gateway and Lambda, a group filtered to this service, Insights anomaly detection to EventBridge, sampling rules (0% for health checks, 1 req/s + 5% otherwise). | Sees the whole request across services; sampling keeps cost proportional to what you can read. | OpenTelemetry collector to X-Ray or to another backend (recommended for ECS/EKS, see below). |
| Amazon CloudWatch RUM | App monitor with Cognito identity pool and guest role limited to `rum:PutRumEvents`; page loads, Core Web Vitals, JS errors, HTTP calls, X-Ray link. | Server-side metrics say the API is fine; RUM says whether the page actually rendered for the user in Madrid on a slow 4G connection. | Google Analytics (marketing, not debugging), Sentry (errors only), Datadog RUM. |
| Amazon CloudWatch Synthetics | API canary (three HTTP steps with a correlation id, active tracing) and a headless-browser heartbeat / broken-link canary. | Outside-in view that runs when nobody is using the site; the only signal at 4 a.m. | Third-party uptime monitors, a cron job with curl. |
| CloudWatch Application Signals | Availability (request-based) and latency (period-based) SLOs on API Gateway metrics, with burn-rate configurations and an SLO dashboard in the console. | SLO bookkeeping (attainment, remaining budget, burn rates) without building it yourself. | Metric math only (shown side by side), Nobl9 and similar SLO tools. |
| Amazon EventBridge | Routes X-Ray Insight events to the ticket topic. | Insights are events, not metrics. | Poll `GetInsightSummaries`. |
| CloudWatch cross-account observability (OAM) | Optional sink in a monitoring account, link from workload accounts with metric/log filters. | Read metrics, logs, traces and SLOs across accounts without copying data. | Cross-account IAM roles and console switching. |

## Request and data flow

1. A client (or the API canary) calls `https://<api>/v1/checkout` with an `X-Correlation-Id` header.
   API Gateway starts the X-Ray trace (or honours the caller's sampling decision), applies the
   sampling rules and forwards to the Lambda alias.
2. The function reads or mints the correlation id, resolves the route *family* (`/checkout`, never
   `/inventory/sku-123`), does its work, and on the way out prints two lines: a structured JSON log
   (`event=request`, status, ms, user, correlationId, requestId, traceId) and an EMF line that
   becomes three metrics (`Requests`, `Errors`, `Latency`) in two dimension sets (`Service`,
   `Service+Route`). The correlation id goes back to the client in a response header.
3. API Gateway writes one JSON access-log line (ip, path, status as a number, latency as a number,
   integration latency, trace id) to the access log group.
4. CloudWatch Logs applies the data protection policy (e-mail addresses and card numbers are
   counted in the audit log group and masked in the stored event), updates the field indexes, runs
   the metric filters (`LogErrorCount`, `LogRequestLatency` by route, `AccessLog5xx`), feeds the
   Contributor Insights rules (top IPs, top failing routes) and the anomaly detector.
5. The subscription filters push every event to Firehose, which decompresses, keeps only the
   message bodies, appends newlines and writes a GZIP object per hour to
   `s3://<archive>/cloudwatch-logs/yyyy/MM/dd/HH/`.
6. Alarms evaluate every minute: the metric-math 5xx rate and p99 latency feed the composite
   `SERVICE-IMPAIRED` (page, unless the maintenance suppressor is in ALARM); Lambda errors,
   throttles, traffic anomaly, log errors and top talker go to the ticket topic.
7. Every 5 minutes (1 in prod) the API canary runs the three steps from outside and publishes
   `SuccessPercent`; below 90% for 10 minutes it pages. Hourly the links canary loads the heartbeat
   page in Chromium and follows its links.
8. Browsers with the RUM snippet obtain guest credentials from Cognito and send page-load timings,
   web vitals and JavaScript errors; RUM publishes metrics (`AWS/RUM`) and, with `CwLogEnabled`,
   raw events to a log group.
9. Layer 30 turns the API metrics into SLIs: the availability SLO compares `5XXError` with `Count`
   over a rolling 30 days; four burn-rate alarms compare the error ratio with the budget over
   1 h / 5 min (fast, pages) and 6 h / 30 min (slow, tickets). Dashboards read the same series.

## Well-Architected review

### Operational Excellence

* **OPS 4 (implement observability):** the three pillars plus synthetics and RUM are all
  deployed, and every telemetry type is tied to the same identifiers (correlation id, request id,
  trace id), which is what makes them a *stack* rather than four consoles.
* **OPS 8 (use workload observability):** health is defined as SLOs with error budgets; the
  dashboards are ordered top-down like a request; saved queries encode the questions on-call asks.
* **OPS 9 (health of operations):** alarms carry runbook hints in their description, page/ticket
  routing is explicit, the composite alarm produces one page per incident, and the maintenance
  suppressor removes the "I know, I am deploying" pages.
* **OPS 10 (manage events):** X-Ray Insights, log anomaly detection and traffic anomaly detection
  raise tickets for things no static threshold would catch; burn-rate alarms give a budget-aware
  escalation path.
* **OPS 11 (evolve operations):** the error budget is the input to the release cadence
  conversation: budget left, ship; budget gone, harden.

### Security

* **SEC 7 / SEC 8 (classify and protect data at rest):** the data protection policy classifies
  and masks PII in logs at ingestion; log groups, the archive bucket and topics use a CMK with
  rotation; the archive denies non-TLS access.
* **SEC 3 (permissions):** every role is scoped: Firehose to one bucket and one key via S3, the
  subscription role to one delivery stream, the RUM guest role to `rum:PutRumEvents` on one app
  monitor, the Chatbot role read-only with a guardrail policy.
* **SEC 4 (detection):** access logs record client IP, user agent and status per request; the
  Contributor Insights top-talker alarm is a lightweight abuse detector; API Gateway body logging
  (`DataTraceEnabled`) stays off so request bodies never reach the logs.
* **SEC 9 (in transit):** API Gateway and Firehose are TLS only; the canary uses HTTPS.

### Reliability

* **REL 6 (monitor workload resources):** the four monitoring phases are covered: generation
  (logs, EMF, traces), aggregation (metric filters, Contributor Insights, SLOs), real-time
  processing and alarming (page/ticket topics, composite, burn rates), storage and analytics
  (S3 archive, Athena, Logs Insights).
* **REL 11 (withstand component failures):** the telemetry path is decoupled from the request
  path: EMF and logs are asynchronous, Firehose buffers and retries, a failing canary or a broken
  dashboard cannot slow a request.
* **REL 12 (test reliability):** the sample API has failure injection built in (`?fail=1`,
  `?slow=`, `InjectedErrorRate`) so the alarms and SLO burn can be rehearsed; see Validation.
* **REL 13 (DR):** this layer is Regional. Log archives can be replicated with S3 replication;
  dashboards and alarms are code and redeploy in minutes in another Region.

### Performance Efficiency

* **PERF 5 (process):** p50/p90/p99 side by side per route, Lambda duration versus timeout, API
  latency versus integration latency: the dashboard attributes a regression to a tier at a glance.
* **PERF 1 (selection):** EMF instead of `PutMetricData` (no synchronous API calls in the request
  path), field indexes to cut Logs Insights scan volume, sampling rules to keep tracing overhead
  proportional.

### Cost Optimization

* **COST 3 (monitor cost and usage):** the infrastructure dashboard shows `IncomingBytes` per log
  group (the ingestion bill) and Firehose throughput; the log-volume-by-stream query finds the
  chatty component.
* **COST 5 / COST 6 (service and size selection):** 30-day CloudWatch retention plus an S3/Glacier
  archive instead of years of hot logs; anomaly detection and Contributor Insights instead of
  high-cardinality metrics; 5% trace sampling in prod; 10% RUM session sampling in prod; canary at
  10 minutes in dev.
* **COST 9 (supply and demand):** everything here is serverless and scales with traffic; there is
  nothing to right-size.

### Sustainability

* **SUS 4 (data management):** retention and tiering policies on every store; no telemetry is kept
  hot "just in case"; sampling avoids storing traces nobody will read.
* **SUS 2 (align to demand):** canary schedules and sampling rates are lower in non-prod.

## Failure modes and resilience

| Failure | Blast radius | Detection | Mitigation (built in) |
|---|---|---|---|
| Function returns 5xx (bug, dependency down) | Users see errors | 5xx-rate alarm (3 of 5 min), `SERVICE-IMPAIRED` pages; burn-rate fast alarm if sustained | Runbook in alarm description: top-errors query, then trace one request by correlation id |
| Latency regression | Slow responses | p99 latency alarm, latency SLO burn | Compare `Latency` with `IntegrationLatency`; per-route p99 (EMF) isolates the route |
| Traffic drops to zero (DNS, CDN, mobile release) | Users cannot reach the API, no errors are logged | Anomaly-detection alarm on `Count` (lower band), API canary fails | Canary is independent of client traffic; page via the canary alarm |
| Scraper / runaway client | Capacity, cost | Top-talker alarm from Contributor Insights | Report shows the IP; add a WAF rate rule (see pattern 01) |
| Silent failure (caught exception, background task) | Data quality, later incidents | `LogErrorCount` alarm, log anomaly detector flags the new pattern | Metric filters need no code change; anomaly detection needs none of your thresholds |
| Log group receives PII | Compliance | Data protection audit log group receives a finding | Value is masked in storage; alert on the audit log group if required |
| Firehose cannot write to S3 (bucket policy, KMS) | Archive gap; CloudWatch copy unaffected | `DeliveryToS3.Success` < 1, `DataFreshness` rising, Firehose error log group | Firehose retries for 24 h; fix the permission, backlog drains |
| Log ingestion spike (debug logging left on) | Bill | `IncomingBytes` widget; log-volume-by-stream query | Lower the log level; account-level anomaly detection on cost (see [cost optimization](../22-cost-optimization/)) |
| Alarm fatigue | People stop reading alarms | Ticket topic volume, pages that were not actionable | Only symptoms and fast burn page; everything else is a ticket; maintenance suppressor for deploys |
| Canary itself broken (runtime deprecated, script bug) | False page or blind spot | `TreatMissingData: breaching` on the API canary alarm | Runtime version is a parameter; canary logs and screenshots in S3 |
| Anomaly model has no history (first two weeks) | Noisy anomaly tickets | Tickets, not pages | Widen the band (`ANOMALY_DETECTION_BAND(m, 3)`) or wait for training |

Recovery objectives for the telemetry itself: alarms evaluate every 60 s, so **time to detect** a
sustained 5xx storm is 3-5 minutes (or 1 minute for the canary in prod). Logs are queryable within
seconds in CloudWatch; the S3 archive lags by the Firehose buffer (5-15 minutes). Metrics and
alarms have no data to lose; losing the S3 archive (deleted bucket) is mitigated by versioning and
`Retain`.

## Scaling and performance

* **Log volume.** CloudWatch Logs ingestion scales without configuration; the limits that matter
  are per log stream (5 requests/s for `PutLogEvents` per stream, which is why Lambda writes one
  stream per execution environment) and the 2-subscription-filter cap per log group. Firehose
  Direct PUT defaults to 500,000 records/s per stream in large Regions; ask for a quota increase
  before you need it (REL 1).
* **Metric cardinality.** Every unique combination of namespace, metric name and dimension values
  is a billable metric and a separate time series. The EMF dimension sets here are `Service` and
  `Service+Route` with a handful of routes: tens of metrics. Add `UserId` or `RequestId` and you
  create millions. Contributor Insights exists for exactly that case: top-N of a high-cardinality
  key without creating metrics.
* **Trace volume.** X-Ray keeps 1 request per second per service plus 5% in prod (parameter). At
  1,000 requests/s that is about 51 traces/s; enough to see every code path. Raise the rate for a
  new service, lower it for a mature one.
* **Logs Insights.** Queries scan every event in the time range unless a field index matches the
  filter; the indexed fields (`correlationId`, `requestId`, `traceId`, `user`, `route`) cover the
  saved queries. Queries are billed per GB scanned, so narrow the time range first.
* **Dashboards.** Widgets are queries; a 30-day single-value widget at 5-minute resolution is
  8,640 datapoints per metric, well under the 100,800 limit per request. Keep dashboards under
  ~50 metrics to load fast on a laptop during an incident.
* **RUM.** Session sampling controls both cost and volume; 10% of sessions gives statistically
  sound web vitals for anything above a few thousand sessions a day.

## Security controls

| Layer | Control |
|---|---|
| Data classification | Data protection policy on the application log group: `EmailAddress` and `CreditCardNumber` identifiers, audit findings to a dedicated log group, masking in storage |
| Encryption at rest | CMK with rotation on every log group, the archive bucket (bucket key enabled) and both SNS topics; canary artifacts SSE-S3; Firehose buffer AWS-owned key |
| Encryption in transit | TLS on API Gateway, Firehose, S3 (bucket policy denies `aws:SecureTransport=false`) |
| Identity | Firehose role assumed only with `sts:ExternalId` = account id; subscription role assumed only by CloudWatch Logs for this pattern's log groups; RUM guest role only for unauthenticated identities of one identity pool; Chatbot role read-only + guardrail |
| Least privilege | Wildcard resources only where the API has no resource scope (X-Ray, `cloudwatch:PutMetricData` with a namespace condition, `s3:ListAllMyBuckets` for the Synthetics runtime, CloudWatch read APIs for Chatbot) and documented inline |
| Logging hygiene | API Gateway `DataTraceEnabled: false` (no bodies), execution logging `ERROR` in prod, redaction of sensitive fields happens at write time by the data protection policy |
| Public surface | The sample API is unauthenticated on purpose (it is a target for canaries); a real service adds Cognito/IAM authorisation as in [serverless web app](../02-serverless-web-app/) |

Not included, deliberately: CloudTrail data events and GuardDuty (see
[security baseline](../20-security-baseline/)), and log-group resource policies for cross-account
*writes* (this pattern shares via OAM, which is read-only).

## Cost model

Indicative monthly cost in `us-east-1`, on-demand pricing, for the sample workload at roughly
100,000 requests/day (dev) and 10 million requests/day (prod, ~115 req/s). CloudWatch charges by
volume, so your numbers will follow your traffic; the levers matter more than the totals.

| Component | dev (as shipped) | prod (as shipped) | Unit price (us-east-1) |
|---|---|---|---|
| Logs ingestion (app + access logs, ~700 B/request) | 2 GB ≈ 1 | 200 GB ≈ 100 | 0.50 per GB ingested (Standard class) |
| Logs storage (30 / 365 days) | ≈ 0.1 | ≈ 60 GB avg ≈ 2 | 0.03 per GB-month |
| Data protection policy (scanning) | ≈ 0.3 | ≈ 24 | 0.12 per GB scanned |
| Logs Insights queries | ≈ 0.5 | ≈ 5 | 0.005 per GB scanned |
| Firehose + S3 archive | ≈ 0.2 | ≈ 6 + storage | 0.029 per GB ingested into Firehose; S3 0.023 / Glacier 0.0036 per GB-month |
| Custom metrics (EMF by route, metric filters, RUM, canaries) | ~40 metrics ≈ 12 | ~60 metrics ≈ 18 | 0.30 per metric-month (first 10,000) |
| Alarms (14 standard) | ≈ 1.4 | ≈ 1.4 | 0.10 per standard alarm |
| Anomaly detection alarm | ≈ 0.3 | ≈ 0.3 | 3 metrics x 0.10 |
| Composite alarms (3) | ≈ 1.5 | ≈ 1.5 | 0.50 each |
| Contributor Insights (2 rules) | ≈ 1.1 | ≈ 2 + events | 0.50 per rule + 0.027 per million log events matched |
| Synthetics canaries (API every 10 min + links every 6 h) | ≈ 5.3 | API every minute ≈ 52 + links ≈ 1.7 | 0.0012 per run |
| RUM (10% of sessions in prod) | ≈ 1 | 100k sessions x 10 events x 10% ≈ 1 | 1.00 per 100,000 events |
| X-Ray (100% in dev, 1 req/s + 5% in prod) | ≈ 0.5 | ≈ 15 M traces ≈ 75 | 5.00 per million traces recorded; 0.50 per million scanned |
| Application Signals SLOs (2) | ≈ 0.3 | ≈ 0.3 | 1.50 per million signals; an SLO emits 2 signals per period (1-min period ≈ 87,600/month) |
| Dashboards (3) | free (first 3) | ≈ 0 | 3.00 per dashboard beyond 3 |
| API Gateway + Lambda sample workload | ≈ 4 | ≈ 45 | 3.50 per million REST requests (first 333 M), Lambda per GB-s |
| KMS, SNS, Cognito | ≈ 1 | ≈ 2 | |
| **Total** | **≈ USD 30-35** | **≈ USD 350** (of which ≈ 100 is log ingestion) | |

Cost levers, in the order they usually pay off:

1. **Log less, structure more.** One JSON line per request instead of ten free-text lines cuts
   ingestion 5-10x. Do not log request bodies. Use the Infrequent Access log class (half price) for
   logs you only ever search, never filter or subscribe.
2. **Retention.** 30 days hot, then S3/Glacier. Storage is cheap, but 7 years in CloudWatch adds up.
3. **Dimensions.** A route family dimension: 5 metrics. A user dimension: 100,000 metrics (USD
   30,000/month). Use Contributor Insights or Logs Insights for high-cardinality questions.
4. **Sampling.** Traces at 5% (plus the 1 req/s reservoir) and RUM at 10% keep costs linear with a
   small slope; raise them temporarily during an investigation.
5. **Canary cadence.** Every minute is USD 52/month per canary; 5 minutes is USD 10. Match the
   cadence to how fast you would react anyway.
6. **Data protection scanning** costs 0.12/GB: apply the policy to log groups that can contain user
   input, not to access logs of a static site.

## Observability

This whole pattern is the observability section; what follows is the operating model.

**The three pillars, plus two.** Logs answer "what exactly happened" (events with context),
metrics answer "how much, how fast, how often" (cheap aggregates over time), traces answer "where
did the time go across services". Synthetics answer "does it work right now from outside" and RUM
answers "what did real users experience". None replaces another; the correlation id, request id and
trace id are what let you pivot between them.

**Golden signals.** For a request-driven service: **R**ate, **E**rrors, **D**uration (the RED
method, row 1 of the service dashboard). For a resource: **U**tilisation, **S**aturation,
**E**rrors (USE, the infrastructure dashboard: Lambda concurrency and throttles, Firehose freshness).
Google's four golden signals add saturation to RED. Pick one vocabulary per team and stick to it.

**Structured logging and correlation.** The contract is documented at the top of `00-logging.yaml`.
Rules: one JSON object per line; the same field names in every service; `level` is a string from a
small set; `correlationId` is read from the incoming header or created and *always* returned to the
caller; the X-Ray trace id is logged so a log line can open the trace. EMF is the same idea for
metrics: a log line with an `_aws` block that CloudWatch turns into metrics asynchronously. In
production code use a library rather than `print`: AWS Lambda Powertools (Python, TypeScript,
Java, .NET) provides Logger, Metrics (EMF) and Tracer with these conventions built in.

**Alerting philosophy.**

* Page on **symptoms** users feel (5xx rate, latency, canary down, SLO fast burn), ticket on
  **causes** (CPU, throttles, anomaly, slow burn). Causes without symptoms are not emergencies.
* Every alarm has an owner, a description that says what to look at first, and a threshold you
  can defend with the SLO. Alarms nobody acts on are deleted, not muted.
* One incident, one page: composite alarms group symptoms; `ActionsSuppressor` silences planned
  work; `TreatMissingData` is chosen per alarm (`notBreaching` for counts, `breaching` for the
  canary heartbeat).
* Prefer rates and percentiles over counts and averages; prefer anomaly detection for metrics
  with a daily rhythm.

**SLIs, SLOs and error budgets, with numbers.** SLI = good events / total events. For the
availability SLO the SLI is `1 - 5XXError / Count`. SLO = 99.9% over a rolling 30 days. Error
budget = 0.1% of requests. At 10 million requests/day (300 million/month) the budget is 300,000
failed requests per month, or, expressed as time, 43 minutes of total outage. Burn rate = error
ratio / 0.001. A burn rate of 1 spends the budget in exactly 30 days. The fast alarm fires at 14.4
(the 1-hour error ratio is 1.44%, which consumes 2% of the monthly budget in one hour and would
exhaust it in 50 hours); the slow alarm at 6 (0.6% over 6 hours: 5% of the budget, exhausted in 5
days). Each burn-rate alarm pairs a long window (stable signal) with a short window (fast reset),
which is why there are four alarms and two composites. Application Signals computes the same
numbers (attainment, remaining budget, burn rates) in its SLO console and metrics; the metric-math
alarms exist so you can see the arithmetic and use it in accounts without Application Signals.

**Dashboards.** Designed top-down like a request: row 1 is what users experience (RED for the API),
row 2 breaks it down by route, row 3 shows the function, row 4 shows logs and the alarm states. The
infrastructure dashboard is for capacity and for the telemetry pipeline itself (yes, monitor the
monitoring). The SLO dashboard is for the weekly review, not for incidents.

**Traces and OpenTelemetry.** Lambda and API Gateway send segments to X-Ray natively. On ECS,
EKS or EC2 run the **AWS Distro for OpenTelemetry (ADOT) collector** as a sidecar or DaemonSet:
applications instrumented with the OpenTelemetry SDK (or auto-instrumentation agents) export OTLP
to the collector, which exports traces to X-Ray, metrics to CloudWatch (EMF exporter) or Amazon
Managed Prometheus, and logs to CloudWatch. **Application Signals** builds on the same collector
with the CloudWatch agent: enable it on ECS/EKS/EC2/Lambda and it discovers services, emits
standard latency/fault/error metrics per operation and dependency, and lets you create SLOs on
them without custom code. This pattern uses CloudWatch metrics as SLIs so it works with the plain
sample function; on a containerised service prefer the Application Signals metrics.

**Cross-account.** In a multi-account organisation deploy layer 30 in the monitoring account with
`SourceAccountIds` and in each workload account with `MonitoringAccountSinkArn`; the monitoring
account's dashboards and alarms then reference source-account metrics by account id.

## Deployment

Prerequisites:

* AWS CLI v2 with permissions to create the resources (admin in a sandbox account is simplest).
* No VPC is needed; everything is serverless.
* Optional: a Slack workspace authorised once in the AWS console (Amazon Q Developer in chat
  applications, formerly AWS Chatbot) if you set `SlackWorkspaceId` / `SlackChannelId`.
* Layer 10 sets the account-level API Gateway CloudWatch role (a singleton per account and
  Region). If another stack manages it, remove `ApiGatewayAccount` and the `DependsOn` on the stage.

Stack order and what each layer creates:

| Layer | Stack suffix | Creates | Typical time |
|---|---|---|---|
| `00-logging.yaml` | `-00-logging` | KMS key, 4 log groups (data protection, field indexes), archive bucket, Firehose + roles, 2 subscription filters, 3 metric filters, 6 saved queries, log anomaly detector | 3 min |
| `10-metrics-alarms.yaml` | `-10-metrics-alarms` | page/ticket topics (+ Slack), sample Lambda + API Gateway, 8 alarms, anomaly detector, 2 Contributor Insights rules, composite alarm with suppressor | 3 min |
| `20-tracing-rum-synthetics.yaml` | `-20-tracing-rum-synthetics` | X-Ray group + 2 sampling rules, EventBridge rule, Cognito identity pool + guest role, RUM app monitor, canary bucket + role + 2 canaries, 3 alarms | 3 min |
| `30-slo-dashboards.yaml` | `-30-slo-dashboards` | Application Signals discovery + 2 SLOs, 4 burn-rate alarms + 2 composites, 3 dashboards, optional OAM sink/link | 2 min |

Deploy dev with defaults:

```bash
export AWS_REGION=us-east-1
scripts/deploy-pattern.sh patterns/21-observability-stack dev
# or: make deploy PATTERN=patterns/21-observability-stack ENV=dev
```

Deploy prod (edit `parameters/prod/*.json` first: e-mail addresses, RUM domain, heartbeat URL):

```bash
scripts/deploy-pattern.sh patterns/21-observability-stack prod
```

Useful overrides:

```bash
# Slack channel for both topics (workspace must be authorised in the console first)
ONLY=10-metrics-alarms scripts/deploy-pattern.sh patterns/21-observability-stack dev \
  SlackWorkspaceId=T0123ABCD SlackChannelId=C0123ABCD

# Monitoring account: create the sink and allow two workload accounts to link
ONLY=30-slo-dashboards scripts/deploy-pattern.sh patterns/21-observability-stack prod \
  SourceAccountIds=111111111111,222222222222
# Workload account: link to the sink
ONLY=30-slo-dashboards scripts/deploy-pattern.sh patterns/21-observability-stack prod \
  MonitoringAccountSinkArn=arn:aws:oam:us-east-1:123456789012:sink/REPLACE
```

Notes:

* Two patterns deployed with the same `PROJECT_NAME` in one account and Region collide on export
  names (`-KmsKeyArn`, `-AlarmTopicArn`, `-ApiUrl`...). Use a different `PROJECT_NAME` per pattern.
* E-mail subscriptions must be confirmed from the inbox before notifications flow.
* The RUM snippet (copy it from the RUM console, "JavaScript snippet") must be added to the web
  page served from `RumDomain`; the sample API has no web page, so RUM shows data only once you
  embed the snippet in a site of yours.
* Anomaly detection models need a few days of data (about two weeks for weekly seasonality) before
  the band is meaningful.

## Validation

Functional (dev):

```bash
API=$(aws cloudformation describe-stacks --stack-name app-patterns-dev-observability-stack-10-metrics-alarms \
  --query "Stacks[0].Outputs[?OutputKey=='ApiUrl'].OutputValue" --output text)

curl -si -H 'X-Correlation-Id: demo-001' -H 'X-User-Id: alice' "$API/health" | grep -i -E 'HTTP/|x-correlation-id'
curl -s -X POST "$API/checkout"                 # {"orderId": ...}
curl -s "$API/inventory/sku-42"                 # {"sku": "sku-42", "available": ...}
curl -s -o /dev/null -w '%{http_code}\n' "$API/checkout?fail=1"     # 500, logged at ERROR level
curl -s -o /dev/null -w '%{time_total}\n' "$API/checkout?slow=1500"  # ~1.6 s

# Follow one request through the logs (structured logging + correlation id)
LG=/app-patterns/dev/observability/app
QID=$(aws logs start-query --log-group-name $LG --start-time $(($(date +%s)-900)) --end-time $(date +%s) \
  --query-string 'fields @timestamp, level, message, route, status, ms, traceId | filter correlationId = "demo-001"' \
  --query queryId --output text); sleep 5; aws logs get-query-results --query-id $QID --output table

# EMF metrics exist per route
aws cloudwatch list-metrics --namespace app-patterns/dev --metric-name Latency --output table

# Data protection: an e-mail address in a log line is masked and audited
curl -s -H 'X-User-Id: someone@example.com' "$API/health" > /dev/null
sleep 30; aws logs filter-log-events --log-group-name $LG --filter-pattern '"anonymous"' --limit 1 >/dev/null
aws logs filter-log-events --log-group-name $LG --filter-pattern 'example.com' --limit 5 --query 'events[].message'
# expected: the user field shows ********* instead of the address; the audit log group has a finding
```

Failure injection (game day; watch the service and SLO dashboards while you do this):

```bash
# 1. Error storm: 5% of checkout calls fail -> 5xx-rate alarm (3 of 5 min), SERVICE-IMPAIRED pages,
#    the 1h and 5m burn-rate alarms climb past 14.4 within minutes (0.05 / 0.001 = burn rate 50).
ONLY=10-metrics-alarms scripts/deploy-pattern.sh patterns/21-observability-stack dev InjectedErrorRate=0.05 CodeRevision=2
hey -z 6m -q 5 -c 4 "$API/checkout"     # https://github.com/rakyll/hey ; ~20 req/s
aws cloudwatch describe-alarms --alarm-name-prefix app-patterns-dev --state-value ALARM \
  --query 'MetricAlarms[].AlarmName' --output table
aws cloudwatch describe-alarms --alarm-types CompositeAlarm --alarm-name-prefix app-patterns-dev \
  --query 'CompositeAlarms[].[AlarmName,StateValue]' --output table

# 2. Maintenance mode: suppress the composite, repeat the storm, no page is sent.
aws cloudwatch put-metric-data --namespace app-patterns/dev --metric-name MaintenanceMode --value 1
# (repeat every minute for the duration, e.g. with watch -n 55 ...). The suppressor alarm goes to
# ALARM; SERVICE-IMPAIRED shows "actions suppressed" in describe-alarms.

# 3. Recovery: back to 0% errors; the 5m burn alarm clears within minutes, the 1h alarm within an hour.
ONLY=10-metrics-alarms scripts/deploy-pattern.sh patterns/21-observability-stack dev InjectedErrorRate=0 CodeRevision=3

# 4. Top talker: one client sends 1,200 requests in under 5 minutes -> api-top-talker ticket,
#    and the Contributor Insights report lists your IP first.
hey -n 1200 -c 20 "$API/inventory/sku-1"

# 5. Canary: break the API on purpose by throttling the stage to 0 and wait for the canary alarm.
aws apigateway update-stage --rest-api-id $(aws cloudformation describe-stacks \
  --stack-name app-patterns-dev-observability-stack-10-metrics-alarms \
  --query "Stacks[0].Outputs[?OutputKey=='ApiId'].OutputValue" --output text) --stage-name v1 \
  --patch-operations op=replace,path=/*/*/throttling/rateLimit,value=0 op=replace,path=/*/*/throttling/burstLimit,value=0
# Restore with the same command and value=100 / value=200 (or redeploy layer 10).
```

Expected observations: test 1 turns `api-5xx-rate`, `lambda-errors`, `log-errors`, both fast-burn
alarms and `SERVICE-IMPAIRED` red; the SLO dashboard's "budget remaining" drops and the "budget
consumed (running)" line climbs; X-Ray Insights may open an insight (ticket) after a few minutes.
Test 2 sends no page. Test 4 sends one ticket. Test 5 pages through the canary alarm within two
canary periods and shows 429s in the access log (status is a number, so `filter status = 429` works).

## Cleanup

```bash
# The archive bucket is retained by design; empty and delete it yourself when you are done.
aws s3 rm s3://app-patterns-dev-logs-<account>-<region> --recursive
aws s3 rm s3://app-patterns-dev-canary-<account>-<region> --recursive
scripts/destroy-pattern.sh patterns/21-observability-stack dev
aws s3 rb s3://app-patterns-dev-logs-<account>-<region>
```

The KMS key is retained (7-day pending deletion in dev, 30 in prod); schedule its deletion once
the archive bucket is gone. The Application Signals discovery resource leaves the service-linked
role behind, which is harmless and shared by the account.

## Variations and related patterns

* **Instrument a real service instead of the sample.** Keep layers 00, 20 and 30; in layer 10
  replace the Lambda + API Gateway with your service and keep the alarm resources, pointing their
  dimensions at your ALB / ECS service / API. The [three-tier web app](../01-three-tier-web-app/)
  and [microservices on ECS Fargate](../03-microservices-ecs-fargate/) observability layers are
  the same alarms for those shapes.
* **ADOT collector on ECS/EKS.** Run the collector as a sidecar (ECS) or DaemonSet (EKS); export
  traces to X-Ray and metrics via the EMF exporter into the same namespace, and the dashboards
  here need only new dimension values. See [containers on EKS](../05-containers-eks/).
* **Application Signals end to end.** Enable the CloudWatch agent with Application Signals on the
  compute layer and change the SLO SLIs to the Application Signals `Latency` and `Fault` metrics
  (`KeyAttributes` on the SLO). The console then draws the service map with SLO status per node.
* **Metric streams to a third-party platform.** Add a CloudWatch metric stream (Firehose to an
  HTTP endpoint) and a Logs subscription to the vendor; keep the SLO alarms here as the source of
  truth for paging.
* **Business KPIs as EMF.** Emit `OrdersPlaced`, `CartValue` next to the RED metrics; an anomaly
  detection alarm on orders per minute catches problems no infrastructure metric sees.
* **Central monitoring account.** Layer 30's OAM sink/link plus [hub-and-spoke networking](../18-hub-and-spoke-networking/)
  for the account structure; see also [security baseline](../20-security-baseline/) for the audit
  account that receives CloudTrail and Config.
* **Chaos and game days.** [Resilience testing](../17-resilience-testing/) uses the alarms defined
  here as the stop conditions for fault injection experiments.
* **Operational playbooks** for the scenarios these alarms surface ("site is slow", "error rate up
  after deploy") live in [docs/playbooks](../../docs/playbooks/).

## Real-world examples

* **E-commerce:** checkout availability SLO at 99.95% with a fast-burn page and a 5% RUM sample;
  Contributor Insights on top client IPs doubles as the first bot detector during sales.
* **Banking / fintech:** data protection policies with `CreditCardNumber`, `IBAN` and national id
  identifiers on every log group; 7-year S3 archive with Glacier; access logs with numeric status
  feed a monthly regulatory availability report from Athena.
* **SaaS (B2B):** per-tenant SLOs from EMF metrics with a `Tenant` dimension for the top 20
  customers only (cardinality), Contributor Insights for the long tail; error budget per tenant
  decides who gets the proactive call.
* **Media / streaming:** RUM web vitals (LCP, CLS) per page and per country drive the CDN
  configuration; synthetic canaries from several Regions confirm the player loads.
* **Public sector:** a central monitoring account with OAM links from 40 agency accounts; one
  team owns the dashboards and paging policy, agencies keep ownership of their workloads.
* **Telco:** anomaly detection on request volume per API detects a broken app release (traffic
  drop) hours before support tickets arrive.

## References

* [AWS Well-Architected: Operational Excellence pillar](https://docs.aws.amazon.com/wellarchitected/latest/operational-excellence-pillar/welcome.html)
* [CloudWatch Logs: analyzing log data with Logs Insights](https://docs.aws.amazon.com/AmazonCloudWatch/latest/logs/AnalyzingLogData.html)
* [CloudWatch Logs: field indexes](https://docs.aws.amazon.com/AmazonCloudWatch/latest/logs/CloudWatchLogs-Field-Indexing.html)
* [CloudWatch Logs: data protection policies and managed data identifiers](https://docs.aws.amazon.com/AmazonCloudWatch/latest/logs/mask-sensitive-log-data.html)
* [CloudWatch Logs: log anomaly detection](https://docs.aws.amazon.com/AmazonCloudWatch/latest/logs/LogsAnomalyDetection.html)
* [CloudWatch Logs: subscription filters with Amazon Data Firehose](https://docs.aws.amazon.com/AmazonCloudWatch/latest/logs/SubscriptionFilters.html)
* [Amazon Data Firehose: decompression and message extraction of CloudWatch Logs](https://docs.aws.amazon.com/firehose/latest/dev/Message_extraction.html)
* [CloudWatch Embedded Metric Format specification](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/CloudWatch_Embedded_Metric_Format_Specification.html)
* [Powertools for AWS Lambda (Python): Logger, Metrics, Tracer](https://docs.powertools.aws.dev/lambda/python/latest/)
* [CloudWatch alarms based on metric math expressions](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/Create-alarm-on-metric-math-expression.html)
* [CloudWatch anomaly detection](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/CloudWatch_Anomaly_Detection.html)
* [CloudWatch composite alarms and actions suppression](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/Create_Composite_Alarm.html)
* [CloudWatch Contributor Insights](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/ContributorInsights.html)
* [CloudWatch Application Signals: service level objectives and burn rates](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/CloudWatch-ServiceLevelObjectives.html)
* [CloudWatch Synthetics canaries](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/CloudWatch_Synthetics_Canaries.html)
* [CloudWatch RUM](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/CloudWatch-RUM.html)
* [AWS X-Ray sampling rules](https://docs.aws.amazon.com/xray/latest/devguide/xray-console-sampling.html)
* [AWS X-Ray Insights](https://docs.aws.amazon.com/xray/latest/devguide/xray-console-insights.html)
* [AWS Distro for OpenTelemetry](https://aws-otel.github.io/docs/introduction)
* [CloudWatch cross-account observability (OAM)](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/CloudWatch-Unified-Cross-Account.html)
* [Amazon Q Developer in chat applications (AWS Chatbot) with CloudWatch alarms](https://docs.aws.amazon.com/chatbot/latest/adminguide/what-is.html)
* [Google SRE Workbook: alerting on SLOs (multi-window, multi-burn-rate)](https://sre.google/workbook/alerting-on-slos/)
* [Amazon CloudWatch pricing](https://aws.amazon.com/cloudwatch/pricing/)
