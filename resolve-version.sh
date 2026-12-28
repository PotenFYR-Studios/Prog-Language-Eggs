#!/bin/bash
# =============================================================================
#  Multi-Language Eggs - Runtime Version Resolver & Validator
#  By PotenFYR Studios (https://github.com/PotenFYR-Studios/Prog-Language-Eggs)
#
#  Resolves user-facing version requests into concrete versions/toolchains,
#  using LIVE upstream feeds (no hardcoded pins). Validates inputs BEFORE any
#  download starts so bad version strings fail fast with clear guidance.
#
#  Usage:
#    resolve-version.sh <language> <request>
#    resolve-version.sh nodejs 22          -> newest 22.x.y        (feed lookup)
#    resolve-version.sh nodejs latest      -> newest current line
#    resolve-version.sh nodejs lts         -> newest LTS
#    resolve-version.sh nodejs nightly     -> newest nightly build
#    resolve-version.sh rust nightly       -> "nightly"            (native token)
#    resolve-version.sh python 3.12        -> 3.12.x               (feed lookup)
#    resolve-version.sh go invalid!!       -> FAILS with valid examples
#
#  Supported request forms (case-insensitive, "v"/"go"/"python"... prefix ok):
#    Keywords : latest stable lts current default alpha beta rc pre preview
#               nightly dev tip edge canary
#    Versions : 22 | 22.1 | 22.x | 22.1.4
#    Pre-rel. : 1.28rc1 | 3.16.0a3 | 27.0.0-alpha.0.5.0 | 1.28rc (newest rc)
#    Dated    : nightly-2026-01-31 (rust) | dev-2026-12a (odin)
#  Keywords latest/stable/lts never select a pre-release while a stable exists.
#  Every resolved value is itself a valid request (pins are re-resolved).
#
#  Output: exactly ONE line on stdout = resolved version/token.
#          All diagnostics go to stderr AND $WORK_DIR/.logs/version-resolver.log
#  Exit codes: 0 ok | 64 invalid request | 65 feed/unresolved | 66 unsupported
# =============================================================================

set -uo pipefail

C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'
C_CYAN=$'\033[36m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_RED=$'\033[31m'
C_BLUE=$'\033[34m'; C_DIM=$'\033[2m'

# Scratch lives in the server directory, never /tmp; each run removes its own
# directory on exit (success, failure or signal).
POTENFYR_SCRATCH="${POTENFYR_SCRATCH:-${WORK_DIR:-$PWD}/.scratch}"
mkdir -p "${POTENFYR_SCRATCH}" 2>/dev/null || true
RUN_SCRATCH="$(mktemp -d -p "${POTENFYR_SCRATCH}" resolve.XXXXXX 2>/dev/null)" || RUN_SCRATCH="${POTENFYR_SCRATCH}/resolve.$$"
mkdir -p "${RUN_SCRATCH}" 2>/dev/null || true
trap 'rm -rf "${RUN_SCRATCH}"' EXIT
trap 'exit 130' INT TERM HUP

LOG_DIR="${WORK_DIR:-$PWD}/.logs"; mkdir -p "${LOG_DIR}" 2>/dev/null || LOG_DIR="${RUN_SCRATCH}"
LOG_FILE="${LOG_DIR}/version-resolver.log"

_vlog() { printf '%s [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" "$2" >>"${LOG_FILE}" 2>/dev/null || true; }
v_info() { printf "%b %s\n" "${C_BLUE}${C_BOLD}[PotenFYR][ver]${C_RESET}" "$2" >&2; _vlog "$1" "$2"; }
v_warn() { printf "%b %s\n" "${C_YELLOW}${C_BOLD}[PotenFYR][ver][!]${C_RESET}" "$2" >&2; _vlog "$1" "$2"; }

LANG_IN="${1:-}"
REQ_RAW="${2:-}"

fail_invalid() { # fail_invalid <detail>
    printf "\n" >&2
    printf "${C_RED}${C_BOLD}[PotenFYR][ver][X] Invalid version request: '%s'${C_RESET}\n" "${REQ_RAW}" >&2
    printf "${C_RED}  %s${C_RESET}\n" "$1" >&2
    printf "${C_YELLOW}  Accepted forms:${C_RESET}\n" >&2
    printf "${C_YELLOW}    keywords    : latest, stable, lts, alpha, beta, rc, preview, nightly${C_RESET}\n" >&2
    printf "${C_YELLOW}    versions    : 22 | 22.1 | 22.x | 22.1.4 | v22.1.4${C_RESET}\n" >&2
    printf "${C_YELLOW}    pre-release : 1.28rc1 | 3.16.0a3 | 2.0.0-beta.1${C_RESET}\n" >&2
    printf "${C_DIM}  Log: %s${C_RESET}\n" "${LOG_FILE}" >&2
    _vlog "FAIL" "invalid request '${REQ_RAW}' for ${LANG_IN}: $1"
    exit 64
}

fail_unresolved() {
    printf "\n" >&2
    printf "${C_RED}${C_BOLD}[PotenFYR][ver][X] Could not resolve '%s' for %s: %s${C_RESET}\n" "${REQ}" "${LANG_IN}" "$1" >&2
    printf "${C_DIM}  Upstream feed may be down or the series retired. Check %s${C_RESET}\n" "${LOG_FILE}" >&2
    _vlog "FAIL" "unresolved '${REQ}' for ${LANG_IN}: $1"
    exit 65
}

[ -z "${LANG_IN}" ] && { printf "usage: resolve-version.sh <language> <request>\n" >&2; exit 64; }

norm_lang() {
    case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]._-')" in
        node|nodejs|javascript|js|ts|typescript|tsx|tsnode) echo "nodejs" ;;
        py|python|python3)                      echo "python" ;;
        go|golang)                              echo "go" ;;
        rs|rust|rustc|cargo)                    echo "rust" ;;
        java|jdk|openjdk|temurin)               echo "java" ;;
        dotnet|net|csharp|fsharp|vb)            echo "dotnet" ;;
        *)                                      printf '%s\n' "$1" | tr '[:upper:]' '[:lower:]' ;;
    esac
}
LANG_NORM="$(norm_lang "${LANG_IN}")"

# --- Normalize, then validate against a strict allowlist ----------------------
# "Go1.28RC1", "v22.1", "python-3.12", "20.x" -> 1.28rc1, 22.1, 3.12, 20
REQ="$(printf '%s' "${REQ_RAW}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]' \
    | sed -E -e 's/^(nodejs|node|python|py|golang|go|rust|java|jdk|openjdk|temurin|dotnet|net|bun|deno|zig|dart|swift|julia|nim|gleam|php|ruby)[-_@]?v?([0-9])/\2/' \
             -e 's/^v([0-9])/\1/' -e 's/^([0-9][0-9.]*)(\.[x*])+$/\1/')"
case "${REQ}" in ""|auto|none|newest) REQ="latest" ;; esac

validate_request() {
    case "${REQ}" in
        latest|stable|lts|current|default|alpha|beta|rc|pre|preview|nightly|dev|tip|edge|canary|master) return 0 ;;
    esac
    case "${LANG_NORM}" in
        rust) [[ "${REQ}" =~ ^(nightly|beta)-[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] && return 0 ;;
        java) [[ "${REQ}" =~ ^1\.8\.0_[0-9]+(-b[0-9]+)?$ ]] && return 0 ;;
        odin) [[ "${REQ}" =~ ^dev-[0-9]{4}-[0-9]{2}[a-z]?$ ]] && return 0
              fail_invalid "Odin releases are dated, e.g. dev-2026-12 (or use latest)." ;;
    esac
    [[ "${REQ}" =~ ^[0-9]+(\.[0-9]+){0,3}([-+][a-z0-9.+-]+|\.?[a-z][a-z0-9.+-]*)?$ ]] && return 0
    fail_invalid "not a keyword and not a version number."
}
validate_request
_vlog "INFO" "resolve start: language=${LANG_IN} request='${REQ_RAW}' (normalized '${REQ}') arch=$(uname -m)"

# --- TTL result cache: identical requests within the TTL skip live feeds ------
# ".v2": older caches can hold pre-releases that were stored for "latest".
CACHE_ROOT="${WORK_DIR:-${PWD}}/.cache/version-resolver.v2"
CACHE_TTL="${RESOLVER_CACHE_TTL:-21600}"   # 6h default; 0 disables caching
CACHE_FILE="${CACHE_ROOT}/$(printf '%s' "${LANG_NORM}__${REQ}" | tr -c 'a-z0-9._-' '_')"
cache_lookup() {
    [ "${CACHE_TTL}" -gt 0 ] 2>/dev/null || return 1
    [ -s "${CACHE_FILE}" ] || return 1
    local age v
    age=$(( $(date +%s) - $(stat -c %Y "${CACHE_FILE}" 2>/dev/null || echo 0) ))
    [ "${age}" -lt "${CACHE_TTL}" ] || return 1
    v=$(cat "${CACHE_FILE}" 2>/dev/null)
    v_info "RESOLVE" "${LANG_IN}: '${REQ}' -> ${v} (cached, ${age}s old)"
    printf '%s\n' "${v}"
    exit 0
}
cache_store() {
    [ "${CACHE_TTL}" -gt 0 ] 2>/dev/null || return 0
    mkdir -p "${CACHE_ROOT}" 2>/dev/null || true
    printf '%s\n' "$1" > "${CACHE_FILE}" 2>/dev/null || true
}

# --- Feed helpers -------------------------------------------------------------
fetch_json() { # fetch_json <url> <dest>
    curl -fsSL --retry 3 --connect-timeout 15 --max-time 60 \
        -A "ProgLanguageEggs/1.0 (PotenFYR; version-resolver)" -o "$2" "$1" 2>>"${LOG_FILE}"
}

# Tags over the git protocol: complete history, and none of the GitHub REST
# API's 60 requests/hour/IP limit that shared hosting nodes exhaust.
git_tags() { # git_tags <owner/repo> <tag-prefix>
    GIT_TERMINAL_PROMPT=0 timeout 60 git -c credential.helper= ls-remote --tags --refs "https://github.com/$1" 2>>"${LOG_FILE}" \
        | sed -nE "s#.*refs/tags/$2([0-9]+\.[0-9].*)\$#\1#p"
}

is_exact() { [[ "${REQ}" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]] || [[ "${REQ}" =~ ^[0-9.]+[-.]?[a-z]+[.]?[0-9] ]]; }

# feed_down <reason>: an outage must not take a pinned server down. Reuse the
# last known answer, or hand an exact version to the installer unverified.
feed_down() {
    if [ -s "${CACHE_FILE}" ]; then
        v_warn WARN "$1 - using the last known answer."
        cat "${CACHE_FILE}"; exit 0
    elif is_exact; then
        v_warn WARN "$1 - trying '${REQ}' without verifying it."
        printf '%s\n' "${REQ}"; exit 0
    fi
    fail_unresolved "$1"
}

# pick_version: versions on stdin (one per line, any order) -> best match for REQ.
# Shared by every language so keywords, series and pre-releases behave the same.
# Sort key: x.y.z padded, "~" before a pre-release tag (sort -V puts ~ first),
# separators dropped and alpha/beta shortened: 1.28rc1 == 1.28.0-rc.1.
pick_version() {
    local out
    out="$(tr -d '\r' | awk -v OFS='\t' "${AWK_CANON}"'/^[0-9]+\.[0-9]/ { print canon($0), $0 }' \
        | sort -t"$(printf '\t')" -k1,1Vr \
        | awk -F'\t' -v req="${REQ}" "${AWK_CANON}"'
            BEGIN {
                if (req ~ /^[0-9]/) {
                    mode = "num"; rc = canon(req); sfx = (rc ~ /~/)
                    np = split(req, parts, "."); exact = (sfx || np >= 3)
                    rnum = rc; sub(/~.*/, "", rnum)
                    open = (sfx && req !~ /[0-9]$/)
                    anypre = (req ~ /(dev|pre|preview|nightly)$/)
                } else if (req ~ /^(latest|stable|lts|current|default)$/) mode = "stable"
                else { mode = "pre"; kind = (req == "alpha") ? "a" : (req == "beta") ? "b" : (req == "rc") ? "rc" : "" }
            }
            {
                ver = $2; pre = ($1 ~ /~/); num = $1; sub(/~.*/, "", num); tag = $1; sub(/^[^~]*~?/, "", tag)
                if (mode == "stable") { if (!pre) { best = ver; exit } if (fallback == "") fallback = ver }
                else if (mode == "pre") {
                    if (!pre) { fallback = (fallback == "") ? ver : fallback; exit }
                    if (fallback == "") fallback = ver
                    if (best == "" && index(tag, kind) == 1) best = ver
                }
                else if (exact) {
                    if (ver == req) { best = ver; exit }
                    if (fallback == "" && ($1 == rc || (open && (index($1, rc) == 1 || (anypre && pre && num == rnum))))) fallback = ver
                }
                else if (index(num ".", req ".") == 1) {
                    if (!pre) { best = ver; exit }
                    if (fallback == "") fallback = ver
                }
            }
            END { print (best != "") ? best : fallback }')"
    [ -n "${out}" ] || fail_unresolved "no ${LANG_NORM} release matches it. Check the number, or use latest / lts."
    case "${REQ}" in
        *[a-z]*)
            case "${REQ}" in alpha|beta|rc|pre|preview|nightly|dev|tip|edge|canary)
                [[ "${out}" =~ [a-z] ]] || v_warn WARN "No ${LANG_NORM} pre-release newer than ${out} exists right now; using stable." ;;
            esac ;;
        *)  [[ "${out}" =~ [a-z] ]] && v_warn WARN "${LANG_NORM} ${REQ} has no stable release yet; using pre-release ${out}." ;;
    esac
    printf '%s\n' "${out}"
}
AWK_CANON='
function canon(v,   num, tag, n, p) {
    match(v, /^[0-9]+(\.[0-9]+)*/)
    num = substr(v, 1, RLENGTH); tag = tolower(substr(v, RLENGTH + 1))
    for (n = split(num, p, "."); n < 3; n++) num = num ".0"
    gsub(/[^a-z0-9]/, "", tag); sub(/^alpha/, "a", tag); sub(/^beta/, "b", tag)
    return (tag == "") ? num : num "~" tag
}
'

# =============================================================================
# Per-language feeds
# =============================================================================
resolve_nodejs() {
    local idx="${RUN_SCRATCH}/node.json" base="dist" lts="false" file
    case "${REQ}" in
        nightly|dev|tip|edge|canary|*nightly*) base="download/nightly" ;;
        stable|lts) lts="true" ;;
    esac
    # Only releases that ship a Linux build for this CPU
    case "$(uname -m)" in
        x86_64|amd64) file="linux-x64" ;; aarch64|arm64) file="linux-arm64" ;; armv*|armhf) file="linux-armv7l" ;;
        *) file="linux-$(uname -m)" ;;
    esac
    fetch_json "https://nodejs.org/${base}/index.json" "${idx}" || feed_down "nodejs.org ${base} feed unreachable"
    if [ "${base}" = "download/nightly" ] && [[ "${REQ}" != [0-9]* ]]; then
        # Newest first in the feed; the commit hash after the date breaks sorting.
        jq -r --arg f "${file}" '[.[] | select(.files | index($f))][0].version // empty | ltrimstr("v")' "${idx}" 2>>"${LOG_FILE}" | tr -d '\r'
        return
    fi
    jq -r --arg f "${file}" --argjson lts "${lts}" \
        '.[] | select((.files | index($f)) and (($lts | not) or .lts != false)) | .version | ltrimstr("v")' "${idx}" 2>>"${LOG_FILE}" \
        | pick_version
}

resolve_tags() { # resolve_tags <owner/repo> <tag-prefix>
    local list="${RUN_SCRATCH}/tags"
    git_tags "$1" "$2" > "${list}"
    [ -s "${list}" ] || feed_down "GitHub tags of $1 unreachable"
    pick_version < "${list}"
}

resolve_bun() {
    case "${REQ}" in nightly|canary|dev|edge|tip) echo "canary"; return 0 ;; esac
    resolve_tags oven-sh/bun bun-v
}

resolve_go() {
    local idx="${RUN_SCRATCH}/go.json"
    fetch_json "https://go.dev/dl/?mode=json&include=all" "${idx}" || feed_down "go.dev download feed unreachable"
    jq -r '.[].version | ltrimstr("go")' "${idx}" 2>>"${LOG_FILE}" | pick_version
}

resolve_rust() {
    case "${REQ}" in
        latest|stable|current|default|lts)       echo "stable" ;;
        alpha|beta|rc|pre|preview)               echo "beta" ;;
        nightly|dev|tip|edge|canary|master)      echo "nightly" ;;
        *)  # x.y, x.y.z or dated: the channel manifest exists exactly when the toolchain does
            local file="channel-rust-${REQ}" code
            [[ "${REQ}" =~ ^(nightly|beta)-([0-9].*)$ ]] && file="${BASH_REMATCH[2]}/channel-rust-${BASH_REMATCH[1]}"
            code="$(curl -sIL --retry 2 --max-time 20 -o /dev/null -w '%{http_code}' "https://static.rust-lang.org/dist/${file}.toml.sha256" 2>>"${LOG_FILE}")"
            case "${code}" in
                200)     ;;
                403|404) fail_unresolved "Rust has no such toolchain. Check the number or date, or use stable." ;;
                *)       v_warn WARN "static.rust-lang.org unreachable - trying '${REQ}' without verifying it." ;;
            esac
            echo "${REQ}" ;;
    esac
}

# java_exact <request>: one Adoptium build ("17.0.9+9", "8u392-b08") for a full version.
java_exact() {
    local ver="$1" build="" upper arch out
    if [[ "${ver}" =~ ^(8u|1\.8\.0_|8\.0\.)([0-9]+)(-b[0-9]+)?$ ]]; then
        ver="8.0.${BASH_REMATCH[2]}"; build="${BASH_REMATCH[3]}"
    elif [[ "${ver}" =~ ^([0-9.]+)(\+[0-9.]+)?$ ]]; then
        ver="${BASH_REMATCH[1]}"; build="${BASH_REMATCH[2]}"
        [[ "${ver}" == *.* ]] || ver="${ver}.0.0"
    else
        fail_unresolved "use a major (21), a full version (17.0.9), or 28-ea for early access."
    fi
    case "$(uname -m)" in x86_64|amd64) arch="x64" ;; arm64) arch="aarch64" ;; armv*) arch="arm" ;; *) arch="$(uname -m)" ;; esac
    upper="${ver%.*}.$(( 10#${ver##*.} + 1 ))"
    # The feed answers 404 when nothing matches; it was reachable a moment ago.
    fetch_json "https://api.adoptium.net/v3/info/release_names?release_type=ga&image_type=jdk&os=linux&architecture=${arch}&vendor=eclipse&jvm_impl=hotspot&page_size=20&sort_order=DESC&version=%5B${ver},${upper})" "${RUN_SCRATCH}/names.json" \
        || fail_unresolved "Adoptium has no such JDK build for ${arch}. Use the major version for the newest one."
    out="$(jq -r '.releases[]? | sub("^jdk-?"; "")' "${RUN_SCRATCH}/names.json" 2>>"${LOG_FILE}" | tr -d '\r' \
        | awk -v ver="${ver}" -v build="${build}" '
            build != "" { if (substr($0, length($0) - length(build) + 1) == build) { print; exit } next }
            index($0, ver "+") == 1 { best = $0 }
            NR == 1 { first = $0 }
            END { if (build == "") print (best != "") ? best : first }')"
    [ -n "${out}" ] || fail_unresolved "Adoptium has no such JDK build."
    echo "${out}"
}

resolve_java() {
    local rel="${RUN_SCRATCH}/java.json" major
    # Legacy "1.8" naming
    major="${REQ#1.}"; [[ "${REQ}" =~ ^1\.[5-8]([._]|$) ]] || major="${REQ}"
    [[ "${major}" =~ ^([0-9]+)-ea$ ]] && { echo "${major}"; return 0; }
    major="${major%%[!0-9]*}"
    if ! fetch_json "https://api.adoptium.net/v3/info/available_releases" "${rel}"; then
        [ -n "${major}" ] && [ ! -s "${CACHE_FILE}" ] && { v_warn WARN "Adoptium feed unreachable - trying JDK ${major} unverified."; echo "${major}"; return 0; }
        feed_down "Adoptium release feed unreachable"
    fi
    case "${REQ}" in
        latest|current|default)  jq -r '.most_recent_feature_release // empty' "${rel}" ;;
        stable|lts)              jq -r '.most_recent_lts // empty' "${rel}" ;;
        [0-9]*)
            jq -e --argjson m "${major}" '.available_releases | index($m) != null' "${rel}" >/dev/null 2>>"${LOG_FILE}" \
                || fail_unresolved "JDK ${major} is not published by Adoptium. Available: $(jq -r '.available_releases | join(", ")' "${rel}" 2>>"${LOG_FILE}" | tr -d '\r')"
            if [[ "${REQ}" =~ ^(1\.)?[0-9]+$ ]]; then echo "${major}"; else java_exact "${REQ}"; fi ;;
        *)  jq -r '(.most_recent_feature_release + 1 | tostring) + "-ea"' "${rel}" ;;
    esac | tr -d '\r'
}

resolve_dotnet() { # always an exact SDK version
    local idx="${RUN_SCRATCH}/dotnet.json" q r="${REQ}"
    # 8.0.404 / 10.0.100-rc.1 are SDK versions; 8.0.11 is a runtime -> its channel
    [[ "${r}" =~ ^[0-9]+\.[0-9]+\.([0-9]{3,}|[0-9]+-) ]] && {
        fetch_json "https://builds.dotnet.microsoft.com/dotnet/release-metadata/$(cut -d. -f1,2 <<<"${r}")/releases.json" "${idx}" || feed_down ".NET release feed has no answer for ${r}"
        jq -e --arg v "${r}" 'any(.releases[] | (.sdks[]?, .sdk?) | .version?; . == $v)' "${idx}" >/dev/null 2>>"${LOG_FILE}" \
            || fail_unresolved "there is no .NET SDK ${r}. Use its channel (${r%%.*}) for the newest one."
        echo "${r}"; return 0
    }
    fetch_json "https://builds.dotnet.microsoft.com/dotnet/release-metadata/releases-index.json" "${idx}" || feed_down ".NET release feed unreachable"
    case "${r}" in
        latest|stable|default|lts) q='select(."release-type" == "lts" and ."support-phase" == "active")' ;;
        current)                   q='select(."support-phase" == "active")' ;;
        [0-9]*)
            [[ "${r}" =~ ^([0-9]+)(\.([0-9]+))? ]]
            q="select(.\"channel-version\" == \"${BASH_REMATCH[1]}.${BASH_REMATCH[3]:-0}\")" ;;
        *)  q='select(."support-phase" == "preview" or ."support-phase" == "go-live" or ."support-phase" == "active")' ;;
    esac
    jq -r "[.\"releases-index\"[] | ${q} | .\"latest-sdk\"][0] // empty" "${idx}" 2>>"${LOG_FILE}" | tr -d '\r'
}

resolve_zig() {
    local idx="${RUN_SCRATCH}/zig.json"
    case "${REQ}" in nightly|dev|tip|edge|master|canary) echo "master"; return 0 ;; esac
    fetch_json "https://ziglang.org/download/index.json" "${idx}" || feed_down "ziglang.org index unreachable"
    jq -r 'keys[] | select(. != "master")' "${idx}" 2>>"${LOG_FILE}" | pick_version
}

resolve_dart() {
    local channel f="${RUN_SCRATCH}/dart.json"
    case "${REQ}" in
        latest|stable|current|default|lts) channel="stable" ;;
        nightly|dev|tip|edge|canary)       channel="dev" ;;
        [0-9]*)
            case "${REQ}" in *beta*) channel="beta" ;; *dev*) channel="dev" ;; *) channel="stable" ;; esac
            fetch_json "https://storage.googleapis.com/storage/v1/b/dart-archive/o?prefix=channels/${channel}/release/&delimiter=/&maxResults=5000" "${f}" \
                || feed_down "dart-archive listing unreachable"
            jq -r '.prefixes[]? | split("/")[3]' "${f}" 2>>"${LOG_FILE}" | pick_version
            return ;;
        *)                                 channel="beta" ;;
    esac
    fetch_json "https://storage.googleapis.com/dart-archive/channels/${channel}/release/latest/VERSION" "${f}" || feed_down "dart-archive ${channel} channel unreachable"
    jq -r '.version // empty' "${f}" 2>>"${LOG_FILE}" | tr -d '\r'
}

resolve_odin() {
    [[ "${REQ}" == dev-* ]] || { echo "latest"; return 0; }
    local tags
    tags="$(GIT_TERMINAL_PROMPT=0 timeout 60 git -c credential.helper= ls-remote --tags --refs https://github.com/odin-lang/Odin "refs/tags/dev-*" 2>>"${LOG_FILE}")"
    if [ -z "${tags}" ]; then v_warn WARN "GitHub unreachable - trying '${REQ}' without verifying it."
    elif ! grep -q "refs/tags/${REQ}\$" <<<"${tags}"; then fail_unresolved "there is no such Odin release. Newest: $(sed 's#.*/##' <<<"${tags}" | sort | tail -n1)"
    fi
    echo "${REQ}"
}

resolve_swift() {
    local idx="${RUN_SCRATCH}/swift.json"
    fetch_json "https://www.swift.org/api/v1/install/releases.json" "${idx}" || feed_down "swift.org release feed unreachable"
    jq -r '.[].name' "${idx}" 2>>"${LOG_FILE}" | pick_version
}

# =============================================================================
# Dispatch
# =============================================================================
cache_lookup

# "|| exit $?": the resolvers run in a subshell that already explained the error.
case "${LANG_NORM}" in
    nodejs)  RESOLVED="$(resolve_nodejs)" || exit $? ;;
    bun)     RESOLVED="$(resolve_bun)" || exit $? ;;
    deno)    RESOLVED="$(resolve_tags denoland/deno v)" || exit $? ;;
    python)  RESOLVED="$(resolve_tags python/cpython v)" || exit $? ;;
    go)      RESOLVED="$(resolve_go)" || exit $? ;;
    rust)    RESOLVED="$(resolve_rust)" || exit $? ;;
    java)    RESOLVED="$(resolve_java)" || exit $? ;;
    dotnet)  RESOLVED="$(resolve_dotnet)" || exit $? ;;
    zig)     RESOLVED="$(resolve_zig)" || exit $? ;;
    dart)    RESOLVED="$(resolve_dart)" || exit $? ;;
    swift)   RESOLVED="$(resolve_swift)" || exit $? ;;
    julia)   RESOLVED="$(resolve_tags JuliaLang/julia v)" || exit $? ;;
    nim)     RESOLVED="$(resolve_tags nim-lang/Nim v)" || exit $? ;;
    gleam)   RESOLVED="$(resolve_tags gleam-lang/gleam v)" || exit $? ;;
    odin)    RESOLVED="$(resolve_odin)" || exit $? ;;
    *)       RESOLVED="${REQ}" ;;   # image/system packages: the installer reports what it can honor
esac

[ -n "${RESOLVED}" ] || fail_unresolved "no ${LANG_NORM} release matches it (or the upstream feed was empty)."

_vlog "OK" "resolved ${LANG_IN} '${REQ}' -> '${RESOLVED}'"
v_info "RESOLVE" "${LANG_IN}: '${REQ}' -> ${RESOLVED}"
cache_store "${RESOLVED}"
printf '%s\n' "${RESOLVED}"
exit 0
