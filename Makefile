.PHONY: check lint test build version

version:
	sh scripts/sync-version.sh

check: version
	blood check

lint: version
	blood lint

test: version
	blood test

build: version
	blood build hookd.main -o hookd --release --opt z --strip-blame
