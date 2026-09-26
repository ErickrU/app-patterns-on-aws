# AWS Well-Architected Framework: how this repository uses it

The [AWS Well-Architected Framework](https://docs.aws.amazon.com/wellarchitected/latest/framework/welcome.html)
describes design principles and best practices across six pillars. Every pattern in this repository
contains a "Well-Architected review" section that states, pillar by pillar, which concrete design
decisions were taken and which framework question they answer.

This page is the shared reference for those question ids, plus a matrix of which patterns emphasise
which pillar. Pillar-specific guidance lives in the six sibling pages:

| Pillar | Page | One-line summary |
|---|---|---|
| Operational Excellence | [operational-excellence.md](operational-excellence.md) | Run and monitor systems to deliver business value, and continually improve processes. |
| Security | [security.md](security.md) | Protect data, systems and assets; use cloud technologies to improve security posture. |
| Reliability | [reliability.md](reliability.md) | Perform intended functions correctly and consistently; recover from failure. |
| Performance Efficiency | [performance-efficiency.md](performance-efficiency.md) | Use resources efficiently and keep doing so as demand and technology change. |
| Cost Optimization | [cost-optimization.md](cost-optimization.md) | Deliver business value at the lowest price point. |
| Sustainability | [sustainability.md](sustainability.md) | Minimise the environmental impact of running cloud workloads. |

## General design principles

The framework opens with principles that every pattern here tries to demonstrate:

1. Stop guessing capacity needs: scale with demand (Auto Scaling, serverless, on-demand databases).
2. Test systems at production scale: environments are code, so a production-sized test is a stack deploy away.
3. Automate with architectural experimentation in mind: everything is CloudFormation; try, measure, throw away.
4. Allow for evolutionary architectures: layers are loosely coupled through exports so a tier can be swapped.
5. Drive architectures using data: observability layers ship with dashboards and alarms, not as an afterthought.
6. Improve through game days: each pattern has a Validation section with a deliberate failure injection.

## Question ids used in the patterns

### Operational Excellence (OPS)

| Id | Question |
|---|---|
| OPS 1 | How do you determine what your priorities are? |
| OPS 2 | How do you structure your organization to support your business outcomes? |
| OPS 3 | How does your organizational culture support your business outcomes? |
| OPS 4 | How do you implement observability in your workload? |
| OPS 5 | How do you reduce defects, ease remediation, and improve flow into production? |
| OPS 6 | How do you mitigate deployment risks? |
| OPS 7 | How do you know that you are ready to support a workload? |
| OPS 8 | How do you utilize workload observability in your organization? |
| OPS 9 | How do you understand the health of your operations? |
| OPS 10 | How do you manage workload and operations events? |
| OPS 11 | How do you evolve operations? |

### Security (SEC)

| Id | Question |
|---|---|
| SEC 1 | How do you securely operate your workload? |
| SEC 2 | How do you manage identities for people and machines? |
| SEC 3 | How do you manage permissions for people and machines? |
| SEC 4 | How do you detect and investigate security events? |
| SEC 5 | How do you protect your network resources? |
| SEC 6 | How do you protect your compute resources? |
| SEC 7 | How do you classify your data? |
| SEC 8 | How do you protect your data at rest? |
| SEC 9 | How do you protect your data in transit? |
| SEC 10 | How do you anticipate, respond to, and recover from incidents? |
| SEC 11 | How do you incorporate and validate the security properties of applications throughout the design, development, and deployment lifecycle? |

### Reliability (REL)

| Id | Question |
|---|---|
| REL 1 | How do you manage service quotas and constraints? |
| REL 2 | How do you plan your network topology? |
| REL 3 | How do you design your workload service architecture? |
| REL 4 | How do you design interactions in a distributed system to prevent failures? |
| REL 5 | How do you design interactions in a distributed system to mitigate or withstand failures? |
| REL 6 | How do you monitor workload resources? |
| REL 7 | How do you design your workload to adapt to changes in demand? |
| REL 8 | How do you implement change? |
| REL 9 | How do you back up data? |
| REL 10 | How do you use fault isolation to protect your workload? |
| REL 11 | How do you design your workload to withstand component failures? |
| REL 12 | How do you test reliability? |
| REL 13 | How do you plan for disaster recovery (DR)? |

### Performance Efficiency (PERF)

| Id | Question |
|---|---|
| PERF 1 | How do you select appropriate cloud resources and architecture for your workload? |
| PERF 2 | How do you select and use compute resources in your workload? |
| PERF 3 | How do you store, manage, and access data in your workload? |
| PERF 4 | How do you select and configure networking resources in your workload? |
| PERF 5 | What process do you use to support more performance efficiency for your workload? |

### Cost Optimization (COST)

| Id | Question |
|---|---|
| COST 1 | How do you implement cloud financial management? |
| COST 2 | How do you govern usage? |
| COST 3 | How do you monitor your cost and usage? |
| COST 4 | How do you decommission resources? |
| COST 5 | How do you evaluate cost when you select services? |
| COST 6 | How do you meet cost targets when you select resource type, size and number? |
| COST 7 | How do you use pricing models to reduce cost? |
| COST 8 | How do you plan for data transfer charges? |
| COST 9 | How do you manage demand, and supply resources? |
| COST 10 | How do you evaluate new services? |
| COST 11 | How do you evaluate the cost of effort? |

### Sustainability (SUS)

| Id | Question |
|---|---|
| SUS 1 | How do you select Regions for your workload? |
| SUS 2 | How do you align cloud resources to your demand? |
| SUS 3 | How do you take advantage of software and architecture patterns to support your sustainability goals? |
| SUS 4 | How do you take advantage of data management policies and patterns to support your sustainability goals? |
| SUS 5 | How do you select and use cloud hardware and services in your architecture to support your sustainability goals? |
| SUS 6 | How do your organizational processes support your sustainability goals? |

## Pattern / pillar emphasis matrix

Every pattern addresses all six pillars in its review section. The matrix highlights where a pattern
is *primarily* a teaching example for a pillar (●) versus where the pillar is covered but not the
focus (○).

| Pattern | OPS | SEC | REL | PERF | COST | SUS |
|---|:-:|:-:|:-:|:-:|:-:|:-:|
| 01 Three-tier web app | ○ | ● | ● | ● | ○ | ○ |
| 02 Serverless web app | ○ | ○ | ○ | ● | ● | ● |
| 03 Microservices on ECS Fargate | ● | ○ | ● | ○ | ○ | ○ |
| 04 Static website with CDN | ○ | ● | ○ | ● | ● | ● |
| 05 Containers on EKS | ● | ● | ○ | ○ | ○ | ○ |
| 06 Event-driven architecture | ○ | ○ | ● | ○ | ○ | ● |
| 07 Queue-based load leveling | ○ | ○ | ● | ● | ● | ○ |
| 08 Real-time streaming | ○ | ○ | ○ | ● | ○ | ○ |
| 09 Batch processing | ○ | ○ | ○ | ○ | ● | ● |
| 10 Data lake and analytics | ○ | ● | ○ | ● | ● | ● |
| 11 Saga orchestration and CQRS | ● | ○ | ● | ○ | ○ | ○ |
| 12 DR: backup and restore | ○ | ○ | ● | ○ | ● | ○ |
| 13 DR: pilot light | ○ | ○ | ● | ○ | ● | ○ |
| 14 DR: warm standby | ○ | ○ | ● | ○ | ○ | ○ |
| 15 Multi-region active-active | ○ | ○ | ● | ● | ○ | ○ |
| 16 Cell-based architecture | ● | ○ | ● | ○ | ○ | ○ |
| 17 Resilience testing | ● | ○ | ● | ○ | ○ | ○ |
| 18 Hub-and-spoke networking | ○ | ● | ● | ○ | ○ | ○ |
| 19 Hybrid connectivity | ○ | ● | ● | ● | ○ | ○ |
| 20 Security baseline | ● | ● | ○ | ○ | ○ | ○ |
| 21 Observability stack | ● | ○ | ● | ○ | ○ | ○ |
| 22 Cost optimization | ● | ○ | ○ | ○ | ● | ● |
| 23 CI/CD pipeline | ● | ● | ○ | ○ | ○ | ○ |
| 24 Caching strategies | ○ | ○ | ○ | ● | ● | ● |
| 25 Multi-tenant SaaS | ○ | ● | ● | ○ | ● | ○ |
| 26 Strangler fig migration | ● | ○ | ● | ○ | ○ | ○ |
| 27 Live video streaming | ○ | ○ | ● | ● | ○ | ○ |
| 28 Generative AI with RAG | ○ | ● | ○ | ● | ● | ○ |

## Running a Well-Architected review on your own workload

1. Create a workload in the [AWS Well-Architected Tool](https://docs.aws.amazon.com/wellarchitected/latest/userguide/intro.html)
   and answer the questions with the pattern's review section as a starting point.
2. Treat every "not addressed" answer as a backlog item with an owner, not as a failure.
3. Use lenses when they apply: Serverless, SaaS, Data Analytics, Container Build, DevOps, and the
   Financial Services Industry lens are all relevant to patterns in this repository.
4. Review again after every significant change. Architecture drifts; the review should drift with it.
