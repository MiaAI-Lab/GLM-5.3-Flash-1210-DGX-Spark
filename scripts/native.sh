#!/usr/bin/env bash
# Native (non-Docker) build and process runtime for TP=1 (e.g. Windows + WSL2 on RTX Spark, or bare-metal Linux).
# Sourced by scripts/prepare.sh, start.sh and stop.sh when RUNTIME=native.

native_prefix_default() {
  if [[ -w /opt || $(id -u) == 0 ]]; then
    printf '%s\n' '/opt/tensorfold-glm53'
  else
    printf '%s\n' "$DATA_DIR/native"
  fi
}

native_nvcc() {
  if [[ -n "${NVCC_BIN:-}" && -x "$NVCC_BIN" ]]; then printf '%s\n' "$NVCC_BIN"
  elif command -v nvcc >/dev/null 2>&1; then command -v nvcc
  elif [[ -x /usr/local/cuda/bin/nvcc ]]; then printf '%s\n' '/usr/local/cuda/bin/nvcc'
  else return 1; fi
}

native_check_platform() {
  local machine nvcc_path missing=() cmd
  machine=$(uname -m)
  [[ "$machine" == aarch64 ]] || fail E_PLATFORM "Native runtime expects aarch64 (got $machine)."
  nvcc_path=$(native_nvcc 2>/dev/null || true)
  [[ -n "$nvcc_path" ]] || fail E_DEPENDENCY 'Missing nvcc (CUDA toolkit). Install CUDA or add /usr/local/cuda/bin to PATH.'
  for cmd in git python3 curl cmake nasm xz tar; do
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
  done
  command -v g++ >/dev/null 2>&1 || missing+=(g++)
  if [[ "$WITH_VIDEO" == 1 ]]; then
    for cmd in make perl; do command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd"); done
  fi
  if (( ${#missing[@]} )); then
    if [[ $(id -u) == 0 ]] && command -v apt-get >/dev/null 2>&1; then
      log "[I_DEPS] Installing missing build dependencies: ${missing[*]}"
      DEBIAN_FRONTEND=noninteractive apt-get update -qq
      local pkgs=()
      for cmd in "${missing[@]}"; do
        case "$cmd" in
          xz) pkgs+=(xz-utils) ;;
          *) pkgs+=("$cmd") ;;
        esac
      done
      DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ca-certificates "${pkgs[@]}"
    else
      fail E_DEPENDENCY "Missing build tool(s): ${missing[*]}. Install them (e.g. apt-get install -y cmake nasm xz-utils g++ git curl make perl) and retry."
    fi
  fi
  log "[I_PLATFORM] Native runtime ready ($machine, nvcc: $nvcc_path)."
  if [[ "${MODEL_SOURCE:-download}" == download ]] && ! command -v hf >/dev/null 2>&1; then
    if [[ -x /opt/hf-venv/bin/hf ]]; then
      export PATH="/opt/hf-venv/bin:$PATH"
    elif [[ $(id -u) == 0 ]] && command -v apt-get >/dev/null 2>&1; then
      log "[I_DEPS] Installing huggingface_hub CLI (hf)..."
      DEBIAN_FRONTEND=noninteractive apt-get update -qq
      DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends python3-venv python3-pip
      python3 -m venv /opt/hf-venv
      /opt/hf-venv/bin/pip install -q -U huggingface_hub
      ln -sf /opt/hf-venv/bin/hf /usr/local/bin/hf
    else
      fail E_DEPENDENCY "Missing command: hf (install with: pip install -U huggingface_hub)."
    fi
  fi
}

native_build_tag() {
  printf '%s|%s|%s|%s\n' "$TF_REF" "$PATCHES_HASH" "$SM" "$WITH_VIDEO"
}

native_image_ready() {
  [[ -x "$NATIVE_PREFIX/native/bin/tensorfold-native" && -f "$NATIVE_PREFIX/BUILD-INFO" ]] || return 1
  grep -qxF "recipe_tag=$(native_build_tag)" "$NATIVE_PREFIX/BUILD-INFO" 2>/dev/null
}

native_ensure_zig() {
  local zig_bin="/opt/zig/zig"
  if command -v zig >/dev/null 2>&1 && [[ "$(zig version 2>/dev/null || true)" == "$ZIG_VERSION" ]]; then
    command -v zig; return 0
  fi
  if [[ -x "$zig_bin" && "$("$zig_bin" version 2>/dev/null || true)" == "$ZIG_VERSION" ]]; then
    printf '%s\n' "$zig_bin"; return 0
  fi
  local zdir="$DATA_DIR/zig-$ZIG_VERSION"
  if [[ -x "$zdir/zig" && "$("$zdir/zig" version 2>/dev/null || true)" == "$ZIG_VERSION" ]]; then
    printf '%s\n' "$zdir/zig"; return 0
  fi
  local url="https://ziglang.org/download/${ZIG_VERSION}/zig-aarch64-linux-${ZIG_VERSION}.tar.xz"
  local tmp="/tmp/zig-${ZIG_VERSION}.tar.xz"
  log "[I_BUILD] Downloading Zig ${ZIG_VERSION}..."
  curl -fsSL --retry 3 -o "$tmp" "$url"
  echo "${ZIG_SHA256}  ${tmp}" | sha256sum -c - >/dev/null
  mkdir -p "$zdir"
  tar -xJf "$tmp" -C "$zdir" --strip-components=1
  rm -f "$tmp"
  [[ "$("$zdir/zig" version)" == "$ZIG_VERSION" ]] || fail E_BUILD "Zig version check failed."
  printf '%s\n' "$zdir/zig"
}

native_prepare_engine() {
  if native_image_ready; then
    log "[I_IMAGE] Native binary ready ($NATIVE_PREFIX, tag $(native_build_tag))."
    return 0
  fi
  if [[ "$DRY_RUN" == 1 ]]; then
    log "Native build (to $NATIVE_PREFIX):"
    log "  Zig ${ZIG_VERSION}, TensorFold ${TF_REF:0:8}, ${PATCHES_COUNT:-58} patches, SM=${SM}, WITH_VIDEO=${WITH_VIDEO}"
    return 0
  fi

  local zig_bin nvcc_path src_dir build_root
  zig_bin=$(native_ensure_zig)
  nvcc_path=$(native_nvcc)
  build_root="$DATA_DIR/build"
  mkdir -p "$build_root" "$NATIVE_PREFIX/native/lib" "$NATIVE_PREFIX/LICENSES"

  # 1. Codecs (libjpeg-turbo 3.1.4.1 + libwebp 1.6.0)
  local jpeg_ver=3.1.4.1 jpeg_sha=ecae8008e2cc9ade2f2c1bb9d5e6d4fb73e7c433866a056bd82980741571a022
  local webp_ver=1.6.0 webp_sha=e4ab7009bf0629fd11982d4c2aa83964cf244cffba7347ecd39019a9e38c4564
  if [[ ! -f "$NATIVE_PREFIX/native/lib/libturbojpeg.so.0" ]]; then
    log "[I_BUILD] Building libjpeg-turbo ${jpeg_ver}..."
    rm -rf "$build_root/jpeg" "$build_root/jpeg.tar.gz"
    curl -fsSL --retry 3 -o "$build_root/jpeg.tar.gz" \
      "https://github.com/libjpeg-turbo/libjpeg-turbo/releases/download/${jpeg_ver}/libjpeg-turbo-${jpeg_ver}.tar.gz"
    echo "${jpeg_sha}  ${build_root}/jpeg.tar.gz" | sha256sum -c - >/dev/null
    mkdir -p "$build_root/jpeg"
    tar -xzf "$build_root/jpeg.tar.gz" -C "$build_root/jpeg" --strip-components=1
    cmake -S "$build_root/jpeg" -B "$build_root/jpeg/out" -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_INSTALL_PREFIX=/codecs -DCMAKE_INSTALL_LIBDIR=lib \
      -DENABLE_SHARED=ON -DENABLE_STATIC=OFF -DWITH_TURBOJPEG=ON -DWITH_JAVA=OFF -DWITH_TOOLS=OFF -DWITH_TESTS=OFF
    cmake --build "$build_root/jpeg/out" -j"$(nproc)" --target turbojpeg
    install -D -m 0755 "$(readlink -f "$build_root/jpeg/out/libturbojpeg.so.0")" "$NATIVE_PREFIX/native/lib/libturbojpeg.so.0"
    rm -rf "$build_root/jpeg" "$build_root/jpeg.tar.gz"
  fi
  if [[ ! -f "$NATIVE_PREFIX/native/lib/libwebpdecoder.so.3" ]]; then
    log "[I_BUILD] Building libwebp ${webp_ver}..."
    rm -rf "$build_root/webp" "$build_root/webp.tar.gz"
    curl -fsSL --retry 3 -o "$build_root/webp.tar.gz" \
      "https://storage.googleapis.com/downloads.webmproject.org/releases/webp/libwebp-${webp_ver}.tar.gz"
    echo "${webp_sha}  ${build_root}/webp.tar.gz" | sha256sum -c - >/dev/null
    mkdir -p "$build_root/webp"
    tar -xzf "$build_root/webp.tar.gz" -C "$build_root/webp" --strip-components=1
    cmake -S "$build_root/webp" -B "$build_root/webp/out" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=ON \
      -DWEBP_BUILD_ANIM_UTILS=OFF -DWEBP_BUILD_CWEBP=OFF -DWEBP_BUILD_DWEBP=OFF -DWEBP_BUILD_GIF2WEBP=OFF \
      -DWEBP_BUILD_IMG2WEBP=OFF -DWEBP_BUILD_VWEBP=OFF -DWEBP_BUILD_WEBPINFO=OFF -DWEBP_BUILD_WEBPMUX=OFF \
      -DWEBP_BUILD_EXTRAS=OFF -DWEBP_BUILD_LIBWEBPMUX=OFF
    cmake --build "$build_root/webp/out" -j"$(nproc)" --target webpdecoder
    install -D -m 0755 "$(readlink -f "$build_root/webp/out/libwebpdecoder.so.3")" "$NATIVE_PREFIX/native/lib/libwebpdecoder.so.3"
    rm -rf "$build_root/webp" "$build_root/webp.tar.gz"
  fi

  # 2. xgrammar v0.2.8
  local xg_dir="$build_root/xgrammar"
  local xg_commit=97787376faee5ed8466cfad57c99855e4ce2f6aa
  if [[ ! -d "$xg_dir/.git" ]] || [[ "$(git -C "$xg_dir" rev-parse HEAD 2>/dev/null || true)" != "$xg_commit" ]]; then
    log "[I_BUILD] Fetching xgrammar v0.2.8..."
    rm -rf "$xg_dir"
    git clone -q --depth 1 --branch v0.2.8 --recurse-submodules https://github.com/mlc-ai/xgrammar.git "$xg_dir"
    [[ "$(git -C "$xg_dir" rev-parse HEAD)" == "$xg_commit" ]] || fail E_BUILD "xgrammar commit mismatch."
  fi

  # 3. TensorFold + engine patches
  src_dir="$build_root/tensorfold"
  log "[I_BUILD] Fetching TensorFold ${TF_REF:0:8} and applying patches..."
  rm -rf "$src_dir"
  mkdir -p "$src_dir"
  git -C "$src_dir" init -q .
  git -C "$src_dir" remote add origin "$TF_REPO"
  git -C "$src_dir" fetch -q --depth 1 origin "$TF_REF"
  git -C "$src_dir" checkout -q --detach FETCH_HEAD
  shopt -s nullglob
  local patches=("$REPO_ROOT"/patches/engine/*.patch) p
  for p in "${patches[@]}"; do
    git -C "$src_dir" apply --check "$p" && git -C "$src_dir" apply "$p" \
      || fail E_BUILD "Patch failed to apply: ${p##*/}"
  done
  shopt -u nullglob
  log "[I_BUILD] Applied ${#patches[@]} engine patch(es). Building native + grammar for sm_${SM}..."

  local start_s=$SECONDS
  ( cd "$src_dir"
    "$zig_bin" build native grammar --prefix "$NATIVE_PREFIX" --summary failures \
      ${ZIG_JOBS:+-j${ZIG_JOBS}} -Doptimize=fast -Dcpu="${ZIG_CPU}" -Dstrip=false \
      -Dnvcc="$nvcc_path" -Dsm="${SM}" -Dxgrammar="$xg_dir"
    if [[ "$WITH_VIDEO" == 1 ]]; then
      log "[I_BUILD] Building video support (WITH_VIDEO=1)..."
      mkdir -p "$build_root/ffmpeg"
      bash tools/zig/build_ffmpeg.sh "$build_root/ffmpeg"
      "$zig_bin" build video -Dffmpeg="$build_root/ffmpeg" --prefix "$NATIVE_PREFIX" \
        -Doptimize=fast -Dcpu="${ZIG_CPU}" --summary failures
    fi
  ) || fail E_BUILD "Zig build failed."
  log "[I_BUILD] Built in $((SECONDS - start_s)) s."

  {
    echo "recipe_tag=$(native_build_tag)"
    echo "tf_repo=${TF_REPO}"
    echo "tf_ref=${TF_REF}"
    echo "zig=${ZIG_VERSION} cpu=${ZIG_CPU} sm=${SM}"
    echo "arch=$(uname -m)"
  } > "$NATIVE_PREFIX/BUILD-INFO"
}

native_pid_file() { printf '%s\n' "$STATE_DIR/native.pid"; }

native_is_running() {
  local pf pid
  pf=$(native_pid_file)
  [[ -f "$pf" ]] || return 1
  pid=$(cat "$pf" 2>/dev/null || true)
  [[ -n "$pid" && "$pid" =~ ^[0-9]+$ ]] || return 1
  kill -0 "$pid" 2>/dev/null
}

native_start_rank0() {
  local model_arg="$MODEL_DIR"
  if [[ -f "$WORKER_OVERLAY" ]]; then
    # Overlay config.json beside model? TensorFold reads --config if supported, else copy/overlay not needed unless bits missing.
    # For native mode, if overlay exists and differs, pass --config if supported or warn.
    :
  fi
  local -a env_kv=()
  local i=0
  while (( i < ${#ENV_ARGS[@]} )); do
    if [[ "${ENV_ARGS[i]}" == "-e" ]]; then
      local kv="${ENV_ARGS[i+1]}"
      if [[ "$kv" != *=* ]]; then
        kv="${kv}=${!kv:-}"
      fi
      # Remap container mount paths (/templates/..., /state) to host paths
      kv="${kv/\/templates\/chat_template.jinja/$TEMPLATE_FILE}"
      if [[ "$kv" == HOME=/state/home ]]; then kv="HOME=$CACHE_DIR/home"; fi
      env_kv+=("$kv")
      i=$((i + 2))
    else
      i=$((i + 1))
    fi
  done

  # Remap container /dflash2 in SERVE_ARGS to $DFLASH2_DIR, and /templates/chat_template.jinja to $TEMPLATE_FILE
  local -a native_args=()
  local arg
  for arg in "${SERVE_ARGS[@]}"; do
    arg="${arg/\/dflash2/$DFLASH2_DIR}"
    arg="${arg/\/templates\/chat_template.jinja/$TEMPLATE_FILE}"
    native_args+=("$arg")
  done

  local cuda_dir="/usr/local/cuda"
  local ld_path="$NATIVE_PREFIX/native/lib:${cuda_dir}/lib:${cuda_dir}/lib64:/usr/lib/wsl/lib:${LD_LIBRARY_PATH:-}"
  mkdir -p "$CACHE_DIR/nv" "$STATE_DIR"

  if [[ "$DRY_RUN" == 1 ]]; then
    log "Here (native):"
    plan env -u LD_PRELOAD "HOME=$CACHE_DIR" "CUDA_CACHE_PATH=$CACHE_DIR/nv" "LD_LIBRARY_PATH=$ld_path" \
      TF_GLM_RANK=0 TF_GLM_WORLD=1 TF_CUDA_DEVICE=0 "${env_kv[@]}" \
      "$NATIVE_PREFIX/native/bin/tensorfold-native" serve "$model_arg" "${native_args[@]}"
    return 0
  fi

  (
    exec 8>&-
    export HOME="$CACHE_DIR"
    export CUDA_CACHE_PATH="$CACHE_DIR/nv"
    export PATH="${cuda_dir}/bin:$PATH"
    export LD_LIBRARY_PATH="$ld_path"
    export TF_GLM_RANK=0 TF_GLM_WORLD=1 TF_CUDA_DEVICE=0
    for kv in "${env_kv[@]}"; do
      export "$kv"
    done
    exec "$NATIVE_PREFIX/native/bin/tensorfold-native" serve "$model_arg" "${native_args[@]}"
  ) </dev/null >> "$RUN_LOG_DIR/rank0.log" 2>&1 &
  local pid=$!
  printf '%s\n' "$pid" > "$(native_pid_file)"
  log "Started rank 0 natively (pid $pid, logs: $RUN_LOG_DIR/rank0.log)."
}

native_stop_process() {
  local pf pid waited=0
  pf=$(native_pid_file)
  if ! native_is_running; then
    rm -f "$pf"
    return 0
  fi
  pid=$(cat "$pf")
  log "Stopping native rank 0 (pid $pid, up to $STOP_TIMEOUT s)..."
  kill -TERM "$pid" 2>/dev/null || true
  while kill -0 "$pid" 2>/dev/null && (( waited < STOP_TIMEOUT )); do
    sleep 1
    waited=$((waited + 1))
  done
  if kill -0 "$pid" 2>/dev/null; then
    warn W_STOP "Native rank 0 (pid $pid) still running after ${STOP_TIMEOUT}s; sending SIGKILL."
    kill -KILL "$pid" 2>/dev/null || true
    sleep 1
  fi
  if kill -0 "$pid" 2>/dev/null; then
    fail E_STOP "Native rank 0 (pid $pid) did not stop."
  fi
  rm -f "$pf"
}
