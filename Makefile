.PHONY: build run run-firefox watch

watch:
	dotnet watch

run:
	dotnet run -- --workingDir demo --config config.json

run-firefox:
	dotnet run -- --workingDir demo --config config.firefox.json

build:
	dotnet publish -r linux-x64 -c Release