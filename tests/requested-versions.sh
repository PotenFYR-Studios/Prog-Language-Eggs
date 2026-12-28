#!/usr/bin/env bash
# Installs one *requested* version of every installable language and runs a real
# program (or the tool itself) with it. Runs inside the image, needs network:
#   docker run --rm -v "$PWD/tests:/t:ro" <image> bash /t/requested-versions.sh
set -uo pipefail
export WORK_DIR="${WORK_DIR:-/home/container}" DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1
BASE=/opt/runtimes
OUT="$(mktemp -d)"

run_with() { # run_with <language>: executes in an empty directory, new runtime first on PATH
    case "$1" in
        node)   echo 'console.log(process.version)' > a.js; node a.js ;;
        bun)    echo 'console.log(Bun.version)' > a.ts; bun run a.ts ;;
        deno)   echo 'console.log(Deno.version.deno)' > a.ts; deno run a.ts ;;
        python) echo 'import sys, ssl, sqlite3; print(sys.version)' > a.py; python3 a.py ;;
        java)   echo 'public class A { public static void main(String[] a) { System.out.println(System.getProperty("java.version")); } }' > A.java
                javac A.java && java A ;;
        go)     printf 'module a\n\ngo 1.27.5\n' > go.mod
                printf 'package main\n\nimport "runtime"\n\nfunc main() { println(runtime.Version()) }\n' > main.go; go run . ;;
        rust)   echo 'fn main() { println!("ran"); }' > a.rs; rustc a.rs && ./a && rustc --version ;;
        dotnet) export DOTNET_ROOT="${BIN}"; dotnet new console -o app >/dev/null && dotnet run --project app && dotnet --version ;;
        zig)    printf 'pub fn main() void {}\n' > a.zig; zig run a.zig && zig version ;;
        swift)  echo 'print("ran")' > a.swift; swiftc a.swift -o a && ./a && swift --version ;;
        julia)  julia -e 'println(VERSION)' ;;
        dart)   echo 'void main() => print("ran");' > a.dart; dart run a.dart && dart --version ;;
        nim)    echo 'echo NimVersion' > a.nim; nim c -r --hints:off a.nim ;;
        gleam)  gleam --version ;;
        odin)   printf 'package main\nimport "core:fmt"\nmain :: proc() { fmt.println("ran") }\n' > a.odin; odin run a.odin -file && odin version ;;
    esac
}

one() { # one <language> <request> <expected text in the output>
    local lang="$1" dir="${OUT}/$1"
    mkdir -p "${dir}/w"
    {
        bash /usr/local/bin/install-runtime.sh "${lang}" "$2" "${BASE}" || { echo "install failed"; return 1; }
        BIN="$(cut -d'|' -f2 "${BASE}/.active/${lang}")" || return 1
        cd "${dir}/w" && PATH="${BIN}:${PATH}" && run_with "${lang}" > ../run 2>&1
        local rc=$?
        cat ../run
        [ "${rc}" -eq 0 ] && grep -qF -- "$3" ../run && : > ../ok
    } > "${dir}/log" 2>&1
}

# Three at a time: these are large downloads and compilers.
while read -r lang req want; do
    while [ "$(jobs -rp | wc -l)" -ge 3 ]; do wait -n; done
    one "${lang}" "${req}" "${want}" &
done <<'E'
node 22.11.0 v22.11.0
bun 1.2.2 1.2.2
deno 2.1.4 2.1.4
python 3.12.4 3.12.4
java 17.0.9 17.0.9
go 1.28rc1 go1.28rc1
rust 1.80.1 1.80.1
dotnet 8.0.404 8.0.404
zig 0.13.0 0.13.0
swift 6.0.3 6.0.3
julia 1.10.4 1.10.4
dart 3.5.4 3.5.4
nim 2.2.0 2.2.0
gleam 1.6.0 1.6.0
odin latest dev-
E
wait

FAIL=0
for dir in "${OUT}"/*/; do
    lang="$(basename "${dir}")"
    if [ -f "${dir}/ok" ]; then echo "  PASS: ${lang}"
    else echo "  FAIL: ${lang}"; tail -n 25 "${dir}/log" | sed 's/^/      /'; FAIL=$((FAIL + 1)); fi
done
echo "Requested versions failed: ${FAIL}"
[ "${FAIL}" -eq 0 ]
