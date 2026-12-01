#!/usr/bin/env bash
#
# Create and start a self-hosted actions runner container for one LoongArch ABI.
#
#   ./setup-runner.sh --abi abi2.0 --token <REGISTRATION_TOKEN> \
#       [--name loongarch-abi2] [--labels linux,loongarch64,abi2.0] \
#       [--pkg /path/actions-runner-linux-loongarch64-2.338.2-abi2.0.tar.gz] \
#       [--cache /srv/loongarch-cache] [--state /srv/loongarch-runner/abi2.0] \
#       [--image loongarch-runner:abi2.0] [--recreate]
#
# What it does:
#   1. bakes an image = ABI base image + build dependencies + the runner package
#      + entrypoint.sh (skipped when the image already exists),
#   2. runs a container with the shared build cache and a per-runner state
#      directory mounted,
#   3. prints the registration log.
#
# The registration token is valid for one hour and is only used on the first
# start of a container; the token is not stored in the image.

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
LOONGARCH_DIR=$(cd "$SCRIPT_DIR/.." && pwd)

ABI=""
TOKEN="${RUNNER_TOKEN:-}"
NAME=""
LABELS=""
PKG=""
CACHE_DIR="${CACHE_DIR:-/srv/loongarch-cache}"
STATE_DIR=""
IMAGE=""
RECREATE=0
NO_START=0

die() { echo "ERROR: $*" >&2; exit 1; }

usage() { sed -n '2,30p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --abi)      ABI="${2:?}"; shift 2 ;;
        --token)    TOKEN="${2:?}"; shift 2 ;;
        --name)     NAME="${2:?}"; shift 2 ;;
        --labels)   LABELS="${2:?}"; shift 2 ;;
        --pkg)      PKG="${2:?}"; shift 2 ;;
        --cache)    CACHE_DIR="${2:?}"; shift 2 ;;
        --state)    STATE_DIR="${2:?}"; shift 2 ;;
        --image)    IMAGE="${2:?}"; shift 2 ;;
        --recreate) RECREATE=1; shift ;;
        --no-start) NO_START=1; shift ;;
        -h|--help)  usage; exit 0 ;;
        *)          die "unknown argument: $1" ;;
    esac
done

[[ -n "$ABI" ]] || die "--abi is required (abi1.0 or abi2.0)"
ENV_FILE="$LOONGARCH_DIR/$ABI.env"
[[ -f "$ENV_FILE" ]] || die "unknown ABI: $ENV_FILE"
# shellcheck disable=SC1090
. "$ENV_FILE"

NAME="${NAME:-loongarch-$ABI}"
LABELS="${LABELS:-linux,loongarch64,$ABI}"
STATE_DIR="${STATE_DIR:-/srv/loongarch-runner/$ABI}"
IMAGE="${IMAGE:-loongarch-runner:$ABI}"
URL="${RUNNER_URL:-https://github.com/chenguohui/runner}"

if [[ -z "$PKG" ]]; then
    PKG=$(ls -1t "$LOONGARCH_DIR"/../../.cache-loongarch/out/actions-runner-linux-loongarch64-*"$ABI".tar.gz 2>/dev/null | head -1 || true)
    [[ -n "$PKG" ]] || die "no package for $ABI found; pass --pkg"
fi
[[ -f "$PKG" ]] || die "package not found: $PKG"
PKG_DIR=$(cd "$(dirname "$PKG")" && pwd)
PKG_NAME=$(basename "$PKG")

mkdir -p "$CACHE_DIR" "$STATE_DIR/_work" "$STATE_DIR/_diag"

# ------------------------------------------------------------------- image
if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
    echo "==> building $IMAGE (base: $CONTAINER_IMAGE)"
    base="${BUILDER_IMAGE:-$CONTAINER_IMAGE}"
    tmp="build-$ABI-$$"
    docker rm -f "$tmp" >/dev/null 2>&1 || true
    docker run --name "$tmp" \
        -v "$PKG_DIR:/pkg:ro" \
        -v "$SCRIPT_DIR/entrypoint.sh:/entrypoint.sh:ro" \
        "$base" bash -c '
            set -euo pipefail
            if ! command -v git >/dev/null 2>&1; then
                for i in 1 2 3 4; do
                    dnf -y install --setopt=skip_if_unavailable=1 \
                        git curl tar patch findutils which libicu ca-certificates \
                        glibc-langpack-en libatomic jq procps >/dev/null 2>&1 && break
                    sleep 5
                done
            fi
            mkdir -p /home/runner
            tar -xzf "/pkg/'"$PKG_NAME"'" -C /home/runner
            cp /entrypoint.sh /home/runner-entrypoint.sh
            chmod +x /home/runner-entrypoint.sh /home/runner/config.sh /home/runner/run.sh
        '
    docker commit "$tmp" "$IMAGE" >/dev/null
    docker rm "$tmp" >/dev/null
    echo "==> image $IMAGE ready"
fi

[[ $NO_START -eq 1 ]] && { echo "==> image $IMAGE ready (not starting)"; exit 0; }

[[ -n "$TOKEN" ]] || die "--token (or RUNNER_TOKEN) is required to start the runner"

# --------------------------------------------------------------- container
if docker container inspect "$NAME" >/dev/null 2>&1; then
    if [[ $RECREATE -eq 1 ]]; then
        docker rm -f "$NAME" >/dev/null
    else
        die "container $NAME already exists (use --recreate to replace it)"
    fi
fi

proxy_args=()
for v in http_proxy https_proxy no_proxy HTTP_PROXY HTTPS_PROXY NO_PROXY; do
    [[ -n "${!v:-}" ]] && proxy_args+=(-e "$v")
done

echo "==> starting $NAME"
docker run -d --name "$NAME" --restart=always \
    --hostname "$NAME" \
    -v "$CACHE_DIR:$CACHE_DIR" \
    -v "$STATE_DIR/_work:/home/runner/_work" \
    -v "$STATE_DIR/_diag:/home/runner/_diag" \
    "${proxy_args[@]}" \
    -e RUNNER_ALLOW_RUNASROOT=1 \
    -e RUNNER_URL="$URL" \
    -e RUNNER_TOKEN="$TOKEN" \
    -e RUNNER_NAME="$NAME" \
    -e RUNNER_LABELS="$LABELS" \
    "$IMAGE" /home/runner-entrypoint.sh >/dev/null

sleep 8
docker logs --tail 30 "$NAME" || true
echo
echo "runner: $NAME  labels: $LABELS"
echo "cache : $CACHE_DIR  (mount the same path into both runners)"
echo "state : $STATE_DIR"
