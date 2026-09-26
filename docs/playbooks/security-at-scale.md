# Playbook: security at scale

`Dimensions: security across all layers` · `Long-term fix: patterns 18, 19, 20, 21, 25` · Back to the [playbook index](README.md).

## Symptom

This is a design and operations question rather than an outage: "What problems appear when you have to
manage security across hundreds of accounts, thousands of hosts, many Regions and several teams, and
how do you solve them?" It also surfaces as concrete sub-questions: where should we terminate TLS, do we
still need a bastion host, how do we afford encrypting everything, how do we keep DNS from being a
single point of failure.

## What is really being asked

Can you move from "secure one server" to "secure a fleet you cannot touch by hand": central key
management, software-defined networks with policy enforced by code, resilient DNS, geographic
redundancy of the security controls themselves, the cost of encryption at volume, central logging that
nobody can tamper with, MFA and federation for every human, and a considered position on bastions,
DMZs and TLS termination?

## Data to collect first

For an assessment of an existing estate:

```bash
# Accounts and organisation structure
aws organizations list-accounts --query 'Accounts[].[Id,Name,Status]' --output table
aws organizations list-policies --filter SERVICE_CONTROL_POLICY

# Humans with long-lived keys, and unused access
aws iam generate-credential-report && sleep 5 && aws iam get-credential-report --query Content --output text | base64 -d | head
aws accessanalyzer list-findings --analyzer-arn arn:aws:access-analyzer:us-east-1:123456789012:analyzer/org --filter '{"status":{"eq":["ACTIVE"]}}'

# Coverage of detective controls
aws cloudtrail describe-trails --query 'trailList[].[Name,IsMultiRegionTrail,IsOrganizationTrail,LogFileValidationEnabled,KmsKeyId]'
aws guardduty list-detectors; aws securityhub get-enabled-standards
aws config describe-configuration-recorder-status

# Encryption coverage (Config rules do this continuously; a spot check)
aws rds describe-db-instances --query 'DBInstances[?StorageEncrypted==`false`].DBInstanceIdentifier'
aws ec2 describe-volumes --filters Name=encrypted,Values=false --query 'length(Volumes)'
aws s3api get-bucket-encryption --bucket my-bucket
aws ec2 get-ebs-encryption-by-default

# Network exposure
aws ec2 describe-security-groups --filters Name=ip-permission.cidr,Values=0.0.0.0/0 \
  --query 'SecurityGroups[].[GroupId,GroupName,IpPermissions[?contains(IpRanges[].CidrIp, `0.0.0.0/0`)].FromPort]' --output table
aws ec2 describe-instances --filters Name=metadata-options.http-tokens,Values=optional --query 'length(Reservations[].Instances[])'

# Security Hub score per standard, per account (the number to trend)
aws securityhub get-findings --filters '{"ComplianceStatus":[{"Value":"FAILED","Comparison":"EQUALS"}],"SeverityLabel":[{"Value":"CRITICAL","Comparison":"EQUALS"}],"RecordState":[{"Value":"ACTIVE","Comparison":"EQUALS"}]}' --query 'length(Findings)'
```

## Dimensions to check: the problems of scale and their answers

| Problem at scale | Why it is hard | Answer on AWS |
|---|---|---|
| **Key management** | Thousands of keys, rotation, who can decrypt what, proof for auditors, hardware requirements for some regulations | KMS customer-managed keys per data classification or per workload, automatic rotation, key policies plus grants, CloudTrail on every use, multi-Region keys for DR; CloudHSM (or KMS custom key store backed by CloudHSM) when the standard requires single-tenant FIPS 140-3 Level 3 hardware; AWS Private CA for internal certificates |
| **Software-defined networking** | Hand-made firewall rules do not survive hundreds of VPCs | Security groups by reference, managed prefix lists, VPC Lattice or PrivateLink for service-to-service, Transit Gateway with route tables per segment, Network Firewall with centrally managed rule groups (Firewall Manager), everything in CloudFormation with drift detection: [hub-and-spoke networking](../../patterns/18-hub-and-spoke-networking/) |
| **DNS as a single point of failure** | If the zone is unavailable or hijacked, everything is | Route 53 (100% availability SLA, anycast), DNSSEC signing, registrar lock, Route 53 Resolver DNS Firewall, and for the most critical zones a secondary provider fed by zone transfer or dual-publishing through automation; monitor with health checks from outside |
| **Geographic redundancy of controls** | The WAF, the identity provider, the logging bucket and the CI/CD system must survive a Regional event too | Multi-Region trails and log buckets with replication, IAM Identity Center is global but test the IdP's own DR, WAF WebACLs deployed per Region by Firewall Manager, security tooling account resources in two Regions, secrets replicated: see [disaster recovery](../decision-guides/disaster-recovery.md) |
| **Cost of encryption at scale** | KMS API calls are billed; TLS handshakes consume CPU; some assume "encrypt everything" is expensive | Envelope encryption means one KMS call per object or volume, not per byte (S3 Bucket Keys cut KMS calls for SSE-KMS by up to 99%); EBS, RDS, EFS encryption have negligible performance cost on Nitro; TLS termination at CloudFront and ALB offloads handshakes; Graviton and TLS 1.3 reduce CPU; data-key caching in the Encryption SDK for high-volume client-side encryption |
| **Central logging** | Logs in the account an attacker just took over are not evidence | Organization CloudTrail and Config aggregator into a log-archive account, S3 with Object Lock and replication, KMS-encrypted, read-only cross-account roles, Security Lake or OpenSearch for analysis, CloudWatch Logs cross-account observability: [security baseline](../../patterns/20-security-baseline/), [observability stack](../../patterns/21-observability-stack/) |
| **MFA and identities for many humans** | Thousands of IAM users with keys cannot be governed | IAM Identity Center federated to the corporate IdP (SAML 2.0/OIDC) with MFA enforced there, permission sets not per-user policies, no IAM users except break-glass with hardware MFA and alerts, SCPs that deny actions without MFA |
| **Bastion hosts and DMZs** | Bastions are a high-value target that must be patched and audited; DMZs assume a perimeter | Replace bastions with SSM Session Manager (IAM-authorised, logged to S3/CloudWatch, no inbound ports) and EC2 Instance Connect Endpoint for the cases that need native SSH; replace the DMZ concept with subnet tiers, security groups by reference, WAF at the edge and zero-trust access (Verified Access) for internal applications |
| **Secrets sprawl** | Passwords in files and pipelines across hundreds of repos | Secrets Manager with rotation and replication, Parameter Store SecureString for configuration, IAM database authentication where supported, secret scanning in CI |
| **Vulnerability management** | Thousands of hosts and images | Inspector continuous scanning for EC2, ECR and Lambda; Patch Manager baselines and maintenance windows; immutable images rebuilt by pipeline; Fargate and Lambda to remove hosts entirely |
| **Multi-tenant isolation** | One tenant must never see another's data | Tenant id in the token, ABAC with session tags, per-tenant KMS keys for premium tiers, row-level and partition-level isolation tested continuously: [multi-tenant SaaS](../../patterns/25-multi-tenant-saas/) |

## TLS termination: load balancer or instance?

| Option | Pros | Cons | When |
|---|---|---|---|
| Terminate at CloudFront/ALB, HTTP to targets | WAF can inspect; ACM certificates auto-renew centrally; cheapest CPU; simplest operations | Traffic inside the VPC is plaintext (still on a private, isolated network) | Most web applications where the VPC is trusted and compliance allows |
| Terminate at the load balancer, re-encrypt to targets (end-to-end) | WAF inspection *and* encryption on every hop; satisfies "encrypt in transit everywhere" requirements (PCI DSS, HIPAA interpretations) | Certificates on instances (self-signed or Private CA; ALB does not validate them); a little CPU on targets | Regulated workloads; zero-trust networks; anything where the VPC is not fully trusted |
| TLS passthrough (NLB) to instances | True end-to-end encryption; client certificates (mTLS) handled by the application; non-HTTP protocols | No WAF, no header-based routing, certificate management on every instance | mTLS requirements, protocols other than HTTP, or when the application must own the TLS session |

ALB now supports mTLS for client authentication and verifies against a trust store, which removes one
reason for passthrough. In every option, database and cache connections inside the VPC should still use
TLS (`require_secure_transport`, `TransitEncryptionEnabled`); the cost is negligible and the audit
question is inevitable.

## Likely failure modes at scale

| Failure | Consequence | Prevention |
|---|---|---|
| A single admin role assumed by everyone | No attribution, blast radius of every credential is total | Permission sets per job function; ABAC; SCPs |
| Log bucket in a workload account | Attacker deletes the evidence | Log-archive account, Object Lock, deny-delete policies |
| Security services enabled in one Region | Attacks in other Regions are invisible | Enable by organisation policy everywhere; SCP to deny disabling |
| Bastion with a shared key | One leaked key opens the estate | Session Manager; no keys |
| Manual firewall rules | Drift; nobody knows why a rule exists | Rules in code; Firewall Manager; drift detection |
| WAF in count mode forever | No protection | Block mode in prod with tuned rules |
| KMS key deleted or policy locked out | Data unrecoverable | Key deletion waiting period alarms; key policy review; multi-Region keys |
| IdP outage | Nobody can log in | Break-glass roles with hardware MFA; IdP DR tested |

## Short-term (first 90 days) and long-term

Short term: enable CloudTrail organization trail, GuardDuty, Security Hub and Config everywhere;
enforce MFA through the IdP; remove `0.0.0.0/0` on non-web ports; enable EBS encryption by default;
turn on IMDSv2 requirement in launch templates; replace bastions with Session Manager; put WAF in
front of every internet-facing endpoint.

Long term: the [security baseline](../../patterns/20-security-baseline/) as the landing zone for every
account; [hub-and-spoke networking](../../patterns/18-hub-and-spoke-networking/) with central
inspection and egress; [hybrid connectivity](../../patterns/19-hybrid-connectivity/) with encrypted
links and private DNS; central logging and dashboards from the
[observability stack](../../patterns/21-observability-stack/); pipeline security gates from the
[CI/CD pipeline](../../patterns/23-ci-cd-pipeline/).

## Automation and monitoring to add

* Security Hub score per account trended weekly; critical findings older than seven days escalate.
* Config rules with auto-remediation: unencrypted volume, public bucket, SG open to the world, IMDSv1
  allowed, CloudTrail disabled, root account used.
* EventBridge rules for `ConsoleLogin` without MFA, root activity, `DeleteTrail`, `StopLogging`,
  `DisableKey`, `ScheduleKeyDeletion`, `PutBucketPolicy` on log buckets: page immediately.
* Access Analyzer unused-access findings reviewed monthly; permissions tightened automatically for
  roles idle for 90 days.
* Certificate expiry alarms (ACM `DaysToExpiry`), secret rotation failures, Private CA metrics.
* A quarterly access review and a quarterly incident-response game day.

## Level-of-depth notes

* **Basic:** "Use IAM and encrypt the disks."
* **Solid:** Lists the scale problems (keys, networks, DNS, redundancy, encryption cost, logging, MFA,
  bastions) and gives an AWS mechanism for each; explains the TLS termination trade-off.
* **Expert:** Designs the multi-account landing zone with delegated security services, log-archive and
  tooling accounts, SCPs and permission sets; quantifies encryption cost (envelope encryption, Bucket
  Keys, Nitro offload); replaces perimeter concepts with identity-centric and code-enforced controls;
  makes the security controls themselves Regionally redundant; and automates detection and remediation
  so the estate stays compliant without a human reading dashboards.
