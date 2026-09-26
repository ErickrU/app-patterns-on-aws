# Decision guide: compute on AWS

`Related patterns: 01, 02, 03, 05, 07, 09, 23` · `Related pillars: Performance Efficiency, Cost Optimization, Operational Excellence`

This guide compares the ways to run application code on AWS (EC2, ECS and EKS with or without
Fargate, Lambda, App Runner, Batch), explains how the cost of each one behaves as traffic changes,
and tells you when to move from one to another. It also covers two concepts newcomers ask about most:
containers versus virtual machines, and Lambda cold starts.

## 1. The options in one paragraph each

**Amazon EC2** gives you virtual machines: you pick the operating system, install the runtime, run the
process, and own patching, scaling policies and the AMI. Maximum control, maximum responsibility. Use
it when you need a specific kernel, agent, GPU, licence, long-lived connection or a runtime that is
awkward elsewhere. The [three-tier web app](../../patterns/01-three-tier-web-app/) is the EC2
reference.

**Amazon ECS** is the AWS-native container orchestrator: you describe a task (one or more containers,
CPU, memory, ports, IAM role) and a service (how many copies, behind which load balancer, how to
deploy). With the **Fargate** launch type there are no hosts to manage; with the EC2 launch type you
manage the cluster instances yourself. ECS has a smaller learning curve than Kubernetes and integrates
directly with IAM, ALB, CloudWatch and CodeDeploy. See
[microservices on ECS Fargate](../../patterns/03-microservices-ecs-fargate/).

**Amazon EKS** is managed Kubernetes: AWS runs the control plane, you run the nodes (or use Fargate
profiles, or let Karpenter provision nodes). Choose it when the team already knows Kubernetes, needs
the ecosystem (Helm charts, operators, service meshes, GitOps tooling), or must stay portable across
clouds. It is the most powerful and the most operationally demanding option. See
[containers on EKS](../../patterns/05-containers-eks/).

**AWS Lambda** runs functions in response to events (HTTP through API Gateway or a function URL, a
queue message, an S3 object, a schedule) and bills per millisecond of execution and per request. It
scales from zero to thousands of concurrent executions without configuration. The constraints are a
15-minute maximum duration, 10 GB memory, a package or image size limit, and cold starts. See
[serverless web app](../../patterns/02-serverless-web-app/).

**AWS App Runner** takes a container image or a source repository and gives you a running HTTPS web
service with automatic scaling, load balancing, TLS and deployments, with almost nothing to configure.
It sits between Lambda and ECS: containers without an orchestrator to learn. Good for small teams,
internal tools and APIs with modest requirements; limited when you need custom networking, sidecars,
GPUs or fine-grained deployment control.

**AWS Batch** schedules batch jobs (containers on ECS, EKS or Fargate) with job queues, priorities,
dependencies, array jobs and automatic use of Spot capacity. Use it for anything that is "run this
work to completion" rather than "serve this request": rendering, simulations, ETL steps, nightly
recalculations. See [batch processing](../../patterns/09-batch-processing/).

## 2. Comparison table

| Dimension | EC2 | ECS on Fargate | ECS on EC2 | EKS | Lambda | App Runner | Batch |
|---|---|---|---|---|---|---|---|
| Unit of deployment | AMI + instance | Task (container image) | Task | Pod | Function (zip or image) | Container image or source | Job (container) |
| What you manage | OS, runtime, agents, scaling, patching | Task definition, service, scaling | Above plus the instances | Manifests, add-ons, node upgrades (or Fargate/Karpenter) | Code and configuration | Almost nothing | Job definitions and queues |
| Scaling granularity | Instance (minutes) | Task (about 30-60 s) | Task, then instance | Pod, then node | Request (ms) | Instance (container) | Job |
| Scale to zero | No (min 1-2 instances) | Yes (0 tasks) | No | Yes with Karpenter/Fargate | Yes | Pauses (small idle charge) | Yes |
| Max run time per unit | Unlimited | Unlimited | Unlimited | Unlimited | 15 min | Unlimited | Unlimited |
| Startup latency | 1-5 min (boot + app) | 30-90 s (pull + start) | 10-60 s if capacity exists | 10-60 s pod, minutes for a node | 100 ms to a few seconds (cold start) | 30-90 s | Seconds to minutes |
| Networking | Full VPC control, ENIs | awsvpc mode: ENI per task | bridge or awsvpc | VPC CNI, network policies | VPC optional (adds ENI) | Public or VPC connector | Inherits from compute environment |
| GPU / specialised hardware | Yes, all families | No GPU (limited) | Yes | Yes | No | No | Yes (via EC2) |
| Persistent local state | Yes (EBS, instance store) | Ephemeral (20-200 GB), EFS mounts | Yes | Yes (EBS CSI, EFS) | Ephemeral /tmp up to 10 GB, EFS | Ephemeral | Ephemeral or EBS |
| Pricing basis | Per second of instance | Per vCPU-second and GB-second of task | Per instance | Per instance plus control plane per hour | Per request plus GB-second | Per vCPU and GB active; memory-only when idle | Compute you use, no extra charge |
| Best fit | Full control, legacy, licences, GPU | Microservices without host management | Cost-optimised container fleets, GPUs, daemons | Kubernetes teams, portability, large platforms | Event-driven, spiky, glue, APIs with low to medium volume | Simple web services, small teams | Run-to-completion work |
| Pattern | [01](../../patterns/01-three-tier-web-app/) | [03](../../patterns/03-microservices-ecs-fargate/) | [22](../../patterns/22-cost-optimization/) | [05](../../patterns/05-containers-eks/) | [02](../../patterns/02-serverless-web-app/), [07](../../patterns/07-queue-based-load-leveling/) | - | [09](../../patterns/09-batch-processing/) |

## 3. Container versus virtual machine

A **virtual machine** emulates a full computer: it has its own kernel, boots an operating system, and
is isolated from other VMs by the hypervisor. It takes a minute or more to boot, consumes memory for
its kernel and system services, and can run any operating system. An EC2 instance is a VM.

A **container** is a process (or a group of processes) on a host that shares the host's kernel but has
its own view of the filesystem, network and process table, enforced by kernel namespaces and cgroups.
It starts in seconds because nothing boots; it packages the application with its exact dependencies so
"works on my machine" becomes "works everywhere"; and many containers fit on one host because they do
not each carry a kernel. The container image is immutable and versioned, which is what makes rollbacks
trivial.

What that means in practice:

| Aspect | Virtual machine (EC2) | Container (ECS/EKS/Fargate) |
|---|---|---|
| Isolation | Strong (hardware virtualisation) | Process-level; Fargate adds a micro-VM per task so tenants do not share a kernel |
| Start time | Minutes | Seconds |
| Density | Few per host | Many per host |
| Packaging | AMI (whole disk) | Image (layers), registry (ECR) |
| Patching | OS patching on each instance, or bake a new AMI | Rebuild the image; the host OS is patched separately (or by AWS on Fargate) |
| Best for | Anything that needs kernel access, GPUs, special drivers, licensing tied to a machine | Stateless services, microservices, jobs, anything you deploy often |

Fargate is the interesting middle: you get container packaging and scheduling, but each task runs in
its own lightweight VM, so you also get VM-grade isolation without managing VMs.

## 4. Cold starts

A Lambda **cold start** is the time to create a new execution environment: download the code, start
the runtime, run initialisation code outside the handler, and only then process the event. It happens
when there is no warm environment available, so on the first request, after idle periods, and every
time concurrency increases. Warm invocations skip all of that.

Typical numbers (indicative): Python and Node.js 100-400 ms; Go and Rust under 100 ms; Java and .NET
500 ms to several seconds without optimisation. Attaching a function to a VPC no longer adds
significant latency (ENIs are shared through Hyperplane), but large deployment packages, many
dependencies and heavy initialisation (loading models, opening connection pools to many hosts) do.

Ways to reduce or hide cold starts:

* **Keep the package small.** Import only what the handler uses; use Lambda layers for shared
  dependencies; strip dev dependencies.
* **Move work out of the handler path and cache it.** Open database connections and load configuration
  in the initialisation phase once, reuse across warm invocations.
* **Right-size memory.** CPU scales with memory; 1,769 MB gives one full vCPU. More memory often makes
  cold starts and warm runs faster *and* cheaper because billing is duration x memory.
* **SnapStart** (Java, .NET, Python): Lambda snapshots the initialised environment and restores from
  the snapshot, cutting cold starts by up to 90% for JVM workloads.
* **Provisioned concurrency**: keep N environments warm at a fixed hourly price. Use it for
  latency-sensitive APIs and pre-warm before known peaks with Application Auto Scaling schedules.
* **Choose a fast runtime** when latency matters and you have a choice: Node.js, Python, Go, Rust.
* **Accept it** for asynchronous work (queue consumers, event handlers) where nobody waits.

Containers have their own version: pulling a large image and starting a JVM can take a minute on
Fargate. Keep images small (distroless or Alpine bases, multi-stage builds), keep a minimum task count
above zero for latency-sensitive services, and scale early on a leading metric (request count) rather
than on CPU.

## 5. Cost shape

The cost of each option behaves differently as load changes. Understanding the *shape* matters more
than the exact numbers.

```
cost
 ^
 |                                            EC2 / ECS on EC2 (steps, mostly flat once covered by Savings Plans)
 |             ______________________________
 |            |
 |    ________|            Fargate (per task-second: roughly linear, no idle when scaled to zero)
 |   /
 |  /      Lambda (per request and per ms: linear from zero; steepest slope per unit of work)
 | /
 |/________________________________________________> traffic
 0
```

* **Lambda** costs nothing at zero traffic and grows linearly with requests. Its per-unit price is the
  highest, so at steady high volume it becomes the most expensive. Rule of thumb from the reference
  pattern: above a few million requests per day with steady traffic, instances or Fargate win.
* **Fargate** costs per vCPU-second and GB-second of running tasks. With a minimum of one or two tasks
  it has a small floor; it scales roughly linearly with load. Per-unit it is about 20-30% more than the
  equivalent EC2 capacity, offset by not paying for unused space on hosts or for anyone to manage them.
  Fargate Spot cuts up to 70% for interruptible tasks.
* **EC2** costs per instance-second whether the instance is busy or idle. With Auto Scaling the cost is
  a staircase; with Savings Plans covering the baseline it is mostly flat and the cheapest per unit of
  work at high utilisation. The hidden cost is people: patching, AMIs, agents, capacity planning.
* **EKS** adds a control plane charge per cluster per hour plus the nodes (EC2 or Fargate pricing).
  Cheapest per unit at very large scale with good bin-packing; not cheap for one small service.
* **App Runner** charges for active vCPU and memory while serving requests and a reduced memory-only
  charge while idle; simple to predict, slightly more expensive than a well-tuned Fargate service.
* **Batch** adds nothing on top of the compute; its value is using Spot for most of the fleet.

Cost levers common to all: Graviton (arm64) for 20-40% better price-performance; Savings Plans for
the baseline (Compute Savings Plans cover EC2, Fargate and Lambda); Spot for interruptible work;
scaling on the right metric so you are not paying for idle. See the
[cost optimization pillar](../well-architected/cost-optimization.md).

## 6. Decision tree

```mermaid
flowchart TD
    A[How does the work arrive?] --> B{Run-to-completion jobs rather than requests?}
    B -->|Yes| BATCH[AWS Batch on Fargate or Spot EC2]
    B -->|No| C{Event-driven, spiky or low volume, each unit under 15 minutes?}
    C -->|Yes| D{Latency-sensitive synchronous API with strict p99?}
    D -->|No| LAMBDA[Lambda]
    D -->|Yes| E{Cold starts acceptable with SnapStart or provisioned concurrency?}
    E -->|Yes| LAMBDA
    E -->|No| F
    C -->|No| F{Need a specific kernel, GPU, licence tied to a host, or an agent that needs the OS?}
    F -->|Yes| EC2[EC2 in an Auto Scaling group]
    F -->|No| G{Team already runs Kubernetes, or needs its ecosystem or portability?}
    G -->|Yes| EKS[EKS with Karpenter or Fargate profiles]
    G -->|No| H{Small team, simple HTTPS service, minimal networking needs?}
    H -->|Yes| AR[App Runner]
    H -->|No| I{Steady very high utilisation where host cost matters more than ops cost?}
    I -->|Yes| ECSEC2[ECS on EC2 with Savings Plans and Spot]
    I -->|No| FARGATE[ECS on Fargate]
```

## 7. When to switch

Architectures move over time. These are the signals that it is time to change compute model.

| From | To | Signals |
|---|---|---|
| Lambda | Fargate or EC2 | Steady traffic over a few million requests per day; functions hitting 15-minute or memory limits; per-request cost dominating the bill; need for long-lived connections or in-process caches. |
| EC2 | ECS on Fargate | Deployments take hours because of AMI baking; instances are 20% utilised; patching consumes on-call time; services are being split and each wants its own scaling. |
| ECS on Fargate | ECS on EC2 | Fleet is large, steady and well bin-packed so host pricing with Savings Plans beats task pricing; need GPUs, daemons, or instance store. |
| ECS | EKS | The organisation standardises on Kubernetes; you need operators, service mesh or CRDs; you run on more than one cloud. Do not switch for a single team's preference. |
| EKS | ECS | A small team spends most of its time on cluster upgrades and add-on compatibility rather than on the product. |
| App Runner | ECS on Fargate | You need sidecars, private-only ingress with custom ALB rules, service discovery, more deployment control, or cost tuning. |
| Cron on an instance | Batch or EventBridge Scheduler + Lambda/Fargate | Jobs are missed when the instance is replaced; jobs need retries, dependencies or Spot. |
| Anything | Serverless | Traffic is spiky or near zero most of the day; the team is small; the workload is glue between managed services. |

Migrate incrementally: put a load balancer or API Gateway in front, move one route or one service at
a time, and keep the old path until the metrics say the new one is better. The
[strangler fig migration](../../patterns/26-strangler-fig-migration/) pattern is this technique
applied to a monolith.

## 8. Common mistakes

* Choosing EKS because it is fashionable, then spending the first year on the cluster instead of the
  product.
* Running one small service per EC2 instance at 5% CPU because "containers are complicated".
* Lambda functions that call each other synchronously in a chain; each hop adds a cold start risk and
  doubles billing while the caller waits. Use Step Functions or events.
* Lambda with 128 MB memory to save money; the function runs longer and costs more.
* Fargate tasks sized for peak with a fixed count; scaling on CPU for an I/O-bound service.
* Treating containers as VMs: SSH into them, patch them in place, store state in them.
* No connection pooling from Lambda to a relational database; thousands of concurrent functions
  exhaust `max_connections`. Use RDS Proxy.
* Ignoring Graviton; most interpreted-language and JVM workloads run unchanged on arm64.
* Long-running batch work squeezed into Lambda with self-invocation tricks.

## 9. Related material

* Patterns: [01 three-tier web app](../../patterns/01-three-tier-web-app/),
  [02 serverless web app](../../patterns/02-serverless-web-app/),
  [03 microservices on ECS Fargate](../../patterns/03-microservices-ecs-fargate/),
  [05 containers on EKS](../../patterns/05-containers-eks/),
  [07 queue-based load leveling](../../patterns/07-queue-based-load-leveling/),
  [09 batch processing](../../patterns/09-batch-processing/),
  [23 CI/CD pipeline](../../patterns/23-ci-cd-pipeline/).
* Playbooks: [high CPU and memory](../playbooks/high-cpu-memory.md),
  [zero-downtime deployments](../playbooks/zero-downtime-deployments.md),
  [migration and sizing](../playbooks/migration-sizing.md).
* Pillars: [performance efficiency](../well-architected/performance-efficiency.md),
  [cost optimization](../well-architected/cost-optimization.md).

## References

* [Choosing an AWS compute service](https://docs.aws.amazon.com/decision-guides/latest/compute-on-aws-how-to-choose/choosing-aws-compute-service.html)
* [Choosing an AWS container service](https://docs.aws.amazon.com/decision-guides/latest/containers-on-aws-how-to-choose/choosing-aws-container-service.html)
* [Amazon EC2 user guide](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/concepts.html)
* [Amazon EC2 Auto Scaling user guide](https://docs.aws.amazon.com/autoscaling/ec2/userguide/what-is-amazon-ec2-auto-scaling.html)
* [Amazon ECS developer guide](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/Welcome.html)
* [AWS Fargate](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/AWS_Fargate.html)
* [Amazon EKS user guide](https://docs.aws.amazon.com/eks/latest/userguide/what-is-eks.html)
* [Karpenter](https://karpenter.sh/docs/)
* [AWS Lambda developer guide](https://docs.aws.amazon.com/lambda/latest/dg/welcome.html)
* [Lambda execution environment lifecycle (cold starts)](https://docs.aws.amazon.com/lambda/latest/dg/lambda-runtime-environment.html)
* [Lambda SnapStart](https://docs.aws.amazon.com/lambda/latest/dg/snapstart.html)
* [Lambda provisioned concurrency](https://docs.aws.amazon.com/lambda/latest/dg/provisioned-concurrency.html)
* [AWS App Runner developer guide](https://docs.aws.amazon.com/apprunner/latest/dg/what-is-apprunner.html)
* [AWS Batch user guide](https://docs.aws.amazon.com/batch/latest/userguide/what-is-batch.html)
* [AWS Graviton](https://aws.amazon.com/ec2/graviton/)
* [Compute Savings Plans](https://docs.aws.amazon.com/savingsplans/latest/userguide/what-is-savings-plans.html)
