#!/usr/bin/env bash
set -euo pipefail

FD_DIR="${FD_DIR:-/home/ubuntu/firedancer}"
FD_TAG="${FD_TAG:-v0.1004.40101}"
AGAVE_TAG="${AGAVE_TAG:-}"
PATCH="${PATCH:?set PATCH=/path/to/agave.patch}"
FD_USER="${FD_USER:-ubuntu}"
MAKE_JOBS="${MAKE_JOBS:-$(nproc)}"
INSTALL_PERF_LIBS="${INSTALL_PERF_LIBS:-true}"
STOP_FIRE_FIRST="${STOP_FIRE_FIRST:-false}"
SKIP_CHECKOUT="${SKIP_CHECKOUT:-false}"
SKIP_DEPS="${SKIP_DEPS:-false}"
export PATH="$HOME/.cargo/bin:/home/$FD_USER/.cargo/bin:$PATH"

log() { printf '== %s ==\n' "$*"; }
block() { printf 'BLOCKER: %s\n' "$*" >&2; exit 2; }

git -C "$FD_DIR" rev-parse --git-dir >/dev/null 2>&1 || block "firedancer git dir missing: $FD_DIR"
git -C "$FD_DIR/agave" rev-parse --git-dir >/dev/null 2>&1 || block "agave git dir missing: $FD_DIR/agave"
[ -r "$PATCH" ] || block "patch unreadable: $PATCH"

if [ "$STOP_FIRE_FIRST" = "true" ]; then
  log "stopping fire.service before build"
  sudo systemctl stop fire.service || true
fi

log "checking source tree cleanliness"
if ! git -C "$FD_DIR" diff --quiet --ignore-submodules --; then
  block "firedancer tree has unstaged changes; refusing to overwrite"
fi
if ! git -C "$FD_DIR/agave" diff --quiet --; then
  if git -C "$FD_DIR/agave" apply --reverse --check --whitespace=nowarn "$PATCH"; then
    log "agave tree already contains this patch"
  else
    block "agave tree has unstaged changes not matching patch; refusing to overwrite"
  fi
fi

if [ "$SKIP_CHECKOUT" = "true" ]; then
  log "skipping checkout"
else
  log "checkout firedancer $FD_TAG"
  git -C "$FD_DIR" fetch --tags --force origin
  git -C "$FD_DIR" checkout "$FD_TAG"
  git -C "$FD_DIR" submodule update --init --recursive
fi

if [ -n "$AGAVE_TAG" ]; then
  log "checkout agave $AGAVE_TAG"
  git -C "$FD_DIR/agave" checkout "$AGAVE_TAG"
fi

log "apply agave patch $(basename "$PATCH")"
if git -C "$FD_DIR/agave" apply --check --whitespace=nowarn "$PATCH"; then
  git -C "$FD_DIR/agave" apply --whitespace=nowarn "$PATCH"
else
  if git -C "$FD_DIR/agave" apply --reverse --check --whitespace=nowarn "$PATCH"; then
    log "patch already applied"
  else
    block "patch does not apply cleanly"
  fi
fi

cd "$FD_DIR"
if [ "$SKIP_DEPS" = "true" ]; then
  log "skipping deps"
else
  log "deps"
  set +e
  yes | ./deps.sh
  deps_rc=${PIPESTATUS[1]}
  set -e
  [ "$deps_rc" -eq 0 ] || block "deps.sh failed with rc=$deps_rc"
fi

log "make fdctl solana jobs=$MAKE_JOBS"
make -j"$MAKE_JOBS" fdctl solana

if [ "$INSTALL_PERF_LIBS" = "true" ]; then
  log "fetch and install perf-libs"
  cd "$FD_DIR/agave"
  ./fetch-perf-libs.sh
  rm -rf "$FD_DIR/build/native/gcc/bin/perf-libs"
  cp -R ./target/perf-libs "$FD_DIR/build/native/gcc/bin/"
  sudo chown -R "$FD_USER:$FD_USER" "$FD_DIR/build/native/gcc/bin/perf-libs"
fi

log "version"
"$FD_DIR/build/native/gcc/bin/fdctl" version
git -C "$FD_DIR" describe --tags --dirty --always
git -C "$FD_DIR/agave" status --short | head -40
log "patched build complete"
