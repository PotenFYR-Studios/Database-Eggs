#!/usr/bin/env bash
# =============================================================================
#  PotenFYR Studios - Universal Multi-Database Version Downloader & Installer
#  Installs ANY specific version (or dynamically-resolved 'latest') for 55+
#  database engines. Fully unprivileged-capable (installs under server bin/),
#  checksum-verifying, disk-aware, cached, and air-gap friendly.
#
#  Usage:
#    install-db-version.sh <engine> <version|latest|URL> <install_dir>
#
#  Environment switches:
#    SKIP_VERSION_INSTALL=1   Bypass all downloads (use system binaries only)
#    VERIFY_CHECKSUMS=1       Enforce sha256 sidecar checks (default: auto)
#    PF_INSTALLER_DEBUG=1     Verbose installer trace
#
#  Exit codes: 0 success | 1 requested explicit version unavailable
# =============================================================================
set -u

ENGINE="${1:-${DATABASE_TYPE:-mariadb}}"
VERSION="${2:-${DB_VERSION:-latest}}"
INSTALL_DIR="${3:-${SERVER_DIR:-$(pwd)}/bin}"

mkdir -p "${INSTALL_DIR}" "${INSTALL_DIR}/.versions" "${SERVER_DIR:-.}/logs" 2>/dev/null || true

# Everything this installer writes lives under the server directory, never /tmp:
# container /tmp is often a small tmpfs (79 MB free was enough to skip a Redis
# build), and it cannot hold a source tree or a 400 MB+ bintar. Scratch space
# (downloads, source builds) goes to STAGE_DIR; caches and sentinels go to
# PF_CACHE_DIR. Both can be overridden via the environment.
SERVER_ROOT="${SERVER_DIR:-$(pwd)}"
STAGE_DIR="${STAGE_DIR:-${SERVER_ROOT}/.stage}"
PF_CACHE_DIR="${PF_CACHE_DIR:-${SERVER_ROOT}/.cache/installer}"
mkdir -p "${STAGE_DIR}" "${PF_CACHE_DIR}" 2>/dev/null || true
# A previous run's invalid-input sentinel must not outlive a fixed DB_VERSION.
rm -f "${PF_CACHE_DIR}/pf-invalid-version" 2>/dev/null || true
# Point TMPDIR at the staging volume so every plain mktemp, bash here-string
# spill, make, gcc and tar lands there too.
export TMPDIR="${STAGE_DIR}"
stage_file() { # stage_file — create an empty scratch file under STAGE_DIR
    mktemp "${STAGE_DIR}/dl.XXXXXXXX" 2>/dev/null
}
stage_dir() { # stage_dir — create an empty scratch directory under STAGE_DIR
    mktemp -d "${STAGE_DIR}/build.XXXXXXXX" 2>/dev/null
}

# -----------------------------------------------------------------------------
# Central Diagnostics Library (unified logging, traces, crash safety)
# -----------------------------------------------------------------------------
PF_COMPONENT="version-installer"
PANEL_NAME="${PANEL_NAME:-version-installer}"
PF_FAIL_FAST=1
PF_FAIL_SLEEP=0
PF_LOG_FILE="${SERVER_DIR:-.}/logs/installer.log"
PF_INSTALLER_LOG="${PF_LOG_FILE}"
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-diagnostics.sh" 2>/dev/null \
    || source /usr/local/bin/lib-diagnostics.sh 2>/dev/null \
    || source ./lib-diagnostics.sh 2>/dev/null

case "${PF_DIAG_VERSION:-}" in
    1.0|2.0) : ;;
    *)
        # Minimal fallback if library unavailable
        log()  { echo "[version-installer] $*"; }
        ok()   { echo "[version-installer][OK] $*"; }
        warn() { echo "[version-installer][warn] $*" >&2; }
        err()  { echo "[version-installer][ERROR] $*" >&2; }
        fail() { err "$*"; exit 1; }
        ;;
esac

# -----------------------------------------------------------------------------
# Tooling & architecture
# -----------------------------------------------------------------------------
have() { command -v "$1" >/dev/null 2>&1; }

# -----------------------------------------------------------------------------
# Architecture matrix: panels run everywhere; resolve canonical names once.
#   ARCH_TYPE : asset suffix style (amd64/arm64/arm/s390x/ppc64le/riscv64/386)
#   ARCH_ALT  : legacy suffix style (x86_64/aarch64/arm/s390x/ppc64le/riscv64/i686)
#   ARCH_GNU  : rust-style target triple for standalone builds
#   ARCH_DEB  : debian pool suffix for runtime-lib bundling
# -----------------------------------------------------------------------------
ARCH=$(uname -m)
case "${ARCH}" in
    x86_64|amd64)
        ARCH_TYPE="amd64"; ARCH_ALT="x86_64"; ARCH_DEB="amd64"
        ARCH_GNU="x86_64-unknown-linux-gnu"; ARCH_MUSL="x86_64-unknown-linux-musl" ;;
    aarch64|arm64)
        ARCH_TYPE="arm64"; ARCH_ALT="aarch64"; ARCH_DEB="arm64"
        ARCH_GNU="aarch64-unknown-linux-gnu"; ARCH_MUSL="aarch64-unknown-linux-musl" ;;
    armv7l|armv7|armv6l|armhf)
        ARCH_TYPE="arm"; ARCH_ALT="arm"; ARCH_DEB="armhf"
        ARCH_GNU="arm-unknown-linux-gnueabihf"; ARCH_MUSL="arm-unknown-linux-musleabihf" ;;
    s390x)
        ARCH_TYPE="s390x"; ARCH_ALT="s390x"; ARCH_DEB="s390x"
        ARCH_GNU="s390x-unknown-linux-gnu"; ARCH_MUSL="s390x-unknown-linux-musl" ;;
    ppc64le)
        ARCH_TYPE="ppc64le"; ARCH_ALT="ppc64le"; ARCH_DEB="ppc64el"
        ARCH_GNU="powerpc64le-unknown-linux-gnu"; ARCH_MUSL="powerpc64le-unknown-linux-musl" ;;
    ppc64)
        ARCH_TYPE="ppc64"; ARCH_ALT="ppc64"; ARCH_DEB="ppc64"
        ARCH_GNU="powerpc64-unknown-linux-gnu"; ARCH_MUSL="powerpc64-unknown-linux-musl" ;;
    riscv64)
        ARCH_TYPE="riscv64"; ARCH_ALT="riscv64"; ARCH_DEB="riscv64"
        ARCH_GNU="riscv64-unknown-linux-gnu"; ARCH_MUSL="riscv64-unknown-linux-musl" ;;
    i386|i486|i586|i686)
        ARCH_TYPE="386"; ARCH_ALT="i686"; ARCH_DEB="i386"
        ARCH_GNU="i686-unknown-linux-gnu"; ARCH_MUSL="i686-unknown-linux-musl" ;;
    *)
        # A successful URL probe does not prove CPU compatibility. Preserve
        # the native name so capability gates cannot select amd64 by mistake.
        warn "Unrecognized architecture '${ARCH}'; no binary compatibility assumed."
        ARCH_TYPE="${ARCH}"; ARCH_ALT="${ARCH}"; ARCH_DEB="${ARCH}"
        ARCH_GNU="${ARCH}-unknown-linux-gnu"; ARCH_MUSL="${ARCH}-unknown-linux-musl" ;;
esac

# Which engines publish binaries for THIS architecture? Prevents pointless
# network probing and enables transparent system-engine fallback elsewhere.
engine_supports_arch() {
    local want="${ARCH_TYPE}"
    local e="$1"
    case "${e}:${want}" in
        postgresql:amd64|postgresql:arm64|postgresql:arm)      return 0 ;;
        mariadb:amd64|mariadb:arm64)                            return 0 ;;
        mysql:amd64|mysql:arm64)                                return 0 ;;
        mongodb:amd64|mongodb:arm64|mongodb:s390x)              return 0 ;;
        dragonfly:amd64|dragonfly:arm64)                        return 0 ;;
        ferretdb:amd64|ferretdb:arm64)                          return 0 ;;
        clickhouse:amd64|clickhouse:arm64)                      return 0 ;;
        influxdb:amd64|influxdb:arm64|influxdb:arm)             return 0 ;;
        victoriametrics:amd64|victoriametrics:arm64|\
        prometheus:amd64|prometheus:arm64|prometheus:arm|\
        consul:amd64|consul:arm64|consul:arm|\
        loki:amd64|loki:arm64|loki:arm|\
        kafka:amd64|kafka:arm64|kafka:arm|kafka:s390x|kafka:ppc64le) return 0 ;;
        victoriametrics:arm|victoriametrics:ppc64le|\
        victoriametrics:386)                                    return 0 ;;
        pocketbase:amd64|pocketbase:arm64)                      return 0 ;;
        meilisearch:amd64|meilisearch:arm64)                    return 0 ;;
        qdrant:amd64|qdrant:arm64)                              return 0 ;;
        typesense:amd64|typesense:arm64)                        return 0 ;;
        minio:amd64|minio:arm64|minio:ppc64le|minio:s390x)      return 0 ;;
        cockroachdb:amd64|cockroachdb:arm64)                    return 0 ;;
        tidb:amd64|tidb:arm64)                                  return 0 ;;
        dolt:amd64|dolt:arm64)                                  return 0 ;;
        *)
            case "${e}" in
                etcd|nats|immudb|dgraph|seaweedfs|weaviate|quickwit|milvus|libsql|sqld|garage|manticoresearch|manticore|yugabytedb|yugabyte|arangodb|ravendb|orientdb|elasticsearch|opensearch|solr|cassandra|aerospike|questdb|neo4j|rethinkdb|keydb|valkey|redis|memcached|sqlite|custom)
                    # Source-built, Java-based, tarball-distributed or
                    # deb-extracted engines: attempt regardless of arch.
                    return 0 ;;
                *)
                    # Single-binary GitHub releases: assume amd64/arm64 only.
                    case "${want}" in amd64|arm64) return 0 ;; *) return 1 ;; esac
                    ;;
            esac
            ;;
    esac
}

# Transparent fallback when upstream simply does not ship our architecture.
# Policy: warn loudly, stamp, and let the container-provided engine serve.
# STRICT_VERSION still applies whenever an upstream build DOES exist.
no_arch_build_fallback() {
    warn "Upstream ${ENGINE} does not publish ${ARCH_TYPE} binaries."
    warn "Falling back to the container-provided ${ENGINE}. Version pins resume on amd64/arm64 hosts."
    RESOLVED="${RESOLVED}-system-${ARCH_TYPE}"
    stamp_ok
    exit 0
}

# Environmental impossibility (no compiler, no root, CDN blocked, etc.):
# never brick the server. Warn loudly, mark the substitution so the launcher's
# strict verifier announces it instead of failing, and continue with the
# container-provided engine. Exact-version service resumes automatically in
# environments where provisioning becomes possible.
fallback_to_system() {
    local reason="$1"
    warn "${reason}"
    # Wrong-but-close: point the user at versions that DO exist upstream.
    pf_suggest_versions "${VERSION}"
    if [ "${VERSION:-}" = "latest" ] || [ "${VERSION:-}" = "stable" ]; then
        warn "Falling back to the container-provided ${ENGINE}: the newest upstream release could not be built or downloaded in this environment (update the server image to refresh it)."
    else
        warn "Falling back to the container-provided ${ENGINE}. Your pinned version '${VERSION}' could not be provisioned in this environment."
        warn "To serve the exact version: run on a base image with build tools, grant root, or choose DB_VERSION=latest."
    fi
    printf '%s\n' "${RESOLVED}" > "${stamp_dir}/${ENGINE}-system-fallback" 2>/dev/null || true
    RESOLVED="${RESOLVED}-system-fallback"
    stamp_ok
    exit 0
}

_json_tags() { # Extract tag_name values without jq (first match wins upstream order)
    if have jq; then jq -r '.tag_name // .[0].tag_name // empty' 2>/dev/null; else
        grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"[^"]*"' | head -n1 | sed -E 's/.*"([^"]*)"[[:space:]]*$/\1/'
    fi
}

# --- Resolution disk cache -------------------------------------------------------
# api.github.com allows 60 requests/hour per IP; shared panel nodes exhaust that
# instantly. Cache every upstream lookup for 6h under PF_CACHE_DIR so repeat boots are
# free and rate-limited boots still resolve from the last successful answer.
pf_cache_get() { # pf_cache_get <key> [ttl_seconds]
    # NOTE: each declaration on its own line - bash expands the whole `local`
    # statement before binding, so a same-line self-reference dies under set -u.
    local key="$1"
    local ttl="${2:-21600}"
    local f="${PF_CACHE_DIR}/pf-vercache-${key}"
    [ -f "${f}" ] || return 1
    local ts now
    ts=$(head -n1 "${f}" 2>/dev/null)
    now=$(date -u +%s 2>/dev/null || echo 0)
    case "${ts}" in ''|*[!0-9]*) rm -f "${f}" 2>/dev/null || true; return 1 ;; esac
    { [ "${now}" -ge "${ts}" ] && [ $((now - ts)) -le "${ttl}" ]; } || { rm -f "${f}" 2>/dev/null || true; return 1; }
    tail -n1 "${f}" 2>/dev/null
}
pf_cache_put() { # pf_cache_put <key> <value>
    printf '%s\n%s\n' "$(date -u +%s 2>/dev/null || echo 0)" "$2" > "${PF_CACHE_DIR}/pf-vercache-${1}" 2>/dev/null || true
}

# Extract the newest tag from a releases LIST JSON document (array form).
_json_list_tags() { # prints tag_name values in document order (jq optional)
    if have jq; then jq -r '.[].tag_name' 2>/dev/null; else
        grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"[^"]*"' | sed -E 's/.*"([^"]*)"[[:space:]]*$/\1/'
    fi
}

gh_latest_tag() { # gh_latest_tag <owner/repo> [include_prereleases]
    local repo="$1"
    local pre="${2:-0}"
    local tag=""
    local key="ghtag-${repo//\//-}-${pre}"
    tag=$(pf_cache_get "${key}" 21600 2>/dev/null || true)
    [ -n "${tag}" ] && { printf '%s' "${tag}"; return 0; }
    if [ "${pre}" = "1" ]; then
        # Newest release of ANY kind (beta/alpha/rc/nightly included)
        tag=$(fetch "https://api.github.com/repos/${repo}/releases?per_page=10" - 2>/dev/null | \
            if have jq; then jq -r '[.[].tag_name][0] // empty'; else
                grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"[^"]*"' | head -n1 | sed -E 's/.*"([^"]*)"[[:space:]]*$/\1/'
            fi)
    else
        tag=$(fetch "https://api.github.com/repos/${1}/releases/latest" - 2>/dev/null | _json_tags)
        # The release list can start with a prerelease. If the stable API
        # fails, use its stable-only web redirect below, never the list head.
    fi
    if [ -z "${tag}" ] && [ "${pre}" != "1" ]; then
        # Rate-limit / API outage fallback: scrape the releases/latest HTTP
        # redirect (no API quota, always current). Follows to the final tag URL.
        if have curl; then
            tag=$(curl -fsSL -A "${PF_CURL_UA}" -o /dev/null -w '%{url_effective}' --max-time 25 "https://github.com/${repo}/releases/latest" 2>/dev/null | sed -E 's#.*/releases/tag/##' | tr -d '\r\n')
        elif have wget; then
            tag=$(wget -Sq --spider --max-redirect=8 -T 20 "https://github.com/${repo}/releases/latest" 2>&1 | grep -i '^  Location:' | tail -n1 | sed -E 's#.*/releases/tag/##' | tr -d '\r\n[:space:]')
        fi
        case "${tag}" in
            https://*|""|*"releases"*) tag="" ;;   # redirect did not reach a tag page
        esac
    fi
    [ -n "${tag}" ] && pf_cache_put "${key}" "${tag}"
    printf '%s' "${tag}"
}

# Validate user-supplied version input; reject injection/garbage early with
# actionable guidance. Accepts: latest|stable|beta|alpha|nightly|snapshot|edge|
# default, x / x.y / x.y.z, optional v prefix, or full https URLs.
validate_version_input() {
    local v="${VERSION}"
    case "${v}" in
        ""|latest|stable|beta|alpha|nightly|snapshot|edge|dev|default) return 0 ;;
        https://*|http://*) return 0 ;;
        v[0-9]*|[0-9]*) [[ "${v#[v]}" =~ ^[0-9]+(\.[0-9]+){0,3}([-._]?[A-Za-z0-9]+)*$ ]] && return 0 ;;
    esac
    # Wrong-but-close: before rejecting, surface published versions that look
    # like what the user typed (e.g. '11.6' -> '11.4 / 11.8' for MariaDB).
    pf_suggest_versions "${v}"
    # Sentinel for the launcher: invalid USER INPUT must abort the boot
    # (never silently serve a different version); transient upstream
    # failures do not set this and keep the best-available fallback.
    : > "${PF_CACHE_DIR}/pf-invalid-version" 2>/dev/null || true
    fail "Invalid DB_VERSION '${v}'. Valid forms: latest | stable | beta | alpha |
  nightly | snapshot | a major (18), series (11.4), exact version (8.0.45,
  v2.1.0), or a direct download URL."
}

# -----------------------------------------------------------------------------
# Closest-version suggestion engine
# Failure-path helper: when a requested version is invalid, nonexistent, or
# unprovisionable, gather the engine's genuinely published versions (cached,
# at most one endoflife.date + one GitHub call) and surface the closest
# matches so a wrong-but-close pin can be corrected in one look. Best-effort
# only: silent when upstream lookups fail, never fatal, never on the happy path.
# -----------------------------------------------------------------------------
pf_eol_product() { # pf_eol_product <engine> -> endoflife.date product id ("" if none)
    case "$1" in
        postgresql|postgres)   echo "postgresql" ;;
        mariadb)               echo "mariadb" ;;
        mysql)                 echo "mysql" ;;
        mongodb|mongo)         echo "mongodb" ;;
        redis)                 echo "redis" ;;
        valkey)                echo "valkey" ;;
        memcached)             echo "memcached" ;;
        cassandra)             echo "cassandra" ;;
        clickhouse)            echo "clickhouse" ;;
        cockroachdb|cockroach) echo "cockroachdb" ;;
        neo4j)                 echo "neo4j" ;;
        influxdb)              echo "influxdb" ;;
        elasticsearch)         echo "elasticsearch" ;;
        opensearch)            echo "opensearch" ;;
        solr)                  echo "solr" ;;
        couchdb)               echo "couchdb" ;;
        tidb)                  echo "tidb" ;;
        aerospike)             echo "aerospike" ;;
        *)                     echo "" ;;
    esac
}

pf_suggest_repo() { # pf_suggest_repo <engine> -> GitHub repo whose release tags enumerate versions
    case "$1" in
        dragonfly)                 echo "dragonflydb/dragonfly" ;;
        keydb)                     echo "EQ-Alpha/KeyDB" ;;
        ferretdb)                  echo "FerretDB/FerretDB" ;;
        yugabytedb|yugabyte)       echo "yugabyte/yugabyte-db" ;;
        tidb)                      echo "pingcap/tidb" ;;
        dolt)                      echo "dolthub/dolt" ;;
        etcd)                      echo "etcd-io/etcd" ;;
        nats)                      echo "nats-io/nats-server" ;;
        immudb)                    echo "codenotary/immudb" ;;
        arangodb)                  echo "arangodb/arangodb" ;;
        orientdb)                  echo "orientechnologies/orientdb" ;;
        ravendb)                   echo "ravendb/ravendb" ;;
        dgraph)                    echo "dgraph-io/dgraph" ;;
        victoriametrics)           echo "VictoriaMetrics/VictoriaMetrics" ;;
        prometheus)                echo "prometheus/prometheus" ;;
        loki)                      echo "grafana/loki" ;;
        manticoresearch|manticore) echo "manticoresoftware/manticoresearch" ;;
        milvus)                    echo "milvus-io/milvus" ;;
        weaviate)                  echo "weaviate-io/weaviate" ;;
        quickwit)                  echo "quickwit-oss/quickwit" ;;
        questdb)                   echo "questdb/questdb" ;;
        seaweedfs|weed)            echo "seaweedfs/seaweedfs" ;;
        garage)                    echo "dxflrs/garage" ;;
        libsql|sqld)               echo "tursodatabase/libsql" ;;
        surrealdb)                 echo "surrealdb/surrealdb" ;;
        pocketbase)                echo "pocketbase/pocketbase" ;;
        meilisearch)               echo "getmeili/meilisearch" ;;
        qdrant)                    echo "qdrant/qdrant" ;;
        typesense)                 echo "typesense/typesense" ;;
        rethinkdb)                 echo "rethinkdb/rethinkdb" ;;
        mongodb|mongo)             echo "mongodb/mongodb" ;;
        redis)                     echo "redis/redis" ;;
        valkey)                    echo "valkey-io/valkey" ;;
        mariadb)                   echo "MariaDB/server" ;;
        *)                         echo "" ;;
    esac
}

# Reduce an arbitrary tag ("mariadb-11.8.1", "v2.1.0", "7.2.4-alpine") to its
# leading numeric version core. Empty output when the string carries no digits.
_pf_numeric_core() {
    printf '%s' "$1" | sed -E 's/^[^0-9]*//; s/[^0-9.].*$//; s/\.\.*/./g; s/^\.//; s/\.$//'
}

_pf_ver_triple() { # -> "major minor patch" ("x x x" when there is no numeric core)
    local core
    core=$(_pf_numeric_core "$1")
    [ -z "${core}" ] && { printf 'x x x'; return; }
    local IFS='.'
    # shellcheck disable=SC2086
    set -- ${core} 0 0 0
    printf '%s %s %s' "$1" "$2" "$3"
}

pf_ver_score() { # pf_ver_score <requested> <candidate> -> distance (lower = closer)
    local r1 r2 r3 c1 c2 c3 d
    read -r r1 r2 r3 <<< "$(_pf_ver_triple "$1")"
    read -r c1 c2 c3 <<< "$(_pf_ver_triple "$2")"
    if [ "${r1}" = "x" ] || [ "${c1}" = "x" ]; then printf '9999'; return; fi
    if [ "${r1}" != "${c1}" ]; then
        d=$(( r1 > c1 ? r1 - c1 : c1 - r1 ))
        printf '%s' $(( 200 + d * 10 ))
        return
    fi
    if [ "${r2}" != "${c2}" ]; then
        d=$(( r2 > c2 ? r2 - c2 : c2 - r2 ))
        printf '%s' $(( 20 + d ))
        return
    fi
    d=$(( r3 > c3 ? r3 - c3 : c3 - r3 ))
    [ "${d}" -gt 30 ] && d=30
    printf '%s' "${d}"
}

pf_version_catalog() { # print known published versions for ${ENGINE}, one per line
    local product repo cf tags
    product=$(pf_eol_product "${ENGINE}")
    if [ -n "${product}" ]; then
        cf="${PF_CACHE_DIR}/eofl-cache-${product}.json"
        [ -s "${cf}" ] || fetch "https://endoflife.date/api/${product}.json" "${cf}" >/dev/null 2>&1 || true
        if [ -s "${cf}" ]; then
            grep -oE '"cycle"[[:space:]]*:[[:space:]]*"[^"]*"' "${cf}" 2>/dev/null | sed -E 's/.*"([^"]*)"[[:space:]]*$/\1/' | head -20
            grep -oE '"latest"[[:space:]]*:[[:space:]]*"[^"]*"' "${cf}" 2>/dev/null | sed -E 's/.*"([^"]*)"[[:space:]]*$/\1/'
        fi
    fi
    repo=$(pf_suggest_repo "${ENGINE}")
    if [ -n "${repo}" ]; then
        local key="ghtags-${repo//\//-}"
        tags=$(pf_cache_get "${key}" 21600 2>/dev/null || true)
        if [ -z "${tags}" ]; then
            tags=$(fetch "https://api.github.com/repos/${repo}/releases?per_page=40" - 2>/dev/null | _json_list_tags 2>/dev/null | head -40 | tr '\n' ' ')
            [ -n "${tags}" ] && pf_cache_put "${key}" "${tags}"
        fi
        # shellcheck disable=SC2086  # space-separated tag list, split on purpose
        [ -n "${tags}" ] && printf '%s\n' ${tags}
    fi
}

pf_suggest_versions() { # pf_suggest_versions <requested>  (prints 'did you mean' warnings)
    local req="${1:-}"
    [ -n "${req}" ] || return 0
    case "${req}" in latest|stable|beta|alpha|nightly|snapshot|edge|dev|default|https://*|http://*) return 0 ;; esac
    [ -n "$(_pf_numeric_core "${req#[vV]}")" ] || return 0
    have curl || have wget || return 0
    # One suggestion block per boot: resolve-time and failure-site hooks share it
    [ -n "${_PF_SUGG_SHOWN:-}" ] && return 0

    local all
    all=$(pf_version_catalog 2>/dev/null) || return 0
    [ -n "${all}" ] || return 0

    local cand scored=()
    local -A seen=()
    while IFS= read -r cand; do
        [ -n "${cand}" ] || continue
        # Score numeric cores, but never turn a published prerelease tag into
        # a stable version that may not exist. Only suggest accepted pin forms.
        [[ "${cand}" =~ ^v?[0-9]+(\.[0-9]+){0,3}([-._]?[A-Za-z0-9]+)*$ ]] || continue
        [ -n "${seen[${cand}]:-}" ] && continue
        seen["${cand}"]=1
        scored+=("$(pf_ver_score "${req}" "${cand}") ${cand}")
    done <<< "${all}"
    [ "${#scored[@]}" -gt 0 ] || return 0

    local picks
    picks=$(printf '%s\n' "${scored[@]}" | sort -n | head -n 3 | awk 'NF==2 {print $2}' | paste -sd, -)
    [ -n "${picks}" ] || return 0
    _PF_SUGG_SHOWN=1
    warn "Did you mean: ${picks} ?"
    warn "These are nearby ${ENGINE} versions found in upstream metadata; availability for this platform is not guaranteed."
    warn "Hint: set DB_VERSION to one of those, or 'latest' to always track the newest release."
}

# Early sanity probe at resolve time: a pinned MAJOR that no published release
# ever had (redis 9.x, postgres 19 today) is almost certainly a typo - say so
# immediately. Minor/patch-level misses are deliberately NOT flagged here:
# obsolete-but-real series keep booting, and their suggestions surface at the
# actual provisioning failure sites instead.
pf_warn_unpublished_major() { # pf_warn_unpublished_major <req>
    local req="${1:-}" major="" line core matched=0
    case "${req}" in ""|latest|stable|beta|alpha|nightly|snapshot|edge|dev|default|https://*|http://*) return 0 ;; esac
    [[ "${req}" =~ ^[0-9]+(\.[0-9]+){0,3}$ ]] || return 0
    major="${req%%.*}"
    have curl || have wget || return 0
    local all
    all=$(pf_version_catalog 2>/dev/null) || return 0
    [ -n "${all}" ] || return 0
    while IFS= read -r line; do
        [ -n "${line}" ] || continue
        core=$(_pf_numeric_core "${line#[vV]}")
        case "${core}" in "${major}"|"${major}".*) matched=1; break ;; esac
    done <<< "${all}"
    [ "${matched}" = "1" ] && return 0
    warn "Major '${major}' was not found in the available ${ENGINE} version metadata; '${req}' may be obsolete or unavailable."
    pf_suggest_versions "${req}"
    return 0
}

ARCH=$(uname -m)
# (Architecture canonicalization lives in the full matrix above.)

# Libc family: gnu builds need glibc; musl builds target Alpine-like hosts.
if command -v ldd >/dev/null 2>&1 && ldd --version 2>&1 | grep -qi musl; then
    PF_LIBC="musl"
else
    PF_LIBC="gnu"
fi

IS_ROOT=0
[ "$(id -u 2>/dev/null || echo 1)" = "0" ] && IS_ROOT=1

fetch() { # fetch <url> <outfile|->   (atomic for file output: temp + rename)
    local url="$1" out="$2"
    local UA="PotenFYR-Installer/1.0 (+https://github.com/PotenFYR-Studios/Database-Eggs)"
    # One wall-clock budget includes retries AND the fallback client. wget's
    # --timeout is idle-only; curl's --max-time applies anew to each retry.
    local budget="${PF_DOWNLOAD_TIMEOUT:-300}" remaining deadline result=1
    [[ "$budget" =~ ^[1-9][0-9]*$ ]] || { warn 'PF_DOWNLOAD_TIMEOUT must be positive seconds'; return 1; }
    command -v timeout >/dev/null 2>&1 || { warn 'Downloads require timeout for a bounded transfer'; return 1; }
    deadline=$((SECONDS + budget))
    local tmp_out
    if [ "${out}" = "-" ]; then
        tmp_out=$(stage_file) || return 1
    else
        tmp_out="${out}.dl.$$"
    fi
    rm -f "${tmp_out}"
    # Progress is opt-in so normal metadata/API requests stay quiet.
    # When enabled, curl/wget write a live percentage to stderr; command
    # substitution therefore still receives only the intended stdout.
    if [ "${PF_DOWNLOAD_PROGRESS:-0}" = "1" ]; then
        timeout -k 1 "${budget}" curl -fSL -A "${UA}" --retry 3 --retry-delay 2 --connect-timeout 20 --max-time "${budget}" --progress-bar -o "${tmp_out}" "${url}" && result=0
    else
        timeout -k 1 "${budget}" curl -fsSL -A "${UA}" --retry 3 --retry-delay 2 --connect-timeout 20 --max-time "${budget}" -o "${tmp_out}" "${url}" 2>/dev/null && result=0
    fi
    remaining=$((deadline - SECONDS))
    if [ "$result" != 0 ] && [ "$remaining" -gt 0 ]; then
        if [ "${PF_DOWNLOAD_PROGRESS:-0}" = "1" ]; then
            timeout -k 1 "${remaining}" wget -O "${tmp_out}" --tries=3 --timeout=20 --progress=bar:force:noscroll -U "${UA}" "${url}" && result=0
        else
            timeout -k 1 "${remaining}" wget -qO "${tmp_out}" --tries=3 --timeout=20 -U "${UA}" "${url}" 2>/dev/null && result=0
        fi
    fi
    if [ "$result" = 0 ]; then
        if [ "${out}" = "-" ]; then
            cat "${tmp_out}"
            result=$?
            rm -f "${tmp_out}"
            return "$result"
        fi
        if [ -s "${tmp_out}" ]; then
            mv -f "${tmp_out}" "${out}"
            return 0
        fi
    fi
    rm -f "${tmp_out}"
    return 1
}

# Candidate downloader: HEAD probes first (fast); when a CDN blocks or lies
# about HEAD (Akamai et al.), falls back to bounded real GET attempts.
# Optional PF_FETCH_DEADLINE (seconds) caps the TOTAL search, not each attempt:
# one slow transfer is still allowed up to fetch()'s per-attempt budget, but
# once the overall search exceeds the deadline no further GET starts, so a
# pathologically stalled host cannot hold the pre-ready boot for hours. When
# PF_FETCH_DEADLINE is unset/empty/non-numeric the behavior is exactly as before.
try_fetch_candidates() { # try_fetch_candidates <outfile> <url> [url...]
    local out="$1"; shift
    local u n=0
    local _start=${SECONDS}
    local _fetch_deadline="${PF_FETCH_DEADLINE:-}"
    for u in "$@"; do
        probe_url "${u}" || continue
        if [ -n "${_fetch_deadline}" ] && [[ "${_fetch_deadline}" =~ ^[0-9]+$ ]] \
            && [ $((SECONDS - _start)) -ge "${_fetch_deadline}" ]; then
            rm -f "${out}"; return 1
        fi
        if fetch "${u}" "${out}" && [ -s "${out}" ]; then printf '%s' "${u}"; return 0; fi
    done
    for u in "$@"; do
        n=$((n + 1)); [ ${n} -gt 4 ] && break
        if [ -n "${_fetch_deadline}" ] && [[ "${_fetch_deadline}" =~ ^[0-9]+$ ]] \
            && [ $((SECONDS - _start)) -ge "${_fetch_deadline}" ]; then
            rm -f "${out}"; return 1
        fi
        rm -f "${out}"
        if fetch "${u}" "${out}" && [ -s "${out}" ]; then printf '%s' "${u}"; return 0; fi
    done
    rm -f "${out}"
    return 1
}

# MariaDB bintar candidate URLs: archive.mariadb.org first (canonical), with
# mirror.math.princeton.edu as a per-version fallback, interleaved. Covers the
# resolved version then fallback patches .9 down to .0 in the same series.
pf_mariadb_urls() { # pf_mariadb_urls <resolved> <arch_alt> <arch_type>
    local resolved="$1" arch_alt="$2" arch_type="$3"
    local ad="bintar-linux-systemd-x86_64"
    [ "${arch_type}" = "arm64" ] && ad="bintar-linux-systemd-aarch64"
    local series="${resolved%.*}" p cand v
    local -a versions=("${resolved}")
    for p in 9 8 7 6 5 4 3 2 1 0; do
        cand="${series}.${p}"
        [ "${cand}" != "${resolved}" ] && versions+=("${cand}")
    done
    for v in "${versions[@]}"; do
        printf '%s\n' "https://archive.mariadb.org/mariadb-${v}/${ad}/mariadb-${v}-linux-systemd-${arch_alt}.tar.gz"
        printf '%s\n' "https://mirror.math.princeton.edu/pub/mariadb/mariadb-${v}/${ad}/mariadb-${v}-linux-systemd-${arch_alt}.tar.gz"
    done
}

# Some CDNs (Akamai-fronted hosts like cdn.mysql.com) reject tool-default
# user agents from datacenter IPs; present an honest client UA everywhere.
PF_CURL_UA="${PF_CURL_UA:-PotenFYR-Installer/1.0 (+https://github.com/PotenFYR-Studios/Database-Eggs)}"

probe_url() { curl -fsIL -A "${PF_CURL_UA}" --retry 1 --connect-timeout 5 --max-time 8 -o /dev/null "$1" 2>/dev/null; }

# shellcheck disable=SC2120
eofl_resolve() { # eofl_resolve <product> <prefix>
    local product="$1" prefix="${2:-}"
    local key="eofl-${product}-${prefix}"
    local cached
    cached=$(pf_cache_get "${key}" 21600 2>/dev/null || true)
    [ -n "${cached}" ] && { printf '%s' "${cached}"; return 0; }

    local cache_file="${PF_CACHE_DIR}/eofl-cache-${product}.json"
    if [ ! -s "${cache_file}" ]; then
        fetch "https://endoflife.date/api/${product}.json" "${cache_file}" || true
    fi
    [ -s "${cache_file}" ] || return 1

    local v=""
    if have jq; then
        if [ -n "${prefix}" ]; then
            v=$(jq -r --arg p "${prefix}" '[.[] | select(.cycle == $p or (.cycle | startswith($p + ".")))][0].latest // empty' "${cache_file}" 2>/dev/null)
        else
            v=$(jq -r '.[0].latest // empty' "${cache_file}" 2>/dev/null)
        fi
    else
        # jq-less fallback: pair up cycle/latest fields in document order
        v=$(paste \
            <(grep -oE '"cycle"[[:space:]]*:[[:space:]]*"[^"]*"' "${cache_file}" | sed -E 's/.*"([^"]*)"[[:space:]]*$/\1/') \
            <(grep -oE '"latest"[[:space:]]*:[[:space:]]*"[^"]*"' "${cache_file}" | sed -E 's/.*"([^"]*)"[[:space:]]*$/\1/') \
        | awk -F'\t' -v p="${prefix}" '
            NF<2 {next}
            p=="" && !done {print $2; done=1; exit}
            $1==p || index($1, p ".")==1 {print $2; exit}')
    fi
    [ -n "${v}" ] && pf_cache_put "${key}" "${v}"
    printf '%s' "${v}"
}

verify_checksum() { # verify_checksum <file> <sidecar_url>
    local f="$1" sidecar="$2"
    [ -z "${sidecar}" ] && return 0
    have sha256sum || return 0
    local expected actual
    expected=$(fetch "${sidecar}" - 2>/dev/null | awk '{print $1}' | head -n1)
    [ -z "${expected}" ] && return 0
    actual=$(sha256sum "${f}" 2>/dev/null | awk '{print $1}')
    if [ -n "${actual}" ] && [ "${actual}" = "${expected}" ]; then return 0; fi
    err "SHA256 verification FAILED for $(basename "${f}") (corrupt or tampered download)"
    return 1
}

disk_preflight_mb() { # disk_preflight_mb <mb> [dir] — warn and return 1 when less than <mb> free
    local need_mb="${1:-1024}" avail_kb
    avail_kb=$(df -Pk "${2:-${INSTALL_DIR}}" 2>/dev/null | awk 'NR==2{print $4}')
    if [ -n "${avail_kb}" ] && [ "${avail_kb}" -lt $((need_mb * 1024)) ]; then
        warn "Low disk: ${ENGINE} ${RESOLVED} wants ~${need_mb}MB; only $((avail_kb / 1024))MB free in ${2:-${INSTALL_DIR}}."
        return 1
    fi
    return 0
}

apt_try_install() {
    # Container isolation guarantee: system package installation ONLY happens
    # when the operator explicitly opts in via ALLOW_SYSTEM_APT=1 AND we run as root.
    [ "${ALLOW_SYSTEM_APT:-0}" = "1" ] || return 1
    if [ "${IS_ROOT}" = "1" ] && have apt-get; then
        DEBIAN_FRONTEND=noninteractive apt-get update -qq 2>/dev/null || true
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "$@" 2>/dev/null && return 0
    fi
    return 1
}

extract_libaio() { # bundle libaio.so.1 + libnuma.so.1 beside daemons that link them (MariaDB/MySQL bintars)
    local dest="$1"
    mkdir -p "${dest}"
    local arch_deb="${ARCH_DEB}"
    local u tmp_deb need=0

    [ -e "${dest}/libaio.so.1" ] || need=1
    if [ "${need}" = "1" ]; then
        for u in \
            "https://archive.ubuntu.com/ubuntu/pool/main/liba/libaio/libaio1_0.3.112-13build1_${arch_deb}.deb" \
            "https://deb.debian.org/debian/pool/main/liba/libaio/libaio1_0.3.112-13build1_${arch_deb}.deb"; do
            tmp_deb=$(stage_file)
            if fetch "${u}" "${tmp_deb}" && dpkg-deb -x "${tmp_deb}" "${dest}/.lx" 2>/dev/null; then
                find "${dest}/.lx" -name 'libaio.so*' -exec cp -a {} "${dest}/" \; 2>/dev/null || true
                rm -rf "${dest}/.lx" "${tmp_deb}"
                [ -e "${dest}/libaio.so.1" ] && break
            fi
            rm -f "${tmp_deb}"
        done
    fi
    [ -e "${dest}/libaio.so.1" ] || warn "Could not bundle libaio.so.1."

    [ -e "${dest}/libnuma.so.1" ] && return 0
    for u in \
        "https://archive.ubuntu.com/ubuntu/pool/main/n/numactl/libnuma1_2.0.14-3ubuntu2_${arch_deb}.deb" \
        "https://archive.ubuntu.com/ubuntu/pool/main/n/numactl/libnuma1_2.0.18-1_${arch_deb}.deb"; do
        tmp_deb=$(stage_file)
        if fetch "${u}" "${tmp_deb}" && dpkg-deb -x "${tmp_deb}" "${dest}/.nx" 2>/dev/null; then
            find "${dest}/.nx" -name 'libnuma.so*' -exec cp -a {} "${dest}/" \; 2>/dev/null || true
            rm -rf "${dest}/.nx" "${tmp_deb}"
            [ -e "${dest}/libnuma.so.1" ] && break
        fi
        rm -f "${tmp_deb}"
    done
    return 0
}

# Enforce executable bit + non-empty payload on every installed single binary.
# Fixes rare Permission-denied exec failures regardless of umask/mount quirks.
seal_binary() { # seal_binary <path>
    local f="$1"
    [ -f "${f}" ] || { warn "seal_binary: ${f} missing."; return 1; }
    [ -s "${f}" ] || { warn "seal_binary: ${f} is empty."; return 1; }
    chmod 755 "${f}" 2>/dev/null || true
    chmod +x "${f}" 2>/dev/null || true
    if [ ! -x "${f}" ]; then
        err "Binary not executable after chmod: ${f}"
        ls -la "$(dirname "${f}")" >&2 2>/dev/null | tail -n 5
        return 1
    fi
    return 0
}

ensure_java() { # Temurin JRE 17 for Java-hosted engines (Neo4j, Cassandra, Solr, OrientDB...)
    if have java && java -version 2>&1 | grep -qE 'version "(17|18|19|20|21|22)'; then
        export JAVA_HOME="${JAVA_HOME:-$(dirname "$(dirname "$(command -v java)")")}"
        return 0
    fi
    local jdir="${SERVER_DIR:-${HOME}}/.runtimes/jdk17"
    if [ -x "${jdir}/bin/java" ]; then
        export JAVA_HOME="${jdir}"; export PATH="${jdir}/bin:${PATH}"
        ok "Reusing bundled JRE 17."
        return 0
    fi
    log "Installing Temurin JRE 17 (${ENGINE} requirement)..."
    local jarch="x64"; [ "${ARCH_TYPE}" = "arm64" ] && jarch="aarch64"
    mkdir -p "${jdir}"
    local tmp_tar; tmp_tar=$(stage_file)
    if fetch "https://api.adoptium.net/v3/binary/latest/17/ga/linux/${jarch}/jre/hotspot/normal/eclipse?project=jdk" "${tmp_tar}" \
       && tar -xzf "${tmp_tar}" -C "${jdir}" --strip-components=1 2>/dev/null; then
        rm -f "${tmp_tar}"
        export JAVA_HOME="${jdir}"; export PATH="${jdir}/bin:${PATH}"
        ok "JRE 17 installed."
        return 0
    fi
    rm -f "${tmp_tar}"
    warn "Automatic JRE installation failed; ${ENGINE} may require manual Java 17+."
    return 1
}

stamp_dir="${INSTALL_DIR}/.versions"
stamp_ok()      { printf '%s|%s|%s' "${RESOLVED:-${VERSION}}" "${ARCH_TYPE}" "$(date -u +%s)" > "${stamp_dir}/${ENGINE}" 2>/dev/null || true; }
stamp_matches() { [ -f "${stamp_dir}/${ENGINE}" ] && grep -q "^${RESOLVED:-${VERSION}}|" "${stamp_dir}/${ENGINE}" 2>/dev/null; }

mark_engine_ready() {
    # Successful provisioning clears any prior system-fallback substitution
    rm -f "${stamp_dir}/${ENGINE}-system-fallback" 2>/dev/null || true
    if [ "${PF_PKG_FALLBACK:-0}" = "1" ]; then
        printf '%s\n' "${RESOLVED}" > "${stamp_dir}/${ENGINE}-pkg-fallback" 2>/dev/null || true
    else
        rm -f "${stamp_dir}/${ENGINE}-pkg-fallback" 2>/dev/null || true
    fi
    stamp_ok
    ok "Engine '${ENGINE}' ${RESOLVED} ready (${INSTALL_DIR})"
}

# Lightweight mode: strip docs/tests/benchmarks/static archives after extraction
# (saves 30-60% disk per engine without affecting runtime binaries)
prune_extracted() {
    local root="${1:-}"
    [ -z "${root}" ] || [ ! -d "${root}" ] && return 0
    local p
    for p in \
        mysql-test sql-bench share/doc man docs benchmark \
        lib/*.a lib64/*.a \
        modules/x-pack/sql/driver; do
        rm -rf "${root:?}"/"${p}" 2>/dev/null || true
    done
    find "${root}" -name '*.a' -type f -delete 2>/dev/null || true
    find "${root}" -name '*.pdb' -type f -delete 2>/dev/null || true
    return 0
}

# Major of a dotted version string ('8.10.1' -> 8; garbage -> empty).
pf_ver_major() {
    printf '%s' "$1" | grep -oE '^[0-9]+' || true
}

system_version_satisfies() { # system_version_satisfies <binary> <wanted_version>
    local bin="$1" want="$2"
    [ -n "${want}" ] || return 1
    command -v "${bin}" >/dev/null 2>&1 || return 1
    local got
    got="$("${bin}" --version 2>/dev/null | grep -oE '[0-9]+(\.[0-9]+){0,2}' | head -n1)"
    [ -n "${got}" ] || return 1
    # 'latest'/'default' is satisfied when an ALREADY-RUNNABLE binary serves
    # the same series or newer than what upstream currently advertises: on a
    # plain unprivileged panel container we cannot compile, and serving
    # redis-stable from the image (e.g. 8.2) is strictly better than loudly
    # substituting an OLDER distro package while claiming to pursue 'latest'.
    case "${want}" in
        latest|default|stable|"")
            pf_ver_major "${got}" 2>/dev/null | grep -qE '^[0-9]+$' || return 1
            [ "$(pf_ver_major "${got}")" -ge 6 ] || return 1
            return 0
            ;;
    esac
    # Series pins ("8.4") must match major AND minor; plain major pins ("18")
    # match on the major only.
    case "${want}" in
        [0-9]*.[0-9]*)
            [ "${got%.*}" = "${want}" ] || [ "${got}" = "${want}" ]
            ;;
        [0-9]*)
            [ "${got%%.*}" = "${want%%.*}" ]
            ;;
        *)
            return 1
            ;;
    esac
}

# Version of a binary we previously provisioned into INSTALL_DIR (empty if the
# binary is missing or won't report a version).
installed_binary_version() { # installed_binary_version <binary_path>
    local b="$1"
    [ -x "${b}" ] || return 1
    "${b}" --version 2>/dev/null | grep -oE '[0-9]+(\.[0-9]+)+' | head -n1
}

# True when a provisioned binary already serves the requested version series.
# A version switch (7.4 -> 8.2) must NEVER silently reuse the old binary.
provisioned_series_matches() { # provisioned_series_matches <bin_path> <resolved>
    local got want="$2"
    got="$(installed_binary_version "$1" 2>/dev/null || true)"
    [ -n "${got}" ] || return 1
    case "${want}" in
        [0-9]*.[0-9]*) [ "${got%.*}" = "${want}" ] || [ "${got}" = "${want}" ] ;;
        [0-9]*)        [ "${got%%.*}" = "${want%%.*}" ] ;;
        *)             return 1 ;;
    esac
}

# Version-aware reuse for single-binary engines (meilisearch, qdrant, ...):
# when a DIFFERENT version is requested, drop the old binary so the engine
# case below re-provisions. Binaries whose version is not parseable (e.g.
# MinIO release-tag strings) are always kept.
ensure_single_binary_version() { # ensure_single_binary_version <binary_name>
    local b="${INSTALL_DIR}/$1" got
    [ -x "${b}" ] || return 0
    case "${RESOLVED:-latest}" in ""|latest|default) return 0 ;; esac
    got="$(installed_binary_version "${b}" 2>/dev/null || true)"
    [ -n "${got}" ] || return 0
    if provisioned_series_matches "${b}" "${RESOLVED}"; then
        log "$1 ${got} already provisioned (matches '${RESOLVED}')."
        return 0
    fi
    warn "Existing $1 ${got} does not match requested '${RESOLVED}' - re-provisioning."
    rm -f "${b}" 2>/dev/null || true
    return 0
}

# -----------------------------------------------------------------------------
# Version Resolution: 'latest' | major ('18') | series ('8.4') | full ('8.4.5') | URL
# -----------------------------------------------------------------------------
resolve_version() {
    validate_version_input
    case "${VERSION}" in https://*|http://*) RESOLVED="${VERSION}"; return 0 ;; esac
    local req="${VERSION:-latest}"
    req=$(echo "${req}" | tr '[:upper:]' '[:lower:]')

    # Release channels: stable == latest stable; beta/alpha/nightly/snapshot
    # resolve to the newest prerelease when available, else fall back to stable.
    if [ "${req}" = "beta" ] || [ "${req}" = "alpha" ] || [ "${req}" = "nightly" ] || [ "${req}" = "snapshot" ] || [ "${req}" = "edge" ] || [ "${req}" = "dev" ]; then
        local pre_tag=""
        case "${ENGINE}" in
            postgresql)                pre_tag=$(gh_latest_tag "theseus-rs/postgresql-binaries" 1) ;;
            pocketbase)                pre_tag=$(gh_latest_tag "pocketbase/pocketbase" 1); v=${pre_tag#v} ;;
            surrealdb|surreal)         pre_tag=$(gh_latest_tag "surrealdb/surrealdb" 1) ;;
            meilisearch)               pre_tag=$(gh_latest_tag "getmeili/meilisearch" 1) ;;
            qdrant)                    pre_tag=$(gh_latest_tag "qdrant/qdrant" 1) ;;
            typesense)                 pre_tag=$(gh_latest_tag "typesense/typesense" 1); v=${pre_tag#v} ;;
            ferretdb)                  pre_tag=$(gh_latest_tag "FerretDB/FerretDB" 1); v=${pre_tag#v} ;;
            dragonfly)                 pre_tag=$(gh_latest_tag "dragonflydb/dragonfly" 1); v=${pre_tag#v} ;;
            valkey)                    pre_tag=$(gh_latest_tag "valkey-io/valkey" 1); v=${pre_tag#v} ;;
        esac
        # Normalize to bare version where handlers expect it
        if [ -n "${pre_tag}" ]; then
            case "${ENGINE}" in
                pocketbase|typesense|ferretdb|dragonfly|valkey) RESOLVED="${v:-${pre_tag#v}}" ;;
                *) RESOLVED="${pre_tag#v}" ;;
            esac
            log "'${req}' channel resolved for ${ENGINE} -> ${RESOLVED}"
            return 0
        fi
        warn "No '${req}' prerelease published for ${ENGINE}; falling back to stable."
        req="latest"
    fi

    if [ "${req}" = "stable" ]; then
        req="latest"
    fi

    if [ "${req}" = "latest" ] || [ "${req}" = "default" ]; then
        local v=""
        case "${ENGINE}" in
            postgresql)                v=$(gh_latest_tag "theseus-rs/postgresql-binaries"); [ -z "${v}" ] && v=$(eofl_resolve "postgresql" "") ;;
            mariadb)                   v=$(eofl_resolve "mariadb" ""); [ -z "${v}" ] && { v=$(gh_latest_tag "MariaDB/server"); v=${v#mariadb-}; } ;;
            mysql)                     v=$(eofl_resolve "mysql" "") ;;
            mongodb)                   v=$(eofl_resolve "mongodb" ""); [ -z "${v}" ] && { v=$(gh_latest_tag "mongodb/mongodb"); v=${v#v}; } ;;
            redis)                     v=$(eofl_resolve "redis" ""); [ -z "${v}" ] && { v=$(gh_latest_tag "redis/redis"); v=${v#v}; } ;;
            valkey)                    v=$(eofl_resolve "valkey" ""); [ -z "${v}" ] && { v=$(gh_latest_tag "valkey-io/valkey"); v=${v#v}; } ;;
            memcached)                 v=$(eofl_resolve "memcached" "") ;;
            dragonfly)                 v=$(gh_latest_tag "dragonflydb/dragonfly"); v=${v#v} ;;
            keydb)                     v=$(gh_latest_tag "EQ-Alpha/KeyDB"); v=${v#v} ;;
            ferretdb)                  v=$(gh_latest_tag "FerretDB/FerretDB"); v=${v#v} ;;
            cockroachdb|cockroach)     v=$(eofl_resolve "cockroachdb" "") ;;
            yugabytedb|yugabyte)       v=$(gh_latest_tag "yugabyte/yugabyte-db"); v=${v#v} ;;
            tidb)                      v=$(eofl_resolve "tidb" ""); [ -z "${v}" ] && { v=$(gh_latest_tag "pingcap/tidb"); v=${v#v}; } ;;
            dolt)                      v=$(gh_latest_tag "dolthub/dolt"); v=${v#v} ;;
            etcd)                      v=$(gh_latest_tag "etcd-io/etcd"); v=${v#v} ;;
            nats)                      v=$(gh_latest_tag "nats-io/nats-server"); v=${v#v} ;;
            immudb)                    v=$(gh_latest_tag "codenotary/immudb"); v=${v#v} ;;
            aerospike)                 v=$(eofl_resolve "aerospike" "") ;;
            cassandra)                 v=$(eofl_resolve "cassandra" "") ;;
            arangodb)                  v=$(gh_latest_tag "arangodb/arangodb"); v=${v#v} ;;
            orientdb)                  v=$(gh_latest_tag "orientechnologies/orientdb"); v=${v#v} ;;
            ravendb)                   v=$(gh_latest_tag "ravendb/ravendb"); v=${v#v} ;;
            dgraph)                    v=$(gh_latest_tag "dgraph-io/dgraph"); v=${v#v} ;;
            neo4j)                     v=$(eofl_resolve "neo4j" "") ;;
            couchdb)                   v=$(eofl_resolve "couchdb" "") ;;
            influxdb)                  v=$(eofl_resolve "influxdb" "") ;;
            clickhouse)                v=$(eofl_resolve "clickhouse" "") ;;
            victoriametrics)           v=$(gh_latest_tag "VictoriaMetrics/VictoriaMetrics"); v=${v#v} ;;
            elasticsearch)             v=$(eofl_resolve "elasticsearch" "") ;;
            opensearch)                v=$(eofl_resolve "opensearch" "") ;;
            solr)                      v=$(eofl_resolve "solr" "") ;;
            manticoresearch|manticore) v=$(gh_latest_tag "manticoresoftware/manticoresearch"); v=${v#v} ;;
            milvus)                    v=$(gh_latest_tag "milvus-io/milvus"); v=${v#v} ;;
            weaviate)                  v=$(gh_latest_tag "weaviate-io/weaviate"); v=${v#v} ;;
            quickwit)                  v=$(gh_latest_tag "quickwit-oss/quickwit"); v=${v#v} ;;
            questdb)                   v=$(gh_latest_tag "questdb/questdb"); v=${v#v} ;;
            seaweedfs|weed)            v=$(gh_latest_tag "seaweedfs/seaweedfs"); v=${v#v} ;;
            garage)                    v=$(gh_latest_tag "dxflrs/garage"); v=${v#v} ;;
            libsql|sqld)               v=$(gh_latest_tag "tursodatabase/libsql"); v=${v#v} ;;
            surrealdb)                 v=$(gh_latest_tag "surrealdb/surrealdb") ;;
            pocketbase)                v=$(gh_latest_tag "pocketbase/pocketbase"); v=${v#v} ;;
            minio)
                # GitHub source releases need not have public binaries. Resolve
                # only the release advertised by this architecture's CDN checksum.
                v=$(fetch "https://dl.min.io/server/minio/release/linux-${ARCH_TYPE}/minio.sha256sum" - | \
                    sed -nE 's/^[[:xdigit:]]{64}[[:space:]]+\*?minio\.(RELEASE\.[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}Z)[[:space:]]*$/\1/p' | head -n1)
                ;;
            meilisearch)               v=$(gh_latest_tag "getmeili/meilisearch") ;;
            qdrant)                    v=$(gh_latest_tag "qdrant/qdrant") ;;
            typesense)                 v=$(gh_latest_tag "typesense/typesense"); v=${v#v} ;;
            rethinkdb)                 v=$(gh_latest_tag "rethinkdb/rethinkdb"); v=${v#v} ;;
        esac
        if [ -n "${v}" ]; then
            RESOLVED="${v}"
            log "'latest' resolved for ${ENGINE} -> ${RESOLVED}"
        else
            RESOLVED="latest"
            warn "Upstream version lookup failed for '${ENGINE}'; using best-available strategy."
        fi
        return 0
    fi

    # Series/major expansion via endoflife.date (newest patch of that cycle)
    if [[ "${req}" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
        local product="" v=""
        case "${ENGINE}" in
            postgresql) product="postgresql" ;; mariadb) product="mariadb" ;;
            mysql) product="mysql" ;;         mongodb) product="mongodb" ;;
            redis) product="redis" ;;         valkey) product="valkey" ;;
            memcached) product="memcached" ;; cassandra) product="cassandra" ;;
            clickhouse) product="clickhouse" ;; cockroachdb|cockroach) product="cockroachdb" ;;
            neo4j) product="neo4j" ;;         influxdb) product="influxdb" ;;
            elasticsearch) product="elasticsearch" ;; opensearch) product="opensearch" ;;
            solr) product="solr" ;;           couchdb) product="couchdb" ;;
            tidb) product="tidb" ;;           aerospike) product="aerospike" ;;
        esac
        if [ -n "${product}" ]; then
            v=$(eofl_resolve "${product}" "${req}")
            if [ -n "${v}" ]; then
                RESOLVED="${v}"
                log "Series '${req}' -> newest patch ${RESOLVED}"
                return 0
            fi
        fi
    fi

    RESOLVED="${req}"
    pf_warn_unpublished_major "${req}"
    return 0
}
resolve_version

# Resolution-only mode (tests / users checking a pin): resolve and report the
# concrete version without downloading anything.
if [ "${PF_RESOLVE_ONLY:-0}" = "1" ]; then
    printf '%s\n' "${RESOLVED}"
    exit 0
fi

if [ "${PF_INSTALLER_DEBUG:-0}" = "1" ]; then
    set -x
fi

if [ "${SKIP_VERSION_INSTALL:-0}" = "1" ]; then
    warn "SKIP_VERSION_INSTALL=1 detected. Using container-provided binaries only."
    stamp_ok
    exit 0
fi

# -----------------------------------------------------------------------------
# Custom URL passthrough
# -----------------------------------------------------------------------------
if [[ "${RESOLVED}" =~ ^https?:// ]] || [[ -n "${CUSTOM_DOWNLOAD_URL:-}" && "${ENGINE}" = "custom" ]]; then
    DL_URL="${CUSTOM_DOWNLOAD_URL:-${RESOLVED}}"
    log "Downloading custom binary/package: ${DL_URL}"
    filename=$(basename "${DL_URL}" | sed 's/[?].*//')
    tmp_dl=$(stage_file)
    if fetch "${DL_URL}" "${tmp_dl}"; then
        case "${filename}" in
            *.tar.gz|*.tgz) tar -xzf "${tmp_dl}" -C "${INSTALL_DIR}/" ;;
            *.tar.xz)       tar -xJf "${tmp_dl}" -C "${INSTALL_DIR}/" ;;
            *.tar.bz2)      tar -xjf "${tmp_dl}" -C "${INSTALL_DIR}/" ;;
            *.zip)          unzip -q -o "${tmp_dl}" -d "${INSTALL_DIR}/" ;;
            *) cp -f "${tmp_dl}" "${INSTALL_DIR}/${CUSTOM_BINARY_NAME:-${filename}}" ;;
        esac
        rm -f "${tmp_dl}"
        find "${INSTALL_DIR}" -maxdepth 2 -type f -exec chmod +x {} + 2>/dev/null || true
        ok "Custom binary installed into ${INSTALL_DIR}"
    else
        warn "Download failed: ${DL_URL}"
    fi
    exit 0
fi

# -----------------------------------------------------------------------------
# PostgreSQL 13-18+: standalone gnu builds (theseus-rs) + PGDG apt fallback
# -----------------------------------------------------------------------------
# theseus-rs bintars ship their own libstdc++/libgcc_s built against newer glibc
# (e.g. GLIBC_2.36 for PG 18.6) than some hosts provide (Ubuntu 22.04 = 2.35).
# Those bundled copies make initdb/postgres fail to load. Drop any bundled libc++
# runtime whose glibc requirement exceeds the host's so the host copy is used.
prune_incompatible_bundled_libs() { # prune_incompatible_bundled_libs <lib_dir>
    local dir="$1" host need lib
    host=$(getconf GNU_LIBC_VERSION 2>/dev/null | awk '{print $2}')
    [ -n "${host}" ] || return 0
    for lib in "${dir}/libstdc++.so.6" "${dir}/libgcc_s.so.1"; do
        [ -e "${lib}" ] || continue
        need=$(grep -aoE 'GLIBC_2\.[0-9]+' "${lib}" | sed 's/GLIBC_//' | sort -uV | tail -n1)
        [ -n "${need}" ] || continue
        if [ "$(printf '%s\n%s\n' "${need}" "${host}" | sort -V | tail -n1)" != "${host}" ]; then
            warn "Bundled $(basename "${lib}") needs glibc ${need} (host has ${host}) - using host copy."
            rm -f "${lib}"
        fi
    done
    return 0
}

# Prebuilt single binaries can link a newer glibc than the host provides
# (meilisearch >= v1.58 needs GLIBC_2.39; Ubuntu 22.04 has 2.35).
glibc_need() { # glibc_need <file|->  -> highest GLIBC_2.x the ELF requires
    grep -aoE 'GLIBC_2\.[0-9]+' "${1:--}" 2>/dev/null | sed 's/GLIBC_//' | sort -uV | tail -n1
}
glibc_too_new() { # glibc_too_new <needed_version>  -> 0 when the host's glibc is older
    local host need="$1"
    host=$(getconf GNU_LIBC_VERSION 2>/dev/null | awk '{print $2}')
    [ -n "${host}" ] && [ -n "${need}" ] || return 1
    [ "$(printf '%s\n%s\n' "${need}" "${host}" | sort -V | tail -n1)" != "${host}" ]
}

install_postgresql() {
    local want_major=""
    [ "${RESOLVED}" != "latest" ] && want_major="${RESOLVED%%.*}"

    if [ -n "${want_major}" ] && [ -x "/usr/lib/postgresql/${want_major}/bin/postgres" ]; then
        log "PostgreSQL ${want_major} present in system paths."
        echo "/usr/lib/postgresql/${want_major}/bin" > "${INSTALL_DIR}/.versions/postgresql-path"
        local b
        for b in "/usr/lib/postgresql/${want_major}/bin/"*; do
            [ -f "${b}" ] && ln -sf "${b}" "${INSTALL_DIR}/$(basename "${b}")" 2>/dev/null || true
        done
        return 0
    fi

    local tag=""
    tag=$(gh_latest_tag "theseus-rs/postgresql-binaries")
    if [ -n "${want_major}" ]; then
        if [ -z "${tag}" ] || ! [[ "${tag}" =~ ^${want_major}\. ]]; then
            # Major-specific lookup (works with or without jq; newest first)
            tag=$(fetch "https://api.github.com/repos/theseus-rs/postgresql-binaries/releases?per_page=100" - 2>/dev/null | \
                  _json_list_tags | grep -E "^${want_major}\." | head -n1)
        fi
        # Endoflife fallback for the newest patch of the requested series
        if [ -z "${tag}" ]; then
            local series_latest
            series_latest=$(eofl_resolve "postgresql" "${want_major}" 2>/dev/null || true)
            if [ -n "${series_latest}" ] && [[ "${series_latest}" =~ ^${want_major}\. ]]; then
                tag="${series_latest}"
            fi
        fi
    fi
    if [ -z "${tag}" ]; then
        # No matching upstream build (rate limits, network, or nonexistent
        # major): serve the container-provided PostgreSQL loudly instead of
        # hard-failing the boot; the launcher's strict verifier announces the
        # substitution. Invalid version pins still surface clearly.
        fallback_to_system "No PostgreSQL build located matching '${RESOLVED}' (upstream lookup failed)."
    fi

    local dest="${INSTALL_DIR}/pg-${tag%%.*}"
    if [ -x "${dest}/bin/postgres" ] && "${dest}/bin/postgres" --version 2>/dev/null | grep -qE " ${tag%%.*}[. ]"; then
        log "Standalone PostgreSQL ${tag%%.*}.x already installed."
        # Idempotent: ensure extension/runtime libs exist even for installs
        # provisioned before bundling was introduced (uuid-ossp needs
        # libossp-uuid.so.16 at CREATE EXTENSION time).
        prune_incompatible_bundled_libs "${dest}/lib"
        bundle_pg_runtime_libs "${dest}/lib-extra"
        ensure_pgvector "${dest}" "${tag%%.*}"
        local b
        for b in "${dest}/bin/"*; do
            [ -f "${b}" ] && ln -sf "${b}" "${INSTALL_DIR}/$(basename "${b}")" 2>/dev/null || true
        done
        mkdir -p "${INSTALL_DIR}/lib-extra" 2>/dev/null || true
        if [ -d "${dest}/lib-extra" ]; then
            for b in "${dest}/lib-extra/"*; do
                [ -e "${b}" ] && ln -sf "${b}" "${INSTALL_DIR}/lib-extra/$(basename "${b}")" 2>/dev/null || true
            done
        fi
        return 0
    fi

    disk_preflight_mb 400 || fail "Insufficient disk space in ${INSTALL_DIR}: needs ~400 MB free."
    log "Installing standalone PostgreSQL ${tag}..."
    # Match libc family (musl hosts get musl builds); cross-fallback probe
    local pg_target="${ARCH_GNU}"
    if [ "${PF_LIBC:-gnu}" = "musl" ] && [ -n "${ARCH_MUSL:-}" ]; then
        pg_target="${ARCH_MUSL}"
    fi
    local url="https://github.com/theseus-rs/postgresql-binaries/releases/download/${tag}/postgresql-${tag}-${pg_target}.tar.gz"
    if ! probe_url "${url}"; then
        if [ "${pg_target}" = "${ARCH_GNU}" ] && [ -n "${ARCH_MUSL:-}" ]; then
            pg_target="${ARCH_MUSL}"
        else
            pg_target="${ARCH_GNU}"
        fi
        url="https://github.com/theseus-rs/postgresql-binaries/releases/download/${tag}/postgresql-${tag}-${pg_target}.tar.gz"
        probe_url "${url}" || no_arch_build_fallback
    fi
    local tmp_tar; tmp_tar=$(stage_file)
    if ! fetch "${url}" "${tmp_tar}"; then
        rm -f "${tmp_tar}"
        # Opt-in root fallback only (default: fully isolated container installs)
        if [ "${ALLOW_SYSTEM_APT:-0}" = "1" ] && [ "${IS_ROOT}" = "1" ] && have apt-get && [ -n "${want_major}" ]; then
            log "Falling back to PGDG apt repository (PostgreSQL ${want_major})..."
            apt-get install -y -qq curl ca-certificates gnupg lsb-release 2>/dev/null || true
            local coden
            coden=$(. /etc/os-release 2>/dev/null; printf '%s' "${VERSION_CODENAME:-jammy}")
            fetch "https://www.postgresql.org/media/keys/ACCC4CF8.asc" - | gpg --dearmor > /usr/share/keyrings/pgdg.gpg 2>/dev/null || true
            printf 'deb [signed-by=/usr/share/keyrings/pgdg.gpg] http://apt.postgresql.org/pub/repos/apt %s-pgdg main\n' "${coden}" > /etc/apt/sources.list.d/pgdg.list 2>/dev/null || true
            apt-get update -qq 2>/dev/null || true
            apt-get install -y -qq "postgresql-${want_major}" "postgresql-client-${want_major}" 2>/dev/null && {
                ensure_pgvector "/usr/lib/postgresql/${want_major}" "${want_major}"
                return 0
            }
        fi
        pf_suggest_versions "${RESOLVED}"
        fail "PostgreSQL ${RESOLVED} installation failed (download + fallback exhausted)."
    fi
    verify_checksum "${tmp_tar}" "${url}.sha256" || { rm -f "${tmp_tar}"; fail "Checksum mismatch for PostgreSQL archive."; }
    mkdir -p "${dest}"
    tar -xzf "${tmp_tar}" -C "${dest}" --strip-components=1 2>/dev/null || tar -xzf "${tmp_tar}" -C "${dest}"
    rm -f "${tmp_tar}"
    chmod +x "${dest}/bin/"* 2>/dev/null || true
    prune_incompatible_bundled_libs "${dest}/lib"
    bundle_pg_runtime_libs "${dest}/lib-extra"
    if [ -e "${dest}/lib-extra/libxml2.so.2" ]; then
        export LD_LIBRARY_PATH="${dest}/lib-extra:${LD_LIBRARY_PATH:-}"
        log "Bundled PostgreSQL runtime libraries (libxml2/icu)."
    fi
    LD_LIBRARY_PATH="${dest}/lib-extra:${LD_LIBRARY_PATH:-}" \
        "${dest}/bin/postgres" --version >/dev/null 2>&1 || fail "Installed PostgreSQL binary failed self-check."
    local b
    for b in "${dest}/bin/"*; do
        [ -f "${b}" ] && ln -sf "${b}" "${INSTALL_DIR}/$(basename "${b}")" 2>/dev/null || true
    done
    mkdir -p "${INSTALL_DIR}/lib-extra" 2>/dev/null || true
    if [ -d "${dest}/lib-extra" ]; then
        for b in "${dest}/lib-extra/"*; do
            [ -e "${b}" ] && ln -sf "${b}" "${INSTALL_DIR}/lib-extra/$(basename "${b}")" 2>/dev/null || true
        done
    fi
    ensure_pgvector "${dest}" "${tag%%.*}"
    return 0
}

# -----------------------------------------------------------------------------
# pgvector (postgresql-<major>-pgvector from PGDG) - optional, default ON
# -----------------------------------------------------------------------------
# Extracts the PGDG pgvector .deb into the PostgreSQL tree so CREATE EXTENSION
# vector works with zero compilation. PGDG builds are self-contained (libc6
# only), matching the theseus-rs binaries' glibc baseline. Handles both
# layouts: standalone (lib/ + share/extension/) and apt-style
# (lib/postgresql/ + share/postgresql/extension/). Enable/disable with
# PG_ENABLE_PGVECTOR (default 1); every failure is non-fatal - PostgreSQL
# simply serves without vector support.
ensure_pgvector() { # ensure_pgvector <pg_dest> <pg_major>
    [ "${PG_ENABLE_PGVECTOR:-1}" = "1" ] || { log "pgvector disabled (PG_ENABLE_PGVECTOR=0)."; return 0; }
    local pg_dest="$1" pg_major="$2"
    [ -n "${pg_dest}" ] && [ -n "${pg_major}" ] || return 0
    # Target dirs per layout (standalone first: the theseus-rs default)
    local lib_dir sql_dir
    if [ -d "${pg_dest}/share/extension" ]; then
        lib_dir="${pg_dest}/lib"; sql_dir="${pg_dest}/share/extension"
    elif [ -d "${pg_dest}/share/postgresql/extension" ] || [ -d "${pg_dest}/lib/postgresql" ]; then
        lib_dir="${pg_dest}/lib/postgresql"; sql_dir="${pg_dest}/share/postgresql/extension"
    else
        warn "pgvector: unrecognized PostgreSQL layout at ${pg_dest} - skipped."
        return 0
    fi
    if [ -e "${lib_dir}/vector.so" ] && ls "${sql_dir}"/vector--*.sql >/dev/null 2>&1; then
        log "pgvector already present for PostgreSQL ${pg_major}."
        return 0
    fi
    have dpkg-deb || { warn "pgvector: dpkg-deb unavailable - skipped."; return 0; }
    local arch_deb base lookup dpath tmp_deb
    case "${ARCH_TYPE}" in
        amd64) arch_deb="amd64" ;;
        arm64) arch_deb="arm64" ;;
        *)
            # PGDG ships no armhf/pgvector; keep it honest instead of
            # cross-extracting an amd64 .so onto another architecture.
            warn "pgvector: PGDG ships no build for ${ARCH_TYPE} - skipped."
            return 0
            ;;
    esac
    local coden
    coden=$(. /etc/os-release 2>/dev/null; printf '%s' "${VERSION_CODENAME:-}")
    [ -n "${coden}" ] || coden="jammy"
    base="https://apt.postgresql.org/pub/repos/apt"
    # Line-scanning matcher (proven against mawk/gawk: the RS="" paragraph
    # regex silently misses records on some awk builds); newest record wins.
    lookup=$(fetch "${base}/dists/${coden}-pgdg/main/binary-${arch_deb}/Packages.gz" - 2>/dev/null | gzip -dc 2>/dev/null \
        | awk -v pkg="postgresql-${pg_major}-pgvector" 'function flush(){if(p==pkg && f!=""){print v "	" f} p="";v="";f=""} /^Package: /{flush(); p=substr($0,10); next} /^Version: /{v=substr($0,10); next} /^Filename: /{f=substr($0,11); next} END{flush()}' | head -n1)
    [ -n "${lookup%%$'	'*}" ] || { warn "pgvector: no PGDG package for PostgreSQL ${pg_major} (${coden}/${arch_deb}) - skipped."; return 0; }
    dpath="${lookup#*$'	'}"
    tmp_deb=$(stage_file 2>/dev/null) || return 0
    if fetch "${base}/${dpath}" "${tmp_deb}" && dpkg-deb -x "${tmp_deb}" "${pg_dest}/.pgv.$$" 2>/dev/null; then
        local xdir="${pg_dest}/.pgv.$$"
        mkdir -p "${lib_dir}" "${sql_dir}"
        cp -a "${xdir}"/usr/lib/postgresql/"${pg_major}"/lib/vector.* "${lib_dir}/" 2>/dev/null || true
        cp -a "${xdir}"/usr/share/postgresql/"${pg_major}"/extension/vector* "${sql_dir}/" 2>/dev/null || true
        rm -rf "${xdir}" "${tmp_deb}"
        if [ -e "${lib_dir}/vector.so" ] && ls "${sql_dir}"/vector--*.sql >/dev/null 2>&1; then
            ok "pgvector provisioned for PostgreSQL ${pg_major} (CREATE EXTENSION vector)."
            return 0
        fi
        warn "pgvector package extracted but files incomplete - removed."
        rm -f "${lib_dir}"/vector* "${sql_dir}"/vector*
        return 0
    fi
    rm -rf "${pg_dest}/.pgv.$$" "${tmp_deb}"
    warn "pgvector download failed - PostgreSQL will serve without vector support."
    return 0
}

# -----------------------------------------------------------------------------
# MariaDB: official bintar builds (archive.mariadb.org)
# -----------------------------------------------------------------------------
install_mariadb() {
    local base="${SERVER_DIR:-$(pwd)}/opt/mariadb"
    # Version-aware reuse: a MariaDB provisioned for a DIFFERENT series must
    # never silently serve a new request (version switches re-provision).
    if [ -x "${base}/bin/mariadbd" ]; then
        if provisioned_series_matches "${base}/bin/mariadbd" "${RESOLVED}"; then
            log "MariaDB $(installed_binary_version "${base}/bin/mariadbd") already installed (matches '${RESOLVED}')."
            return 0
        fi
        warn "Existing MariaDB $(installed_binary_version "${base}/bin/mariadbd") does not match requested '${RESOLVED}' - re-provisioning."
    fi

    # Official bintars link glibc: musl hosts (Alpine) use the system engine
    if [ "${PF_LIBC:-gnu}" = "musl" ]; then
        no_arch_build_fallback
    fi

    # Lightweight path: system binary already provides the requested series
    if system_version_satisfies mariadbd "${RESOLVED}"; then
        log "System mariadbd matches requested series (${RESOLVED}); skipping download."
        return 0
    fi

    if ! [[ "${RESOLVED}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        err "MariaDB requires a concrete x.y.z version (resolver produced '${RESOLVED}')."
        err "Set DB_VERSION to e.g. 11.4, 11.8, latest, or a full x.y.z."
        return 1
    fi

    local urls=() v
    mapfile -t urls < <(pf_mariadb_urls "${RESOLVED}" "${ARCH_ALT}" "${ARCH_TYPE}")

    # MariaDB bintars are hundreds of MB; the default 300s fetch budget needs
    # >=1.2 MB/s sustained and stalls slow hosts. Widen only this real transfer
    # (still bounded); the fast HEAD probe stage is unaffected.
    # PF_FETCH_DEADLINE caps the TOTAL search across all 20 candidates: a single
    # transfer may use the whole per-attempt budget above, but a stalled host
    # cannot hold the pre-ready boot for hours (20 x 1800s).
    local old_download_timeout="${PF_DOWNLOAD_TIMEOUT:-}"
    export PF_DOWNLOAD_TIMEOUT=1800
    local old_fetch_deadline="${PF_FETCH_DEADLINE:-}"
    export PF_FETCH_DEADLINE=3600
    local old_download_progress="${PF_DOWNLOAD_PROGRESS:-}"
    export PF_DOWNLOAD_PROGRESS=1
    # Legacy series (<=10.4) archive tarballs are far larger than modern
    # bintars (10.3.39 is ~1GB vs ~400MB); size the disk preflight and the
    # per-transfer budget accordingly so slow hosts do not fail mid-fetch.
    local required_mb=1600
    case "${RESOLVED}" in
        10.[0-4].*)
            required_mb=3200
            export PF_DOWNLOAD_TIMEOUT=3600
            export PF_FETCH_DEADLINE=7200
            ;;
    esac
    disk_preflight_mb "${required_mb}" || fail "Insufficient disk space in ${INSTALL_DIR}: needs ~${required_mb} MB free."
    log "Probing MariaDB builds (HEAD + direct-download fallback)..."
    log "MariaDB download progress: live percentage is enabled."
    local tmp_tar; tmp_tar=$(stage_file)
    local hit
    hit=$(try_fetch_candidates "${tmp_tar}" "${urls[@]}") \
        || { rm -f "${tmp_tar}"; pf_suggest_versions "${RESOLVED}"; fail "No downloadable MariaDB build found near '${RESOLVED}' for ${ARCH_TYPE}."; }
    if [ -n "${old_download_timeout}" ]; then export PF_DOWNLOAD_TIMEOUT="${old_download_timeout}"; else unset PF_DOWNLOAD_TIMEOUT; fi
    if [ -n "${old_fetch_deadline}" ]; then export PF_FETCH_DEADLINE="${old_fetch_deadline}"; else unset PF_FETCH_DEADLINE; fi
    if [ -n "${old_download_progress}" ]; then export PF_DOWNLOAD_PROGRESS="${old_download_progress}"; else unset PF_DOWNLOAD_PROGRESS; fi
    RESOLVED="$(basename "${hit}" | sed -E 's/mariadb-([0-9.]+)-.*/\1/')"
    log "Downloading MariaDB ${RESOLVED} bintar succeeded."
    mkdir -p "${base}"
    # --no-same-owner/--no-same-permissions: bintars carry uid-0-owned entries;
    # when a panel bootstraps us as root they must not own the runtime files.
    tar --no-same-owner --no-same-permissions -xzf "${tmp_tar}" -C "${base}" --strip-components=1 || { rm -f "${tmp_tar}"; fail "Extraction failed."; }
    rm -f "${tmp_tar}"
    chmod +x "${base}/bin/"* 2>/dev/null || true
    extract_libaio "${base}/lib-extra"
    prune_extracted "${base}"
    return 0
}

# -----------------------------------------------------------------------------
# MySQL: official minimal generic tarballs (cdn.mysql.com)
# -----------------------------------------------------------------------------
install_mysql() {
    local base="${SERVER_DIR:-$(pwd)}/opt/mysql"
    # Version-aware reuse (same contract as MariaDB above)
    if [ -x "${base}/bin/mysqld" ]; then
        if provisioned_series_matches "${base}/bin/mysqld" "${RESOLVED}"; then
            log "MySQL $(installed_binary_version "${base}/bin/mysqld") already installed (matches '${RESOLVED}')."
            return 0
        fi
        warn "Existing MySQL $(installed_binary_version "${base}/bin/mysqld") does not match requested '${RESOLVED}' - re-provisioning."
    fi

    # Official generic builds link glibc: musl hosts (Alpine) use system engine
    if [ "${PF_LIBC:-gnu}" = "musl" ]; then
        no_arch_build_fallback
    fi

    # Lightweight path: system binary already provides the requested series
    if system_version_satisfies mysqld "${RESOLVED}"; then
        log "System mysqld matches requested series (${RESOLVED}); skipping download."
        return 0
    fi

    local series="${RESOLVED%.*}"
    [[ "${series}" =~ ^[0-9]+$ ]] && series="${series}.0"
    [[ "${series}" =~ ^[0-9]+\.[0-9]+$ ]] || { err "MySQL version '${RESOLVED}' unclear."; return 1; }
    local dir="MySQL-${series%%.*}"

    local patterns
    if [ "${ARCH_TYPE}" = "arm64" ]; then
        patterns=("linux-glibc2.28-aarch64-minimal" "linux-glibc2.17-aarch64-minimal")
    else
        patterns=("linux-glibc2.28-x86_64-minimal" "linux-glibc2.17-x86_64-minimal")
    fi

    local candidates=()
    if [[ "${RESOLVED}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        candidates+=("${RESOLVED}")
    else
        local patches p
        case "${series}" in
            8.0) patches=(46 45 44 43 42 41 40 39 37 36 35) ;;
            8.4) patches=(11 10 9 8 7 6 5 4 3 2 1) ;;
            *)   patches=(9 7 5 3 1 0) ;;
        esac
        for p in "${patches[@]}"; do candidates+=("${series}.${p}"); done
    fi

    local urls=() v pat
    for v in "${candidates[@]}"; do
        for pat in "${patterns[@]}"; do
            urls+=("https://cdn.mysql.com/Downloads/${dir}/mysql-${v}-${pat}.tar.xz")
        done
    done

    disk_preflight_mb 1200 || fail "Insufficient disk space in ${INSTALL_DIR}: needs ~1200 MB free."
    log "Probing MySQL builds (HEAD + direct-download fallback for CDN HEAD-blocking)..."
    local tmp_tar; tmp_tar=$(stage_file)
    local hit
    if ! hit=$(try_fetch_candidates "${tmp_tar}" "${urls[@]}"); then
        rm -f "${tmp_tar}"
        pf_suggest_versions "${RESOLVED}"
        # Oracle's CDN (Akamai) hard-blocks some datacenter/CI egress ranges.
        # daemon instead, loudly. Never silent; contract resumes when the CDN
        # is reachable again.
        if [ "${CDN_FALLBACK_SYSTEM:-0}" = "1" ] && { command -v mysqld >/dev/null 2>&1 || command -v mariadbd >/dev/null 2>&1; }; then
            warn "cdn.mysql.com is unreachable from this network (blocked egress range)."
            warn "CDN_FALLBACK_SYSTEM=1: serving the container-provided MySQL-compatible daemon for series '${series}'."
            warn "This is a SUBSTITUTION, not a match. Remove CDN_FALLBACK_SYSTEM or fix egress for exact-version service."
            export MYSQL_CDN_FALLBACK=1
            # Subprocess boundary: launcher reads the marker file, not this env
            printf '%s\n' "${RESOLVED}" > "${stamp_dir}/mysql-cdn-fallback" 2>/dev/null || true
            RESOLVED="${RESOLVED}-cdn-unreachable"
            return 0
        fi
        fail "No downloadable MySQL minimal build located for series '${series}' on ${ARCH_TYPE}."
    fi
    RESOLVED="$(basename "${hit}" | sed -E 's/mysql-([0-9.]+)-linux.*/\1/')"
    log "Downloading MySQL ${RESOLVED} minimal tarball succeeded."
    mkdir -p "${base}"
    tar --no-same-owner --no-same-permissions -xJf "${tmp_tar}" -C "${base}" --strip-components=1 || { rm -f "${tmp_tar}"; fail "Extraction failed."; }
    rm -f "${tmp_tar}"
    chmod +x "${base}/bin/"* 2>/dev/null || true
    extract_libaio "${base}/lib-extra"
    prune_extracted "${base}"
    return 0
}

bundle_deb_libs() { # bundle_deb_libs <dest_dir> <deb_url...>  (extract shared libs beside engines)
    local dest="$1"; shift
    mkdir -p "${dest}"
    local u tmp_deb
    for u in "$@"; do
        probe_url "${u}" || continue
        tmp_deb=$(stage_file)
        if fetch "${u}" "${tmp_deb}" && dpkg-deb -x "${tmp_deb}" "${dest}/.bx" 2>/dev/null; then
            find "${dest}/.bx" -name '*.so*' -exec cp -a {} "${dest}/" \; 2>/dev/null || true
        fi
        rm -rf "${dest}/.bx" "${tmp_deb}"
    done
    find "${dest}" -maxdepth 1 -name '*.so*' ! -name '*-*' -exec chmod 644 {} + 2>/dev/null || true
    return 0
}

# Bundle runtime libs required by theseus-rs PostgreSQL gnu builds on jammy
bundle_pg_runtime_libs() {
    local dest="$1"
    # libxml2 + icu: required by the postgres binary itself
    if [ ! -e "${dest}/libxml2.so.2" ]; then
        local arch="${ARCH_DEB}"
        local pools=(
            "https://archive.ubuntu.com/ubuntu/pool/main/libx/libxml2"
            "http://security.ubuntu.com/ubuntu/pool/main/libx/libxml2"
        )
        local p
        for p in "${pools[@]}"; do
            bundle_deb_libs "${dest}" \
                "${p}/libxml2_2.9.13+dfsg-1ubuntu0.12_${arch}.deb" \
                "${p}/libxml2_2.9.13+dfsg-1build1_${arch}.deb"
            [ -e "${dest}/libxml2.so.2" ] && break
        done
        bundle_deb_libs "${dest}" \
            "https://archive.ubuntu.com/ubuntu/pool/main/i/icu/libicu70_70.1-2_${arch}.deb"
    fi
    # libossp-uuid.so.16: required by the uuid-ossp contrib extension
    if [ ! -e "${dest}/libossp-uuid.so.16" ]; then
        bundle_deb_libs "${dest}" \
            "https://archive.ubuntu.com/ubuntu/pool/universe/o/ossp-uuid/libossp-uuid16_1.6.2-1.5build9_${ARCH_DEB}.deb" \
            "https://archive.ubuntu.com/ubuntu/pool/universe/o/ossp-uuid/libossp-uuid16_1.6.6-1build1_${ARCH_DEB}.deb"
        [ -e "${dest}/libossp-uuid.so.16" ] && ok "Bundled libossp-uuid (uuid-ossp extension ready)."
    fi
    return 0
}

# -----------------------------------------------------------------------------
# -----------------------------------------------------------------------------
# Unprivileged Distro-Binary Provisioning (no compiler, no root required)
# -----------------------------------------------------------------------------
# Source builds need gcc/make, which hardened panel images do not carry. When
# compilation is impossible, resolve the engine from public distro package
# indexes instead - official packages.redis.io first (newest upstream builds),
# then Debian/Ubuntu pools - download the .deb via plain HTTPS and extract
# binaries + any missing shared libraries with dpkg-deb -x. Every candidate is
# self-check executed; incompatible builds (newer glibc etc.) are discarded and
# the next suite is probed. A substitution is stamped loudly, never silent.
_deb_build_suite_list() { # _deb_build_suite_list <with_redis_official:0|1>  -> sets PF_DEB_SUITES
    local with_official="${1:-0}" cn=""
    if [ -r /etc/os-release ]; then
        cn=$(. /etc/os-release 2>/dev/null; printf '%s' "${VERSION_CODENAME:-}")
    fi
    PF_DEB_SUITES=()
    if [ "${with_official}" = "1" ]; then
        if [ -n "${cn}" ]; then PF_DEB_SUITES+=("https://packages.redis.io/apt|${cn}|main"); fi
        PF_DEB_SUITES+=("https://packages.redis.io/apt|trixie|main" "https://packages.redis.io/apt|bookworm|main" "https://packages.redis.io/apt|noble|main" "https://packages.redis.io/apt|jammy|main")
    fi
    if [ -n "${cn}" ]; then PF_DEB_SUITES+=("https://deb.debian.org/debian|${cn}|main"); fi
    PF_DEB_SUITES+=(
        "https://deb.debian.org/debian|trixie|main"
        "https://deb.debian.org/debian|bookworm|main"
        "https://deb.debian.org/debian|bullseye|main"
        "https://archive.ubuntu.com/ubuntu|noble|universe"
        "https://archive.ubuntu.com/ubuntu|noble|main"
        "https://archive.ubuntu.com/ubuntu|jammy|universe"
        "https://archive.ubuntu.com/ubuntu|jammy|main"
        "https://archive.ubuntu.com/ubuntu|focal|universe"
    )
}

_deb_index_text() { # _deb_index_text <tag> <packages_gz_url>  (6h disk cache, prints Packages text)
    local tag="$1" url="$2"
    local f="${PF_CACHE_DIR}/pf-debidx-${tag}"
    local now ts body
    now=$(date -u +%s 2>/dev/null || echo 0)
    if [ -s "${f}" ]; then
        ts=$(head -n1 "${f}" 2>/dev/null)
        case "${ts}" in ''|*[!0-9]*) : ;; *)
            if [ $((now - ts)) -le 21600 ]; then tail -n +2 "${f}" 2>/dev/null; return 0; fi
            ;; esac
    fi
    body=$(fetch "${url}" - 2>/dev/null | gzip -dc 2>/dev/null)
    [ -n "${body}" ] || return 1
    printf '%s\n%s\n' "${now}" "${body}" > "${f}" 2>/dev/null || true
    printf '%s\n' "${body}"
}

_deb_pkg_lookup() { # _deb_pkg_lookup <index_text> <package> -> "version<TAB>poolpath"
    awk 'BEGIN { RS=""; FS="\n" }
        {
            hit=0; v=""; f=""
            for (i=1; i<=NF; i++) {
                if ($i ~ ("^Package: " p "$")) hit=1
                else if (hit && $i ~ /^Version:/)  v=substr($i, 10)
                else if (hit && $i ~ /^Filename:/) f=substr($i, 11)
            }
            if (hit && f != "") { print v "\t" f; exit }
        }' p="$2" <<< "$1"
}

_soname_packages() { # _soname_packages <soname> -> candidate distro package names
    case "$1" in
        libssl.so.*|libcrypto.so.*) printf 'libssl3t64\nlibssl3\nlibssl1.1' ;;
        libsystemd.so.*)            printf 'libsystemd0' ;;
        libevent-2.1.so.*)          printf 'libevent-2.1-7t64\nlibevent-2.1-7\nlibevent-2.1-6' ;;
        libevent-2.0.so.*)          printf 'libevent-2.0-5' ;;
        libhiredis.so.*)            printf 'libhiredis1.1.0\nlibhiredis1.0.0\nlibhiredis0.14' ;;
        libjemalloc.so.*)           printf 'libjemalloc2\nlibjemalloc1' ;;
        libmbedtls.so.*|libmbedcrypto.so.*) printf 'libmbedcrypto7t64\nlibmbedcrypto3\nlibmbedtls14\nlibmbedtls12' ;;
        *)                          local b="${1%%.so*}"; [ -n "${b}" ] && printf '%s0\n%s\n' "${b}" "${b}" ;;
    esac
}

_deb_bundle_missing_libs() { # _deb_bundle_missing_libs <prefix> <index_text> <binary>
    local prefix="$1" idx="$2" bin="$3"
    command -v ldd >/dev/null 2>&1 || return 0
    local libs_extra="${INSTALL_DIR}/lib-extra"
    mkdir -p "${libs_extra}" 2>/dev/null || return 1
    local round soname miss pkg lookup path tmp_deb progressed
    for round in 1 2 3; do
        miss=$(LD_LIBRARY_PATH="${libs_extra}:${LD_LIBRARY_PATH:-}" ldd "${bin}" 2>/dev/null | awk '/not found/{print $1}')
        if [ -z "${miss}" ]; then return 0; fi
        progressed=0
        for soname in ${miss}; do
            if [ -e "${libs_extra}/${soname}" ]; then continue; fi
            for pkg in $(_soname_packages "${soname}"); do
                lookup=$(_deb_pkg_lookup "${idx}" "${pkg}")
                [ -n "${lookup}" ] || continue
                path="${lookup#*$'\t'}"
                tmp_deb=$(stage_file 2>/dev/null) || continue
                if fetch "${prefix}/${path}" "${tmp_deb}" && dpkg-deb -x "${tmp_deb}" "${libs_extra}/.bundle" 2>/dev/null; then
                    find "${libs_extra}/.bundle" -name '*.so*' -exec cp -a {} "${libs_extra}/" \; 2>/dev/null || true
                    rm -rf "${libs_extra}/.bundle"
                    progressed=1
                fi
                rm -f "${tmp_deb}"
                if [ -e "${libs_extra}/${soname}" ]; then break; fi
            done
        done
        [ "${progressed}" = "1" ] || return 1
    done
    return 0
}

# Locate a REAL executable inside an extracted package tree. A plain
# 'find -name <bin>' also matches non-binary namesakes (e.g. the redis-server
# logrotate config in /etc/logrotate.d), which then fail the self-check. A
# valid candidate must be executable, live outside doc/config dirs and carry
# the ELF magic bytes.
_find_elf_binary() { # _find_elf_binary <extract-dir> <binary-name>
    local root="$1" name="$2" cand
    while IFS= read -r cand; do
        case "${cand}" in
            */etc/*|*/usr/share/*|*/usr/doc/*|*/usr/share/doc/*) continue ;;
        esac
        [ -x "${cand}" ] || continue
        if [ "$(head -c 4 "${cand}" 2>/dev/null | od -An -tx1 | tr -d ' 
')" = "7f454c46" ]; then
            printf '%s' "${cand}"
            return 0
        fi
    done < <(find "${root}" -type f -name "${name}" 2>/dev/null)
    return 1
}

deb_extract_engine() { # deb_extract_engine <suite> [suite...] -- <pkg:bin> [pkg:bin...]
    # <suite> = "<index_url_prefix>|<suite>|<component>"  (first bin = server, must self-check)
    have dpkg-deb || return 1
    local -a suites=()
    while [ $# -gt 0 ] && [ "$1" != "--" ]; do suites+=("$1"); shift; done
    if [ "${1:-}" = "--" ]; then shift; fi
    [ $# -ge 1 ] || return 1
    local -a pairs=("$@")

    local want_series=""
    case "${RESOLVED}" in [0-9]*.[0-9]*|[0-9]*) want_series="${RESOLVED%%.*}" ;; esac
    # shellcheck disable=SC2034
    local want_full="${RESOLVED}"

    local s prefix suite comp idx tag lookup ver pair pkg bin
    local pass
    # Version the system package serves (if any) - pass 2 must not re-serve it.
    _pf_deb_sysver=""
    local sysbin="${pairs[0]#*:}"
    if command -v "${sysbin}" >/dev/null 2>&1; then
        _pf_deb_sysver=$(installed_binary_version "$(command -v "${sysbin}")" 2>/dev/null || true)
    fi
    for pass in 1 2; do
        for s in "${suites[@]}"; do
            prefix="${s%%|*}"; suite="${s#*|}"; comp="${suite#*|}"; suite="${suite%%|*}"
            tag=$(printf '%s' "${prefix}${suite}${comp}" | tr -c 'a-zA-Z0-9' '-')
            idx=$(_deb_index_text "${tag}" "${prefix}/dists/${suite}/${comp}/binary-${ARCH_DEB}/Packages.gz" 2>/dev/null) || continue
            [ -n "${idx}" ] || continue

            # Pass 1: only suites whose server package matches the requested series.
            if [ "${pass}" = "1" ]; then
                lookup=$(_deb_pkg_lookup "${idx}" "${pairs[0]%%:*}")
                [ -n "${lookup}" ] || continue
                ver="${lookup%%$'\t'*}"; ver="${ver##*:}"; ver="${ver%%-*}"
                case "${ver}" in
                    "${want_full}"|"${want_full}".*|"${want_full}"-*) : ;;
                    *) continue ;;
                esac
            else
                # Pass 2 accepts any version, but never re-installs exactly what
                # the system package already provides (that would be a no-op
                # dressed up as provisioning).
                if [ -n "${_pf_deb_sysver:-}" ]; then
                    lookup=$(_deb_pkg_lookup "${idx}" "${pairs[0]%%:*}")
                    if [ -n "${lookup}" ]; then
                        ver="${lookup%%$'\t'*}"; ver="${ver##*:}"; ver="${ver%%-*}"
                        if [ "${ver}" = "${_pf_deb_sysver}" ]; then continue; fi
                    fi
                fi
            fi

            # Fetch + extract every requested package from this suite.
            local ok_suite=1 found_any=0 tmp_deb ext_dir
            local -a tmpdirs=()
            for pair in "${pairs[@]}"; do
                pkg="${pair%%:*}"; bin="${pair#*:}"
                lookup=$(_deb_pkg_lookup "${idx}" "${pkg}")
                if [ -z "${lookup}" ]; then
                    # CLI companions are optional; the first (server) pkg is not.
                    if [ "${pkg}" = "${pairs[0]%%:*}" ]; then ok_suite=0; fi
                    continue
                fi
                local dpath="${lookup#*$'\t'}"
                tmp_deb=$(stage_file 2>/dev/null) || { ok_suite=0; break; }
                ext_dir=$(stage_dir 2>/dev/null) || { rm -f "${tmp_deb}"; ok_suite=0; break; }
                if ! fetch "${prefix}/${dpath}" "${tmp_deb}" || [ ! -s "${tmp_deb}" ] \
                   || ! dpkg-deb -x "${tmp_deb}" "${ext_dir}" 2>/dev/null; then
                    rm -rf "${ext_dir}" "${tmp_deb}"
                    [ "${pkg}" = "${pairs[0]%%:*}" ] && ok_suite=0
                    continue
                fi
                rm -f "${tmp_deb}"
                tmpdirs+=("${ext_dir}")
                local found
                found=$(_find_elf_binary "${ext_dir}" "${bin}")
                if [ -n "${found}" ]; then
                    cp -f "${found}" "${INSTALL_DIR}/${bin}"
                    chmod 755 "${INSTALL_DIR}/${bin}" 2>/dev/null || true
                    found_any=1
                elif [ "${pkg}" = "${pairs[0]%%:*}" ]; then
                    ok_suite=0
                fi
            done
            [ "${ok_suite}" = "1" ] || { for ext_dir in "${tmpdirs[@]:-}"; do [ -n "${ext_dir}" ] && rm -rf "${ext_dir}"; done
                # Companion binaries copied before the suite failed (server
                # package missing etc.) must never linger: a CLI from a
                # foreign suite stays broken and later poisons readiness.
                for pair in "${pairs[@]}"; do
                    rm -f "${INSTALL_DIR}/${pair#*:}" 2>/dev/null || true
                done; continue; }
            [ "${found_any}" = "1" ] || { for ext_dir in "${tmpdirs[@]:-}"; do [ -n "${ext_dir}" ] && rm -rf "${ext_dir}"; done
                for pair in "${pairs[@]}"; do
                    rm -f "${INSTALL_DIR}/${pair#*:}" 2>/dev/null || true
                done; continue; }

            local server_bin="${pairs[0]#*:}"
            [ -x "${INSTALL_DIR}/${server_bin}" ] || { for ext_dir in "${tmpdirs[@]:-}"; do [ -n "${ext_dir}" ] && rm -rf "${ext_dir}"; done
                for pair in "${pairs[@]}"; do
                    rm -f "${INSTALL_DIR}/${pair#*:}" 2>/dev/null || true
                done; continue; }

            # Runtime self-check; close missing-library gaps from the same suite.
            # EVERY extracted binary is checked, not just the server: a CLI
            # pulled from a foreign suite (e.g. redis-tools from a newer
            # distro needing libhiredis.so.0.14) must not survive broken —
            # readiness probes shell out to redis-cli, so a dead CLI fails
            # boots even when the server is perfectly healthy.
            local chk_bin chk_ok=1
            for chk_bin in "${pairs[@]}"; do
                [ -x "${INSTALL_DIR}/${chk_bin#*:}" ] || continue
                if ! LD_LIBRARY_PATH="${INSTALL_DIR}/lib-extra:${LD_LIBRARY_PATH:-}" "${INSTALL_DIR}/${chk_bin#*:}" --version >/dev/null 2>&1; then
                    _deb_bundle_missing_libs "${prefix}" "${idx}" "${INSTALL_DIR}/${chk_bin#*:}" || true
                    if ! LD_LIBRARY_PATH="${INSTALL_DIR}/lib-extra:${LD_LIBRARY_PATH:-}" "${INSTALL_DIR}/${chk_bin#*:}" --version >/dev/null 2>&1; then
                        chk_ok=0
                    fi
                fi
            done
            if [ "${chk_ok}" != "1" ]; then
                for ext_dir in "${tmpdirs[@]:-}"; do [ -n "${ext_dir}" ] && rm -rf "${ext_dir}"; done
                # Rejected build: purge its binaries so nothing broken is left
                # behind posing as a provisioned engine.
                for pair in "${pairs[@]}"; do
                    rm -f "${INSTALL_DIR}/${pair#*:}" 2>/dev/null || true
                done
                continue   # incompatible build (glibc too new etc.) -> next suite
            fi

            for ext_dir in "${tmpdirs[@]:-}"; do [ -n "${ext_dir}" ] && rm -rf "${ext_dir}"; done
            local got
            # Probe with the bundled libs path: distro binaries can fail to load
            # without them, which would leave the requested version in RESOLVED
            # instead of the version actually being served.
            got=$(LD_LIBRARY_PATH="${INSTALL_DIR}/lib-extra:${LD_LIBRARY_PATH:-}" installed_binary_version "${INSTALL_DIR}/${server_bin}" 2>/dev/null || true)
            if [ -n "${got}" ]; then RESOLVED="${got}"; fi
            PF_PKG_FALLBACK=1
            ok "Provisioned ${ENGINE} ${RESOLVED} from distro packages (${suite} ${comp}); no compiler needed."
            return 0
        done
    done
    return 1
}

apk_extract_engine() { # apk_extract_engine <main|community> <pkg> <bin> [bin...]
    [ -d /lib/ld-musl-x86_64.so.1 ] || [ -d /lib/ld-musl-aarch64.so.1 ] || return 1
    local repo="$1" pkg="$2"; shift 2
    local a="${ARCH_ALT}"
    case "${ARCH_TYPE}" in amd64) a="x86_64" ;; arm64) a="aarch64" ;; arm) a="armv7" ;; 386) a="x86" ;; esac
    local base="https://dl-cdn.alpinelinux.org/alpine/latest-stable/${repo}/${a}"
    local listing href tmp_apk ext b found found_any=0
    listing=$(fetch "${base}/" - 2>/dev/null) || return 1
    href=$(printf '%s' "${listing}" | grep -oE "${pkg}-[0-9][^\"]*\.apk" | sort -V | tail -n1)
    [ -n "${href}" ] || return 1
    tmp_apk=$(stage_file 2>/dev/null) || return 1
    fetch "${base}/${href}" "${tmp_apk}" || { rm -f "${tmp_apk}"; return 1; }
    ext=$(stage_dir 2>/dev/null) || { rm -f "${tmp_apk}"; return 1; }
    tar -xzf "${tmp_apk}" -C "${ext}" 2>/dev/null || { rm -rf "${ext}" "${tmp_apk}"; return 1; }
    rm -f "${tmp_apk}"
    for b in "$@"; do
        found=$(_find_elf_binary "${ext}" "${b}")
        if [ -n "${found}" ] && LD_LIBRARY_PATH="${INSTALL_DIR}/lib-extra:${LD_LIBRARY_PATH:-}" "${found}" --version >/dev/null 2>&1; then
            cp -f "${found}" "${INSTALL_DIR}/${b}"
            chmod 755 "${INSTALL_DIR}/${b}" 2>/dev/null || true
            found_any=1
        fi
    done
    rm -rf "${ext}"
    [ "${found_any}" = "1" ] || return 1
    RESOLVED="$(LD_LIBRARY_PATH="${INSTALL_DIR}/lib-extra:${LD_LIBRARY_PATH:-}" installed_binary_version "${INSTALL_DIR}/$1" 2>/dev/null || printf '%s' "${href##*/}")"
    PF_PKG_FALLBACK=1
    ok "Provisioned ${ENGINE} ${RESOLVED} from Alpine packages (musl host)."
    return 0
}

# MongoDB (+ mongosh companion for first-run provisioning)
# -----------------------------------------------------------------------------
ensure_mongosh() {
    have mongosh && return 0
    [ -x "${INSTALL_DIR}/mongosh" ] && return 0
    log "Fetching mongosh companion (provisioning shell)..."
    # Asset naming changed across majors (2.3.x zips are gone; current
    # releases ship linux-<arch>-openssl3 / -openssl11 tgz variants), so
    # resolve the newest matching asset from the GitHub release feed.
    local os_arch="x64"
    [ "${ARCH_ALT}" = "aarch64" ] && os_arch="arm64"
    local url=""
    url=$(fetch "https://api.github.com/repos/mongodb-js/mongosh/releases?per_page=5" - 2>/dev/null         | grep -oE '"browser_download_url"[[:space:]]*:[[:space:]]*"[^"]*linux-'${os_arch}'-openssl3\.tgz"'         | head -n1 | sed -E 's/.*"([^"]*)"$//')
    [ -z "${url}" ] && url=$(fetch "https://api.github.com/repos/mongodb-js/mongosh/releases?per_page=5" - 2>/dev/null         | grep -oE '"browser_download_url"[[:space:]]*:[[:space:]]*"[^"]*linux-'${os_arch}'-openssl11\.tgz"'         | head -n1 | sed -E 's/.*"([^"]*)"$//')
    # Legacy direct URL as a final fallback for cached mirrors.
    [ -z "${url}" ] && url="https://downloads.mongodb.com/compass/mongosh-2.3.8-linux-${os_arch}.tgz"
    local tmp_tar; tmp_tar=$(stage_file)
    if fetch "${url}" "${tmp_tar}"; then
        local ext="${INSTALL_DIR}/.msh.$$"
        mkdir -p "${ext}"
        tar -xzf "${tmp_tar}" -C "${ext}" 2>/dev/null || true
        find "${ext}" -type f -name mongosh -exec cp -f {} "${INSTALL_DIR}/mongosh" \; 2>/dev/null || true
        rm -rf "${ext}" "${tmp_tar}"
        chmod +x "${INSTALL_DIR}/mongosh" 2>/dev/null || true
        ok "mongosh companion ready."
    else
        rm -f "${tmp_tar}"
        warn "mongosh download failed; provisioning will be skipped this boot."
    fi
    return 0
}

install_mongodb() {
    # Version-aware reuse: re-provision when the provisioned binary is from a
    # different series than requested.
    if [ -x "${INSTALL_DIR}/mongod" ]; then
        if provisioned_series_matches "${INSTALL_DIR}/mongod" "${RESOLVED}"; then
            log "MongoDB $(installed_binary_version "${INSTALL_DIR}/mongod") already present (matches '${RESOLVED}')."
            ensure_mongosh
            return 0
        fi
        warn "Existing MongoDB $(installed_binary_version "${INSTALL_DIR}/mongod") does not match requested '${RESOLVED}' - re-provisioning."
    fi

    # Lightweight path: system binary already provides the requested series
    if [ -n "${RESOLVED}" ] && system_version_satisfies mongod "${RESOLVED}"; then
        log "System MongoDB matches requested series (${RESOLVED}); skipping download."
        ensure_mongosh
        return 0
    fi

    local distros=("ubuntu2204" "ubuntu2404")
    if grep -q 'VERSION_ID="24' /etc/os-release 2>/dev/null; then distros=("ubuntu2404" "ubuntu2204"); fi

    local candidates=()
    if [[ "${RESOLVED}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        candidates+=("${RESOLVED}")
    elif [[ "${RESOLVED}" =~ ^[0-9]+\.[0-9]+$ ]]; then
        local patches p
        case "${RESOLVED}" in
            8.0) patches=(12 10 9 8 7 6 5 4 3 2 1 0) ;;
            7.0) patches=(14 12 11 10 9 8 5 3 2 0) ;;
            6.0) patches=(16 14 13 12 11 10 8 7 5 4 3 2 0) ;;
            *)   patches=(9 7 5 3 1 0) ;;
        esac
        for p in "${patches[@]}"; do candidates+=("${RESOLVED}.${p}"); done
    else
        candidates+=("${RESOLVED}")
    fi

    local urls=() v dt
    for v in "${candidates[@]}"; do
        for dt in "${distros[@]}"; do
            # ARCH_ALT covers x86_64 / aarch64 / s390x exactly as fastdl names them
            urls+=("https://fastdl.mongodb.org/linux/mongodb-linux-${ARCH_ALT}-${dt}-${v}.tgz")
        done
    done

    disk_preflight_mb 700 || fail "Insufficient disk space in ${INSTALL_DIR}: needs ~700 MB free."
    log "Probing MongoDB builds (HEAD + direct-download fallback)..."
    local tmp_tar; tmp_tar=$(stage_file)
    local hit
    hit=$(try_fetch_candidates "${tmp_tar}" "${urls[@]}") \
        || { rm -f "${tmp_tar}"; pf_suggest_versions "${RESOLVED}"; fail "No downloadable MongoDB build found for '${RESOLVED}' on ${ARCH_TYPE}."; }
    RESOLVED="$(basename "${hit}" | sed -E 's/.*-([0-9]+\.[0-9]+\.[0-9]+)\.tgz$/\1/')"
    log "Downloading MongoDB ${RESOLVED} succeeded."
    local ext="${INSTALL_DIR}/.mgx.$$"
    mkdir -p "${ext}"
    tar -xzf "${tmp_tar}" -C "${ext}" --strip-components=1 || { rm -rf "${ext}" "${tmp_tar}"; fail "Extraction failed."; }
    cp -f "${ext}/bin/mongod" "${INSTALL_DIR}/mongod"
    [ -f "${ext}/bin/mongos" ] && cp -f "${ext}/bin/mongos" "${INSTALL_DIR}/mongos"
    rm -rf "${ext}" "${tmp_tar}"
    chmod +x "${INSTALL_DIR}/mongod"
    "${INSTALL_DIR}/mongod" --version >/dev/null 2>&1 || fail "MongoDB binary failed self-check."
    ensure_mongosh
    return 0
}

# -----------------------------------------------------------------------------
# Source builds (Redis-family) + generic GitHub release helper
# -----------------------------------------------------------------------------
pf_cgroup_cpus() { # CPUs this container may use (cgroup quota, else nproc)
    local n q p
    n=$(nproc 2>/dev/null || echo 2)
    if read -r q p < /sys/fs/cgroup/cpu.max 2>/dev/null; then
        if [ "${q}" != "max" ] && [ "${p:-0}" -gt 0 ] 2>/dev/null; then
            q=$(( (q + p - 1) / p ))
            if [ "${q}" -ge 1 ] && [ "${q}" -lt "${n}" ]; then n="${q}"; fi
        fi
    elif [ -r /sys/fs/cgroup/cpu/cpu.cfs_quota_us ]; then # cgroup v1
        q=$(cat /sys/fs/cgroup/cpu/cpu.cfs_quota_us 2>/dev/null || echo -1)
        p=$(cat /sys/fs/cgroup/cpu/cpu.cfs_period_us 2>/dev/null || echo 0)
        if [ "${q}" -gt 0 ] 2>/dev/null && [ "${p}" -gt 0 ] 2>/dev/null; then
            q=$(( (q + p - 1) / p ))
            if [ "${q}" -ge 1 ] && [ "${q}" -lt "${n}" ]; then n="${q}"; fi
        fi
    fi
    echo "${n}"
}

pf_cgroup_mem_mb() { # usable memory in MB: min(host MemAvailable, cgroup limit - usage); 0 = unknown
    local avail lim use
    avail=$(awk '/MemAvailable/{print int($2/1024); exit}' /proc/meminfo 2>/dev/null || true)
    case "${avail:-0}" in ''|*[!0-9]*) avail=0 ;; esac
    lim=$(cat /sys/fs/cgroup/memory.max 2>/dev/null || cat /sys/fs/cgroup/memory/memory.limit_in_bytes 2>/dev/null || echo max)
    use=$(cat /sys/fs/cgroup/memory.current 2>/dev/null || cat /sys/fs/cgroup/memory/memory.usage_in_bytes 2>/dev/null || echo 0)
    case "${lim}" in ''|max|*[!0-9]*) lim=0 ;; esac
    case "${use}" in ''|*[!0-9]*) use=0 ;; esac
    # cgroup v1 reports ~2^63 when unlimited; ignore anything over 1 TiB.
    if [ "${lim}" -gt 0 ] && [ "${lim}" -lt 1099511627776 ]; then
        lim=$(( (lim - use) / 1048576 ))
        [ "${lim}" -ge 1 ] || lim=1
        if [ "${avail}" -le 0 ] || [ "${lim}" -lt "${avail}" ]; then avail="${lim}"; fi
    fi
    echo "${avail}"
}

build_from_source() {
    local url="$1"; shift
    have make || apt_try_install build-essential || true
    have make || { warn "'make' unavailable (no root?). Cannot compile."; return 1; }
    have cc || have gcc || { warn "No C compiler present. Cannot compile."; return 1; }
    disk_preflight_mb 600 || { warn "Skipping source build: not enough free space in ${INSTALL_DIR}."; return 1; }
    # The tarball and the build tree go to STAGE_DIR (the server volume), so the
    # preflight below measures the disk the build really writes to, not the container /tmp.
    local bd; bd=$(stage_dir) || { warn "Skipping source build: cannot create a build directory under ${STAGE_DIR}."; return 1; }
    disk_preflight_mb 600 "${bd}" || { rm -rf "${bd}"; warn "Skipping source build: not enough free space in the build directory ${bd}."; return 1; }
    local tmp_tar; tmp_tar=$(stage_file)
    fetch "${url}" "${tmp_tar}" || { rm -rf "${bd}" "${tmp_tar}"; warn "Source fetch failed: ${url}"; return 1; }
    tar -xzf "${tmp_tar}" -C "${bd}" --strip-components=1 || { rm -rf "${bd}" "${tmp_tar}"; warn "Source extraction failed."; return 1; }
    rm -f "${tmp_tar}"
    # Build ONLY the requested program targets (make goals = basenames, e.g.
    # 'redis-server redis-cli'; 'all' restores legacy whole-tree behavior).
    # Redis 8's default 'build' target also compiles the bundled
    # RedisBloom/RediSearch/RedisTimeSeries modules (cmake/cargo needed,
    # minutes of build time) and exits NONZERO when any module fails - a path
    # target like 'src/redis-server' is likewise not a make goal here. Passing
    # the program basenames skips the module layer entirely, builds in seconds,
    # and keeps the exit code meaningful for every engine we compile.
    local targets="" t_all=0 t
    for t in "$@"; do
        if [ "${t}" = "all" ]; then t_all=1; fi
        targets="${targets:+${targets} }${t##*/}"
    done
    [ "${t_all}" = "1" ] || [ -n "${targets}" ] || targets="all"
    if [ "${t_all}" = "1" ]; then targets="all"; fi
    # Every make invocation must see the same variables. Redis' Makefile
    # compares its persisted settings and runs 'distclean' (wiping the deps)
    # whenever they differ, so a deps pre-build with different flags is torn
    # down by the main build mid-compile. That race is what produced the
    # intermittent "lua" link errors.
    #  - MALLOC=libc: no bundled jemalloc in a container build.
    #  - LTO kept, but serial: Redis adds -flto=auto whenever OPTIMIZATION is
    #    exactly -O3. Parallel LTO partitions are what ICE in small containers
    #    ("resolution sub id ... not in object file") and spike memory. -flto=1
    #    keeps the full LTO optimisation with one partition. Clang takes its
    #    own -flto spelling, so Redis' default is left alone there.
    local mkvars=("MALLOC=libc")
    if [ -f "${bd}/src/Makefile" ] && grep -q 'flto=auto' "${bd}/src/Makefile" \
        && ! cc --version 2>/dev/null | head -n1 | grep -qi clang; then
        mkvars+=("OPTIMIZATION=-O3 -flto=1")
    fi
    # Parallelism strategy: a serial prep step first builds the bundled
    # dependencies (Lua, hdr_histogram, fpconv) and persists the build settings
    # through Redis' own .make-prerequisites rule. The main compile then runs
    # full parallel against an already-settled tree and never triggers a
    # distclean.
    # nproc and /proc/meminfo describe the HOST, not the container: a 1.5 GB /
    # 2 CPU container on a 16 GB runner would otherwise run nproc parallel
    # compiles and get OOM-killed. Honor the cgroup memory and CPU limits.
    local jobs mem_mb
    jobs=$(pf_cgroup_cpus)
    mem_mb=$(pf_cgroup_mem_mb)
    if [ "${mem_mb}" -gt 0 ]; then
        # ~1 GB per compile job (LTO links are the peak), never below 1.
        local mem_jobs=$(( mem_mb / 1024 )); [ "${mem_jobs}" -ge 1 ] || mem_jobs=1
        [ "${mem_jobs}" -ge "${jobs}" ] || jobs="${mem_jobs}"
    fi
    if [ -f "${bd}/src/Makefile" ] && grep -q '^\.make-prerequisites:' "${bd}/src/Makefile"; then
        ( cd "${bd}/src" && make -j1 "${mkvars[@]}" .make-prerequisites ) >&2 \
            || { rm -rf "${bd}"; warn "Dependency build failed."; return 1; }
    elif [ -d "${bd}/deps" ] && [ -f "${bd}/deps/Makefile" ]; then
        ( cd "${bd}/deps" && make -j1 "${mkvars[@]}" ) >&2 || { rm -rf "${bd}"; warn "Dependency build failed."; return 1; }
    elif [ -d "${bd}/src/deps" ] && [ -f "${bd}/src/deps/Makefile" ]; then
        ( cd "${bd}/src/deps" && make -j1 "${mkvars[@]}" ) >&2 || { rm -rf "${bd}"; warn "Dependency build failed."; return 1; }
    fi
    # Redis/Valkey/KeyDB top-level Makefiles only delegate (.DEFAULT: cd src &&
    # $(MAKE) $@), starting ONE sub-make PER goal: under -j, 'redis-server
    # redis-cli' then compile the shared objects twice at once and the link
    # fails ("adlist.o: file not recognized"), and the serial retry reuses the
    # torn objects. Hand named goals to a single make in src/ instead.
    local mkd="${bd}"
    if [ "${targets}" != "all" ] && [ -f "${bd}/src/Makefile" ] && grep -q '^\.DEFAULT:' "${bd}/Makefile" 2>/dev/null; then
        mkd="${bd}/src"
    fi
    if ! ( cd "${mkd}" && make "${mkvars[@]}" -j"${jobs}" ${MAKE_ARGS:-} ${targets} ) >&2; then
        # Parallel compiles that die (OOM kill, make races) usually succeed
        # serially; retry once before giving up on the source build.
        if [ "${jobs}" -gt 1 ]; then
            warn "Parallel compile failed (-j${jobs}); retrying serially."
            ( cd "${mkd}" && make "${mkvars[@]}" -j1 ${targets} ) >&2 \
                || { rm -rf "${bd}"; warn "Compile failed."; return 1; }
        else
            rm -rf "${bd}"; warn "Compile failed."; return 1
        fi
    fi
    local b
    for b in "$@"; do
        [ -f "${bd}/${b}" ] && cp -f "${bd}/${b}" "${INSTALL_DIR}/${b##*/}"
    done
    rm -rf "${bd}"
    find "${INSTALL_DIR}" -maxdepth 1 -type f -exec chmod +x {} + 2>/dev/null || true
    return 0
}

gh_release_install() { # gh_release_install <repo> <asset_regex> <inner_name> <final_name> [version]
    local repo="$1" regex="$2" inner="$3" final="$4"
    [ -x "${INSTALL_DIR}/${final}" ] && { log "${final} already present."; return 0; }
    # Optional 5th arg pins the asset to the requested version: without it the
    # newest release always won, silently ignoring version pins.
    local ver_filter="${5:-}"
    [[ "${ver_filter}" != v* ]] || ver_filter="${ver_filter#v}"
    local asset_url
    asset_url=$(fetch "https://api.github.com/repos/${repo}/releases?per_page=30" - | \
        if have jq; then
            if [ -n "${ver_filter}" ]; then
                jq -r --arg re "${regex}" --arg vf "${ver_filter}" \
                    '[.[].assets[].browser_download_url | select(test($re)) | select(test($vf))][0] // empty' 2>/dev/null
            else
                jq -r --arg re "${regex}" '[.[].assets[].browser_download_url | select(test($re))][0] // empty' 2>/dev/null
            fi
        else
            grep -oE '"browser_download_url"[[:space:]]*:[[:space:]]*"[^"]*"' \
                | sed -E 's/.*"([^"]*)"[[:space:]]*$/\1/' \
                | grep -E "${regex}" \
                | { if [ -n "${ver_filter}" ]; then grep -F -- "${ver_filter}" || true; else cat; fi; } \
                | head -n1
        fi)
    [ -z "${asset_url}" ] && { warn "No release asset matched '${regex}' for ${repo} (version filter: '${ver_filter:-none}')."; return 1; }
    log "Fetching $(basename "${asset_url}") ..."
    local tmp_dl; tmp_dl=$(stage_file)
    fetch "${asset_url}" "${tmp_dl}" || { rm -f "${tmp_dl}"; warn "Download failed."; return 1; }
    local fname; fname=$(basename "${asset_url}")
    case "${fname}" in
        *.tar.gz|*.tgz)
            local ext="${INSTALL_DIR}/.ghx.$$"; mkdir -p "${ext}"
            tar -xzf "${tmp_dl}" -C "${ext}" 2>/dev/null || { rm -rf "${ext}" "${tmp_dl}"; warn "Extract failed."; return 1; }
            local found; found=$(find "${ext}" -type f -name "${inner}" | head -n1)
            [ -n "${found}" ] && cp -f "${found}" "${INSTALL_DIR}/${final}"
            rm -rf "${ext}"
            ;;
        *.zip)
            local ext="${INSTALL_DIR}/.ghx.$$"; mkdir -p "${ext}"
            unzip -q -o "${tmp_dl}" -d "${ext}" 2>/dev/null || true
            local found; found=$(find "${ext}" -type f -name "${inner}" | head -n1)
            [ -n "${found}" ] && cp -f "${found}" "${INSTALL_DIR}/${final}"
            rm -rf "${ext}"
            ;;
        *) cp -f "${tmp_dl}" "${INSTALL_DIR}/${final}" ;;
    esac
    rm -f "${tmp_dl}"
    chmod +x "${INSTALL_DIR}/${final}" 2>/dev/null || true
    [ -x "${INSTALL_DIR}/${final}" ] || { warn "Verification failed for ${final}."; return 1; }
    return 0
}

install_redis_family() {
    local sysbin=""
    case "${ENGINE}" in
        redis) sysbin="redis-server" ;;
        valkey) sysbin="valkey-server" ;;
        keydb) sysbin="keydb-server" ;;
        memcached) sysbin="memcached" ;;
        dragonfly) sysbin="" ;;
    esac

    # 'latest' that survived resolution without a concrete version (every
    # upstream lookup failed) must be re-resolved here, never passed to URLs.
    case "${ENGINE}" in
        redis|valkey|keydb|memcached)
            if [ -z "${RESOLVED}" ] || [ "${RESOLVED}" = "latest" ]; then
                local lv=""
                case "${ENGINE}" in
                    redis)    lv=$(gh_latest_tag "redis/redis"); lv="${lv#v}" ;;
                    valkey)   lv=$(gh_latest_tag "valkey-io/valkey"); lv="${lv#v}" ;;
                    keydb)    lv=$(gh_latest_tag "EQ-Alpha/KeyDB"); lv="${lv#v}" ;;
                    memcached) lv=$(eofl_resolve "memcached" "") ;;
                esac
                if [ -n "${lv}" ]; then
                    RESOLVED="${lv}"
                    log "'latest' re-resolved for ${ENGINE} -> ${RESOLVED}"
                fi
            fi
            ;;
    esac

    # Late 'latest' re-resolution must not hide an ALREADY-RUNNABLE binary:
    # when upstream is unreachable AND a provisioned binary exists, keep
    # serving it quietly instead of re-running a doomed build every boot.
    if [ -z "${RESOLVED}" ] || [ "${RESOLVED}" = "latest" ]; then
        local prov_now=""
        case "${ENGINE}" in
            redis)    prov_now=$(installed_binary_version "${INSTALL_DIR}/redis-server" 2>/dev/null || true) ;;
            valkey)   prov_now=$(installed_binary_version "${INSTALL_DIR}/valkey-server" 2>/dev/null || true) ;;
            keydb)    prov_now=$(installed_binary_version "${INSTALL_DIR}/keydb-server" 2>/dev/null || true) ;;
            memcached) prov_now=$(installed_binary_version "${INSTALL_DIR}/memcached" 2>/dev/null || true) ;;
        esac
        if [ -n "${prov_now}" ]; then
            log "${ENGINE} ${prov_now} already provisioned; upstream 'latest' unreachable - serving provisioned binary."
            return 0
        fi
    fi

    # System binary reuse: series pins must match major AND minor (a system
    # Redis 6.0.16 must never silently serve a Redis 8.2 request). 'latest'
    # may be served by any modern (>=6) system binary rather than failing.
    if [ -n "${sysbin}" ] && system_version_satisfies "${sysbin}" "${RESOLVED}"; then
        log "System ${sysbin} matches requested series (${RESOLVED}); skipping source build."
        return 0
    fi
    case "${ENGINE}" in
        redis)
            if [ -x "${INSTALL_DIR}/redis-server" ]; then
                if [ "${RESOLVED}" = "latest" ] || provisioned_series_matches "${INSTALL_DIR}/redis-server" "${RESOLVED}"; then
                    log "Redis $(installed_binary_version "${INSTALL_DIR}/redis-server") already provisioned (matches '${RESOLVED}')."
                    return 0
                fi
                warn "Existing Redis $(installed_binary_version "${INSTALL_DIR}/redis-server") does not match requested '${RESOLVED}' - re-provisioning."
            fi
            # 'latest'/'stable' + no compiler: serving the image-provided
            # redis-stable beats an older distro substitute. Accept it when it
            # is the same major series as the upstream newest (an ancient
            # image still falls back loudly, telling the operator to update).
            if [ "${VERSION:-}" = "latest" ] || [ "${VERSION:-}" = "stable" ]; then
                local sys_now sys_req_major sys_got_major
                sys_now=$(command -v redis-server 2>/dev/null || true)
                sys_req_major=$(pf_ver_major "${RESOLVED}")
                if [ -n "${sys_now}" ] && [ -n "${sys_req_major}" ]; then
                    sys_got_major=$(pf_ver_major "$(installed_binary_version "${sys_now}" 2>/dev/null || true)")
                    if [ -n "${sys_got_major}" ] && [ "${sys_got_major}" = "${sys_req_major}" ]; then
                        cp -f "${sys_now}" "${INSTALL_DIR}/redis-server" 2>/dev/null || true
                        local sys_cli; sys_cli=$(command -v redis-cli 2>/dev/null || true)
                        [ -n "${sys_cli}" ] && cp -f "${sys_cli}" "${INSTALL_DIR}/redis-cli" 2>/dev/null || true
                        log "Redis $(installed_binary_version "${INSTALL_DIR}/redis-server") (image-provided) serves latest-available in the same major series as upstream ${RESOLVED}."
                        return 0
                    fi
                fi
            fi
            local redis_src="https://download.redis.io/releases/redis-${RESOLVED}.tar.gz"
            [ "${RESOLVED}" = "latest" ] && redis_src="https://download.redis.io/redis-stable.tar.gz"
            _deb_build_suite_list 1
            build_from_source "${redis_src}" src/redis-server src/redis-cli \
                || deb_extract_engine "${PF_DEB_SUITES[@]}" -- redis-server:redis-server redis-tools:redis-cli \
                || apk_extract_engine main redis redis-server redis-cli \
                || fallback_to_system "Redis ${RESOLVED} cannot be compiled here (no gcc/make, unprivileged)."
            ;;
        valkey)
            if [ -x "${INSTALL_DIR}/valkey-server" ]; then
                if [ "${RESOLVED}" = "latest" ] || provisioned_series_matches "${INSTALL_DIR}/valkey-server" "${RESOLVED}"; then
                    return 0
                fi
            fi
            local tag="${RESOLVED}"; [[ "${tag}" != v* ]] && tag="v${tag}"
            _deb_build_suite_list 0
            build_from_source "https://github.com/valkey-io/valkey/archive/refs/tags/${tag}.tar.gz" src/valkey-server src/valkey-cli \
                || deb_extract_engine "${PF_DEB_SUITES[@]}" -- valkey:valkey-server valkey-tools:valkey-cli \
                || apk_extract_engine community valkey valkey-server valkey-cli \
                || fallback_to_system "Valkey ${RESOLVED} cannot be compiled here (no gcc/make, unprivileged)."
            ;;
        keydb)
            if [ -x "${INSTALL_DIR}/keydb-server" ]; then
                if [ "${RESOLVED}" = "latest" ] || provisioned_series_matches "${INSTALL_DIR}/keydb-server" "${RESOLVED}"; then
                    log "KeyDB $(installed_binary_version "${INSTALL_DIR}/keydb-server") already provisioned (matches '${RESOLVED}')."
                    return 0
                fi
                warn "Existing KeyDB $(installed_binary_version "${INSTALL_DIR}/keydb-server") does not match requested '${RESOLVED}' - re-provisioning."
            fi
            local tag="${RESOLVED}"; [[ "${tag}" != v* ]] && tag="v${tag}"
            _deb_build_suite_list 0
            build_from_source "https://github.com/EQ-Alpha/KeyDB/archive/refs/tags/${tag}.tar.gz" keydb-server keydb-cli \
                || deb_extract_engine "${PF_DEB_SUITES[@]}" -- keydb-server:keydb-server keydb-tools:keydb-cli \
                || apk_extract_engine community keydb keydb-server keydb-cli \
                || fallback_to_system "KeyDB ${RESOLVED} cannot be compiled here (no gcc/make, unprivileged)."
            ;;
        memcached)
            if [ -x "${INSTALL_DIR}/memcached" ]; then
                if [ "${RESOLVED}" = "latest" ] || provisioned_series_matches "${INSTALL_DIR}/memcached" "${RESOLVED}"; then
                    log "memcached $(installed_binary_version "${INSTALL_DIR}/memcached") already provisioned (matches '${RESOLVED}')."
                    return 0
                fi
                warn "Existing memcached $(installed_binary_version "${INSTALL_DIR}/memcached") does not match requested '${RESOLVED}' - re-provisioning."
            fi
            apt_try_install libevent-dev || true
            ldconfig 2>/dev/null || true
            _deb_build_suite_list 0
            build_from_source "https://memcached.org/files/memcached-${RESOLVED}.tar.gz" memcached \
                || deb_extract_engine "${PF_DEB_SUITES[@]}" -- memcached:memcached \
                || apk_extract_engine main memcached memcached \
                || fallback_to_system "memcached ${RESOLVED} cannot be compiled here (libevent-dev missing)."
            ;;
        dragonfly)
            ensure_single_binary_version "dragonfly"
            [ -x "${INSTALL_DIR}/dragonfly" ] && return 0
            local tag="${RESOLVED}"; [[ "${tag}" != v* ]] && tag="v${tag}"
            local asset="dragonfly-x86_64.tar.gz"
            [ "${ARCH_TYPE}" = "arm64" ] && asset="dragonfly-aarch64.tar.gz"
            gh_release_install "dragonflydb/dragonfly" "${tag}/${asset//./\\.}" dragonfly dragonfly \
                || warn "Dragonfly ${tag} download failed."
            ;;
    esac
    return 0
}

# -----------------------------------------------------------------------------
# Engine dispatch
# -----------------------------------------------------------------------------
# Architecture capability gate: binary-publishing engines get a fast, honest
# fallback on architectures upstream does not ship (source-built, Java-based,
# tarball and deb-extracted engines always attempt below).
case "${ENGINE}" in
    postgresql|mariadb|mysql|mongodb|meilisearch|qdrant|pocketbase|typesense|\
minio|dragonfly|ferretdb|victoriametrics|cockroachdb|cockroach|tidb|dolt|\
clickhouse|influxdb)
        engine_supports_arch "${ENGINE}" || no_arch_build_fallback
        ;;
esac

case "${ENGINE}" in
    pocketbase)
        ensure_single_binary_version "pocketbase"
        TAG="${RESOLVED#v}"; [ -z "${TAG}" -o "${TAG}" = "latest" ] && TAG=$(gh_latest_tag "pocketbase/pocketbase" | sed 's/^v//')
        [ -z "${TAG}" ] && TAG="0.25.0"
        if [ ! -x "${INSTALL_DIR}/pocketbase" ]; then
            URL="https://github.com/pocketbase/pocketbase/releases/download/v${TAG}/pocketbase_${TAG}_linux_${ARCH_TYPE}.zip"
            tmp_zip=$(stage_file)
            if fetch "${URL}" "${tmp_zip}"; then
                unzip -q -o "${tmp_zip}" -d "${INSTALL_DIR}/"
                seal_binary "${INSTALL_DIR}/pocketbase"
                ok "PocketBase v${TAG} installed."
            else rm -f "${INSTALL_DIR}/pocketbase"; warn "PocketBase v${TAG} download failed; baked binary (if any) will serve."; fi
            rm -f "${tmp_zip}"
        fi
        ;;

    surrealdb|surreal)
        ensure_single_binary_version "surreal"
        TAG="${RESOLVED}"
        { [ -z "${TAG}" ] || [ "${TAG}" = "latest" ]; } && TAG=$(gh_latest_tag "surrealdb/surrealdb")
        [ -z "${TAG}" ] && TAG="v2.0.4"
        [[ "${TAG}" != v* ]] && TAG="v${TAG}"
        if [ ! -x "${INSTALL_DIR}/surreal" ]; then
            URL="https://github.com/surrealdb/surrealdb/releases/download/${TAG}/surreal-${TAG}.${ARCH_GNU}.tar.gz"
            if fetch "${URL}" - 2>/dev/null | tar -xz -C "${INSTALL_DIR}/"; then
                chmod +x "${INSTALL_DIR}/surreal"
                ok "SurrealDB ${TAG} installed."
            else
                warn "Tarball fetch failed; trying official installer..."
                # install.surrealdb.com has served stale/410-prone responses;
                # the direct release asset is the reliable path. v3.x assets
                # are .tgz named surreal-<tag>.linux-<arch>.tgz; older v2.x
                # used the rust-triple spelling the first fetch above tries.
                curl -fsSL https://install.surrealdb.com 2>/dev/null | sh >&2 || true
                for src in /root/.surrealdb/surreal "${HOME}/.surrealdb/surreal" /usr/local/bin/surreal; do
                    [ -f "${src}" ] && cp -f "${src}" "${INSTALL_DIR}/surreal" && break
                done
                if [ ! -x "${INSTALL_DIR}/surreal" ]; then
                    fetch "https://github.com/surrealdb/surrealdb/releases/download/${TAG}/surreal-${TAG}.linux-${ARCH_ALT}.tgz" - 2>/dev/null \
                        | tar -xz -C "${INSTALL_DIR}/" 2>/dev/null || true
                fi
                chmod +x "${INSTALL_DIR}/surreal" 2>/dev/null || true
            fi
        fi
        ;;

    meilisearch)
        ensure_single_binary_version "meilisearch"
        # Repo canonicalized to meilisearch/meilisearch; assets renamed to
        # linux-amd64/linux-aarch64/linux-riscv64 (arm64 uses aarch64).
        TAG="${RESOLVED}"
        { [ -z "${TAG}" ] || [ "${TAG}" = "latest" ]; } && TAG=$(gh_latest_tag "meilisearch/meilisearch")
        [ -z "${TAG}" ] && TAG="v1.53.1"
        [[ "${TAG}" != v* ]] && TAG="v${TAG}"
        if [ ! -x "${INSTALL_DIR}/meilisearch" ]; then
            MEILI_ARCH="${ARCH_TYPE}"
            [ "${MEILI_ARCH}" != arm64 ] || MEILI_ARCH=aarch64
            URL="https://github.com/meilisearch/meilisearch/releases/download/${TAG}/meilisearch-linux-${MEILI_ARCH}"
            probe_url "${URL}" || URL="https://github.com/getmeili/meilisearch/releases/download/${TAG}/meilisearch-linux-${ARCH_ALT}"
            # 'latest' on an older-glibc host: step back to the newest stable
            # release that still runs here. The ELF version needs sit in the
            # first few MB, so a ranged read checks each candidate cheaply.
            case "${VERSION:-latest}" in latest|stable|default|LATEST|Latest)
                MEILI_NEED=$(curl -fsSL -A "${PF_CURL_UA}" -r 0-8000000 --max-time 60 "${URL}" 2>/dev/null | glibc_need -)
                if glibc_too_new "${MEILI_NEED}"; then
                    warn "Meilisearch ${TAG} needs glibc ${MEILI_NEED} (host has $(getconf GNU_LIBC_VERSION 2>/dev/null | awk '{print $2}')); looking for the newest compatible release."
                    MEILI_FOUND=""; MEILI_TRIES=0; MEILI_PAST=0
                    for cand in $(fetch "https://api.github.com/repos/meilisearch/meilisearch/releases?per_page=40" - 2>/dev/null | _json_list_tags); do
                        [ "${cand}" = "${TAG}" ] && { MEILI_PAST=1; continue; }
                        [ "${MEILI_PAST}" = 1 ] || continue
                        case "${cand}" in *-*) continue ;; esac   # skip rc/beta tags
                        MEILI_TRIES=$((MEILI_TRIES + 1)); [ "${MEILI_TRIES}" -le 12 ] || break
                        CAND_URL="https://github.com/meilisearch/meilisearch/releases/download/${cand}/meilisearch-linux-${MEILI_ARCH}"
                        MEILI_NEED=$(curl -fsSL -A "${PF_CURL_UA}" -r 0-8000000 --max-time 60 "${CAND_URL}" 2>/dev/null | glibc_need -)
                        if [ -n "${MEILI_NEED}" ] && ! glibc_too_new "${MEILI_NEED}"; then MEILI_FOUND="${cand}"; break; fi
                    done
                    if [ -n "${MEILI_FOUND}" ]; then
                        TAG="${MEILI_FOUND}"; URL="${CAND_URL}"
                        log "Using Meilisearch ${TAG}, the newest release built for this host's glibc."
                    else
                        warn "No glibc-compatible Meilisearch release found; trying ${TAG} anyway."
                    fi
                fi
                ;;
            esac
            if fetch "${URL}" "${INSTALL_DIR}/meilisearch"; then
                seal_binary "${INSTALL_DIR}/meilisearch" \
                    || { rm -f "${INSTALL_DIR}/meilisearch"; warn "Meilisearch seal failed."; }
                ok "Meilisearch ${TAG} installed."
            else
                rm -f "${INSTALL_DIR}/meilisearch"
                warn "Meilisearch ${TAG} download failed; container-baked binary (if any) will serve."
            fi
        fi
        ;;

    qdrant)
        ensure_single_binary_version "qdrant"
        TAG="${RESOLVED}"
        { [ -z "${TAG}" ] || [ "${TAG}" = "latest" ]; } && TAG=$(gh_latest_tag "qdrant/qdrant")
        [ -z "${TAG}" ] && TAG="v1.12.1"
        [[ "${TAG}" != v* ]] && TAG="v${TAG}"
        if [ ! -x "${INSTALL_DIR}/qdrant" ]; then
            # Prefer STATIC musl builds: immune to host glibc age (recent qdrant
            # gnu builds require GLIBC 2.38+, older bases ship 2.35).
            q_musl="x86_64-unknown-linux-musl"
            [ -n "${ARCH_MUSL:-}" ] && q_musl="${ARCH_MUSL}"
            urls=(
                "https://github.com/qdrant/qdrant/releases/download/${TAG}/qdrant-${q_musl}.tar.gz"
                "https://github.com/qdrant/qdrant/releases/download/${TAG}/qdrant-${ARCH_ALT}-unknown-linux-gnu.tar.gz"
            )
            installed=0; u=""
            for u in "${urls[@]}"; do
                probe_url "${u}" || continue
                if fetch "${u}" - 2>/dev/null | tar -xz -C "${INSTALL_DIR}/"; then
                    if seal_binary "${INSTALL_DIR}/qdrant" \
                       && "${INSTALL_DIR}/qdrant" --version >/dev/null 2>&1; then
                        installed=1
                        ok "Qdrant ${TAG} installed ($(basename "${u%%.tar.gz}") style)."
                        break
                    fi
                    rm -f "${INSTALL_DIR}/qdrant"
                fi
            done
            [ "${installed}" = "1" ] || warn "Qdrant ${TAG} could not be provisioned compatibly; baked binary (if any) will serve."
        fi
        ;;

    typesense)
        ensure_single_binary_version "typesense-server"
        TAG="${RESOLVED#v}"
        { [ -z "${TAG}" ] || [ "${TAG}" = "latest" ]; } && TAG=$(gh_latest_tag "typesense/typesense" | sed 's/^v//')
        [ -z "${TAG}" ] && TAG="27.0"
        if [ ! -x "${INSTALL_DIR}/typesense-server" ]; then
            URL="https://dl.typesense.org/releases/${TAG}/typesense-server-${TAG}-linux-${ARCH_TYPE}.tar.gz"
            if fetch "${URL}" - 2>/dev/null | tar -xz -C "${INSTALL_DIR}/"; then
                seal_binary "${INSTALL_DIR}/typesense-server"
                ok "Typesense v${TAG} installed."
            else rm -f "${INSTALL_DIR}/typesense-server"; warn "Typesense v${TAG} download failed; baked binary (if any) will serve."; fi
        fi
        ;;

    minio)
        if [ ! -x "${INSTALL_DIR}/minio" ]; then
            URL="https://dl.min.io/server/minio/release/linux-${ARCH_TYPE}/minio"
            [ -n "${RESOLVED}" ] && [ "${RESOLVED}" != "latest" ] && URL="https://dl.min.io/server/minio/release/linux-${ARCH_TYPE}/archive/minio.${RESOLVED}"
            if fetch "${URL}" "${INSTALL_DIR}/minio"; then
                seal_binary "${INSTALL_DIR}/minio"
                ok "MinIO ${RESOLVED} installed."
            else
                # dl.min.io stopped serving community downloads (project
                # archived, 410 Gone); official binaries remain on GitHub
                # release assets. 'latest' pins to the last release that
                # shipped assets there.
                gh_tag="${RESOLVED}"
                { [ -z "${gh_tag}" ] || [ "${gh_tag}" = "latest" ]; } && gh_tag="RELEASE.2025-09-07T16-13-09Z"
                URL="https://github.com/minio/minio/releases/download/${gh_tag}/minio.linux-${ARCH_TYPE}.${gh_tag}"
                if fetch "${URL}" "${INSTALL_DIR}/minio"; then
                    seal_binary "${INSTALL_DIR}/minio"
                    ok "MinIO ${gh_tag} installed (GitHub mirror; dl.min.io community downloads are discontinued)."
                else rm -f "${INSTALL_DIR}/minio"; warn "MinIO download failed; baked binary (if any) will serve."; fi
            fi
        fi
        ;;

    victoriametrics)
        TAG="${RESOLVED}"
        { [ -z "${TAG}" ] || [ "${TAG}" = "latest" ]; } && TAG=$(gh_latest_tag "VictoriaMetrics/VictoriaMetrics")
        [ -z "${TAG}" ] && TAG="v1.108.0"
        [[ "${TAG}" != v* ]] && TAG="v${TAG}"
        if [ ! -x "${INSTALL_DIR}/victoria-metrics-prod" ]; then
            URL="https://github.com/VictoriaMetrics/VictoriaMetrics/releases/download/${TAG}/victoria-metrics-linux-${ARCH_TYPE}-${TAG}.tar.gz"
            if fetch "${URL}" - 2>/dev/null | tar -xz -C "${INSTALL_DIR}/"; then
                chmod +x "${INSTALL_DIR}/victoria-metrics-prod" 2>/dev/null || true
                ok "VictoriaMetrics ${TAG} installed."
            else warn "VictoriaMetrics ${TAG} download failed."; fi
        fi
        ;;

    prometheus)
        TAG="${RESOLVED}"; [[ "${TAG}" != v* ]] && TAG="v${TAG}"
        { [ -z "${TAG}" ] || [ "${TAG}" = "latest" ]; } && TAG=$(gh_latest_tag "prometheus/prometheus")
        PV="${TAG#v}"
        gh_release_install "prometheus/prometheus" "prometheus-${PV}\.linux-${ARCH_ALT}\.tar\.gz" "prometheus" "prometheus" "${PV}" \
            || warn "Prometheus download failed."
        ;;

    consul)
        CV="${RESOLVED#v}"
        if [ -z "${CV}" ] || [ "${CV}" = "latest" ]; then
            # releases.hashicorp.com index: newest directory wins (no API quota)
            CV=$(fetch "https://releases.hashicorp.com/consul/" - 2>/dev/null | grep -oE 'consul_[0-9]+\.[0-9]+\.[0-9]+/' | sort -V | tail -n1)
            CV="${CV#consul_}"; CV="${CV%/}"
            [ -z "${CV}" ] && CV="1.20.1"
        fi
        if [ ! -x "${INSTALL_DIR}/consul" ]; then
            URL="https://releases.hashicorp.com/consul/${CV}/consul_${CV}_linux_${ARCH_ALT}.zip"
            tmp_zip=$(stage_file)
            if fetch "${URL}" "${tmp_zip}" && unzip -q -o "${tmp_zip}" consul -d "${INSTALL_DIR}/"; then
                chmod +x "${INSTALL_DIR}/consul"
                ok "Consul ${CV} installed."
            else warn "Consul ${CV} download failed."; fi
            rm -f "${tmp_zip}"
        fi
        ;;

    loki)
        gh_release_install "grafana/loki" "loki-linux-${ARCH_ALT}\.zip" "loki" "loki" "${RESOLVED#v}" \
            || warn "Loki download failed."
        ;;

    kafka)
        ensure_java || true
        KV="${RESOLVED#v}"
        { [ -z "${KV}" ] || [ "${KV}" = "latest" ]; } && { KV=$(gh_latest_tag "apache/kafka"); KV="${KV#kafka-}"; }
        ka_base="${SERVER_DIR:-$(pwd)}/opt/kafka"
        if [ ! -x "${ka_base}/bin/kafka-server-start.sh" ]; then
            disk_preflight_mb 1200 || fail "Insufficient disk space in ${INSTALL_DIR}: needs ~1200 MB free."
            for ku in \
                "https://downloads.apache.org/kafka/${KV}/kafka_2.13-${KV}.tgz" \
                "https://archive.apache.org/dist/kafka/${KV}/kafka_2.13-${KV}.tgz"; do
                tmp_tar=$(stage_file)
                if fetch "${ku}" "${tmp_tar}"; then
                    mkdir -p "${ka_base}"
                    tar -xzf "${tmp_tar}" -C "${ka_base}" --strip-components=1
                    ok "Kafka ${KV} installed (KRaft mode, bundled scripts)."
                    rm -f "${tmp_tar}"
                    break
                fi
                rm -f "${tmp_tar}"
            done
            [ -x "${ka_base}/bin/kafka-server-start.sh" ] || warn "Kafka download failed."
        fi
        ;;

    ferretdb)
        TAG="${RESOLVED}"
        { [ -z "${TAG}" ] || [ "${TAG}" = "latest" ]; } && TAG=$(gh_latest_tag "FerretDB/FerretDB")
        [ -z "${TAG}" ] && TAG="v1.21.0"
        [[ "${TAG}" != v* ]] && TAG="v${TAG}"
        if [ ! -x "${INSTALL_DIR}/ferretdb" ]; then
            URL="https://github.com/FerretDB/FerretDB/releases/download/${TAG}/ferretdb-linux-${ARCH_TYPE}.tar.gz"
            if fetch "${URL}" - 2>/dev/null | tar -xz -C "${INSTALL_DIR}/"; then
                chmod +x "${INSTALL_DIR}/ferretdb" 2>/dev/null || true
                ok "FerretDB installed."
            else warn "FerretDB ${TAG} download failed."; fi
        fi
        ;;

    clickhouse)
        if [ ! -x "${INSTALL_DIR}/clickhouse" ]; then
            V="${RESOLVED}"
            ch_arch="amd64"; [ "${ARCH_TYPE}" = "arm64" ] && ch_arch="aarch64"
            if [ -n "${V}" ] && [ "${V}" != "latest" ]; then
                log "Installing ClickHouse ${V} (official tgz)..."
                URL="https://packages.clickhouse.com/tgz/stable/clickhouse-common-static-${V}-${ch_arch}.tgz"
                tmp_tgz=$(stage_file)
                if fetch "${URL}" "${tmp_tgz}"; then
                    ext="${INSTALL_DIR}/.chx.$$"; mkdir -p "${ext}"
                    tar -xzf "${tmp_tgz}" -C "${ext}" 2>/dev/null || true
                    find "${ext}" -type f -name clickhouse -exec cp -f {} "${INSTALL_DIR}/clickhouse" \; 2>/dev/null || true
                    rm -rf "${ext}" "${tmp_tgz}"
                else
                    rm -f "${tmp_tgz}"
                    warn "ClickHouse ${V} tgz failed; trying single-binary installer..."
                    curl -fsSL https://clickhouse.com/ 2>/dev/null | sh >&2 || true
                    [ -f ./clickhouse ] && mv -f ./clickhouse "${INSTALL_DIR}/clickhouse" 2>/dev/null || true
                fi
            else
                log "Installing ClickHouse (latest single binary)..."
                curl -fsSL https://clickhouse.com/ 2>/dev/null | sh >&2 || true
                [ -f ./clickhouse ] && mv -f ./clickhouse "${INSTALL_DIR}/clickhouse" 2>/dev/null || true
            fi
            chmod +x "${INSTALL_DIR}/clickhouse" 2>/dev/null || true
        fi
        ;;

    postgresql) install_postgresql || exit 1 ;;

    mariadb)    install_mariadb    || exit 1 ;;

    mysql)      install_mysql      || exit 1 ;;

    mongodb|mongo) install_mongodb    || exit 1 ;;

    redis|valkey|keydb|memcached|dragonfly) install_redis_family || exit 1 ;;

    # ---------------- Extended catalog (55+ engines) -------------------------
    cockroachdb|cockroach)
        gh_release_install "cockroachdb/cockroach" "linux-${ARCH_ALT}" "cockroach" "cockroach" || warn "CockroachDB download failed."
        ;;

    yugabytedb|yugabyte)
        yb_base="${SERVER_DIR:-$(pwd)}/opt/yugabyte"
        if [ ! -x "${yb_base}/bin/yugabyted" ]; then
            YV="${RESOLVED#v}"
            suffix="linux-x86_64"; [ "${ARCH_TYPE}" = "arm64" ] && suffix="linux-aarch64"
            disk_preflight_mb 3000 || fail "Insufficient disk space in ${INSTALL_DIR}: needs ~3000 MB free."
            URL="https://software.yugabyte.com/releases/${YV}/yugabyte-${YV}-${suffix}.tar.gz"
            tmp_tar=$(stage_file)
            if fetch "${URL}" "${tmp_tar}"; then
                mkdir -p "${yb_base}"
                tar -xzf "${tmp_tar}" -C "${yb_base}" --strip-components=1
                ok "YugabyteDB ${YV} installed."
            else warn "YugabyteDB download failed."; fi
            rm -f "${tmp_tar}"
        fi
        ;;

    tidb)
        tb_base="${SERVER_DIR:-$(pwd)}/opt/tidb"
        if [ ! -x "${tb_base}/bin/tidb-server" ]; then
            TV="${RESOLVED#v}"
            URL="https://download.pingcap.org/tidb-v${TV}-linux-${ARCH_ALT}.tar.gz"
            tmp_tar=$(stage_file)
            if fetch "${URL}" "${tmp_tar}"; then
                mkdir -p "${tb_base}"
                tar -xzf "${tmp_tar}" -C "${tb_base}" --strip-components=2
                ok "TiDB ${TV} installed."
            else warn "TiDB download failed."; fi
            rm -f "${tmp_tar}"
        fi
        ;;

    dolt)
        gh_release_install "dolthub/dolt" "install/dolt-linux-${ARCH_TYPE}" "dolt" "dolt" || warn "Dolt download failed."
        ;;

    etcd)
        gh_release_install "etcd-io/etcd" "etcd-v.*linux-${ARCH_ALT}" "etcd" "etcd" || warn "etcd download failed."
        gh_release_install "etcd-io/etcd" "etcd-v.*linux-${ARCH_ALT}" "etcdctl" "etcdctl" || true
        ;;

    nats)
        gh_release_install "nats-io/nats-server" "nats-server-v.*linux-${ARCH_ALT}" "nats-server" "nats-server" || warn "NATS download failed."
        ;;

    immudb)
        gh_release_install "codenotary/immudb" "immudb-linux-${ARCH_ALT}" "immudb" "immudb" || warn "immudb download failed."
        ;;

    dgraph)
        gh_release_install "dgraph-io/dgraph" "dgraph.*linux-amd64|linux-amd64.*dgraph" "dgraph" "dgraph" || warn "Dgraph download failed."
        ;;

    aerospike)
        as_base="${SERVER_DIR:-$(pwd)}/opt/aerospike"
        case "${ARCH_TYPE}" in amd64|arm64) : ;; *)
            warn "Aerospike publishes binaries for amd64/arm64 only; skipping on ${ARCH_TYPE}."
            mark_engine_ready; exit 0 ;;
        esac
        if [ ! -x "${as_base}/bin/aerospike" ]; then
            AV="${RESOLVED}"
            downloaded=0
            for art in ubuntu2204 ubuntu2004 el8 tgz; do
                URL="https://www.aerospike.com/download/server/${AV}/artifact/${art}"
                tmp_dl=$(stage_file)
                if fetch "${URL}" "${tmp_dl}" && dpkg-deb -I "${tmp_dl}" >/dev/null 2>&1; then
                    mkdir -p "${as_base}/pkg"
                    dpkg-deb -x "${tmp_dl}" "${as_base}/pkg"
                    find "${as_base}/pkg" -name aerospike -type f -exec cp -f {} "${as_base}/" \; 2>/dev/null || true
                    downloaded=1
                elif [ "${downloaded}" = "0" ] && [ -s "${tmp_dl}" ] && tar -tzf "${tmp_dl}" >/dev/null 2>&1; then
                    mkdir -p "${as_base}"
                    tar -xzf "${tmp_dl}" -C "${as_base}" --strip-components=1
                    downloaded=1
                fi
                rm -f "${tmp_dl}"
                [ "${downloaded}" = "1" ] && break
            done
            [ "${downloaded}" = "1" ] && ok "Aerospike ${AV} installed." || warn "Aerospike download failed."
        fi
        ;;

    cassandra)
        cs_base="${SERVER_DIR:-$(pwd)}/opt/cassandra"
        if [ ! -x "${cs_base}/bin/cassandra" ]; then
            ensure_java || true
            CV="${RESOLVED}"
            URL="https://archive.apache.org/dist/cassandra/${CV}/apache-cassandra-${CV}-bin.tar.gz"
            tmp_tar=$(stage_file)
            if fetch "${URL}" "${tmp_tar}"; then
                mkdir -p "${cs_base}"
                tar -xzf "${tmp_tar}" -C "${cs_base}" --strip-components=1
                ok "Cassandra ${CV} installed."
            else warn "Cassandra download failed."; fi
            rm -f "${tmp_tar}"
        fi
        ;;

    arangodb)
        ag_base="${SERVER_DIR:-$(pwd)}/opt/arangodb"
        if [ ! -x "${ag_base}/sbin/arangod" ] && [ ! -x "${ag_base}/usr/sbin/arangod" ] && [ ! -x "${ag_base}/bin/arangod" ]; then
            GV="${RESOLVED#v}"
            series="${GV%%.*}"
            urls=("https://download.arangodb.com/arangodb${series}/Community/Linux/x86_64/arangodb3-linux-${GV}.tar.gz")
            [ "${ARCH_TYPE}" = "arm64" ] && urls=("https://download.arangodb.com/arangodb${series}/Community/Linux/aarch64/arangodb3-linux-${GV}_aarch64.tar.gz" "https://download.arangodb.com/arangodb${series}/Community/Linux/x86_64/arangodb3-linux-${GV}.tar.gz")
            downloaded=0
            for URL in "${urls[@]}"; do
                tmp_tar=$(stage_file)
                if fetch "${URL}" "${tmp_tar}"; then
                    mkdir -p "${ag_base}"
                    tar -xzf "${tmp_tar}" -C "${ag_base}" --strip-components=1
                    downloaded=1
                fi
                rm -f "${tmp_tar}"
                [ "${downloaded}" = "1" ] && break
            done
            [ "${downloaded}" = "1" ] && ok "ArangoDB ${GV} installed." || warn "ArangoDB download failed."
        fi
        ;;

    neo4j)
        nj_base="${SERVER_DIR:-$(pwd)}/opt/neo4j"
        if [ ! -x "${nj_base}/bin/neo4j" ]; then
            NV="${RESOLVED#v}"
            ensure_java || true
            URL="https://dist.neo4j.org/neo4j-community-${NV}-unix.tar.gz"
            tmp_tar=$(stage_file)
            if fetch "${URL}" "${tmp_tar}"; then
                mkdir -p "${nj_base}"
                tar -xzf "${tmp_tar}" -C "${nj_base}" --strip-components=1
                ok "Neo4j Community ${NV} installed."
            else warn "Neo4j download failed."; fi
            rm -f "${tmp_tar}"
        fi
        ;;

    influxdb)
        gh_release_install "influxdata/influxdb" "influxdb2-[0-9].*linux_${ARCH_ALT}" "influxd" "influxd" || warn "InfluxDB download failed."
        ;;

    questdb)
        qd_base="${INSTALL_DIR}/questdb"
        if [ ! -d "${qd_base}" ]; then
            QV="${RESOLVED#v}"
            URL="https://github.com/questdb/questdb/releases/download/${QV}/questdb-${QV}-jdk17-bin.tar.gz"
            tmp_tar=$(stage_file)
            if fetch "${URL}" "${tmp_tar}"; then
                mkdir -p "${qd_base}"
                tar -xzf "${tmp_tar}" -C "${qd_base}" --strip-components=1
                ok "QuestDB ${QV} installed (bundled JDK)."
            else warn "QuestDB download failed."; fi
            rm -f "${tmp_tar}"
        fi
        ;;

    elasticsearch)
        es_base="${SERVER_DIR:-$(pwd)}/opt/elasticsearch"
        if [ ! -x "${es_base}/bin/elasticsearch" ]; then
            EV="${RESOLVED#v}"
            es_arch="x86_64"; [ "${ARCH_TYPE}" = "arm64" ] && es_arch="aarch64"
            disk_preflight_mb 1500 || fail "Insufficient disk space in ${INSTALL_DIR}: needs ~1500 MB free."
            URL="https://artifacts.elastic.co/downloads/elasticsearch/elasticsearch-${EV}-linux-${es_arch}.tar.gz"
            tmp_tar=$(stage_file)
            if fetch "${URL}" "${tmp_tar}"; then
                mkdir -p "${es_base}"
                tar -xzf "${tmp_tar}" -C "${es_base}" --strip-components=1
                ok "Elasticsearch ${EV} installed (bundled JDK)."
            else warn "Elasticsearch download failed."; fi
            rm -f "${tmp_tar}"
        fi
        ;;

    opensearch)
        os_base="${SERVER_DIR:-$(pwd)}/opt/opensearch"
        if [ ! -x "${os_base}/bin/opensearch" ]; then
            OV="${RESOLVED#v}"
            os_arch="x64"; [ "${ARCH_TYPE}" = "arm64" ] && os_arch="arm64"
            disk_preflight_mb 1500 || fail "Insufficient disk space in ${INSTALL_DIR}: needs ~1500 MB free."
            URL="https://artifacts.opensearch.org/releases/bundle/opensearch/${OV}/opensearch-${OV}-linux-${os_arch}.tar.gz"
            tmp_tar=$(stage_file)
            if fetch "${URL}" "${tmp_tar}"; then
                mkdir -p "${os_base}"
                tar -xzf "${tmp_tar}" -C "${os_base}" --strip-components=1
                ok "OpenSearch ${OV} installed (bundled JDK)."
            else warn "OpenSearch download failed."; fi
            rm -f "${tmp_tar}"
        fi
        ;;

    solr)
        sl_base="${SERVER_DIR:-$(pwd)}/opt/solr"
        if [ ! -x "${sl_base}/bin/solr" ]; then
            SV="${RESOLVED}"
            ensure_java || true
            URL="https://archive.apache.org/dist/lucene/solr/${SV}/solr-${SV}.tgz"
            tmp_tar=$(stage_file)
            if fetch "${URL}" "${tmp_tar}"; then
                mkdir -p "${sl_base}"
                tar -xzf "${tmp_tar}" -C "${sl_base}" --strip-components=1
                ok "Solr ${SV} installed."
            else warn "Solr download failed."; fi
            rm -f "${tmp_tar}"
        fi
        ;;

    orientdb)
        ob_base="${SERVER_DIR:-$(pwd)}/opt/orientdb"
        if [ ! -x "${ob_base}/bin/server.sh" ]; then
            BV="${RESOLVED}"
            [[ "${BV}" != v* ]] && BV="v${BV}"
            ensure_java || true
            URL="https://github.com/orientechnologies/orientdb/releases/download/${BV}/orientdb-${BV#v}.tar.gz"
            tmp_tar=$(stage_file)
            if fetch "${URL}" "${tmp_tar}"; then
                mkdir -p "${ob_base}"
                tar -xzf "${tmp_tar}" -C "${ob_base}" --strip-components=1
                chmod +x "${ob_base}/bin/"*.sh 2>/dev/null || true
                ok "OrientDB ${BV} installed."
            else warn "OrientDB download failed."; fi
            rm -f "${tmp_tar}"
        fi
        ;;

    ravendb)
        rv_base="${SERVER_DIR:-$(pwd)}/opt/ravendb"
        if [ ! -d "${rv_base}/Server" ]; then
            RVV="${RESOLVED}"
            rv_arch="x64"; [ "${ARCH_TYPE}" = "arm64" ] && rv_arch="arm64"
            URL="https://github.com/ravendb/ravendb/releases/download/${RVV}/linux/${RVV}-linux-${rv_arch}.tar.bz2"
            probe_url "${URL}" || URL="https://github.com/ravendb/ravendb/releases/download/${RVV}/RavenDB-${RVV}-linux-${rv_arch}.tar.bz2"
            tmp_tar=$(stage_file)
            if fetch "${URL}" "${tmp_tar}"; then
                mkdir -p "${rv_base}"
                tar -xjf "${tmp_tar}" -C "${rv_base}"
                ok "RavenDB ${RVV} installed."
            else warn "RavenDB download failed."; fi
            rm -f "${tmp_tar}"
        fi
        ;;

    milvus)
        gh_release_install "milvus-io/milvus" "milvus-standalone-embed|milvus.*linux-${ARCH_ALT}|linux_${ARCH_ALT}" "milvus" "milvus" \
            || warn "Milvus standalone binary unavailable upstream; use the Docker variant or CUSTOM_DOWNLOAD_URL."
        ;;

    weaviate)
        gh_release_install "weaviate-io/weaviate" "linux-${ARCH_ALT}" "weaviate" "weaviate" || warn "Weaviate download failed."
        ;;

    quickwit)
        qw_inner="quickwit"
        gh_release_install "quickwit-oss/quickwit" "x86_64-unknown-linux-gnu|aarch64-unknown-linux-gnu" "quickwit" "quickwit" || warn "Quickwit download failed."
        ;;

    manticoresearch|manticore)
        mc_base="${INSTALL_DIR}"
        if [ ! -x "${mc_base}/searchd" ]; then
            MV="${RESOLVED#v}"
            deb_arch="amd64"; [ "${ARCH_TYPE}" = "arm64" ] && deb_arch="arm64"
            fetched=0
            for du in \
                "https://github.com/manticoresoftware/manticoresearch/releases/download/${MV}/manticore-${MV}-${deb_arch}.deb" \
                "https://github.com/manticoresoftware/manticoresearch/releases/download/${MV}/manticore-${MV}-jammy_${deb_arch}.deb" \
                "https://github.com/manticoresoftware/manticoresearch/releases/download/${MV}/manticore-${MV}-focal_${deb_arch}.deb"; do
                tmp_deb=$(stage_file)
                if fetch "${du}" "${tmp_deb}" && dpkg-deb -x "${tmp_deb}" "${mc_base}/.mdx"; then
                    find "${mc_base}/.mdx" \( -name searchd -o -name indexer \) -type f -exec cp -f {} "${mc_base}/" \; 2>/dev/null || true
                    fetched=1
                fi
                rm -rf "${mc_base}/.mdx" "${tmp_deb}"
                [ "${fetched}" = "1" ] && break
            done
            [ "${fetched}" = "1" ] && ok "Manticore Search ${MV} installed." || warn "Manticore Search download failed."
        fi
        ;;

    seaweedfs|weed)
        gh_release_install "seaweedfs/seaweedfs" "linux_${ARCH_ALT}" "weed" "weed" || warn "SeaweedFS download failed."
        ;;

    garage)
        GTAG="${RESOLVED}"
        [[ "${GTAG}" != v* ]] && GTAG="v${GTAG}"
        g_target="x86_64-unknown-linux-musl"
        [ "${ARCH_TYPE}" = "arm64" ] && g_target="aarch64-unknown-linux-musl"
        if [ ! -x "${INSTALL_DIR}/garage" ]; then
            URL="https://garagehq.deuxfleurs.fr/_releases/${GTAG}/${g_target}/garage"
            if fetch "${URL}" "${INSTALL_DIR}/garage"; then
                chmod +x "${INSTALL_DIR}/garage"
                ok "Garage ${GTAG} installed."
            else warn "Garage download failed (${URL})."; fi
        fi
        ;;

    libsql|sqld)
        gh_release_install "tursodatabase/libsql" "sqld.*linux-x86_64|sqld.*linux-aarch64" "sqld" "sqld" || warn "libSQL server download failed."
        ;;

    rethinkdb)
        rt_base="${INSTALL_DIR}"
        if [ ! -x "${rt_base}/rethinkdb" ]; then
            RTV="${RESOLVED}"
            deb_suffix="amd64~jammy"; [ "${ARCH_TYPE}" = "arm64" ] && deb_suffix="arm64~jammy"
            case "${ARCH_TYPE}" in amd64|arm64) : ;; *)
                warn "RethinkDB publishes packages for amd64/arm64 only; skipping on ${ARCH_TYPE}."
                mark_engine_ready; exit 0 ;;
            esac
            deb_url="https://download.rethinkdb.com/repository/ubuntu-22.04/pool/r/rethinkdb/rethinkdb_${RTV}_${deb_suffix}.deb"
            tmp_deb=$(stage_file)
            if fetch "${deb_url}" "${tmp_deb}" && dpkg-deb -x "${tmp_deb}" "${rt_base}/.rdx"; then
                find "${rt_base}/.rdx" -name rethinkdb -type f -exec cp -f {} "${rt_base}/rethinkdb" \; 2>/dev/null || true
                chmod +x "${rt_base}/rethinkdb" 2>/dev/null || true
                ok "RethinkDB ${RTV} installed."
            else warn "RethinkDB package download failed."; fi
            rm -rf "${rt_base}/.rdx" "${tmp_deb}"
        fi
        ;;

    custom)
        if [ -n "${CUSTOM_DOWNLOAD_URL:-}" ]; then
            fetch "${CUSTOM_DOWNLOAD_URL}" "${INSTALL_DIR}/${CUSTOM_BINARY_NAME:-server}"
            chmod +x "${INSTALL_DIR}/${CUSTOM_BINARY_NAME:-server}"
            ok "Custom engine ready."
        fi
        ;;

    *)
        log "Engine '${ENGINE}' uses container-provided binaries (no versioned installer needed)."
        ;;
esac

mark_engine_ready
exit 0
