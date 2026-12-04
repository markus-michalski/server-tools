.PHONY: help install uninstall test test-verbose lint format format-check check clean setup-tests

SHELL := /bin/bash
PROJECT_ROOT := $(dir $(abspath $(firstword $(MAKEFILE_LIST))))

help: ## Show this help
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | sort | \
		awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-15s\033[0m %s\n", $$1, $$2}'

install: ## Install server-tools system-wide (requires root)
	@"$(PROJECT_ROOT)bin/server-tools" install

uninstall: ## Remove server-tools from system (requires root)
	@"$(PROJECT_ROOT)bin/server-tools" uninstall

setup-tests: ## Install BATS test dependencies
	@if [ ! -d tests/libs/bats-support ]; then \
		echo "Installing bats-support..."; \
		git init -q tests/libs/bats-support && git -C tests/libs/bats-support fetch -q --depth 1 https://github.com/bats-core/bats-support.git 787ac476d4d9d04562a0e0732bf1ba8f751e67a1 && git -C tests/libs/bats-support checkout -q FETCH_HEAD || { rm -rf tests/libs/bats-support; exit 1; }; \
	fi
	@if [ ! -d tests/libs/bats-assert ]; then \
		echo "Installing bats-assert..."; \
		git init -q tests/libs/bats-assert && git -C tests/libs/bats-assert fetch -q --depth 1 https://github.com/bats-core/bats-assert.git dc1aa63fbca9f51f63caf5a80258fc9fd41b581a && git -C tests/libs/bats-assert checkout -q FETCH_HEAD || { rm -rf tests/libs/bats-assert; exit 1; }; \
	fi
	@if [ ! -d tests/libs/bats-file ]; then \
		echo "Installing bats-file..."; \
		git init -q tests/libs/bats-file && git -C tests/libs/bats-file fetch -q --depth 1 https://github.com/bats-core/bats-file.git 6bee58bec7c2f4aed1a7425ccd4bdc42b4a84599 && git -C tests/libs/bats-file checkout -q FETCH_HEAD || { rm -rf tests/libs/bats-file; exit 1; }; \
	fi
	@echo "Test dependencies ready"

test: setup-tests ## Run BATS tests
	@command -v bats >/dev/null 2>&1 || { echo "bats not found. Install: npm i -g bats"; exit 1; }
	bats tests/unit/*.bats

test-verbose: setup-tests ## Run BATS tests with verbose output
	@command -v bats >/dev/null 2>&1 || { echo "bats not found. Install: npm i -g bats"; exit 1; }
	bats --trace tests/unit/*.bats

lint: ## Run ShellCheck on all scripts
	@command -v shellcheck >/dev/null 2>&1 || { echo "shellcheck not found. Install ShellCheck 0.10.0 (same as CI): https://github.com/koalaman/shellcheck/releases/tag/v0.10.0"; exit 1; }
	shellcheck --color=auto -x bin/server-tools lib/*.sh lib/webserver/*.sh
	@echo "ShellCheck passed"

format: ## Format scripts with shfmt
	@command -v shfmt >/dev/null 2>&1 || { echo "shfmt not found. Install shfmt 3.10.0 (same as CI): go install mvdan.cc/sh/v3/cmd/shfmt@v3.10.0"; exit 1; }
	shfmt -i 4 -bn -ci -w bin/server-tools lib/*.sh lib/webserver/*.sh

format-check: ## Check formatting without changes
	@command -v shfmt >/dev/null 2>&1 || { echo "shfmt not found. Install shfmt 3.10.0 (same as CI): go install mvdan.cc/sh/v3/cmd/shfmt@v3.10.0"; exit 1; }
	shfmt -i 4 -bn -ci -d bin/server-tools lib/*.sh lib/webserver/*.sh
	@echo "Format check passed"

check: lint format-check test ## Run all checks (lint + format + test)
	@echo "All checks passed"

clean: ## Remove test artifacts
	rm -rf tests/libs
	@echo "Cleaned"
