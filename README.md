# kubespray-upgrade

Rolling Kubernetes upgrade for clusters deployed with
[kubespray](https://github.com/kubernetes-sigs/kubespray) - every control plane
node and every worker **one at a time**, with a health check after each node.

Two ways to run it:

| | What | Where it runs |
|---|---|---|
| Helm chart | `charts/kubespray-upgrade` | as a Job inside the cluster that is being upgraded |
| Script | `scripts/rolling-upgrade.sh` | on any machine with a kubespray checkout |

Both do the same thing:

1. refresh the fact cache for all nodes (`playbooks/facts.yml`)
2. upgrade control plane + etcd with `upgrade-cluster.yml -e serial=1`
3. upgrade each worker in its own run (`--limit <node>`): kubespray cordons,
   drains, upgrades and uncordons it
4. after each node, wait until it is Ready, uncordoned and reports the target
   version - otherwise stop

Nodes that already run the target version are skipped, so a stopped run can
simply be started again.

## Before you start

- **One kubespray minor release at a time.** Kubespray does not support
  skipping release tags (v2.27 -> v2.29). Upgrade tag by tag, with a Kubernetes
  version each tag supports.
- **Use the inventory and group_vars the cluster was deployed with.** Settings
  that are missing fall back to kubespray defaults during the upgrade.
- `kube_version` format follows the kubespray release: recent releases use
  `1.33.5`, older ones `v1.29.5`.

## Helm chart

The chart is published in two places:

```bash
# OCI registry
helm show chart oci://ghcr.io/jwklijnsma/charts/kubespray-upgrade

# Helm repository
helm repo add kubespray-upgrade https://jwklijnsma.github.io/kubespray-upgrade
helm repo update
```

Install it (shown with the Helm repository; for OCI replace
`kubespray-upgrade/kubespray-upgrade` with
`oci://ghcr.io/jwklijnsma/charts/kubespray-upgrade`):

```bash
kubectl create namespace kubespray-upgrade
kubectl -n kubespray-upgrade create secret generic kubespray-ssh \
  --from-file=ssh-privatekey=$HOME/.ssh/id_ed25519

# 1. dry run (default): prints the plan and the ansible commands
helm install upgrade kubespray-upgrade/kubespray-upgrade -n kubespray-upgrade -f my-values.yaml
kubectl -n kubespray-upgrade logs -f -l app.kubernetes.io/instance=upgrade

# 2. the real upgrade
helm upgrade upgrade kubespray-upgrade/kubespray-upgrade -n kubespray-upgrade -f my-values.yaml \
  --set upgrade.dryRun=false
```

A new chart version is released automatically when `version` in
`charts/kubespray-upgrade/Chart.yaml` is bumped on `main`.

See [`examples/values.yaml`](examples/values.yaml) for a complete values file.

| Value | Default | |
|---|---|---|
| `image.tag` | required | kubespray release tag that performs the upgrade |
| `upgrade.kubeVersion` | required | target Kubernetes version |
| `upgrade.dryRun` | `true` | print only, change nothing |
| `upgrade.pauseSeconds` | `30` | wait between two nodes |
| `upgrade.nodeTimeoutSeconds` | `600` | wait for a node to be healthy |
| `upgrade.skipControlPlane` | `false` | workers only |
| `upgrade.extraArgs` | `[]` | extra `ansible-playbook` arguments |
| `inventory.hosts` | `{}` | inventory in Ansible YAML format |
| `inventory.groupVars` | `{}` | `group_vars/<group>.yml` per group |
| `inventory.existingSecret` | `""` | bring your own inventory Secret |
| `ssh.existingSecret` | required | Secret with the SSH private key |
| `ssh.user` | `root` | SSH user (sudo is used via `-b`) |

### How the in-cluster run survives its own upgrade

The Job's pod runs on a node that is upgraded too. That node is done **last**.
Draining it evicts the pod; the eviction is not counted as a failure
(`podFailurePolicy`), the Job starts a new pod on an already upgraded node, and
that pod skips everything that is finished and completes the last node.

Changing any value creates a new Job (the Job name carries a hash of the
values), because Jobs are immutable.

The chart's service account can only `get`/`list` nodes. All changes are made
by kubespray over SSH.

## Script

```bash
./scripts/rolling-upgrade.sh -d ~/kubespray -i inventory/mycluster/hosts.yaml -k 1.33.5 --dry-run
./scripts/rolling-upgrade.sh -d ~/kubespray -i inventory/mycluster/hosts.yaml -k 1.33.5 --confirm
```

`./scripts/rolling-upgrade.sh --help` lists all options. With a working
`kubectl` on the same machine the script runs the health checks and skips nodes
that are already upgraded.
