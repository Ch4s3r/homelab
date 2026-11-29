#!/usr/bin/env bash
set -euo pipefail

disk_a=/dev/disk/by-id/ata-Samsung_SSD_870_EVO_4TB_S758NX0W506454H
disk_b=/dev/disk/by-id/ata-Samsung_SSD_870_EVO_4TB_S758NX0W506456A
luks_key=/run/secrets/luks-key

if [ "${1:-}" != "--yes-wipe-both-disks" ]; then
  echo "Wipes both Samsung 870 EVOs and creates the encrypted vg-mirror / vg-bulk layout."
  echo "usage: $0 --yes-wipe-both-disks"
  exit 1
fi
[ -s "$luks_key" ] || { echo "missing $luks_key (deploy the NixOS config with sops-nix first)"; exit 1; }

partition_disk() {
  local disk=$1 name=$2
  local sectors half
  sectors=$(blockdev --getsz "$disk")
  half=$((sectors / 2))
  local start last size end
  wipefs --all "$disk"
  sgdisk --zap-all "$disk"
  sgdisk -n "1:2048:$half" -t 1:8309 -c "1:mirror-$name" "$disk"
  start=$(sgdisk -F "$disk" | tail -1)
  last=$(sgdisk -E "$disk" | tail -1)
  size=$(( last - start + 1 ))
  end=$(( start + (size / 8) * 8 - 1 ))
  sgdisk -n "2:$start:$end" -t 2:8309 -c "2:bulk-$name" "$disk"
}

partition_disk "$disk_a" a
partition_disk "$disk_b" b
partprobe "$disk_a" "$disk_b"
udevadm settle

for name in a b; do
  cryptsetup luksFormat --batch-mode --type luks2 --cipher aes-xts-plain64 \
    --integrity hmac-sha256 --sector-size 4096 --key-file "$luks_key" \
    "/dev/disk/by-partlabel/mirror-$name" &
done
wait
for name in a b; do
  cryptsetup luksFormat --batch-mode --type luks2 --cipher aes-xts-plain64 \
    --sector-size 4096 --key-file "$luks_key" "/dev/disk/by-partlabel/bulk-$name"
done

for name in a b; do
  cryptsetup open --key-file "$luks_key" "/dev/disk/by-partlabel/mirror-$name" "luks-mirror-$name"
  cryptsetup open --key-file "$luks_key" --allow-discards "/dev/disk/by-partlabel/bulk-$name" "luks-bulk-$name"
done

pvcreate /dev/mapper/luks-mirror-a /dev/mapper/luks-mirror-b
vgcreate vg-mirror /dev/mapper/luks-mirror-a /dev/mapper/luks-mirror-b
lvcreate -y --type raid1 -m1 -L 15G -n vg-mirror_thinpool_meta vg-mirror
lvcreate -y --type raid1 -m1 -l 95%FREE -n vg-mirror_thinpool vg-mirror
lvconvert -y --type thin-pool --poolmetadata vg-mirror/vg-mirror_thinpool_meta vg-mirror/vg-mirror_thinpool

pvcreate /dev/mapper/luks-bulk-a /dev/mapper/luks-bulk-b
vgcreate vg-bulk /dev/mapper/luks-bulk-a /dev/mapper/luks-bulk-b
lvcreate -y --type thin-pool -i 2 -l 95%FREE --poolmetadatasize 15G -n vg-bulk_thinpool vg-bulk

lvs -a -o lv_name,vg_name,segtype,lv_size,data_percent
