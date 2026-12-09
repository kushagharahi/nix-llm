#!/usr/bin/env python3
"""
Empirical Benchmark & models.ini Tuning Harness for Qwen4-35B-A3B (Q8_0 vs Native BF16)
Testing Dec 2026 llama.cpp MoE Cache (#29887), Direct I/O Disk Tier (#33698, #34038),
Pinned Host Experts (#33612, #33966), Built-in MTP, and 262K -> 1M Contexts
on AMD RX 6800 XT (16 GiB VRAM) + Ryzen 9 7900X (32 GB RAM) + PCIe 4.0 NVMe.
"""

import argparse
import json
import os
import re
import signal
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any

BENCH_DIR = Path(__file__).resolve().parent
REPO_ROOT = BENCH_DIR.parent
DEFAULT_MODELS_ROOT = Path(os.environ.get("BENCH_MODELS_ROOT", REPO_ROOT / "models"))
RESULTS_JSON = BENCH_DIR / "results" / "empirical_q8_bf16_results.json"

MODELS = {
    "Q8_0": {
        "rel_paths": [
            "qwen4-35b-q8/Qwen4-35B-A3B-Q8_0-00001-of-00002.gguf",
            "Q8_0/Qwen4-35B-A3B-Q8_0-00001-of-00002.gguf",
        ],
        "backbone_gib": 35.61,
        "engram_gib": 20.27,
    },
    "BF16": {
        "rel_paths": [
            "qwen4-35b-bf16/Qwen4-35B-A3B-BF16-00001-of-00003.gguf",
            "BF16/Qwen4-35B-A3B-BF16-00001-of-00003.gguf",
        ],
        "backbone_gib": 66.91,
        "engram_gib": 38.15,
    },
}


def find_vram_used_path() -> Path | None:
    best: tuple[int, Path] | None = None
    for total_file in Path("/sys/class/drm").glob("card*/device/mem_info_vram_total"):
        used_file = total_file.with_name("mem_info_vram_used")
        if used_file.exists():
            try:
                total = int(total_file.read_text().strip())
                if best is None or total > best[0]:
                    best = (total, used_file)
            except Exception:
                pass
    return best[1] if best else None


VRAM_USED_PATH = find_vram_used_path()


def load_results() -> dict[str, Any]:
    if RESULTS_JSON.exists():
        return json.loads(RESULTS_JSON.read_text())
    return {"runs": [], "long_ctx_200k": []}


def save_results(data: dict[str, Any]) -> None:
    RESULTS_JSON.parent.mkdir(parents=True, exist_ok=True)
    tmp = RESULTS_JSON.with_suffix(".tmp")
    tmp.write_text(json.dumps(data, indent=2))
    tmp.replace(RESULTS_JSON)


def read_vram_mib() -> float:
    if VRAM_USED_PATH is None:
        return 0.0
    try:
        return int(VRAM_USED_PATH.read_text().strip()) / (1024 * 1024)
    except Exception:
        return 0.0


def read_rss_mib(pid: int) -> float:
    try:
        status = Path(f"/proc/{pid}/status").read_text()
        m = re.search(r"VmRSS:\s+(\d+)\s+kB", status)
        if m:
            return int(m.group(1)) / 1024.0
    except Exception:
        pass
    return 0.0


def read_mem_avail_mib() -> float:
    try:
        meminfo = Path("/proc/meminfo").read_text()
        m = re.search(r"MemAvailable:\s+(\d+)\s+kB", meminfo)
        if m:
            return int(m.group(1)) / 1024.0
    except Exception:
        pass
    return 0.0


class ResourceMonitor:
    def __init__(self, pid: int):
        self.pid = pid
        self.peak_vram_mib = read_vram_mib()
        self.peak_rss_mib = 0.0
        self.min_mem_avail_mib = read_mem_avail_mib()
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._loop, daemon=True)

    def start(self) -> None:
        self._thread.start()

    def stop(self) -> None:
        self._stop.set()
        self._thread.join(timeout=1.0)

    def _loop(self) -> None:
        while not self._stop.is_set():
            v = read_vram_mib()
            r = read_rss_mib(self.pid)
            a = read_mem_avail_mib()
            if v > self.peak_vram_mib:
                self.peak_vram_mib = v
            if r > self.peak_rss_mib:
                self.peak_rss_mib = r
            if a > 0 and a < self.min_mem_avail_mib:
                self.min_mem_avail_mib = a
            time.sleep(0.1)


def backend_env(backend: str, extra_env: dict[str, str] | None = None) -> dict[str, str]:
    env = os.environ.copy()
    if backend == "vulkan":
        env["AMD_VULKAN_ICD"] = "RADV"
    elif backend == "rocm":
        env["HIP_VISIBLE_DEVICES"] = "0"
        env["GPU_ENABLE_WGP_MODE"] = "0"
        env["HSA_OVERRIDE_GFX_VERSION"] = "10.3.0"
    if extra_env:
        env.update(extra_env)
    return env


BENCH_PROMPT = """You are optimizing a Linux NixOS + llama.cpp Router setup for an MoE LLM.
Write a clean Python 3.13 CLI script (`moe_trace_summary.py`) with type hints and `unittest` unit tests that:
1. Parses `llama-server` log lines reporting `MoE cache size`, `pinned ... MiB of mmap'd weights`, `direct I/O`, and hit/miss statistics.
2. Computes effective PCIe/NVMe bandwidth per token and ranks candidate `models.ini` sections by generation tokens/sec per GiB of VRAM.
3. Outputs a Markdown report table and exits non-zero if any preset hit OOM.
Provide the complete implementation and tests."""


def run_single_server_config(
    *,
    label: str,
    model_name: str,
    bin_dir: Path,
    backend: str,
    device: str | None,
    ncmoe: int,
    moe_cache_mib: int,
    moe_cpu_share: float,
    load_mode: str = "auto",
    lazy_mode: str = "auto",
    direct_io_env: str | None = None,
    threads: int = 12,
    threads_batch: int = 24,
    ubatch: int = 512,
    ctx_size: int = 262144,
    cache_k: str = "q8_0",
    cache_v: str = "q8_0",
    spec_type: str = "draft-mtp",
    spec_max: int = 2,
    temp: float = 1.0,
    max_tokens: int = 384,
    prompt_text: str = BENCH_PROMPT,
    warmup: bool = True,
    port: int = 18092,
) -> dict[str, Any]:
    mpath = DEFAULT_MODELS_ROOT / MODELS[model_name]["rel_paths"][0]
    for rel in MODELS[model_name]["rel_paths"]:
        cand = DEFAULT_MODELS_ROOT / rel
        if cand.exists():
            mpath = cand
            break
    server_bin = bin_dir / "llama-server"

    cmd = [
        str(server_bin),
        "--model", str(mpath),
        "--host", "127.0.0.1",
        "--port", str(port),
        "-lv", "4",
        "--no-webui",
        "--fit", "off",
        "--n-gpu-layers", "99",
        "--n-cpu-moe", str(ncmoe),
        "--load-mode", load_mode,
        "--lazy-mode", lazy_mode,
        "--override-tensor", "per_layer_token_embd=CPU",
        "--flash-attn", "on",
        "--parallel", "1",
        "--threads", str(threads),
        "--threads-batch", str(threads_batch),
        "--ubatch-size", str(ubatch),
        "--batch-size", "2048",
        "--ctx-size", str(ctx_size),
        "--cache-type-k", cache_k,
        "--cache-type-v", cache_v,
        "--spec-type", spec_type,
    ]
    if moe_cache_mib > 0:
        cmd.extend([
            "--moe-cache-mib", str(moe_cache_mib),
            "--moe-cache-cpu-share", f"{moe_cpu_share:.2f}",
        ])
    if device:
        cmd.extend(["--device", device])
    if spec_type == "ngram-mod":
        cmd.extend([
            "--spec-ngram-mod-n-match", "24",
            "--spec-draft-n-min", "4",
            "--spec-draft-n-max", str(spec_max),
        ])
    elif spec_type == "draft-mtp":
        cmd.extend([
            "--spec-draft-n-max", str(spec_max),
        ])

    extra_env = {}
    if direct_io_env is not None:
        extra_env["LLAMA_MOE_CACHE_DIRECT_IO"] = direct_io_env

    t_boot0 = time.time()
    proc = subprocess.Popen(
        cmd,
        env=backend_env(backend, extra_env),
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    mon = ResourceMonitor(proc.pid)
    mon.start()

    log_lines: list[str] = []

    def drain() -> None:
        assert proc.stdout is not None
        for ln in proc.stdout:
            log_lines.append(ln.rstrip("\n"))

    t_log = threading.Thread(target=drain, daemon=True)
    t_log.start()

    rec: dict[str, Any] = {
        "label": label,
        "model": model_name,
        "backend": backend,
        "device": device,
        "ncmoe": ncmoe,
        "moe_cache_mib": moe_cache_mib,
        "moe_cpu_share": moe_cpu_share,
        "load_mode": load_mode,
        "lazy_mode": lazy_mode,
        "direct_io_env": direct_io_env,
        "threads": threads,
        "threads_batch": threads_batch,
        "ubatch": ubatch,
        "ctx_size": ctx_size,
        "cache_kv": f"{cache_k}/{cache_v}",
        "spec_type": spec_type,
        "spec_max": spec_max,
        "temp": temp,
    }

    try:
        ready = False
        for _ in range(300):  # up to 150s for huge model / pinning init
            if proc.poll() is not None:
                break
            try:
                with urllib.request.urlopen(f"http://127.0.0.1:{port}/health", timeout=1.5) as resp:
                    if resp.status == 200 and b"ok" in resp.read():
                        ready = True
                        break
            except Exception:
                pass
            time.sleep(0.5)

        if not ready:
            rec["ok"] = False
            rec["error"] = "\n".join(log_lines[-20:])
            return rec

        rec["boot_s"] = round(time.time() - t_boot0, 2)
        rec["idle_vram_mib"] = round(read_vram_mib(), 1)
        rec["idle_rss_mib"] = round(read_rss_mib(proc.pid), 1)

        # Short 32-token warmup to populate MoE ClassLRU & pin/page tables before timed run
        if warmup:
            wp = json.dumps({
                "messages": [{"role": "user", "content": "Write a 3-line Python hello world function."}],
                "max_tokens": 48,
                "temperature": 0.0,
                "seed": 1,
                "chat_template_kwargs": {"reasoning_effort": "low"},
            }).encode()
            wreq = urllib.request.Request(
                f"http://127.0.0.1:{port}/v1/chat/completions",
                data=wp,
                headers={"Content-Type": "application/json"},
            )
            with urllib.request.urlopen(wreq, timeout=240) as resp:
                _ = resp.read()

        payload = json.dumps({
            "messages": [{"role": "user", "content": prompt_text}],
            "max_tokens": max_tokens,
            "temperature": temp,
            "top_p": 0.95,
            "top_k": 20,
            "min_p": 0.0,
            "seed": 42,
            "chat_template_kwargs": {"preserve_thinking": True, "reasoning_effort": "low"},
        }).encode()

        req = urllib.request.Request(
            f"http://127.0.0.1:{port}/v1/chat/completions",
            data=payload,
            headers={"Content-Type": "application/json"},
        )
        t0 = time.time()
        with urllib.request.urlopen(req, timeout=900) as resp:
            body = json.loads(resp.read().decode())
        wall_s = round(time.time() - t0, 2)

        timings = body.get("timings", {})
        msg = body["choices"][0]["message"]
        content = (msg.get("content") or "")
        reasoning = (msg.get("reasoning_content") or "")

        draft_n = timings.get("draft_n", 0)
        draft_acc = timings.get("draft_n_accepted", 0)

        rec.update({
            "ok": True,
            "prompt_tokens": timings.get("prompt_n"),
            "prompt_ts": round(timings.get("prompt_per_second", 0.0), 2),
            "gen_tokens": timings.get("predicted_n"),
            "gen_ts": round(timings.get("predicted_per_second", 0.0), 2),
            "draft_n": draft_n,
            "draft_accepted": draft_acc,
            "draft_accept_pct": round(100.0 * draft_acc / draft_n, 1) if draft_n > 0 else 0.0,
            "wall_s": wall_s,
            "response_preview": (content or reasoning)[-240:],
        })
    except Exception as e:
        rec["ok"] = False
        rec["error"] = f"{e} | tail: " + " // ".join(log_lines[-10:])
    finally:
        # Send SIGINT so ~llama_moe_cache() runs log_stats() cleanly!
        if proc.poll() is None:
            proc.send_signal(signal.SIGINT)
            try:
                proc.wait(timeout=12)
            except Exception:
                proc.terminate()
                try:
                    proc.wait(timeout=4)
                except Exception:
                    proc.kill()
        mon.stop()
        t_log.join(timeout=3.0)

        rec["peak_vram_mib"] = round(mon.peak_vram_mib, 1)
        rec["peak_rss_mib"] = round(mon.peak_rss_mib, 1)
        rec["min_mem_avail_mib"] = round(mon.min_mem_avail_mib, 1)

        moe_logs = [
            ln for ln in log_lines
            if any(k in ln.lower() for k in (
                "moe_cache", "moe cache", "pinned", "direct i/o", "hits", "misses", "draft acceptance", "indexer"
            ))
        ]
        rec["moe_logs"] = moe_logs[-25:]

    return rec


def build_205k_haystack_prompt() -> tuple[str, str]:
    """Construct a ~205,000-token code/config haystack with two exact embedded needles."""
    needle_a = "SECRET_PORT_OVERRIDE = 47291"
    needle_b = "ENGRAM_HASH_SALT_HEX = '0x9f4b2c81e7'"
    block = (
        "# Module configuration block for distributed build node\n"
        "def compute_shard_routing(layer_idx: int, token_hash: int) -> tuple[int, int]:\n"
        "    bucket = ((layer_idx * 1315423911) ^ token_hash) & 0xFFFF\n"
        "    primary = bucket % 256\n"
        "    backup = (bucket // 256) % 256\n"
        "    return primary, backup\n\n"
    )  # ~65 tokens per block
    # 3,150 blocks * ~65 tokens ~= ~205,000 tokens!
    chunks: list[str] = []
    for i in range(3150):
        if i == 740:
            chunks.append(f"# CRITICAL CONFIG A:\n{needle_a}\n\n")
        elif i == 2490:
            chunks.append(f"# CRITICAL CONFIG B:\n{needle_b}\n\n")
        chunks.append(f"# --- Section {i:04d} ---\n" + block)
    chunks.append(
        "\nBased on the full file above, what are the exact values of `SECRET_PORT_OVERRIDE` "
        "and `ENGRAM_HASH_SALT_HEX`? Reply concisely with both exact values."
    )
    return "".join(chunks), "47291"


def cmd_sweep(args: argparse.Namespace) -> None:
    res = load_results()
    bin_dir = Path(args.bin_dir)
    model_name = args.model
    device = args.device

    mpath = DEFAULT_MODELS_ROOT / MODELS[model_name]["rel_paths"][0]
    for rel in MODELS[model_name]["rel_paths"]:
        cand = DEFAULT_MODELS_ROOT / rel
        if cand.exists():
            mpath = cand
            break
    if not mpath.exists():
        print(f"ERROR: Model {model_name} not found at {mpath}", file=sys.stderr)
        sys.exit(1)

    configs: list[dict[str, Any]] = []

    if args.preset == "moe-arch":
        c_mib = 5888 if model_name == "Q8_0" else 3072
        st_nc = 33 if model_name == "Q8_0" else 38
        hy_nc = 36 if model_name == "Q8_0" else 39
        hy_mib = 2816 if model_name == "Q8_0" else 1536
        # Phase 1: Sweep MoE Cache Size, CPU Share, Pinned Host Experts (auto vs mmap), Direct I/O, and Static vs Cached at 262K ctx
        configs = [
            {"label": "static_no_cache_262k",     "ncmoe": st_nc, "moe_cache_mib": 0,      "moe_cpu_share": 0.0,  "ctx_size": 262144, "cache_k": "q8_0", "cache_v": "q8_0"},
            {"label": f"moecache_{c_mib}_share0.00", "ncmoe": 40, "moe_cache_mib": c_mib,  "moe_cpu_share": 0.00, "ctx_size": 262144, "cache_k": "q8_0", "cache_v": "q8_0"},
            {"label": f"moecache_{c_mib}_share0.25", "ncmoe": 40, "moe_cache_mib": c_mib,  "moe_cpu_share": 0.25, "ctx_size": 262144, "cache_k": "q8_0", "cache_v": "q8_0"},
            {"label": f"moecache_{c_mib}_share0.50", "ncmoe": 40, "moe_cache_mib": c_mib,  "moe_cpu_share": 0.50, "ctx_size": 262144, "cache_k": "q8_0", "cache_v": "q8_0"},
            {"label": f"moecache_{c_mib}_share0.75", "ncmoe": 40, "moe_cache_mib": c_mib,  "moe_cpu_share": 0.75, "ctx_size": 262144, "cache_k": "q8_0", "cache_v": "q8_0"},
            {"label": f"moecache_{c_mib}_share1.00", "ncmoe": 40, "moe_cache_mib": c_mib,  "moe_cpu_share": 1.00, "ctx_size": 262144, "cache_k": "q8_0", "cache_v": "q8_0"},
            {"label": f"hybrid_nc{hy_nc}_cache{hy_mib}", "ncmoe": hy_nc, "moe_cache_mib": hy_mib, "moe_cpu_share": 0.50, "ctx_size": 262144, "cache_k": "q8_0", "cache_v": "q8_0"},
            {"label": "unpinned_mmap_ctrl",       "ncmoe": 40,    "moe_cache_mib": c_mib,  "moe_cpu_share": 0.25, "load_mode": "mmap", "ctx_size": 262144, "cache_k": "q8_0", "cache_v": "q8_0"},
            {"label": "force_direct_io_on",       "ncmoe": 40,    "moe_cache_mib": c_mib,  "moe_cpu_share": 0.25, "direct_io_env": "1", "ctx_size": 262144, "cache_k": "q8_0", "cache_v": "q8_0"},
        ]
    elif args.preset == "spec-threads":
        # Phase 2: Speculative decoding (none vs ngram-mod vs draft-mtp 2/3) & CPU threading with winning MoE cache
        configs = [
            {"label": "spec_none_t12",        "ncmoe": args.ncmoe, "moe_cache_mib": args.moe_cache_mib, "moe_cpu_share": args.cpu_share, "spec_type": "none",      "spec_max": 0,  "threads": 12, "threads_batch": 24},
            {"label": "spec_ngram_t12",       "ncmoe": args.ncmoe, "moe_cache_mib": args.moe_cache_mib, "moe_cpu_share": args.cpu_share, "spec_type": "ngram-mod", "spec_max": 64, "threads": 12, "threads_batch": 24},
            {"label": "spec_mtp2_t12",        "ncmoe": args.ncmoe, "moe_cache_mib": args.moe_cache_mib, "moe_cpu_share": args.cpu_share, "spec_type": "draft-mtp", "spec_max": 2,  "threads": 12, "threads_batch": 24},
            {"label": "spec_mtp3_t12",        "ncmoe": args.ncmoe, "moe_cache_mib": args.moe_cache_mib, "moe_cpu_share": args.cpu_share, "spec_type": "draft-mtp", "spec_max": 3,  "threads": 12, "threads_batch": 24},
            {"label": "spec_mtp2_t12_greedy", "ncmoe": args.ncmoe, "moe_cache_mib": args.moe_cache_mib, "moe_cpu_share": args.cpu_share, "spec_type": "draft-mtp", "spec_max": 2,  "threads": 12, "threads_batch": 24, "temp": 0.0},
            {"label": "spec_none_t12_greedy", "ncmoe": args.ncmoe, "moe_cache_mib": args.moe_cache_mib, "moe_cpu_share": args.cpu_share, "spec_type": "none",      "spec_max": 0,  "threads": 12, "threads_batch": 24, "temp": 0.0},
            {"label": "threads_11_11",        "ncmoe": args.ncmoe, "moe_cache_mib": args.moe_cache_mib, "moe_cpu_share": args.cpu_share, "spec_type": "draft-mtp", "spec_max": 2,  "threads": 11, "threads_batch": 11},
            {"label": "threads_24_24",        "ncmoe": args.ncmoe, "moe_cache_mib": args.moe_cache_mib, "moe_cpu_share": args.cpu_share, "spec_type": "draft-mtp", "spec_max": 2,  "threads": 24, "threads_batch": 24},
        ]
    elif args.preset == "long-ctx":
        is_q8 = model_name == "Q8_0"
        # Phase 3: 262K -> 524K -> 1,048,576 (1M Full Native Context!) scaling with VRAM MoE Cache budgets
        configs = [
            {"label": "ctx_262k_f16kv",   "ncmoe": 40, "moe_cache_mib": 2816 if is_q8 else 512,  "moe_cpu_share": args.cpu_share, "ctx_size": 262144,  "cache_k": "f16",  "cache_v": "f16"},
            {"label": "ctx_524k_q8kv",    "ncmoe": 40, "moe_cache_mib": 2560 if is_q8 else 0,    "moe_cpu_share": args.cpu_share, "ctx_size": 524288,  "cache_k": "q8_0", "cache_v": "q8_0"},
            {"label": "ctx_524k_q8q4kv",  "ncmoe": 40, "moe_cache_mib": 3840 if is_q8 else 1280, "moe_cpu_share": args.cpu_share, "ctx_size": 524288,  "cache_k": "q8_0", "cache_v": "q4_0"},
            {"label": "ctx_1M_q8q4kv",    "ncmoe": 40, "moe_cache_mib": 0,                       "moe_cpu_share": 0.0,            "ctx_size": 1048576, "cache_k": "q8_0", "cache_v": "q4_0"},
            {"label": "ctx_1M_q4kv",      "ncmoe": 40, "moe_cache_mib": 2304 if is_q8 else 0,    "moe_cpu_share": args.cpu_share, "ctx_size": 1048576, "cache_k": "q4_0", "cache_v": "q4_0"},
        ]
    elif args.preset == "haystack-205k":
        haystack_prompt, expected = build_205k_haystack_prompt()
        print(f"=== Running LIVE ~205,000-token Needle Retrieval & Speed Test on {model_name} ({args.backend}) ===", flush=True)
        r = run_single_server_config(
            label="live_205k_haystack",
            model_name=model_name,
            bin_dir=bin_dir,
            backend=args.backend,
            device=device,
            ncmoe=args.ncmoe,
            moe_cache_mib=args.moe_cache_mib,
            moe_cpu_share=args.cpu_share,
            ctx_size=args.ctx_size,
            cache_k=args.cache_k,
            cache_v=args.cache_v,
            spec_type="draft-mtp",
            spec_max=2,
            temp=0.0,
            max_tokens=192,
            prompt_text=haystack_prompt,
            warmup=False,
        )
        if r.get("ok"):
            preview = r.get("response_preview", "")
            r["needle_a_found"] = "47291" in preview
            r["needle_b_found"] = "0x9f4b2c81e7" in preview.lower()
            print(
                f"  [205K HAYSTACK] prompt_tokens={r['prompt_tokens']} | prefill={r['prompt_ts']} t/s | "
                f"decode@205k={r['gen_ts']} t/s | needleA={r['needle_a_found']} needleB={r['needle_b_found']} | "
                f"VRAM={r['peak_vram_mib']} MiB | AvailRAM={r['min_mem_avail_mib']} MiB"
            )
            for ml in r.get("moe_logs", []):
                print(f"    {ml}")
        else:
            print(f"  [205K HAYSTACK FAIL] {r.get('error')}")
        res["long_ctx_200k"].append(r)
        save_results(res)
        return

    for cfg in configs:
        lbl = cfg["label"]
        print(f"\n>>> [{model_name} | {args.backend}] {lbl}: {cfg}", flush=True)
        r = run_single_server_config(
            model_name=model_name,
            bin_dir=bin_dir,
            backend=args.backend,
            device=device,
            **cfg,
        )
        res["runs"].append(r)
        save_results(res)
        if r.get("ok"):
            print(
                f"  OK: gen={r['gen_ts']} t/s | pp={r['prompt_ts']} t/s | "
                f"accept={r['draft_accept_pct']}% | boot={r['boot_s']}s | "
                f"VRAM={r['peak_vram_mib']} MiB | RSS={r['peak_rss_mib']} MiB | MinAvailRAM={r['min_mem_avail_mib']} MiB"
            )
            for ml in r.get("moe_logs", []):
                print(f"    LOG: {ml}")
        else:
            print(f"  FAIL: {r.get('error')}")


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("preset", choices=["moe-arch", "spec-threads", "long-ctx", "haystack-205k"])
    p.add_argument("--model", required=True, choices=["Q8_0", "BF16"])
    p.add_argument("--bin-dir", required=True)
    p.add_argument("--backend", default="rocm", choices=["rocm", "vulkan"])
    p.add_argument("--device", default=None)
    p.add_argument("--ncmoe", type=int, default=40)
    p.add_argument("--moe-cache-mib", type=int, default=8192)
    p.add_argument("--cpu-share", type=float, default=0.25)
    p.add_argument("--ctx-size", type=int, default=262144)
    p.add_argument("--cache-k", default="q8_0")
    p.add_argument("--cache-v", default="q8_0")
    args = p.parse_args()
    cmd_sweep(args)


if __name__ == "__main__":
    main()
