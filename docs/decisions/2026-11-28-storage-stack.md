# Storage stack for the Mac Mini: OpenEBS LVM on LUKS2 instead of Btrfs

- **Date:** 2026-11-28
- **Status:** accepted, implemented

## Context

The node has two Samsung 870 EVO 4 TB SSDs (USB) for all app data and later the Ethereum chain data. Requirements that came up:

- daily, fast, incremental backups that are consistent while databases run, managed from Kubernetes (Velero), without per-database plugins
- protection against bit rot with automatic repair
- choosing per app whether data is mirrored or not (large unimportant data such as chain data or media should not cost mirror space)
- encryption at rest that unlocks automatically on the Mac Mini
- no copy-on-write fragmentation for databases and chain data (Postgres, Geth/Reth, Lighthouse)

## Options considered

| Option | Instant snapshots | Bit-rot repair | Backups from Kubernetes | Per-app mirroring | Notes |
| --- | --- | --- | --- | --- | --- |
| **A. Btrfs RAID1 + K3s local-path, Btrfs snapshot + Kopia/restic on the host (or as a privileged CronJob)** | yes (Btrfs) | yes (checksums + RAID1) | only folder-level restores, not Velero | no (whole filesystem mirrored) | simplest stack, zstd compression; CoW fragmentation for databases needs nodatacow workarounds |
| B. Btrfs RAID1 + Velero (Kopia) with pre-backup hooks / `pg_dump` | no (dumps instead) | yes | yes, per app | no | a hook per database app |
| C. Btrfs CSI drivers (jacksgt, mporrato, klodzack, erikmagkekse) | yes | yes | yes | — | all single-maintainer hobby projects, rejected |
| D. OpenEBS ZFS LocalPV | yes | yes | yes | yes | OpenZFS is marked broken for the Asahi kernel (7.1.5) in nixpkgs; out-of-tree module on a fast-moving kernel with 16K pages, rejected (same on Fedora) |
| F. OpenEBS rawfile-localpv on Btrfs (LUKS2 → Btrfs RAID1 pool + Btrfs bulk pool) | yes (block-level CSI snapshots via Btrfs reflinks, or `freezeFs`) | yes (Btrfs RAID1 checksums repair the image files) | yes, Velero CSI data mover, per app | yes (one storage pool per StorageClass) | fewer layers and zstd compression; PVCs are image files, so databases still fragment them through Btrfs CoW; restores/clones from snapshots need about 3× the volume size free; younger project (v0.15.x, 105 stars, 29 contributors vs. 364/70 for LVM LocalPV). Found after the migration; not adopted to avoid another migration |
| **E. OpenEBS LVM LocalPV on LUKS2 (chosen)** | yes (LVM thin snapshots, CSI) | yes (LUKS2 integrity + LVM RAID1) | yes, Velero CSI data mover, per app | yes (two pools) | more layers, no compression, fixed PVC sizes |

## Decision

Option E:

```
EVO 1/2 partition 1 (half): LUKS2 (aes-xts + hmac-sha256 integrity) ─ LVM RAID1 thin pool  ─ StorageClass openebs-mirror (default)
EVO 1/2 partition 2 (half): LUKS2 (aes-xts, discards)               ─ LVM striped thin pool ─ StorageClass openebs-bulk
```

- Filesystem on every PVC: **xfs** (no CoW, strong with databases and large files, online growth). ext4 was compared and is equally viable; xfs kept for now.
- Encryption key: a random key in sops (`nixos/secrets/macmini.sops.yaml`, `luks-key`), written by sops-nix to `/run/secrets/luks-key`; `/etc/crypttab` unlocks all four partitions at boot.
- K3s local-storage is disabled; OpenEBS LVM LocalPV (Flux) provides both StorageClasses and the VolumeSnapshotClass for Velero.

## Validation

- Loop-device tests on the host: dm-integrity under an LVM RAID1 thin pool detected a 4 MiB corruption on one leg and still returned the correct data; thin snapshots work.
- LVM does not allow `--raidintegrity` LVs as thin pool data, hence integrity below LVM (LUKS2 integrity) instead.
- After formatting, a reboot unlocked all four partitions and activated both thin pools without interaction.

## Consequences

- Velero can take instant, consistent snapshots of every PVC (backups themselves are still to be set up, see the daily backups issue).
- Writes on the mirror pool are slower because of the integrity journal; no compression anywhere.
- PVC sizes are enforced; xfs needs at least 300 MB per volume.
- OpenEBS reports volume group free space, not thin pool free space, so CSI storage capacity tracking is disabled; thin pool usage must be monitored to avoid running a pool full.
- Physical theft of the whole Mac Mini exposes the key file (it lives on the unencrypted internal SSD); the EVOs alone are protected.
- In hindsight, option F (rawfile-localpv on Btrfs) would have met all requirements with fewer layers and compression, at the cost of CoW fragmentation inside the volume images and a less mature driver; worth reconsidering if the LVM stack causes problems.
- In hindsight, option A would have met the bit-rot, snapshot and compression requirements with less complexity; E was chosen for Kubernetes-native backups (Velero CSI), per-app mirror/bulk placement and no CoW issues for databases.

## Update 2026-11-29: thin pool naming

OpenEBS LVM LocalPV has no StorageClass parameter to choose a thin pool. With `thinProvision: "yes"` it always uses the pool `<volgroup>_thinpool` and creates it from the free space of the volume group if it does not exist. The `thinPoolName` parameter was ignored, so OpenEBS created a 10 GiB linear (not RAID1) `vg-mirror_thinpool` and a 186 GiB linear `vg-bulk_thinpool` next to the real pools, and the mirror pool ran full.

Fix: every volume was copied (`dd conv=sparse`) into the real pools with k3s stopped, and the real pools were renamed to `vg-mirror_thinpool` (RAID1) and `vg-bulk_thinpool` (striped). `nixos/scripts/format-data-disks.sh` now creates the pools under these names.

## Update 2026-11-29: TopoLVM replaces OpenEBS LVM LocalPV

OpenEBS LVM LocalPV runs its own lvm2 (2.03.32) inside the node plugin. The host's lvm2 (2.03.41) activates the RAID1 sub-LVs of the thin pool with a `-real` device-mapper UUID suffix that the older lvm2 does not recognise, so OpenEBS could no longer create volumes in the RAID1 pool ("Resource busy"). OpenEBS also cannot create a volume from a snapshot, so the Velero CSI data mover (consistent, online backups) was impossible, and it removes a thin pool once its last volume is deleted.

Keeping OpenEBS and letting only its internal lvm2 manage the volume groups would not have helped:

- NixOS's lvm2 activates the volume groups (including the RAID1 sub-LVs) at every boot, so the version mismatch returns after each reboot unless the host's lvm2 is pinned to the container's version.
- OpenEBS only creates a linear `<vg>_thinpool` itself; it cannot build the RAID1 or striped pools.
- OpenEBS cannot create a volume from a snapshot, so Velero's CSI data mover cannot work with it regardless of which lvm2 created the pools, and it deletes a thin pool once its last volume is gone.

[TopoLVM](https://github.com/topolvm/topolvm) replaced it:

- lvmd runs the host's `/sbin/lvm` through `nsenter` (NixOS provides the symlink), so the LVM version always matches the host.
- Device classes point at the existing pools `vg-mirror_thinpool` (RAID1) and `vg-bulk_thinpool` (striped); StorageClasses `topolvm-mirror` (default) and `topolvm-bulk`, XFS.
- Thin snapshots and volumes restored from snapshots work, so Velero backs up from CSI snapshots with the data mover.
- Capacity tracking works (thin pool size × overprovision ratio).

Every app was migrated with a Velero file-system backup, removal from Flux, and a restore with a StorageClass mapping (`openebs-*` → `topolvm-*`). Ethereum got new volumes and resynced. Postgres (Immich) was fenced with `cnpg.io/fencedInstances` during its backup so the copy was consistent.
