# Helm-installed components

CloudFormation manages what AWS owns (cluster, nodes, IAM, add-ons). The controllers below run
*inside* the cluster and are versioned, upgraded and rolled back with Helm, the way their maintainers
publish and test them. Every IAM role they need is created by `cloudformation/30-workload-identity.yaml`
and bound to the service account through EKS Pod Identity, so no chart needs a role ARN annotation.

Set these once:

```bash
export CLUSTER=app-patterns-dev            # ${PROJECT_NAME}-${ENV}
export AWS_REGION=us-east-1
export ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
aws eks update-kubeconfig --region $AWS_REGION --name $CLUSTER
```

## AWS Load Balancer Controller

Turns `Ingress` objects into ALBs and `Service type=LoadBalancer` into NLBs.

```bash
helm repo add eks https://aws.github.io/eks-charts && helm repo update
helm upgrade --install aws-load-balancer-controller eks/aws-load-balancer-controller \
  --namespace kube-system \
  --set clusterName=$CLUSTER \
  --set region=$AWS_REGION \
  --set vpcId=$(aws eks describe-cluster --name $CLUSTER --query cluster.resourcesVpcConfig.vpcId --output text) \
  --set serviceAccount.name=aws-load-balancer-controller \
  --set replicaCount=2 \
  --set enableShield=false --set enableWaf=false --set enableWafv2=true \
  --set 'nodeSelector.kubernetes\.io/arch=arm64'
```

The service account name must match the `PodIdentityAssociation` (`kube-system/aws-load-balancer-controller`).
`vpcId` and `region` are passed explicitly because the controller cannot query IMDS when the hop
limit is 1 or a NetworkPolicy blocks it.

## Karpenter

Why Karpenter and not the Cluster Autoscaler: Karpenter talks to EC2 directly. When pods are
Pending it computes the cheapest instance type(s) that fit them (across families, sizes, on-demand
and Spot) and launches them in about a minute; when nodes are under-used it consolidates them. The
Cluster Autoscaler can only grow or shrink pre-defined node groups of one instance shape. Karpenter
is installed with Helm rather than CloudFormation because it is a Kubernetes controller with CRDs
(`NodePool`, `EC2NodeClass`) whose lifecycle follows Kubernetes releases, not AWS API releases; the
AWS-side prerequisites (controller role, interruption queue, EventBridge rules) *are* CloudFormation
(layer 30).

```bash
# Tag the EKS-managed cluster security group so EC2NodeClass can discover it (once per cluster):
CLUSTER_SG=$(aws eks describe-cluster --name $CLUSTER --query cluster.resourcesVpcConfig.clusterSecurityGroupId --output text)
aws ec2 create-tags --resources $CLUSTER_SG --tags Key=karpenter.sh/discovery,Value=$CLUSTER

export KARPENTER_VERSION=1.3.3        # https://github.com/aws/karpenter-provider-aws/releases
helm upgrade --install karpenter oci://public.ecr.aws/karpenter/karpenter --version $KARPENTER_VERSION \
  --namespace kube-system \
  --set settings.clusterName=$CLUSTER \
  --set settings.interruptionQueue=$CLUSTER-karpenter-interruptions \
  --set controller.resources.requests.cpu=500m --set controller.resources.requests.memory=512Mi \
  --set controller.resources.limits.memory=512Mi \
  --set replicas=2 \
  --set 'nodeSelector.role=system'      # keep the controller on the managed node group, not on its own nodes
```

Then fill in the placeholders in `80-karpenter-nodepool.yaml` and apply it. Karpenter nodes use the
node role from layer 20 (`NodeRoleName` output); its EKS access entry already exists because the
managed node group uses the same role.

## external-dns

Creates Route 53 records for Ingress/Service hostnames (`external-dns.alpha.kubernetes.io/hostname`).

```bash
helm repo add external-dns https://kubernetes-sigs.github.io/external-dns/ && helm repo update
helm upgrade --install external-dns external-dns/external-dns \
  --namespace kube-system \
  --set provider.name=aws \
  --set serviceAccount.name=external-dns \
  --set policy=upsert-only \
  --set txtOwnerId=$CLUSTER \
  --set 'domainFilters[0]=example.com' \
  --set 'extraArgs[0]=--aws-zone-type=public' \
  --set env[0].name=AWS_REGION --set env[0].value=$AWS_REGION
```

`policy=upsert-only` means external-dns never deletes records it did not create in this run; switch
to `sync` once you trust it. `txtOwnerId` writes ownership TXT records so two clusters never fight
over the same zone.

## EBS CSI driver

Not Helm: it is installed as an EKS managed add-on by layer 30 with `PodIdentityAssociations`, so
the driver's service account (`kube-system/ebs-csi-controller-sa`) is bound to its role at install
time. Apply `10-storageclass.yaml` (after replacing the key ARN) to get an encrypted gp3 default class.

## Upgrading

Order for a Kubernetes minor version upgrade: (1) read the EKS release notes and run `kubectl
convert`/pluto for deprecated APIs, (2) update `KubernetesVersion` in layer 10 (control plane,
~10 min, no data plane impact), (3) redeploy layers 10 and 20 so managed add-ons pick their default
version for the new release and the node group rolls (`MaxUnavailablePercentage: 33`, PDBs respected),
(4) Karpenter nodes roll on their own through `expireAfter`/drift, (5) `helm upgrade` the controllers to
versions that support the new minor. One minor at a time; EKS does not skip versions.
