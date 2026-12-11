# Seaweed Block

Seaweed Block gives each VM, sandbox or container its own disk. The disk sits on the local drive of the machine
that uses it, so it is fast. Its contents are saved to a SeaweedFS cluster, so a disk can be restored or moved to
another machine. SeaweedFS is an open-source distributed store for files and objects, with an S3 API.

Status: Beta (v1.1.x). Use it for trials and test workloads; no production guarantees yet.

[What it solves](#what-problem-does-it-solve) · [How it works](#how-it-works) · [Try it](#try-it-step-by-step) ·
[Is it right for you?](#is-it-right-for-you) · [Limits](#limits) · [Learn more](#learn-more)

## What problem does it solve?

A block device is a raw disk. The operating system formats it with a file system such as ext4 and keeps files on
it. VMs, containers and databases all expect a disk like this.

There are two usual ways to give a VM or a sandbox a disk. A local disk on the machine is fast, but its contents
are lost with the machine, and the disk cannot follow the work elsewhere. A network disk, such as a cloud volume
or a Ceph RBD image, survives the machine, but every read and write goes over the network.

Some workloads need both properties. An AI agent's sandbox, for example, should run at local speed, and its files
should still exist after the machine is gone.

Seaweed Block keeps the disk on the local drive, so reads and writes stay on the machine. When you save, it
uploads the parts of the disk that changed since the last save to SeaweedFS. A save with a name is a snapshot.
From snapshots you can restore a disk on another machine, and a saved disk can be moved between machines. We call
this the checkpointed mode; it is the mode this Beta supports.

It suits agent sandboxes, development and CI workspaces, and microVMs: disks of up to 1 TiB, used by one machine at
a time. It does not suit three needs today: a disk larger than 1 TiB, a disk shared with programs on other
machines, and automatic failover. If you need large shared disks (LUNs) with failover, use an established
replicated block storage system for them, and SeaweedFS, through its S3 API, for objects and for backups.

## How it works

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/seaweed-block-mode-checkpointed-dark.svg">
  <img src="docs/assets/seaweed-block-mode-checkpointed-light.svg" alt="The guest writes to blockvolume on the same machine, which keeps the disk on the local drive and saves the changed 4 MiB pieces to SeaweedFS. blockmaster decides which machine may write each disk." width="100%">
</picture>

| Part | What it does | Where it runs |
|---|---|---|
| `blockvolume` | Serves one disk. | On the machine that uses the disk; one process per disk |
| `blockmaster` | Decides which machine may write each disk. | One per cluster |
| SeaweedFS | Stores the saved pieces of every disk. | Your SeaweedFS cluster |
| `sw-block` | The command-line tool: start, stop, save, snapshot, restore and move disks. | Wherever you work |

`blockvolume` is an ordinary program, not a kernel driver. The machine's own NVMe/TCP or iSCSI client connects to
it over the loopback network and shows the disk as a normal device, such as `/dev/nvme1n1`. A VM or container then
uses that device like any other disk, and needs no special driver.

Only one machine may write a disk at a time. `blockmaster` gives one machine a time-limited permission for each
disk; when a disk moves, the new machine gets a newer permission and the old one is refused.

A write goes to a write-ahead log (WAL) on the local drive. When the program calls `fsync`, the call returns once
the data is on that local drive.

A save (internally, a checkpoint) uploads to SeaweedFS every 4 MiB piece of the disk that changed since the previous
save. Saves happen when you run `sw-block volume stop`, when you ask for one, and once a day with the default daily
snapshot. A timer for regular saves (every 5 minutes or more) exists but is off by default.

If a machine is lost, an operator starts its disks on another machine from their last save. The disk serves at
once and fetches each piece from SeaweedFS the first time it is read. Writes made after the last save are lost,
so save at the points that matter, for example when an agent finishes a task.

A restore makes a new disk from a snapshot. Snapshots share the pieces they have in
common, so each one costs little extra space.

## Try it, step by step

This trial runs everything on one Linux machine, over NVMe/TCP. Use a machine you can throw away, and keep no data
you care about on it. You need `curl`, `nvme-cli`, `sudo`, and two terminals.

The trial's commands and their output below were run as written on <DATE>, with release <TAG> (<COMMIT>), on
<MACHINE>.

**1. Load the NVMe/TCP module.**

```bash
sudo modprobe nvme-tcp
```

Expect: no output. If the module is missing (common on Ubuntu cloud images), install it first:
`sudo apt install linux-modules-extra-$(uname -r)`.

**2. Download SeaweedFS and Seaweed Block.**

```bash
curl -fsSLO https://github.com/seaweedfs/seaweedfs/releases/download/4.53/linux_amd64.tar.gz
tar -xzf linux_amd64.tar.gz                  # gives one binary: ./weed

TAG=v1.1.3
curl -fsSLO https://github.com/seaweedfs/seaweedfs/releases/download/seaweed-block/$TAG/sw-block-$TAG-linux-amd64.tar.gz
curl -fsSLO https://github.com/seaweedfs/seaweedfs/releases/download/seaweed-block/$TAG/SHA256SUMS
sha256sum -c --ignore-missing SHA256SUMS && tar -xzf sw-block-$TAG-linux-amd64.tar.gz
./blockvolume --version
```

Expect: `sha256sum` prints `OK` for the archive, and `--version` prints the release's commit. The Seaweed Block
archive holds `sw-block`, `blockmaster` and `blockvolume`.

**3. Start everything (terminal 1).**

```bash
./sw-block mini --dir ./swb-mini --weed ./weed
```

This starts the parts described above, all on this machine:
- `weed mini`, a SeaweedFS in one process, where saves go;
- `blockmaster`;
- one `blockvolume`, serving a 256 MiB disk named `v1`.

`mini` stays in the foreground; leave it running and use terminal 2 for the next steps. It needs 13 free ports on
the loopback address. It prints every command before it runs it, and each process logs to `./swb-mini/<name>.log`.
When it is ready it prints the commands you need next: the `nvme connect` command for `v1`, the `nvme disconnect`
command for step 7, a snapshot command for step 6, and status and check commands. It never runs `sudo` itself.

When it is ready, the end of its output looks like this (from the run named above, trimmed):

```text
<PASTE mini's real closing output here: the ready line, the nvme connect and disconnect commands, the snapshot,
status and check commands>
```

To run it again on the same directory, add `--reuse`; or use a new `--dir`.

**4. Attach the disk (terminal 2).** Run the `sudo nvme connect ...` command that `mini` printed, then list the
NVMe devices:

```bash
sudo nvme list
```

Expect: one new device whose model is `SeaweedFS V3 BlockVol`. Note its name, for example `/dev/nvme1n1`.

**5. Use it like any disk.** Set `DEV` to the device you noted in step 4. Check it twice: `mkfs` erases the device
you give it.

```bash
DEV=                                          # the new device from step 4, for example /dev/nvme1n1
sudo mkfs.ext4 "$DEV"
sudo mkdir -p /mnt/v1 && sudo mount "$DEV" /mnt/v1
echo hello | sudo tee /mnt/v1/hello.txt && sync
cat /mnt/v1/hello.txt
```

Expect: `mkfs.ext4` reports a new file system of about 256 MiB, and `cat` prints `hello`.

**6. Save it.** Run the snapshot command that `mini` printed. In this trial this is the only save: `mini` turns
the daily snapshot off.

Expect: a JSON result and exit status 0. The snapshot's pieces are now in the trial's SeaweedFS.

**7. Stop and clean up.**

```bash
sudo umount /mnt/v1
sudo nvme disconnect ...                      # the disconnect command that mini printed
sudo nvme list                                # the device is gone
```

Then press Ctrl-C in terminal 1; `mini` stops its processes. To remove the trial:
`rm -rf ./swb-mini && sudo rmdir /mnt/v1`.

Restoring into a new disk, iSCSI instead of NVMe/TCP, a second machine and a real deployment are covered in the
[standalone deployment](docs/standalone-deployment.md) guide (services run directly on Linux hosts) and the
[operations manual](docs/operations-manual.md).

## Is it right for you?

**How large can a disk be?** Up to 1 TiB. The on-disk format ends at 16 TiB, and nothing above 1 TiB
is supported or tested. For a large data set, use several disks.

**Can programs on other machines use a disk over iSCSI or NVMe/TCP?** Not in a standalone setup: the program must
run on the disk's machine. The Kubernetes driver (alpha) can serve a disk to a pod on another node when its chart
enables an external iSCSI target (with CHAP) or an external NVMe/TCP target; both are off by default.

**What should a deployment look like today?** One disk per consumer, on the consumer's machine, up to 1 TiB each.
Save at the points that matter (task boundaries, `sw-block volume stop`). Run SeaweedFS with replication across
machines that do not lose power together, and make sure it keeps acknowledged writes across a power loss.

**Is there high availability?** Not in the checkpointed mode: if a machine is lost, an operator restarts its disks elsewhere from the last save. A second mode, replicated volumes,
copies every write to other machines and can be configured to fail over automatically. It is a preview with
[known limits](docs/releases/replicated-volumes-preview.md); do not use it for data you cannot lose.

**How much local storage does a disk need?** Its full size, allocated as data is written, plus a 64 MiB
write-ahead log (WAL). There is no separate cache: the local copy is the disk.

**How fast is it?** In our lab, on agent-style work (`npm ci`, `git clone`, unpacking 100,000 files), the operations
themselves ran at about local-disk speed; counting the final sync to disk, these three were 11 to 23 percent slower, and unpacking 5,000 small files took about 2.2 times as long. `fsync`-heavy work took 1.3 to
1.5 times as long as on a local disk. Lab results on pre-release builds, not guarantees:
[how they were measured](docs/workspace-measurements.md).

**Is it ready for production?** Not yet. v1.1.x is a Beta, and no service levels are claimed.

## Limits

- Writes after the last save are lost if the machine is lost.
- Disks up to 1 TiB.
- In a standalone setup, the program using a disk must run on the disk's machine.
- One `blockmaster` per cluster, without high availability.
- Replicated volumes are a preview.
- Saves are only as safe as your SeaweedFS
  ([details](docs/releases/v1.1.2.md#durability-depends-on-seaweedfs-keeping-acknowledged-writes)).

Everything each release supports: [capabilities](docs/releases/capabilities.md) and
[release notes](docs/releases/README.md).

## Learn more

| To | Read |
|---|---|
| Deploy on real machines | [Standalone deployment](docs/standalone-deployment.md), [operations manual](docs/operations-manual.md) |
| Size a machine, choose how often to save, handle a lost machine | [Operator guide](docs/operator-guide.md) |
| Move, revoke or delete disks | [Volume lifecycle](docs/volume-lifecycle.md) |
| Run on Kubernetes (alpha) | [Kubernetes quick start](docs/quickstart-kubernetes.md) |
| Read the design | [Architecture](docs/architecture.md), [agent workspace design](docs/design/agent-workspace-design.md), [core design](docs/design/block-design.md) |
| Check the numbers | [Workspace measurements](docs/workspace-measurements.md) |

License: Apache-2.0 ([LICENSE](LICENSE)).
