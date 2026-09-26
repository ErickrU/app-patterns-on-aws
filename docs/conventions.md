# Repository conventions

Every pattern in this repository follows the same structure, the same CloudFormation style and the
same README outline. That consistency is deliberate: once you have read one pattern you can navigate
all of them, and you can compose layers from different patterns (for example the network layer of the
three-tier pattern with the data layer of the serverless pattern) because they share parameter names
and export names.

## 1. Directory layout of a pattern

```
patterns/NN-pattern-name/
├── README.md                    # The pattern document (outline in section 3)
├── cloudformation/
│   ├── 00-network.yaml          # Layers are numbered in deployment order
│   ├── 10-security.yaml
│   ├── 20-data.yaml
│   ├── 30-compute.yaml
│   └── 40-observability.yaml
└── parameters/
    ├── dev/                     # Optional per-layer parameter overrides
    │   └── 30-compute.json
    └── prod/
        └── 30-compute.json
```

* `NN` is a two-digit sequence number; names are lower-case kebab-case.
* Layers are deployed in lexical order and destroyed in reverse order by `scripts/deploy-pattern.sh`
  and `scripts/destroy-pattern.sh`.
* A pattern does not have to use every layer. Small patterns may have a single template
  (`00-main.yaml`).
* Parameter files use the CloudFormation `ParameterKey`/`ParameterValue` JSON list format. They are
  optional: every template must deploy with its defaults plus `ProjectName` and `Environment`.

## 2. CloudFormation style guide

### 2.1 Header and metadata

```yaml
AWSTemplateFormatVersion: '2010-09-09'
Description: >-
  app-patterns-on-aws | 01 Three-tier web app | Layer 00 - network.
  VPC with public, private-app and private-data subnets across 2 or 3 AZs.

Metadata:
  AWS::CloudFormation::Interface:
    ParameterGroups:
      - Label: { default: Naming }
        Parameters: [ProjectName, Environment]
```

### 2.2 Mandatory parameters

Every template declares these two parameters with exactly these names, types and constraints:

```yaml
Parameters:
  ProjectName:
    Type: String
    Default: app-patterns
    Description: Short name used as prefix for resource names and export names.
    AllowedPattern: '^[a-z][a-z0-9-]{1,20}$'
    ConstraintDescription: lower-case letters, digits and hyphens, 2-21 characters
  Environment:
    Type: String
    Default: dev
    AllowedValues: [dev, staging, prod]
    Description: Deployment environment. prod enables Multi-AZ, deletion protection and longer retention.
```

### 2.3 Environment-aware conditions

Use conditions so one template shows both the cost-optimised and the highly-available shape of the
architecture. Prefer these names:

```yaml
Conditions:
  IsProd: !Equals [!Ref Environment, prod]
  IsNotProd: !Not [!Equals [!Ref Environment, prod]]
```

Typical usage: `MultiAZ: !If [IsProd, true, false]`, `DeletionProtection: !If [IsProd, true, false]`,
`RetentionInDays: !If [IsProd, 365, 30]`, a third AZ or a NAT gateway per AZ only in prod.

### 2.4 Exports and imports

Exports are how layers talk to each other. Export names always follow
`${ProjectName}-${Environment}-<Thing>`:

```yaml
Outputs:
  VpcId:
    Description: VPC id
    Value: !Ref Vpc
    Export:
      Name: !Sub '${ProjectName}-${Environment}-VpcId'
```

Import with the long form (the short form `!ImportValue !Sub` is not valid YAML for CloudFormation):

```yaml
VpcId:
  Fn::ImportValue: !Sub '${ProjectName}-${Environment}-VpcId'
```

Common export names used across patterns (reuse them, do not invent synonyms):

| Export suffix | Meaning |
|---|---|
| `VpcId` | VPC id |
| `VpcCidr` | VPC CIDR block |
| `PublicSubnetIds` | Comma-separated public subnet ids |
| `PrivateAppSubnetIds` | Comma-separated private application subnet ids |
| `PrivateDataSubnetIds` | Comma-separated private data subnet ids |
| `AlbSecurityGroupId`, `AppSecurityGroupId`, `DataSecurityGroupId`, `CacheSecurityGroupId` | Security groups per tier |
| `KmsKeyArn` | Customer-managed key for the pattern |
| `AlarmTopicArn` | SNS topic for alarms |
| `DbEndpoint`, `DbPort`, `DbSecretArn` | Database connection details |
| `AlbDnsName`, `AlbArn`, `AlbTargetGroupArn` | Load balancer details |

Use `Fn::Split` when a list is needed: `Subnets: !Split [',', !ImportValue ...]` written as

```yaml
Subnets:
  Fn::Split:
    - ','
    - Fn::ImportValue: !Sub '${ProjectName}-${Environment}-PrivateAppSubnetIds'
```

### 2.5 Naming and tagging

* Resource names: `!Sub '${ProjectName}-${Environment}-<role>'`. Do not name resources that make
  replacement painful (for example IAM roles used by other stacks) unless there is a good reason.
* Every taggable resource carries at least:

```yaml
Tags:
  - Key: Project
    Value: !Ref ProjectName
  - Key: Environment
    Value: !Ref Environment
  - Key: Pattern
    Value: 01-three-tier-web-app
  - Key: ManagedBy
    Value: cloudformation
```

(Some resources use a map instead of a list; follow the resource's schema.)

### 2.6 Security defaults (non-negotiable)

* No `0.0.0.0/0` ingress except ports 80/443 on internet-facing load balancers or CloudFront.
* No SSH/RDP ingress. Use SSM Session Manager (`AmazonSSMManagedInstanceCore`).
* Encryption at rest everywhere it is supported (`StorageEncrypted: true`, `SSESpecification`,
  `BucketEncryption`, `KmsKeyId`), encryption in transit (TLS listeners, `TransitEncryptionEnabled`).
* S3 buckets: `PublicAccessBlockConfiguration` all `true`, versioning on, encryption on,
  `BucketOwnerEnforced` ownership; grant CloudFront access with Origin Access Control, never public.
* Secrets in Secrets Manager (prefer `ManageMasterUserPassword: true` on RDS/Aurora). Never a
  password parameter with a default. Never `NoEcho` secrets in outputs.
* IAM policies are least-privilege and scoped to the pattern's resources by ARN. Wildcards only where
  the API requires them (for example `xray:PutTraceSegments` or `logs:CreateLogGroup` on `*`), and
  say why in a comment.
* Use `AWS::Region`, `AWS::AccountId`, `AWS::Partition` and `AWS::URLSuffix` pseudo parameters. No
  hard-coded account ids, regions or partitions.
* IMDSv2 required on EC2 (`MetadataOptions: HttpTokens: required`), EBS encrypted.

### 2.7 Reliability and operations defaults

* Multi-AZ for anything stateful in prod; at least two AZs for every tier in every environment.
* Health checks defined explicitly (target group path, interval, thresholds).
* Every asynchronous consumer has a dead-letter queue and an alarm on it.
* Log groups are created explicitly with `RetentionInDays` (never rely on implicit creation).
* Alarms publish to the pattern's `AlarmTopicArn`.
* `UpdatePolicy` / `UpdateReplacePolicy` / `DeletionPolicy` set for stateful resources
  (`Snapshot` or `Retain` in prod via `!If`). Using `!If` inside `DeletionPolicy` or
  `UpdateReplacePolicy` requires `Transform: AWS::LanguageExtensions` at the top of the template
  (the deploy script already passes `CAPABILITY_AUTO_EXPAND`).

### 2.8 Lint

Every template must pass `cfn-lint` with the repository configuration (`.cfnlintrc.yaml`):

```bash
make lint                       # whole repository
scripts/lint.sh patterns/01-three-tier-web-app
```

Comments inside templates are encouraged: explain *why* a value was chosen (for example why the ALB
idle timeout is 60 seconds or why a queue's visibility timeout is 6x the function timeout).

## 3. README outline for a pattern

Use exactly these second-level headings, in this order. Sections can be long; the goal is that a
reader who has never used the services can understand what each one does in this pattern and why.

```
# NN. Pattern name
Badge line: pillars emphasised, complexity, indicative cost tier

## TL;DR
## Problem and context
## When to use it / when not to use it
## Architecture                 (Mermaid diagram + optional ASCII)
## Components                   (table: Service | Role in this pattern | Why this service | Alternatives)
## Request and data flow        (numbered steps)
## Well-Architected review      (one sub-heading per pillar, referencing WAF question ids such as REL 10, SEC 5)
## Failure modes and resilience (table: Failure | Blast radius | Detection | Mitigation) + RTO/RPO
## Scaling and performance
## Security controls
## Cost model                   (dev vs prod monthly estimate table + cost levers)
## Observability                (metrics, alarms, logs, traces, dashboards)
## Deployment                   (prerequisites, stack order, commands, parameters)
## Validation                   (how to prove it works, including a failure injection test)
## Cleanup
## Variations and related patterns
## Real-world examples          (by industry)
## References                   (official AWS documentation links)
```

Diagrams use Mermaid (`flowchart LR` or `flowchart TB`) so GitHub renders them. Group nodes with
`subgraph` per AZ / tier / region.

Cost estimates are indicative for `us-east-1`, on-demand pricing, and must say so. Round numbers;
the intent is to show orders of magnitude and the levers, not to replace the pricing calculator.

## 4. Cross-references

* Pillar guidance lives in `docs/well-architected/`. Patterns link to the relevant pillar page
  rather than repeating the framework text.
* Service selection guidance lives in `docs/decision-guides/`.
* Operational scenarios (slow site, database connection errors, DDoS at 3 am) live in
  `docs/playbooks/`.
