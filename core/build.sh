#!/usr/bin/env bash
# Independent Linux amd64 musl build. Runs with read-only access and no secrets.
set -euo pipefail
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$REVISION" =~ ^[a-f0-9]{40}$ ]]
export GOTOOLCHAIN=local GOWORK=off GOENV=off GOTELEMETRY=off
unset PYTHONOPTIMIZE
root=$PWD
tmp=$(mktemp -d "$RUNNER_TEMP/momopilot.XXXXXXXX")
mkdir "$root/dist"
cd "$tmp"
git -c credential.helper= clone -q --single-branch --depth 1 -b "v$VERSION" https://github.com/SagerNet/sing-box.git src
cd src
test "$(git rev-parse HEAD)" = "$REVISION"
git apply --check "$root/core/selection.patch"
git apply "$root/core/selection.patch"
git diff --check
git apply --reverse --check "$root/core/selection.patch"
test -f common/urltest/history_sync_test.go
go version
go test -mod=readonly -count=3 -race -tags with_clash_api ./common/urltest ./protocol/group ./experimental/clashapi ./daemon
curl -q -fsSL --retry 3 --max-time 180 --proto '=https' https://ziglang.org/download/0.14.1/zig-x86_64-linux-0.14.1.tar.xz -o ../zig.tar.xz
echo '24aeeec8af16c381934a6cd7d95c807a8cb2cf7df9fa40d359aa884195c4716c  ../zig.tar.xz' | sha256sum -c -
tar -xJf ../zig.tar.xz -C ..
zig="$tmp/zig-x86_64-linux-0.14.1/zig"
test "$("$zig" version)" = 0.14.1
export GOOS=linux GOARCH=amd64 CGO_ENABLED=1
export CC="$zig cc -target x86_64-linux-musl" CXX="$zig c++ -target x86_64-linux-musl" CGO_LDFLAGS="-fuse-ld=lld"
tags="$(cat release/DEFAULT_BUILD_TAGS),with_musl"
bin="$tmp/momopilot-sync"
go build -mod=readonly -trimpath -tags "$tags" -ldflags "-X github.com/sagernet/sing-box/constant.Version=$VERSION-sync.1 $(cat release/LDFLAGS) -s -w -buildid= -linkmode=external -extldflags=-static" -o "$bin" ./cmd/sing-box
file "$bin" | grep 'x86-64.*statically linked'
"$bin" version | tee "$tmp/version"
grep -Fx "sing-box version $VERSION-sync.1" "$tmp/version"
grep -Fx "Revision: $REVISION" "$tmp/version"
grep -Fx "Tags: $tags" "$tmp/version"
grep -Fx 'CGO: enabled' "$tmp/version"
timeout 130 python3 -B "$root/core/verify.py" "$bin" --fixed
timeout 150 python3 -B "$root/core/verify.py" "$bin" --fixed --timer
git diff --check
base="MomoPilot-Sync-v$VERSION-1"
mkdir "$tmp/$base"
git ls-files -z | tar -cf - --null -T - | tar -xf - -C "$tmp/$base"
cp common/urltest/history_sync_test.go "$tmp/$base/common/urltest/"
cp "$root/core/"{build.sh,selection.patch,verify.py} "$tmp/$base/"
printf 'MomoPilot Sync %s\nUpstream SagerNet/sing-box %s\nModified URLTest history, group selection, Clash API and daemon. See selection.patch and LICENSE. Not an upstream release.\n' "$VERSION" "$REVISION" > "$tmp/$base/CHANGES-MOMOPILOT"
cd "$root/dist"
tar -C "$tmp" -czf "$base-source.tar.gz" "$base"
gzip -n -6 -c "$bin" > "$base-linux-amd64.gz"
jq -n --arg v "$VERSION-sync.1" --arg r "$REVISION" --arg h "$(sha256sum "$bin" | cut -d' ' -f1)" --arg t "$tags" --arg patch "$(sha256sum "$root/core/selection.patch" | cut -d' ' -f1)" --argjson bytes "$(stat -c '%s' "$bin")" \
  '{version:$v,revision:$r,platform:"linux-amd64-musl",sha256:$h,bytes:$bytes,tags:$t,patch_sha256:$patch}' > "$base.json"
sha256sum "$base-linux-amd64.gz" "$base-source.tar.gz" "$base.json" | tee "$base.sha256"
