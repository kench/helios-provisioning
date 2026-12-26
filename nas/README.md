# Synology NAS (DS220+, DS1621+)

How to make a Synology NAS a Helios device, and look after it afterwards. A NAS runs Helios as a
DSM package, built from helios's `dist/synology`; that folder's README describes the package
itself: its folders, services, logs and firewall ports. This page is the operator's side:
installing the package, provisioning, checking, keeping the record, changing the config, and
fixing problems.

Unlike the other devices, **a NAS makes its own key** (owner's decision, 2026-12-25). The
package's Helios and SoftHSM create the token and device key on the NAS, and only the
certification request leaves it. So a NAS can be provisioned from a Mac, where Helios doesn't
build. `prepare-nas.sh` runs on macOS or Linux and does the AWS and bootstrap service steps over
SSH; `install-nas.sh`, in this folder, is the half that runs on the NAS with `sudo`.

What a NAS runs: `ptz`, `web` (the console), `net` (read-only) and `synology` (the DSM version
and model). `stream` is set up but off. There's no hardware encoder, no Wi-Fi, firewall, routes
or power control: DSM manages the NAS, and the package has no root. Reboot and power-off from
the Control API don't apply.

## What you need

- An x86_64 Synology NAS on DSM 7.2, and a DSM administrator account.
- A Mac or Linux computer that can reach the NAS over SSH. About 15 minutes.
- The `helios-provisioner` IAM user's sign-in, and the `helios-provisioning` profile:

  ```ini
  # ~/.aws/config; <account> is the Helios AWS account's ID
  [profile helios-provisioning]
  role_arn = arn:aws:iam::<account>:role/helios-provisioning
  source_profile = default
  region = us-west-2
  ```

- Tools: bash (macOS's own 3.2 is enough), python3, curl 7.75 or later, OpenSSL and the AWS CLI.
  On a Mac:

  ```sh
  xcode-select --install          # git and python3
  brew install awscli openssl@3
  export PATH="$(brew --prefix openssl@3)/bin:$PATH"   # in each new Terminal window
  ```

  macOS's own `openssl` is LibreSSL, which the script hasn't been tried with; use Homebrew's.

## 1. Install the package

1. Package Center > Settings > Package Sources > Add: name `Helios`, location
   `https://d3uw6813xlr5jy.cloudfront.net/synology/packages.json`. Each Helios release
   publishes its package there, numbered `<version>-1`.
2. Install Helios: Package Center > Manual Install, with the latest release's `.spk`, which is
   the catalog's `link` (for example
   `https://d3uw6813xlr5jy.cloudfront.net/synology/helios-0.28.0-1-x86_64.spk`). DSM warns that
   the package isn't from Synology. A test build from helios's Synology workflow goes in the
   same way. Later releases come from the source: if Package Center lists an update but won't
   install it, set Settings > General > Trust Level to "Any publisher".
3. Optional: Settings > Auto-update, for Helios, so the NAS installs releases by itself. An
   update keeps the package's `etc` and `var`, so the NAS stays provisioned.

The package doesn't start until the NAS is provisioned: DSM shows "Helios isn't provisioned".
That's expected. `prepare-nas.sh` needs Helios 0.25.0 or later (`helios provision device-key`).

Then turn on SSH: Control Panel > Terminal & SNMP > Enable SSH service.

## 2. Check SSH

The script opens several SSH connections. To type your DSM password once, let it share one
connection, and test that connection first:

```sh
mkdir -p ~/.ssh && chmod 700 ~/.ssh
ssh -o ControlMaster=auto -o 'ControlPath=~/.ssh/cm-%r@%h:%p' -o ControlPersist=10m \
    <you>@<NAS> 'uname -m; ls /var/packages/helios/target/bin'
```

It should print `x86_64`, then `helios` and `helios-supervise`.

## 3. Provision

```sh
aws login                                   # as the helios-provisioner IAM user
AWS_PROFILE=helios-provisioning aws sts get-caller-identity   # assumed-role/helios-provisioning
AWS_PROFILE=helios-provisioning ./prepare-nas.sh --host <you>@<NAS> --console-name <short name> \
    --ssh-option ControlMaster=auto --ssh-option 'ControlPath=~/.ssh/cm-%r@%h:%p' \
    --ssh-option ControlPersist=10m
```

`--console-name` is the name the console shows (for example the NAS's site, `sea-nas`). What
happens, in order:

1. Over SSH it checks the package (and that its Helios is new enough) and that the NAS isn't
   provisioned yet (`--replace` replaces an identity). It reads the NAS's Ethernet ports
   (`eth*`) and the MAC addresses DSM gave them, and prints them; `--mac` replaces the
   addresses registered.
2. It makes the token's user PIN, SO PIN and a console password here, keeps them in the record
   (`./provisioned/<thing>`, 0700), and sends them over SSH's stdin (DSM may have no SFTP) to a
   tmpfs folder on the NAS. They're never command-line arguments.
3. `sudo` on the NAS asks for your DSM password: `install-nas.sh keygen` stops the package and,
   as the package user, makes the token, the device key and its request for `CN=<thing>`, the
   challenge key, and the console password's hash.
4. Here: AWS IoT signs the request (create-thing, create-certificate-from-csr, attach the thing
   and `helios-device-policy`), and the script writes `helios.toml` and the Amazon root CAs
   (from `/etc/ssl/certs` on Linux or the macOS system roots, checked by fingerprint).
5. `sudo` asks again: `install-nas.sh install` stores the certificate on the token, installs the
   config (0600) and CAs in `/var/packages/helios/etc`, runs `helios provision verify`, and
   starts the package. An identity replaced with `--replace` is kept aside until this step
   finishes, and put back if it fails.
6. It registers the device with the bootstrap service (`register-device.sh`), which then holds
   the PIN; the record's `pin` file is deleted. Helios on the NAS retries the bootstrap until
   then.

It ends with `== Done: t-...` and the record's folder.

The `helios.toml` it writes is helios's `dist/synology/helios.toml` with the device's values:
the ports by name with `mac_addresses = "assigned"` (DSM sets each port's address at boot, and
its Realtek chips report a placeholder as permanent), `ptz` and `web` on, `net` on and
read-only, and `stream` and RTMP ingest set up but off.

## 4. Check it

- Helios's log, through the same connection. Within a minute or two it should show the
  bootstrap succeeding and MQTT connecting:

  ```sh
  ssh -o 'ControlPath=~/.ssh/cm-%r@%h:%p' <you>@<NAS> \
      'sudo tail -n 30 /var/packages/helios/var/log/helios.log'
  ```

- The Control API: the NAS appears in `heliosctl devices list` (and the MCP server's
  `list_devices`) as connected. `heliosctl devices get <thing>` shows its modules and, from
  Helios 0.28.0, a `DSM` line with the DSM version, model and platform.
- The console: `http://<NAS>:8080/`, with the record's `console-password`. DSM runs its own mDNS,
  so `helios-<name>.local` doesn't work on a NAS.
- DSM's firewall, if it's on: allow "Helios console" (TCP 8080) from the LAN only (Control
  Panel > Security > Firewall > Edit Rules > Create > Select from a list of built-in
  applications). Do the same for "Helios RTMP ingest" (TCP 1935) only if streaming is turned on.

## 5. Keep the record

`./provisioned/<thing>/` holds the SO PIN, the console password, the certificate, the
registration and the thing's name. The device key isn't in it: that never leaves the NAS. Keep
the record private, never put it in git (`.gitignore` covers it), and copy it to where the other
devices' records are kept before deleting it from a laptop. To copy it over SSH without the
secrets appearing in a command:

```sh
tar -cf - -C provisioned <thing> | ssh <you>@<host> \
    'umask 077; mkdir -p ~/helios-provisioned && tar -xf - -C ~/helios-provisioned'
```

Then compare `sha256sum` (`shasum -a 256` on a Mac) of the files on both sides.

## Changing the config later

`prepare-nas.sh` writes `helios.toml` once; package updates never edit it. Changes are made by
hand on the NAS, as root, and take effect when the package restarts:

```sh
sudo vi /var/packages/helios/etc/helios.toml     # keep it 0600, owned by helios
sudo synopkg stop helios && sudo synopkg start helios
```

- **The network module on a NAS provisioned before it** (helios-provisioning #17, Helios 0.26.0):
  add this section. Without it, `net` still runs but isn't read-only, and a Wi-Fi command would
  fail on DSM instead of being refused.

  ```toml
  [modules.net]
  enabled = true
  read_only = true
  exclude = ["veth*", "docker*"]
  ```

- **The synology module** needs no section: it's on in the Synology build. `[modules.synology]`
  with `enabled = false` turns it off.
- **Ports:** `[bootstrap] interfaces` lists the ports found when the NAS was provisioned,
  including an add-in card's. If a listed port goes away (a card removed), Helios stops at
  startup: remove it from `interfaces` and restart. A new port needs adding there, and its MAC
  address registering, only if the NAS should bootstrap through it.
- **Streaming:** set `[modules.stream] enabled = true` (and `[modules.stream.rtmp_ingest]` for
  cameras that push RTMP). A NAS has no hardware encoder: use profiles with `video = "copy"`.

To run Helios's own commands, run them as the package user with the package's SoftHSM config:

```sh
sudo -u helios env SOFTHSM2_CONF=/var/packages/helios/etc/softhsm2.conf \
    /var/packages/helios/target/bin/helios --config /var/packages/helios/etc/helios.toml ...
```

## Re-provisioning and retiring

- **A new identity** (a lost token, a replaced NAS): run `prepare-nas.sh --replace`. It makes a
  new token and key on the NAS and a new thing and certificate (a new `t-...` name unless
  `--thing-name` gives one), and registers the new device. Delete the old thing and certificate
  in AWS IoT.
- **Reinstalling the package** keeps `etc` and `var`, so the NAS stays the same device.
- **Retiring a NAS:** uninstall the package, then remove `/var/packages/helios/etc` and
  `/var/packages/helios/var` (uninstalling keeps them), and delete its thing and certificate in
  AWS IoT.

## If something fails

| Where | What to do |
| --- | --- |
| Checks, or `keygen` (before AWS) | Nothing was made in AWS. Delete `./provisioned/<thing>`, fix the cause, run the command again. |
| "too old (no 'helios provision device-key')" | Update the package to Helios 0.25.0 or later. |
| "this NAS already has an identity" | It's provisioned. Use `--replace` only if it should get a new one. |
| After AWS (`install`) | The script names the thing and certificate it made: delete them in AWS IoT, then run `prepare-nas.sh --replace`. |
| Registration | The NAS is installed and keeps retrying. Run `AWS_PROFILE=helios-provisioning ./register-device.sh provisioned/<thing>` again. |
| The package won't start | Read `/var/log/packages/helios.log` (DSM's) and `/var/packages/helios/var/log/helios.log` (Helios's). Exit status 78 is a config error, and the supervisor doesn't retry it: fix `helios.toml` and restart. |
| Not connected after a few minutes | Helios's log says why: the bootstrap (registration, MAC addresses), the clock, or MQTT. |
