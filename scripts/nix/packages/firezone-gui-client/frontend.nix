{
  stdenvNoCC,
  nodejs,
  pnpm_10,
  callPackage,
  fzLib,
}:

stdenvNoCC.mkDerivation (finalAttrs: {
  pname = "firezone-gui-client-frontend";
  version = fzLib.versions.gui;

  inherit (fzLib) src;
  sourceRoot = "rust/gui-client";

  pnpmRegistry = callPackage ./pnpm-registry.nix { } (fzLib.src + "/gui-client/pnpm-lock.yaml");

  # nixpkgs packages pnpm by major version only, not the exact patch in
  # rust/gui-client/mise.toml. Bump pnpm_10 here if that file's pnpm major changes.
  nativeBuildInputs = [
    nodejs
    pnpm_10
  ];

  # vite.config.ts falls back to `git rev-parse` when unset, which is
  # unavailable in the sandbox.
  env = {
    # pnpm must know that Nix builds are non-interactive before it refreshes
    # node_modules.
    CI = "true";
    GITHUB_SHA = finalAttrs.version;
    npm_config_manage_package_manager_versions = "false";
  };

  configurePhase = ''
    runHook preConfigure

    export HOME=$TMPDIR

    node ${./pnpm-registry.mjs} $pnpmRegistry "$TMPDIR/registry-port" &
    registryPid=$!
    while [ ! -s "$TMPDIR/registry-port" ]; do
      kill -0 $registryPid
      sleep 0.1
    done

    npm_config_registry="http://127.0.0.1:$(cat "$TMPDIR/registry-port")/" \
      pnpm install --ignore-scripts --frozen-lockfile --store-dir "$TMPDIR/pnpm-store"
    kill $registryPid
    patchShebangs node_modules/{*,.*}

    runHook postConfigure
  '';

  buildPhase = ''
    runHook preBuild

    pnpm exec vite build

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall

    cp -r dist $out

    runHook postInstall
  '';

  meta = fzLib.meta // {
    description = "Web assets for the Firezone GUI client";
  };
})
