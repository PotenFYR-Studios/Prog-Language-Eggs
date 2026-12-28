#!/bin/bash
# =============================================================================
#  Multi-Language Eggs - Toolchain & Runtime Installer
#  By PotenFYR Studios (https://github.com/PotenFYR-Studios/Prog-Language-Eggs)
#
#  Usage:
#    install-runtime.sh <language> [version] [target_dir]
#
#  Examples:
#    install-runtime.sh node 20
#    install-runtime.sh bun latest
#    install-runtime.sh python 3.12
#    install-runtime.sh java 21
#    install-runtime.sh go 1.28rc1
#    install-runtime.sh rust stable
#    install-runtime.sh dotnet 8.0
#    install-runtime.sh zig 0.13.0
#    install-runtime.sh custom https://example.com/custom-runtime.tar.gz
# =============================================================================

set -e

# --- Visual formatting ---
C_RESET=$'\033[0m'
C_BOLD=$'\033[1m'
C_CYAN=$'\033[36m'
C_GREEN=$'\033[32m'
C_YELLOW=$'\033[33m'
C_RED=$'\033[31m'
C_BLUE=$'\033[34m'
C_DIM=$'\033[2m'

log()   { printf "%b %b\n" "${C_CYAN}${C_BOLD}[PotenFYR]${C_RESET}" "$*"; }
ok()    { printf "%b %b\n" "${C_GREEN}${C_BOLD}[PotenFYR][✓]${C_RESET}" "$*"; }
warn()  { printf "%b %b\n" "${C_YELLOW}${C_BOLD}[PotenFYR][!]${C_RESET}" "${C_YELLOW}$*${C_RESET}"; }
fail()  { printf "%b %b\n" "${C_RED}${C_BOLD}[PotenFYR][✗]${C_RESET}" "${C_RED}$*${C_RESET}"; exit 1; }
info()  { printf "%b %b\n" "${C_BLUE}${C_BOLD}[PotenFYR][i]${C_RESET}" "$*"; }

LANG_REQ="${1:-}"
VERSION_REQ="${2:-latest}"
TARGET_BASE="${3:-/opt/runtimes}"

if [ -z "${LANG_REQ}" ]; then
    fail "No language specified. Usage: install-runtime.sh <language> [version]"
fi

# Detect system architecture (tolerant: ANY arch proceeds; each engine then
# checks its own upstream availability, so the egg works on every host CPU a
# panel can be hosted on - amd64, arm64, armv7 SBCs, ppc64le, s390x, riscv64).
ARCH=$(uname -m)
case "${ARCH}" in
    x86_64|amd64)
        ARCH_FAMILY="amd64"; ARCH_ALT="x64";   ARCH_DEB="amd64";   ARCH_JAVA="x64"
        ARCH_RUST="x86_64-unknown-linux-gnu";  ARCH_GO="amd64";    ARCH_NODE="x64"
        ;;
    aarch64|arm64)
        ARCH_FAMILY="arm64"; ARCH_ALT="arm64"; ARCH_DEB="arm64";   ARCH_JAVA="aarch64"
        ARCH_RUST="aarch64-unknown-linux-gnu"; ARCH_GO="arm64";    ARCH_NODE="arm64"
        ;;
    armv7l|armv8l|armhf)
        ARCH="armv7l"
        ARCH_FAMILY="armv7"; ARCH_ALT="armv7l"; ARCH_DEB="armhf";  ARCH_JAVA="arm"
        ARCH_RUST="armv7-unknown-linux-gnueabihf"; ARCH_GO="armv6l"; ARCH_NODE="armv7l"
        ;;
    ppc64le)
        ARCH_FAMILY="ppc64le"; ARCH_ALT="ppc64le"; ARCH_DEB="ppc64el"; ARCH_JAVA="ppc64le"
        ARCH_RUST="powerpc64le-unknown-linux-gnu"; ARCH_GO="ppc64le";  ARCH_NODE="ppc64le"
        ;;
    s390x)
        ARCH_FAMILY="s390x"; ARCH_ALT="s390x"; ARCH_DEB="s390x";  ARCH_JAVA="s390x"
        ARCH_RUST="s390x-unknown-linux-gnu";  ARCH_GO="s390x";   ARCH_NODE="s390x"
        ;;
    riscv64)
        ARCH_FAMILY="riscv64"; ARCH_ALT="riscv64"; ARCH_DEB="riscv64"; ARCH_JAVA="riscv64"
        ARCH_RUST="riscv64gc-unknown-linux-gnu"; ARCH_GO="riscv64";   ARCH_NODE="riscv64"
        ;;
    *)
        # Unknown/unheard-of arch: continue with raw uname values as tokens and
        # let per-engine availability checks produce precise guidance.
        ARCH_FAMILY="${ARCH}"
        ARCH_ALT="${ARCH}"; ARCH_DEB="${ARCH}"; ARCH_JAVA="${ARCH}"
        ARCH_RUST="${ARCH}"; ARCH_GO="${ARCH}"; ARCH_NODE="${ARCH}"
        warn "Unrecognized architecture '${ARCH}'. Attempting best-effort install."
        ;;
esac

# engine_arch_supported <engine> <supported families...>
# Emits an actionable message and returns 1 when this engine cannot be
# provisioned on the current architecture. Never aborts other engines.
engine_arch_supported() {
    local engine="$1"; shift
    local f
    for f in "$@"; do
        [ "${f}" = "${ARCH_FAMILY}" ] && return 0
    done
    warn "'${engine}' has no official build for ${ARCH} (${ARCH_FAMILY})."
    warn "Fully supported on: $* . On this host use one of those engines, or run the panel node on amd64/arm64."
    return 1
}

USER_AGENT="ProgLanguageEggs/1.0 (PotenFYR Studios; Linux ${ARCH})"

# --- Supply-chain integrity ---------------------------------------------------
verify_sha256() { # verify_sha256 <file> <expected_hex> <label>
    local f="$1" expect="$2" label="${3:-artifact}" actual
    if ! command -v sha256sum >/dev/null 2>&1; then
        warn "sha256sum unavailable - skipping integrity check for ${label}."
        return 0
    fi
    if [ -z "${expect}" ]; then
        warn "No upstream checksum published for ${label} - proceeding without verification."
        return 0
    fi
    actual=$(sha256sum "${f}" 2>/dev/null | awk '{print $1}')
    if [ "${actual}" = "$(echo "${expect}" | tr '[:upper:]' '[:lower:]')" ]; then
        ok "Checksum verified (sha256) for ${label}"
        return 0
    fi
    fail "CHECKSUM MISMATCH for ${label}! expected=${expect} got=${actual}. Download corrupted or tampered - aborting."
}

download() {
    local url="$1" dest="$2"
    if ! curl -fsSL --retry 3 --connect-timeout 15 --max-time 1200 -A "${USER_AGENT}" -o "${dest}" "${url}"; then
        rm -f "${dest}"
        fail "Failed to download from ${url%%\?*}"
    fi
}

# unpack <archive> <dest>: extract aside, drop a single wrapping directory, then
# swap into place - an interrupted extraction never looks like an install.
unpack() {
    local archive="$1" dest="$2" stage="${RUN_SCRATCH}/stage" root
    rm -rf "${stage}"; mkdir -p "${stage}"
    case "${archive}" in
        *.zip) unzip -qo "${archive}" -d "${stage}" || fail "Could not extract the downloaded archive (corrupt, or disk full?)." ;;
        *)     tar -xf "${archive}" -C "${stage}" || fail "Could not extract the downloaded archive (corrupt, or disk full?)." ;;
    esac
    root="${stage}"
    if [ "$(find "${stage}" -mindepth 1 -maxdepth 1 | wc -l)" -eq 1 ] && [ -d "$(find "${stage}" -mindepth 1 -maxdepth 1)" ]; then
        root="$(find "${stage}" -mindepth 1 -maxdepth 1)"
    fi
    rm -rf "${dest}"; mkdir -p "$(dirname "${dest}")"
    mv "${root}" "${dest}" || fail "Could not move the runtime to ${dest}."
    rm -rf "${stage}" "${archive}"
}

# install_archive <url> <dest> <probe> <label> [sha256]: probe is the binary,
# relative to dest, that proves the install. Returns 1 when already installed.
install_archive() {
    local url="$1" dest="$2" probe="$3" label="$4" sha="${5-none}" file ext="tar"
    DEST_DIR="${dest}"
    if [ -x "${dest}/${probe}" ]; then
        ok "${label} is already installed at ${dest}"
        return 1
    fi
    case "${url%%\?*}" in *.zip) ext="zip" ;; esac
    file="${RUN_SCRATCH}/archive.${ext}"
    log "Downloading ${label} for ${ARCH}..."
    download "${url}" "${file}"
    [ "${sha}" = "none" ] || verify_sha256 "${file}" "${sha}" "${label}"
    unpack "${file}" "${dest}"
    chmod +x "${dest}/${probe}" 2>/dev/null || true
    [ -x "${dest}/${probe}" ] || fail "${label}: the download did not contain '${probe}'."
    ok "Installed ${label} to ${dest}"
}

if [ ! -w "${TARGET_BASE}" ] && [ ! -w "$(dirname "${TARGET_BASE}")" ]; then
    if [ -d "/home/container" ] && [ -w "/home/container" ]; then
        TARGET_BASE="/home/container/.runtimes"
    elif [ -d "/app" ] && [ -w "/app" ]; then
        TARGET_BASE="/app/.runtimes"
    elif [ -d "/server" ] && [ -w "/server" ]; then
        TARGET_BASE="/server/.runtimes"
    else
        TARGET_BASE="${WORK_DIR:-$PWD}/.runtimes"
    fi
fi
mkdir -p "${TARGET_BASE}" 2>/dev/null || true

# Scratch lives in the server directory, never /tmp. Every run gets its own
# directory, removed by the EXIT trap on success, failure or signal; directories
# left by a killed run are swept at the next boot by the entrypoint.
POTENFYR_SCRATCH="${POTENFYR_SCRATCH:-${WORK_DIR:-${TARGET_BASE}}/.scratch}"
mkdir -p "${POTENFYR_SCRATCH}" "${WORK_DIR:-${TARGET_BASE}}/.logs" 2>/dev/null || true
RUN_SCRATCH="$(mktemp -d -p "${POTENFYR_SCRATCH}" "install-${LANG_REQ:-x}.XXXXXX" 2>/dev/null)" \
    || RUN_SCRATCH="${POTENFYR_SCRATCH}/install-${LANG_REQ:-x}.$$"
mkdir -p "${RUN_SCRATCH}" 2>/dev/null || true
trap 'rm -rf "${RUN_SCRATCH}"' EXIT
trap 'exit 130' INT TERM HUP

LANG_LOWER=$(echo "${LANG_REQ}" | tr '[:upper:]' '[:lower:]')

# Aliases share one install, one lock, one destination and one active marker.
case "${LANG_LOWER}" in
    nodejs|javascript|js|typescript|ts) LANG_LOWER="node" ;;
    python3|py)                         LANG_LOWER="python" ;;
    golang)                             LANG_LOWER="go" ;;
    rs|cargo|rustc)                     LANG_LOWER="rust" ;;
    jdk|openjdk|temurin)                LANG_LOWER="java" ;;
    csharp|fsharp|vb|net|.net)          LANG_LOWER="dotnet" ;;
esac

# One install per engine at a time. EXTRA_RUNTIMES entries (and the main
# language) run in parallel, so duplicates such as node + nodejs race on the
# same download, extract directory and npm -g prefix. The second caller waits
# here and then finds the runtime already installed.
mkdir -p "${TARGET_BASE}/.locks" 2>/dev/null || true
if { exec 9>"${TARGET_BASE}/.locks/${LANG_LOWER}.lock"; } 2>/dev/null && command -v flock >/dev/null 2>&1; then
    flock -w 900 9 || warn "Waited 15 min for another '${LANG_LOWER}' install to finish - continuing anyway."
fi

# -----------------------------------------------------------------------------
# Dynamic version resolution & validation (fail-fast, live feeds)
#   * Rejects garbage BEFORE any download starts (clear guidance, exit 64)
#   * Maps keywords -> concrete versions: latest/stable/lts/alpha/beta/rc/
#     preview/nightly/canary/dev
#   * Concrete versions are verified against upstream feeds where available
# -----------------------------------------------------------------------------
# The resolver next to this script first: self-updated copies come as a pair.
RESOLVER_SCRIPT="$(dirname "$0")/resolve-version.sh"
[ -f "${RESOLVER_SCRIPT}" ] || RESOLVER_SCRIPT="/usr/local/bin/resolve-version.sh"
# "custom" takes a URL, not a version.
if [ -f "${RESOLVER_SCRIPT}" ] && [ "${LANG_LOWER}" != "custom" ]; then
    log "Validating & resolving version request '${VERSION_REQ}' for '${LANG_LOWER}'..."
    # Unique file: resolves for different engines run in parallel at boot.
    RESOLVED_TMP="${RUN_SCRATCH}/resolved.ver"
    if bash "${RESOLVER_SCRIPT}" "${LANG_LOWER}" "${VERSION_REQ}" > "${RESOLVED_TMP}"; then
        RESOLVED_VERSION=$(cat "${RESOLVED_TMP}" 2>/dev/null)
        rm -f "${RESOLVED_TMP}"
        if [ -n "${RESOLVED_VERSION}" ]; then
            VERSION_REQ="${RESOLVED_VERSION}"
            ok "Using ${LANG_LOWER} version: ${VERSION_REQ}"
        fi
    else
        rm -f "${RESOLVED_TMP}"
        # Resolver already printed a detailed, user-facing explanation on console
        fail "Invalid or unresolvable version request for '${LANG_LOWER}'. Nothing was downloaded."
    fi
fi

case "${LANG_LOWER}" in
    node)
        # Official dists: x64, arm64, armv7l, ppc64le, s390x
        engine_arch_supported node amd64 arm64 armv7 ppc64le s390x || exit 0
        NODE_VER="v${VERSION_REQ#v}"
        NODE_BASE="https://nodejs.org/dist"
        [[ "${NODE_VER}" == *nightly* ]] && NODE_BASE="https://nodejs.org/download/nightly"
        NODE_FILE="node-${NODE_VER}-linux-${ARCH_NODE}.tar.xz"
        NODE_SHA=$(curl -fsSL --max-time 30 "${NODE_BASE}/${NODE_VER}/SHASUMS256.txt" 2>/dev/null | awk -v f="${NODE_FILE}" '$2 == f {print $1}') || true
        # pnpm, yarn, tsx and pm2 come from the image and run on whichever node is active
        install_archive "${NODE_BASE}/${NODE_VER}/${NODE_FILE}" "${TARGET_BASE}/node-${NODE_VER}" bin/node "Node.js ${NODE_VER}" "${NODE_SHA}" || true
        ;;

    bun)
        engine_arch_supported bun amd64 arm64 || exit 0
        if [ "$(/opt/runtimes/bun/bin/bun -v 2>/dev/null)" = "${VERSION_REQ}" ]; then
            ok "Bun ${VERSION_REQ} is baked into the image"
            DEST_DIR="/opt/runtimes/bun"
        else
            BUN_ARCH="aarch64"; [ "${ARCH_FAMILY}" = "amd64" ] && BUN_ARCH="x64"
            BUN_TAG="bun-v${VERSION_REQ}"; [ "${VERSION_REQ}" = "canary" ] && BUN_TAG="canary"
            install_archive "https://github.com/oven-sh/bun/releases/download/${BUN_TAG}/bun-linux-${BUN_ARCH}.zip" \
                "${TARGET_BASE}/bun-${VERSION_REQ}" bun "Bun ${VERSION_REQ}" || true
            ln -sf bun "${DEST_DIR}/bunx"
        fi
        ;;

    deno)
        engine_arch_supported deno amd64 arm64 || exit 0
        if [ "$(/opt/runtimes/deno/bin/deno -V 2>/dev/null | awk '{print $2}')" = "${VERSION_REQ}" ]; then
            ok "Deno ${VERSION_REQ} is baked into the image"
            DEST_DIR="/opt/runtimes/deno"
        else
            DENO_ARCH="${ARCH}"; [ "${ARCH_FAMILY}" = "arm64" ] && DENO_ARCH="aarch64"
            install_archive "https://github.com/denoland/deno/releases/download/v${VERSION_REQ}/deno-${DENO_ARCH}-unknown-linux-gnu.zip" \
                "${TARGET_BASE}/deno-${VERSION_REQ}" deno "Deno ${VERSION_REQ}" || true
        fi
        ;;

    python)
        # uv provides relocatable CPython builds for amd64/arm64 only
        if ! engine_arch_supported uv amd64 arm64; then
            warn "Using the distro python3 already present in the image."
            exit 0
        fi
        UV_BIN="$(command -v uv 2>/dev/null || true)"
        if [ -z "${UV_BIN}" ]; then
            UV_ARCH="${ARCH}"; [ "${ARCH_FAMILY}" = "arm64" ] && UV_ARCH="aarch64"
            install_archive "https://github.com/astral-sh/uv/releases/latest/download/uv-${UV_ARCH}-unknown-linux-gnu.tar.gz" \
                "${TARGET_BASE}/uv/bin" uv "uv" || true
            UV_BIN="${TARGET_BASE}/uv/bin/uv"
        fi
        export UV_PYTHON_INSTALL_DIR="${TARGET_BASE}/python-versions" UV_PYTHON_PREFERENCE=only-managed \
               UV_PYTHON_INSTALL_BIN=0 UV_CACHE_DIR="${RUN_SCRATCH}/uv-cache"
        PY_LOG="${WORK_DIR:-${TARGET_BASE}}/.logs/runtime-uv-python.log"
        PY_WANT="${VERSION_REQ}"
        log "Installing Python ${PY_WANT} via uv..."
        if ! "${UV_BIN}" python install "${PY_WANT}" >>"${PY_LOG}" 2>&1; then
            # uv publishes builds a little after python.org; same series is the closest match.
            PY_WANT="$(printf '%s' "${VERSION_REQ}" | grep -oE '^[0-9]+\.[0-9]+')"
            warn "uv has no build of Python ${VERSION_REQ}; using the newest ${PY_WANT}.x it offers."
            "${UV_BIN}" python install "${PY_WANT}" >>"${PY_LOG}" 2>&1 \
                || fail "Could not install Python ${VERSION_REQ} (see ${PY_LOG}); system python3 stays active."
        fi
        # cd: a .python-version / pyproject.toml in the workspace must not influence the lookup
        PY_EXE="$(cd "${RUN_SCRATCH}" && "${UV_BIN}" python find --no-project "${PY_WANT}" 2>>"${PY_LOG}")" || fail "Python ${PY_WANT} was installed but cannot be located (see ${PY_LOG})."
        DEST_DIR="$(dirname "$(dirname "${PY_EXE}")")"
        ok "Installed $("${PY_EXE}" --version 2>&1) to ${DEST_DIR}"
        ;;

    java)
        engine_arch_supported java amd64 arm64 armv7 ppc64le s390x riscv64 || exit 0
        # Resolver emits "<major>", "<major>-ea" or one exact build ("17.0.9+9", "8u392-b08")
        case "${VERSION_REQ}" in
            *-ea)     JAVA_REL="latest/${VERSION_REQ%-ea}/ea" ;;
            *[!0-9]*) JAVA_REL="version/jdk-${VERSION_REQ/+/%2B}"; [[ "${VERSION_REQ}" == 8u* ]] && JAVA_REL="version/jdk${VERSION_REQ}" ;;
            *)        JAVA_REL="latest/${VERSION_REQ}/ga" ;;
        esac
        install_archive "https://api.adoptium.net/v3/binary/${JAVA_REL}/linux/${ARCH_JAVA}/jdk/hotspot/normal/eclipse?project=jdk" \
            "${TARGET_BASE}/java-${VERSION_REQ}" bin/java "Adoptium OpenJDK ${VERSION_REQ}" || true
        ;;

    go)
        engine_arch_supported golang amd64 arm64 armv7 ppc64le s390x riscv64 || exit 0
        install_archive "https://go.dev/dl/go${VERSION_REQ}.linux-${ARCH_GO}.tar.gz" \
            "${TARGET_BASE}/go${VERSION_REQ}" bin/go "Go ${VERSION_REQ}" || true
        ;;

    rust)
        # stable | beta | nightly | nightly-YYYY-MM-DD | x.y | x.y.z
        export RUSTUP_HOME="${TARGET_BASE}/rustup" CARGO_HOME="${TARGET_BASE}/cargo" RUSTUP_INIT_SKIP_PATH_CHECK=yes
        mkdir -p "${RUSTUP_HOME}" "${CARGO_HOME}"
        # The toolchain's own bin directory: it works without RUSTUP_HOME at run time.
        DEST_DIR="${RUSTUP_HOME}/toolchains/${VERSION_REQ}-${ARCH_RUST}"
        if [ -x "${DEST_DIR}/bin/cargo" ] && [[ "${VERSION_REQ}" =~ [0-9] ]]; then
            ok "Rust ${VERSION_REQ} is already installed at ${DEST_DIR}"
        else
            log "Installing Rust ${VERSION_REQ} via rustup..."
            download "https://sh.rustup.rs" "${RUN_SCRATCH}/rustup-init.sh"
            sh "${RUN_SCRATCH}/rustup-init.sh" -y --profile minimal --default-toolchain "${VERSION_REQ}" --no-modify-path \
                || fail "rustup could not install toolchain '${VERSION_REQ}'."
            [ -x "${DEST_DIR}/bin/cargo" ] || fail "Rust ${VERSION_REQ}: no toolchain at ${DEST_DIR} after rustup finished."
            ok "Installed Rust ${VERSION_REQ} to ${DEST_DIR}"
        fi
        ;;

    zig)
        engine_arch_supported zig amd64 arm64 || exit 0
        ZIG_ARCH="${ARCH}"; [ "${ARCH_FAMILY}" = "arm64" ] && ZIG_ARCH="aarch64"
        download "https://ziglang.org/download/index.json" "${RUN_SCRATCH}/zig.json"
        read -r ZIG_URL ZIG_SUM ZIG_VER < <(jq -r --arg v "${VERSION_REQ}" --arg a "${ZIG_ARCH}-linux" \
            '.[$v] | [.[$a].tarball // "", .[$a].shasum // "", .version // $v] | join(" ")' "${RUN_SCRATCH}/zig.json" | tr -d '\r') || true
        [[ "${ZIG_URL:-}" == https://* ]] || fail "Zig ${VERSION_REQ} has no ${ZIG_ARCH} Linux build."
        install_archive "${ZIG_URL}" "${TARGET_BASE}/zig-${ZIG_VER}" zig "Zig ${ZIG_VER}" "${ZIG_SUM}" || true
        ;;

    dotnet)
        # .NET ships linux x64/arm64/arm(32) only - no ppc64le/s390x/riscv64
        engine_arch_supported dotnet amd64 arm64 armv7 || exit 0
        DEST_DIR="${TARGET_BASE}/dotnet-${VERSION_REQ}"
        if [ -d "${DEST_DIR}/sdk/${VERSION_REQ}" ] && [ -x "${DEST_DIR}/dotnet" ]; then
            ok ".NET SDK ${VERSION_REQ} is already installed at ${DEST_DIR}"
        else
            log "Installing .NET SDK ${VERSION_REQ}..."
            download "https://dot.net/v1/dotnet-install.sh" "${RUN_SCRATCH}/dotnet-install.sh"
            bash "${RUN_SCRATCH}/dotnet-install.sh" --version "${VERSION_REQ}" --install-dir "${DEST_DIR}" --no-path \
                || fail ".NET SDK ${VERSION_REQ} could not be installed. Use a channel (8.0, 10.0) or an existing SDK version."
            ok "Installed .NET SDK ${VERSION_REQ} to ${DEST_DIR}"
        fi
        ;;

    swift)
        engine_arch_supported swift amd64 arm64 || exit 0
        SWIFT_SUFFIX=""; [ "${ARCH_FAMILY}" = "arm64" ] && SWIFT_SUFFIX="-aarch64"
        SWIFT_URL=""
        # The image is Debian 12; releases that predate that build run from the Ubuntu 22.04 one.
        for SWIFT_OS in debian12:debian12 ubuntu2204:ubuntu22.04; do
            SWIFT_TRY="https://download.swift.org/swift-${VERSION_REQ}-release/${SWIFT_OS%%:*}${SWIFT_SUFFIX}/swift-${VERSION_REQ}-RELEASE/swift-${VERSION_REQ}-RELEASE-${SWIFT_OS#*:}${SWIFT_SUFFIX}.tar.gz"
            curl -fsIL --max-time 30 -o /dev/null "${SWIFT_TRY}" 2>/dev/null && { SWIFT_URL="${SWIFT_TRY}"; break; }
        done
        [ -n "${SWIFT_URL}" ] || fail "Swift ${VERSION_REQ} has no build for this image (${ARCH})."
        install_archive "${SWIFT_URL}" "${TARGET_BASE}/swift-${VERSION_REQ}" usr/bin/swift "Swift ${VERSION_REQ}" || true
        DEST_DIR="${DEST_DIR}/usr"
        ;;

    julia)
        engine_arch_supported julia amd64 arm64 armv7 ppc64le || exit 0
        case "${ARCH_FAMILY}" in
            amd64)   JDIR="x64";     JFILE="x86_64" ;;
            arm64)   JDIR="aarch64"; JFILE="aarch64" ;;
            armv7)   JDIR="armv7l";  JFILE="armv7l" ;;
            ppc64le) JDIR="ppc64le"; JFILE="ppc64le" ;;
        esac
        JSERIES="$(printf '%s' "${VERSION_REQ}" | grep -oE '^[0-9]+\.[0-9]+')"
        install_archive "https://julialang-s3.julialang.org/bin/linux/${JDIR}/${JSERIES}/julia-${VERSION_REQ}-linux-${JFILE}.tar.gz" \
            "${TARGET_BASE}/julia-${VERSION_REQ}" bin/julia "Julia ${VERSION_REQ}" || true
        ;;

    dart)
        engine_arch_supported dart amd64 arm64 || exit 0
        DART_ARCH="arm64"; [ "${ARCH_FAMILY}" = "amd64" ] && DART_ARCH="x64"
        case "${VERSION_REQ}" in *beta*) DART_CH="beta" ;; *dev*) DART_CH="dev" ;; *) DART_CH="stable" ;; esac
        install_archive "https://storage.googleapis.com/dart-archive/channels/${DART_CH}/release/${VERSION_REQ}/sdk/dartsdk-linux-${DART_ARCH}-release.zip" \
            "${TARGET_BASE}/dart-${VERSION_REQ}" bin/dart "Dart ${VERSION_REQ}" || true
        ;;

    odin)
        engine_arch_supported odin amd64 arm64 || exit 0
        # Asset names carry the release name, so they are looked up, not guessed.
        ODIN_REL="tags/${VERSION_REQ}"; [ "${VERSION_REQ}" = "latest" ] && ODIN_REL="latest"
        download "https://api.github.com/repos/odin-lang/Odin/releases/${ODIN_REL}" "${RUN_SCRATCH}/odin.json"
        read -r ODIN_TAG ODIN_URL < <(jq -r --arg a "odin-linux-${ARCH_FAMILY}" \
            '[.tag_name, ([.assets[] | select(.name | startswith($a)) | .browser_download_url][0] // "")] | join(" ")' "${RUN_SCRATCH}/odin.json" | tr -d '\r') || true
        [ -n "${ODIN_URL:-}" ] || fail "Odin ${VERSION_REQ} has no ${ARCH_FAMILY} Linux build."
        install_archive "${ODIN_URL}" "${TARGET_BASE}/odin-${ODIN_TAG}" odin "Odin ${ODIN_TAG}" || true
        ;;

    gleam)
        engine_arch_supported gleam amd64 arm64 || exit 0
        install_archive "https://github.com/gleam-lang/gleam/releases/download/v${VERSION_REQ}/gleam-v${VERSION_REQ}-${ARCH_RUST%-gnu}-musl.tar.gz" \
            "${TARGET_BASE}/gleam-${VERSION_REQ}" gleam "Gleam ${VERSION_REQ}" || true
        ;;

    nim)
        engine_arch_supported nim amd64 arm64 || exit 0
        install_archive "https://nim-lang.org/download/nim-${VERSION_REQ}-linux_${ARCH_ALT}.tar.xz" \
            "${TARGET_BASE}/nim-${VERSION_REQ}" bin/nim "Nim ${VERSION_REQ}" || true
        ;;

    custom)
        [[ "${VERSION_REQ}" =~ ^https?:// ]] || fail "Custom runtime requires an http(s) URL as the second parameter"
        log "Downloading custom runtime archive..."
        DEST_DIR="${TARGET_BASE}/custom"
        case "${VERSION_REQ%%[?#]*}" in
            *.tar.gz|*.tgz|*.tar.xz|*.txz|*.tar.bz2|*.tbz2|*.tar)
                download "${VERSION_REQ}" "${RUN_SCRATCH}/custom.tar"
                unpack "${RUN_SCRATCH}/custom.tar" "${DEST_DIR}" ;;
            *.zip)
                download "${VERSION_REQ}" "${RUN_SCRATCH}/custom.zip"
                unpack "${RUN_SCRATCH}/custom.zip" "${DEST_DIR}" ;;
            *)
                download "${VERSION_REQ}" "${RUN_SCRATCH}/custom-binary"
                mkdir -p "${DEST_DIR}"
                mv -f "${RUN_SCRATCH}/custom-binary" "${DEST_DIR}/custom-binary"
                chmod +x "${DEST_DIR}/custom-binary" ;;
        esac
        # Marker identity: the URL may carry credentials, so only its hash is stored.
        VERSION_REQ="$(printf '%s' "${VERSION_REQ}" | sha256sum | cut -c1-16)"
        ok "Custom runtime installed to ${DEST_DIR}"
        ;;

    *)
        log "Language '${LANG_REQ}' relies on pre-installed system packages or custom setup."
        [[ "${VERSION_REQ}" =~ ^[0-9] ]] && warn "RUNTIME_VERSION=${VERSION_REQ} cannot be applied to '${LANG_REQ}': the version shipped in the image is used (or set CUSTOM_RUNTIME_URL)."
        ;;
esac

if [ -n "${DEST_DIR:-}" ] && [ -d "${DEST_DIR}" ]; then
    BIN_DIR="${DEST_DIR}"
    [ -d "${DEST_DIR}/bin" ] && BIN_DIR="${DEST_DIR}/bin"
    # Activate only what really runs here (newer builds can need libraries the image
    # lacks); otherwise the version in the image stays in charge.
    case "${LANG_LOWER}" in
        node|bun|deno|dotnet|swift|julia|dart|gleam|nim) SMOKE=("${LANG_LOWER}" --version) ;;
        python)        SMOKE=(python3 --version) ;;
        java)          SMOKE=(java -version) ;;
        rust)          SMOKE=(rustc --version) ;;
        go|zig|odin)   SMOKE=("${LANG_LOWER}" version) ;;
        *)             SMOKE=() ;;
    esac
    if [ "${#SMOKE[@]}" -gt 0 ]; then
        SMOKE_OUT="$(cd "${RUN_SCRATCH}" && timeout 60 "${BIN_DIR}/${SMOKE[0]}" "${SMOKE[1]}" 2>&1 </dev/null)" \
            || fail "${LANG_LOWER} ${VERSION_REQ} does not run on this image: $(printf '%s' "${SMOKE_OUT}" | head -n1)"
    fi
    mkdir -p "${TARGET_BASE}/bin" "${TARGET_BASE}/.active" 2>/dev/null || true
    for bin in "${BIN_DIR}"/*; do
        [ -f "${bin}" ] && [ -x "${bin}" ] && ln -sf "${bin}" "${TARGET_BASE}/bin/$(basename "${bin}")" 2>/dev/null || true
    done
    # run.sh activates exactly this version: "<version>|<bin directory>"
    printf '%s|%s\n' "${VERSION_REQ}" "${BIN_DIR}" > "${TARGET_BASE}/.active/${LANG_LOWER}"
fi
