# Operational Excellence pillar

`Question ids: OPS 1 - OPS 11` · `Patterns that teach this pillar: 03, 05, 11, 16, 17, 20, 21, 22, 23, 26`

Back to the [pillar index](README.md).

## What the pillar means

Operational Excellence is the ability to run a workload day after day, see what it is doing, and
keep improving the way it is built and operated. It is the pillar that turns an architecture diagram
into a service that people can support at 3 a.m. without heroics. Where Reliability asks "does the
system survive failure?", Operational Excellence asks "do the people running it know it failed, know
what to do, and get better at it every time?".

For an engineer new to AWS the pillar can feel abstract because it talks about teams and culture as
much as about services. In this repository it is made concrete: every pattern is deployed by the same
script, carries the same tags, ships alarms and a dashboard in its last layer, and has a Validation
section that doubles as a game-day script. The pillar is present in the *shape* of the repository,
not only in the text of each README.

The framework groups the pillar into four best-practice areas: Organization (priorities, team
structure, culture), Prepare (observability, deployment flow, deployment risk, operational readiness),
Operate (using observability, understanding operational health, managing events) and Evolve (learning
from every event). The question ids below follow that order.

## Design principles

The official principles, paraphrased, each with one AWS mechanism that makes it real:

| Principle | What it means in practice | One concrete AWS mechanism |
|---|---|---|
| Organize teams around business outcomes | Teams own a capability end to end (build, deploy, run) rather than a technology layer. | Separate AWS accounts per team and environment through AWS Organizations, so ownership and billing boundaries match team boundaries. |
| Implement observability for actionable insights | Collect metrics, logs and traces that map to business and customer outcomes, not just host health. | CloudWatch composite alarms that page on customer impact (5xx, latency, canary) while underlying alarms explain the cause. |
| Safely automate where possible | Codify operations so they run the same way every time and can be reviewed. | CloudFormation for every resource; Systems Manager Automation runbooks for repetitive operational tasks. |
| Make frequent, small, reversible changes | Small changes are easier to test, deploy and roll back. | CodeDeploy blue/green and canary deployment configurations with automatic rollback on alarm. |
| Refine operations procedures frequently | Runbooks and playbooks are living documents exercised on a schedule. | Systems Manager Documents stored in version control; game days run with AWS Fault Injection Service. |
| Anticipate failure | Test failure modes before they happen in production. | AWS Fault Injection Service experiments (stop instances, add latency, throttle APIs) against a staging stack. |
| Learn from all operational events and metrics | Every incident and near miss produces a lesson that changes code, config or process. | CloudWatch Logs Insights and CloudTrail Lake to reconstruct timelines; a post-incident review template (see [playbooks](../playbooks/README.md)). |
| Use managed services | Let AWS run the undifferentiated parts (patching databases, rotating certificates, scaling queues). | RDS, ElastiCache, SQS, Lambda, ECS Fargate instead of self-managed equivalents on EC2. |

## Best-practice areas and questions

### Organization

**OPS 1 - How do you determine what your priorities are?**
The patterns state priorities explicitly in their badge line (`Pillars: Reliability · Security ·
Performance`) and in the "When to use it / when not to use it" section, so a reader knows which
trade-off a pattern optimises. The [cost optimization](../../patterns/22-cost-optimization/) pattern
shows how to make cost a first-class priority with budgets and anomaly detection; the
[security baseline](../../patterns/20-security-baseline/) does the same for compliance requirements.

**OPS 2 - How do you structure your organization to support your business outcomes?**
Patterns are self-contained and deploy with a `ProjectName`, which maps naturally to one team owning
one stack. [Microservices on ECS Fargate](../../patterns/03-microservices-ecs-fargate/) shows one
service per team with independent deployments; [multi-tenant SaaS](../../patterns/25-multi-tenant-saas/)
shows how a platform team provides shared services (identity, metering) to product teams.

**OPS 3 - How does your organizational culture support your business outcomes?**
This repository cannot change your culture, but it encodes habits: every README has a failure
injection test, every asynchronous consumer has a dead-letter queue and an alarm, and the
[resilience testing](../../patterns/17-resilience-testing/) pattern makes game days routine rather
than exceptional.

### Prepare

**OPS 4 - How do you implement observability in your workload?**
Every pattern ends with an observability layer (`50-observability.yaml` or similar) that creates log
groups with retention, alarms, a composite alarm and a dashboard. The
[observability stack](../../patterns/21-observability-stack/) is the full version: CloudWatch agent,
Embedded Metric Format, X-Ray or OpenTelemetry traces, Synthetics canaries and RUM. The
[three-tier web app](../../patterns/01-three-tier-web-app/) is the compact version with fourteen
alarms and one composite.

**OPS 5 - How do you reduce defects, ease remediation, and improve flow into production?**
Everything is a template, linted in CI (`make lint`), so a defect is caught before it is deployed. The
[CI/CD pipeline](../../patterns/23-ci-cd-pipeline/) pattern adds source control, build, test and
deploy stages with manual approval before production; the
[strangler fig migration](../../patterns/26-strangler-fig-migration/) shows how to move a monolith
in small, reversible slices instead of one big cut-over.

**OPS 6 - How do you mitigate deployment risks?**
Rolling updates with `cfn-signal` and `MinInstancesInService` in the EC2 patterns; blue/green and
canary deployments through CodeDeploy in [CI/CD pipeline](../../patterns/23-ci-cd-pipeline/); weighted
routing and cell-by-cell rollout in [cell-based architecture](../../patterns/16-cell-based-architecture/).
The [zero-downtime deployments playbook](../playbooks/zero-downtime-deployments.md) explains the
trade-offs between these techniques.

**OPS 7 - How do you know that you are ready to support a workload?**
Each README's Validation section lists what to run to prove the pattern works, including one
deliberate failure. Treat it as the operational readiness review: if the team has not run it, the
workload is not ready. [Resilience testing](../../patterns/17-resilience-testing/) turns this into a
scheduled experiment; [containers on EKS](../../patterns/05-containers-eks/) shows readiness
concerns specific to Kubernetes (node upgrades, add-on versions, IRSA).

### Operate

**OPS 8 - How do you utilize workload observability in your organization?**
Dashboards in the patterns are ordered like a request (edge, load balancer, compute, database,
cache) so an engineer can attribute a regression to a tier in one look. The
[observability stack](../../patterns/21-observability-stack/) adds service-level indicators and
error budgets; [caching strategies](../../patterns/24-caching-strategies/) shows how a cache-hit-ratio
graph becomes an operational decision (TTL tuning, node size).

**OPS 9 - How do you understand the health of your operations?**
Operational health is more than workload health: deployment frequency, change failure rate, mean
time to recover and time spent on toil. The [CI/CD pipeline](../../patterns/23-ci-cd-pipeline/)
exposes pipeline metrics; the [cost optimization](../../patterns/22-cost-optimization/) pattern
adds cost per deployment and per environment so operations can see the money side of their work.

**OPS 10 - How do you manage workload and operations events?**
Alarms publish to one SNS topic per pattern (`AlarmTopicArn`), which fans out to e-mail, chat or an
incident tool. [Event-driven architecture](../../patterns/06-event-driven-architecture/) shows how
EventBridge rules route operational events (Health, CloudTrail, GuardDuty findings) to automated
responders. The [playbooks](../playbooks/README.md) are the human side: a universal troubleshooting
framework and fourteen scenario runbooks.

### Evolve

**OPS 11 - How do you evolve operations?**
Every playbook ends with "automation and monitoring to add so it is caught next time", and the
[playbooks README](../playbooks/README.md) includes a post-incident review template. The
[strangler fig migration](../../patterns/26-strangler-fig-migration/) and
[cell-based architecture](../../patterns/16-cell-based-architecture/) patterns are examples of
architectures that were changed because operations learned something (a monolith too risky to
deploy; a blast radius too large to tolerate).

## Key AWS services for the pillar

| Service | What it gives you |
|---|---|
| AWS CloudFormation | Infrastructure as code with change sets, drift detection, stack policies and rollback. The whole repository is built on it. |
| Amazon CloudWatch | Metrics, alarms, composite alarms, dashboards, Logs Insights, Synthetics canaries, RUM, Application Signals. |
| AWS X-Ray / AWS Distro for OpenTelemetry | Distributed traces that show which downstream call made a request slow. |
| AWS Systems Manager | Session Manager (no SSH), Run Command, Automation runbooks, Patch Manager, Parameter Store, OpsCenter, Incident Manager. |
| AWS CodePipeline / CodeBuild / CodeDeploy | Managed CI/CD with blue/green and canary deployment strategies and alarm-based rollback. |
| Amazon EventBridge | Route operational events (Health, CloudTrail, Config, GuardDuty) to Lambda, SNS, Step Functions or ticketing systems. |
| AWS Config | Records configuration history and evaluates resources against rules (encryption on, tags present). |
| AWS CloudTrail | Who called which API, when, from where. The first thing to read after "what changed?". |
| AWS Fault Injection Service | Controlled chaos experiments with stop conditions tied to CloudWatch alarms. |
| AWS Health | Notifications about AWS events that affect your resources; consumable through EventBridge. |
| AWS Well-Architected Tool | Record and track the review itself, with lenses and milestones. |

## Common anti-patterns

* Alarms on everything and a page for each: on-call learns to ignore pages. Page on customer impact
  (composite alarm), diagnose with the rest.
* Dashboards nobody opens because they show host metrics, not the request path.
* "We deploy by clicking in the console." Every console change is a change nobody can review, repeat
  or roll back. Drift detection will show the damage later.
* Log groups created implicitly with no retention: costs grow forever and audit questions cannot be
  answered because the interesting log expired or was never structured.
* Runbooks written once, never run. The first time the failover runbook is executed is during the
  outage, and step 4 references a role that was renamed.
* Treating the post-incident review as a search for the person who typed the command.
* One shared AWS account for dev, staging and prod: a dev experiment consumes the production quota.
* Secrets in user data, parameters or environment variables committed to source control.
* Skipping the game day because "the system is stable"; stability is what a game day is for.

## Review checklist

Run this against a workload before calling it production-ready.

- [ ] Every resource is created by CloudFormation (or another IaC tool); drift detection is clean.
- [ ] There is a composite alarm that represents "customers are affected" and only that alarm pages.
- [ ] Each underlying alarm has a description that says what to look at first.
- [ ] Log groups have explicit retention; application logs are structured (JSON) and queryable.
- [ ] Traces exist for the critical path, or the README says why not.
- [ ] A dashboard shows the request path tier by tier, with p50 and p99 latency.
- [ ] Deployments are automated, with a rollback that has been exercised at least once.
- [ ] Deployment strategy (rolling, blue/green, canary) matches the blast radius of a bad release.
- [ ] Runbooks exist for the top five alarms and have been run in the last quarter.
- [ ] The failure injection test in the Validation section has been run in staging.
- [ ] Post-incident reviews are written for every customer-visible incident and produce backlog items.
- [ ] Tags (`Project`, `Environment`, `Pattern`, `ManagedBy`) are present on every taggable resource.
- [ ] Service quotas for the scaled-out shape have been checked (see [reliability](reliability.md)).
- [ ] Human access uses SSM Session Manager or an equivalent audited channel; no SSH keys.
- [ ] On-call knows where the playbooks are and has read the one for "database connection errors".

## Metrics and KPIs

| KPI | Why it matters | How to get it |
|---|---|---|
| Deployment frequency | Small frequent changes are the goal of the pillar. | CodePipeline execution history; CloudFormation stack events. |
| Change failure rate | Share of deployments that cause an incident or a rollback. | Correlate CodeDeploy rollbacks with incident tickets. |
| Mean time to detect (MTTD) | How long customers suffer before anyone knows. | Time from first 5xx to composite alarm in ALARM. |
| Mean time to recover (MTTR) | Time from detection to customer impact ending. | Alarm ALARM to OK duration; incident tool timestamps. |
| Alarm-to-page ratio | Pages that were actionable versus noise. | Review paging alarms monthly; retire or tune the noisy ones. |
| Runbook coverage | Alarms with a linked runbook divided by paging alarms. | Alarm descriptions containing a runbook link. |
| Toil hours per week | Manual, repetitive operational work. | Team survey plus Systems Manager Run Command history. |
| Drift incidents | Resources changed outside IaC. | CloudFormation drift detection scheduled through EventBridge. |
| Game days per quarter | Whether failure is rehearsed. | Fault Injection Service experiment history. |

## References

* [Operational Excellence pillar whitepaper](https://docs.aws.amazon.com/wellarchitected/latest/operational-excellence-pillar/welcome.html)
* [AWS Well-Architected Framework](https://docs.aws.amazon.com/wellarchitected/latest/framework/welcome.html)
* [CloudWatch composite alarms](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/Create_Composite_Alarm.html)
* [CloudWatch Logs Insights query syntax](https://docs.aws.amazon.com/AmazonCloudWatch/latest/logs/CWL_QuerySyntax.html)
* [AWS Systems Manager Automation](https://docs.aws.amazon.com/systems-manager/latest/userguide/systems-manager-automation.html)
* [AWS Systems Manager Incident Manager](https://docs.aws.amazon.com/incident-manager/latest/userguide/what-is-incident-manager.html)
* [CodeDeploy deployment configurations](https://docs.aws.amazon.com/codedeploy/latest/userguide/deployment-configurations.html)
* [CloudFormation drift detection](https://docs.aws.amazon.com/AWSCloudFormation/latest/UserGuide/using-cfn-stack-drift.html)
* [AWS Fault Injection Service](https://docs.aws.amazon.com/fis/latest/userguide/what-is.html)
* [Amazon EventBridge and AWS Health events](https://docs.aws.amazon.com/health/latest/ug/cloudwatch-events-health.html)
* [AWS Well-Architected Tool](https://docs.aws.amazon.com/wellarchitected/latest/userguide/intro.html)
