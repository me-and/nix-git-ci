{
  inputs = {
    flake-utils.url = "github:numtide/flake-utils";
    nixpkgs.url = "github:NixOS/nixpkgs?ref=nixpkgs-unstable";

    gitMain = {
      url = "github:gitster/git";
      flake = false;
    };
    gitNext = {
      url = "github:gitster/git?ref=next";
      flake = false;
    };
    gitMaint = {
      url = "github:gitster/git?ref=maint-2.56";
      flake = false;
    };
  };

  outputs =
    {
      self,
      flake-utils,
      nixpkgs,
      gitMain,
      gitNext,
      gitMaint,
    }:
    flake-utils.lib.eachSystem [ "x86_64-linux" "aarch64-linux" ] (
      system:
      let
        inherit (nixpkgs) lib;
        pkgs = import nixpkgs { inherit system; };
      in
      {
        legacyPackages =
          let
            applyOverrides = overrides: pkg: lib.foldl' (drv: override: drv.override override) pkg overrides;
            applyAttrOverrides =
              overrides: pkg: lib.foldl' (drv: override: drv.overrideAttrs override) pkg overrides;

            patchGit =
              name: src:
              {
                overrides ? [ ],
                attrOverrides ? [ ],
              }:
              git:
              let
                defaultAttrOverrides = builtins.attrValues {
                  # Build from the upstream branch we're tracking rather than
                  # the release tarball Nixpkgs uses.  This is the whole point
                  # of this repository, so it lives here permanently.
                  setSrc = { inherit src; };

                  # Include the branch name and revision in the derivation
                  # name.  Permanent: this is only meaningful for this
                  # repository's per-branch builds.
                  addName = prevAttrs: { pname = "${prevAttrs.pname}-${name}@${src.shortRev}"; };

                  # Nixpkgs builds Git from a release tarball, which ships a
                  # generated `configure`; that picks up curl-config via the
                  # `ac_cv_prog_CURL_CONFIG` configure flag Nixpkgs sets.  We
                  # build from the Git repository, which has no `configure`, so
                  # the Makefile instead looks for a bare `curl-config` on
                  # PATH.  Since Nixpkgs enabled strictDeps for Git, curl's dev
                  # output is no longer on PATH, so that lookup fails and
                  # linking against libcurl breaks.
                  #
                  # Fix this by building the configure script before doing
                  # anything else.
                  #
                  # https://github.com/NixOS/nixpkgs/pull/570813
                  addCurlConfigToPath = prevAttrs: {
                    prePhases = [ "dynamicMakeFlagPhase" ];
                    dynamicMakeFlagPhase = ''
                      makeFlags+=( perllibdir=$out/$(perl -MConfig -wle 'print substr $Config{installsitelib}, 1 + length $Config{siteprefixexp}') )
                    '';
                    preConfigure = ''
                      local flagsArray=(
                          ''${enableParallelBuilding:+-j''${NIX_BUILD_CORES}}
                          SHELL="$SHELL"
                      )
                      concatTo flagsArray makeFlags buildFlags
                      echoCmd 'build flags' "''${flagsArray[@]}"
                      make ''${makefile:+-f $makefile} "''${flagsArray[@]}" configure
                    '';
                    nativeBuildInputs = [ pkgs.autoconf ] ++ prevAttrs.nativeBuildInputs;
                    preBuild = null;
                  };

                  # Disable the flaky test in t7450.  This intermittent failure
                  # seems to be caused by a race condition and isn't specific
                  # to NixOS.  This should be merged into Nixpkgs once it has
                  # been reported upstream.
                  #
                  # See also https://gist.github.com/me-and/62ae79a96845fe4593c2d1be807bc3c4
                  disableIntermittentT7450Failure = prevAttrs: {
                    preInstallCheck = prevAttrs.preInstallCheck or "" + ''
                      disable_test t7450-bad-git-dotfiles "submodule git dir nesting detection must work with parallel cloning"
                    '';
                  };

                  # Remove the git-svn-version test: this will likely fail
                  # because it's looking for the version string from the
                  # underlying Git package, which we're not updating despite
                  # building from a different version.
                  #
                  # Permanent, at least until/unless I find a way to override
                  # the version in the package built here with the correct
                  # version string; currently that requires either IFD or
                  # changing the Git source update code to use (say)
                  # nixpkgs-update rather than being flake inputs.
                  removeGitSvnVersionCheck = prevAttrs: {
                    passthru = prevAttrs.passthru // {
                      tests = removeAttrs prevAttrs.passthru.tests [ "git-svn-version" ];
                    };
                  };
                };

                defaultLateAttrOverrides = builtins.attrValues {
                  # Most passthru tests are either (a) just building the
                  # package as we already do, or (b) built using Nixpkgs' base
                  # Git package rather than the one we're creating, so aren't
                  # testing anything new.  Only include the ones that are
                  # changed compared to the underlying git package, since those
                  # are the ones that are clearly different thanks to the
                  # changes made here.
                  #
                  # Needs to be late so that anything else that changes the
                  # tests will have already happened.
                  #
                  # Permanent, at least in this form.
                  #
                  # TODO: Fix things so we override the tests to use the
                  # versions of Git that we're building.  That should probably
                  # happen in Nixpkgs rather than here.
                  removePassthruTests = prevAttrs: {
                    passthru = prevAttrs.passthru // {
                      tests = lib.filterAttrs (n: v: v != git.passthru.tests.${n} or null) prevAttrs.passthru.tests;
                    };
                  };
                };
              in
              lib.pipe git [
                (applyAttrOverrides defaultAttrOverrides)
                (applyAttrOverrides attrOverrides)
                (applyOverrides overrides)
                (applyAttrOverrides defaultLateAttrOverrides)
              ];

            gitSourcePatchers =
              let
                # Check the version in Nixpkgs matches the version in the Git
                # maintenance branch, to avoid Nixpkgs getting ahead/behind of
                # the Git maintenance branch I'm tracking.  Permanent: this
                # guards this repository's choice of maintenance branch, and is
                # not something Nixpkgs would want.
                checkMaintVersion = finalAttrs: prevAttrs: {
                  passthru = prevAttrs.passthru // {
                    tests = lib.attrsets.unionOfDisjoint prevAttrs.passthru.tests {
                      maintVersionCheck =
                        let
                          nixpkgsGitVersion = lib.versions.majorMinor prevAttrs.version;
                        in
                        pkgs.runCommand "maint-version" { } ''
                          src_dir=${lib.escapeShellArg finalAttrs.src}
                          src_version="$("$src_dir"/GIT-VERSION-GEN "$src_dir" --format=@GIT_MAJOR_VERSION@.@GIT_MINOR_VERSION@ | tee "$out")"

                          if [[ "$src_version" != ${lib.escapeShellArg nixpkgsGitVersion} ]]; then
                            echo "git maintenance version mismatch"
                            echo "nixpkgs has "${lib.escapeShellArg nixpkgsGitVersion}
                            echo "git maintenance branch has $src_version"
                            echo "probably want to update the maintenance branch in flake.nix"
                            exit 78
                          fi >&2
                        '';
                    };
                  };
                };
              in
              {
                gitMain = patchGit "main" gitMain { };
                gitNext = patchGit "next" gitNext { };
                gitMaint = patchGit "maint" gitMaint { attrOverrides = [ checkMaintVersion ]; };
              };

            basePackages = {
              inherit (pkgs)
                gitMinimal
                git
                gitSVN
                gitFull
                ;
            };

            patcherToGitPackages = patcher: lib.recurseIntoAttrs (builtins.mapAttrs (n: patcher) basePackages);
          in
          builtins.mapAttrs (n: patcherToGitPackages) gitSourcePatchers;

        packages = flake-utils.lib.flattenTree self.legacyPackages."${system}";

        checks = flake-utils.lib.flattenTree (
          builtins.mapAttrs (
            n: v:
            lib.recurseIntoAttrs {
              package = v;
              tests = lib.recurseIntoAttrs v.passthru.tests;
            }
          ) self.packages."${system}"
        );

        formatter = pkgs.nixfmt-tree;
      }
    );
}
