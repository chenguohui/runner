#!/usr/bin/env bash
#
# Create the LoongArch release for an already-built version.
#
#   GITHUB_TOKEN=... RELEASE_TOKEN=... ./release.sh --version 2.338.2 [--draft true|false]
#
# Expected environment:
#   GITHUB_REPOSITORY   owner/repo (set by Actions)
#   GITHUB_TOKEN        token with contents:write (release + asset upload)
#   RELEASE_TOKEN       token with the `workflow` scope, used only to push the tag
#                       (see "why" below; falls back to unset and then the push
#                       is rejected for any version older than the default branch)
#   CACHE_DIR           same value as build.sh used (default ~/.cache/actions-runner-loongarch)
#   SRC_REPO            path to a clone that contains the upstream tag v<version>
#                       (defaults to this checkout)
#
# Behaviour:
#   * refuses to overwrite an existing tag or release,
#   * builds a snapshot commit = upstream tag tree + LoongArch patches, tags it
#     v<version>-loongarch64 and pushes the tag (no branch),
#   * creates the release and uploads every
#     actions-runner-linux-loongarch64-<version>-abi*.tar.gz from <cache>/out,
#     together with its .sha256 and .provenance.txt,
#   * a single tag/release carries both ABI assets because both ABIs are built
#     from the same patched tree. If an ABI ever needs its own code changes,
#     pass --tag-suffix -abi1.0 and release that ABI separately.
#
# Why RELEASE_TOKEN: the snapshot tree still contains the upstream
# .github/workflows/* files. For any version older than the default branch those
# files differ from it, and GitHub refuses to let a GitHub App (i.e. the Actions
# GITHUB_TOKEN, which can never hold the `workflow` scope) create a ref whose
# tree modifies workflow files. A user PAT with `workflow` is not subject to
# that rule.

set -Eeuo pipefail
# Show which line failed; the job log then points at the exact command.
trap 'rc=$?; echo "::error::release.sh failed at line $LINENO (status $rc)" >&2' ERR

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/../.." && pwd)

VERSION=""
DRAFT="true"
TAG_SUFFIX=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version)    VERSION="${2:?}"; shift 2 ;;
        --draft)      DRAFT="${2:?}"; shift 2 ;;
        --tag-suffix) TAG_SUFFIX="${2:?}"; shift 2 ;;
        -h|--help)    sed -n '2,33p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *)            echo "ERROR: unknown argument $1" >&2; exit 1 ;;
    esac
done

[[ -n "$VERSION" ]] || { echo "ERROR: --version is required" >&2; exit 1; }
[[ -n "${GITHUB_TOKEN:-}" ]] || { echo "ERROR: GITHUB_TOKEN is required" >&2; exit 1; }

REPO="${GITHUB_REPOSITORY:-chenguohui/runner}"
CACHE_DIR="${CACHE_DIR:-$HOME/.cache/actions-runner-loongarch}"
SRC_REPO="${SRC_REPO:-$REPO_ROOT}"
TAG="v${VERSION}-loongarch64${TAG_SUFFIX}"
OUT_DIR="${ARTS_DIR:-$CACHE_DIR/out}"
API="https://api.github.com/repos/$REPO"
UPLOAD="https://uploads.github.com/repos/$REPO"
PUSH_TOKEN="${RELEASE_TOKEN:-}"
[[ -n "$PUSH_TOKEN" ]] || PUSH_TOKEN="$GITHUB_TOKEN"

log() { echo "==> $*"; }
die() { echo "::error::$*"; echo "ERROR: $*" >&2; exit 1; }

api() {
    curl -fsSL -H "Authorization: Bearer $GITHUB_TOKEN" \
        -H "Accept: application/vnd.github+json" "$@"
}

shopt -s nullglob
assets=("$OUT_DIR"/actions-runner-linux-loongarch64-"$VERSION"-abi*.tar.gz)
[[ ${#assets[@]} -gt 0 ]] || die "no packages in $OUT_DIR for version $VERSION"
if [[ -z "$TAG_SUFFIX" && ${#assets[@]} -ne 2 ]]; then
    die "expected both ABI assets under one tag, found ${#assets[@]}"
fi
for a in "${assets[@]}"; do
    [[ -f "$a.sha256" ]] || die "missing sha256 for $a"
done

# --------------------------------------------------------- identity / versions
if api "$API/git/ref/tags/$TAG" >/dev/null 2>&1; then
    die "tag $TAG already exists (delete it first if you really want to rebuild)"
fi

git config --global --add safe.directory "$SRC_REPO" 2>/dev/null || true
if ! git -C "$SRC_REPO" rev-parse -q --verify "refs/tags/v$VERSION" >/dev/null; then
    git -C "$SRC_REPO" fetch --tags https://github.com/actions/runner.git \
        "refs/tags/v$VERSION:refs/tags/v$VERSION"
fi

PATCH_COMMIT=$(git -C "$SRC_REPO" rev-parse HEAD)
UPSTREAM_COMMIT=$(git -C "$SRC_REPO" rev-parse "v$VERSION^{commit}")
PATCH_DIR="$SRC_REPO/.github/loongarch/patches"

log "version=$VERSION tag=$TAG out_dir=$OUT_DIR"
for a in "${assets[@]}"; do log "asset $(basename "$a")"; done
log "upstream commit: $UPSTREAM_COMMIT"
log "patch series commit: $PATCH_COMMIT"
[[ -n "${RELEASE_TOKEN:-}" ]] || log "WARNING: RELEASE_TOKEN unset, falling back to GITHUB_TOKEN for the tag push"

# --------------------------------------------------------------- tag / commit
# Build the snapshot in a separate worktree: checking out the upstream tag in
# $SRC_REPO itself would delete the .github/loongarch files this script is
# still being read from.
SNAPSHOT_WT=$(mktemp -d "${TMPDIR:-/tmp}/loongarch-snapshot.XXXXXX")
cleanup() { git -C "$SRC_REPO" worktree remove --force "$SNAPSHOT_WT" 2>/dev/null || true; }
trap 'rc=$?; cleanup; echo "::error::release.sh failed at line $LINENO (status $rc)" >&2' ERR

git -C "$SRC_REPO" worktree add -q --detach "$SNAPSHOT_WT" "$UPSTREAM_COMMIT" \
    || die "could not create a worktree at upstream $UPSTREAM_COMMIT"
for p in "$PATCH_DIR"/*.patch; do
    git -C "$SNAPSHOT_WT" apply "$p" \
        || die "patch does not apply to v$VERSION: $(basename "$p")"
done
git -C "$SNAPSHOT_WT" add -A
git -C "$SNAPSHOT_WT" -c user.name="loongarch-bot" \
    -c user.email="loongarch-bot@users.noreply.github.com" \
    commit -q -m "LoongArch64 build of actions-runner $VERSION (patches at $PATCH_COMMIT)"
SNAPSHOT_COMMIT=$(git -C "$SNAPSHOT_WT" rev-parse HEAD)
log "snapshot commit: $SNAPSHOT_COMMIT"

git -C "$SNAPSHOT_WT" -c user.name="loongarch-bot" \
    -c user.email="loongarch-bot@users.noreply.github.com" \
    tag -a "$TAG" \
    -m "LoongArch64 build of actions-runner $VERSION (patches at $PATCH_COMMIT)" \
    "$SNAPSHOT_COMMIT"

log "pushing $TAG"
push_err=$(git -C "$SNAPSHOT_WT" push -q \
    "https://x-access-token:${PUSH_TOKEN}@github.com/${REPO}.git" \
    "refs/tags/$TAG" 2>&1) || {
    printf '%s\n' "$push_err" >&2
    if [[ -z "${RELEASE_TOKEN:-}" ]]; then
        die "git push failed; set RELEASE_TOKEN to a PAT with the 'workflow' scope (GITHUB_TOKEN cannot push a tag whose tree changes .github/workflows/*)"
    fi
    die "git push failed; check that RELEASE_TOKEN has the 'workflow' scope and is not expired"
}

# ------------------------------------------------------------------- release
body_file=$(mktemp)
{
    echo "LoongArch64 builds of \`actions/runner\` v$VERSION."
    echo
    echo "| ABI | package |"
    echo "| --- | --- |"
    for a in "${assets[@]}"; do
        abi=$(basename "$a" | sed -E 's/.*-(abi[0-9.]+)\.tar\.gz/\1/')
        echo "| $abi | \`$(basename "$a")\` |"
    done
    echo
    for a in "${assets[@]}"; do
        echo "### $(basename "$a")"
        echo '```'
        cat "$a.sha256"
        [[ -f "$a.provenance.txt" ]] && cat "$a.provenance.txt"
        echo '```'
        echo
    done
    echo "Upstream commit: \`$UPSTREAM_COMMIT\`"
    echo "Snapshot commit (tag target): \`$SNAPSHOT_COMMIT\`"
    echo "Patch series: \`.github/loongarch/patches\` at \`$PATCH_COMMIT\`"
    echo
    echo "The tag points at the snapshot commit: upstream v$VERSION plus the patch"
    echo "series, i.e. exactly the tree the packages were built from."
} > "$body_file"

log "creating release $TAG (draft=$DRAFT)"
release_json=$(api -X POST "$API/releases" \
    -H "Content-Type: application/json" \
    -d "$(jq -Rn --arg tag "$TAG" --arg name "$TAG" --arg body "$(cat "$body_file")" \
        --argjson draft "$DRAFT" \
        '{tag_name:$tag, name:$name, body:$body, draft:$draft, prerelease:false}')")

release_id=$(printf '%s' "$release_json" | sed -n 's/.*"id": *\([0-9]*\).*/\1/p' | head -1)
[[ -n "$release_id" ]] || die "could not parse release id from response"

for a in "${assets[@]}"; do
    for f in "$a" "$a.sha256" "$a.provenance.txt"; do
        [[ -f "$f" ]] || continue
        name=$(basename "$f")
        log "uploading $name"
        curl -fsSL -X POST \
            -H "Authorization: Bearer $GITHUB_TOKEN" \
            -H "Content-Type: application/octet-stream" \
            --data-binary "@$f" \
            "$UPLOAD/releases/$release_id/assets?name=$name" >/dev/null
    done
done

cleanup
log "done: https://github.com/$REPO/releases/tag/$TAG"
