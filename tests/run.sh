#!/usr/bin/env bash
# Builds the collection, installs it somewhere throwaway, and syntax-checks the playbooks against
# that installed copy rather than against this working tree.
#
# Nothing here connects to a real host. What it proves first is that galaxy.yml is valid, that the tarball
# installs, and that sre.server.baseline and the three roles it composes resolve by their fully
# qualified names - which is how consumers reach them, and the one thing a lint run over the working
# tree cannot tell you, because there every role also resolves by its bare directory name.
set -euo pipefail

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)

work_dir=$(mktemp --directory)
trap 'rm --recursive --force -- "$work_dir"' EXIT

ansible-galaxy collection build --output-path "$work_dir" -- "$repo_root"

# Pulls ansible.posix in from galaxy.yml's dependencies, so this needs network.
ansible-galaxy collection install --collections-path "$work_dir/collections" -- "$work_dir"/sre-server-*.tar.gz

export ANSIBLE_COLLECTIONS_PATH="$work_dir/collections"

# Referenced by collection name, the way a consumer runs it, so a playbook that only resolves
# relative to the working tree fails here.
ansible-playbook --syntax-check --inventory "$repo_root/tests/inventory.ini" sre.server.baseline
ansible-playbook --syntax-check --inventory "$repo_root/tests/inventory.ini" "$repo_root/tests/individual-roles.yml"

# Applies the harden role's daemon.json tasks to a scratch file on this
# machine, through the installed collection like the checks above. No inventory, so it runs against
# the implicit localhost with the controller's own Python.
ANSIBLE_LOCALHOST_WARNING=false ansible-playbook "$repo_root/tests/docker-daemon.yml"

"$repo_root/tests/ingress-filter.sh" "$ANSIBLE_COLLECTIONS_PATH"
