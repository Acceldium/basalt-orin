# Jetson tools

Scripts that run this build on a Jetson (integrated GPU, one shared RAM/VRAM pool). They work on any Linux box with
the same layout; the Orin specifics they exist for are described in [`../../ORIN-PORT.md`](../../ORIN-PORT.md).

Measured on an AGX Orin 64 GB (`--kv int8`, ctx 131072, drafting on): **Qwen4-35B-A3B-Unbound NVFP4** decodes
50-74 t/s across the four benchmark cases (DFlash 2 + MTP drafter, 60-73% of drafts accepted; run-to-run spread
about 10%), **Muse-Glimmer-1.5-30B NVFP4** 12.9 t/s, or 6.7 t/s at `--spec 0`, because its bundled drafter accepts
only ~22% of drafts; the rows behind both are in [`../../ORIN-PORT.md`](../../ORIN-PORT.md).

| File | What it does |
| --- | --- |
| `unbound-run.sh` | Start the server and leave one named pack resident, with `--restart`, `--stop`, `--status` (plus where the weights landed) and `--log`. Thin front over `basalt-up.sh`. |
| `basalt-up.sh` | The start/load/unload logic and the two startup races: wait out the config's background autoload, and wait out a dying server that keeps answering. |
| `decode-bench.py` | Four fixed requests against `/v1`, reporting decode and prefill tokens/s from the engine's own `timings`. `--raw` dumps that json. |
| `sync-upstream.sh` | Pull the upstream project into this ported branch: report ahead/behind, `--diff`, `--merge`, `--rebase`. Refuses a dirty tree, never pushes, and tells a real conflict apart from a git failure. |
| `basalt_jetson.example.json` | Config template: two packs on loopback, `kv: int8`, 131072 context, dynamic vision, 4 GiB VRAM reserve. |

## Set up

```sh
cp tools/jetson/basalt_jetson.example.json basalt_jetson.json   # then edit the two model paths
./tools/jetson/unbound-run.sh                                    # build the alias list from your config
```

`unbound-run.sh` keeps the alias named by `--model` (default `qwen4`) resident and unloads the rest - with one model
at a time in a 64 GB unified pool, the router would otherwise swap on every request. Change that alias to match your
config, or the other entry with `--model muse`.

Paths are derived from the script's own location: `REPO` is the checkout root (two levels up), so `bin/basalt`,
`basalt_jetson.json`, `run/basalt.pid` and `logs/basalt-*.log` all resolve inside it. Override with `REPO`, `CONFIG`
(or `BASALT_CONFIG`), `RUN_DIR`, `LOG_DIR`. If the router is configured to require a key, export `BASALT_API_KEY`.

`sync-upstream.sh` resolves paths the same way and needs one remote that points at the upstream project (named
`upstream`, or the remote whose URL matches `Basalt-Ampere` and this branch does not push to). See
[Updating from upstream](../../ORIN-PORT.md#updating-from-upstream).

Neither script installs anything, and nothing here starts on boot: the server only runs when you run one of these.

Exit status: 0 running · 2 the server never came up · 3 the model is not resident · 4 another model is still resident.
