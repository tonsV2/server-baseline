#!/usr/bin/env bash
# Applies the k3s role's interface filter to a container that boots systemd, over ssh from a second
# container, and tries its ports from there after the apply and after reboots with the files the
# filter is restored from intact, missing and damaged. The host has two interfaces: eth0, the public
# one, and tailscale0, which lets in ssh only.
#
# Needs podman, rootless is enough, and network access to build the image.
#
# Usage: tests/ingress-filter.sh <collections path sre.server is installed in>
set -euo pipefail

collections=$(realpath -- "$1")
tests=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
name=ingress-filter-$$
host=$name-host
client=$name-client

cleanup() {
    podman rm --force --time 0 "$host" "$client" > /dev/null 2>&1 || true
    podman network rm "$name-public" "$name-tailnet" > /dev/null 2>&1 || true
}
trap cleanup EXIT

# k3s.service stands in for k3s: it answers on 6443. server@ answers on any other port.
podman build --tag localhost/ingress-filter-test - << 'CONTAINERFILE'
FROM docker.io/library/ubuntu:26.04
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install --yes --no-install-recommends \
        ansible-core dbus iproute2 iptables-persistent iputils-ping openssh-client openssh-server python3 sudo systemd systemd-sysv \
    && rm --recursive /var/lib/apt/lists/*
RUN useradd --create-home --shell /bin/bash operator-test \
    && echo 'operator-test ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/operator-test \
    && ssh-keygen -q -t ed25519 -N '' -f /root/.ssh/id_ed25519 \
    && install -D --owner operator-test --mode 0600 /root/.ssh/id_ed25519.pub /home/operator-test/.ssh/authorized_keys
RUN printf '%s\n' 'import socket, sys' \
        's = socket.create_server(("::", int(sys.argv[1])), family=socket.AF_INET6, dualstack_ipv6=True)' \
        'while True:' '    c, _ = s.accept()' '    c.sendall(b"hello\n")' '    c.close()' > /usr/local/bin/hello.py \
    && printf '%s\n' '[Service]' 'ExecStart=/usr/bin/python3 /usr/local/bin/hello.py 6443' 'Restart=always' 'RestartSec=2' \
        '[Install]' 'WantedBy=multi-user.target' > /etc/systemd/system/k3s.service \
    && printf '%s\n' '[Service]' 'ExecStart=/usr/bin/python3 /usr/local/bin/hello.py %i' \
        '[Install]' 'WantedBy=multi-user.target' > /etc/systemd/system/server@.service \
    && systemctl enable k3s server@443 server@8080 ssh netfilter-persistent
# Podman has the network up before systemd starts. These take it down before the filter's unit and bring
# it back after, as a host's own network comes up, with the interface named what /etc/public-name says.
RUN printf '%s\n' '#!/bin/bash' 'set -e' \
        'for f in 4 6; do' \
        '  ip -$f -o address show dev eth0 scope global | sed -E "s/.* inet6? ([^ ]+) .*/address replace \1 dev PUBLIC/"' \
        '  ip -$f -o route show default | sed -E "s/.* via ([^ ]+) .*/route replace default via \1 dev PUBLIC/"' \
        'done | sed "s/PUBLIC/$(cat /etc/public-name)/" > /run/network' \
        'ip link set eth0 down; ip address flush dev eth0; ip link set eth0 name "$(cat /etc/public-name)"' > /usr/local/bin/network-down \
    && printf '%s\n' '#!/bin/bash' 'iptables --table mangle --list-rules > /run/before-network' \
        'ip link set "$(cat /etc/public-name)" up; ip -batch /run/network' > /usr/local/bin/network-up \
    && chmod 755 /usr/local/bin/network-* \
    && printf '%s\n' '[Unit]' 'DefaultDependencies=no' 'ConditionPathExists=/etc/public-name' 'Before=k3s-ingress-filter.service' \
        '[Service]' 'Type=oneshot' 'ExecStart=/usr/local/bin/network-down' '[Install]' 'WantedBy=multi-user.target' > /etc/systemd/system/network-down.service \
    && printf '%s\n' '[Unit]' 'DefaultDependencies=no' 'ConditionPathExists=/etc/public-name' \
        'After=network-down.service k3s-ingress-filter.service network-pre.target' 'Before=network-online.target' \
        '[Service]' 'Type=oneshot' 'ExecStart=/usr/local/bin/network-up' '[Install]' 'WantedBy=multi-user.target' > /etc/systemd/system/network-up.service \
    && systemctl enable network-down network-up
CMD ["/sbin/init"]
CONTAINERFILE

podman network create --ipv6 --disable-dns "$name-public" > /dev/null
podman network create --ipv6 --disable-dns --opt no_default_route=true "$name-tailnet" > /dev/null
podman run --detach --name "$host" --systemd always --cap-add NET_ADMIN,NET_RAW \
    --network "$name-public:interface_name=eth0" --network "$name-tailnet:interface_name=tailscale0" \
    localhost/ingress-filter-test > /dev/null
podman run --detach --name "$client" --cap-add NET_ADMIN,NET_RAW --network "$name-public" --network "$name-tailnet" \
    --volume "$collections:/collections:ro,z" --volume "$tests/ingress-filter.yml:/ingress-filter.yml:ro,z" \
    --env ANSIBLE_COLLECTIONS_PATH=/collections --env ANSIBLE_HOST_KEY_CHECKING=false \
    localhost/ingress-filter-test sleep infinity > /dev/null

on_host() { podman exec --interactive "$host" "$@"; }

failures=0
check() {
    local description=$1
    shift
    if "$@"; then
        echo "ok: $description"
    else
        echo "FAIL: $description" >&2
        failures=$((failures + 1))
    fi
}

address() { # <network> <4|6>
    local field=IPAddress
    [ "$2" = 4 ] || field=GlobalIPv6Address
    podman inspect --format "{{(index .NetworkSettings.Networks \"$name-$1\").$field}}" "$host"
}

# What a connection is answered with, since a completed handshake alone would not prove an open port
answers() { # <network> <port>
    local family
    for family in 4 6; do
        podman exec "$client" python3 -c '
import socket, sys
with socket.create_connection((sys.argv[1], int(sys.argv[2])), 2) as s:
    sys.exit(not s.recv(16))' "$(address "$1" "$family")" "$2" 2> /dev/null || return 1
    done
}
silent() {
    local family
    for family in 4 6; do
        ! podman exec "$client" python3 -c '
import socket, sys
socket.create_connection((sys.argv[1], int(sys.argv[2])), 2)' "$(address "$1" "$family")" "$2" 2> /dev/null || return 1
    done
}
pings() { podman exec "$client" ping -c 1 -W 2 "$(address "$1" 4)" > /dev/null; }

booted() {
    on_host timeout 60 systemctl is-system-running --wait > /dev/null 2>&1 || true
    # The filter must be what decides, so the servers have to answer locally first
    local port
    for port in "$@"; do
        on_host timeout 30 bash -c "until (exec 3<> /dev/tcp/127.0.0.1/$port) 2> /dev/null; do sleep 0.2; done"
    done
}
reboot() {
    podman restart --time 10 "$host" > /dev/null
    booted "$@"
}

apply() { # <network to connect over> [<port the tailnet lets in> [<ansible-playbook option>...]]
    local vars
    vars=$(printf '{"firewall_allowed_ports": [22, 443], "firewall_allowed_udp_ports": [], "k3s_filtered_interfaces": [
        {"name": "eth0", "public": true, "tcp_ports": [22, 443], "udp_ports": []},
        {"name": "tailscale0", "tcp_ports": [%s]}]}' "${2:-22}")
    podman exec "$client" ansible-playbook --inventory "$(address "$1" 4)," --user operator-test \
        --extra-vars "$vars" "${@:3}" /ingress-filter.yml > "$log" 2>&1
}
log=$(mktemp)
trap 'cleanup; rm --force -- "$log"' EXIT

mangle() { on_host "$1" --table mangle --list-rules; }
# Both families start PREROUTING with the jumps, and hold each once
jumps() {
    local command
    for command in iptables ip6tables; do
        [ "$(mangle "$command" | sed --quiet '/^-A PREROUTING/p' | head --lines 2)" = "-A PREROUTING -i eth0 -j PUBLIC-INGRESS
-A PREROUTING -i tailscale0 -j INGRESS-tailscale0" ] || return 1
        [ "$(mangle "$command" | grep --count 'PREROUTING.*INGRESS')" = 2 ] || return 1
    done
}
filtered() {
    check "$1: the public interface lets in its ports" answers public 22
    check "$1: the public interface lets in its ports" answers public 443
    check "$1: the public interface drops the API server" silent public 6443
    check "$1: the tailnet lets in ssh" answers tailnet 22
    check "$1: the tailnet drops a public port" silent tailnet 443
    check "$1: the tailnet drops the API server" silent tailnet 6443
    check "$1: the public interface answers a ping" pings public
    check "$1: the tailnet does not" fails pings tailnet
    check "$1: each jump is there once, first" jumps
}
ssh_only() {
    check "$1: ssh answers on the public interface" answers public 22
    check "$1: ssh answers on the tailnet" answers tailnet 22
    check "$1: the public interface drops the rest" silent public 443
    check "$1: the tailnet drops the rest" silent tailnet 8080
    check "$1: the unit reports the failure" on_host systemctl is-failed --quiet k3s-ingress-filter
    check "$1: k3s does not start" silent_locally 6443
}
silent_locally() { ! on_host bash -c "(exec 3<> /dev/tcp/127.0.0.1/$1) 2> /dev/null"; }
fails() { ! "$@"; }

booted 22 443 6443 8080
check "without the filter the API server answers on both" answers public 6443
check "without the filter the API server answers on both" answers tailnet 6443

# What the role left before it filtered more than one interface, with the jump twice and not first
for command in iptables ip6tables; do
    on_host "$command-restore" << 'RULES'
*mangle
:PUBLIC-INGRESS - [0:0]
:INGRESS-gone0 - [0:0]
-A PREROUTING -p tcp --dport 8080 -j ACCEPT
-A PREROUTING -i eth0 -m comment --comment "Filter new connections from the internet" -j PUBLIC-INGRESS
-A PREROUTING -i eth0 -m comment --comment "Filter new connections from the internet" -j PUBLIC-INGRESS
-A PREROUTING -i gone0 -j INGRESS-gone0
-A PUBLIC-INGRESS -p tcp --dport 22 -j RETURN
-A PUBLIC-INGRESS -j DROP
COMMIT
RULES
done
before=$(mangle iptables)
check "it refuses to close the interface it connects over" fails apply tailnet 2222
check "and says why" grep --quiet 'port 22, *which this play connects over' <(tr --squeeze-repeats '\n ' ' ' < "$log")
check "and changes nothing" test "$(mangle iptables)" = "$before"

check "a dry run succeeds" apply tailnet 22 --check
check "and changes nothing" test "$(mangle iptables)" = "$before"

podman exec "$client" ssh -o StrictHostKeyChecking=no "operator-test@$(address tailnet 4)" \
    'sleep 25; echo survived' > "$log.session" 2> /dev/null &
session=$!
sleep 1
k3s_pid=$(on_host systemctl show --property MainPID --value k3s)
check "it applies over the tailnet" apply tailnet
check "k3s's drop-in is in force" on_host bash -c '
    systemctl show --property ExecStartPre k3s | grep --quiet k3s-ingress-filter &&
    systemctl show --property NeedDaemonReload k3s | grep --quiet =no'
check "and k3s was not restarted" test "$(on_host systemctl show --property MainPID --value k3s)" = "$k3s_pid"
check "it leaves no other jump and no chain of an interface no longer listed" \
    test "$(mangle iptables | grep -c -e gone0 -e comment)" = 0
wait "$session" || true
check "an established ssh session survives it" grep --quiet survived "$log.session"
rm --force -- "$log.session"
on_host iptables --table mangle --delete PREROUTING -p tcp --dport 8080 -j ACCEPT
on_host ip6tables --table mangle --delete PREROUTING -p tcp --dport 8080 -j ACCEPT
filtered "applied"

check "a second run succeeds" apply public
check "and changes nothing" grep --quiet 'changed=0 ' "$log"

# The neighbours the client and the host know would hide neighbour discovery being dropped
podman exec "$client" ip -6 neighbour flush all
on_host ip -6 neighbour flush all
on_host iptables --table mangle --insert PREROUTING -j ACCEPT
on_host ip6tables --table mangle --flush PUBLIC-INGRESS
check "a run after a change by hand succeeds" apply public
on_host iptables --table mangle --delete PREROUTING -j ACCEPT
filtered "changed by hand"

reboot 22 443 6443
filtered "rebooted"
check "the filter is applied before the network is up" on_host bash -c '
    systemctl show --property After --value k3s-ingress-filter | grep --quiet netfilter-persistent.service &&
    systemctl show --property Before --value k3s-ingress-filter | grep --quiet network-pre.target'

on_host rm /etc/iptables/rules.v4 /etc/iptables/rules.v6
reboot 22 443 6443
filtered "rebooted without saved rules"

printf '*mangle\n-A PREROUTING -j ACCEPT\nCOMMIT\n' | on_host tee /etc/iptables/rules.v4 /etc/iptables/rules.v6 > /dev/null
on_host systemctl restart netfilter-persistent
check "restarting netfilter-persistent does not take the filter away" silent public 6443
reboot 22 443 6443
check "rebooted with other saved rules: the public interface drops the API server" silent public 6443
check "rebooted with other saved rules: the tailnet drops the API server" silent tailnet 6443
check "rebooted with other saved rules: ssh answers" answers tailnet 22
on_host rm /etc/iptables/rules.v4 /etc/iptables/rules.v6

on_host truncate --size 0 /etc/iptables/public-ingress.rules.v4
on_host rm /etc/iptables/public-ingress.rules.v6
reboot 22 443 8080
ssh_only "rebooted with the rules lost"

# The file the role wrote before it held the jumps: applying it must not take the jump away
for family in 4 6; do
    printf '*mangle\n:PUBLIC-INGRESS - [0:0]\n-A PUBLIC-INGRESS -j DROP\nCOMMIT\n' | on_host tee "/etc/iptables/public-ingress.rules.v$family" > /dev/null
done
check "rules without a jump are refused" fails on_host k3s-ingress-filter
check "and the filter stays" jumps

check "a run puts it right" apply tailnet
on_host systemctl reset-failed k3s-ingress-filter
reboot 22 443 6443
filtered "put right"

# A restore that knows only the protocols' own matches, ahead of the real one on every unit's PATH
for command in iptables ip6tables; do
    on_host bash -c "printf '%s\n' '#!/bin/bash' 'rules=\$(cat)' '! grep -qE \"addrtype|conntrack|icmp6\" <<< \"\$rules\" || exit 2' \
        'exec /usr/sbin/$command-restore \"\$@\" <<< \"\$rules\"' > /usr/local/sbin/$command-restore; chmod 755 /usr/local/sbin/$command-restore"
done
reboot 22 443 8080
ssh_only "rebooted with matches refused"
check "rebooted with matches refused: the public interface drops 8080" silent public 8080
check "rebooted with matches refused: the tailnet drops 443" silent tailnet 443
on_host rm /usr/local/sbin/iptables-restore /usr/local/sbin/ip6tables-restore

echo eth0 | on_host tee /etc/public-name > /dev/null
reboot 22 443 6443
filtered "rebooted with the network coming up late"
check "until there is a default route every other interface lets in ssh only" \
    on_host grep --quiet -- '-A PREROUTING ! -i lo -j UNLISTED-INGRESS' /run/before-network
check "and no longer once there is" fails on_host bash -c 'iptables --table mangle --list-rules | grep UNLISTED'

echo wan0 | on_host tee /etc/public-name > /dev/null
reboot 22 443 8080
check "rebooted with the public interface renamed: ssh answers" answers public 22
check "rebooted with the public interface renamed: ssh answers on the tailnet" answers tailnet 22
check "rebooted with the public interface renamed: 443 is dropped" silent public 443
check "rebooted with the public interface renamed: 8080 is dropped" silent public 8080
check "rebooted with the public interface renamed: the unit reports it" on_host systemctl is-failed --quiet k3s-ingress-filter-online
check "rebooted with the public interface renamed: k3s does not start" silent_locally 6443
check "a run that names another public interface is refused" fails apply public
check "and says why" grep --quiet 'The default route is on wan0' <(tr --squeeze-repeats '\n ' ' ' < "$log")
on_host rm /etc/public-name
# Podman takes the network down by the name it gave
on_host bash -c 'ip link set wan0 down; ip link set wan0 name eth0'
reboot 22 443 6443
filtered "named as before"

podman network disconnect "$name-tailnet" "$host"
reboot 22 443 6443
check "booted without the tailnet interface: the unit succeeds" on_host systemctl is-active --quiet k3s-ingress-filter
podman network connect "$name-tailnet" "$host"
# shellcheck disable=SC2016
on_host bash -c '
    device=$(ip -oneline link | sed --quiet --regexp-extended "s/^[0-9]+: (eth[1-9])@.*/\1/p")
    addresses=$(ip -6 -oneline address show dev "$device" scope global | sed --quiet --regexp-extended "s/.* inet6 ([^ ]+) .*/\1/p")
    ip link set "$device" down && ip link set "$device" name tailscale0 && ip link set tailscale0 up
    for address in $addresses; do ip address replace "$address" dev tailscale0 nodad; done'
filtered "the tailnet interface arriving after boot"

[ "$failures" = 0 ] || { echo "$failures failed" >&2; exit 1; }
