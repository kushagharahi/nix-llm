{
  description = "6800 xt Optimized llama.cpp";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    llama-cpp-repo = {
      #url = "/Users/kushag/Documents/Projects/llama.cpp";
      url = "github:ggml-org/llama.cpp/d5805a310531ead22814f7be4c148252bb0bcb4b";
      # Force llama.cpp's flake to use OUR nixpkgs version
      # (llama.cpp is pinned to 25.05)
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = {
    self,
    nixpkgs,
    llama-cpp-repo,
  }: let
    linux = "x86_64-linux";
    # Apple silicon won't build until https://github.com/ggml-org/llama.cpp/pull/21928
    # is merged
    mac = "aarch64-darwin";
    mkPkgs = system:
      import nixpkgs {
        inherit system;
        config.allowUnfree = true;
      };
    pkgsLinux = mkPkgs linux;
    pkgsMac = mkPkgs mac;

    # Shared cmake flags across all llama.cpp builds
    commonCmakeFlags = [
      "-DCMAKE_BUILD_TYPE=Release"
      # Link Time Optimization (5-15% speedup, slower build)
      "-DGGML_LTO=ON"
      # Use ggml's native threadpool instead of OpenMP so --poll / --poll-batch
      # and low-latency spin barriers work on CPU-offloaded MoE layers
      "-DGGML_OPENMP=OFF"
    ];

    # Explicit Zen 4 (Ryzen 7900X) SIMD flags because Nixpkgs strips `-march=native`
    # when GGML_NATIVE=ON via NIX_ENFORCE_NO_NATIVE=1
    zen4CmakeFlags = [
      "-DGGML_NATIVE=OFF"
      "-DGGML_SSE42=ON"
      "-DGGML_AVX=ON"
      "-DGGML_AVX2=ON"
      "-DGGML_F16C=ON"
      "-DGGML_FMA=ON"
      "-DGGML_BMI2=ON"
      "-DGGML_AVX512=ON"
      "-DGGML_AVX512_VBMI=ON"
      "-DGGML_AVX512_VNNI=ON"
      "-DGGML_AVX512_BF16=ON"
    ];

    llama-vulkan = {useWebUi ? false}:
      (llama-cpp-repo.packages.${linux}.default.override {
        useVulkan = true;
        useRocm = false;
        useCuda = false;
        inherit useWebUi; # This passes the arg through
      }).overrideAttrs
      (oldAttrs: {
        cmakeFlags =
          oldAttrs.cmakeFlags
          ++ commonCmakeFlags
          ++ zen4CmakeFlags
          ++ [
            "-DCMAKE_C_FLAGS=-march=znver4"
            "-DCMAKE_CXX_FLAGS=-march=znver4"
          ];
        appendRunpaths = ["${placeholder "out"}/lib"];
      });

    llama-amd = {useWebUi ? false}:
      (llama-cpp-repo.packages.${linux}.default.override {
        useVulkan = false;
        useRocm = true;
        useCuda = false;
        inherit useWebUi; # This passes the arg through
        # Set GPU target to 6800 xt
        rocmGpuTargets = "gfx1030";
      }).overrideAttrs
      (oldAttrs: {
        cmakeFlags =
          oldAttrs.cmakeFlags
          ++ commonCmakeFlags
          ++ zen4CmakeFlags
          ++ [
            "-DCMAKE_C_FLAGS=-march=znver4"
            "-DCMAKE_CXX_FLAGS=-march=znver4"
            # --- RDNA2 / gfx1030 specific flags ---
            # Note: on RDNA2 (gfx1030) llama.cpp uses its native HIP
            # fattn-tile/fattn-vec Flash Attention + int8 sdot4 MMQ kernels.
            # Force Matrix Multiply Quantized kernels (lowers VRAM for quantized models)
            "-DGGML_CUDA_FORCE_MMQ=ON"
            # Disable Virtual Memory Management (stabilizes RDNA2 cards in Linux)
            "-DGGML_HIP_NO_VMM=ON"
            # Enable all KV Cache quantization permutations (required for q8_0/q4_0 FA)
            "-DGGML_CUDA_FA_ALL_QUANTS=ON"
          ];
        appendRunpaths = ["${placeholder "out"}/lib"];
      });

    llama-metal =
      (llama-cpp-repo.packages.${mac}.default.override {
        useMetalKit = true;
        useWebUi = true;
        useRocm = false;
        useCuda = false;
      }).overrideAttrs
      (oldAttrs: {
        # Native CPU optimizations
        cmakeFlags = oldAttrs.cmakeFlags ++ commonCmakeFlags ++ ["-DGGML_NATIVE=ON" "-DGGML_METAL=ON"];
        appendRunpaths = ["${placeholder "out"}/lib"];
      });
  in {
    packages.${linux} = {
      default = llama-amd {useWebUi = true;};
      amd = llama-amd {useWebUi = true;};
      amd-headless = llama-amd {useWebUi = false;};
      vulkan = llama-vulkan {useWebUi = true;};
      vulkan-headless = llama-vulkan {useWebUi = false;};
    };

    devShells.${linux} = let
      mkUiShell = {
        llamaPkg,
        extraArgs ? "",
      }:
        pkgsLinux.mkShell {
          buildInputs = [
            llamaPkg
            pkgsLinux.uv
            pkgsLinux.python313
            pkgsLinux.nodejs
            pkgsLinux.playwright-driver.browsers
          ];
          shellHook = ''
            export PLAYWRIGHT_BROWSERS_PATH="${pkgsLinux.playwright-driver.browsers}"
            source ./run-llama-ui.sh ${extraArgs}
          '';
        };

      mkAgenticShell = {
        llamaPkg,
        extraArgs ? "",
      }:
        pkgsLinux.mkShell {
          buildInputs = [
            llamaPkg
            pkgsLinux.nodejs
            pkgsLinux.curl
          ];
          shellHook = ''
            # Handle the C-Libraries for 'canvas'
            export LD_LIBRARY_PATH="${
              pkgsLinux.lib.makeLibraryPath [
                pkgsLinux.pixman
                pkgsLinux.cairo
                pkgsLinux.pango
              ]
            }:$LD_LIBRARY_PATH"

            source ./run-agentic.sh ${extraArgs}
          '';
        };

      mkServerShell = {
        llamaPkg,
        extraArgs ? "",
      }:
        pkgsLinux.mkShell {
          buildInputs = [
            llamaPkg
            pkgsLinux.curl
          ];
          shellHook = ''
            source ./run-llama-server.sh --remote ${extraArgs}
          '';
        };
    in {
      default = builtins.throw ''
        Error: Please specify which environment you want to use!
        Available options:
          - nix develop .#ui              (ROCm default — fastest for all contexts, 256K–1M)
          - nix develop .#ui-vulkan       (Vulkan RADV fallback — lower VRAM usage)
          - nix develop .#agentic         (ROCm default — fastest for all contexts, 256K–1M)
          - nix develop .#agentic-vulkan  (Vulkan RADV fallback — lower VRAM usage)
          - nix develop .#server          (headless llama-server for remote clients, ROCm)
          - nix develop .#server-vulkan   (headless llama-server for remote clients, Vulkan)
      '';

      # Reuse {useWebUi = true;} across UI and agentic (run-agentic.sh passes --no-webui)
      # so Nix only builds one ROCm and one Vulkan derivation instead of four.
      ui = mkUiShell {
        llamaPkg = llama-amd {useWebUi = true;};
        extraArgs = "--amd";
      };

      ui-vulkan = mkUiShell {
        llamaPkg = llama-vulkan {useWebUi = true;};
      };

      agentic = mkAgenticShell {
        llamaPkg = llama-amd {useWebUi = true;};
        extraArgs = "--amd";
      };

      agentic-vulkan = mkAgenticShell {
        llamaPkg = llama-vulkan {useWebUi = true;};
      };

      server = mkServerShell {
        llamaPkg = llama-amd {useWebUi = true;};
        extraArgs = "--amd";
      };

      server-vulkan = mkServerShell {
        llamaPkg = llama-vulkan {useWebUi = true;};
      };
    };

    devShells.${mac} = {
      default = pkgsMac.mkShell {
        buildInputs = [
          llama-metal
          pkgsMac.uv
          pkgsMac.python313
          pkgsMac.nodejs
        ];
        shellHook = ''
          source ./run-llama-ui.sh --metal
        '';
      };
    };
  };
}
