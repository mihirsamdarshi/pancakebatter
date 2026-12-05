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
merge, tuppr upgrades one node at a time. These PRs never merge themselves.

- Keep `talosVersion` and `kubernetesVersion` equal to the versions in the upgrade objects. tuppr
  writes the new `installer.image` to each node; `just talos apply` with an older `talosVersion`
  sets it back.
- Do not run `just talos upgrade` or `just talos upgrade-k8s` while tuppr owns upgrades. They are
  the manual fallback when tuppr is broken.
- A failed run stays `Failed` until it is reset: fix the cause, then
  `kubectl -n system-upgrade annotate talosupgrade cluster tuppr.home-operations.com/reset=$(date +%s)`
  (or `kubernetesupgrade kubernetes`).
- `10-talos-api-access.yaml` in `control-plane/` gives tuppr's namespace the `os:admin` role on the
  Talos API.
