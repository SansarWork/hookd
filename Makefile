.PHONY: check test build

check:
	blood check

test:
	blood test

build:
	blood build hookd.main -o hookd --release --opt z --strip-blame
