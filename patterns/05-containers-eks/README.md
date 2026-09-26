# 05. Kubernetes on Amazon EKS

`Pillars: Operational Excellence · Security` · `Complexity: high` · `Cost tier: $$ (dev ≈ USD 200/month, prod ≈ USD 600/month before application nodes)`

A production-shaped Kubernetes platform: an EKS control plane with audit logging, KMS-encrypted
secrets and a restricted API endpoint; Graviton managed nodes launched from a hardened launch
template; IAM identities for pods through EKS Pod Identity; the AWS Load Balancer Controller,
Karpenter and external-dns wired up with least-privilege roles; Container Insights and control plane
alarms; and a `kubernetes/` directory that shows what a well-behaved workload looks like (probes,
spread, budgets, network policy, HPA). CloudFormation owns what AWS owns; Helm owns what runs in
the cluster.

## TL;DR

* Layer 10 creates the cluster with `API_AND_CONFIG_MAP` authentication (IAM principals get
  Kubernetes access through access entries, no `aws-auth` editing), all five control plane log
  types, envelope encryption of Secrets with a customer-managed key, a private endpoint plus a
  public endpoint restricted to your CIDRs, an OIDC provider, and the add-ons nodes need to join
  (vpc-cni with network policy and prefix delegation, kube-proxy, the Pod Identity agent).
* Layer 20 adds a managed node group on AL2023 arm64 (IMDSv2, encrypted gp3, SSM instead of SSH),
  an optional Spot node group and Fargate profile, and the add-ons that need nodes (coredns with a
  PDB, metrics-server, the CloudWatch observability agent).
* Layer 30 gives pods identities: roles for the Load Balancer Controller, EBS CSI driver (installed
  as an add-on bound to its role), external-dns, Karpenter (plus its interruption queue) and a sample
  application that may read one S3 bucket. Each role is bound to one namespace/service account.
* Layer 40 alarms on failed nodes, node saturation, container restarts, API server errors and
  latency, pending pods and etcd size, with a composite alarm and a dashboard.
* `kubernetes/` holds the manifests (namespace with Pod Security Admission, deployment, service,
  ALB ingress, HPA, PDB, network policies, Karpenter NodePool) and `helm-values.md` explains the
  Helm installs. `Environment=prod` adds a third AZ, per-AZ NAT, extended version support, zonal
  shift, detailed monitoring and longer retention.

## Problem and context

An organisation has standardised on Kubernetes: teams ship Helm charts, use operators and CRDs,
run the same manifests in several clouds or on-premises, and expect the Kubernetes API as the
deployment contract. They need clusters that are secure by default, cheap to run, and upgradable
without weekend outages, while keeping the platform team small.

Running Kubernetes yourself means operating etcd, the API servers, certificate rotation, version
upgrades and the integration with the cloud (load balancers, volumes, IAM). EKS takes the control
plane off the table for USD 0.10 per hour and leaves you with the decisions that actually differ
between organisations: how nodes are provisioned, how pods get AWS permissions, how traffic enters,
how upgrades roll. This pattern makes those decisions explicit and reversible: managed node groups
for system capacity, Karpenter for application capacity, Pod Identity for permissions, the Load
Balancer Controller for ingress, and a strict separation between infrastructure (CloudFormation) and
in-cluster components (Helm).

## When to use it / when not to use it

Use it when:

* Your teams already know Kubernetes or you need its ecosystem: Helm charts from vendors, operators
  (databases, Kafka, ML platforms), GitOps (Argo CD, Flux), service meshes, custom controllers.
* Portability matters: the same manifests must run on EKS, another cloud or on-premises.
* You run many heterogeneous workloads (web services, batch, ML, stateful systems) that benefit from
  one scheduler, one policy layer and one deployment model.
* A platform team exists (or will) to own upgrades, add-ons and guard rails for many product teams.

Do not use it when:

* One or a few services and no Kubernetes expertise: [microservices on ECS Fargate](../03-microservices-ecs-fargate/)
  gives you containers with far less to learn and operate.
* Traffic is bursty and idle most of the time: the [serverless web app](../02-serverless-web-app/)
  scales to zero; an EKS cluster costs USD 73/month before the first pod.
* You cannot commit to the upgrade cadence: Kubernetes ships a minor every four months and EKS
  supports each for 14 months (26 with paid extended support). Clusters that are not upgraded
  become expensive and then forced.

EKS vs ECS in one paragraph: ECS is an AWS-native orchestrator with a small surface (task
definitions, services, capacity providers), no control plane cost and deep integration with IAM,
ALB and CloudWatch out of the box. EKS is upstream Kubernetes with the whole ecosystem and the whole
learning curve, plus a per-cluster fee and add-ons to manage. Choose EKS for the ecosystem and
portability; choose ECS for simplicity when you do not need them.

## Architecture

```mermaid
flowchart TB
    User([Users]) -->|HTTPS| ALB[ALB created by the<br/>Load Balancer Controller<br/>from the Ingress]
    Ops([Operators / CI]) -->|kubectl, IAM auth<br/>public endpoint, CIDR-restricted| API

    subgraph AWSManaged["EKS control plane (AWS-managed, multi-AZ)"]
        API[Kubernetes API server<br/>audit + 4 more log types<br/>Secrets encrypted with KMS]
        ETCD[(etcd)]
        API --- ETCD
    end

    subgraph VPC["VPC 10.2.0.0/16 - 2 AZs (3 in prod)"]
        subgraph Public["Public subnets (kubernetes.io/role/elb)"]
            ALB
            NAT[NAT gateways]
        end
        subgraph Private["Private subnets (kubernetes.io/role/internal-elb, karpenter.sh/discovery)"]
            MNG[Managed node group<br/>AL2023 arm64, IMDSv2, gp3 encrypted<br/>system workloads: coredns, controllers, agents]
            KARP[Karpenter nodes<br/>right-sized, Spot + on-demand<br/>application workloads]
            ENI[Control plane ENIs<br/>private endpoint]
        end
    end

    API -.->|kubelet| MNG
    API -.->|kubelet| KARP
    MNG --- ENI
    ALB -->|pod IPs, target-type ip| KARP
    KARP -->|Pod Identity: role per service account| AWS[AWS APIs: S3, Route 53, EC2, ELB]
    KARP -->|EBS CSI, gp3 encrypted| EBS[(EBS volumes)]
    CW[CloudWatch<br/>Container Insights, control plane metrics<br/>alarms, dashboard] -.-> SNS[SNS alarm topic]
    KMS[KMS key] -.-> ETCD
    KMS -.-> EBS
```

## Components

| Service | Role in this pattern | Why this service | Alternatives |
|---|---|---|---|
| Amazon EKS (control plane) | Managed Kubernetes API servers and etcd across three AZs, version upgrades, access entries for IAM authentication, control plane logs, secrets encryption. | Certified upstream Kubernetes without operating etcd or API servers; 99.95% SLA; integrated IAM authentication. | Self-managed Kubernetes on EC2 (kops, kubeadm); ECS. |
| EKS managed node groups | Graviton nodes for system components, created from a launch template (IMDSv2, encrypted gp3), drained and replaced on updates, spread across AZs. | AWS handles AMI updates, draining and replacement; the launch template keeps hardening under our control. | Self-managed ASGs (more control, more work), Fargate profiles, EKS Auto Mode. |
| Karpenter | Application node autoscaler: launches the cheapest instance types that fit pending pods in ~1 minute, consolidates under-used nodes, reacts to Spot interruptions. Installed with Helm; IAM prerequisites in layer 30. | Bin-packs across hundreds of instance types, on-demand and Spot, without pre-defined node groups. | Cluster Autoscaler (node-group based, slower, single shape per group), EKS Auto Mode (Karpenter run by AWS). |
| EKS add-ons | vpc-cni (with network policy, prefix delegation), kube-proxy, eks-pod-identity-agent, coredns, metrics-server, amazon-cloudwatch-observability, aws-ebs-csi-driver, all version-managed by EKS. | One API for install, configure and upgrade; compatible versions per Kubernetes release. | Helm-installed equivalents (you track compatibility). |
| EKS Pod Identity | Maps a Kubernetes service account to an IAM role through an agent on each node; pods get short-lived credentials from `169.254.170.23`. | Simpler than IRSA: no OIDC trust policy per role, roles reusable across clusters, association managed as an AWS resource. | IRSA (OIDC provider kept in layer 10 for charts that still need it), node role (never for applications). |
| AWS Load Balancer Controller | Watches Ingress/Service and creates ALBs/NLBs with pod IP targets, health checks, TLS and WAF annotations. | Native ALB features (path/host routing, WAF, OIDC auth) driven from Kubernetes objects. | NGINX ingress behind an NLB (one LB, in-cluster proxies), Gateway API. |
| external-dns | Creates Route 53 records for Ingress hostnames. | Removes the manual DNS step from every deployment. | Manual records, Route 53 via CloudFormation. |
| Amazon EBS CSI driver | PersistentVolumeClaims become encrypted gp3 volumes in the pod's AZ. | Managed add-on, snapshots, online expansion. | EFS CSI (shared filesystems), FSx. |
| Amazon VPC | Large private subnets for nodes and pods (each pod takes a VPC IP), public subnets for load balancers, NAT, S3 endpoint, flow logs, subnet tags for discovery. | Pods are first-class VPC citizens: security groups, flow logs and NACLs apply. | Overlay CNIs (Calico/Cilium in overlay mode) when IPs are scarce. |
| AWS KMS | Envelope encryption of Kubernetes Secrets, node and PVC volumes, log groups, SNS. | Audit trail and revocation for the cluster's most sensitive data. | AWS-managed keys. |
| Amazon CloudWatch | Container Insights with enhanced observability, control plane metrics, Fluent Bit container logs, 10 alarms, composite alarm, dashboard. | Native metrics with no Prometheus to run; control plane metrics are free. | Amazon Managed Prometheus + Grafana, third-party APM. |
| AWS Systems Manager | Session Manager access to nodes (no SSH, no key pairs, no port 22). | IAM-authorised and logged node access for the rare debugging session. | SSH bastion (more to secure). |

## Request and data flow

1. A developer runs `kubectl apply -f kubernetes/`. `kubectl` authenticates with an IAM identity
   (SigV4 token); the API server checks the access entry (cluster creator or `AdminRoleArn`) and the
   audit log records the request. The API is reached through the public endpoint from allowed CIDRs
   or the private endpoint from inside the VPC.
2. The Deployment asks for three replicas spread across zones. The scheduler places them; if no node
   fits, Karpenter sees the Pending pods, chooses instance types from the NodePool (Graviton, Spot or
   on-demand, 2-16 vCPU), launches them through EC2 Fleet with the EC2NodeClass (AL2023, IMDSv2,
   encrypted gp3, subnets and security group discovered by tag) and they join in about a minute.
3. The vpc-cni assigns each pod an IP from the private subnet (prefix delegation hands out /28
   blocks per ENI). The network policy agent enforces the `NetworkPolicy` objects: the app accepts
   traffic only on 8080 from the VPC and may only reach DNS, the Pod Identity agent and HTTPS
   destinations except the instance metadata service.
4. The Load Balancer Controller sees the Ingress and creates an internet-facing ALB in the public
   subnets (found through `kubernetes.io/role/elb`), a target group with the pod IPs and health checks
   on `/healthz`. external-dns writes the hostname to Route 53 if annotated.
5. A user request hits the ALB and is forwarded straight to a pod IP (no NodePort, no kube-proxy
   hop). Readiness probes control target registration; `preStop` sleeps so deregistration finishes
   before nginx quits.
6. The pod calls S3. The AWS SDK finds the Pod Identity credentials endpoint, exchanges the projected
   service account token for credentials of `SampleAppRole` (scoped to one bucket) and reads the
   object. Nothing in the pod knows about the node role.
7. Fluent Bit ships container stdout/stderr to `/aws/containerinsights/<cluster>/application`; the
   CloudWatch agent publishes Container Insights metrics; EKS publishes control plane metrics.
8. During an upgrade or consolidation, nodes are cordoned and drained; the PodDisruptionBudget lets
   only one replica go at a time; `maxUnavailable: 0` on the Deployment keeps capacity during
   roll-outs; the HPA restores replica counts if load changes meanwhile.

## Well-Architected review

### Operational Excellence

* **OPS 4/OPS 8 (observability):** control plane logs (audit, authenticator, API, scheduler,
  controller manager) with retention and encryption; Container Insights enhanced observability for
  nodes, pods and containers; Fluent Bit logs; control plane metrics; alarms with `kubectl`
  runbook hints in their descriptions; a dashboard with a runbook widget.
* **OPS 5 (flow into production):** the split is deliberate: CloudFormation for cluster, nodes,
  IAM and add-ons; Helm for controllers; `kubectl`/GitOps for workloads. Each has an owner and a
  rollback story. Dev and prod come from the same templates.
* **OPS 6 (deployment risk):** managed node group updates drain 33% at a time respecting PDBs;
  Karpenter disruption budgets cap churn and pause it during business hours; Deployments roll with
  `maxUnavailable: 0`; add-ons are versioned by EKS.
* **OPS 7 (readiness):** `kubernetes/` is a checklist of what a production workload carries; the
  Validation section drains a node, kills pods and breaks a probe before production does.
* **OPS 11 (evolve):** `KubernetesVersion` is a parameter; the upgrade order (control plane, add-ons,
  node groups, Karpenter drift, Helm charts) is documented in `kubernetes/helm-values.md`.

### Security

* **SEC 2/SEC 3 (identities and permissions):** IAM is the only way in: access entries map roles to
  Kubernetes groups, the cluster creator is admin, `AdminRoleArn` gets cluster-admin, everyone else
  needs an entry. Pods get IAM roles per service account through Pod Identity, bound to one
  cluster ARN, one namespace and one service account; the node role carries only node permissions.
* **SEC 4 (detection):** the audit log records every API call with the IAM identity behind it;
  VPC flow logs cover pod traffic; CloudTrail covers the AWS side.
* **SEC 5 (network protection):** nodes and pods in private subnets without public IPs; control
  plane ENIs private; public API endpoint restricted to `PublicAccessCidrs`; NetworkPolicy default
  deny in the app namespace with an explicit block on the instance metadata service; ALB is the
  only public entry point.
* **SEC 6 (compute protection):** AL2023 EKS-optimised AMIs (SELinux, minimal packages), IMDSv2
  required, encrypted root volumes, no SSH (SSM), Pod Security Admission `restricted` on the app
  namespace (non-root, no privilege escalation, dropped capabilities, seccomp), read-only root
  filesystem in the sample Deployment.
* **SEC 8 (data at rest):** Kubernetes Secrets envelope-encrypted with the CMK in etcd; PVCs
  (StorageClass), log groups and SNS use the same key; node root volumes are encrypted with the
  AWS-managed EBS key by default (`NodeVolumeKmsKeyArn` switches them to a CMK once the Auto Scaling
  service-linked role is in its key policy).
* **SEC 9 (data in transit):** TLS on the API server and kubelets; ALB TLS 1.3 policy when a
  certificate is annotated; the Pod Identity token exchange happens on the node.
* **SEC 10 (incident response):** revoke a workload by deleting its Pod Identity association; isolate
  a pod with a NetworkPolicy; the audit log answers "who did that".

### Reliability

* **REL 1 (quotas):** EC2 vCPU quotas (on-demand and Spot are separate) cap Karpenter; subnet IP
  space caps pods (hence /20 subnets and prefix delegation); `NodePool.limits` caps spend.
* **REL 2 (topology):** control plane in three AZs (AWS); node group minimum one node per AZ; Karpenter
  spreads by zone when pods ask for it (`topologySpreadConstraints`).
* **REL 6 (monitoring):** failed nodes, saturation, restarts, pending pods, API server 5xx/latency,
  etcd size, with a composite alarm for paging.
* **REL 7 (adapt to demand):** HPA scales pods on CPU; Karpenter scales nodes to fit them and
  consolidates afterwards; the managed node group has a `MaxSize` as a safety net.
* **REL 8 (change):** PDBs on the sample app and coredns; rolling node group updates; Karpenter
  disruption budgets; `expireAfter: 720h` rolls nodes onto fresh AMIs continuously instead of in
  one big event.
* **REL 10/REL 11 (fault isolation and component failure):** zone-spread pods survive an AZ loss;
  Karpenter replaces Spot nodes on the two-minute warning (interruption queue); coredns runs two
  replicas in different zones; zonal shift (prod) moves ALB traffic away from an impaired AZ.
* **REL 13 (DR):** clusters are Regional and stateless by design here; recreate in another Region
  from the same templates and GitOps repository; state lives in AWS data services (see
  [DR: pilot light](../13-dr-pilot-light/)).

### Performance Efficiency

* **PERF 2 (compute):** Graviton nodes (~40% better price-performance); Karpenter picks the cheapest
  size that fits actual requests instead of a fixed shape; prefix delegation raises pod density.
* **PERF 3 (data):** gp3 volumes with a 3,000 IOPS baseline; `WaitForFirstConsumer` binding keeps
  volume and pod in the same AZ.
* **PERF 4 (networking):** pods have VPC IPs (no overlay encapsulation); the ALB targets pods
  directly; network policy is enforced in eBPF by the VPC CNI agent.
* **PERF 5 (process):** Container Insights `reserved_capacity` vs `utilization` widgets show
  over-requesting; `kubectl top` works through metrics-server.

### Cost Optimization

* **COST 5/COST 6 (selection and sizing):** t4g.medium nodes in dev, m7g.large in prod; Spot node
  group and Spot-capable NodePool; consolidation removes idle nodes within a minute.
* **COST 7 (pricing models):** Compute Savings Plans cover the on-demand baseline (system node group);
  Spot covers elastic capacity; `STANDARD` support in dev avoids extended-support fees.
* **COST 3 (monitoring):** `NodePool.limits`, `ResourceQuota` per namespace and tags per node
  (`Project`, `Pattern`) keep spend visible and bounded; Kubecost or CloudWatch Container Insights
  cost views split by namespace.
* **COST 4 (decommission):** dev clusters are a `destroy` away; Karpenter empties nodes on its own.

### Sustainability

* **SUS 2/SUS 5 (align to demand, hardware):** Karpenter consolidation keeps utilisation high;
  Graviton nodes use up to 60% less energy per unit of work (AWS figures); Spot uses otherwise idle
  capacity.

## Failure modes and resilience

| Failure | Blast radius | Detection | Mitigation (built in) |
|---|---|---|---|
| Node NotReady (kubelet crash, disk pressure, hardware) | Pods on that node (1/N of each spread app) | `eks-failed-nodes`, `eks-node-disk-high` | Pods rescheduled elsewhere; managed node group replaces the node; PDBs unaffected (involuntary) |
| Spot interruption | Pods on that node, 2-minute warning | Karpenter interruption queue, `RunningTaskCount` dips | Karpenter cordons, drains and launches a replacement before termination; PDB and spread limit impact |
| Whole AZ unavailable | 1/2 (dev) or 1/3 (prod) of nodes | Failed nodes, pending pods, ALB target health | Zone-spread pods keep serving; Karpenter launches in healthy AZs; zonal shift (prod) steers ALB traffic; per-AZ NAT in prod |
| Bad Deployment (crash loop, failing probes) | The new ReplicaSet only | `eks-container-restarts`, `kubectl rollout status` | `maxUnavailable: 0` keeps old pods until new ones are Ready; `kubectl rollout undo` |
| Pods Pending for a long time | New capacity not arriving | `eks-pending-pods` | Karpenter logs explain (quota, no offering, subnet IPs); raise `NodePool.limits` or quotas; node group `MaxSize` |
| Control plane upgrade | None (AWS rolls API servers) | `KubernetesVersion` change in the stack | Nodes and add-ons keep working one minor behind; upgrade them next |
| Node group AMI roll-out | 33% of nodes at a time | Node group update events | Drains respect PDBs; `maxUnavailable: 0` Deployments stay at capacity |
| Runaway controller floods etcd | API latency, then read-only cluster at 8 GiB | `eks-etcd-size`, `eks-apiserver-latency` | Alarm at 6 GiB; delete the objects; ResourceQuota on pods per namespace |
| Compromised pod | Its service account's IAM role only | Audit log, GuardDuty EKS protection (account level) | Pod Identity scoping; NetworkPolicy blocks IMDS and lateral movement; delete the association to revoke |
| Add-on incompatibility after upgrade | Networking or DNS degraded | coredns/vpc-cni pods CrashLooping, `eks-container-restarts` | Managed add-ons pick compatible default versions; `ResolveConflicts: OVERWRITE`; roll back the version |
| Regional outage | Full outage | Everything alarms | Recreate from templates + GitOps in another Region (DR patterns 12-15) |

Recovery objectives as shipped: **RTO ≈ 1-2 minutes** for pod or node loss (rescheduling, Karpenter
launch), **RTO ≈ 0** for AZ loss with zone-spread apps, **RPO** depends on the data services the
workloads use (the cluster itself holds no business state beyond Secrets and PVCs, which are backed
by EBS snapshots if you enable them).

## Scaling and performance

* **Pods.** The HPA scales the sample app between 3 and 20 replicas on 60% CPU; add custom or external
  metrics (SQS depth, requests per second from the ALB through the CloudWatch adapter or KEDA) for
  I/O-bound services. Requests must be realistic: the HPA, the scheduler and Karpenter all reason
  from them.
* **Nodes: Karpenter vs Cluster Autoscaler.** The Cluster Autoscaler grows and shrinks *node groups*
  of one instance shape and waits for the ASG to act; Karpenter launches exactly what pending pods
  need from hundreds of instance types in about a minute, prefers Spot when allowed, and
  consolidates continuously. Keep the managed node group small for system components (it exists
  before Karpenter does) and let Karpenter run applications.
* **Pod density and IPs.** With prefix delegation an m7g.large runs up to 110 pods; without it, 29.
  Subnets are /20 for that reason. If IPs get scarce, add a secondary CIDR (100.64.0.0/16) for pods.
* **Node sizing.** Fewer, larger nodes waste less on DaemonSets and kubelet overhead but concentrate
  blast radius; the NodePool allows 2-16 vCPU and lets Karpenter choose per workload.
* **Control plane.** EKS scales API servers with load; watch `apiserver_request_duration_seconds`
  and `apiserver_request_total_429` for clients that list too much. Use informers/watches, not polling.
* **Upgrade strategy.** One minor at a time, in this order: (1) check deprecated APIs (`pluto`,
  `kubent`), (2) control plane (`KubernetesVersion` in layer 10; ~10 minutes, no workload impact),
  (3) add-ons (redeploy layers 10/20, EKS picks compatible defaults), (4) managed node group (rolls
  with `MaxUnavailablePercentage: 33`, honouring PDBs), (5) Karpenter nodes drift to the new AMI on
  their own, (6) Helm charts. Test in a `staging` stack first; the templates make one cheap.
* **Load testing.** `hey -z 5m -c 200 http://<alb>/` and watch the HPA add pods, Karpenter add nodes
  (`kubectl get nodeclaims -w`), and p99 on the ALB stay flat.

## Security controls

| Layer | Control |
|---|---|
| Cluster access | IAM authentication only; `API_AND_CONFIG_MAP` mode with access entries; cluster-admin for the creator and `AdminRoleArn`; public endpoint restricted to `PublicAccessCidrs`; private endpoint for the VPC; audit + authenticator logs |
| Control plane data | Kubernetes Secrets envelope-encrypted with the pattern's CMK (rotation on); etcd encrypted at rest by AWS |
| Nodes | Private subnets, no public IPs, IMDSv2 required (hop limit 2, see the launch template comment), encrypted gp3 root, SSM Session Manager (no SSH), least-privilege node role (`AmazonEC2ContainerRegistryPullOnly`), AL2023 EKS-optimised AMI |
| Workload identity | Pod Identity associations per namespace/service account; roles trust only this cluster ARN; application roles scoped to one bucket/table/queue; controller roles conditioned on the tags they create |
| Pod security | Pod Security Admission `restricted` on the app namespace; sample Deployment runs non-root, read-only root filesystem, no capabilities, seccomp RuntimeDefault, resource limits; ResourceQuota and LimitRange |
| Network | NetworkPolicy default deny with explicit allows; IMDS (169.254.169.254) blocked for pods; security groups for the ALB created by the controller; flow logs |
| Ingress | ALB with TLS 1.3 policy and WAF annotations ready; only the ALB is internet-facing |
| Storage | StorageClass encrypts every PVC with the CMK; EBS CSI role may only use that key |
| Audit | Control plane logs (30/365 days), Fluent Bit container logs, flow logs, CloudTrail |

Not included, deliberately: GuardDuty EKS Protection and runtime monitoring, Amazon Inspector for
images, Security Hub (see [security baseline](../20-security-baseline/)); a policy engine
(Kyverno/Gatekeeper) for organisation-wide rules; a service mesh for mTLS; private-only API endpoint
(set `EndpointPublicAccess: false` once you have VPN or a bastion); interface endpoints for ECR,
STS, EC2 and CloudWatch to remove the NAT dependency (copy from [pattern 03](../03-microservices-ecs-fargate/)).

## Cost model

Indicative monthly cost in `us-east-1`, on-demand pricing, excluding application nodes launched by
Karpenter and data transfer out. Use the [AWS Pricing Calculator](https://calculator.aws/) for your
numbers.

| Component | dev (as shipped) | prod (as shipped) | Notes |
|---|---|---|---|
| EKS control plane | ≈ 73 | ≈ 73 (≈ 438 in extended support) | USD 0.10/hour; USD 0.60/hour once a version leaves standard support |
| Managed node group | 2 x t4g.medium ≈ 49 | 3 x m7g.large ≈ 179 | System capacity; Savings Plans cut ~30% |
| Spot node group | 0 (disabled) | 1-10 x m7g.large Spot ≈ 25-250 | Prod parameters enable it with desired 1 |
| Karpenter application nodes | Depends on workload | Depends on workload | Consolidation keeps utilisation high; NodePool limit 200 vCPU |
| EBS node volumes | 2 x 50 GB gp3 ≈ 8 | 3 x 100 GB gp3 ≈ 24 | Plus PVCs |
| NAT gateways | 1 x ≈ 33 + data | 3 x ≈ 100 + data | Add interface endpoints when image pulls dominate |
| ALB (from the Ingress) | ≈ 20 + LCUs | ≈ 25 + LCUs | Shared by every Ingress in the group |
| CloudWatch (Container Insights enhanced, logs, 10 alarms, dashboard) | ≈ 30 | ≈ 100-150 | Enhanced observability is billed per observation and grows with pod count |
| KMS, SNS, SQS, S3 | ≈ 3 | ≈ 3 | |
| **Total** | **≈ USD 200-220** | **≈ USD 550-800 before application nodes** | |

Cost levers, from cheapest to hardest:

1. Keep dev on `STANDARD` support and upgrade on time: extended support is six times the control
   plane fee.
2. Destroy dev clusters at night or run one shared dev cluster with namespaces and quotas.
3. Let Karpenter use Spot for stateless workloads (`karpenter.sh/capacity-type: spot` in the
   NodePool, PDBs in place) and consolidate aggressively.
4. Savings Plans for the managed node group baseline.
5. Right-size requests: over-requested CPU is the most common Kubernetes cost leak; compare
   `node_cpu_reserved_capacity` with `node_cpu_utilization` on the dashboard.
6. Swap the CloudWatch observability add-on for Amazon Managed Prometheus at scale if per-observation
   pricing dominates.

## Observability

**Metrics that matter**

| Layer | Metric (namespace) | Healthy looks like | Alarm in layer 40 |
|---|---|---|---|
| Control plane | `apiserver_request_total_5XX` (AWS/EKS) | 0 | > 10/min for 3 of 5 min |
| Control plane | `apiserver_request_duration_seconds` avg (AWS/EKS) | < 100 ms | > 1 s (parameter) for 15 min |
| Control plane | `scheduler_pending_pods` (AWS/EKS) | 0 after a minute | > 0 for 15 min |
| Control plane | `apiserver_storage_size_bytes` (AWS/EKS) | < 2 GiB | > 6 GiB |
| Nodes | `cluster_failed_node_count` (ContainerInsights) | 0 | > 0 for 5 min |
| Nodes | `node_cpu_utilization`, `node_memory_utilization`, `node_filesystem_utilization` | 40-70% / < 80% / < 70% | > 80% (parameters) for 15 min; disk > 80% |
| Workloads | `pod_number_of_container_restarts` | 0 | > 5 (prod) / 20 (dev) in 10 min |
| Workloads | `pod_cpu_utilization_over_pod_limit` | < 70% | > 90% for 15 min |
| Ingress | `AWS/ApplicationELB` 5xx, p99, unhealthy targets on the controller's ALB | ~0, < 500 ms, 0 | Add per Ingress (see pattern 03 layer 40) |

**Composite alarm.** `<project>-<env>-CLUSTER-UNHEALTHY` = failed nodes OR API server 5xx OR
pending pods. Page on this one for platform problems; application alarms belong to the ALB/HPA layer.

**Logs.** `/aws/eks/<cluster>/cluster` (audit, authenticator, API, scheduler, controller manager),
`/aws/containerinsights/<cluster>/application` (container stdout/stderr, one stream per pod),
`/dataplane` (kubelet, containerd, CNI), `/host` (dmesg, secure), `/performance` (EMF records behind
the metrics), `/<project>/<env>/vpc/flow-logs`.

Useful Logs Insights queries:

```
# Audit: who deleted what in the last 24 hours (log group /aws/eks/<cluster>/cluster)
fields @timestamp, user.username, verb, objectRef.namespace, objectRef.resource, objectRef.name
| filter @logStream like /kube-apiserver-audit/ and verb = "delete"
| sort @timestamp desc | limit 50

# Application logs: 5xx from the sample app (log group /aws/containerinsights/<cluster>/application)
fields @timestamp, kubernetes.pod_name, log
| filter kubernetes.namespace_name = "app" and log like /"status":5/
| sort @timestamp desc | limit 50
```

**Traces.** Not included. Add the AWS Distro for OpenTelemetry (ADOT) add-on or the CloudWatch
agent's Application Signals for automatic service maps; see
[observability stack](../21-observability-stack/).

**Dashboard.** `<project>-<env>-eks`: API server requests/5xx/429, latency and etcd size, scheduler
pending pods; node count and failed nodes, node CPU/memory/disk, reserved vs allocatable; running
pods and restarts, pods over CPU/memory limits; a runbook widget with the `kubectl` commands.

## Deployment

Prerequisites:

* AWS CLI v2, `kubectl` (matching the cluster minor), `helm` 3.
* Permissions to create the resources (admin in a sandbox). The identity that deploys layer 10
  becomes cluster-admin; pass your operators' role as `AdminRoleArn`.
* A Region with three AZs for `prod`. The Region's default EC2 vCPU quota (usually 5-32 for new
  accounts) caps nodes; request more before a load test.

Stack order and what each layer creates:

| Layer | Stack suffix | Creates | Typical time |
|---|---|---|---|
| `00-network.yaml` | `-00-network` | VPC, /20 subnets with EKS/Karpenter tags, NAT, S3 endpoint, flow logs | 3-4 min |
| `10-cluster.yaml` | `-10-cluster` | KMS key, SNS topic, cluster role, control plane SG and log group, EKS cluster, access entry, OIDC provider, vpc-cni / kube-proxy / pod-identity-agent add-ons | 12-15 min |
| `20-nodes.yaml` | `-20-nodes` | Node role, launch template, managed node group (+ Spot group, Fargate profile), Container Insights log groups, coredns / metrics-server / observability add-ons | 6-10 min |
| `30-workload-identity.yaml` | `-30-workload-identity` | Roles and Pod Identity associations (ALB controller, external-dns, sample app), EBS CSI add-on bound to its role, Karpenter role + interruption queue + EventBridge rules, sample data bucket | 3-4 min |
| `40-observability.yaml` | `-40-observability` | 10 alarms, composite alarm, dashboard | 2 min |

Deploy dev with defaults:

```bash
export AWS_REGION=us-east-1
scripts/deploy-pattern.sh patterns/05-containers-eks dev
# or: make deploy PATTERN=patterns/05-containers-eks ENV=dev
aws eks update-kubeconfig --region $AWS_REGION --name app-patterns-dev
kubectl get nodes -o wide                      # 2 Ready arm64 nodes
kubectl get pods -n kube-system                # coredns, aws-node, kube-proxy, eks-pod-identity-agent, ebs-csi-*, metrics-server, cloudwatch-agent, fluent-bit
```

Install the in-cluster controllers (details and values in `kubernetes/helm-values.md`):

```bash
# AWS Load Balancer Controller, Karpenter (+ tag the cluster security group), external-dns
sed -n '/^## AWS Load Balancer Controller/,/^## EBS CSI/p' patterns/05-containers-eks/kubernetes/helm-values.md
```

Deploy the sample workload:

```bash
cd patterns/05-containers-eks/kubernetes
# Fill in placeholders: KMS key id (10-storageclass), bucket name and Region (20-deployment),
# VpcCidr (70-network-policy), node role name / cluster name / key id (80-karpenter-nodepool).
kubectl apply -f 00-namespace.yaml -f 10-storageclass.yaml -f 20-deployment.yaml -f 30-service.yaml \
  -f 40-ingress.yaml -f 50-hpa.yaml -f 60-pdb.yaml -f 70-network-policy.yaml
kubectl apply -f 80-karpenter-nodepool.yaml     # after the Karpenter Helm install
kubectl -n app rollout status deployment/sample-app
kubectl -n app get ingress sample-app           # ADDRESS is the ALB hostname after ~2 minutes
```

Deploy prod (edit `parameters/prod/*.json`: alarm e-mail, allowed CIDRs, admin role, hosted zone):

```bash
scripts/deploy-pattern.sh patterns/05-containers-eks prod
```

Notes:

* `PublicAccessCidrs` defaults to `0.0.0.0/0` so the lab works from anywhere; the API is still
  IAM-authenticated. Restrict it (the prod file uses a placeholder range) or disable public access
  once you have private connectivity.
* coredns, metrics-server and the observability add-on live in layer 20 rather than 10 because they
  are Deployments: without nodes they never become `ACTIVE` and the stack would wait on them.
* Karpenter's reference IAM policy keys on the `kubernetes.io/cluster/<name>` tag; that requires an
  intrinsic function as a policy map key, which `cfn-lint` rejects, so layer 30 uses the equivalent
  `eks:eks-cluster-name` tag Karpenter applies to everything it creates.
* Two patterns deployed with the same `PROJECT_NAME` in the same account and Region collide on
  export names. Use a different `PROJECT_NAME` per pattern.

## Validation

Functional:

```bash
STACK=app-patterns-dev-containers-eks
ALB=$(kubectl -n app get ingress sample-app -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')
curl -s "http://$ALB/"                              # {"service":"sample-app","path":"/","pod":"sample-app-..."}
for i in 1 2 3 4 5 6; do curl -s "http://$ALB/" | grep -o 'sample-app-[a-z0-9-]*'; done   # pods rotate
kubectl -n app get pods -o wide                     # 3 pods, 3 different nodes / zones

# Pod Identity: the pod reads the bucket with its own role, never the node role
BUCKET=$(aws cloudformation describe-stacks --stack-name $STACK-30-workload-identity \
  --query "Stacks[0].Outputs[?OutputKey=='AppDataBucketName'].OutputValue" --output text)
echo hello > /tmp/hello.txt && aws s3 cp /tmp/hello.txt "s3://$BUCKET/hello.txt"
kubectl -n app run awscli --rm -it --restart=Never --image=public.ecr.aws/aws-cli/aws-cli:latest \
  --overrides='{"spec":{"serviceAccountName":"sample-app","securityContext":{"runAsNonRoot":true,"runAsUser":1000,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"awscli","image":"public.ecr.aws/aws-cli/aws-cli:latest","args":["s3","ls","s3://'$BUCKET'/"],"securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}}}]}}'
# -> hello.txt listed. Try the same with a bucket the role cannot read -> AccessDenied.

# Network policy: IMDS is unreachable from the app namespace, the API is reachable
kubectl -n app exec deploy/sample-app -- sh -c 'wget -qO- --timeout=3 http://169.254.169.254/latest/meta-data/ || echo "IMDS blocked"'

# Pod Security Admission: a privileged pod is rejected
kubectl -n app run bad --image=public.ecr.aws/nginx/nginx-unprivileged:1.28-alpine --privileged   # Error: violates PodSecurity "restricted"
```

Resilience (game day; do these in dev first):

```bash
# 1. Kill a pod: the ReplicaSet replaces it in seconds; the ALB never routes to it (readiness gate).
kubectl -n app delete pod -l app.kubernetes.io/name=sample-app --field-selector=status.phase=Running --wait=false | head -1
watch -n 2 "curl -s -o /dev/null -w '%{http_code}\n' http://$ALB/"

# 2. Drain a node: the PDB allows one eviction at a time; pods land on the other node(s).
NODE=$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
kubectl drain $NODE --ignore-daemonsets --delete-emptydir-data --timeout=120s
kubectl -n app get pods -o wide; kubectl uncordon $NODE

# 3. Scale beyond the node group: 30 replicas make pods Pending; Karpenter launches nodes in ~1 min.
kubectl -n app scale deployment/sample-app --replicas=30
kubectl get nodeclaims -w                    # new arm64 nodes appear; eks-pending-pods clears before 15 min
kubectl -n app scale deployment/sample-app --replicas=3   # consolidation removes the extra nodes

# 4. Break a probe: the pod is restarted, restarts show up in the eks-container-restarts alarm.
kubectl -n app exec deploy/sample-app -- sh -c 'kill 1'

# 5. Load: the HPA adds pods within a minute; watch requests vs CPU on the dashboard.
hey -z 5m -c 200 "http://$ALB/"              # https://github.com/rakyll/hey
kubectl -n app get hpa -w
```

Expected: tests 1 and 2 never return a non-200 (spread + PDB + readiness); test 3 raises
`eks-pending-pods` only if Karpenter is not installed; test 5 shows the HPA at 6-10 replicas and one or
two extra Karpenter nodes, removed a few minutes after the load stops.

## Cleanup

```bash
# Delete Kubernetes objects that own AWS resources first (ALB, volumes, Karpenter nodes), or they leak.
kubectl delete -f patterns/05-containers-eks/kubernetes/40-ingress.yaml
kubectl delete -f patterns/05-containers-eks/kubernetes/80-karpenter-nodepool.yaml   # terminates Karpenter nodes
helm uninstall -n kube-system karpenter aws-load-balancer-controller external-dns
aws s3 rm s3://app-patterns-dev-app-data-<account>-<region> --recursive
scripts/destroy-pattern.sh patterns/05-containers-eks dev
```

In prod the KMS key (30-day pending deletion) and the data bucket are retained by design.

## Variations and related patterns

* **EKS Auto Mode:** AWS runs Karpenter, the Load Balancer Controller, the EBS CSI driver and
  coredns for you and manages the nodes; set `ComputeConfig`, `KubernetesNetworkConfig.ElasticLoadBalancing`
  and `StorageConfig` on the cluster and drop layers 20/30's controller pieces. More cost per node,
  far less to operate.
* **Private-only cluster:** `EndpointPublicAccess: false`, interface endpoints for ECR, STS, EC2,
  ELB, CloudWatch and SSM, and a CI runner or bastion in the VPC; see
  [hybrid connectivity](../19-hybrid-connectivity/) for VPN access.
* **GitOps:** install Argo CD or Flux and point it at a repository containing `kubernetes/`; the
  templates stay the platform contract, Git becomes the workload contract. See
  [CI/CD pipeline](../23-ci-cd-pipeline/).
* **Service mesh:** Istio or Cilium for mTLS, retries and traffic shifting between services;
  VPC Lattice for cross-cluster/cross-VPC service networking.
* **Stateful workloads:** EBS-backed StatefulSets with the encrypted StorageClass, or Amazon RDS/
  Aurora reached through Pod Identity (see the data layer of [pattern 03](../03-microservices-ecs-fargate/)).
* **Multi-cluster and cells:** one cluster per environment or per cell with the same templates;
  see [cell-based architecture](../16-cell-based-architecture/).
* **ECS instead:** the same services on ECS Fargate without Kubernetes in
  [microservices on ECS Fargate](../03-microservices-ecs-fargate/).

## Real-world examples

* **Software companies / SaaS:** dozens of product teams deploying Helm charts through GitOps to a
  handful of clusters; Karpenter on Spot for stateless tiers, PDBs and spread for the 99.9% SLA.
* **Financial services:** Kubernetes as the standard runtime across on-premises and AWS; audit logs,
  KMS-encrypted secrets, restricted Pod Security and per-service IAM roles are the controls the
  regulator reviews.
* **Machine learning platforms:** Kubeflow/Ray operators on EKS; GPU NodePools (p5/g6) alongside
  Graviton CPU pools; Karpenter provisions expensive nodes only while training jobs are Pending.
* **Media and gaming:** game servers or transcoders in Kubernetes with aggressive Spot use and
  interruption handling; HPA on custom metrics.
* **Retail:** microservices migrated from a data centre Kubernetes with no manifest changes; the
  Load Balancer Controller replaced the on-premises ingress, Pod Identity replaced static keys.

## References

* [Amazon EKS user guide](https://docs.aws.amazon.com/eks/latest/userguide/what-is-eks.html)
* [Amazon EKS best practices guide](https://docs.aws.amazon.com/eks/latest/best-practices/introduction.html)
* [EKS cluster access management and access entries](https://docs.aws.amazon.com/eks/latest/userguide/access-entries.html)
* [EKS Pod Identity](https://docs.aws.amazon.com/eks/latest/userguide/pod-identities.html)
* [EKS managed node groups and launch templates](https://docs.aws.amazon.com/eks/latest/userguide/launch-templates.html)
* [EKS add-ons](https://docs.aws.amazon.com/eks/latest/userguide/eks-add-ons.html)
* [EKS Kubernetes version lifecycle and extended support](https://docs.aws.amazon.com/eks/latest/userguide/kubernetes-versions.html)
* [Updating an EKS cluster Kubernetes version](https://docs.aws.amazon.com/eks/latest/userguide/update-cluster.html)
* [EKS control plane monitoring metrics in CloudWatch](https://docs.aws.amazon.com/eks/latest/userguide/cloudwatch.html)
* [Container Insights for Amazon EKS](https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/Container-Insights-metrics-EKS.html)
* [Amazon VPC CNI: prefix delegation](https://docs.aws.amazon.com/eks/latest/userguide/cni-increase-ip-addresses.html)
* [Amazon VPC CNI network policies](https://docs.aws.amazon.com/eks/latest/userguide/cni-network-policy.html)
* [AWS Load Balancer Controller documentation](https://kubernetes-sigs.github.io/aws-load-balancer-controller/latest/)
* [Karpenter documentation](https://karpenter.sh/docs/)
* [external-dns for AWS Route 53](https://kubernetes-sigs.github.io/external-dns/latest/docs/tutorials/aws/)
* [Amazon EBS CSI driver](https://docs.aws.amazon.com/eks/latest/userguide/ebs-csi.html)
* [Kubernetes Pod Security Standards](https://kubernetes.io/docs/concepts/security/pod-security-standards/)
* [Kubernetes topology spread constraints](https://kubernetes.io/docs/concepts/scheduling-eviction/topology-spread-constraints/)
* [Kubernetes PodDisruptionBudgets](https://kubernetes.io/docs/tasks/run-application/configure-pdb/)
* [Route 53 ARC zonal shift for EKS](https://docs.aws.amazon.com/eks/latest/userguide/zone-shift.html)
