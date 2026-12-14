# Starts each session in a VM on three virtual monitors and checks that it
# lays them out as ./layout.nix says, then unplugs and replugs the TV, and
# finally checks each again without everyscreen's file, to see the layout
# really comes from it.
#
# vkms (./vkms.nix) stands in for the GPU: three outputs named DP-1, DP-2 and
# HDMI-A-1, each given one of the layout's monitors' EDIDs (./edid.py) through
# the kernel's EDID override. Every compositor renders with llvmpipe, which
# stock niri refuses (./niri-sw.nix).
#
# The flake's check runs it with its own nixpkgs and every session. The
# module's `vmTest` runs it from a user's configuration, with that
# configuration's nixpkgs, its Home Manager, only the sessions it enables and
# the compositor packages it names. The layout is always ./layout.nix.
#
# It refuses to run outside Nix's build sandbox (./lib.py). Without KVM, QEMU
# emulates the CPU: about 5½ minutes on a fast desktop, an hour on a slow one.
{
  pkgs,
  # Home Manager's NixOS module.
  homeManagerModule,
  # The module under test.
  everyscreen,
  # Which sessions to start; any of plasma, gnome, niri and hyprland.
  sessions ? ["plasma" "gnome" "hyprland" "niri"],
  # Compositors to test instead of the ones in pkgs, by session name.
  packages ? {},
  # Must be a release the Home Manager above knows.
  stateVersion ? "26.05",
  # The kernel the user's system boots, if any, and its randstruct seed. The
  # test runs on it when it is new enough, and on linuxPackages_latest
  # otherwise.
  bootKernelPackages ? null,
  bootRandstructSeed ? "",
}: let
  inherit (pkgs) lib;
  on = s: builtins.elem s sessions;

  # NixOS has no package option for Plasma or GNOME: their modules take KWin
  # and Mutter from pkgs, so a different one goes in through an overlay.
  testPkgs =
    if packages ? plasma || packages ? gnome
    then
      pkgs.extend (final: prev:
        lib.optionalAttrs (packages ? gnome) {mutter = packages.gnome;}
        // lib.optionalAttrs (packages ? plasma) {
          kdePackages = prev.kdePackages.overrideScope (_: _: {kwin = packages.plasma;});
        })
    else pkgs;

  # The oldest kernel whose vkms has everything the test uses: configfs
  # (vkms_configfs.c, first in 6.19) with a connector `status` file that
  # hotplugs, the source files ./vkms.nix lists, and the lines it patches.
  # Checked in the mainline sources of 6.19 to 7.3.
  minKernel = "6.19";
  newEnough = kp: kp != null && lib.versionAtLeast kp.kernel.version minKernel;
  useBoot = newEnough bootKernelPackages;
  latest = testPkgs.linuxPackages_latest;
  # null, or why no kernel will do. The module asserts on it.
  kernelProblem =
    if useBoot || newEnough latest
    then null
    else "the VM test needs a kernel of at least ${minKernel} for vkms's configfs, but ${lib.optionalString (bootKernelPackages != null) "the system's is ${bootKernelPackages.kernel.version} and "}this nixpkgs's linuxPackages_latest is ${latest.kernel.version}.";
  kernelPackages =
    if useBoot
    then bootKernelPackages
    else if kernelProblem == null
    then latest
    else throw "everyscreen: ${kernelProblem}";
  kernelSource =
    if useBoot
    then "the system's"
    else "linuxPackages_latest";
  edids = testPkgs.runCommand "everyscreen-test-edids" {nativeBuildInputs = [testPkgs.python3];} ''
    python3 -I ${./edid.py} $out/lib/firmware/edid
  '';

  # configfs: one vkms device, three pipelines. Connectors are created in
  # this order, which connector_types=10,10,11 turns into DP-1, DP-2, HDMI-A-1.
  vkmsSetup = testPkgs.writeShellScript "vkms-setup" ''
    set -eu
    d=/sys/kernel/config/vkms/desk
    mkdir $d
    for i in 0 1 2; do
      mkdir $d/crtcs/crtc$i $d/planes/plane$i $d/encoders/encoder$i $d/connectors/connector$i
      echo 1 > $d/planes/plane$i/type
      ln -s $d/crtcs/crtc$i $d/planes/plane$i/possible_crtcs
      ln -s $d/crtcs/crtc$i $d/encoders/encoder$i/possible_crtcs
      ln -s $d/encoders/encoder$i $d/connectors/connector$i/possible_encoders
    done
    echo 1 > $d/enabled
  '';

  # The order the sections run in.
  order = builtins.filter on ["plasma" "hyprland" "niri" "gnome"];
in
  testPkgs.testers.runNixOSTest {
    name = "everyscreen";
    globalTimeout = 4 * 3600;
    passthru.everyscreen = {inherit kernelProblem;};
    nodes.machine = {config, ...}: let
      # Built against the kernel the node boots: kernelPackages as the node's
      # own boot.kernelPackages `apply` (nixos/modules/system/boot/kernel.nix)
      # overrides it once more.
      vkms = config.boot.kernelPackages.callPackage ./vkms.nix {};
    in {
      imports = [homeManagerModule];

      virtualisation = {
        memorySize = 6144;
        cores = 4;
        diskSize = 4096;
        graphics = false;
        # No emulated graphics card: vkms has to be the only DRM device.
        qemu.options = ["-vga none"];
      };

      boot.kernelPackages = kernelPackages;
      # That `apply` also sets the randstruct seed, to the node's. With the
      # system's kernel, the system's seed keeps its derivation, so the test
      # doesn't build the same kernel again under another seed. With
      # linuxPackages_latest the default keeps the cached one.
      boot.kernel.randstructSeed = lib.mkIf useBoot bootRandstructSeed;
      # vkmsdesk is not in boot.extraModulePackages; see ./vkms.nix.
      boot.blacklistedKernelModules = ["vkms" "bochs" "virtio_gpu" "simpledrm"];
      boot.kernelParams = [
        "drm.edid_firmware=DP-1:edid/center.bin,DP-2:edid/left.bin,HDMI-A-1:edid/tv.bin"
      ];
      hardware.firmware = [edids];
      hardware.graphics.enable = true;

      systemd.services.vkms = {
        wantedBy = ["multi-user.target"];
        after = ["sys-kernel-config.mount"];
        path = [testPkgs.kmod];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        # insmod loads no dependencies, so modprobe those first.
        script = ''
          ko=${vkms}/lib/modules/${config.boot.kernelPackages.kernel.modDirVersion}/extra/vkmsdesk.ko
          deps=$(modinfo -F depends "$ko" | tr , ' ')
          [ -z "$deps" ] || modprobe -a $deps
          insmod "$ko" create_default_dev=0 connector_types=10,10,11
          ${vkmsSetup}
        '';
      };

      # The sessions under test. The module's switches default to these,
      # which the test relies on.
      services.desktopManager.plasma6.enable = on "plasma";
      services.desktopManager.gnome.enable = on "gnome";
      programs.hyprland = lib.mkIf (on "hyprland") {
        enable = true;
        package = lib.mkIf (packages ? hyprland) packages.hyprland;
      };
      programs.niri = lib.mkIf (on "niri") {
        enable = true;
        package = testPkgs.callPackage ./niri-sw.nix {niri = packages.niri or testPkgs.niri;};
      };

      environment.systemPackages = with testPkgs;
        [
          jq
          libdrm # modetest
          edid-decode
          wayland-utils
          grim
        ]
        ++ lib.optional (on "gnome") mutter; # gdctl

      users.users.alice = {
        isNormalUser = true;
        uid = 1000;
        extraGroups = ["video" "input"];
      };

      home-manager.useGlobalPkgs = true;
      home-manager.useUserPackages = true;
      home-manager.users.alice = {
        imports = [everyscreen ./layout.nix];
        xdg.configFile."hypr/hyprland.lua" = lib.mkIf (on "hyprland") {source = ./hyprland.lua;};
        xdg.configFile."niri/config.kdl" = lib.mkIf (on "niri") {source = ./niri.kdl;};
        home.stateVersion = stateVersion;
      };
    };

    skipLint = true;
    testScript = lib.concatStringsSep "\n" [
      (builtins.readFile ./lib.py)
      "SESSIONS = ${builtins.toJSON order}"
      (builtins.readFile ./sections.py)
      ''
        print(f"kernel: {machine.succeed('uname -r').strip()} (${kernelSource})")
        machine.wait_for_unit("vkms.service")
        machine.wait_for_unit("home-manager-alice.service")
        for c in ["DP-1", "DP-2", "HDMI-A-1"]:
            machine.succeed(f"echo detect > /sys/class/drm/card0-{c}/status")
        section(smoke)
        for s in SESSIONS:
            section(SECTIONS[s])
        summary()
      ''
    ];
  }
