{
  self,
  pkgs,
  system,
}:
let
  lib = pkgs.lib;

  # Filter what each derivation ships. The flake is consumed via a
  # `path:` input (see /etc/nixos/flake), which copies the raw tree —
  # including .git/, build artifacts, and any `result` symlink that
  # `nix build` (without --no-link) drops in the repo root. Shipping
  # `self` verbatim leaks all of that into the store paths and trips
  # the plugin's noBrokenSymlinks check.
  pluginSrc = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [
      ../lua
      ../plugin
      ../doc
      ../data
      ../README.md
      ../LICENSE
    ];
  };

  agentSrc = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [
      ../go.mod
      ../go.sum
      ../agent
    ];
  };

in
{
  # Go backend: provider client + agent loop, invoked by the harness.
  agent = pkgs.buildGoModule {
    pname = "yap-agent";
    version = self.shortRev or self.dirtyShortRev or "dev";
    src = agentSrc;
    subPackages = [ "agent" ];
    vendorHash = "sha256-dCrKJrK81IhPZHMkciG/Wtfe4ROchBz4kctOxaZwoxc=";
    env.CGO_ENABLED = "0";
    meta.mainProgram = "agent";
  };

  # Neovim plugin (the harness). Provides require("harness").
  harness = pkgs.vimUtils.buildVimPlugin {
    pname = "yap";
    version = self.shortRev or self.dirtyShortRev or "dev";
    src = pluginSrc;
    postInstall = ''
      test -s "$out/data/subagent-names.txt"
    '';
  };

  default = self.packages.${system}.agent;
}
