# Lays out every package of a pnpm v9 lockfile as a static npm registry
# directory (`<name>/-/<basename>-<version>.tgz`). Each tarball is its own
# fixed-output `fetchurl`, keyed by the lockfile's integrity hash, so
# lockfile changes never require a Nix change. `pnpm-registry.mjs` serves
# the directory on loopback so `pnpm install --frozen-lockfile` can install
# from the unmodified lockfile without network access.
{
  lib,
  fetchurl,
  linkFarm,
}:
lockfile:
let
  text = builtins.readFile lockfile;
  section = lib.head (
    lib.splitString "\nsnapshots:\n" (lib.last (lib.splitString "\npackages:\n" text))
  );
  blocks = lib.filter (b: b != "") (lib.splitString "\n\n" section);

  parse =
    block:
    let
      lines = lib.filter (l: l != "") (lib.splitString "\n" block);
      m = builtins.match "  '?([^']+)@([^@']+)'?:    resolution: [{]integrity: ([^,}]+)[}]" (
        lib.concatStrings (lib.take 2 lines)
      );
    in
    if m == null then
      throw "pnpm-registry.nix: unsupported lockfile entry:\n${block}"
    else
      let
        name = lib.elemAt m 0;
        version = lib.elemAt m 1;
        integrity = lib.elemAt m 2;
        baseName = lib.last (lib.splitString "/" name);
        path = "${name}/-/${baseName}-${version}.tgz";
      in
      {
        name = path;
        path = fetchurl {
          name = "${baseName}-${version}.tgz";
          url = "https://registry.npmjs.org/${path}";
          hash = integrity;
        };
      };
in
linkFarm "pnpm-registry" (map parse blocks)
