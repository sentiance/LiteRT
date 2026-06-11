#!/usr/bin/env bash
#
# ============================================================================
#  LiteRT v1.4.0 AAR builder  —  Sentiance Ruy crash-fix
# ============================================================================
#
#  Builds a 4-ABI Android AAR of LiteRT (TensorFlow Lite) v1.4.0 with the
#  Sentiance Ruy fork (fixes the ruy::CpuInfo::Initialize() null-deref crash on
#  Xiaomi/Vivo/Redmi devices — tensorflow/tensorflow#75815).
#
#  Usage
#  -----
#  Run from the repo root. This branch is based on the official v1.4.0 tag, and
#  the script applies all the source changes itself, then builds:
#
#      ./build_litert_v140_sentiance.sh
#
#  Common commands:
#
#      ./build_litert_v140_sentiance.sh
#          Apply the source changes and build ./litert-1.4.0-sentiance.1.aar.
#
#      ./build_litert_v140_sentiance.sh --dry-run
#          Apply the source changes only: pin TF to v2.20.0, patch Ruy, and
#          patch tflite/build_def.bzl. Skips Docker and the Bazel build.
#
#      ./build_litert_v140_sentiance.sh --clean
#          Expunge Bazel's cache before building. Use this when RE-RUNNING on a
#          reused cache volume after changing TF_TAG / NDK_API_LEVEL / patches
#          (those go through repository rules Bazel won't refresh on its own).
#          Not needed for a fresh checkout; it forces a full cold rebuild.
#
#      SENTIANCE_VERSION=2 ./build_litert_v140_sentiance.sh
#          Build a runtime that reports TensorFlowLite.runtimeVersion() /
#          TfLiteVersion() as "2.20.0-sentiance.2".
#
#      AAR_SENTIANCE_VERSION=2 ./build_litert_v140_sentiance.sh
#          Build ./litert-1.4.0-sentiance.2.aar. This is independent from the
#          TensorFlow/TFLite runtime version stamp.
#
#  Useful environment overrides:
#
#      SENTIANCE_VERSION=1
#          Numeric Sentiance runtime revision. Produces
#          "2.20.0-sentiance.1" by default.
#
#      AAR_SENTIANCE_VERSION=1
#          Numeric Sentiance AAR filename revision. Produces
#          "./litert-1.4.0-sentiance.1.aar" by default.
#
#      AAR_VERSION_SUFFIX=-custom.suffix
#          Full escape-hatch override for the AAR filename suffix.
#
#      OUTPUT=custom-name.aar
#          Override the output filename.
#
#      ABIS=x86,x86_64,arm64-v8a,armeabi-v7a
#          Comma-separated ABI list for the fat AAR.
#
#      JOBS=6 RAM_MB=5500
#          Bazel resource caps for Docker Desktop memory-constrained builds.
#
#      IMAGE=litert_build_env VOLUME=litert_bzlcache PLATFORM=linux/amd64
#          Docker image/cache/platform settings.
#
#      NDK_API_LEVEL=21
#          Native minimum Android API level baked into the .so (21 = Android 5.0).
#          The build image defaults to 28 (Android 9.0); official 1.4.0 shipped
#          26 (Android 8.0). We default to 21 here for the broadest device
#          support; set NDK_API_LEVEL=26 to match official 1.4.0's minSdk.
#
#      ML_WHEEL_TYPE=snapshot
#          Reproduce the official "2.20.0-dev0+selfbuilt" runtime stamp.
#
#      ML_WHEEL_VERSION_SUFFIX=-custom.suffix
#          Full escape-hatch override for the TensorFlow/TFLite runtime suffix.
#
#  Output:  ./litert-1.4.0-sentiance.1.aar   (x86, x86_64, arm64-v8a, armeabi-v7a)
#
#  Host requirements: Docker Desktop running, git, ~10 GB free disk.
#  Tested on macOS arm64 (Apple Silicon) with Docker Desktop.
# ============================================================================

set -euo pipefail

# ----------------------------------------------------------------------------
#  Configuration (override any of these via environment variables)
# ----------------------------------------------------------------------------

# --- Which TensorFlow to build against ---------------------------------------
# We build against TensorFlow's v2.20.0 release tag, because the official
# LiteRT 1.4.0 .so reports its TF version as "2.20.0".
#
# We check out this tag rather than the submodule's recorded gitlink, because
# that gitlink is stale and too old to build v1.4.0.
TF_TAG="${TF_TAG:-v2.20.0}"

# Ruy fork (the crash fix). Bazel verifies SHA256 at fetch, so a wrong value
# fails loudly. cfa3b6f = upstream ruy (incl. google/ruy 690c14c "non-null
# processors" fix) + Sentiance's Bazel-BUILD adaptations for --cpu resolution.
RUY_SHA256="${RUY_SHA256:-6f7319261f8295f487b913b43a238e2aeba03582628b8a93797a45ffbd68e769}"
RUY_STRIP_PREFIX="${RUY_STRIP_PREFIX:-ruy-cfa3b6f7174f23dce13bc3e64128dfc06ad03dc6}"
RUY_URL="${RUY_URL:-https://github.com/sentiance/ruy/archive/cfa3b6f7174f23dce13bc3e64128dfc06ad03dc6.zip}"

IMAGE="${IMAGE:-litert_build_env}"            # docker image tag (built by build/)
VOLUME="${VOLUME:-litert_bzlcache}"           # named volume for Bazel's output root
AAR_SENTIANCE_VERSION="${AAR_SENTIANCE_VERSION:-1}"
AAR_VERSION_SUFFIX="${AAR_VERSION_SUFFIX:--sentiance.${AAR_SENTIANCE_VERSION}}"
OUTPUT="${OUTPUT:-litert-1.4.0${AAR_VERSION_SUFFIX}.aar}"
ABIS="${ABIS:-x86,x86_64,arm64-v8a,armeabi-v7a}"

# Build platform MUST be amd64: the Android NDK is x86_64-hosted only (there is
# no linux/arm64 NDK), so on Apple Silicon the toolchain runs under Rosetta.
PLATFORM="${PLATFORM:-linux/amd64}"

# Native (NDK) minimum Android API level baked into the .so files. The build
# image (build/hermetic_build.Dockerfile) defaults to 28 (= Android 9.0); the
# official LiteRT 1.4.0 shipped 26 (= Android 8.0). We default to 21
# (= Android 5.0) for the broadest device support; set NDK_API_LEVEL=26 to match
# official 1.4.0's minSdk exactly. (Passed as -e to the build container,
# overriding the image's ANDROID_NDK_API_LEVEL ENV.)
NDK_API_LEVEL="${NDK_API_LEVEL:-21}"

# Bazel resource caps. Docker Desktop defaults to ~8 GB RAM; a TF/TFLite build
# under Rosetta will get OOM-killed without limits. Raise/remove these if you
# give Docker more memory (Settings -> Resources).
JOBS="${JOBS:-6}"
RAM_MB="${RAM_MB:-5500}"

# Custom runtime version stamp exposed by TensorFlowLite.runtimeVersion() /
# TfLiteVersion(). With the defaults below, the runtime reports
# "2.20.0-sentiance.1". Override SENTIANCE_VERSION=2 for
# "2.20.0-sentiance.2". Set ML_WHEEL_TYPE=snapshot if you want to reproduce the
# official "2.20.0-dev0+selfbuilt" stamp instead.
SENTIANCE_VERSION="${SENTIANCE_VERSION:-1}"
ML_WHEEL_TYPE="${ML_WHEEL_TYPE:-release}"
ML_WHEEL_VERSION_SUFFIX="${ML_WHEEL_VERSION_SUFFIX:--sentiance.${SENTIANCE_VERSION}}"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SELF="${REPO_ROOT}/$(basename "${BASH_SOURCE[0]}")"
cd "${REPO_ROOT}"

log() { printf '\n\033[1;34m==>\033[0m %s\n' "$*"; }
die() { printf '\n\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

# Print this file's leading comment block (everything before `set -euo pipefail`)
# as the help text, so --help stays in sync with the documentation above.
usage() {
  awk 'NR==1 {next} /^set -euo pipefail/ {exit} /^#/ {sub(/^# ?/, ""); print; next} {print}' "${SELF}"
}

# --- Args --------------------------------------------------------------------
DRY_RUN=0
CLEAN=0
for arg in "$@"; do
  case "$arg" in
    --dry-run|-n) DRY_RUN=1 ;;
    --clean|--expunge) CLEAN=1 ;;
    --help|-h) usage; exit 0 ;;
    *) die "unknown argument: $arg (supported: --dry-run, --clean, --help)" ;;
  esac
done

# ----------------------------------------------------------------------------
#  0. Pre-flight checks
# ----------------------------------------------------------------------------
[ "${DRY_RUN}" = 1 ] && log "Pre-flight checks (dry run)" || log "Pre-flight checks"
command -v git >/dev/null 2>&1    || die "git not found in PATH"
command -v python3 >/dev/null 2>&1 || die "python3 not found in PATH"
[ -f WORKSPACE ] && [ -d tflite ] || die "run this from the LiteRT repo root"
if [ "${DRY_RUN}" = 0 ]; then
  command -v docker >/dev/null 2>&1 || die "docker not found in PATH"
  docker info >/dev/null 2>&1       || die "Docker daemon not running (start Docker Desktop)"
fi

# We are wired specifically for the v1.4.0 source tree (the fingerprints above
# and the patches below assume it). Warn loudly if HEAD is something else.
DESC="$(git describe --tags 2>/dev/null || echo unknown)"
case "${DESC}" in
  v1.4.0*) : ;;
  *) echo "WARNING: HEAD is '${DESC}', not v1.4.0. The TF pin and patches are"
     echo "         tuned for v1.4.0 and may not apply cleanly to other tags." ;;
esac

# Heads-up on the OOM risk so a multi-hour build doesn't die silently.
if [ "${DRY_RUN}" = 0 ]; then
  MEM_BYTES="$(docker info --format '{{.MemTotal}}' 2>/dev/null || echo 0)"
  if [ "${MEM_BYTES}" -gt 0 ] && [ "${MEM_BYTES}" -lt 10737418240 ]; then
    echo "NOTE: Docker has < 10 GB RAM ($(( MEM_BYTES / 1024 / 1024 )) MB). Build is"
    echo "      capped to --jobs=${JOBS} --local_ram_resources=${RAM_MB} to avoid OOM."
  fi
fi

# ----------------------------------------------------------------------------
#  1. Build the hermetic Docker image (Ubuntu + Bazel 7.4.1 + NDK r28b + SDK 34)
# ----------------------------------------------------------------------------
# This is the repo's own build/hermetic_build.Dockerfile. --platform=linux/amd64
# because the NDK toolchain binaries are x86_64-only. (Skipped on --dry-run.)
if [ "${DRY_RUN}" = 0 ]; then
  log "Building Docker image '${IMAGE}' (${PLATFORM})"
  docker build --platform="${PLATFORM}" -t "${IMAGE}" \
    -f build/hermetic_build.Dockerfile build/

  # Named volume for Bazel's output root. WHY NOT the bind-mounted repo:
  # on macOS, Bazel's output on the Docker bind mount fails rules_python's
  # `rctx.delete("share/terminfo")` with "unlinkat: Directory not empty". Keeping
  # the output root on a native-fs volume avoids that and persists the cache
  # across runs (so re-builds are fast).
  log "Ensuring Bazel cache volume '${VOLUME}'"
  docker volume create "${VOLUME}" >/dev/null
fi

# ----------------------------------------------------------------------------
#  2. Initialise + pin the TensorFlow submodule
# ----------------------------------------------------------------------------
log "Initialising third_party/tensorflow submodule (full clone — can be slow)"
git submodule update --init third_party/tensorflow
# Fetch and check out the v2.20.0 release tag (the recorded gitlink is stale).
git -C third_party/tensorflow fetch --quiet origin tag "${TF_TAG}" || \
  git -C third_party/tensorflow fetch --quiet --tags origin || true
log "Checking out TF ${TF_TAG}"
git -C third_party/tensorflow checkout --quiet "tags/${TF_TAG}"

# ----------------------------------------------------------------------------
#  3. Apply the two source patches
# ----------------------------------------------------------------------------
# Patch A — Ruy fork (inside the TF submodule). This is the only place the crash
# fix lives. Done by rewriting third_party/ruy/workspace.bzl in place so it is
# robust to any whitespace drift and idempotent across re-runs.
log "Patching Ruy -> Sentiance fork"
RUY_WS="third_party/tensorflow/third_party/ruy/workspace.bzl"
[ -f "${RUY_WS}" ] || die "${RUY_WS} not found (unexpected TF layout)"
python3 - "${RUY_WS}" "${RUY_SHA256}" "${RUY_STRIP_PREFIX}" "${RUY_URL}" <<'PY'
import re, sys
path, sha, strip, url = sys.argv[1:5]
s = open(path).read()
if "sentiance/ruy" in s:
    assert sha in s and strip in s and url in s, "ruy workspace.bzl points at Sentiance but not the expected pinned archive"
    print("  already points at the expected Sentiance fork — skipping")
    sys.exit(0)
s = re.sub(r'sha256 = "[0-9a-f]{64}"',          'sha256 = "%s"' % sha,        s, count=1)
s = re.sub(r'strip_prefix = "ruy-[0-9a-f]+"',   'strip_prefix = "%s"' % strip,s, count=1)
s = re.sub(r'tf_mirror_urls\("https://github.com/google/ruy/archive/[0-9a-f]+\.zip"\)',
           'tf_mirror_urls("%s")' % url, s, count=1)
assert "sentiance/ruy" in s and strip in s, "ruy workspace.bzl did not match expected upstream form"
open(path, "w").write(s)
print("  done")
PY

# Patch B — NDK-r28 linker flag (LiteRT repo). NDK r28b ships LLD 19, whose
# version-script default became --no-undefined-version (since LLVM 17). The
# JNI .so's version script lists optional symbols (JNI_OnLoad, JNI_OnUnload,
# google_find_phdr) that TFLite does not define (it uses static native binding),
# so the link errors. Re-enabling --undefined-version restores the pre-LLVM-17
# lenient behavior. The flag already exists in build_def.bzl but is gated behind
# a `copybara:uncomment_begin(google-only)` block (i.e. Google's internal build
# enables it; the OSS export keeps it commented). We just uncomment it.
log "Patching tflite/build_def.bzl -> enable -Wl,--undefined-version"
python3 - tflite/build_def.bzl <<'PY'
import sys
path = "tflite/build_def.bzl"
s = open(path).read()
block = ('            # copybara:uncomment_begin(google-only)\n'
         '            # "-Wl,--undefined-version",\n'
         '            # copybara:uncomment_end\n')
# "Already applied" = the flag exists as its own *uncommented* line. (The
# pristine file only ever has it as '# "-Wl,...'.) NOTE: build_def.bzl contains
# a second, unrelated copybara block, so we must NOT key the check off the
# copybara marker — only off the uncommented flag line.
if '\n            "-Wl,--undefined-version",\n' in s:
    print("  already enabled — skipping"); sys.exit(0)
assert block in s, "expected copybara block not found in build_def.bzl (source drift?)"
s = s.replace(block,
    '            # NDK r28 lld defaults to --no-undefined-version, which errors on\n'
    '            # version-script symbols (JNI_OnLoad, google_find_phdr) that TFLite\n'
    '            # intentionally lists but does not define. Restore lenient behavior\n'
    '            # (this is what the google-only copybara block above does).\n'
    '            "-Wl,--undefined-version",\n')
open(path, "w").write(s)
print("  done")
PY

# --- Dry run stops here: all source changes are applied, nothing is built. ----
if [ "${DRY_RUN}" = 1 ]; then
  log "Dry run complete — all source changes applied, build skipped."
  echo "  TF submodule: $(git -C third_party/tensorflow rev-parse --short HEAD) (tags/${TF_TAG})"
  echo "  Applied changes:"
  git status -s third_party/tensorflow tflite/build_def.bzl 2>/dev/null | sed 's/^/    /'
  git -C third_party/tensorflow status -s third_party/ruy/workspace.bzl 2>/dev/null \
    | sed 's#^#    (submodule) #'
  echo "  Re-run without --dry-run to build the AAR."
  exit 0
fi

# ----------------------------------------------------------------------------
#  3.5 (optional, --clean) Expunge Bazel's output base before building.
# ----------------------------------------------------------------------------
# Needed only when RE-RUNNING on a reused cache volume after changing TF_TAG,
# NDK_API_LEVEL, or the patches: those flow through repository rules (local-TF
# materialization, NDK toolchain config) that Bazel does not refresh on its own.
# A fresh checkout / fresh volume does NOT need this, and it forces a full cold
# rebuild — hence opt-in rather than automatic.
if [ "${CLEAN}" = 1 ]; then
  log "Expunging Bazel output base (--clean)"
  docker rm -f litert_clean >/dev/null 2>&1 || true
  # '|| true': under Rosetta the bazel server can be slow to die and exit
  # non-zero even though the output base was removed; the clean still took.
  docker run --rm --name litert_clean \
    -v "${REPO_ROOT}":/litert_build -v "${VOLUME}":/bzlcache \
    "${IMAGE}" \
    bash -c "cd /litert_build && USE_BAZEL_VERSION=7.4.1 bazel --output_user_root=/bzlcache clean --expunge" \
    || true
fi

# ----------------------------------------------------------------------------
#  4. Build the fat AAR inside the container
# ----------------------------------------------------------------------------
# Flags mirror the repo's ci/build_android_package.sh, plus:
#   --config=use_local_tf  -> build against our patched submodule (not a remote
#                             TF tarball); reads USE_LOCAL_TF / TF_LOCAL_SOURCE_PATH
#   --output_user_root=/bzlcache -> Bazel output on the native-fs volume
#   --repo_env=ML_WHEEL_* -> TfLiteVersion() reports "2.20.0-sentiance.1"
#   --jobs / --local_ram_resources -> OOM guard for 8 GB Docker
log "Building //tflite/java:tensorflow-lite for ${ABIS} (this takes a while)"
docker rm -f litert_aar >/dev/null 2>&1 || true
docker run --rm --name litert_aar \
  -e USE_LOCAL_TF=true \
  -e TF_LOCAL_SOURCE_PATH=/litert_build/third_party/tensorflow \
  -e ANDROID_NDK_API_LEVEL="${NDK_API_LEVEL}" \
  -v "${REPO_ROOT}":/litert_build \
  -v "${VOLUME}":/bzlcache \
  "${IMAGE}" \
  bash -c "cd /litert_build && USE_BAZEL_VERSION=7.4.1 bazel --output_user_root=/bzlcache build \
    -c opt --cxxopt=--std=c++17 \
    --config=android_arm64 \
    --fat_apk_cpu=${ABIS} \
    --define=android_dexmerger_tool=d8_dexmerger \
    --define=android_incremental_dexing_tool=d8_dexbuilder \
    --repo_env=HERMETIC_PYTHON_VERSION=3.11 \
    --repo_env=ML_WHEEL_TYPE='${ML_WHEEL_TYPE}' \
    --repo_env=ML_WHEEL_VERSION_SUFFIX='${ML_WHEEL_VERSION_SUFFIX}' \
    --config=use_local_tf \
    --jobs=${JOBS} --local_ram_resources=${RAM_MB} \
    --show_timestamps \
    //tflite/java:tensorflow-lite && \
    cp -fL bazel-bin/tflite/java/tensorflow-lite.aar /litert_build/${OUTPUT}"

# ----------------------------------------------------------------------------
#  5. Sanity-check the produced AAR (exists + contains a JNI .so per ABI)
# ----------------------------------------------------------------------------
log "Checking the produced AAR"
[ -f "${OUTPUT}" ] || die "${OUTPUT} was not produced"
docker run --rm -e ABIS="${ABIS}" -v "${REPO_ROOT}":/litert_build "${IMAGE}" bash -c '
  set -e
  cd /tmp && rm -rf _verify && mkdir _verify && cd _verify
  unzip -q "/litert_build/'"${OUTPUT}"'"
  IFS=, read -r -a expected_abis <<< "${ABIS}"
  for abi in "${expected_abis[@]}"; do
    so="jni/${abi}/libtensorflowlite_jni.so"
    [ -s "${so}" ] || { echo "missing or empty ${so}" >&2; exit 1; }
    printf "  %-14s %s\n" "${abi}" "ok"
  done
  [ -s classes.jar ] || { echo "missing or empty classes.jar" >&2; exit 1; }
  [ -s AndroidManifest.xml ] || { echo "missing or empty AndroidManifest.xml" >&2; exit 1; }
'

# ----------------------------------------------------------------------------
#  6. Tidy up Bazel's convenience symlinks / generated file it drops in the repo
# ----------------------------------------------------------------------------
rm -f bazel-bin bazel-out bazel-litert_build bazel-testlogs .tf_configure.bazelrc 2>/dev/null || true

log "Done. Artifact: ${REPO_ROOT}/${OUTPUT}"
echo "  Reminder: this is build/link-verified, NOT runtime-tested."
echo "  Smoke-test on a device exercising the Ruy path before production."
