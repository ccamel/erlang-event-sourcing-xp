{
  description = "Erlang Event Sourcing XP development environment";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";
  };

  outputs =
    { nixpkgs, ... }:
    let
      supportedSystems = [
        "aarch64-darwin"
        "x86_64-linux"
        "aarch64-linux"
      ];

      forAllSystems = nixpkgs.lib.genAttrs supportedSystems;
    in
    {
      devShells = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          rebar3Otp29 = pkgs.beam29Packages.rebar3.overrideAttrs (_: {
            doCheck = false;
          });
        in
        {
          default = pkgs.mkShell {
            packages = [
              pkgs.actionlint
              pkgs.bash-language-server
              pkgs.codespell
              pkgs.corepack_24
              pkgs.deadnix
              pkgs.beam29Packages.erlang
              pkgs.erlang-language-platform
              pkgs.git
              pkgs.hadolint
              pkgs.http-server
              pkgs.just
              pkgs.libarchive
              pkgs.markdownlint-cli2
              pkgs.marksman
              pkgs.nil
              pkgs.nixfmt
              pkgs.nodejs_24
              rebar3Otp29
              pkgs.statix
              pkgs.uv
              pkgs.yaml-language-server
              pkgs.yamllint
            ];

            shellHook = ''
              echo "Erlang Event Sourcing XP development environment loaded"
              echo "Erlang: $(erl -noshell -eval 'io:format("~s", [erlang:system_info(otp_release)]), halt().')"
              echo "rebar3: $(rebar3 version)"
            '';
          };
        }
      );
    };
}
