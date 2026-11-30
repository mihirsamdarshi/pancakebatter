# home-assistant

Home Assistant in the cluster, side by side with the one on the Raspberry Pi
at `192.168.1.150:8123`. This copy starts empty. The Pi stays in charge
until cutover. Then the Pi stops, its `/config` is copied here, and this copy
starts with it.

| What    | Value                                                                       |
| ------- | --------------------------------------------------------------------------- |
| Address | `https://ha.local.<zone>` (`envoy-internal`), and `http://192.168.10.23:8123` |
| Node    | talos-03: host network, node-local volume                                   |
| Image   | `ghcr.io/home-operations/home-assistant`, run as 568:568                    |
| Volume  | PVC `home-assistant`, 10 GiB `local-retain`, mounted at `/config`           |
| Backup  | SQLite export 14:05 UTC, VolSync 14:15 UTC                                  |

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
  every lower level rejects `hostNetwork`. Warn and audit stay at
  `restricted`. Home Assistant itself runs non-root, with a read-only root
  filesystem and no capabilities.
- Home Assistant listens on `192.168.10.23:8123` as well as behind Envoy,
  protected by its own login, like the Pi on `192.168.1.150:8123` today.
- No CiliumNetworkPolicy covers it: a host-network pod is not a Cilium
  endpoint. The policy in `app/` covers only the export job and the backup
  mover.
- Discovery that uses SSDP, UPnP or broadcast does not cross networks. Add
  those devices by IP.
- Without `NET_RAW`, the `dhcp` discovery and the `ping` integration do not
  work. Home Assistant logs a warning and carries on.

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

The pod CIDR is there because Envoy's requests come from an Envoy pod. The node
addresses are there in case Cilium masquerades them. Any pod can therefore
claim any client address. That matters only for the `trusted_networks` login
provider, which skips the password for listed addresses: do not use it with
these proxies. Check the Pi's `homeassistant: auth_providers:` before cutover.

## After the first deploy

1. Open `https://ha.local.<zone>` and check that the onboarding page loads.
   Create a throwaway user if you like; cutover replaces it.
2. Run the first SQLite export and a second backup by hand, as step 4 of "Add
   an app" in `kubernetes/components/volsync/README.md` describes (`<ns>` is
   `home`, `<app>` is `home-assistant`).

## Before cutover

These are open, and each one can change the plan:

- **What runs on the Pi.** Read it over SSH (the owner named `pi@pifive`;
  confirm it is the Pi at `192.168.1.150`): how Home Assistant
  runs (Docker or Home Assistant OS), its version, and which other containers
  or add-ons it uses (Mosquitto, Zigbee2MQTT, ESPHome, a Matter server, Node-RED).
  Each helper needs its own app in this namespace. Set this copy's image to the
  Pi's version or newer.
- **Bluetooth.** The Pi has a built-in Bluetooth radio, and the cluster VMs
  have none. If Home Assistant uses it, plan ESPHome Bluetooth proxies first.
- **Matter.** A Matter server needs the host network and IPv6 on the LAN.
- **Size.** Check the size of `home-assistant_v2.db` and the Pi's memory use.
  The export job copies the database while Home Assistant writes, and restarts
  when it writes, within a 300 s limit. A large database may need a smaller
  recorder history (`purge_keep_days`) or a longer limit.
- **mDNS on the UCG.** In UniFi Network, turn on multicast DNS for the LAN and
  VLAN 10.
- **Retries.** `envoy-internal` retries a request twice when the upstream
  connection resets. A POST that Home Assistant already ran (a service call, a
  companion app webhook) could then run twice. The TrueNAS route turns retries
  off for writes (`network/lab-uis/app/truenas.yaml`); do the same here if
  that matters.
- **Pi-hole** also runs on `192.168.1.150`. It is not part of this move, so the Pi
  stays on after cutover.

## Cutover (draft)

Replace `<config dir>` with the folder the Pi mounts at `/config`, and
`pi@pifive` with the Pi's SSH login if that turns out to be another host.

1. On the Pi, make a full backup (Settings, System, Backups) and copy it off
   the Pi.
2. Add the `http` block above to the Pi's `configuration.yaml`, merged with
   any `http:` block already there. Home Assistant reads the file only when it
   starts, so the Pi does not change, and the copy then carries the block.
3. Stop Home Assistant on the Pi, and keep it from starting again on reboot.
4. Stop this copy, and its export and backup, so that nothing writes to the
   volume during the copy:

    ```sh
    flux suspend kustomization home-assistant -n home
    flux suspend helmrelease home-assistant -n home
    kubectl -n home patch replicationsource home-assistant --type merge -p '{"spec":{"paused":true}}'
    kubectl -n home patch cronjob home-assistant-sqlite-export -p '{"spec":{"suspend":true}}'
    kubectl -n home scale deploy/home-assistant --replicas=0
    ```

5. Start a copy pod that mounts the volume as 568:568 (the scheduler puts it
   on talos-03, the volume's node), empty the volume, then stream the Pi's
   folder into it. `tar` running as 568 writes the files as 568, which is what
   Home Assistant needs. The `ssh` line needs `sudo` on the Pi without a
   password prompt, or a user that can read the folder:

    ```sh
    kubectl -n home run ha-copy --restart=Never --image=docker.io/library/busybox:1.37.0 \
      --overrides='{"spec":{"securityContext":{"runAsUser":568,"runAsGroup":568,"runAsNonRoot":true,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"ha-copy","image":"docker.io/library/busybox:1.37.0","command":["sleep","86400"],"securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}},"volumeMounts":[{"name":"config","mountPath":"/config"}]}],"volumes":[{"name":"config","persistentVolumeClaim":{"claimName":"home-assistant"}}]}}'
    kubectl -n home wait --for=condition=Ready pod/ha-copy --timeout=5m
    kubectl -n home exec ha-copy -- find /config -mindepth 1 -delete
    ssh pi@pifive 'sudo tar -C <config dir> --exclude=./backups --exclude=./.venv --exclude=./deps -cf - .' \
      | kubectl -n home exec -i ha-copy -- tar -x -o -f - -C /config
    kubectl -n home delete pod ha-copy
    ```

6. Start this copy:

    ```sh
    kubectl -n home patch replicationsource home-assistant --type merge -p '{"spec":{"paused":false}}'
    kubectl -n home patch cronjob home-assistant-sqlite-export -p '{"spec":{"suspend":false}}'
    flux resume helmrelease home-assistant -n home
    flux resume kustomization home-assistant -n home
    kubectl -n home scale deploy/home-assistant --replicas=1
    ```

7. Check: you can log in, the integrations load, devices respond, and
   automations run. Set the internal URL (Settings, System, Network) to
   `https://ha.local.<zone>`. Point the companion apps at it. Move the Homepage
   entry from the Pi's address to the new name.
8. After a few quiet days, run the export and a backup by hand again (as after
   the first deploy) and remove Home Assistant from the Pi.

**Rollback:** scale this copy to 0 and start Home Assistant on the Pi again.
The Pi's files were not changed except for the `http` block, so you lose only
the history recorded since cutover.
