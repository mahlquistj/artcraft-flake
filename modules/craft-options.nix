# Shared half of the Craft modules: the option declarations and the enabled-set
# computation, identical for NixOS and home-manager. Only the *installation*
# differs (environment.systemPackages vs home.packages), which each module does
# itself.
#
# Used as `import ./craft-options.nix { inherit lib pkgs; }` — it reads
# products.nix and pins.lock.json from the flake source, so a module works with
# or without the flake's overlay applied to the package set.
#
# Rule this file exists to enforce: **option keys must not depend on `pkgs`.**
# A NixOS module gets `pkgs` from `_module.args`, which is a *config* value
# (`nixpkgs.pkgs`), so forcing it while building the option namespace recurses.
# Defaults may reference pkgs — those thunks are forced at merge time — hence
# `names` below comes from products.nix + pins.lock.json only.
{ lib, pkgs }:
let
  products = import ../products.nix;
  pins = builtins.fromJSON (builtins.readFile ../pins.lock.json);

  # Published here = packageable and pinned at all. A product pinned only for
  # other systems still gets options; its default package then fails with the
  # builder's "pins.lock.json has no <system> asset" message, which beats a
  # silently missing option.
  names = lib.attrNames (
    lib.filterAttrs (
      _n: product: product.packageable && builtins.hasAttr "systems" (pins.${product.repo} or { })
    ) products
  );

  system = pkgs.stdenv.hostPlatform.system;

  craftPackagesFor = import ../pkgs/craft-suite.nix { inherit lib; } {
    inherit products pins;
  };

  # The same derivations the overlay publishes, computed directly so a module
  # without our overlay still works.
  generatedFor =
    sys:
    craftPackagesFor {
      pkgs = pkgs;
      system = sys;
    };

  # nixpkgs ships some Craft apps as of 2026 (photocraft, cadcraft, filmcraft,
  # gridcraft, lightcraft, pdfcraft, soundcraft, vectorcraft, wordcraft) built
  # from source. Those are **single output**: upstream's .desktop/icon/mime/
  # metainfo files go straight into `$out/share`, so there is no `desktop` output
  # to install and `pkgs.<name>` must not win over our own build by accident —
  # that used to be a hard eval error (`attribute 'desktop' missing`).
  #
  # `null` is in the domain: "this package set has no such attribute".
  hasDesktopOutput = pkg: pkg != null && pkg ? desktop;

  # Our own pinned build of `name` for `system`, or null when this flake publishes
  # no asset for that architecture (unpackageable product, or a pin without it).
  ownPackageFor = sys: name: (generatedFor sys).${name} or null;

  # Default precedence: this flake's build first, a nixpkgs attribute only when it
  # is shaped like ours (carries `desktop`, i.e. the overlay is applied) or when
  # we publish nothing for this system — then nixpkgs' source build still beats a
  # missing option.
  defaultPackageFor =
    sys: name:
    let
      fromNixpkgs = pkgs.${name} or null;
      own = ownPackageFor sys name;
    in
    if hasDesktopOutput fromNixpkgs then
      fromNixpkgs
    else if own != null then
      own
    else
      fromNixpkgs;

  optionFor =
    name:
    let
      product = products.${name};
    in
    {
      enable = lib.mkEnableOption product.description;

      package = lib.mkOption {
        type = lib.types.package;
        default = defaultPackageFor system name;
        defaultText = lib.literalExpression ''
          pkgs.${name} when it carries a `desktop` output (i.e. this flake's
          overlay is applied), otherwise this flake's pinned release build
        '';
        description = ''
          The ${name} derivation to use. Defaults to this flake's pinned prebuilt
          release, because a plain nixpkgs ${name} has no `desktop` output: it
          ships upstream's menu assets in its default output instead.
        '';
      };

      enableDesktopEntry = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Whether to install ${name}'s menu integration: the `.desktop` entry,
          hicolor icons, mime types and AppStream metainfo. These are upstream's
          files, shipped in the release tarball and exposed as the package's
          `desktop` output — set this to `false` to keep the binary (and its
          CLI) off the application menu. A package without a `desktop` output
          (nixpkgs' source build) contributes its default output only; see
          `desktopEntryWarnings`.
        '';
      };
    };

  enabledFor =
    programs:
    lib.filter (e: e.cfg.enable) (
      map (name: {
        inherit name;
        cfg = programs.${name};
        product = products.${name};
      }) names
    );
in
{
  inherit
    products
    pins
    names
    system
    enabledFor
    generatedFor
    hasDesktopOutput
    ownPackageFor
    defaultPackageFor
    ;

  # programs.<app>.{enable,package,enableDesktopEntry} for every pinned product.
  productOptions = lib.genAttrs names optionFor;

  # programs.crafts.enable = [ "photocraft" "filmcraft" ]; — a convenience list
  # that turns the individual modules on. Unknown or unpinned names are a type
  # error, not a silent no-op.
  suiteOption = {
    enable = lib.mkOption {
      type = with lib.types; listOf (enum names);
      default = [ ];
      example = [
        "photocraft"
        "filmcraft"
      ];
      description = ''
        List of Craft apps to enable. Equivalent to setting
        {option}`programs.<app>.enable` for each one; the names are the products
        this flake pins, so a typo is an evaluation error rather than a silent
        skip.
      '';
    };
  };

  # `programs.crafts.enable = [ … ]` turns those apps on. Keys come from the
  # static product list: deriving config attribute *names* from another config
  # value makes the module system's definition push-down recurse. mkDefault so an
  # explicit `programs.<app>.enable = false` still wins.
  suiteEnable = programs: {
    programs = lib.genAttrs names (name: {
      enable = lib.mkIf (lib.elem name programs.crafts.enable) (lib.mkDefault true);
    });
  };

  # Each enabled product's packages: the binary output, plus the desktop output
  # when asked for. Neither module relies on multi-output handling in buildEnv —
  # NixOS's system profile and home-manager's user environment both link only the
  # default output, so `desktop` has to be its own entry.
  #
  # A package without a `desktop` output (nixpkgs' source build, or a hand-set
  # `package`) contributes its default output only: it already carries the menu
  # assets, or desktopEntryWarnings below says why nothing was installed.
  packagesOf =
    entry:
    let
      pkg = entry.cfg.package;
    in
    [ pkg ] ++ lib.optionals (entry.cfg.enableDesktopEntry && hasDesktopOutput pkg) [ pkg.desktop ];

  # Fired when `enableDesktopEntry` is on but the chosen package has nowhere to
  # take the menu assets from. Silent for the common case (our own build, or a
  # nixpkgs build whose assets are in $out and need nothing here), so it is a
  # warning rather than an assertion.
  desktopEntryWarnings =
    enabled:
    map
      (entry: ''
        programs.${entry.name}.package (${entry.cfg.package.outPath or "?"}) has no
        `desktop` output, so `programs.${entry.name}.enableDesktopEntry = true`
        installs no menu integration for ${entry.name}.

        This flake's own build splits upstream's .desktop/icon/mime/metainfo files
        into that output; a nixpkgs source build keeps them in the default output,
        in which case nothing is missing and this warning can be silenced by
        disabling the option:
          programs.${entry.name}.enableDesktopEntry = false;
        To get this flake's pinned release build (with the `desktop` output) instead:
          programs.${entry.name}.package = inputs.artcraft.packages.${system}.${entry.name};
      '')
      (lib.filter (entry: entry.cfg.enableDesktopEntry && !hasDesktopOutput entry.cfg.package) enabled);

  # Portal reminder, phrased per system by the caller (NixOS has a portal
  # *service*, home-manager's xdg.portal only writes per-user config).
  portalWarning = enabled: ''
    The Craft apps (${lib.concatMapStringsSep ", " (e: e.name) enabled}) open files,
    save documents and pick colours through xdg-desktop-portal (they embed an rfd
    portal client and need libdbus, which the wrapper provides). Without a running
    portal the apps start normally but Open/Save dialogs and the colour picker
    fail at click time.
  '';

  # Products whose builder refused the platform (glibc floor, non-Linux). The
  # message is the builder's own reason, so there is exactly one source of truth
  # about why a release will not run here.
  unsupportedAssertions =
    enabled:
    map (entry: {
      assertion = entry.cfg.package.passthru.unsupportedReason or null == null;
      message = ''
        programs.${entry.name}.enable: the pinned ${entry.product.repo} release
        ${entry.cfg.package.passthru.tag or "?"} will not run on ${system} —
        ${entry.cfg.package.passthru.unsupportedReason}. Use a nixpkgs with a
        newer glibc (this product needs >= ${entry.cfg.package.passthru.glibcFloor})
        or disable the module.
      '';
    }) enabled;
}
