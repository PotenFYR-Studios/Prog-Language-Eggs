#!/usr/bin/env bash
# EXTRA_RUNTIMES must wait for its installers only, never for the console logger
# or other background jobs, which live as long as the server. No Docker needed.
set -u
cd "$(dirname "$0")/.." || exit 1
tmp=$(mktemp -d) || exit 1
trap 'rm -rf -- "${tmp:?}"' EXIT
FAIL=0

mkdir "$tmp/tools"
cat > "$tmp/tools/install-runtime.sh" <<'EOF'
#!/usr/bin/env bash
sleep 1
echo "$1@$2" >> "$STUB_DONE"
[ "$1" != badlang ]
EOF
chmod +x "$tmp/tools/install-runtime.sh"

# The unmodified companion block: from its EXTRA_RUNTIMES guard to the closing fi.
block() { awk '/^if \[ -n "\$\{EXTRA_RUNTIMES:-\}" \]/{on=1} on{print} on&&/^fi$/{exit}' "$1"; }

check() { # check <script> <EXTRA_RUNTIMES> <expected installs> <expected failure warnings>
    local work="$tmp/$1.$RANDOM" rc=0
    mkdir "$work"
    {
        cat <<'EOF'
log() { echo "$*"; }; info() { echo "$*"; }; ok() { echo "$*"; }; warn() { echo "WARN $*"; }
_egg_error_log() { :; }; build_isolated_environment() { :; }; _runtime_canon() { echo "$1"; }
runtime_skipped() { [ "$1" = skipme ]; }
sleep 30 & bg=$!
exec > >(tee -a "$WORK_DIR/console.log") 2>&1
EOF
        block "$1" | sed "s#/usr/local/bin/install-runtime.sh#$tmp/tools/install-runtime.sh#g"
        echo 'echo BOOT CONTINUED; kill "$bg"'
    } > "$work/boot.sh"
    grep -q 'install-runtime.sh' "$work/boot.sh" || { echo "  FAIL: $1 block not found"; FAIL=1; return; }
    STUB_DONE="$work/done" WORK_DIR="$work" ACTIVE_WORK_DIR="$work" TOOLS_DIR="$tmp/tools" RUNTIME_BASE="$work" \
        EXTRA_RUNTIMES="$2" timeout 8 bash "$work/boot.sh" > "$work/out" 2>&1 || rc=$?
    local installs warnings
    installs=$(cat "$work/done" 2>/dev/null | wc -l); warnings=$(grep -c '^WARN' "$work/out")
    if [ "$rc" = 0 ] && grep -q 'BOOT CONTINUED' "$work/out" && [ "$installs" -eq "$3" ] && [ "$warnings" -eq "$4" ]; then
        echo "  PASS: $1 EXTRA_RUNTIMES=$2"
    else
        echo "  FAIL: $1 EXTRA_RUNTIMES=$2 (exit $rc, installs $installs, warnings $warnings)"; FAIL=1
    fi
}

for script in entrypoint.sh run.sh; do
    check "$script" 'stublang' 1 0
    check "$script" 'stublang@3.12, badlang' 2 1
    check "$script" 'skipme' 0 0
done
exit "$FAIL"
