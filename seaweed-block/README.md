# Seaweed Block

Seaweed Block is block storage for [SeaweedFS](https://github.com/seaweedfs/seaweedfs). It gives a VM, sandbox or
container a plain disk over NVMe/TCP or iSCSI, and it runs that disk in one of two modes:

- **Local, checkpointed.** The disk lives on the drive of the machine that uses it, so reads and writes stay local.
  The parts that changed are saved to your SeaweedFS in the background, so the disk can be snapshotted, restored and
  moved to another machine. This is the mode for agent sandboxes and workspaces.
- **Network-native, replicated.** Every write is copied from a primary to replicas on other machines, in the style
  of DRBD. If the primary's machine is lost, a replica can take over.

Status: Beta (v1.1.x). The local mode is supported within the Beta; the replicated mode is a preview. No production
guarantees yet.

> **Before you rely on it:** a flush in the local mode means the data is on the local drive, not in SeaweedFS. If
> the machine is lost, you get the volume back as of its last successful save. The replicated mode has known
> correctness limits. Run it on a trusted network; see [status and limits](#status-and-limits).

[Why](#why-seaweed-block) · [Architecture](#architecture-two-modes) · [Features](#features) ·
[Quick run](#quick-run-what-starts-and-how-it-works) · [Status and limits](#status-and-limits) ·
[Learn more](#learn-more)

## Why Seaweed Block

A block device is a raw disk: the operating system puts a file system such as ext4 on it and keeps files there.
VMs, containers and databases all expect one.

The usual choices each give up something. A local disk is fast, but its data is gone with the machine and cannot
follow the work elsewhere. A network disk survives the machine, but every read and write crosses the network.

We started from AI agents. An agent's sandbox should run at local-disk speed, and its repository, dependencies and
build caches should still be there after the sandbox, or the whole machine, is gone. The local mode does that: the
disk is local, and its state is carried by SeaweedFS.

Other workloads want online copies on other machines and a takeover when one fails. The replicated mode does that,
with no SeaweedFS involved.

Both modes use the same programs, the same control plane and the same tools.

A guest uses an ordinary file system such as ext4 on the volume; nothing Seaweed-specific runs inside it.
Seaweed Block keeps a disk's state, not a whole sandbox: a VM's memory, its running processes and its network
connections belong to the runtime. A saved volume holds what was on the disk at that moment, so an application
restarted from it recovers the way it would after a crash.

### What you can do with it

| You want to | How |
|---|---|
| Keep an agent's repository, dependencies and build caches across sessions | Give the sandbox a volume; save at the end of each task |
| Start from a prepared environment | Set it up once, take a snapshot, restore the snapshot into a new volume |
| Free the compute and keep the work | Stop the volume (`sw-block volume stop` saves it); start it later, on this or another machine |
| Move a workspace to another machine | A planned move saves the volume and starts it on the new machine, which fetches chunks as it reads them |
| Survive the loss of a machine | Start the volume elsewhere from its last save |
| Run a database or any program that expects a disk | Use the volume like a local disk, within the save and recovery limits below |

Templates and instant fork are not in v1.1.x.

## Architecture: two modes

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/seaweed-block-mode-overview-dark.svg">
  <img src="docs/assets/seaweed-block-mode-overview-light.svg" alt="Seaweed Block in two modes. One blockmaster per cluster issues epochs and leases and decides failover; the sw-block CLI talks to it. Left, checkpointed local block (supported): on a host, the guest writes over NVMe/TCP or iSCSI to blockvolume, which completes write and fsync on its local write-ahead log (later flushed to its extent) and checkpoints the changed 4 MiB chunks to SeaweedFS in the background. Right, replicated network block (preview): the guest writes to the primary blockvolume, which sends every write to replica blockvolumes on other hosts; SeaweedFS is not used." width="100%">
</picture>

Four programs make up the system:

| Program | What it does | Where it runs |
|---|---|---|
| `blockvolume` | Serves one disk (one volume) to its guest over NVMe/TCP or iSCSI, from a write-ahead log and an extent on the local drive. | On the machine where the guest runs; one process per volume, or per replica |
| `blockmaster` | The control plane: decides which process may write each volume (epochs and leases), where volumes are placed, and when to fail over. | One per cluster |
| SeaweedFS (`weed master`, `weed volume`, `weed filer`) | Stores the saved chunks of every volume and the record of each volume's latest save. Used by the local mode only. | Your SeaweedFS cluster |
| `sw-block` | The command-line tool: start, stop, save, snapshot, restore and move volumes. | Wherever you work |

`blockvolume` is an ordinary program, not a kernel driver. The machine's own NVMe/TCP or iSCSI client connects to it
and shows the volume as a normal device, such as `/dev/nvme1n1`, so a VM or container needs no special driver.

Only one process may write a volume at a time. `blockmaster` gives it a numbered, time-limited permission; when the
volume moves or fails over, the new writer gets a higher number and the old one is refused.

### How a write flows in the local mode

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/seaweed-block-mode-checkpointed-dark.svg">
  <img src="docs/assets/seaweed-block-mode-checkpointed-light.svg" alt="Checkpointed local block. The guest writes over NVMe/TCP or iSCSI to blockvolume on the same host, which completes write and fsync on its local write-ahead log. In the background, checkpoints send the changed 4 MiB chunks to SeaweedFS, which also holds the HEAD records. blockmaster issues epochs and leases to blockvolume." width="100%">
</picture>

1. The guest writes; `blockvolume` puts the write in its write-ahead log on the local drive. `fsync` returns once
   the data is on that drive.
2. Later the write is copied into the volume's extent, also local.
3. At each save (a checkpoint), `blockvolume` uploads every 4 MiB chunk that changed since the previous save to
   SeaweedFS, then records the new save in the filer.
4. A named save is a snapshot. Snapshots share the chunks they have in common.
5. A restore makes a new volume from a snapshot. It serves at once and fetches each chunk the first time it is read.
   A move starts the volume on another machine from its last save.

If the machine is lost, the writes since the last save are lost with it; everything up to that save is in SeaweedFS.

### How a write flows in the replicated mode

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/seaweed-block-mode-replicated-dark.svg">
  <img src="docs/assets/seaweed-block-mode-replicated-light.svg" alt="Replicated network block. The guest writes over NVMe/TCP or iSCSI to the primary blockvolume on its host. The primary sends every write to replica blockvolumes on other hosts; with sync-quorum or sync-all, fsync completes once a quorum or every replica has it. blockmaster issues epochs, decides failover and names the new primary. No SeaweedFS is involved." width="100%">
</picture>

1. The guest writes to the primary `blockvolume` on its own machine.
2. The primary sends every write to the replica `blockvolume`s on other machines. Each keeps its own local copy.
3. When `fsync` returns depends on the volume's setting: with `sync-quorum` or `sync-all`, once a quorum or every
   replica has the data; with the default `best-effort`, after each replica answers, even if every replica failed.
4. If the primary's machine is lost, `blockmaster` can fail a `sync-quorum` or `sync-all` volume over to a replica
   (with a cluster spec and its lifecycle loop turned on; it is off by default). The operator then starts the guest
   on the new primary's machine.

The two modes cannot be combined on one volume in v1.1.x.

## Features

| | Local, checkpointed | Network-native, replicated |
|---|---|---|
| Status in v1.1.x | Supported (Beta) | Preview, with [known limits](docs/releases/replicated-volumes-preview.md) |
| Where the data lives | The local drive, saved to SeaweedFS | A primary and replicas on other machines |
| What crosses the network | The changed 4 MiB chunks, at each save | Every write |
| When `fsync` returns | When the data is on the local drive | Per volume: `sync-quorum`, `sync-all` or `best-effort` |
| Snapshots, restore, planned moves | Yes | Not yet |
| After a machine is lost | An operator moves the volume elsewhere, from its last save | Automatic failover for `sync-quorum` and `sync-all`, when enabled |

Common to both: NVMe/TCP and iSCSI, and one writer per volume enforced by `blockmaster`. Local volumes go up to
1 TiB. A Kubernetes CSI driver is in alpha.

Saves in the local mode happen:

| When | How |
|---|---|
| You ask | `sw-block ops chunk cut` |
| You stop the volume | `sw-block volume stop` |
| Once a day | The default daily snapshot (`mini` turns it off) |
| On a timer | If you turn one on: every 5 minutes or more; off by default |

A timer is not a promise of how much you can lose: a save can be delayed or fail. Save at the points that matter,
such as an agent's task boundaries, and check that the save succeeded.

## Quick run: what starts and how it works

This trial runs the local mode on one Linux machine, over NVMe/TCP, with every part on the loopback network. Use a
machine you can throw away. You need `curl`, `nvme-cli`, `sudo` and two terminals.

The commands and output below were run as written on <DATE>, with release <TAG> (<COMMIT>), on <MACHINE>.

**1. Load the NVMe/TCP module.**

```bash
sudo modprobe nvme-tcp
```

No output means it worked. If the module is missing (common on Ubuntu cloud images):
`sudo apt install linux-modules-extra-$(uname -r)`.

**2. Download SeaweedFS and Seaweed Block.**

```bash
curl -fsSLO https://github.com/seaweedfs/seaweedfs/releases/download/4.53/linux_amd64.tar.gz
tar -xzf linux_amd64.tar.gz                  # one binary: ./weed

TAG=v1.1.3
curl -fsSLO https://github.com/seaweedfs/seaweedfs/releases/download/seaweed-block/$TAG/sw-block-$TAG-linux-amd64.tar.gz
curl -fsSLO https://github.com/seaweedfs/seaweedfs/releases/download/seaweed-block/$TAG/SHA256SUMS
sha256sum -c --ignore-missing SHA256SUMS && tar -xzf sw-block-$TAG-linux-amd64.tar.gz
./blockvolume --version
```

`sha256sum` prints `OK` for the archive, and `--version` prints the release's commit. The archive holds
`sw-block`, `blockmaster` and `blockvolume`.

**3. Start the components (terminal 1).**

```bash
./sw-block mini --dir ./swb-mini --weed ./weed
```

`mini` starts, on this machine:

| Component | Its job in the trial | Talks to |
|---|---|---|
| `weed mini` | A one-process SeaweedFS (master, volume server and filer), where saves go | `blockvolume` and `blockmaster` |
| `blockmaster` | Gives `v1`'s writer its permission and reads the save records from the filer | `blockvolume`, the filer, `sw-block` |
| `blockvolume` | Serves `v1`, a 256 MiB volume, over NVMe/TCP on loopback | your NVMe client, `blockmaster`, SeaweedFS |

It stays in the foreground; use terminal 2 for the next steps. It needs 13 free loopback ports, prints every command
before it runs it, and logs each process to `./swb-mini/<name>.log`. It never runs `sudo` itself. When it is ready
it prints what you need next: the `nvme connect` and `nvme disconnect` commands for `v1`, a snapshot command, and
status and check commands. The end of its output:

```text
<PASTE mini's real closing output here>
```

To start again on the same directory, add `--reuse`; or use a new `--dir`.

**4. Attach the volume (terminal 2).** Run the `sudo nvme connect ...` command that `mini` printed, then:

```bash
sudo nvme list
lsblk -o NAME,SIZE,MODEL,FSTYPE,MOUNTPOINTS
```

A new device appears with the model `SeaweedFS V3 BlockVol`. Note its name, for example `/dev/nvme1n1`. Your
machine's NVMe client is now talking to `blockvolume` over loopback.

**5. Use it like any disk.** Set `DEV` to that device and check it twice: `mkfs` erases the device you give it.
Never run it on a volume you restored; that erases the restored data.

```bash
DEV=                                          # the new device from step 4, for example /dev/nvme1n1
sudo mkfs.ext4 "$DEV"
sudo mkdir -p /mnt/v1 && sudo mount "$DEV" /mnt/v1
echo hello | sudo tee /mnt/v1/hello.txt && sync
cat /mnt/v1/hello.txt
```

`mkfs.ext4` makes a file system of about 256 MiB, and `cat` prints `hello`. The write went to `blockvolume`'s
write-ahead log on this machine's drive; it is not in SeaweedFS yet.

**6. Save it.** Run the snapshot command that `mini` printed. It answers with JSON and exit status 0: the changed
chunks of `v1` are now in the trial's SeaweedFS, under the snapshot's name. In this trial that is the only save;
`mini` turns the daily snapshot off.

**7. Stop and clean up.**

```bash
sudo umount /mnt/v1
sudo nvme disconnect ...                      # the disconnect command that mini printed
sudo nvme list                                # the device is gone
```

Press Ctrl-C in terminal 1; `mini` stops its processes. To remove the trial: `rm -rf ./swb-mini && sudo rmdir /mnt/v1`.

`mini` runs the local mode only. Restoring into a new volume, iSCSI, a second machine and a real deployment are in
the [standalone deployment](docs/standalone-deployment.md) guide and the [operations manual](docs/operations-manual.md).
The replicated mode needs a machine per replica; see the [replicated volumes preview](docs/releases/replicated-volumes-preview.md).

## Status and limits

v1.1.x is a Beta: a test release, with no production service levels.

Local mode:
- Writes made after the last save are lost if the machine is lost. Save at the points that matter.
- Saves are only as safe as your SeaweedFS: run it with replication across machines that do not lose power together
  ([details](docs/releases/v1.1.2.md#durability-depends-on-seaweedfs-keeping-acknowledged-writes)).
- In a standalone setup the guest runs on the volume's machine. The Kubernetes driver (alpha) can serve a pod on
  another node when its chart enables an external target.

Replicated mode (preview):
- No snapshots, restore or moves yet.
- A replica that falls behind the retained log needs a manual re-add.
- A primary cut off from `blockmaster` is not stopped by a lease, so it may serve stale reads and, under
  `best-effort`, accept writes that are later lost.
- After an automatic in-place rebuild, a replica can keep old data in blocks the primary has since zeroed, or briefly
  hold a mix of old and new writes; nothing detects this, and a later failover to it serves that data.
- Do not use replicated volumes for data you cannot lose.

Both: one `blockmaster` per cluster, without high availability. If it is down long enough for a volume's lease
to expire, that volume stops serving until `blockmaster` is back. Local volumes go up to 1 TiB.

Security: `blockmaster`'s control API authenticates callers with mutual TLS when you configure it; without it, it
accepts only loopback connections. Nothing else is encrypted, and only the iSCSI target authenticates clients
(CHAP). The NVMe/TCP target, the volume host's status endpoints, the replication channel and the connection to
SeaweedFS have no authentication, and anyone who can reach the filer can read or change volume data. Keep these
on a trusted network that sandboxed workloads cannot reach ([details](docs/operations-manual.md)).

Everything each release supports: [capabilities](docs/releases/capabilities.md) and
[release notes](docs/releases/README.md). Use tagged releases only.

## Learn more

| To | Read |
|---|---|
| Deploy on real machines | [Standalone deployment](docs/standalone-deployment.md), [operations manual](docs/operations-manual.md) |
| Size a machine, choose how often to save, handle a lost machine | [Operator guide](docs/operator-guide.md) |
| Move, revoke or delete volumes | [Volume lifecycle](docs/volume-lifecycle.md) |
| Run replicated volumes | [Replicated volumes preview](docs/releases/replicated-volumes-preview.md) |
| Run on Kubernetes (alpha) | [Kubernetes quick start](docs/quickstart-kubernetes.md) |
| Read the design | [Agent workspace design](docs/design/agent-workspace-design.md), [core design](docs/design/block-design.md), [TLA+ specifications](docs/spec/README.md) |
| Check the numbers | [Workspace measurements](docs/workspace-measurements.md) |

Seaweed Block builds on [SeaweedFS](https://github.com/seaweedfs/seaweedfs). License: Apache-2.0 ([LICENSE](LICENSE)).
