#!/usr/bin/env bash
# Offline test suite (no docker, no network) for runtime version handling:
#   V1 resolve-version.sh  validation, keywords, series, pre-releases, outages
#   V2 install-runtime.sh  install, active marker, custom URL, failed download
#   V4 entrypoint.sh       pinned versions: reuse good ones, drop broken ones
#   V3 run.sh              activation of the requested version, series names
# curl and git are replaced by stubs that serve small fixture feeds.
set -u
cd "$(dirname "$0")/.."
ROOT="$PWD"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
eq() { # eq <name> <expected> <actual>
    if [ "$2" = "$3" ]; then echo "  PASS: $1"; PASS=$((PASS+1))
    else echo "  FAIL: $1 - expected '$2', got '$3'"; FAIL=$((FAIL+1)); fi
}

# --- Fixtures ----------------------------------------------------------------
mkdir -p "$TMP/bin" "$TMP/fx" "$TMP/go/bin" "$TMP/cust-1.0/bin"
cat > "$TMP/fx/go" <<'E'
[{"version":"go1.28rc1"},{"version":"go1.27.10"},{"version":"go1.27.9"},{"version":"go1.27rc3"},{"version":"go1.2.2"},{"version":"go1.20.14"},{"version":"go1.20"}]
E
cat > "$TMP/fx/node" <<'E'
[{"version":"v27.0.0-alpha.1","lts":false,"files":["linux-x64","linux-arm64"]},{"version":"v26.1.0","lts":false,"files":["linux-x64","linux-arm64"]},{"version":"v24.9.0","lts":"X","files":["linux-x64","linux-arm64"]},{"version":"v24.10.0","lts":"X","files":["src"]}]
E
cat > "$TMP/fx/java" <<'E'
{"available_releases":[8,17,21,25,27],"most_recent_lts":25,"most_recent_feature_release":27}
E
cat > "$TMP/fx/dotnet" <<'E'
{"releases-index":[{"channel-version":"12.0","latest-sdk":"12.0.100-preview.1","support-phase":"preview","release-type":"lts"},{"channel-version":"11.0","latest-sdk":"11.0.101","support-phase":"active","release-type":"sts"},{"channel-version":"10.0","latest-sdk":"10.0.405","support-phase":"active","release-type":"lts"},{"channel-version":"8.0","latest-sdk":"8.0.428","support-phase":"eol","release-type":"lts"}]}
E
printf '#!/bin/sh\necho "go version go-fixture linux/amd64"\n' > "$TMP/go/bin/go"
printf '#!/bin/sh\necho custom\n' > "$TMP/cust-1.0/bin/mytool"
chmod +x "$TMP/go/bin/go" "$TMP/cust-1.0/bin/mytool"
tar -czf "$TMP/fx/go.tgz" -C "$TMP" go; tar -czf "$TMP/fx/cust.tgz" -C "$TMP" cust-1.0
cat > "$TMP/bin/curl" <<E
#!/usr/bin/env bash
[ -e "$TMP/offline" ] && exit 6
out=/dev/stdout; url=""
while [ \$# -gt 0 ]; do case "\$1" in -o) out="\$2"; shift ;; http*) url="\$1" ;; esac; shift; done
case "\$url" in
    *go.dev/dl/?mode*) f=go ;;   *nodejs.org/dist/index.json) f=node ;;
    *adoptium*releases) f=java ;; *releases-index.json) f=dotnet ;;
    *go1.27.10.linux*|*go1.28rc1.linux*) f=go.tgz ;; *cust.tar.gz*) f=cust.tgz ;;
    *) exit 22 ;;
esac
cat "$TMP/fx/\$f" > "\$out"
E
cat > "$TMP/bin/git" <<E
#!/usr/bin/env bash
[ -e "$TMP/offline" ] && exit 128
p=v; case "\$*" in *bun*) p=bun-v ;; esac
for t in 3.16.0a3 3.15.2 3.15.10 3.12.4 3.12.16 3.1.0; do printf 'abc\trefs/tags/%s%s\n' "\$p" "\$t"; done
printf 'abc\trefs/tags/canary\n'
E
chmod +x "$TMP/bin/curl" "$TMP/bin/git"
export PATH="$TMP/bin:$PATH" WORK_DIR="$TMP/ws"
unset POTENFYR_SCRATCH LANGUAGE_VERSION RUNTIME_VERSION 2>/dev/null
mkdir -p "$WORK_DIR"

echo "== V1: resolver =="
res() { RESOLVER_CACHE_TTL="${TTL:-0}" bash resolve-version.sh "$1" "$2" 2>/dev/null; }
rc()  { res "$1" "$2" >/dev/null; echo $?; }
while IFS='|' read -r lang req want; do
    eq "$lang '$req'" "$want" "$(res "$lang" "$req")"
done <<'E'
go|1.28rc1|1.28rc1
go|go1.28RC1|1.28rc1
go|1.28.0-rc.1|1.28rc1
go|1.28rc|1.28rc1
go|1.28|1.28rc1
go|latest|1.27.10
go|rc|1.28rc1
go|1.27|1.27.10
go|1.27.x|1.27.10
go|1.2|1.2.2
go|1.20|1.20.14
go|1.20.0|1.20
golang|v1.27.9|1.27.9
nodejs|latest|26.1.0
nodejs|lts|24.9.0
nodejs|alpha|27.0.0-alpha.1
typescript|24|24.9.0
python|latest|3.15.10
python|3.12.4|3.12.4
python|3.1|3.1.0
python|3.16-dev|3.16.0a3
python3|3.16a3|3.16.0a3
bun|latest|3.15.10
bun|canary|canary
java|1.8|8
java|17.0.9|17
java|latest|27
java|lts|25
java|nightly|28-ea
java|28-ea|28-ea
dotnet|latest|10.0.405
dotnet|8|8.0.428
dotnet|8.0.11|8.0.428
dotnet|preview|12.0.100-preview.1
dotnet|LTS|10.0.405
rust|latest|stable
rust|nightly-2026-01-31|nightly-2026-01-31
odin|dev-2026-12a|dev-2026-12a
php|8.2|8.2
E
for bad in 'bad!!' '1.2;id' '../etc' '$(id)' '1.2/3' '^20'; do eq "rejects '$bad'" 64 "$(rc go "$bad")"; done
eq "unknown release is refused" 65 "$(rc go 1.99)"
eq "unknown patch is refused" 65 "$(rc go 1.27.99)"
TTL=600 res go 1.27 >/dev/null; touch "$TMP/offline"
touch -d '2 days ago' "$WORK_DIR"/.cache/version-resolver.v2/*
eq "outage: last known answer" "1.27.10" "$(TTL=600 res go 1.27)"
eq "outage: exact version passes" "1.27.5" "$(res go 1.27.5)"
eq "outage: keyword without history fails" 65 "$(rc nodejs latest)"
rm -f "$TMP/offline"

echo "== V2: installer =="
cp resolve-version.sh install-runtime.sh "$TMP/"
RT="$TMP/ws/.runtimes"
inst() { bash "$TMP/install-runtime.sh" "$1" "$2" "$RT" >"$TMP/inst.log" 2>&1; }
inst golang 1.28rc1; eq "go 1.28rc1 installs" 0 $?
eq "marker names version and bin dir" "1.28rc1|$RT/go1.28rc1/bin" "$(cat "$RT/.active/go")"
LANGUAGE_VERSION=3.12 inst go latest
eq "LANGUAGE_VERSION does not leak into other engines" "1.27.10|$RT/go1.27.10/bin" "$(cat "$RT/.active/go")"
inst go 1.27.9; eq "failed download is reported" 1 $?
eq "failed download keeps the active version" "1.27.10|$RT/go1.27.10/bin" "$(cat "$RT/.active/go")"
inst custom 'https://example.com/cust.tar.gz?sig=a/b'; eq "custom URL is accepted" 0 $?
eq "custom archive bin is active" "$RT/custom/bin" "$(cut -d'|' -f2 "$RT/.active/custom")"
eq "scratch is cleaned" "" "$(ls "$WORK_DIR/.scratch")"

echo "== V3: launcher =="
python3 tests/extract_funcs.py run.sh > "$TMP/f.sh" 2>/dev/null || python tests/extract_funcs.py run.sh > "$TMP/f.sh"
# shellcheck disable=SC1090
source "$TMP/f.sh"
info() { echo "$*"; }; log() { echo "$*"; }; warn() { echo "$*"; }; _egg_error_log() { :; }
for c in golang:1.28rc1:go1.28 golang:1.27.10:go1.27 python:3.16.0a3:py3.16 nodejs:26.1.0:node26 dotnet:10.0.405:net10.0 rust:1.80:rust-1.80 rust:nightly-2026-01-31:rust-nightly java:21:jdk21; do
    IFS=: read -r l v w <<<"$c"; eq "series of $l $v" "$w" "$(env_series_of "$l" "$v")"
done
DETECTED_LANG=golang RUNNER=auto EXTRA_RUNTIMES="" SKIP_RUNTIMES="" CUSTOM_RUNTIME_URL=""
RUNTIME_VERSION_RESOLVED=1.27.10
eq "requested version found" "$RT/go1.27.10/bin" "$(active_runtime_bin golang 1.27.10)"
eq "other version is not 'active'" "" "$(active_runtime_bin golang 1.28rc1)"
eq "requested go is first on PATH" "$RT/go1.27.10/bin/go" "$(build_isolated_environment; PATH="$PATH" command -v go)"
RESOLVED_CACHE_DIR="$TMP" RUNTIME_VERSION='bad!!'
cp resolve-version.sh "$TMP/r.sh"
eq "a rejected version yields nothing on stdout" "" \
    "$(eval "$(declare -f resolve_runtime_version | sed "s#/usr/local/bin/resolve-version.sh#$TMP/r.sh#")"; resolve_runtime_version golang 2>/dev/null)"
LANGUAGE=python3; eq "LANGUAGE alias" python "$(detect_language)"
cd "$TMP/ws" || exit 1
DEV_MODE=0 CUSTOM_COMMAND="" EXTRA_ARGS="" MAIN_FILE=auto; touch main.go go.mod helper.go
RESOLVED_MAIN="$(resolve_main_file)"; eq "go module runs the package" "go run ./. " "$(construct_run_cmd)"
DETECTED_LANG=lua; touch bot.lua; eq "lua entry file" bot.lua "$(resolve_main_file)"
cd "$ROOT" || exit 1

echo "== V4: entrypoint pins =="
{ python3 tests/extract_funcs.py entrypoint.sh 2>/dev/null || python tests/extract_funcs.py entrypoint.sh; } > "$TMP/e.sh"
sed -n '/^# --- Resolved Startup Value Pinning/,/^unset _key _cur _pval/p' entrypoint.sh > "$TMP/pins.sh"
pin() { # pin <pinned> <previous language> <LANGUAGE> <RUNTIME_VERSION> [LANGUAGE_VERSION] -> effective version
    ( source "$TMP/e.sh"; info() { :; }
      ACTIVE_WORK_DIR="$TMP/pin"; CONF_FILE="$ACTIVE_WORK_DIR/conf"; mkdir -p "$ACTIVE_WORK_DIR/.environments"
      printf 'RUNTIME_VERSION=%s\n' "$1" > "$CONF_FILE"; printf '%s|x|y\n' "$2" > "$ACTIVE_WORK_DIR/.environments/active"
      LANGUAGE="$3" RUNTIME_VERSION="$4" LANGUAGE_VERSION="${5:-}" RUNNER=auto MAIN_FILE=auto
      source "$TMP/pins.sh"; echo "$RUNTIME_VERSION" )
}
eq "good pin is reused" 1.27.5 "$(pin 1.27.5 golang go latest)"
eq "pre-release pinned from 'latest' is dropped" latest "$(pin 1.28rc1 golang go latest)"
eq "console text pinned as version is dropped" latest "$(pin '</> prog-language-eggs' golang go latest)"
eq "pin of another language is dropped" latest "$(pin 1.27.5 golang python latest)"
eq "panel value wins over the pin" 1.28rc1 "$(pin 1.27.5 golang go 1.28rc1)"
eq "LANGUAGE_VERSION fills a placeholder" 3.12 "$(pin 3.15.3 python python latest 3.12)"

echo; echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
