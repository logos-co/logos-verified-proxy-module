{
  description = "libverifproxy — the C static-library form of nimbus_verified_proxy";

  # libverifproxy is a large archive and the Nim toolchain behind it is slow to
  # build; pull both from the Logos Attic rather than rebuilding per machine.
  nixConfig = {
    extra-substituters = [ "https://cache.nix.logos.co/public" ];
    extra-trusted-public-keys = [ "public:zaDAOkd+E3cQyFm9J7qejQYd9HoLJc1SJvnk68hNWeI=" ];
  };

  inputs = {
    logos-module-builder.url = "github:logos-co/logos-module-builder/feat/windows-unit-tests";
    logos-nix.url = "github:logos-co/logos-nix";

    # The default beacon source: the consensus-layer providers configured in one
    # place. Consumed as its LIDL contract.
    beacon_api_module = {
      url = "github:logos-co/logos-evm-beacon-api-module";
      inputs.logos-module-builder.follows = "logos-module-builder";
    };

    # nimbus-eth1 v26.12.0 moved its vendor/nimbus-build-system submodule to
    # 76d26790 (Nim 2.4.4) without updating its own flake.lock (left at 2.2.14);
    # pin nimbusBuildSystem to that exact submodule commit so nimFor's check holds.
    nimbusBuildSystem = {
      url = "git+https://github.com/status-im/nimbus-build-system?submodules=1&rev=76d26790c5ddd1da2ea543194c5b7c1fd02b868b";
      inputs.nixpkgs.follows = "nimbus-eth1/nixpkgs";
    };

    # git+https, NOT github: — the github: scheme does not carry submodules
    # (NixOS/nix#14982) and nimbus' nix/default.nix asserts on `self.submodules`.
    # Needs Nix >= 2.27 for the flake-level `self = { submodules = true; }`.
    # Tagged v26.12.0: verified_proxy/ (#5132), checkpoint storage in
    # startVerifProxy (#5103), Nim 2.4.4, and host-driven sync (#4828).
    nimbus-eth1 = {
      url = "git+https://github.com/status-im/nimbus-eth1?submodules=1&ref=refs/tags/v26.12.0";
      inputs.nimbusBuildSystem.follows = "nimbusBuildSystem";
    };
  };

  outputs = inputs@{ self, logos-module-builder, logos-nix, nimbus-eth1, ... }:
    let
      nixpkgs = logos-nix.inputs.nixpkgs;
      lib = nixpkgs.lib;

      nativeSystems = [ "x86_64-linux" "aarch64-linux" "x86_64-darwin" "aarch64-darwin" ];
      systems = nativeSystems ++ [ "x86_64-windows" ];

      pkgsFor = system:
        if system == "x86_64-windows"
        then logos-nix.lib.mkWindowsPkgs { buildSystem = "x86_64-linux"; }
        else import nixpkgs { inherit system; };

      # Nim from nimbus' nimbusBuildSystem input, checked against the submodule its
      # Makefile uses: the lock once lagged it at 2.2.10, which corrupts the refc
      # heap (nim-lang/Nim#25992), until nimbus-eth1#4954.
      nbs = "${nimbus-eth1}/vendor/nimbus-build-system";
      nimFor = system:
        let
          nim = nimbus-eth1.inputs.nimbusBuildSystem.packages.${system}.nim;
          want = nimbus-eth1.inputs.nixpkgs.legacyPackages.${system}.callPackage
            "${nbs}/nix/version.nix" { };
        in
        assert lib.assertMsg (lib.hasPrefix "${want}-" nim.version)
          "nimbus' nimbusBuildSystem input builds Nim ${nim.version}, its submodule ${want}";
        nim;

      libverifproxyFor = system:
        let
          pkgs = pkgsFor system;
          isWin = system == "x86_64-windows";

          # logos-nix pins the Windows Nim at 2.2.10; re-wrap the same compiler at
          # the submodule's version. A nimbus bump that moves Nim fails this fetch.
          nimWin =
            let
              wrapped = pkgs.buildPackages.nim-2_2;
              version = pkgs.callPackage "${nbs}/nix/version.nix" { };
            in
            wrapped.override {
              nim-unwrapped-2_2 = wrapped.nim.overrideAttrs (old: {
                inherit version;
                src = pkgs.fetchurl {
                  url = "https://nim-lang.org/download/nim-${version}.tar.xz";
                  hash = "sha256-y8pqHkQMK3a9eboN5JMMcJVDFgn5FsmYNaluudZ0GPA=";
                };
                # nixpkgs' openssl.patch (link libssl, not dlopen) no longer applies
                # since 2.2.14 and extra-mangling-2.patch (rot13 store paths in
                # debug info) no longer applies to 2.4.4's compiler/modulepaths.nim;
                # nothing here imports std/openssl or builds with debug info.
                patches = lib.filter
                  (p: !lib.elem (baseNameOf (toString p)) [ "openssl.patch" "extra-mangling-2.patch" ])
                  old.patches;
              });
            };

          # Windows cannot go through nimbus' own flake: it does
          # `import nixpkgs { system = "x86_64-windows"; }`, which yields a
          # NATIVE Windows package set — it evaluates, and it is unusable.
          # Call their nix/default.nix ourselves with a real cross pkgs set.
          base =
            if isWin then
              pkgs.callPackage "${nimbus-eth1}/nix/default.nix" {
                self = nimbus-eth1;
                # MUST contain the target: nix/default.nix feeds this straight
                # to meta.platforms, and nixpkgs refuses to evaluate a
                # derivation whose meta.platforms omits the hostPlatform.
                stableSystems = [ "x86_64-windows" ];
                # USE_SYSTEM_NIM=1 wants a BUILD-side Nim; pkgs.nim here is a PE.
                # Under that cross wrapper nimscript's `defined(windows)` is
                # already true, so no --os:windows has to be passed by hand.
                nim = nimWin;
                targets = [ "libverifproxy" ];
              }
            else
              nimbus-eth1.packages.${system}.nimbus_verified_proxy.override {
                targets = [ "libverifproxy" ];
                nim = nimFor system;
              };
        in
        base.overrideAttrs (old: {
          pname = "libverifproxy";

          # Upstream's patchPhase runs no hooks, so `patches`/postPatch would be ignored.
          patchPhase = old.patchPhase + lib.optionalString isWin ''
            # nim-bearssl copies and patches its csources at compile time through
            # `nim e`, which the cross wrapper runs as Windows: every path it builds
            # is joined with backslashes. Patch them in place and use that tree.
            patch -p1 -d vendor/nim-bearssl/bearssl/csources \
              -i "$PWD/vendor/nim-bearssl/bearssl/csources.patch"
            substituteInPlace vendor/nim-bearssl/bearssl/abi/csources.nim \
              --replace-fail 'when defined(`any`) or defined(standalone)' 'when true'
          '';

          # Upstream has `perl sqlite python3` in buildInputs. perl and python3
          # are Makefile TOOLS, not target libraries — harmless natively, fatal
          # under cross, because nixpkgs marks the mingw python3 BROKEN and the
          # derivation then refuses to evaluate.
          buildInputs =
            if isWin
            # nixpkgs builds mingw-w64 against mcfgthread, so pthread.h and
            # libpthread.a exist nowhere in the default closure — but the
            # vendored C assumes POSIX threads regardless.
            then [ pkgs.sqlite pkgs.windows.pthreads ]
            else old.buildInputs;

          nativeBuildInputs = old.nativeBuildInputs
            ++ lib.optionals isWin (with pkgs.buildPackages; [
                 perl python3 gnumake
                 nasm   # nim-boringssl's Windows branch shells out to `nasm -f win64`
               ]);

          makeFlags = old.makeFlags ++ lib.optionals isWin [
            # nim-libbacktrace vendors libbacktrace and configures it POSIX-shaped.
            "USE_LIBBACKTRACE=0"
          ];

          # Upstream builds the VENDORED RocksDB in preBuild unconditionally
          # ("takes almost double the time"), although `make libverifproxy`
          # never reaches the rocksdb target: deps is
          # `deps-common nat-libs nimbus.nims build/generate_makefile`.
          # Dropping it beats dynamicRocksDB = true, which would instead put a
          # (cross, on Windows) rocksdb in buildInputs.
          # Verify: nm -u $out/lib/libverifproxy.a | grep -c rocksdb_
          preBuild = lib.optionalString isWin ''
            # --app:staticlib makes Nim shell out to a BARE `ar`, and a cross
            # stdenv has only x86_64-w64-mingw32-ar on PATH. The nixpkgs nim
            # wrapper rewrites gcc.exe/gcc.linkerexe from $CC/$CXX but never the
            # archiver, and nim exposes no config key for it.
            mkdir -p $TMPDIR/arshim
            ln -sf "$(command -v $AR)" $TMPDIR/arshim/ar
            export PATH=$TMPDIR/arshim:$PATH

            # nimbus-build-system's nat-libs targets branch on $(OS) — the
            # cmd.exe variable, empty on a Linux builder — so a cross build
            # silently takes their POSIX branch and the archives then call
            # their own symbols through __imp_ stubs.
            make -C vendor/nim-nat-traversal/vendor/miniupnp/miniupnpc \
              CC="$CC" AR="$AR" RANLIB="$RANLIB" \
              CFLAGS="-Os -DMINIUPNP_STATICLIB" build/libminiupnpc.a
            make -C vendor/nim-nat-traversal/vendor/libnatpmp-upstream \
              CC="$CC" AR="$AR" RANLIB="$RANLIB" \
              CFLAGS="-Wall -Os -DENABLE_STRNATPMPERR -DNATPMP_MAX_RETRIES=4 -DNATPMP_STATICLIB" \
              libnatpmp.a
          '';

          env = old.env // {
            NIMFLAGS = old.env.NIMFLAGS
              # library/nim.cfg omits noSignalHandler, so NimMain() would
              # install Nim's SIGINT/SIGSEGV/SIGABRT handlers over the HOST's.
              + " -d:noSignalHandler"
              + " -d:release --debugger:off -d:disableLTO"
              # nim-mcl's Windows branch is written for llvm-mingw: it feeds
              # src/base64.ll (LLVM IR) to $CC, and GCC answers "linker input
              # file unused because linking not done", leaving `ar` to fail on
              # the .o that was never produced. Nothing to do with the cross
              # setup -- its Linux branch takes asm/x86-64.S instead. nimbus
              # ships the pure-Nim bncurve backend for exactly this.
              + lib.optionalString isWin " -d:enable_mcl_lib=false"
              # nimbus-eth1#5139 inlined the opcode handlers into the EVM's
              # computed-goto loop, and clang 21's early tail duplication then
              # takes ~45 min on that one file (4 without it; GCC: a minute).
              + lib.optionalString base.stdenv.cc.isClang
                  " --interpreter_dispatch.always:-mllvm=-disable-early-taildup"
              # Nim only adds -fPIC when optGenDynLib is set, and --app:staticlib
              # does not set it. The archive is linked into a SHARED plugin.
              # Meaningless on PE.
              + lib.optionalString (!isWin) " --passC:-fPIC";
          };

          # Upstream installs only `-type f -executable` into $out/bin, so a .a
          # and a .h yield an EMPTY $out; and installCheckPhase then runs the
          # literal string "$out/bin/* --version".
          installPhase = ''
            runHook preInstall
            mkdir -p $out/lib $out/include
            install -m444 build/libverifproxy/libverifproxy.a $out/lib/
            install -m444 build/libverifproxy/verifproxy.h    $out/include/
            runHook postInstall
          '';
          doInstallCheck = false;
        });
      # A flake-SHAPED attrset, not a flake: resolveExtInput only needs
      # `x.packages.${system}.<name>`.
      #
      # Use the structured { input; packages.default; } form and NOT the barer
      # { packages.<sys>.default = drv; } escape hatch: buildCppPlugin accepts
      # both, but mkLogosModuleTests only checks `value ? input` and otherwise
      # hands the raw attrset to mkExternalLib as a `src`. The plugin would
      # build and the unit tests would fail to EVALUATE.
      libverifproxyFlake = {
        packages = lib.genAttrs systems (s: { libverifproxy = libverifproxyFor s; });
      };

      nimbusRev = nimbus-eth1.rev or nimbus-eth1.shortRev or "unknown";

      module = logos-module-builder.lib.mkLogosModule {
        src = ./.;
        configFile = ./metadata.json;
        flakeInputs = inputs;

        # `verifproxy`, not `libverifproxy`: find_library searches lib${name}.a,
        # which maps onto the real libverifproxy.a.
        externalLibInputs.verifproxy = {
          input = libverifproxyFlake;
          packages.default = "libverifproxy";
        };

        # The library exposes no version symbol, so stamp the upstream revision
        # in at build time for status()/libraryVersion().
        preConfigure = ''
          printf '#define VERIFIED_PROXY_NIMBUS_REV "%s"\n' "${nimbusRev}" \
            > src/verified_proxy_nimbus_rev.h
        '';

        tests = {
          dir = ./tests;
          # Keeps the ~25-minute upstream build out of the test derivation
          # entirely; unit tests link mocks/mock_libverifproxy.cpp instead.
          mockCLibs = [ "verifproxy" ];
        };
      };
    in
      module // {
        packages = lib.genAttrs systems (system:
          (module.packages.${system} or {}) // {
            libverifproxy = libverifproxyFor system;
          });

        # Spelled out rather than left to flow through `module //`, even though
        # the value is identical: `ws sync-graph` decides dep-graph.nix's
        # hasTests by GREPPING this file for a `checks =` line (scripts/ws:2745).
        # Inheriting it silently records hasTests = false, and `ws test` then
        # reports the repo as having no tests at all.
        checks = module.checks or { };
      };
}
