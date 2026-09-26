# 02. Serverless web application

`Pillars: Performance · Cost · Sustainability` · `Complexity: medium` · `Cost tier: $ (dev ≈ USD 25/month, prod ≈ USD 300-450/month at 10M requests)`

A web application with no servers to patch, scale or pay for while idle: a single-page app served
from S3 through CloudFront, a REST API on API Gateway protected by Cognito and AWS WAF, business
logic in Lambda, data in a single DynamoDB table, and asynchronous side effects driven by DynamoDB
Streams. Every component is billed per request and scales from zero to thousands of requests per
second without a capacity decision.

## TL;DR

* Users load the SPA from CloudFront (private S3 bucket, Origin Access Control). A CloudFront
  Function rewrites client-side routes to `index.html`; a second one proxies `/api/*` to API Gateway
  so the browser talks to one origin and CORS never enters the picture.
* Cognito issues JWTs. API Gateway validates them with a Cognito authorizer, validates request
  bodies against a JSON schema, throttles per stage and per API key, logs every request, traces with
  X-Ray, and only then invokes Lambda. Bad tokens and bad payloads never cost an invocation.
* One Python 3.12 / arm64 function handles the CRUD routes behind a `live` alias. In prod the alias
  carries provisioned concurrency so the p99 does not include cold starts.
* DynamoDB on-demand with a single-table design, point-in-time recovery, TTL, a GSI and a stream.
  A second function consumes the stream (change data capture) and publishes business metrics; a
  dead-letter queue catches records that fail after retries.
* Fourteen alarms, a composite "API unhealthy" alarm, an optional canary and a dashboard. Four
  CloudFormation layers deployable with one command; `Environment=prod` adds provisioned
  concurrency, WAF block mode, threat protection, deletion protection and longer retention.

## Problem and context

A product team is building a customer-facing application: a booking site, a customer portal, a
back-office tool, the API behind a mobile app. Traffic is uneven (quiet nights, bursts around
campaigns or business hours) and the team is small. Nobody wants to own operating systems, capacity
planning or a 3 a.m. page because a disk filled up. They do want authentication that passes a
security review, an API that cannot be brought down by one misbehaving client, and a bill that
follows usage.

The three-tier answer ([pattern 01](../01-three-tier-web-app/)) works, but its floor is two
instances, a load balancer and a database running 24/7 whether anyone uses them or not. This pattern
removes that floor: compute, API front door and database are managed services that charge per
request. The trade is a different programming model (short-lived, stateless handlers; key/value
data modelling) and new things to understand (cold starts, concurrency limits), made explicit below.

## When to use it / when not to use it

Use it when:

* Traffic is spiky, unpredictable or low most of the time: paying per request beats paying for
  idle instances until you are well into millions of requests per day. The team wants to ship
  features, not manage fleets: no AMIs, no agents, no patch windows.
* Request handling is short (milliseconds to a few seconds) and stateless, and the data model fits
  key/value access patterns (fetch by id, list by owner, time-ordered feeds).
* You need to go from prototype to production without re-architecting: the same templates serve a
  hackathon and a 100 requests-per-second product.

Do not use it when:

* Load is constant and high 24/7. Above roughly 50-100 million requests per month of steady traffic,
  a provisioned fleet ([pattern 01](../01-three-tier-web-app/) or
  [microservices on ECS Fargate](../03-microservices-ecs-fargate/)) is usually cheaper per request
  and avoids per-request pricing that never flattens.
* Requests run long. Lambda stops at 15 minutes and API Gateway at 29 seconds; long batch jobs
  belong in [batch processing](../09-batch-processing/) or Step Functions.
* You need long-lived connections (gRPC streaming), GPUs or more than 10 GB of memory per request,
  or the data model is deeply relational with ad-hoc joins: DynamoDB rewards known access patterns;
  use Aurora Serverless v2 (data layer of [pattern 03](../03-microservices-ecs-fargate/)) or add a
  [data lake](../10-data-lake-analytics/) for analysts.
* The site is static or can be pre-rendered: [static website with CDN](../04-static-website-cdn/)
  is simpler still.

## Architecture

```mermaid
flowchart TB
    User([Browser / mobile app]) -->|HTTPS| CF[CloudFront<br/>edge cache, TLS, HTTP/3<br/>security headers]
    CF -->|/ , /route  -> /index.html<br/>CloudFront Function| S3[(S3 SPA bucket<br/>private, OAC, versioned)]
    CF -->|/api/* -> strip prefix<br/>CloudFront Function| WAF[AWS WAF regional<br/>managed rules + rate limit]
    User -->|sign in, SRP| COG[Amazon Cognito<br/>user pool + SPA client<br/>hosted UI]
    WAF --> APIGW[API Gateway REST, regional<br/>Cognito authorizer, request validation<br/>throttling, usage plan, access logs, X-Ray]
    APIGW -->|AWS_PROXY| ALIAS[Lambda alias live<br/>provisioned concurrency in prod]
    ALIAS --> FN[API function<br/>Python 3.12, arm64]
    FN -->|PutItem / Query| DDB[(DynamoDB table<br/>on-demand, PITR, TTL, GSI, CMK)]
    DDB -->|stream: INSERT / REMOVE| PROC[Stream processor function]
    PROC -->|EMF metrics| CW[CloudWatch<br/>alarms, dashboard, logs]
    PROC -.->|after retries| DLQ[SQS dead-letter queue]
    KMS[KMS customer-managed key] -.-> DDB
    KMS -.-> S3
    KMS -.-> DLQ
    CW -.-> SNS[SNS alarm topic]
```

## Components

| Service | Role in this pattern | Why this service | Alternatives |
|---|---|---|---|
| Amazon CloudFront | Serves the SPA from the edge, terminates TLS, adds security headers (CSP, HSTS), proxies `/api/*` to API Gateway so the app is same-origin. | One hostname for app and API, edge caching for assets, DDoS absorption, HTTP/3 and Brotli for free. | Serve the SPA from API Gateway or S3 website hosting (no TLS on custom domains, public bucket). |
| CloudFront Functions | Two tiny JavaScript functions: rewrite extension-less paths to `/index.html`; strip `/api` before forwarding to the API. | Sub-millisecond, ~USD 0.10 per million invocations, no cold start. Enough for URL manipulation. | Lambda@Edge (when you need network calls, larger code or response bodies). |
| Amazon S3 | Stores the built SPA. Private, versioned, SSE-KMS, lifecycle on old versions. | Eleven nines of durability for a few cents; versioning makes a bad deploy reversible with one command. | Amplify Hosting (adds CI/CD and previews). |
| Amazon Cognito | User directory, sign-up/sign-in with SRP, optional TOTP MFA, hosted UI, JWT issuance, threat protection in the PLUS plan. | Standards-based OIDC without running an identity server; the API Gateway authorizer understands its tokens natively. | Third-party IdP (Auth0, Okta, Entra ID) via API Gateway JWT/Lambda authorizer. |
| AWS WAF | Regional web ACL on the API stage (rate limit, IP reputation, common rules, known bad inputs) plus an optional CloudFront-scope ACL. Count in dev, block in prod. | Stops the noisy 90% of attacks before they consume API Gateway or Lambda capacity. | Application-level filtering only; third-party WAF. |
| Amazon API Gateway (REST) | HTTPS front door: Cognito authorizer, JSON schema validation, stage throttling, usage plans and API keys, access logs, per-method metrics, X-Ray tracing, gateway responses with CORS. | The only managed API front door with WAF, request validation, caching and usage plans. | HTTP API (cheaper, faster, fewer features; see trade-offs below), ALB + Lambda target, Lambda function URLs. |
| AWS Lambda | API handler behind an alias (versions, provisioned concurrency), stream processor with retries and DLQ. Python 3.12 on arm64, structured JSON logs, X-Ray active tracing. | Zero idle cost, automatic scaling per request, per-millisecond billing; Graviton is ~20% cheaper. | Fargate (constant load, long requests), App Runner. |
| Amazon DynamoDB | System of record. Single table (`pk`/`sk`), GSI for cross-user listing, on-demand capacity, PITR, TTL, CMK encryption, streams, deletion protection in prod. | Single-digit millisecond latency at any scale, no connections to pool, no capacity to provision, backups without performance impact. | Aurora Serverless v2 (relational), DocumentDB (documents with rich queries). |
| Amazon SQS | Dead-letter queue for records the stream processor cannot handle. | Durable parking lot for failures with 14-day retention; alarm on depth. | EventBridge / SNS on-failure destinations. |
| AWS KMS | One customer-managed key for DynamoDB, S3, SQS, SNS and log groups. | Audit trail, rotation, revocation. | AWS-managed keys. |
| Amazon CloudWatch | Alarms (API, Lambda, DynamoDB, SQS, WAF), composite alarm, dashboard, log groups with retention, EMF business metrics, optional Synthetics canary. | Native metrics for every service here; metric math turns counts into rates. | Third-party observability platforms. |
| AWS X-Ray | Traces from API Gateway through Lambda to DynamoDB. | Shows where the 800 ms went when the dashboard says p99 is up. | OpenTelemetry to a third-party backend. |
| Amazon SNS | Alarm fan-out. | Decouples alarms from the paging channel. | EventBridge to an incident tool. |

## Request and data flow

1. The browser requests `https://app.example.com/items/42`. The SPA routing function sees no file
   extension and rewrites the URI to `/index.html`, served from the edge cache or fetched from S3
   with a SigV4-signed request (OAC). Hashed assets (`/assets/app.3f2a1.js`) are cached for a year.
2. The app signs the user in with Cognito (SRP through the Amplify SDK, or the hosted UI with the
   authorization code + PKCE flow) and receives id, access (60 min) and refresh (30 days) tokens.
3. The app calls `GET /api/items` with `Authorization: Bearer <access token>`. CloudFront runs the
   API prefix function (`/api/items` becomes `/items`), forwards all headers except `Host`, and
   never caches (`CachingDisabled`).
4. AWS WAF evaluates the request (rate limit, IP reputation, common and known-bad-input rules).
   In prod a match blocks with 403; in dev it is counted so you can tune before blocking.
5. API Gateway checks the token with the Cognito authorizer: signature, expiry, issuer, and the
   `aws.cognito.signin.user.admin` scope. Results are cached for 5 minutes per token. Then the
   request validator checks the body against the `Item` model. Then throttling applies (stage limits
   plus the usage plan if an API key is presented). Failures return 401/400/429 with CORS headers.
6. API Gateway invokes the `live` alias of the API function with the full request (`AWS_PROXY`).
   In prod a provisioned environment answers; in dev a warm environment or a cold start (~200-400 ms
   for this function) does.
7. The handler identifies the user by the `sub` claim, builds keys (`USER#<sub>` / `ITEM#<id>`) and
   calls DynamoDB: `Query` for lists, `GetItem` for one item, a conditional `PutItem` for creation
   (the `Idempotency-Key` header makes retries safe), `DeleteItem` for deletion. It writes one
   structured JSON log line per request and returns.
8. DynamoDB writes the change to the table's stream. Within seconds Lambda polls the stream, filters
   to `INSERT`/`REMOVE` events, and invokes the processor with a batch. The processor emits an
   Embedded Metric Format line that becomes the `ItemsCreated`/`ItemsDeleted` metrics.
9. If the processor throws, Lambda retries the batch, bisects it to isolate the bad record, and
   after three attempts sends the record's position to the SQS dead-letter queue. The
   `processor-dlq-not-empty` alarm fires within a minute.
10. Items carry `expiresAt`; DynamoDB deletes expired items in the background at no cost, which
    produces `REMOVE` stream events, which the processor counts.

## Well-Architected review

### Operational Excellence

* **OPS 4/OPS 8 (observability):** API access logs in JSON with the caller's `sub`, Lambda JSON logs
  with request ids, X-Ray traces across the three hops, business metrics from EMF, fourteen alarms
  and a dashboard that reads like a request. Every alarm description says what to check first.
* **OPS 5 (flow into production):** four templates, one deploy script, dev and prod differ by a
  parameter. Templates pass `cfn-lint` in CI. Code changes are versioned (`CodeRevision`) and the
  alias moves atomically.
* **OPS 6 (deployment risk):** the Lambda alias is the deployment unit. Rolling back is pointing the
  alias at the previous version; CodeDeploy can drive linear or canary alias shifts (see
  [CI/CD pipeline](../23-ci-cd-pipeline/)). API Gateway deployments are immutable snapshots.
* **OPS 7 (readiness):** the Validation section includes a poison-record test that exercises the
  retry, bisect and DLQ path before it happens in production.

### Security

* **SEC 2/SEC 3 (identities and permissions):** Cognito owns user identity; the API never sees a
  password. Each function has its own IAM role scoped to its log group, the table (and its indexes),
  the stream or the queue, and the KMS key only via the services that need it (`kms:ViaService`).
* **SEC 4 (detection):** API access logs, WAF logs with `authorization`/`x-api-key` redacted,
  CloudFront standard logs, X-Ray traces and CloudTrail (account level) reconstruct any request.
* **SEC 5/SEC 6 (network and compute protection):** the API accepts requests only after WAF and the
  authorizer; the S3 bucket is reachable only by this distribution; the SPA's CSP restricts where
  the browser may connect. There is no VPC because there is nothing in it: Lambda reaches DynamoDB
  over the AWS network with IAM, not with a security group, and there is no OS to patch.
* **SEC 8 (data at rest):** DynamoDB, S3, SQS, SNS and log groups use the pattern's CMK with rotation.
* **SEC 9 (data in transit):** TLS 1.2+ at CloudFront (`redirect-to-https` for the app,
  `https-only` for the API), HTTPS-only origin to API Gateway, S3 bucket policy denies non-TLS.
  HSTS with preload tells browsers never to try HTTP.
* **SEC 10 (incident response):** WAF blocked-spike alarm and logs; revoking a user's refresh token
  or disabling the user in Cognito ends their sessions within the access token lifetime (60 min).

### Reliability

* **REL 1 (quotas):** the Lambda account concurrency limit (1,000 by default) is the quota that
  bites first; the throttles alarm shows it. `ReservedConcurrency` protects downstreams and
  `ProvisionedConcurrency` guarantees a floor. API Gateway's 10,000 rps account limit is shared by
  all APIs in the Region.
* **REL 4/REL 5 (distributed system interactions):** idempotent `POST` via `Idempotency-Key` and a
  conditional write; the SDK retries DynamoDB throttles with backoff; API Gateway throttling and WAF
  rate limits protect the backend from a single client.
* **REL 6 (monitoring):** rate-based alarms (5xx %, error %) that hold at any traffic level, p99
  latency alarms at two hops (API and function), throttling alarms, DLQ depth, iterator age.
* **REL 7 (adapt to demand):** every component scales per request; there is no autoscaling policy
  to tune. Provisioned concurrency can itself be scheduled or target-tracked with Application Auto
  Scaling for known peaks.
* **REL 9 (backups):** DynamoDB point-in-time recovery (7 days dev, 35 prod), S3 versioning, 14-day
  DLQ retention, `Retain` deletion policies in prod for the table, bucket and user pool.
* **REL 10/REL 11 (fault isolation and component failure):** all services are Regional and
  multi-AZ by construction; an AZ failure is invisible to this pattern. The asynchronous path is
  isolated from the synchronous one: a broken processor never slows the API.
* **REL 13 (DR):** single Region as shipped. Multi-Region needs DynamoDB global tables, a second
  API stack and Route 53 routing; see [multi-Region active-active](../15-multi-region-active-active/).

### Performance Efficiency

* **PERF 1/PERF 2 (selection):** arm64 Lambda at 512 MB (1,024 MB in prod) balances CPU and cost for
  an I/O-bound handler; use AWS Lambda Power Tuning to find your function's sweet spot. Provisioned
  concurrency removes cold starts from the p99 in prod.
* **PERF 3 (data):** single-table DynamoDB with keys designed for the access patterns (my items,
  one item, all items newest-first); `Query` with `Limit` instead of scans; TTL instead of delete
  jobs; on-demand capacity that follows traffic.
* **PERF 4/PERF 5 (networking and process):** CloudFront terminates TLS near the user and keeps warm
  connections to API Gateway; app and API share an origin, so no pre-flight requests; Brotli and
  HTTP/3. The dashboard puts API latency, integration latency and function duration side by side,
  so the gap (authorizer, cold starts, API Gateway overhead) is visible at a glance.

### Cost Optimization

* **COST 5/COST 6 (service and size selection):** everything is billed per request; dev costs
  essentially the WAF fixed fee. Arm64 saves ~20% on Lambda; API Gateway REST is USD 3.50 per
  million requests versus USD 1.00 for HTTP API, a trade explained below.
* **COST 7 (pricing models):** provisioned concurrency is cheaper per GB-second than on-demand once
  utilisation is above ~60%; Compute Savings Plans also cover Lambda.
* **COST 8 (data transfer):** CloudFront to API Gateway/S3 transfer is free; `PriceClass_100` in dev.
* **COST 3/COST 9 (monitoring, supply and demand):** no idle capacity exists to right-size; the
  levers are memory size, provisioned concurrency count and log retention. Tags on every resource
  split the bill; a billing alarm is the natural companion (see
  [cost optimization](../22-cost-optimization/)).

### Sustainability

* **SUS 2 (align to demand):** compute runs only while a request is being served; the table scales to
  zero traffic; TTL removes stale data automatically.
* **SUS 4 (data management):** log retention limits, S3 noncurrent-version expiry, TTL.
* **SUS 5 (hardware):** Graviton (arm64) functions use up to 60% less energy for the same work (AWS
  figures); managed services share hardware across millions of tenants at far higher utilisation
  than dedicated instances.

## Failure modes and resilience

| Failure | Blast radius | Detection | Mitigation (built in) |
|---|---|---|---|
| Bug in the API function (exception, timeout) | Affected routes return 502/500 | `api-function-errors` (rate), `api-5xx-rate`, JSON logs at level ERROR | Point the alias back at the previous version (`update-alias`); requests in flight are independent |
| Cold-start latency spike after idle or a traffic step | p99 up by 200-500 ms for a minute | `api-latency-p99` vs `api-function-duration-p99` gap on the dashboard | Provisioned concurrency in prod; `pc-spillover` alarm when it is exhausted |
| Account concurrency exhausted (another workload's burst) | 429/502 for a share of requests | `api-function-throttles` | Reserved concurrency guarantees this function's share; request a quota increase |
| Bad client (loop, scraper, credential stuffing) | Would consume quota and money | WAF `BlockedRequests`, `api-4xx-rate`, access logs by IP | WAF rate limit (block in prod), stage throttle, usage plan quota per API key, authorizer cache |
| Expired or forged token | 401 for that client only | `api-4xx-rate` if widespread (frontend bug) | Authorizer rejects before Lambda; refresh token flow; token revocation |
| Hot partition key (one user hammering the table) | Throttled requests for that key | `table-write-throttles`, Contributor Insights (prod) | SDK retries with backoff; redesign keys (write sharding) if persistent |
| Poison record in the stream | Processing of that shard stalls until isolated | `processor-errors`, `processor-iterator-age`, `processor-dlq-not-empty` | Bisect on error, 3 retries, 1-hour max record age, then DLQ; replay after fixing |
| DynamoDB or Lambda Regional incident | Full outage of the API | `table-system-errors`, canary, everything red | Not covered here; see DR patterns 12-15 |
| Accidental table deletion | Data loss | Stack event, application 4xx/5xx | Deletion protection in prod, `Retain` policy, PITR restore to a new table |
| Bad SPA deploy | Broken UI | Canary/synthetic on the SPA, user reports | S3 versioning: restore previous versions and invalidate `/index.html` |
| Cognito e-mail limit (50/day, default sender) | Sign-ups fail to verify | Cognito `EmailSendingLimitExceeded` in CloudTrail | Configure SES as the sender before launch |

Recovery objectives as shipped: **RPO ≈ 0** for infrastructure failure (all services are multi-AZ
and synchronously replicated), **RPO ≤ 1 second** for logical corruption (PITR to any second in the
window), **RTO ≈ 0** for AZ failure, **RTO ≈ 10-30 minutes** for a PITR restore (new table plus a
stack update to point at it), **RTO ≈ 1 minute** for a code rollback (alias update).

## Scaling and performance

* **Cold starts.** A cold start is the time Lambda needs to create an execution environment,
  download the code and run the initialisation code (imports, client creation) before the handler
  runs. For this Python function on arm64 it is roughly 200-400 ms; Java or large bundles can take
  seconds. Cold starts happen when concurrency rises (each new concurrent request needs a new
  environment) and after ~5-15 minutes of idleness. They affect the p99, rarely the p50. Keep
  initialisation small, create SDK clients outside the handler (as the code does) and avoid VPC
  attachment unless you need a VPC resource.
* **Provisioned concurrency.** Environments are initialised ahead of time and kept warm. Requests
  up to that concurrency see no cold start; beyond it, requests "spill over" to on-demand
  environments (the `pc-spillover` alarm). It is billed per GB-second whether used or not, so size
  it to the steady baseline (5 in the prod parameters) and let Application Auto Scaling
  (target tracking on `ProvisionedConcurrencyUtilization`, or a schedule for the 9 a.m. login
  storm) handle the rest. Provisioned concurrency applies to an alias or version, never to `$LATEST`.
* **Reserved concurrency and arithmetic.** Reserved concurrency is a cap (and a guaranteed share),
  not warm capacity: use it to protect a downstream or to stop a runaway function starving the
  account. Concurrency ≈ requests per second × average duration: 100 rps × 0.05 s = 5 environments,
  so the 1,000 default is 20,000 rps at 50 ms or 1,000 rps at 1 s. Fast handlers are the best
  scaling lever.
* **API Gateway.** Regional REST APIs handle 10,000 rps per account by default with a 5,000 burst.
  Stage throttling here is set lower on purpose; raise it with your quota. Response caching
  (0.5-237 GB clusters, per hour) can absorb read-heavy traffic before it reaches Lambda.
* **DynamoDB.** On-demand doubles capacity instantly up to twice the previous peak and adapts
  further within minutes. Per-partition limits (3,000 RCU / 1,000 WCU) are the real ceiling: spread
  writes over keys. Switch to provisioned capacity with autoscaling when traffic is predictable and
  utilisation is high (roughly 20-30% cheaper at steady load).
* **REST API vs HTTP API.** HTTP APIs cost USD 1.00 per million requests, add ~10 ms less latency
  and support JWT authorizers natively. REST APIs cost USD 3.50 per million and are the only option
  with AWS WAF integration, request/response validation and transformation, usage plans and API
  keys, response caching, private endpoints and canary deployments. This pattern needs WAF, usage
  plans and validation, so it uses REST; a purely internal or mobile-only API without those
  requirements should start with HTTP API.
* **Load testing.** Run `hey` or `k6` against a `staging` stack with `Environment=prod` shape and
  watch `ConcurrentExecutions`, `Throttles` and the DynamoDB throttle metrics before a launch.

## Security controls

| Layer | Control |
|---|---|
| Identity | Cognito user pool: e-mail usernames, 12-character passwords with complexity, optional TOTP MFA, verified-e-mail recovery, `PreventUserExistenceErrors`, token revocation, 60-minute access tokens, threat protection (PLUS plan, prod parameters). SPA client without secret, SRP and PKCE flows only |
| Edge | CloudFront TLS 1.2+, HTTP/3, custom response headers policy (CSP restricting connections to self and Cognito, HSTS 2 years with preload, X-Frame-Options DENY, X-Content-Type-Options, Referrer-Policy, Permissions-Policy, `Server` header removed); optional CloudFront-scope WAF |
| API | Regional WAF (rate limit, IP reputation, common rules, known bad inputs; block in prod); Cognito authorizer with scope check; JSON schema validation; stage throttling; usage plan quotas; access logs with `sub`; execution logs without request bodies (`DataTraceEnabled: false`) |
| Compute | No servers; per-function IAM roles scoped by ARN; KMS access only `ViaService`; X-Ray on; no secrets in environment variables (none are needed: IAM everywhere) |
| Data | DynamoDB SSE-KMS with the CMK, PITR, deletion protection in prod, TTL for data minimisation; S3 block public access, bucket owner enforced, OAC-only read, TLS-only policy, versioning; SQS SSE-KMS |
| Keys | One CMK, rotation on, key policy scoped to CloudWatch Logs, SNS, CloudFront and the account |
| Audit | API access logs, WAF logs (redacted auth headers), CloudFront logs (us-east-1), Lambda JSON logs, X-Ray traces, CloudTrail (account level) |

Not included, deliberately, to keep the pattern deployable in a fresh account: Amazon SES as the
Cognito e-mail sender (required before real users sign up), AWS Shield Advanced, Amazon Inspector
Lambda scanning, GuardDuty Lambda protection and Security Hub (see
[security baseline](../20-security-baseline/)), and a Lambda authorizer for fine-grained
authorization (roles, tenants) on top of Cognito groups.

## Cost model

Indicative monthly cost in `us-east-1`, on-demand pricing, excluding data transfer out and free-tier
credits. Prod assumes 10 million API requests, 5 million writes, 20 million reads, 10 GB of data,
10,000 monthly active users and 1-minute canary runs. Use the
[AWS Pricing Calculator](https://calculator.aws/) for your numbers.

| Component | dev (as shipped, light use) | prod (as shipped, 10M requests) | Notes |
|---|---|---|---|
| API Gateway REST | ≈ 0-1 | ≈ 35 | USD 3.50 per million requests; HTTP API would be 10 |
| Lambda (requests + duration) | ≈ 0 (free tier) | ≈ 15 | arm64, 1,024 MB, ~100 ms average |
| Lambda provisioned concurrency | 0 | ≈ 45 | 5 environments x 1 GB, 24/7 |
| DynamoDB on-demand | ≈ 1 | ≈ 20 | Writes 1.25/M (x2 with the GSI), reads 0.25/M, storage, PITR |
| Cognito | 0 (ESSENTIALS, 10k MAU free) | 0 (ESSENTIALS) or ≈ 200 (PLUS at 10k MAU) | PLUS has no free tier; threat protection is the reason to pay |
| CloudFront | ≈ 0 | ≈ 10-20 | First TB and 10M requests/month free |
| AWS WAF (regional + CloudFront ACL) | ≈ 15 | ≈ 20-25 | 5 per ACL + 1 per rule + 0.60 per million requests |
| CloudWatch (alarms, logs, dashboard, EMF) | ≈ 3-5 | ≈ 15-25 | 14 alarms ≈ 1.4; logs ≈ 0.50/GB ingested |
| Synthetics canary | 0 (disabled) | ≈ 52 | 43,200 runs x 0.0012 |
| X-Ray | 0 (free tier) | ≈ 3 | Sampling at 5% after the first request per second |
| KMS, SQS, SNS | ≈ 2 | ≈ 5 | |
| **Total** | **≈ USD 25** | **≈ USD 220-250 (ESSENTIALS) / 420-450 (PLUS)** | |

Cost levers, from cheapest to hardest:

1. Run the canary every 5 minutes instead of every minute (USD 52 becomes 10); keep it off in dev.
2. Choose the Cognito plan deliberately: ESSENTIALS unless you need threat protection.
3. Right-size memory with Lambda Power Tuning; size provisioned concurrency to the baseline and
   schedule it (business hours only for internal apps). Compute Savings Plans cover both.
4. Drop to HTTP API if you do not need WAF, validation or usage plans (USD 3.50 to 1.00 per million).
5. Switch DynamoDB to provisioned capacity with autoscaling once traffic is predictable.

## Observability

**Metrics that matter, by hop**

| Hop | Metric | Healthy looks like | Alarm in layer 30 |
|---|---|---|---|
| Canary (optional) | `CloudWatchSynthetics/SuccessPercent` | 100 | < 90% for 10 min |
| WAF | `AWS/WAFV2/BlockedRequests` | Low, flat | > 1,000 in 5 min |
| API Gateway | `5XXError / Count` | < 0.1% | > 2% (parameter) for 3 of 5 min, when > 20 req/min |
| API Gateway | `4XXError / Count` | < 5% | > 25% for 2 of 3 x 5 min |
| API Gateway | `Latency` p99 | < 500 ms | > 2,000 ms (parameter) |
| Lambda API | `Errors / Invocations` | 0 | > 2% |
| Lambda API | `Throttles` | 0 | > 0 for 2 of 3 min |
| Lambda API | `Duration` p99 | < 500 ms | > 3,000 ms (parameter) |
| Lambda API (prod) | `ProvisionedConcurrencySpilloverInvocations` | 0 | > 10 in 5 min, 2 of 3 |
| Lambda processor | `Errors`, `IteratorAge` | 0, < 1 s | > 3 in 5 min; > 60 s for 3 of 5 min |
| SQS DLQ | `ApproximateNumberOfMessagesVisible` | 0 | > 0 |
| DynamoDB | `ReadThrottleEvents`, `WriteThrottleEvents`, `SystemErrors` | 0 | > 0 |

**Composite alarm.** `<project>-<env>-API-UNHEALTHY` = any of {API 5xx rate, API p99 latency,
function error rate, function throttles, canary}. Page on this one; the others are for diagnosis.

**Logs.** `/<project>/<env>/serverless/api-access` (one JSON line per request with `user`,
`status`, `latency`, `integrationLatency`, `wafStatus`, `xrayTraceId`),
`/<project>/<env>/serverless/api-function` (Lambda JSON format: runtime fields plus the handler's
request summary), `/<project>/<env>/serverless/stream-processor` (EMF lines),
`aws-waf-logs-<project>-<env>`, `/<project>/<env>/serverless/cloudfront` (us-east-1), and API
Gateway execution logs in `API-Gateway-Execution-Logs_<api-id>/<stage>` (INFO in dev, ERROR in prod).

Useful Logs Insights queries:

```
# API access logs: slowest routes in the last hour
fields @timestamp, method, path, status, latency, integrationLatency, user
| filter status like /^5/ or latency > 1000
| sort latency desc | limit 50

# API function: requests per user and status (the handler's summary line is JSON inside "message")
fields @timestamp, message
| filter message like /"event": "request"/
| parse message '"status": *,' as status
| parse message '"user": "*"' as user
| stats count() by user, status | sort count desc
```

**Traces.** X-Ray is active on the API stage and both functions. The service map shows API Gateway
→ Lambda → DynamoDB with latency percentiles per edge; open a slow trace to see whether time went to
the authorizer, initialisation (cold start segment) or the table call.

**Dashboard.** `<project>-<env>-serverless`: API requests and errors, API vs integration latency,
WAF, function invocations/errors/throttles, duration, concurrency vs provisioned, iterator age,
business metrics, DLQ depth, DynamoDB consumed capacity, latency and throttles.

## Deployment

Prerequisites:

* AWS CLI v2 configured with permissions to create the resources (admin in a sandbox account is
  simplest).
* Optional for a custom domain: a Route 53 hosted zone and an ACM certificate in `us-east-1` (for
  CloudFront).
* Layer 10 creates the API Gateway account-level CloudWatch role (`AWS::ApiGateway::Account`). If
  another stack in the account/Region already manages it, remove that resource and the `DependsOn`
  on the stage before deploying.

Stack order and what each layer creates:

| Layer | Stack suffix | Creates | Typical time |
|---|---|---|---|
| `00-foundation.yaml` | `-00-foundation` | KMS key, SNS topic, Cognito user pool + client + domain, DynamoDB table | 2-3 min |
| `10-api.yaml` | `-10-api` | Log groups, DLQ, IAM roles, two functions, version + alias, event source mapping, REST API, authorizer, validator, methods, deployment, stage, usage plan, WAF | 3-5 min |
| `20-frontend.yaml` | `-20-frontend` | S3 bucket + policy, OAC, two CloudFront Functions, response headers policy, distribution, optional WAF/logs/DNS | 5-10 min |
| `30-observability.yaml` | `-30-observability` | Alarms, composite alarm, optional canary, dashboard | 2 min |

Deploy dev with defaults:

```bash
export AWS_REGION=us-east-1
scripts/deploy-pattern.sh patterns/02-serverless-web-app dev
# or: make deploy PATTERN=patterns/02-serverless-web-app ENV=dev
```

Deploy prod (edit `parameters/prod/*.json` first: alarm e-mail, domain, hosted zone, certificate):

```bash
scripts/deploy-pattern.sh patterns/02-serverless-web-app prod
```

Upload a frontend. Any SPA build works; this minimal page is enough to prove the flow:

```bash
BUCKET=$(aws cloudformation describe-stacks --stack-name app-patterns-dev-serverless-web-app-20-frontend \
  --query "Stacks[0].Outputs[?OutputKey=='SiteBucketName'].OutputValue" --output text)
cat > /tmp/index.html <<'HTML'
<!doctype html><html lang="en"><head><meta charset="utf-8"><title>app-patterns 02</title></head>
<body><h1>app-patterns-on-aws / 02 serverless web app</h1>
<p>API health: <code id="h">loading</code></p>
<script>fetch('/api/health').then(r=>r.json()).then(j=>{document.getElementById('h').textContent=JSON.stringify(j)})</script>
</body></html>
HTML
# index.html must not be cached for long; hashed assets (dist/assets/*) should get max-age=31536000,immutable
aws s3 cp /tmp/index.html "s3://$BUCKET/index.html" --cache-control "no-cache" --content-type text/html
```

Register the CloudFront URL (`SiteUrl` output of layer 20) as an OAuth callback for the hosted UI:

```bash
ONLY=00-foundation scripts/deploy-pattern.sh patterns/02-serverless-web-app dev \
  "CallbackUrls=http://localhost:3000/,https://d111111abcdef8.cloudfront.net/"
```

Notes:

* Changing function code: edit the `ZipFile`, bump `CodeRevision`, redeploy layer 10. The new
  version is published and the `live` alias moves to it. Roll back with
  `aws lambda update-alias --function-name <fn> --name live --function-version <n>`.
* Changing API resources or methods: rename the `ApiDeployment` logical id (`ApiDeployment2`) so a
  new deployment snapshot is created; stage settings are unaffected.
* Two patterns deployed with the same `PROJECT_NAME` in the same account and Region collide on
  export names (`<project>-<env>-KmsKeyArn`, `-AlarmTopicArn`, ...). Use a different `PROJECT_NAME`
  per pattern.

## Validation

Functional:

```bash
STACK=app-patterns-dev-serverless-web-app
API=$(aws cloudformation describe-stacks --stack-name $STACK-10-api \
  --query "Stacks[0].Outputs[?OutputKey=='ApiUrl'].OutputValue" --output text)
POOL=$(aws cloudformation describe-stacks --stack-name $STACK-00-foundation \
  --query "Stacks[0].Outputs[?OutputKey=='UserPoolId'].OutputValue" --output text)
CLIENT=$(aws cloudformation describe-stacks --stack-name $STACK-00-foundation \
  --query "Stacks[0].Outputs[?OutputKey=='UserPoolClientId'].OutputValue" --output text)

curl -s "$API/health"                                       # {"status":"ok","version":"1"}
curl -s -o /dev/null -w '%{http_code}\n' "$API/items"      # 401: no token, Lambda never ran

# Create a test user and get an access token
aws cognito-idp admin-create-user --user-pool-id $POOL --username tester@example.com \
  --user-attributes Name=email,Value=tester@example.com Name=email_verified,Value=true --message-action SUPPRESS
aws cognito-idp admin-set-user-password --user-pool-id $POOL --username tester@example.com \
  --password 'Use-A-Long-Passphrase-1!' --permanent
TOKEN=$(aws cognito-idp initiate-auth --auth-flow USER_PASSWORD_AUTH --client-id $CLIENT \
  --auth-parameters USERNAME=tester@example.com,PASSWORD='Use-A-Long-Passphrase-1!' \
  --query AuthenticationResult.AccessToken --output text)

# CRUD with idempotency: the second POST with the same key returns 200 and the same item
curl -s -X POST "$API/items" -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
  -H "Idempotency-Key: order-1001" -d '{"name":"first item"}'
curl -s -X POST "$API/items" -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
  -H "Idempotency-Key: order-1001" -d '{"name":"first item"}' -w '\n%{http_code}\n'
curl -s "$API/items" -H "Authorization: Bearer $TOKEN"
curl -s "$API/items/order-1001" -H "Authorization: Bearer $TOKEN"

# Request validation: rejected by API Gateway (400) before Lambda
curl -s -X POST "$API/items" -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
  -d '{"title":"wrong field"}'

# Through CloudFront (same origin, /api prefix stripped by the CloudFront Function)
URL=$(aws cloudformation describe-stacks --stack-name $STACK-20-frontend \
  --query "Stacks[0].Outputs[?OutputKey=='SiteUrl'].OutputValue" --output text)
curl -s "${URL}api/health"
curl -s -o /dev/null -w '%{http_code}\n' "${URL}some/client/route"   # 200: index.html via the routing function
```

Resilience (game day; do these in dev first):

```bash
# 1. Poison record: the processor fails on items named "poison"; watch bisect, retries, then the DLQ.
curl -s -X POST "$API/items" -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
  -d '{"name":"poison"}'
DLQ=$(aws cloudformation describe-stacks --stack-name $STACK-10-api \
  --query "Stacks[0].Outputs[?OutputKey=='DeadLetterQueueUrl'].OutputValue" --output text)
sleep 120; aws sqs receive-message --queue-url $DLQ --max-number-of-messages 1   # shard + sequence number of the record
# Expected: processor-errors and processor-dlq-not-empty go to ALARM; the API never noticed.

# 2. Throttle the function: set reserved concurrency to 1 and load it; the throttles alarm fires.
FN=$(aws cloudformation describe-stacks --stack-name $STACK-10-api \
  --query "Stacks[0].Outputs[?OutputKey=='ApiFunctionName'].OutputValue" --output text)
aws lambda put-function-concurrency --function-name $FN --reserved-concurrent-executions 1
hey -z 60s -c 20 -H "Authorization: Bearer $TOKEN" "$API/items"      # https://github.com/rakyll/hey
aws lambda delete-function-concurrency --function-name $FN

# 3. WAF: a request that looks like an injection is counted (dev) or blocked (prod)
curl -s -o /dev/null -w '%{http_code}\n' "$API/health?id=1%27%20OR%201%3D1--"
```

Expected: in test 1 only the asynchronous alarms fire and the composite alarm stays OK (the
synchronous path is isolated); in test 2 `api-function-throttles` and `api-5xx-rate` fire and the
composite alarm goes to ALARM, then OK a few minutes after the limit is removed.

## Cleanup

```bash
# Empty the SPA bucket first (dev buckets are deleted with the stack)
aws s3 rm s3://app-patterns-dev-spa-<account>-<region> --recursive
aws s3 rm s3://app-patterns-dev-canary-<account>-<region> --recursive   # only if the canary was enabled
scripts/destroy-pattern.sh patterns/02-serverless-web-app dev
```

In prod the KMS key (30-day pending deletion), the DynamoDB table (deletion protection on), the user
pool and the SPA bucket are retained by design; delete them manually when you are sure.

## Variations and related patterns

* **HTTP API instead of REST:** replace the `AWS::ApiGateway::*` resources with
  `AWS::ApiGatewayV2::Api` + `Authorizer` (JWT) + `Route` + `Integration`; drop WAF, validation and
  the usage plan. One third of the price, ~10 ms faster.
* **Split the Lambdalith:** one function per route (or per bounded context) when teams, memory
  profiles or deployment cadences diverge. The alias/version mechanics stay the same.
* **Powertools:** add the AWS Lambda Powertools layer for `Logger`, `Tracer`, `Metrics` (EMF) and
  `Idempotency` (a DynamoDB-backed decorator that replaces the hand-rolled conditional write here).
* **Workflows and events:** orchestrate multi-step POSTs with Step Functions
  ([saga orchestration and CQRS](../11-saga-orchestration-cqrs/)); publish domain events to
  EventBridge instead of consuming the stream directly
  ([event-driven architecture](../06-event-driven-architecture/)).
* **Relational data:** swap DynamoDB for Aurora Serverless v2 with RDS Proxy (Lambda in a VPC); the
  data layer of [microservices on ECS Fargate](../03-microservices-ecs-fargate/) shows the cluster.
* **Caching:** API Gateway response caching or DynamoDB Accelerator (DAX) for read-heavy endpoints;
  see [caching strategies](../24-caching-strategies/).
* **Multi-tenant SaaS:** a `tenantId` claim plus a Lambda authorizer that scopes the DynamoDB key
  space per tenant; see [multi-tenant SaaS](../25-multi-tenant-saas/).
* **CI/CD:** CodeDeploy canary alias shifts (`Canary10Percent5Minutes`) with alarm-based rollback;
  see [CI/CD pipeline](../23-ci-cd-pipeline/).

## Real-world examples

* **Retail / e-commerce:** wish lists, order tracking and loyalty balances behind the storefront.
  Traffic follows campaigns; the idempotent POST prevents duplicate orders from double-clicks and
  retries.
* **Financial services:** a customer self-service portal (statements, card controls) with Cognito
  MFA enforced, threat protection on, WAF in block mode, 35-day PITR, and every request logged with
  the caller's identity for audit.
* **Media / publishing:** comment and reaction APIs with extreme spikes when a story breaks; on-demand
  DynamoDB and per-request Lambda scaling absorb the burst; the stream processor updates counters.
* **Healthcare:** appointment booking with encryption everywhere, TTL on temporary booking holds, and
  no servers in scope for the compliance review.

## References

* [AWS Well-Architected Framework: Serverless Applications Lens](https://docs.aws.amazon.com/wellarchitected/latest/serverless-applications-lens/welcome.html)
* [Amazon API Gateway: choosing between REST APIs and HTTP APIs](https://docs.aws.amazon.com/apigateway/latest/developerguide/http-api-vs-rest.html)
* [API Gateway: control access with Amazon Cognito user pools](https://docs.aws.amazon.com/apigateway/latest/developerguide/apigateway-integrate-with-cognito.html)
* [API Gateway: request validation](https://docs.aws.amazon.com/apigateway/latest/developerguide/api-gateway-method-request-validation.html)
* [API Gateway: usage plans and API keys](https://docs.aws.amazon.com/apigateway/latest/developerguide/api-gateway-api-usage-plans.html)
* [API Gateway: CloudWatch access logging](https://docs.aws.amazon.com/apigateway/latest/developerguide/set-up-logging.html)
* [AWS Lambda: understanding the execution environment lifecycle (cold starts)](https://docs.aws.amazon.com/lambda/latest/dg/lambda-runtime-environment.html)
* [AWS Lambda: provisioned concurrency](https://docs.aws.amazon.com/lambda/latest/dg/provisioned-concurrency.html)
* [AWS Lambda: reserved concurrency](https://docs.aws.amazon.com/lambda/latest/dg/configuration-concurrency.html)
* [AWS Lambda: advanced logging controls (JSON format)](https://docs.aws.amazon.com/lambda/latest/dg/monitoring-cloudwatchlogs-advanced.html)
* [AWS Lambda: using DynamoDB Streams as an event source](https://docs.aws.amazon.com/lambda/latest/dg/with-ddb.html)
* [Powertools for AWS Lambda (Python): idempotency](https://docs.powertools.aws.dev/lambda/python/latest/utilities/idempotency/)
* [Amazon DynamoDB: single-table design and best practices](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/best-practices.html)
* [Amazon DynamoDB: on-demand capacity mode](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/on-demand-capacity-mode.html)
* [Amazon DynamoDB: point-in-time recovery](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/PointInTimeRecovery.html)
* [Amazon Cognito: user pool feature plans](https://docs.aws.amazon.com/cognito/latest/developerguide/feature-plans-features-plus.html)
* [Amazon Cognito: using tokens with user pools](https://docs.aws.amazon.com/cognito/latest/developerguide/amazon-cognito-user-pools-using-tokens-with-identity-providers.html)
* [CloudFront Functions](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/cloudfront-functions.html)
* [CloudFront Origin Access Control for S3](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/private-content-restricting-access-to-s3.html)
* [CloudWatch Embedded Metric Format](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/CloudWatch_Embedded_Metric_Format_Specification.html)
* [AWS WAF: protecting API Gateway REST APIs](https://docs.aws.amazon.com/apigateway/latest/developerguide/apigateway-control-access-aws-waf.html)
