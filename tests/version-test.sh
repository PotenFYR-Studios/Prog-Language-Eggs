#!/usr/bin/env bash
# Offline test suite (no docker, no network) for runtime version handling:
#   V1 resolve-version.sh  validation, keywords, series, pre-releases, outages
#   V2 install-runtime.sh  install, active marker, custom URL, failed download
#   V4 entrypoint.sh       pinned versions: reuse good ones, drop broken ones
#   V3 run.sh              activation of the requested version, series names
#   V5 self-update          installer/resolver refresh, broken downloads, egg version
# curl and git are replaced by stubs that serve small fixture feeds.
set -u
cd "$(dirname "$0")/.."
ROOT="$PWD"
GIT="$(command -v git)"   # the real one; a stub shadows it below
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
echo '{"releases":["jdk-17.0.4.1+1","jdk-17.0.4+8"]}' > "$TMP/fx/java17.0.4"
echo '{"releases":["jdk8u392-b08"]}' > "$TMP/fx/java8.0.392"
echo '{"releases":[{"sdk":{"version":"8.0.428"},"sdks":[{"version":"8.0.428"},{"version":"8.0.404"}]}]}' > "$TMP/fx/dotnet8"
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
case "\$*" in *http_code*)   # rust toolchain probe
    case "\$*" in *channel-rust-1.80*|*2026-01-31/channel-rust-nightly*) echo 200 ;; *) echo 404 ;; esac; exit 0 ;;
esac
while [ \$# -gt 0 ]; do case "\$1" in -o) out="\$2"; shift ;; http*) url="\$1" ;; esac; shift; done
case "\$url" in
    *go.dev/dl/?mode*) f=go ;;   *nodejs.org/dist/index.json) f=node ;;
    *adoptium*available_releases) f=java ;; *releases-index.json) f=dotnet ;;
    *version=%5B17.0.4,17.0.5*) f=java17.0.4 ;; *version=%5B8.0.392,8.0.393*) f=java8.0.392 ;;
    *8.0/releases.json) f=dotnet8 ;; */egg/*.sh) f="egg/\${url##*/}" ;;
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
printf 'abc\trefs/tags/canary\nabc\trefs/tags/dev-2026-12a\n'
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
java|17.0.4|17.0.4+8
java|8u392|8u392-b08
java|1.8.0_392|8u392-b08
java|8u392-b08|8u392-b08
java|latest|27
java|lts|25
java|nightly|28-ea
java|28-ea|28-ea
dotnet|latest|10.0.405
dotnet|8|8.0.428
dotnet|8.0.11|8.0.428
dotnet|8.0.404|8.0.404
dotnet|preview|12.0.100-preview.1
dotnet|LTS|10.0.405
rust|latest|stable
rust|1.80|1.80
rust|1.80.1|1.80.1
rust|nightly-2026-01-31|nightly-2026-01-31
odin|dev-2026-12a|dev-2026-12a
php|8.2|8.2
E
for bad in 'bad!!' '1.2;id' '../etc' '$(id)' '1.2/3' '^20'; do eq "rejects '$bad'" 64 "$(rc go "$bad")"; done
eq "unknown release is refused" 65 "$(rc go 1.99)"
eq "unknown patch is refused" 65 "$(rc go 1.27.99)"
eq "unknown rust is refused before installing" 65 "$(rc rust 1.999.0)"
eq "unknown rust nightly is refused" 65 "$(rc rust nightly-2026-02-31)"
eq "unknown JDK build is refused" 65 "$(rc java 17.0.99)"
eq "unknown .NET SDK is refused" 65 "$(rc dotnet 8.0.999)"
eq "unknown Odin release is refused" 65 "$(rc odin dev-2020-01)"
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
printf '#!/bin/sh\necho "libatomic.so.1: cannot open shared object file"; exit 127\n' > "$RT/go1.28rc1/bin/go"
inst go 1.28rc1; eq "a runtime that cannot run is refused" 1 $?
eq "and is not activated" "1.27.10|$RT/go1.27.10/bin" "$(cat "$RT/.active/go")"
inst custom 'https://example.com/cust.tar.gz?sig=a/b'; eq "custom URL is accepted" 0 $?
eq "custom archive bin is active" "$RT/custom/bin" "$(cut -d'|' -f2 "$RT/.active/custom")"
eq "scratch is cleaned" "" "$(ls "$WORK_DIR/.scratch")"

echo "== V3: launcher =="
python3 tests/extract_funcs.py run.sh > "$TMP/f.sh" 2>/dev/null || python tests/extract_funcs.py run.sh > "$TMP/f.sh"
# shellcheck disable=SC1090
source "$TMP/f.sh"
info() { echo "$*"; }; log() { echo "$*"; }; warn() { echo "$*"; }; _egg_error_log() { :; }
for c in golang:1.28rc1:go1.28 golang:1.27.10:go1.27 python:3.16.0a3:py3.16 nodejs:26.1.0:node26 dotnet:10.0.405:net10.0 rust:1.80:rust-1.80 rust:nightly-2026-01-31:rust-nightly java:21:jdk21 java:17.0.4+8:jdk17 java:8u392-b08:jdk8; do
    IFS=: read -r l v w <<<"$c"; eq "series of $l $v" "$w" "$(env_series_of "$l" "$v")"
done
DETECTED_LANG=golang RUNNER=auto EXTRA_RUNTIMES="" SKIP_RUNTIMES="" CUSTOM_RUNTIME_URL=""
RUNTIME_VERSION_RESOLVED=1.27.10
eq "requested version found" "$RT/go1.27.10/bin" "$(active_runtime_bin golang 1.27.10)"
eq "other version is not 'active'" "" "$(active_runtime_bin golang 1.28rc1)"
eq "requested go is first on PATH" "$RT/go1.27.10/bin/go" "$(build_isolated_environment; PATH="$PATH" command -v go)"
RESOLVED_CACHE_DIR="$TMP" RUNTIME_VERSION='bad!!'
eq "a rejected version yields nothing on stdout" "" \
    "$(TOOLS_DIR="$ROOT"; resolve_runtime_version golang 2>/dev/null)"
LANGUAGE=python3; eq "LANGUAGE alias" python "$(detect_language)"
cd "$TMP/ws" || exit 1
DEV_MODE=0 CUSTOM_COMMAND="" EXTRA_ARGS="" MAIN_FILE=auto; touch main.go go.mod helper.go
RESOLVED_MAIN="$(resolve_main_file)"; eq "go module runs the package" "go run ./. " "$(construct_run_cmd)"
mkdir -p src; touch src/app.ts src/main.ts index.js
main_for() { DETECTED_LANG="$1"; printf '{"scripts":{"start":"%s"}}' "$2" > package.json; resolve_main_file; }
eq "bun start script" src/main.ts "$(main_for bun 'bun src/main.ts')"
eq "typescript start script" src/main.ts "$(main_for typescript 'tsx --enable-source-maps ./src/main.ts')"
eq "start script that is not a plain file" index.js "$(main_for nodejs 'next start')"
eq "start script with a missing file" src/app.ts "$(main_for typescript 'node dist/main.js')"
rm -rf src index.js package.json
DETECTED_LANG=lua; touch bot.lua; eq "lua entry file" bot.lua "$(resolve_main_file)"
cd "$ROOT" || exit 1

echo "== V3b: .env reaches the app =="
mkdir -p "$TMP/env"; cat > "$TMP/env/show" <<'E'
#!/usr/bin/env bash
for k in "$@"; do printf '%s=<%s>\n' "$k" "${!k-unset}"; done
E
cat > "$TMP/env/.env" <<'E'
# comment
PF_URL=postgres://u:p#1$x@db:5432/app?sslmode=disable
export PF_NOTE = plain text   # trailing comment
PF_EMPTY= # nothing
PF_JSON='{"a": "b # c"}'
PF_KEY="-----BEGIN-----\nMIIabc==\n-----END-----"
PF_MULTI="one
PF_JUNK=two"
PF_CMD=$(touch pwned)
PF_PANEL=from-file
PF_DUP=1
PF_DUP=2
UID=5
E
printf 'PF_CRLF=win\r\nPF_LAST=end' >> "$TMP/env/.env"
envrun() { ( cd "$TMP/env" && export PF_PANEL=from-panel && WORK_DIR="$PWD" run_with_env "bash ./show $*" 2>&1 | grep -v '^Loaded' ); }
eq "url with # and \$ is literal" 'PF_URL=<postgres://u:p#1$x@db:5432/app?sslmode=disable>' "$(envrun PF_URL)"
eq "export prefix, spaces, comment" 'PF_NOTE=<plain text>' "$(envrun PF_NOTE)"
eq "empty value" 'PF_EMPTY=<>' "$(envrun PF_EMPTY)"
eq "quoted JSON" 'PF_JSON=<{"a": "b # c"}>' "$(envrun PF_JSON)"
eq "\\n in double quotes" $'PF_KEY=<-----BEGIN-----\nMIIabc==\n-----END----->' "$(envrun PF_KEY)"
eq "multi-line value" $'PF_MULTI=<one\nPF_JUNK=two>\nPF_JUNK=<unset>' "$(envrun PF_MULTI PF_JUNK)"
eq "values are never executed" 'PF_CMD=<$(touch pwned)> no' "$(envrun PF_CMD) $([ -e "$TMP/env/pwned" ] && echo yes || echo no)"
eq "panel value wins, last duplicate wins" $'PF_PANEL=<from-panel>\nPF_DUP=<2>' "$(envrun PF_PANEL PF_DUP)"
eq "CRLF and missing final newline" $'PF_CRLF=<win>\nPF_LAST=<end>' "$(envrun PF_CRLF PF_LAST)"
eq "AUTO_ENV_INJECT=0 turns it off" 'PF_DUP=<unset>' "$(AUTO_ENV_INJECT=0; envrun PF_DUP)"
hook="$(cd "$TMP/env" || exit; export WORK_DIR="$PWD"; PF_LAST=launcher; echo 'NODE_ENV=production' >> .env.hook; { cat .env; echo; cat .env.hook; } > .env.new; cp .env .env.bak; mv .env.new .env; rm .env.hook; unset NODE_ENV
    run_with_env 'echo "$PF_DUP $PF_LAST ${NODE_ENV-none}"; export PF_MADE=kept; false' hook; echo "rc=$? made=$PF_MADE dup=${PF_DUP-gone} last=$PF_LAST"; mv .env.bak .env)"
eq "hook gets .env and cleans up after itself" $'2 launcher none\nrc=1 made=kept dup=gone last=launcher' "$hook"
echo 'PF_DUP=local' > "$TMP/env/.env.local"; echo 'PF_LAST=x' > "$TMP/env/.env.example"
eq "other languages ignore .env.local" 'PF_DUP=<2>' "$(envrun PF_DUP)"
touch "$TMP/env/package.json"
eq "a framework's .env.local keeps priority" $'PF_DUP=<unset>\nPF_LAST=<end>' "$(envrun PF_DUP PF_LAST)"
echo 'web: bash ./show PF_LAST' > "$TMP/env/Procfile"
for l in 0 1; do
    eq "Procfile process gets .env (PROCFILE_LOGS=$l)" yes "$(cd "$TMP/env" || exit; export WORK_DIR="$PWD" PROCFILE_LOGS=$l PROCFILE_RESTART=0 PROC_PIDS="" PROC_NAMES="" PROC_FAILED=""
        run_procfile 2>&1 | grep -q 'PF_LAST=<end>' && echo yes || echo no)"
done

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

echo "== V5: self-update =="
mkdir -p "$TMP/fx/egg" "$TMP/up"; cp install-runtime.sh resolve-version.sh "$TMP/fx/egg/"
upd() { ( TOOLS_DIR=image POTENFYR_SCRATCH="$TMP/up"; refresh_tools https://x.test/egg; echo "$? ${TOOLS_DIR#"$TMP/up"/}" ); }
eq "installer and resolver are refreshed" "0 tools" "$(upd)"
eq "refreshed copy is complete" "" "$(diff <(tr -d '\r' < resolve-version.sh) "$TMP/up/tools/resolve-version.sh")"
printf '#!/bin/bash\n# PotenFYR Studios\nif then\n' > "$TMP/fx/egg/resolve-version.sh"
eq "broken script is refused, image copy stays" "1 image" "$(upd)"
echo '<html>PotenFYR Studios</html>' > "$TMP/fx/egg/resolve-version.sh"
eq "HTML page is refused" "1 image" "$(upd)"
eq "pair is replaced together or not at all" "" "$(diff <(tr -d '\r' < install-runtime.sh) "$TMP/up/tools/install-runtime.sh")"
# Panels show exported_at as the egg version, so it must move with every change.
if [ "$("$GIT" rev-parse --is-shallow-repository 2>/dev/null)" = "false" ]; then
    changed="$("$GIT" log -1 --format=%ct -- egg-programming-multi.json)"
    stamp="$(date -d "$(sed -nE 's/.*"exported_at": "([^"]+)".*/\1/p' egg-programming-multi.json)" +%s)"
    eq "exported_at is not older than the last egg change" yes "$([ $((stamp + 172800)) -ge "$changed" ] && echo yes || echo no)"
fi

echo; echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
