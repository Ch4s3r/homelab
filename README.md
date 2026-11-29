# Homelab

GitOps homelab on a Mac Mini M2 (ARM64): **NixOS** (nixos-apple-silicon) runs **K3s**, and **Flux** deploys all apps from this repository.

| Path | What |
| --- | --- |
| `nixos/` | NixOS flake for the host (disks, K3s, Flux bootstrap, sops-nix) — see [nixos/README.md](nixos/README.md) |
| `clusters/macmini/` | Flux entry point: one Flux `Kustomization` per deployed app |
| `apps/` | Deployed apps |
| `todoapps/` | Apps that are not deployed |

## How it works

1. NixOS installs K3s and, through K3s's Helm controller, the [Flux Operator](https://fluxcd.control-plane.io/operator/) with a `FluxInstance` that syncs `clusters/macmini` from `main`.
2. sops-nix decrypts `nixos/secrets/macmini.sops.yaml` with the age key at `/var/lib/sops-nix/key.txt` and writes the `flux-system/sops-age` Secret, so Flux can decrypt `apps/*/secret.sops.yaml`.
3. Every push to `main` is reconciled by Flux; host changes are applied with `nixos-rebuild` (see [nixos/README.md](nixos/README.md)).

## Adding an app

1. Create `apps/<app>/` (namespace, manifests or `HelmRepository` + `HelmRelease`, `secret.sops.yaml` if needed).
2. Add `clusters/macmini/<app>.yaml` (a Flux `Kustomization` pointing at `./apps/<app>` with SOPS decryption) and list it in `clusters/macmini/kustomization.yaml`.

## Secrets

Secrets are encrypted with [sops](https://github.com/getsops/sops) + [age](https://github.com/FiloSottile/age); the recipient is in `.sops.yaml`. The age private key is never committed: it lives on the host at `/var/lib/sops-nix/key.txt` and in an offline backup.

```bash
nix shell nixpkgs#sops --command sops apps/<app>/secret.sops.yaml
```

## Ethereum (Hoodi)

`apps/ethereum/` runs an Ethereum node on the [Hoodi](https://github.com/eth-clients/hoodi) testnet with the [ethpandaops Helm charts](https://github.com/ethpandaops/ethereum-helm-charts):

Reth is not used: its official arm64 image is built for 4K memory pages, and jemalloc aborts on the Asahi 16K page kernel ("Unsupported system page size"). Lighthouse's image is built for 64K pages and runs fine.

| Release | Role | Chart | Storage (`topolvm-bulk`) | Memory request / limit | CPU request / limit |
| --- | --- | --- | --- | --- | --- |
| `geth` | Execution client, snap sync (`--hoodi --syncmode=snap`) | `geth` | 300Gi | 4Gi / 8Gi | 1 / 4 |
| `lighthouse` | Consensus client (beacon node, `--network=hoodi`) | `lighthouse` | 150Gi | 3Gi / 6Gi | 0.5 / 3 |

- Lighthouse checkpoint-syncs from `https://checkpoint-sync.hoodi.ethpandaops.io` and talks to Geth's Engine API at `http://geth:8551`.
- Both clients read the shared Engine API JWT from the `ethereum-jwt` Secret (`apps/ethereum/secret.sops.yaml`, key `jwt.hex`) through the charts' `existingJwtSecret` value.
- The volumes use the `topolvm-bulk` StorageClass: not mirrored and not backed up. A lost volume only means a resync.
- Geth's JSON-RPC (`8545` HTTP and WS) and Engine API (`8551`) and Lighthouse's beacon API (`5052`) are `ClusterIP` only, for example `http://geth.ethereum.svc:8545` from inside the cluster. There is no ingress.

### Peer-to-peer ports

The charts' `p2pNodePort` option exposes only the P2P ports as a `NodePort` Service (`externalTrafficPolicy: Local`), with the NodePort equal to the port the client listens on:

| Client | Port (TCP + UDP) |
| --- | --- |
| Geth | 30303 |
| Lighthouse | 30304 (QUIC disabled) |

`end0` is a trusted interface in the NixOS firewall, so the ports are open on the LAN. For inbound peers, forward both ports (TCP and UDP) on the router to the Mac Mini. Geth discovers its public IP via STUN (`--nat=stun`); Lighthouse learns its public IP from its peers (ENR auto-update), because the node has no Kubernetes `ExternalIP` for the charts to announce. Without the router forwarding both clients still sync, with outbound peers only.

### Deployment

`clusters/macmini/ethereum.yaml` deploys the app with Flux once the `openebs-lvm-classes` Kustomization (which provides `topolvm-bulk`) is ready.

### Mainnet

Switching to mainnet means `--chain=mainnet` / `--network=mainnet` and a mainnet checkpoint URL, plus:

- Disk: a Geth full node needs about 1.2–1.5 TB and Lighthouse about 200–300 GB, growing over time, so plan 1.5–2 TB on fast SSD storage.
- Memory: plan for about 16 GB for both clients (Geth 8–12Gi, Lighthouse 4–6Gi), more than this node has free next to the other apps.

## Backups (Velero)

`apps/velero/` backs up the cluster with [Velero](https://velero.io) to the Garage S3 server on the Synology NAS (`http://192.168.0.69:3900`, bucket `backups`, prefix `velero-macmini`).

- Schedule `velero-daily`: every day at 10:30 Europe/Vienna, kept for 30 days.
- All namespaces except `velero` and `ethereum` (the chain data can be resynced). Secrets are excluded: they live sops-encrypted in Git.
- Volumes are copied file by file with Kopia (`defaultVolumesToFsBackup`), encrypted with the repository password in `apps/velero/repo-credentials.sops.yaml`. CSI snapshot data movement is not used because OpenEBS LVM LocalPV cannot create volumes from snapshots.

```bash
velero backup create karakeep-test --include-namespaces karakeep --wait
velero restore create --from-backup karakeep-test --namespace-mappings karakeep:karakeep-restore-test --wait
```

## Tailscale ACL — Funnel setup

To allow Tailscale Funnel on an ingress (`tailscale.com/funnel: "true"`), the `funnel` attribute must be granted to the tag used by the Tailscale Kubernetes Operator proxies (`tag:k8s` by default) at https://login.tailscale.com/admin/acls:

```json
"nodeAttrs": [
  {
    "target": ["tag:k8s"],
    "attr":   ["funnel"]
  }
]
```
