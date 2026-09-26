# Author brief (shared instructions for everyone writing patterns)

This file is the working brief used while the repository was authored. It is kept because it is a
useful checklist for contributors.

## Ground rules

1. Read, in this order, before writing anything:
   * `docs/conventions.md` (directory layout, CloudFormation style, README outline, export names)
   * `docs/well-architected/README.md` (question ids OPS/SEC/REL/PERF/COST/SUS and the pillar matrix)
   * `patterns/01-three-tier-web-app/README.md` and all six templates in
     `patterns/01-three-tier-web-app/cloudformation/` (the reference implementation: match its depth,
     comment density, parameter/condition style, tagging and outputs)
2. Every pattern is **self-contained**: it deploys on its own into a fresh account with defaults plus
   `ProjectName` and `Environment`. If a pattern needs a VPC, include its own `00-network.yaml`
   (a trimmed copy of the reference network template is fine). Explain in the README that two
   patterns deployed with the same `ProjectName` in the same account/Region will collide on export
   names, so use a different `PROJECT_NAME` per pattern.
3. Every template must pass:
   `/tmp/cfnlint-venv/bin/cfn-lint --config-file .cfnlintrc.yaml <template>`
   Run it after writing each template and fix every error and warning. Unknown resource types or
   properties are lint errors: only use resource types and properties that cfn-lint accepts. If a
   capability has no CloudFormation support, say so in the README and show the CLI/console step.
4. Security defaults from `docs/conventions.md` §2.6 are non-negotiable (no 0.0.0.0/0 except 80/443
   on public entry points, no SSH, encryption everywhere, Secrets Manager, least privilege, IMDSv2).
5. `Environment` drives shape: `IsProd` condition switches Multi-AZ, deletion protection,
   retention, blocking mode, replica counts. Show the cheap shape and the resilient shape in one
   template. `!If` in `DeletionPolicy`/`UpdateReplacePolicy` requires
   `Transform: AWS::LanguageExtensions`.
6. Inline code (Lambda, Step Functions ASL, CloudFront Functions, buildspecs, user data) is welcome
   and preferred over "upload your code here". Python 3.12 or Node.js 20 for Lambda, arm64.
   Keep inline Lambda code under 4 KB (CloudFormation `ZipFile` limit).
7. README: follow the outline in `docs/conventions.md` §3 exactly (same H2 headings, same order).
   Target 350-600 lines. Explain what each service does *in this pattern* and *why* it was chosen,
   for a reader who has never used it. Include a Mermaid diagram, a components table, a failure
   modes table, a cost table (dev vs prod, us-east-1, indicative), the WAF review with question ids,
   deployment commands using `scripts/deploy-pattern.sh <pattern-dir> <env>`, validation commands
   including at least one deliberate failure injection, cleanup, variations, industry examples and
   official AWS documentation links. Relative links to other patterns (`../NN-name/`) and docs
   (`../../docs/...`) must point at paths that exist or will exist (see the catalog below).
8. Parameter files: `parameters/dev/<layer>.json` only when a dev override is useful;
   `parameters/prod/<layer>.json` with realistic values and obvious `REPLACE-...` placeholders for
   account-specific values (certificates, domains, e-mail addresses).
9. Multi-Region patterns (12-15): the generic deploy script deploys into one Region, so ship a
   pattern-local `deploy.sh` and `destroy.sh` (bash, `set -euo pipefail`, `PRIMARY_REGION` and
   `DR_REGION` env vars with defaults `us-east-1` and `us-west-2`, executable, shellcheck-clean) and
   document them in the README instead of the generic script.
10. Do not modify anything outside your assigned pattern directories (or `docs/` for the docs
    author). Do not touch the root `README.md`, `Makefile`, `scripts/`, `.cfnlintrc.yaml`. Do not run
    `git`. Do not deploy anything to AWS.
11. Inclusive language: primary/replica, allowlist/denylist. No account ids, customer names or
    internal URLs. Placeholders use `123456789012` and `example.com`.
12. Name-length gotchas: ALB/target group names ≤ 32 chars, Synthetics canary ≤ 21, Lambda function
    name ≤ 64, S3 bucket ≤ 63 (include `${AWS::AccountId}-${AWS::Region}`), IAM role ≤ 64, WAF log
    group must start with `aws-waf-logs-`. `ProjectName` is 2-21 chars; design names so the default
    `app-patterns-staging` prefix (20 chars) fits.

## Catalog (directory names are fixed; link to them exactly)

```
patterns/01-three-tier-web-app
patterns/02-serverless-web-app
patterns/03-microservices-ecs-fargate
patterns/04-static-website-cdn
patterns/05-containers-eks
patterns/06-event-driven-architecture
patterns/07-queue-based-load-leveling
patterns/08-real-time-streaming
patterns/09-batch-processing
patterns/10-data-lake-analytics
patterns/11-saga-orchestration-cqrs
patterns/12-dr-backup-restore
patterns/13-dr-pilot-light
patterns/14-dr-warm-standby
patterns/15-multi-region-active-active
patterns/16-cell-based-architecture
patterns/17-resilience-testing
patterns/18-hub-and-spoke-networking
patterns/19-hybrid-connectivity
patterns/20-security-baseline
patterns/21-observability-stack
patterns/22-cost-optimization
patterns/23-ci-cd-pipeline
patterns/24-caching-strategies
patterns/25-multi-tenant-saas
patterns/26-strangler-fig-migration
patterns/27-live-video-streaming
patterns/28-genai-rag-bedrock
docs/well-architected/{README,operational-excellence,security,reliability,performance-efficiency,cost-optimization,sustainability}.md
docs/decision-guides/{compute,databases,messaging-integration,storage,networking,disaster-recovery}.md
docs/playbooks/README.md (+ one file per playbook)
docs/glossary.md
docs/conventions.md
```

## Definition of done for a pattern

- [ ] `README.md` follows the outline, 350-600 lines, Mermaid renders (no unbalanced quotes/brackets)
- [ ] 2-6 templates in `cloudformation/`, numbered, each with header, Metadata interface, the two
      mandatory parameters, `IsProd` condition where relevant, tags, comments, outputs with exports
- [ ] `cfn-lint` clean for every template with the repo config
- [ ] Parameter examples for prod (and dev if useful)
- [ ] Relative links resolve
- [ ] No secrets, no account ids, no non-inclusive terms
