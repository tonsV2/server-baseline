# server-baseline

`sre.server`, an Ansible collection that turns a stock Ubuntu 24.04 host into a hardened Docker host.

It exists so that the projects deploying onto those hosts do not each carry their own copy of the
same provisioning. They depend on a pinned version of this collection, apply the baseline, and are
left with only the part that is actually theirs.

```text
                       sre.server
          bootstrap  ->  firewall  ->  harden
                            |
                         baseline
              /             |             \
        project A       project B       project C
      its own roles   its own roles   its own roles
```

Nothing in here knows what you deploy on top of it. Fork it, point `galaxy.yml` at your own
namespace, and the same applies.

## Roles

| Role | What it does |
|---|---|
| `sre.server.bootstrap` | Base packages, Docker Engine and the compose plugin from Docker's apt repository, the operator account, and `deploy_dir` |
| `sre.server.firewall` | Default deny `DOCKER-USER` chain, allowing only the ports you list plus inter-container traffic, persisted with `netfilter-persistent` |
| `sre.server.harden` | SSH, kernel, AppArmor, fail2ban and Docker daemon hardening, including user namespace remapping |
| `sre.server.baseline` | All three of the above, in that order. No tasks of its own |
| `sre.server.k3s` | A single node k3s server beside Docker, run after the baseline. Not part of `baseline` |
| `sre.server.update` | Upgrades every package and reports whether a reboot is required. Not part of `baseline`, see [Updating the system](#updating-the-system) |

The order matters: `bootstrap` installs the Docker Engine, `firewall` locks down the `DOCKER-USER`
chain that installing it creates, and `harden` reconfigures the daemon and the host around both.

`firewall` exists because Docker bypasses the host's `INPUT` chain for published container ports, so
host level rules never see that traffic. Do not put UFW or another frontend alongside it.

## Consuming it

Declare the collection in your project's `requirements.yml`, pinned to a tag:

```yaml
collections:
  - name: https://github.com/dhis2-sre/server-baseline.git
    type: git
    version: v1.0.0
```

Install it, and the `ansible.posix` dependency it declares comes with it:

```bash
ansible-galaxy collection install --requirements-file requirements.yml
```

Then put the baseline in front of whatever your project does to the host, in one play, so a
provision is one run rather than two:

```yaml
- name: Provision and deploy
  hosts: all
  become: true

  roles:
    - sre.server.baseline
    - deploy
```

For a host with nothing project specific on it, the collection ships the play above without the
second role, addressable by name:

```bash
ansible-playbook --inventory inventory.ini sre.server.baseline
```

### Taking only part of it

The roles are independent, so a project that wants the firewall but manages its own Docker
installation can say so:

```yaml
  roles:
    - sre.server.firewall
    - sre.server.harden
```

Both `bootstrap` and `harden` default `docker_user` to the inventory `ansible_user`, so they agree
whether they run together or separately.

### Updating the system

The baseline never upgrades packages, so changing a setting changes nothing else. It turns Ubuntu's
unattended security updates on; everything else waits for `sre.server.update`, which has to be asked
for. The collection ships a playbook for it, which takes one host at a time:

```bash
ansible-playbook --inventory inventory.ini sre.server.update --check    # what the host's last refresh of its package lists knows of
ansible-playbook --inventory inventory.ini sre.server.update
ansible-playbook --inventory inventory.ini sre.server.update --extra-vars update_reboot=true
```

It lists what was upgraded, and whether a reboot is required and for which packages. It reboots only
with `update_reboot`, only when a reboot is required, and then waits for the host to come back. An
upgrade can restart services by itself, Docker and its containers included. Run it on a fresh host
too, since images lag behind.

A project that wants more around the update, such as draining the host first, writes a play of its
own and keeps it in a separate playbook:

```yaml
# update.yml
- name: Update the system
  hosts: all
  become: true
  serial: 1

  roles:
    - sre.server.update
```

This is the recommended way: no run of the provisioning playbook can reach the update, whatever tags
it is given. The alternative keeps the role in that playbook under Ansible's `never` tag, and runs
with `--tags update`:

```yaml
  roles:
    - sre.server.baseline
    - role: sre.server.update
      tags: [ update, never ]
```

That holds only as long as nobody uses the `update` tag for anything else, since asking for it
overrides `never`. Do not list the role without tags beside the baseline: every provision would
upgrade again.

### Without installing the collection

`galaxy.yml` and `roles/` both sit at the repository root, so a pinned checkout on `roles_path`
still works and the roles keep their bare names there. Only `sre.server.baseline` needs the
collection installed, because it names its dependencies by their fully qualified names.

```ini
[defaults]
roles_path = ./roles:./external/server-baseline/roles
```

That route does not resolve `ansible.posix`, so install `requirements.yml` alongside it.

## Variables

Every variable has a default. Override in `group_vars/all.yml`.

| Variable | Default | Role | Purpose |
|---|---|---|---|
| `docker_user` | inventory `ansible_user` | bootstrap, harden | Owns `deploy_dir` and is the user namespace remap target. Set it to a dedicated account to have one created |
| `docker_user_password` | none | bootstrap | Pre-hashed, required only when `docker_user` is a dedicated account. `!` locks the password, which is what a service account wants |
| `docker_user_ssh_key` | none | bootstrap | Optional public key for a dedicated operator account |
| `deploy_dir` | `/opt/deploy` | bootstrap | Directory owned by `docker_user`. Point it wherever your project expects its checkout |
| `bootstrap_packages` | see defaults | bootstrap | Base packages. Includes `make` because one consumer drives its compose stacks with a Makefile on the host, and `python3-debian` because the repository module needs it |
| `allowed_ssh_users` | `[ ubuntu ]` | harden | SSH `AllowUsers`. `docker_user` is appended automatically |
| `firewall_allowed_ports` | `[ 22, 80, 443 ]` | firewall | Host facing TCP ports |
| `firewall_allowed_udp_ports` | `[ 51820 ]` | firewall | Host facing UDP ports. 51820 is WireGuard |
| `update_reboot` | `false` | update | Reboot the host after the upgrade when one is required, and wait for it |
| `k3s_version` | see defaults | k3s | k3s release to install, checked against the release's checksums |
| `k3s_cluster_cidr`, `k3s_service_cidr` | `10.42.0.0/16`, `10.43.0.0/16` | k3s | Pod and Service ranges |
| `k3s_disable` | `[ servicelb ]` | k3s | Packaged components not to deploy. Add `traefik` while something else holds 443 |
| `k3s_traefik_https_port` | `443` | k3s | Host port traefik's websecure entrypoint binds |
| `k3s_traefik_trusted_ips` | `[ ]` | k3s | Addresses whose `X-Forwarded-*` headers traefik keeps, such as a proxy in front |
| `k3s_traefik_client_ca` | `""` | k3s | PEM CA every TLS client certificate must be signed by; unset, none is asked for |
| `k3s_pod_security_level` | `baseline` | k3s | Pod Security Admission level enforced outside `kube-system` |
| `k3s_public_interface` | default route's interface | k3s | New connections arriving here are dropped unless their port is in the firewall's lists |

Operators are deliberately **not** added to the root equivalent `docker` group. Give them a scoped
`sudo` rule for the command they need instead.

## Versioning

The collection is versioned independently of anything consuming it, following semantic versioning,
and every release is tagged `vX.Y.Z`. A change to what a role does to a host, or to the variables it
reads, is a major version, so a consumer pinned to `v1.x` can take a patch without rereading its
`group_vars`. See [CHANGELOG.md](CHANGELOG.md).

**Pin a tag, not a branch.** An unpinned `main` means the hardening applied to production can change
between two runs of the same playbook, without anything in the consuming repository changing.

To cut a release: bump `version` in `galaxy.yml`, write the `CHANGELOG.md` entry, merge, then tag
the merge commit `vX.Y.Z` and push the tag. CI refuses a tag that disagrees with `galaxy.yml`, then
builds the collection and attaches the tarball to a GitHub release.

## Requirements

- `ansible-core` 2.15 or newer on the control machine, plus the `ansible.posix` collection.
  Installing this collection pulls it in; a `roles_path` checkout has to install `requirements.yml`.
- Ubuntu 24.04 on the target.
- **Connect as a non-root account with sudo.** `harden` sets `PermitRootLogin no` and reloads sshd, so
  a playbook run as `root` succeeds and then locks itself out. Create the account before the first
  run, for example from cloud-init.

## Things to know before you run this

- **User namespace remapping breaks containers that need the Docker socket.** The container's root
  maps to an unprivileged host uid, which cannot read `/var/run/docker.sock`. Traefik's Docker
  provider is the common casualty; use its file provider, or `userns_mode: host` for that one
  container if you accept handing it root equivalent access.
- **Bind mounted directories need to be world readable** for the same reason, or the remapped
  container uid cannot traverse them.
- **`/tmp` is mounted `noexec`.** Installers that unpack to `/tmp` and execute from there fail. Use
  `/usr/local/src` or similar.
- **IPv6 is disabled** by the sysctl list. Override those two keys if you publish AAAA records.
- **`icc: false`** applies to the default bridge only. Containers on user defined networks, which is
  what compose creates, still reach each other.
- **The SSH tasks validate with `sshd -t`**, which needs `/run/sshd` to exist. Every booted host has
  it, but a container or a chroot where sshd has never started does not, and the play fails there
  rather than writing a config it could not check.

## k3s beside Docker

`sre.server.k3s` installs a single node k3s server on a host the baseline has already set up, and
leaves Docker in place. Run it after the baseline in the same play. Kubeconfig is
`/etc/rancher/k3s/k3s.yaml`, readable by root only; reach the API from elsewhere through an ssh
tunnel to `127.0.0.1:6443`.

What it does about the baseline, which was written for Docker alone:

- **k3s gets around `DOCKER-USER`.** Its network policy controller accepts forwarded traffic ahead
  of Docker's jump, so a hostPort or NodePort would be public whatever `firewall_allowed_ports`
  says, and `INPUT` is open anyway (dhis2-sre/server-baseline#17). The role filters new connections
  on `k3s_public_interface` in `mangle PREROUTING`, for IPv4 and IPv6, before any port is rewritten:
  only connections to the host's own addresses on the listed ports pass, so the firewall's port
  lists decide what reaches host services, containers and pods alike, and a neighbour on the same
  link cannot route into the pod or Service ranges. It refuses to run when the SSH port it connects
  over is not in `firewall_allowed_ports`.
- **`DOCKER-USER` drops pod traffic** when Docker's jump comes first, as it does after Docker
  restarts. The role returns traffic from and to the pod range to the rest of `FORWARD`, where
  network policy still applies.
- **`netfilter-persistent` saves k3s's rules**, which refer to state that does not exist at boot,
  so restoring them fails and takes the whole table, the firewall's rules included, with it. A
  drop-in on `netfilter-persistent.service` strips them from `rules.v4` and `rules.v6` before each
  restore; k3s writes them again when it starts.
- **Flannel uses `host-gw`**, which opens no VXLAN port.
- **User namespace remapping and `icc` are Docker's.** Pods get Pod Security Admission instead, at
  `k3s_pod_security_level`. Charts that need a hostPort, host namespaces or hostPath go in
  `kube-system`, which is exempt.

## Development

`tests/run.sh` builds the collection, installs it into a temporary directory, syntax-checks the
playbooks against the installed copy, and runs the two behaviour tests there are, for how `harden`
writes `daemon.json` and what `update` reports. See [tests/README.md](tests/README.md) for what that
does and does not prove. Lint with the same hooks CI runs:

```bash
pre-commit run --all-files
```

## Known issues

- The collection is not published to the Ansible Galaxy hub. Consumers install it from the git tag,
  which is what the `requirements.yml` above does.
- `var-naming[no-role-prefix]` is skipped in `.ansible-lint`. `docker_user`, `deploy_dir` and
  `allowed_ssh_users` are the interface consumers configure, so they keep their names; variables
  registered inside the roles do carry a role prefix.
- Nothing applies the roles to a real host in CI. Apart from the two behaviour tests,
  `tests/run.sh` stops at a syntax check, so verifying a change against a clean Ubuntu 24.04 VM is still manual.
