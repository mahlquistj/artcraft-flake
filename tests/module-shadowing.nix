# Eval-only regression test for the *nixpkgs name collision*.
#
# nixpkgs now ships several Craft apps built from source (photocraft, cadcraft,
# filmcraft, gridcraft, lightcraft, pdfcraft, soundcraft, vectorcraft,
# wordcraft). Those recipes are **single output**: the menu assets land in
# `$out/share`, so the package has no `desktop` attribute. The modules used to
# default `package` to `pkgs.<name>` whenever it existed, which meant
# `programs.photocraft.enable = true` on a plain nixpkgs died with
# `error: attribute 'desktop' missing` inside `packagesOf` — on someone's
# `nixos-rebuild`, not here.
#
# This test evaluates the shared option machinery against a package set that
# mimics nixpkgs' shape and asserts the contract:
#   1. the default package still carries a `desktop` output (our build wins),
#   2. a single-output package is installed without erroring,
#   3. that case produces exactly one warning, our own build produces none,
#   4. where this flake publishes no asset for a system, the nixpkgs attribute is
#      still used rather than a missing attribute,
#   5. with the overlay applied, `pkgs.<name>` is still honoured (it has `desktop`).
#
#   nix build .#checks.x86_64-linux.module-shadowing
{
  lib,
  pkgs,
  runCommand,
}:
let
  # A `photocraft` shaped exactly like nixpkgs' by-name recipe: one output, the
  # assets inside it, no `desktop` attribute anywhere.
  nixpkgsStyle =
    runCommand "nixpkgs-style-photocraft"
      {
        pname = "photocraft";
        version = "0.0.0";
        meta.mainProgram = "photocraft";
      }
      ''
        mkdir -p "$out/bin" "$out/share/applications"
        touch "$out/bin/photocraft"
        printf '[Desktop Entry]\nName=PhotoCraft\n' \
          > "$out/share/applications/ai.storyteller.photocraft.desktop"
      '';

  craft = import ../modules/craft-options.nix {
    inherit lib;
    pkgs = pkgs // {
      photocraft = nixpkgsStyle;
    };
  };

  defaultPkg = craft.productOptions.photocraft.package.default;

  # An entry whose package is the nixpkgs-shaped one, and one that is ours.
  foreignEntry = {
    name = "photocraft";
    cfg = {
      package = nixpkgsStyle;
      enableDesktopEntry = true;
    };
  };
  ownEntry = {
    name = "photocraft";
    cfg = {
      package = defaultPkg;
      enableDesktopEntry = true;
    };
  };

  installed = craft.packagesOf foreignEntry;
  warnings = craft.desktopEntryWarnings [ foreignEntry ];

  # A system this flake pins no asset for: our build is absent, so nixpkgs' must
  # be the fallback instead of a missing attribute.
  foreign = "mips64-linux";

  results = {
    # 1
    defaultHasDesktop = craft.hasDesktopOutput defaultPkg;
    defaultIsOurs = defaultPkg.outPath != nixpkgsStyle.outPath;
    # 2
    installsBinary = builtins.length installed == 1 && builtins.head installed == nixpkgsStyle;
    # 3
    warnsOnce = builtins.length warnings == 1;
    warningNamesTheFix = lib.all (n: lib.hasInfix n (builtins.head warnings)) [
      "photocraft"
      "desktop"
      "enableDesktopEntry = false"
      "inputs.artcraft.packages"
    ];
    quietForOwnBuild = craft.desktopEntryWarnings [ ownEntry ] == [ ];
    # 4
    publishesNothingThere = craft.ownPackageFor foreign "photocraft" == null;
    fallsBackToNixpkgs = (craft.defaultPackageFor foreign "photocraft").outPath == nixpkgsStyle.outPath;
    # 5 (pkgs as passed by callPackage carries the flake's own overlay)
    honoursOverlayedPkgs = craft.productOptions.filmcraft.package.default ? desktop;
  };

  failed = lib.filter (n: !results.${n}) (lib.attrNames results);
in
if failed == [ ] then
  runCommand "craft-module-shadowing-check" { } ''
    echo "A nixpkgs-shaped single-output craft package installs without erroring,"
    echo "warns once, and never displaces this flake's build as the default."
    echo "checked: ${builtins.concatStringsSep " " (lib.attrNames results)}"
    touch "$out"
  ''
else
  throw ''
    craft module-shadowing check failed; these expectations did not hold:
      - ${lib.concatStringsSep "\n      - " failed}
  ''
