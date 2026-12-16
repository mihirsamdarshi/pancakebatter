# Talos Patching

Machine configs are assembled by [topf](https://postfinance.github.io/topf/) from
`topf.yaml` plus the strategic merge patches in this directory.

<https://www.talos.dev/latest/talos-guides/configuration/patching/>

## Patch Directories

Patches merge in this order, alphabetically within each directory, with later
patches taking precedence:

- `all/`: applied to every node
- `control-plane/`: applied to control-plane nodes
- `worker/`: applied to worker nodes
- `node/${hostname}/`: applied to the node with the specified name

Files ending in `.yaml.tpl` are Go-templated per node; see the
[topf configuration model](https://postfinance.github.io/topf/main/configuration-model/)
for the available template variables.

## Upgrades

[tuppr](https://tuppr.home-operations.com/) upgrades Talos and Kubernetes from inside the cluster
(`kubernetes/apps/system-upgrade`). Renovate opens one PR that bumps `talosVersion` here and the
`TalosUpgrade` together (and one for `kubernetesVersion` and the `KubernetesUpgrade`). After the
merge, tuppr drains, upgrades and reboots one node at a time. These PRs never merge themselves.

- **Keep the versions equal.** `talosVersion` and `kubernetesVersion` here must match the upgrade
  objects. tuppr writes the new `installer.image` to each node; `just talos apply` with an older
  `talosVersion` sets it back, and with an older `kubernetesVersion` it downgrades Kubernetes.
- **Reverting a bump downgrades.** tuppr moves nodes to exactly the version in the object, also
  downward.
- **Watch talos-02's turn by hand** (`kubectl get talosupgrade cluster -w`). Prometheus and
  Alertmanager run only on talos-02, so nothing alerts while talos-02 is being upgraded.
- **A failed run** stays `Failed` and alerts. Fix the cause, then reset it:
  `kubectl annotate talosupgrade cluster tuppr.home-operations.com/reset="$(date)"` (or
  `kubernetesupgrade kubernetes`). A node cordoned for a failed upgrade stays cordoned until
  tuppr succeeds or you uncordon it.
- **Manual fallback** (`just talos upgrade`, `just talos upgrade-k8s`), only when tuppr is broken:
  first `kubectl annotate talosupgrade cluster tuppr.home-operations.com/suspend=true` (and the
  `kubernetesupgrade`), upgrade by hand, set the objects to the same versions, then remove the
  annotation and reset a `Failed` run. While suspended, tuppr's `TupprUpgradeBlocked` alert fires
  after 30 minutes.
- **Changing a node's schematic** (an extension on talos-01): tuppr never reinstalls a node that is
  already at the target, and it refuses a node whose running schematic differs from its stored
  install image. Suspend the `TalosUpgrade`, change `schematicId` in `topf.yaml`, run
  `just talos upgrade-node <node>`, then remove the suspend annotation.
- **Removing tuppr:** suspend both objects and delete them first (they carry tuppr finalizers),
  then remove the folder. Helm leaves the CRDs.
- `10-talos-api-access.yaml` in `control-plane/` gives tuppr's namespace the `os:admin` role on the
  Talos API. Talos stores that credential in the Secret `system-upgrade/tuppr-talosconfig`; any
  controller that may read Secrets cluster-wide can read it. Talos issues it for 6 hours at a time.
