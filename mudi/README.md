# GL.iNet Mudi 7 (GL-E5800)

How to make a Mudi 7 a Helios device, from a Mac or a Linux computer. The router runs Helios as
an OpenWrt package, built from helios's `dist/openwrt`; that folder's README describes the
package itself. The design is LLD 19.

Helios on the router only reports: its network interfaces and addresses, and each uplink's public
IPv4 address. The router's firmware keeps managing the network. There's no Wi-Fi or power control,
no streaming and no console.

Like a NAS, **the router makes its own key**: only the certification request leaves it.
`prepare-mudi.sh` does the AWS and bootstrap service steps over SSH; `install-mudi.sh`, in this
folder, is the half that runs on the router.

**Not run on a real router yet.** It has been tested against an emulated OpenWrt 23.05 with the
real package, with macOS's versions of bash and LibreSSL, but with a stand-in for AWS.

## What you need

- The router, with its admin password (SSH uses the same one, as `root`), and a computer
  connected to it.
- A helios-cloud with the `router` role (helios-contract v0.24.0 or later).
- The `helios-provisioner` IAM user's sign-in, and the `helios-provisioning` profile
  ([`nas/README.md`](../nas/README.md#what-you-need) has the `~/.aws/config` lines).
- Tools: python3, curl 7.75 or later and the AWS CLI. macOS's own bash, openssl, tar and ssh are
  enough. On a Mac:

  ```sh
  xcode-select --install          # git and python3
  brew install awscli
  ```

## 1. Install the package

The router has no `sftp-server`, so `scp` needs `-O` (its older protocol). If your `scp` is too old
to know `-O`, leave it out: it uses that protocol anyway.

```sh
scp -O helios_*_aarch64_cortex-a53.ipk root@192.168.8.1:/tmp/
ssh root@192.168.8.1 'opkg install /tmp/helios_*.ipk && rm /tmp/helios_*.ipk'
```

It doesn't start until the router is provisioned.

## 2. Check the router's address

Helios looks itself up by `eth0`'s MAC address, which the firmware sets at boot. Check that it
stays the same: run this, restart the router, and run it again.

```sh
ssh root@192.168.8.1 cat /sys/class/net/eth0/address
```

If it changes, stop: the router couldn't find its identity after a restart.

## 3. Provision

```sh
aws login                                   # as the helios-provisioner IAM user
AWS_PROFILE=helios-provisioning ./prepare-mudi.sh --host root@192.168.8.1
```

It asks for the router's password once, and takes about a minute:

1. It checks the package, that the router isn't provisioned yet (`--replace` replaces an
   identity), and `eth0`'s address.
2. It makes the token's PINs here, keeps them in the record (`./provisioned/<thing>`, 0700), and
   sends them over SSH's stdin to a folder in the router's RAM. They're never command-line
   arguments.
3. On the router, still in RAM: the token, the device key and its request, and the challenge key.
4. Here: AWS IoT signs the request, and `helios.toml` is made from the package's template.
5. On the router: the certificate goes onto the token, `helios provision verify` checks it, and
   the token and config are copied to `/etc/helios`. Then the service starts, and the script
   waits 15 seconds to see that it stays running. Until here, an identity the router already had
   keeps running, and it comes back if this step fails.
6. It registers the device as a `router`. The bootstrap service then holds the PIN, and the
   record's `pin` file is deleted.

It ends with `== Done: t-...` and the record's folder. Keep the record private and never in git,
with the other devices' ([`nas/README.md`](../nas/README.md#5-keep-the-record)).

## 4. Check it

Within a minute or two the log should show the bootstrap succeeding and MQTT connecting:

```sh
ssh root@192.168.8.1 tail -n 30 /var/log/helios/helios.log
```

The router should also be in `heliosctl devices list`, with the role `router`, as connected.

## If something fails

| Where | What to do |
| --- | --- |
| Checks, or the key (before AWS) | Nothing was made in AWS or changed on the router. Delete `./provisioned/<thing>` if it's there, fix the cause, and run it again. |
| After AWS | The script names the thing and certificate to delete in AWS IoT. The router is as it was before. |
| Registration | The router is installed and keeps retrying. Run `AWS_PROFILE=helios-provisioning ./register-device.sh provisioned/<thing>`. |
| "an earlier run was interrupted" | The router lost power while the identities were being swapped. The `*.replaced` files in `/etc/helios` and `/etc/helios/token` are the earlier identity. To go back to it: stop the service; for each one, delete the file or folder with the same name without `.replaced`, if there is one, and rename it to that; start the service. If the router had none, or you're replacing it anyway, delete them and run the script again with `--replace`. |
| "a made-up one that can change" | `eth0` has a random address, so it may not survive a restart. Find out why before using `--mac`. |
| Not connected after a few minutes | The log says why: the bootstrap (registration, MAC address), the clock, or MQTT. |

## Updating, re-provisioning and retiring

- **A new package:** `opkg install` keeps `/etc/helios`, so the router stays the same device.
- **A firmware upgrade** keeps `/etc/helios` if "keep settings" is on. A factory reset deletes the
  identity: provision the router again.
- **A new identity:** run `prepare-mudi.sh --replace`, then delete the old thing and certificate
  in AWS IoT.
- **Retiring it:** `opkg remove helios` leaves `/etc/helios`, which has the key, so delete that
  folder too. Then delete the thing and certificate in AWS IoT.
