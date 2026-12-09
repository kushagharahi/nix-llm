{
  description = "6800 xt Optimized llama.cpp";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    llama-cpp-repo = {
      #url = "/Users/kushag/Documents/Projects/llama.cpp";
      url = "github:ggml-org/llama.cpp/0a59041a37667478c8dd35f5b37ed264455372ef";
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
            "-DCMAKE_C_FLAGS=-mtune=znver4"
            "-DCMAKE_CXX_FLAGS=-mtune=znver4"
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
        buildInputs = oldAttrs.buildInputs ++ [pkgsLinux.rocmPackages.rocwmma];
        env = (oldAttrs.env or {}) // {
          NIX_CFLAGS_COMPILE = toString [
            (oldAttrs.env.NIX_CFLAGS_COMPILE or "")
            "-I${pkgsLinux.rocmPackages.rocwmma}/include"
          ];
        };

        cmakeFlags =
          oldAttrs.cmakeFlags
          ++ commonCmakeFlags
          ++ zen4CmakeFlags
          ++ [
            "-DCMAKE_C_FLAGS=-mtune=znver4"
            "-DCMAKE_CXX_FLAGS=-mtune=znver4"
            "-DCMAKE_HIP_FLAGS=-I${pkgsLinux.rocmPackages.rocwmma}/include"
            # --- RDNA2 / gfx1030 specific flags ---
            # Enable rocWMMA flash attention for AMD GPUs
            "-DGGML_HIP_ROCWMMA_FATTN=ON"
            # Force Matrix Multiply Quantized kernels (lowers VRAM for quantized models)
            "-DGGML_CUDA_FORCE_MMQ=ON"
            # Optional: Disable Virtual Memory Management (stabilizes RDNA2 cards in Linux)
            "-DGGML_HIP_NO_VMM=ON"
            # Optional: Enable all KV Cache quantization permutations (warning: increases compile time)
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
      default = llama-vulkan {useWebUi = true;};
      vulkan = llama-vulkan {useWebUi = true;};
      vulkan-headless = llama-vulkan {useWebUi = false;};
      amd = llama-amd {useWebUi = true;};
      amd-headless = llama-amd {useWebUi = false;};
    };

    devShells.${linux} = {
      default = builtins.throw ''
        Error: Please specify which environment you want to use!
        Available options:
          - nix develop .#ui
          - nix develop .#agentic
      '';

      ui = pkgsLinux.mkShell {
        buildInputs = [
          # TODO: Make configurable between AMD and Vulkan
          #(llama-amd { useWebUi = true; })
          (llama-vulkan {useWebUi = true;})
          pkgsLinux.uv
          pkgsLinux.python313
          pkgsLinux.nodejs
          pkgsLinux.playwright-driver.browsers
        ];
        shellHook = ''
          export PLAYWRIGHT_BROWSERS_PATH="${pkgsLinux.playwright-driver.browsers}"
          source ./run-llama-ui.sh
        '';
      };

      agentic = pkgsLinux.mkShell {
        buildInputs = [
          # TODO: Make configurable between AMD and Vulkan
          #(llama-amd { useWebUi = false; })
          (llama-vulkan {useWebUi = false;})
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

          source ./run-agentic.sh
        '';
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
