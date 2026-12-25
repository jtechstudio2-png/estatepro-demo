#!/usr/bin/env bash
# Builds the demo's application images from an UNMODIFIED, committed application checkout.
#   bin/demo-build.sh [APP_DIR]       (default ../estatepro-master-development)
# Refuses a checkout with uncommitted changes, so an image always matches a commit.
# Tags: estatepro-demo/api:<commit>, estatepro-demo/web:<commit>, estatepro-demo/migrate:<commit>
# (and :current). Optional:
#   EXTRA_CA_FILE   CA bundle of an intercepting HTTPS proxy (local rehearsal); passed as a
#                   build secret, never stored in an image
#   BUILD_NETWORK   docker build network (e.g. "host" behind a local proxy)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="$(cd "${1:-$ROOT/../estatepro-master-development}" && pwd)"
[ -z "$(git -C "$APP_DIR" status --porcelain --untracked-files=no)" ] || { echo "the application checkout has uncommitted changes; build from a clean, committed release" >&2; exit 1; }
release="$(git -C "$APP_DIR" rev-parse HEAD)"
args=(-f "$ROOT/deploy/app.Dockerfile" --build-context "demo=$ROOT" --build-arg "APP_RELEASE=$release")
[ -n "${EXTRA_CA_FILE:-}" ] && args+=(--secret "id=extra_ca,src=$EXTRA_CA_FILE")
[ -n "${BUILD_NETWORK:-}" ] && args+=(--network "$BUILD_NETWORK")
for var in HTTPS_PROXY HTTP_PROXY NO_PROXY https_proxy http_proxy no_proxy; do
  [ -n "${!var:-}" ] && args+=(--build-arg "$var=${!var}")
done
for target in api web migrate; do
  echo "building $target (release ${release:0:12})"
  DOCKER_BUILDKIT=1 docker build "${args[@]}" --target "$target" \
    -t "estatepro-demo/$target:$release" -t "estatepro-demo/$target:current" "$APP_DIR"
done
echo "built release $release"
