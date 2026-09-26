# 25. Multi-tenant SaaS (pooled isolation with tenant-scoped IAM)

`Pillars: Security · Cost Optimization · Operational Excellence` · `Complexity: high` · `Cost tier: $$ (dev ≈ USD 25/month, prod ≈ USD 350/month at 100 tenants and 5M requests)`

One deployment serves every customer (tenant). Identity, API, data and metering are shared, and
tenant isolation is enforced by IAM at request time rather than by separate stacks: the tenant id
travels in a signed JWT claim, the API function assumes a ceiling role with a session policy that
pins `dynamodb:LeadingKeys` to `TENANT#<tenantId>`, and the pooled DynamoDB table refuses every
read or write outside that prefix. Onboarding, tier changes and daily metering run as an
event-driven control plane next to the data plane.

## TL;DR

* One Amazon Cognito user pool for all tenants: `custom:tenantId` is immutable and set by the
  platform, `custom:tier` is mutable, groups mean role (`tenant-admin`, `member`), not tenant. A
  pre-token-generation Lambda copies tenantId, tier and role into the id and access tokens, so
  downstream services trust a signature, never a header.
* One API Gateway REST API with a Cognito authorizer identifies the tenant; one API key per tenant
  on a `basic` or `premium` usage plan meters it (20 rps and 10,000 calls a day versus 200 rps
  and 1,000,000). Regional AWS WAF adds managed rules and a per-IP rate limit.
* One pooled DynamoDB table (`pk = TENANT#<tenantId>`, tenant-prefixed GSI). The API Lambda has no
  table access of its own; it assumes `tenant-scoped` with a session policy that narrows access to
  one partition-key prefix, caches the credentials 10 minutes per tenant and tags the session so
  CloudTrail shows who read what.
* A Step Functions workflow onboards a tenant (registry record, first admin, API key on the right
  plan, `TenantOnboarded` event) with idempotent steps and compensation; a stream consumer moves
  the key when the tier changes; AppConfig feature flags carry `allowedTiers`.
* One Embedded Metric Format line per request gives Requests, Errors, LatencyMs and
  DataWrittenBytes per tenant; a daily job turns them into usage records; a Contributor Insights
  rule ranks tenants and drives the noisy-neighbour alarm. `SAAS-UNHEALTHY` is the alarm to page on.
* Four CloudFormation layers (`00-identity` to `30-observability`), one command; `Environment=prod`
  switches on the Cognito Plus plan, WAF block mode, deletion protection, table Contributor
  Insights, retention of every stateful resource and 365-day logs.

## Problem and context

An independent software vendor sells the same application to hundreds or thousands of companies.
One stack per customer (the "silo" model) is how most SaaS products start and how they stop
growing: every customer is a deployment to patch, a bill to explain and a set of alarms to watch,
and onboarding means running a pipeline instead of writing a row. The pooled model fixes the
economics (marginal cost of a tenant near zero, one fleet, one release) but concentrates the risk:
a bug that builds a key from the wrong variable leaks one customer's data to another, one heavy
customer slows everyone down, and "how much does customer X use?" is hard to answer.

This pattern is the answer to "pooled economics with silo-grade guarantees". It moves the three
dangerous parts of pooled tenancy out of application code and into managed controls: tenant
identity into signed tokens (Cognito), data access into IAM (session policies with
`dynamodb:LeadingKeys`), fair use into API Gateway usage plans and per-tenant metrics. What
remains of the application code is small enough to read in one sitting.

## When to use it / when not to use it

Use it when:

* You sell one application to hundreds or thousands of organisations, so per-tenant stacks,
  tables, IAM roles or user pools would hit account quotas (5,000 roles, 1,000 pools) or the
  operations team's patience first.
* Tenants have similar data shapes and volumes and can share a table and a throughput pool.
* You need tiered pricing and usage-based billing with limits enforced by the platform, not by a
  code review.
* Compliance asks "how do you prevent cross-tenant access?" and the answer has to be an IAM policy
  you can show, not "the code checks the tenant id".

Do not use it when:

* A few tenants are large enterprises with contractual isolation (dedicated account, keys, backup
  schedule). Give them a silo: a stack per tenant from [serverless web app](../02-serverless-web-app/)
  or, at scale, a cell per group of tenants with [cell-based architecture](../16-cell-based-architecture/).
  The models coexist (see Variations).
* The workload is relational and query-heavy across tenants. `LeadingKeys` is a DynamoDB feature;
  on Aurora the equivalent is row-level security, a different pattern.
* One tenant's traffic is orders of magnitude above the rest: a hot tenant on a pooled table is a
  hot partition; give it its own table before it hurts your other tenants.
* You have a handful of internal teams rather than external customers: AWS accounts per team and
  IAM are the multi-tenancy model there, not Cognito custom attributes.

## Architecture

```mermaid
flowchart TB
    User([Tenant users<br/>web or mobile app]) -->|1. sign in with SRP| COG[Amazon Cognito user pool<br/>shared by all tenants<br/>custom:tenantId, custom:tier, groups = role]
    COG -->|pre-token trigger V2_0| PRE[Lambda pre-token<br/>stamps tenantId, tier, role<br/>into id and access token]
    PRE --> COG
    COG -->|JWT| User
    User -->|2. HTTPS, Authorization JWT, x-api-key| CF[CloudFront<br/>optional, not in the templates]
    CF --> WAF[AWS WAF regional<br/>per-IP rate limit, IP reputation, common rules]
    WAF --> APIGW[API Gateway REST API<br/>Cognito authorizer, request validator<br/>usage plans basic and premium]
    APIGW -->|verified claims tenantId, tier, role| FN[Lambda API function<br/>tenant taken from claims only]
    FN -->|3. AssumeRole with session policy<br/>LeadingKeys = TENANT#tenantId| STS[AWS STS]
    STS -->|scoped credentials, 15 min, cached 10 min| FN
    FN -->|4. Query, GetItem, PutItem, DeleteItem| DDB[(Pooled DynamoDB table<br/>pk = TENANT#tenantId<br/>gsi1pk tenant-prefixed too)]
    FN -.->|EMF line per request<br/>Requests, Errors, LatencyMs, DataWrittenBytes| CW[CloudWatch<br/>per-tenant metrics and dashboard]
    APIGW -.->|access log with tenantId| CI[Contributor Insights<br/>requests by tenant<br/>noisy-neighbour alarm]

    subgraph Control["Control plane - layer 20"]
        OPS([Platform operator]) -->|start-execution| SFN[Step Functions<br/>tenant onboarding]
        SFN --> ONB[Lambda onboarding<br/>create-record, create-admin, create-api-key, fail]
        ONB --> REG[(Tenants table<br/>registry with stream)]
        ONB -->|AdminCreateUser + group| COG
        ONB -->|API key on the tier's usage plan| APIGW
        SFN -->|TenantOnboarded or TenantOnboardingFailed| BUS[EventBridge bus<br/>saas-events with archive]
        REG -->|stream: tier changed| TC[Lambda tier-change<br/>moves the API key between plans]
        TC --> APIGW
        TC --> BUS
        TC -.->|after 5 retries| DLQ[SQS dead-letter queue]
        SCH[EventBridge Scheduler<br/>daily at 00:15 UTC] --> MET[Lambda metering<br/>GetMetricData SEARCH per tenant]
        MET --> USAGE[(Metering table<br/>tenantId + date, TTL 400 days)]
        MET -->|MeteringCompleted| BUS
        AC[AppConfig feature flags<br/>allowedTiers per flag] -.-> FN
    end

    CW -.-> ALARMS[11 alarms + composite<br/>SAAS-UNHEALTHY] -.-> SNS[SNS alarm topic]
    KMS[KMS customer-managed key] -.-> DDB
    KMS -.-> REG
    KMS -.-> USAGE
```

One API call in one line: WAF (rate limit, managed rules) → API Gateway (`401` bad token, `403`
missing key, `429` plan exhausted, `400` bad body) → Lambda `saas-api` with no table access →
`sts:AssumeRole tenant-scoped` + session policy `LeadingKeys ∈ {TENANT#<tenantId>}` + session tag →
DynamoDB `pk = TENANT#<tenantId>`; any other `pk` is `AccessDeniedException`, returned as `403`.

## Components

**Layer 00 - identity (`00-identity.yaml`)**

| Resource | Purpose | Key settings |
|---|---|---|
| `KmsKey`, `KmsKeyAlias` | One customer-managed key for the three tables, SNS, SQS and every log group of the pattern. | Rotation on; `PendingWindowInDays` 30 in prod, 7 in dev; key policy grants CloudWatch Logs (scoped to `/${ProjectName}/${Environment}/*`), SNS, CloudWatch and EventBridge; `DeletionPolicy: Retain`. Alias `alias/<project>-<env>`. |
| `AlarmTopic`, `AlarmTopicPolicy`, `AlarmEmailSubscription` | Fan-out for every alarm in layer 30. | Encrypted with the CMK; only CloudWatch from this account may publish; e-mail subscription only when `AlarmEmail` is set. |
| `PreTokenFunction`, `PreTokenFunctionRole`, `PreTokenFunctionLogGroup`, `PreTokenInvokePermission` | Cognito pre-token-generation trigger that reads `custom:tenantId`, `custom:tier` and the user's groups and writes `tenantId`, `tier`, `role` claims into both tokens. | Python 3.12 on arm64, 128 MB, 5 s timeout (Cognito's maximum); logs only, no data access; `V2_0` event so the access token is customised; invoke permission scoped to the pool ARN. |
| `UserPool` | The single user pool for all tenants. | E-mail as username; 12-character password policy; MFA optional (TOTP); `AllowAdminCreateUserOnly: true` (no self-signup, so nobody chooses their own tenant); `custom:tenantId` immutable, `custom:tier` mutable; `UserPoolTier` ESSENTIALS or PLUS; deletion protection and `Retain` in prod. |
| `UserPoolClient` | Public app client for the tenant-facing UI. | No secret; SRP, refresh and (for the CLI validation) USER_PASSWORD flows; `PreventUserExistenceErrors`; token revocation; access and id token lifetime `TokenValidityMinutes` (60), refresh 30 days; `WriteAttributes` limited to `email`, so a user cannot write `custom:tenantId`. |
| `TenantAdminGroup`, `MemberGroup` | Role groups shared by all tenants (`tenant-admin` precedence 1, `member` precedence 10). | Groups are the role; the `tenantId` claim scopes what the role applies to. |
| `TenantsTable` | Tenant registry: one item per tenant (name, tier, status, adminEmail, apiKeyId, usagePlanId, timestamps). | On-demand; `byTier` GSI (tier, createdAt); PITR 35/7 days; CMK; stream `NEW_AND_OLD_IMAGES` consumed by layer 20. |

**Layer 10 - API and pooled data (`10-api-data.yaml`)**

| Resource | Purpose | Key settings |
|---|---|---|
| `PooledTable` | Every tenant's items in one table. `pk = TENANT#<tenantId>`, `sk = ITEM#<uuid>`; `gsi1` on `gsi1pk = TENANT#<tenantId>`, `gsi1sk = <createdAt>#<uuid>`. | On-demand; PITR; CMK; Contributor Insights enabled in prod; deletion protection and `Retain` in prod. The tenant id is the leading key on the table and on the index because `dynamodb:LeadingKeys` can only constrain the partition key. |
| `ApiFunctionRole` | Execution role of the API function. | Logs, X-Ray, and `sts:AssumeRole` + `sts:TagSession` on the tenant-scoped role only. No DynamoDB permission at all. |
| `TenantScopedRole` | The ceiling that every request is narrowed from. | Trusts only `ApiFunctionRole`; `MaxSessionDuration` 3600; item-level actions (`GetItem`, `PutItem`, `UpdateItem`, `DeleteItem`, `Query`, `BatchGetItem`, `BatchWriteItem`) on the table and `index/*`; `kms:Decrypt`/`GenerateDataKey` only via DynamoDB. No `Scan`, no table-level actions. |
| `ApiFunction`, `ApiFunctionLogGroup`, `ApiFunctionInvokePermission` | CRUD handler for `/items`. Reads the tenant from `requestContext.authorizer.claims`, assumes the scoped role with a per-tenant session policy, serves the request, prints one EMF line and one JSON request line. | Python 3.12 on arm64, 256 MB, 10 s; X-Ray active; `LogFormat: Text` so EMF is recognised; env `TABLE_NAME`, `TENANT_ROLE_ARN`, `METRIC_NAMESPACE = <project>/<env>`; credentials cached 600 s per tenant per container. |
| `RestApi`, `CognitoAuthorizer`, `RequestValidator`, `ItemModel` | Regional REST API; the authorizer validates the JWT (signature, expiry, issuer, scope) and caches the result 300 s; the validator rejects bad bodies with 400 before any Lambda runs. | `ApiKeySourceType: HEADER`; compression above 1 KB; `Item` schema requires `name` (1-200 chars) and allows a free-form `attributes` object. |
| `ItemsResource`, `ItemResource`, `ItemsGet`, `ItemsPost`, `ItemGet`, `ItemDelete`, `ItemsOptions`, `ItemOptions`, `GatewayResponse4xx`, `GatewayResponse5xx` | `/items` and `/items/{id}` with GET, POST, DELETE plus CORS pre-flight and CORS headers on gateway errors. | Every data method: `COGNITO_USER_POOLS` + scope `aws.cognito.signin.user.admin` + `ApiKeyRequired: true`; Lambda proxy with 10 s timeout. |
| `ApiDeployment`, `ApiStage`, `ApiGatewayAccount`, `ApiGatewayCloudWatchRole`, `ApiAccessLogGroup` | Stage `v1` with X-Ray, per-method metrics, stage-wide throttling and JSON access logs that include `tenantId`, `tier` and `apiKeyId` from the verified token. | `ThrottleRateLimit`/`ThrottleBurstLimit` (100/200 default, 50 in dev, 1000/2000 in prod); execution log level INFO in dev, ERROR in prod; `DataTraceEnabled: false` so tenant payloads never land in logs; bump `CodeRevision` to force a new deployment. |
| `BasicUsagePlan`, `PremiumUsagePlan` | The commercial tiers, enforced per API key. | Basic 20 rps / 40 burst / 10,000 per day; Premium 200 rps / 400 burst / 1,000,000 per day. Layer 20 attaches one key per tenant. |
| `WebAcl`, `WebAclAssociation`, `WafLogGroup`, `WafLoggingConfiguration` | Regional WAF on the stage. | `RateLimitPerIp` (`WafRateLimitPer5Minutes`, 2000 default, 5000 prod), `AWSManagedRulesAmazonIpReputationList`, `AWSManagedRulesCommonRuleSet`; count in dev, block in prod; logs to `aws-waf-logs-<project>-<env>` with `authorization` and `x-api-key` redacted. |

**Layer 20 - onboarding, feature flags and metering (`20-onboarding-metering.yaml`)**

| Resource | Purpose | Key settings |
|---|---|---|
| `EventBus`, `EventBusPolicy`, `EventArchive` | Tenant lifecycle events: `TenantOnboarded`, `TenantOnboardingFailed`, `TenantTierChanged`, `MeteringCompleted`. | Publishers must be in this account and use source `<project>.*`; archive keeps 365 (prod) / 30 days for replay and excludes replayed copies. |
| `OnboardingFunction`, `OnboardingFunctionRole`, `OnboardingLogGroup` | One function, four idempotent actions: `create-record` (conditional put, `status=onboarding`), `create-admin` (`AdminCreateUser` with `custom:tenantId`/`custom:tier`, added to `tenant-admin`), `create-api-key` (key named after the tenant, attached to the tier's plan, record becomes `active`), `fail` (`status=failed` + reason). | Validates `tenantId` against `^[a-z0-9][a-z0-9-]{1,62}$`, `tier` in `basic|premium`, `adminEmail` required; IAM scoped to the registry, the pool and the API Gateway key and usage-plan-key collections. |
| `OnboardingStateMachine`, `OnboardingStateMachineRole`, `OnboardingStateMachineLogGroup` | Standard workflow: `ValidateInput` → `CreateTenantRecord` → `CreateAdminUser` → `CreateApiKey` → `PublishTenantOnboarded`; any failure → `MarkFailed` → `PublishTenantOnboardingFailed`. | 300 s timeout; retries with backoff and jitter on Lambda and Cognito throttling; `ConditionalCheckFailedException` routes to `TenantAlreadyExists`; execution data logged only outside prod (payloads carry e-mail addresses); X-Ray on. |
| `TierChangeFunction`, `TierChangeStreamMapping`, `TierChangeDeadLetterQueue`, `TierChangeFunctionRole`, `TierChangeLogGroup` | Registry stream consumer: when `tier` changes, detach the tenant's API key from the old plan, attach it to the new one, record the new `usagePlanId`, publish `TenantTierChanged`. | Filter on MODIFY records with `tier` in both images; batch 10, bisect on error, 5 retries, 1 h max record age, partial batch responses, on-failure destination = encrypted DLQ with 14-day retention. |
| `AppConfigApplication`, `AppConfigEnvironment`, `AppConfigFeatureFlagsProfile`, `AppConfigFeatureFlagsVersion`, `AppConfigDeploymentStrategy`, `AppConfigDeployment` | Tier-gated feature flags: `advanced-reports` (enabled, `allowedTiers: [premium]`), `bulk-export` (dark launch, disabled, `maxRows` 50,000). | `AWS.AppConfig.FeatureFlags` profile validates the document; linear rollout 20 % every 2 minutes with a 5-minute bake, so the first deploy of this layer takes about 15 minutes. |
| `MeteringTable` | One usage record per tenant per day: `requests`, `dataWrittenBytes`, `tier`, `meteredAt`. | Key `tenantId` + `date` (YYYY-MM-DD); TTL `expiresAt` = 400 days; on-demand; PITR; CMK. |
| `MeteringFunction`, `MeteringFunctionRole`, `MeteringLogGroup` | Daily aggregation: one `GetMetricData` `SEARCH` per metric over the `Tenant` dimension, joined with the tier from the registry, written to the metering table, `MeteringCompleted` published. | 300 s timeout for thousands of tenants; `{"date": "YYYY-MM-DD"}` re-runs a day (backfill). |
| `MeteringDailySchedule`, `MeteringSchedulerRole`, `MeteringScheduleDeadLetterQueue` | EventBridge Scheduler trigger. | `MeteringSchedule` = `cron(15 0 * * ? *)` UTC, flexible 15-minute window, 3 retries within 1 h, DLQ; role trust conditioned on `aws:SourceAccount`. |

**Layer 30 - observability (`30-observability.yaml`)**

| Resource | Purpose | Key settings |
|---|---|---|
| `Api5xxAlarm`, `ApiLatencyP99Alarm`, `ApiFunctionErrorsAlarm`, `ApiFunctionThrottlesAlarm` | Customer-facing impact on the data plane. | `saas-api-5xx` > 5 in 5 min; `saas-api-latency-p99` above `LatencyP99ThresholdMs` (1500, prod 1000) in 2 of 3 windows; function errors 3 of 5 minutes; any Lambda throttle in 2 of 5 minutes. |
| `PreTokenErrorsAlarm` | A failing trigger rejects every sign-in and refresh for every tenant. | `saas-pre-token-errors` > 0 in 5 min; the function name is derived from the exported ARN. |
| `OnboardingFailedAlarm`, `TierChangeDlqAlarm`, `MeteringErrorsAlarm` | Control plane. | `ExecutionsFailed` > 0; DLQ `ApproximateNumberOfMessagesVisible` > 0; metering `Errors` > 0 (the description tells you how to backfill). |
| `PooledTableThrottlesAlarm` | Hot partition on the pooled table. | `FILL(reads,0) + FILL(writes,0)` of `ReadThrottleEvents` + `WriteThrottleEvents` > 0 in 2 of 5 minutes. |
| `WafBlockedSpikeAlarm` | Attack or broken client. | `BlockedRequests` > 1000 in 5 min on `<project>-<env>-saas-api-acl`. |
| `NoisyNeighbourRule`, `NoisyNeighbourAlarm` | Contributor Insights over the API access log group keyed on `$.tenantId`; the alarm computes `MaxContributorValue / Sum * 100`. | `saas-requests-by-tenant`; `saas-noisy-neighbour` fires above `NoisyNeighbourPercent` (40, prod 30) in 2 of 3 windows, only when the API served more than 100 requests in the window. |
| `SaasUnhealthyAlarm` | The composite alarm for on-call: `<project>-<env>-SAAS-UNHEALTHY`. | `ALARM(api-5xx) OR ALARM(api-function-errors) OR ALARM(pre-token-errors) OR ALARM(api-function-throttles)`. |
| `Dashboard` | `<project>-<env>-saas`: per-tenant requests, p99 and errors (`SEARCH` over the EMF metrics), requests by tier, API totals, top tenants, busiest-tenant share, onboarding executions, metering runs, table capacity and throttles, WAF, alarm board. | `SEARCH` expressions are allowed in dashboards but not in alarms, which is why the alarm uses Contributor Insights instead. |

## Request and data flow

**(a) Sign-in and JWT claims**

1. The onboarding workflow (or a tenant admin through your admin UI) created the user with
   `AdminCreateUser`, setting `custom:tenantId=acme`, `custom:tier=basic` and a role group.
   Self-signup is disabled, so no user ever picks a tenant.
2. The user signs in with SRP through the public app client (`InitiateAuth`).
3. Before minting tokens Cognito invokes `PreTokenFunction` (V2_0 event with user attributes and
   groups). It returns `claimsAndScopeOverrideDetails` with `tenantId`, `tier` and `role` for both
   `idTokenGeneration` and `accessTokenGeneration`; `tenant-admin` wins over `member`; a user
   without a tenant is logged as `missing-tenant` and will get 403 from the API.
4. Cognito signs the tokens (RS256, key set at the pool's issuer URL). The client cannot reproduce
   the signature, so the claims are trustworthy downstream. Tier changes appear at the next token
   issue, at most `TokenValidityMinutes` later.

**(b) An API call with session-policy-scoped data access**

1. The client calls `GET <ApiUrl>/items` with `Authorization: <access token>` and
   `x-api-key: <the tenant's key>`.
2. AWS WAF evaluates the per-IP rate rule and the two managed rule groups (count in dev, block in
   prod): one abusive client cannot consume the stage's throttle budget for everyone.
3. The Cognito authorizer validates signature, expiry, issuer and the
   `aws.cognito.signin.user.admin` scope (decision cached 300 s); a bad token is a 401 before any
   Lambda runs. API Gateway resolves the API key to its usage plan and applies the plan's throttle
   and daily quota (403 unknown key, 429 exhausted), then the stage throttle, then the validator.
4. `ApiFunction` reads `tenantId`, `tier` and `role` from `requestContext.authorizer.claims`. Path,
   query string, headers and body are never consulted for tenant identity.
5. On the first request for that tenant in this container it calls `sts:AssumeRole` on
   `TenantScopedRole` with `RoleSessionName=<tenantId>`, a `tenantId` session tag, 900 s and:

   ```json
   {"Version": "2012-10-17", "Statement": [{"Effect": "Allow", "Resource": "*",
     "Action": ["dynamodb:*", "kms:Decrypt", "kms:GenerateDataKey"],
     "Condition": {"ForAllValues:StringEquals": {"dynamodb:LeadingKeys": ["TENANT#acme"]}}}]}
   ```

   Effective permissions = role policy (item actions on the pooled table) ∩ session policy (keys
   starting with `TENANT#acme`). Credentials are cached 600 s per tenant per container.
6. `Query pk = TENANT#acme AND begins_with(sk, ITEM#)` (or `GetItem`, conditional `PutItem`,
   `DeleteItem`) runs with the scoped credentials. A key built for another tenant gets
   `AccessDeniedException` from DynamoDB, mapped to 403; nothing is returned.
7. The function prints one EMF line (`Requests`, `Errors`, `LatencyMs`, `DataWrittenBytes` by
   `Tenant` and `Tenant,Tier`) and one JSON request line; API Gateway writes the access log with
   `tenantId`, `tier`, `apiKeyId`; CloudTrail records the DynamoDB call with the session tag.

**(c) Tenant onboarding through Step Functions**

1. An operator or the billing system starts `OnboardingStateMachine` with `{"tenantId": "acme",
   "name": "Acme Corp", "tier": "basic", "adminEmail": "admin@acme.example"}`, ideally with
   execution name `acme` so Step Functions itself rejects a duplicate for 90 days.
2. `ValidateInput` checks the shape; `CreateTenantRecord` writes the registry item conditionally
   (`status=onboarding`). An active or suspended tenant with that id ends in `TenantAlreadyExists`
   without touching the record; a previously failed one is retried.
3. `CreateAdminUser` calls `AdminCreateUser` with the immutable `custom:tenantId`, adds the user to
   `tenant-admin` and lets Cognito e-mail the temporary password; an existing user is tolerated.
4. `CreateApiKey` creates a key named after the tenant, attaches it to the tier's plan and sets
   `status=active`, `apiKeyId`, `usagePlanId`. The key value never travels through the workflow; an
   admin fetches it with `get-api-key --include-value` for the tenant's front-end configuration.
5. `PublishTenantOnboarded` puts the event on `EventBus` for billing, CRM and welcome-mail rules.
   Any step failing after retries goes through `MarkFailed` (`status=failed` + cause) and
   `PublishTenantOnboardingFailed`; `OnboardingFailedAlarm` fires on `ExecutionsFailed`.
6. A later tier change is a write of `tier` on the registry record; the stream delivers it to
   `TierChangeFunction`, which moves the key between plans and publishes `TenantTierChanged`. Your
   admin app updates `custom:tier` on the users; the claim changes at the next token refresh.

**(d) Metering and billing aggregation**

1. Every request produced an EMF line (b.7); CloudWatch turns them into custom metrics in the
   namespace `<project>/<env>` with a `Tenant` dimension.
2. At 00:15 UTC (flexible window 15 min) EventBridge Scheduler invokes `MeteringFunction` with
   3 retries and a DLQ.
3. The function runs `GetMetricData` with `SEARCH('{<namespace>,Tenant} MetricName="Requests"',
   'Sum', 86400)` for the previous UTC day, the same for `DataWrittenBytes`, joins the tier from the
   registry and writes one item per tenant per day into `MeteringTable` (400-day TTL).
4. It publishes `MeteringCompleted`. Invoicing reads the table or that event; CloudWatch is never
   queried at invoice time. A missed day is re-run with `{"date": "YYYY-MM-DD"}`.

## Well-Architected review

Pillar guidance lives in [docs/well-architected/security.md](../../docs/well-architected/security.md);
this section maps the framework questions to concrete resources.

### Operational excellence

| Question | How the pattern answers it | Where in the templates |
|---|---|---|
| OPS 4 - How do you implement observability? | Per-tenant metrics via EMF, access logs carrying the verified `tenantId`, structured JSON logs on every control-plane function, X-Ray from the API Gateway segment down, one dashboard ordered like a request. | `ApiFunction` (EMF line), `ApiStage.AccessLogSetting`, `Dashboard` |
| OPS 5 - How do you reduce defects and ease flow into production? | Four templates, one script, dev and prod differ by parameters; `CodeRevision` forces API redeployments; AppConfig rolls flags out 20 % at a time with a bake period. | `ApiDeployment`, `AppConfigDeploymentStrategy` |
| OPS 6 - How do you mitigate deployment risks? | Feature flags gated by tier let you ship dark (`bulk-export` is disabled for everyone) and enable per tier; the standard workflow logs execution data only outside prod. | `AppConfigFeatureFlagsVersion`, `OnboardingStateMachine.LoggingConfiguration` |
| OPS 8 - How do you understand workload health? | `SAAS-UNHEALTHY` composite for paging; control-plane alarms for business hours; every alarm description says what to look at first and how to recover (for example the metering backfill). | `SaasUnhealthyAlarm`, `MeteringErrorsAlarm`, `TierChangeDlqAlarm` |

### Security

| Question | How the pattern answers it | Where in the templates |
|---|---|---|
| SEC 2 - How do you manage identities? | One user pool, immutable tenant attribute, admin-only user creation, 12-character passwords, optional TOTP MFA, token revocation, Plus plan (threat protection) in prod. | `UserPool`, `UserPoolClient`, `UserPoolTier` |
| SEC 3 - How do you manage permissions? | Tenant context from signed claims only; the execution role cannot read the table; the ceiling role is narrowed per request by a session policy on `dynamodb:LeadingKeys`; `Scan` is not grantable. | `ApiFunctionRole`, `TenantScopedRole`, session policy in `ApiFunction` |
| SEC 4 - How do you detect and investigate events? | CloudTrail sees `RoleSessionName=<tenantId>` and the `tenantId` session tag on every DynamoDB call; WAF logs with redacted secrets; access logs per tenant; `missing-tenant` log events from the trigger. | `sts:TagSession` in `ApiFunctionRole`, `WafLoggingConfiguration.RedactedFields` |
| SEC 5 - How do you protect network resources? | Regional WAF with rate limit and managed rules in front of the stage; stage-wide throttling as a backstop; CORS restricted to the three headers the app needs. | `WebAcl`, `ApiStage.MethodSettings`, `GatewayResponse4xx` |
| SEC 7/SEC 8 - How do you classify and protect data at rest? | All three tables, SNS, SQS and log groups use the CMK; `kms:ViaService` limits key use to DynamoDB/SQS; `DataTraceEnabled: false` keeps payloads out of logs; execution data excluded from prod workflow logs. | `KmsKey`, `PooledTable.SSESpecification`, `ApiStage` |

### Reliability

| Question | How the pattern answers it | Where in the templates |
|---|---|---|
| REL 1 - How do you manage service quotas? | Session policies avoid one IAM role per tenant (5,000-role quota); one user pool instead of one per tenant (1,000-pool quota); the account-level API Gateway logging role is a documented singleton. | comments above `TenantScopedRole`, `UserPool`, `ApiGatewayAccount` |
| REL 4/REL 5 - How do you design interactions to prevent and mitigate failures? | Usage plans and WAF rate limit stop one tenant from starving the rest; the API function fails closed (403 on `AccessDenied`, 500 otherwise); Step Functions owns retries with backoff and jitter; the stream consumer bisects poison batches and reports partial failures. | `BasicUsagePlan`, `OnboardingStateMachine` `Retry` blocks, `TierChangeStreamMapping` |
| REL 6 - How do you monitor workload resources? | Eleven metric alarms and a composite covering data plane, identity, control plane, table and edge. | layer 30 |
| REL 9 - How do you back up data? | PITR on all three tables (35 days prod, 7 dev), `Retain` on tables, pool and key in prod, event archive for replay. | `PointInTimeRecoverySpecification`, `DeletionPolicy`, `EventArchive` |
| REL 11 - How do you withstand component failures? | Every component is a Regional managed service spanning multiple AZs; the STS credential cache absorbs short STS blips; the authorizer cache absorbs short Cognito blips; DLQs hold work that could not be applied. | `_cache` in `ApiFunction`, `CognitoAuthorizer.AuthorizerResultTtlInSeconds`, both DLQs |

### Performance efficiency

| Question | How the pattern answers it | Where in the templates |
|---|---|---|
| PERF 1 - How do you select appropriate cloud resources? | Serverless everywhere: no idle capacity for tenants who are asleep; arm64 Lambdas; on-demand tables because tenants arrive without a traffic forecast. | `Architectures: [arm64]`, `BillingMode: PAY_PER_REQUEST` |
| PERF 3 - How do you store, manage and access data? | Single-table design with the tenant as leading key; `Query` instead of `Scan`; `gsi1` for "newest first" with `ProjectionType: ALL` to avoid a second read. | `PooledTable` |
| PERF 5 - How do your organisational practices use performance data? | p50/p99 per tenant next to API totals on the dashboard; `IntegrationLatency` separates Lambda time from API Gateway time; the noisy-neighbour share metric shows who is skewing the averages. | `Dashboard`, `ApiLatencyP99Alarm` |

### Cost optimization

| Question | How the pattern answers it | Where in the templates |
|---|---|---|
| COST 2 - How do you govern usage? | Usage plans cap what a tier may consume; stage throttles cap the whole API; WAF caps a single IP. | `BasicUsagePlan`, `PremiumUsagePlan`, `ApiStage.MethodSettings` |
| COST 3 - How do you monitor usage and cost? | Per-tenant `Requests` and `DataWrittenBytes` metrics, a daily usage table you can invoice from, `Tenant` and `Tier` dimensions, tags on every resource. | `MeteringFunction`, `MeteringTable`, EMF dimensions |
| COST 5 - How do you evaluate cost when you select services? | Cognito Essentials in dev (10,000 MAU free), Plus only in prod; Contributor Insights on the table only in prod; 30-day retention in dev. | `UserPoolTier`, `ContributorInsightsSpecification`, `RetentionInDays` |

### Sustainability

| Question | How the pattern answers it | Where in the templates |
|---|---|---|
| SUS 2 - How do you align cloud resources to demand? | No always-on compute; one shared infrastructure amortised over all tenants. | whole pattern |
| SUS 4 - How do you manage data? | TTL on usage records (400 days), log retention 30/365 days, archive retention bounded, PITR windows bounded. | `MeteringTable.TimeToLiveSpecification`, log groups |
| SUS 5 - How do you select hardware? | arm64 (Graviton) for every function. | `Architectures: [arm64]` |

## Failure modes and resilience

| Failure | Impact (blast radius) | Detection | Mitigation (built in) |
|---|---|---|---|
| Noisy neighbour: one tenant sends a large share of all requests | Higher latency for everyone on the shared function and table; possible stage-level throttling | `<project>-<env>-saas-noisy-neighbour` (share of requests above `NoisyNeighbourPercent` in 2 of 3 windows), Contributor Insights report, "requests per tenant" dashboard row | The tenant's usage plan throttles it first (20 or 200 rps); WAF rate rule caps a single IP; raise the tenant to a stricter plan or move it to a silo table (Variations) |
| Tenant exceeds its usage plan | Only that tenant sees 429s | Access log `status=429` with `tenantId`, `4XXError` on the dashboard, `get-usage` on the plan | By design: the tier limit is the product. Upsell path is a `tier` write on the registry, applied by the stream consumer within seconds |
| Forged or tampered token (client edits the `tenantId` claim) | None: request rejected | 401 in the access log with `error`, WAF and API metrics; repeated attempts show in `4XXError` | The authorizer validates the RS256 signature against the pool's key set; claims are only readable, never writable, by the client. `WriteAttributes` on the app client excludes `custom:tenantId`, so the attribute cannot be changed through Cognito either |
| Application bug builds a key for another tenant (cross-tenant read or write) | None: `AccessDeniedException` from DynamoDB, 403 to the caller | `error` log line from `ApiFunction` with `AccessDenied`; CloudTrail `AccessDenied` on `dynamodb:*` with `RoleSessionName=<tenantId>` | Session policy `ForAllValues:StringEquals dynamodb:LeadingKeys = [TENANT#<tenantId>]` intersected with the ceiling role; `Scan` not grantable; GSI partition key tenant-prefixed |
| Pre-token trigger fails (bad deploy, timeout) | Every sign-in and token refresh fails for every tenant | `<project>-<env>-saas-pre-token-errors`, part of `SAAS-UNHEALTHY` | Function has no dependencies (reads the event only), 5 s timeout, 128 MB; roll back the stack; existing tokens keep working until they expire |
| STS throttled or slow | Cold containers cannot get tenant credentials; 500s for new tenant/container pairs | `saas-api-5xx`, `saas-api-function-errors`, `IntegrationLatency` p99 | Credentials cached 600 s per tenant per container (one `AssumeRole` per tenant per container per 10 minutes); Lambda proxy timeout 10 s bounds the damage; raise the STS quota if you have thousands of concurrently active tenants |
| Lambda account concurrency exhausted | Every tenant sees 5xx (throttles are not per tenant) | `<project>-<env>-saas-api-function-throttles`, part of `SAAS-UNHEALTHY` | Reserved concurrency for the API function and a quota increase; usage plans keep any single tenant from consuming it alone |
| DynamoDB hot partition (one tenant's key prefix over 3,000 RCU / 1,000 WCU) | Throttled reads/writes for that tenant and for smaller tenants sharing the partition | `<project>-<env>-saas-pooled-table-throttles`, table Contributor Insights (prod) names the hot key | On-demand capacity absorbs most bursts; spread the tenant's hot items across `sk` values; move the tenant to its own table |
| Onboarding step fails after retries (Cognito throttling, API Gateway control-plane limit, bad e-mail) | One tenant not onboarded; no partial state left unexplained | `<project>-<env>-saas-onboarding-failed`, registry record `status=failed` with `failureReason`, `TenantOnboardingFailed` event | Standard workflow with retries, `MarkFailed` compensation, idempotent steps so the same input can be re-run; duplicate execution names rejected for 90 days |
| Tier change cannot be applied | Tenant keeps the limits of its old plan | `<project>-<env>-saas-tier-change-dlq` | 5 retries with bisect, 1 h max age, then the record lands in the DLQ with 14 days to redrive; `move_key` tolerates replays |
| Metering job fails or is late | Yesterday's usage records missing; invoices delayed, no data lost (metrics retained 15 months) | `<project>-<env>-saas-metering-errors`, Scheduler DLQ | Re-run with `{"date": "YYYY-MM-DD"}`; Scheduler retries 3 times within 1 h |

Recovery objectives as shipped: **RPO ≈ 0** for infrastructure failure (DynamoDB is multi-AZ
synchronous), **RPO ≤ 5 minutes** for logical corruption (PITR), **RTO ≈ 0** for AZ failure and
**RTO ≈ minutes** for a bad deployment (stack rollback; tokens already issued keep working).

## Scaling and performance

* **Tenants.** Nothing is created per tenant except a Cognito user and an API key, so tenant count
  is bounded by the API key quota (10,000 per account by default; raise it or move rate limiting
  into the Lambda) and, for the noisy-neighbour report, by the number of contributors a
  Contributor Insights rule tracks (check the current quota before relying on it).
* **Requests.** API Gateway REST scales to the account limit (10,000 rps default); the stage
  throttle (`ThrottleRateLimit`, 1000 in prod) is the ceiling you set on purpose. `AssumeRole` is
  amortised by the 10-minute cache, so STS calls grow with active tenants times warm containers,
  not with requests. Reserve concurrency in prod so a neighbouring workload cannot starve the API.
* **Data.** On-demand tables double the previous peak instantly; for a steady profile above roughly
  20 % utilisation switch to provisioned capacity with auto scaling. A tenant with very many items
  under one `pk` concentrates throughput: shard its `sk` space or give it a silo.
* **Latency.** Cold path: authorizer (cached 5 min) + Lambda cold start + STS (once per tenant per
  container) + DynamoDB; warm path: a single-digit-millisecond `Query`. Watch `IntegrationLatency`
  p99 next to `Latency` p99 to tell Lambda time from API Gateway time.

## Security controls

**The tenant isolation model, end to end**

1. *Identity binds the tenant.* `custom:tenantId` is written once by the platform (`AdminCreateUser`
   in the onboarding workflow) and is immutable; the app client can read but not write it,
   self-signup is off, and e-mail is the unique username across all tenants.
2. *The token carries the tenant.* The pre-token trigger copies the attribute into the access token
   as `tenantId` (plus `tier` and `role`); API Gateway validates the signature, so
   `requestContext.authorizer.claims.tenantId` is as trustworthy as the Cognito key set. The
   handler ignores every client-controlled field for tenant identity.
3. *IAM enforces the tenant.* The execution role has zero DynamoDB permissions. The handler calls
   `sts:AssumeRole` on `TenantScopedRole` with a session policy containing
   `ForAllValues:StringEquals dynamodb:LeadingKeys = ["TENANT#<tenantId>"]`. Effective permissions
   are role policy ∩ session policy: the session policy can only remove permissions. The
   partition key of the table and of `gsi1` are both tenant-prefixed because `LeadingKeys` only
   evaluates the partition key of the table or index being accessed. `Scan` is not in the ceiling
   because `LeadingKeys` is not present on a `Scan`, so it could never be tenant-restricted.
4. *The audit trail names the tenant.* `RoleSessionName` is the tenant id (hence the lower-case
   `^[a-z0-9][a-z0-9-]{1,62}$` rule at onboarding) and a `tenantId` session tag is attached with
   `sts:TagSession`, so every DynamoDB call in CloudTrail says which tenant it was made for.

**Why session policies rather than one IAM role per tenant.** A role per tenant is the textbook
answer and does not survive a SaaS tenant count: IAM allows 5,000 roles per account, role creation
is an eventually consistent control-plane call, and a thousand near-identical policies drift. One
ceiling role plus a generated session policy gives the same guarantee for any number of tenants
with no IAM change at onboarding (the AWS SaaS Factory calls this "dynamic policy generation").

**Limits you must design around.** The plaintext of a session policy is capped at 2,048 characters
(and the packed size at 100 % of the STS limit); the one above is about 250. `AssumeRole` adds tens
of milliseconds and counts against the STS request quota, hence the 900 s minimum duration and the
600 s in-memory cache per tenant per container; a tenant suspended at 10:00 may keep valid cached
credentials in a warm container until 10:10 unless the hot path also checks `status` in the
registry. Credentials live in Lambda memory only; nothing is written to disk or logs.

**Other controls**

| Layer | Control |
|---|---|
| Edge | Regional WAF: per-IP rate rule (`WafRateLimitPer5Minutes`), `AWSManagedRulesAmazonIpReputationList`, `AWSManagedRulesCommonRuleSet`; count in dev, block in prod; logs with `authorization` and `x-api-key` redacted |
| API | Cognito authorizer with scope check; `ApiKeyRequired` on every data method; request validator with a strict JSON schema (`additionalProperties: false`); stage throttling; `DataTraceEnabled: false`; CORS limited to `Content-Type, Authorization, X-Api-Key` |
| API keys versus JWT | The key identifies the plan (how much may this tenant call) and is visible to the tenant's users; the JWT identifies the user and tenant (who is calling) and is the only authentication factor. Losing a key costs you fair-use metering, never data |
| Identity | 12-character passwords, TOTP MFA available (switch `MfaConfiguration` to `ON` for premium), `PreventUserExistenceErrors`, refresh-token revocation, Plus plan in prod (compromised-credential and adaptive-risk protection) |
| Data | Three tables encrypted with the CMK, `kms:ViaService` conditions, PITR, deletion protection in prod; tenant payloads stored as a string attribute and never logged |
| Control plane | Onboarding role limited to the registry, the pool and the API Gateway key collections; event bus policy limits publishers to this account and the `<project>.*` source; Scheduler and Step Functions roles carry `aws:SourceAccount` conditions |

Not included on purpose: CloudFront and Shield Advanced in front of the API, GuardDuty and Security
Hub, a per-tenant KMS key (same session-policy technique on `kms:EncryptionContext`), and a
`status=suspended` check on the hot path. Add them as your compliance scope requires.

## Cost model

Indicative monthly cost in `us-east-1`, on-demand pricing, excluding data transfer out and free-tier
credits. Assumptions: dev has 2 test tenants and 100,000 requests a month; prod has 100 tenants,
2,000 monthly active users, 5,000,000 requests a month (60 % reads) and 20 GB of tenant data. Use
the [AWS Pricing Calculator](https://calculator.aws/) for your numbers.

| Component | dev | prod | Notes |
|---|---|---|---|
| API Gateway REST | ≈ 0.35 | ≈ 18 | 3.50 per million requests; usage plans and API keys are free |
| Lambda (API, pre-token, control plane) | ≈ 0 (free tier) | ≈ 3 | 5M invocations, 256 MB arm64, ~50 ms average |
| DynamoDB (pooled, tenants, metering) | ≈ 1 | ≈ 12 | On-demand reads/writes ≈ 3, GSI writes ≈ 1, 20 GB storage ≈ 5, PITR ≈ 4; table Contributor Insights in prod adds a few dollars |
| Amazon Cognito | 0 (Essentials, under 10,000 MAU) | ≈ 40 | Plus plan ≈ 0.02 per MAU with no free tier: the price of threat protection |
| AWS WAF | ≈ 8 | ≈ 11 | 5 per web ACL, 1 per rule (3), 0.60 per million requests |
| CloudWatch custom metrics (EMF) | ≈ 7 | ≈ 240 | 4 metrics x 2 dimension sets = 8 metrics per tenant; 800 metrics x 0.30. **The dominant cost and it grows with tenant count** |
| CloudWatch alarms, dashboard, Contributor Insights, logs, X-Ray | ≈ 3 | ≈ 15 | 11 alarms + 1 composite ≈ 2; dashboard within the free 3; CI rule 0.50 + matched events; ≈ 8 GB logs ≈ 4; sampled traces ≈ 2 |
| KMS, SNS, SQS, EventBridge, Scheduler, Step Functions, AppConfig | ≈ 2 | ≈ 5 | One CMK ≈ 1 plus requests; everything else is within free tiers at this volume |
| **Total** | **≈ USD 20-25** | **≈ USD 340** | Roughly USD 3.40 per tenant per month at this size, falling as request volume grows |

Cost levers:

1. **Usage plans are revenue tiers.** The limits in `BasicUsagePlan`/`PremiumUsagePlan` are the
   product's price list; align them with what a request costs you (about USD 0.005 per thousand
   requests in this stack) and let heavy tenants pay for premium.
2. **Per-tenant metrics.** Emit the `Tenant,Tier` dimension set only if you use it (halves the
   metric count), or emit per-tenant metrics for premium tenants only and aggregate the rest;
   alternatively query the access logs with Logs Insights at invoice time instead of custom metrics.
3. **DynamoDB capacity mode.** Above a steady 20-25 % utilisation, provisioned capacity with auto
   scaling is cheaper than on-demand; Standard-IA table class for tenants with cold data.
4. **Cognito plan.** Essentials in every non-prod environment; Plus in prod only where compromised
   credential detection is a requirement.
5. **Lambda memory and retention.** 256 MB is the sweet spot for a boto3 handler (measure with
   Lambda Power Tuning before raising it); 30-day logs and 7-day PITR in dev; destroy idle dev stacks.

## Observability

**Metrics that matter**

| Layer | Metric | Healthy looks like | Alarm in layer 30 |
|---|---|---|---|
| Per tenant (EMF, namespace `<project>/<env>`) | `Requests`, `Errors`, `LatencyMs` p99, `DataWrittenBytes` by `Tenant` and `Tenant,Tier` | Flat distribution, no tenant above the noisy-neighbour line | `saas-noisy-neighbour` (via Contributor Insights) |
| API Gateway | `Count`, `4XXError`, `5XXError`, `Latency` p50/p99, `IntegrationLatency` | 5xx ≈ 0; p99 < 500 ms warm | `saas-api-5xx`, `saas-api-latency-p99` |
| API function | `Errors`, `Throttles`, `Duration`, `ConcurrentExecutions` | 0 errors, 0 throttles | `saas-api-function-errors`, `saas-api-function-throttles` |
| Identity | pre-token `Errors`; Cognito `SignInSuccesses`, `TokenRefreshSuccesses` | 0 errors | `saas-pre-token-errors` |
| Control plane | `ExecutionsFailed`, DLQ depth, metering `Errors`/`Duration` | 0, 0, one run a day | `saas-onboarding-failed`, `saas-tier-change-dlq`, `saas-metering-errors` |
| Data | `ConsumedRead/WriteCapacityUnits`, `Read/WriteThrottleEvents`, table Contributor Insights top keys | 0 throttles | `saas-pooled-table-throttles` |
| Edge | WAF `AllowedRequests`, `BlockedRequests`, `CountedRequests` | Blocked low and flat | `saas-waf-blocked-spike` |

**Composite alarm.** `<project>-<env>-SAAS-UNHEALTHY` = any of {API 5xx, API function errors, API
function throttles, pre-token errors}. Page on this one. Noisy neighbour, onboarding, DLQ,
metering, table throttles and WAF go to the same topic but are business-hours work.

**Logs.** `/<project>/<env>/saas/api-access` (JSON per request: `tenantId`, `tier`, `apiKeyId`,
`status`, `latency`, `wafStatus`, `xrayTraceId`), `/saas/api-function` (EMF plus `request` and
`error` JSON lines), `/saas/pre-token`, `/saas/onboarding`, `/saas/onboarding-workflow`,
`/saas/tier-change`, `/saas/metering`, `aws-waf-logs-<project>-<env>`. Requests and 429s per tenant
in Logs Insights on the access log group:

```
fields @timestamp, tenantId, status | filter ispresent(tenantId) and tenantId != "-"
| stats count() as requests, sum(status = 429) as throttled by tenantId | sort requests desc
```

**Traces and Contributor Insights.** X-Ray is on for the API stage, the API function, the
onboarding function and the state machine; the `xrayTraceId` in the access log links a tenant
complaint to a trace. `aws cloudwatch get-insight-rule-report --rule-name <project>-<env>-saas-requests-by-tenant`
returns the top tenants for any window; in prod the pooled table has its own Contributor Insights
so "which key is hot" is one console click.

## Deployment

Prerequisites:

* AWS CLI v2 with permissions to create IAM, Cognito, API Gateway, Lambda, DynamoDB, Step Functions,
  EventBridge, AppConfig, WAF and CloudWatch resources (admin in a sandbox is simplest); `python3`
  and `curl` for Validation; a Region with Cognito, AppConfig and EventBridge Scheduler.
* `ApiGatewayAccount` in layer 10 sets the account-level API Gateway logging role, a singleton per
  account and Region: if another stack already manages it (pattern 02 does), remove that resource,
  `ApiGatewayCloudWatchRole` and the `DependsOn` on `ApiStage` first.
* Cognito's default e-mail sender is limited to 50 messages a day (use Amazon SES in prod); confirm
  the SNS e-mail subscription if you set `AlarmEmail`.

Stack order and what each layer creates (`scripts/deploy-pattern.sh` deploys in lexical order):

| Layer | Stack name (dev) | Creates | Typical time |
|---|---|---|---|
| `00-identity.yaml` | `app-patterns-dev-multi-tenant-saas-00-identity` | KMS key and alias, SNS topic, pre-token Lambda, user pool, app client, groups, tenants table | 2-3 min |
| `10-api-data.yaml` | `app-patterns-dev-multi-tenant-saas-10-api-data` | Pooled table, execution and tenant-scoped roles, API Lambda, REST API with authorizer, methods, stage, usage plans, WAF | 3-5 min |
| `20-onboarding-metering.yaml` | `app-patterns-dev-multi-tenant-saas-20-onboarding-metering` | Event bus and archive, onboarding Lambda and state machine, tier-change consumer and DLQ, AppConfig flags, metering table, Lambda and schedule | 15-20 min (AppConfig bake) |
| `30-observability.yaml` | `app-patterns-dev-multi-tenant-saas-30-observability` | 11 alarms, composite alarm, Contributor Insights rule, dashboard | 1-2 min |

Parameters (every template also takes `ProjectName`, default `app-patterns`, and `Environment`):

| Layer | Parameter | Default | `parameters/dev` | `parameters/prod` |
|---|---|---|---|---|
| 00 | `AlarmEmail` | empty (no subscription) | - | `oncall@example.com` |
| 00 | `UserPoolTier` | `ESSENTIALS` | - | `PLUS` |
| 00 | `TokenValidityMinutes` | `60` | - | - |
| 10 | `StageName` | `v1` | - | - |
| 10 | `ThrottleRateLimit` / `ThrottleBurstLimit` | `100` / `200` | `50` / - | `1000` / `2000` |
| 10 | `WafRateLimitPer5Minutes` | `2000` | - | `5000` |
| 10, 20 | `CodeRevision` | `1` | - | - (bump after editing inline code or API methods) |
| 20 | `MeteringSchedule` | `cron(15 0 * * ? *)` | - | same |
| 30 | `NoisyNeighbourPercent` | `40` | - | `30` |
| 30 | `LatencyP99ThresholdMs` | `1500` | - | `1000` |

```bash
export AWS_REGION=us-east-1
scripts/deploy-pattern.sh patterns/25-multi-tenant-saas dev          # or: make deploy PATTERN=patterns/25-multi-tenant-saas ENV=dev
scripts/deploy-pattern.sh patterns/25-multi-tenant-saas prod         # edit parameters/prod/00-identity.json (AlarmEmail) first
ONLY=10-api-data scripts/deploy-pattern.sh patterns/25-multi-tenant-saas dev CodeRevision=2   # one layer, parameter override
```

## Validation

```bash
S=app-patterns-dev-multi-tenant-saas
out() { aws cloudformation describe-stacks --stack-name "$S-$1" --query "Stacks[0].Outputs[?OutputKey=='$2'].OutputValue" --output text; }
API_URL=$(out 10-api-data ApiUrl); POOL=$(out 00-identity UserPoolId); CLIENT=$(out 00-identity UserPoolClientId)

# 1. Onboard two tenants through the state machine (input fields: tenantId, tier, adminEmail, optional name)
SM=$(out 20-onboarding-metering OnboardingStateMachineArn)
for t in acme globex; do aws stepfunctions start-execution --state-machine-arn "$SM" --name "$t-$(date +%s)" \
  --input "{\"tenantId\":\"$t\",\"name\":\"$t Inc\",\"tier\":\"basic\",\"adminEmail\":\"admin@$t.example\"}"; done
sleep 20; aws dynamodb get-item --table-name app-patterns-dev-tenants --key '{"tenantId":{"S":"acme"}}' \
  --query 'Item.[status.S,apiKeyId.S,usagePlanId.S]' --output text                  # active <keyId> <basic plan id>

# 2. Cognito: set a permanent password for the invited admin (the e-mail carries a temporary one), sign in, read the claims
aws cognito-idp admin-set-user-password --user-pool-id "$POOL" --username admin@acme.example --password 'Correct-Horse-Battery-9!' --permanent
TOKEN=$(aws cognito-idp initiate-auth --auth-flow USER_PASSWORD_AUTH --client-id "$CLIENT" \
  --auth-parameters USERNAME=admin@acme.example,PASSWORD='Correct-Horse-Battery-9!' --query AuthenticationResult.AccessToken --output text)
python3 -c 'import sys,base64,json;p=sys.argv[1].split(".")[1];d=json.loads(base64.urlsafe_b64decode(p+"="*(-len(p)%4)));print({k:d.get(k) for k in ("tenantId","tier","role","scope")})' "$TOKEN"
# (more users of the tenant: admin-create-user with Name=custom:tenantId,Value=acme, then admin-add-user-to-group member)

# 3. Call the API with the JWT and the tenant's API key (the key value is fetched by the platform admin, never by the workflow)
API_KEY=$(aws apigateway get-api-key --api-key "$(aws dynamodb get-item --table-name app-patterns-dev-tenants --key '{"tenantId":{"S":"acme"}}' --query Item.apiKeyId.S --output text)" --include-value --query value --output text)
H=(-H "Authorization: $TOKEN" -H "x-api-key: $API_KEY" -H 'Content-Type: application/json')
curl -s -X POST "$API_URL/items" "${H[@]}" -d '{"name":"first item","attributes":{"colour":"blue"}}'    # 201 {"id": "..."}
curl -s "$API_URL/items" "${H[@]}"                                                                   # acme's items only
curl -s -o /dev/null -w '%{http_code}\n' "$API_URL/items" -H "x-api-key: $API_KEY"                   # 401 no token
curl -s -o /dev/null -w '%{http_code}\n' "$API_URL/items" -H "Authorization: $TOKEN"                 # 403 no API key
curl -s -o /dev/null -w '%{http_code}\n' -X POST "$API_URL/items" "${H[@]}" -d '{"nope":1}'          # 400 schema

# 4. Forged claim: rewrite tenantId in the payload and keep the original signature -> 401 from the authorizer
FORGED=$(python3 -c 'import sys,base64,json;h,p,s=sys.argv[1].split(".");d=json.loads(base64.urlsafe_b64decode(p+"="*(-len(p)%4)));d["tenantId"]="globex";print(h+"."+base64.urlsafe_b64encode(json.dumps(d).encode()).decode().rstrip("=")+"."+s)' "$TOKEN")
curl -s -o /dev/null -w '%{http_code}\n' "$API_URL/items" -H "Authorization: $FORGED" -H "x-api-key: $API_KEY"

# 5. Cross-tenant access denied by IAM (dev only). The scoped role trusts only the API function: add your own IAM role
#    ARN next to $FN in its trust policy (update-assume-role-policy), assume it with acme's session policy, then revert.
FN=arn:aws:iam::123456789012:role/app-patterns-dev-saas-api-function
POL='{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Resource":"*","Action":["dynamodb:*","kms:Decrypt","kms:GenerateDataKey"],"Condition":{"ForAllValues:StringEquals":{"dynamodb:LeadingKeys":["TENANT#acme"]}}}]}'
eval $(aws sts assume-role --role-arn arn:aws:iam::123456789012:role/app-patterns-dev-tenant-scoped --role-session-name acme --policy "$POL" \
  --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text | awk '{print "export AWS_ACCESS_KEY_ID="$1" AWS_SECRET_ACCESS_KEY="$2" AWS_SESSION_TOKEN="$3}')
aws dynamodb query --table-name app-patterns-dev-pooled --key-condition-expression 'pk = :p' --expression-attribute-values '{":p":{"S":"TENANT#acme"}}' --query Count     # works
aws dynamodb query --table-name app-patterns-dev-pooled --key-condition-expression 'pk = :p' --expression-attribute-values '{":p":{"S":"TENANT#globex"}}'                # AccessDeniedException
aws dynamodb scan --table-name app-patterns-dev-pooled                                                          # AccessDeniedException: Scan is not in the ceiling role
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN                                                 # then put the trust policy back to $FN only

# 6. Tier limits, tier change, metering, noisy-neighbour report
( for i in $(seq 1 60); do curl -s -o /dev/null -w '%{http_code}\n' "$API_URL/items" "${H[@]}" & done; wait ) | sort | uniq -c   # some 429: basic is 20 rps / burst 40
aws dynamodb update-item --table-name app-patterns-dev-tenants --key '{"tenantId":{"S":"acme"}}' --update-expression 'SET tier = :t' --expression-attribute-values '{":t":{"S":"premium"}}'
sleep 10; aws apigateway get-usage-plan-keys --usage-plan-id "$(out 10-api-data PremiumUsagePlanId)" --query 'items[].name'   # ["acme"]; TenantTierChanged on the bus
aws lambda invoke --function-name app-patterns-dev-metering --cli-binary-format raw-in-base64-out --payload "{\"date\":\"$(date -u +%F)\"}" /dev/stdout
aws dynamodb query --table-name app-patterns-dev-metering --key-condition-expression 'tenantId = :t' --expression-attribute-values '{":t":{"S":"acme"}}' --query 'Items[].[date.S,requests.N,tier.S]' --output text
aws cloudwatch get-insight-rule-report --rule-name app-patterns-dev-saas-requests-by-tenant --period 300 --max-contributor-count 5 --order-by Sum \
  --start-time "$(date -u -v-1H +%FT%TZ 2>/dev/null || date -u -d '1 hour ago' +%FT%TZ)" --end-time "$(date -u +%FT%TZ)" --query 'Contributors[].[Keys[0],ApproximateAggregateValue]' --output text

# 7. Failure injection: starve the API function, watch SAAS-UNHEALTHY go to ALARM (throttles + 5xx) within ~5 minutes, restore
aws lambda put-function-concurrency --function-name app-patterns-dev-saas-api --reserved-concurrent-executions 0
for i in $(seq 1 30); do curl -s -o /dev/null "$API_URL/items" "${H[@]}"; done
aws cloudwatch describe-alarms --alarm-names app-patterns-dev-SAAS-UNHEALTHY --alarm-types CompositeAlarm --query 'CompositeAlarms[0].[StateValue,AlarmRule]'
aws lambda delete-function-concurrency --function-name app-patterns-dev-saas-api
```

Expected observations: in steps 3-4 nothing reaches the Lambda when the token or key is missing or
forged (the access log shows 401/403 with an empty `tenantId`); step 5 proves the boundary is IAM,
not code; in step 6 the busiest-tenant share climbs and, with two tenants, `saas-noisy-neighbour`
may fire once a window has more than 100 requests; only step 7 pages, and the composite returns to
OK a few minutes after the concurrency limit is removed.

## Cleanup

```bash
# API keys were created by the onboarding workflow, not by CloudFormation: delete them first
for k in $(aws apigateway get-api-keys --query "items[?starts_with(description,'tenant ')].id" --output text); do aws apigateway delete-api-key --api-key "$k"; done
scripts/destroy-pattern.sh patterns/25-multi-tenant-saas dev     # deletes 30, 20, 10, 00 in that order
```

In prod the user pool, the three tables (with deletion protection) and the KMS key (30-day pending
deletion) stay behind by design; export the tenants and metering tables, then disable deletion
protection and delete them manually once you are sure.

## Variations and related patterns

* **Silo, pool and bridge.** This pattern is the *pool* model. *Silo* gives a tenant its own stack
  ([serverless web app](../02-serverless-web-app/) per tenant, or this pattern with
  `ProjectName=<tenant>`); *bridge* keeps API and identity pooled but gives premium tenants their
  own DynamoDB table: store a `tableName` per tenant in the registry, pass it to the Lambda and
  scope the session policy on the table ARN instead of `LeadingKeys`.
* **Per-tenant accounts.** For regulated enterprise tenants, deploy the whole pattern in a dedicated
  account from a control-plane pipeline; the registry becomes the map from tenant to account.
* **Cell-based deployment.** Above a few thousand tenants, or when a bad deploy must never affect
  every customer, shard tenants over independent copies of this stack with a thin router from
  `tenantId` to cell; see [cell-based architecture](../16-cell-based-architecture/).
* **Richer onboarding.** Provisioning that spans billing, DNS, SES identities and third-party
  systems is a saga; see [saga orchestration and CQRS](../11-saga-orchestration-cqrs/).
* **Relational data.** Aurora PostgreSQL with row-level security keyed on a session variable set
  from the `tenantId` claim gives the same guarantee for SQL workloads.

## Real-world examples

* **B2B software vendors (HR, payroll, CRM, project management).** A single-tenant product is
  rewritten as pooled to cut per-customer cost; the immutable tenant claim and the session-policy
  scope let the security team sign off on a shared table, and usage plans turn the
  free/pro/enterprise price list into enforced limits.
* **Financial technology and regtech.** Pooled for small customers, silo tables or accounts for
  banks with contractual isolation. The per-tenant CloudTrail evidence (session name and tag) and
  the metering table are what auditors ask for; `TenantTierChanged` events feed billing.
* **IoT and device-management platforms.** Tenants differ by orders of magnitude in traffic, so the
  noisy-neighbour alarm, table Contributor Insights and the "move a hot tenant to its own table"
  runbook get exercised regularly.
* **Health and education platforms.** Many small tenants (clinics, schools) with strict data
  separation and low individual traffic: a few dollars per tenant per month, with an IAM boundary
  rather than application code answering the data-protection review.

## References

* [SaaS Lens - AWS Well-Architected Framework](https://docs.aws.amazon.com/wellarchitected/latest/saas-lens/saas-lens.html)
* [SaaS tenant isolation strategies (AWS whitepaper)](https://docs.aws.amazon.com/whitepapers/latest/saas-tenant-isolation-strategies/saas-tenant-isolation-strategies.html)
* [SaaS architecture fundamentals (AWS whitepaper)](https://docs.aws.amazon.com/whitepapers/latest/saas-architecture-fundamentals/saas-architecture-fundamentals.html)
* [AWS SaaS Factory program](https://aws.amazon.com/partners/programs/saas-factory/)
* [Amazon Cognito: pre token generation Lambda trigger](https://docs.aws.amazon.com/cognito/latest/developerguide/user-pool-lambda-pre-token-generation.html)
* [Amazon Cognito pricing and feature plans](https://aws.amazon.com/cognito/pricing/)
* [IAM: session policies](https://docs.aws.amazon.com/IAM/latest/UserGuide/access_policies.html#policies_session)
* [AWS STS AssumeRole API (policy size limits, session tags)](https://docs.aws.amazon.com/STS/latest/APIReference/API_AssumeRole.html)
* [IAM and AWS STS quotas](https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_iam-quotas.html)
* [DynamoDB: using IAM policy conditions for fine-grained access control (`dynamodb:LeadingKeys`)](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/specifying-conditions.html)
* [DynamoDB: partition key design best practices](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/bp-partition-key-design.html)
* [API Gateway: usage plans and API keys](https://docs.aws.amazon.com/apigateway/latest/developerguide/api-gateway-api-usage-plans.html)
* [API Gateway: Cognito user pool authorizers](https://docs.aws.amazon.com/apigateway/latest/developerguide/apigateway-integrate-with-cognito.html)
* [API Gateway: `$context` variables for access logging](https://docs.aws.amazon.com/apigateway/latest/developerguide/api-gateway-mapping-template-reference.html#context-variable-reference)
* [CloudWatch Contributor Insights](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/ContributorInsights.html)
* [CloudWatch Embedded Metric Format specification](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/CloudWatch_Embedded_Metric_Format_Specification.html)
* [CloudWatch composite alarms](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/Create_Composite_Alarm.html)
* [Step Functions: error handling, retries and catchers](https://docs.aws.amazon.com/step-functions/latest/dg/concepts-error-handling.html)
* [Lambda with DynamoDB Streams (partial batch responses, bisect, on-failure destinations)](https://docs.aws.amazon.com/lambda/latest/dg/with-ddb.html)
* [AWS AppConfig feature flags](https://docs.aws.amazon.com/appconfig/latest/userguide/what-is-appconfig.html)
* [Amazon EventBridge Scheduler](https://docs.aws.amazon.com/scheduler/latest/UserGuide/what-is-scheduler.html)
* [AWS WAF managed rule groups](https://docs.aws.amazon.com/waf/latest/developerguide/aws-managed-rule-groups-list.html)
* [Repository conventions](../../docs/conventions.md)
