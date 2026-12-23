# tests

`run.sh` is the whole suite. It builds the collection, installs the tarball into a temporary
directory, syntax-checks `playbooks/baseline.yml` and `individual-roles.yml` against the installed
copy, and runs `docker-daemon.yml` and `ingress-filter.sh`:

```bash
tests/run.sh
```

It needs `ansible-core`, `podman` and network access, since installing the collection also resolves the
`ansible.posix` dependency declared in `galaxy.yml`. CI runs it on every push and pull request.

It deliberately checks the things linting the working tree cannot:

- `galaxy.yml` is valid and the collection builds and installs.
- `sre.server.baseline` resolves, and so do the three roles it depends on. In the working tree every
  role also resolves by its bare directory name, so a wrong namespace goes unnoticed there.
- Each role still works on its own, not only as part of the baseline.

`docker-daemon.yml` is the one test that applies anything. It runs the `harden` role's
`daemon.json` tasks against a scratch file on the machine running the suite, through the installed
collection, and checks that the hardening keys are enforced, that every other key already in the
file survives, that a second run changes nothing, and that a file that is not a JSON object stops
the role and is left alone. It needs no root, never touches `/etc/docker/daemon.json`, and ends its
play before the `Restart docker` handler it triggers can run.

`ingress-filter.sh` applies the `k3s` role's interface filter, without k3s, to a container that boots
systemd, over ssh from a second container on two networks, one of them named `tailscale0` on the host.
It tries the ports from there over IPv4 and IPv6 after the apply and after reboots with the saved rules
missing or foreign, with the filter's own files lost, with the public interface renamed and with a
`iptables-restore` that refuses the usual matches, and checks that ssh answers in every case.

Nothing else is applied. Verifying the roles against a real host means provisioning a clean Ubuntu
24.04 VM and running `playbooks/baseline.yml` at it; there is no VM in CI.
