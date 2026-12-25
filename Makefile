# Developer entry points. etcdduet itself needs no build: bin/etcdduet is the whole tool.
#
#   make lint               syntax of the tool and the scripts; shellcheck if it is installed
#   make test               all scenarios (two etcd containers on this machine)
#   make test T="e01 e06"   only these scenarios
#   make explore            the e00 exploration that settled how `promote` works
#   make clean              list retained runs, then use make clean RUN=<run-id>
#
# The runtime is Podman, or Docker where there is no Podman; ETCDDUET_RUNTIME=docker forces Docker.

SHELL := /bin/bash
SCRIPTS := test/lib.sh test/scenarios.sh test/quadlet.sh test/explore/e00.sh

.PHONY: lint unit test explore clean

lint:
	python3 -c "import ast, sys; [ast.parse(open(f).read(), f) for f in sys.argv[1:]]" bin/etcdduet test/probe.py
	@for f in $(SCRIPTS); do echo "bash -n $$f"; bash -n "$$f" || exit 1; done
	@if command -v shellcheck >/dev/null 2>&1; then \
	  echo "shellcheck -S warning $(SCRIPTS)"; shellcheck -S warning $(SCRIPTS); \
	elif [ -n "$(STRICT)" ]; then \
	  echo "shellcheck not found (STRICT is set)" >&2; exit 1; \
	else \
	  echo "shellcheck not found: skipped"; \
	fi

unit:
	python3 -B test/test_replay.py
	python3 test/test_operations.py
	python3 test/test_snapshot.py
	python3 test/test_launch.py
	python3 test/test_promotion.py
	python3 test/test_verify.py
	python3 test/test_salvage.py
	python3 test/test_expand.py
	python3 test/test_sandbox.py

test: unit
	test/scenarios.sh $(T)

explore:
	test/explore/e00.sh

clean:
	python3 test/sandbox.py clean
