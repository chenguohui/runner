#!/usr/bin/env bash
#
# Upgrade a self-hosted LoongArch runner in place to a published release.
#
#   ./upgrade-runner.sh --abi abi1.0 --mode native --dir ~/actions-runner-abi1
#   ./upgrade-runner.sh --abi abi2.0 --mode docker --container loongarch-abi2.0
#   ./upgrade-runner.sh --abi abi2.0 --mode docker --container loongarch-abi2.0 --check
#
# What it does:
#   * figures out the target version (newest v<ver>-loongarch64 release, or --version),
#   * downloads actions-runner-linux-loongarch64-<ver>-<abi>.tar.gz + .sha256 into
#     the asset cache and verifies the checksum,
#   * saves .runner / .credentials* / .env / .path / .service to a backup dir
#     OUTSIDE the install tree (the tarball never contains them, so a plain
#     extract-over keeps the registration, but a backup makes rollback trivial),
#   * stops the runner, extracts the package over the install tree, starts it,
#     and prints the version before and after.
#
# Modes:
#   native  runner installed directly on the machine (lns8 / ABI1.0), restarted
#           through its own svc.sh (systemd)
#   docker  runner inside a container (lns23 / ABI2.0), restarted with docker
#
# The script is safe to re-run: if the installed version already matches the
# target it does nothing unless --force is given. It does NOT touch the runner
# registration, the work folder or the diagnostics folder.

set -Eeuo pipefail
trap 'rc=$?; echo "::error::upgrade-runner.sh failed at line $LINENO (status $rc)" >&2' ERR

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

ABI=""
MODE=""
VERSION=""
DIR=""
CONTAINER=""
CACHE_DIR="${CACHE_DIR:-/srv/loongarch-cache}"
REPO="${REPO:-chenguohui/runner}"
PROXY=""
FORCE=0
CHECK_ONLY=0
SUDO="sudo"

usage() { sed -n '2,33p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --abi)       ABI="${2:?}"; shift 2 ;;
        --mode)      MODE="${2:?}"; shift 2 ;;
        --version)   VERSION="${2:?}"; shift 2 ;;
        --dir)       DIR="${2:?}"; shift 2 ;;
        --container) CONTAINER="${2:?}"; shift 2 ;;
        --cache)     CACHE_DIR="${2:?}"; shift 2 ;;
        --proxy)     PROXY="${2:?}"; shift 2 ;;
        --force)     FORCE=1; shift ;;
        --check)     CHECK_ONLY=1; shift ;;
        --no-sudo)   SUDO=""; shift ;;
        -h|--help)   usage; exit 0 ;;
        *)           echo "ERROR: unknown argument $1" >&2; exit 1 ;;
    esac
done

log()  { echo "==> $*"; }
die()  { echo "::error::$*"; echo "ERROR: $*" >&2; exit 1; }

[[ -n "$ABI" ]] || die "--abi is required (abi1.0|abi2.0)"
[[ "$ABI" == abi1.0 || "$ABI" == abi2.0 ]] || die "unknown abi: $ABI"

# ------------------------------------------------------------------- target version
if [[ -z "$VERSION" ]]; then
    log "looking up the newest -loongarch64 release"
    VERSION=$(curl -fsSL --max-time 30 -H 'Accept: application/vnd.github+json' \
        "https://api.github.com/repos/$REPO/releases?per_page=30" 2>/dev/null \
        | sed -n 's/.*"tag_name": *"v\([0-9][0-9.]*\)-loongarch64".*/\1/p' | head -1) || true
    [[ -n "$VERSION" ]] || die "could not determine the newest release (GitHub API rate limit?); pass --version"
fi
TAG="v${VERSION}-loongarch64"
PKG_NAME="actions-runner-linux-loongarch64-${VERSION}-${ABI}.tar.gz"
BASE_URL="https://github.com/$REPO/releases/download/$TAG"

# ------------------------------------------------------------------- layout / mode
if [[ -z "$MODE" ]]; then
    if [[ -n "$CONTAINER" ]]; then MODE=docker; else MODE=native; fi
fi

case "$MODE" in
    native)
        DIR="${DIR:-$HOME/actions-runner-${ABI}}"
        [[ -d "$DIR" ]] || die "runner directory not found: $DIR"
        RUNNER_DIR="$DIR"
        current_version() { (cd "$RUNNER_DIR" && ./bin/Runner.Listener --version 2>/dev/null) || echo "unknown"; }
        stop_runner() {
            if [[ -f "$RUNNER_DIR/.service" ]]; then
                log "stopping $RUNNER_DIR via svc.sh"
                (cd "$RUNNER_DIR" && $SUDO ./svc.sh stop) || log "WARNING: svc.sh stop failed (continuing)"
            else
                log "no .service file: expecting the runner to be stopped manually"
            fi
        }
        start_runner() {
            if [[ -f "$RUNNER_DIR/.service" ]]; then
                log "starting $RUNNER_DIR via svc.sh"
                (cd "$RUNNER_DIR" && $SUDO ./svc.sh start) || die "svc.sh start failed"
            fi
        }
        install_package() {
            log "extracting $(basename "$PKG") over $RUNNER_DIR"
            tar -xzf "$PKG" -C "$RUNNER_DIR"
        }
        ;;
    docker)
        [[ -n "$CONTAINER" ]] || die "--container is required in docker mode"
        DIR="${DIR:-/home/runner}"
        RUNNER_DIR="$DIR"
        docker inspect "$CONTAINER" >/dev/null 2>&1 || die "container not found: $CONTAINER"
        current_version() { docker exec "$CONTAINER" "$RUNNER_DIR/bin/Runner.Listener" --version 2>/dev/null || echo "unknown"; }
        stop_runner() { log "stopping container $CONTAINER"; docker stop "$CONTAINER" >/dev/null; }
        start_runner() { log "starting container $CONTAINER"; docker start "$CONTAINER" >/dev/null; }
        install_package() {
            # docker exec needs a running container, and overwriting the
            # executables of the running listener fails with ETXTBSY, so unpack
            # on the host and copy the tree into the stopped container.
            local tmp
            tmp=$(mktemp -d "${TMPDIR:-/tmp}/loongarch-upgrade.XXXXXX")
            log "extracting $(basename "$PKG") on the host"
            tar -xzf "$PKG" -C "$tmp"
            log "copying the tree into $CONTAINER:$RUNNER_DIR"
            docker cp -a "$tmp/." "$CONTAINER:$RUNNER_DIR" >/dev/null
            rm -rf "$tmp"
        }
        ;;
    *) die "unknown mode: $MODE (native|docker)" ;;
esac

# Extracting a package over an existing install keeps files/directories that the
# new release no longer ships (upstream 2.339 dropped externals/node20). Prune
# top-level entries under externals/ that are absent from the package so the
# install tree matches the release; registration/work/diag are not touched.
prune_obsolete_externals() {
    local keep name
    keep=$(tar -tzf "$PKG" | awk -F/ '$1=="." && $2=="externals" && $3!="" {print $3}' | sort -u)
    if [[ "$MODE" == docker ]]; then
        while IFS= read -r name; do
            [[ -n "$name" ]] || continue
            if ! grep -qxF "$name" <<<"$keep"; then
                log "removing obsolete externals/$name"
                docker exec "$CONTAINER" rm -rf "$RUNNER_DIR/externals/$name"
            fi
        done < <(docker exec "$CONTAINER" ls -1 "$RUNNER_DIR/externals" 2>/dev/null || true)
    else
        while IFS= read -r name; do
            [[ -n "$name" ]] || continue
            if ! grep -qxF "$name" <<<"$keep"; then
                log "removing obsolete externals/$name"
                rm -rf "$RUNNER_DIR/externals/$name"
            fi
        done < <(ls -1 "$RUNNER_DIR/externals" 2>/dev/null || true)
    fi
}

log "abi=$ABI mode=$MODE target=$TAG dir=$RUNNER_DIR"
old_version=$(current_version)
log "current version: $old_version"

if [[ "$old_version" == "$VERSION" && $FORCE -eq 0 ]]; then
    log "already at $VERSION, nothing to do (use --force to reinstall)"
    exit 0
fi
[[ $CHECK_ONLY -eq 1 ]] && { log "--check only: would upgrade $old_version -> $VERSION"; exit 0; }

# ------------------------------------------------------------------- download
[[ -n "$PROXY" ]] && export http_proxy="$PROXY" https_proxy="$PROXY" \
    HTTP_PROXY="$PROXY" HTTPS_PROXY="$PROXY"
command -v sha256sum >/dev/null || die "sha256sum not found"

ASSET_DIR="$CACHE_DIR/assets"
mkdir -p "$ASSET_DIR" || die "cannot create $ASSET_DIR (pass --cache)"
PKG="$ASSET_DIR/$PKG_NAME"
WANT_SHA=$(curl -fsSL --retry 3 --connect-timeout 20 --max-time 60 \
    "$BASE_URL/$PKG_NAME.sha256" | awk '{print $1}')
[[ -n "$WANT_SHA" ]] || die "could not fetch $PKG_NAME.sha256"

if [[ ! -f "$PKG" ]] || ! echo "$WANT_SHA  $PKG" | sha256sum -c - >/dev/null 2>&1; then
    log "downloading $PKG_NAME"
    curl -fSL --retry 3 --connect-timeout 20 --speed-limit 1024 --speed-time 120 \
        -o "$PKG.part" "$BASE_URL/$PKG_NAME"
    echo "$WANT_SHA  $PKG.part" | sha256sum -c - >/dev/null \
        || { rm -f "$PKG.part"; die "checksum mismatch for $PKG_NAME"; }
    mv "$PKG.part" "$PKG"
fi
log "package ok: $PKG ($(du -h "$PKG" | cut -f1), sha256 $WANT_SHA)"

# ------------------------------------------------------------------- backup
STAMP=$(date +%Y%m%d-%H%M%S)
BACKUP_DIR="$CACHE_DIR/runner-backup/${TAG}-${ABI}-${STAMP}"
mkdir -p "$BACKUP_DIR"
log "backing up registration/config to $BACKUP_DIR"
if [[ "$MODE" == native ]]; then
    for f in .runner .credentials .credentials_rsaparams .env .path .service; do
        [[ -e "$RUNNER_DIR/$f" ]] && cp -a "$RUNNER_DIR/$f" "$BACKUP_DIR/" || true
    done
else
    docker exec "$CONTAINER" tar -cf - -C "$RUNNER_DIR" \
        .runner .credentials .credentials_rsaparams .env .path .service 2>/dev/null \
        | tar -xf - -C "$BACKUP_DIR" || true
fi

# ------------------------------------------------------------------- upgrade
stop_runner
install_package
start_runner
prune_obsolete_externals

sleep 3
new_version=$(current_version)
log "version now: $new_version"
[[ "$new_version" == "$VERSION" ]] || die "upgrade did not take effect (still $new_version); backup: $BACKUP_DIR"
log "done: $ABI runner is now $VERSION (backup: $BACKUP_DIR)"
