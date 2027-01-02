#!/bin/bash
# =============================================================================
#  Multi-Language Eggs - Multi-Language Launcher
#  By PotenFYR Studios (https://github.com/PotenFYR-Studios/Prog-Language-Eggs)
#
#  Multi-Panel Compatibility:
#    - Pterodactyl Panel (Wings)
#    - Pelican Panel
#    - Feather Panel (feather-panel / renoki-co)
#    - PufferPanel
#    - Jexactyl / Wisp
#    - Standalone Docker & Kubernetes
# =============================================================================

# --- Visual theme -------------------------------------------------------------
# Default: Prog-Language Eggs agent theme (agent-style console output).
# Restore the previous PotenFYR theme with CLI_THEME=classic.
CLI_THEME="${CLI_THEME:-prog}"
C_RESET=$'\033[0m'
C_BOLD=$'\033[1m'
C_CYAN=$'\033[36m'
C_GREEN=$'\033[32m'
C_YELLOW=$'\033[33m'
C_RED=$'\033[31m'
C_MAGENTA=$'\033[35m'
C_BLUE=$'\033[34m'
C_WHITE=$'\033[37m'
C_DIM=$'\033[2m'
C_GOLD=$'\033[33m'
C_LIME=$'\033[92m'

# --- Troubleshooting infrastructure ---------------------------------------------
# phase(): clean dim section headers so boot logs are scannable top-to-bottom.
# _egg_error_log(): central append-only error journal (egg-level failures only)
# at .logs/launcher-errors.log - shared with the entrypoint, survives panel
# scrollback loss. Call sites: git failures, runtime installs, dependency
# installs, health checks, crashes.
phase() { printf "\n%b── %s %b\n" "${C_DIM}" "$*" "────────────────────────${C_RESET}"; }

ERROR_LOG=""
_egg_error_log() {
    if [ -z "${ERROR_LOG}" ]; then
        local d="${WORK_DIR:-${PWD}}/.logs"
        if mkdir -p "${d}" 2>/dev/null && [ -w "${d}" ]; then
            ERROR_LOG="${d}/launcher-errors.log"
        else
            ERROR_LOG="/dev/stderr"
        fi
    fi
    printf '[%s] [%s] [panel=%s] %s\n' \
        "$(date '+%Y-%m-%dT%H:%M:%S%z' 2>/dev/null || date)" \
        "${1:-launcher}" "${PANEL_TYPE:-unknown}" "${2:-unknown error}" \
        >> "${ERROR_LOG}" 2>/dev/null || true
}

if [ "${CLI_THEME}" = "classic" ]; then
    log()   { printf "%b %b\n" "${C_CYAN}${C_BOLD}[PotenFYR]${C_RESET}" "$*"; }
    ok()    { printf "%b %b\n" "${C_GREEN}${C_BOLD}[PotenFYR][✓]${C_RESET}" "$*"; }
    warn()  { printf "%b %b\n" "${C_YELLOW}${C_BOLD}[PotenFYR][!]${C_RESET}" "${C_YELLOW}$*${C_RESET}"; }
    fail()  { printf "%b %b\n" "${C_RED}${C_BOLD}[PotenFYR][✗]${C_RESET}" "${C_RED}$*${C_RESET}"; _egg_error_log "launcher" "$*"; exit 1; }
    info()  { printf "%b %b\n" "${C_BLUE}${C_BOLD}[PotenFYR][i]${C_RESET}" "$*"; }
else
    log()   { printf "%b %b\n" "${C_LIME}${C_BOLD}</> prog-language-eggs${C_RESET}${C_DIM} ▸${C_RESET}" "$*"; }
    ok()    { printf "%b %b\n" "${C_LIME}${C_BOLD}</> prog-language-eggs ✔${C_RESET}" "${C_GREEN}$*${C_RESET}"; }
    warn()  { printf "%b %b\n" "${C_GOLD}${C_BOLD}</> prog-language-eggs ⚠${C_RESET}" "${C_YELLOW}$*${C_RESET}"; }
    fail()  { printf "%b %b\n" "${C_RED}${C_BOLD}</> prog-language-eggs ✖${C_RESET}" "${C_RED}$*${C_RESET}"; _egg_error_log "launcher" "$*"; exit 1; }
    info()  { printf "%b %b\n" "${C_CYAN}${C_BOLD}</> prog-language-eggs ℹ${C_RESET}" "$*"; }
fi

# --- Security baseline ----------------------------------------------------------
# No world-writable files from the launcher; no core dumps eating disk space.
umask 022
ulimit -c 0 2>/dev/null || true

# --- Process Lifecycle Management & Signal Handling ---
RUN_LOOP=1
CHILD_PID=0
HEALTH_PID=""
PROC_PIDS=""
SLEEP_PID=0
GIT_WATCHER_PID=""
POST_RUN_COMMAND="${POST_RUN_COMMAND:-}"

# Recursively discover all child and descendant PIDs of a process
get_all_child_pids() {
    local parent="$1"
    [ -z "${parent}" ] && return 0
    local children
    children=$(pgrep -P "${parent}" 2>/dev/null || true)
    if [ -z "${children}" ] && [ -d "/proc" ]; then
        children=$(awk -v p="${parent}" '$1 == "PPid:" && $2 == p {print FILENAME}' /proc/[0-9]*/status 2>/dev/null | awk -F/ '{print $3}' || true)
    fi
    for child in ${children}; do
        get_all_child_pids "${child}"
        echo "${child}"
    done
}

# Container-wide sweep for orphaned processes (pm2 god daemons, detached
# workers, double-forked helpers, background spawners) that escaped every
# tracked process tree - they keep serving even after the main app dies.
#   sweep_stray_processes graceful -> TERM, wait, escalate to KILL (panel stop)
#   sweep_stray_processes quick    -> immediate SIGKILL (pre-start port cleanup)
# Excludes: the main shell, console-mirror helpers, and the stdin watcher.
sweep_stray_processes() {
    local mode="${1:-graceful}" _me="$$" _p _name _killed=0
    [ -d "/proc" ] || return 0
    for _p in $(ps -eo pid=,ppid= 2>/dev/null | awk -v me="${_me}" '$2 == 1 && $1 != me {print $1}'); do
        [ -n "${_p}" ] && [ "${_p}" -gt 1 ] 2>/dev/null || continue
        [ "${_p}" = "${STOP_WATCHER_PID:-0}" ] && continue
        [ "${_p}" = "${GIT_WATCHER_PID:-0}" ] && continue
        _name="$(ps -o comm= -p "${_p}" 2>/dev/null || echo '')"
        case "${_name}" in
            ""|tee|stdbuf|ps|awk|sed|grep|Xvfb) continue ;;   # "" = already gone (our own ps pipeline)
        esac
        if [ "${mode}" = "quick" ]; then
            kill -9 "${_p}" 2>/dev/null || true
        else
            terminate_process_tree "${_p}" 2
        fi
        _killed=$((_killed + 1))
    done
    if [ "${_killed}" -gt 0 ]; then
        log "Swept ${_killed} stray process(es) (pm2 daemons / detached workers)."
        _egg_error_log "launcher" "swept ${_killed} stray process(es) during ${mode} sweep" >/dev/null 2>&1 || true
    fi
    return 0
}

# Gracefully terminate a process and its full process tree, escalating to SIGKILL
terminate_process_tree() {
    local root_pid="$1"
    local timeout="${2:-5}"
    [ -z "${root_pid}" ] || [ "${root_pid}" -le 1 ] 2>/dev/null && return 0
    kill -0 "${root_pid}" 2>/dev/null || return 0

    local pids
    pids="$(get_all_child_pids "${root_pid}") ${root_pid}"

    # Step 1: Send SIGTERM and SIGINT for graceful stop across entire tree
    for p in ${pids}; do
        kill -TERM "${p}" 2>/dev/null || true
        kill -INT "${p}" 2>/dev/null || true
    done

    # Step 2: Poll every 0.2s for graceful exit
    local waited=0
    local max_wait=$((timeout * 5))
    while kill -0 "${root_pid}" 2>/dev/null && [ "${waited}" -lt "${max_wait}" ]; do
        sleep 0.2
        waited=$((waited + 1))
    done

    # Step 3: Escalate to SIGKILL if any process in the tree remains alive
    if kill -0 "${root_pid}" 2>/dev/null; then
        pids="$(get_all_child_pids "${root_pid}") ${root_pid}"
        for p in ${pids}; do
            kill -KILL "${p}" 2>/dev/null || true
            kill -9 "${p}" 2>/dev/null || true
        done
        sleep 0.3
    fi

    # Step 4: Reap child
    wait "${root_pid}" 2>/dev/null || true
}

# run_with_env <command> [hook]: runs a user command with the values of .env in
# its environment, because most languages never read that file themselves. Values
# are taken literally (never executed) and anything already set, e.g. by the
# panel, wins. The app itself must be started in a subshell. A hook (pre-run,
# build, ...) may run in the launcher, so its exports and cd still carry over:
# launcher variables are then left alone and the loaded values removed again.
run_with_env() {
    local _pf_cmd="$1" _pf_line _pf_key _pf_val _pf_q _pf_end _pf_f _pf_seen=" " _pf_layers=() _pf_rc
    local -A _pf_loaded=()
    if [ "${AUTO_ENV_INJECT:-1}" = "1" ] && [ -r "${WORK_DIR}/.env" ]; then
        # Node, PHP and Ruby frameworks let .env.local & co. override .env, but
        # never the real environment: leave keys defined there to the framework.
        if [ -f "${WORK_DIR}/package.json" ] || [ -f "${WORK_DIR}/composer.json" ] || [ -f "${WORK_DIR}/Gemfile" ]; then
            for _pf_f in "${WORK_DIR}"/.env.*; do
                case "${_pf_f}" in *.example|*.sample|*.template|*.dist) continue ;; esac
                [ -f "${_pf_f}" ] && _pf_layers+=("${_pf_f}")
            done
        fi
        while IFS= read -r _pf_line || [ -n "${_pf_line}" ]; do
            _pf_line="${_pf_line%$'\r'}"
            [[ "${_pf_line}" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=[[:space:]]*(.*)$ ]] || continue
            _pf_key="${BASH_REMATCH[2]}"; _pf_val="${BASH_REMATCH[3]}"; _pf_q="${_pf_val:0:1}"
            case "${_pf_q}" in
                \"|\')
                    # Quoted: up to the closing quote, which may be lines away.
                    _pf_val="${_pf_val:1}"; _pf_end="^(.*)${_pf_q}[[:space:]]*(#.*)?\$"
                    while ! [[ "${_pf_val}" =~ ${_pf_end} ]]; do
                        IFS= read -r _pf_line || [ -n "${_pf_line}" ] || break
                        _pf_val+=$'\n'"${_pf_line%$'\r'}"
                    done
                    if ! [[ "${_pf_val}" =~ ${_pf_end} ]]; then
                        warn ".env: the quote opened in ${_pf_key} is never closed - ignoring it and the lines after it."
                        continue
                    fi
                    _pf_val="${BASH_REMATCH[1]}"
                    if [ "${_pf_q}" = '"' ]; then
                        _pf_val="${_pf_val//\\n/$'\n'}"; _pf_val="${_pf_val//\\\"/\"}"
                    fi ;;
                \#) _pf_val="" ;;
                *)
                    _pf_val="${_pf_val%%[[:space:]]#*}"
                    _pf_val="${_pf_val%"${_pf_val##*[![:space:]]}"}" ;;
            esac
            case "${_pf_seen}" in
                *" ${_pf_key} "*) ;;
                *) printenv "${_pf_key}" >/dev/null && continue
                   if [ "${2:-}" = "hook" ]; then
                       # NODE_ENV=production would make npm skip build tools.
                       [ "${_pf_key}" = "NODE_ENV" ] || [ -n "${!_pf_key+x}" ] && continue
                   fi
                   [ "${#_pf_layers[@]}" -gt 0 ] && grep -qE "^[[:space:]]*(export[[:space:]]+)?${_pf_key}[[:space:]]*=" "${_pf_layers[@]}" && continue ;;
            esac
            # Fails only for bash's read-only names (UID, ...); those are skipped.
            { export "${_pf_key}=${_pf_val}"; } 2>/dev/null && { _pf_seen+="${_pf_key} "; _pf_loaded["${_pf_key}"]="${_pf_val}"; }
        done < "${WORK_DIR}/.env"
        [ "${_pf_seen}" = " " ] || [ "${2:-}" = "hook" ] || log "Loaded from .env:${_pf_seen% }"
    fi
    eval "${_pf_cmd}"; _pf_rc=$?
    if [ "${2:-}" = "hook" ]; then
        for _pf_key in "${!_pf_loaded[@]}"; do
            [ "${!_pf_key-}" = "${_pf_loaded[${_pf_key}]}" ] && unset "${_pf_key}"
        done
    fi
    return "${_pf_rc}"
}

handle_signal() {
    # Ignore further signals during shutdown to prevent recursion
    trap '' SIGTERM SIGINT SIGHUP SIGQUIT
    RUN_LOOP=0
    log "Received shutdown signal. Stopping application process(es)..."

    # Stop restart sleep if active
    if [ "${SLEEP_PID}" -gt 1 ] 2>/dev/null; then
        kill -9 "${SLEEP_PID}" 2>/dev/null || true
        SLEEP_PID=0
    fi

    # Stop the stdin stop-command watcher
    if [ "${STOP_WATCHER_PID}" -gt 1 ] 2>/dev/null; then
        kill -9 "${STOP_WATCHER_PID}" 2>/dev/null || true
        STOP_WATCHER_PID=0
    fi

    # Stop Health check probe if active
    if [ -n "${HEALTH_PID:-}" ] && [ "${HEALTH_PID}" -gt 1 ] 2>/dev/null; then
        terminate_process_tree "${HEALTH_PID}" 1
        HEALTH_PID=""
    fi

    # Stop the Git Auto-Update watcher if active
    if [ -n "${GIT_WATCHER_PID:-}" ] && [ "${GIT_WATCHER_PID}" -gt 1 ] 2>/dev/null; then
        kill -9 "${GIT_WATCHER_PID}" 2>/dev/null || true
        GIT_WATCHER_PID=""
    fi

    # Stop Procfile supervisor children if active
    if [ -n "${PROC_PIDS:-}" ]; then
        for p in ${PROC_PIDS}; do
            [ -n "${p}" ] && [ "${p}" -gt 1 ] 2>/dev/null && terminate_process_tree "${p}" 2
        done
        PROC_PIDS=""
    fi

    # Stop main child process tree if active.
    # Panels/Wings escalate to SIGKILL ~10s after the stop request (Pelican and
    # current Pterodactyl Wings), so the whole graceful shutdown below must stay
    # inside that window: health 1s + procfile 2s + main child 5s + sweep 2s.
    if [ -n "${CHILD_PID:-}" ] && [ "${CHILD_PID}" -gt 1 ] 2>/dev/null; then
        terminate_process_tree "${CHILD_PID}" 5
        CHILD_PID=0
    fi

    # Container-wide sweep: catch orphaned/double-forked processes that escaped
    # the child tree (re-parented to PID 1 or detached from any tracked pid).
    # Without this, such strays keep serving after the panel shows "stopping".
    sweep_stray_processes graceful

    if [ -n "${POST_RUN_COMMAND:-}" ]; then
        log "Executing POST_RUN_COMMAND: ${POST_RUN_COMMAND}..."
        run_with_env "${POST_RUN_COMMAND}" hook || true
    fi

    ok "Application process stopped cleanly"
    exit 0
}

trap handle_signal SIGTERM SIGINT SIGHUP SIGQUIT

# --- Panel Stop Command Watcher (stdin) ---------------------------------------
# Wings-family daemons (Feather Panel, Pterodactyl, Pelican, Jexactyl, Wisp)
# create server containers with Tty:true and deliver the configured stop
# command ("^C" etc.) as console TEXT on that TTY stdin instead of raising a
# signal. The literal text "^C" is not a real INTR byte, so the kernel never
# generates SIGINT, and without a reader the stop line just sits in the tty
# input buffer while the panel hangs on "stopping" until the daemon times out
# and force-kills the container. This watcher scans console input (pipe OR
# tty) and raises our own shutdown trap when a stop command is seen. It starts
# after the interactive setup wizard so first-boot prompts still own stdin,
# and only consumes lines that match a stop command.
# PANEL_STOP_WATCHER=0 disables the watcher entirely; =1 forces it on.
STOP_WATCHER_PID=0

panel_stop_watcher() {
    local line trimmed
    # Reads fd 3, a dup of the console stdin taken in the main shell below, so
    # the watcher never races the main shell or the app for fd 0 itself.
    while IFS= read -r -u 3 line || [ -n "${line}" ]; do
        trimmed="${line}"
        trimmed="${trimmed//$'\r'/}"
        trimmed="${trimmed//[[:space:]]/}"
        trimmed="${trimmed,,}"
        case "${trimmed}" in
            ^c|'^\c'|stop|/stop|kill|exit|quit|shutdown|poweroff|halt|end|sigint|sigterm)
                log "Stop command '${line}' received via console. Shutting down..."
                kill -INT "$$" 2>/dev/null || true
                break
                ;;
        esac
    done
    exec 3>&- 2>/dev/null || true
}

start_stop_watcher() {
    # Panels (Tty:true containers) deliver the stop command as text on stdin,
    # so the watcher must engage on TTYs as well as pipes. Set
    # PANEL_STOP_WATCHER=0 to keep stdin exclusively for the application.
    case "${PANEL_STOP_WATCHER:-auto}" in
        0|false|off|disabled|no) return 0 ;;
    esac
    if [ "${STOP_WATCHER_PID}" -eq 0 ]; then
        # Probe first inside a subshell: a failed exec redirection would exit
        # the launcher itself if fd 0 were closed (bash non-interactive rule).
        if ( exec 3<&0 ) 2>/dev/null; then
            # Dup console stdin to fd 3 in the main shell before backgrounding
            # - spawn-time redirections on background jobs do not survive on
            # some daemon/container runtimes (observed EOF-on-read otherwise).
            # NOTE: exec redirections are PERMANENT for the shell, so no
            # `2>/dev/null` here - that silently re-pointed the launcher's
            # (and the app's) stderr to /dev/null for the rest of the boot.
            # The subshell probe above already guarantees these succeed.
            exec 3<&0
            panel_stop_watcher &
            STOP_WATCHER_PID=$!
            # The watcher subshell holds its own dup; close ours so the dup is
            # not inherited by every child the launcher spawns afterwards.
            exec 3>&-
        fi
    fi
}

# Determine active working directory across panels
WORK_DIR="${WORK_DIR:-${PWD}}"
if [ ! -d "${WORK_DIR}" ]; then
    if [ -d "/home/container" ]; then
        WORK_DIR="/home/container"
    elif [ -d "/server" ]; then
        WORK_DIR="/server"
    elif [ -d "/app" ]; then
        WORK_DIR="/app"
    else
        WORK_DIR="${PWD}"
    fi
fi

# Scratch lives in the server directory, never /tmp (see entrypoint.sh). When
# run without the entrypoint, sweep orphans from earlier runs here instead.
export POTENFYR_SCRATCH="${WORK_DIR}/.scratch"
if [ "${POTENFYR_SWEPT:-0}" != "1" ]; then
    rm -rf "${POTENFYR_SCRATCH}" 2>/dev/null || true
    export POTENFYR_SWEPT=1
fi
mkdir -p "${POTENFYR_SCRATCH}" 2>/dev/null || true
# Compilers and package managers (go, cargo, pip...) must not use /tmp either:
# panels mount it as a small tmpfs, so linking there dies with "no space left".
[ -w "${POTENFYR_SCRATCH}" ] && export TMPDIR="${TMPDIR:-${POTENFYR_SCRATCH}}"

cd "${WORK_DIR}" 2>/dev/null || true

export PATH="/usr/local/bin:/usr/bin:/bin:/usr/local/sbin:/usr/sbin:/sbin:${PATH}"
export PATH="${WORK_DIR}/.runtimes/bin:${WORK_DIR}/.local/bin:${WORK_DIR}/bin:${WORK_DIR}/node_modules/.bin:${WORK_DIR}/custom/bin:${PATH}"
export PATH="/opt/runtimes/bin:/opt/runtimes/bun/bin:/opt/runtimes/deno/bin:/opt/runtimes/python/bin:/opt/runtimes/zig:/opt/runtimes/dart-sdk/bin:/opt/runtimes/nim/bin:/opt/runtimes/gleam/bin:/opt/runtimes/odin:/opt/runtimes/custom:/opt/runtimes/custom/bin:${PATH}"
export PATH="/root/.cargo/bin:/opt/cargo/bin:${WORK_DIR}/.cargo/bin:${PATH}"
export PATH="/opt/go/bin:${WORK_DIR}/go/bin:${PATH}"
export PATH="/opt/dotnet:${WORK_DIR}/.dotnet:${PATH}"

CONF_FILE="${WORK_DIR}/.multi-prog.conf"

save_conf() {
    local key="$1" val="$2"
    grep -v "^${key}=" "${CONF_FILE}" 2>/dev/null > "${CONF_FILE}.tmp" || true
    printf '%s=%s\n' "${key}" "${val}" >> "${CONF_FILE}.tmp"
    mv "${CONF_FILE}.tmp" "${CONF_FILE}"
    chmod 600 "${CONF_FILE}" 2>/dev/null || true
}

# --- Security helpers --------------------------------------------------------
# redact_url: never echo credentials embedded in URLs to console/logs.
redact_url() {
    local u="$1"
    u=$(printf '%s' "${u}" | sed -E 's#//[^/@[:space:]]+:[^/@[:space:]]+@#//***:***@#g')
    [ -n "${GIT_AUTH_TOKEN:-}" ] && u=$(printf '%s' "${u}" | sed -e "s#${GIT_AUTH_TOKEN}#***#g")
    printf '%s' "${u}"
}
# valid_http_url: strict scheme/host allowlist; blocks header injection & junk.
valid_http_url() {
    local u="$1"
    local re='^https?://[A-Za-z0-9._-]+(:[0-9]+)?(/[A-Za-z0-9._~:/?%#@!$&()*+,;=-]*)?$'
    [[ "$u" =~ $re ]]
}
# valid_git_url: https / ssh / git@ forms only.
valid_git_url() {
    local u="$1"
    local re_https='^https://[A-Za-z0-9._~-]+(:[0-9]+)?(/[A-Za-z0-9._~:/?%#@!$&()*+,;=-]*)?$'
    local re_ssh='^(ssh://)?[A-Za-z0-9._~-]+@[A-Za-z0-9.-]+[:/][A-Za-z0-9._/~%-]+\.git$|^(ssh://)?[A-Za-z0-9._~-]+@[A-Za-z0-9.-]+[:/][A-Za-z0-9._/-]+$'
    [[ "$u" =~ $re_https ]] && return 0
    [[ "$u" =~ $re_ssh ]]
}

# -----------------------------------------------------------------------------
# sync_git_repo: converge the workspace onto the latest commit of GIT_BRANCH.
#   * Inputs are trimmed - panel startup forms often add stray spaces/newlines
#     to GIT_REPO / GIT_AUTH_TOKEN / GIT_BRANCH, which silently broke clones.
#   * Fetch/reset errors are shown (token-redacted) instead of being swallowed.
#   * reset --hard FETCH_HEAD (not origin/<branch>): shallow single-branch
#     clones and branch switches leave the origin/<branch> ref stale/missing,
#     which permanently pinned servers to the first cloned commit.
#   * origin is re-pointed at the CURRENT GIT_REPO/token every boot so repo or
#     credential edits in the Startup tab take effect on the next restart.
#   * Before any overwrite the existing codebase is archived to
#     .archives/ (5 newest kept) so a bad sync can be rolled back.
#   * A workspace that already holds files (no .git) gets the repository
#     fetched OVER it instead of failing the clone ("directory not empty").
#   * An isolated global git config (GIT_CONFIG_GLOBAL) marks the workspace
#     safe: installs run as root while boots run as uid 988/1000, and since
#     git 2.35.2 a different owner makes every git command fail with
#     "detected dubious ownership" - which silently blocked ALL updates.
#   * A stale .git/index.lock left by a killed install/boot is cleared before
#     syncing; it made every later fetch/reset fail forever.
#   * If an authenticated fetch/clone fails, it is retried ONCE anonymously -
#     a revoked/expired token must not take PUBLIC repositories down with it
#     (git only auto-falls-back on a 401 challenge, not on "not found").
#   * Exports GIT_SYNC_UPDATED=1 when the workspace moved to a new commit and
#     GIT_SYNC_FAILED=1 when nothing could be synced, so callers (starter
#     scaffolding, auto-update watcher) can react instead of guessing.
# -----------------------------------------------------------------------------
_git_ws_has_files() {
    find . -mindepth 1 -maxdepth 1 \
        -not -name '.git' -not -name '.logs' -not -name '.archives' -not -name '.potenfyr' \
        -not -name '.multi-prog.conf' -not -name '.runtimes' \
        -not -name '.npm' -not -name '.cache' -not -name '.environments' -not -name '.scratch' \
        2>/dev/null | grep -q .
}

_git_archive_workspace() {
    # Safety-net snapshot; never fatal (a failed backup must not block the boot).
    local arch_dir="${WORK_DIR}/.archives"
    local stamp arch _old
    mkdir -p "${arch_dir}" 2>/dev/null || return 0
    stamp="$(date +%Y%m%d-%H%M%S)"
    arch="${arch_dir}/codebase-${stamp}.tar.gz"
    # GZIP=-1: fastest compression (the default -6 is several times slower for
    # a few percent smaller output).
    # What to archive follows the workspace's own .gitignore (nested ones and
    # .git/info/exclude included): git lists tracked + untracked-but-not-ignored
    # files, so node_modules, venvs, build output etc. are skipped exactly as the
    # project declares. Launcher internals are always skipped.
    local -a _ex=() _px=()
    local _p
    for _p in .git .logs .archives .runtimes .npm .cache .environments .potenfyr .multi-prog.conf .scratch; do
        _ex+=("--exclude=./${_p}")
        _px+=(":(exclude,top)${_p}")
    done
    if git -C "${WORK_DIR}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        git -C "${WORK_DIR}" ls-files -z --cached --others --exclude-standard -- . "${_px[@]}" 2>/dev/null \
            | GZIP=-1 tar -czf "${arch}" --null --ignore-failed-read -C "${WORK_DIR}" -T - 2>/dev/null \
            || { rm -f "${arch}"; return 0; }
    else
        # No git metadata (existing files, not yet a checkout): fall back to a
        # built-in list of installed / generated / cache trees, skipped at any
        # depth; names too generic for that only at the top level.
        for _p in node_modules bower_components jspm_packages .pnpm-store .yarn/cache .yarn/unplugged \
                  .venv venv __pycache__ .mypy_cache .pytest_cache .ruff_cache .tox .nox .eggs '*.egg-info' '*.pyc' \
                  .next .nuxt .svelte-kit .turbo .parcel-cache .angular .expo \
                  .gradle .m2 .dart_tool .pub-cache .stack-work dist-newstyle .zig-cache zig-cache \
                  .terraform .bundle Pods .nyc_output .DS_Store; do
            _ex+=("--exclude=${_p}")
        done
        for _p in target build dist out vendor deps _build obj bin/Debug bin/Release coverage .cargo packrat; do
            _ex+=("--exclude=./${_p}")
        done
        GZIP=-1 tar -czf "${arch}" "${_ex[@]}" -C "${WORK_DIR}" . 2>/dev/null || { rm -f "${arch}"; return 0; }
    fi
    _git_prune_archives
    info "Codebase archived before git sync: .archives/$(basename "${arch}")"
}

# Keep only the 5 newest archives. Runs on every sync, not only when a new
# archive is written, so leftovers from earlier boots are still capped.
_git_prune_archives() {
    local arch_dir="${WORK_DIR}/.archives" _old
    [ -d "${arch_dir}" ] || return 0
    ls -1t "${arch_dir}"/codebase-*.tar.gz 2>/dev/null | tail -n +6 \
        | while IFS= read -r _old; do rm -f "${_old}" 2>/dev/null || true; done
    return 0
}

_git_redact_err() {
    # git error text can embed the credentialed URL; redact before printing.
    redact_url "$(tr '\n' ' ' < "$1" 2>/dev/null | cut -c1-300)"
}

# _git_fail_reason <err> <auth_err>: when a token was tried first, report that
# error (e.g. "Invalid username or token"), not the anonymous retry's
# "Repository not found", which is what GitHub says for every private repo.
_git_fail_reason() {
    if [ -s "$2" ]; then
        _git_redact_err "$2"
    else
        _git_redact_err "$1"
    fi
}

# _git_auth_denied_hint <err>: GitHub answers 403 with "Write access to
# repository not granted" (or "Resource not accessible by integration") when
# the token AUTHENTICATES but does not grant access to this repository -
# typically a fine-grained PAT without this repo selected or without
# "Contents: Read", an organization token not authorized for SSO, or a GitHub
# App token missing the Contents permission. Say that precisely instead of
# the generic "check token" hint, which suggests an expiry that is not there.
_git_auth_denied_hint() {
    local _txt
    _txt="$(tr '\n' ' ' < "$1" 2>/dev/null || printf '%s' "$1")"
    case "${_txt}" in
        *"Write access to repository not granted"*|\
*"Read access to repository not granted"*|\
*"Resource not accessible by integration"*|\
*"error: 403"*)
            warn "The token in GIT_AUTH_TOKEN was accepted but does not grant READ access to this repository - git returned 403 'access not granted'. For a fine-grained token: select this repository under 'Repository access' and grant 'Contents: Read'. For an organization: authorize the token for SSO. (An expired/wrong token instead fails with 'Invalid username or password'.)"
            return 0
            ;;
        *) return 1 ;;
    esac
}

# ---------------------------------------------------------------------------
# GIT_PRESERVE_ENV (default 1): credentials must survive repo updates. `git
# reset --hard` overwrites every tracked file, so any .env the repo ships
# would clobber the user's live credentials on each update. Snapshot every
# .env in the workspace before the reset and copy it back to its original
# location afterwards; the project keeps working unchanged. Set
# GIT_PRESERVE_ENV=0 to let the repository's .env files win instead.
_git_preserve_env_enabled() { [ "${GIT_PRESERVE_ENV:-1}" = "1" ]; }

_git_snapshot_env() { # _git_snapshot_env <backup-dir>
    _git_preserve_env_enabled || return 0
    rm -rf "$1" 2>/dev/null || true
    mkdir -p "$1" 2>/dev/null || return 0
    ( cd "${WORK_DIR}" 2>/dev/null || exit 0
      find . -type f -name .env -not -path './archive/*' -not -path './.logs/*' \
             -not -path './.runtimes/*' -not -path './.git/*' -not -path './node_modules/*' \
             -not -path './.potenfyr/*' -not -path './.scratch/*' 2>/dev/null | sed 's#^\./##'
    ) 2>/dev/null | while IFS= read -r _rel; do
        [ -n "${_rel}" ] || continue
        mkdir -p "$1/$(dirname "${_rel}")" 2>/dev/null || true
        cp -f "${WORK_DIR}/${_rel}" "$1/${_rel}" 2>/dev/null || true
    done
}

_git_restore_env() { # _git_restore_env <backup-dir>
    _git_preserve_env_enabled || return 0
    [ -d "$1" ] || return 0
    local _restored=0 _rel
    while IFS= read -r _rel; do
        [ -n "${_rel}" ] || continue
        mkdir -p "${WORK_DIR}/$(dirname "${_rel}")" 2>/dev/null || true
        if cp -f "$1/${_rel}" "${WORK_DIR}/${_rel}" 2>/dev/null; then
            _restored=$((_restored + 1))
        fi
    done < <( cd "$1" 2>/dev/null && find . -type f 2>/dev/null | sed 's#^\./##' )
    if [ "${_restored}" -gt 0 ]; then
        ok "Preserved ${_restored} existing .env file(s) across the git update (GIT_PRESERVE_ENV)."
    fi
    rm -rf "$1" 2>/dev/null || true
    return 0
}

# _git_env_setup: isolated global git config for every git call we make.
# safe.directory is only honored from system/global config (never -c or repo
# config), and HOME may not hold a writable .gitconfig under panel uids - so
# point GIT_CONFIG_GLOBAL at a generated file that MERGES the user's real
# global config with the entries we need.
_git_env_setup() {
    mkdir -p "${POTENFYR_SCRATCH:-${WORK_DIR:-${PWD}}/.scratch}" 2>/dev/null || true
    export GIT_TERMINAL_PROMPT=0
    export GIT_ASKPASS=/bin/true
    local _cfg="${POTENFYR_SCRATCH:-${WORK_DIR:-${PWD}}/.scratch}/potenfyr-gitconfig.$$"
    {
        [ -f "${HOME}/.gitconfig" ] && cat "${HOME}/.gitconfig" 2>/dev/null
        printf '[safe]\n\tdirectory = *\n'
        printf '[init]\n\tdefaultBranch = main\n'
        # Credentials come from the environment, never from the URL: a token
        # embedded in origin would be written to .git/config in plain text.
        # The helper only runs when git gets a 401 challenge, so public
        # repositories are never sent the token.
        if [ -n "$(printf '%s' "${GIT_AUTH_TOKEN:-}" | tr -d ' \t\r\n')" ]; then
            export POTENFYR_GIT_TOKEN="$(printf '%s' "${GIT_AUTH_TOKEN}" | tr -d ' \t\r\n')"
            printf '[credential]\n\thelper = "!f() { echo username=x-access-token; echo \\"password=$POTENFYR_GIT_TOKEN\\"; }; f"\n'
        fi
    } > "${_cfg}" 2>/dev/null || printf '[safe]\n\tdirectory = *\n' > "${_cfg}" 2>/dev/null || true
    export GIT_CONFIG_GLOBAL="${_cfg}"
}

# _git_clear_stale_locks: a previous boot/install killed mid-operation leaves
# .git/index.lock (or shallow.lock) behind, and every later fetch/reset then
# fails with "Unable to create ... index.lock: File exists" forever. At boot
# no other git process can hold the lock, so removing it is safe.
_git_clear_stale_locks() {
    local _lock
    for _lock in .git/index.lock .git/shallow.lock; do
        if [ -f "${_lock}" ]; then
            rm -f "${_lock}" 2>/dev/null || true
            warn "Removed stale git lock (${_lock}) left over from a previous run."
        fi
    done
}

# git clone refuses a non-empty target, and the workspace always holds helper
# directories (.logs, .scratch, .runtimes) by the time the first sync runs. So
# clone into a staging directory under scratch, then move only the repository
# (.git) into the workspace and check out HEAD. Args: git arguments, the last
# one being the destination ("."), which is replaced by the staging path.
_git_clone_into_ws() {
    local _stage _rc=0 _n=$# _args
    _stage="$(mktemp -d -p "${POTENFYR_SCRATCH:-${WORK_DIR:-${PWD}}/.scratch}" clone.XXXXXX 2>/dev/null)" || return 1
    _args=("${@:1:$((_n-1))}")
    if git "${_args[@]}" "${_stage}/repo"; then
        if mv "${_stage}/repo/.git" ./.git && git reset -q --hard HEAD; then
            _rc=0
        else
            _rc=1
        fi
    else
        _rc=1
    fi
    rm -rf "${_stage}" 2>/dev/null || true
    return ${_rc}
}

sync_git_repo() {
    GIT_REPO="$(printf '%s' "${GIT_REPO:-}" | tr -d ' \t\r\n')"
    GIT_BRANCH="$(printf '%s' "${GIT_BRANCH:-main}" | tr -d ' \t\r\n')"
    [ -n "${GIT_BRANCH}" ] || GIT_BRANCH="main"
    GIT_AUTH_TOKEN="$(printf '%s' "${GIT_AUTH_TOKEN:-}" | tr -d ' \t\r\n')"
    GIT_SYNC_UPDATED=0
    GIT_SYNC_FAILED=0
    _git_env_setup
    _git_prune_archives

    local _err _auth_err _old_head _new_head _new_date _new_subj _fetch_ok
    _err="$(mktemp -p "${POTENFYR_SCRATCH:-${WORK_DIR:-${PWD}}/.scratch}" 2>/dev/null || echo "${POTENFYR_SCRATCH:-${WORK_DIR:-${PWD}}/.scratch}/potenfyr-git-$$")"
    # The anonymous retry overwrites $_err; keep the authenticated error too,
    # so the real cause (rejected token) is not replaced by "Repository not found".
    _auth_err="${_err}.auth"
    rm -f "${_auth_err}" 2>/dev/null || true

    if [ ! -d ".git" ]; then
        if _git_ws_has_files; then
            _git_archive_workspace
            log "Workspace has existing files - fetching '${GIT_BRANCH}' over them (no wipe)..."
            git init -q . 2>/dev/null || true
            git symbolic-ref HEAD "refs/heads/${GIT_BRANCH}" 2>/dev/null || true
            git remote remove origin 2>/dev/null || true
            git remote add origin "${GIT_REPO}" 2>"${_err}" || true
            _fetch_ok=0
            if git fetch --depth 1 origin "${GIT_BRANCH}" 2>"${_err}"; then
                _fetch_ok=1
            elif [ -n "${GIT_AUTH_TOKEN}" ]; then
                # Token-authenticated fetch failed - retry anonymously so a
                # revoked/expired token cannot break PUBLIC repositories.
                warn "Authenticated fetch failed - retrying without credentials (public repository?)..."
                cp -f "${_err}" "${_auth_err}" 2>/dev/null || true
                if git -c credential.helper= fetch --depth 1 "${GIT_REPO}" "${GIT_BRANCH}" 2>"${_err}"; then
                    _fetch_ok=1
                fi
            fi
            _git_snapshot_env "${POTENFYR_SCRATCH:-${WORK_DIR:-${PWD}}/.scratch}/pf-env-backup.$$"
            if [ "${_fetch_ok}" = "1" ] && git reset --hard FETCH_HEAD 2>"${_err}"; then
                _new_head="$(git rev-parse --short HEAD 2>/dev/null || echo '?')"
                _new_subj="$(git log -1 --format=%s 2>/dev/null || true)"
                ok "Repository fetched over existing files (commit ${_new_head}: ${_new_subj:-n/a})"
                GIT_SYNC_UPDATED=1
            else
                warn "Git fetch failed - your files were kept unchanged: $(_git_fail_reason "${_err}" "${_auth_err}")"
                [ -n "${GIT_AUTH_TOKEN}" ] && warn "If the error above mentions authentication or 'not found', check GIT_AUTH_TOKEN in the Startup tab (expiry, repository read access, org SSO)."
                [ -n "${GIT_AUTH_TOKEN}" ] && _git_auth_denied_hint "${_auth_err:-${_err}}"
                GIT_SYNC_FAILED=1
                _egg_error_log "launcher" "git fetch failed on fresh overlay (repo: $(redact_url "${GIT_REPO}"), branch ${GIT_BRANCH}) - check URL, branch name and credentials"
            fi
            _git_restore_env "${POTENFYR_SCRATCH:-${WORK_DIR:-${PWD}}/.scratch}/pf-env-backup.$$"
        else
            log "Cloning repository: $(redact_url "${GIT_REPO}") (branch: ${GIT_BRANCH})..."
            if _git_clone_into_ws clone --branch "${GIT_BRANCH}" --depth 1 "${GIT_REPO}" . 2>"${_err}"; then
                ok "Repository successfully cloned (commit $(git rev-parse --short HEAD 2>/dev/null || echo '?'))"
                GIT_SYNC_UPDATED=1
            else
                warn "Git clone of branch '${GIT_BRANCH}' failed: $(_git_redact_err "${_err}")"
                _egg_error_log "launcher" "git clone failed on branch ${GIT_BRANCH} (repo: $(redact_url "${GIT_REPO}")) - check URL, branch name and credentials"
                cp -f "${_err}" "${_auth_err}" 2>/dev/null || true
                if [ -n "${GIT_AUTH_TOKEN}" ]; then
                    warn "Retrying without credentials (public repository?)..."
                    if _git_clone_into_ws -c credential.helper= clone --branch "${GIT_BRANCH}" --depth 1 "${GIT_REPO}" . 2>"${_err}"; then
                        ok "Repository successfully cloned anonymously (commit $(git rev-parse --short HEAD 2>/dev/null || echo '?'))"
                        GIT_SYNC_UPDATED=1
                    fi
                fi
                if [ "${GIT_SYNC_UPDATED}" != "1" ]; then
                    warn "Retrying with the repository's default branch..."
                    if _git_clone_into_ws clone --depth 1 "${GIT_REPO}" . 2>"${_err}"; then
                        ok "Repository cloned (default branch)"
                        GIT_SYNC_UPDATED=1
                    elif [ -n "${GIT_AUTH_TOKEN}" ]; then
                        warn "Retrying default branch without credentials..."
                        if _git_clone_into_ws -c credential.helper= clone --depth 1 "${GIT_REPO}" . 2>"${_err}"; then
                            ok "Repository cloned anonymously (default branch)"
                            GIT_SYNC_UPDATED=1
                        fi
                    fi
                fi
                if [ "${GIT_SYNC_UPDATED}" != "1" ]; then
                    warn "Could not clone repository. Check network, URL and credentials, then restart."
                    [ -n "${GIT_AUTH_TOKEN}" ] && warn "If the error above mentions authentication or 'not found', check GIT_AUTH_TOKEN in the Startup tab (expiry, repository read access, org SSO)."
                    [ -n "${GIT_AUTH_TOKEN}" ] && _git_auth_denied_hint "${_auth_err}"
                    GIT_SYNC_FAILED=1
                    _egg_error_log "launcher" "git clone failed entirely (repo: $(redact_url "${GIT_REPO}")) - verify URL, credentials (GIT_AUTH_TOKEN) and network egress"
                fi
            fi
        fi
    else
        log "Existing Git repository found - checking for new commits..."
        _git_clear_stale_locks
        # Re-point origin at the currently configured repo/token first: either
        # may have been edited in the Startup tab since the first clone.
        git remote set-url origin "${GIT_REPO}" 2>/dev/null \
            || git remote add origin "${GIT_REPO}" 2>/dev/null || true
        _old_head="$(git rev-parse --short HEAD 2>/dev/null || echo 'none')"
        _fetch_ok=0
        if git fetch --depth 1 origin "${GIT_BRANCH}" 2>"${_err}"; then
            _fetch_ok=1
        elif [ -n "${GIT_AUTH_TOKEN}" ]; then
            # Token-authenticated fetch failed - retry anonymously so a
            # revoked/expired token cannot break PUBLIC repositories.
            warn "Authenticated fetch failed - retrying without credentials (public repository?)..."
            cp -f "${_err}" "${_auth_err}" 2>/dev/null || true
            if git -c credential.helper= fetch --depth 1 "${GIT_REPO}" "${GIT_BRANCH}" 2>"${_err}"; then
                _fetch_ok=1
            fi
        fi
        if [ "${_fetch_ok}" = "1" ]; then
            # Archive only when the commit actually changes: a no-op boot or
            # poll must not gzip the whole codebase every time.
            _new_full="$(git rev-parse FETCH_HEAD 2>/dev/null || true)"
            _old_full="$(git rev-parse HEAD 2>/dev/null || true)"
            if [ -n "${_new_full}" ] && [ "${_new_full}" != "${_old_full}" ]; then
                _git_archive_workspace
            fi
            _git_snapshot_env "${POTENFYR_SCRATCH:-${WORK_DIR:-${PWD}}/.scratch}/pf-env-backup.$$"
            if git reset --hard FETCH_HEAD 2>"${_err}"; then
                _new_head="$(git rev-parse --short HEAD 2>/dev/null || echo '?')"
                _new_date="$(git log -1 --format=%cd --date=format:'%Y-%m-%d %H:%M %Z' 2>/dev/null || true)"
                _new_subj="$(git log -1 --format=%s 2>/dev/null || true)"
                if [ "${_old_head}" != "${_new_head}" ]; then
                    ok "Git updated: ${_old_head} -> ${_new_head} (branch ${GIT_BRANCH}, commit from ${_new_date:-unknown date})"
                    info "Latest commit: ${_new_subj:-n/a}"
                    GIT_SYNC_UPDATED=1
                else
                    ok "Already at latest commit ${_new_head} on '${GIT_BRANCH}' (from ${_new_date:-unknown date})"
                fi
            else
                warn "Could not apply fetched commits - code left unchanged: $(_git_redact_err "${_err}")"
                GIT_SYNC_FAILED=1
                _egg_error_log "launcher" "git reset --hard FETCH_HEAD failed (repo: $(redact_url "${GIT_REPO}"), branch ${GIT_BRANCH}) - restore from .archives/ if needed"
            fi
            _git_restore_env "${POTENFYR_SCRATCH:-${WORK_DIR:-${PWD}}/.scratch}/pf-env-backup.$$"
        else
            warn "Git fetch failed - keeping installed code: $(_git_fail_reason "${_err}" "${_auth_err}")"
            [ -n "${GIT_AUTH_TOKEN}" ] && warn "If the error above mentions authentication or 'not found', check GIT_AUTH_TOKEN in the Startup tab (expiry, repository read access, org SSO)."
            [ -n "${GIT_AUTH_TOKEN}" ] && _git_auth_denied_hint "${_auth_err:-${_err}}"
            GIT_SYNC_FAILED=1
            _egg_error_log "launcher" "git fetch failed (repo: $(redact_url "${GIT_REPO}"), branch ${GIT_BRANCH}) - check URL, branch name and credentials"
        fi
    fi
    rm -f "${_err}" "${_auth_err}" 2>/dev/null || true
    rm -f "${GIT_CONFIG_GLOBAL:-}" 2>/dev/null || true
    unset GIT_CONFIG_GLOBAL
}

# _git_unpin_stale: LANGUAGE/RUNNER/MAIN_FILE pins are derived from detection,
# and detection reads the repository. When a sync brings in new commits the
# pins may describe code that no longer exists (a removed entry point, or a
# project that changed from Python to Node), so they are cleared and detection
# runs on the new code. A pin is reset only while its variable still holds the
# pinned value, so a value typed in the panel is never overwritten.
_git_unpin_stale() {
    local _lang _run _main
    _lang="$(grep -E '^LANGUAGE=' "${CONF_FILE}" 2>/dev/null | tail -n1 | cut -d= -f2-)"
    _run="$(grep -E '^RUNNER=' "${CONF_FILE}" 2>/dev/null | tail -n1 | cut -d= -f2-)"
    _main="$(grep -E '^MAIN_FILE=' "${CONF_FILE}" 2>/dev/null | tail -n1 | cut -d= -f2-)"
    [ -n "${_lang}${_run}${_main}" ] || return 0
    sed -i -e '/^MAIN_FILE=/d' -e '/^LANGUAGE=/d' -e '/^RUNNER=/d' "${CONF_FILE}" 2>/dev/null || true
    [ -n "${_lang}" ] && [ "${LANGUAGE:-}" = "${_lang}" ] && LANGUAGE="auto"
    [ -n "${_run}" ] && [ "${RUNNER:-}" = "${_run}" ] && RUNNER="auto"
    [ -n "${_main}" ] && [ "${MAIN_FILE:-}" = "${_main}" ] && MAIN_FILE="auto"
    log "Repository updated - re-running auto-detection for language and entry point."
}

# --- Startup variable rules (shared with run.sh / entrypoint.sh) -------------
# The panel stores what the user typed. Booleans are checked by the egg against
# "boolean" (which also allows true/false/yes/no), enums and numbers are not
# checked at all. Every value is normalized here, once, so the rest of the
# launcher only ever compares against 1/0 and known enum words. An invalid
# value is never silently treated as "off": it is reported and the documented
# default is used instead.
_pf_lc() {
    printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]'
}
_pf_bad() {
    printf '[PotenFYR][!] %s\n' "$*" >&2
}

normalize_flag() { # normalize_flag NAME DEFAULT   (DEFAULT is 1 or 0)
    local v
    eval "v=\${$1-}"
    v="$(_pf_lc "${v}")"
    case "${v}" in
        1|true|yes|on|enabled)   v=1 ;;
        0|false|no|off|disabled) v=0 ;;
        "")                      v="$2" ;;
        *) _pf_bad "$1='${v}' is not a boolean (use 1 or 0) - using $2."; v="$2" ;;
    esac
    export "$1=${v}"
}

normalize_enum() { # normalize_enum NAME DEFAULT ALLOWED...
    local name="$1" def="$2" v a
    shift 2
    eval "v=\${${name}-}"
    v="$(_pf_lc "${v}")"
    [ -n "${v}" ] || { export "${name}=${def}"; return 0; }
    for a in "$@"; do
        [ "${v}" = "${a}" ] && { export "${name}=${v}"; return 0; }
    done
    _pf_bad "${name}='${v}' is not one of: $* - using ${def}."
    export "${name}=${def}"
}

normalize_int() { # normalize_int NAME DEFAULT MIN MAX
    local name="$1" def="$2" min="$3" max="$4" v
    eval "v=\${${name}-}"
    v="$(_pf_lc "${v}")"
    case "${v}" in
        "") v="${def}" ;;
        *[!0-9]*) _pf_bad "${name}='${v}' is not a number - using ${def}."; v="${def}" ;;
        *)
            if [ $((10#${v})) -lt "${min}" ] || [ $((10#${v})) -gt "${max}" ]; then
                _pf_bad "${name}=${v} is outside ${min}-${max} - using ${def}."
                v="${def}"
            else
                v=$((10#${v}))
            fi
            ;;
    esac
    export "${name}=${v}"
}

normalize_settings() {
    local pair
    for pair in MEMORY_AUTO_TUNE:1 DEV_MODE:0 AUTO_INSTALL_DEPS:1 CLEAN_BUILD_CACHE:1 \
                AUTO_ENV_INJECT:1 GIT_AUTO_UPDATE:1 GIT_PRESERVE_ENV:1 NODE_GYP_SUPPORT:1 \
                SKIP_PYTHON:0 DEBUG:0 AUTO_RESTART:0 PROCFILE_RESTART:1 PROCFILE_LOGS:0 \
                HEALTH_STRICT:0 AUTO_UPDATE_EGG:1 BROWSER_HEADFUL:0; do
        normalize_flag "${pair%%:*}" "${pair#*:}"
    done
    normalize_enum SUPERVISOR auto auto procfile multi all single none
    normalize_enum CLI_THEME prog prog minecraft classic
    normalize_enum PANEL_STOP_WATCHER auto auto 0 1 false true off on no yes disabled enabled
    normalize_enum CLI_BANNER_GRADIENT auto auto citrus aurora sunset ocean candy spectrum none off plain
    normalize_int RESTART_DELAY 3 1 60
}

# canonical runtime name, so SKIP_RUNTIMES=node also skips EXTRA_RUNTIMES=nodejs
_runtime_canon() {
    case "$(_pf_lc "$1")" in
        node|nodejs|javascript|js|typescript|ts) echo node ;;
        py|python|python3)                      echo python ;;
        golang|go)                              echo go ;;
        rs|rust|cargo|rustc)                    echo rust ;;
        java|jdk|openjdk|temurin)               echo java ;;
        dotnet|csharp|fsharp|vb)                echo dotnet ;;
        *)                                      _pf_lc "$1" ;;
    esac
}

# runtime_skipped <name>: success when SKIP_RUNTIMES (or SKIP_PYTHON) excludes it
runtime_skipped() {
    local want item
    want="$(_runtime_canon "$1")"
    if [ "${want}" = "python" ] && [ "${SKIP_PYTHON:-0}" = "1" ]; then
        return 0
    fi
    for item in $(printf '%s' "${SKIP_RUNTIMES:-}" | tr ',' ' '); do
        case "$(_pf_lc "${item}")" in ""|none|auto) continue ;; esac
        [ "$(_runtime_canon "${item}")" = "${want}" ] && return 0
    done
    return 1
}

# --- Variables with defaults ---
LANGUAGE="${LANGUAGE:-auto}"
RUNNER="${RUNNER:-auto}"
MAIN_FILE="${MAIN_FILE:-auto}"
PACKAGE_MANAGER="${PACKAGE_MANAGER:-auto}"
BUILD_COMMAND="${BUILD_COMMAND:-}"
CUSTOM_COMMAND="${CUSTOM_COMMAND:-}"
CUSTOM_INSTALL_COMMAND="${CUSTOM_INSTALL_COMMAND:-}"
CUSTOM_RUNTIME_URL="${CUSTOM_RUNTIME_URL:-}"
EXTRA_ARGS="${EXTRA_ARGS:-}"
AUTO_INSTALL_DEPS="${AUTO_INSTALL_DEPS:-1}"
AUTO_RESTART="${AUTO_RESTART:-0}"
RESTART_DELAY="${RESTART_DELAY:-3}"
DEV_MODE="${DEV_MODE:-0}"
PRE_RUN_COMMAND="${PRE_RUN_COMMAND:-}"
POST_RUN_COMMAND="${POST_RUN_COMMAND:-}"
CLEAN_BUILD_CACHE="${CLEAN_BUILD_CACHE:-1}"
GIT_REPO="${GIT_REPO:-}"
GIT_BRANCH="${GIT_BRANCH:-main}"
GIT_AUTH_TOKEN="${GIT_AUTH_TOKEN:-}"
# Git Auto-Update: poll the repository while the server runs and restart the
# application when new commits land (1 = on, 0 = boot-time sync only).
GIT_AUTO_UPDATE="${GIT_AUTO_UPDATE:-1}"
GIT_POLL_SECONDS="${GIT_POLL_SECONDS:-300}"
case "${GIT_POLL_SECONDS}" in
    ''|*[!0-9]*) GIT_POLL_SECONDS=300 ;;
esac
[ "${GIT_POLL_SECONDS}" -lt 30 ] && GIT_POLL_SECONDS=30
[ "${GIT_POLL_SECONDS}" -gt 86400 ] && GIT_POLL_SECONDS=86400
STARTER_TEMPLATE="${STARTER_TEMPLATE:-}"
SERVER_PORT="${SERVER_PORT:-${PORT:-${FEATHER_PORT:-${PUFFER_PORT:-8080}}}}"
NODE_GYP_SUPPORT="${NODE_GYP_SUPPORT:-1}"
EXTRA_RUNTIMES="${EXTRA_RUNTIMES:-}"
SKIP_RUNTIMES="${SKIP_RUNTIMES:-}"
SKIP_PYTHON="${SKIP_PYTHON:-0}"
DEBUG="${DEBUG:-0}"

# LANGUAGE_VERSION (DB_VERSION-style alias used by some panels/eggs) falls back
# to RUNTIME_VERSION when set; RUNTIME_VERSION stays the canonical variable.
case "${RUNTIME_VERSION:-latest}" in
    auto|latest|default|none) export RUNTIME_VERSION="${LANGUAGE_VERSION:-latest}" ;;
esac

normalize_settings
[ "${DEBUG}" = "1" ] && set -x
# Route the verbose trace to a log file instead of spamming the panel console
if [ "${DEBUG}" = "1" ] && [ -z "${_POTENFYR_TRACE_FD:-}" ]; then
    mkdir -p "${WORK_DIR}/.logs" 2>/dev/null || true
    if exec 9>>"${WORK_DIR}/.logs/launcher-trace.log" 2>/dev/null; then
        PS4='+ $(date "+%H:%M:%S") ${BASH_SOURCE}:${LINENO}: '
        BASH_XTRACEFD=9
        _POTENFYR_TRACE_FD=1
        log "DEBUG=1 trace -> ${WORK_DIR}/.logs/launcher-trace.log"
    fi
fi

# -----------------------------------------------------------------------------
# 1. Egg Self-Update Engine (EGG_UPDATE_URL)
# -----------------------------------------------------------------------------
# The container entrypoint runs this check too; it is duplicated here so
# panels/hosts that boot run.sh directly (custom startup, entrypoint override)
# still self-update. Safety rules:
#   * HTTPS-only: plain-http update URLs are rejected (tampered downloads).
#   * Skipped when the entrypoint already ran the check this boot (EGG_UPDATE_CHECKED)
#     so panels boot fast instead of paying for a second network round-trip.
#   * A download is used only if it is ours and parses (bash -n): a broken push
#     or an HTML error page must never take servers down.
#   * The new launcher replaces the old one by rename (bash keeps reading the old
#     inode) and takes over at once: /opt/potenfyr does not survive the container.
#   * URL ending in .sh replaces the launcher directly; any other URL is
#     treated as the raw egg JSON and the launcher is refreshed from the same
#     branch. Any failure is non-fatal: the installed launcher keeps running.
EGG_UPDATE_URL="${EGG_UPDATE_URL:-https://raw.githubusercontent.com/PotenFYR-Studios/Prog-Language-Eggs/master/egg-programming-multi.json}"
# This repository has no "main" branch; panels that stored such a URL never updated.
EGG_UPDATE_URL="${EGG_UPDATE_URL/Prog-Language-Eggs\/main\//Prog-Language-Eggs/master/}"
AUTO_UPDATE_EGG="${AUTO_UPDATE_EGG:-1}"

# egg_script_ok <file>: normalise line endings, then accept only our own valid bash.
egg_script_ok() {
    [ -s "$1" ] && sed -i 's/\r$//' "$1" 2>/dev/null \
        && head -n1 "$1" | grep -q '^#!.*bash' && grep -q "PotenFYR Studios" "$1" && bash -n "$1" 2>/dev/null
}

# refresh_tools <base url>: the installer and resolver used to change only with the
# Docker image. Both are replaced or neither, so they always match each other.
TOOLS_DIR="/usr/local/bin"
refresh_tools() {
    local dir="/opt/potenfyr" f pids=()
    [ -w "${dir}" ] || dir="${POTENFYR_SCRATCH:-${WORK_DIR}/.scratch}"
    dir="${dir}/tools"
    mkdir -p "${dir}" 2>/dev/null || return 1
    for f in install-runtime.sh resolve-version.sh; do
        curl -fsSL --retry 1 --max-time 15 "$1/${f}" -o "${dir}/${f}.new" 2>/dev/null & pids+=($!)
    done
    wait "${pids[@]}"
    for f in install-runtime.sh resolve-version.sh; do
        egg_script_ok "${dir}/${f}.new" || { rm -f "${dir}"/*.new; return 1; }
    done
    for f in install-runtime.sh resolve-version.sh; do
        chmod +x "${dir}/${f}.new" && mv -f "${dir}/${f}.new" "${dir}/${f}" || return 1
    done
    TOOLS_DIR="${dir}"
}

if [ "${EGG_UPDATE_CHECKED:-0}" != "1" ]; then
    # Servers created before these variables existed: persist the defaults so
    # the variables show up (and stay editable) in the panel's Startup tab.
    if ! grep -qE '^EGG_UPDATE_URL=' "${CONF_FILE}" 2>/dev/null; then
        save_conf EGG_UPDATE_URL "${EGG_UPDATE_URL}"
    fi
    if ! grep -qE '^AUTO_UPDATE_EGG=' "${CONF_FILE}" 2>/dev/null; then
        save_conf AUTO_UPDATE_EGG "${AUTO_UPDATE_EGG}"
    fi

    if [ "${AUTO_UPDATE_EGG}" = "1" ] && [ -n "${EGG_UPDATE_URL}" ] && command -v curl >/dev/null 2>&1; then
        if [[ "${EGG_UPDATE_URL}" =~ ^https:// ]]; then
            _self="$(readlink -f "$0" 2>/dev/null || echo "$0")"
            # Stage updates in /opt/potenfyr - container-local, user-writable,
            # and outside the user's data volume so launcher internals never
            # appear under /home/container. Older images without the dir fall
            # back to the workspace path (entrypoint migrates it out on boot).
            _egg_state="/opt/potenfyr"
            mkdir -p "${_egg_state}" 2>/dev/null || true
            if ! [ -w "${_egg_state}" ]; then
                _egg_state="${WORK_DIR}/.potenfyr"
                mkdir -p "${_egg_state}" 2>/dev/null || true
            fi
            _egg_target="${_egg_state}/run.sh"
            _egg_hashfile="${_egg_state}/egg-hash"
            _egg_lhash="${_egg_state}/launcher-hash"
            _egg_tmp="$(mktemp -p "${POTENFYR_SCRATCH:-${WORK_DIR:-${PWD}}/.scratch}" 2>/dev/null || echo "${POTENFYR_SCRATCH:-${WORK_DIR:-${PWD}}/.scratch}/potenfyr-egg.$$")"
            case "${EGG_UPDATE_URL}" in
                *.sh) _egg_probe="${EGG_UPDATE_URL}" ;;
                *)    _egg_probe="${EGG_UPDATE_URL%/*}/run.sh" ;;
            esac
            # Compare the launcher itself, not the egg JSON: a run.sh-only
            # commit leaves the JSON untouched and used to be missed forever.
            if curl -fsSL --retry 1 --max-time 15 "${_egg_probe}" -o "${_egg_tmp}" 2>/dev/null && egg_script_ok "${_egg_tmp}"; then
                _egg_hash_new="$(sha256sum "${_egg_tmp}" | cut -d' ' -f1)"
                if [ "${_egg_hash_new}" = "$(sha256sum "${_self}" 2>/dev/null | cut -d' ' -f1)" ]; then
                    info "Egg is up to date."
                elif cp "${_egg_tmp}" "${_egg_target}.new" 2>/dev/null && mv -f "${_egg_target}.new" "${_egg_target}" 2>/dev/null; then
                    chmod +x "${_egg_target}" 2>/dev/null || true
                    echo "${_egg_hash_new}" > "${_egg_hashfile}" 2>/dev/null || true
                    # The entrypoint verifies this before ever executing the file.
                    echo "${_egg_hash_new}" > "${_egg_lhash}" 2>/dev/null || true
                    rm -f "${_egg_tmp}"
                    ok "Egg updated from ${_egg_probe} - switching to the new launcher."
                    export EGG_UPDATE_CHECKED=1
                    exec bash "${_egg_target}" "$@"
                else
                    warn "Egg self-update failed (target not writable): ${_egg_target}"
                fi
            else
                warn "EGG_UPDATE_URL gave no usable launcher (${_egg_probe}) - continuing with the installed one."
            fi
            rm -f "${_egg_tmp}" 2>/dev/null || true
            unset _egg_tmp _egg_probe _egg_hash_new _egg_target _egg_hashfile _egg_lhash _egg_state _self
        else
            warn "EGG_UPDATE_URL must be an https:// URL - self-update disabled for safety."
        fi
    fi
fi

# Not behind EGG_UPDATE_CHECKED: entrypoints in older images only fetch run.sh.
if [ "${AUTO_UPDATE_EGG}" = "1" ] && [[ "${EGG_UPDATE_URL}" =~ ^https:// ]] && command -v curl >/dev/null 2>&1; then
    refresh_tools "${EGG_UPDATE_URL%/*}" || info "Runtime installer update unavailable - using the copy in the image."
fi

# -----------------------------------------------------------------------------
# 1.1 Git Synchronization
# -----------------------------------------------------------------------------
phase "Git Synchronization"
if [ -n "${GIT_REPO}" ]; then
    if ! valid_git_url "${GIT_REPO}"; then
        fail "GIT_REPO is not a valid https/ssh Git URL: $(redact_url "${GIT_REPO}")"
    fi
    log "Checking Git repository integration..."
    sync_git_repo
    if [ "${GIT_SYNC_UPDATED:-0}" = "1" ]; then
        _git_unpin_stale
    fi
fi

# -----------------------------------------------------------------------------
# 1.2 Browser Automation (optional, selected with the BROWSER startup variable)
# -----------------------------------------------------------------------------
# The image bakes Chromium (+chromedriver), Firefox ESR (+geckodriver) and
# Microsoft Edge, but a server only uses the ones it asks for. BROWSER accepts:
#   none (or empty)        no browser setup (default)
#   all                    chromium, firefox and edge
#   chromium               one browser by name (aliases: chrome, firefox-esr,
#                          edge, microsoft-edge)
#   chromium@130           a name with a version; must match the baked build
#   chromium,firefox@128   several, separated by commas or spaces
# Only the selected browsers are configured: the baked default paths of the
# others are unset, so applications do not see them. A path the user typed in
# as a custom binary is never removed. A version the image does not carry is
# refused rather than silently replaced, because the baked binaries are fixed.
# Also read: BROWSER_EXTRA_ARGS, BROWSER_HEADFUL (default 0), BROWSER_PROFILE_DIR.

# _browser_canon <name>: canonical browser name, or nothing when unknown.
_browser_canon() {
    case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
        chromium|chrome|chromium-browser)           echo chromium ;;
        firefox|firefox-esr|ff)                     echo firefox ;;
        edge|microsoft-edge|msedge)                 echo edge ;;
    esac
}

# _browser_bin <canonical>: path of the baked binary, or nothing when absent.
_browser_bin() {
    local c
    case "$1" in
        chromium) for c in /usr/bin/chromium "$(command -v chromium 2>/dev/null)"; do [ -n "${c}" ] && [ -x "${c}" ] && { echo "${c}"; return; }; done ;;
        firefox)  for c in /usr/bin/firefox-esr "$(command -v firefox-esr 2>/dev/null)" "$(command -v firefox 2>/dev/null)"; do [ -n "${c}" ] && [ -x "${c}" ] && { echo "${c}"; return; }; done ;;
        edge)     for c in /usr/bin/microsoft-edge /usr/bin/microsoft-edge-stable; do [ -x "${c}" ] && { echo "${c}"; return; }; done ;;
    esac
}

# _browser_version <binary>: dotted version reported by the binary.
_browser_version() {
    "$1" --version 2>/dev/null | grep -oE '[0-9]+(\.[0-9]+)+' | head -n1
}

# _browser_default_path <VAR> <canonical>: the baked default for each variable.
_browser_default_path() {
    case "$1" in
        CHROME_PATH|CHROMIUM_PATH|PUPPETEER_EXECUTABLE_PATH|SE_BROWSER_PATH) echo /usr/bin/chromium ;;
        CHROMEDRIVER_PATH)                                                 echo /usr/bin/chromedriver ;;
        FIREFOX_PATH|SE_FIREFOX_BINARY)                                    echo /usr/bin/firefox-esr ;;
        GECKODRIVER_PATH|SE_FIREFOX_DRIVER)                                echo /usr/local/bin/geckodriver ;;
        EDGE_PATH)                                                         echo /usr/bin/microsoft-edge ;;
    esac
}

# _browser_set_vars <canonical> <on|off>: enable or hide one browser's variables.
# A variable that holds a non-default value (a custom binary) is left alone.
_browser_set_vars() {
    local vars v cur
    case "$1" in
        chromium) vars="CHROME_PATH CHROMIUM_PATH CHROMEDRIVER_PATH PUPPETEER_EXECUTABLE_PATH SE_BROWSER_PATH" ;;
        firefox)  vars="FIREFOX_PATH GECKODRIVER_PATH SE_FIREFOX_BINARY SE_FIREFOX_DRIVER" ;;
        edge)     vars="EDGE_PATH" ;;
    esac
    for v in ${vars}; do
        cur="$(eval "printf '%s' \"\${${v}-}\"")"
        if [ "$2" = "on" ]; then
            [ -n "${cur}" ] || export "${v}=$(_browser_default_path "${v}")"
        elif [ "${cur}" = "$(_browser_default_path "${v}")" ]; then
            unset "${v}"
        fi
    done
}

browser_preflight() {
    local spec="" enabled="" entry name ver bin inst tok
    local all_names="chromium firefox edge"
    if [ -n "${BROWSER+x}" ]; then
        spec="${BROWSER}"
    elif [ "${BROWSER_SUPPORT:-0}" = "1" ]; then
        spec="all"   # legacy switch from before BROWSER existed
    fi
    spec="$(printf '%s' "${spec}" | tr ',' ' ' | tr '[:upper:]' '[:lower:]')"

    local wanted=""
    for tok in ${spec}; do
        case "${tok}" in
            none|off|false|0) ;;
            all) wanted="${wanted} chromium firefox edge" ;;
            *)
                name="${tok%%@*}"; ver=""
                [ "${tok}" != "${name}" ] && ver="${tok#*@}"
                name="$(_browser_canon "${name}")"
                if [ -z "${name}" ]; then
                    warn "BROWSER: unknown browser '${tok}' - valid names: chromium, firefox, edge, all (optional @version)."
                    continue
                fi
                wanted="${wanted} ${name}@${ver}"
                ;;
        esac
    done

    # Validate each request against the baked binary before enabling anything.
    for entry in ${wanted}; do
        name="${entry%%@*}"; ver="${entry#*@}"
        [ "${entry}" = "${name}" ] && ver=""
        case " ${enabled} " in *" ${name} "*) continue ;; esac
        bin="$(_browser_bin "${name}")"
        if [ -z "${bin}" ]; then
            warn "BROWSER=${name} is not available in this image - skipped."
            continue
        fi
        inst="$(_browser_version "${bin}")"
        if [ -n "${ver}" ]; then
            case "${inst}" in
                "${ver}"|"${ver}".*) ;;
                *)
                    warn "BROWSER=${name}@${ver} requested, but this image carries ${name} ${inst:-(unknown version)}. Use a matching image, or drop the version."
                    continue ;;
            esac
        fi
        enabled="${enabled} ${name}"
    done

    # Hide the browsers that are not selected, enable the ones that are.
    local b
    for b in ${all_names}; do
        case " ${enabled} " in
            *" ${b} "*) _browser_set_vars "${b}" on ;;
            *)          _browser_set_vars "${b}" off ;;
        esac
    done

    enabled="${enabled# }"
    if [ -z "${enabled}" ]; then
        info "Browser automation: off (set BROWSER to chromium, firefox, edge or all to enable)."
        export BROWSER_ENABLED=""
        return 0
    fi
    export BROWSER_ENABLED="${enabled}"

    export BROWSER_PROFILE_DIR="${BROWSER_PROFILE_DIR:-/home/container/.browser-profile}"
    mkdir -p "${BROWSER_PROFILE_DIR}" "${HOME}/.cache/ms-playwright" "${HOME}/.cache/puppeteer" 2>/dev/null || true

    # A non-root container user cannot use the Chrome sandbox under the default
    # Docker seccomp profile, so container-safe flags are exported for the
    # Chromium family (Chromium and Edge) via CHROMIUM_FLAGS.
    case " ${enabled} " in
        *" chromium "*|*" edge "*)
            local extra="${BROWSER_EXTRA_ARGS:---no-sandbox --disable-dev-shm-usage}"
            export CHROMIUM_FLAGS="${CHROMIUM_FLAGS:-} ${extra}"
            if [ -x /usr/lib/chromium/chromium-sandbox ] || [ -x /usr/lib/chromium-sandbox/chromium-sandbox ] || find /usr/lib -maxdepth 3 -name 'chrome-sandbox' 2>/dev/null | grep -q .; then
                export CHROME_DEVEL_SANDBOX="$(find /usr/lib -maxdepth 3 \( -name 'chrome-sandbox' -o -name 'chromium-sandbox' \) 2>/dev/null | head -n1)"
            fi
            ;;
    esac

    # Headful mode: one virtual display serves every enabled browser.
    if [ "${BROWSER_HEADFUL:-0}" = "1" ] && command -v Xvfb >/dev/null 2>&1 && [ -z "${DISPLAY:-}" ]; then
        Xvfb :99 -screen 0 1280x720x24 >/dev/null 2>&1 &
        sleep 1
        export DISPLAY=:99
        export BROWSER_DISPLAY=:99
        info "Virtual display started on :99 (BROWSER_HEADFUL=1)."
    fi

    local found=""
    for b in ${enabled}; do
        bin="$(_browser_bin "${b}")"
        inst="$(_browser_version "${bin}")"
        found="${found:+${found} · }${b} ${inst:-?}"
    done
    local drv=""
    case " ${enabled} " in *" chromium "*|*" edge "*) command -v chromedriver >/dev/null 2>&1 && drv="chromedriver $(chromedriver --version 2>/dev/null | grep -oE '[0-9]+(\.[0-9]+)+' | head -n1)" ;; esac
    case " ${enabled} " in *" firefox "*) command -v geckodriver >/dev/null 2>&1 && drv="${drv:+${drv} · }geckodriver $(geckodriver --version 2>/dev/null | grep -oE '[0-9]+(\.[0-9]+)+' | head -n1)" ;; esac
    ok "Browser automation ready: ${found} · ${drv:-no webdriver} · profile ${BROWSER_PROFILE_DIR}"
}

phase "Browser Automation"
browser_preflight

# -----------------------------------------------------------------------------
# 2. Interactive Setup Wizard (Interactive TTY vs Non-Interactive)
# -----------------------------------------------------------------------------
# Scaffolding rules (deliberately strict - starter files are a COURTESY for
# empty workspaces, never a fallback that can mask a broken deployment):
#   * GIT_REPO set + empty workspace  -> the repository sync produced nothing
#     (failed, wrong branch, or the repo is empty). Scaffold NOTHING and stop
#     with the real reason: serving a generated "Hello World" app here looked
#     exactly like "the egg is not applying my commits" to users.
#   * CUSTOM_COMMAND set              -> the user owns the command line, so no
#     generated default files; scaffold nothing.
#   * otherwise empty workspace       -> starter wizard / non-interactive
#     Node.js default, as before.
FILE_COUNT=$(find . -mindepth 1 -maxdepth 1 -not -name '.*' -not -name 'run.sh' -not -name 'entrypoint.sh' -not -name 'install.sh' -not -name 'install-runtime.sh' 2>/dev/null | wc -l)

if [ "${FILE_COUNT}" -eq 0 ] && [ -n "${GIT_REPO}" ] \
        && { [ -z "${STARTER_TEMPLATE}" ] || [ "${STARTER_TEMPLATE}" = "empty" ]; }; then
    # No explicit starter requested: an empty workspace after a GIT_REPO sync
    # is always a deployment problem - stop with the real reason.
    if [ "${GIT_SYNC_FAILED:-0}" = "1" ]; then
        fail "Git repository produced no files - sync failed (see warnings above). Check GIT_REPO, GIT_BRANCH and GIT_AUTH_TOKEN, then start the server again. No starter files were generated to avoid masking this error."
    else
        fail "Git repository synced successfully but contains no files. Nothing to run - add code to the repository or clear GIT_REPO."
    fi
fi

if [ "${FILE_COUNT}" -eq 0 ] && [ -z "${STARTER_TEMPLATE}" ] && [ -z "${CUSTOM_COMMAND}" ]; then
    if [ "${LANGUAGE}" != "auto" ] && [ -n "${LANGUAGE}" ] && [ "${LANGUAGE}" != "custom" ]; then
        STARTER_TEMPLATE="${LANGUAGE}"
        log "Empty workspace detected with language '${LANGUAGE}'. Auto-scaffolding starter project..."
    elif [ -t 0 ]; then
        printf "\n${C_MAGENTA}${C_BOLD}===============================================================================${C_RESET}\n"
        printf "${C_CYAN}${C_BOLD}  Empty workspace detected! Choose a language to scaffold a starter project:${C_RESET}\n"
        printf "${C_MAGENTA}${C_BOLD}===============================================================================${C_RESET}\n"
        printf "  ${C_BOLD}1)${C_RESET} Node.js / Express (JavaScript HTTP Server)\n"
        printf "  ${C_BOLD}2)${C_RESET} Bun (Fast TypeScript / JavaScript Server)\n"
        printf "  ${C_BOLD}3)${C_RESET} TypeScript (Node.js + ts-node / tsx)\n"
        printf "  ${C_BOLD}4)${C_RESET} Python (FastAPI / Flask HTTP Server)\n"
        printf "  ${C_BOLD}5)${C_RESET} Java (Maven / Spring Boot / Spark)\n"
        printf "  ${C_BOLD}6)${C_RESET} Go / Golang (High Performance HTTP Server)\n"
        printf "  ${C_BOLD}7)${C_RESET} Rust (Axum / Actix Web Server)\n"
        printf "  ${C_BOLD}8)${C_RESET} C / C++ (High Performance Native Server)\n"
        printf "  ${C_BOLD}9)${C_RESET} PHP (Built-in Web Server)\n"
        printf "  ${C_BOLD}10)${C_RESET} .NET / C# (ASP.NET Core Web API)\n"
        printf "  ${C_BOLD}11)${C_RESET} Ruby (Sinatra / Puma Server)\n"
        printf "  ${C_BOLD}12)${C_RESET} Static HTML / React / Frontend Website\n"
        printf "\n"

        read -r -t 15 -p "$(echo -e "${C_YELLOW}${C_BOLD}Select choice [1-12] (Default 1): ${C_RESET}")" CHOICE 2>/dev/null || CHOICE="1"
        CHOICE="${CHOICE:-1}"

        case "${CHOICE}" in
            1) STARTER_TEMPLATE="nodejs" ;;
            2) STARTER_TEMPLATE="bun" ;;
            3) STARTER_TEMPLATE="typescript" ;;
            4) STARTER_TEMPLATE="python" ;;
            5) STARTER_TEMPLATE="java" ;;
            6) STARTER_TEMPLATE="golang" ;;
            7) STARTER_TEMPLATE="rust" ;;
            8) STARTER_TEMPLATE="c-cpp" ;;
            9) STARTER_TEMPLATE="php" ;;
            10) STARTER_TEMPLATE="dotnet" ;;
            11) STARTER_TEMPLATE="ruby" ;;
            12) STARTER_TEMPLATE="static" ;;
            *) STARTER_TEMPLATE="nodejs" ;;
        esac
    else
        log "Non-interactive environment detected. Defaulting to Node.js starter."
        STARTER_TEMPLATE="nodejs"
    fi
fi

# -----------------------------------------------------------------------------
# 3. Apply Starter Template if requested
# -----------------------------------------------------------------------------
# Only into an empty workspace: the variable stays set in the panel, and
# regenerating on every boot overwrote the user's edited files.
if [ "${FILE_COUNT}" -eq 0 ] && [ -n "${STARTER_TEMPLATE}" ] && [ "${STARTER_TEMPLATE}" != "empty" ]; then
    log "Generating starter project for template: '${STARTER_TEMPLATE}'..."
    case "${STARTER_TEMPLATE}" in
        nodejs|javascript|js)
            cat << 'EOF' > package.json
{
  "name": "potenfyr-node-server",
  "version": "1.0.0",
  "main": "index.js",
  "scripts": {
    "start": "node index.js"
  },
  "dependencies": {}
}
EOF
            cat << 'EOF' > index.js
const http = require('http');
const port = process.env.SERVER_PORT || process.env.PORT || process.env.FEATHER_PORT || 8080;

const server = http.createServer((req, res) => {
  res.writeHead(200, { 'Content-Type': 'application/json' });
  res.end(JSON.stringify({
    status: 'online',
    message: 'Hello from PotenFYR Multi-Language Eggs!',
    runtime: `Node.js ${process.version}`,
    timestamp: new Date().toISOString()
  }, null, 2));
});

server.listen(port, '0.0.0.0', () => {
  console.log(`[PotenFYR] Node.js server listening on port ${port}`);
});
EOF
            LANGUAGE="nodejs"
            MAIN_FILE="index.js"
            ;;

        bun)
            cat << 'EOF' > index.ts
const port = Number(process.env.SERVER_PORT || process.env.PORT || process.env.FEATHER_PORT || 8080);

console.log(`[PotenFYR] Bun HTTP server listening on port ${port}`);

Bun.serve({
  port: port,
  fetch(req) {
    return new Response(JSON.stringify({
      status: "online",
      message: "Hello from PotenFYR Bun Egg!",
      runtime: `Bun ${Bun.version}`,
      url: req.url,
      timestamp: new Date().toISOString()
    }, null, 2), {
      headers: { "Content-Type": "application/json" }
    });
  }
});
EOF
            LANGUAGE="bun"
            MAIN_FILE="index.ts"
            [ "${RUNNER}" = "auto" ] || [ -z "${RUNNER}" ] && RUNNER="bun"
            ;;

        typescript|ts)
            cat << 'EOF' > package.json
{
  "name": "potenfyr-typescript-server",
  "version": "1.0.0",
  "main": "src/index.ts",
  "scripts": {
    "start": "ts-node src/index.ts",
    "build": "tsc"
  },
  "dependencies": {},
  "devDependencies": {
    "typescript": "^5.4.0",
    "@types/node": "^20.0.0",
    "ts-node": "^10.9.2"
  }
}
EOF
            cat << 'EOF' > tsconfig.json
{
  "compilerOptions": {
    "target": "ES2022",
    "module": "commonjs",
    "moduleResolution": "node",
    "strict": true,
    "esModuleInterop": true,
    "skipLibCheck": true,
    "forceConsistentCasingInFileNames": true,
    "outDir": "./dist"
  },
  "include": ["src/**/*"]
}
EOF
            mkdir -p src
            cat << 'EOF' > src/index.ts
import * as http from 'http';

const port = process.env.SERVER_PORT || process.env.PORT || process.env.FEATHER_PORT || 8080;

const server = http.createServer((req, res) => {
  res.writeHead(200, { 'Content-Type': 'application/json' });
  res.end(JSON.stringify({
    status: 'online',
    message: 'Hello from PotenFYR TypeScript Egg!',
    runtime: `Node.js ${process.version} + TypeScript`,
    timestamp: new Date().toISOString()
  }, null, 2));
});

server.listen(Number(port), '0.0.0.0', () => {
  console.log(`[PotenFYR] TypeScript server listening on port ${port}`);
});
EOF
            LANGUAGE="typescript"
            MAIN_FILE="src/index.ts"
            [ "${RUNNER}" = "auto" ] || [ -z "${RUNNER}" ] && RUNNER="tsx"
            ;;

        python|py)
            cat << 'EOF' > requirements.txt
# Add python dependencies
EOF
            cat << 'EOF' > main.py
import os
from http.server import HTTPServer, BaseHTTPRequestHandler
import json
from datetime import datetime

PORT = int(os.environ.get("SERVER_PORT", os.environ.get("PORT", os.environ.get("FEATHER_PORT", 8080))))

class RequestHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header('Content-type', 'application/json')
        self.end_headers()
        response = {
            "status": "online",
            "message": "Hello from PotenFYR Python Egg!",
            "python_version": os.sys.version,
            "timestamp": datetime.utcnow().isoformat()
        }
        self.wfile.write(json.dumps(response, indent=2).encode('utf-8'))

print(f"[PotenFYR] Python HTTP server listening on port {PORT}")
httpd = HTTPServer(('0.0.0.0', PORT), RequestHandler)
httpd.serve_forever()
EOF
            LANGUAGE="python"
            MAIN_FILE="main.py"
            ;;

        golang|go)
            cat << 'EOF' > go.mod
module potenfyr-server

go 1.22
EOF
            cat << 'EOF' > main.go
package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"runtime"
	"time"
)

type StatusResponse struct {
	Status    string `json:"status"`
	Message   string `json:"message"`
	GoVersion string `json:"go_version"`
	Time      string `json:"timestamp"`
}

func main() {
	port := os.Getenv("SERVER_PORT")
	if port == "" {
		port = os.Getenv("PORT")
	}
	if port == "" {
		port = os.Getenv("FEATHER_PORT")
	}
	if port == "" {
		port = "8080"
	}

	http.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		resp := StatusResponse{
			Status:    "online",
			Message:   "Hello from PotenFYR Golang Egg!",
			GoVersion: runtime.Version(),
			Time:      time.Now().UTC().Format(time.RFC3339),
		}
		json.NewEncoder(w).Encode(resp)
	})

	fmt.Printf("[PotenFYR] Go HTTP server listening on port %s\n", port)
	if err := http.ListenAndServe("0.0.0.0:"+port, nil); err != nil {
		fmt.Printf("Server failed: %v\n", err)
	}
}
EOF
            LANGUAGE="golang"
            MAIN_FILE="main.go"
            ;;

        rust|rs)
            mkdir -p src
            cat << 'EOF' > Cargo.toml
[package]
name = "potenfyr-rust-server"
version = "0.1.0"
edition = "2021"

[dependencies]
EOF
            cat << 'EOF' > src/main.rs
use std::env;
use std::io::Write;
use std::net::TcpListener;

fn main() {
    let port = env::var("SERVER_PORT")
        .or_else(|_| env::var("PORT"))
        .or_else(|_| env::var("FEATHER_PORT"))
        .unwrap_or_else(|_| "8080".to_string());
    let addr = format!("0.0.0.0:{}", port);
    let listener = TcpListener::bind(&addr).expect("Could not bind port");
    println!("[PotenFYR] Rust server listening on http://{}", addr);

    for stream in listener.incoming() {
        if let Ok(mut stream) = stream {
            let body = "{\"status\":\"online\",\"message\":\"Hello from PotenFYR Rust Egg!\"}";
            let response = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                body.len(),
                body
            );
            let _ = stream.write_all(response.as_bytes());
        }
    }
}
EOF
            LANGUAGE="rust"
            ;;

        static|html)
            cat << 'EOF' > index.html
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>PotenFYR Static Server</title>
  <style>
    body { font-family: system-ui, -apple-system, sans-serif; background: #0f172a; color: #f8fafc; display: flex; align-items: center; justify-content: center; height: 100vh; margin: 0; }
    .card { background: #1e293b; padding: 2.5rem; border-radius: 1rem; box-shadow: 0 10px 25px rgba(0,0,0,0.5); text-align: center; border: 1px solid #334155; }
    h1 { color: #38bdf8; margin-top: 0; }
    p { color: #94a3b8; font-size: 1.1rem; }
    .badge { display: inline-block; background: #0284c7; color: white; padding: 0.25rem 0.75rem; border-radius: 9999px; font-size: 0.85rem; font-weight: 600; margin-top: 1rem; }
  </style>
</head>
<body>
  <div class="card">
    <h1>🚀 PotenFYR Static Server</h1>
    <p>Your static website / SPA is live and running at peak performance!</p>
    <div class="badge">Multi-Language Eggs</div>
  </div>
</body>
</html>
EOF
            LANGUAGE="static"
            ;;

        java)
            cat << 'EOF' > Main.java
import com.sun.net.httpserver.HttpServer;
import java.net.InetSocketAddress;

public class Main {
    public static void main(String[] args) throws Exception {
        int port = Integer.parseInt(System.getenv().getOrDefault("SERVER_PORT", "8080"));
        HttpServer server = HttpServer.create(new InetSocketAddress("0.0.0.0", port), 0);
        server.createContext("/", exchange -> {
            byte[] body = "{\"status\":\"online\",\"message\":\"Hello from PotenFYR Java Egg!\"}".getBytes();
            exchange.getResponseHeaders().set("Content-Type", "application/json");
            exchange.sendResponseHeaders(200, body.length);
            exchange.getResponseBody().write(body);
            exchange.close();
        });
        server.start();
        System.out.println("[PotenFYR] Java server listening on port " + port);
    }
}
EOF
            LANGUAGE="java"
            MAIN_FILE="Main.java"
            ;;

        dotnet|csharp)
            # Target whichever SDK is active instead of a hardcoded framework.
            cat << 'EOF' > server.csproj
<Project Sdk="Microsoft.NET.Sdk.Web">
  <PropertyGroup>
    <TargetFramework>net$(BundledNETCoreAppTargetFrameworkVersion)</TargetFramework>
    <ImplicitUsings>enable</ImplicitUsings>
  </PropertyGroup>
</Project>
EOF
            cat << 'EOF' > Program.cs
var app = WebApplication.CreateBuilder(args).Build();
app.MapGet("/", () => new { status = "online", message = "Hello from PotenFYR .NET Egg!" });
app.Run($"http://0.0.0.0:{Environment.GetEnvironmentVariable("SERVER_PORT") ?? "8080"}");
EOF
            LANGUAGE="dotnet"
            MAIN_FILE="Program.cs"
            ;;

        c-cpp|cpp|c)
            cat << 'EOF' > main.c
#include <netinet/in.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

int main(void) {
    const char *env = getenv("SERVER_PORT");
    int port = env ? atoi(env) : 8080, on = 1;
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = INADDR_ANY;
    addr.sin_port = htons(port);
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof on);
    if (bind(fd, (struct sockaddr *)&addr, sizeof addr) || listen(fd, 64)) { perror("listen"); return 1; }
    printf("[PotenFYR] C server listening on port %d\n", port);
    fflush(stdout);
    for (;;) {
        char buf[4096];
        const char *body = "{\"status\":\"online\",\"message\":\"Hello from PotenFYR C Egg!\"}";
        int client = accept(fd, NULL, NULL);
        if (client < 0) continue;
        if (read(client, buf, sizeof buf) > 0)
            dprintf(client, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %zu\r\nConnection: close\r\n\r\n%s", strlen(body), body);
        close(client);
    }
}
EOF
            LANGUAGE="c-cpp"
            MAIN_FILE="main.c"
            ;;

        *)
            # php, ruby, ...: section 9 writes the default entry file for the language
            LANGUAGE="${STARTER_TEMPLATE}"
            ;;
    esac
    ok "Starter template generated"
fi

# Start the panel stop-command watcher only now: before it, stdin belongs to
# the interactive setup wizard (first boot in an empty workspace) and to git
# credential prompts. From here on every long phase (dep sync, build, app run)
# is covered, and stop commands typed by the daemon land with the watcher.
start_stop_watcher

# -----------------------------------------------------------------------------
# 4. Production Multi-Process Supervisor (Procfile support)
# -----------------------------------------------------------------------------
# Built for multi-layer / microservice-style apps inside ONE container:
#
#   Procfile:
#     web:      node server.js
#     worker:   wait_port 127.0.0.1 5432 60 && node worker.js
#     api:      python -m uvicorn api:app --port $SERVER_PORT
#
#   * SUPERVISOR=procfile forces this mode even when a single language is
#     detected; SUPERVISOR=single disables it entirely (default: auto).
#   * PROCFILE_RESTART=1 (default) restarts crashed processes with backoff,
#     giving up after PROCFILE_MAX_RESTARTS within the backoff window.
#   * PROCFILE_LOGS=1 mirrors each process stream to .logs/processes/<name>.log
#   * wait_port <host> <port> [timeout_s] is exported for startup ordering
#     (e.g. wait for an external database before booting the web layer).
#   * SIGTERM/SIGINT relay to ALL children for clean panel stops.
# -----------------------------------------------------------------------------

SUPERVISOR="${SUPERVISOR:-auto}"
PROCFILE_RESTART="${PROCFILE_RESTART:-1}"
PROCFILE_MAX_RESTARTS="${PROCFILE_MAX_RESTARTS:-5}"
PROCFILE_LOGS="${PROCFILE_LOGS:-0}"

wait_port() { # wait_port <host> <port> [timeout_seconds=30]
    local host="$1" port="$2" timeout="${3:-30}" waited=0
    while [ "${waited}" -lt "${timeout}" ]; do
        if (exec 3<>"/dev/tcp/${host}/${port}") 2>/dev/null; then
            exec 3>&- 3<&- 2>/dev/null || true
            return 0
        fi
        sleep 1; waited=$((waited+1))
    done
    warn "wait_port: ${host}:${port} not reachable within ${timeout}s."
    return 1
}
export -f wait_port

PROC_PIDS=""; PROC_NAMES=""; PROC_FAILED=""

proc_shutdown_all() {
    local p
    for p in ${PROC_PIDS}; do
        [ -n "${p}" ] && [ "${p}" -gt 1 ] 2>/dev/null && terminate_process_tree "${p}" 4
    done
    PROC_PIDS=""
}

run_procfile() {
    local procfile="Procfile"
    [ -f "${procfile}" ] || return 1

    log "Procfile detected! Launching Production Multi-Process Supervisor..."
    mkdir -p "${WORK_DIR}/.logs/processes" 2>/dev/null || true

    declare -A RESTART_COUNT FIRST_SEEN
    while IFS=':' read -r name cmd || [ -n "$name" ]; do
        case "$name" in \#*) continue ;; esac
        [ -z "$name" ] && continue
        cmd=$(echo "$cmd" | sed -e 's/^[[:space:]]*//')
        [ -z "$cmd" ] && continue

        log "Starting process: [${name}] -> ${cmd}"
        RESTART_COUNT["${name}"]=0
        FIRST_SEEN["${name}"]=$(date +%s)
        (
            export PROCESS_NAME="${name}"
            export SERVER_PORT PORT FEATHER_PORT PUFFER_PORT HTTP_PORT
            if [ "${PROCFILE_LOGS}" = "1" ]; then
                run_with_env "${cmd}" 2>&1 \
                    | tee -a "${WORK_DIR}/.logs/processes/${name}.log" \
                    | while IFS= read -r line; do printf "\033[1;36m[%s]\033[0m %s\n" "${name}" "${line}"; done
            else
                run_with_env "${cmd}" 2>&1 \
                    | while IFS= read -r line; do printf "\033[1;36m[%s]\033[0m %s\n" "${name}" "${line}"; done
            fi
        ) &
        PROC_PIDS="${PROC_PIDS} $!"
        PROC_NAMES="${PROC_NAMES} ${name}"
    done < "${procfile}"

    # Supervise: restart crashed children (backoff), report, and exit when all dead
    while [ "${RUN_LOOP:-1}" -eq 1 ]; do
        sleep 1
        [ "${RUN_LOOP:-1}" -eq 0 ] && break
        local idx=0 alive=0 new_pids="" new_names=""
        for p in ${PROC_PIDS}; do
            idx=$((idx+1))
            local n; n=$(echo "${PROC_NAMES}" | awk '{print $'"${idx}"'}')
            if kill -0 "${p}" 2>/dev/null; then
                alive=$((alive+1)); new_pids="${new_pids} ${p}"; new_names="${new_names} ${n}"
                continue
            fi
            wait "${p}" 2>/dev/null; local rc=$?
            [ "${RUN_LOOP:-1}" = "0" ] && continue   # shutting down: don't restart
            if [ "${PROCFILE_RESTART}" = "1" ]; then
                local now count
                now=$(date +%s)
                count=$(( ${RESTART_COUNT["${n}"]:-0} + 1 ))
                RESTART_COUNT["${n}"]="${count}"
                if [ "${count}" -gt "${PROCFILE_MAX_RESTARTS}" ]; then
                    warn "[${n}] exceeded ${PROCFILE_MAX_RESTARTS} restart attempts - giving up on this process."
                    PROC_FAILED="${PROC_FAILED} ${n}"
                    continue
                fi
                warn "[${n}] exited (code ${rc}). Restarting (attempt ${count}/${PROCFILE_MAX_RESTARTS}) in $((count))s..."
                sleep "${count}"   # linear backoff: 1s, 2s, 3s...
                (
                    export PROCESS_NAME="${n}"
                    run_with_env "$(grep -E "^${n}:" "${procfile}" | head -n1 | sed -E 's/^[^:]+:[[:space:]]*//')" 2>&1 \
                        | while IFS= read -r line; do printf "\033[1;36m[%s]\033[0m %s\n" "${n}" "${line}"; done
                ) &
                new_pids="${new_pids} $!"; new_names="${new_names} ${n}"
            else
                warn "[${n}] exited (code ${rc}). PROCFILE_RESTART=0 - not restarting."
            fi
        done
        PROC_PIDS="${new_pids}"; PROC_NAMES="${new_names}"
        if [ "${alive}" = "0" ]; then
            if [ -n "${PROC_FAILED// /}" ]; then
                fail "All supervised processes have stopped. See .logs/processes/ for details."
            fi
            break
        fi
    done
    ok "All supervised processes exited cleanly."
    exit 0
}

case "${SUPERVISOR}" in
    procfile|multi|all)
        run_procfile || warn "SUPERVISOR=procfile requested but no Procfile found - continuing single-process."
        ;;
    single|none) : ;;   # explicitly disabled
    *)
        if [ -f "Procfile" ] && [ "${LANGUAGE}" = "auto" ] && [ -z "${CUSTOM_COMMAND}" ]; then
            run_procfile
        fi
        ;;
esac

# -----------------------------------------------------------------------------
# 5. Project & Language Auto-Detection Engine
# -----------------------------------------------------------------------------
# Language detection scores every candidate from the project's own files and
# the highest score wins:
#   +4  the language's entry file exists (the file the launcher will run)
#   +2  its manifest exists (package.json, requirements.txt, go.mod, ...)
#   +1  a secondary marker (tsconfig.json, a loose source file)
# Entry files outweigh manifests, so a Python app with a package.json for
# tooling runs as Python, and a Node app with a stray main.py runs as Node.
# Equal scores go to the earlier language in the order list below. Explicit runtime
# lockfiles (bun, deno) and static sites are decided first.
_lang_score() { # _lang_score <language> -> prints score
    local s=0 f
    case "$1" in
        python)
            for f in main.py app.py server.py manage.py bot.py src/main.py src/app.py; do [ -f "$f" ] && s=$((s+4)) && break; done
            for f in requirements.txt pyproject.toml Pipfile setup.py; do [ -f "$f" ] && s=$((s+2)) && break; done ;;
        nodejs)
            for f in index.js app.js server.js main.js src/index.js src/app.js src/server.js src/main.js; do [ -f "$f" ] && s=$((s+4)) && break; done
            [ -f package.json ] && s=$((s+2))
            ls ./*.js >/dev/null 2>&1 && s=$((s+1)) ;;
        typescript)
            for f in src/index.ts index.ts src/app.ts app.ts src/server.ts server.ts src/main.ts main.ts; do [ -f "$f" ] && s=$((s+4)) && break; done
            if [ -f package.json ] && grep -qE '"typescript"|"ts-node"|"tsx"' package.json 2>/dev/null; then s=$((s+2)); fi
            [ -f tsconfig.json ] && s=$((s+1))
            ls ./*.ts >/dev/null 2>&1 && s=$((s+1)) ;;
        golang)
            for f in main.go cmd/server/main.go cmd/main.go; do [ -f "$f" ] && s=$((s+4)) && break; done
            [ -f go.mod ] && s=$((s+2)) ;;
        rust)     [ -f Cargo.toml ] && s=$((s+2)) ;;
        java)     { [ -f pom.xml ] || [ -f build.gradle ] || [ -f build.gradle.kts ]; } && s=$((s+2))
                  ls ./*.jar >/dev/null 2>&1 && s=$((s+2)) ;;
        dotnet)   { ls ./*.csproj ./*.sln >/dev/null 2>&1 || [ -f Program.cs ]; } && s=$((s+2)) ;;
        php)      [ -f index.php ] && s=$((s+4))
                  [ -f composer.json ] && s=$((s+2)) ;;
        ruby)     for f in app.rb main.rb server.rb config.ru; do [ -f "$f" ] && s=$((s+4)) && break; done
                  [ -f Gemfile ] && s=$((s+2)) ;;
        c-cpp)    { [ -f Makefile ] || [ -f CMakeLists.txt ]; } && s=$((s+2))
                  ls ./*.c ./*.cpp >/dev/null 2>&1 && s=$((s+1)) ;;
        zig)      [ -f build.zig ] && s=$((s+2))
                  ls ./*.zig >/dev/null 2>&1 && s=$((s+1)) ;;
        swift)    [ -f Package.swift ] && s=$((s+2))
                  ls ./*.swift >/dev/null 2>&1 && s=$((s+1)) ;;
        dart)     [ -f pubspec.yaml ] && s=$((s+2))
                  ls ./*.dart >/dev/null 2>&1 && s=$((s+1)) ;;
        elixir)   [ -f mix.exs ] && s=$((s+2))
                  ls ./*.ex >/dev/null 2>&1 && s=$((s+1)) ;;
        lua)      ls ./*.lua >/dev/null 2>&1 && s=$((s+1)) ;;
        bash)     for f in ./*.sh; do
                      case "${f#./}" in entrypoint.sh|run.sh|install.sh|install-runtime.sh) ;; *) [ -f "$f" ] && s=$((s+1)) && break ;; esac
                  done ;;
    esac
    echo "${s}"
}

detect_language() {
    if [ "${LANGUAGE}" != "auto" ] && [ -n "${LANGUAGE}" ]; then
        # Aliases no later branch knows would silently fall through to Node.js.
        case "$(_pf_lc "${LANGUAGE}")" in
            node)                         echo nodejs ;;
            python3)                      echo python ;;
            rs|cargo|rustc)               echo rust ;;
            jdk|openjdk|temurin)          echo java ;;
            csharp|fsharp|vb|net|.net)    echo dotnet ;;
            c|cpp|c++|cxx)                echo c-cpp ;;
            rb)                           echo ruby ;;
            sh|shell)                     echo bash ;;
            html)                         echo static ;;
            *)                            _pf_lc "${LANGUAGE}" ;;
        esac
        return
    fi

    if [ -f "index.html" ] || [ -f "dist/index.html" ] || [ -f "build/index.html" ] || [ -f "public/index.html" ]; then
        if [ ! -f "package.json" ] && [ ! -f "main.py" ] && [ ! -f "main.go" ] && [ ! -f "Cargo.toml" ] && [ ! -f "pom.xml" ]; then
            echo "static"; return
        fi
    fi

    if [ -f "bun.lock" ] || [ -f "bun.lockb" ] || [ -f "bunfig.toml" ]; then
        echo "bun"; return
    fi
    if [ -f "deno.json" ] || [ -f "deno.jsonc" ]; then
        echo "deno"; return
    fi

    local lang best="" best_score=0 score
    local order="python nodejs typescript golang rust java dotnet php ruby c-cpp zig swift dart elixir lua bash"
    for lang in ${order}; do
        score="$(_lang_score "${lang}")"
        if [ "${score}" -gt "${best_score}" ]; then
            best="${lang}"; best_score="${score}"
        fi
    done
    echo "${best:-nodejs}"
}

# _main_fits_lang <main-file> <language>: does the entry file's extension belong
# to the language? JavaScript and TypeScript entries are interchangeable.
_main_fits_lang() {
    case "$2" in
        python|py)                  case "$1" in *.py) return 0 ;; esac ;;
        nodejs|javascript|js|typescript|ts|bun|deno)
                                    case "$1" in *.js|*.mjs|*.cjs|*.jsx|*.ts|*.tsx|*.mts|*.cts) return 0 ;; esac ;;
        golang|go)                  case "$1" in *.go) return 0 ;; esac ;;
        rust|rs)                    case "$1" in *.rs) return 0 ;; esac ;;
        php)                        case "$1" in *.php) return 0 ;; esac ;;
        ruby)                       case "$1" in *.rb|*.ru) return 0 ;; esac ;;
        bash|sh)                    case "$1" in *.sh) return 0 ;; esac ;;
        static)                     case "$1" in *.html) return 0 ;; esac ;;
        *)                          return 0 ;;
    esac
    return 1
}

DETECTED_LANG=$(detect_language)

# A pinned entry point must belong to the language in effect. Pins written by an
# earlier detection can disagree with the current language (LANGUAGE=nodejs with
# MAIN_FILE=main.py would run "node main.py"), so drop the pins and detect again.
# Only values from .multi-prog.conf are touched; a value typed in the panel is
# never written there.
_pinned_main="$(grep -E '^MAIN_FILE=' "${CONF_FILE}" 2>/dev/null | tail -n1 | cut -d= -f2-)"
if [ -n "${_pinned_main}" ] && [ "${MAIN_FILE}" = "${_pinned_main}" ] \
        && ! _main_fits_lang "${_pinned_main}" "${DETECTED_LANG}"; then
    warn "Pinned entry point '${_pinned_main}' does not match language '${DETECTED_LANG}' - re-running auto-detection."
    sed -i -e '/^MAIN_FILE=/d' -e '/^LANGUAGE=/d' -e '/^RUNNER=/d' "${CONF_FILE}" 2>/dev/null || true
    LANGUAGE="auto"; RUNNER="auto"; MAIN_FILE="auto"
    DETECTED_LANG=$(detect_language)
fi
unset _pinned_main
log "Target Language / Runtime: ${C_BOLD}${DETECTED_LANG}${C_RESET}"

# -----------------------------------------------------------------------------
# 5.5 Runtime Version Resolution & Per-Version Environment Isolation
# -----------------------------------------------------------------------------
# * RUNTIME_VERSION is validated & resolved ONCE through live upstream feeds:
#     keywords: latest stable lts alpha beta rc preview nightly canary dev
#     versions: 22 | 22.1 | 22.1.4 (v-prefix tolerated) - garbage fails fast.
# * Each language+series keeps its own environment folder under .environments/
#   so switching languages or major versions NEVER deletes or corrupts another:
#
#     .environments/<language>/<series>/    caches, homes, shims, tool state
#     .environments/active                  last used instance (marker)
#     .environments/.resolved/<lang>        resolved concrete version cache
#
#   Same series, newer patch -> compatible: SAME folder reused (info message).
#   New series/major         -> breaking: NEW folder created, old preserved,
#                               console warning lists old folders + sizes and
#                               how to delete them manually (nothing is auto-
#                               deleted, by design).
# -----------------------------------------------------------------------------

ENV_ROOT="${WORK_DIR}/.environments"
ACTIVE_ENV_FILE="${ENV_ROOT}/active"
RESOLVED_CACHE_DIR="${ENV_ROOT}/.resolved"
mkdir -p "${ENV_ROOT}" "${RESOLVED_CACHE_DIR}" 2>/dev/null || true

resolve_runtime_version() {
    # Resolves once per boot; cached under .environments/.resolved/<lang>
    # stdout is the return value: every message here must go to stderr.
    local lang="$1" req="${RUNTIME_VERSION:-latest}" out

    local resolver="${TOOLS_DIR}/resolve-version.sh"
    [ -f "${resolver}" ] || resolver="/resolve-version.sh"
    if [ ! -f "${resolver}" ]; then
        mkdir -p ${POTENFYR_SCRATCH:-${WORK_DIR:-${PWD}}/.scratch}/launcher 2>/dev/null || true
        curl -fsSL --retry 3 --connect-timeout 10 \
            "https://raw.githubusercontent.com/PotenFYR-Studios/Prog-Language-Eggs/master/resolve-version.sh" \
            -o ${POTENFYR_SCRATCH:-${WORK_DIR:-${PWD}}/.scratch}/launcher/resolve-version.sh 2>/dev/null || true
        resolver="${POTENFYR_SCRATCH:-${WORK_DIR:-${PWD}}/.scratch}/launcher/resolve-version.sh"
    fi
    [ -f "${resolver}" ] || { warn "Version resolver unavailable; continuing with raw request '${req}'." >&2; echo "${req}"; return 0; }

    if ! out=$(bash "${resolver}" "${lang}" "${req}"); then
        warn "Version request '${req}' could not be used for ${lang} - running the version shipped in the image." >&2
        _egg_error_log "launcher" "RUNTIME_VERSION='${req}' rejected for ${lang} - see .logs/version-resolver.log"
        return 1
    fi
    printf '%s\n' "${out}"
    printf '%s\n' "${out}" > "${RESOLVED_CACHE_DIR}/${lang}" 2>/dev/null || true
}

env_series_of() { # compatibility domain: which versions share one environment folder
    local lang="$1" v="${2:-}"
    local r="${v#v}" mm=""
    [[ "${r}" =~ ^[0-9]+\.[0-9]+ ]] && mm="${BASH_REMATCH[0]}"   # major.minor, also for 1.28rc1
    case "${lang}" in
        nodejs|javascript|js|typescript|ts)
            [[ "${r}" =~ ^[0-9]+ ]] && echo "node${r%%.*}" || echo "current" ;;
        python|py)
            if [ -n "${mm}" ]; then echo "py${mm}"; elif [[ "${r}" =~ ^[0-9]+ ]]; then echo "py${r}.x"; else echo "current"; fi ;;
        golang|go)
            if [ -n "${mm}" ]; then echo "go${mm}"; else echo "current"; fi ;;
        java)
            [[ "${r}" =~ ^[0-9]+ ]] && echo "jdk${r%%[!0-9]*}" || echo "current" ;;
        dotnet)
            if [ -n "${mm}" ]; then echo "net${mm}"; elif [[ "${r}" =~ ^[0-9]+$ ]]; then echo "net${r}.0"; else echo "current"; fi ;;
        bun|deno|php|ruby|zig|dart|swift|julia|nim)
            [[ "${r}" =~ ^[0-9]+ ]] && echo "${lang}-${r%%.*}" || echo "current" ;;
        rust)
            case "${r}" in stable|beta*|nightly*) echo "rust-${r%%-*}" ;; *) [ -n "${mm}" ] && echo "rust-${mm}" || echo "rust-stable" ;; esac ;;
        *)
            echo "default" ;;
    esac
}

read_env_active() {
    ENV_PREV_LANG=""; ENV_PREV_SERIES=""
    [ -f "${ACTIVE_ENV_FILE}" ] || return 1
    local line
    line=$(head -n1 "${ACTIVE_ENV_FILE}" 2>/dev/null | tr -d '\r')
    ENV_PREV_LANG="$(echo "${line}" | awk -F'|' '{print $1}')"
    ENV_PREV_SERIES="$(echo "${line}" | awk -F'|' '{print $2}')"
    [ -n "${ENV_PREV_LANG}" ]
}

scan_retained_environments() {
    local found="" d l s size
    for d in "${ENV_ROOT}"/*/*; do
        [ -d "${d}" ] || continue
        l="$(basename "$(dirname "${d}")")"
        s="$(basename "${d}")"
        [ "${l}" = "${DETECTED_LANG}" ] && [ "${s}" = "${ENV_SERIES}" ] && continue
        find "${d}" -mindepth 1 2>/dev/null | grep -q . || continue
        size=$(du -sh "${d}" 2>/dev/null | awk '{print $1}')
        found="${found}    - .environments/${l}/${s} (${size})\n"
    done
    if [ -n "${found}" ]; then
        printf "\n" >&2
        printf "${C_YELLOW}${C_BOLD}[PotenFYR][!] RETAINED ENVIRONMENTS FROM PREVIOUS CONFIGURATIONS${C_RESET}\n" >&2
        printf "${C_YELLOW}  Kept untouched on purpose (nothing is auto-deleted):%b${C_RESET}\n" "${found}" >&2
        printf "${C_DIM}    Delete any of these manually via the panel File Manager when you no longer need them.${C_RESET}\n" >&2
        printf "\n" >&2
    fi
}

setup_isolated_environment() {
    read_env_active || true
    # A version pinned for the previous language says nothing about this one.
    if [ -n "${ENV_PREV_LANG}" ] && [ "$(_runtime_canon "${ENV_PREV_LANG}")" != "$(_runtime_canon "${DETECTED_LANG}")" ] \
            && grep -qxF "RUNTIME_VERSION=${RUNTIME_VERSION:-}" "${CONF_FILE}" 2>/dev/null; then
        sed -i '/^RUNTIME_VERSION=/d' "${CONF_FILE}" 2>/dev/null || true
        RUNTIME_VERSION="latest"
    fi
    # Empty = nothing resolved: the image's own version runs, and is what the card shows.
    RUNTIME_VERSION_RESOLVED="$(resolve_runtime_version "${DETECTED_LANG}")" || RUNTIME_VERSION_RESOLVED=""
    export RUNTIME_VERSION_RESOLVED

    ENV_SERIES=$(env_series_of "${DETECTED_LANG}" "${RUNTIME_VERSION_RESOLVED}")
    ENV_DIR="${ENV_ROOT}/${DETECTED_LANG}/${ENV_SERIES}"
    mkdir -p "${ENV_DIR}/bin" 2>/dev/null || true

    if [ -n "${ENV_PREV_LANG}" ]; then
        if [ "${ENV_PREV_LANG}" = "${DETECTED_LANG}" ] && [ "${ENV_PREV_SERIES}" = "${ENV_SERIES}" ]; then
            info "Environment reused: ${DETECTED_LANG} [${ENV_SERIES}] (compatible series)."
        elif [ "${ENV_PREV_LANG}" != "${DETECTED_LANG}" ]; then
            printf "\n" >&2
            printf "${C_YELLOW}${C_BOLD}[PotenFYR][!] LANGUAGE CHANGE DETECTED (%s -> %s)${C_RESET}\n" "${ENV_PREV_LANG}" "${DETECTED_LANG}" >&2
            printf "${C_YELLOW}  A separate environment was created: .environments/%s/%s${C_RESET}\n" "${DETECTED_LANG}" "${ENV_SERIES}" >&2
            printf "${C_YELLOW}  Your previous %s environment is preserved at .environments/%s/${C_RESET}\n" "${ENV_PREV_LANG}" "${ENV_PREV_LANG}" >&2
            printf "${C_DIM}  Nothing was deleted. Remove old environments manually when no longer needed.${C_RESET}\n" >&2
            printf "\n" >&2
        else
            printf "\n" >&2
            printf "${C_YELLOW}${C_BOLD}[PotenFYR][!] BREAKING VERSION CHANGE (%s: %s -> %s)${C_RESET}\n" "${DETECTED_LANG}" "${ENV_PREV_SERIES}" "${ENV_SERIES}" >&2
            printf "${C_YELLOW}  Major-version boundaries get their OWN environment folder.${C_RESET}\n" >&2
            printf "${C_YELLOW}  New environment : .environments/%s/%s${C_RESET}\n" "${DETECTED_LANG}" "${ENV_SERIES}" >&2
            printf "${C_YELLOW}  Previous kept at: .environments/%s/%s (safe to delete manually later)${C_RESET}\n" "${DETECTED_LANG}" "${ENV_PREV_SERIES}" >&2
            printf "\n" >&2
        fi
        scan_retained_environments
    fi

    # Route toolchain caches/state into the isolated environment folder
    case "${DETECTED_LANG}" in
        nodejs|javascript|js|typescript|ts|bun)
            export NPM_CONFIG_CACHE="${ENV_DIR}/npm-cache"
            export BUN_INSTALL="${ENV_DIR}/bun-home"
            ;;
        python|py)
            export PIP_CACHE_DIR="${ENV_DIR}/pip-cache"
            export UV_CACHE_DIR="${ENV_DIR}/uv-cache"
            ;;
        golang|go)
            export GOMODCACHE="${ENV_DIR}/gomodcache"
            export GOCACHE="${ENV_DIR}/gocache"
            ;;
        rust)
            export CARGO_HOME="${ENV_DIR}/cargo-home"
            ;;
        java)
            export GRADLE_USER_HOME="${ENV_DIR}/gradle"
            mkdir -p "${ENV_DIR}/m2" 2>/dev/null || true
            [ -w "${HOME:-/home/container}" ] && ln -sfn "${ENV_DIR}/m2" "${HOME:-/home/container}/.m2" 2>/dev/null || true
            ;;
        dotnet)
            export NUGET_PACKAGES="${ENV_DIR}/nuget"
            export DOTNET_CLI_HOME="${ENV_DIR}/dotnet-home"
            ;;
        php)     export COMPOSER_HOME="${ENV_DIR}/composer" ;;
        ruby)    export GEM_HOME="${ENV_DIR}/gems" ;;
        dart)    export PUB_CACHE="${ENV_DIR}/pub" ;;
        deno)    export DENO_DIR="${ENV_DIR}/deno" ;;
        zig)     export ZIG_GLOBAL_CACHE_DIR="${ENV_DIR}/zig-cache" ;;
    esac
    export PATH="${ENV_DIR}/bin:${PATH}"

    printf '%s|%s|%s\n' "${DETECTED_LANG}" "${ENV_SERIES}" "${RUNTIME_VERSION_RESOLVED}" > "${ACTIVE_ENV_FILE}" 2>/dev/null || \
        warn "Could not write environment marker (${ACTIVE_ENV_FILE})."
}

setup_isolated_environment

# active_runtime_bin <runtime> [version]: bin directory of an installed runtime.
# install-runtime.sh records "<version>|<bin directory>" per runtime; /opt/runtimes
# is container-local (this boot), .runtimes lives on the server volume.
active_runtime_bin() {
    local base ver dir
    for base in /opt/runtimes "${WORK_DIR}/.runtimes"; do
        IFS='|' read -r ver dir 2>/dev/null < "${base}/.active/$(_runtime_canon "$1")" || continue
        [ -n "${2:-}" ] && [ "${ver}" != "$2" ] && continue
        [ -d "${dir}" ] && { printf '%s\n' "${dir}"; return 0; }
    done 2>/dev/null
    return 1
}
RUNTIME_BASE="/opt/runtimes"
[ -w "${RUNTIME_BASE}" ] || RUNTIME_BASE="${WORK_DIR}/.runtimes"

if [ -n "${CUSTOM_RUNTIME_URL:-}" ]; then
    if ! valid_http_url "${CUSTOM_RUNTIME_URL}"; then
        fail "CUSTOM_RUNTIME_URL must be a valid http(s) URL (got: $(redact_url "${CUSTOM_RUNTIME_URL}"))."
    fi
    # The entrypoint normally installed it already this boot
    if [ -f "${TOOLS_DIR}/install-runtime.sh" ] \
            && ! active_runtime_bin custom "$(printf '%s' "${CUSTOM_RUNTIME_URL}" | sha256sum | cut -c1-16)" >/dev/null; then
        log "Downloading and configuring custom runtime from $(redact_url "${CUSTOM_RUNTIME_URL}")..."
        "${TOOLS_DIR}/install-runtime.sh" "custom" "${CUSTOM_RUNTIME_URL}" "${WORK_DIR}/.runtimes" || true
    fi
fi

# -----------------------------------------------------------------------------
# Dynamic Session-Layer PATH & Sandbox Isolation (Alternative 4 Hybrid Architecture)
# -----------------------------------------------------------------------------
build_isolated_environment() {
    local lang="${DETECTED_LANG}"
    local runner="${RUNNER:-auto}"

    # 1. Base clean system utilities
    local ISO_PATH="/usr/local/bin:/usr/bin:/bin:/usr/local/sbin:/usr/sbin:/sbin"

    # 2. Local workspace project binaries (highest priority)
    ISO_PATH="${WORK_DIR}/.local/bin:${WORK_DIR}/bin:${WORK_DIR}/node_modules/.bin:${WORK_DIR}/.venv/bin:${ISO_PATH}"
    
    # 3. User-installed local runtimes (/home/container/.runtimes/<lang>/bin)
    if [ -d "${WORK_DIR}/.runtimes" ]; then
        ISO_PATH="${WORK_DIR}/.runtimes/bin:${WORK_DIR}/.runtimes/${lang}/bin:${WORK_DIR}/.runtimes/${runner}/bin:${ISO_PATH}"
    fi

    # 4. Activate ONLY the selected isolated runtime prefix
    case "${lang}" in
        typescript|ts)
            if [ "${runner}" = "bun" ]; then
                ISO_PATH="/opt/runtimes/bun/bin:${ISO_PATH}"
            elif [ "${runner}" = "deno" ]; then
                ISO_PATH="/opt/runtimes/deno/bin:${ISO_PATH}"
            else
                ISO_PATH="/opt/runtimes/node/bin:${ISO_PATH}"
            fi
            ;;
        bun)
            ISO_PATH="/opt/runtimes/bun/bin:${ISO_PATH}"
            ;;
        deno)
            ISO_PATH="/opt/runtimes/deno/bin:${ISO_PATH}"
            ;;
        node|nodejs|javascript|js)
            ISO_PATH="/opt/runtimes/node/bin:${ISO_PATH}"
            ;;
        python|py)
            ISO_PATH="/opt/runtimes/uv/bin:/opt/runtimes/python/bin:${ISO_PATH}"
            # Project venv (created by the dependency sync) must win over the
            # runtime prefix above so python3/uvicorn resolve to its packages.
            [ -x "${WORK_DIR}/.venv/bin/python" ] && ISO_PATH="${WORK_DIR}/.venv/bin:${ISO_PATH}"
            ;;
        rust)
            ISO_PATH="/opt/cargo/bin:${ISO_PATH}"
            ;;
        golang|go)
            ISO_PATH="${WORK_DIR}/go/bin:/opt/go/bin:/opt/runtimes/go/bin:${ISO_PATH}"
            ;;
        zig)
            ISO_PATH="/opt/runtimes/zig:${ISO_PATH}"
            ;;
        dart)
            ISO_PATH="/opt/runtimes/dart-sdk/bin:${ISO_PATH}"
            ;;
        dotnet)
            ISO_PATH="/opt/dotnet:${WORK_DIR}/.dotnet:${ISO_PATH}"
            ;;
    esac

    # 5. Handle EXTRA_RUNTIMES if specified (e.g. EXTRA_RUNTIMES="python,bun")
    if [ -n "${EXTRA_RUNTIMES:-}" ]; then
        local IFS=','
        for ext in ${EXTRA_RUNTIMES}; do
            ext=$(echo "${ext%%@*}" | tr -d "[:space:]" | tr "[:upper:]" "[:lower:]")
            [ -n "${ext}" ] && ! runtime_skipped "${ext}" || continue
            local ext_bin
            ext_bin="$(active_runtime_bin "${ext}")" && ISO_PATH="${ext_bin}:${ISO_PATH}"
            [ -d "/opt/runtimes/${ext}/bin" ] && ISO_PATH="/opt/runtimes/${ext}/bin:${ISO_PATH}"
            [ -d "${WORK_DIR}/.runtimes/${ext}/bin" ] && ISO_PATH="${WORK_DIR}/.runtimes/${ext}/bin:${ISO_PATH}"
        done
    fi

    # 6. The resolved version of the main language wins over image and companions
    local main_bin
    if [ -n "${RUNTIME_VERSION_RESOLVED:-}" ] && main_bin="$(active_runtime_bin "${lang}" "${RUNTIME_VERSION_RESOLVED}")"; then
        ISO_PATH="${main_bin}:${ISO_PATH}"
        case "$(_runtime_canon "${lang}")" in
            java)   export JAVA_HOME="${main_bin%/bin}" ;;
            dotnet) export DOTNET_ROOT="${main_bin}" ;;
            python) [ -x "${WORK_DIR}/.venv/bin/python" ] && ISO_PATH="${WORK_DIR}/.venv/bin:${ISO_PATH}" ;;
        esac
    fi
    if [ -n "${CUSTOM_RUNTIME_URL:-}" ] && main_bin="$(active_runtime_bin custom)"; then
        ISO_PATH="${main_bin}:${ISO_PATH}"
    fi

    export PATH="${ISO_PATH}"

    # Per-language sandbox isolation directories
    export PYTHONUSERBASE="${WORK_DIR}/.local"
    export GOPATH="${WORK_DIR}/go"
    export GOCACHE="${WORK_DIR}/.cache/go-build"
    export CARGO_HOME="${WORK_DIR}/.cargo"
    export CARGO_TARGET_DIR="${WORK_DIR}/target"
    export BUN_INSTALL="${WORK_DIR}/.bun"
    export COMPOSER_HOME="${WORK_DIR}/.composer"
    export GEM_HOME="${WORK_DIR}/.gem"
    export DOTNET_CLI_HOME="${WORK_DIR}/.dotnet"
    mkdir -p "${WORK_DIR}/.local/bin" "${WORK_DIR}/bin" "${WORK_DIR}/.cache" 2>/dev/null || true
}

# Ensure runtime toolchain is present in container, install locally if absent
ensure_local_runtime() {
    local lang="${DETECTED_LANG}"
    local runner="${RUNNER:-auto}"

    build_isolated_environment

    # Check runner requirements (e.g. user selected bun or deno engine)
    if [ "${runner}" = "bun" ] && ! command -v bun >/dev/null 2>&1 && ! runtime_skipped bun; then
        log "Runner 'bun' selected but not found in PATH. Installing Bun locally..."
        local inst_script=""
        [ -f "${TOOLS_DIR}/install-runtime.sh" ] && inst_script="${TOOLS_DIR}/install-runtime.sh"
        [ -z "${inst_script}" ] && [ -f "/install-runtime.sh" ] && inst_script="/install-runtime.sh"
        if [ -n "${inst_script}" ]; then
            bash "${inst_script}" "bun" "latest" "${WORK_DIR}/.runtimes" || true
            export PATH="${WORK_DIR}/.runtimes/bin:${WORK_DIR}/.runtimes/bun/bin:/opt/runtimes/bun/bin:${PATH}"
        fi
    elif [ "${runner}" = "deno" ] && ! command -v deno >/dev/null 2>&1 && ! runtime_skipped deno; then
        log "Runner 'deno' selected but not found in PATH. Installing Deno locally..."
        local inst_script=""
        [ -f "${TOOLS_DIR}/install-runtime.sh" ] && inst_script="${TOOLS_DIR}/install-runtime.sh"
        [ -z "${inst_script}" ] && [ -f "/install-runtime.sh" ] && inst_script="/install-runtime.sh"
        if [ -n "${inst_script}" ]; then
            bash "${inst_script}" "deno" "latest" "${WORK_DIR}/.runtimes" || true
            export PATH="${WORK_DIR}/.runtimes/bin:${WORK_DIR}/.runtimes/deno/bin:/opt/runtimes/deno/bin:${PATH}"
        fi
    fi

    # Check language requirements (rebuild env first so installs are seen)
    local needed=0
    case "${lang}" in
        nodejs|javascript|js)      command -v node    >/dev/null 2>&1 || needed=1 ;;
        typescript|ts)
            if [ "${runner}" = "bun" ]; then
                command -v bun >/dev/null 2>&1 || needed=1; lang="bun"
            elif [ "${runner}" = "deno" ]; then
                command -v deno >/dev/null 2>&1 || needed=1; lang="deno"
            else
                command -v node >/dev/null 2>&1 || needed=1
            fi
            ;;
        bun)                       command -v bun     >/dev/null 2>&1 || needed=1 ;;
        deno)                      command -v deno    >/dev/null 2>&1 || needed=1 ;;
        python|py)                 command -v python3 >/dev/null 2>&1 || needed=1 ;;
        golang|go)                 command -v go      >/dev/null 2>&1 || needed=1 ;;
        rust)                      command -v rustc   >/dev/null 2>&1 || needed=1 ;;
        java|jdk|openjdk)          command -v java    >/dev/null 2>&1 || needed=1 ;;
        dotnet|csharp|fsharp|vb)   command -v dotnet  >/dev/null 2>&1 || needed=1 ;;
        php)                       command -v php     >/dev/null 2>&1 || needed=1 ;;
        ruby)                      command -v ruby    >/dev/null 2>&1 || needed=1 ;;
        zig)                       command -v zig     >/dev/null 2>&1 || needed=1 ;;
        dart)                      command -v dart    >/dev/null 2>&1 || needed=1 ;;
        swift)                     command -v swift   >/dev/null 2>&1 || needed=1 ;;
        lua)                       command -v lua     >/dev/null 2>&1 || command -v luajit >/dev/null 2>&1 || needed=1 ;;
        elixir)                    command -v elixir  >/dev/null 2>&1 || needed=1 ;;
        nim)                       command -v nim     >/dev/null 2>&1 || needed=1 ;;
        gleam)                     command -v gleam   >/dev/null 2>&1 || needed=1 ;;
        odin)                      command -v odin    >/dev/null 2>&1 || needed=1 ;;
        haskell)                   command -v runghc  >/dev/null 2>&1 || command -v cabal >/dev/null 2>&1 || needed=1 ;;
        perl)                      command -v perl    >/dev/null 2>&1 || needed=1 ;;
        r)                         command -v Rscript >/dev/null 2>&1 || needed=1 ;;
        julia)                     command -v julia   >/dev/null 2>&1 || needed=1 ;;
        c-cpp|cpp|c)
            command -v gcc >/dev/null 2>&1 || command -v cc >/dev/null 2>&1 || needed=1 ;;
    esac

    # bun/deno as a TypeScript runner: RUNTIME_VERSION describes Node.js, not them.
    local want="${RUNTIME_VERSION_RESOLVED:-latest}"
    [ "${lang}" = "${DETECTED_LANG}" ] || want="latest"

    # A present binary is not enough: it must be the requested version. (Installers
    # in older images write no marker and cannot switch versions - leave those be.)
    if [ "${needed}" -eq 0 ] && [ -n "${RUNTIME_VERSION_RESOLVED:-}" ] && [ "${lang}" = "${DETECTED_LANG}" ] \
            && ! runtime_skipped "${lang}" && grep -qs '/\.active/' "${TOOLS_DIR}/install-runtime.sh"; then
        case "$(_runtime_canon "${lang}")" in
            node|bun|deno|python|go|rust|java|dotnet|zig|dart|swift|julia|nim|gleam|odin)
                active_runtime_bin "${lang}" "${want}" >/dev/null || needed=1 ;;
        esac
    fi

    if [ "${needed}" -eq 1 ]; then
        log "Provisioning ${lang} ${want}..."
        local inst_script=""
        if [ -f "${TOOLS_DIR}/install-runtime.sh" ]; then
            inst_script="${TOOLS_DIR}/install-runtime.sh"
        elif [ -f "/install-runtime.sh" ]; then
            inst_script="/install-runtime.sh"
        else
            mkdir -p ${POTENFYR_SCRATCH:-${WORK_DIR:-${PWD}}/.scratch}/launcher 2>/dev/null || true
            curl -fsSL --retry 3 --connect-timeout 10 https://raw.githubusercontent.com/PotenFYR-Studios/Prog-Language-Eggs/master/install-runtime.sh -o ${POTENFYR_SCRATCH:-${WORK_DIR:-${PWD}}/.scratch}/launcher/install-runtime.sh 2>/dev/null || true
            chmod +x ${POTENFYR_SCRATCH:-${WORK_DIR:-${PWD}}/.scratch}/launcher/install-runtime.sh 2>/dev/null || true
            inst_script="${POTENFYR_SCRATCH:-${WORK_DIR:-${PWD}}/.scratch}/launcher/install-runtime.sh"
        fi

        if [ -f "${inst_script}" ]; then
            if ! bash "${inst_script}" "${lang}" "${want}" "${RUNTIME_BASE}"; then
                warn "Runtime install failed for '${lang}' ${want} - using the version in the image, if there is one."
                warn "Check network egress, or pin RUNTIME_VERSION to an available release, then restart."
                _egg_error_log "launcher" "runtime install failed: ${lang} ${want}"
            fi
            build_isolated_environment
        else
            warn "No runtime installer available for '${lang}'. The app may fail to start."
            _egg_error_log "launcher" "no runtime installer available for '${lang}' - image may lack install-runtime.sh"
        fi
    fi
}
ensure_local_runtime

# -----------------------------------------------------------------------------
# 6. Pre-Run Hook Execution
# -----------------------------------------------------------------------------
if [ -n "${PRE_RUN_COMMAND}" ]; then
    log "Executing PRE_RUN_COMMAND: ${PRE_RUN_COMMAND}..."
    run_with_env "${PRE_RUN_COMMAND}" hook || warn "Pre-run command finished with non-zero status"
    ok "Pre-run command finished"
fi

# -----------------------------------------------------------------------------
# -----------------------------------------------------------------------------
# 6.5. Companion Runtime Resolution (EXTRA_RUNTIMES & Complex App Support)
# -----------------------------------------------------------------------------
if [ -n "${EXTRA_RUNTIMES:-}" ] && [ "${EXTRA_RUNTIMES}" != "none" ] && [ "${EXTRA_RUNTIMES}" != "auto" ]; then
    # Parallel install for fast boots; per-runtime logs under .logs/
    _CLOG="${WORK_DIR}/.logs"
    mkdir -p "${_CLOG}" 2>/dev/null || true
    log "Configuring companion runtimes in parallel (EXTRA_RUNTIMES='${EXTRA_RUNTIMES}')..."
    OLD_IFS="${IFS}"
    IFS=','
    _companion_pids=()
    for ext in ${EXTRA_RUNTIMES}; do
        IFS="${OLD_IFS}"
        ext_full=$(echo "${ext}" | tr -d '[:space:]')
        [ -z "${ext_full}" ] && continue
        # Per-component version syntax: name@version (e.g. python@3.12, bun@1.1)
        ext="${ext_full%%@*}"; ext_ver="${ext_full#*@}"
        [ "${ext_ver}" = "${ext_full}" ] && ext_ver="latest"
        ext=$(echo "${ext}" | tr '[:upper:]' '[:lower:]')
        if runtime_skipped "${ext}" || [ -f "/opt/runtimes/.active/$(_runtime_canon "${ext}")" ]; then
            continue   # excluded, or installed by the entrypoint this boot
        fi
        if [ "${ext_ver}" != "latest" ] || ! command -v "${ext}" >/dev/null 2>&1; then
            log "Installing companion runtime '${ext}' (version: ${ext_ver})..."
            (
                if "${TOOLS_DIR}/install-runtime.sh" "${ext}" "${ext_ver}" "${RUNTIME_BASE}" \
                        >>"${_CLOG}/runtime-install-${ext}.log" 2>&1; then
                    : >"${_CLOG}/.${ext}.install-ok"
                else
                    : >"${_CLOG}/.${ext}.install-failed"
                fi
            ) &
            _companion_pids+=("$!")
        fi
    done
    # A bare wait would also wait for the console logger, which never exits.
    [ "${#_companion_pids[@]}" -eq 0 ] || wait "${_companion_pids[@]}" || true
    for marker in "${_CLOG}"/.*.install-failed; do
        [ -f "${marker}" ] || continue
        _name="$(basename "${marker}")"; _name="${_name#.}"; _name="${_name%.install-failed}"
        warn "Companion runtime '${_name}' FAILED -> see .logs/runtime-install-${_name}.log"
        rm -f "${marker}"
    done
    for marker in "${_CLOG}"/.*.install-ok; do
        [ -f "${marker}" ] && rm -f "${marker}"
    done
    IFS="${OLD_IFS}"
    build_isolated_environment
fi

if [ "${NODE_GYP_SUPPORT:-1}" = "1" ] && [ -f "package.json" ]; then
    if grep -qiE '("node-gyp"|"bindings"|"node-addon-api"|"canvas"|"sqlite3"|"bcrypt"|"sharp")' package.json 2>/dev/null; then
        if ! command -v python3 >/dev/null 2>&1 && ! runtime_skipped python; then
            log "Native C++/Python dependencies detected in package.json. Installing Python companion toolchain..."
            if [ -f "${TOOLS_DIR}/install-runtime.sh" ]; then
                bash "${TOOLS_DIR}/install-runtime.sh" "python" "latest" "${WORK_DIR}/.runtimes" >/dev/null 2>&1 || true
                build_isolated_environment
            fi
        fi
    fi
fi

# 7. Dependency Management & Package Installation
# -----------------------------------------------------------------------------
phase "Dependency Sync"
_DEP_FAILED=0
_DEP_LIFECYCLE_SKIPPED=0
if [ "${AUTO_INSTALL_DEPS}" = "1" ]; then
    mkdir -p "${WORK_DIR}/.logs" 2>/dev/null || true
    _dep_log="${WORK_DIR}/.logs/dependency-install.log"
    : > "${_dep_log}" 2>/dev/null || _dep_log="/dev/null"
    if [ -n "${CUSTOM_INSTALL_COMMAND}" ]; then
        log "Running CUSTOM_INSTALL_COMMAND: ${CUSTOM_INSTALL_COMMAND} (full output: .logs/dependency-install.log)"
        # Subshell guard: a custom command that calls `exit` must abort only
        # the install step, never the launcher itself.
        if ( run_with_env "${CUSTOM_INSTALL_COMMAND}" hook ) >>"${_dep_log}" 2>&1; then
            ok "Custom install command finished"
        else
            _dep_rc=$?
            warn "CUSTOM_INSTALL_COMMAND failed (exit ${_dep_rc}) - see .logs/dependency-install.log"
            _egg_error_log "launcher" "CUSTOM_INSTALL_COMMAND failed (exit ${_dep_rc}): ${CUSTOM_INSTALL_COMMAND}"
            _DEP_FAILED=1
        fi
    else
        log "Synchronizing dependencies (AUTO_INSTALL_DEPS=1). Full output: .logs/dependency-install.log"
        # npm_try: run npm with the given args; on failure retry once with
        # lifecycle scripts disabled. A broken postinstall (common in app
        # repos referencing scripts that are not committed, or engines the
        # scripts do not support) must not leave the container without deps.
        npm_try() {
            if npm "$@" >>"${_dep_log}" 2>&1; then
                return 0
            fi
            if npm "$@" --ignore-scripts >>"${_dep_log}" 2>&1; then
                _DEP_LIFECYCLE_SKIPPED=1
                return 0
            fi
            return 1
        }
        _npm_install_fail() {
            warn "npm install failed - see .logs/dependency-install.log"
            _egg_error_log "launcher" "npm install failed - see .logs/dependency-install.log"
            _DEP_FAILED=1
        }
        case "${DETECTED_LANG}" in
            nodejs|javascript|js|typescript|ts)
                if [ -f "package.json" ]; then
                    # PACKAGE_MANAGER wins when set to a JS tool; auto goes by lockfile.
                    _js_pm="$(_pf_lc "${PACKAGE_MANAGER:-auto}")"
                    case "${_js_pm}" in
                        npm|pnpm|yarn|bun)
                            command -v "${_js_pm}" >/dev/null 2>&1 || { warn "PACKAGE_MANAGER=${_js_pm} is not installed - using npm."; _js_pm="npm"; } ;;
                        *)
                            _js_pm="npm"
                            if [ -f "pnpm-lock.yaml" ] && command -v pnpm >/dev/null 2>&1; then _js_pm="pnpm"
                            elif [ -f "yarn.lock" ] && command -v yarn >/dev/null 2>&1; then _js_pm="yarn"
                            elif { [ -f "bun.lock" ] || [ -f "bun.lockb" ]; } && command -v bun >/dev/null 2>&1; then _js_pm="bun"
                            fi ;;
                    esac
                    if [ "${_js_pm}" = "pnpm" ]; then
                        log "Installing via pnpm..."
                        pnpm install --prefer-offline --frozen-lockfile >>"${_dep_log}" 2>&1 \
                            || pnpm install --prefer-offline >>"${_dep_log}" 2>&1 \
                            || { warn "pnpm install failed - see .logs/dependency-install.log"; _egg_error_log "launcher" "pnpm install failed - see .logs/dependency-install.log"; _DEP_FAILED=1; }
                    elif [ "${_js_pm}" = "yarn" ]; then
                        log "Installing via yarn..."
                        yarn install --prefer-offline --frozen-lockfile >>"${_dep_log}" 2>&1 \
                            || yarn install --prefer-offline >>"${_dep_log}" 2>&1 \
                            || { warn "yarn install failed - see .logs/dependency-install.log"; _egg_error_log "launcher" "yarn install failed - see .logs/dependency-install.log"; _DEP_FAILED=1; }
                    elif [ "${_js_pm}" = "bun" ]; then
                        log "Installing via bun..."
                        bun install --prefer-offline >>"${_dep_log}" 2>&1 \
                            || { warn "bun install failed - see .logs/dependency-install.log"; _egg_error_log "launcher" "bun install failed - see .logs/dependency-install.log"; _DEP_FAILED=1; }
                    elif [ -f "package-lock.json" ] && command -v npm >/dev/null 2>&1; then
                        # npm ci is significantly faster & fully reproducible when a
                        # lockfile exists; fall back to install on mismatched trees.
                        log "Installing via npm ci (lockfile detected)..."
                        { npm ci --no-audit --no-fund --prefer-offline \
                            || npm install --no-audit --no-fund --prefer-offline \
                            || npm ci --ignore-scripts --no-audit --no-fund --prefer-offline \
                            || npm install --ignore-scripts --no-audit --no-fund --prefer-offline; } >>"${_dep_log}" 2>&1 \
                            || { warn "npm install failed - see .logs/dependency-install.log"; _egg_error_log "launcher" "npm install/ci failed - see .logs/dependency-install.log"; _DEP_FAILED=1; }
                    else
                        log "Installing via npm..."
                        npm_try install --no-audit --no-fund --prefer-offline \
                            || { warn "npm install failed - see .logs/dependency-install.log"; _egg_error_log "launcher" "npm install failed - see .logs/dependency-install.log"; _DEP_FAILED=1; }
                    fi
                fi
                ;;

            python|py)
                # PACKAGE_MANAGER selects the tool (pip|uv|poetry|pipenv); auto
                # picks from the project files. pip and uv install into a
                # project-local .venv: system Pythons (PEP 668, e.g. Debian/Ubuntu)
                # refuse global pip installs with "externally-managed-environment".
                _py_pm="$(printf '%s' "${PACKAGE_MANAGER:-auto}" | tr '[:upper:]' '[:lower:]')"
                case "${_py_pm}" in
                    auto|""|pip|pip3|uv|poetry|pipenv) ;;
                    *) warn "PACKAGE_MANAGER='${PACKAGE_MANAGER}' is not a Python package manager - using auto (pip, uv, poetry, pipenv)."
                       _py_pm="auto" ;;
                esac
                if [ "${_py_pm}" = "auto" ] || [ -z "${_py_pm}" ]; then
                    if [ -f "Pipfile" ] && command -v pipenv >/dev/null 2>&1; then
                        _py_pm="pipenv"
                    elif [ -f "pyproject.toml" ] && grep -q '^\[tool\.poetry' pyproject.toml && command -v poetry >/dev/null 2>&1; then
                        _py_pm="poetry"
                    elif command -v uv >/dev/null 2>&1; then
                        _py_pm="uv"
                    else
                        _py_pm="pip"
                    fi
                fi
                if [ "${_py_pm}" = "uv" ] && ! command -v uv >/dev/null 2>&1; then
                    warn "PACKAGE_MANAGER=uv but uv is not installed - using pip."
                    _py_pm="pip"
                fi
                if [ "${_py_pm}" = "poetry" ] && ! command -v poetry >/dev/null 2>&1; then
                    warn "PACKAGE_MANAGER=poetry but poetry is not installed - using pip."
                    _py_pm="pip"
                fi
                if [ "${_py_pm}" = "pipenv" ] && ! command -v pipenv >/dev/null 2>&1; then
                    warn "PACKAGE_MANAGER=pipenv but pipenv is not installed - using pip."
                    _py_pm="pip"
                fi
                _py_fail() {
                    warn "Python dependency install failed (${_py_pm}) - see .logs/dependency-install.log"
                    _egg_error_log "launcher" "${_py_pm} install failed - see .logs/dependency-install.log"
                    _DEP_FAILED=1
                }
                case "${_py_pm}" in
                    pip|uv)
                        if [ ! -f "requirements.txt" ]; then
                            log "No requirements.txt found - nothing to install for ${_py_pm}."
                        else
                            _py_venv="${WORK_DIR}/.venv"
                            # The venv is bound to the interpreter that created it. After a
                            # version switch, set it aside and build a new one.
                            _py_exe="$(active_runtime_bin python "${RUNTIME_VERSION_RESOLVED:-none}")/python3"
                            [ -x "${_py_exe}" ] || _py_exe="python3"
                            _py_mm='import sys; print("%d.%d" % sys.version_info[:2])'
                            if [ "${_py_exe}" != "python3" ] && [ -d "${_py_venv}" ] \
                                    && [ "$("${_py_venv}/bin/python" -c "${_py_mm}" 2>/dev/null)" != "$("${_py_exe}" -c "${_py_mm}" 2>/dev/null)" ]; then
                                warn "Python version changed - rebuilding .venv (the old one is kept as .venv.previous)."
                                rm -rf "${_py_venv}.previous"
                                mv "${_py_venv}" "${_py_venv}.previous"
                            fi
                            if [ ! -x "${_py_venv}/bin/python" ]; then
                                log "Creating project virtualenv (.venv) for ${_py_pm}..."
                                if [ "${_py_pm}" = "uv" ]; then
                                    uv venv --python "${_py_exe}" "${_py_venv}" >>"${_dep_log}" 2>&1 || "${_py_exe}" -m venv "${_py_venv}" >>"${_dep_log}" 2>&1
                                else
                                    "${_py_exe}" -m venv "${_py_venv}" >>"${_dep_log}" 2>&1
                                fi
                            fi
                            if [ -x "${_py_venv}/bin/python" ]; then
                                # Put the venv first on PATH so the app's python3/uvicorn/gunicorn use these packages.
                                export VIRTUAL_ENV="${_py_venv}"
                                export PATH="${_py_venv}/bin:${PATH}"
                                log "Installing Python packages from requirements.txt (${_py_pm})..."
                                if [ "${_py_pm}" = "uv" ]; then
                                    uv pip install --python "${_py_venv}/bin/python" -r requirements.txt >>"${_dep_log}" 2>&1 || _py_fail
                                else
                                    "${_py_venv}/bin/python" -m pip install --no-warn-script-location -r requirements.txt >>"${_dep_log}" 2>&1 || _py_fail
                                fi
                            else
                                _py_fail
                            fi
                        fi
                        ;;
                    poetry)
                        if [ -f "pyproject.toml" ]; then
                            log "Installing Python packages via poetry..."
                            poetry install --no-interaction >>"${_dep_log}" 2>&1 || _py_fail
                        fi
                        ;;
                    pipenv)
                        if [ -f "Pipfile" ]; then
                            log "Installing Python packages via pipenv..."
                            pipenv install --deploy >>"${_dep_log}" 2>&1 || pipenv install >>"${_dep_log}" 2>&1 || _py_fail
                        fi
                        ;;
                esac
                ;;

            bun)
                if [ -f "package.json" ]; then
                    log "Installing via bun..."
                    bun install --prefer-offline >>"${_dep_log}" 2>&1 \
                        || { warn "bun install failed - see .logs/dependency-install.log"; _egg_error_log "launcher" "bun install failed - see .logs/dependency-install.log"; _DEP_FAILED=1; }
                fi
                ;;

            golang|go)
                if [ -f "go.mod" ]; then
                    go mod download >>"${_dep_log}" 2>&1 \
                        || { warn "go mod download failed - see .logs/dependency-install.log"; _egg_error_log "launcher" "go mod download failed - see .logs/dependency-install.log"; _DEP_FAILED=1; }
                fi
                ;;

            rust|rs)
                if [ -f "Cargo.toml" ]; then
                    cargo fetch >>"${_dep_log}" 2>&1 \
                        || { warn "cargo fetch failed - see .logs/dependency-install.log"; _egg_error_log "launcher" "cargo fetch failed - see .logs/dependency-install.log"; _DEP_FAILED=1; }
                fi
                ;;

            php)
                if [ -f "composer.json" ] && command -v composer >/dev/null 2>&1; then
                    composer install --no-interaction --prefer-dist --optimize-autoloader >>"${_dep_log}" 2>&1 \
                        || { warn "composer install failed - see .logs/dependency-install.log"; _egg_error_log "launcher" "composer install failed - see .logs/dependency-install.log"; _DEP_FAILED=1; }
                fi
                ;;

            ruby)
                if [ -f "Gemfile" ] && command -v bundle >/dev/null 2>&1; then
                    bundle install >>"${_dep_log}" 2>&1 \
                        || { warn "bundle install failed - see .logs/dependency-install.log"; _egg_error_log "launcher" "bundle install failed - see .logs/dependency-install.log"; _DEP_FAILED=1; }
                fi
                ;;

            dotnet)
                if compgen -G '*.*proj' >/dev/null || compgen -G '*.sln*' >/dev/null; then
                    dotnet restore >>"${_dep_log}" 2>&1 \
                        || { warn "dotnet restore failed - see .logs/dependency-install.log"; _egg_error_log "launcher" "dotnet restore failed - see .logs/dependency-install.log"; _DEP_FAILED=1; }
                fi
                ;;
        esac
        # Honest end-of-step status: never claim success when installs failed,
        # and surface silently-skipped lifecycle scripts (postinstall guard).
        if [ "${_DEP_FAILED}" = "1" ]; then
            warn "Dependency installation reported errors - see .logs/dependency-install.log (continuing)"
        elif [ "${_DEP_LIFECYCLE_SKIPPED}" = "1" ]; then
            warn "Dependencies installed, but package lifecycle scripts (postinstall) were skipped after a failure - see .logs/dependency-install.log"
            ok "Dependencies ready (lifecycle scripts skipped)"
        else
            ok "Dependencies ready"
        fi
    fi
fi

# -----------------------------------------------------------------------------
# 8. Build / Compilation Step
# -----------------------------------------------------------------------------
phase "Build Step"
if [ -n "${BUILD_COMMAND}" ]; then
    log "Executing BUILD_COMMAND: ${BUILD_COMMAND}..."
    if run_with_env "${BUILD_COMMAND}" hook; then
        ok "Build step finished"
    else
        warn "BUILD_COMMAND failed (exit $?) - check output above for the compiler error."
        _egg_error_log "launcher" "BUILD_COMMAND failed: ${BUILD_COMMAND}"
    fi
fi

if [ "${CLEAN_BUILD_CACHE}" = "1" ]; then
    rm -rf "${POTENFYR_SCRATCH:-${WORK_DIR:-${PWD}}/.scratch}/npm-cache" "${POTENFYR_SCRATCH:-${WORK_DIR:-${PWD}}/.scratch}/pip-cache" /root/.cache ~/.npm/_cacache 2>/dev/null || true
fi

# -----------------------------------------------------------------------------
# 9. Entrypoint & Execution Dispatch
# -----------------------------------------------------------------------------
# The file that package.json's "start" script runs, e.g. "bun src/main.ts".
# Prints nothing unless it is a plain "<runtime> [flags] <file>" with that file.
_start_script_file() { # _start_script_file <extension regex>
    [ -f package.json ] || return 0
    local cmd
    cmd="$(jq -r '.scripts.start // empty' package.json 2>/dev/null)"
    [[ "${cmd}" =~ ^(node|bun|tsx|ts-node)([[:space:]]+run)?([[:space:]]+-[^[:space:]]+)*[[:space:]]+([A-Za-z0-9_./-]+\.($1))$ ]] || return 0
    [ -f "${BASH_REMATCH[4]}" ] && printf '%s\n' "${BASH_REMATCH[4]#./}"
    return 0
}

resolve_main_file() {
    if [ "${MAIN_FILE}" != "auto" ] && [ -n "${MAIN_FILE}" ]; then
        echo "${MAIN_FILE}"
        return
    fi

    local _start=""
    case "${DETECTED_LANG}" in
        nodejs|javascript|js) _start="$(_start_script_file 'js|mjs|cjs')" ;;
        typescript|ts)        _start="$(_start_script_file 'ts|mts|tsx')" ;;
        bun)                  _start="$(_start_script_file 'ts|mts|tsx|js|mjs|cjs|jsx')" ;;
    esac
    [ -n "${_start}" ] && echo "${_start}" && return

    case "${DETECTED_LANG}" in
        nodejs|javascript|js)
            for f in index.js app.js server.js main.js src/index.js src/app.js src/server.js src/main.js; do
                [ -f "$f" ] && echo "$f" && return
            done
            echo "index.js"
            ;;
        typescript|ts)
            for f in src/index.ts index.ts src/app.ts app.ts src/server.ts server.ts src/main.ts main.ts; do
                [ -f "$f" ] && echo "$f" && return
            done
            echo "src/index.ts"
            ;;
        bun)
            for f in index.ts index.js src/index.ts src/index.js app.ts server.ts main.ts src/app.ts src/server.ts src/main.ts; do
                [ -f "$f" ] && echo "$f" && return
            done
            echo "index.ts"
            ;;
        deno)
            for f in main.ts index.ts app.ts main.js index.js; do
                [ -f "$f" ] && echo "$f" && return
            done
            echo "main.ts"
            ;;
        python|py)
            for f in main.py app.py server.py bot.py src/main.py src/app.py manage.py; do
                [ -f "$f" ] && echo "$f" && return
            done
            echo "main.py"
            ;;
        golang|go)
            for f in main.go cmd/server/main.go cmd/main.go; do
                [ -f "$f" ] && echo "$f" && return
            done
            echo "main.go"
            ;;
        php)
            for f in index.php server.php app.php public/index.php; do
                [ -f "$f" ] && echo "$f" && return
            done
            echo "index.php"
            ;;
        ruby)
            for f in app.rb main.rb server.rb config.ru; do
                [ -f "$f" ] && echo "$f" && return
            done
            echo "app.rb"
            ;;
        static)
            for f in dist/index.html build/index.html public/index.html index.html; do
                [ -f "$f" ] && echo "$f" && return
            done
            echo "index.html"
            ;;
        bash|sh)
            for f in start.sh run.sh main.sh server.sh app.sh; do
                [ -f "$f" ] && echo "$f" && return
            done
            local sh_candidate
            sh_candidate=$(ls *.sh 2>/dev/null | grep -vE '^(entrypoint|run|install|install-runtime)\.sh$' | head -n1 || true)
            [ -n "${sh_candidate}" ] && echo "${sh_candidate}" && return
            echo "start.sh"
            ;;
        *)
            local ext="" f
            case "${DETECTED_LANG}" in
                rust)       [ -f src/main.rs ] && { echo "src/main.rs"; return; }; ext="rs" ;;
                java)       [ -f Main.java ] && { echo "Main.java"; return; }; ext="java" ;;
                dotnet)     [ -f Program.cs ] && { echo "Program.cs"; return; }; ext="cs" ;;
                c-cpp)      ext="c"; compgen -G '*.cpp' >/dev/null && ext="cpp" ;;
                zig|swift|dart|lua|nim|odin|gleam|groovy|v) ext="${DETECTED_LANG}" ;;
                elixir) ext="exs" ;; erlang) ext="erl" ;; haskell) ext="hs" ;; perl) ext="pl" ;; r) ext="R" ;;
                julia) ext="jl" ;; clojure) ext="clj" ;; crystal) ext="cr" ;; ocaml) ext="ml" ;; fortran) ext="f90" ;;
                pascal) ext="pas" ;; cobol) ext="cob" ;; powershell|pwsh) ext="ps1" ;;
            esac
            [ -n "${ext}" ] || { echo "index.js"; return; }
            for f in "main.${ext}" "bin/main.${ext}" "src/main.${ext}" "app.${ext}" "server.${ext}" *."${ext}"; do
                [ -f "$f" ] && echo "$f" && return
            done
            echo "main.${ext}"
            ;;
    esac
}

RESOLVED_MAIN=$(resolve_main_file)

# Ensure fallback entrypoint exists so initial container run does not crash.
# Never generated when CUSTOM_COMMAND or GIT_REPO owns the workspace: a stub
# main file would shadow the real application (or hide that it is missing).
if [ ! -f "${RESOLVED_MAIN}" ] && [ "${DETECTED_LANG}" != "static" ] && [ -z "${CUSTOM_COMMAND}" ] && [ -z "${GIT_REPO}" ]; then
    mkdir -p "$(dirname "${RESOLVED_MAIN}")" 2>/dev/null || true
    case "${DETECTED_LANG}" in
        nodejs|javascript|js)
            cat << 'EOF' > "${RESOLVED_MAIN}"
const http = require('http');
const port = process.env.SERVER_PORT || process.env.PORT || 8080;
const server = http.createServer((req, res) => {
  res.writeHead(200, { 'Content-Type': 'application/json' });
  res.end(JSON.stringify({
    status: 'online',
    message: 'Hello from PotenFYR Multi-Languages Runtime!',
    runtime: `Node.js ${process.version}`,
    timestamp: new Date().toISOString()
  }, null, 2));
});
server.listen(port, '0.0.0.0', () => {
  console.log(`[PotenFYR] Node.js server listening on port ${port}`);
});
EOF
            ok "Initialized entrypoint: ${RESOLVED_MAIN}"
            ;;

        typescript|ts)
            cat << 'EOF' > "${RESOLVED_MAIN}"
import http from 'http';
const port = Number(process.env.SERVER_PORT || process.env.PORT || 8080);
const server = http.createServer((req, res) => {
  res.writeHead(200, { 'Content-Type': 'application/json' });
  res.end(JSON.stringify({
    status: 'online',
    message: 'Hello from PotenFYR TypeScript Runtime!',
    runtime: `Node.js ${process.version}`,
    timestamp: new Date().toISOString()
  }, null, 2));
});
server.listen(port, '0.0.0.0', () => {
  console.log(`[PotenFYR] TypeScript server listening on port ${port}`);
});
EOF
            ok "Initialized entrypoint: ${RESOLVED_MAIN}"
            ;;

        bun)
            cat << 'EOF' > "${RESOLVED_MAIN}"
const port = Number(process.env.SERVER_PORT || process.env.PORT || 8080);
console.log(`[PotenFYR] Bun HTTP server listening on port ${port}`);
Bun.serve({
  port: port,
  fetch(req) {
    return new Response(JSON.stringify({
      status: "online",
      message: "Hello from PotenFYR Bun Runtime!",
      runtime: `Bun ${Bun.version}`,
      timestamp: new Date().toISOString()
    }, null, 2), {
      headers: { "Content-Type": "application/json" }
    });
  }
});
EOF
            ok "Initialized entrypoint: ${RESOLVED_MAIN}"
            ;;

        python|py)
            cat << 'EOF' > "${RESOLVED_MAIN}"
import os
from http.server import HTTPServer, BaseHTTPRequestHandler
import json
from datetime import datetime

PORT = int(os.environ.get("SERVER_PORT", os.environ.get("PORT", 8080)))

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header('Content-type', 'application/json')
        self.end_headers()
        self.wfile.write(json.dumps({
            "status": "online",
            "message": "Hello from PotenFYR Python Runtime!",
            "runtime": f"Python {os.sys.version.split()[0]}",
            "timestamp": datetime.utcnow().isoformat()
        }, indent=2).encode())

print(f"[PotenFYR] Python HTTP server listening on port {PORT}")
HTTPServer(('0.0.0.0', PORT), Handler).serve_forever()
EOF
            ok "Initialized entrypoint: ${RESOLVED_MAIN}"
            ;;

        golang|go)
            cat << 'EOF' > "${RESOLVED_MAIN}"
package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"runtime"
	"time"
)

func main() {
	port := os.Getenv("SERVER_PORT")
	if port == "" {
		port = os.Getenv("PORT")
	}
	if port == "" {
		port = "8080"
	}

	http.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(map[string]string{
			"status":    "online",
			"message":   "Hello from PotenFYR Go Runtime!",
			"runtime":   runtime.Version(),
			"timestamp": time.Now().Format(time.RFC3339),
		})
	})

	fmt.Printf("[PotenFYR] Go HTTP server listening on port %s\n", port)
	http.ListenAndServe("0.0.0.0:"+port, nil)
}
EOF
            [ -f "go.mod" ] || go mod init potenfyr-server 2>/dev/null || true
            ok "Initialized entrypoint: ${RESOLVED_MAIN}"
            ;;

        php)
            cat << 'EOF' > "${RESOLVED_MAIN}"
<?php
$port = getenv('SERVER_PORT') ?: (getenv('PORT') ?: 8080);
header('Content-Type: application/json');
echo json_encode([
    'status' => 'online',
    'message' => 'Hello from PotenFYR PHP Runtime!',
    'runtime' => 'PHP ' . PHP_VERSION,
    'timestamp' => gmdate('c')
], JSON_PRETTY_PRINT);
EOF
            ok "Initialized entrypoint: ${RESOLVED_MAIN}"
            ;;

        ruby)
            cat << 'EOF' > "${RESOLVED_MAIN}"
require 'webrick'
require 'json'
require 'time'

port = (ENV['SERVER_PORT'] || ENV['PORT'] || 8080).to_i
server = WEBrick::HTTPServer.new(:Port => port, :BindAddress => '0.0.0.0', :Logger => WEBrick::Log.new('/dev/null'), :AccessLog => [])

server.mount_proc '/' do |req, res|
  res['Content-Type'] = 'application/json'
  res.body = JSON.pretty_generate({
    status: 'online',
    message: 'Hello from PotenFYR Ruby Runtime!',
    runtime: "Ruby #{RUBY_VERSION}",
    timestamp: Time.now.utc.iso8601
  })
end

trap('INT') { server.shutdown }
puts "[PotenFYR] Ruby server listening on port #{port}"
server.start
EOF
            ok "Initialized entrypoint: ${RESOLVED_MAIN}"
            ;;
    esac
fi

# -----------------------------------------------------------------------------
# 9.1 Startup Value Sync + Runtime Details Card
# -----------------------------------------------------------------------------
# After detection, pin the concrete resolved values (language, engine, entry
# point, runtime version) into .multi-prog.conf whenever the corresponding
# startup variable still holds a placeholder (auto / latest / default / none /
# empty). On the NEXT boot the entrypoint prefers the pinned value over the
# placeholder, so what was decided on the first boot is what keeps running.
# Setting a variable to "auto-detect" clears its pin (handled by the
# entrypoint) and re-runs detection.
is_placeholder() {
    case "${1-}" in
        ""|auto|Auto|AUTO|latest|Latest|LATEST|default|Default|none|None) return 0 ;;
        *) return 1 ;;
    esac
}

sync_resolved_startup() {
    _pin_value() { # _pin_value KEY VALUE
        [ -n "${2:-}" ] || return 0
        save_conf "${1}" "${2}"
        log "Startup value pinned: ${1}=${2} (was a placeholder) - set it to 'auto-detect' in Startup to re-run detection."
    }
    # LANGUAGE: auto-detected language
    is_placeholder "${LANGUAGE:-}" && _pin_value "LANGUAGE" "${DETECTED_LANG}"
    # RUNTIME_VERSION: exact resolved version for "latest"
    if is_placeholder "${RUNTIME_VERSION:-}" && [ -n "${RUNTIME_VERSION_RESOLVED:-}" ]; then
        _pin_value "RUNTIME_VERSION" "${RUNTIME_VERSION_RESOLVED}"
    fi
    # MAIN_FILE: resolved entry point
    if is_placeholder "${MAIN_FILE:-}" && [ -n "${RESOLVED_MAIN}" ] && [ -f "${RESOLVED_MAIN}" ]; then
        _pin_value "MAIN_FILE" "${RESOLVED_MAIN}"
    fi
    # RUNNER: effective engine when on auto
    if is_placeholder "${RUNNER:-}"; then
        val="$(_effective_runner)"
        [ -n "${val}" ] && _pin_value "RUNNER" "${val}"
    fi
    return 0
}

_effective_runner() {
    case "${DETECTED_LANG}" in
        nodejs|javascript|js)  echo "node" ;;
        typescript|ts)         if command -v tsx >/dev/null 2>&1; then echo "tsx"; elif command -v bun >/dev/null 2>&1; then echo "bun"; else echo "tsx"; fi ;;
        bun)                   echo "bun" ;;
        deno)                  echo "deno" ;;
        python|py)             echo "python3" ;;
        golang|go)             echo "go" ;;
        rust|rs)               echo "cargo" ;;
        php)                   echo "php" ;;
        ruby)                  echo "ruby" ;;
        java|jdk|openjdk)      echo "java" ;;
        dotnet|csharp|fsharp|vb) echo "dotnet" ;;
        *)                     echo "" ;;
    esac
}

print_card_row() {
    # 61-col card (1 leading space + 60 box): panel web consoles are only
    # ~62-64 cols wide (Feather Panel measured), so the old 68/69-col card
    # wrapped its right border onto the next line and garbled the whole box.
    # Values are truncated to the 35-col field so the border always lines up.
    local label="$1" value="$2" color="$3" max=35
    if [ "${#value}" -gt "$max" ]; then
        value="${value:0:$((max-3))}..."
    fi
    printf " ${C_DIM}│${C_RESET}  ${C_LIME}◆${C_RESET} ${C_BOLD}%-15s${C_RESET} : ${color}%-35s${C_RESET} ${C_DIM}│${C_RESET}\n" "${label}" "${value}"
}

# What is really on PATH - not what was asked for.
active_runtime_version() {
    case "${DETECTED_LANG}" in
        nodejs|javascript|js) node -v 2>/dev/null || echo "Node.js (not found)" ;;
        bun)                  bun -v 2>/dev/null || echo "Bun (not found)" ;;
        deno)                 deno -V 2>/dev/null || echo "Deno (not found)" ;;
        typescript|ts)        node -v 2>/dev/null || bun -v 2>/dev/null || echo "TypeScript (not found)" ;;
        python|py)            python3 --version 2>/dev/null || echo "Python (not found)" ;;
        golang|go)            go version 2>/dev/null || echo "Go (not found)" ;;
        rust|rs)              rustc --version 2>/dev/null || echo "Rust (not found)" ;;
        java)                 if command -v java >/dev/null 2>&1; then java -version 2>&1 | grep -m1 version; else echo "Java (not found)"; fi ;;
        php)                  if command -v php >/dev/null 2>&1; then php -r 'echo "PHP ", PHP_VERSION, "\n";'; else echo "PHP (not found)"; fi ;;
        ruby)                 ruby -v 2>/dev/null || echo "Ruby (not found)" ;;
        dotnet)               dotnet --version 2>/dev/null || echo ".NET (not found)" ;;
        zig|dart|swift|julia|nim|gleam|odin)
            local dir
            if [ -n "${RUNTIME_VERSION_RESOLVED:-}" ] && dir="$(active_runtime_bin "${DETECTED_LANG}" "${RUNTIME_VERSION_RESOLVED}")"; then
                echo "${DETECTED_LANG} ${RUNTIME_VERSION_RESOLVED}"
            else
                command -v "${DETECTED_LANG}" >/dev/null 2>&1 && echo "image default" || echo "${DETECTED_LANG} (not found)"
            fi ;;
        *)                    echo "${DETECTED_LANG}" ;;
    esac
}

print_runtime_card() {
    local runner_disp="${RUNNER:-auto}"
    if is_placeholder "${RUNNER:-}"; then
        local eff; eff="$(_effective_runner)"
        [ -n "${eff}" ] && runner_disp="auto → ${eff}"
    fi
    local ver_disp; ver_disp="$(active_runtime_version)"

    printf " ${C_DIM}┌──────────────────────────────────────────────────────────┐${C_RESET}\n"
    print_card_row "Target Language" "${DETECTED_LANG}" "${C_GREEN}"
    print_card_row "Runtime Version" "${ver_disp}" "${C_GREEN}"
    print_card_row "Runner / Engine" "${runner_disp}" "${C_CYAN}"
    print_card_row "Entry Point"     "${RESOLVED_MAIN} $([ -f "${RESOLVED_MAIN}" ] || echo '(missing)')" "${C_YELLOW}"
    print_card_row "Host Platform"   "${PANEL_TYPE:-unknown}" "${C_BLUE}"
    print_card_row "Server UUID"     "${P_SERVER_UUID:-${SERVER_UUID:-${EMERALD_SRV_UUID:-not-provided}}}" "${C_DIM}"
    print_card_row "Memory Tuning"   "${AUTO_TUNE_INFO:-Default}" "${C_MAGENTA}"
    print_card_row "Port Allocation" "${SERVER_PORT} (0.0.0.0)" "${C_GREEN}"
    print_card_row "Egg Self-Update" "$([ "${AUTO_UPDATE_EGG:-1}" = "1" ] && echo Enabled || echo Disabled)" "${C_GREEN}"
    print_card_row "Process User"    "uid $(id -u 2>/dev/null || echo '?')" "${C_BLUE}"
    print_card_row "Architecture"    "${ARCH:-$(uname -m 2>/dev/null)} ($(uname -s 2>/dev/null || echo linux))" "${C_CYAN}"
    print_card_row "Working Dir"     "${WORK_DIR}" "${C_DIM}"
    printf " ${C_DIM}└──────────────────────────────────────────────────────────┘${C_RESET}\n\n"
}

sync_resolved_startup
print_runtime_card

construct_run_cmd() {
    if [ -n "${CUSTOM_COMMAND}" ]; then
        echo "${CUSTOM_COMMAND}"
        return
    fi

    if [ "${DETECTED_LANG}" = "static" ]; then
        local static_dir="."
        [ -d "dist" ] && static_dir="dist"
        [ -d "build" ] && static_dir="build"
        [ -d "public" ] && static_dir="public"
        
        if command -v bun >/dev/null 2>&1; then
            echo "bun x serve -p ${SERVER_PORT} -s ${static_dir}"
        else
            echo "python3 -m http.server ${SERVER_PORT} --directory ${static_dir}"
        fi
        return
    fi

    case "${DETECTED_LANG}" in
        nodejs|javascript|js)
            local watch_flag=""
            [ "${DEV_MODE}" = "1" ] && watch_flag="--watch"
            
            if [ "${RUNNER}" = "npm" ]; then
                echo "npm start ${EXTRA_ARGS}"
            elif [ "${RUNNER}" = "yarn" ]; then
                echo "yarn start ${EXTRA_ARGS}"
            elif [ "${RUNNER}" = "pnpm" ]; then
                echo "pnpm start ${EXTRA_ARGS}"
            elif [ "${RUNNER}" = "pm2" ]; then
                echo "pm2-runtime ${RESOLVED_MAIN} ${EXTRA_ARGS}"
            elif [ "${RUNNER}" = "nodemon" ] || [ "${DEV_MODE}" = "1" ]; then
                echo "node ${watch_flag} ${EXTRA_ARGS} ${RESOLVED_MAIN}"
            else
                echo "node ${EXTRA_ARGS} ${RESOLVED_MAIN}"
            fi
            ;;

        typescript|ts)
            if [ "${RUNNER}" = "bun" ]; then
                local bun_watch=""
                [ "${DEV_MODE}" = "1" ] && bun_watch="--watch"
                echo "bun run ${bun_watch} ${RESOLVED_MAIN} ${EXTRA_ARGS}"
            elif [ "${RUNNER}" = "deno" ]; then
                local deno_watch=""
                [ "${DEV_MODE}" = "1" ] && deno_watch="--watch"
                echo "deno run -A ${deno_watch} ${RESOLVED_MAIN} ${EXTRA_ARGS}"
            elif [ "${RUNNER}" = "tsx" ]; then
                local tsx_watch=""
                [ "${DEV_MODE}" = "1" ] && tsx_watch="watch"
                if command -v tsx >/dev/null 2>&1; then
                    echo "tsx ${tsx_watch} ${RESOLVED_MAIN} ${EXTRA_ARGS}"
                else
                    echo "npx -y tsx ${tsx_watch} ${RESOLVED_MAIN} ${EXTRA_ARGS}"
                fi
            elif [ "${RUNNER}" = "ts-node" ]; then
                if command -v ts-node >/dev/null 2>&1; then
                    echo "ts-node ${RESOLVED_MAIN} ${EXTRA_ARGS}"
                else
                    echo "npx -y ts-node ${RESOLVED_MAIN} ${EXTRA_ARGS}"
                fi
            elif [ "${RUNNER}" = "tsc" ]; then
                echo "tsc && node dist/index.js ${EXTRA_ARGS}"
            else
                # Same order as _effective_runner, whose answer is pinned for later boots
                if command -v tsx >/dev/null 2>&1; then
                    local tsx_watch=""
                    [ "${DEV_MODE}" = "1" ] && tsx_watch="watch"
                    echo "tsx ${tsx_watch} ${RESOLVED_MAIN} ${EXTRA_ARGS}"
                elif command -v bun >/dev/null 2>&1; then
                    local bun_watch=""
                    [ "${DEV_MODE}" = "1" ] && bun_watch="--watch"
                    echo "bun run ${bun_watch} ${RESOLVED_MAIN} ${EXTRA_ARGS}"
                elif command -v ts-node >/dev/null 2>&1; then
                    echo "ts-node ${RESOLVED_MAIN} ${EXTRA_ARGS}"
                else
                    echo "npx -y tsx ${RESOLVED_MAIN} ${EXTRA_ARGS}"
                fi
            fi
            ;;

        bun)
            local bun_watch=""
            [ "${DEV_MODE}" = "1" ] && bun_watch="--watch"
            echo "bun run ${bun_watch} ${EXTRA_ARGS} ${RESOLVED_MAIN}"
            ;;

        deno)
            local deno_watch=""
            [ "${DEV_MODE}" = "1" ] && deno_watch="--watch"
            echo "deno run -A ${deno_watch} ${EXTRA_ARGS} ${RESOLVED_MAIN}"
            ;;

        python|py)
            if [ "${RUNNER}" = "uvicorn" ]; then
                local uvi_reload=""
                [ "${DEV_MODE}" = "1" ] && uvi_reload="--reload"
                MOD_NAME=$(basename "${RESOLVED_MAIN}" .py)
                echo "uvicorn ${MOD_NAME}:app --host 0.0.0.0 --port ${SERVER_PORT} ${uvi_reload} ${EXTRA_ARGS}"
            elif [ "${RUNNER}" = "gunicorn" ]; then
                MOD_NAME=$(basename "${RESOLVED_MAIN}" .py)
                echo "gunicorn -b 0.0.0.0:${SERVER_PORT} ${MOD_NAME}:app ${EXTRA_ARGS}"
            elif [ "${RUNNER}" = "poetry" ]; then
                echo "poetry run python ${RESOLVED_MAIN} ${EXTRA_ARGS}"
            elif [ "${RUNNER}" = "pipenv" ]; then
                echo "pipenv run python ${RESOLVED_MAIN} ${EXTRA_ARGS}"
            else
                echo "python3 ${RESOLVED_MAIN} ${EXTRA_ARGS}"
            fi
            ;;

        golang|go)
            if [ -f "./server" ]; then
                echo "./server ${EXTRA_ARGS}"
            elif [ -f "go.mod" ] && [ -f "${RESOLVED_MAIN}" ] && [ "$(basename "${RESOLVED_MAIN}")" = "main.go" ]; then
                # The package, not the file: main.go alone cannot see its sibling files
                echo "go run ./$(dirname "${RESOLVED_MAIN}") ${EXTRA_ARGS}"
            elif [ -f "${RESOLVED_MAIN}" ]; then
                echo "go run ${RESOLVED_MAIN} ${EXTRA_ARGS}"
            else
                echo "go run . ${EXTRA_ARGS}"
            fi
            ;;

        rust|rs)
            if [ -f "./target/release/server" ]; then
                echo "./target/release/server ${EXTRA_ARGS}"
            elif [ -f "Cargo.toml" ]; then
                echo "cargo run --release ${EXTRA_ARGS}"
            else
                echo "rustc ${RESOLVED_MAIN} -o server && ./server ${EXTRA_ARGS}"
            fi
            ;;

        java|jdk|openjdk)
            local jvm_flags="${JAVA_AUTO_MEM_FLAGS} ${JAVA_AUTO_GC} ${EXTRA_ARGS}"
            case "${RESOLVED_MAIN}" in
                *.jar) JAR_FOUND="${RESOLVED_MAIN}" ;;   # MAIN_FILE names the jar
                *)     JAR_FOUND=$(ls *.jar 2>/dev/null | head -n1 || true) ;;
            esac
            if [ -n "${JAR_FOUND}" ]; then
                echo "java ${jvm_flags} -jar ${JAR_FOUND}"
            elif [ -f "pom.xml" ]; then
                [ -x "./mvnw" ] && echo "./mvnw spring-boot:run" || echo "mvn spring-boot:run"
            elif [ -f "build.gradle" ] || [ -f "build.gradle.kts" ]; then
                [ -x "./gradlew" ] && echo "./gradlew bootRun" || echo "gradle bootRun"
            else
                echo "java ${jvm_flags} ${RESOLVED_MAIN}"
            fi
            ;;

        c-cpp|cpp|c)
            if [ -f "Makefile" ]; then
                echo "make run ${EXTRA_ARGS}"
            elif [ -f "./server" ]; then
                echo "./server ${EXTRA_ARGS}"
            elif [ -f "./a.out" ]; then
                echo "./a.out ${EXTRA_ARGS}"
            elif ls *.cpp 1>/dev/null 2>&1; then
                CPP_FILE=$(ls *.cpp | head -n1)
                echo "g++ -O3 ${CPP_FILE} -o server && ./server ${EXTRA_ARGS}"
            elif ls *.c 1>/dev/null 2>&1; then
                C_FILE=$(ls *.c | head -n1)
                echo "gcc -O3 ${C_FILE} -o server && ./server ${EXTRA_ARGS}"
            else
                echo "./server ${EXTRA_ARGS}"
            fi
            ;;

        php)
            if [ "${RUNNER}" = "artisan" ]; then
                echo "php artisan serve --host=0.0.0.0 --port=${SERVER_PORT} ${EXTRA_ARGS}"
            else
                echo "php -S 0.0.0.0:${SERVER_PORT} ${RESOLVED_MAIN} ${EXTRA_ARGS}"
            fi
            ;;

        dotnet|csharp|fsharp|vb)
            echo "dotnet run ${EXTRA_ARGS}"
            ;;

        ruby)
            if [ -f "Gemfile" ] && command -v bundle >/dev/null 2>&1; then
                echo "bundle exec ruby ${RESOLVED_MAIN} ${EXTRA_ARGS}"
            else
                echo "ruby ${RESOLVED_MAIN} ${EXTRA_ARGS}"
            fi
            ;;

        zig)
            if [ -f "build.zig" ]; then
                echo "zig build run ${EXTRA_ARGS}"
            else
                echo "zig run ${RESOLVED_MAIN} ${EXTRA_ARGS}"
            fi
            ;;

        swift)
            if [ -f "Package.swift" ]; then
                echo "swift run ${EXTRA_ARGS}"
            else
                echo "swift ${RESOLVED_MAIN} ${EXTRA_ARGS}"
            fi
            ;;

        dart)
            echo "dart run ${RESOLVED_MAIN} ${EXTRA_ARGS}"
            ;;

        lua)
            if command -v luajit >/dev/null 2>&1; then
                echo "luajit ${RESOLVED_MAIN} ${EXTRA_ARGS}"
            else
                echo "lua ${RESOLVED_MAIN} ${EXTRA_ARGS}"
            fi
            ;;

        elixir)
            if [ -f "mix.exs" ]; then
                echo "mix run --no-halt ${EXTRA_ARGS}"
            else
                echo "elixir ${RESOLVED_MAIN} ${EXTRA_ARGS}"
            fi
            ;;

        erlang)
            if [ -f "rebar.config" ]; then
                echo "rebar3 shell"
            else
                echo "escript ${RESOLVED_MAIN} ${EXTRA_ARGS}"
            fi
            ;;

        haskell)
            if ls *.cabal >/dev/null 2>&1 || [ -f "stack.yaml" ]; then
                echo "cabal run ${EXTRA_ARGS}"
            else
                echo "runghc ${RESOLVED_MAIN} ${EXTRA_ARGS}"
            fi
            ;;

        perl)
            echo "perl ${RESOLVED_MAIN} ${EXTRA_ARGS}"
            ;;

        r)
            echo "Rscript ${RESOLVED_MAIN} ${EXTRA_ARGS}"
            ;;

        julia)
            echo "julia ${RESOLVED_MAIN} ${EXTRA_ARGS}"
            ;;

        clojure)
            if [ -f "project.clj" ]; then
                echo "lein run ${EXTRA_ARGS}"
            else
                echo "clojure -M ${RESOLVED_MAIN} ${EXTRA_ARGS}"
            fi
            ;;

        groovy)
            echo "groovy ${RESOLVED_MAIN} ${EXTRA_ARGS}"
            ;;

        crystal)
            echo "crystal run ${RESOLVED_MAIN} ${EXTRA_ARGS}"
            ;;

        nim)
            echo "nim r -d:release ${RESOLVED_MAIN} ${EXTRA_ARGS}"
            ;;

        ocaml)
            if [ -f "dune-project" ]; then
                echo "dune exec ./main.exe ${EXTRA_ARGS}"
            else
                echo "ocaml ${RESOLVED_MAIN} ${EXTRA_ARGS}"
            fi
            ;;

        fortran)
            echo "gfortran ${RESOLVED_MAIN} -o app && ./app ${EXTRA_ARGS}"
            ;;

        pascal)
            echo "fpc ${RESOLVED_MAIN} && ./$(basename "${RESOLVED_MAIN}" .pas) ${EXTRA_ARGS}"
            ;;

        cobol)
            echo "cobc -x -free ${RESOLVED_MAIN} -o cobapp && ./cobapp ${EXTRA_ARGS}"
            ;;

        v)
            echo "v run ${RESOLVED_MAIN} ${EXTRA_ARGS}"
            ;;

        odin)
            echo "odin run . ${EXTRA_ARGS}"
            ;;

        gleam)
            echo "gleam run ${EXTRA_ARGS}"
            ;;

        bash|sh)
            if [ -n "${RESOLVED_MAIN}" ] && [ -f "${RESOLVED_MAIN}" ]; then
                echo "bash ${RESOLVED_MAIN} ${EXTRA_ARGS}"
            else
                echo "node index.js ${EXTRA_ARGS}"
            fi
            ;;

        powershell|pwsh)
            echo "pwsh ${RESOLVED_MAIN} ${EXTRA_ARGS}"
            ;;

        *)
            echo "node ${RESOLVED_MAIN} ${EXTRA_ARGS}"
            ;;
    esac
}

RUN_CMD=$(construct_run_cmd)

# -----------------------------------------------------------------------------
# 9.5 Git Auto-Update Watcher (in-run repository sync)
# -----------------------------------------------------------------------------
# Boot-time sync alone meant a long-running server NEVER picked up new commits
# until someone restarted it. This watcher polls GIT_BRANCH every
# GIT_POLL_SECONDS (default 300s); when a new commit appears it re-runs the
# full sync (archive -> fetch -> reset) and stops the application process so
# the launch loop below restarts it on the fresh code. Disable entirely with
# GIT_AUTO_UPDATE=0.
# -----------------------------------------------------------------------------
run_git_update_watcher() {
    local _last_head _cur_head _target _werr _werr_auth _wok
    cd "${WORK_DIR}" 2>/dev/null || return 0
    _last_head="$(git rev-parse --short HEAD 2>/dev/null || echo '')"
    while :; do
        sleep "${GIT_POLL_SECONDS}" 2>/dev/null || sleep 300
        cd "${WORK_DIR}" 2>/dev/null || return 0
        [ -d ".git" ] || return 0
        _werr="$(mktemp -p "${POTENFYR_SCRATCH:-${WORK_DIR:-${PWD}}/.scratch}" 2>/dev/null || echo "${POTENFYR_SCRATCH:-${WORK_DIR:-${PWD}}/.scratch}/potenfyr-gitwatch-$$")"
        _werr_auth="${_werr}.auth"
        rm -f "${_werr_auth}" 2>/dev/null || true
        _wok=0
        if git fetch --depth 1 origin "${GIT_BRANCH}" 2>"${_werr}"; then
            _wok=1
        elif [ -n "${GIT_AUTH_TOKEN}" ]; then
            # Same anonymous fallback as the boot sync: a dead token must not
            # stop polling of a PUBLIC repository.
            cp -f "${_werr}" "${_werr_auth}" 2>/dev/null || true
            git -c credential.helper= fetch --depth 1 "${GIT_REPO}" "${GIT_BRANCH}" 2>"${_werr}" && _wok=1
        fi
        if [ "${_wok}" = "1" ]; then
            _cur_head="$(git rev-parse --short FETCH_HEAD 2>/dev/null || echo '')"
            if [ -n "${_cur_head}" ] && [ "${_cur_head}" != "${_last_head}" ]; then
                # Announce WHAT landed, not just the sha transition, so the
                # console is enough to verify a deploy.
                local _subj _author _date
                _subj="$(git log -1 --format=%s FETCH_HEAD 2>/dev/null || true)"
                _author="$(git log -1 --format=%an FETCH_HEAD 2>/dev/null || true)"
                _date="$(git log -1 --format=%cd --date=short FETCH_HEAD 2>/dev/null || true)"
                log "Git Auto-Update: new commits detected on '${GIT_BRANCH}' (${_last_head:-?} -> ${_cur_head}). Syncing..."
                [ -n "${_subj}" ] && info "New commit ${_cur_head}: \"${_subj}\" - ${_author:-unknown}, ${_date:-unknown}"
                sync_git_repo
                if [ "${GIT_SYNC_FAILED:-0}" = "1" ]; then
                    warn "Git Auto-Update: sync failed - application keeps running the current code."
                else
                    _last_head="$(git rev-parse --short HEAD 2>/dev/null || echo "${_cur_head}")"
                    mkdir -p "${WORK_DIR}/.logs" 2>/dev/null || true
                    : > "${WORK_DIR}/.logs/.git-restart-pending" 2>/dev/null || true
                    warn "Git Auto-Update: restarting the application to apply new commits..."
                    _target="$(cat "${WORK_DIR}/.logs/.app-pid" 2>/dev/null || true)"
                    if [ -n "${_target}" ] && [ "${_target}" -gt 1 ] 2>/dev/null; then
                        terminate_process_tree "${_target}" 5
                    fi
                fi
            fi
        else
            # Poll failures are journaled, not printed: a flaky upstream must
            # not spam the console every cycle.
            _egg_error_log "launcher" "git auto-update poll failed (branch ${GIT_BRANCH}): $(_git_fail_reason "${_werr}" "${_werr_auth}" | cut -c1-200)"
            # A token that authenticates but lacks read access (HTTP 403 "not
            # granted") never heals on its own - surface it once instead of
            # silently polling-until-forever with the same dead permissions.
            if [ -n "${GIT_AUTH_TOKEN}" ] && [ -z "${_pf_denied_hinted:-}" ] \
                && _git_auth_denied_hint "${_werr_auth:-${_werr}}"; then
                _pf_denied_hinted=1
            fi
        fi
        rm -f "${_werr}" "${_werr_auth}" 2>/dev/null || true
    done
}

start_git_update_watcher() {
    [ -n "${GIT_REPO}" ] || return 0
    [ "${GIT_AUTO_UPDATE}" = "1" ] || return 0
    if ! command -v git >/dev/null 2>&1; then
        warn "Git Auto-Update off: git is not installed in this image."
        return 0
    fi
    if [ ! -d "${WORK_DIR}/.git" ]; then
        # Boot sync produced no checkout (bad URL/token/branch). Say so instead
        # of silently never polling again.
        warn "Git Auto-Update off: no git checkout in the workspace - fix the GIT_REPO settings and restart (see .logs/launcher-errors.log)."
        return 0
    fi
    (
        _git_env_setup
        trap 'rm -f "${GIT_CONFIG_GLOBAL:-}" 2>/dev/null || true' EXIT
        run_git_update_watcher
    ) &
    GIT_WATCHER_PID=$!
    ok "Git Auto-Update watcher active (polling '${GIT_BRANCH}' every ${GIT_POLL_SECONDS}s; new commits are announced and restart the app)."
}

start_git_update_watcher

# -----------------------------------------------------------------------------
# 10. Execution Loop & Process Handling
# -----------------------------------------------------------------------------
phase "Application Launch"
print_crash_diagnostics() {
    local exit_code="$1"
    [ "${exit_code}" -eq 0 ] && return 0

    # Taken before the report prints: the console mirror would otherwise quote the report itself.
    local _clog="${WORK_DIR}/.logs/console.log" _tail
    _tail="$(tail -n 12 "${_clog}" 2>/dev/null)"

    _egg_error_log "launcher" "application process crashed with exit code ${exit_code} (lang=${DETECTED_LANG}, cmd=${RUN_CMD})"

    # 61-col card, same geometry as the runtime details card (see
    # print_card_row): panel web consoles are ~62-64 cols, the old 76-col
    # card wrapped and garbled. Plain ASCII header (emoji are double-width
    # and shift the right border on most console fonts).
    printf "\n ${C_RED}${C_BOLD}┌──────────────────────────────────────────────────────────┐${C_RESET}\n"
    printf " ${C_RED}${C_BOLD}│ PROCESS CRASH & DIAGNOSTIC REPORT                        │${C_RESET}\n"
    printf " ${C_RED}${C_BOLD}├──────────────────────────────────────────────────────────┤${C_RESET}\n"

    # 1. Exit status
    printf " ${C_DIM}│${C_RESET}  ${C_RED}◆${C_RESET} ${C_BOLD}%-15s${C_RESET} : ${C_RED}%-35s${C_RESET} ${C_DIM}│${C_RESET}\n" "Crash Status" "Exit Code ${exit_code}"

    # 2. Active Runtime
    local runtime_ver
    runtime_ver="$(active_runtime_version)"
    [ "${#runtime_ver}" -gt 35 ] && runtime_ver="${runtime_ver:0:32}..."
    printf " ${C_DIM}│${C_RESET}  ${C_CYAN}◆${C_RESET} ${C_BOLD}%-15s${C_RESET} : ${C_CYAN}%-35s${C_RESET} ${C_DIM}│${C_RESET}\n" "Active Runtime" "${runtime_ver}"

    # 3. Memory Diagnostics
    local mem_info="N/A"
    if [ -f "/sys/fs/cgroup/memory/memory.usage_in_bytes" ]; then
        local used_bytes
        used_bytes=$(cat /sys/fs/cgroup/memory/memory.usage_in_bytes 2>/dev/null || echo "0")
        local used_mb=$((used_bytes / 1024 / 1024))
        mem_info="${used_mb}MB Used"
        if [ -f "/sys/fs/cgroup/memory/memory.limit_in_bytes" ]; then
            local limit_bytes
            limit_bytes=$(cat /sys/fs/cgroup/memory/memory.limit_in_bytes 2>/dev/null || echo "0")
            local limit_mb=$((limit_bytes / 1024 / 1024))
            [ "${limit_mb}" -lt 999999 ] && mem_info="${used_mb}MB / ${limit_mb}MB Limit"
        fi
    elif [ -f "/sys/fs/cgroup/memory.current" ]; then
        local used_bytes
        used_bytes=$(cat /sys/fs/cgroup/memory.current 2>/dev/null || echo "0")
        local used_mb=$((used_bytes / 1024 / 1024))
        mem_info="${used_mb}MB Used"
        if [ -f "/sys/fs/cgroup/memory.max" ]; then
            local max_val
            max_val=$(cat /sys/fs/cgroup/memory.max 2>/dev/null || echo "max")
            if [ "${max_val}" != "max" ]; then
                local limit_mb=$((max_val / 1024 / 1024))
                mem_info="${used_mb}MB / ${limit_mb}MB Limit"
            fi
        fi
    fi
    printf " ${C_DIM}│${C_RESET}  ${C_MAGENTA}◆${C_RESET} ${C_BOLD}%-15s${C_RESET} : ${C_MAGENTA}%-35s${C_RESET} ${C_DIM}│${C_RESET}\n" "Memory Consumed" "${mem_info}"

    # 4. Disk Usage
    local disk_info
    disk_info=$(df -h "${WORK_DIR}" 2>/dev/null | tail -n1 | awk '{print $4 " available (" $5 " used)"}' || echo "N/A")
    printf " ${C_DIM}│${C_RESET}  ${C_YELLOW}◆${C_RESET} ${C_BOLD}%-15s${C_RESET} : ${C_YELLOW}%-35s${C_RESET} ${C_DIM}│${C_RESET}\n" "Disk Space" "${disk_info:0:35}"

    # 5. Suggested actions
    printf " ${C_DIM}│${C_RESET}  ${C_GREEN}◆${C_RESET} ${C_BOLD}%-15s${C_RESET} : ${C_WHITE}%-35s${C_RESET} ${C_DIM}│${C_RESET}\n" "Recommendation" "Check syntax, entry point, deps"
    printf " ${C_RED}${C_BOLD}└──────────────────────────────────────────────────────────┘${C_RESET}\n\n"

    # 6. Recent application output (before the crash) for quick diagnosis
    if [ -n "${_tail}" ]; then
        printf "${C_DIM}  ▼ last 12 console lines before the crash (.logs/console.log):%b\n" "${C_RESET}"
        printf '%s\n' "${_tail}" | sed 's/^/  | /'
        printf "\n"
    fi
    log "Full error journal: .logs/launcher-errors.log · console mirror: .logs/console.log"

    log "Holding 5-second diagnostic buffer to ensure complete console log stream..."
    sleep 5
}

while [ "${RUN_LOOP}" -eq 1 ]; do
    # Multi-process containers: kill any strays left over from a previous
    # run/crash (pm2 daemons, detached workers) so ports are free and no stale
    # process keeps serving between restarts.
    sweep_stray_processes quick
    # Clear any Git Auto-Update restart flag left from a previous run.
    rm -f "${WORK_DIR}/.logs/.git-restart-pending" "${WORK_DIR}/.logs/.health-failed" 2>/dev/null || true
    log "Starting application process..."
    printf "%b>>> %s%b\n\n" "${C_GREEN}${C_BOLD}" "${RUN_CMD}" "${C_RESET}"

    run_with_env "${RUN_CMD}" &
    CHILD_PID=$!
    mkdir -p "${WORK_DIR}/.logs" 2>/dev/null || true
    printf '%s' "${CHILD_PID}" > "${WORK_DIR}/.logs/.app-pid" 2>/dev/null || true

    # --- Health Check (first boot only) --------------------------------------
    # HEALTH_CHECK_PATH=/healthz probes http://127.0.0.1:$SERVER_PORT$PATH until
    # it answers. HEALTH_STRICT=1 turns a failed probe into a non-zero exit.
    if [ "${HEALTH_CHECK_DONE:-0}" != "1" ] && [ -n "${HEALTH_CHECK_PATH:-}" ]; then
        export HEALTH_CHECK_DONE=1
        (
            local_probe() {
                local url="http://127.0.0.1:${SERVER_PORT}${HEALTH_CHECK_PATH}"
                local waited=0 timeout="${HEALTH_TIMEOUT:-60}"
                while [ "${waited}" -lt "${timeout}" ]; do
                    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "${url}" 2>/dev/null || echo 000)
                    case "${code}" in
                        2??|3??)
                            ok "Health check PASS (${url} -> HTTP ${code})"
                            return 0 ;;
                    esac
                    sleep 2; waited=$((waited+2))
                done
                warn "Health check FAILED after ${timeout}s (${url}, last code ${code})."
                _egg_error_log "launcher" "health check failed: ${url} (last HTTP code ${code}, waited ${timeout}s) - app may not listen on SERVER_PORT"
                if [ "${HEALTH_STRICT:-0}" = "1" ]; then
                    : > "${WORK_DIR}/.logs/.health-failed"
                    terminate_process_tree "${CHILD_PID}" 5   # the main loop turns this into exit 1
                fi
                return 0
            }
            local_probe
        ) &
        HEALTH_PID=$!
    fi

    if [ -n "${CHILD_PID:-}" ] && [ "${CHILD_PID}" -gt 1 ]; then
            wait "${CHILD_PID}" 2>/dev/null
            EXIT_CODE=$?
        else
            EXIT_CODE=0
        fi
    # Reap health-check probe before deciding on restart/exit
    if [ -n "${HEALTH_PID:-}" ] && [ "${HEALTH_PID}" -gt 1 ] 2>/dev/null; then
        terminate_process_tree "${HEALTH_PID}" 2
        HEALTH_PID=""
    fi
    CHILD_PID=0
    
    if [ "${RUN_LOOP}" -eq 0 ]; then
        break
    fi

    if [ -f "${WORK_DIR}/.logs/.health-failed" ]; then
        rm -f "${WORK_DIR}/.logs/.health-failed"
        fail "Health check failed and HEALTH_STRICT=1 - stopping the server."
    fi

    # Git Auto-Update restart: the watcher synced new commits and stopped the
    # process deliberately. Restart regardless of AUTO_RESTART (this is a
    # deploy, not a crash), running the graceful shutdown hook first.
    if [ -f "${WORK_DIR}/.logs/.git-restart-pending" ]; then
        rm -f "${WORK_DIR}/.logs/.git-restart-pending" 2>/dev/null || true
        ok "Git Auto-Update: new commits applied - restarting application."
        if [ -n "${POST_RUN_COMMAND}" ]; then
            log "Executing POST_RUN_COMMAND: ${POST_RUN_COMMAND}..."
            run_with_env "${POST_RUN_COMMAND}" hook || true
        fi
        continue
    fi

    if [ "${AUTO_RESTART}" = "1" ]; then
        warn "Process exited with code ${EXIT_CODE}. AUTO_RESTART is enabled."
        print_crash_diagnostics "${EXIT_CODE}"
        log "Restarting in ${RESTART_DELAY} seconds... (Press Ctrl+C to abort)"
        local_delay="${RESTART_DELAY:-3}"
        while [ "${local_delay}" -gt 0 ] && [ "${RUN_LOOP}" -eq 1 ]; do
            sleep 1 &
            SLEEP_PID=$!
            wait "${SLEEP_PID}" 2>/dev/null || true
            SLEEP_PID=0
            local_delay=$((local_delay - 1))
        done
        [ "${RUN_LOOP}" -eq 0 ] && break
    else
        log "Process exited with code ${EXIT_CODE}."
        if [ "${EXIT_CODE}" -ne 0 ]; then
            print_crash_diagnostics "${EXIT_CODE}"
        fi
        if [ -n "${POST_RUN_COMMAND}" ]; then
            run_with_env "${POST_RUN_COMMAND}" hook || true
        fi
        exit "${EXIT_CODE}"
    fi
done
