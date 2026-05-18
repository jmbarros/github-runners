# EC2 Provisioning — Docker + GitHub Self-Hosted Runners + /app Disk

📖 **English** | [Português (pt-BR)](README.pt-BR.md)

Set of scripts to prepare an **Amazon Linux (2 or 2023)** instance to run
**GitHub Actions self-hosted runners** with Docker and a dedicated EBS volume
mounted at `/app`.

> Always use the **`_v2`** files. The non-suffixed originals are kept for
> reference/history only and **must not** be used (they have known bugs — see
> "Why \_v2").

| Script | Purpose | How to run |
|---|---|---|
| `install_docker_v2.sh` | Installs Docker + Docker Compose; puts `ec2-user` and `github-runner` in the `docker` group | `bash install_docker_v2.sh` (as **ec2-user**) |
| `install_github_runner_v2.sh` | Installs/Adds/Removes self-hosted runners (multi-instance) | `bash install_github_runner_v2.sh` (as **ec2-user**) |
| `mount_ebs_app_v2.sh` | Creates PV/VG/LV (LVM), formats and mounts an EBS volume at `/app` with persistence | `sudo bash mount_ebs_app_v2.sh [/dev/xxx]` |

---

## Prerequisites

- **Amazon Linux 2** or **Amazon Linux 2023** instance (x86_64 or arm64/Graviton).
- Logged in as **`ec2-user`** with `sudo` available.
- Outbound internet access to `github.com` and `api.github.com`.
- For the runner: a GitHub **organization URL** and a **registration token**
  (GitHub → Settings → Actions → Runners → *New runner*; token expires in ~1h).
- For `/app`: an extra **EBS volume** already attached to the instance
  (e.g. `/dev/xvdf` or `/dev/nvme1n1`), **empty**.

---

## Recommended execution order

```
1) mount_ebs_app_v2.sh        # optional, if /app will hold the jobs' data
2) install_docker_v2.sh
3) install_github_runner_v2.sh
```

Why this order: `install_docker_v2.sh` creates the `github-runner` user (if it
doesn't exist yet) and adds it to the `docker` group. When the runner comes up
later it already has access to `docker.sock`.

**The order is not mandatory** — the scripts protect each other:
- If Docker runs **after** the runner, it adds `github-runner` to the `docker`
  group **and restarts** the `github-runner-*` services to apply it.
- If the runner runs **after** Docker, it adds itself to the `docker` group and
  also declares `SupplementaryGroups=docker` in the systemd service.

---

## 1. `mount_ebs_app_v2.sh` — EBS volume at /app

```bash
sudo bash mount_ebs_app_v2.sh            # lists empty/safe disks
sudo bash mount_ebs_app_v2.sh /dev/xvdf  # or pass the device directly
```

What it does: installs `lvm2`/`xfsprogs` if missing → creates PV → VG `vg_app`
→ LV `lv_app` (100% of the space) → formats `xfs` → mounts at `/app` → adds it
to `/etc/fstab` (`nofail`) and **validates by remounting via the mountpoint**
(rolling back fstab if it fails).

Safety guards:
- The **OS disk** never appears in the list and is **blocked**.
- **Mounted** disks or disks **with partitions** are not listed; using them
  requires typing the exact device path to confirm.
- Idempotent: re-running on the same disk reuses PV/VG/LV/FS/fstab.

---

## 2. `install_docker_v2.sh` — Docker + Compose

```bash
bash install_docker_v2.sh
```

What it does: detects AL2/AL2023, installs Docker via the correct package
manager, installs the **Docker Compose** plugin (pinned version, architecture
auto-detected x86_64/arm64), enables/starts the service, and **guarantees**
`ec2-user` and `github-runner` are in the `docker` group (creating the
`github-runner` user if needed and restarting active runners).

> After the first run, to use `docker` without `sudo` in the current session:
> `newgrp docker` or log out/in.

---

## 3. `install_github_runner_v2.sh` — self-hosted runners

```bash
bash install_github_runner_v2.sh
```

Interactive menu:

| Option | Action |
|---|---|
| **1) Install** | Provisions from scratch. Asks for org URL, token, base directory, **how many instances**, prefix, labels and group. Downloads **always the latest** runner version (GitHub API; fixed fallback if the API fails). |
| **2) Add instances** | Lists the running runners and asks **how many new ones** to add. Continues the numbering without collisions (`<prefix>-runner-N`). |
| **3) Remove** | Stops the service → disables → removes the unit → deregisters from GitHub (needs a removal token) → deletes the directory. Allows removing all or selecting. |
| **4) List** | Shows the `github-runner-*` services with `active/enabled` state. |

Details:
- The runner runs as the **`github-runner`** user (never root).
- Each instance becomes a systemd service `github-runner-<prefix>-runner-<N>`.
- Default base directory: `/home/github-runner/github-runners`
  (pass the **same** base in options 2 and 3 if you customized it in option 1).
- The GitHub registration token lasts ~1h and can be reused for several
  instances within that window.

### Useful commands (post-install)

```bash
systemctl status  github-runner-<name>
sudo systemctl restart github-runner-<name>
journalctl -u github-runner-<name> -f
sudo su - github-runner
```

---

## ⚠️ Important security note

The `github-runner` user is granted **`sudo NOPASSWD:ALL`** and is added to the
**`docker`** group. In practice this is equivalent to **root** for any job that
runs on the runner. This is acceptable for **trusted** repos/organization
runners, but it is a **critical risk** if it ever runs Pull Request workflows
from public/external repositories. Review the sudoers file
(`/etc/sudoers.d/github-runner`) restricting commands if that scenario applies.

---

## Why `_v2` (summary of fixes over the originals)

**Docker:** architecture detection for Compose (no longer breaks on Graviton);
safe `/etc/os-release` read under `set -u`; now **guarantees** `github-runner`
in the `docker` group regardless of order.

**Runner:** version resolved dynamically (always the newest);
`KillMode=mixed` (no orphaned `Runner.Listener` on stop/restart); architecture
detection; `sudo -H`; safe array expansion on bash 4.2 (AL2); **new "Add
instances" menu**; automatic integration with the `docker` group.

**EBS mount:** the OS disk / in-use disks are no longer offered (avoids
destroying the instance); `/etc/fstab` persistence is **actually validated**
(with rollback); `udevadm settle` avoids a race when formatting; installs
`xfsprogs`; robust fstab idempotency (ignores comments).

> The `_v2` scripts were validated with `bash -n` and smoke tests of the pure
> parts (version parser, index calculation, fstab idempotency). Flows that
> depend on `sudo`/`systemd`/`lvm` must be tested on a real EC2 instance
> before promoting to production.
