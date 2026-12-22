{ zig }:
{
  projectRootFile = "flake.nix";
  programs.zig = {
    enable = true;
    package = zig;
  };
  programs.nixfmt.enable = true;
}
