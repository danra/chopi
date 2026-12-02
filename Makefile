.PHONY: build test test-system-bash lint check install github-relay-test

# Shell sources that shellcheck should analyze.
SHELL_SOURCES = \
	bin/chopi.sh \
	bin/chopi-review.sh \
	install.sh \
	.internal/util.sh \
	.internal/loopback.sh \
	.internal/chopi-proxy.sh \
	.internal/session-proxy.sh \
	.internal/classify-log.sh \
	.internal/in-sandbox-wrapper.sh \
	.internal/github-relays-caddyfile.sh \
	.internal/github-relays-config.sh \
	.internal/git-layout.sh \
	.internal/git-preflight.sh \
	.internal/git-isolate.sh \
	.internal/git-harden.sh \
	.internal/git-protect.sh \
	.internal/git-protect-cleanup.sh \
	.internal/shell-rc.sh \
	.internal/claude-common.sh \
	.internal/sandbox-prompt.sh \
	.internal/claude-prompt.sh \
	.internal/codex-prompt.sh \
	.internal/claude-context-reads.sh \
	.internal/claude-context-check.sh \
	.internal/write-targets.sh \
	.internal/chopi-queue-patch.sh \
	.internal/worktree.sh \
	.internal/preflight.sh \
	.internal/workspace-sandbox-loader.sh \
	config/templates/sandbox.template.sh \
	test/lib.sh \
	test/lib-test.sh \
	test/caddyfile-lint.sh \
	test/in-sandbox-wrapper.sh \
	test/github-relays-caddyfile.sh \
	test/github-relay-reroute.sh \
	test/github-relay-test.sh \
	test/git-preflight.sh \
	test/git-protect-cleanup.sh \
	test/git-isolate.sh \
	test/git-harden.sh \
	test/chopi-proxy.sh \
	test/lead-group.sh \
	test/worktree.sh \
	test/preflight.sh \
	test/shell-rc.sh \
	test/install.sh \
	test/claude-prompt.sh \
	test/claude-context-reads.sh \
	test/claude-context-check.sh \
	test/write-targets.sh \
	test/chopi-queue-patch.sh \
	test/chopi-review.sh \
	test/integration.sh

PROXY_DIR = .internal/proxy

build:
	@$(MAKE) -C $(PROXY_DIR) build

test:
	@$(MAKE) -C $(PROXY_DIR) test
	@./test/lib-test.sh
	@./test/in-sandbox-wrapper.sh
	@./test/github-relays-caddyfile.sh
	@./test/github-relay-reroute.sh
	@./test/git-preflight.sh
	@./test/git-protect-cleanup.sh
	@./test/git-isolate.sh
	@./test/git-harden.sh
	@./test/chopi-proxy.sh
	@./test/lead-group.sh
	@./test/worktree.sh
	@./test/preflight.sh
	@./test/shell-rc.sh
	@./test/install.sh
	@./test/claude-prompt.sh
	@./test/claude-context-reads.sh
	@./test/claude-context-check.sh
	@./test/write-targets.sh
	@./test/chopi-queue-patch.sh
	@./test/chopi-review.sh
	@./test/integration.sh

# The tests again, with macOS's own bash, 3.2, the oldest chopi runs on, first on PATH.
test-system-bash:
	@PATH="$(CURDIR)/test/system-bash:$$PATH" $(MAKE) test

# Also parses the shell sources under macOS's own bash, which rejects some that shellcheck and
# newer bashes accept.
lint:
	@if command -v shellcheck >/dev/null 2>&1; then \
		shellcheck -s bash $(SHELL_SOURCES) && echo "shellcheck: clean"; \
	else \
		echo "shellcheck not installed -- skipping (brew install shellcheck)"; \
	fi
	@for f in $(SHELL_SOURCES); do test/system-bash/bash -n "$$f" || exit 1; done \
		&& echo "bash 3.2 parse: clean"
	@./test/caddyfile-lint.sh
	@$(MAKE) -C $(PROXY_DIR) lint

# Manual end-to-end check of the GitHub relay (not part of `make test`).
github-relay-test:
	@./test/github-relay-test.sh

check: lint test

install:
	@./install.sh
