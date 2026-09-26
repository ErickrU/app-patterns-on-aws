# Contributing

Thanks for taking the time to improve this collection. The bar for a pattern is simple: someone who
has never used the services involved should be able to read the README, understand what every
component does and why it is there, deploy the templates, break something on purpose and watch the
architecture recover.

## Adding or changing a pattern

1. Read [docs/conventions.md](docs/conventions.md). Every pattern uses the same directory layout,
   parameter names, export names, tagging and README outline.
2. Copy the closest existing pattern as a starting point. `patterns/01-three-tier-web-app` is the
   reference implementation.
3. Keep templates deployable with defaults plus `ProjectName` and `Environment`. Use the `IsProd`
   condition to show the highly available shape next to the cost-optimised one.
4. Run the linters before opening a pull request:

   ```bash
   make lint
   shellcheck scripts/*.sh
   ```

5. If you deployed the pattern, add what you observed (deploy time, rough cost, gotchas) to the
   README's Deployment and Validation sections. Real numbers beat estimates.
6. Every claim about a service limit, SLA or price should link to the official AWS documentation in
   the References section. Limits and prices change; a link lets readers check the current value.

## Reviewing against the Well-Architected Framework

Each pattern's "Well-Architected review" section references framework questions by id (for example
`REL 10`, `SEC 5`). The list of ids and what they mean is in
[docs/well-architected/README.md](docs/well-architected/README.md). Please do not paraphrase the
framework text; describe the concrete decision taken in the pattern and which question it answers.

## Style

* Plain English, short sentences, active voice. Explain *why* before *how*.
* Mermaid for diagrams. ASCII diagrams are welcome in addition, not instead.
* Inclusive language: primary/replica, allowlist/denylist.
* No customer data, account ids or internal URLs.

## Reporting problems

Open an issue with the pattern name, the layer, the region, the CloudFormation error (if any) and what
you expected to happen.
