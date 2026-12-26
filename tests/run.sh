#!/usr/bin/env bash
# Builds the collection, installs it somewhere throwaway, and syntax-checks the playbooks against
# that installed copy rather than against this working tree.
#
# Nothing here connects to a host. What it proves is that galaxy.yml is valid, that the tarball
# installs, and that sre.server.baseline and the three roles it composes resolve by their fully
# qualified names - which is how consumers reach them, and the one thing a lint run over the working
# tree cannot tell you, because there every role also resolves by its bare directory name.
set -euo pipefail

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)

work_dir=$(mktemp --directory)
trap 'rm --recursive --force -- "$work_dir"' EXIT

ansible-galaxy collection build --output-path "$work_dir" -- "$repo_root"

# Pulls ansible.posix in from galaxy.yml's dependencies, so this needs network. Forced, because a copy
# already on this machine would be skipped here and then not found on the path below.
ansible-galaxy collection install --force-with-deps --collections-path "$work_dir/collections" -- "$work_dir"/sre-server-*.tar.gz

export ANSIBLE_COLLECTIONS_PATH="$work_dir/collections"

# Referenced by collection name, the way a consumer runs it, so a playbook that only resolves
# relative to the working tree fails here.
ansible-playbook --syntax-check --inventory "$repo_root/tests/inventory.ini" sre.server.baseline
ansible-playbook --syntax-check --inventory "$repo_root/tests/inventory.ini" sre.server.update
ansible-playbook --syntax-check --inventory "$repo_root/tests/inventory.ini" "$repo_root/tests/individual-roles.yml"

# The update has to be asked for: neither the baseline nor a playbook that has the role behind the
# never tag may reach it, and with its tag the whole role and nothing else runs.
roles_run() {
    local tasks
    tasks=$(ansible-playbook --list-tasks --inventory "$repo_root/tests/inventory.ini" "$@")
    sed --quiet --regexp-extended 's/^ +(sre\.server\.[a-z0-9]+) : .*/\1/p' <<< "$tasks" | sort | uniq --count | xargs
}
expect_roles() {
    local expected=$1 actual
    shift
    actual=$(roles_run "$@")
    [[ $actual =~ ^$expected$ ]] || { echo "Expected the roles $expected from $*, got: $actual" >&2; exit 1; }
}
provision='[0-9]+ sre.server.bootstrap [0-9]+ sre.server.firewall [0-9]+ sre.server.harden'
expect_roles "$provision" sre.server.baseline
expect_roles "$provision" "$repo_root/tests/update-never.yml"
expect_roles '5 sre.server.update' --tags update "$repo_root/tests/update-never.yml"

# The behaviour tests: the harden role's daemon.json tasks and the update role's report, applied to
# scratch files on this machine, through the installed collection like the checks above. No inventory,
# so they run against the implicit localhost with the controller's own Python.
export ANSIBLE_LOCALHOST_WARNING=false
ansible-playbook "$repo_root/tests/docker-daemon.yml"
ansible-playbook "$repo_root/tests/update-report.yml"
