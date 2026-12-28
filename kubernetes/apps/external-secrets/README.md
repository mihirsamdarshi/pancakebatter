# External Secrets

External Secrets Operator (ESO) copies values from 1Password into Kubernetes
Secrets. The cluster's Secrets are moving here from SOPS; `migration.yaml`
lists the ones still to move.

## Stores and vaults

| ClusterSecretStore | 1Password vault | Service account (read-only) | Namespaces                    | Flux Kustomization             |
| ------------------ | --------------- | --------------------------- | ----------------------------- | ------------------------------ |
| `homelab`          | Homelab         | ESO Homelab                 | platform and media namespaces | `external-secrets-stores`      |
| `homelab-apps`     | Homelab Apps    | ESO Homelab Apps            | personal-app namespaces       | `external-secrets-stores-apps` |

- A store can read every item in its vault. Any namespace that the store
  allows can read all of them, through an ExternalSecret merged from Git. Put
  an item only in the vault of the namespaces that need it. Add a namespace to
  a store only in a reviewed PR.
- Each store has its own Flux Kustomization (`wait: true`), so a broken token
  of one never blocks the apps that wait for the other.
- Each service account token is the one Secret that stays in SOPS here
  (`stores/app/` and `stores-apps/app/`). Its item lives in the Private vault,
  which the service accounts cannot read. Regenerate the file with
  `just external-secrets token-secret` (store `homelab`) or
  `just external-secrets token-secret homelab-apps`.
- Also in SOPS for good: `cluster-secrets` (Flux substitutes it before ESO can
  run), the age key, the Talos secrets and the Terraform `.sops.env` files.

## Items

- One 1Password item per Kubernetes Secret. The item title is the Secret's
  name, unless that name says little on its own (`cloudflared-token`); then
  `migration.yaml` gives a longer title. Titles are unique within a vault.
- One concealed field per Secret key, labelled with the key
  (`RADARR__AUTH__APIKEY`, `credentials.json`). The ExternalSecret reads it as
  `remoteRef.key: <item>/<field>`.
- Edit values in 1Password, never in Git.

## ExternalSecrets

- Same name as the Secret it writes. Kind `ClusterSecretStore`.
- `creationPolicy: CreateOrMerge` for a Secret taken over from SOPS (ESO 3.0
  "ownership-deletion-policy" guide). It writes the existing Secret without
  setting an ownerReference, so deleting the ExternalSecret (or reverting the
  PR that added it) never deletes the Secret, and it re-creates a deleted
  Secret at once, for every refresh policy. With `Owner`, Kubernetes would
  delete the Secret with the ExternalSecret, and Flux would bring the SOPS copy
  back only at its next sync; `Orphan` would not re-create a deleted Secret
  under `CreatedOnce`.
- `refreshPolicy: CreatedOnce` for a value an app stores itself or that other
  apps copy (the *arr API keys, the restic password, the Flux webhook token):
  a later edit in 1Password must not reach the Secret by itself. To push a new
  value on purpose, delete the Secret: ESO writes it again from 1Password.
  Everything else is `Periodic` with `refreshInterval: 24h`.
- Keep the Secret's type and labels through `target.template` (for example
  `type: kubernetes.io/dockerconfigjson`, `reconcile.fluxcd.io/watch: Enabled`).
- The Flux Kustomization that applies an ExternalSecret depends on its
  store's Kustomization (namespace `external-secrets`):
  `external-secrets-stores` or `external-secrets-stores-apps`. Never
  put an ExternalSecret in a Kustomization that ESO itself waits for
  (`cilium`, `kube-prometheus-stack`, `local-path-provisioner`,
  `external-secrets`): at a rebuild neither would ever become Ready. Such a
  Secret gets its own small Kustomization.

## Request budget

1Password allows 1,000 service-account requests a day for the whole account
(all service accounts together, including the workspace VM's). One refresh
costs about two requests. A failed ExternalSecret retries every few minutes
and spends the budget until it is fixed, so merge an ExternalSecret only after
its item exists. Never use a refresh interval shorter than 24h without a
reason. `op service-account ratelimit` shows the use.

## Alerts

`ExternalSecretNotReady` fires when a refresh fails for 15 minutes (a revoked
token, a renamed item or field). `ClusterSecretStoreNotReady` fires when a
store's settings or its token Secret are broken. The 1Password SDK provider
never calls 1Password to validate a store, so a revoked token shows up only at
the next Periodic refresh.

## Rotating a value

1. Change the field in 1Password.
2. Refresh now instead of within 24h:
   `kubectl -n <ns> annotate externalsecret <name> force-sync="$(date +%s)" --overwrite`.
   A `CreatedOnce` Secret ignores this; see the comment in its manifest.
3. Restart the pods that read the value as an environment variable. Mounted
   files update by themselves within about a minute.

## Moving a SOPS Secret

Each Secret keeps its name, so no workload changes and no pod restarts.

1. **Seed** (owner, once for all): `just external-secrets seed` copies each
   SOPS Secret in `migration.yaml` into its 1Password item and reads every
   field back. It prints MATCH or DIFF per field, never a value, and never
   overwrites an item that exists. Needs `sops` with the age key and `op`
   signed in to an account that can write both vaults. `seed <namespace>`
   does one namespace.
2. **Check copy**: a PR adds an ExternalSecret `<name>-1p` that writes a
   second Secret `<name>-1p` from 1Password, and the annotation
   `kustomize.toolkit.fluxcd.io/prune: disabled` on the SOPS Secret.
3. **Gate** (owner): `just external-secrets gate` compares each live Secret
   with its `-1p` copy and prints MATCH, DIFF or PENDING per Secret. Only
   MATCH may move on. `gate yes <PR>` waits until no copy is PENDING and posts
   the result (Secret names and verdicts only) as a comment on that PR.
4. **Switch**: a PR deletes the SOPS file and the `-1p` ExternalSecret, and
   adds the ExternalSecret `<name>` (CreateOrMerge). Flux leaves the Secret in
   place because of the annotation; ESO takes it over and writes the same
   values.
   Record in the PR the last commit that still holds the SOPS file.
5. Remove the entry from `migration.yaml`.

Rollback of a switch: revert the PR. Flux applies the SOPS file again and the
ExternalSecret goes away; the Secret stays throughout.
