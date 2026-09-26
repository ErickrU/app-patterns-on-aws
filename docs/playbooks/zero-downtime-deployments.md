# Playbook: zero-downtime deployments

`Dimensions: deployment, compute, network, database` · `Long-term fix: patterns 23, 01, 03, 16` · Back to the [playbook index](README.md).

## Symptom

Every release means a maintenance window, a banner, or a few minutes of errors. The business wants
changes shipped continuously without users noticing. Or: a deployment just caused an outage and the
rollback took as long as the deployment.

## What is really being asked

Can you design a release process where new code goes live without dropping connections or requests,
where a bad release is detected by machines and reverted automatically, and where the whole path is
automated from commit to production? The building blocks are blue/green and canary strategies, DNS or
load-balancer traffic shifting, CI/CD, immutable golden images, connection draining and health checks,
plus the harder part everyone forgets: database schema changes.

## Data to collect first

Before changing the process, measure it:

```bash
# How long do deployments take, how often do they fail, how long does rollback take?
aws deploy list-deployments --application-name my-app --deployment-group-name prod --include-only-statuses Failed Succeeded Stopped \
  --create-time-range start=2025-01-01T00:00:00Z,end=2025-07-01T00:00:00Z
aws deploy get-deployment --deployment-id d-ABC123 --query 'deploymentInfo.[status,createTime,completeTime,deploymentConfigName,rollbackInfo]'
aws codepipeline list-pipeline-executions --pipeline-name my-pipeline --max-results 20 \
  --query 'pipelineExecutionSummaries[].[startTime,lastUpdateTime,status]' --output table

# Did deployments correlate with errors? (5xx around deployment times)
aws cloudwatch get-metric-statistics --namespace AWS/ApplicationELB --metric-name HTTPCode_Target_5XX_Count \
  --dimensions Name=LoadBalancer,Value=app/my-alb/abc123 --statistics Sum --period 60 \
  --start-time 2025-06-01T09:30:00Z --end-time 2025-06-01T10:30:00Z

# Current deployment configuration: draining, health checks, rolling update policy
aws elbv2 describe-target-group-attributes --target-group-arn arn:... --query 'Attributes[?Key==`deregistration_delay.timeout_seconds`]'
aws elbv2 describe-target-groups --target-group-arns arn:... --query 'TargetGroups[0].[HealthCheckPath,HealthCheckIntervalSeconds,HealthyThresholdCount,UnhealthyThresholdCount]'
aws ecs describe-services --cluster prod --services api --query 'services[0].deploymentConfiguration'
aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names my-asg --query 'AutoScalingGroups[0].[HealthCheckType,HealthCheckGracePeriod]'

# Is the application stateless? Sessions on disk or in memory make instances non-replaceable
# Long-lived connections (WebSockets, gRPC streams) need explicit draining behaviour
```

Also collect: how long an instance or task takes from launch to healthy (bounds how fast you can shift),
whether the schema is versioned, and whether feature flags exist.

## Dimensions to check

| Dimension | Requirement for zero downtime |
|---|---|
| Network / load balancer | Health checks that verify readiness (dependencies reachable, warm-up done); deregistration delay (connection draining) at least as long as the longest request; for DNS-based switching, low TTLs and awareness that clients cache |
| Compute | Stateless instances or tasks built from immutable images; enough capacity to run old and new side by side (N+1 or 2N); graceful shutdown on SIGTERM that stops accepting and finishes in-flight work within the drain window |
| Storage | No local state that matters; shared state in S3, EFS or a database |
| Database | Schema changes that are backwards compatible with the previous code version (expand/contract), so old and new run together during the shift; migrations decoupled from deploys |
| Operating system | Golden images (AMIs or container images) built and tested by the pipeline, never patched in place |
| Application | Backwards-compatible APIs between versions (clients and other services may see both), feature flags to separate deploy from release, idempotent start-up, configuration from the environment |

## Strategies

| Strategy | How it works | Rollback | Cost | Risk exposure | Where |
|---|---|---|---|---|---|
| **Rolling (in place)** | Replace instances or tasks in batches behind the load balancer; wait for health and signals between batches | Redeploy the previous version (slow) | No extra capacity | Each batch exposes some users; mixed versions for the whole roll | CloudFormation `AutoScalingRollingUpdate`; ECS rolling with `minimumHealthyPercent`/`maximumPercent`; Kubernetes `RollingUpdate` |
| **Blue/green** | Deploy the full new version (green) alongside the old (blue); switch all traffic at once (listener rule or DNS); keep blue for fast rollback | Switch back in seconds | 2x capacity during the deploy | All users at once, but for a short, controlled moment | CodeDeploy blue/green for ECS, Lambda and EC2; two target groups on one ALB; Route 53 weighted records for DNS switching |
| **Canary** | Shift a small share (1-10%) to the new version, watch alarms for a bake time, then shift the rest (linear or all at once) | Shift back automatically on alarm | Small extra capacity | A few users for a short time | CodeDeploy `Canary10Percent5Minutes`, `Linear10PercentEvery1Minute`; ALB weighted target groups; Lambda alias weights; API Gateway stage canaries |
| **DNS switch (active/passive)** | Two full environments; Route 53 weighted or failover record moves users | Move the record back; bounded by TTL and client caching | 2x capacity | Depends on TTL; clients that ignore TTL stay on the old version | Route 53 weighted routing; Global Accelerator traffic dials for instant, TTL-free shifting |
| **Feature flags (dark launch)** | Deploy code with the feature off; turn it on for a cohort at runtime | Turn the flag off (seconds) | None | Only the enabled cohort | AWS AppConfig feature flags |
| **Cell by cell** | Deploy to one cell, then a percentage, then all | Stop the wave | None | One cell's customers | [cell-based architecture](../../patterns/16-cell-based-architecture/) |

Canary through the load balancer (weighted target groups) is preferred over DNS switching for web
applications: it is instant, precise, and does not depend on client resolvers. Use DNS or Global
Accelerator switching when the two environments are in different Regions or when the load balancer
itself is being replaced.

## Database changes without downtime

The database is where "zero downtime" usually fails. Rules:

1. **Expand, migrate, contract.** Add the new column or table (compatible with old code), deploy code
   that writes both and reads new, backfill, then remove the old column in a later release once no code
   reads it.
2. **Never rename or drop in the same release as the code change.**
3. **Run migrations as a separate pipeline step** before the code deploy, with a lock and a timeout, and
   make them idempotent.
4. **Use online schema change tools** for large tables (`pt-online-schema-change`, `gh-ost`,
   PostgreSQL `CREATE INDEX CONCURRENTLY`, Aurora fast DDL) to avoid long locks.
5. **Test on a restored clone** (RDS snapshot restore or Aurora clone) in the pipeline.
6. **Prefer additive API changes** for the same reason: old and new clients coexist.

## Likely failure points

| Failure | Detection | Prevention |
|---|---|---|
| Health check passes before the app is ready | 5xx immediately after each new instance joins | Readiness check that tests dependencies; health check grace period; `cfn-signal` after warm-up |
| Connections cut during deregistration | Client errors at batch boundaries | Deregistration delay ≥ longest request; app stops accepting on SIGTERM and finishes in flight |
| Mixed versions incompatible | Errors only during the roll | Backwards-compatible APIs and schema; contract tests |
| Rollback takes as long as deploy | Long incident | Blue/green or canary with the old version still running |
| Bad release not detected by machines | Humans notice hours later | Alarms on 5xx, latency and business metrics wired to CodeDeploy auto-rollback |
| Migration locks a table | Site hangs during deploy | Online schema change tools; migrations off-peak and separate |
| Configuration or secret drift between environments | Works in staging, fails in prod | Same templates, parameters per environment, secrets from Secrets Manager |
| Cache or CDN serves old assets with new HTML | Broken pages | Versioned asset filenames; deploy assets before HTML |

## Short-term mitigation (for the next release)

1. Make health checks honest and set the deregistration delay to the longest request.
2. Move to two target groups and CodeDeploy blue/green or canary with automatic rollback on the 5xx and
   latency alarms.
3. Separate the migration step and make the next schema change additive.
4. Put the pending risky feature behind an AppConfig flag.
5. Publish deployment markers to the dashboard so incidents can be correlated with releases.

## Long-term architecture fix

* Full pipeline with build, tests, security scans, golden image or container build, staging deploy,
  automated tests, manual approval, production canary with alarm-based rollback:
  [CI/CD pipeline](../../patterns/23-ci-cd-pipeline/).
* Stateless compute behind an ALB with signals and rolling or blue/green updates:
  [three-tier web app](../../patterns/01-three-tier-web-app/); or ECS services with CodeDeploy
  blue/green: [microservices on ECS Fargate](../../patterns/03-microservices-ecs-fargate/).
* Blast-radius control for large fleets: [cell-based architecture](../../patterns/16-cell-based-architecture/).
* Incremental migration of a monolith behind a router so each slice can be deployed independently:
  [strangler fig migration](../../patterns/26-strangler-fig-migration/).

## Automation and monitoring to add

* CodeDeploy deployment groups with `autoRollbackConfiguration` on `DEPLOYMENT_FAILURE` and
  `DEPLOYMENT_STOP_ON_ALARM`, linked to the 5xx, p99 latency and a business metric alarm.
* Pipeline metrics: lead time, deployment frequency, change failure rate, time to restore, on a
  dashboard.
* Synthetics canary that runs the critical user journey continuously and gates the bake time.
* Deployment events (CodeDeploy, CloudFormation) to EventBridge to annotate dashboards and notify the
  channel.
* Pre-deploy checks: migration dry run on a clone, contract tests, image scan, cfn-lint and
  policy-as-code on templates.
* Game day: deliberately deploy a version that returns 5xx to staging and time the automatic rollback.

## Level-of-depth notes

* **Basic:** "Deploy at night and reboot the servers."
* **Solid:** Blue/green or canary with a load balancer, health checks and connection draining, CI/CD
  with CodePipeline and CodeDeploy, golden images built by the pipeline, automated tests.
* **Expert:** Adds alarm-driven automatic rollback, weighted target groups versus DNS switching (and
  why TTL makes DNS the slower choice), expand/contract schema changes with online tools and
  migrations as a separate step, feature flags to separate deploy from release, cell-by-cell waves,
  and the delivery metrics that show whether the process is actually getting safer.
