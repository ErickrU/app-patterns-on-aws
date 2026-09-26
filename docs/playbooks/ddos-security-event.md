# Playbook: 3 a.m. page, suspected DDoS or exploitation

`Dimensions: network, compute, application, security` · `Long-term fix: patterns 01, 04, 20, 21` · Back to the [playbook index](README.md).

## Symptom

On-call is paged in the middle of the night. The site is slow or down, traffic has multiplied, the
load balancer shows 5xx errors, or a security alert fires (GuardDuty finding, WAF blocked-request spike,
unusual outbound traffic). Someone suspects a DDoS attack or that the application is being exploited.

## What is really being asked

Can you run a structured response under pressure: **triage** (is it an attack, what kind, where does it
hit), **mitigate** (restore service with the tools already at hand), **communicate** (own the message to
stakeholders and involve the right teams), **remediate** (fix the weakness, preserve evidence, automate
detection)? And do you know the attack vectors of a multi-tier application and the layer that defends
against each?

## Data to collect first (triage)

```bash
# Is traffic abnormal, and where does it land?
aws cloudwatch get-metric-statistics --namespace AWS/CloudFront --metric-name Requests \
  --dimensions Name=DistributionId,Value=E123ABC Name=Region,Value=Global --statistics Sum --period 60 \
  --start-time "$(date -u -v-1H +%FT%TZ)" --end-time "$(date -u +%FT%TZ)"
aws cloudwatch get-metric-statistics --namespace AWS/ApplicationELB --metric-name RequestCount \
  --dimensions Name=LoadBalancer,Value=app/my-alb/abc123 --statistics Sum --period 60 \
  --start-time "$(date -u -v-1H +%FT%TZ)" --end-time "$(date -u +%FT%TZ)"
# Also: ActiveConnectionCount, NewConnectionCount, HTTPCode_ELB_5XX_Count, TargetResponseTime, ConsumedLCUs

# Shield: is AWS already seeing a DDoS event on your resources?
aws shield list-attacks --start-time FromInclusive=$(date -u -v-6H +%s) --end-time ToExclusive=$(date -u +%s)
aws cloudwatch get-metric-statistics --namespace AWS/DDoSProtection --metric-name DDoSDetected \
  --dimensions Name=ResourceArn,Value=arn:aws:cloudfront::123456789012:distribution/E123ABC --statistics Maximum --period 60 \
  --start-time "$(date -u -v-1H +%FT%TZ)" --end-time "$(date -u +%FT%TZ)"

# WAF: what is being blocked, by which rule, from where? Sampled requests and logs
aws wafv2 get-sampled-requests --web-acl-arn arn:aws:wafv2:us-east-1:123456789012:global/webacl/x/y --rule-metric-name ALL \
  --scope CLOUDFRONT --time-window StartTime=$(date -u -v-30M +%s),EndTime=$(date -u +%s) --max-items 500
aws logs start-query --log-group-name aws-waf-logs-my-project-prod --start-time $(date -u -v-1H +%s) --end-time $(date -u +%s) \
  --query-string 'fields httpRequest.clientIp as ip, httpRequest.country as c, httpRequest.uri as uri, terminatingRuleId as rule, action | stats count() as n by ip, c, rule, action | sort n desc | limit 25'
aws logs start-query --log-group-name aws-waf-logs-my-project-prod --start-time $(date -u -v-1H +%s) --end-time $(date -u +%s) \
  --query-string 'filter action = "ALLOW" | stats count() as n by httpRequest.uri | sort n desc | limit 20'   # what is getting through

# Application layer: which endpoints, which user agents, which patterns (SQLi, path traversal, login attempts)?
aws logs start-query --log-group-name /my-project/prod/three-tier/app --start-time $(date -u -v-1H +%s) --end-time $(date -u +%s) \
  --query-string 'parse @message /"(?<method>\w+) (?<path>[^ ]+) [^"]*" (?<status>\d{3})/ | filter path like /(\.\.\/|union|select|%27|etc\/passwd|wp-login|\/login)/ | stats count() by path, status | sort count desc | limit 20'

# Security findings and account activity
aws guardduty list-findings --detector-id abc123 --finding-criteria '{"Criterion":{"severity":{"Gte":7},"updatedAt":{"Gte":'$(($(date -u +%s)*1000-21600000))'}}}'
aws cloudtrail lookup-events --start-time "$(date -u -v-6H +%FT%TZ)" --max-results 50 \
  --query 'Events[?contains(EventName, `Create`) || contains(EventName, `Put`) || contains(EventName, `Authorize`)].[EventTime,EventName,Username,SourceIPAddress]' --output table
# VPC flow logs: unusual outbound destinations or ports from the app tier (exfiltration, crypto-mining, C2)
```

Classify from the data:

| What you see | Likely event |
|---|---|
| Request count 10-100x, many source IPs, mostly hitting a few expensive URLs, Shield `DDoSDetected` = 1 | Volumetric or HTTP flood DDoS (layer 3/4 or layer 7) |
| Moderate request count, thousands of `POST /login` from rotating IPs, 401/403 spikes | Credential stuffing or brute force |
| Requests with `' OR 1=1`, `../../etc/passwd`, `<script>`, `php://` in parameters | Injection or file inclusion probes (exploitation attempt) |
| Normal inbound, unusual outbound from an instance, GuardDuty `CryptoCurrency` or `Backdoor` findings, new IAM keys in CloudTrail | Compromise in progress: this is an intrusion, not a DDoS |
| Traffic spike but legitimate referrers, one country, one product page | Not an attack: a viral post or a campaign |

## Mitigate

Fastest to slowest, least to most disruptive:

1. **Let the edge absorb.** If CloudFront is not in front, put it there (or point DNS at it if it
   exists but is bypassed). Shield Standard is automatic at CloudFront and Route 53. Make sure the origin
   only accepts CloudFront (origin verify header or prefix list) so attackers cannot bypass the edge.
2. **WAF.** Switch the rate-based rule to a lower limit (for example 500 requests per 5 minutes per
   IP) in block mode; enable the IP reputation and anonymous IP managed rule groups; add a geo-match
   block if the attack is concentrated in countries you do not serve; add a temporary rule for the
   attack's signature (URI, user agent, header). Add a challenge or CAPTCHA action on the login and
   search endpoints. For credential stuffing, enable Account Takeover Prevention.
3. **Scale.** Raise Auto Scaling max and desired capacity, and RDS Proxy or read replicas if the
   database is the choke point; expensive, but it buys time while rules take effect.
4. **Shield Advanced.** If subscribed, engage the Shield Response Team through the support case; they
   can apply mitigations at the network edge and you get cost protection for scaling during the attack.
5. **Cut the expensive path.** Serve a static or cached version of the hot pages from CloudFront;
   disable the costly feature (search, export) behind a feature flag; add caching headers.
6. **If it is a compromise, contain rather than scale.** Isolate the instance with a quarantine
   security group (no inbound, no outbound), snapshot its volumes and memory if possible for
   forensics, revoke the instance role's sessions (`aws iam put-role-policy` with a deny on
   `aws:TokenIssueTime` before now), rotate exposed secrets and keys, block the outbound destination at
   the NACL or Network Firewall, and replace the instance from a clean AMI. Do not terminate before
   preserving evidence.

## Communicate

You own the message. Within 15 minutes of the page: declare the incident, open the channel, post the
first update (impact, what is known, next update time) and open an AWS Support case with the right
severity (Business or Enterprise support: production system down). Bring in the security team on
the first sign of exploitation, and the legal or data protection officer if data may have been
accessed (regulatory clocks start at discovery). Keep a timestamped log of every action. Use the
[incident communication template](README.md#communication-during-an-incident).

## Attack vectors on a multi-tier application and the layer that answers each

| Vector | What it does | Defence and layer |
|---|---|---|
| Volumetric DDoS (UDP reflection, SYN flood) | Saturates bandwidth or connection tables | Shield Standard/Advanced at CloudFront, Route 53, Global Accelerator; no public instances; NLB/ALB absorb SYN floods |
| HTTP flood (layer 7 DDoS) | Many expensive requests exhaust compute and database | CloudFront caching, WAF rate-based rules, bot control, challenge actions; Auto Scaling as a backstop |
| SQL injection | Malicious input alters queries; data theft or destruction | Parameterised queries in code (primary), WAF SQLi managed rule group, least-privilege database user, no direct DB exposure |
| Cross-site scripting (XSS) | Injected script runs in other users' browsers | Output encoding and Content-Security-Policy headers (primary), WAF core rule set, CloudFront response headers policy |
| Local/remote file inclusion (LFI/RFI) | Reads server files or loads remote code through an unsanitised path parameter | Input validation and no dynamic includes (primary), WAF known-bad-inputs and PHP/Linux managed rules, read-only filesystem in containers |
| Brute force and credential stuffing | Guesses passwords at scale | Rate limits per IP and per account, MFA, WAF Account Takeover Prevention, Cognito advanced security, lockout with backoff |
| Server-side request forgery (SSRF) to instance metadata | Steals instance credentials via IMDSv1 | IMDSv2 required with hop limit 1; egress filtering |
| Exposed management ports | Direct login attempts on SSH/RDP | No inbound 22/3389; SSM Session Manager |
| Leaked credentials | Attacker acts as you | Roles not keys, short-lived credentials, GuardDuty, Access Analyzer, key rotation |
| Data exfiltration | Bulk copy of data outward | Isolated data subnets, VPC endpoints with policies, Network Firewall egress rules, GuardDuty S3 and flow-log findings, Macie |

Defence in depth means each row has a control at the edge (CloudFront, WAF, Shield), in the network
(security groups, NACLs, endpoints, Network Firewall), in identity (IAM, MFA, roles), in data (KMS,
TLS) and in audit (CloudTrail, GuardDuty, Security Hub), so a failure of one does not compromise the
whole. See the [security pillar](../well-architected/security.md).

## Remediate (after service is restored)

* Keep the temporary WAF rules under review for a week, then convert what worked into permanent
  managed rules and tuned rate limits; move WAF from count to block mode where it was not.
* Fix the application weakness that was probed or exploited (parameterised queries, input validation,
  output encoding, dependency upgrade); add the test that would catch it to the pipeline.
* Rotate everything that could have been exposed; review CloudTrail for persistence (new users, keys,
  roles, Lambda functions, modified trust policies).
* Write the post-incident review with the timeline, the measured time to detect and mitigate, and the
  action items ([template](README.md#post-incident-review-template)).
* Consider Shield Advanced for internet-facing Tier 1 workloads: proactive engagement, cost protection,
  and WAF at no extra charge for protected resources.

## Long-term architecture fix

* Only CloudFront can reach the origin; WAF at CloudFront and at the ALB; rate limits and managed
  rules in block mode; security response headers; IMDSv2; isolated data tier: the
  [three-tier web app](../../patterns/01-three-tier-web-app/) and
  [static website with CDN](../../patterns/04-static-website-cdn/).
* Detective controls and automated response: GuardDuty, Security Hub, CloudTrail organization trail,
  Config, EventBridge rules that quarantine an instance or block an IP automatically:
  [security baseline](../../patterns/20-security-baseline/).
* Dashboards and composite alarms that separate "attack" from "outage" signals:
  [observability stack](../../patterns/21-observability-stack/).

## Automation and monitoring to add

* Alarms: WAF `BlockedRequests` and `CountedRequests` spikes per rule; CloudFront `Requests` anomaly
  detection; ALB `RequestCount` and `HTTPCode_ELB_5XX_Count` anomaly detection; Shield `DDoSDetected`;
  GuardDuty findings of severity high routed to the pager.
* An EventBridge rule that, on a GuardDuty `UnauthorizedAccess` or `CryptoCurrency` finding, invokes
  a Lambda to attach the quarantine security group and snapshot the instance.
* A WAF rate-limit rule that is always on in block mode, with a lower "emergency" threshold ready in
  a stack parameter you can deploy in minutes.
* Login-endpoint metrics (failed authentications per minute) published by the application.
* Quarterly game day: replay a recorded attack pattern against staging and time the response.

## Level-of-depth notes

* **Basic:** Adds servers, blocks a few IPs by hand, goes back to sleep.
* **Solid:** Triage with CloudFront, ALB, WAF and Shield metrics; classifies the event; applies rate
  limits, managed rules and geo blocks; scales; owns communication; opens the support case; writes the
  review.
* **Expert:** Distinguishes DDoS from exploitation from a viral spike, contains a compromise with
  evidence preservation and credential revocation, maps each attack vector to its layer of defence,
  hardens the origin so the edge cannot be bypassed, and automates detection and first response so the
  next event is mitigated before the page.
