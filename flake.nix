{
  description = "tily flake";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    zig2nix = {
      url = "github:Cloudef/zig2nix/a3aaa994170c632615e72d4e955fc212c04b3a93";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    zls-flake = {
      url = "github:zigtools/zls/0.17.0";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      zig2nix,
      zls-flake,
      treefmt-nix,
      ...
    }:
    let
      inherit (nixpkgs) lib;
      systems = builtins.attrNames zig2nix.packages;
      forAllSystems = lib.genAttrs systems;
      forLinuxSystems = lib.genAttrs (lib.filter (lib.hasSuffix "-linux") systems);
      zigEnv =
        system:
        zig2nix.outputs.zig-env.${system} {
          inherit nixpkgs;
          zig = zig2nix.packages.${system}.zig-0_17_0;
          zls = zls-flake.packages.${system}.zls;
        };
      treefmtFor =
        system:
        treefmt-nix.lib.evalModule (import nixpkgs { inherit system; }) (
          import ./nix/treefmt.nix { inherit (zigEnv system) zig; }
        );
    in
    {
      packages = forLinuxSystems (
        system:
        let
          pkgs = import nixpkgs { inherit system; };
          tily = pkgs.callPackage ./nix/package.nix { zigPackage = (zigEnv system).package; };
        in
        {
          inherit tily;
          default = tily;
        }
      );

      nixosModules.default = import ./nix/module.nix { inherit self; };

      formatter = forLinuxSystems (system: (treefmtFor system).config.build.wrapper);

      checks = forLinuxSystems (system: {
        formatting = (treefmtFor system).config.build.check self;
      });

      devShells = forAllSystems (
        system:
        let
          pkgs = import nixpkgs { inherit system; };
        in
        {
          default = (zigEnv system).mkShell {
            name = "tily-devshell";
            nativeBuildInputs = with pkgs; [
              linux-pam
              gettext
              scdoc
              emmylua-ls
              emmylua-doc-cli
              python3
              uv
            ];
          };
        }
      );
    };
}
