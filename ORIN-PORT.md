# Orin (sm_87) port — fork-local notes

Upstream Basalt builds for one compute capability per binary: 8.0, 8.6, 8.9, 12.0, 12.1. A Jetson Orin (AGX Orin,
Xavier successor) is **sm_87** — Ampere kernels are not portable across the CC gate, and L4T R36.x stops at CUDA 12.6
(CUDA 13 needs the R580 driver branch, which NVIDIA does not ship for Tegra). This branch adds Orin as a build target.

Measured here: AGX Orin 64 GB, 16 SM @ 1300 MHz, L4T R36.4.7 / JetPack 6, CUDA 12.6.11, driver 540.4.0, glibc 2.35,
12 CPU cores, 61 GiB unified memory (GPU and host share one pool — this is an *integrated* GPU to Basalt, the same
class of machine as the DGX Spark path, not a discrete card).

## Toolchain (no root needed)

CUDA 12.6's `nvcc` refuses a host compiler newer than GCC 13, and Basalt needs GCC 13+ for its C++23 usage; Ubuntu
22.04 ships 11.4. A conda-forge toolchain covers it without sudo:

```sh
conda create -y -n basalt-build -c conda-forge gcc=13.2 gxx=13.2 cmake ninja
CC=/path/to/env/bin/aarch64-conda-linux-gnu-gcc
CXX=/path/to/env/bin/aarch64-conda-linux-gnu-g++
```

## Configure and build

```sh
cmake -B build-orin -G Ninja -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_CUDA_COMPILER=/usr/local/cuda-12.6/bin/nvcc \
      -DCMAKE_CUDA_ARCHITECTURES=87 -DBASALT_CUDA_MIN_OVERRIDE=12.6 \
      -DCMAKE_C_COMPILER=$CC -DCMAKE_CXX_COMPILER=$CXX -DCMAKE_CUDA_HOST_COMPILER=$CXX \
      -DBASALT_MODELS="qwen4exp;museglimmer"          # or `all`
cmake --build build-orin -j 10
```

Configure prints `Arm64, NEON CPU kernels; CUDA arch 87`. The CPU has `asimddp`, so the NEON dot-product kernels build.

## What the port needed

Six files. Every change is `#if`-gated on `CUDART_VERSION`, so CUDA 13 / sm_80-86-89-120-121 builds compile unchanged.

| File | Gate hit | Port |
| --- | --- | --- |
| `cmake/target_arch.cmake` | accepted only 80/86/89/120/121 | accept `87` |
| `cmake/requirements.cmake` | hard fail below CUDA 13.0, and the driver floor in `data/min-driver.txt` (580) | `BASALT_CUDA_MIN_OVERRIDE` lowers the toolkit floor (warns instead of failing); the driver floor is checked against the override |
| `src/core/vmm.cpp` | `CU_DEVICE_ATTRIBUTE_HOST_NUMA_VIRTUAL_MEMORY_MANAGEMENT_SUPPORTED` (CUDA 12.8+) | `host_numa_vmm_supported()` reports false below 12.8, so host pieces come from ordinary pinned memory — correct on a SoC with one shared pool |
| `include/basalt/prefill/cpu_rows.hpp` | `cudaMemcpyBatchAsync` / `cudaMemcpyAttributes` (CUDA 13) | one `cudaMemcpyAsync` per run, the fallback the callers already use when the batched path is off |
| `src/kernels/cuda/window_gemm.cuh` | `__nv_atomic_fetch_add(..., ACQ_REL, DEVICE)` (CUDA 13 atomics) | split-K ticket: `__threadfence()` by every slice writer before the barrier, `atomicAdd` for the ticket, `__threadfence()` by the winning thread — same device-scope release/acquire |
| `src/models/qwen4exp/decode/mtp/conditional.cpp` | `cudaGraphAddNode` grew a `nodeSources` argument in CUDA 13 | call the 5-argument CUDA 12 form |

No kernel needed an architecture change: FP4/FP8 paths are already gated on `__CUDA_ARCH__ >= 890` (and FP8 on
`CUDART_VERSION >= 12080`), the NVFP4 decode path runs on Ampere's FP16 MMA path as it does on sm_86, and the cuBLASLt
use stays inside the sm_80-safe symbol set.

## Updating from upstream

This branch tracks `dunkman/Basalt-Ampere`, and GitHub's `Sync fork` button compares each branch of the fork against
`dunkman/Basalt-Ampere:ampere-sm86`. Two routes, either is fine:

**Button.** *Sync fork* on the `ampere-sm86` branch: it tracks upstream exactly (0 ahead, 0 behind), so it is always a
clean fast-forward. Then fold it into the port locally: `git fetch && git merge upstream/ampere-sm86` or the script
below. Syncing `orin-sm87` directly works while the button is willing; when the port's own commits make the branch
diverged, the button only fast-forwards and the local merge is the one that works.

**Command.** `./tools/jetson/sync-upstream.sh`, one clone, both remotes as a fork clone has them
(`origin` the fork, `upstream` the parent):

```sh
./tools/jetson/sync-upstream.sh              # fetch, report ahead/behind, list the commits you lack
./tools/jetson/sync-upstream.sh --diff       # and the files they touch
./tools/jetson/sync-upstream.sh --merge      # take them (--rebase keeps the port's commits on top)
```

It refuses to run on a dirty tree, never pushes and never force-pushes, and separates a real conflict (a
`MERGE_HEAD` or unmerged path) from a git failure that changed nothing, because those want opposite responses.
After a merge: `cmake --build build-orin -j 10`, then the ctest gate above, then push.

Two upstream changes are the ones that break an sm_87 build. New CUDA 13 API usage anywhere in the tree (all six
files in the table above were found this way, and the compiler names the symbol). A raised toolkit or driver floor
in `cmake/requirements.cmake` or `data/min-driver.txt`, which `BASALT_CUDA_MIN_OVERRIDE` papers over: it lowers the
toolkit floor (and warns), but the driver floor is still checked against the lowered value, so a raised floor can
still stop the configure. The upstream chain is one link longer than it looks: `dunkman/Basalt-Ampere` is itself
a fork, so merge from it rather than from its parent, or you merge a tree this build was never tested against.

## Packs on this machine

Built into the pack directory (any path - the config names each pack absolutely):

- `Qwen4-35B-A3B-Unbound-NVFP4.basalt` — 32.0 GiB, downloaded from
  [nokeepai/Qwen4-35B-A3B-Unbound-Basalt](https://huggingface.co/nokeepai/Qwen4-35B-A3B-Unbound-Basalt)
  (`hf download nokeepai/Qwen4-35B-A3B-Unbound-Basalt Qwen4-35B-A3B-Unbound-NVFP4.basalt --local-dir models`),
  sha256 `68ac0661…c2b8` (matches the repo's `SHA256SUMS.txt`). NVFP4 routed experts, int8 dense projections and head,
  FP8 hyper-connections, IQ4_NL PLE, with the vision tower, the MTP drafter (with its draft vocabulary) and RadixArk's
  DFlash 2 drafter already inside — so the converter and `--drafter` steps below are not needed for this pack.
  It replaces the locally converted `Qwen4-35B-A3B-UD-Q5_K_XL.basalt` (41.5 GiB), which is deleted; the GGUFs it was
  made from are kept in a separate model tree: 41 GB of shards, plus `mmproj-F16.gguf` and an MTP drafter.

  The GGUF conversion path, kept for packs that are not published:
  ```sh
  python3 tools/convert/convert.py --gguf Qwen4-35B-A3B-UD-Q5_K_XL-00001-of-00002.gguf --mmproj mmproj-F16.gguf \
      --compat-bf16 --workers 8 --out .../Qwen4-35B-A3B-UD-Q5_K_XL.basalt            # Q8_0 hyper-connections need the flag
  python3 tools/convert/convert.py --drafter .../Qwen4-35B-A3B-Dflash2 --into .../Qwen4-35B-A3B-UD-Q5_K_XL.basalt
  ```
  The drafter (+34% decode) is why `--spec` stays on. A GGUF-converted pack has no draft vocabulary (no
  `mtp/draft_vocab`), so its drafts score the whole head and are cheaper than an official pack's.
- `Muse-Glimmer-1.5-30B-Unbound-NVFP4.basalt` — 18.0 GiB, downloaded; drafter and vision tower already inside.

## Running

```sh
./bin/basalt doctor --config basalt_orin.json      # checks driver, CC, cuBLAS, RAM, disk, port
./bin/basalt serve  --config basalt_orin.json      # OpenAI + Anthropic API on 127.0.0.1:8080
./bin/basalt serve  --config basalt_muse.json
```

`vram-reserve-mib` has no integrated-GPU default — set it to what Linux and the desktop need (the configs use 6144 for
the 39.5 GiB Qwen4 load and 4096 for the 18 GiB Muse load). With one shared pool, Basalt auto-selects `--ple-io ram`
for the n-gram table and skips the duplicate RAM copy of resident experts; watch `free -h`, since a 39.5 GiB pack plus
14.3 GiB of table leaves the OS a few GiB.

## Measured (AGX Orin, `--kv int8`; ctx 32768 for the Q5_K_XL rows, 131072 for the Unbound rows)

| Model | Decode | Prefill | Notes |
| --- | --- | --- | --- |
| Qwen4-35B-A3B Q5_K_XL, no drafter | 26.1 t/s | 568 t/s @ 664 tok | `--spec 0` equivalent; previous pack, experts in VRAM |
| Qwen4-35B-A3B Q5_K_XL + DFlash 2 | 34.9 t/s | | previous pack; 455 drafts, 300 accepted |
| Qwen4-35B-A3B-Unbound NVFP4, thinking `xhigh` | 66.1 t/s | 418 t/s @ 165 tok | 1024 tokens, 69% of drafts accepted, `dl=2.6`; 56.3 t/s with thinking off, 48.9 t/s over 256 tokens (56% accepted) |
| Qwen4-35B-A3B-Unbound NVFP4, starved | 14.9 t/s | 27 t/s @ 31 tok | the same pack with no RAM: a second engine (`llama-server` on :8090) held 45 GiB, so 16.8 GiB of experts fell to SSD (`ssd=77.7%`) |
| Muse Glimmer 1.5 30B NVFP4, no drafting | 6.7 t/s | | `--spec 0`: the bundled drafter is worth ~2x |
| Muse Glimmer 1.5 30B NVFP4, `--spec 8` | 12.9 t/s | 405 t/s @ 833 tok | acceptance only 22%: the drafter is the base model's, the target is the Unbound tune |
| load time | 39.5 GiB in 40 s | 2.3 GB/s | previous pack; experts in VRAM, n-gram table in RAM |
| load time, Unbound NVFP4 | 30.3 GiB in 30 s | 2.3 GB/s | cuda0 19.1 GiB + n-gram table 10.7 GiB locked in RAM; the router calls the model ready 44.5 s after the swap starts |
| load time, Muse | 16.3 GiB in 8.3 s | 2.0 GB/s | router swap between models: 17-58 s |

### Against the same model as a GGUF on llama.cpp

Same machine, same prompts, one script (`tools/jetson/decode-bench.py URL MODEL`, four cases: 512 tokens thinking `high`; 256 tokens thinking off behind a
165-token prompt; 1,024 tokens thinking off; 1,024 tokens thinking `xhigh`), one engine resident at a time. Basalt
runs `--kv int8`, ctx 131072, DFlash 2 with `verify-window=8`; llama.cpp runs the fallback route as configured here
(`--n-gpu-layers 99 --flash-attn on --ctx-size 131072 --cache-type-k/v q8_0`), and the draft row adds the stock MTP
head at `--spec-draft-n-max 8`. Decode tokens/s:

| engine and pack | 512 `high` | 256 `off` (long prompt) | 1024 `off` | 1024 `xhigh` | prefill | pack | RAM used |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Basalt `Unbound-NVFP4` + DFlash 2 | 63.5 | 61.3 | 50.1 | **73.5** | 425 t/s @ 165 tok | 32.0 GiB | 44 GiB |
| llama.cpp `UD-Q5_K_XL`, no drafter | 28.3 | 28.2 | 28.2 | 28.2 | 251 t/s @ 165 tok | 40.2 GiB | 47 GiB |
| llama.cpp `UD-Q5_K_XL` + MTP draft 8 | 22.7 | 26.3 | 20.3 | 25.2 | 220 t/s @ 165 tok | 41.8 GiB | 49 GiB |

Basalt is 1.8 to 2.6x faster per token and uses less RAM doing it. llama.cpp is flat at 28.2 t/s (35.5 ms a token)
because it has nothing to speculate with, and its MTP head makes things **worse**: 16 to 25% acceptance, so the draft
window costs more than it saves - that head is the same MTP drafter the Basalt pack carries, which Basalt leaves in
favour of DFlash 2 (60 to 73% accepted). Read the ratio as engine + quant + tune together: the GGUF is the stock
`Qwen4-35B-A3B` at Q5_K_XL and the Basalt pack is the Unbound tune at NVFP4, so this is not one isolated variable.
Basalt's own run-to-run spread is about +-10% (the 1024-token `off` case read 56.3, then 50.1 t/s).

Vision on this pack is verified working here: OCR of a rendered card read back `NK-742` and `32.02 GiB` exactly
(673 prompt tokens, 1.1 s of prefill), and a shape check counted 3 red / 3 blue / 2 green circles correctly.
`vision: dynamic` in the config puts the tower on the card (`vision=gpu0` in the server line).

## Launcher: `tools/jetson/basalt-up.sh`

The launcher scripts and a config template live in `tools/jetson/`. Copy `basalt_jetson.example.json` to `basalt_jetson.json`
at the top of the checkout, point the two `model` paths at your packs, and the scripts find everything else relative
to the checkout: `bin/basalt`, `run/` for the pid file, `logs/` for the server log. Each is overridable (`REPO`,
`CONFIG` or `BASALT_CONFIG`, `RUN_DIR`, `LOG_DIR`); `BASALT_API_KEY` is sent as a bearer token if the router is
configured to ask for one - the config here binds to loopback and asks for nothing.

`basalt_jetson.json` keeps both packs on `127.0.0.1:8080`. The router keeps **one model resident** (39.5 GiB +
16.3 GiB does not fit the 61 GiB pool), so a request for the other one swaps: the client waits, no 503.

```sh
./tools/jetson/basalt-up.sh                  # start if needed, load muse, put every other model away
./tools/jetson/basalt-up.sh --model qwen4    # same, other alias
./tools/jetson/basalt-up.sh --restart        # fresh server
./tools/jetson/basalt-up.sh --status         # what is resident now
./tools/jetson/basalt-up.sh --others sleep    # park instead of unload (keeps the RAM copy, wakes faster)
```

Process model matters for scripting: `bin/basalt serve` is a python supervisor (`python -m serve.server`, holds the
port) that spawns one `bin/basalt --serve --model ...` engine **per model in its own process group**, so stopping
means signalling the supervisor and then sweeping leftover engines - which the script does. Control endpoints used:
`POST /v1/load {"model": NAME}`, `POST /v1/unload {"model": NAME}` (also `/sleep`, `/wake`), read back from
`GET /v1/models` (`status.value`) and `GET /v1/status` (`loading`, `concurrency.queued`).

Two races the script has to survive, both measured:

- The server's own autoload of the **first config entry** runs in the background after the API opens. Loading another
  model without waiting gets that model evicted a minute later, so it waits for a settled router first.
- A server that is dying keeps answering for several seconds, so a "is the API up" poll can greet a stale server.
  It waits for the port to close, then requires `/v1/status.started` to be newer than its own launch.

### `tools/jetson/unbound-run.sh` - one command for the Unbound pack

A thin front over `basalt-up.sh` that always names its own alias (that script's own default is `muse`, which is how a
"start the Unbound pack" call ended up swapping to Muse) and adds `--stop`, `--log` and a placement read-out taken
from the newest server log.

```sh
./tools/jetson/unbound-run.sh                  # start if needed, keep qwen4 (the Unbound NVFP4 pack) resident
./tools/jetson/unbound-run.sh --restart        # fresh server: re-plans the weights, do it after anything frees RAM
./tools/jetson/unbound-run.sh --status         # resident models, where the weights landed, RAM left
./tools/jetson/unbound-run.sh --stop           # supervisor down, engine children swept, port closed
./tools/jetson/unbound-run.sh --log            # follow the newest server log
```

## Pi coding agent

The pack is the `qwen4` entry of a `basalt-jetson` provider in `~/.pi/agent/models.json` (`baseUrl
http://127.0.0.1:8080/v1`, `api openai-completions`, a dummy key - the router asks for none), with `reasoning: true`, a
`thinkingLevelMap` onto the pack's `xhigh|high|low|none`, and the checkpoint's sampling defaults (temp 1.0,
top_p 0.95, top_k 20). `pi --list-models qwen4` lists it, and with `defaultModel` set to `basalt-jetson/qwen4` in `settings.json` a new
pi session runs on this pack once it is loaded. Pi is a client like any other: it does
not start or stop the server, so run `unbound-run.sh` first.

## Known gaps

- **Video input is off**: the system's FFmpeg is 4.x (`libavformat.so.58`); Basalt wants 6+. Install FFmpeg 6-9 and it
  is picked up; images and text work regardless.
- CUDA 12.6 is the ceiling here, so this stays a fork path: no CUDA 13-only paths (batched copy, scoped atomics,
  host-NUMA VMM, FP8-in-cuBLASLt) and no upstream sm_87 builds.
- A GGUF-converted pack has no `dense_i8`/`head_i8`/FP8 prefill sections, so prefill runs the BF16 GEMM path — an
  official pack or a `--checkpoint` build is faster per prompt. The Qwen4 slot runs an official pack again, so this
  only comes back if a GGUF is ever reconverted.
- `--others sleep` is a no-op with the default `max-loaded-models: 1`, since the router already ends the other engine;
  it matters only if that is raised. Untested here because both packs together exceed the pool.

## Fallback engine

The llama.cpp checkout on this box is at `1.2.0-dev` build 3161 (`3bc92c891`, 2026-12-27), rebuilt for sm_87 with the system GCC 11
and CUDA 12.6. It now has the hot swap Basalt has - `POST /models/load`, `POST /models/unload`,
`--sleep-idle-seconds` - plus an Anthropic-shaped `/v1/messages`, so the old `llama-server` route on `:8090` stays a
usable fallback for the Q8 27B file that has no Basalt pack.
