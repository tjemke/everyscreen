# vkms, built out of tree as `vkmsdesk` with one addition: a module parameter
# `connector_types` giving each connector's DRM type in creation order
# (10 = DisplayPort, 11 = HDMI-A). Upstream makes every connector Virtual-N;
# with DP, DP, HDMI-A the kernel names them DP-1, DP-2, HDMI-A-1, as on a
# typical desktop. It also takes its modes from drm.edid_firmware when one is
# given, which upstream vkms never does. Renamed so it never collides with the
# in-tree vkms.ko.
#
# It stays out of boot.extraModulePackages: the test loads it from this
# package with insmod. NixOS merges extraModulePackages into a module tree
# named after the kernel (`linux-<version>-modules`, nixos/modules/system/
# boot/kernel.nix), and that merge sets its own rules for external modules.
# nixpkgs 26.11 added one (a `<module>.ko.cer` per module), and the failure
# showed up as the kernel's, not everyscreen's. Loaded by path, the module
# only has to build, and if it doesn't, the failing derivation is this one.
# It is not signed, which a kernel that enforces signatures refuses; preBuild
# checks for that.
{
  stdenv,
  kernel,
  python3,
  kernelModuleMakeFlags,
}:
stdenv.mkDerivation {
  pname = "everyscreen-vkmsdesk";
  inherit (kernel) version;
  src = kernel.src;
  nativeBuildInputs = kernel.moduleBuildDependencies ++ [python3];
  # Mainline's source is a tarball; others, such as zen's, a directory.
  unpackPhase = ''
    if [ -d $src ]; then
      cp -r --no-preserve=mode $src/drivers/gpu/drm/vkms/. .
    else
      tar xf $src --strip-components=5 --wildcards '*/drivers/gpu/drm/vkms/*'
    fi
  '';
  # A kernel's config isn't known at eval time beyond what nixpkgs sets
  # explicitly, so check it here, and name every option that is wrong. Each
  # would otherwise fail later, in the VM or in a derivation that doesn't
  # name everyscreen. nixpkgs' own kernels pass.
  preBuild = ''
    config=${kernel.dev}/lib/modules/${kernel.modDirVersion}/build/.config
    wrong=
    want() { grep -Eq "^CONFIG_$1=$2\$" $config || wrong="$wrong CONFIG_$1=$2"; }
    refuse() { ! grep -Eq "^CONFIG_$1=y\$" $config || wrong="$wrong CONFIG_$1=n"; }
    # As a module, not built in: a built-in vkms can't be blacklisted, takes
    # the configfs name `vkms` that vkmsdesk registers, and becomes card0.
    # This also brings the DRM helpers vkmsdesk links against.
    want DRM_VKMS m
    want CONFIGFS_FS '[ym]'
    # Without it, the kernel ignores drm.edid_firmware.
    want DRM_LOAD_EDID_FIRMWARE y
    # vkmsdesk is loaded unsigned (see the top of this file).
    refuse MODULE_SIG_FORCE
    refuse LOCK_DOWN_KERNEL_FORCE_INTEGRITY
    refuse LOCK_DOWN_KERNEL_FORCE_CONFIDENTIALITY
    # What the test VM's initrd loads (nixos/modules/profiles/qemu-guest.nix).
    for o in VIRTIO_PCI VIRTIO_MMIO VIRTIO_NET VIRTIO_BLK SCSI_VIRTIO NET_9P_VIRTIO 9P_FS \
      VIRTIO_FS VIRTIO_BALLOON VIRTIO_CONSOLE HW_RANDOM_VIRTIO DRM_VIRTIO_GPU; do
      want $o '[ym]'
    done
    [ -z "$wrong" ] || {
      echo "everyscreen's VM test can't use kernel ${kernel.version}; it needs:$wrong" >&2
      exit 1
    }
  '';
  postPatch = ''
    python3 - <<'EOF'
    p = "vkms_connector.c"
    s = open(p).read()
    anchor = "struct vkms_connector *vkms_connector_init(struct vkms_device *vkmsdev)\n{\n"
    assert s.count(anchor) == 1
    s = s.replace(anchor, """static int connector_types[16];
    static int num_connector_types;
    module_param_array(connector_types, int, &num_connector_types, 0444);
    MODULE_PARM_DESC(connector_types, "DRM connector type per connector, in creation order");

    """ + anchor + """\tint idx = vkmsdev->drm.mode_config.num_connector;
    \tint type = idx < num_connector_types ? connector_types[idx] : DRM_MODE_CONNECTOR_VIRTUAL;
    """)
    old = "DRM_MODE_CONNECTOR_VIRTUAL, NULL);"
    assert s.count(old) == 1
    s = s.replace(old, "type, NULL);")
    # Take modes from an EDID override (drm.edid_firmware) when there is one.
    # The probe helper only falls back to it when .get_modes finds nothing,
    # and vkms always finds its built-in list.
    old = "\t/* Use the default modes list from DRM */\n"
    assert s.count(old) == 1
    s = s.replace(old, "\tcount = drm_edid_override_connector_update(connector);\n\tif (count > 0)\n\t\treturn count;\n\n" + old)
    open(p, "w").write(s)
    EOF
    rm -rf tests
    cat > Kbuild <<'EOF'
    obj-m := vkmsdesk.o
    vkmsdesk-y := vkms_drv.o vkms_plane.o vkms_output.o vkms_formats.o vkms_crtc.o \
      vkms_composer.o vkms_writeback.o vkms_connector.o vkms_config.o \
      vkms_configfs.o vkms_colorop.o vkms_luts.o
    EOF
  '';
  makeFlags =
    kernelModuleMakeFlags
    ++ [
      "-C"
      "${kernel.dev}/lib/modules/${kernel.modDirVersion}/build"
      "M=$(PWD)"
    ];
  buildFlags = ["modules"];
  installPhase = ''
    install -Dm444 vkmsdesk.ko $out/lib/modules/${kernel.modDirVersion}/extra/vkmsdesk.ko
  '';
}
