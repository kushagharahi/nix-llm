# Local LLM with Nix Flakes

Optimized for **AMD RX 6800XT / Ryzen 7900X** with 32GB RAM.

![image](./image.png)

## 🚀 Quick Start - Linux

### Agentic workflows
To start the LLM server and the Pi agent:
```bash
nix develop .#agentic         # ROCm default (fastest for all contexts, 256K–1M)
nix develop .#agentic-vulkan  # Vulkan RADV fallback (lower VRAM usage)
```
This starts a `llama-server` on `http://127.0.0.1:8080` and launches the `pi.dev` TUI pointing to it.

> **Note:** The agentic shell uses a `shellHook` that exports the `shellHook` env var. If you run
> `nix-shell -p <pkg>` from within the agentic shell, the child inherits this variable and
> re-runs the hook (spawning a second llama server). Use `nix-shell --pure -p <pkg>` or
> `unset shellHook && nix-shell -p <pkg>` to avoid this.

### llama.cpp chat interface
```bash
nix develop .#ui              # ROCm default (fastest for all contexts, 256K–1M)
nix develop .#ui-vulkan       # Vulkan RADV fallback (lower VRAM usage)
```
This starts a `llama.cpp` UI on `http://127.0.0.1:8001` (or `http://<local_ipv4>:8001` if firewall is opened). Prompts for remote access with API key generation.

Additionally it runs 
- [DuckDuckGo-mcp-server](https://github.com/nickclyde/duckduckgo-mcp-server/)
- [Playwright-mcp](https://github.com/microsoft/playwright-mcp)

---

## Model Installation

Download models into organized subdirectories within `./models/`. This structure allows `llama-server` to automatically discover models when using `--models-dir ./models --models-preset models.ini`.

### Qwen 4 35B-A3B (`qwen4exp` MoE + NVMe Lazy Engram, `256K` to `1M` Context)
*35B MoE (~3B active) + 20B lazy-`mmap` Engram shard. See `models.ini` for `256K` / `512K` / `1M` presets and `benchmarking/benchmarks.md` for numbers.*
```bash
# Q8_0 (55.9 GiB total: 35.6 GiB backbone + 20.3 GiB lazy NVMe Q8_0 Engram):
nix run nixpkgs#python313Packages.huggingface-hub -- download \
  unsloth/Qwen4-35B-A3B-GGUF \
  --include "Q8_0/*" \
  --local-dir ./models/qwen4-35b-q8 && \
  mv ./models/qwen4-35b-q8/Q8_0/*.gguf ./models/qwen4-35b-q8/ && \
  rmdir ./models/qwen4-35b-q8/Q8_0

# Lossless BF16 Engram table (38.15 GiB, 40.96 GB), loaded via `ple =` in models.ini.
# It replaces the bundled Q8_0 table in shard 2 (-00002-of-00002.gguf), which can be skipped
# by adding --exclude "Q8_0/*-00002-of-00002.gguf" to the Q8_0 download above:
nix run nixpkgs#python313Packages.huggingface-hub -- download \
  unsloth/Qwen4-35B-A3B-GGUF \
  engram/Qwen4-35B-A3B-engram-BF16.gguf_file \
  --local-dir ./models/qwen4-35b-q8 

# Multimodal vision projector:
nix run nixpkgs#python313Packages.huggingface-hub -- download \
  unsloth/Qwen4-35B-A3B-GGUF \
  mmproj-BF16.gguf \
  --local-dir ./models/qwen4-35b-q8/multimodal
```

### Qwen 3.8 27B (Dense + Vision, Dynamic v3.1)
*Fits nearly 100% in 16 GB VRAM at 32k context with `UD-IQ4_XS`.*
```bash
nix run nixpkgs#python313Packages.huggingface-hub -- download \
  unsloth/Qwen3.8-27B-GGUF \
  Qwen3.8-27B-UD-IQ4_XS.gguf \
  --local-dir ./models/qwen3.8-27b

# Multimodal vision projector:
nix run nixpkgs#python313Packages.huggingface-hub -- download \
  unsloth/Qwen3.8-27B-GGUF \
  mmproj-BF16.gguf \
  --local-dir ./models/qwen3.8-27b/multimodal
```

### Gemma 4 26B-4B (MoE)
*Active parameters: ~4B. High speed, efficient reasoning.*
```bash
nix run nixpkgs#python313Packages.huggingface-hub -- download \
  unsloth/gemma-4-26B-A4B-it-GGUF \
  gemma-4-26B-A4B-it-Q8_0.gguf \
  --local-dir ./models/gemma-4-26b
```

#### multimedia projector aka image gen additional download
```bash
nix run nixpkgs#python313Packages.huggingface-hub -- download \
  unsloth/gemma-4-26B-A4B-it-GGUF \
  mmproj-BF16.gguf \
  --local-dir ./models/gemma-4-26b/multimodal
```

### Qwen 3.6 35B-A3B (MoE)
#### We choose Q6_K_XL quant because it's the best quant according to unsloth's benchmarks. We can do Q8_0 if we wanted but it'll take up more space
```bash
nix run nixpkgs#python313Packages.huggingface-hub -- download \
  unsloth/Qwen3.6-35B-A3B-GGUF \
   Qwen3.6-35B-A3B-UD-Q6_K_XL.gguf \
  --local-dir ./models/qwen3.6-35b
```

#### multimedia projector aka image gen additional download
```bash
nix run nixpkgs#python313Packages.huggingface-hub -- download \
  unsloth/Qwen3.6-35B-A3B-GGUF \
  mmproj-BF16.gguf \
  --local-dir ./models/qwen3.6-35b/multimodal
```

### Qwen 3.5 35B-A3B (MoE)
*Active parameters: ~3B. Extremely fast Mixture of Experts model.*
[Hugging Face Link](https://huggingface.co/unsloth/Qwen3.5-35B-A3B-GGUF)
```bash
nix run nixpkgs#python313Packages.huggingface-hub -- download \
  unsloth/Qwen3.5-35B-A3B-GGUF \
  Qwen3.5-35B-A3B-Q5_K_M.gguf \
  --local-dir ./models/qwen-35b
```

### Qwen 3.6 27B (Dense)
*Full parameter computation for consistent depth and reasoning.*
[Hugging Face Link](https://huggingface.co/unsloth/Qwen3.5-27B-GGUF)
```bash
nix run nixpkgs#python313Packages.huggingface-hub -- download \
  unsloth/Qwen3.6-27B-GGUF \
  Qwen3.6-27B-Q4_K_S.gguf \
  --local-dir ./models/qwen3.6-27b
```

### Qwen 3.5 27B (Dense)
*Full parameter computation for consistent depth and reasoning.*
[Hugging Face Link](https://huggingface.co/unsloth/Qwen3.5-27B-GGUF)
```bash
nix run nixpkgs#python313Packages.huggingface-hub -- download \
  unsloth/Qwen3.5-27B-GGUF \
  Qwen3.5-27B-Q4_K_M.gguf \
  --local-dir ./models/qwen3.5-27b
```

---

### Standalone server
Start `llama-server` without any UI or agent:
```bash
nix develop .#server          # ROCm
nix develop .#server-vulkan   # Vulkan
```

---

## Remote Access

### From the server (Linux)
Standalone server:
```bash
nix develop .#server
```
Or the web UI (prompts for remote access automatically):
```bash
nix develop .#ui
```

Both open the firewall, generate an API key (`.llama-server-key`), and bind to your LAN IP.

### From another machine (Mac, etc.)
No Nix flake build needed — just Node.js + curl:
```bash
./connect-agentic-remote.sh http://<server-ip>:8080
```
This installs `pi` locally and connects to the remote server. No llama.cpp compilation required.

---

## Hardware Optimizations (AMD GPU)

To maximize performance on **AMD RDNA2** hardware, these configurations are applied via `env-setup.sh`:

### Environment Variables
#### ROCM
| Variable | Purpose | Benefit |
| :--- | :--- | :--- |
| `HIP_VISIBLE_DEVICES=0` | Selects discrete GPU only (ignores iGPU) to ensure full VRAM availability for model weights. | Prevents resource conflicts and ensures max memory usage. |
| `GPU_ENABLE_WGP_MODE=0` | Forces scheduling at individual Compute Unit level rather than Workgroup Processors. | Improved math utilization and better layer distribution on RDNA2. |

#### Vulkan
| Variable | Purpose | Benefit |
| :--- | :--- | :--- |
| `AMD_VULKAN_ICD=RADV`  | Uses RADV Vulkan ICD instead of AMD's proprietary driver. | Better compatibility/performance with `llama.cpp`. |
| `GGML_VK_VISIBLE_DEVICES=0` | Exposes only discrete RX 6800 XT (`Vulkan0`) and hides the Ryzen 7900X 2-CU Raphael iGPU (`Vulkan1`). | Prevents `llama.cpp` from splitting 50% of GPU layers onto the slow DDR5 iGPU. |


### M1 Mac 8gb

Install Nix via [Determinate](https://github.com/DeterminateSystems/determinate)

### Gemma 4 E2B
*TODO: What does the E mean*
```bash
nix run nixpkgs#python313Packages.huggingface-hub -- download \
  unsloth/gemma-4-E2B-it-GGUF \
  gemma-4-E2B-it-Q4_K_M.gguf \
  --local-dir ./models/gemma-4-e2b
```

#### multimedia projector aka image gen additional download
```bash
nix run nixpkgs#python313Packages.huggingface-hub -- download \
  unsloth/gemma-4-E2B-it-GGUF \
  mmproj-BF16.gguf \
  --local-dir ./models/gemma-4-e2b/multimodal
```

### Run for a llama-ui with Gemma E2B with image/audio support
```bash
nix develop
```