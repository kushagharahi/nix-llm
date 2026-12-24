# Hardware, BIOS, OS & Runtime Optimizations

Empirical tuning reference for running hybrid GPU + CPU-offloaded MoE + NVMe-streamed models (specifically `Qwen4-35B-A3B` `Q8_0` from `256K` to `1M` context) at ~85–90% of theoretical memory bandwidth on this workstation.

## Target Hardware Baseline

| Component | Specification | Key Architectural Trait for `llama.cpp` |
| :--- | :--- | :--- |
| **GPU** | AMD Radeon RX 6800 XT (`gfx1030`, RDNA2) | `16 GiB` GDDR6 (`512 GB/s`), hardware `int8` dot-product (`sdot4`), `bf16: 0`, `fp4: 0`, `264 W` TGP |
| **CPU** | AMD Ryzen 9 7900X (Zen 4, 12C / 24T) | Dual 6-core CCDs (`0–5` CCD0, `6–11` CCD1), `2 × 32 B/cycle` IOD→CCD read links, `AVX-512` (`VNNI` + `BF16`) |
| **RAM** | `32 GB` (`2 × 16 GB`) DDR5-6000 CL36 (`zram` swap, `0` disk swap) | Dual-channel (`~30.98 GiB` usable after iGPU disable), primary bottleneck for CPU-offloaded MoE decode |
| **Storage** | PCIe 4.0 ×4 NVMe SSD | On-demand `4 KiB` random page streaming for `20.3 GiB` lazy Engram shard + KV slot persistence |
| **Motherboard** | ASUS ROG STRIX B650E-F GAMING WIFI | PCIe 4.0 ×16 GPU link, full Resizable BAR, `EXPO Tweaked` secondary subtimings |

---

## 1. UEFI / BIOS Optimizations

1. **Disable Unused Integrated Graphics (`+504 MiB` physical DDR5 RAM):**
   * **Path:** `Advanced → NB Configuration → Integrated Graphics → Disabled`
   * **Why:** When all displays are driven by the RX 6800 XT, leaving the Ryzen 7900X's 2-CU Raphael iGPU enabled carves out `512 MiB` of UMA DDR5 RAM (`MemTotal` drops from `30.98 GiB` to `30.49 GiB`), allocates extra kernel DRM/GTT structures, consumes CPU package power, and exposes a slow `Vulkan1` device that tricks `llama.cpp` into splitting 50% of GPU layers onto DDR5.
   * **Impact:** Reclaiming `+504 MiB` of physical DDR5 shifted the CPU MoE RAM cliff outward, allowing `1M` context (`n-cpu-moe = 36`) to stay resident in DDR5 without falling off to NVMe paging.
2. **DRAM `EXPO Tweaked` (`DDR5-6000`, Dual-Channel Slots `A2 + B2`):**
   * **Path:** `Ai Tweaker → Ai Overclock Tuner → EXPO Tweaked`
   * **Why:** With `30–36` MoE layers on CPU, each generated token gathers `~770–920 MiB` of scattered `3.2 MiB` expert weights from DDR5 (`~24+ GiB/s` sustained random-gather read). `EXPO Tweaked` keeps the Zen 4 `6000 MT/s` sweet spot (`UCLK = MEMCLK = 3000 MHz` `1:1`, `FCLK = 2000 MHz`) while tightening secondary refresh/turnaround subtimings (`tRFC`, `tREFI`, `tFAW`).
3. **Full Resizable BAR (Smart Access Memory) & PCIe 4.0 ×16:**
   * Verifiable via `mem_info_vis_vram_total == mem_info_vram_total` (`16,368 MiB` visible) and `current_link_speed = 16.0 GT/s PCIe × 16`.

---

## 2. NixOS Kernel, CPU & `amdgpu` Driver Optimizations

Configured in `hardware-configuration.nix`:

```nix
boot.kernelParams = [
  "iommu=pt"
];

services.udev.extraRules = ''
  ACTION=="add|change", SUBSYSTEM=="pci", DRIVER=="amdgpu", ATTR{vendor}=="0x1002", ATTR{device}=="0x73bf", ATTR{power_dpm_force_performance_level}="manual", ATTR{pp_power_profile_mode}="5"
'';

powerManagement.resumeCommands = ''
  for dev in /sys/bus/pci/devices/*; do
    if [ "$(cat "$dev/vendor" 2>/dev/null)" = "0x1002" ] && [ "$(cat "$dev/device" 2>/dev/null)" = "0x73bf" ]; then
      echo auto > "$dev/power_dpm_force_performance_level"
      echo manual > "$dev/power_dpm_force_performance_level"
      echo 5 > "$dev/pp_power_profile_mode"
    fi
  done
'';
```

* **`iommu=pt` (IOMMU Passthrough for Host DMA):** Switches all 30 IOMMU groups from `DMA-FQ` page-table translation to `identity`, removing IOVA translation overhead on high-rate NVMe + `amdgpu` PCIe DMA while keeping AMD-Vi interrupt remapping and KVM intact.
* **RX 6800 XT `COMPUTE` Power Profile (`pp_power_profile_mode = 5`):**
  * Default `0 BOOTUP_DEFAULT` sets `GFXCLK MinActiveFreq = 0`, allowing GPU core and Infinity Cache (`FCLK`) clocks to sag during the ~24 ms intervals while the CPU computes offloaded MoE layers.
  * Profile `5` (`COMPUTE`) holds `GFXCLK >= 1000 MHz` with `5×` faster `SOCCLK` ramp whenever a compute queue is active, while still dropping to deep idle when no compute workload is running.
  * Matched by PCI ID (`0x1002:0x73bf`) rather than DRM card index so the rule remains stable when disabling the iGPU shifts the 6800 XT between `card1` and `card0`.
* **CPU Governor & Scheduler:** `amd-pstate-epp` set to `scaling_governor = performance` and `energy_performance_preference = performance` with Boost active (`5.74 GHz`), `kernel.numa_balancing = 0`, and NVMe queue scheduler `[none]`.
* **cgroup v2 `MemoryLow` Ancestor Delegation (Required for `llama-server.sh`):**
  * [llama-server.sh](./llama-server.sh) launches `llama-server` inside `systemd-run --user --scope -p MemoryLow=26G` to protect mapped CPU MoE weights from page-cache reclaim.
  * In Linux cgroup v2, effective `memory.low` is `min(scope, ancestors)` even with `memory_recursiveprot` — so `user.slice`, `user-1000.slice`, `user@1000.service`, and `app.slice` must also set `MemoryLow=26G` in NixOS (otherwise effective protection is `0`):
  ```nix
  systemd.slices."user".sliceConfig.MemoryLow = "26G";
  systemd.slices."user-1000".sliceConfig.MemoryLow = "26G";
  systemd.services."user@".serviceConfig.MemoryLow = "26G";
  systemd.user.slices."app".sliceConfig.MemoryLow = "26G";
  ```
* **In-RAM Compressed Swap (`zramSwap`, Zero NVMe Wear):**
  * With `0` swap, desktop anonymous pages (browser, IDE, compositor) are unreclaimable, forcing the kernel to evict `llama-server`'s file-backed `mmap` MoE weights under pressure even with `MemoryLow=26G`.
  * Enabling `zram` (`zstd`, `memoryPercent = 50`, default `vm.swappiness = 60`) lets the kernel compress idle desktop anonymous memory ~3:1 purely in RAM (0 SSD writes, 0 RAM/CPU overhead when idle during gaming) rather than paging MoE weights back to NVMe:
  ```nix
  zramSwap = {
    enable = true;
    algorithm = "zstd";
    memoryPercent = 50;
  };
  ```

### Tested & Explicitly Rejected OS Tweak
* **`transparent_hugepage=always` (Keep Kernel Default `madvise`!):**
  * On a `32 GB` (`0 swap`) system where `load-mode = mmap` + `20.3 GiB` lazy Engram fills `~29 GiB` of RAM with `4 KiB` file-backed page-cache pages (`MemFree < 1 GiB`), forcing `transparent_hugepage=always` triggers severe synchronous memory compaction stalls (`/proc/vmstat` recorded `4,401` `compact_stall`s, `36,264` `allocstall`s, and `662M` scanned pages, intermittently stalling ROCm down to `3–6 tok/s`). Leaving THP at `[madvise]` eliminates compaction stalls completely.

---

## 3. Nix Build & Backend Optimizations ([flake.nix](./flake.nix), [env-setup.sh](./env-setup.sh))

1. **Explicit Zen 4 AVX-512 Flags & Native Threadpool (Bypassing Nix's `-march=native` Strip):**
   * Nix's `stdenv` sets `NIX_ENFORCE_NO_NATIVE=1`, silently stripping `-march=native` when `-DGGML_NATIVE=ON` is used (it does **not** strip explicit `-march=znver4`).
   * [flake.nix](./flake.nix) explicitly enables `-DGGML_AVX512=ON`, `-DGGML_AVX512_VBMI=ON`, `-DGGML_AVX512_VNNI=ON`, `-DGGML_AVX512_BF16=ON`, `-DGGML_LTO=ON`, `-DGGML_OPENMP=OFF`, and `-march=znver4` (which implies `-mtune=znver4`) so CPU-offloaded `Q8_0` MoE matmuls use native Zen 4 `AVX-512 VNNI` instructions and `ggml_threadpool` (enabling `--poll 100` / `--poll-batch 0`, which are compiled out under `GGML_USE_OPENMP`).
2. **ROCm (`gfx1030`) Default Across All Contexts (`256K` → `1M`):**
   * **ROCm (`.#agentic`, `.#ui`):** `llama.cpp`'s native HIP `fattn-tile`/`fattn-vec` Flash Attention + RDNA2 `int8` (`sdot4`) MMQ kernels (`-DGGML_CUDA_FORCE_MMQ=ON`, `-DGGML_CUDA_FA_ALL_QUANTS=ON`) deliver **`2.76–3.4×` faster prompt prefill** (`175–311` vs `48–51 tok/s`) and faster decode than Vulkan RADV. *(Note: `rocWMMA` is RDNA3+/CDNA-only and unused on RDNA2 `gfx1030`.)*
   * **1M Context on ROCm (`kv-offload-dir`):** Previously `1M` OOMed ROCm (`-DGGML_HIP_NO_VMM=ON`) due to the `~7.4 GiB` QSA KV cache, requiring Vulkan RADV. With `llama.cpp` `d5805a31` (`--kv-offload-dir ./.kv-cache`), the 10 QSA layers' K/V live in a mapped NVMe file and only top-k rows are gathered on CPU before GPU Flash Attention — unlocking `1M` on ROCm at `n-cpu-moe = 29`, `ubatch = 512` (`~14.9 GiB` peak VRAM, **`~175 tok/s` prefill** vs `51.5 tok/s` Vulkan). Vulkan shells (`.#agentic-vulkan`, `.#ui-vulkan`) remain available as a fallback.
3. **GPU Environment Variables ([env-setup.sh](./env-setup.sh)):**
   * ROCm: `HIP_VISIBLE_DEVICES=0`, `GPU_ENABLE_WGP_MODE=0` (CU-mode scheduling improves RDNA2 compute occupancy).
   * Vulkan: `AMD_VULKAN_ICD=RADV`, `GGML_VK_VISIBLE_DEVICES=0`.

---

## 4. `llama.cpp` Runtime & `models.ini` Optimizations (`Qwen4-35B-A3B` `Q8_0`)

Configured in [models.ini](./models.ini):

* **Manual Hybrid MoE Split (`fit = off`, `n-gpu-layers = 99`, `n-cpu-moe = 30..36`) with Desktop VRAM Headroom:**
  * Keeps all 40 attention/Gated-DeltaNet trunks + shared experts in `16 GiB` VRAM while offloading only routed FFN experts (`~816 MiB/layer`) to DDR5.
  * Accounts for `~860–930 MiB` of live Wayland/GUI desktop VRAM usage: keeping `1M` Vulkan at `n-cpu-moe = 36` (`~15.27 GiB` total VRAM) prevents a `1.5 GiB` VRAM→GTT PCIe spillover that previously tanked `1M` prefill to `8.85 tok/s`.
* **Dual-CCD Physical Core Mapping (`threads = 12`, `cpu-range = 0-11`, `cpu-strict = 1`, `threads-batch = 24`, `cpu-range-batch = 0-23`):**
  * Linux logical CPUs `0–11` map to the 12 physical Zen 4 cores across both CCDs (`0–5` CCD0, `6–11` CCD1), with SMT siblings on `12–23`. Pinning the `12` decode threads strictly `1:1` to `0–11` saturates both `32 B/cycle` IOD→CCD fabric links without SMT L1/L2 cache contention, while `24` unpinned threads (`0–23`) accelerate batch prefill.
* **NVMe On-Demand Engram Streaming (`lazy-mode = on`, `override-tensor = per_layer_token_embd=CPU`):**
  * Marks the `20.3 GiB` hashed N-gram Engram shard (`00002-of-00002.gguf`) `POSIX_MADV_RANDOM`, faulting only touched `4 KiB` N-gram rows on demand from NVMe without loading the `20.3 GiB` table into DDR5.
* **Cap DeltaNet Context Checkpoints (`ctx-checkpoints = 4`):**
  * Default `llama-server` allocates `32 × 63.1 MiB = 2.02 GiB` of recurrent state checkpoints in RAM over long multi-turn chats, evicting CPU MoE pages past 100K tokens. Capping at `4` (`252 MiB`) saves **`1.77 GiB` of DDR5 RAM**.
* **Walsh-Hadamard Rotated KV Cache (`q8_0/q4_0` at `256K`, `q4_0/q4_0` at `512K`/`1M`):**
  * `llama.cpp` automatically applies a `256×256` orthogonal Hadamard rotation to `Q/K` and `64×64` to `V` before block quantization, preventing outlier clipping on the 10 Qwen Sparse Attention layers (while the 30 Gated DeltaNet layers keep an unquantized `<200 MiB` constant-size float state).
* **Disable Speculative Decoding (`spec-type = none`):**
  * Empirically `1.35×` faster than `ngram-mod` and `~2×` faster than `draft-mtp` (which also consumes `2.44 GiB` VRAM for `blk.40`), because verifying multiple draft tokens on a 256-expert CPU-offloaded MoE multiplies distinct DDR5 expert reads per step.

---

## 5. Measured Cumulative Results (`Qwen4-35B-A3B` `Q8_0`)

| Preset | Context | Backend | Baseline (Pre-Tuning) | Post-Optimization (With Desktop Active) |
| :--- | :---: | :---: | :--- | :--- |
| **`qwen4-35b-q8`** | `256K` | ROCm (`--amd`) | `48.4 tok/s` pp / `24.8 tok/s` tg *(Vulkan default)* | **`109–135 tok/s` pp / `30.8 tok/s` tg** |
| **`qwen4-35b-q8-512k`** | `512K` | ROCm (`--amd`) | `31.8 tok/s` pp / `14.1–25.2 tok/s` tg *(6 tok/s @ 122K)* | **`122.1 tok/s` pp / `29.8 tok/s` tg** |
| **`qwen4-35b-q8-1m`** | `1M` | ROCm (`--amd`) + `kv-offload-dir` | `8.85 tok/s` long pp / `14.4 tok/s` tg *(Vulkan, 1.5 GiB GTT spill)* | **`~175 tok/s` pp / `~23 tok/s` tg** *(Vulkan fallback: `51.5` pp / `24.5` tg)* |
