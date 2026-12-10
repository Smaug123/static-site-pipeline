{
  description = "Static site builder for patrickstevens.co.uk";

  inputs = {
    flake-utils.url = "github:numtide/flake-utils";
    scripts.url = "github:Smaug123/flake-shell-script";
    nixpkgs.url = "github:NixOS/nixpkgs";
    extra-content = {
      url = "path:/Users/patrick/Desktop/website/extra-site-content";
      flake = false;
    };
    katex = {
      url = "github:Smaug123/KaTeX/nix";
      # inputs.nixpkgs.follows = "nixpkgs";
    };
    images = {
      url = "git+file:/Users/patrick/Desktop/website/static-site-images";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.flake-utils.follows = "flake-utils";
    };
    pdfs = {
      url = "github:Smaug123/static-site-pdfs";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.flake-utils.follows = "flake-utils";
    };
    anki-decks = {
      url = "github:Smaug123/anki-decks";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.flake-utils.follows = "flake-utils";
    };
  };

  outputs = {
    self,
    nixpkgs,
    flake-utils,
    katex,
    images,
    pdfs,
    anki-decks,
    extra-content,
    scripts,
  }: let
    mkKatexParts = {
      pkgs,
      buildSystem ? pkgs.stdenv.buildPlatform.system,
      src ? katex.outputs.packages.${buildSystem}.default,
    }: let
      buildPkgs = pkgs.buildPackages or pkgs;
    in
      pkgs.stdenvNoCC.mkDerivation {
        pname = "katex";
        version = "0.1.0";
        inherit src;

        installPhase = ''
          mkdir "$out"
          cp -r . "$out/dist"
        '';
      };
    # The site as it is at publishUntil, an ISO 8601 time with its offset, such as
    # "2026-12-11T00:00:00Z": posts dated after it are left out. It's an input, rather than the time
    # the build runs, so that the same inputs always build the same site, and a scheduled post is
    # published by moving it on.
    mkWebsite = {
      pkgs,
      publishUntil,
      buildSystem ? pkgs.stdenv.buildPlatform.system,
      extraContent ? extra-content,
      imagesPackage ? images.packages.${buildSystem}.default,
      imageOriginals ? images.lib.originals,
      pdfsPackage ? pdfs.packages.${buildSystem}.default,
      ankiDecksPackage ? anki-decks.packages.${buildSystem}.default,
      katexParts ?
        mkKatexParts {
          inherit pkgs buildSystem;
        },
    }: let
      buildPkgs = pkgs.buildPackages or pkgs;
      checkedPublishUntil =
        if builtins.match "[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\\.[0-9]+)?(Z|[+-][0-9]{2}:[0-9]{2})" publishUntil != null
        then publishUntil
        else throw "mkWebsite: publishUntil must be an ISO 8601 time with its offset, such as 2026-12-11T00:00:00Z, not ${builtins.toJSON publishUntil}";
      buildHugo = scripts.lib.createShellScript buildPkgs "hugo" ./docker/hugo/build.sh;
      websiteBuilder = scripts.lib.createShellScript buildPkgs "all" ./build/all.sh;
      imageLinker = scripts.lib.createShellScript buildPkgs "link-images" ./build/link-images.sh;
    in
      pkgs.stdenvNoCC.mkDerivation {
        pname = "patrickstevens.co.uk";
        version = "0.1.0";

        src = ./hugo;

        nativeBuildInputs = [
          buildPkgs.bash
          buildPkgs.diffutils
          buildPkgs.hugo
          buildPkgs.html-tidy
        ];

        buildPhase = ''
          ${websiteBuilder}/run.sh "${pdfsPackage}" "${imagesPackage}" "${ankiDecksPackage}" "${buildHugo}" "${katexParts}" "${extraContent}" "${checkedPublishUntil}"
          ${imageLinker}/run.sh output "${imageOriginals}"
        '';

        checkPhase = ''
          echo "Linting HTML."
          ${buildPkgs.html-tidy}/bin/tidy
        '';

        installPhase = ''
          mv output $out
        '';
      };
  in
    flake-utils.lib.eachDefaultSystem (system: let
      pkgs = nixpkgs.legacyPackages.${system};
      buildPkgs = pkgs.buildPackages or pkgs;
      # This flake's own build publishes what was due by its commit.
      website = mkWebsite {
        inherit pkgs;
        publishUntil = let
          d = self.lastModifiedDate;
        in "${builtins.substring 0 4 d}-${builtins.substring 4 2 d}-${builtins.substring 6 2 d}T${builtins.substring 8 2 d}:${builtins.substring 10 2 d}:${builtins.substring 12 2 d}Z";
      };
    in {
      packages = flake-utils.lib.flattenTree {
        default = website;
      };
      checks = {
        publication-cutoff = import ./checks/publication-cutoff.nix {
          inherit pkgs;
          buildHugo = scripts.lib.createShellScript buildPkgs "hugo" ./docker/hugo/build.sh;
        };

        fmt-check = pkgs.stdenvNoCC.mkDerivation {
          name = "fmt-check";
          src = ./.;
          nativeBuildInputs = [pkgs.alejandra pkgs.shellcheck pkgs.shfmt];
          checkPhase = ''
            find . -type f -name '*.sh' | xargs shfmt -d -s -i 2 -ci
            alejandra -c .
            find . -type f -name '*.sh' -exec shellcheck -x {} \;
          '';
          installPhase = "mkdir $out";
          dontBuild = true;
          doCheck = true;
        };

        website-check = pkgs.stdenvNoCC.mkDerivation {
          name = "website-check";
          src = website;
          installPhase = "mkdir $out";
          dontBuild = true;
          doCheck = true;
          checkPhase = ''
            ${buildPkgs.bash}/bin/bash ${scripts.lib.createShellScript buildPkgs "linkcheck" ./linkcheck.sh}/run.sh ${buildPkgs.lynx}/bin/lynx
          '';
        };
      };
    })
    // {
      lib = {
        inherit mkKatexParts mkWebsite;
      };
    };
}
