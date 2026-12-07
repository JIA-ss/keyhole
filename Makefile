SWIFT ?= swift

.PHONY: build test release clean web-assets e2e test-capture test-input selftest \
        identity app app-adhoc install uninstall dev-run

# Debug build of every target.
build:
	$(SWIFT) build

# Tier 1 unit tests: no permissions, no network beyond 127.0.0.1.
test:
	$(SWIFT) test

release:
	$(SWIFT) build -c release

clean:
	$(SWIFT) package clean
	rm -rf build

# Regenerates the embedded web client after a change under web/.
web-assets:
	scripts/gen-web-assets.sh

# Tier 1b: protocol and browser tests against a server with the test pattern (no permissions).
e2e: build
	node --test e2e/

# Tier 2: real capture of the repository's own fixture (needs Screen Recording).
test-capture:
	scripts/test-capture.sh

# Input: the dry run of the whole input stage, then tier 3 delivery to the fixture. Exits with 77
# and "SKIPPED: Accessibility not granted" when the permission is missing.
test-input:
	scripts/test-input.sh

# The capability report (fixture only; needs Accessibility, exits with 77 without it).
selftest: build
	.build/debug/keyhole selftest --input

# The signing identity (interactive: asks for a keychain password that is not stored).
identity:
	scripts/make-signing-identity.sh

# build/Keyhole.app and build/KeyholeFixture.app, signed with the identity when there is one.
app:
	scripts/make-app.sh

# The same with an ad-hoc signature (no identity needed; grants do not survive a rebuild).
app-adhoc:
	scripts/make-app.sh --adhoc

# Deliberately not a dependency of anything: installs into ~/Applications and loads the LaunchAgent.
install:
	scripts/install.sh

uninstall:
	scripts/uninstall.sh

# make dev-run ARGS="--target dev.keyhole.fixture"
dev-run:
	scripts/dev-run.sh $(ARGS)
