# 20. Security baseline

`Pillars: Security · Operational Excellence` · `Complexity: medium` · `Cost tier: $$ (dev ≈ USD 60/month, prod ≈ USD 450/month; grows with API events and resource count, not with users)`

The controls every AWS account needs before the first workload lands: a tamper-evident audit trail
(CloudTrail), a configuration timeline with compliance rules and one automatic fix (AWS Config),
threat detection and posture management (GuardDuty, Security Hub, IAM Access Analyzer, optional
Macie), preventive guardrails (a strict KMS data key, a permissions boundary, break-glass and auditor
roles, SCPs) and the alarms, dashboard and topics a security on-call can act on at 3 a.m.

## TL;DR

* One multi-Region CloudTrail with log file validation writes to a KMS-encrypted, versioned S3
  bucket (Object Lock for a year in prod, seven-year lifecycle) and to CloudWatch Logs, where the
  fourteen CIS Benchmark metric filters (root use, no-MFA login, IAM / CloudTrail / Config / KMS /
  S3 / network changes) alarm within five minutes.
* AWS Config evaluates fifteen managed rules (public or unencrypted S3, EBS, RDS; SSH and database
  ports open to the world; IMDSv1; missing tags and flow logs; root keys and MFA; CloudTrail and
  GuardDuty enabled). A bucket that becomes publicly readable is fixed by an SSM Automation
  remediation, one click in dev and automatic in prod. `ConfigSetup=existing` skips the recorder
  in Control Tower accounts.
* GuardDuty with every protection plan, Security Hub (FSBP + CIS 3.0), Access Analyzer and optional
  Macie feed EventBridge: HIGH GuardDuty, CRITICAL Security Hub and active Access Analyzer findings
  go to a findings topic, every GuardDuty finding to a log group for metrics. An optional Lambda
  quarantines an EC2 instance named in a compromise finding by swapping its security groups
  (nothing is stopped or deleted, so forensics stay possible).
* Preventive layer: a data KMS key usable only through AWS services and deletable only by
  break-glass; a permissions boundary that pins developers to allowed Regions and forbids privilege
  escalation, IAM users and tampering with the tooling; developer, auditor, security-team and
  break-glass roles (MFA in the last hour, alarmed on every assumption); no public EBS snapshots.
  Six SCPs in `policies/` and `scripts/account-hardening.sh` cover what CloudFormation cannot.
* A scheduled Lambda publishes Config compliance and Security Hub finding counts as metrics, one
  composite `SECURITY-ATTENTION` alarm pages the security on-call, a dashboard shows why. Four
  layers, one command; `Environment=prod` switches on Object Lock, CloudTrail Insights, automatic
  remediation, unused-access analysis, GuardDuty agent management and 365-day retention.

## Problem and context

A new AWS account is empty in the wrong way. Nothing records who did what beyond the 90-day event
history, nothing tells you a bucket became public or an instance started mining cryptocurrency, the
root user has no MFA, and the first developer with `AdministratorAccess` can create an IAM user with
a long-lived key that turns up in a public repository a year later. Most AWS breaches in the news
were not exotic: leaked credentials, a public bucket or snapshot, an over-permissive role, no alarm.

The shared responsibility model draws the line: AWS secures the cloud (facilities, hardware, the
hypervisor, the managed services' control planes); the customer secures what is *in* the cloud
(identities and permissions, network rules, data classification and encryption, guest OS patching,
configuration, logging). This pattern is the customer half for the account itself. It says nothing
about a specific application; it makes sure whatever gets deployed is observed, constrained and
recoverable.

Three kinds of control appear in every layer. **Detective** controls notice (CloudTrail, Config
rules, GuardDuty, Security Hub, Access Analyzer, the CIS alarms). **Preventive** controls make the
bad thing impossible (SCPs, the boundary, KMS key policies, Block Public Access). **Responsive**
controls act on a detection (Config remediation, the isolation Lambda, the findings topic,
break-glass). A baseline needs all three: detection without response is a log nobody reads,
prevention without detection cannot tell you when the guardrail was bypassed.

## When to use it / when not to use it

Use it when:

* You are creating a new account or Organization, or inheriting one where everyone is an admin.
  Deploy this first, then [01 three-tier web app](../01-three-tier-web-app/) into an account that
  already watches itself.
* You need evidence for a compliance framework (CIS, SOC 2, PCI DSS, HIPAA, ISO 27001): Security
  Hub standards, Config rule history and a validated, immutable CloudTrail are the evidence.
* You are the one person responsible for security in a small organisation and need managed services
  to be your security operations centre.
* You run several accounts and want the same baseline everywhere: the templates take parameters for
  existing detectors and recorders, the trail can be an Organization trail, the SCPs attach to OUs.

Do not use it when:

* Control Tower or a landing zone already manages the account and there is no gap to fill: deploy
  only the layers that add something (`ConfigSetup=existing`, `CreateGuardDutyDetector=false`).
* You need network inspection, egress control or DNS filtering: that is
  [18 hub-and-spoke networking](../18-hub-and-spoke-networking/); this pattern only alarms on
  network *changes* and checks security groups.
* You want application telemetry (latency, errors, traces): see
  [21 observability stack](../21-observability-stack/); security alarms deliberately use another topic.
* The account is a short-lived sandbox where cost beats detection: GuardDuty, Config and Security
  Hub are the bulk of the bill, and a sandbox OU with SCPs alone may be the better trade.

## Architecture

```mermaid
flowchart TB
    subgraph L00["Layer 00 - logging (audit trail, compliance, alarm topic)"]
        CT[CloudTrail<br/>multi-Region, Organization optional<br/>log file validation, Insights in prod]
        S3T[(CloudTrail bucket<br/>SSE-KMS, versioned, TLS only<br/>Object Lock 1 year in prod)]
        CWL[CloudWatch Logs<br/>/project/env/cloudtrail]
        CIS[14 CIS metric filters and alarms]
        CFG[AWS Config recorder<br/>15 managed rules<br/>ConfigSetup=create or existing]
        REM[SSM Automation remediation<br/>AWS-ConfigureS3BucketPublicAccessBlock]
        KMS1[KMS security key]
        ALARM[SNS topic security-alarms]
    end
    subgraph L10["Layer 10 - detection"]
        GD[GuardDuty<br/>S3, EKS, EBS malware, RDS,<br/>Lambda, Runtime Monitoring]
        SH[Security Hub<br/>FSBP 1.0 + CIS 3.0, Macie optional]
        AA[IAM Access Analyzer<br/>external access, unused access in prod]
        EB[EventBridge rules]
        GDLOG[CloudWatch Logs<br/>guardduty-findings + severity metrics]
        FIND[SNS topic security-findings]
        ISO[Lambda isolate-instance, optional<br/>quarantine security group, DLQ + alarm]
    end
    subgraph L20["Layer 20 - guardrails (preventive)"]
        KMS2[KMS data key<br/>use via services only, deletion denied]
        PB[Developer permissions boundary] --> DEV[developer role]
        BG[break-glass role<br/>admin, MFA within the hour, alarmed]
        SEC[security-team and auditor roles<br/>operate detection, contain EC2]
    end
    subgraph L30["Layer 30 - observability"]
        MF[Lambda security-metrics<br/>Config compliance + Security Hub counts]
        COMP[Composite alarm SECURITY-ATTENTION<br/>+ dashboard]
    end
    subgraph ORG["Outside CloudFormation"]
        SCP[6 SCPs in policies/]
        HARD[scripts/account-hardening.sh]
    end
    ONCALL([Security on-call])

    CT --> S3T
    CT --> CWL --> CIS --> ALARM
    CFG -->|NON_COMPLIANT bucket| REM
    KMS1 -.-> S3T
    GD --> EB
    SH --> EB
    AA --> EB
    EB -->|every GuardDuty finding| GDLOG
    EB -->|severity 7 and above| FIND
    EB -->|EC2 compromise finding| ISO
    EB -->|CRITICAL, NEW, ACTIVE| FIND
    BG -.->|AssumeRole event| CWL
    SEC -.->|administers| KMS2
    CFG -.->|compliance counts| MF
    MF --> COMP
    CIS --> COMP
    GDLOG --> COMP
    COMP --> ALARM
    ALARM --> ONCALL
    FIND --> ONCALL
    SCP -.->|protects| CT
    HARD -.->|EBS default key| KMS2
```

Defence in depth, read top to bottom: the **edge** (no public buckets or snapshots, Access Analyzer
on what is shared outside), the **network** (Region restriction, security group and route alarms,
SSH/port rules, IMDSv2), **identity** (MFA everywhere, no IAM users, the boundary, alarmed
break-glass), **data** (two KMS keys, encryption rules and defaults, TLS-only policies) and the
**audit** layer that watches the other four and is itself protected (SCPs, Object Lock, digest files).

## Components

| Service | Role in this pattern | Why this service | Alternatives |
|---|---|---|---|
| AWS CloudTrail | Every management API call in every Region (plus global IAM/STS events) to S3 and CloudWatch Logs; log file validation; Insights in prod; Organization trail optional | The only source of "who called what, from where, with which credentials"; first copy of management events is free | CloudTrail Lake (SQL over events, paid ingestion); a SIEM reading the bucket |
| Amazon S3 + Object Lock | Immutable, encrypted, versioned home of trail and Config history; IA / Glacier IR tiering, 7-year expiry in prod | Cheapest durable storage; GOVERNANCE-mode Object Lock defeats an admin deleting evidence | Amazon Security Lake (OCSF, cross-account); Glacier Vault Lock |
| CloudWatch Logs + metric filters | Near-real-time copy of the trail; 14 CIS filters, break-glass filter and GuardDuty severity filters become metrics and alarms | Alarms within minutes without code; the same group serves the dashboard's Logs Insights queries | EventBridge rules on CloudTrail events (no thresholds); OpenSearch |
| AWS Config | Recorder, 24-hour snapshots, 15 managed rules, one SSM remediation | A timeline of every resource plus evaluation on change; remediation is built in | Conformance packs; CloudFormation Guard / Checkov before deploy |
| Amazon GuardDuty | Threat detection from CloudTrail, flow logs and DNS plus S3, EKS, EBS malware, RDS, Lambda and Runtime Monitoring plans | Managed threat intelligence and ML, findings in 15 minutes | Host IDS/EDR everywhere; Network Firewall alerts (pattern 18) cover another layer |
| AWS Security Hub | FSBP and CIS 3.0 standards; consolidates GuardDuty, Inspector, Macie, Access Analyzer and Config findings; security score | One place for posture and findings; the standards are the audit checklist | Prowler (open source, point in time); a commercial CSPM |
| IAM Access Analyzer | External-access analyzer (free); unused-access analyzer in prod (90 days) | Reasons about policies formally; catches public or cross-account resources the CIS alarms miss | Manual policy review; per-resource Config rules |
| Amazon EventBridge | Routes GuardDuty, Security Hub and Access Analyzer events to SNS, CloudWatch Logs and the isolation Lambda with readable input transformers | Native bus for every finding service; severity filtering before anything runs | Security Hub automation rules |
| Amazon SNS | `security-alarms` (CIS alarms, composite) and `security-findings` (threats), both KMS-encrypted, e-mail optional | Fan-out to e-mail, chat, ticketing and paging with no code | Systems Manager Incident Manager |
| AWS Lambda | `isolate-instance` (quarantine group per VPC, tag, DLQ) and `security-metrics` (hourly compliance and finding counts) | Small event-driven glue; the code is in the template so it can be read before it is enabled | SSM Automation runbooks; Step Functions |
| AWS KMS | Security key (trail, buckets, log groups, topics, queue) and data key (workloads, EBS default) with strict policies and rotation | The key policy is a control: who decrypts, through which service, who deletes | AWS-managed keys (no policy control); CloudHSM (see Security controls) |
| AWS IAM | Permissions boundary; developer / auditor / security-team / break-glass roles, all MFA-gated; service roles | Roles with short sessions replace users with keys; the boundary stops privilege escalation | IAM Identity Center permission sets for humans (recommended, see Security controls) |
| AWS Organizations (outside the stacks) | SCPs in `policies/`, Organization trail, delegated administrators, Config aggregator | Guardrails that bind account administrators and root | Control Tower controls (many are SCPs underneath) |
| CloudWatch alarms + dashboard | 19 alarms (20 with the isolation DLQ), one composite, one dashboard with alarm status, findings, compliance and Logs Insights widgets | Alarm state is the pager; the dashboard is what a responder opens first | Grafana on CloudWatch; Security Hub summary page |

## Request and data flow

There are no user requests here, only events. Three flows matter.

**A. Audit log flow (layer 00)**

1. A principal calls any AWS API in any Region. CloudTrail records identity, source IP, MFA state,
   parameters and error code; global service events mean IAM and STS calls are captured too.
2. Within about 5 minutes the event is in `/project/env/cloudtrail` (365 days in prod, 90 in dev);
   within 15 a gzipped file lands in the trail bucket under `AWSLogs/<account-id>/` (or
   `AWSLogs/<org-id>/...` for an Organization trail), encrypted with the security key, which
   CloudTrail may only use with this trail's encryption context.
3. Every hour CloudTrail writes a signed digest; `aws cloudtrail validate-logs` proves nothing was
   modified or deleted. In prod, Object Lock (GOVERNANCE, 365 days) means even an administrator
   cannot remove an object without `s3:BypassGovernanceRetention`, which the SCP denies.
4. Fourteen metric filters count matching events into the namespace `project/env/Security`. Each
   alarm fires on the first occurrence in a 5-minute window (10 in prod / 25 in dev for unauthorised
   calls, 5 for console authentication failures) and publishes to `security-alarms`.
5. In parallel, Config records a configuration item for every change and evaluates change-triggered
   rules immediately, periodic ones daily. A NON_COMPLIANT `s3-bucket-public-read-prohibited` triggers
   `AWS-ConfigureS3BucketPublicAccessBlock` via the remediation role: automatic in prod (3 attempts,
   60 seconds apart), on request in dev.

**B. Detection, notification, response (layers 10 and 30)**

1. GuardDuty analyses CloudTrail, flow logs, DNS logs and the enabled plans (S3 data events, EKS
   audit logs, EBS malware scans, RDS logins, Lambda network activity, runtime telemetry); findings
   publish every 15 minutes and mirror into Security Hub, which also runs the FSBP and CIS 3.0
   controls (consolidated findings, so a shared control appears once).
2. Four EventBridge rules route: every GuardDuty finding to `guardduty-findings` (three metric
   filters bucket severity: high >= 7, medium 4-7, low < 4); findings at or above
   `GuardDutySeverityThreshold` (7 = HIGH) to `security-findings` as a one-line message; new,
   active CRITICAL Security Hub findings and active Access Analyzer findings to the same topic.
3. With `EnableAutoIsolation=true` the high-severity rule also invokes `isolate-instance`. It acts
   only when the resource is an EC2 instance and the type starts with `Backdoor:EC2`,
   `CryptoCurrency:EC2`, `Trojan:EC2`, `UnauthorizedAccess:EC2`, `Impact:EC2` or `Execution:EC2`:
   it finds or creates `project-env-quarantine-<vpc-id>` (no ingress, no egress), attaches it to
   every network interface and tags the instance `SecurityQuarantine` and `GuardDutyFindingId`.
   Nothing is stopped, so memory and disk survive for forensics. Failures retry 3 times within an
   hour, then land in a KMS-encrypted dead-letter queue whose alarm asks for manual containment.
4. Hourly, `security-metrics` publishes `Config{Compliant,NonCompliant,InsufficientData,
   NotApplicable}Rules`, a per-rule `ConfigRuleNonCompliant` (0/1 by `RuleName`) and
   `SecurityHubActive{Critical,High}Findings` (ACTIVE, workflow NEW or NOTIFIED). Alarms fire on any
   HIGH GuardDuty finding, more than `NonCompliantRulesThreshold` rules (0 prod, 5 dev), any active
   CRITICAL finding, and an hour with no CloudTrail events in CloudWatch Logs (missing data breaching).
5. The composite `project-env-SECURITY-ATTENTION` is the OR of the 14 CIS alarms, break-glass,
   GuardDuty HIGH, Security Hub CRITICAL and stalled delivery. Route this one to the pager; the
   others and the dashboard say why.

**C. The 3 a.m. flow (people).** The playbooks
[DDoS / security event](../../docs/playbooks/ddos-security-event.md) and
[security at scale](../../docs/playbooks/security-at-scale.md) go deeper; the baseline gives each
step a tool. **Triage**: open the dashboard (which alarm, finding, principal), run the root /
no-MFA and `AccessDenied` queries, look up the finding in `guardduty-findings`,
`aws cloudtrail lookup-events` for the principal. **Contain**, as `security-team`: check that
`isolate-instance` did its job or quarantine by hand, snapshot volumes, revoke sessions (an inline
`Deny *` with an `aws:TokenIssueTime` condition), disable keys, block the bucket; assume
`break-glass` only for what the security team cannot do, and say so in the incident channel first.
**Communicate**: who is affected, what is known, when the next update comes. **Eradicate**: rotate
everything the principal could reach, remove persistence (users, roles, functions, EventBridge rules
the attacker created: CIS 4.4 and Config history list them). **Recover**: redeploy from
CloudFormation, restore data (patterns 12-14), remove the quarantine group, close the finding in
Security Hub. **Post-incident**: `validate-logs` for the window, a timeline from CloudTrail and
Config, a blameless review, then a new rule, SCP or boundary statement so the path closes for good.

## Well-Architected review

Pillar guidance lives in [security](../../docs/well-architected/security.md) and the sibling pages;
only decisions visible in the templates are listed here.

### Security

* **SEC 1** - one account per environment; SCPs from the management account that even root cannot
  bypass (`deny-root-user`, `protect-security-services`, `deny-leave-organization`); Security Hub
  standards as the recurring self-assessment; a break-glass path that is possible but alarmed.
* **SEC 2** - every human role requires `aws:MultiFactorAuthPresent`; break-glass adds
  `aws:MultiFactorAuthAge < 3600`; boundary and role deny `iam:CreateUser`, `iam:CreateAccessKey`,
  `iam:CreateLoginProfile`; `TrustedPrincipalArn` points the trust at an Identity Center role.
* **SEC 3** - effective permission = identity policy AND boundary: `PowerUserAccess` narrowed to
  allowed Regions, IAM writes only when the new role carries the same boundary, no tampering with
  the boundary or the tooling. The data key allows use only via `kms:ViaService`, so a stolen
  credential cannot decrypt from a laptop. Access Analyzer finds what is shared outside and (prod)
  what was unused for 90 days. `ViewOnlyAccess + SecurityAudit` for auditors, not `ReadOnlyAccess`,
  which reads S3 objects.
* **SEC 4** - CloudTrail to S3 (retention, Athena) and CloudWatch Logs (alarms in minutes), Config
  as the configuration timeline, GuardDuty with every plan, Security Hub as the single pane,
  Insights in prod, a findings log group so investigations outlive GuardDuty's 90-day window.
* **SEC 5** - `incoming-ssh-disabled`, `restricted-common-ports` (RDP, MySQL, PostgreSQL, SQL Server,
  Redis), `vpc-flow-logs-enabled`; CIS 4.10-4.14 alarms on security group, NACL, gateway, route and
  VPC changes. Inspection itself is pattern 18.
* **SEC 6** - `require-imdsv2.json` denies `RunInstances` without token-required metadata and denies
  downgrades; `ec2-imdsv2-check` reports existing instances; Runtime Monitoring and EBS malware
  protection watch what runs; the script enables Inspector and disables the serial console.
* **SEC 7** - `required-tags` enforces `Project` and `Environment` (swap a key for
  `DataClassification` via `RequiredTagKey1/2`); Macie discovers sensitive data when enabled.
* **SEC 8** - two customer-managed keys with rotation; every artefact of the pattern is encrypted
  with the security key; `encrypted-volumes`, `rds-storage-encrypted`, `s3-bucket-sse-enabled`
  catch workloads that forget; EBS encryption by default means new volumes cannot forget.
  **SEC 9** - both buckets deny `aws:SecureTransport=false`; every API call is TLS; TLS
  termination for workloads is discussed under Security controls.
* **SEC 10** - findings topic, isolation function, a `security-team` role with exactly the EC2
  containment actions, break-glass, two playbooks; sample findings (Validation) are the game day.
* **SEC 11** - `cfn-lint` on every template, the boundary on every role a pipeline creates,
  `access-analyzer:ValidatePolicy` allowed to developers, Config rules as the post-deploy check.

### Operational Excellence

* **OPS 4** - `security-metrics` fills the gap where Config and Security Hub publish no metrics;
  every alarm description says what to do; the dashboard mixes alarm state, metrics and the Logs
  Insights queries responders need. **OPS 8 / OPS 9** - one namespace, deterministic alarm names,
  one composite alarm as the health signal. **OPS 10** - detection to notification to a documented
  response flow; the DLQ alarm makes automation failures visible instead of silent.

### Reliability

* **REL 9** - the trail is the backup of "what happened": versioning, Object Lock, Glacier IR,
  `Retain` on prod buckets and both keys, a 30-day key deletion window in prod.
* **REL 6** - the pattern monitors itself: stalled delivery, recorder changes, `cloud-trail-enabled`
  and `guardduty-enabled-centralized` rules. **REL 10** - per account and per Region; delegated
  administrators centralise without a single account whose loss blinds everyone.

### Performance Efficiency

* **PERF 3** - CloudWatch Logs for the hot path (alarms, 90-365 day queries), tiered S3 for the cold
  path (years, Athena); daily Config snapshots. Nothing sits in a request path.

### Cost Optimization

* **COST 2** - `restrict-regions.json` and the boundary's `aws:RequestedRegion` stop resources
  appearing in Regions nobody watches. **COST 3** - `required-tags` makes allocation possible;
  [22 cost optimization](../22-cost-optimization/) builds on the same tags. **COST 4** - the
  unused-access analyzer lists idle roles; the Cost model says which plans to switch off in dev.

### Sustainability

* **SUS 4** - logs expire (90 days in dev) or tier down (prod), non-current versions go after 30
  days, metrics publish hourly (6-hourly in dev) rather than on every evaluation.

## Failure modes and resilience

| Failure | Blast radius | Detection | Mitigation |
|---|---|---|---|
| CloudTrail stopped or deleted (an attacker's first move, or a cleanup) | Every metric-filter alarm blind; S3 evidence stops | CIS 4.5 within 5 min; `cloudtrail-delivery-stalled` within 1 h; `cloud-trail-enabled` daily | SCP and boundary deny `StopLogging`/`DeleteTrail` except break-glass; `start-logging` or a stack update; the 90-day console history is independent of the trail |
| Config recorder disabled or channel deleted | Rules stop; remediation never fires; compliance metrics freeze | CIS 4.9; `ConfigNonCompliantRules` flat on the dashboard | SCP denies it; redeploy layer 00 (`ConfigSetup=create`) |
| GuardDuty detector deleted or suspended | No threat detection; findings deleted with the detector | `guardduty-enabled-centralized` daily; Security Hub GuardDuty.1; findings log group keeps history | SCP denies `DeleteDetector`; redeploy layer 10; delegated administrator re-enables members |
| A KMS key scheduled for deletion | Trail, Config history, log groups, topics, EBS volumes unreadable after the window | CIS 4.7 on `ScheduleKeyDeletion`/`DisableKey` | Data key policy denies it to all but root and break-glass; 30-day window in prod, `aws kms cancel-key-deletion`; keys `Retain` |
| Alarm topic subscription lost (unsubscribed e-mail, rotated webhook) | Alarms fire into the void | Nothing native: a topic with no subscriptions is silent | Two endpoints minimum (e-mail + paging); `list-subscriptions-by-topic` in the monthly checklist |
| Root credentials used | Everything: root bypasses IAM policies and boundaries (not SCPs) | CIS 4.3 on any root action; root MFA / root key rules | `deny-root-user.json` limits root to MFA and recovery; hardware MFA in prod; treat any alarm as an incident |
| Auto-remediation misfires (a legitimately public bucket loses public access) | That content goes dark | Application alarms; remediation history in Config | Serve public content through CloudFront with OAC so no bucket is public; otherwise exclude the bucket from the rule scope; dev is manual for this reason |
| Auto-isolation false positive on a healthy prod instance | One instance loses network; behind an ALB the ASG replaces it | `SecurityQuarantine` tag, function log, findings e-mail | Off by default; compromise prefixes only; restore the original groups (in Config history); tune `GuardDutySeverityThreshold` |
| Alarm fatigue (CIS 4.10 in an account with busy CI/CD) | Real alarms ignored | Dozens of ALARM/OK cycles per day in alarm history | Scope the filter to prod VPC ids, raise the threshold, or route it to a ticket queue instead of the composite |

**RTO / RPO for the audit trail.** Events reach CloudWatch Logs in about 5 minutes and S3 within
15, so the recovery point for a *stopped* trail is the 5 minutes until the alarm plus reaction
time, with the 90-day console history covering management events regardless. For *tampering* the
RPO is zero in prod: versioning, Object Lock and the SCP mean nothing can be altered or removed,
and digest files prove it. Restoring logging is one API call or a stack update, an RTO of minutes.
Config history behaves the same way (24-hour snapshots, near-real-time change items). Dev buckets
have no Object Lock and are deleted with the stack: dev is for learning, not for evidence.

## Scaling and performance

Nothing here scales with users; it scales with accounts, Regions, API events and resources.

* **From one account to an Organization.** One account per environment and team, plus a *security
  tooling* and a *log archive* account (the AWS Security Reference Architecture layout). Deploy
  layer 00 in the log archive or management account with `IsOrganizationTrail=true
  OrganizationId=o-xxxxxxxxxx` (after `aws organizations enable-aws-service-access
  --service-principal cloudtrail.amazonaws.com`): members write under `AWSLogs/<org-id>/` and cannot
  stop the trail. Make the security tooling account delegated administrator for GuardDuty, Security
  Hub (`aws guardduty|securityhub enable-organization-admin-account`), Config, Access Analyzer,
  Macie and Inspector with auto-enable; members then deploy layer 10 with
  `CreateGuardDutyDetector=false EnableSecurityHub=false CreateAccessAnalyzer=false`. Add a Config
  **aggregator** (`put-configuration-aggregator --organization-aggregation-source`) and Security Hub
  **cross-Region aggregation** (`create-finding-aggregator --region-linking-mode ALL_REGIONS`) so one
  console shows every account and Region. Attach SCPs to OUs, sandbox OU first.
* **Control Tower** already owns the Organization trail and the recorder in enrolled accounts: use
  `ConfigSetup=existing`, keep the CIS filters (they need a CloudWatch Logs delivery Control Tower
  does not create) and skip what its controls cover. **Many Regions**: GuardDuty, Config and Security
  Hub are regional, so deploy layers 10 and 30 per allowed Region with StackSets.
* **Log volume** follows API activity, not humans: Auto Scaling, pipelines, Lambda and Config itself.
  A quiet account writes a few hundred MB of trail a month, a busy prod account tens of GB, and
  CloudWatch Logs ingestion (USD 0.50/GB) is the line to watch: keep that delivery where the CIS
  alarms matter and query the rest from S3 with Athena or Security Lake. Config items follow resource
  churn; exclude noisy types if the bill climbs.
* **Quotas.** One recorder, one detector and one external-access analyzer per account per Region
  (hence the `create`/`existing` switches); 100 metric filters per log group (15 used); 5 SCPs of
  5,120 bytes per target; 1,000 Config rules per Region. **Latency**: new GuardDuty findings publish
  within 5 minutes, EventBridge and SNS add seconds; CloudTrail to alarm is 5-10 minutes end to end.

## Security controls

| Layer | Preventive | Detective | Responsive |
|---|---|---|---|
| Identity | No IAM users or keys (boundary + SCP); MFA on every human role; break-glass MFA age < 1 h, session 1 h by default; boundary required on developer-created roles; `deny-root-user.json`; password policy (script) | CIS 4.1-4.4, 4.6; `break-glass-assumed`; root MFA / root keys / user MFA rules; unused-access (prod) and external-access analyzers | Security-team role scoped to triage and containment; break-glass for the rest |
| Network | `restrict-regions.json` + boundary `aws:RequestedRegion`; `require-imdsv2.json` | CIS 4.10-4.14; `incoming-ssh-disabled`, `restricted-common-ports`, `vpc-flow-logs-enabled`, `ec2-imdsv2-check` | `isolate-instance`; `ContainEc2` statements in the security-team role |
| Data | Two KMS keys (rotation, `ViaService`, deletion denied); EBS encryption by default; account and bucket Block Public Access; snapshot sharing blocked; TLS-only bucket policies; `deny-public-s3.json` | Encryption rules for S3, EBS, RDS; CIS 4.7, 4.8; Macie; GuardDuty S3 and malware protection | Block Public Access remediation; 30-day key deletion window |
| Detection | `protect-security-services.json`; boundary `DenySecurityToolingChanges` | CloudTrail, Config, GuardDuty, Security Hub, Access Analyzer, Inspector (script), Macie | Findings topic; Security Hub workflow status |
| Response | Break-glass trust conditions; the quarantine group has no rules at all | DLQ alarm; `isolate-instance` log group | EventBridge to Lambda with retries and DLQ; SNS to pager |
| Guardrails | Six SCPs; permissions boundary; KMS key policies; Object Lock | CIS 4.5, 4.9; `cloud-trail-enabled`, `guardduty-enabled-centralized` | `validate-logs`; stack redeploy as the recovery path |

**Identity federation, not IAM users.** Humans reach the account through IAM Identity Center
federated to the corporate directory over SAML 2.0 (Entra ID, Okta, Ping, AD Connector) with the
directory's MFA. A permission set is a role template stamped into every assigned account: map
`developer`, `auditor`, `security-team` and `break-glass` one to one and set `TrustedPrincipalArn`
to the permission-set role ARN. IAM users have permanent passwords, keys that never expire, no
central off-boarding and no directory MFA, which is why the boundary makes them impossible to
create. Machines get roles too: instance profiles, task roles, OIDC federation for CI/CD.

**Least privilege and boundaries.** Start from the job (`ViewOnlyAccess + SecurityAudit` for an
auditor, `PowerUserAccess` for a developer) and subtract with the boundary. Its clever part is
`iam:PermissionsBoundary` as a condition on `iam:CreateRole`: developers create roles for their
applications, but only roles that carry the same ceiling, so nobody escalates by creating a role
stronger than themselves. Feed unused-access findings back into the policies every quarter.

**Secrets.** The pattern stores none; the boundary allows `secretsmanager:*` and `ssm:*` so
workloads can. Credentials go in Secrets Manager with rotation (pattern 01 rotates its database
password), configuration in Parameter Store as SecureString under the data key, nothing in a
template, an environment variable or a repository. `secretsmanager` is in the data key's `ViaService`
list, so secrets sit under a key whose deletion is denied.

**Encryption and the KMS key hierarchy.** KMS never releases a customer-managed key; services call
`GenerateDataKey`, encrypt the object with the returned data key (AES-256) and store that key,
itself encrypted under the KMS key, next to the object. Envelope encryption is why one key protects
terabytes without becoming a bottleneck and why rotation is cheap. Two keys on purpose: the
*security key* for the pattern's own artefacts and the *data key* for workloads (administration
separated from use, deletion denied). CloudHSM is for regulations demanding single-tenant FIPS 140-2
Level 3 hardware or your own key material in a custom key store; otherwise KMS is cheaper and
integrated everywhere.

**TLS termination.** Terminate at the edge (CloudFront) or the load balancer with an ACM certificate
that renews itself; re-encrypt to instances (ALB to instance HTTPS, `rds.force_ssl`) when compliance
requires encryption inside the VPC. Terminating on the instance makes every instance a certificate
holder to patch and blinds the WAF; [security at scale](../../docs/playbooks/security-at-scale.md) has the decision table.

**Settings with no CloudFormation resource type**, all in `scripts/account-hardening.sh` (audit by
default, `CONFIRM=yes` to apply):

```bash
# 1. IAM password policy (CIS 1.8-1.9): 14+ chars, complexity, no reuse of the last 24, no forced expiry
aws iam update-account-password-policy --minimum-password-length 14 --require-symbols --require-numbers \
  --require-uppercase-characters --require-lowercase-characters --allow-users-to-change-password \
  --password-reuse-prevention 24 --no-hard-expiry
# 2. S3 Block Public Access for the whole account (bucket-level settings are the second layer)
aws s3control put-public-access-block --account-id 123456789012 \
  --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
# 3. EBS encryption by default with the data key (per Region; existing volumes unchanged)
aws ec2 enable-ebs-encryption-by-default
aws ec2 modify-ebs-default-kms-key-id --kms-key-id alias/app-patterns-prod-data
# 4. EC2 serial console off (per Region) unless you use it for boot troubleshooting
aws ec2 disable-serial-console-access
# 5. Amazon Inspector for EC2 (via SSM Agent), ECR and Lambda (per Region); findings go to Security Hub
aws inspector2 enable --resource-types EC2 ECR LAMBDA LAMBDA_CODE
# 6. Macie is in the template (EnableMacie=true); by hand:
aws macie2 enable-macie --finding-publishing-frequency FIFTEEN_MINUTES
```

## Cost model

Indicative monthly figures for `us-east-1`, on-demand: a small dev account (about 50 resources, 1 M
CloudTrail events) and a mid-sized prod account (about 500 resources, 20 EC2 instances, 15 M
events). Security tooling is priced on events and resources, so the levers matter more than totals.

| Item | Pricing basis | dev | prod |
|---|---|---|---|
| CloudTrail | Management events: first copy free, USD 2.00 per 100k for additional copies; data events USD 0.10 per 100k (not enabled); Insights USD 0.35 per 100k events analysed (prod only) | 0 | ≈ 50 (Insights) |
| CloudWatch Logs | USD 0.50 per GB ingested, USD 0.03 per GB-month stored | ≈ 2 | ≈ 25 |
| AWS Config | USD 0.003 per configuration item; USD 0.001 per rule evaluation (first 100k) | ≈ 15 | ≈ 100 |
| Amazon GuardDuty | Per million CloudTrail events, per GB of flow/DNS logs, plus S3, EKS, EBS malware (per GB scanned), RDS, Lambda and Runtime Monitoring (per vCPU) plans | ≈ 10 | ≈ 150 |
| AWS Security Hub | USD 0.0010 per security check (first 100k); finding ingestion after 10k free | ≈ 15 | ≈ 60 |
| IAM Access Analyzer | External access free; unused access USD 0.20 per role or user per month (prod only) | 0 | ≈ 15 |
| Amazon Macie (optional) / Inspector (script) | Macie per bucket plus per GB discovered; Inspector about USD 1.26 per instance and USD 0.30 per function per month | 0 | ≈ 60 |
| KMS, S3 | USD 1 per key plus USD 0.03 per 10k requests; Standard then IA (30 d) then Glacier IR (180 d) | ≈ 4 | ≈ 10 |
| CloudWatch alarms, metrics, dashboard, Lambda, SNS | About 20 alarms at USD 0.10, composite USD 0.50, about 25 custom metrics at USD 0.30; the rest in the free tier | ≈ 10 | ≈ 11 |
| **Total** | | **≈ USD 55-65** | **≈ USD 450-500** |

Levers: GuardDuty plans are the biggest knob (disable Runtime Monitoring, EBS malware and RDS
protection where there is no EC2, EBS or RDS); Config is per configuration item (exclude chatty
types, never run two recorders); Security Hub costs per check (disable controls for unused services
rather than suppressing findings); Insights, Macie and unused-access analysis are prod-only by
design. Do not save on the trail, its bucket, versioning or Object Lock: they are the evidence.

## Observability

| Alarm (prefix `project-env-`, namespace `project/env/Security`) | Source | Threshold | Layer |
|---|---|---|---|
| `cis-unauthorized-api-calls` | `errorCode` `*UnauthorizedOperation` or `AccessDenied*` | >= 10 prod / 25 dev in 5 min | 00 |
| `cis-console-signin-without-mfa`, `cis-root-account-usage`, `cis-console-auth-failures` | IAM-user `ConsoleLogin` without MFA; any root action; `Failed authentication` | >= 1, >= 1, >= 5 | 00 |
| `cis-iam-policy-changes`, `cis-cloudtrail-changes`, `cis-config-changes`, `cis-kms-key-disable-or-delete`, `cis-s3-bucket-policy-changes` | the corresponding IAM, CloudTrail, Config, KMS and S3 API names | >= 1 in 5 min | 00 |
| `cis-security-group-changes`, `cis-nacl-changes`, `cis-network-gateway-changes`, `cis-route-table-changes`, `cis-vpc-changes` | the corresponding EC2 API names | >= 1 in 5 min | 00 |
| `break-glass-assumed` | `AssumeRole` with the break-glass role ARN | >= 1 | 20 |
| `guardduty-high-severity-findings` | `GuardDutyHighSeverityFindings` (severity >= 7, from the findings log group) | >= 1 in 5 min | 30 |
| `config-non-compliant-rules` / `securityhub-active-critical` | `ConfigNonCompliantRules` / `SecurityHubActiveCriticalFindings` from the metrics function | > 0 prod (> 5 dev for Config), hourly | 30 |
| `cloudtrail-delivery-stalled` | `AWS/Logs IncomingLogEvents` on the trail group | < 1 per hour, missing data breaching | 30 |
| `isolation-dlq-not-empty` (when enabled) | `AWS/SQS ApproximateNumberOfMessagesVisible` | > 0 | 10 |
| `SECURITY-ATTENTION` (composite) | OR of the 14 CIS alarms, break-glass, GuardDuty HIGH, Security Hub CRITICAL, stalled delivery | any | 30 |

Metrics without alarms, for trends: GuardDuty medium and low counts, `ConfigCompliantRules`,
`ConfigInsufficientDataRules`, `ConfigNotApplicableRules`, `ConfigRuleNonCompliant` by `RuleName`,
`SecurityHubActiveHighFindings`. Logs: `/project/env/cloudtrail`, `/project/env/security/guardduty-findings`
(full finding JSON), `.../security/isolate-instance` and `.../security/metrics` (pattern-named,
KMS-encrypted groups instead of `/aws/lambda/<name>`, so the key policy and the security-team role
cover them). Dashboard `project-env-security-baseline`: alarm status for all 19 alarms, GuardDuty
findings by severity, compliant vs non-compliant rules, Security Hub active CRITICAL/HIGH, one line
per non-compliant rule, CloudTrail events delivered per 5 minutes (a flat zero is the stalled alarm's
picture), the CIS signals, and Logs Insights tables for latest findings, root and no-MFA console
activity and top `AccessDenied` principals. Traces do not apply; see [21 observability stack](../21-observability-stack/).

## Deployment

Prerequisites:

* AWS CLI v2 and administrator credentials; the deploy script passes `CAPABILITY_NAMED_IAM` and
  `CAPABILITY_AUTO_EXPAND` (the `AWS::LanguageExtensions` transform in layer 00).
* Check the singletons and set the parameter that skips them: `aws configservice
  describe-configuration-recorders` (`ConfigSetup=existing`), `aws guardduty list-detectors`
  (`CreateGuardDutyDetector=false`), `aws securityhub describe-hub` (`EnableSecurityHub=false`),
  `aws accessanalyzer list-analyzers` (`CreateAccessAnalyzer=false`).
* A `PROJECT_NAME` no other pattern in the account uses: exports are `${ProjectName}-${Environment}-*`
  and collide with pattern 01 or 18 under the same prefix. The examples use `secbase`.

`ConfigSetup`, the parameter people get wrong: `create` (default) builds the recorder, delivery
channel, bucket and role, and the rules wait for them through the `RecorderReady` wait condition;
`existing` builds none of that and the 15 rules plus the remediation attach to the recorder the
account already has (the `ConfigBucketName` export then reads `existing`). One recorder per Region
is the limit, so `create` in a Control Tower account fails.

| Layer | Stack name (`PROJECT_NAME=secbase`, dev) | Creates | Time |
|---|---|---|---|
| `00-logging.yaml` | `secbase-dev-security-baseline-00-logging` | Security key + alias, alarm topic, trail bucket + policy, log group + role, trail, 14 CIS filters/alarms, Config bucket/role/recorder/channel (conditional), 15 rules, remediation role + configuration | 4-6 min |
| `10-detection.yaml` | `secbase-dev-security-baseline-10-detection` | GuardDuty detector, Security Hub + 2 standards, Access Analyzer(s), Macie (optional), findings topic, findings log group + policy, 4 EventBridge rules, severity filters, isolation DLQ/role/function/alarm (optional) | 3-5 min |
| `20-guardrails.yaml` | `secbase-dev-security-baseline-20-guardrails` | Data key + alias, developer boundary, developer / break-glass / auditor / security-team roles, break-glass filter + alarm, snapshot block public access | 2-3 min |
| `30-observability.yaml` | `secbase-dev-security-baseline-30-observability` | Metrics log group/role/function/schedule, 4 alarms, composite alarm, dashboard | 2-3 min |

```bash
export AWS_REGION=us-east-1 PROJECT_NAME=secbase
scripts/deploy-pattern.sh patterns/20-security-baseline dev          # dev: threshold 5, metrics every 6 h
# prod: edit parameters/prod/*.json first (e-mails, TrustedPrincipalArn = the identity account, AllowedRegions, EnableAutoIsolation, EnableMacie)
scripts/deploy-pattern.sh patterns/20-security-baseline prod
scripts/deploy-pattern.sh patterns/20-security-baseline prod ConfigSetup=existing   # Control Tower account
ONLY=10-detection scripts/deploy-pattern.sh patterns/20-security-baseline dev EnableAutoIsolation=true
# afterwards: confirm the two e-mail subscriptions, seed the metrics, harden the account (audit, then apply)
aws lambda invoke --function-name secbase-dev-security-metrics /dev/stdout
ENVIRONMENT=dev patterns/20-security-baseline/scripts/account-hardening.sh
CONFIRM=yes ENVIRONMENT=dev patterns/20-security-baseline/scripts/account-hardening.sh
```

SCPs are attached from the **management account**, not by the stacks (`policies/README.md` has the
rules of thumb). Align the Region list in `restrict-regions.json` with `AllowedRegions` and keep the
`*-break-glass` exception:

```bash
aws organizations enable-policy-type --root-id r-xxxx --policy-type SERVICE_CONTROL_POLICY
for f in patterns/20-security-baseline/policies/*.json; do
  aws organizations create-policy --type SERVICE_CONTROL_POLICY --name "$(basename "$f" .json)" \
    --description "app-patterns 20-security-baseline" --content "file://$f"
done
aws organizations attach-policy --policy-id p-xxxxxxxx --target-id ou-xxxx-sandbox     # test here first
aws organizations attach-policy --policy-id p-xxxxxxxx --target-id ou-xxxx-workloads
```

## Validation

Run these in **dev**, in a window the security on-call knows about: every test is designed to page them.

```bash
# 1. Both topics have Confirmed (not PendingConfirmation) subscriptions
for e in AlarmTopicArn SecurityFindingsTopicArn; do aws sns list-subscriptions-by-topic --topic-arn \
  "$(aws cloudformation list-exports --query "Exports[?Name=='secbase-dev-$e'].Value" --output text)"; done
# 2. GuardDuty sample findings: e-mail for severity >= 7, findings in the log group, HIGH alarm within ~5 min
DETECTOR=$(aws guardduty list-detectors --query 'DetectorIds[0]' --output text)
aws guardduty create-sample-findings --detector-id "$DETECTOR" \
  --finding-types 'Backdoor:EC2/C&CActivity.B!DNS' 'Recon:IAMUser/MaliciousIPCaller' 'CryptoCurrency:EC2/BitcoinTool.B!DNS'
aws logs tail /secbase/dev/security/guardduty-findings --since 15m --format short | cut -c1-160
aws cloudwatch describe-alarms --alarm-names secbase-dev-guardduty-high-severity-findings --query 'MetricAlarms[0].StateValue'
# 3. Public bucket -> rule NON_COMPLIANT + CIS 4.8 alarm -> remediation (manual in dev, automatic in prod).
#    Only works before account-level Block Public Access and deny-public-s3.json are applied: that is the point.
B=secbase-dev-public-test-123456789012
aws s3api create-bucket --bucket "$B" && aws s3api delete-public-access-block --bucket "$B"
aws s3api put-bucket-policy --bucket "$B" --policy "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Principal\":\"*\",\"Action\":\"s3:GetObject\",\"Resource\":\"arn:aws:s3:::$B/*\"}]}"
aws configservice get-compliance-details-by-config-rule --config-rule-name secbase-dev-s3-bucket-public-read-prohibited \
  --compliance-types NON_COMPLIANT --query 'EvaluationResults[].EvaluationResultIdentifier.EvaluationResultQualifier.ResourceId'
aws configservice start-remediation-execution --config-rule-name secbase-dev-s3-bucket-public-read-prohibited \
  --resource-keys resourceType=AWS::S3::Bucket,resourceId="$B"
aws s3api get-public-access-block --bucket "$B" && aws s3api delete-bucket --bucket "$B"   # four flags true
# 4. Break-glass -> alarm (output BreakGlassAssumeCommand has the exact command; without --token-code it is AccessDenied)
aws sts assume-role --role-arn "$(aws cloudformation list-exports --query "Exports[?Name=='secbase-dev-BreakGlassRoleArn'].Value" --output text)" \
  --role-session-name drill-$(date +%Y%m%d%H%M) --serial-number arn:aws:iam::123456789012:mfa/you --token-code 123456 --duration-seconds 900
sleep 420 && aws cloudwatch describe-alarms --alarm-names secbase-dev-break-glass-assumed secbase-dev-SECURITY-ATTENTION \
  --query 'MetricAlarms[].[AlarmName,StateValue]' --output table
# 5. Security group change (CIS 4.10) and the incoming-ssh-disabled rule
SG=$(aws ec2 create-security-group --group-name drill-sg --description drill --vpc-id "$(aws ec2 describe-vpcs --query 'Vpcs[0].VpcId' --output text)" --query GroupId --output text)
aws ec2 authorize-security-group-ingress --group-id "$SG" --protocol tcp --port 22 --cidr 0.0.0.0/0
aws ec2 revoke-security-group-ingress --group-id "$SG" --protocol tcp --port 22 --cidr 0.0.0.0/0 && aws ec2 delete-security-group --group-id "$SG"
# 6. Evidence integrity and posture
aws cloudtrail validate-logs --trail-arn "$(aws cloudformation list-exports --query "Exports[?Name=='secbase-dev-CloudTrailArn'].Value" --output text)" \
  --start-time "$(date -u -v-1d +%Y-%m-%dT%H:%M:%SZ)"      # Linux: date -u -d '1 day ago' ...
aws securityhub get-enabled-standards --query 'StandardsSubscriptions[].[StandardsArn,StandardsStatus]' --output table
aws configservice describe-compliance-by-config-rule --query 'ComplianceByConfigRules[?starts_with(ConfigRuleName, `secbase-dev-`)].[ConfigRuleName,Compliance.ComplianceType]' --output table
aws accessanalyzer list-findings --analyzer-arn "$(aws accessanalyzer list-analyzers --type ACCOUNT --query 'analyzers[0].arn' --output text)" --query 'findings[].[resourceType,resource,isPublic]'
```

Other CIS filters, tripped safely: *4.1* - as `auditor`, `aws s3 cp s3://<bucket>/<key> -` 25 times
(each is `AccessDenied`); *4.4* - `aws iam create-policy --policy-name drill` with a `Deny *` document,
then `delete-policy`; *4.3* - sign in as root once during onboarding to view billing (announce it;
with `deny-root-user.json` attached, `aws s3 ls` as root is denied while billing works); *4.2* - do
not create an IAM user to test it; *4.5 and stalled delivery* - dev only: `aws cloudtrail stop-logging
--name secbase-dev-trail` fires 4.5 within 5 minutes and the stalled alarm within the hour;
`start-logging` recovers; with `protect-security-services.json` attached the command is denied.
Isolation: the sample `Backdoor:EC2` finding names an instance that does not exist, so with
`EnableAutoIsolation=true` the function fails, retries three times and lands in the DLQ, which
alarms: the failure path, tested for free. For the success path, invoke the function with a synthetic
event naming a throwaway instance and type `CryptoCurrency:EC2/BitcoinTool.B`, then check the
`SecurityQuarantine` tag. Archive the samples with `aws guardduty archive-findings`. Expected after a
fresh deployment: root MFA and root key rules COMPLIANT, `vpc-flow-logs-enabled` NON_COMPLIANT for
the default VPC, the Security Hub score climbing over 24 hours, `SECURITY-ATTENTION` back to OK.

## Cleanup

`PROJECT_NAME=secbase scripts/destroy-pattern.sh patterns/20-security-baseline dev` deletes the four
stacks in reverse order. Left behind by design: **both KMS keys**
(`Retain`; `aws kms schedule-key-deletion --key-id alias/secbase-dev-security --pending-window-in-days 7`,
as break-glass for the data key; anything still encrypted with them becomes unreadable); **prod
buckets** (`Retain`; Object Lock blocks deleting objects younger than 365 days, so keep the bucket
and let the lifecycle expire it); **dev buckets** are deleted with the stack but must be emptied
first, including versions. GuardDuty findings vanish with the detector and the findings log group
with layer 10: export what you need first. The `account-hardening.sh` settings and the SCPs persist;
reverse them by hand if the account is handed over (`aws inspector2 disable`,
`aws ec2 disable-ebs-encryption-by-default`, detach the SCPs).

## Variations and related patterns

* **Conformance packs** (`Operational-Best-Practices-for-CIS-AWS-v3.0`) deploy a hundred-plus rules
  as one unit, Organization-wide if needed; the individual rules here are easier to read and drop.
  **Amazon Security Lake** collects CloudTrail, flow logs and findings from every account as OCSF
  Parquet for Athena or OpenSearch; **CloudTrail Lake** replaces the bucket plus Athena with SQL.
* **Amazon Detective** answers "what else did this principal do" (the security-team role already has
  `detective:*`); **Security Hub automation rules** suppress known-acceptable findings without code;
  **Incident Manager** turns the composite alarm into an incident with escalation; **AWS Chatbot**
  (Amazon Q Developer in chat applications) subscribes the two topics to Slack or Teams.
* **Organization scale**: StackSets for layers 00-30 across an OU; Control Tower or Landing Zone
  Accelerator for the landing zone with this pattern filling the gaps (CIS alarms, break-glass,
  boundary, data key); **Firewall Manager** for WAF and security-group policies across accounts;
  custom rules (Lambda or CloudFormation Guard) for house policy such as "every role carries the boundary".

Related: [01 three-tier web app](../01-three-tier-web-app/) is the workload this baseline protects
(its own key, Secrets Manager rotation and IMDSv2 are the workload-side half);
[18 hub-and-spoke networking](../18-hub-and-spoke-networking/) adds the network layer;
[21 observability stack](../21-observability-stack/) is the application-side counterpart of layer 30;
[22 cost optimization](../22-cost-optimization/) reuses `required-tags`.

## Real-world examples

* **Financial services (PCI DSS, SOX)**: twelve months of readily available logs and seven years of
  retention map onto the log group retention and the lifecycle; validation and Object Lock answer
  "how do you know the logs are intact"; MFA everywhere and the break-glass alarm answer access control.
* **Healthcare (HIPAA)**: the data key with `ViaService`, EBS encryption by default and TLS-only
  buckets for anything holding PHI; Macie finds PHI in the wrong bucket; the auditor role gives
  compliance visibility without data access.
* **SaaS start-up (SOC 2)**: FSBP is the control set, Config history the evidence, the findings topic
  in the team chat the monitoring control; `deny-public-s3.json` and the boundary keep ten engineers
  from repeating the industry's favourite breach.
* **Retail at peak / public sector**: Runtime Monitoring quarantines a cryptomining instance while the
  ASG replaces it, with no human at 3 a.m. ([playbook](../../docs/playbooks/ddos-security-event.md));
  `restrict-regions.json` keeps agency data in approved Regions with one Organization trail.

## References

* [CIS AWS Foundations Benchmark](https://www.cisecurity.org/benchmark/amazon_web_services) · [Security Hub CIS 3.0 controls](https://docs.aws.amazon.com/securityhub/latest/userguide/cis-aws-foundations-benchmark.html) · [Shared responsibility model](https://aws.amazon.com/compliance/shared-responsibility-model/) · [Security pillar](https://docs.aws.amazon.com/wellarchitected/latest/security-pillar/welcome.html) and this repository's [notes](../../docs/well-architected/security.md)
* [AWS Security Reference Architecture](https://docs.aws.amazon.com/prescriptive-guidance/latest/security-reference-architecture/) · [AWS Security Incident Response Guide](https://docs.aws.amazon.com/whitepapers/latest/aws-security-incident-response-guide/) · [AWS Control Tower](https://docs.aws.amazon.com/controltower/latest/userguide/what-is-control-tower.html) · [Landing Zone Accelerator](https://docs.aws.amazon.com/solutions/latest/landing-zone-accelerator-on-aws/)
* CloudTrail: [security best practices](https://docs.aws.amazon.com/awscloudtrail/latest/userguide/best-practices-security.html) · [log file validation](https://docs.aws.amazon.com/awscloudtrail/latest/userguide/cloudtrail-log-file-validation-intro.html) · [Organization trails](https://docs.aws.amazon.com/awscloudtrail/latest/userguide/creating-trail-organization.html) · [Insights](https://docs.aws.amazon.com/awscloudtrail/latest/userguide/logging-insights-events-with-cloudtrail.html)
* AWS Config: [managed rules](https://docs.aws.amazon.com/config/latest/developerguide/managed-rules-by-aws-config.html) · [remediation](https://docs.aws.amazon.com/config/latest/developerguide/remediation.html) · [conformance packs](https://docs.aws.amazon.com/config/latest/developerguide/conformance-packs.html) · [aggregators](https://docs.aws.amazon.com/config/latest/developerguide/aggregate-data.html)
* GuardDuty: [protection plans](https://docs.aws.amazon.com/guardduty/latest/ug/guardduty-features-activation-model.html) · [finding types](https://docs.aws.amazon.com/guardduty/latest/ug/guardduty_finding-types-active.html) · [sample findings](https://docs.aws.amazon.com/guardduty/latest/ug/sample_findings.html) · Security Hub: [standards](https://docs.aws.amazon.com/securityhub/latest/userguide/standards-reference.html) · [cross-Region aggregation](https://docs.aws.amazon.com/securityhub/latest/userguide/finding-aggregation.html) · [automation rules](https://docs.aws.amazon.com/securityhub/latest/userguide/automation-rules.html)
* IAM: [Access Analyzer](https://docs.aws.amazon.com/IAM/latest/UserGuide/what-is-access-analyzer.html) · [permissions boundaries](https://docs.aws.amazon.com/IAM/latest/UserGuide/access_policies_boundaries.html) · [IAM Identity Center](https://docs.aws.amazon.com/singlesignon/latest/userguide/what-is.html) · [SCPs](https://docs.aws.amazon.com/organizations/latest/userguide/orgs_manage_policies_scps.html) and [examples](https://docs.aws.amazon.com/organizations/latest/userguide/orgs_manage_policies_scps_examples.html)
* KMS: [key policies](https://docs.aws.amazon.com/kms/latest/developerguide/key-policies.html) · [kms:ViaService](https://docs.aws.amazon.com/kms/latest/developerguide/conditions-kms.html#conditions-kms-via-service) · [envelope encryption](https://docs.aws.amazon.com/kms/latest/developerguide/concepts.html#enveloping) · [CloudHSM](https://docs.aws.amazon.com/cloudhsm/latest/userguide/introduction.html)
* S3 [Object Lock](https://docs.aws.amazon.com/AmazonS3/latest/userguide/object-lock.html) · [Block Public Access](https://docs.aws.amazon.com/AmazonS3/latest/userguide/access-control-block-public-access.html) · EBS [encryption by default](https://docs.aws.amazon.com/ebs/latest/userguide/work-with-ebs-encr.html#encryption-by-default) · [block public snapshots](https://docs.aws.amazon.com/ebs/latest/userguide/block-public-access-snapshots.html) · [IMDSv2](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/configuring-instance-metadata-service.html) · [Amazon Inspector](https://docs.aws.amazon.com/inspector/latest/user/what-is-inspector.html) · [Amazon Macie](https://docs.aws.amazon.com/macie/latest/user/what-is-macie.html) · [Amazon Security Lake](https://docs.aws.amazon.com/security-lake/latest/userguide/what-is-security-lake.html) · [CloudWatch Logs filter syntax](https://docs.aws.amazon.com/AmazonCloudWatch/latest/logs/FilterAndPatternSyntax.html)
