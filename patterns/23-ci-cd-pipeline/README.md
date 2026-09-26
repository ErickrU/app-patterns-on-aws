# 23. CI/CD pipeline for infrastructure and applications

`Pillars: Operational Excellence · Security` · `Complexity: medium-high` · `Cost tier: $ (dev ≈ USD 75/month, prod ≈ USD 160/month, mostly the sample ECS service)`

Three delivery pipelines built from CodePipeline, CodeBuild and CodeDeploy, each teaching a
different way of getting change into production safely: an **infrastructure pipeline** that lints,
scans and deploys CloudFormation through reviewed change sets; an **ECS blue/green pipeline** that
shifts traffic to a new task set 10% at a time behind an ALB; and a **Lambda canary release** with
pre- and post-traffic hooks. Every one of them rolls back on its own when an alarm fires.

## TL;DR

* Layer 00 is the shared foundation: a KMS-encrypted artifact bucket, a CodeConnections link to
  GitHub (created pending, authorised once in the console), an ECR repository with immutable tags
  and scan-on-push, a notification topic, and three roles with three jobs (orchestrate, build,
  deploy) scoped by name prefix. The deployment role carries a permissions boundary. Optional
  GitHub Actions OIDC provider and role for teams that keep CI outside AWS.
* Layer 10 is the infrastructure pipeline (CodePipeline V2): path-filtered trigger, `cfn-lint` +
  `cfn-guard` security rules + `validate-template` + unit tests with test reports, dev deployment
  via `CHANGE_SET_REPLACE`/`CHANGE_SET_EXECUTE` with stage-level rollback and a smoke test, a manual
  promotion gate, and a prod stage that creates the change set, waits for a reviewer and executes
  it. A pipeline variable and an entry condition can skip prod.
* Layer 20 is a self-contained ECS Fargate service with two target groups and two listeners
  (production and test), `DeploymentController: CODE_DEPLOY`, a deployment group using
  `CodeDeployDefault.ECSCanary10Percent5Minutes`, an `AfterAllowTestTraffic` hook, four rollback
  alarms, and a pipeline that pushes the image to ECR, renders `codedeploy/taskdef.json` and
  `appspec-ecs.yaml` and runs the deployment from an image tag variable.
* Layer 30 is a Lambda function behind a `live` alias with a CodeDeploy deployment group using
  `CodeDeployDefault.LambdaCanary10Percent5Minutes`, `BeforeAllowTraffic` / `AfterAllowTraffic`
  hook functions that smoke-test and report through `PutLifecycleEventHookExecutionStatus`, an
  errors alarm for rollback, and a CodeBuild release job that publishes a version and starts the
  deployment from `codedeploy/appspec-lambda.yaml`.
* Layer 40 turns CodePipeline and CodeDeploy events into metrics (executions and deployments by
  state), alarms on failures, and a dashboard with build duration, a lead-time proxy and the
  runtime effect of deployments on the service and the function.

## Problem and context

A team deploys by hand: someone runs `aws cloudformation deploy` from a laptop with admin
credentials, someone else pushes a container image and restarts the service, and the Friday release
is a two-hour call. Nobody knows which commit is in production. A bad release is noticed by
customers, and rolling back means finding the previous image tag in a chat history. Security asks
who can deploy to production and the honest answer is "anyone with the shared credentials".

Continuous integration (every commit is built and tested), continuous delivery (every commit that
passes is *ready* to deploy, with a human deciding when) and continuous deployment (every passing
commit *is* deployed) are steps on one road. The destination is the same: small changes, verified
automatically, deployed by a machine that only has the permissions it needs, observed while they
roll out, and reverted automatically when they misbehave. This pattern shows the AWS-native way to
build that road for both infrastructure and applications, and explains the deployment strategies
so the choice between blue/green, canary and rolling is an informed one.

## When to use it / when not to use it

Use it when:

* You deploy CloudFormation by hand or with admin credentials and want reviewed, auditable,
  least-privilege deployments.
* Releases cause outages or need long maintenance windows: blue/green and canary deployments with
  alarm-based rollback are the fix, and CodeDeploy implements both without custom code.
* You run on AWS and prefer managed, IAM-integrated tooling over operating a CI server.
* You want deployment health (failures, rollbacks, lead time) as metrics next to service health.

Do not use it when:

* Your organisation already standardised on GitHub Actions, GitLab CI or another CI system: keep
  it, and use only layer 00's OIDC role (GitHub) plus layers 20/30's CodeDeploy pieces, which any
  CI can drive with `aws deploy create-deployment`.
* You build with CDK: CDK Pipelines generates the equivalent of layers 00 and 10 (self-mutating
  pipelines, cross-account stages) and is the better fit; the deployment strategies still apply.
* The workload is a monolith on EC2 with in-place deployments and no load balancer: start with
  CodeDeploy's Server platform (not shown here) or the rolling updates of the
  [three-tier web app](../01-three-tier-web-app/).

## Architecture

```mermaid
flowchart TB
    Dev([Developer]) -->|git push| GH[GitHub repository]
    GH -->|CodeConnections<br/>path-filtered trigger| SRC

    subgraph Foundation["Layer 00 - foundation"]
        KMS[KMS key]
        ART[(Artifact bucket<br/>SSE-KMS, 90-day expiry)]
        ECR[(ECR repository<br/>immutable tags, scan on push)]
        SNS[SNS notifications]
        ROLES[Roles: pipeline / build / deploy<br/>deploy role has a permissions boundary]
        OIDC[GitHub Actions OIDC role<br/>optional]
    end

    subgraph Infra["Layer 10 - infrastructure pipeline (V2)"]
        SRC[Source] --> BUILD[Build: cfn-lint, cfn-guard,<br/>validate-template, tests]
        BUILD --> DEV[Deploy dev: change set + execute<br/>stage rollback on failure]
        DEV --> SMOKE[Smoke test]
        SMOKE --> GATE{Manual approval}
        GATE --> PCS[Prod: create change set]
        PCS --> REVIEW{Review change set}
        REVIEW --> PEXEC[Prod: execute change set]
    end

    subgraph ECS["Layer 20 - ECS blue/green"]
        APIPE[Pipeline: push image to ECR,<br/>render taskdef + appspec] --> CDE[CodeDeploy ECS<br/>Canary 10% / 5 min]
        CDE --> ALB[ALB: prod listener :80<br/>test listener :8080]
        ALB --> BLUE[Target group blue<br/>task set v1]
        ALB --> GREEN[Target group green<br/>task set v2]
        HOOK1[Hook: AfterAllowTestTraffic] -.-> CDE
        AL1[Alarms: 5xx, p99, unhealthy] -.->|rollback| CDE
    end

    subgraph Lambda["Layer 30 - Lambda canary"]
        REL[CodeBuild release job:<br/>publish version, appspec] --> CDL[CodeDeploy Lambda<br/>Canary 10% / 5 min]
        CDL --> ALIAS[Alias live<br/>v1 90% / v2 10%]
        HOOK2[Hooks: BeforeAllowTraffic<br/>AfterAllowTraffic] -.-> CDL
        AL2[Alarm: alias errors] -.->|rollback| CDL
    end

    subgraph Obs["Layer 40 - observability"]
        EVT[EventBridge -> log group<br/>-> metric filters] --> DASH[Dashboard + alarms<br/>executions, deployments, lead time]
    end

    Infra -.-> ART
    ECS -.-> ECR
    Infra -.-> SNS
    ECS -.-> SNS
    Lambda -.-> SNS
```

## Components

| Service | Role in this pattern | Why this service | Alternatives |
|---|---|---|---|
| AWS CodePipeline (V2) | Orchestrates the infrastructure pipeline and the ECS application pipeline: source, build, deploy, approvals; triggers with branch and path filters, pipeline variables, stage-level rollback and entry conditions. | Managed, IAM-native orchestration with first-class CloudFormation and CodeDeploy actions; V2 adds the features (filters, variables, conditions) that used to need Lambda glue. | GitHub Actions, GitLab CI, Jenkins, CDK Pipelines (which generates CodePipeline). |
| AWS CodeConnections | OAuth connection to GitHub (or GitLab, Bitbucket) used by the source actions and by the CodeBuild release job. | No personal access tokens stored anywhere; the handshake is done once in the console and can be revoked there. | Webhook + token in Secrets Manager (older CodePipeline source action). |
| AWS CodeBuild | Static checks (cfn-lint, cfn-guard, validate-template, unit tests with JUnit reports), smoke test, image build/push, Lambda release job. Graviton (arm64) build hosts. | Per-minute billing, no servers, IAM role per project, native test reports; arm64 containers cost less and match the arm64 targets. | GitHub-hosted runners, self-hosted runners on ECS/EC2. |
| AWS CloudFormation (change sets) | `CHANGE_SET_REPLACE` then `CHANGE_SET_EXECUTE`: the diff of the deployment is an artifact a human can review before prod. | Change sets make "what will this deployment do" answerable before it does it; the deployment role, not the developer, holds the permissions. | Direct `CREATE_UPDATE` action (no review), CDK deploy. |
| AWS CodeDeploy (ECS platform) | Blue/green deployment group: second task set, test listener, canary traffic shift, hooks, alarm rollback, blue termination after 5 minutes. | The only managed way to do traffic-shifting deployments on ECS with a rollback that does not need a redeploy. | ECS rolling update with circuit breaker (no traffic control, see pattern 03), App Mesh / VPC Lattice weighted routing. |
| AWS CodeDeploy (Lambda platform) | Canary deployment group moving an alias's weights between versions with pre/post traffic hooks and alarm rollback. | Alias weights are the Lambda-native mechanism for canaries; CodeDeploy automates the schedule, hooks and rollback. | SAM `DeploymentPreference` (generates the same resources), manual `update-alias --routing-config`. |
| Amazon ECR | Image repository with immutable tags, scan on push (basic scanning), KMS encryption, lifecycle policy. | Immutability means a tag is a fact; scanning finds known CVEs before deployment. | Docker Hub / other registries (pull-through cache in ECR recommended). |
| Amazon ECS on Fargate + ALB | The sample service: two target groups, production listener (80/443) and test listener (8080, VPC only), tasks in private subnets. | Fargate needs no hosts to patch; the ALB listener swap is how blue/green traffic control works. | EC2-backed ECS (same CodeDeploy flow), EKS with Argo Rollouts. |
| AWS Lambda | The canary sample function, the CodeDeploy hooks (three functions), each with its own least-privilege role. | Hooks must be Lambda functions; the sample function shows alias-based versioning. | - |
| Amazon EventBridge | Pipeline and deployment state changes to SNS (layer 10) and to a log group for metrics (layer 40). | CodePipeline and CodeDeploy emit events, not metrics; EventBridge is the bridge. | CodeStar Notifications rules (SNS/Chatbot only). |
| Amazon CloudWatch | Log groups for every build and function, metric filters over delivery events, alarms (pipeline failed, deployment failed, release build failed, rollback signals), dashboard. | Delivery health and runtime health on one screen. | Third-party DevOps dashboards. |
| Amazon SNS | One topic for approvals, state changes, deployment triggers and alarms. | Fan-out to e-mail, chat (see [observability stack](../21-observability-stack/) for Slack) and ticketing. | - |
| AWS KMS | One CMK for artifacts, images, logs and the topic. | Encrypted artifacts and an audit trail of who decrypted what are baseline requirements for a delivery system. | AWS-managed keys. |
| AWS IAM | Pipeline, build, deployment (with permissions boundary), CodeDeploy service roles, hook roles, optional GitHub OIDC provider and role. | Least privilege per job; the boundary caps what any deployed template can grant. | A single admin role (the anti-pattern this replaces). |

## Request and data flow

**Infrastructure change (layer 10):**

1. A developer merges to `main`; the push touches `patterns/01-three-tier-web-app/...`. The V2
   trigger's path filter matches, so an execution starts (pushes elsewhere do nothing).
2. Source downloads the commit through the CodeConnections connection into the artifact bucket
   (SSE-KMS) and exposes `#{SourceVariables.CommitId}` for later stages.
3. Build runs on an arm64 CodeBuild host: cfn-lint against every template of the target pattern
   with the repository's `.cfnlintrc.yaml` (JUnit report), cfn-guard with the security rules
   written in the buildspec, `validate-template`, and `pytest` if a `tests/` directory exists. A
   failed rule fails the execution here, before any account is touched.
4. Deploy dev: `CreateChangeSet` (CloudFormation assumes the deployment role, bounded by the
   permissions boundary), `ExecuteChangeSet` (writes the stack outputs to `outputs.json`), then the
   smoke test project reads the outputs and probes the stack. If any action fails, the stage's
   `OnFailure: ROLLBACK` reverts the dev stack to its last good state.
5. Promote to prod: a manual approval with the commit link and a notification on the topic. With
   the `DeployToProd` variable set to false, the next stage is skipped entirely.
6. Deploy prod: the change set is created first; a second approval asks the reviewer to open it
   (look for `Replacement: True`); only then is it executed, with stage rollback on failure.

**Application release on ECS (layer 20):**

1. A push to `patterns/23-ci-cd-pipeline/codedeploy/` (or a manual start with `ImageTag` and
   `AppColor` variables) starts the ECS pipeline.
2. The image build project logs in to ECR, pushes the image under the requested immutable tag if
   it is not there yet (a real build runs `docker build`), renders `taskdef.json` and
   `appspec.yaml` from the templates in `codedeploy/` and writes `imageDetail.json` with the image
   digest.
3. The `CodeDeployToECS` action registers the task definition (substituting `<IMAGE1_NAME>`),
   substitutes `<TASK_DEFINITION>` in the AppSpec and starts the deployment.
4. CodeDeploy starts a green task set in the other target group, waits for its health checks,
   points the test listener (8080, VPC-only) at it and invokes the `AfterAllowTestTraffic` hook,
   which verifies every target is healthy and reports `Succeeded`.
5. Traffic shifts 10% to green; after 5 minutes, 100%. During the shift the four alarms (target
   5xx, p99 latency, unhealthy hosts on either group) are polled; any ALARM state stops the
   deployment and re-points the production listener at blue. Five minutes after success the blue
   task set is terminated.

**Application release on Lambda (layer 30):** the release job publishes a new version, renders the
AppSpec with current and target versions, and creates the deployment. CodeDeploy runs
`BeforeAllowTraffic` (the hook invokes the target version directly with a health probe), moves
10% of the alias to the new version, watches the errors alarm for 5 minutes, moves 100%, runs
`AfterAllowTraffic` (the hook exercises the alias) and finishes. A `Failed` hook or the alarm
returns the alias to the previous version.

## Well-Architected review

### Operational Excellence

* **OPS 5 (reduce defects, ease remediation, improve flow):** every change goes through the same
  automated checks; templates are linted and scanned before deployment; test reports are kept;
  small path-filtered pipelines keep feedback fast.
* **OPS 6 (mitigate deployment risks):** change sets reviewed before prod, blue/green and canary
  traffic shifting, hooks that validate before exposure, alarm-based automatic rollback, stage-level
  rollback for infrastructure. The blast radius of a bad release is 10% of traffic for a few
  minutes.
* **OPS 7 (readiness):** the Validation section rehearses a failed hook, an alarm rollback and a
  rejected change set, so the team has seen a rollback before it matters.
* **OPS 8 / OPS 4 (observability):** layer 40 makes delivery measurable: executions and
  deployments by state, failures, build duration, lead-time proxy; alarms on failed pipelines and
  deployments.
* **OPS 11 (evolve):** pipelines are templates; changing a gate is a pull request.

### Security

* **SEC 2 / SEC 3 (identities and permissions):** no long-lived credentials anywhere: CodeConnections
  for git, OIDC for GitHub Actions, IAM roles for every job. The pipeline role can only start this
  project's builds, touch stacks named `<project>-*` and pass one deployment role to
  CloudFormation; the build role cannot deploy; the deployment role is bounded.
* **SEC 11 (security in the development lifecycle):** cfn-guard rules enforce the repository's
  security defaults on every template; ECR scans every image on push; approvals are recorded in
  CodePipeline's history; artifacts are encrypted and expire.
* **SEC 8 / SEC 9 (data protection):** artifacts, images, logs and notifications use the CMK; the
  bucket policy rejects unencrypted uploads and non-TLS access.
* **SEC 1 (operate securely):** the permissions boundary denies account-takeover actions and
  disabling of CloudTrail, Config, GuardDuty and Security Hub even to a template that asks for
  them; with `EnforceBoundaryOnCreatedRoles=true` every role a template creates inherits the cap.

### Reliability

* **REL 8 (implement change):** deployments are automated, incremental (canary), observed and
  reversible; infrastructure changes are previewed as change sets.
* **REL 11 (withstand component failures):** blue stays running until green has served
  production traffic for 5 minutes; the ECS service keeps its desired count throughout.
* **REL 12 (test reliability):** hooks and smoke tests are the automated part of a game day; the
  Validation section is the manual part.

### Performance Efficiency

* **PERF 2 (compute selection):** arm64 CodeBuild hosts and arm64 Fargate tasks; small compute
  types for builds that are I/O bound.
* **PERF 5 (process):** the dashboard shows p99 latency and healthy targets per group across a
  deployment, so a performance regression is attributed to a release, not discovered a week later.

### Cost Optimization

* **COST 5 / COST 9:** pay-per-minute builds, no CI servers, artifacts expire after 90 days, ECR
  lifecycle keeps 20 images, one NAT gateway in dev; the sample ECS service runs one task in dev.
* **COST 7:** Fargate Spot is enabled on the cluster as a capacity provider for non-production
  task sets.

### Sustainability

* **SUS 2 / SUS 5:** builds run only when the relevant path changes; Graviton for builds and
  tasks; short artifact retention.

## Failure modes and resilience

| Failure | Blast radius | Detection | Mitigation (built in) |
|---|---|---|---|
| Template fails lint or a guard rule | None (nothing deployed) | Build stage red, test report shows the rule and template | Fix and push; the pipeline is the gate |
| Dev change set fails to execute | Dev stack | `OnFailure: ROLLBACK` reverts the stage; pipeline FAILED event to SNS and metrics | Stack returns to the last successful execution's state |
| Bad template reaches prod review | None until approved | Reviewer sees `Replacement: True` or unexpected deletes in the change set | Reject the approval; the change set is discarded |
| Green task set never becomes healthy | None (blue still serves 100%) | Deployment fails at `Install`; `DeploymentsFailed` metric and alarm | Automatic rollback; blue untouched |
| New version returns 5xx after the 10% shift | 10% of requests for at most 1-3 minutes | `bg-target-5xx` alarm | CodeDeploy stops the deployment and re-points the production listener; alarm and SNS notification |
| Latency regression in the new version | 10% of requests | `bg-latency-p99` alarm | Same rollback |
| Hook reports Failed (or times out) | None (test traffic only) | Deployment fails at the hook event; hook logs explain why | Rollback; fix the code or the hook |
| Lambda canary version throws | 10% of invocations for about a minute | `canary-app-errors` alarm (2 errors/minute) | Alias returns to the previous version; release build fails and alarms |
| CodeConnections still PENDING | Pipelines cannot start | Source action error "connection not available" | Complete the handshake once in the console |
| Deployment role lacks a permission for a new resource type | Dev stage fails | CloudFormation error in the change set execution | Extend the deployment role inline policy (PowerUserAccess covers most services); the boundary intentionally blocks a few |
| Artifact bucket object expired (90 days) for a stale execution | Execution cannot resume | Action error | Re-run the pipeline; artifacts are reproducible from git and ECR |
| Approval not acted on | Execution waits | Approval times out after 7 days (prod review after 24 hours) | Execution fails cleanly; a new commit supersedes it (infra pipeline uses SUPERSEDED mode) |
| CloudFormation drift on listeners / alias after CodeDeploy deployments | Confusing diffs | Drift detection on layers 20/30 | Expected: CodeDeploy owns the listener default actions, task definition and alias after the first deployment; update those through deployments, not stack updates |

Recovery objectives for a bad release: **time to detect** 1-3 minutes (alarm periods),
**time to recover** under 2 minutes for a traffic-shifting rollback (blue is still running), 5-10
minutes for an infrastructure stage rollback (CloudFormation reverts the resources it changed).

## Scaling and performance

* **Pipelines.** V2 pipelines bill per action execution minute, so the number of pipelines is not
  the cost driver; one pipeline per deployable unit (a pattern, a service) keeps executions short
  and blast radius small. Use `PARALLEL` execution mode for feature-branch pipelines, `QUEUED` for
  application releases that must be applied in order (layer 20), `SUPERSEDED` for infrastructure
  where the latest commit is what matters (layer 10).
* **Builds.** Cache dependencies (`cache: paths` in the buildspec with an S3 cache, or local
  Docker layer cache) once builds exceed a few minutes; move from `BUILD_GENERAL1_SMALL` to
  `MEDIUM` for Docker builds; use CodeBuild reserved capacity fleets for always-warm hosts if
  queue time matters.
* **Deployments.** The canary configuration is the throttle: `ECSCanary10Percent5Minutes` for
  services with steady traffic (enough requests in 5 minutes to trip an alarm),
  `ECSLinear10PercentEvery1Minutes` for a smoother ramp, `AllAtOnce` for non-production. Set
  alarm periods shorter than the canary interval, otherwise the shift completes before the alarm
  can evaluate. For low-traffic services, add the hooks' synthetic checks (they do not depend on
  real traffic).
* **Change sets.** A change set on a stack with hundreds of resources takes minutes to compute;
  split large templates into layers (as this repository does) so each pipeline deploys a small
  stack.
* **Concurrency.** CodeDeploy allows one active deployment per deployment group; the ECS pipeline
  queues executions for that reason.

## Security controls

| Layer | Control |
|---|---|
| Source | CodeConnections (OAuth app, revocable), branch and path filters, `DetectChanges` off so only the filtered trigger starts executions |
| Identity | One role per job: pipeline (orchestrate, prefix-scoped), build (no deploy rights), deployment (PowerUserAccess + IAM subset, permissions boundary), CodeDeploy service roles (AWS managed policies + hook invoke), hook roles (invoke one function, report to one deployment group); every trust policy pins `aws:SourceAccount` |
| Permissions boundary | Denies IAM users/keys/OIDC providers, Organizations and Account APIs, disabling CloudTrail/Config/GuardDuty/Security Hub, KMS key deletion, account-level S3 public access changes, and edits to the boundary itself; optional enforcement on created roles |
| Secrets | Build secrets only from Secrets Manager (`<project>/<env>/ci/*`) or Parameter Store, referenced with `secrets-manager` / `parameter-store` types in buildspecs; never `PLAINTEXT` environment variables, never in the repository |
| Artifacts | SSE-KMS enforced by bucket policy, TLS only, 90-day expiry, versioning |
| Images | Immutable tags, scan on push, KMS encryption, deployments reference the digest (`imageDetail.json`) |
| Templates | cfn-lint with the repository config, cfn-guard rules (public access block, encryption, IMDSv2, private and encrypted databases, no 22/3389 from the internet), `validate-template` |
| Network (sample service) | Tasks in private subnets, ALB 80/443 public, test listener 8080 from the VPC CIDR only, security groups chained ALB to tasks |
| Approvals | Two human gates in prod (promotion, change set review) with SNS notification and console links; approvals are logged in the execution history |
| Observability | Every build and function writes to an explicit, encrypted log group; delivery events are kept 90 days (dev) / 2 years (prod) |

Not included, deliberately: software bill of materials (SBOM) generation and signing (add
`syft` / `cosign` steps to the image build and enable Amazon Inspector enhanced scanning),
cross-account deployments (a deployment role per target account assumed by the pipeline role),
and branch protection rules on GitHub (required reviews, status checks), which belong to the
repository, not the pipeline.

## Cost model

Indicative monthly cost in `us-east-1`, on-demand pricing, for the pattern as shipped with a dozen
pipeline executions and a dozen deployments per month. The delivery tooling is cheap; the sample
ECS service (ALB, NAT, Fargate tasks) is most of the bill.

| Component | dev (as shipped) | prod (as shipped) | Notes |
|---|---|---|---|
| CodePipeline V2 (2 pipelines) | ≈ 1 | ≈ 2 | 0.002 per action-execution minute; the first 100 minutes free |
| CodeBuild (arm64 small, ~60 min/month) | ≈ 0.2 | ≈ 0.5 | 0.0034 per build minute for `BUILD_GENERAL1_SMALL` arm64 |
| CodeDeploy | free | free | No charge for ECS and Lambda deployments |
| CodeConnections | free | free | |
| ECR (2 GB, scan on push) | ≈ 0.2 | ≈ 0.5 | 0.10 per GB-month; basic scanning free |
| Artifact bucket (S3, KMS requests) | ≈ 0.5 | ≈ 1 | 90-day expiry |
| ECS Fargate sample service (arm64 0.25 vCPU / 0.5 GB) | 1 task ≈ 8 | 3 tasks ≈ 24 (+ green set during deployments) | Fargate Spot capacity provider available for dev |
| Application Load Balancer | ≈ 18 + LCUs | ≈ 18 + LCUs | |
| NAT gateway | 1 x ≈ 32 + data | 2 x ≈ 65 + data | Interface endpoints for ECR/Logs (pattern 03) are an alternative at ≈ 22/month |
| Lambda (sample + 3 hooks) | ≈ 0 | ≈ 0 | Free tier covers it |
| CloudWatch (10 alarms, 4 metric filters, ~10 metrics, dashboard, logs) | ≈ 5 | ≈ 8 | Dashboard beyond the first 3 is 3.00 |
| Target stacks of the infra pipeline (pattern 01 network layer) | dev ≈ 33 (1 NAT) | prod ≈ 100 (3 NATs) | Change `TargetTemplateFile` or set `DeployToProd=false` to avoid |
| KMS, SNS | ≈ 1 | ≈ 1 | |
| **Total** | **≈ USD 75** (≈ 100 with the dev target stack) | **≈ USD 160** (≈ 260 with both target stacks) | |

Cost levers: delete the target stacks between exercises (`DeployToProd=false`, destroy the dev
target stack), scale the ECS service to 0 tasks outside demos, use Fargate Spot for the dev
service, and share the foundation layer across many pipelines (one artifact bucket, one
connection, one set of roles).

## Observability

**Delivery signals (layer 40)**

| Signal | Source | Where | Alarm |
|---|---|---|---|
| Pipeline executions by pipeline and state | EventBridge to log group to metric filter `PipelineExecutions` | Dashboard row 1 | `PipelineExecutionsFailed > 0` (5 min) |
| CodeDeploy deployments by application and state | Same path, `Deployments` | Dashboard row 1 | `DeploymentsFailed > 0` |
| Builds, failed builds, duration per project | `AWS/CodeBuild` | Dashboard rows 1-2 | `FailedBuilds > 0` on the release job |
| Lead-time proxy | Logs Insights over the events log group (first to last event per execution) | Dashboard row 2 | - |
| Rollback signals | `AWS/ApplicationELB` 5xx, p99, unhealthy hosts; `AWS/Lambda` Errors on the alias | Dashboard rows 3-4, CodeDeploy alarm configuration | Also notify the topic |
| Canary in action | `AWS/Lambda Invocations` by `ExecutedVersion`; `HealthyHostCount` per target group | Dashboard rows 3-4 | - |

**Logs.** `/<project>/<env>/ci-cd/infra-build`, `infra-smoke`, `image-build`, `lambda-release`
(build logs), `app` (ECS tasks), `lambda-app`, `lambda-hooks`, `ecs-test-traffic-hook`
(functions), `events` (delivery events as JSON). Useful queries:

```
# Which deployments rolled back, and when
fields @timestamp, application, deploymentGroup, deploymentId, state
| filter source = "deployment" and state in ["FAILURE", "STOP"]
| sort @timestamp desc

# Hook verdicts with the reason
fields @timestamp, hook, status, error, targetVersion
| filter ispresent(hook)
| sort @timestamp desc
```

**Notifications.** The topic receives pipeline state changes (with a console link), approval
requests, CodeDeploy deployment triggers (start, success, failure, rollback, stop) and every alarm.
Route it to the team channel; a failed deployment that rolled back automatically is a ticket, a
failed rollback is a page.

**DORA metrics.** Deployment frequency = `Deployments{State=SUCCESS}` per day; change failure rate
= `DeploymentsFailed / Deployments`; lead time for changes needs the commit timestamp (add
`#{SourceVariables.AuthorDate}` to a build environment variable and log it) minus the deployment
success time; time to restore = duration of the FAILURE-to-SUCCESS interval. The events log group
holds the raw data for all four.

## Deployment

Prerequisites:

* AWS CLI v2 with permissions to create the resources (admin in a sandbox account is simplest).
* A fork of this repository on GitHub (or GitLab / Bitbucket: set `SourceProviderType`), and its
  `owner/name` for the `RepositoryId` parameters.
* After layer 00: open Developer Tools > Settings > Connections in the console, select the pending
  connection and complete the authorisation with the git provider. Until then the pipelines
  cannot fetch source.
* For the ECS layer, the build host pulls `public.ecr.aws/nginx/nginx-unprivileged`; no Docker
  Hub credentials are needed.

Stack order and what each layer creates:

| Layer | Stack suffix | Creates | Typical time |
|---|---|---|---|
| `00-pipeline-foundation.yaml` | `-00-pipeline-foundation` | KMS key, artifact bucket, CodeConnections connection (pending), ECR repository, notification topic, pipeline/build/deployment roles, permissions boundary, optional GitHub OIDC provider and role | 2 min |
| `10-infra-pipeline.yaml` | `-10-infra-pipeline` | 2 log groups, 2 CodeBuild projects, the V2 pipeline (6 stages), EventBridge rule to SNS | 2 min |
| `20-app-blue-green-ecs.yaml` | `-20-app-blue-green-ecs` | VPC (2 AZs, NAT, S3 endpoint), ALB + 2 target groups + 2 listeners, ECS cluster/roles/task definition/service, hook function, CodeDeploy application + deployment group, 4 alarms, image build project, application pipeline | 6-8 min |
| `30-app-canary-lambda.yaml` | `-30-app-canary-lambda` | Function + version + alias, errors alarm, 2 hook functions, CodeDeploy application + deployment group, release CodeBuild project | 2 min |
| `40-observability.yaml` | `-40-observability` | Events log group + resource policy, 2 EventBridge rules, 4 metric filters, 3 alarms, dashboard | 1 min |

Deploy dev with defaults (the infra pipeline skips prod by default in dev through
`parameters/dev/10-infra-pipeline.json`):

```bash
export AWS_REGION=us-east-1
scripts/deploy-pattern.sh patterns/23-ci-cd-pipeline dev \
  RepositoryId=your-org/app-patterns-on-aws
# or: make deploy PATTERN=patterns/23-ci-cd-pipeline ENV=dev
```

Then complete the connection in the console and start the pipelines once:

```bash
aws codepipeline start-pipeline-execution --name app-patterns-dev-infra
aws codepipeline start-pipeline-execution --name app-patterns-dev-ecs-app
aws codebuild start-build --project-name app-patterns-dev-lambda-release
```

Deploy prod (edit `parameters/prod/*.json` first: repository, e-mail, certificate):

```bash
scripts/deploy-pattern.sh patterns/23-ci-cd-pipeline prod
```

Useful overrides:

```bash
# Point the infra pipeline at another pattern / template
ONLY=10-infra-pipeline scripts/deploy-pattern.sh patterns/23-ci-cd-pipeline dev \
  TargetPatternPath=patterns/21-observability-stack TargetTemplateFile=cloudformation/00-logging.yaml TargetProjectName=obs-demo

# GitHub Actions instead of (or next to) CodePipeline
ONLY=00-pipeline-foundation scripts/deploy-pattern.sh patterns/23-ci-cd-pipeline dev \
  GitHubRepository=your-org/app-patterns-on-aws
```

A GitHub Actions workflow then assumes the role without any stored AWS credentials:

```yaml
permissions: { id-token: write, contents: read }
steps:
  - uses: aws-actions/configure-aws-credentials@v4
    with:
      role-to-assume: arn:aws:iam::123456789012:role/app-patterns-dev-github-actions
      aws-region: us-east-1
  - run: |
      aws cloudformation deploy --stack-name app-patterns-pipeline-demo-dev \
        --template-file patterns/01-three-tier-web-app/cloudformation/00-network.yaml \
        --parameter-overrides ProjectName=pipeline-demo Environment=dev \
        --capabilities CAPABILITY_IAM CAPABILITY_NAMED_IAM CAPABILITY_AUTO_EXPAND \
        --role-arn arn:aws:iam::123456789012:role/app-patterns-dev-cfn-deploy
```

Notes:

* Two patterns deployed with the same `PROJECT_NAME` in one account and Region collide on export
  names (`-KmsKeyArn`, `-AlarmTopicArn`, `-VpcId`, `-AlbDnsName`...). Use a different
  `PROJECT_NAME` per pattern.
* The infra pipeline's target stacks are named `<project>-<TargetProjectName>-dev|prod` and are
  *not* part of this pattern's stacks: destroy them separately (see Cleanup).
* After the first CodeDeploy deployment, the ECS service's task definition and the listener default
  actions (layer 20) and the alias version (layer 30) are owned by CodeDeploy. CloudFormation drift
  on those properties is expected; do not "fix" it with a stack update.
* The OIDC provider for GitHub is one per account; pass `GitHubOidcProviderArn` if it exists.

## Validation

Infrastructure pipeline:

```bash
PIPE=app-patterns-dev-infra
aws codepipeline get-pipeline-state --name $PIPE \
  --query 'stageStates[].[stageName,latestExecution.status]' --output table

# 1. Break a rule on purpose: add an S3 bucket without PublicAccessBlockConfiguration to a template
#    under the target pattern in your fork, push, and watch the Build stage fail on cfn-guard.
#    The test report in the CodeBuild console names the rule (s3_public_access_blocked).

# 2. Skip prod for one execution, or force it
aws codepipeline start-pipeline-execution --name $PIPE --variables name=DeployToProd,value=false
aws codepipeline start-pipeline-execution --name $PIPE --variables name=DeployToProd,value=true

# 3. Review the prod change set before approving (what the reviewer does)
aws cloudformation describe-change-set --stack-name app-patterns-pipeline-demo-prod \
  --change-set-name pipeline-changes --query 'Changes[].ResourceChange.[Action,LogicalResourceId,Replacement]' --output table
# Approve or reject from the CLI (token from get-pipeline-state)
aws codepipeline put-approval-result --pipeline-name $PIPE --stage-name DeployProd --action-name ReviewChangeSet \
  --result summary="Reviewed, no replacements",status=Approved --token <token>
```

ECS blue/green:

```bash
URL=$(aws cloudformation describe-stacks --stack-name app-patterns-dev-ci-cd-pipeline-20-app-blue-green-ecs \
  --query "Stacks[0].Outputs[?OutputKey=='ApplicationUrl'].OutputValue" --output text)
watch -n 1 "curl -s $URL"     # {"version":"initial","color":"blue","task":"..."}

# 4. Deploy a new colour: during the 5-minute canary about 1 in 10 responses says "green"
aws codepipeline start-pipeline-execution --name app-patterns-dev-ecs-app \
  --variables name=ImageTag,value=1.28-alpine name=AppColor,value=green
aws deploy list-deployments --application-name app-patterns-dev-ecs --deployment-group-name app-patterns-dev-ecs-bluegreen \
  --query 'deployments[0]' --output text | xargs -I{} aws deploy get-deployment --deployment-id {} \
  --query 'deploymentInfo.[status,deploymentOverview]'

# 5. Failure injection - alarm rollback: use an image tag that does not exist so the green tasks
#    cannot start (deployment fails at Install, blue keeps serving), then a healthy tag again.
aws codepipeline start-pipeline-execution --name app-patterns-dev-ecs-app --variables name=ImageTag,value=does-not-exist
# 6. Manual stop with rollback while a deployment is in progress
aws deploy stop-deployment --deployment-id <id> --auto-rollback-enabled
```

Lambda canary:

```bash
FN=app-patterns-dev-canary-app
# Baseline: the alias serves version 1
aws lambda invoke --function-name $FN:live --payload '{}' --cli-binary-format raw-in-base64-out /dev/stdout

# 7. Happy path: new version, 10% for 5 minutes, then 100%. Invoke in a loop and watch functionVersion change.
aws codebuild start-build --project-name app-patterns-dev-lambda-release \
  --environment-variables-override name=RELEASE_LABEL,value=v2,type=PLAINTEXT
for i in $(seq 1 60); do aws lambda invoke --function-name $FN:live --payload '{}' --cli-binary-format raw-in-base64-out /dev/stdout | grep -o '"functionVersion": "[0-9]*"'; sleep 5; done

# 8. Failure injection - hook rollback: the health probe of the new version throws, the
#    BeforeAllowTraffic hook reports Failed, no traffic ever reaches it, the build fails.
aws codebuild start-build --project-name app-patterns-dev-lambda-release \
  --environment-variables-override name=BREAK_HEALTH,value=1,type=PLAINTEXT name=RELEASE_LABEL,value=broken-health,type=PLAINTEXT

# 9. Failure injection - alarm rollback: half of the business calls fail; generate traffic during the
#    canary so the errors alarm (>2 errors/min on the alias) trips and CodeDeploy rolls back.
aws codebuild start-build --project-name app-patterns-dev-lambda-release \
  --environment-variables-override name=FAIL_RATE,value=0.5,type=PLAINTEXT name=RELEASE_LABEL,value=flaky,type=PLAINTEXT
for i in $(seq 1 120); do aws lambda invoke --function-name $FN:live --payload '{"path":"/hello"}' --cli-binary-format raw-in-base64-out /dev/null 2>&1 | grep -c FunctionError; sleep 2; done
aws lambda get-alias --function-name $FN --name live --query '[FunctionVersion,RoutingConfig]'   # back on the previous version
```

Expected observations: test 1 stops in Build with a red test report; test 5 and 8 fail without any
production impact (blue keeps serving, the alias never moved); test 9 shows `FunctionError` for a
few invocations, then the `canary-app-errors` alarm goes to ALARM, the deployment shows
`Stopped`/`Failed` with rollback and the alias routing returns to the old version; the layer 40
dashboard records each failure and the topic receives the deployment triggers and alarms.

## Cleanup

```bash
# Target stacks created by the infra pipeline (not managed by this pattern)
aws cloudformation delete-stack --stack-name app-patterns-pipeline-demo-dev
aws cloudformation delete-stack --stack-name app-patterns-pipeline-demo-prod   # if DeployToProd ran
# Artifacts and images, then the pattern's stacks
aws s3 rm s3://app-patterns-dev-artifacts-<account>-<region> --recursive
scripts/destroy-pattern.sh patterns/23-ci-cd-pipeline dev
aws s3 rb s3://app-patterns-dev-artifacts-<account>-<region>
```

Retained by design: the KMS key (pending deletion), the artifact bucket and the ECR repository
(`Retain`; in dev the repository is emptied on delete, in prod delete images first), and the
GitHub OIDC provider if it was created here and other roles use it. Deleting layer 20 while a
deployment is in progress fails: stop the deployment first.

## Variations and related patterns

* **Cross-account pipelines.** Keep layer 00 in a tooling account; create a deployment role in
  each target account trusting the pipeline role, add `RoleArn` on the CloudFormation actions and a
  cross-account KMS key policy and bucket policy for the artifact bucket. The same shape with
  Organizations is what CDK Pipelines generates.
* **CDK Pipelines.** If the repository is CDK, `pipelines.CodePipeline` replaces layers 00 and 10
  with a self-mutating pipeline; keep layers 20/30/40 as the deployment and observability model.
* **GitHub Actions / GitLab CI as the orchestrator.** Use the OIDC role from layer 00 (GitLab has
  the same OIDC flow with `gitlab.com` as the provider URL) and drive CodeDeploy with
  `aws deploy create-deployment` and CloudFormation with `deploy --role-arn`; you keep
  least-privilege deployment roles and traffic-shifting rollbacks without CodePipeline.
* **Rolling updates instead of blue/green.** [Microservices on ECS Fargate](../03-microservices-ecs-fargate/)
  uses the ECS deployment controller with a circuit breaker (no second target group, no test
  listener, rollback by redeploying the previous task definition). Simpler, cheaper, no traffic
  control.
* **Serverless with SAM.** [Serverless web app](../02-serverless-web-app/) shows aliases and
  provisioned concurrency; SAM's `DeploymentPreference` generates the CodeDeploy application,
  deployment group and hooks of layer 30 from three lines of YAML.
* **Feature flags.** Decouple deploy from release: ship dark, enable per segment with AWS
  AppConfig, roll back by flipping the flag. See [strangler fig migration](../26-strangler-fig-migration/)
  for AppConfig-driven routing between old and new implementations.
* **Zero-downtime code changes** need more than traffic shifting: connection draining (target
  group deregistration delay 30 s here, `stopTimeout` 30 s on the container), health checks that
  test readiness not just liveness, DNS TTLs short enough if endpoints change, and **expand /
  contract** database migrations: add the new column or table first (compatible with old and new
  code), deploy the code, backfill, then remove the old structure in a later release. Never ship a
  migration and the code that requires it in the same deployment.
* **Deployment strategies compared:** in-place (stop, update, start; downtime; simplest),
  rolling (replace instances or tasks in batches; no downtime; mixed versions for a while; rollback
  = another rolling deploy), blue/green (full second copy; instant switch; instant rollback; double
  capacity for a while), canary (blue/green plus a small percentage first; catches problems with
  1-10% exposure), linear (canary in equal steps; smoother for stateful clients), feature flags
  (code is deployed but inactive; release is a configuration change). CodeDeploy provides
  rolling for EC2/on-premises (Server platform), and blue/green with all-at-once, canary and
  linear for ECS and Lambda.

## Real-world examples

* **Retail:** the storefront API on ECS deploys 20 times a day with `ECSCanary10Percent5Minutes`
  and rollback alarms on checkout 5xx; a Friday freeze is replaced by a smaller canary window.
* **Banking:** infrastructure changes require a reviewed change set with a four-eyes approval
  recorded in CodePipeline; the permissions boundary is the control auditors look at; deployments
  happen in business hours because rollback is automatic.
* **SaaS:** one foundation, forty application pipelines (one per service) sharing the artifact
  bucket, connection and roles; Lambda canaries for the API layer, blue/green ECS for the workers;
  DORA metrics from the events log group feed the engineering review.
* **Public sector:** GitHub Actions is mandated as the CI system; the OIDC role from layer 00 lets
  workflows deploy without stored keys, and CodeDeploy still provides traffic shifting and rollback.
* **Media:** feature flags in AppConfig gate new player features per country while the pipeline
  ships daily; the canary stage protects against regressions in the player service.
* **Startup:** one pipeline, `DeployToProd=true`, continuous deployment to a single environment,
  with the canary and the alarms as the only gate.

## References

* [AWS Well-Architected: Operational Excellence pillar - deployment risk (OPS 6)](https://docs.aws.amazon.com/wellarchitected/latest/operational-excellence-pillar/mitigate-deployment-risks.html)
* [AWS Well-Architected DevOps Guidance](https://docs.aws.amazon.com/wellarchitected/latest/devops-guidance/devops-guidance.html)
* [CodePipeline pipeline types (V2), triggers with filters, variables, conditions and rollback](https://docs.aws.amazon.com/codepipeline/latest/userguide/pipeline-types.html)
* [CodePipeline CloudFormation deploy action: change sets](https://docs.aws.amazon.com/codepipeline/latest/userguide/action-reference-CloudFormation.html)
* [CodePipeline ECS blue/green deploy action (CodeDeployToECS)](https://docs.aws.amazon.com/codepipeline/latest/userguide/action-reference-ECSbluegreen.html)
* [AWS CodeConnections](https://docs.aws.amazon.com/dtconsole/latest/userguide/welcome-connections.html)
* [CodeBuild buildspec reference, test reports and arm64 images](https://docs.aws.amazon.com/codebuild/latest/userguide/build-spec-ref.html)
* [CodeDeploy deployment configurations for ECS and Lambda (canary, linear, all-at-once)](https://docs.aws.amazon.com/codedeploy/latest/userguide/deployment-configurations.html)
* [CodeDeploy AppSpec file for ECS and Lambda, lifecycle hooks](https://docs.aws.amazon.com/codedeploy/latest/userguide/reference-appspec-file.html)
* [CodeDeploy: monitoring deployments with alarms and automatic rollback](https://docs.aws.amazon.com/codedeploy/latest/userguide/deployments-rollback-and-redeploy.html)
* [ECS blue/green deployments with CodeDeploy](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/deployment-type-bluegreen.html)
* [Lambda aliases and traffic shifting](https://docs.aws.amazon.com/lambda/latest/dg/configuration-aliases.html)
* [cfn-lint](https://github.com/aws-cloudformation/cfn-lint) and [cfn-guard](https://docs.aws.amazon.com/cfn-guard/latest/ug/what-is-guard.html)
* [Amazon ECR image tag mutability and image scanning](https://docs.aws.amazon.com/AmazonECR/latest/userguide/image-tag-mutability.html)
* [IAM permissions boundaries](https://docs.aws.amazon.com/IAM/latest/UserGuide/access_policies_boundaries.html)
* [Configuring OpenID Connect in AWS for GitHub Actions](https://docs.github.com/en/actions/security-for-github-actions/security-hardening-your-deployments/configuring-openid-connect-in-amazon-web-services)
* [CDK Pipelines](https://docs.aws.amazon.com/cdk/v2/guide/cdk_pipeline.html)
* [AWS AppConfig feature flags](https://docs.aws.amazon.com/appconfig/latest/userguide/what-is-appconfig.html)
* [EventBridge events from CodePipeline and CodeDeploy](https://docs.aws.amazon.com/codepipeline/latest/userguide/detect-state-changes-cloudwatch-events.html)
* [DORA metrics: Accelerate State of DevOps](https://dora.dev/)
