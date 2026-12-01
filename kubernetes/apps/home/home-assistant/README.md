# home-assistant

Home Assistant in the cluster, side by side with the one on the Raspberry Pi
at `192.168.1.150:8123`. This copy starts empty. The Pi stays in charge
until cutover. Then the Pi stops, its `/config` is copied here, and this copy
starts with it.

| What    | Value                                                                         |
| ------- | ----------------------------------------------------------------------------- |
| Address | `https://ha.local.<zone>` (`envoy-internal`), and `http://192.168.10.23:8123` |
| Node    | talos-03: host network, node-local volume                                     |
| Image   | `ghcr.io/home-operations/home-assistant`, run as 568:568                      |
| Volume  | PVC `home-assistant`, 10 GiB `local-retain`, mounted at `/config`             |
| Backup  | SQLite export 14:05 UTC, VolSync 14:15 UTC                                    |

Do not add the Pi's integrations to this copy while the Pi runs. Both would
then act on the same devices and accounts.

## Why the host network

Home Assistant finds many devices with mDNS (zeroconf), and HomeKit Bridge
announces itself with it. mDNS is multicast and stays inside one network. A
normal pod never receives it, so the pod uses talos-03's own network
(`192.168.10.23`, VLAN 10). The devices are on the LAN (`192.168.1.0/24`), so
the UCG must reflect mDNS between the LAN and VLAN 10 (see "Before cutover").

What follows from that:

- The `home` namespace enforces the `privileged` Pod Security level, because
  every lower level rejects `hostNetwork`. Nothing else stops a privileged
  pod in `home`: the `restricted` warnings reach only the client that applies
  the pod, and nobody reads the audit log. Check every new pod in `home`
  against `restricted` by hand. Only Home Assistant (and a Matter server,
  later) may use the host network. Home Assistant itself runs non-root, with a
  read-only root filesystem and no capabilities.
- Home Assistant listens on `192.168.10.23:8123` as well as behind Envoy,
  protected by its own login, like the Pi on `192.168.1.150:8123` today. So
  does every port it or an integration opens (go2rtc 18555, HomeKit 21063 and
  up, and so on).
- Cilium sees Home Assistant as the node itself: the `host` entity on talos-03
  and `remote-node` elsewhere. No CiliumNetworkPolicy selects it, so its own
  traffic is not limited. The other way round matters more: it can reach every
  pod on talos-03 whatever their policies say (Cilium always lets the local
  host in), and everything that admits `host` or `remote-node` elsewhere,
  including Loki's API, which has no auth. Treat a compromised Home Assistant
  as a compromised node. Add no custom integration (HACS or other) without
  reading it first.
- A neighbour (Mosquitto) that admits Home Assistant must use
  `fromEntities: [host, remote-node]`. `fromEndpoints` on Home Assistant's
  labels matches nothing.
- The policy in `app/` covers only the export job and the backup mover.
- Discovery that uses SSDP, UPnP or broadcast does not cross networks. Add
  those devices by IP.
- Without `NET_RAW`, the `dhcp` discovery and the `ping` integration do not
  work. Home Assistant logs a warning and carries on. Without
  `NET_BIND_SERVICE`, nothing can listen below port 1024.

## Reverse proxy

Envoy adds `X-Forwarded-For`. Home Assistant answers 400 to a forwarded request
unless the sender is in `http.trusted_proxies`. An init container writes
`configuration.yaml` once, on first start, with Home Assistant's default
content plus this block:

```yaml
http:
  use_x_forwarded_for: true
  trusted_proxies:
    - 10.42.0.0/16
    - 192.168.10.21
    - 192.168.10.22
    - 192.168.10.23
```

Envoy's requests should come from the Envoy pod, inside `10.42.0.0/16`: in
native routing, Cilium does not masquerade pod traffic to a node. The three
node addresses are a guard until the first deploy proves it (see "After the
first deploy"). They also trust every host-network process on the nodes.

Any pod can therefore claim any client address. That matters for the
`trusted_networks` login provider, which skips the password for listed
addresses: do not use it with these proxies. Check the Pi's
`homeassistant: auth_providers:` before cutover.

## After the first deploy

1. **At once:** open `https://ha.local.<zone>` and finish onboarding with a
   strong password, saved in 1Password. Until the first user exists, anyone
   who reaches the instance can create it and become the owner. Do not merge
   this when you cannot onboard straight away.
2. Run the first SQLite export and a second backup by hand, as step 4 of "Add
   an app" in `kubernetes/components/volsync/README.md` describes (`<ns>` is
   `home`, `<app>` is `home-assistant`).
3. Check where Envoy's requests come from. Remove the three `192.168.10.2x`
   lines from `/config/configuration.yaml` and restart Home Assistant:

    ```sh
    kubectl -n home exec deploy/home-assistant -- sed -i '/- 192\.168\.10\.2[123]$/d' /config/configuration.yaml
    kubectl -n home rollout restart deploy/home-assistant
    ```

   If `https://ha.local.<zone>` still loads, the node addresses are not
   needed: drop them from the seed in `app/helmrelease.yaml` too. If it gives
   400, the log line "untrusted proxy" names the address; put the lines back.

## Before cutover

These are open, and each one can change the plan:

- **What runs on the Pi.** Read it over SSH (the owner named `pi@pifive`;
  confirm it is the Pi at `192.168.1.150`): how Home Assistant runs (Docker or
  Home Assistant OS), its version, and which other containers or add-ons it
  uses (Mosquitto, Zigbee2MQTT, ESPHome, a Matter server, Node-RED). Each
  helper needs its own app in this namespace. Set this copy's image to the
  Pi's version or newer.
- **The Pi's configuration.** Each of these needs a change before the copy can
  start with it:
  - `http:` `ssl_certificate`, `ssl_key`, `server_port` or `server_host`.
    Envoy speaks plain HTTP to port 8123.
  - `homeassistant:` `allowlist_external_dirs` or `media_dirs` outside
    `/config`. A missing folder starts Home Assistant in recovery mode.
  - `recorder:` `db_url` (MariaDB). The database is then not in `/config`,
    and `SQLITE_DBS` in `ks.yaml` is wrong.
  - Anything that listens below port 1024, such as `emulated_hue` on 80.
  - `auth_providers` with `trusted_networks` (see "Reverse proxy").
- **The database export.** The export job copies the database with SQLite's
  online backup, which starts over each time Home Assistant writes. The
  recorder writes every few seconds, so on a database of real size the copy
  may never finish, and a longer limit does not help. Before cutover, give the
  `sqlite-export` component a `VACUUM INTO` mode (one consistent read) and use
  it here, or measure a run against the Pi's database under load. Also check
  the size of `home-assistant_v2.db`: during an export the volume holds up to
  three copies, on a 64 GiB disk that talos-03 shares with other apps.
- **Bluetooth.** The Pi has a built-in Bluetooth radio, and the cluster VMs
  have none. If Home Assistant uses it, plan ESPHome Bluetooth proxies first.
- **Matter.** A Matter server needs the host network and IPv6 on the LAN.
- **Memory.** Check the Pi's memory use against the 2 GiB limit.
- **mDNS on the UCG.** In UniFi Network, turn on multicast DNS for the LAN and
  VLAN 10. It works in both directions, so VLAN 10's services appear on the LAN
  too. If your UniFi version can limit it to some service types, reflect only
  the ones Home Assistant needs.
- **Retries.** `envoy-internal` retries a request twice when the upstream
  connection resets. A POST that Home Assistant already ran (a service call, a
  companion app webhook) could then run twice. The TrueNAS route turns retries
  off for writes (`network/lab-uis/app/truenas.yaml`); do the same here if
  that matters. Then also set Envoy's idle timeout below Home Assistant's
  keep-alive timeout, as the TrueNAS route does for nginx.
- **Home Assistant's own backups** go to `/config/backups` by default, so
  restic backs them up again every night. Turn the automatic ones off, or
  accept the size.
- **Pi-hole** also runs on `192.168.1.150`. It is not part of this move, so the
  Pi stays on after cutover.

## Cutover (draft)

Replace `<config dir>` with the folder the Pi mounts at `/config`, and
`pi@pifive` with the Pi's SSH login if that turns out to be another host. Run
the commands in bash.

1. On the Pi, make a full backup (Settings, System, Backups) and copy it off
   the Pi. Do not change the Pi's files: the rollback depends on them.
2. Stop Home Assistant on the Pi, and keep it from starting again on reboot.
3. Stop this copy, and its export and backup, so that nothing writes to the
   volume during the copy:

    ```sh
    flux suspend kustomization home-assistant -n home
    flux suspend helmrelease home-assistant -n home
    kubectl -n home patch replicationsource home-assistant --type merge -p '{"spec":{"paused":true}}'
    kubectl -n home patch cronjob home-assistant-sqlite-export -p '{"spec":{"suspend":true}}'
    kubectl -n home scale deploy/home-assistant --replicas=0
    ```

   Then check, and do not go on until all three hold:

    ```sh
    flux get kustomization home-assistant -n home    # SUSPENDED True
    flux get helmrelease home-assistant -n home      # SUSPENDED True
    kubectl -n home get jobs,pods                    # no home-assistant pod, and no running volsync-src-* or *-sqlite-export-* job
    ```

   `flux suspend` exits 0 even when the name is wrong, so read SUSPENDED.

4. Start a copy pod that mounts the volume as 568:568 (the scheduler puts it
   on talos-03, the volume's node), and empty the volume. The last command
   must print nothing:

    ```sh
    kubectl -n home run ha-copy --restart=Never --image=docker.io/library/busybox:1.37.0 \
      --overrides='{"spec":{"securityContext":{"runAsUser":568,"runAsGroup":568,"runAsNonRoot":true,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"ha-copy","image":"docker.io/library/busybox:1.37.0","command":["sleep","86400"],"securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}},"volumeMounts":[{"name":"config","mountPath":"/config"}]}],"volumes":[{"name":"config","persistentVolumeClaim":{"claimName":"home-assistant"}}]}}'
    kubectl -n home wait --for=condition=Ready pod/ha-copy --timeout=5m
    kubectl -n home exec ha-copy -- find /config -mindepth 1 -delete
    kubectl -n home exec ha-copy -- ls -A /config
    ```

5. Stream the Pi's folder into the volume. `tar` running as 568 writes the
   files as 568, which is what Home Assistant needs. The `ssh` line needs
   `sudo` on the Pi without a password prompt, or a user that can read the
   folder. `pipefail` makes a failed `ssh` or `sudo` show as a failure:

    ```sh
    set -o pipefail
    ssh pi@pifive 'sudo tar -C <config dir> --exclude=./backups --exclude=./.venv --exclude=./deps -cf - .' \
      | kubectl -n home exec -i ha-copy -- tar -x -o -f - -C /config && echo copied
    ```

   Then check the result. Both `test` lines must pass, and the two sizes
   should be close (the Pi's includes the excluded folders):

    ```sh
    kubectl -n home exec ha-copy -- test -s /config/configuration.yaml
    kubectl -n home exec ha-copy -- test -s /config/.storage/core.config_entries
    kubectl -n home exec ha-copy -- du -sk /config
    ssh pi@pifive 'sudo du -sk <config dir>'
    ```

6. Add the `http` block to the copied `configuration.yaml`. If the file has
   no `http:` key, append it:

    ```sh
    kubectl -n home exec ha-copy -- grep -n '^http:' /config/configuration.yaml || \
      kubectl -n home exec -i ha-copy -- sh -c 'cat >> /config/configuration.yaml' <<'EOF'

    http:
      use_x_forwarded_for: true
      trusted_proxies:
        - 10.42.0.0/16
        - 192.168.10.21
        - 192.168.10.22
        - 192.168.10.23
    EOF
    ```

   If it already has one, merge by hand
   (`kubectl -n home exec -it ha-copy -- vi /config/configuration.yaml`), and
   remove any `ssl_certificate`, `ssl_key`, `server_port` or `server_host`.
   Leave out the node addresses if step 3 of "After the first deploy" showed
   they are not needed. Then `kubectl -n home delete pod ha-copy`.

7. Start this copy:

    ```sh
    kubectl -n home patch replicationsource home-assistant --type merge -p '{"spec":{"paused":false}}'
    kubectl -n home patch cronjob home-assistant-sqlite-export -p '{"spec":{"suspend":false}}'
    flux resume helmrelease home-assistant -n home
    flux resume kustomization home-assistant -n home
    kubectl -n home scale deploy/home-assistant --replicas=1
    ```

8. Check: you can log in, the integrations load, devices respond, and
   automations run. Set the internal URL (Settings, System, Network) to
   `https://ha.local.<zone>`. Point the companion apps at it. Move the Homepage
   entry from the Pi's address to the new name.
9. After a few quiet days, run the export and a backup by hand again (as after
   the first deploy) and remove Home Assistant from the Pi.

## Rollback

Scaling to 0 alone is not enough: the next Helm upgrade (a Renovate bump, a
values change) sets the replicas back to 1, and the copy then runs beside the
Pi with the same accounts. So suspend first:

```sh
flux suspend kustomization home-assistant -n home
flux suspend helmrelease home-assistant -n home
kubectl -n home scale deploy/home-assistant --replicas=0
kubectl -n home get pods    # wait until the home-assistant pod is gone
```

Then start Home Assistant on the Pi again. Keep both suspended until the copy
is removed from Git, or set `replicas: 0` for the controller in Git.

What is lost: everything done on the copy since cutover (history, new
devices, integrations, automations, users). Integrations that rotate their
login tokens may need to sign in again on the Pi. Point the companion apps
back at the Pi.
