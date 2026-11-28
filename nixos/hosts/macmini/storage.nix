{ pkgs, ... }:
{
  boot.kernelModules = [
    "dm_integrity"
    "dm_raid"
    "dm_snapshot"
    "dm_thin_pool"
  ];

  environment.etc.integritytab.text = ''
    evo-a-mirror /dev/disk/by-partlabel/evo-a-mirror - allow-discards,integrity-algorithm=crc32c
    evo-b-mirror /dev/disk/by-partlabel/evo-b-mirror - allow-discards,integrity-algorithm=crc32c
  '';

  services.lvm.boot.thin.enable = true;

  environment.systemPackages = with pkgs; [
    cryptsetup
    thin-provisioning-tools
    xfsprogs
  ];
}
