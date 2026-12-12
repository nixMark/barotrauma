#!/usr/bin/env bash
# Build (and push) the dockerful Barotrauma server image, only when something is new.
#
# Compares against the published image (IMAGE:dockerful):
#   1. Steam public-branch buildid of app 1026340  vs. label barotrauma.steam.buildid
#   2. Image sources in this git repo at HEAD       vs. label org.opencontainers.image.revision
#      (Dockerfile.dockerful, resources/, preloads/)
# If either differs (or the image doesn't exist yet), it builds, runs the smoke test,
# and pushes tags: dockerful, <game-version>, build-<steam-buildid>, sha-<git-sha7>.
#
# Usage: ./build.sh [--force] [--no-push] [--dry-run]
#   --force    build even if nothing changed
#   --no-push  build and test only
#   --dry-run  only report whether a build is needed (exit 0: needed, 3: up to date)
# Env: IMAGE (default iamnotunicorn/barotrauma-server). Log in first: docker login
set -euo pipefail

cd "$(dirname "$0")"

IMAGE="${IMAGE:-iamnotunicorn/barotrauma-server}"
STEAM_APPID=1026340
BUILDID_LABEL=barotrauma.steam.buildid
REVISION_LABEL=org.opencontainers.image.revision
SOURCES=(Dockerfile.dockerful resources preloads)
LOCAL=barotrauma-server:build

FORCE=0 PUSH=1 DRY=0
for arg in "$@"; do
    case "${arg}" in
        --force) FORCE=1 ;;
        --no-push) PUSH=0 ;;
        --dry-run) DRY=1 ;;
        -h|--help) sed -n '2,17p' "$0"; exit 0 ;;
        *) echo "unknown option: ${arg}" >&2; exit 2 ;;
    esac
done

log() { echo "==> $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

for cmd in docker git jq curl; do command -v "${cmd}" >/dev/null || die "${cmd} not found"; done

head_sha="$(git rev-parse HEAD)"
if [[ -n "$(git status --porcelain -- "${SOURCES[@]}")" ]]; then
    dirty=1
    log "Uncommitted changes in ${SOURCES[*]}"
    [[ "${PUSH}" == 0 || "${DRY}" == 1 ]] || die "commit them first, or use --no-push (the image is labeled with the git commit)"
else
    dirty=0
fi

##############################
# What is new?
##############################
steam="$(scripts/steam-buildid.sh "${STEAM_APPID}")" || die "cannot get Steam buildid"
log "Steam public buildid: ${steam}"

labels="$(docker buildx imagetools inspect "${IMAGE}:dockerful" --format '{{json .Image.Config.Labels}}' 2>/dev/null || true)"
label() { [[ -n "${labels}" ]] && jq -r --arg l "$1" '.[$l] // empty' <<<"${labels}" 2>/dev/null || true; }
pub_buildid="$(label "${BUILDID_LABEL}")"
pub_rev="$(label "${REVISION_LABEL}")"
log "Published ${IMAGE}:dockerful: buildid ${pub_buildid:-<none>}, revision ${pub_rev:-<none>}"

reasons=()
if [[ -z "${labels}" ]]; then
    reasons+=("no published image")
else
    [[ "${pub_buildid}" == "${steam}" ]] || reasons+=("new Steam build ${pub_buildid:-?} -> ${steam}")
    if [[ -z "${pub_rev}" ]] || ! git cat-file -e "${pub_rev}^{commit}" 2>/dev/null; then
        reasons+=("published revision ${pub_rev:-<none>} unknown to this repo")
    elif ! git diff --quiet "${pub_rev}" HEAD -- "${SOURCES[@]}"; then
        reasons+=("image sources changed since ${pub_rev::7}")
    fi
fi
[[ "${dirty}" == 0 ]] || reasons+=("uncommitted changes")
[[ "${FORCE}" == 0 ]] || reasons+=("--force")

if [[ ${#reasons[@]} == 0 ]]; then
    log "Up to date, nothing to build."
    exit 3
fi
log "Build needed: $(IFS=';'; echo "${reasons[*]}")"
[[ "${DRY}" == 0 ]] || exit 0

##############################
# Build, label, test
##############################
log "Building (expected buildid ${steam})"
docker build --pull \
    --file Dockerfile.dockerful \
    --build-arg STEAM_BUILDID="${steam}" \
    --tag "${LOCAL}-unlabeled" \
    .

info="$(docker run --rm --entrypoint cat "${LOCAL}-unlabeled" /workload/scripts/build-info)"
version="$(grep -oP '^BARO_VERSION=\K[0-9.]+$' <<<"${info}")" || die "no game version in image"
buildid="$(grep -oP '^STEAM_BUILDID=\K[0-9]+$' <<<"${info}")" || die "no Steam buildid in image"
[[ "${buildid}" == "${steam}" ]] || log "Note: downloaded buildid ${buildid} (Steam reported ${steam} a moment ago)"
revision="${head_sha}"; [[ "${dirty}" == 0 ]] || revision="${head_sha}-dirty"

log "Labeling: Barotrauma ${version}, buildid ${buildid}, revision ${revision}"
# Labels only (no new layer), on exactly the image that was built and gets tested.
echo "FROM ${LOCAL}-unlabeled" | docker build -q \
    --label org.opencontainers.image.version="${version}" \
    --label "${REVISION_LABEL}=${revision}" \
    --label org.opencontainers.image.source="$(git remote get-url origin 2>/dev/null | sed -E 's#^git@([^:]+):#https://\1/#; s#\.git$##')" \
    --label org.opencontainers.image.created="$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --label "${BUILDID_LABEL}=${buildid}" \
    --label barotrauma.steam.appid="${STEAM_APPID}" \
    --tag "${LOCAL}" - >/dev/null
docker rmi "${LOCAL}-unlabeled" >/dev/null

log "Smoke test"
scripts/smoke-test.sh "${LOCAL}"

tags=(dockerful "${version}" "build-${buildid}" "sha-${head_sha::7}")
for tag in "${tags[@]}"; do docker tag "${LOCAL}" "${IMAGE}:${tag}"; done

if [[ "${PUSH}" == 0 ]]; then
    log "Built and tested, not pushed (--no-push): ${tags[*]/#/${IMAGE}:}"
    exit 0
fi

log "Pushing"
for tag in "${tags[@]}"; do docker push -q "${IMAGE}:${tag}"; done
log "Done: ${tags[*]/#/${IMAGE}:}"
