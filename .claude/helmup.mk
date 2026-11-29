## helmup's make targets: included by the monorepo's root Makefile.
HELMUP_ROOT := $(patsubst %/,%,$(dir $(lastword $(MAKEFILE_LIST))))/..

.PHONY: helmup-parity helmup-contracts listing-check image-diff-check

CONTRACT_CHECKS += helmup-contracts

helmup-parity:
	cd $(HELMUP_ROOT) && bash .claude/skills/shared/smoke-check.sh
	cd $(HELMUP_ROOT) && bash .claude/skills/shared/smoke-check-test.sh
	cd $(HELMUP_ROOT) && bash .claude/skills/helm-chart-discover/scripts/listing-contract-test.sh
	cd $(HELMUP_ROOT) && bash .claude/skills/helm-chart-diff/scripts/crd-delivery-contract-test.sh
	cd $(HELMUP_ROOT) && bash .claude/skills/kustomize-crd-inspect/scripts/kustomize-pins-contract-test.sh

helmup-contracts:
	cd $(HELMUP_ROOT) && node --test .claude/contract-tests/*.test.mjs

## Assert discover.sh's listing contract: the trailer is present, LISTED_COUNT matches
## the rows actually printed, spans are uncapped, --list-recent declares its own
## truncation, and exit codes hold. Needs no helm and no network — it drives the script
## through DISCOVER_FAKE_SEARCH_JSON, because a listing that silently omits a version
## is the one defect no render-based check can see.
listing-check:
	cd $(HELMUP_ROOT) && bash .claude/skills/helm-chart-discover/scripts/listing-contract-test.sh

## Assert image-diff.sh's degradation contract: the four outcomes and their exit codes, and
## — the point — that the missing-dependencies diagnosis is CHECKED rather than asserted. It
## used to be printed for EVERY render failure with no code testing it, so a bad template got a
## confident wrong cause an operator reasonably read as a finding.
##
## Sits here rather than in parity-check because it needs a real helm and CI runs parity-check
## inside the Go image. Skips loudly without one.
image-diff-check:
	cd $(HELMUP_ROOT) && bash .claude/skills/helm-chart-diff/scripts/image-diff-contract-test.sh
