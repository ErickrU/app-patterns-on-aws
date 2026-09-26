# Operational playbooks

The playbooks in this directory are runbooks for situations that operations and architecture teams
meet repeatedly: a site that gets slower every month, a database that stops accepting connections, a
page at 3 a.m. about a suspected attack, a request to design something for a million users. Each one
follows the same structure so that an engineer under pressure can find the next step quickly, and each
one links to the patterns in this repository that fix the problem for good.

## How to use a playbook

Every scenario file has the same sections:

1. **Symptom**: what the person reporting the problem says.
2. **What is really being asked**: the question behind the question.
3. **Data to collect first**: exact commands, CloudWatch metrics and log queries, before touching
   anything.
4. **Dimensions to check**: network, compute, storage, database, operating system, application, in
   that order.
5. **Likely root causes**: a table of causes, how to confirm each, and how to fix it.
6. **Short-term mitigation**: stop the bleeding.
7. **Long-term architecture fix**: the pattern that removes the cause, with links.
8. **Automation and monitoring to add**: so it is caught before customers notice next time.
9. **Level-of-depth notes**: what a basic, a solid and an expert response to the scenario look like,
   useful for training and for reviewing your own incident handling.

## Index

### Performance and troubleshooting

| Playbook | Scenario |
|---|---|
| [Slow website](slow-website.md) | An inherited two-tier site (two web servers behind a load balancer and one database) gets slower every month. |
| [High-volume web application design](high-volume-web-app-design.md) | Design a distributed web application for very high volume: areas of concern and the target architecture. |
| [High CPU and memory](high-cpu-memory.md) | A production Linux or Windows server is pegged at high CPU or running out of memory. Tools, diagnosis, prevention. |
| [Network slowness](network-slowness.md) | "The network is slow." Scoping, tools from ping to packet capture, MTU and window size, VPC Reachability Analyzer and flow logs. |

### Storage and databases

| Playbook | Scenario |
|---|---|
| [Storage I/O bottleneck](storage-io-bottleneck.md) | A new workload raises I/O concerns. Measure with fio, choose tiered storage, set up monitoring. |
| [Database cluster outage](database-cluster-outage.md) | A database cluster went down. Metrics, slow query log, did failover work, what to change. |
| [Database connection errors](database-connection-errors.md) | "Error establishing a database connection" on a web application. From credentials to `max_connections` to RDS Proxy. |
| [Delayed ETL reports](delayed-etl-reports.md) | A reporting environment produces late or missing reports. Pipeline understanding, OLTP versus OLAP, warehouse design. |

### Security and scale

| Playbook | Scenario |
|---|---|
| [DDoS and security event](ddos-security-event.md) | A 3 a.m. page: suspected DDoS or exploitation. Triage, mitigate, communicate, remediate. Attack vectors on a multi-tier application. |
| [Security at scale](security-at-scale.md) | The problems that appear when security must work across hundreds of accounts and thousands of hosts: keys, networks, DNS, logging, TLS termination. |

### Modern compute, delivery and analytics

| Playbook | Scenario |
|---|---|
| [Live event streaming](live-event-streaming.md) | Stream a rare, massive live event: origin versus edge, HLS/DASH, adaptive bitrate, CDN, DRM, redundancy. |
| [Zero-downtime deployments](zero-downtime-deployments.md) | Ship code changes with no downtime: blue/green, canary, DNS switching, CI/CD, golden images, connection draining. |
| [Migration and sizing](migration-sizing.md) | Migrate and size an environment: data gathering, ownership, scaling strategy, right-sizing, the seven Rs. |
| [Clickstream analytics](clickstream-analytics.md) | Track what a million-plus users do on a site: client to stream to lake to warehouse to dashboards. |

## The universal troubleshooting framework

Every performance or availability scenario yields to the same sequence. Memorise it and apply it
before reaching for a specific tool.

### 1. Work backwards from the customer

Start with impact, not with servers. Who is affected (all users, one Region, one tenant, one feature)?
What do they experience (errors, latency, wrong data)? Since when? What changed around that time
(deployment, configuration, traffic, a dependency, a certificate expiry, a scheduled job)? The answers
bound the search: an issue that started at 09:00 on the day of a release is not a slow disk.

### 2. Gather data before acting

Never act blind. Pull the metrics for the period, the logs for the period, and the baseline for the
same period a week ago. On AWS this means CloudWatch metrics per tier, Logs Insights queries, CloudTrail
for "what changed", X-Ray traces if they exist, and the load balancer's target health. Restarting
something before collecting data destroys the evidence and usually brings the problem back later.

### 3. Decompose into dimensions

Walk the request path and check each layer against its baseline:

| Dimension | What to look at | AWS sources |
|---|---|---|
| Network | DNS resolution, TLS handshake, latency between tiers, packet loss, MTU, NAT and load balancer health, security group and NACL changes | Route 53 health checks, ALB `TargetResponseTime` vs `RequestCount`, VPC flow logs, Reachability Analyzer, `NatGateway` metrics |
| Compute | CPU, memory, load average vs cores, network throughput, credit balance on burstable instances, scaling events | EC2 and ECS metrics, CloudWatch agent (`mem_used_percent`), Auto Scaling activity history |
| Storage | IOPS and throughput vs provisioned, queue length, burst balance, disk full, inode exhaustion | EBS `VolumeQueueLength`, `BurstBalance`, `EBSIOBalance%`; EFS `PercentIOLimit`; `df -i` |
| Database | CPU, connections vs `max_connections`, read/write latency, replica lag, slow queries, locks, storage headroom, failover events | RDS and Aurora metrics, Performance Insights, slow query log, RDS events |
| Operating system | Kernel messages, OOM killer, swap, file descriptors, time sync, patch state, cron jobs | `dmesg`, `/var/log/messages`, `journalctl`, Event Viewer, SSM Patch Manager compliance |
| Application | Error rate and type, p99 latency per endpoint, thread and connection pool saturation, garbage collection, dependency timeouts, configuration | Application logs, X-Ray, ALB 5xx by target, custom metrics (EMF) |

A basic response looks at one or two dimensions. A solid one checks four or more and resolves the
issue. An expert one also proposes the architecture change that removes the class of problem (a cache,
read replicas, a CDN, a queue, an Auto Scaling group) and automates detection.

### 4. Isolate the root cause

Compare each layer to its baseline and find the one that diverged first. Correlate in time: the disk
queue rose at 09:02, database latency at 09:03, application errors at 09:04; the disk is the cause, the
rest are symptoms. Reproduce if you can (a specific query, a specific endpoint). Be wary of the first
red metric: high CPU on the web tier may be the *effect* of a slow database making requests pile up.

### 5. Mitigate now, fix properly later

Short-term: restore service with the least risky action (scale out, fail over, roll back the release,
increase a limit, block an IP, clear a full disk). Long-term: change the architecture so the cause
cannot recur (stateless tier behind Auto Scaling, cache in front of the database, read replicas, Multi-AZ,
queues, right-sized storage) and add the alarm, dashboard or automated runbook that would have caught
it earlier. The playbooks link the long-term fix to a pattern.

### 6. Communicate throughout, review afterwards

Own the communication with stakeholders during the event and run a post-incident review after it,
using the templates below.

## Communication during an incident

* **One owner.** The incident commander owns the timeline and the communication; engineers debug.
  When the commander is also the only engineer, communicating still comes first: a two-line update
  every 30 minutes costs less than the calls that arrive when there is silence.
* **Regular cadence, stated in advance.** "Next update at 10:30" and then update at 10:30 even if
  the update is "no change".
* **Structure every update:** what is happening (customer impact in plain words), what we know, what
  we are doing, what we need from others, when the next update is. No speculation about causes until
  confirmed; say "under investigation".
* **Separate channels.** One for the responders (chat with a pinned timeline), one for stakeholders
  (status page, e-mail), one for customers if applicable. Do not mix them.
* **Log as you go.** Every action and observation with a timestamp in the incident channel; this
  becomes the timeline for the review and protects the team from having to reconstruct it from memory.
* **Escalate early.** Bring in the database, network or security specialist and AWS Support (open a
  case with the right severity) at the first sign you need them, not after an hour of trying alone.
* **Close explicitly.** Announce resolution, the monitoring period, and when the review will happen.

A template for an update:

```
[INCIDENT-123] Update 4 - 10:30 UTC
Impact:   Checkout returns errors for ~30% of users in EU since 09:52 UTC. Browsing unaffected.
Status:   Root cause identified as database connection exhaustion after the 09:45 deployment.
Actions:  Rolled back the deployment at 10:21; error rate falling (30% -> 8%). Scaling RDS Proxy.
Needs:    None from stakeholders. Customer support: use holding statement v2.
Next:     11:00 UTC or sooner if fully resolved.
```

## Post-incident review template

Run it within a week, blameless, with everyone who was involved. The output is a document and a set of
tracked actions.

```
# Post-incident review: <short title>

Date of incident:        <date>       Duration (impact):   <hh:mm>
Severity:                <S1-S4>      Review date:         <date>
Author:                  <role>       Attendees:           <roles>

## Summary
Two or three sentences: what customers experienced, for how long, and why.

## Impact
- Customers / requests / revenue / SLO budget affected, with numbers.
- Internal impact (on-call hours, delayed work).

## Timeline (UTC)
| Time  | Event                                                        | Source        |
|-------|--------------------------------------------------------------|---------------|
| 09:45 | Deployment v2.13 completed                                   | CodePipeline  |
| 09:52 | First 5xx errors; composite alarm ALARM at 09:56             | CloudWatch    |
| 10:02 | On-call paged; incident declared                             | PagerDuty     |
| ...   | ...                                                          | ...           |

## Root cause
The technical cause, and the contributing factors (process, tooling, knowledge). Use "why" five times.

## Detection
How did we find out? How long between impact start and detection? Could an alarm have caught it earlier?

## Response
What went well; what was slow or confusing; where the runbook was missing or wrong.

## Recovery
What action resolved it; measured time to mitigate and to fully recover.

## Action items
| Action                                              | Type        | Owner | Due   | Ticket |
|-----------------------------------------------------|-------------|-------|-------|--------|
| Add RDS Proxy in front of the database              | Prevent     | ...   | ...   | ...    |
| Alarm on DatabaseConnections > 80% of max           | Detect      | ...   | ...   | ...    |
| Canary deployment with automatic rollback on 5xx    | Prevent     | ...   | ...   | ...    |
| Update database connection runbook                  | Respond     | ...   | ...   | ...    |

## Lessons
What we learned that applies beyond this incident.
```

Classify actions as prevent, detect, respond or recover, give each an owner and a date, and review them
in the next operational review. An incident without tracked actions will happen again.

## Related material

* [Operational Excellence pillar](../well-architected/operational-excellence.md) (OPS 8-11)
* [Reliability pillar](../well-architected/reliability.md) (REL 6, REL 11, REL 12)
* [Security pillar](../well-architected/security.md) (SEC 10)
* Patterns: [21 observability stack](../../patterns/21-observability-stack/),
  [17 resilience testing](../../patterns/17-resilience-testing/),
  [20 security baseline](../../patterns/20-security-baseline/)
* [Glossary](../glossary.md)

## References

* [AWS Well-Architected: Operational Excellence pillar](https://docs.aws.amazon.com/wellarchitected/latest/operational-excellence-pillar/welcome.html)
* [AWS Systems Manager Incident Manager](https://docs.aws.amazon.com/incident-manager/latest/userguide/what-is-incident-manager.html)
* [AWS Security Incident Response Guide](https://docs.aws.amazon.com/whitepapers/latest/aws-security-incident-response-guide/aws-security-incident-response-guide.html)
* [Amazon CloudWatch Logs Insights](https://docs.aws.amazon.com/AmazonCloudWatch/latest/logs/AnalyzingLogData.html)
* [AWS Support: creating a case and choosing severity](https://docs.aws.amazon.com/awssupport/latest/user/case-management.html)
