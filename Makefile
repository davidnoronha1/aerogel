.PHONY: build run run-firefox package test build-z run-z run-z-firefox package-z

build:
	zig build

run:
	zig build run -- --workingDir demo --config config.json

run-firefox:
	zig build run -- --workingDir demo --config config.firefox.json

package:
	zig build package -- --workingDir demo --config config.json \
		--buildPackage demo-app \
		--aerogelBinary zig-out/bin/aerogel-prod

test:
	zig build test

# Aliases
build-z: build
run-z: run
run-z-firefox: run-firefox
package-z: package