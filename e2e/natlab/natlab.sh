#!/usr/bin/env bash
# Host-side entry point (macOS + OrbStack, or any Docker host; also works
# directly on Linux). Everything runs in one throwaway privileged container
# with --network none: the lab never touches a real network.
#
#   ./natlab.sh build                    cross-compile the tool, build the image
#   ./natlab.sh matrix [matrix.sh args]  run a profile matrix (see matrix.sh)
#   ./natlab.sh gates                    design §7 regression gates
#   ./natlab.sh d5 [N]                   hard<->hard double-block sweep (owner D5)
#   ./natlab.sh shell                    interactive shell in a lab container
#   ./natlab.sh p2p-peer                 build e2e/netns-p2p-peer for the wrap hook
#   ./natlab.sh classify-bin             build the real-classifier driver (test binary)
#   ./natlab.sh classify [N] [profiles]  Phase 2 classification gate, real client code
#   ./natlab.sh clean                    remove the image and build output
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
IMAGE=${NATLAB_IMAGE:-wantastic-natlab:local}
ARCH=$(docker version --format '{{.Server.Arch}}' 2>/dev/null || echo arm64)

ensure_docker() {
  if ! docker info >/dev/null 2>&1; then
    command -v orb >/dev/null && { echo "starting OrbStack" >&2; orb start; }
    docker info >/dev/null
  fi
}

build_tool() {
  (cd "$HERE/tool" && GOTOOLCHAIN=local GOCACHE=${GOCACHE:-/tmp/natlab-gocache} CGO_ENABLED=0 \
    GOOS=linux GOARCH="$ARCH" go build -trimpath -o "$HERE/bin/natlab" .)
}

run() { # run <cmd...> inside a fresh container
  ensure_docker
  [[ -x $HERE/bin/natlab ]] || build_tool
  docker image inspect "$IMAGE" >/dev/null 2>&1 || docker build -q -t "$IMAGE" "$HERE" >/dev/null
  local envs=() v
  for v in $(compgen -e | grep '^NATLAB_' || true); do envs+=(-e "$v"); done
  docker run --rm --privileged --network none ${TTY:-} ${envs[@]+"${envs[@]}"} -v "$HERE:/natlab" "$IMAGE" "$@"
}

case ${1:-} in
  build) ensure_docker; build_tool; docker build -q -t "$IMAGE" "$HERE" ;;
  matrix) shift; run /natlab/matrix.sh "$@" ;;
  gates) shift; run /natlab/gates.sh "$@" ;;
  d5) shift; run /natlab/d5.sh "$@" ;;
  shell) TTY=-it run bash ;;
  p2p-peer)
    (cd "$REPO" && GOTOOLCHAIN=local CGO_ENABLED=0 GOOS=linux GOARCH="$ARCH" \
      go build -o "$HERE/bin/netns-p2p-peer" ./e2e/netns-p2p-peer) ;;
  classify-bin)
    (cd "$REPO" && GOTOOLCHAIN=local CGO_ENABLED=0 GOOS=linux GOARCH="$ARCH" \
      go test -c -o "$HERE/bin/natlab-classify.test" ./internal/device/wireguard-go/device) ;;
  classify) shift
    [[ -x $HERE/bin/natlab-classify.test ]] || "$0" classify-bin
    run /natlab/classify.sh "$@" ;;
  clean) docker rmi "$IMAGE" 2>/dev/null || true; rm -rf "$HERE/bin" ;;
  *) sed -n '2,15p' "$0"; exit 2 ;;
esac
