# volsync component

Nightly restic backup of one app's config PVC to the TrueNAS share
`192.168.10.75:/mnt/nasty/Backups/volsync`, one repository directory per app.
The operator is in `kubernetes/apps/volsync-system`. Apps with SQLite databases
also use `kubernetes/components/sqlite-export`, which writes a consistent copy of
each database shortly before the backup.

The volsync component adds, per app: a `ReplicationSource`, the NFS PV and PVC
that the mover mounts at `/mnt/repo`, and the restic Secret (SOPS; one password
shared by all repositories, and `RESTIC_REPOSITORY=/mnt/repo/<app>`).

What it protects against: loss of a node's disk or VM, a corrupted or deleted
config. It does not protect against losing the host or TrueNAS, because the NAS
VM runs on the same machine as the cluster. Offsite copies are a later decision.

## Add an app

1. In the app's `kustomization.yaml`, add the components (adjust the number of
   `../`; leave out `sqlite-export` for an app without SQLite databases):

    ```yaml
    components:
        - ../../../../components/volsync
        - ../../../../components/sqlite-export
    ```

2. In the app's Flux `ks.yaml`, wait for the operator and set the variables:

    ```yaml
    spec:
        dependsOn:
            - name: volsync
              namespace: volsync-system
        postBuild:
            substitute:
                APP: sonarr
                VOLSYNC_CLAIM: sonarr-config
                VOLSYNC_NAMESPACE: media
                VOLSYNC_SCHEDULE: "30 10 * * *"
                APP_UID: "568" # only if the app does not run as 568
                APP_GID: "568"
                SQLITE_DBS: config/sonarr.db # paths in the volume, space separated, globs allowed
                SQLITE_SCHEDULE: "20 10 * * *"
    ```

3. Back up the config volume only. Leave out anything a restart regenerates
   (caches, artwork, transcodes).

4. VolSync takes the first backup as soon as the ReplicationSource appears; it
   does not wait for the slot. For an app without SQLite that is all. For a
   SQLite app, that first snapshot runs before any export exists, so after the
   merge run the export and take a second backup by hand. A `manual` trigger
   takes precedence over the schedule, so clear it afterwards:

    ```sh
    kubectl -n <ns> create job --from=cronjob/<app>-sqlite-export <app>-sqlite-export-first
    kubectl -n <ns> wait --for=condition=complete job/<app>-sqlite-export-first --timeout=5m
    kubectl -n <ns> patch replicationsource <app> --type merge -p '{"spec":{"trigger":{"manual":"first-run"}}}'
    kubectl -n <ns> get replicationsource <app> -w   # until status.lastManualSync is first-run
    kubectl -n <ns> patch replicationsource <app> --type merge -p '{"spec":{"trigger":{"manual":null}}}'
    kubectl -n <ns> delete job <app>-sqlite-export-first
    ```

| Variable            | Component     | Meaning                                                                        |
| ------------------- | ------------- | ------------------------------------------------------------------------------ |
| `APP`               | both          | Names the ReplicationSource, Secret, PV/PVC, CronJob and repository directory  |
| `VOLSYNC_CLAIM`     | both          | The PVC to back up and to export from                                          |
| `VOLSYNC_NAMESPACE` | volsync       | The app's namespace (the PV's `claimRef`)                                      |
| `VOLSYNC_SCHEDULE`  | volsync       | Optional, UTC cron, default `0 10 * * *`                                       |
| `SQLITE_DBS`        | sqlite-export | Required: the databases, relative to the volume root                           |
| `SQLITE_SCHEDULE`   | sqlite-export | Optional, UTC cron, default `50 9 * * *` (ten minutes before the default slot) |
| `SQLITE_METHOD`     | sqlite-export | Optional, `backup` (default) or `vacuum`, for a large, busy database (below)   |
| `APP_UID`/`APP_GID` | both          | The app's user and group, default 568 (see below)                              |

Both the export and the mover run as the app's user and group. The export needs
that to write the database's `-shm` file; the mover needs it so that a restore
can replace the app's files, because restic cannot change ownership without
root. The mover also gets the extra group 568 (TrueNAS `apps`), which owns the
repository share. Direct mode needs no snapshots, but the app keeps running
during the backup: see SQLite below.

### Schedule slots

UTC: 10:00 is 03:00 Pacific in summer and 02:00 in winter. Give each app its own
slot, 15 minutes apart, so movers never overlap on a node, and run its export
ten minutes before.

| App                    | Export (UTC)   | Backup (UTC)          |
| ---------------------- | -------------- | --------------------- |
| jellyfin               | 09:50          | 10:00                 |
| quilt-planner          | 10:05          | 10:15                 |
| next apps              | 10:20, 10:35   | 10:30, 10:45, 11:00 … |
| hello (platform entry) | 12:05          | 12:15                 |
| deal-watch (draft)     | 12:20          | 12:30                 |
| scratch (throwaway)    | 12:35          | 12:45                 |
| reports                | none           | 13:00                 |
| job-tracker            | 13:05          | 13:15                 |
| fantasy                | 13:20          | 13:30                 |
| atuin-linux            | 13:35          | 13:45                 |
| atuin-mac              | 13:50          | 14:00                 |
| home-assistant         | 14:05          | 14:15                 |
| next platform apps     | 14:20, 14:35 … | 14:30, 14:45 …        |

## SQLite

Direct mode reads the live files. A SQLite database in WAL mode is three files
(`db`, `db-wal`, `db-shm`) that must agree; a write between restic reading the
first and the last can produce a copy that does not open cleanly, and restic
cannot tell. So every app with SQLite databases uses the `sqlite-export`
component (Jellyfin: `data/jellyfin.db`; Quilt: `quilt.db`).

Its CronJob runs shortly before the backup, on the node of the volume (the
scheduler only places a pod that uses a bound local PV on the PV's node). For
each database it writes a copy with SQLite's online backup, which is safe while
the app writes, to `.sqlite-export/<path>` on the same volume, then switches the
copy out of WAL mode, checks it (`PRAGMA integrity_check` and at least one schema
entry) and only then renames it over the previous export. A failed database keeps
yesterday's export; the other databases are still exported, and the Job fails.
The backup then captures the whole volume, exports included.

The online backup starts over each time the app writes, so on a large database
under constant writes it never finishes. Set `SQLITE_METHOD: vacuum` for such an
app (Home Assistant does): `VACUUM INTO` copies from one consistent read. It may
renumber the rowids of a table that has no `INTEGER PRIMARY KEY`, so check the
app's schema first.

Restore databases from the exports, never from the live `db`, `db-wal` and
`db-shm`, which restic may have copied at different moments.

## Restore

There are no CSI snapshots, so a restore writes straight into the existing PVC
and the app must be stopped first. Replace `<app>`, `<ns>`, `<pvc>` and `<node>`,
and `<uid>`/`<gid>` with the app's `APP_UID`/`APP_GID` (568 unless the app's
`ks.yaml` sets them; Quilt: 1000). The restic password is only in the SOPS file
`secret.sops.yaml` today (it is not yet in 1Password)
(`sops decrypt --extract '["stringData"]["RESTIC_PASSWORD"]' kubernetes/components/volsync/secret.sops.yaml`).

1. Stop the app, and stop Flux and the nightly runs from undoing or racing it.
   Suspend the Flux Kustomization(s) that own the app and its ReplicationSource
   (for Jellyfin that is one, `jellyfin`; Quilt has two, see below). The export
   CronJob must not run either: it would overwrite the good copies.

    ```sh
    flux suspend kustomization <ks> -n <ns>
    flux suspend helmrelease <app> -n <ns>            # HelmRelease apps only
    kubectl -n <ns> patch replicationsource <app> --type merge -p '{"spec":{"paused":true}}'
    kubectl -n <ns> patch cronjob <app>-sqlite-export -p '{"spec":{"suspend":true}}'   # SQLite apps
    kubectl -n <ns> scale deploy/<app> --replicas=0
    kubectl -n <ns> get pods                          # wait until the app's pod is gone
    ```

    **Quilt:** run this block instead of the one above. Quilt has two
    Kustomizations, in two namespaces. `app-quilt-planner` owns the Deployment
    and `quilt-data`. `quilt-planner-backup` owns the ReplicationSource and the
    export CronJob. Suspending a Kustomization does not stop the
    ReplicationSource or the CronJob from running on their schedules, so pause
    both as well.

    ```sh
    flux suspend kustomization app-quilt-planner -n flux-system
    flux suspend kustomization quilt-planner-backup -n quilt-planner
    kubectl -n quilt-planner patch replicationsource quilt-planner --type merge -p '{"spec":{"paused":true}}'
    kubectl -n quilt-planner patch cronjob quilt-planner-sqlite-export -p '{"spec":{"suspend":true}}'
    kubectl -n quilt-planner scale deploy/quilt-planner --replicas=0
    kubectl -n quilt-planner get pods             # wait until the app's pod is gone
    ```

    `flux suspend` prints an error but still exits 0 when the name or namespace is
    wrong, so check both. SUSPENDED must say True:

    ```sh
    flux get kustomization app-quilt-planner -n flux-system
    flux get kustomization quilt-planner-backup -n quilt-planner
    ```

    Run the two checks again just before you apply the ReplicationDestination in
    step 2. If either says False, stop, scale the app to 0 again, and find out why
    before you restore.

    Also check that the ReplicationSource is paused and the CronJob is
    suspended. Both commands must print `true`:

    ```sh
    kubectl -n quilt-planner get replicationsource quilt-planner -o jsonpath='{.spec.paused}{"\n"}'
    kubectl -n quilt-planner get cronjob quilt-planner-sqlite-export -o jsonpath='{.spec.suspend}{"\n"}'
    ```

    Leave Quilt's other two Kustomizations running. `quilt-planner-bootstrap`
    holds the StorageClass `quilt-local-retain` (and, until its removal lands,
    the old registry Secret). `network/quilt-planner-internal` holds the LAN
    route. The restore touches neither.

    Suspend the Kustomizations with `flux suspend`, not `kubectl patch`. The
    ResourceSet `apps` renders
    `app-quilt-planner` and applies it again from time to time. Each time,
    flux-operator undoes fields that kubectl, Helm or kustomize-controller
    wrote, but not fields that the flux CLI wrote (field manager `flux`). So a
    `flux suspend` stays and a `kubectl patch` does not. This comes from the
    flux-operator v0.61.0 source and the field manager names on the cluster
    (checked Nov 8, 2026). Suspending and then letting the ResourceSet apply
    again has not been tested on the cluster.

    You do not need to suspend the ResourceSet `apps` or the entry (the
    ResourceSetInputProvider `app-quilt-planner`). That would not stop
    kustomize-controller from applying the Deployment, and the ResourceSet
    serves every platform app. If a new image comes out during the restore, the
    app starts on it when you resume. If you need a specific image, pin it in
    the entry before you resume (see the app's deployment guide, "Rollback").

    Do not use the annotation `fluxcd.controlplane.io/reconcile=disabled` on
    `app-quilt-planner`: `flux suspend` alone keeps the app stopped. If you find
    it set, remove it before step 4's `flux resume`
    (`kubectl -n flux-system annotate kustomization app-quilt-planner fluxcd.controlplane.io/reconcile-`),
    or Quilt stops getting releases without any error.

2. Restore into the existing PVC. `enableFileDeletion` makes the volume match the
   snapshot exactly, so files created after it are removed. Apply this by hand;
   it is deliberately not in Git, because a ReplicationDestination in Git would
   overwrite live data whenever it is applied, including on a fresh cluster.

    ```yaml
    apiVersion: volsync.backube/v1alpha1
    kind: ReplicationDestination
    metadata:
        name: <app>-restore
        namespace: <ns>
    spec:
        trigger:
            manual: restore-1 # change the value to run again
        restic:
            repository: <app>-volsync
            copyMethod: Direct
            destinationPVC: <pvc>
            enableFileDeletion: true
            # restoreAsOf: "2026-10-26T10:00:00Z"   # the newest snapshot at or before this time
            # previous: 1                           # or: skip this many newer snapshots
            cacheCapacity: 512Mi
            cacheStorageClassName: local-path
            # <node> is where the app must run. With an existing PVC that is the
            # PV's node; with a recreated one (node lost) the new PV is created on
            # whichever node the mover reaches first, so name the right one.
            moverAffinity:
                nodeAffinity:
                    requiredDuringSchedulingIgnoredDuringExecution:
                        nodeSelectorTerms:
                            - matchExpressions:
                                  - key: kubernetes.io/hostname
                                    operator: In
                                    values:
                                        - <node>
            moverSecurityContext:
                runAsNonRoot: true
                runAsUser: <uid>
                runAsGroup: <gid>
                fsGroup: <gid>
                supplementalGroups:
                    - 568
                fsGroupChangePolicy: OnRootMismatch
                seccompProfile:
                    type: RuntimeDefault
            moverVolumes:
                - mountPath: repo
                  volumeSource:
                      persistentVolumeClaim:
                          claimName: <app>-volsync-repo
    ```

    With neither `restoreAsOf` nor `previous` it restores the newest snapshot.
    Wait for `.status.latestMoverStatus.result` to be `Successful`, read the log
    (`kubectl -n <ns> logs job/volsync-dst-<app>-restore`), then delete the
    ReplicationDestination.

3. **SQLite apps: put the exported databases in place and check them.** The files
   restored in step 2 include the live databases as restic copied them, which
   may be torn. Apply this Job by hand (the image is the one in the
   `sqlite-export` CronJob), wait for it to complete, read its log and delete it.
   It first checks every export with `PRAGMA integrity_check`, and changes nothing
   if one fails. Then, for each database, it copies the export over the live file,
   removes the stale `-wal` and `-shm`, and runs `PRAGMA integrity_check` on the
   restored database.

    ```yaml
    apiVersion: batch/v1
    kind: Job
    metadata:
        name: <app>-sqlite-restore
        namespace: <ns>
    spec:
        backoffLimit: 0
        template:
            spec:
                restartPolicy: Never
                securityContext:
                    runAsNonRoot: true
                    runAsUser: <uid>
                    runAsGroup: <gid>
                    fsGroup: <gid>
                    seccompProfile:
                        type: RuntimeDefault
                containers:
                    - name: restore
                      image: <the image in the sqlite-export CronJob>
                      command: ["/bin/sh", "-ec"]
                      args:
                          - |
                              cd /data
                              # Absolute paths: sqlite3 3.55 reads a first
                              # argument that starts with "." as a dot-command.
                              list=$(find /data/.sqlite-export -type f ! -name '*.tmp*')
                              test -n "$list"
                              for exp in $list; do
                                test "$(sqlite3 "$exp" 'PRAGMA integrity_check;')" = ok
                              done
                              for exp in $list; do
                                db=/data/${exp#/data/.sqlite-export/}
                                cp "$exp" "$db.restoring"
                                mv -f "$db.restoring" "$db"
                                rm -f "$db-wal" "$db-shm"
                                test "$(sqlite3 "$db" 'PRAGMA integrity_check;')" = ok
                                echo "restored $db"
                              done
                      env:
                          - name: SQLITE_TMPDIR
                            value: /tmp
                      securityContext:
                          allowPrivilegeEscalation: false
                          readOnlyRootFilesystem: true
                          capabilities:
                              drop:
                                  - ALL
                      volumeMounts:
                          - name: data
                            mountPath: /data
                          - name: tmp
                            mountPath: /tmp
                volumes:
                    - name: data
                      persistentVolumeClaim:
                          claimName: <pvc>
                    - name: tmp
                      emptyDir: {}
    ```

    If the Job fails, the export it names is damaged. Do not start the app: repeat
    step 2 with `previous: 1` (or a `restoreAsOf` before the damage), which
    brings back an older volume with that day's exports, then repeat this step.
    When only a database is damaged and the rest of the volume is fine, skip
    step 2: run this Job on its own with the app stopped.

    **Quilt:** Quilt's restic repository directory is owned by 1000:1000 with
    mode 0700, so `restic check` and any restore run as uid 1000. After a
    VolSync restore, a version bump is required before the app starts again.
    With the app still stopped, raise the version of every quilt
    (`UPDATE quilts SET version = max(version + 1, <now in ms>)`), so devices
    accept the restored quilts instead of making conflicted copies. The exact
    command for this after a VolSync restore is not written or rehearsed yet.
    See the app repo's `quilt-planner/docs/deployment.md`, section "Backup and
    restore" (`#backup-and-restore`). Do not use that file's pre-v4 restore
    script (under "Rolling back past a database migration") for this: it only
    accepts a schema-3 copy, so it refuses a VolSync restore.

    Until that command exists, do not start the app after a restore. Leave it
    stopped at this point and ask the owner. Starting it without the bump makes
    devices create conflicted copies of the restored quilts.

    A restore drill on Nov 8, 2026 restored a snapshot into a throw-away PVC and
    checked it with a read-only pod: the database export was intact and every
    photo it named was present. That proved the backup can be restored. Not yet
    rehearsed for Quilt: the restore into the live `quilt-data` (step 2), the
    SQLite restore Job (step 3), the suspend and resume of `app-quilt-planner`
    (steps 1 and 4), and the version bump.

4. Start the app again:

    ```sh
    kubectl -n <ns> patch replicationsource <app> --type merge -p '{"spec":{"paused":false}}'
    kubectl -n <ns> patch cronjob <app>-sqlite-export -p '{"spec":{"suspend":false}}'   # SQLite apps
    flux resume helmrelease <app> -n <ns>
    flux resume kustomization <ks> -n <ns>
    kubectl -n <ns> scale deploy/<app> --replicas=1
    ```

    Set both by hand: a HelmRelease without drift detection (Jellyfin) does not
    put the replica count back, and a suspended export creates no Job, so nothing
    would alert while the exports go stale.

    **Quilt:** run this block instead of the one above. If you find the
    annotation `fluxcd.controlplane.io/reconcile=disabled` on `app-quilt-planner`
    (see step 1), remove it first:
    `kubectl -n flux-system annotate kustomization app-quilt-planner fluxcd.controlplane.io/reconcile-`.
    Resuming `app-quilt-planner` also sets the replicas back to 1.

    ```sh
    kubectl -n quilt-planner patch replicationsource quilt-planner --type merge -p '{"spec":{"paused":false}}'
    kubectl -n quilt-planner patch cronjob quilt-planner-sqlite-export -p '{"spec":{"suspend":false}}'
    flux resume kustomization quilt-planner-backup -n quilt-planner
    flux resume kustomization app-quilt-planner -n flux-system
    ```

    Check that both now say SUSPENDED False and READY True (the same two
    `flux get` commands). Check the ReplicationSource and the CronJob with the
    same two `kubectl get` commands as in step 1: neither may print `true`.

### If the node is lost

The PV is node-local, so the PVC is stuck on the dead node. The data is only in
the repository. With the app stopped and Flux suspended (step 1), recreate the
PVC by hand instead of letting the app's owner do it: a running owner would
start the app on an empty volume.

1. Save the PVC without its binding, keeping its labels and owner annotations
   so that Flux or Helm adopt it again:

    ```sh
    kubectl -n <ns> get pvc <pvc> -o yaml | yq 'del(.status, .spec.volumeName,
        .metadata.uid, .metadata.resourceVersion, .metadata.creationTimestamp,
        .metadata.finalizers, .metadata.annotations["volume.kubernetes.io/selected-node"],
        .metadata.annotations["pv.kubernetes.io/bind-completed"],
        .metadata.annotations["pv.kubernetes.io/bound-by-controller"])' > pvc.yaml
    ```

2. Delete the PVC and its Retain PV, then `kubectl apply -f pvc.yaml`. The new
   PVC waits for its first consumer.
3. Run step 2 with `moverAffinity` set to the node where the app must run
   (Jellyfin: talos-01, for the GPU). The mover is the first consumer, so the
   new PV is created on that node.
4. Continue with steps 3 and 4.

### If the repository PVC is deleted

The repository PV has a `claimRef` to its PVC and `Retain`. Deleting the PVC
leaves the PV `Released`, and a new PVC of the same name will not bind until the
old claim's UID is cleared (the NFS data is not touched):

```sh
kubectl patch pv <app>-volsync-repo --type json -p '[{"op":"remove","path":"/spec/claimRef/uid"}]'
```

### If the repository stays locked

When a mover stops while it holds the restic lock (the pod is killed or its node
fails), every later run fails with `repository is already locked by PID ... on
volsync-src-<app>-...`. Usually the backup step passes and `forget` fails. A
failed run alone does not set `volsync_volume_out_of_sync`, so
VolSyncBackupFailing fires only about a day later.

To clear the lock, set `spec.restic.unlock` to a new value in the app's backup
kustomization:

```yaml
patches:
  - target:
      kind: ReplicationSource
    patch: |
      - op: add
        path: /spec/restic/unlock
        value: "<today's date>"
```

At the next sync, VolSync runs `restic unlock` before the backup. That removes
only stale locks, never the lock of a running restic. When the sync completes,
VolSync copies the value to `status.restic.lastUnlocked`. The unlock runs once
per value, so you can leave the patch in place; a new value runs it again.
`kubernetes/apps/personal-apps/quilt-planner/backup` has an example
(2026-12-20).
