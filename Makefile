# Convenience targets. Every target is a thin wrapper around scripts/.
#
#   make lint                                   # cfn-lint every template
#   make lint PATTERN=patterns/02-serverless-web-app
#   make deploy PATTERN=patterns/01-three-tier-web-app ENV=dev
#   make destroy PATTERN=patterns/01-three-tier-web-app ENV=dev
#   make list                                   # list patterns and their layers

PATTERN ?=
ENV ?= dev

.PHONY: lint deploy destroy list

lint:
	@scripts/lint.sh $(PATTERN)

deploy:
	@test -n "$(PATTERN)" || (echo "PATTERN=patterns/NN-name is required" && exit 1)
	@scripts/deploy-pattern.sh $(PATTERN) $(ENV)

destroy:
	@test -n "$(PATTERN)" || (echo "PATTERN=patterns/NN-name is required" && exit 1)
	@scripts/destroy-pattern.sh $(PATTERN) $(ENV)

list:
	@for d in patterns/*/; do \
	  echo "$$d"; \
	  ls "$$d"cloudformation 2>/dev/null | sed 's/^/    /'; \
	done
