#!/usr/bin/env bash
# Rolling Kubernetes upgrade with kubespray, strictly one node at a time.
#
#   1. refresh the fact cache for all nodes        (playbooks/facts.yml)
#   2. control plane + etcd, one node at a time    (upgrade-cluster.yml, serial=1)
#   3. every worker in its own run (--limit), with a health gate after each
#
# Run it from the machine that holds your kubespray checkout and inventory.
# kubectl (with a working kubeconfig) is optional but enables the health gates
# and lets the script skip workers that are already on the target version.
#
# Example:
#   ./rolling-upgrade.sh -d ~/kubespray -i inventory/mycluster/hosts.yaml -k 1.33.5
#   ./rolling-upgrade.sh -d ~/kubespray -i inventory/mycluster/hosts.yaml -k 1.33.5 \
#       --confirm -- -e upgrade_node_pause_seconds=30

set -euo pipefail

KUBESPRAY_DIR="${KUBESPRAY_DIR:-$PWD}"
INVENTORY=""
KUBE_VERSION=""
CONFIRM=0
DRY_RUN=0
WORKERS_ONLY=0
FORCE=0
PAUSE=30       # seconds to wait between nodes
TIMEOUT=600    # seconds to wait for a node to become Ready
EXTRA=()

usage() {
  cat <<EOF
Usage: $0 -i <inventory> -k <kube_version> [options] [-- extra ansible-playbook args]

  -d, --kubespray-dir DIR   kubespray checkout (default: \$KUBESPRAY_DIR or cwd)
  -i, --inventory PATH      inventory file, relative to the kubespray dir or absolute
  -k, --kube-version VER    target version, in the format your kubespray release
                            expects (recent releases: 1.33.5, older ones: v1.29.5)
      --confirm             ask before every node
      --workers-only        skip the control plane phase (resume after a failure)
      --pause SECONDS       wait between nodes (default: $PAUSE)
      --timeout SECONDS     wait for node Ready (default: $TIMEOUT)
      --force               continue even if the cluster is not healthy at start
      --dry-run             print the commands, change nothing
  -h, --help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -d|--kubespray-dir) KUBESPRAY_DIR="$2"; shift 2 ;;
    -i|--inventory)     INVENTORY="$2"; shift 2 ;;
    -k|--kube-version)  KUBE_VERSION="$2"; shift 2 ;;
    --confirm)          CONFIRM=1; shift ;;
    --workers-only)     WORKERS_ONLY=1; shift ;;
    --pause)            PAUSE="$2"; shift 2 ;;
    --timeout)          TIMEOUT="$2"; shift 2 ;;
    --force)            FORCE=1; shift ;;
    --dry-run)          DRY_RUN=1; shift ;;
    -h|--help)          usage; exit 0 ;;
    --)                 shift; EXTRA=("$@"); break ;;
    *)                  echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

[[ -n "$INVENTORY" && -n "$KUBE_VERSION" ]] || { usage >&2; exit 2; }

cd "$KUBESPRAY_DIR"   # needed so kubespray's ansible.cfg (fact cache, roles path) is used
[[ -f upgrade-cluster.yml ]] || { echo "No upgrade-cluster.yml in $KUBESPRAY_DIR - not a kubespray checkout?" >&2; exit 1; }
[[ -e "$INVENTORY" ]]        || { echo "Inventory not found: $INVENTORY" >&2; exit 1; }

TARGET="v${KUBE_VERSION#v}"   # kubelet always reports with a leading v

log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33mWARN: %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

run() {
  printf '+ %s\n' "$*"
  [[ $DRY_RUN -eq 1 ]] || "$@"
}

list_hosts() {
  ansible -i "$INVENTORY" "$1" --list-hosts 2>/dev/null | awk 'NR>1 {print $1}'
}

ask() {
  [[ $CONFIRM -eq 1 && $DRY_RUN -eq 0 ]] || return 0
  local answer
  read -r -p "$1 [y/N] " answer
  [[ "$answer" =~ ^[yY] ]] || die "Stopped by user. Re-run with --workers-only to resume."
}

HAVE_KUBECTL=0
if command -v kubectl >/dev/null 2>&1 && kubectl get nodes >/dev/null 2>&1; then
  HAVE_KUBECTL=1
else
  warn "kubectl not usable from here - health gates and already-upgraded checks are skipped."
fi

node_version() {
  kubectl get node "$1" -o jsonpath='{.status.nodeInfo.kubeletVersion}' 2>/dev/null || true
}

# Wait until the node is Ready, schedulable and on the target version.
gate() {
  local node="$1" version
  [[ $HAVE_KUBECTL -eq 1 && $DRY_RUN -eq 0 ]] || return 0
  if ! kubectl get node "$node" >/dev/null 2>&1; then
    warn "$node is not a node name in the cluster (inventory name differs?) - no health check."
    return 0
  fi
  kubectl wait --for=condition=Ready "node/$node" --timeout="${TIMEOUT}s" \
    || die "$node did not become Ready within ${TIMEOUT}s. Fix it, then re-run with --workers-only."
  if [[ "$(kubectl get node "$node" -o jsonpath='{.spec.unschedulable}')" == "true" ]]; then
    die "$node is still cordoned. Check it, 'kubectl uncordon $node', then re-run with --workers-only."
  fi
  version="$(node_version "$node")"
  [[ "$version" == "$TARGET" ]] || die "$node reports $version, expected $TARGET."
  echo "OK: $node is Ready on $version"
}

playbook() {
  run ansible-playbook -i "$INVENTORY" -b "$@" "${EXTRA[@]}"
}

mapfile -t CONTROL < <(list_hosts 'kube_control_plane:etcd')
mapfile -t WORKERS < <(list_hosts 'kube_node:!kube_control_plane:!etcd')
[[ ${#CONTROL[@]} -gt 0 ]] || die "No hosts in kube_control_plane/etcd - check the inventory."

log "Plan: upgrade to $TARGET"
echo "Control plane / etcd (one by one): ${CONTROL[*]}"
echo "Workers (one by one):              ${WORKERS[*]:-<none>}"

if [[ $HAVE_KUBECTL -eq 1 ]]; then
  kubectl get nodes -o wide
  NOT_READY="$(kubectl get nodes --no-headers | awk '$2 !~ /^Ready$/ {print $1" ("$2")"}')"
  if [[ -n "$NOT_READY" ]]; then
    if [[ $FORCE -eq 1 ]]; then
      warn "Unhealthy nodes: $NOT_READY"
    else
      die "Cluster not healthy before start: $NOT_READY (use --force to continue anyway)"
    fi
  fi
fi
ask "Start the upgrade?"

log "Refreshing fact cache for all nodes"
playbook playbooks/facts.yml

if [[ $WORKERS_ONLY -eq 0 ]]; then
  log "Control plane + etcd, one node at a time"
  playbook upgrade-cluster.yml -e "kube_version=$KUBE_VERSION" -e serial=1 \
    --limit 'kube_control_plane:etcd'
  for node in "${CONTROL[@]}"; do gate "$node"; done
fi

TOTAL=${#WORKERS[@]}
COUNT=0
for node in "${WORKERS[@]}"; do
  COUNT=$((COUNT + 1))
  if [[ $HAVE_KUBECTL -eq 1 && "$(node_version "$node")" == "$TARGET" ]]; then
    echo "Skip $node ($COUNT/$TOTAL): already on $TARGET"
    continue
  fi
  log "Worker $COUNT/$TOTAL: $node"
  ask "Upgrade $node now?"
  playbook upgrade-cluster.yml -e "kube_version=$KUBE_VERSION" -e serial=1 --limit "$node"
  gate "$node"
  if [[ $COUNT -lt $TOTAL && $DRY_RUN -eq 0 ]]; then
    echo "Waiting ${PAUSE}s before the next node..."
    sleep "$PAUSE"
  fi
done

log "Done"
[[ $HAVE_KUBECTL -eq 1 ]] && kubectl get nodes -o wide
exit 0
