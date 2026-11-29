{ config, lib, pkgs, ... }:
{
  boot.kernelModules = [
    "dm_crypt"
    "dm_integrity"
    "dm_raid"
    "dm_snapshot"
    "dm_thin_pool"
  ];

  environment.etc.crypttab.text = ''
    luks-mirror-a /dev/disk/by-partlabel/mirror-a /run/secrets/luks-key nofail
    luks-mirror-b /dev/disk/by-partlabel/mirror-b /run/secrets/luks-key nofail
    luks-bulk-a /dev/disk/by-partlabel/bulk-a /run/secrets/luks-key discard,nofail
    luks-bulk-b /dev/disk/by-partlabel/bulk-b /run/secrets/luks-key discard,nofail
  '';

  services.lvm.boot.thin.enable = true;

  systemd.tmpfiles.rules = [
    "d /sbin 0755 root root -"
    "L+ /sbin/lvm - - - - ${lib.getBin config.services.lvm.package}/bin/lvm"
  ];

  environment.systemPackages = with pkgs; [
    cryptsetup
    thin-provisioning-tools
    xfsprogs
  ];
}
