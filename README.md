<h1 align="center">GLM-5.3-Flash 1210 for DGX Spark with TensorFold</h1>

<p align="center">
  <strong>Release Version: 1210</strong>
</p>

<img src=".github/image.jpg" alt="GLM-5.3-Flash 1210 for DGX Spark with TensorFold" width="100%">

<p align="center">
  <sub>by <a href="https://x.com/MiaAI_lab">Mia's AI Lab</a></sub>
  <br><br>
  <a href="https://github.com/sponsors/MiaAI-Lab" target="_blank" rel="noopener noreferrer" style="display:inline-block;margin:0 8px;vertical-align:middle;"><img src="https://img.shields.io/badge/Sponsor%20me%20on%20GitHub-181717?style=for-the-badge&logo=githubsponsors&logoColor=white" alt="Sponsor me on GitHub" height="28" style="height:28px;width:auto;vertical-align:middle;border:0;" /></a>
  <a href="https://x.com/MiaAI_lab" target="_blank" rel="noopener noreferrer" style="display:inline-block;margin:0 8px;vertical-align:middle;"><img src="https://img.shields.io/badge/Follow%20me%20on%20X-000000?style=for-the-badge&logo=x&logoColor=white" alt="Follow Mia on X" height="28" style="height:28px;width:auto;vertical-align:middle;border:0;" /></a>
</p>

Serves **GLM-5.3-Flash** from an EXL3 checkpoint on **1× or 2× NVIDIA DGX Spark** (GB10, `sm_121`, 128 GB unified memory per Spark, `TP=1` via `./start.sh` or `TP=2` over ConnectX-7 RoCE v2 + NFS via `./start-tp2.sh`) using TensorFold's native Zig/CUDA server (`tensorfold-native`), with FP8 paged KV cache, DFlash2 speculative decoding, and vision support.

- **Engine:** [TensorFold](https://github.com/ashhart/TensorFold) commit `81de26f6` + **98 engine patches** ([patches/engine/](patches/engine/)), built in Docker with Zig `0.17.0` for `sm_121`.
- **Dual-path EXL3 (`mcg` + `mul1`):** Automatically detects the loaded checkpoint's codebook at startup (`mcg` vs `mul1`) and dispatches dedicated GB10-tuned prefill, decode, L2 prefetch, and DFlash2 cost-table paths for each.
- **Checkpoints (auto-downloaded from Hugging Face by default):**
  - `QUANT=2.5bpw` (default for both `TP=1` and `TP=2`): [`Mia-AiLab/GLM-5.3-Flash-EXL3-2.5bpw`](https://huggingface.co/Mia-AiLab/GLM-5.3-Flash-EXL3-2.5bpw) (`mul1` 2.5bpw routed experts + native 5/6-bit `mul1` EXL3 dense/attention/`lm_head`, ~94.8 GiB on disk, ~100.3 GiB in memory at `TP=1` / ~54.9 GiB per Spark at `TP=2`)
  - `QUANT=4bpw` (`TP=2` only): [`Mia-AiLab/GLM-5.3-Flash-EXL3-v2-4bpw`](https://huggingface.co/Mia-AiLab/GLM-5.3-Flash-EXL3-v2-4bpw) (`mul1` 4bpw routed experts + native 5/6-bit `mul1` EXL3 dense/attention/`lm_head`, ~150 GiB on disk, ~81.4 GiB per Spark at `TP=2`)
  - Optional: `MODEL_SOURCE=local` with `MODEL_DIR`

## Quick Start

```sh
# Single DGX Spark (TP=1, auto-downloads 2.5bpw from HF)
./start.sh            # check Spark, build image, check/download weights, launch server, run smoke test
./stop.sh             # drain and stop container, archive logs (logs/glm53-spark-*.tar.gz)
DRY_RUN=1 ./start.sh  # print the full plan without changing anything

# Two DGX Sparks (TP=2, auto-downloads from HF, weights over NFS from head)
WORKER=spark6 ./start-tp2.sh              # default 2.5bpw (or set WORKER=... in scripts/local.sh)
QUANT=4bpw WORKER=spark6 ./start-tp2.sh   # 4bpw (Mia-AiLab/GLM-5.3-Flash-EXL3-v2-4bpw)
./stop-tp2.sh                             # stop both ranks and archive logs (STOP_NFS=1 removes NFS sidecar)
```

`./start.sh restart` / `./start-tp2.sh restart` rebuilds if needed and restarts cleanly. The OpenAI-compatible API listens on `http://0.0.0.0:8888/v1` (model name `GLM-5.3-Flash`).

## Performance (sparkDash)

All benchmarks below were measured via **sparkDash** on `GLM-5.3-Flash-EXL3-2.5bpw` (`mul1` + native 5/6-bit EXL3) with `KV=fp8` (`KV_PAGES=on`), DFlash2 4-bit drafter, `L2PF=1`, `PARALLEL=4`, and `ABSORB_MMA=1`.

### Single DGX Spark (`TP=1`, 1× GB10)

#### Decode (`GLM-5.3-Flash`, Prose · `temp 1` · `thinking on` · `top_k 20`)

| Concurrency | Aggregate tok/s | Per-stream tok/s | TTFT |
| :--- | ---: | ---: | ---: |
| **×1** | **44.7** | 44.7 | 243 ms |
| **×2** | **64.7** | 33.4 | 412 ms |
| **×3** | **70.3** | 24.7 | 563 ms |
| **×4** | **76.0** | 20.6 | 712 ms |

#### Prefill (`GLM-5.3-Flash`)

| Context | Prefill tok/s | TTFT | Prompt tokens |
| :--- | ---: | ---: | ---: |
| **4K** | **1,944.0** | 2.42 s | 4,120 |
| **8K** | **1,893.5** | 4.64 s | 8,217 |
| **16K** | **1,872.6** | 9.06 s | 16,411 |
| **32K** | **1,865.0** | 17.88 s | 32,794 |
| **64K** | **1,841.1** | 35.91 s | 65,560 |
| **128K** | **1,801.6** | 73.06 s | 131,096 |
| **256K** | **1,727.6** | 152.05 s | 262,166 |

### Dual DGX Spark (`TP=2`, 2× GB10, ConnectX-7 RoCE v2 + NFS)

#### Decode (`GLM-5.3-Flash`, Prose · `temp 1` · `thinking on` · `top_k 20`)

| Concurrency | Aggregate tok/s | Per-stream tok/s | TTFT |
| :--- | ---: | ---: | ---: |
| **×1** | **57.7** | 57.7 | 198 ms |
| **×2** | **73.8** | 41.1 | 315 ms |
| **×3** | **89.2** | 31.1 | 427 ms |
| **×4** | **96.0** | 26.5 | 544 ms |

#### Prefill (`GLM-5.3-Flash`)

| Context | Prefill tok/s | TTFT | Prompt tokens |
| :--- | ---: | ---: | ---: |
| **4K** | **2,900.4** | 1.65 s | 4,119 |
| **8K** | **2,904.7** | 3.05 s | 8,217 |
| **16K** | **2,956.9** | 5.77 s | 16,408 |
| **32K** | **3,008.1** | 11.13 s | 32,792 |
| **64K** | **2,972.5** | 22.28 s | 65,562 |
| **128K** | **2,920.5** | 45.11 s | 131,096 |
| **256K** | **2,803.4** | 93.74 s | 262,166 |

## Requirements

- **1× NVIDIA DGX Spark** (GB10, 128 GB unified memory, `aarch64`, CUDA 13 driver)
- Docker with NVIDIA Container Toolkit + BuildKit
- Standard host tools: `curl`, `python3`, `flock`, `tar`, `gzip`, `sha256sum`, `nvidia-smi`, `awk` (and `hf` if using `MODEL_SOURCE=download`)
- **Disk:** ~40 GiB for the Docker image, ~105–115 GiB for the checkpoint, ~10 GiB for DFlash2
- **Drafter note:** `incoai/GLM-5.3-Flash-DFlash2` is CC BY-NC-ND 4.0 (non-commercial). For commercial use set `DRAFTER=mtp` or `DRAFTER=none`.

## Memory, Context & Concurrency (`TP=1` vs `TP=2`)

VRAM and system RAM share one 128 GB unified LPDDR5X pool per Spark. The engine budgets from `MemAvailable` plus parked per-CPU pages minus `MEMORY_RESERVE_GIB`. Every stream draws from one shared pool of 512-row FP8 KV pages (`3.40 MiB`/page, `6.80 KiB`/token); `CONTEXT` is the per-request cap (`prompt + max_tokens`).

| Mode / Quant | Model / Spark | Max Context (per request) | Max Concurrent (`PARALLEL`) | Total Shared FP8 KV Pool | Prompt Cache / Reserve |
| :--- | ---: | ---: | ---: | ---: | ---: |
| **`TP=1` · `2.5bpw`** (`./start.sh`) | `100.29 GiB` | **`768K`** (`786,432`) | **4 streams** (`638 MiB` fixed/stream) | **`~806K` tokens** (`1,574` pages · `5.22 GiB`) | `1.0 GiB` / `4.5 GiB` |
| **`TP=2` · `2.5bpw`** (`./start-tp2.sh`) | `54.86 GiB` | **`1M`** (`1,048,576`) | **4 streams** (`431 MiB` fixed/stream; 4× full `1M`) | **`4.20M` tokens** (`8,196` pages · `27.20 GiB`) | `5.0 GiB` / `6.5 GiB` |
| **`TP=2` · `4bpw`** (`QUANT=4bpw ./start-tp2.sh`) | `81.44 GiB` | **`1M`** (`1,048,576`) | **4 streams** (`455 MiB` fixed/stream; 2× full `1M`) | **`2.77M` tokens** (`5,415` pages · `17.97 GiB`) | `5.0 GiB` / `6.5 GiB` |

- **Prompt cache (`CACHE_FIRST=1`, `KV_SHARE=2` on `TP=1`):** Reserves `PROMPT_CACHE_GIB` (`1.0 GiB` at `TP=1`, `5.0 GiB` at `TP=2`) on device before sizing KV windows. With `KV_SHARE=2` (`TF_KV_SHARE=2`), kept prompts reference pages directly in the shared KV pool while only their fixed recurrent snapshot (`~438 MiB` per state) counts against `PROMPT_CACHE_GIB`—avoiding the ~91.5K-token copy-cache cliff where `438 MiB + 6.80 KiB/tok` exceeds `1024 MiB`. For 3–4 heavy concurrent agent streams at `TP=1`, set `KV_SHARE=4` with `PROMPT_CACHE_GIB=2` (`~1.4 GiB` of KV pool pages); set `KV_SHARE=0` to revert to copy-based caching.
- **Host tier (`HOST_CACHE_GIB=0`):** Kept off on GB10 because host RAM and GPU memory are the same physical LPDDR5X pool.
- **Disk prompt cache (`LEARN_GIB=0`):** Set e.g. `LEARN_GIB=30` to persist prompt states under `CACHE_DIR/learn` across evictions/restarts.
- **Memory guard (`MEMGUARD=1`):** Monitors available RAM every `2s` on active Spark(s) and runs `./stop.sh` if any stays below `2.5 GiB` for `4s` to prevent OS OOM hangs.

## Configuration

Settings load in order: [scripts/config.sh](scripts/config.sh) defaults < `.env` < `scripts/local.sh` (gitignored) < exported environment variables.

| Variable | Default | Description |
| :--- | :--- | :--- |
| `MODEL_SOURCE` | `download` | `download` (HuggingFace) or `local` (use `MODEL_DIR`) |
| `QUANT` | `2.5bpw` | `2.5bpw` (`Mia-AiLab/GLM-5.3-Flash-EXL3-2.5bpw`) or `4bpw` (`Mia-AiLab/GLM-5.3-Flash-EXL3-v2-4bpw`, `TP=2` only) |
| `MODEL_DIR` | `$DATA_DIR/model` | Path to checkpoint directory (`model-4bpw` when `QUANT=4bpw`) |
| `DRAFTER` | `dflash2` | `dflash2`, `mtp`, or `none` |
| `DRAFTER_BITS` | `4` | `4` or `0` (BF16) |
| `PARALLEL` | `4` | Concurrent request slots (`510 MiB` fixed state per stream) |
| `CONTEXT` | `auto` | `auto` (up to `786432` at `TP=1`, `1048576` at `TP=2`) or explicit token cap |
| `KV` / `KV_PAGES` | `fp8` / `on` | Shared FP8 KV page pool |
| `DENSE` / `HEAD` | `q8` / `q8` (`TP=1`) or `bf16` (`TP=2`) | Quantization for BF16 dense/head linears (native EXL3 dense/head stays native EXL3) |
| `MEMORY_RESERVE_GIB` | `4.5` (`TP=1`) / `6.5` (`TP=2`) | Memory reserved for OS/host |
| `PROMPT_CACHE_GIB` | `1` (`TP=1`) / `5` (`TP=2`) | Device prompt cache budget in GiB (`CACHE_FIRST=1`; holds recurrent snapshots when `KV_SHARE>0`) |
| `KV_SHARE` | `2` (`TP=1`) / `0` (`TP=2`) | Prompt states kept over the shared KV page pool (`TF_KV_SHARE`); avoids the ~91.5K `1 GiB` copy-cache cliff (`0` = off; use `4` with `PROMPT_CACHE_GIB=2` for 4 concurrent sessions) |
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

98 patches applied cleanly to TensorFold `81de26f6` during `docker build`:

- **0001–0054 (`mcg` GB10 stack):** FP8 paged KV, KDA/MLA/HC kernel fusions, L2 prefetch, DFlash2 drafter + concurrency-aware cost tables, prefill `shx`/`contig_xd`/`shared_to_ey`, solo `4096`-row prompt passes, tool-call guard, `EFFORT_LINE`, and `EXTRA_EOS`.
- **0055–0058 (`mul1` dual-path foundation):** EXL3 `mul1` (half-step bitwidths such as `2.5 bpw`), native 5/6-bit `mul1` EXL3 dense/attention/shared/`lm_head` (`exl3_linear` + `exl3_pfdense`), GPU `glm_mm_qpack`, and runtime `mcg` vs `mul1` dispatch.
- **0059–0073 (`TP=1` `mul1` decode & prefill stack):** Vectorized `wc10` + 4×2 FWHT `pfdense`, FP8 Tensor Core (`QMMA.16832`) `pfdense` / `gu` / `mla`, `down_k5_m2_atomic` L2 tiling, `rerank128` + batched MLA, KDA multi-round deferred journal, and calibrated `TP=1` `mul1` DFlash2 cost tables.
- **0074–0093 (`TP=2` `mul1` & `4bpw` stack):** `TP=2` `mla32` FP8-TC prefill, Exact-MC RoCE sampler + Q4 DFlash2 + `rerank128`, calibrated `TP=2` `mul1` cost tables + `global_lambda`, `pair4096` zero-copy BF16 partials, sharded native-EXL3 dense/`lm_head`, large-tile `pfd_fp8_256` + interleaved `down_k5_m1_fp8`, fused `keep_and_block` + post-verify RoCE control IPC, fused HC/KDA QKV decode, and `mul1` `K2=8` (`4bpw`) kernels.
- **0094 (`TP=2` overlap correctness):** MLA early pieces defer `absorb_q`; after the tail completes `q_b`, one full-range absorb produces valid queries. Fixes tool-call failures and 145–191 token prompt corruption while keeping dense, shared-expert, KDA and the other MLA overlap work enabled (issues #3, #6). `scripts/tests/pieced_overlap_live.py` is the live forced/automatic tool-call regression.
- **0095 (`TP=2` pieced BF16-partial deadlock fix):** `useBf16Part` now decides BF16-vs-fp32 partial exchange on the smallest rank share (`n / world`) instead of the calling rank's own share, fixing the deterministic 127-row piece NCCL/RoCE deadlock where rank 0 (64 rows) chose BF16 and rank 1 (63 rows) chose fp32 (issue #5).
- **0096 (`TP=2` paired prefill prompt-cache mark fix):** `pairedRows` (`tailPairRa` and non-tail `pair4096`) and `takesTwo` now check `hasMarkIn` across the full paired span `(start, start + ra + rb)` rather than only chunk `a` `(start, start + ra]`, fixing skipped prompt-cache checkpoints (`cached_tokens: 0`) on TP=2 prompts whose marks land in chunk `b`.
- **0099 (rows disk read-back room):** two room gates in the rows tier killed every disk candidate for a spare-hook-no-trim-hook family (GLM CUDA is one): `capacity` charged the budget-sized snapshot pool's free as a fixed cost and counted no kept entry reclaimable, and the restore fit check subtracted the pool's free from the budget room. Unprotected kept entries now count as reclaimable, the candidate room caps at what eviction frees, and fit is checked pool-side against the spare; no-spare and trim families keep the old formulas. The end-to-end GLM CUDA disk tier ships with the open #15.
- **0100 (silent disk-restore skip note):** a disk state that matches the prompt but does not fit the cache's room is now noted on the engine log (blocked size, room in MiB, and what the request resumes instead) instead of being skipped in silence; selection is unchanged.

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
