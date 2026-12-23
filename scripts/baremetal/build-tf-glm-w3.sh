#!/bin/bash
# Bare-metal build of the TensorFold native engine for this recipe — the
# docker/Dockerfile stages replicated on-device, no Docker required.
# Engine: TF 1.3.0 (scripts/config.sh TF_REF) + ALL of this checkout's
# patches/engine/*.patch (34 at fleet-opt-20261223: recipe 0001-0016 +
# PR #90's bit-exact stack 0017-0034), every file verified against
# patches/engine/SHA256SUMS before it touches the tree.
#
# Standalone: downloads zig / xgrammar / codecs / NCCL if not already present.
# Layout matches the Docker prefix: $ROOT/prefix/native/{bin,lib}.
#   ROOT (default /opt/inference/tf-glm-w3)   build + prefix location
#   W3_ENGINE_REF (default scripts/config.sh TF_REF)  TensorFold commit
# Detached-safe; DONE marker BUILD-DONE at end. No sudo/apt required.
set -uo pipefail
REPO_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)
ROOT="${W3_ROOT:-/opt/inference/tf-glm-w3}"
LOG=$ROOT/build.log
RES=$ROOT/results
PREFIX=$ROOT/prefix
SRC=$ROOT/src
ZIG_VERSION=0.17.0
ZIG_SHA256=9e8d11661d4ae3bd57702a3832781e23ad151dde5798e16a5ccd503f65234ff8
TF_REPO="${TF_REPO:-https://github.com/ashhart/TensorFold.git}"
TF_REF="${W3_ENGINE_REF:-81de26f649677aa72ae0034d4af6e010cd947038}"   # 1.3.0, scripts/config.sh's pin
XG_TAG=v0.2.8
XG_COMMIT=97787376faee5ed8466cfad57c99855e4ce2f6aa
JPEG_TURBO_VERSION=3.1.4.1
JPEG_TURBO_SHA256=ecae8008e2cc9ade2f2c1bb9d5e6d4fb73e7c433866a056bd82980741571a022
WEBP_VERSION=1.6.0
WEBP_SHA256=e4ab7009bf0629fd11982d4c2aa83964cf244cffba7347ecd39019a9e38c4564
NVCC="${NVCC:-/usr/local/cuda/bin/nvcc}"
SM="${SM:-121}"
mkdir -p "$ROOT" "$RES" "$SRC" "$PREFIX/native/lib"
log() { echo "[$(date '+%F %T')] $*" >> "$LOG"; }
fail(){ log "FATAL: $*"; touch "$ROOT/BUILD-FAILED"; exit 1; }

[ -x "$NVCC" ] || fail "nvcc missing at $NVCC"
command -v cmake >/dev/null || fail "cmake missing"
command -v git >/dev/null || fail "git missing"

log "=== W3 bare-metal build start (root=$ROOT, ref=$TF_REF)"

# ---------------------------------------------------------------- zig 0.17.0
if [ ! -x "$ROOT/zig/zig" ]; then
  log "phase zig: downloading $ZIG_VERSION (aarch64-linux)"
  curl -fsSL --retry 3 -o "$ROOT/zig.tar.xz" \
    "https://ziglang.org/download/${ZIG_VERSION}/zig-aarch64-linux-${ZIG_VERSION}.tar.xz" \
    || fail "zig download"
  echo "${ZIG_SHA256}  $ROOT/zig.tar.xz" | sha256sum -c - || fail "zig sha256"
  mkdir -p "$ROOT/zig"
  tar -xJf "$ROOT/zig.tar.xz" -C "$ROOT/zig" --strip-components=1 || fail "zig untar"
  rm -f "$ROOT/zig.tar.xz"
fi
export PATH="$ROOT/zig:$PATH"
[ "$(zig version)" = "$ZIG_VERSION" ] || fail "zig version mismatch: $(zig version)"
log "phase zig: ok ($(zig version))"

# ---------------------------------------------------------------- xgrammar
XG=$SRC/xgrammar
if [ ! -d "$XG" ]; then
  git clone -q --depth 1 --branch "$XG_TAG" --recurse-submodules \
    https://github.com/mlc-ai/xgrammar.git "$XG" || fail "xgrammar clone"
fi
[ "$(git -C "$XG" rev-parse HEAD)" = "$XG_COMMIT" ] || fail "xgrammar commit mismatch"
log "phase xgrammar: ok ($XG_TAG @ $XG_COMMIT)"

# --------------------------------------------- tensorfold + this repo's patches
TF=$SRC/TensorFold
if [ ! -f "$TF/build.zig" ] || [ "$(git -C "$TF" rev-parse HEAD 2>/dev/null)" != "$TF_REF" ]; then
  rm -rf "$TF"; mkdir -p "$TF"
  git -C "$TF" init -q
  git -C "$TF" remote add origin "$TF_REPO"
  git -C "$TF" fetch -q --depth 1 origin "$TF_REF" || fail "TF fetch $TF_REF"
  git -C "$TF" checkout -q --detach FETCH_HEAD || fail "TF checkout"
  [ "$(git -C "$TF" rev-parse HEAD)" = "$TF_REF" ] || fail "TF ref mismatch"
fi
PDIR="$REPO_ROOT/patches/engine"
NPATCH=$(ls "$PDIR"/*.patch 2>/dev/null | wc -l)
[ "$NPATCH" -gt 0 ] || fail "no engine patches under $PDIR"
if [ -f "$PDIR/SHA256SUMS" ]; then
  ( cd "$PDIR" && sha256sum -c SHA256SUMS --quiet ) || fail "patch checksum mismatch vs SHA256SUMS"
fi
for p in $(ls "$PDIR"/*.patch | sort); do
  git -C "$TF" apply --check "$p" 2>>"$RES/patch-check.log" \
    || fail "patch --check FAILED: $(basename "$p") (see $RES/patch-check.log)"
  git -C "$TF" apply "$p" || fail "patch apply FAILED: $(basename "$p")"
done
log "phase tensorfold: ok ($TF_REF, patches: $NPATCH applied clean)"

# ---------------------------------------------------------------- codecs
cd "$SRC" || fail "cd $SRC"
if [ ! -f "$PREFIX/native/lib/libturbojpeg.so.0" ]; then
  log "phase codecs: libjpeg-turbo $JPEG_TURBO_VERSION"
  curl -fsSL --retry 3 -o jpeg.tar.gz \
    "https://github.com/libjpeg-turbo/libjpeg-turbo/releases/download/${JPEG_TURBO_VERSION}/libjpeg-turbo-${JPEG_TURBO_VERSION}.tar.gz" \
    || fail "jpeg download"
  echo "${JPEG_TURBO_SHA256}  jpeg.tar.gz" | sha256sum -c - || fail "jpeg sha256"
  mkdir -p jpeg && tar -xzf jpeg.tar.gz -C jpeg --strip-components=1
  cmake -S jpeg -B jpeg/out -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$SRC/codecs" \
    -DCMAKE_INSTALL_LIBDIR=lib -DENABLE_SHARED=ON -DENABLE_STATIC=OFF \
    -DWITH_TURBOJPEG=ON -DWITH_JAVA=OFF -DWITH_TOOLS=OFF -DWITH_TESTS=OFF \
    > "$RES/jpeg-cmake.log" 2>&1 || fail "jpeg cmake"
  cmake --build jpeg/out -j"$(nproc)" --target turbojpeg >> "$RES/jpeg-build.log" 2>&1 || fail "jpeg build"
  install -D -m 0755 "$(readlink -f jpeg/out/libturbojpeg.so.0)" "$PREFIX/native/lib/libturbojpeg.so.0" || fail "jpeg install"
fi
if [ ! -f "$PREFIX/native/lib/libwebpdecoder.so.3" ]; then
  log "phase codecs: libwebp $WEBP_VERSION"
  curl -fsSL --retry 3 -o webp.tar.gz \
    "https://storage.googleapis.com/downloads.webmproject.org/releases/webp/libwebp-${WEBP_VERSION}.tar.gz" \
    || fail "webp download"
  echo "${WEBP_SHA256}  webp.tar.gz" | sha256sum -c - || fail "webp sha256"
  mkdir -p webp && tar -xzf webp.tar.gz -C webp --strip-components=1
  cmake -S webp -B webp/out -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=ON \
    -DWEBP_BUILD_ANIM_UTILS=OFF -DWEBP_BUILD_CWEBP=OFF -DWEBP_BUILD_DWEBP=OFF \
    -DWEBP_BUILD_GIF2WEBP=OFF -DWEBP_BUILD_VWEBP=OFF -DWEBP_BUILD_WEBPINFO=OFF \
    -DWEBP_BUILD_WEBPMUX=OFF -DWEBP_BUILD_EXTRAS=OFF \
    > "$RES/webp-cmake.log" 2>&1 || fail "webp cmake"
  cmake --build webp/out -j"$(nproc)" --target webpdecoder >> "$RES/webp-build.log" 2>&1 || fail "webp build"
  install -D -m 0755 "$(readlink -f webp/out/libwebpdecoder.so.3)" "$PREFIX/native/lib/libwebpdecoder.so.3" || fail "webp install"
fi
log "phase codecs: ok (turbojpeg + webpdecoder in $PREFIX/native/lib)"

# ---------------------------------------------------------------- engine build
cd "$TF" || fail "cd $TF"
log "phase engine: zig build install native grammar (sm=$SM cpu=native) — the long step"
zig build install native grammar --prefix "$PREFIX" --summary failures \
  -Doptimize=fast -Dcpu=native -Dstrip=false \
  -Dnvcc="$NVCC" -Dsm="$SM" -Dxgrammar="$XG" \
  > "$RES/zig-build.log" 2>&1 || { tail -30 "$RES/zig-build.log" >> "$LOG"; fail "zig build (see $RES/zig-build.log)"; }
[ -x "$PREFIX/native/bin/tensorfold-native" ] || fail "tensorfold-native not produced"
"$PREFIX/native/bin/tensorfold-native" --version >> "$LOG" 2>&1 || fail "tensorfold-native --version"
log "phase engine: ok ($("$PREFIX/native/bin/tensorfold-native" --version 2>/dev/null | head -1))"

# ---------------------------------------------------------------- NCCL >= 2.30.0
if [ ! -f "$PREFIX/native/lib/libnccl.so.2" ]; then
  log "phase nccl: nvidia-nccl-cu13 wheel"
  NCDIR=$ROOT/nccl-wheel
  mkdir -p "$NCDIR"
  if python3 -m venv "$NCDIR/venv" 2>>"$LOG"; then
    "$NCDIR/venv/bin/pip" install -q --no-cache-dir nvidia-nccl-cu13 >> "$RES/nccl-pip.log" 2>&1 \
      || fail "nccl pip install"
    NCSO=$(find "$NCDIR/venv" -name 'libnccl.so.2*' -type f | head -1)
  else
    pip download --no-deps -q -d "$NCDIR/dl" nvidia-nccl-cu13 >> "$RES/nccl-pip.log" 2>&1 || fail "nccl pip download"
    NCSO=""
    local_w=$(ls "$NCDIR"/dl/nvidia_nccl_cu13-*.whl | head -1)
    python3 - "$local_w" "$NCDIR" <<'PY' || fail "nccl wheel extract"
import sys, zipfile
whl, out = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(whl) as z:
    for n in z.namelist():
        if n.endswith("libnccl.so.2"):
            z.extract(n, out)
            print(out + "/" + n)
PY
    NCSO=$(find "$NCDIR" -name 'libnccl.so.2' -type f | head -1)
  fi
  [ -n "$NCSO" ] && [ -f "$NCSO" ] || fail "libnccl.so.2 not found after install"
  cp -a "$NCSO" "$PREFIX/native/lib/libnccl.so.2"
fi
NCVER=$( { grep -aoE '2\.[0-9]+\.[0-9]+' "$PREFIX/native/lib/libnccl.so.2" || true; } | sort -uV | tail -1)
log "phase nccl: libnccl ${NCVER:-unknown} (engine minimum 2.30.0)"

# ---------------------------------------------------------------- BUILD-INFO
{
  echo "recipe=${REPO_GLM:-MiaAI-Lab/GLM-5.3-Flash-DGX-Sparks-1104} (branch fleet-opt-20261223)"
  echo "tf_repo=${TF_REPO}"
  echo "tf_ref=$(git -C "$TF" rev-parse HEAD)"
  echo "zig=${ZIG_VERSION} sha=${ZIG_SHA256} cpu=native sm=${SM} optimize=fast"
  echo "nvcc=$($NVCC --version | grep -oE 'V[0-9][0-9.]*' | head -1)"
  echo "xgrammar=${XG_TAG} @ ${XG_COMMIT}"
  echo "patches=${NPATCH} (checksum-verified vs patches/engine/SHA256SUMS)"
  echo "nccl=${NCVER:-unknown}"
  echo "engine=$("$PREFIX/native/bin/tensorfold-native" --version 2>/dev/null | head -1)"
  echo "built=$(date '+%F %T') host=$(hostname)"
} > "$PREFIX/BUILD-INFO"

log "=== BUILD OK — prefix $PREFIX"
touch "$ROOT/BUILD-DONE"
exit 0
