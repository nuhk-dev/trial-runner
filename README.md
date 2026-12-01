# trial-runner

A GitHub Actions runner image that runs each job inside a throwaway QEMU/KVM
virtual machine. The pod stays unprivileged; the job gets real root inside the
VM, and the VM is discarded afterwards.

## Usage

```
vm-run [--cpus N] [--memory MiB] [--disk GiB] [--timeout SECONDS] DIR -- COMMAND...
```

Defaults: cpus = `nproc`, memory = 6144 MiB, disk = 20 GiB, timeout = 3000 s.
`DIR` is shared read-write at `/job` inside the VM; `COMMAND` runs there as
root with `bash -c`. Output is streamed to stdout. `vm-run` exits with the
command's status, or 125 if the VM dies or times out. `/dev/kvm` is required.

## Security model

The VM is the security boundary. The pod never needs root, capabilities or host
paths: QEMU runs as the pod's ordinary user and jobs do root-only work (loop
mounts, ext4 shutdown, disk fills, `setpriv`) inside the disposable guest.
User-mode networking gives the guest internet access without listening on the
host.

## Pinning

The runner base image is pinned by digest and the Ubuntu cloud image by URL and
SHA-256, checked at build time. Both are updated by pull request; CI rebuilds,
runs the VM tests, and on main pushes `ghcr.io/nuhk-dev/trial-runner`.
