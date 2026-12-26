#!/usr/bin/env bash
# Run after zig build. Both packaging entry points accept apps without a shared library.
set -euo pipefail
bin="$(cd "$(dirname "$0")/../zig-out/bin" && pwd)"
tool="$bin/aerogel-tool"
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
cd "$tmp"
mkdir -p dist/assets
printf '<html>test</html>' > dist/index.html
printf 'export default 1' > dist/assets/app.js
printf '{"appId":"test-app","appDirectory":"dist"}' > aerogel.cfg.json
printf 'test host' > host

for command in tool runtime; do
    if [[ $command == tool ]]; then
        package=("$tool" package --no-upx)
    else
        package=("$bin/aerogel-prod")
    fi
    for mode in args config; do
        out="$command-$mode"
        if [[ $mode == args ]]; then
            options=(--appDirectory dist)
        else
            options=(--config aerogel.cfg.json)
        fi
        "${package[@]}" "${options[@]}" --aerogelBinary host --buildPackage "$out"
        test -x "$out"
        "$tool" unpack "$out" --outputDir "$out.files"
        cmp dist/index.html "$out.files/index.html"
        cmp dist/assets/app.js "$out.files/assets/app.js"
        test ! -e "$out.files/native"
        if [[ $mode == args ]]; then
            test ! -e "$out.files/config"
        else
            test -s "$out.files/config"
        fi
    done
done
