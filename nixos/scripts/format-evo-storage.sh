#!/usr/bin/env bash
set -euo pipefail

evo_a=/dev/disk/by-id/ata-Samsung_SSD_870_EVO_4TB_S758NX0W506454H
evo_b=/dev/disk/by-id/ata-Samsung_SSD_870_EVO_4TB_S758NX0W506456A

if [ "${1:-}" != "--yes-wipe-both-evos" ]; then
  echo "Wipes both Samsung 870 EVOs and creates the vg-mirror / vg-bulk layout."
  echo "usage: $0 --yes-wipe-both-evos"
  exit 1
fi

partition_disk() {
  local disk=$1 name=$2
  local sectors half
  sectors=$(blockdev --getsz "$disk")
  half=$((sectors / 2))
  wipefs --all "$disk"
  sgdisk --zap-all "$disk"
  sgdisk -n "1:2048:$half" -t 1:8300 -c "1:evo-$name-mirror" \
         -n 2:0:0 -t 2:8E00 -c "2:evo-$name-bulk" "$disk"
}

partition_disk "$evo_a" a
partition_disk "$evo_b" b
partprobe "$evo_a" "$evo_b"
udevadm settle

for name in a b; do
  integritysetup format --batch-mode --integrity crc32c "/dev/disk/by-partlabel/evo-$name-mirror" &
done
wait

for name in a b; do
  integritysetup open --allow-discards --integrity crc32c "/dev/disk/by-partlabel/evo-$name-mirror" "evo-$name-mirror"
done

pvcreate /dev/mapper/evo-a-mirror /dev/mapper/evo-b-mirror
vgcreate vg-mirror /dev/mapper/evo-a-mirror /dev/mapper/evo-b-mirror
lvcreate -y --type raid1 -m1 -L 16G -n mirror_meta vg-mirror
lvcreate -y --type raid1 -m1 -l 95%FREE -n mirror vg-mirror
lvconvert -y --type thin-pool --poolmetadata vg-mirror/mirror_meta vg-mirror/mirror

pvcreate /dev/disk/by-partlabel/evo-a-bulk /dev/disk/by-partlabel/evo-b-bulk
vgcreate vg-bulk /dev/disk/by-partlabel/evo-a-bulk /dev/disk/by-partlabel/evo-b-bulk
lvcreate -y --type thin-pool -i 2 -l 95%FREE --poolmetadatasize 16G -n bulk vg-bulk

lvs -a -o lv_name,vg_name,segtype,lv_size,data_percent
