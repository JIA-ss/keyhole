SWIFT ?= swift

.PHONY: build test release clean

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
