# Security pillar

`Question ids: SEC 1 - SEC 11` · `Patterns that teach this pillar: 01, 04, 05, 10, 18, 19, 20, 23, 25, 28`

Back to the [pillar index](README.md).

## What the pillar means

The Security pillar covers protecting data, systems and assets, and using the properties of the cloud
(everything is an API, everything can be logged, everything can be encrypted by default) to reach a
stronger posture than most on-premises environments. The pillar is not a checklist of products; it is
the discipline of assuming that any single control can fail and making sure another one is behind it.

The shared responsibility model is the starting point. AWS is responsible for security *of* the cloud
(facilities, hardware, the hypervisor, the managed service control planes). You are responsible for
security *in* the cloud: identities and permissions, network rules, operating systems on EC2, your
application code, what you encrypt and with which key, and what you log. The line moves toward AWS as
you adopt managed services: with Lambda or Fargate there is no operating system for you to patch,
which is one of the strongest security arguments for serverless and containers.

In this repository the security defaults from [conventions §2.6](../conventions.md) are
non-negotiable in every template: no `0.0.0.0/0` ingress except 80/443 on public entry points, no SSH,
encryption at rest and in transit everywhere it is supported, Secrets Manager for credentials,
least-privilege IAM scoped by ARN, IMDSv2 required, S3 public access blocked. The pillar pages and
patterns explain *why*; the templates show *how*.

## Design principles

| Principle | What it means in practice | One concrete AWS mechanism |
|---|---|---|
| Implement a strong identity foundation | Least privilege, separation of duties, central identity, no long-lived credentials. | IAM Identity Center federated to your identity provider (SAML 2.0/OIDC); IAM roles everywhere instead of access keys. |
| Maintain traceability | Every action is logged, logs are protected, and alerts are automated. | CloudTrail organization trail into a locked S3 bucket plus CloudTrail Lake; GuardDuty findings to EventBridge. |
| Apply security at all layers | Edge, network, compute, application, data and identity each have their own controls. | WAF at CloudFront and ALB, security groups per tier, NACLs on data subnets, KMS on data, IAM on APIs. |
| Automate security best practices | Controls live in code and are enforced by machines, not by review meetings. | AWS Config rules with auto-remediation; Security Hub standards; cfn-lint and cfn-guard in CI. |
| Protect data in transit and at rest | Classify data and encrypt by default; use TLS everywhere. | KMS customer-managed keys with rotation; ACM certificates; `require_secure_transport` on databases. |
| Keep people away from data | Humans should not need direct access to production data or hosts. | SSM Session Manager instead of SSH; Secrets Manager rotation instead of shared passwords; break-glass roles with MFA and alerts. |
| Prepare for security events | Have runbooks, tooling and practice before the incident. | Isolated forensics account, GuardDuty, Detective, pre-built Lambda responders, game days from the [DDoS playbook](../playbooks/ddos-security-event.md). |

## Best-practice areas and questions

### Security foundations

**SEC 1 - How do you securely operate your workload?**
Separate accounts per environment under AWS Organizations, with service control policies as guard
rails, and a security tooling account that receives findings. The
[security baseline](../../patterns/20-security-baseline/) pattern deploys CloudTrail, Config,
GuardDuty, Security Hub, IAM Access Analyzer and the alerting glue. Every other pattern assumes that
baseline exists at account level and says so in its Security controls section.

### Identity and access management

**SEC 2 - How do you manage identities for people and machines?**
People federate through IAM Identity Center (SAML 2.0 to a corporate identity provider) and get
short-lived credentials; machines use IAM roles (instance profiles, task roles, Lambda execution
roles, IRSA on EKS). The [three-tier web app](../../patterns/01-three-tier-web-app/) gives instances
a role scoped to one secret, one key and one bucket; [containers on EKS](../../patterns/05-containers-eks/)
shows IAM Roles for Service Accounts and EKS Pod Identity; [multi-tenant SaaS](../../patterns/25-multi-tenant-saas/)
uses Cognito for end-user identity with tenant claims in the token.

**SEC 3 - How do you manage permissions for people and machines?**
Least privilege scoped by ARN, permissions boundaries for roles that developers can create,
attribute-based access control (ABAC) with tags for multi-tenant isolation, and SCPs to prevent
whole categories of action (leaving the allowed Regions, disabling CloudTrail). See
[security baseline](../../patterns/20-security-baseline/) for SCP examples,
[multi-tenant SaaS](../../patterns/25-multi-tenant-saas/) for ABAC with session tags, and
[CI/CD pipeline](../../patterns/23-ci-cd-pipeline/) for the deployment role pattern (the pipeline
assumes a role in the target account; humans never hold deployment credentials).

### Detection

**SEC 4 - How do you detect and investigate security events?**
CloudTrail for API activity, VPC flow logs for network activity, WAF and ALB logs for HTTP activity,
GuardDuty for threat intelligence, Security Hub to aggregate, Detective to investigate. The
[security baseline](../../patterns/20-security-baseline/) wires these together;
[observability stack](../../patterns/21-observability-stack/) shows how security logs share the same
Logs Insights queries and dashboards as operational logs; the
[three-tier web app](../../patterns/01-three-tier-web-app/) ships WAF logs with redacted
authorization headers and flow logs with retention.

### Infrastructure protection

**SEC 5 - How do you protect your network resources?**
Defence in depth by layer: CloudFront and Shield at the edge, WAF at CloudFront and ALB, public
subnets only for load balancers and NAT, private subnets for compute, isolated subnets (no internet
route) for data, security groups that reference other security groups instead of CIDRs, NACLs on the
data tier, VPC endpoints so AWS API traffic never crosses the internet. See
[three-tier web app](../../patterns/01-three-tier-web-app/) for the single-VPC version,
[hub-and-spoke networking](../../patterns/18-hub-and-spoke-networking/) for centralised egress and
inspection with Network Firewall, and [hybrid connectivity](../../patterns/19-hybrid-connectivity/)
for the on-premises boundary. The [networking decision guide](../decision-guides/networking.md)
explains security groups versus NACLs (stateful versus stateless).

**SEC 6 - How do you protect your compute resources?**
IMDSv2 required (defeats the classic SSRF credential theft), latest hardened AMI resolved at deploy
time, EBS encrypted, no inbound management ports, Systems Manager for patching and access, Amazon
Inspector for vulnerability scanning, ECR image scanning for containers, minimal Lambda execution
roles. [Containers on EKS](../../patterns/05-containers-eks/) covers Pod Security Standards, network
policies and read-only root filesystems; [microservices on ECS Fargate](../../patterns/03-microservices-ecs-fargate/)
shows that with Fargate there is no host to patch at all.

### Data protection

**SEC 7 - How do you classify your data?**
Tag data stores with a classification (`public`, `internal`, `confidential`, `restricted`) and let
the tag drive controls: which KMS key, which retention, whether Macie scans it. The
[data lake and analytics](../../patterns/10-data-lake-analytics/) pattern uses Lake Formation
permissions and S3 prefixes per classification; [multi-tenant SaaS](../../patterns/25-multi-tenant-saas/)
treats tenant id as part of the classification and enforces it in every query.

**SEC 8 - How do you protect your data at rest?**
KMS customer-managed keys (CMKs) with automatic rotation, one per pattern or per data classification,
with key policies that name the services allowed to use them. Envelope encryption is what every AWS
service does under the hood: the service generates a data key, encrypts your data with it, and stores
the data key encrypted by the CMK. You pay one KMS call per object or per volume, not per byte. Every
pattern encrypts RDS, ElastiCache, EBS, S3, SNS, SQS and log groups; the
[static website with CDN](../../patterns/04-static-website-cdn/) shows S3 SSE-KMS with an Origin
Access Control that is the only principal allowed to read; the
[generative AI with RAG](../../patterns/28-genai-rag-bedrock/) pattern encrypts the vector store and
the knowledge base bucket and keeps prompts out of logs.

**SEC 9 - How do you protect your data in transit?**
TLS 1.2 or 1.3 everywhere: ACM certificates on CloudFront and ALB, `require_secure_transport` on
MySQL, `rds.force_ssl` on PostgreSQL, `TransitEncryptionEnabled` on ElastiCache, S3 bucket policies
that deny `aws:SecureTransport = false`. Where to *terminate* TLS is a real choice: terminating at
the load balancer gives you WAF inspection, cheaper compute and central certificate management;
re-encrypting from the load balancer to the instance (end-to-end) is required by some compliance
regimes and costs a little CPU. The [security at scale playbook](../playbooks/security-at-scale.md)
discusses the trade-off; [hybrid connectivity](../../patterns/19-hybrid-connectivity/) covers IPsec
over Direct Connect for the private path.

### Incident response

**SEC 10 - How do you anticipate, respond to, and recover from incidents?**
Prepare (runbooks, a forensics account, pre-authorised roles, snapshots of clean AMIs), detect
(GuardDuty, WAF alarms, anomaly detection), respond (isolate with a quarantine security group, rotate
secrets, scale, block at WAF), recover (restore from known-good backups) and learn (post-incident
review). The [DDoS security event playbook](../playbooks/ddos-security-event.md) is the runbook;
[security baseline](../../patterns/20-security-baseline/) provides the detective controls and the
automated responders; [DR: backup and restore](../../patterns/12-dr-backup-restore/) is the recovery
path when data has been corrupted or encrypted by an attacker.

### Application security

**SEC 11 - How do you incorporate and validate the security properties of applications throughout the design, development, and deployment lifecycle?**
Threat modelling during design, dependency scanning and static analysis in the build, image scanning
in ECR, cfn-lint and policy-as-code on templates, penetration tests before launch, WAF managed rules
in production. The [CI/CD pipeline](../../patterns/23-ci-cd-pipeline/) has security stages between
build and deploy; [containers on EKS](../../patterns/05-containers-eks/) adds admission control;
[generative AI with RAG](../../patterns/28-genai-rag-bedrock/) adds Bedrock Guardrails for prompt
injection and sensitive data in model input and output.

## Defence in depth by layer

| Layer | Controls | Where the patterns show it |
|---|---|---|
| Edge | CloudFront, Shield Standard/Advanced, WAF managed rules and rate limits, geo restrictions, security response headers | 01, 04, 27 |
| Network | VPC with public/private/isolated subnets, security groups chained tier to tier, NACLs, VPC endpoints, Network Firewall, flow logs | 01, 18, 19 |
| Compute | IMDSv2, hardened AMIs, no SSH, Inspector, ECR scanning, Fargate/Lambda (no host), read-only filesystems | 01, 03, 05 |
| Application | Input validation, parameterised queries, output encoding, dependency scanning, secrets from Secrets Manager, Bedrock Guardrails | 23, 25, 28 |
| Data | KMS CMKs, TLS enforced, S3 Block Public Access, Object Lock, backups in a separate account, Macie | 04, 10, 12 |
| Identity | Identity Center federation, MFA, roles not keys, SCPs, permissions boundaries, ABAC, Access Analyzer | 20, 25 |
| Audit and response | CloudTrail, Config, GuardDuty, Security Hub, Detective, EventBridge responders | 20, 21 |

## Key AWS services for the pillar

| Service | What it gives you |
|---|---|
| AWS IAM and IAM Identity Center | Roles, policies, permissions boundaries, federation with SAML 2.0/OIDC, single sign-on to accounts. |
| AWS Organizations | Account structure, service control policies, delegated administration for security services. |
| AWS KMS and AWS CloudHSM | Customer-managed keys with audit trail and rotation; dedicated HSMs when you must control the hardware. |
| AWS Certificate Manager | Free public TLS certificates with automatic renewal for CloudFront, ALB, API Gateway. |
| AWS Secrets Manager | Encrypted secrets with rotation (native for RDS/Aurora/Redshift/DocumentDB). |
| AWS WAF and AWS Shield | Layer-7 filtering (managed rules, rate limits, bot control) and DDoS protection at the edge. |
| Amazon GuardDuty | Threat detection from CloudTrail, flow logs, DNS logs, EKS audit logs, S3 events, malware scans. |
| AWS Security Hub | Aggregated findings and compliance standards (CIS, AWS Foundational, PCI DSS). |
| AWS Config | Configuration recording and rules with auto-remediation. |
| AWS CloudTrail | API audit log; CloudTrail Lake for SQL over events. |
| Amazon Inspector | Vulnerability scanning for EC2, ECR images and Lambda functions. |
| Amazon Macie | Sensitive data discovery in S3. |
| Amazon Detective | Investigation graphs across accounts and services. |
| AWS Network Firewall | Stateful inspection and egress filtering at the VPC boundary. |
| Amazon Cognito | User pools and identity pools for application end users. |
| Amazon Bedrock Guardrails | Content filters, denied topics and sensitive information filters for generative AI applications. |

## Common anti-patterns

* Long-lived IAM access keys on laptops and in CI systems instead of roles and federation.
* One `AdministratorAccess` role that everyone assumes for everything.
* `0.0.0.0/0` on port 22 or 3389 "temporarily", never removed. Use Session Manager.
* Security groups that allow the whole VPC CIDR between tiers instead of referencing the calling
  tier's security group.
* Databases in public subnets, or `PubliclyAccessible: true` because the developer laptop needed it.
* Secrets in environment variables, user data, parameter defaults or git history.
* AWS-managed keys everywhere: no key policy, no cross-account control, no way to revoke.
* CloudTrail disabled in some Regions, or logs in the same account an attacker just compromised.
* WAF deployed in count mode forever because nobody looked at what it would block.
* IMDSv1 left enabled, allowing any SSRF vulnerability to steal instance credentials.
* Trusting the load balancer's TLS while the database connection is plaintext inside the VPC.
* No incident runbook, so the first response to a compromise is to delete evidence by terminating
  the instance.

## Review checklist

- [ ] Human access is federated (Identity Center or SAML) with MFA; there are no IAM users with keys
      except documented break-glass accounts with alerts.
- [ ] Every workload identity is a role scoped to the resources it needs, by ARN.
- [ ] SCPs prevent disabling CloudTrail/GuardDuty/Config and leaving approved Regions.
- [ ] CloudTrail is an organization trail, multi-Region, into a bucket with Object Lock in a
      separate log-archive account.
- [ ] GuardDuty and Security Hub are enabled in all Regions and findings route to a person.
- [ ] No security group allows `0.0.0.0/0` except 80/443 on internet-facing entry points.
- [ ] No SSH/RDP ingress anywhere; Session Manager logging is on.
- [ ] Data subnets have no route to an internet gateway or NAT gateway.
- [ ] Every data store is encrypted with a customer-managed KMS key with rotation enabled.
- [ ] TLS is enforced on every hop, including database and cache connections.
- [ ] S3 Block Public Access is on at the account level; CloudFront uses Origin Access Control.
- [ ] Secrets are in Secrets Manager with rotation; none appear in templates or logs.
- [ ] IMDSv2 is required on all instances and launch templates.
- [ ] Images and dependencies are scanned in the pipeline; critical findings block deployment.
- [ ] WAF is in block mode in production with a rate-based rule.
- [ ] Backups are copied to another account and tested; see [reliability](reliability.md).
- [ ] An incident response runbook exists and was rehearsed in the last six months.

## Metrics and KPIs

| KPI | Why it matters | How to get it |
|---|---|---|
| Security Hub score per standard | One number for control coverage. | Security Hub summary; trend it per account. |
| Critical/high findings open > 7 days | Findings that nobody is fixing. | Security Hub insights; Inspector. |
| IAM users with access keys | Every one is a long-lived credential. | IAM credential report. |
| Unused permissions | Attack surface with no business value. | IAM Access Analyzer unused access findings. |
| Public resources | Buckets, snapshots, AMIs, security groups reachable from the internet. | Access Analyzer external access; Config rules. |
| Encryption coverage | Share of data stores using a CMK. | Config rules (`rds-storage-encrypted`, `s3-default-encryption-kms`, `encrypted-volumes`). |
| Mean time to remediate a finding | Whether detection leads to action. | Security Hub finding timestamps. |
| WAF blocked requests and rate-limit hits | Attack pressure at the edge. | `AWS/WAFV2 BlockedRequests` per rule. |
| Secrets past rotation age | Rotation configured but failing. | Secrets Manager `LastRotatedDate`. |
| Incident drills per year | Preparedness. | Calendar and post-drill reports. |

## References

* [Security pillar whitepaper](https://docs.aws.amazon.com/wellarchitected/latest/security-pillar/welcome.html)
* [AWS shared responsibility model](https://aws.amazon.com/compliance/shared-responsibility-model/)
* [IAM best practices](https://docs.aws.amazon.com/IAM/latest/UserGuide/best-practices.html)
* [IAM Identity Center and SAML 2.0 federation](https://docs.aws.amazon.com/singlesignon/latest/userguide/what-is.html)
* [Service control policies](https://docs.aws.amazon.com/organizations/latest/userguide/orgs_manage_policies_scps.html)
* [Permissions boundaries](https://docs.aws.amazon.com/IAM/latest/UserGuide/access_policies_boundaries.html)
* [Attribute-based access control](https://docs.aws.amazon.com/IAM/latest/UserGuide/introduction_attribute-based-access-control.html)
* [AWS KMS: envelope encryption](https://docs.aws.amazon.com/kms/latest/developerguide/kms-cryptography.html#enveloping)
* [AWS KMS key rotation](https://docs.aws.amazon.com/kms/latest/developerguide/rotate-keys.html)
* [Security groups and network ACLs](https://docs.aws.amazon.com/vpc/latest/userguide/infrastructure-security.html)
* [Instance Metadata Service v2](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/configuring-instance-metadata-service.html)
* [AWS WAF developer guide](https://docs.aws.amazon.com/waf/latest/developerguide/waf-chapter.html)
* [AWS Shield Advanced](https://docs.aws.amazon.com/waf/latest/developerguide/shield-chapter.html)
* [Amazon GuardDuty](https://docs.aws.amazon.com/guardduty/latest/ug/what-is-guardduty.html)
* [AWS Security Incident Response Guide](https://docs.aws.amazon.com/whitepapers/latest/aws-security-incident-response-guide/aws-security-incident-response-guide.html)
* [Amazon Bedrock Guardrails](https://docs.aws.amazon.com/bedrock/latest/userguide/guardrails.html)
