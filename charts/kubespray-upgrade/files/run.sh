#!/usr/bin/env bash
# In-cluster runner: rolling kubespray upgrade, strictly one node at a time.
# Safe to restart: finished nodes are detected by their kubelet version and
# skipped, so a replacement pod continues where the previous one stopped.
set -euo pipefail

: "${KUBE_VERSION:?}"
TARGET="v${KUBE_VERSION#v}"
DRY_RUN="${DRY_RUN:-0}"
PAUSE="${PAUSE:-30}"
TIMEOUT="${TIMEOUT:-600}"
WORK=/work
INV="$WORK/inventory"
NODE="python3 /scripts/node.py"
EXTRA=("$@")

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# Build the inventory directory: keys named group_vars__<group>.yml become
# group_vars/<group>.yml, everything else is copied as-is.
rm -rf "$INV"; mkdir -p "$INV/group_vars"
for file in /inventory-src/*; do
  name="$(basename "$file")"
  case "$name" in
    group_vars__*) cp -L "$file" "$INV/group_vars/${name#group_vars__}" ;;
    *)             cp -L "$file" "$INV/$name" ;;
  esac
done
INVENTORY="$INV/${INVENTORY_FILE:-hosts.yaml}"
[[ -f "$INVENTORY" ]] || die "inventory file $(basename "$INVENTORY") not found in the inventory Secret"

install -m 0600 "${SSH_KEY_FILE:?}" "$WORK/id_key"

cd "${KUBESPRAY_DIR:-/kubespray}"   # uses kubespray's ansible.cfg (fact cache, roles path)
[[ -f upgrade-cluster.yml ]] || die "no upgrade-cluster.yml in $PWD - is this a kubespray image?"

playbook() {
  local cmd=(ansible-playbook -i "$INVENTORY" -b -u "${SSH_USER:-root}" --private-key "$WORK/id_key" "$@" "${EXTRA[@]}")
  printf '+ %s\n' "${cmd[*]}"
  [[ "$DRY_RUN" == "1" ]] || "${cmd[@]}"
}
list_hosts() { ansible -i "$INVENTORY" "$1" --list-hosts 2>/dev/null | awk 'NR>1 {print $1}'; }
gate()       { [[ "$DRY_RUN" == "1" ]] || $NODE wait "$1" "$TARGET" "$TIMEOUT" || die "$1 failed its health check - fix the node, the Job retries by itself"; }

mapfile -t MASTERS < <(list_hosts 'kube_control_plane')
mapfile -t CONTROL < <(list_hosts 'kube_control_plane:etcd')
mapfile -t ALL_WORKERS < <(list_hosts 'kube_node:!kube_control_plane:!etcd')
[[ ${#MASTERS[@]} -gt 0 ]] || die "no hosts in kube_control_plane - check the inventory"

# The node this pod runs on goes last: draining it evicts this pod, and the
# replacement pod (on an already upgraded node) finishes it.
WORKERS=(); LAST=()
for node in "${ALL_WORKERS[@]}"; do
  if [[ "$node" == "${RUNNER_NODE:-}" ]]; then LAST=("$node"); else WORKERS+=("$node"); fi
done
WORKERS+=("${LAST[@]}")

log "Plan: upgrade to $TARGET$([[ "$DRY_RUN" == "1" ]] && echo '  (DRY RUN, nothing is changed)')"
echo "Control plane / etcd (one by one): ${CONTROL[*]}"
echo "Workers (one by one):              ${WORKERS[*]:-<none>}"
echo "Runner pod is on:                  ${RUNNER_NODE:-unknown}"
UNHEALTHY="$($NODE unhealthy | xargs)"
[[ -z "$UNHEALTHY" ]] || echo "WARN: not Ready at start: $UNHEALTHY"

log "Refreshing fact cache for all nodes"
playbook playbooks/facts.yml

CONTROL_DONE=1
for node in "${MASTERS[@]}"; do
  [[ "$($NODE version "$node")" == "$TARGET" ]] || CONTROL_DONE=0
done
if [[ "${SKIP_CONTROL_PLANE:-0}" == "1" ]]; then
  log "Control plane phase skipped (upgrade.skipControlPlane)"
elif [[ $CONTROL_DONE -eq 1 ]]; then
  log "Control plane already on $TARGET, skipping"
else
  log "Control plane + etcd, one node at a time"
  playbook upgrade-cluster.yml -e "kube_version=$KUBE_VERSION" -e serial=1 --limit 'kube_control_plane:etcd'
  for node in "${MASTERS[@]}"; do gate "$node"; done
fi

TOTAL=${#WORKERS[@]}; COUNT=0
for node in "${WORKERS[@]}"; do
  COUNT=$((COUNT + 1))
  if [[ "$($NODE version "$node")" == "$TARGET" ]]; then
    echo "Skip $node ($COUNT/$TOTAL): already on $TARGET"
    continue
  fi
  log "Worker $COUNT/$TOTAL: $node"
  playbook upgrade-cluster.yml -e "kube_version=$KUBE_VERSION" -e serial=1 --limit "$node"
  gate "$node"
  if [[ $COUNT -lt $TOTAL && "$DRY_RUN" != "1" ]]; then
    echo "Waiting ${PAUSE}s before the next node..."; sleep "$PAUSE"
  fi
done

log "Done"
