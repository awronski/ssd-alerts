.PHONY: all build test check test-package probe notarize

all: build

build test probe notarize:
	@/bin/bash scripts/build.sh $@

check: test build

test-package:
	@/bin/bash Tests/Package.sh
