.PHONY: build run watch

watch:
	dotnet watch

run:
	dotnet run -- --app-directory ./demo --load-library ./demo/native/libnative.so

build:
	dotnet publish -r linux-x64 -c Release