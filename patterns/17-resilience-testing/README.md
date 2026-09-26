# 17. Resilience testing

`Pillars: Reliability · Operational Excellence` · `Complexity: medium` · `Cost tier: $$ (dev ≈ USD 150/month, prod ≈ USD 800/month, plus ≈ USD 0.10 per FIS action-minute)`

Every pattern in this repository claims to survive something: an instance loss, an AZ outage, a
database failover. This pattern is how you find out whether that is true. It deploys a compact
target application (a small copy of the three-tier web app), writes the steady-state hypothesis
down as CloudWatch alarms, and runs controlled experiments against the target with AWS Fault
Injection Service (FIS), stopping automatically the moment customers would notice.

## TL;DR

* `00-target-app.yaml`: something to break. VPC in two AZs, ALB, Auto Scaling group of Graviton
  instances with `/health`, RDS for MySQL (Multi-AZ in prod), everything an experiment may touch
  tagged `ChaosReady=true`.
* `10-guardrails.yaml`: the hypothesis as code. A Synthetics canary probing the site every minute,
  alarms on customer-visible symptoms (5xx rate, no healthy targets, p99 latency, canary failures)
  and one composite `STEADY-STATE-VIOLATED` alarm. Optional Route 53 ARC zonal autoshift on the ALB
  using the same alarm as practice-run outcome.
* `20-experiments.yaml`: five FIS experiment templates (stop the instances of one AZ, CPU stress,
  network latency, RDS reboot with failover, AZ power interruption) with a least-privilege role that
  can only act on `ChaosReady=true` resources, the composite alarm as stop condition, fixed
  durations, experiment logs, and an optional EventBridge Scheduler for a recurring non-prod run.
* `30-observability.yaml`: experiment state changes to SNS, a game-day dashboard with the steady
  state next to the experiment timeline and the live guardrail status.
* A game-day runbook template, a DR testing cadence and the mapping to REL 12 are in this README;
  `run-experiment.sh` starts an experiment only when the steady state is currently OK and follows
  it to the end.

## Problem and context

A team has built a resilient architecture on paper: Multi-AZ, auto scaling, health checks,
failover. The diagram says "survives an AZ failure". Nobody has seen it do so. The first real test
happens at 3 a.m. during an actual event, when it turns out that the health check passes while the
database is unreachable, that the connection pool never recovers after a failover, that the single
NAT gateway was in the AZ that went away, or that the alarm that should have paged fires on a metric
that stops being emitted when the instances are gone.

Chaos engineering is the discipline of finding these things on a Tuesday afternoon instead. The
idea is old (Netflix's Chaos Monkey, 2011) and simple: define what "normal" looks like in
measurable terms, inject a real failure in a controlled way, and observe whether normal holds. What
changed is the tooling: AWS FIS runs the injection as a managed service with guardrails (stop
conditions, safety lever, IAM scoping), so the experiment itself cannot become the incident. Game
days wrap the experiments in a team exercise: hypothesis, roles, abort criteria, retro. This pattern
provides both the mechanics and the ritual.

## When to use it / when not to use it

Use it when:

* You run anything from patterns [01](../01-three-tier-web-app/) to
  [16](../16-cell-based-architecture/) in production and have never deliberately broken it.
* Your availability targets are written down (an SLO) and you want evidence, not diagrams, that
  the architecture meets them.
* You have a DR plan ([backup and restore](../12-dr-backup-restore/),
  [pilot light](../13-dr-pilot-light/), [warm standby](../14-dr-warm-standby/)) and a compliance
  or audit requirement to test it on a cadence.
* You are about to change something structural (new database engine, new deployment method, new
  Region) and want a before/after comparison of behaviour under failure.

Do not use it when:

* The system has no steady-state metric you trust. Build the observability first
  ([observability stack](../21-observability-stack/)); an experiment without a hypothesis is just
  an outage you scheduled.
* You cannot get the target into a state where the guardrail alarms are OK before you start.
  Experimenting on a sick system proves nothing and hides the real incident (`run-experiment.sh`
  refuses to start in that state for this reason).
* You would run experiments in production before running them in a copy. The templates here work in
  any environment; the *order* is dev, then staging at production scale, then prod with a narrow
  blast radius and a person watching.

## Architecture

```mermaid
flowchart TB
    subgraph Guardrails["10 - guardrails: the hypothesis"]
        CAN[Synthetics canary<br/>every minute, from outside] --> CANA[canary alarm]
        A5[ALB 5xx rate alarm]
        AH[no healthy targets alarm]
        AL[p99 latency alarm]
        CANA --> SS[STEADY-STATE-VIOLATED<br/>composite alarm]
        A5 --> SS
        AH --> SS
        AL --> SS
    end

    subgraph FIS["20 - experiments: AWS Fault Injection Service"]
        ROLE[Experiment role<br/>only ChaosReady=true resources]
        EA[a. stop AZ a instances]
        EB[b. CPU stress via SSM]
        EC[c. network latency via SSM]
        ED[d. RDS reboot + failover]
        EE[e. AZ power interruption]
        SCHED[EventBridge Scheduler<br/>optional, non-prod]
    end
    SS -.->|stop condition| EA
    SS -.->|stop condition| EB
    SS -.->|stop condition| EC
    SS -.->|stop condition| ED
    SS -.->|stop condition| EE
    SCHED -.->|startExperiment| EB

    subgraph Target["00 - target application (ChaosReady=true)"]
        ALB[ALB<br/>cross-zone off, /health] --> I1[EC2 in AZ a]
        ALB --> I2[EC2 in AZ b]
        I1 --> RDS[(RDS MySQL<br/>Multi-AZ in prod)]
        I2 --> RDS
        SUBA[subnets of AZ a]
    end
    EA -->|stop / terminate| I1
    EB -->|AWSFIS-Run-CPU-Stress| I2
    EC -->|AWSFIS-Run-Network-Latency| I2
    ED -->|reboot, forceFailover| RDS
    EE -->|deny-all NACL + stop| SUBA
    CAN -.->|GET /health, GET /| ALB

    subgraph Obs["30 - observability"]
        EB2[EventBridge rule<br/>FIS state changes] --> SNS[SNS topic]
        DASH[Game-day dashboard<br/>steady state + timeline + guardrails]
        LOGS[FIS experiment log group]
    end
    EA -.-> LOGS
    EE -.-> LOGS
```

Read it as a loop: the guardrails watch the target; FIS breaks the target; the guardrails stop
FIS if users would feel it; the observability layer records what happened for the retro.

## Components

| Service | Role in this pattern | Why this service | Alternatives |
|---|---|---|---|
| AWS Fault Injection Service | Runs the experiments: resolves targets (by tag, filter or ARN), executes actions (EC2 stop/terminate, SSM documents, RDS reboot, network disruption) for a fixed duration, watches stop conditions, rolls back, logs every step. | Managed and reversible fault injection with IAM scoping, stop conditions and a service-wide safety lever; the experiment cannot outlive its duration or its guardrails. | Self-written scripts (no guardrails), Chaos Toolkit / Gremlin / LitmusChaos (third-party, more actions, more to operate). |
| AWS Systems Manager | SSM agent on the instances runs the `AWSFIS-Run-CPU-Stress` and `AWSFIS-Run-Network-Latency` documents; Session Manager for a shell without SSH. | The in-guest faults (CPU, memory, disk, latency, packet loss, process kill) all go through SSM documents that AWS maintains. | Cloud-init hooks or a chaos agent baked into the AMI. |
| Amazon CloudWatch (alarms) | The steady-state hypothesis: symptom alarms (5xx rate as metric math, no healthy targets, p99 latency, canary) and one composite alarm used as FIS stop condition. | FIS stop conditions are CloudWatch alarms; a composite alarm lets one stop condition express "any customer-visible symptom". | Third-party monitoring feeding a CloudWatch alarm through a custom metric. |
| CloudWatch Synthetics | The canary probes `/health` and `/` from outside the VPC every minute, before, during and after every experiment. | It is the "user" of the game day: component metrics can look fine while the site is down; the canary cannot be fooled. | Load generator in a Lambda, an external uptime service, real-user monitoring. |
| Amazon EventBridge + Scheduler | A rule turns FIS state changes into SNS messages (and a louder one for `stopped`/`failed`); Scheduler optionally starts the CPU-stress experiment on a cron in non-prod. | Experiments should be observable events in the same channel as alarms, and continuous verification needs a scheduler that can call any AWS API. | Step Functions for multi-step game days; CI pipeline jobs. |
| Route 53 Application Recovery Controller (zonal autoshift, optional) | AWS shifts ALB traffic away from an impaired AZ and rehearses it weekly, rolling back if the steady-state alarm fires. | The managed counterpart of experiment (e): you do not have to simulate an AZ loss to know the traffic shift works, AWS practises it for you. | Manual zonal shift (`aws arc-zonal-shift start-zonal-shift`), ARC readiness checks and routing controls for multi-Region. |
| Amazon EC2, Auto Scaling, ALB, RDS, VPC | The target: a compact three-tier application with fast health checks, cross-zone load balancing off (clean per-AZ picture), one NAT per AZ in prod and one in dev (on purpose, so experiment (e) finds it). | A target you understand is a target whose behaviour you can predict; predictions are the point. | Point the experiments at your real application: change the tag filters, keep the guardrails. |
| Amazon SNS, AWS KMS, CloudWatch Logs | Notifications (alarms and experiment events), encryption, the FIS experiment log group with the vended-logs resource policy. | Standard operational plumbing; the log group is where the experiment timeline comes from. | - |

## Request and data flow

An experiment, step by step (experiment (a) as the example):

1. An operator (or `run-experiment.sh`) checks that `STEADY-STATE-VIOLATED` is `OK`, then calls
   `aws fis start-experiment --experiment-template-id <id>`.
2. FIS assumes the experiment role (trust policy scoped to this account's experiments) and
   resolves the target: instances tagged `ChaosReady=true` + `Project` + `Environment`, in AZ "a",
   in state `running`, `PERCENT(100)` of them. If nothing matches, the experiment fails
   (`EmptyTargetResolutionMode: fail`): a misconfiguration is not a pass.
3. FIS calls `ec2:StopInstances`. IAM allows it only because the instances carry
   `ChaosReady=true` (`aws:ResourceTag` condition). Anything else in the account is out of reach.
4. The ALB health check (10 s interval, 3 failures) marks the stopped targets unhealthy in about
   30 s and routes to AZ "b" only. Auto Scaling's ELB health check terminates the stopped instances
   and launches replacements (in either AZ, as capacity allows).
5. Meanwhile FIS evaluates the stop condition every few seconds. If the 5xx rate, healthy-host,
   latency or canary alarm trips the composite alarm, FIS stops the experiment and starts the
   instances again (`startInstancesAfterDuration`); if Auto Scaling already terminated them,
   `completeIfInstancesTerminated` counts that as done.
6. After the duration (5 minutes by default) the action ends, FIS restarts what it stopped, and the
   experiment reaches `completed`. Every transition is written to the experiment log group and
   emitted as an EventBridge event, which the rule in layer 30 forwards to SNS.
7. The team reads the game-day dashboard: the left column (canary, 5xx rate, latency) should be
   flat while the middle column (healthy hosts per AZ, instances in service) shows the dip and the
   recovery. The retro records what moved, what was expected and what was not.

## Well-Architected review

### Operational Excellence

* **OPS 4/OPS 8 (observability):** the steady state is defined by four symptom alarms and a
  canary, and the dashboard shows symptoms, mechanics and the experiment timeline on one screen;
  after a game day you can point at the minute things changed.
* **OPS 6 (deployment risk):** experiments are the rehearsal for deployments too: experiment (a)
  is what a bad instance looks like, (e) is what a bad AZ looks like; a rolling update that cannot
  survive them cannot survive production.
* **OPS 7 (readiness):** the game-day runbook (Validation) makes readiness a scheduled event with
  roles and a retro, not an aspiration.
* **OPS 9/OPS 10 (health of operations, events):** every experiment state change is a notification
  in the same channel as alarms, and `stopped`/`failed` experiments raise their own alarm.
* **OPS 11 (evolve):** findings become backlog items with an owner (see the retro template);
  the next game day starts by re-running last time's failed hypothesis.

### Security

* **SEC 2/SEC 3 (identities and permissions):** the FIS role can stop, terminate, reboot or
  send SSM commands only to resources tagged `ChaosReady=true`, only with `AWSFIS-Run-*`
  documents, and can only create, populate and delete network ACLs tagged `managedByFIS=true`. The
  trust policy is bound to this account's experiments. The scheduler role can start exactly one
  template.
* **SEC 4 (detection):** every FIS API call is in CloudTrail; every action is in the experiment
  log group; experiments are tagged with their trigger.
* **SEC 5/SEC 6 (network and compute):** the target is the hardened shape from pattern 01
  (no SSH, IMDSv2, encrypted volumes, security groups per tier, isolated data subnets).
* **SEC 8/SEC 9 (data at rest and in transit):** RDS, EBS, logs and the topic use the pattern key;
  the ALB is HTTP-only in this lab target (add a certificate for HTTPS, as pattern 01 does).
* **SEC 10 (incident response):** the FIS safety lever stops every running experiment in the
  account with one call; game days start with confirming who may pull it.

### Reliability

* **REL 12 (test reliability):** this pattern *is* REL 12. It covers the best practices one by
  one: use playbooks to investigate failures (the runbook), perform post-incident analysis (the
  retro), test functional and scaling requirements (experiments (b) and (c) push latency and
  scaling), test resiliency using chaos engineering (all five experiments), conduct game days
  regularly (the cadence table).
* **REL 6 (monitoring):** the alarms are designed as symptoms (what users feel) rather than
  causes, so they double as stop conditions without stopping every experiment prematurely.
* **REL 8 (change):** experiments run in dev first, then staging at production scale, then prod
  with the smallest blast radius (one instance, `PERCENT(50)`, business hours, people watching).
* **REL 10/REL 11 (fault isolation, component failure):** each experiment maps to a claim in
  pattern 01's failure-modes table; see "what each experiment proves" in Validation.
* **REL 13 (DR):** the DR patterns each have a Validation section; the cadence table in this README
  says how often to run them and what "passed" means. See
  [reliability](../../docs/well-architected/reliability.md) for the pillar page.

### Performance Efficiency

* **PERF 2 (compute):** experiments (b) and (c) are also performance tests: they show how target
  tracking reacts to CPU pressure and how the ALB's least-outstanding-requests algorithm handles a
  slow node.
* **PERF 5 (process):** the dashboard puts p50 and p99 next to the fleet CPU and the experiment
  timeline, so "the latency alarm fired 90 s after the stress started" is a fact, not a memory.

### Cost Optimization

* **COST 5/COST 6:** FIS is billed per action-minute (about USD 0.10), so a five-minute,
  three-action experiment costs well under a dollar; the target application and the one-minute
  canary are the real cost, and both are a `destroy` away between game days.
* **COST 2 (govern usage):** the scheduler is disabled in prod by condition, and the role can
  only start one template, so nobody can accidentally schedule the AZ experiment.

### Sustainability

* **SUS 2 (align to demand):** destroy the target between game days; keep the templates.
* **SUS 5 (hardware):** Graviton instances and database class.

## Failure modes and resilience

This table is about the *testing system* itself. The failure modes of the target are pattern 01's.

| Failure | Blast radius | Detection | Mitigation (built in) |
|---|---|---|---|
| Experiment hurts real users | Users of the target, for the alarm evaluation time (2-3 min) | `STEADY-STATE-VIOLATED` | Stop condition halts and rolls back the experiment; `stopped` triggers the loud notification and the `fis-stopped-or-failed` alarm |
| Experiment targets the wrong resources | Whatever is tagged wrong | Target resolution in the FIS log; CloudTrail | IAM condition on `ChaosReady=true` on every action; `EmptyTargetResolutionMode: fail`; ARNs for subnets |
| Experiment never ends (bug, stuck SSM command) | Target degraded until noticed | Duration in every action; dashboard timeline | Fixed `duration`; `aws fis stop-experiment`; safety lever for everything at once |
| Guardrail alarm cannot evaluate (missing data) | Experiment runs without a working stop condition | Alarm in `INSUFFICIENT_DATA` | Canary alarm treats missing data as breaching; `run-experiment.sh` refuses to start unless the composite alarm is `OK` |
| Canary itself fails (runtime deprecated, bucket issue) | False positives, stopped experiments | `steady-state-canary` alarm with no other symptom | Runtime version is a parameter; canary logs in `/aws/lambda/cwsyn-*` |
| Recurring experiment fires during an incident | Makes a bad day worse | Scheduled run appears in the timeline | Disable the schedule (`State: DISABLED` or delete the parameter) during incidents; prod scheduling is off by condition |
| Experiment log delivery denied | Timeline empty | Empty log widget | The log group resource policy for `delivery.logs.amazonaws.com` is part of layer 20 |
| Zonal autoshift practice run coincides with a game day | Confusing signals | Practice run visible in ARC console and ALB per-AZ metrics | Blocked windows in prod; check `aws arc-zonal-shift list-zonal-shifts` before starting |
| Somebody points the templates at production without a canary | Unbounded | - | The stop condition is mandatory in every template; without layer 10 the templates do not deploy |

Recovery objectives are those of the target: pattern 01's **RTO ≈ 2 min** for instance or AZ
failure and **60-120 s** of write unavailability for an RDS failover are exactly the numbers the
experiments check.

## Scaling and performance

* **From one target to your application.** The experiment templates select targets by tag and
  filter, not by name. To point them at another stack, tag its instances, database and subnets
  `ChaosReady=true` (and `Project`/`Environment`), give the FIS role the same tag condition, and
  swap the imports for the ALB metrics in layer 10. Nothing else changes.
* **Blast radius dial.** `StopInstancesPercent` (100 in dev where each AZ has one instance, 50
  in the prod parameter file), `COUNT(1)` for the SSM experiments, `ExperimentDurationMinutes`
  (2-30) and `InstanceAction` (stop or terminate) are the knobs. Start small; widen when the
  hypothesis holds.
* **Alarm speed versus false stops.** 1-minute periods with 2 of 3 datapoints stop an experiment
  within about 2-3 minutes of impact. Faster (1 of 1) stops on noise; slower lets impact spread.
* **Canary rate.** One minute is the resolution of the whole exercise; experiments shorter than
  three minutes cannot be judged by a one-minute canary.
* **Running at production scale.** Deploy the target as `staging` with the prod parameter file:
  same shape, same experiments, no customers. That is the environment where you widen the blast
  radius before touching prod.
* **Load during experiments.** The target has no traffic generator; run `hey -z 10m -c 50
  http://<alb>/` from your laptop or a small instance during the game day so the 5xx rate and
  latency alarms have requests to measure. Without load, the canary is the only steady-state signal.

## Security controls

| Layer | Control |
|---|---|
| Experiment role | Trust policy limited to `fis.amazonaws.com` for this account's experiments; actions on EC2 and RDS only with `aws:ResourceTag/ChaosReady=true`; SSM only with `AWSFIS-Run-*` documents on tagged instances; network ACL creation only with `managedByFIS=true`, association swaps only on `ChaosReady=true` subnets |
| Scheduler role | `fis:StartExperiment` on one template (and the experiments it creates), nothing else; the schedule is only created outside prod |
| Targeting | Tag + filter on instances, tag on the database, explicit ARNs for subnets; empty target resolution fails the experiment |
| Guardrails | Mandatory stop condition on every template; canary alarm breaches on missing data; safety lever documented and rehearsed |
| Target | Pattern 01 controls: IMDSv2, no SSH (SSM Session Manager), encrypted EBS/RDS/logs, security groups per tier, isolated data subnets, Secrets Manager managed database password |
| Audit | CloudTrail (FIS, EC2, SSM, RDS calls by the role), experiment log group (per-action events), EventBridge → SNS trail of state changes |

Not included, deliberately: HTTPS on the target ALB (add a certificate as in pattern 01), WAF on
the target (experiments are not attacks; see [security baseline](../20-security-baseline/) for
the account controls), multi-account experiments (FIS supports them through
`AWS::FIS::TargetAccountConfiguration`; start single-account).

## Cost model

Indicative monthly cost in `us-east-1`, on-demand pricing, excluding data transfer out and free-tier
credits. Use the [AWS Pricing Calculator](https://calculator.aws/) for your numbers.

| Component | dev (as shipped) | prod (as shipped) | Notes |
|---|---|---|---|
| Target: EC2 | 2 x t4g.small ≈ 25 | 4 x m7g.large ≈ 240 | Even numbers so each AZ holds half |
| Target: NAT gateways | 1 x ≈ 33 | 2 x ≈ 66 | The dev single NAT is a deliberate finding for experiment (e) |
| Target: ALB | ≈ 20 | ≈ 25 | Plus LCUs during load tests |
| Target: RDS for MySQL | db.t4g.micro ≈ 13 + 20 GB ≈ 3 | db.r7g.large Multi-AZ ≈ 400 | Multi-AZ is what experiment (d) needs to prove anything |
| Canary at 1-minute rate | ≈ 52 (43,200 runs x 0.0012) | ≈ 52 | Largest avoidable cost; see levers |
| Alarms (7 + 1 composite), dashboard, logs | ≈ 5 | ≈ 8 | |
| KMS, SNS, Secrets Manager | ≈ 2 | ≈ 2 | |
| FIS experiments | ≈ 0.10 per action-minute: (a) 5 min x 1 action ≈ 0.50; (e) 5 min x 2-3 actions ≈ 1-1.50 | Same per run | A monthly game day with all five experiments ≈ USD 3-5 |
| Zonal autoshift | - | 0 | No charge for zonal shift or autoshift |
| **Total** | **≈ USD 150** | **≈ USD 800 + experiments** | The target dominates; the testing itself is nearly free |

Cost levers:

1. Destroy the target between game days (`scripts/destroy-pattern.sh`); keep layers 10-30 as code.
2. Stop the canary between game days (`aws synthetics stop-canary`) or run it at `rate(5 minutes)`
   outside exercise windows (edit `Schedule` in layer 10); USD 52 becomes USD 10.
3. Use `staging` with dev-sized instances for functional experiments and prod sizes only for the
   production-scale rehearsal.
4. Keep experiment durations at the minimum the alarms need (3-5 minutes).

## Observability

**Steady-state signals (the hypothesis)**

| Signal | Metric | Healthy looks like | Alarm (stop condition) |
|---|---|---|---|
| Users | `CloudWatchSynthetics SuccessPercent` (1-minute canary) | 100 | `steady-state-canary` < 90% for 2 of 3 min |
| Users | 5xx rate = (target 5xx + ELB 5xx) / requests x 100 (metric math) | < 1% | `steady-state-5xx-rate` > 5% (2% prod) for 2 of 3 min |
| Users | `TargetResponseTime` p99 | < 0.5 s | `steady-state-latency-p99` > 2 s (1 s prod) for 2 of 3 min |
| Users | `HealthyHostCount` (min) | ≥ 1 always | `steady-state-no-healthy-hosts` < 1 for 2 min |
| Mechanics (not a stop condition) | `UnHealthyHostCount` (max) | 0 outside experiments | `unhealthy-hosts` ≥ 1 for 3 min (expected during (a) and (e)) |

**Mechanics on the dashboard.** Healthy targets and requests per AZ (`AvailabilityZone` dimension
of the ALB metrics, which is why cross-zone load balancing is off), instances in service versus
desired and pending, fleet CPU average and maximum, RDS connections and CPU. Each experiment has a
"should move" list: (a) and (e) move healthy targets per AZ and instances in service; (b) moves fleet
CPU and should trigger scale-out; (c) moves p99; (d) moves RDS connections (drop to zero, then
recover).

**Experiment timeline.** A Logs Insights widget over the FIS log group (`log_type`,
`details.action_name`, `details.state.status`, `details.state.reason`) shows target resolution, each
action's start and end, and the reason for a stop. The same events arrive on the SNS topic as
`[FIS] ...` messages.

**Alarm widget.** The composite alarm and its four inputs plus the informational unhealthy-hosts
alarm, with live colour, so the room can see the guardrails without leaving the dashboard.

```
# Logs Insights, FIS log group: how long did each action run, and why did anything stop?
fields @timestamp, log_type, details.action_name, details.state.status, details.state.reason
| filter log_type like /action/
| sort @timestamp asc
```

**Traces.** Not applicable to the lab target (nginx). For a real application, X-Ray traces during
experiment (c) show exactly which downstream call absorbed the injected latency.

## Deployment

Prerequisites:

* AWS CLI v2 configured with permissions to create the resources (admin in a sandbox account is
  simplest). `run-experiment.sh` additionally needs `fis:StartExperiment`, `fis:GetExperiment` and
  `cloudwatch:DescribeAlarms`.
* A Region with FIS and CloudWatch Synthetics (all commercial Regions used in this repository).
* Optional, for zonal autoshift: nothing extra; ALBs are registered with ARC zonal shift
  automatically.

Stack order and what each layer creates (deployed by the generic script, single Region):

| Layer | Stack suffix | Creates | Typical time |
|---|---|---|---|
| `00-target-app.yaml` | `-00-target-app` | VPC (2 AZs, 6 subnets, NAT), KMS key, topic, security groups, RDS, launch template, ALB, target group, ASG | 12-18 min (RDS) |
| `10-guardrails.yaml` | `-10-guardrails` | 5 alarms + composite, canary (bucket, role), optional zonal autoshift | 3 min |
| `20-experiments.yaml` | `-20-experiments` | FIS role, experiment log group + delivery policy, 5 experiment templates, optional schedule | 1 min |
| `30-observability.yaml` | `-30-observability` | 2 EventBridge rules, game-day dashboard, failed-experiment alarm | 1 min |

```bash
export AWS_REGION=us-east-1
scripts/deploy-pattern.sh patterns/17-resilience-testing dev
# or: make deploy PATTERN=patterns/17-resilience-testing ENV=dev

# prod shape (Multi-AZ RDS, 4 instances, 2 NATs, zonal autoshift on, tighter thresholds); edit parameters/prod first
scripts/deploy-pattern.sh patterns/17-resilience-testing prod

# change an experiment knob without redeploying the target
ONLY=20-experiments scripts/deploy-pattern.sh patterns/17-resilience-testing dev InstanceAction=terminate ExperimentDurationMinutes=10
```

Notes:

* Use a `PROJECT_NAME` that no other pattern uses in the same account and Region (export names
  such as `<project>-<env>-VpcId` and `-AlarmTopicArn` would collide).
* `parameters/dev/20-experiments.json` enables the **recurring CPU-stress experiment** (Tuesdays
  10:00 UTC) and a 3-minute duration. Set `EnableRecurringExperiment=false` if a weekly experiment
  in your sandbox is not what you want. Prod ignores the flag by condition.
* The network-latency document needs the instances' interface name: `ens5` on Nitro instances
  with Amazon Linux 2023 (the default), `eth0` on older images (`NetworkInterface` parameter).
* `forceFailover` is rejected on a single-AZ instance, so experiment (d) is a plain reboot in
  dev. That is intentional: it shows what an unprotected database outage looks like before you pay
  for Multi-AZ.
* Zonal autoshift requires cross-zone load balancing to be off on the ALB (layer 00 does this) and
  is created only when `EnableZonalAutoshift=true` (the prod parameter file sets it).
* There is no CloudFormation resource for the FIS **safety lever**; it exists per account and is
  operated with the CLI: `aws fis update-safety-lever-state --id <lever-id> --state engaged
  --reason "incident in progress"` stops every running experiment and blocks new ones
  (`aws fis get-safety-lever --id ...` shows the id, `disengaged` re-enables).

## Validation

**What each experiment proves about pattern 01's claims**

| Experiment | Pattern 01 claim under test | Expected observation | A finding looks like |
|---|---|---|---|
| (a) stop AZ a instances | "Losing an AZ costs at most half the capacity; ALB routes around dead targets in ~45 s; Auto Scaling replaces them" | Healthy targets per AZ drops to 0 in AZ a, requests per AZ shift to b, canary and 5xx rate flat, instances in service recover in ~3 min | 5xx spike longer than the health-check window; replacements launched only in AZ a; canary failures |
| (b) CPU stress | "Target tracking on CPU at 60% adds instances; slow instances are not dead instances" | Fleet CPU max climbs, p99 rises modestly, desired capacity increases within ~5 min, health checks stay green | p99 alarm fires and stops the experiment (grey failure not absorbed); no scale-out (policy misconfigured) |
| (c) network latency | "Least-outstanding-requests avoids slow-instance pile-ups; client timeouts are sane" | p99 rises by less than the injected delay, the slow node receives fewer requests, no 5xx | 5xx from timeouts (client timeout shorter than injected latency); p99 rises by the full delay (round-robin behaviour) |
| (d) RDS reboot with failover | "Writes pause 60-120 s, the endpoint is unchanged, the app reconnects" (prod) | RDS connections drop to 0 and recover within 2 min; a handful of 5xx on database-backed requests; the health page stays up | Connections never recover (pool caches the old IP), 5xx for minutes, or the health check passes while the database is unreachable |
| (e) AZ power interruption | "Per-AZ NAT means egress survives; RDS promotes the standby; the ALB serves from the surviving AZ" | Same as (a) plus: in prod, RDS failover in parallel; in dev, the surviving instances lose SSM connectivity because the only NAT is in AZ a (the intended finding) | Anything in AZ b depending on AZ a: shared NAT, single-AZ database, a canary running inside the VPC |

**Game day runbook template**

```
Game day: <name>                              Date/time: <date, 60-90 min window>
Target: <stack / environment>                 Blast radius: <one instance / one AZ / dev only>

Roles
  Conductor    runs the experiments, owns the abort decision (has fis:StopExperiment and the safety lever)
  Observer     watches the game-day dashboard and the alarm topic, calls out every change aloud
  Scribe       timestamps every observation and decision in a shared doc
  Owner(s)     the people who own the target and will fix the findings

Hypothesis (one sentence, falsifiable)
  "When the instances of AZ a are stopped, the canary stays at 100% and the 5xx rate stays under 1%,
   and Auto Scaling restores the desired capacity within 5 minutes."

Steady state check (10 min before)
  [ ] STEADY-STATE-VIOLATED is OK and has been for 30 min      [ ] canary at 100%
  [ ] no deployment in progress on the target                   [ ] no incident open anywhere
  [ ] load generator running (hey -z 30m -c 50 http://<alb>/)   [ ] everyone in the call

Abort criteria (in addition to the automatic stop condition)
  Any customer report; any alarm outside the target; the conductor's gut feeling.
  Abort = aws fis stop-experiment --id <id>; if in doubt = engage the safety lever.

Comms
  Announce start and end in <channel>; status page unchanged (dev) / "maintenance" (prod first runs).

Run
  aws fis start-experiment --experiment-template-id <id>        (or run-experiment.sh <env> <letter>)
  Observer narrates; scribe records: t+0 start, t+? first symptom, t+? recovery, t+? completed/stopped.

Retro (within 48 h)
  Did the hypothesis hold?  What surprised us?  What did the dashboard fail to show?
  Findings -> backlog items with owner and date.  Next game day: re-run the failed hypothesis first.
```

**Run it**

```bash
# dev, one experiment at a time; the script refuses to start while the steady-state alarm is not OK
patterns/17-resilience-testing/run-experiment.sh dev a        # stop AZ a instances
patterns/17-resilience-testing/run-experiment.sh dev b        # CPU stress on one instance
patterns/17-resilience-testing/run-experiment.sh dev c        # network latency on one instance
patterns/17-resilience-testing/run-experiment.sh dev d        # RDS reboot (failover in prod)
patterns/17-resilience-testing/run-experiment.sh dev e        # AZ power interruption

# the same without the helper
ID=$(aws cloudformation describe-stacks --stack-name app-patterns-dev-resilience-testing-20-experiments \
  --query "Stacks[0].Outputs[?OutputKey=='StopAzInstancesExperimentId'].OutputValue" --output text)
EXP=$(aws fis start-experiment --experiment-template-id $ID --query experiment.id --output text)
watch -n 15 "aws fis get-experiment --id $EXP --query 'experiment.[state.status, state.reason]' --output text"

# generate load so the 5xx-rate and latency alarms have something to measure (hey: https://github.com/rakyll/hey)
ALB=$(aws cloudformation describe-stacks --stack-name app-patterns-dev-resilience-testing-00-target-app \
  --query "Stacks[0].Outputs[?OutputKey=='AlbDnsName'].OutputValue" --output text)
hey -z 15m -c 50 "http://$ALB/"

# prove the guardrail: break the steady state on purpose (stop nginx everywhere) and watch the
# composite alarm go to ALARM; then start experiment (a): FIS refuses / stops immediately.
ASG=app-patterns-dev-chaos-asg
for i in $(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names $ASG --query 'AutoScalingGroups[0].Instances[].InstanceId' --output text); do
  aws ssm send-command --instance-ids $i --document-name AWS-RunShellScript --parameters 'commands=["systemctl stop nginx"]'
done
# Auto Scaling replaces the instances (ELB health check) in ~5 min; the alarm returns to OK.

# prove the IAM scoping: an instance WITHOUT the ChaosReady tag is never touched. Launch one in the
# app subnet, run (a) with StopInstancesPercent=100 and check it is still running afterwards.
```

Expected observations, dev defaults: (a) and (e) complete with `unhealthy-hosts` in ALARM for a
few minutes and the composite alarm OK throughout (with load running); (b) completes and the ASG
adds an instance around minute 4-5; (c) completes with p99 up by roughly the injected delay on a
two-instance fleet (a finding worth discussing: with two targets, one slow node is half the fleet);
(d) in dev produces a ~1-minute period of database errors on `/` requests that touch the database
(the lab page does not, so the canary stays green: a finding about the health check itself); (e) in
dev additionally cuts SSM connectivity for the AZ b instance for the duration (single NAT).

## Cleanup

```bash
# stop any running experiment first
aws fis list-experiments --query "experiments[?state.status=='running'].id" --output text | xargs -r -n1 aws fis stop-experiment --id
# empty the canary bucket (dev bucket is deleted with the stack)
aws s3 rm s3://app-patterns-dev-chaos-canary-<account>-<region> --recursive
scripts/destroy-pattern.sh patterns/17-resilience-testing dev
```

In prod the KMS key (30-day pending deletion), the final RDS snapshot and the deletion-protected
ALB stay behind by design; disable deletion protection and delete them by hand when you are sure.
Deleting layer 20 deletes the experiment templates but not past experiments or their logs (log
group retention applies).

## Variations and related patterns

* **Point it at your real stack.** Keep layers 10-30, drop layer 00, tag your resources
  `ChaosReady=true` and swap the ALB/ASG/RDS imports in layer 10 and 30 for your export names.
  The experiment templates need no change beyond the tag values.
* **More faults.** FIS actions cover ECS tasks (`aws:ecs:stop-task`, task CPU/IO stress), EKS pods
  (`aws:eks:pod-*`), Lambda (`aws:lambda:invocation-*` faults), DynamoDB global table pause
  (`aws:dynamodb:global-table-pause-replication`), API throttling and internal errors
  (`aws:fis:inject-api-*`), and the managed scenarios (AZ Availability: Power Interruption,
  Cross-Region: Connectivity). Add a template per fault; keep the same stop condition.
* **Multi-Region game day.** Use `aws:network:disrupt-connectivity` with `scope: all` on every
  subnet of one Region's stack, or the Cross-Region Connectivity scenario, against
  [multi-Region active-active](../15-multi-region-active-active/) or
  [warm standby](../14-dr-warm-standby/), with the Route 53 health-check alarms as stop
  conditions.
* **Cell game day.** Run experiment (a)-style faults against one cell of the
  [cell-based architecture](../16-cell-based-architecture/) with the cell's composite alarm as
  stop condition; the fleet dashboard should show one red line.
* **Route 53 ARC readiness checks and routing controls.** For multi-Region applications, ARC
  readiness checks continuously compare the two Regions' configuration and quotas (so the DR Region
  is really ready), and routing controls give a highly available manual failover switch. Both are
  complementary to experiments: readiness says the standby *should* work, the experiment shows it
  *does*.
* **Zonal shift by hand.** Even without autoshift, `aws arc-zonal-shift start-zonal-shift
  --resource-identifier <alb-arn> --away-from <az> --expires-in 30m` moves traffic off an AZ
  during experiment (e) or a real event; rehearse it in the game day.
* **Continuous verification.** Move the scheduler to a pipeline stage: after every deployment to
  staging, run (a) and (d), fail the pipeline if the experiment is `stopped`; see
  [CI/CD pipeline](../23-ci-cd-pipeline/).

**DR testing cadence** (what "tested" means for each strategy):

| Strategy | Test | Cadence | Passed when |
|---|---|---|---|
| [Backup and restore](../12-dr-backup-restore/) | Restore the latest backup into the DR Region and run the smoke test | Quarterly | Restore finishes inside the RTO; data is at most RPO old; the smoke test passes |
| [Pilot light](../13-dr-pilot-light/) | Scale the DR Region up from the minimal core, fail DNS over | Quarterly + after every schema change | Traffic served from DR inside the RTO; replication lag was within RPO |
| [Warm standby](../14-dr-warm-standby/) | Fail over with production-like load, keep serving from DR for an hour, fail back | Twice a year | No customer-visible errors beyond the DNS TTL; failback clean |
| [Active-active](../15-multi-region-active-active/) | Drain one Region (mode switch) then break it (experiment) | Monthly (drain), quarterly (break) | The other Region carries 100% with no alarms |
| AZ resilience (this pattern) | Experiments (a) and (e), zonal autoshift practice runs | Monthly game day; autoshift weekly (managed) | Composite alarm stays OK; hypotheses hold |

## Real-world examples

* **Banking / financial services:** regulators increasingly ask for evidence of resilience testing
  (operational resilience regimes); a monthly game day with FIS logs and retro notes is that
  evidence. Experiment (d) is the one that matters most: database failover during business hours.
* **Retail / e-commerce:** pre-peak-season game days at production scale in a staging account, with
  the AZ experiment during a load test, so Black Friday capacity claims are tested claims.
* **Healthcare:** patient-portal teams use (b) and (c) to find grey failures (slow, not down) that
  their uptime checks never catch, and fix health checks to include a database round trip.
* **SaaS platforms:** cell owners run (a) against one cell per week on a schedule; a stopped
  experiment blocks the next deployment wave.
* **Media and streaming:** game days before a live event rehearse the AZ loss and the on-call
  comms as much as the architecture; the retro is where the runbook gets fixed.
* **Public sector:** DR tests are mandated on a cadence; the table above becomes the compliance
  calendar, and the FIS log group is the audit trail.

## References

* [AWS Fault Injection Service user guide](https://docs.aws.amazon.com/fis/latest/userguide/what-is.html)
* [FIS actions reference (EC2, SSM, RDS, network, and more)](https://docs.aws.amazon.com/fis/latest/userguide/fis-actions-reference.html)
* [FIS SSM documents: AWSFIS-Run-CPU-Stress, AWSFIS-Run-Network-Latency](https://docs.aws.amazon.com/fis/latest/userguide/actions-ssm-agent.html)
* [FIS stop conditions](https://docs.aws.amazon.com/fis/latest/userguide/stop-conditions.html)
* [FIS safety lever](https://docs.aws.amazon.com/fis/latest/userguide/safety-lever.html)
* [FIS experiment logging (CloudWatch Logs permissions)](https://docs.aws.amazon.com/fis/latest/userguide/monitoring-logging.html)
* [FIS scenario library: AZ Availability - Power Interruption](https://docs.aws.amazon.com/fis/latest/userguide/scenario-library.html)
* [AWS::FIS::ExperimentTemplate resource](https://docs.aws.amazon.com/AWSCloudFormation/latest/UserGuide/aws-resource-fis-experimenttemplate.html)
* [FIS pricing](https://aws.amazon.com/fis/pricing/)
* [Well-Architected Reliability pillar: REL 12 - How do you test reliability?](https://docs.aws.amazon.com/wellarchitected/latest/reliability-pillar/test-reliability.html)
* [Route 53 ARC zonal shift and zonal autoshift](https://docs.aws.amazon.com/r53recovery/latest/dg/arc-zonal-shift.html)
* [Route 53 ARC readiness checks and routing controls](https://docs.aws.amazon.com/r53recovery/latest/dg/what-is-route53-recovery.html)
* [CloudWatch Synthetics canaries](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/CloudWatch_Synthetics_Canaries.html)
* [CloudWatch composite alarms](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/Create_Composite_Alarm.html)
* [EventBridge Scheduler universal targets](https://docs.aws.amazon.com/scheduler/latest/UserGuide/managing-targets-universal.html)
* [Principles of Chaos Engineering](https://principlesofchaos.org/)
* [Amazon Builders' Library: Static stability using Availability Zones](https://aws.amazon.com/builders-library/static-stability-using-availability-zones/)
