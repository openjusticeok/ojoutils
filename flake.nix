{
  description = "ojoutils — OJO analyst helpers (R package with Rust extensions)";

  inputs = {
    nixpkgs.url = "github:rstats-on-nix/nixpkgs/r-daily";
    flake-parts.url = "github:hercules-ci/flake-parts";
    flake-parts.inputs.nixpkgs-lib.follows = "nixpkgs";
  };

  outputs = inputs@{ flake-parts, ... }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      systems = [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" ];

      perSystem = { system, ... }:
        let
          # Arrow GCS/S3 fix. nixpkgs' arrow-cpp has GCS/S3 (enableGcs defaults
          # on), but the R `arrow` bindings' configure misdetects it
          # (ArrowOptions.cmake writes "TRUE" where configure expects "ON"), so R
          # arrow reports "built without GCS support". Keep this in sync with
          # flakes/overlays/r-public.nix — it is duplicated here only because this
          # flake cannot import `flakes` (that would be a dependency cycle).
          pkgs = import inputs.nixpkgs {
            inherit system;
            overlays = [
              (final: prev: {
                rPackages = prev.rPackages.override {
                  overrides = {
                    arrow = prev.rPackages.arrow.overrideAttrs (old: {
                      env = (old.env or { }) // {
                        ARROW_R_CXXFLAGS = "-DARROW_R_WITH_GCS -DARROW_R_WITH_S3";
                        LIBARROW_MINIMAL = "false";
                        ARROW_USE_PKG_CONFIG = "true";
                      };
                    });
                    # gargle with impersonated ADC files. CRAN gargle 1.7.0 skips
                    # ADC files of type impersonated_service_account
                    # (r-lib/gargle#266). This builds r-lib/gargle#311, rebased
                    # onto gargle main, from a fork. Keep this in sync with
                    # flakes/overlays/r-public.nix, so a shell holds one gargle.
                    # Remove both when a CRAN release of gargle includes #311.
                    gargle = prev.rPackages.gargle.overrideAttrs (old: {
                      name = "r-gargle-1.7.0.9000";
                      version = "1.7.0.9000";
                      src = prev.fetchFromGitHub {
                        owner = "anthonyokc";
                        repo = "gargle";
                        rev = "2b1ce83eab81dbfde4133f1a0be1c5c3fb903ac9";
                        hash = "sha256-O+Oak6ErQXGXpHdTBsdQ5mUBPIwsYMh6+8KjPX6XAh8=";
                      };
                    });
                  };
                };
              })
            ];
          };

          # Runtime deps (DESCRIPTION: Imports).
          rImports = with pkgs.rPackages; [
            arrow
            cli
            dbplyr
            digest
            dplyr
            fs
            gargle
            gert
            gh
            glue
            googleCloudStorageR
            httr2
            janitor
            lifecycle
            lubridate
            nanoarrow
            openssl
            processx
            purrr
            quarto
            readr
            renv
            rlang
            stringr
            targets
            tidyr
            usethis
            withr
          ];

          rDev = with pkgs.rPackages; [
            knitr
            rmarkdown
            devtools
            roxygen2
            testthat
            rcmdcheck
            pkgload
            pkgbuild
            rextendr
          ];

          # Rust extension toolchain. The package vendors its crates
          # (src/rust/vendor.tar.xz) and builds offline via tools/config.R.
          rustTools = with pkgs; [ cargo rustc xz pkg-config ];

          ojoutils = pkgs.rPackages.buildRPackage {
            name = "ojoutils";
            src = ./.;
            propagatedBuildInputs = rImports;
            nativeBuildInputs = rustTools ++ (with pkgs.rPackages; [ knitr rmarkdown ]);
          };
        in
        {
          packages = {
            inherit ojoutils;
            default = ojoutils;
          };

          devShells.default = pkgs.mkShell {
            name = "ojoutils-dev";
            # checkbashisms: R CMD check's "top-level files" check needs it for
            # the package's shell `configure` script.
            buildInputs = [ pkgs.R pkgs.checkbashisms ] ++ rImports ++ rDev ++ rustTools;
            packages = with pkgs; [ jarl arf air-formatter ];
            shellHook = ''
              echo "ojoutils dev shell — R -e 'devtools::check()'"
            '';
          };
        };
    };
}
