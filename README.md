<h1 align="center">GLM-5.3-Flash on a Single DGX Spark with TensorFold</h1>

<img src=".github/image.jpg" alt="GLM-5.3-Flash on a Single DGX Spark" width="100%">

<p align="center">
  <sub>by <a href="https://x.com/MiaAI_lab">Mia's AI Lab</a></sub>
  <br><br>
  <a href="https://github.com/sponsors/MiaAI-Lab" target="_blank" rel="noopener noreferrer" style="display:inline-block;margin:0 8px;vertical-align:middle;"><img src="https://img.shields.io/badge/Sponsor%20me%20on%20GitHub-181717?style=for-the-badge&logo=githubsponsors&logoColor=white" alt="Sponsor me on GitHub" height="28" style="height:28px;width:auto;vertical-align:middle;border:0;" /></a>
  <a href="https://x.com/MiaAI_lab" target="_blank" rel="noopener noreferrer" style="display:inline-block;margin:0 8px;vertical-align:middle;"><img src="https://img.shields.io/badge/Follow%20me%20on%20X-000000?style=for-the-badge&logo=x&logoColor=white" alt="Follow Mia on X" height="28" style="height:28px;width:auto;vertical-align:middle;border:0;" /></a>
</p>

Serves **GLM-5.3-Flash** from an EXL3 checkpoint on a **single NVIDIA DGX Spark** (GB10, `sm_121`, 128 GB unified memory, `TP=1`) using TensorFold's native Zig/CUDA server (`tensorfold-native`), with FP8 paged KV cache, DFlash2 speculative decoding, and vision support.

- **Engine:** [TensorFold](https://github.com/ashhart/TensorFold) commit `81de26f6` + **58 engine patches** ([patches/engine/](patches/engine/)), built in Docker with Zig `0.17.0` for `sm_121`.
- **Dual-path EXL3 (`mcg` + `mul1`):** Automatically detects the loaded checkpoint's codebook at startup (`mcg` vs `mul1`) and dispatches dedicated GB10-tuned prefill, decode, L2 prefetch, and DFlash2 cost-table paths for each.
- **Checkpoint:** `Mia-AiLab/GLM-5.3-Flash-EXL3-2.5bpw` (`mul1` 2.5bpw routed experts + native 5/6-bit `mul1` EXL3 dense/attention/`lm_head`, `94.76 GiB` on disk, `~100.17 GiB` in memory, up to `1,685` FP8 KV pages / `862,720` tokens, fits `768K` context with `CONTEXT=auto`)

## Quick Start

```sh
./start.sh            # check Spark, build image, check/download weights, launch server, run smoke test
./stop.sh             # drain and stop container, archive logs (logs/glm53-spark-*.tar.gz)
DRY_RUN=1 ./start.sh  # print the full plan without changing anything
```

### Windows / RTX Spark (WSL2)

On Windows 11 ARM64 with an NVIDIA RTX Spark (`sm_121`) and WSL2 (Ubuntu 24.04 + CUDA for WSL, no Docker needed):

```bat
start.bat             :: builds & runs natively in WSL2 (RUNTIME=native auto-detected)
stop.bat              :: drains & stops the WSL2 server and archives logs
```

Make sure `%USERPROFILE%\.wslconfig` allocates at least `memory=110GB` (and `swap=16GB`) before starting.

`./start.sh restart` rebuilds if needed and restarts cleanly. The OpenAI-compatible API listens on `http://0.0.0.0:8888/v1` (model name `GLM-5.3-Flash`).

## Performance (Single DGX Spark, GB10 `TP=1`, sparkDash)

Measured with `KV=fp8` (`KV_PAGES=on`), DFlash2 4-bit drafter, `L2PF=1` (`L2PF_SITES=f`), `PARALLEL=4`, and `ABSORB_MMA=1`.

### Decode (`GLM-5.3-Flash`, Prose · `temp 0.7` · `thinking on` · `top_k 20`)

| Concurrency | Aggregate tok/s | Per-stream tok/s | TTFT |
| :--- | ---: | ---: | ---: |
| **×1** | **43.7** | 43.7 | 258 ms |
| **×2** | **59.9** | 32.4 | 430 ms |
| **×3** | **72.5** | 25.2 | 560 ms |
| **×4** | **74.5** | 20.5 | 704 ms |

### Prefill (`GLM-5.3-Flash`)

| Context | Prefill tok/s | TTFT | Prompt tokens |
| :--- | ---: | ---: | ---: |
| **4K** | **1,343.3** | 3.37 s | 4,123 |
| **8K** | **1,324.4** | 6.51 s | 8,217 |
| **16K** | **1,307.9** | 12.85 s | 16,406 |
| **32K** | **1,297.0** | 25.59 s | 32,792 |
| **64K** | **1,284.1** | 51.36 s | 65,563 |
| **128K** | **1,265.2** | 103.92 s | 131,096 |
| **256K** | **1,228.0** | 213.80 s | 262,169 |

## Requirements

- **1× NVIDIA DGX Spark** (GB10, 128 GB unified memory, `aarch64`, CUDA 13 driver)
- Docker with NVIDIA Container Toolkit + BuildKit
- Standard host tools: `curl`, `python3`, `flock`, `tar`, `gzip`, `sha256sum`, `nvidia-smi`, `awk` (and `hf` if using `MODEL_SOURCE=download`)
- **Disk:** ~40 GiB for the Docker image, ~105–115 GiB for the checkpoint, ~10 GiB for DFlash2
- **Drafter note:** `incoai/GLM-5.3-Flash-DFlash2` is CC BY-NC-ND 4.0 (non-commercial). For commercial use set `DRAFTER=mtp` or `DRAFTER=none`.

## Memory & Context on a 128 GB Unified Spark

VRAM and system RAM share one 128 GB pool. The engine budgets from `MemAvailable` plus parked per-CPU pages minus `MEMORY_RESERVE_GIB`.

- **KV cache (`KV=fp8`, `KV_PAGES=on`):** Every stream draws from one shared pool of 512-row FP8 pages (`3.40 MiB`/page, `6.80 KiB`/token). `CONTEXT` is the per-request cap (`prompt + max_tokens`).
  - On `2.33bpw`, `CONTEXT=auto` fits `CONTEXT_MAX=786432` (`768K`) with `PARALLEL=4`.
  - On `2.5bpw` (`0058`, `100.17 GiB` model), the pool holds `~1,685` pages (`862,720` tokens), which also fits `786432` (`768K`) when `CONTEXT=auto` and `MEMORY_RESERVE_GIB=4.5`.
- **Prompt cache (`CACHE_FIRST=1`, `PROMPT_CACHE_GIB=1`, `KV_SHARE=2` on `TP=1`):** Reserves `PROMPT_CACHE_GIB` on device before sizing KV windows. With `KV_SHARE=2` (`TF_KV_SHARE=2`), kept prompts reference pages directly in the shared KV pool while only their fixed recurrent snapshot (`~438 MiB` per state) counts against `PROMPT_CACHE_GIB`—avoiding the ~91.5K-token copy-cache cliff where `438 MiB + 6.80 KiB/tok` exceeds `1024 MiB`. For 3–4 heavy concurrent agent streams, set `KV_SHARE=4` with `PROMPT_CACHE_GIB=2` (costs `~1.4 GiB` of KV pool pages); set `KV_SHARE=0` to revert to copy-based caching.
- **Host tier (`HOST_CACHE_GIB=0`):** Kept off on GB10 because host RAM and GPU memory are the same physical LPDDR5X pool.
- **Disk prompt cache (`LEARN_GIB=0`):** Set e.g. `LEARN_GIB=30` to persist prompt states under `CACHE_DIR/learn` across evictions/restarts.
- **Memory guard (`MEMGUARD=1`):** Monitors available RAM every `2s` and runs `./stop.sh` if it stays below `2.5 GiB` for `4s` to prevent OS OOM hangs.

## Configuration

Settings load in order: [scripts/config.sh](scripts/config.sh) defaults < `.env` < `scripts/local.sh` (gitignored) < exported environment variables.

| Variable | Default | Description |
| :--- | :--- | :--- |
| `MODEL_SOURCE` | `download` | `download` (HuggingFace) or `local` (use `MODEL_DIR`) |
| `MODEL_DIR` | `$DATA_DIR/model` | Path to checkpoint directory |
| `DRAFTER` | `dflash2` | `dflash2`, `mtp`, or `none` |
| `DRAFTER_BITS` | `4` | `4` or `0` (BF16) |
| `PARALLEL` | `4` | Concurrent request slots (`510 MiB` fixed state per stream) |
| `CONTEXT` | `auto` | `auto` (up to `CONTEXT_MAX=786432`) or explicit token cap (e.g. `524288`) |
| `KV` / `KV_PAGES` | `fp8` / `on` | Shared FP8 KV page pool |
| `DENSE` / `HEAD` | `q8` / `q8` | Quantization for BF16 dense/head linears (native EXL3 dense/head stays native EXL3) |
| `MEMORY_RESERVE_GIB` | `6.5` | Memory reserved for OS/host (`4.5` typical for `2.5bpw` in `scripts/local.sh`) |
| `PROMPT_CACHE_GIB` | `1` | Device prompt cache budget in GiB (`CACHE_FIRST=1`; holds recurrent snapshots when `KV_SHARE>0`) |
| `KV_SHARE` | `2` (`TP=1`) / `0` | Prompt states kept over the shared KV page pool (`TF_KV_SHARE`); avoids the ~91.5K `1 GiB` copy-cache cliff (`0` = off; use `4` with `PROMPT_CACHE_GIB=2` for 4 concurrent sessions) |
| `PREFILL_SHARE` | `0.68` | Prefill share when decoding runs concurrently (`1` = no decode interleaving) |
| `L2PF` / `L2PF_SITES` | `1` / `f` | L2 weight prefetch on decode (`f` site is tuned for `TP=1` GB10) |
| `VISION` | `1` | Enable image + video inputs (`WITH_VIDEO=1` by default, `VISION_MAX_IMAGES=50`, max `64`) |
| `THINKING` | `0` | Default `--no-thinking` (`1` enables thinking by default) |
| `REASONING_EFFORT` | `xhigh` | Default reasoning effort (`low`, `medium`, `high`, `xhigh`) |
| `EFFORT_LINE` | `thinking` | Write `Reasoning Effort` line only when thinking is enabled |
| `EXTRA_EOS` | `<\|assistant\|>` | Extra stop token so replies never echo a second turn |
| `ABSORB_MMA` | `1` | Tensor-core `absorb_q`/`expand_v` prefill speedup |
| `W8A8` | `0` | Off by default (int8 prompt activations reduce accuracy) |
| `PORT` / `HOST` | `8888` / `0.0.0.0` | API listen address and port |

Any exported `TF_*` or `TENSORFOLD_*` variable (including `TENSORFOLD_API_KEY`) is forwarded into the container.

## Engine Patches (`patches/engine/`)

58 patches applied cleanly to TensorFold `81de26f6` during `docker build`:

- **0001–0054 (`mcg` GB10 stack):** FP8 paged KV, KDA/MLA/HC kernel fusions, L2 prefetch, DFlash2 drafter + concurrency-aware cost tables, prefill `shx`/`contig_xd`/`shared_to_ey`, solo `4096`-row prompt passes, tool-call guard, `EFFORT_LINE`, and `EXTRA_EOS`.
- **0055:** EXL3 `mul1` (half-step bitwidths such as `2.5 bpw`) and full-model EXL3 dequantization support.
- **0056:** `mul1` prefill `contig_xd`, interleaved `rot_in` + `gu_k5_mul1_nsx`, GPU `glm_mm_qpack` (cutting load time from `115.5s` to `~60–65s`), and TP=1 memory aliasing.
- **0057:** Native 5/6-bit `mul1` EXL3 execution for non-expert dense, attention, shared expert, and `lm_head` weights (`exl3_linear` + `exl3_pfdense`), saving `~2.55 GiB` and boosting decode.
- **0058:** Explicit runtime `mcg` vs `mul1` dual-path dispatch — keeps all `mcg` kernels/cutoffs/cost tables untouched while enabling `mul1`-specific `pfdense` decode/MMA interleaving + `OUT_Q16_I32` `shared_to_ey` fusion, strided KDA QKV, 5/6-bit `tf_exl3_group`, 2-step bundled `K2=5` routed decode, and `mul1` DFlash2 cost tables.

## Logs & Troubleshooting

- **Logs:** `logs/current/rank0.log` (archived on `./stop.sh` to `logs/glm53-spark-*.tar.gz`, keeping the newest 10).
- **Container OOM / `memguard`:** Raise `MEMORY_RESERVE_GIB`, lower `CONTEXT` or `PARALLEL`, or set `VISION=0`.
- **Raw `<tool_call>` text in agent replies:** Export `TF_TOOL_CALL_GUARD=1` in `scripts/local.sh` and `./start.sh restart`.
- **Long-context (>300K) retrieval with thinking off:** Pass `enable_thinking: true` on the request or set `THINKING=1`.
- **Sustained long-context thermals on DGX Spark:** GB10 decode is LPDDR5X-bandwidth bound, so capping the GPU boost clock with `sudo nvidia-smi -pm 1 && sudo nvidia-smi -lgc 300,2200` (or `2000`) cuts peak prefill power (`-29%` to `-45%`) and ACPI SoC temps (`-9 °C` to `-18 °C`) with virtually zero decode `tok/s` impact (`+5%` to `+12%` on cold prefills only).

## Credits & License

- Engine: [ashhart/TensorFold](https://github.com/ashhart/TensorFold)
- Checkpoints: Mia's AI Lab (from `zai-org/GLM-5.3-Flash`); DFlash2 by `incoai`
- Full attributions in [CREDITS.md](CREDITS.md) and [NOTICE.md](NOTICE.md).
- Recipe code is licensed under [Apache License 2.0](LICENSE). Downloaded model weights keep their own licenses (`GLM-5.3-Flash-DFlash2` is CC BY-NC-ND 4.0).
