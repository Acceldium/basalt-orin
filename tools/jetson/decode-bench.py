#!/usr/bin/env python3
"""decode-bench.py - four fixed requests against an OpenAI-compatible endpoint, reporting decode and prefill speed.

    ./decode-bench.py http://127.0.0.1:8080/v1 qwen4            # a basalt router
    ./decode-bench.py http://127.0.0.1:8090/v1 my-llama-model    # llama.cpp's /v1
    ./decode-bench.py URL MODEL --raw                            # also dump the engine's own timings json

The cases are a fixed set (512 tokens at thinking `high`, 256 at `none` behind a 165-token prompt, 1024 at `none`,
1024 at `xhigh`) so two engines or two configs can be read side by side. Nothing here is configurable on purpose:
same prompts, same sampling, same lengths, every time. Numbers come from the server's `timings` block, so short
runs under-report - a drafter needs a few dozen tokens before its window pays, and the 256-token row is where that
shows. Decode drifts +-10% run to run on a shared machine; run a case twice if the margin matters.
"""
import json, urllib.request, sys

if len(sys.argv) < 3:
    print(__doc__.strip().splitlines()[2])
    raise SystemExit("usage: decode-bench.py URL MODEL [--raw]")
BASE, MODEL = sys.argv[1], sys.argv[2]
LONG = ("You are a compiler. Enumerate and explain every pass a modern C++ compiler performs from source "
        "to linked binary, in detail, with the IR each stage uses. ") * 4
ESSAY = ("Write a detailed 900-word essay on how NVLink, PCIe and shared memory differ for multi-GPU "
         "inference. No headings, continuous prose.")
PROOF = ("Prove that sqrt(2) is irrational, then discuss which proofs generalise to cube root of 2 and "
         "to roots of general polynomials.")
HAIKU = "Why does a spinning top stay upright? Reason carefully."
CASES = [("C thinking high, 512 tok", "high", 512, HAIKU),
         ("D thinking off, 256, long prompt", "none", 256, LONG + "Now summarise the whole thing in three sentences."),
         ("E thinking off, 1024 tok", "none", 1024, ESSAY),
         ("F thinking xhigh, 1024 tok", "xhigh", 1024, PROOF)]
for tag, effort, n, prompt in CASES:
    body = {"model": MODEL, "messages": [{"role": "user", "content": prompt}], "max_tokens": n,
            "temperature": 1.0, "top_p": 0.95, "top_k": 20}
    if effort:
        body["reasoning_effort"] = effort
    req = urllib.request.Request(BASE.rstrip("/") + "/chat/completions", data=json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json"})
    try:
        d = json.load(urllib.request.urlopen(req, timeout=1800))
    except Exception as e:                                    # noqa: BLE001
        print(f"{tag:<32} FAILED {e}")
        continue
    t = d.get("timings", {})
    if "--raw" in sys.argv:
        print(tag, json.dumps(t))
    acc = ""
    if t.get("draft_n"):
        acc = f"  draft acc {t.get('draft_n_accepted', 0) / t['draft_n'] * 100:3.0f}%"
    print(f"{tag:<32} decode {t.get('predicted_per_second', 0):6.1f} t/s  "
          f"({t.get('predicted_n', 0)} tok in {t.get('predicted_ms', 0) / 1000:.1f}s)  "
          f"prefill {t.get('prompt_per_second', 0):6.1f} t/s ({t.get('prompt_n', 0)} tok, "
          f"ttft {t.get('prompt_ms', 0) / 1000:.1f}s){acc}")
