## 27B
```
HIP_VISIBLE_DEVICES=0 GPU_ENABLE_WGP_MODE=0 \
llama-bench \
    -m ./models/Qwen3.5-27B-Q4_K_M.gguf \
    --n-gpu-layers 26 \
    --ubatch-size 128 \
    --batch-size 128 \
    --flash-attn off \
    --threads 11
```

ggml_cuda_init: found 1 ROCm devices:
  Device 0: AMD Radeon RX 6800 XT, gfx1030 (0x1030), VMM: no, Wave Size: 32
| model                          |       size |     params | backend    | ngl | threads | n_batch | n_ubatch |            test |                  t/s |
| ------------------------------ | ---------: | ---------: | ---------- | --: | ------: | ------: | -------: | --------------: | -------------------: |
| qwen35 27B Q4_K - Medium       |  15.58 GiB |    26.90 B | ROCm       |  26 |      11 |     128 |      128 |           pp512 |        139.59 ± 0.22 |
| qwen35 27B Q4_K - Medium       |  15.58 GiB |    26.90 B | ROCm       |  26 |      11 |     128 |      128 |           tg128 |          3.02 ± 0.02 |

## 35B-3B


```
HIP_VISIBLE_DEVICES=0 GPU_ENABLE_WGP_MODE=0 HSA_OVERRIDE_GFX_VERSION=10.3.0 \
llama-bench \
    -m ./models/Qwen3.5-35B-A3B-UD-Q4_K_XL.gguf \
    --n-gpu-layers 16 \
    --n-cpu-moe 20 \
    --ubatch-size 512 \
    --batch-size 512 \
    --flash-attn off \
    --threads 11
```

ggml_cuda_init: found 1 ROCm devices:
  Device 0: AMD Radeon RX 6800 XT, gfx1030 (0x1030), VMM: no, Wave Size: 32
| model                          |       size |     params | backend    | ngl | threads | n_batch |            test |                  t/s |
| ------------------------------ | ---------: | ---------: | ---------- | --: | ------: | ------: | --------------: | -------------------: |
| qwen35moe 35B.A3B Q4_K - Medium |  20.70 GiB |    34.66 B | ROCm       |  16 |      11 |     512 |           pp512 |        609.82 ± 4.90 |
| qwen35moe 35B.A3B Q4_K - Medium |  20.70 GiB |    34.66 B | ROCm       |  16 |      11 |     512 |           tg128 |         14.49 ± 0.24 |


## Qwen4-35B-A3B (`qwen4exp`: `Q8_0` 55.9 GiB vs Native `BF16` 105.1 GiB, `256K` → `1M` Context)

Hardware: **AMD RX 6800 XT (16 GiB VRAM)** + **Ryzen 9 7900X (32 GB DDR5 / ~30 GiB usable, 0 swap)** + **PCIe 4.0 ×4 NVMe**, `llama.cpp` `0a59041a` (Dec 8, 2026).

### 1. Backend & Flash Attention (`llama-bench`, `Q8_0`, `-ngl 99 -ncmoe 30 -lzm on`)
| Backend | Flash Attn | `pp128` (`tok/s`) | `tg64` (`tok/s`) | Notes |
| :--- | :---: | :---: | :---: | :--- |
| `Vulkan0` (`RADV`, `GGML_VK_VISIBLE_DEVICES=0`) | `on` | `48.36` | `24.81` | Hides Raphael 2-CU iGPU (`Vulkan1`); RDNA2 `int dot: 1`, `bf16: 0` |
| `ROCm` (`gfx1030`) | `off` | `54.41` | `24.98` | Standard HIP attention |
| **`ROCm` (`gfx1030`)** | **`on`** | **`133.57`** | **`28.08`** | **HIP native `fattn-tile`/`fattn-vec` FA: 2.76× faster prefill, +13% base decode** |

### 2. Speculative Decoding on CPU-Offloaded MoE (`llama-server`, `Q8_0`, `262K` ctx, `ncmoe=34`, ROCm)
| `spec-type` | Short-Prompt `pp` (`tok/s`) | Decode `tg` (`tok/s`) | Draft Accept | Peak VRAM | Why |
| :--- | :---: | :---: | :---: | :---: | :--- |
| **`none`** | **`21.36`** | **`9.29`** | — | **`12,986 MiB`** | Reads only 8 experts/layer/step; saves 2.44 GiB MTP VRAM |
| `ngram-mod` | `13.68` | `6.89` | — | `13,063 MiB` | Unaccepted draft tokens multiply distinct CPU expert reads |
| `draft-mtp` (`max=2`) | `8.99` | `4.85` | `55.8–65.1%` | `15,428 MiB` | `blk.40` MTP takes 2.44 GiB VRAM + verifying 3 tokens reads ~3× DDR5 experts |

### 3. Usable Long Contexts (`256K` → `512K` → `1M`) & The `26 GiB` DDR5 RAM Cliff (`llama-server`, `spec=none`)
| Model | Context | KV Cache | `ubatch` | Backend | Offload Strategy | Short `pp` (`tok/s`) | Decode `tg` (`tok/s`) | Peak VRAM |
| :--- | :---: | :---: | :---: | :--- | :--- | :---: | :---: | :---: |
| **`Q8_0`** | **`262,144` (`256K`)** | `q8_0/q4_0` | `512` | **ROCm** | **Static `ncmoe=29`** | `41.99` | **`29.80`** | `16,212 MiB` |
| **`Q8_0`** | **`262,144` (`256K`)** | `q8_0/q8_0` | `512` | **ROCm** | **Static `ncmoe=31`** | **`50.88`** | **`25.94`** | `15,431 MiB` |
| **`Q8_0`** | **`262,144` (`256K`)** | `q8_0/q4_0` | `512` | **`Vulkan0`** | **Static `ncmoe=29`** | `36.50` | **`25.33`** | `15,402 MiB` |
| **`Q8_0`** | **`524,288` (`512K`)** | `q4_0/q4_0` | `256` | **ROCm** | **Static `ncmoe=32`** *(above RAM cliff)* | **`122.07`** *(4K)* | **`29.77`** | `15,627 MiB` |
| `Q8_0` | `524,288` (`512K`) | `q8_0/q4_0` | `256` | ROCm | Static `ncmoe=33` *(pre-iGPU-disable)* | `31.76` | `14.06` | `16,324 MiB` |
| **`Q8_0`** | **`524,288` (`512K`)** | `q8_0/q4_0` | `256` | **`Vulkan0`** | **Static `ncmoe=31`** | **`32.75`** | **`19.24`** | `15,887 MiB` |
| **`Q8_0`** | **`1,048,576` (`1M`)** | `q4_0/q4_0` | `256` | **`Vulkan0`** | **Static `ncmoe=36`** *(desktop-safe, 0 GTT spill)* | **`51.48`** *(1K)* | **`24.46`** | `15,269 MiB` |
| `Q8_0` | `1,048,576` (`1M`) | `q4_0/q4_0` | `128` | `Vulkan0` | Static `ncmoe=33` *(spills ~1.5 GiB GTT w/ desktop)* | `22.48` *(short)* / `8.85` *(144K)* | `14.38` | `15,905 MiB` |
| `Q8_0` | `1,048,576` (`1M`) | `q4_0/q4_0` | `512` | `Vulkan0` | `ncmoe=40`, `moe-cache=3072`, `share=0.5` | `30–91` (long) / `8–13` (short) | `14.4–15.7` *(tested to **159.6k** active tokens)* | ~16 GiB + GTT |
| `Q8_0` | `1,048,576` (`1M`) | `q4_0/q4_0` | `128` | `Vulkan0` | `ncmoe=40`, `moe-cache=3584`, `share=0.25` | `14.57` | `9.95` *(cold 128t)* | `14,767 MiB` |

### 4. Native Unquantized `BF16` (`105.1 GiB`) with Dec 2026 MoE Cache + 8-Thread Direct I/O Disk Tier (`262K` ctx)
| Backend | `moe-cache-mib` | `cpu-share` | GPU Cache Hit Rate | Direct I/O Read | Short `pp` (`tok/s`) | Decode `tg` (`tok/s`) | Peak VRAM |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| **ROCm** | **`6144`** | **`0.00`** | **`57.89%`** | **`196.3 GiB` (`O_DIRECT`)** | **`20.40`** | **`4.79`** | `15,484 MiB` |
| ROCm | `4096` | `0.00` | `48.98%` | `229.5 GiB` (`O_DIRECT`) | `19.33` | `4.10` | `13,583 MiB` |
| ROCm | `4096` | `0.50` | `47.20%` | `134.8 GiB` (`O_DIRECT`) | `15.94` | `2.92` | `13,583 MiB` |
| `Vulkan0` | `6144` | `0.00` | `62.95%` | `0 MiB` *(BAR `O_DIRECT` rejected → `mmap`)* | `7.11` | `2.53` | `14,694 MiB` |
