# Self-hosting Burrow

This guide runs Burrow on one Ubuntu 24.04 server that you control. You render the install
on your own machine, and the server sets itself up at first boot from that render, pulling
the public Burrow images from `ghcr.io/getburrowing`.

## Before you start: the license

Burrow Core is under the Business Source License 1.1 (see [LICENSE](../LICENSE)). You may
set it up to try it out, and you may run it for your own personal, family or household use,
or inside a non-profit organization or an educational institution, without asking anyone.
Under that free use you may not host or manage it for others.

A business may run it too, for its own team, for its clients or hosted for them, as long as
all AI model usage on every server it runs or delivers this way is bought through Burrow
Credits (the small models Burrow supplies itself do not count). **Burrow Credits are not yet
available on a self-hosted server like this one. Until they are, if a business will use
this server with any AI models other than the ones Burrow supplies, including for its own
team, you need a commercial agreement first.** See
https://getburrow.ing for how to reach us. A hosted Burrow from us is a separate offer with
its own terms.

## 1. What you need

- An **Ubuntu 24.04 server** from any provider that accepts cloud-init user data when you
  create it. Size: **2 vCPU and 4 GB RAM**, with at least 25 GB of disk. This is the
  installer's `small` tier, which was measured on a 4 GB server with memory and local
  embeddings on. The minimal service set in the example uses less, and leaves room to turn
  those on later. Inbound ports 80 and 443 must be open, as well as ssh.
- A **domain** with two DNS A records pointing at the server's public IPv4 address: the
  primary name (`burrow.example.com`) and the auth name (`auth.burrow.example.com`).
- On your own machine: **git** and **Python 3.11 or newer**. Nothing needs to be installed
  with pip.

## 2. Get the installer

```bash
git clone https://github.com/GetBurrowing/core.git
cd core
export PYTHONPATH=deployment/installer
```

## 3. Write your manifest

```bash
cp deployment/examples/self-host.install.toml ~/my-burrow.install.toml
```

Edit three fields in `~/my-burrow.install.toml`:

- `install.name`: a short lowercase name, such as `my-burrow`.
- `domain.primary`: your primary name, such as `burrow.example.com`.
- `domain.acme_email`: the address Let's Encrypt can write to about your certificate.

## 4. Validate and render

```bash
python3 -m burrow_install validate ~/my-burrow.install.toml
python3 -m burrow_install render ~/my-burrow.install.toml --out ~/my-burrow-render
```

`validate` prints `ok`. `render` prints the files it wrote and the **names** of the secrets it
generated. The output directory must be new or empty, and it must sit outside any git checkout.

`~/my-burrow-render/user-data` and `secrets.env` hold your install's secrets. Keep them private
and do not commit them. Keep `secrets.env` safe: a later re-render with
`--reuse-secrets ~/my-burrow-render/secrets.env` keeps the same values.

## 5. Create the server

Create the Ubuntu 24.04 server and paste the whole of `~/my-burrow-render/user-data` into the
provider's **user data** (cloud-init) field. Add your ssh key in the provider's form, or set
`host.ssh_authorized_key` in the manifest before rendering.

At first boot the server installs Docker, writes the install under `/opt/burrow`, pulls the
images and starts the stack as `burrow-stack.service`. This takes a few minutes.

A hosted render (`install.hosted = true`) or a render with vendor support access (a `[support]`
block), with images not preloaded, keeps its user-data small by fetching its host scripts at first boot from the core commit it was rendered
from, each checked against a sha256 written into user-data. The server needs outbound https at
first boot for this, as it does for the images. The stack starts only after a completed fetch
(`/var/lib/burrow/host-files.ok`); it does not rehash the files on each start. While the fetch
has not completed, `sudo systemctl status burrow-stack` and `/var/lib/burrow/host-files.failed`
name the file that failed.

A download failure is retried without anyone having to act: `burrow-host-files.service` tries
again 30 s later, doubling the wait up to 15 minutes, for up to 24 attempts, and makes the same
attempt again at every boot until a fetch completes. It then finishes first boot by enabling and
starting the stack. A sha256 mismatch stops instead: nothing retries it during that boot, and
each later boot makes one fresh attempt. `sudo systemctl status burrow-host-files` and
`/var/lib/burrow/host-files.retry` show the attempt count and when the next attempt runs. To
retry by hand, run `sudo systemctl start burrow-host-files`.

To compare the installed files with their pins by hand, run
`sudo /opt/burrow/bin/burrow-host-files --verify`. A fork
renders with `--host-files-ref <commit sha>` and `--host-files-url-base <https raw-file URL>` so the
server fetches from the fork instead. By default, first boot fetches the host scripts from the
public core repository's raw-file host, so the default only works while that repository is public.
The fetch sends no credentials, so a private fork must pass a `--host-files-url-base` that the
server can read without authentication, such as a public mirror or an internal file server. A
private repository's raw URL will not work.

## 6. Check it is up

```bash
curl -sS -o /dev/null -w '%{http_code}\n' https://burrow.example.com/health
curl -sS -o /dev/null -w '%{http_code} %{redirect_url}\n' https://burrow.example.com/auth/login
curl -sS -o /dev/null -w '%{http_code}\n' https://auth.burrow.example.com/login
```

The first command prints `200`. The second prints `302 https://burrow.example.com/auth/sign-in`:
Burrow's sign-in page, titled "Sign in · Burrow", whose **Sign in with a passkey** button hands
over to pocket-id on the auth name. The third prints `200`: pocket-id is up.

If `/health` does not answer yet, wait a few minutes. On the server,
`sudo systemctl status burrow-stack` and `sudo cloud-init status --long` show progress.

## 7. Create the owner account and sign in

Sign-in runs through the bundled pocket-id on the auth name. A fresh install has no users, and
pocket-id does not know Burrow yet. One command on the server creates both, using two keys that
already sit in `/opt/burrow/secrets.env`. It copies them into owner-only files without printing
them.

First copy the installer onto the server (Ubuntu 24.04 already has Python 3.12):

```bash
tar -C deployment/installer -cf - burrow_install \
  | ssh ubuntu@burrow.example.com 'sudo mkdir -p /root/burrow-installer && sudo tar -C /root/burrow-installer -xf -'
```

Then create the owner. Use your own email address:

```bash
ssh ubuntu@burrow.example.com 'sudo sh -s' <<'EOF'
set -e
umask 077
mkdir -p /root/burrow-owner && cd /root/burrow-owner
trap 'rm -f api-key oidc-secret' EXIT
sed -n 's/^STATIC_API_KEY=//p' /opt/burrow/secrets.env > api-key
sed -n 's/^OIDC_CLIENT_SECRET=//p' /opt/burrow/secrets.env > oidc-secret
PYTHONPATH=/root/burrow-installer python3 -m burrow_install bootstrap-admin \
  --base https://auth.burrow.example.com --primary burrow.example.com \
  --api-key-file api-key --oidc-secret-file oidc-secret \
  --email you@example.com --link-file sign-in-link
EOF
```

It prints one JSON line containing `"ok": true`, `"admin": "created"` and
`"oidc_client": "created"`. It never prints the key or the link. It deletes its copies of the
two keys when it exits, even on failure, so only `sign-in-link` is left in `/root/burrow-owner`.
Some providers log you in as `root` rather than `ubuntu`; use that user name in both commands.

Read the one-time sign-in link and open it in your browser within 30 minutes:

```bash
ssh ubuntu@burrow.example.com sudo cat /root/burrow-owner/sign-in-link
```

The link signs you in as the owner and lands you in Burrow. **Add a passkey when pocket-id
offers to**: until you configure outgoing mail, the passkey is how you sign in next time.
The link is a credential, so do not share it. Running the `bootstrap-admin` block again
finds the same owner and writes a fresh link.

## No domain yet? Try it on a throwaway VM

You can run the same install on a local VM, using a `.test` name and a private certificate
authority that the install generates at first boot. Nothing is public, and you check it with
`curl` pinned to the install's own root certificate.

You need a VM that takes cloud-init user data and has 4 GB RAM. On a Linux machine with
`/dev/kvm` and podman, core's own scripts in `deployment/installer/proof/` start one (see its
`README.md`). The commands below use them. With another tool, set `addr` and `port` to the VM's
address and its port 443, and replace `guest` with ssh to the VM's `ubuntu` user.

From the core checkout:

```bash
export PYTHONPATH=deployment/installer
id=burrow-try                    # every resource the proof scripts create carries this id
wd=~/$id-vm                      # must contain the id, and sit outside any git checkout
addr=127.0.0.1 port=18443 ssh_port=18022    # pick ports that `ss -ltn` shows free
mkdir -p $wd

sed -e 's/^primary = .*/primary = "burrow-try.test"/' \
    -e 's/^tls = "acme"/tls = "internal"/' \
    -e '/^acme_email = /d' \
    deployment/examples/self-host.install.toml > $wd/try.install.toml
python3 -m burrow_install validate $wd/try.install.toml
python3 -m burrow_install render $wd/try.install.toml --out $wd/render

# Create the VM with $wd/render/user-data as its cloud-init user data.
deployment/installer/proof/vm-up.sh --name $id --workdir $wd --render $wd/render \
  --https-port $port --ssh-port $ssh_port --memory 4G
guest() { deployment/installer/proof/vm-exec.sh --workdir $wd -- "$@"; }
```

Wait for the stack, then fetch the install's **public** root certificate (its key never leaves
the VM) and check the same three URLs as step 6. Never use `curl -k`: the point is that TLS
verifies against the install's own root.

```bash
until guest 'sudo curl -sf -o /dev/null --cacert /opt/burrow/tls/root.crt --resolve burrow-try.test:443:127.0.0.1 https://burrow-try.test/health'; do sleep 10; done
guest sudo cat /opt/burrow/tls/root.crt > $wd/root.crt
pin=(--cacert $wd/root.crt
     --connect-to burrow-try.test:443:$addr:$port
     --connect-to auth.burrow-try.test:443:$addr:$port)
curl -sS "${pin[@]}" -o /dev/null -w '%{http_code}\n' https://burrow-try.test/health
curl -sS "${pin[@]}" -o /dev/null -w '%{http_code} %{redirect_url}\n' https://burrow-try.test/auth/login
curl -sS "${pin[@]}" -o /dev/null -w '%{http_code}\n' https://auth.burrow-try.test/login
```

Expect `200`, `302 https://burrow-try.test/auth/sign-in`, and `200`.

To create the owner, do step 7 inside the VM. The VM does not resolve the `.test` names, and
Python must trust the install's root, so the block adds a hosts entry and `SSL_CERT_FILE`:

```bash
tar -C deployment/installer -cf - burrow_install \
  | guest 'sudo mkdir -p /root/burrow-installer && sudo tar -C /root/burrow-installer -xf -'
guest 'sudo sh -s' <<'EOF'
set -e
umask 077
grep -q 'auth.burrow-try.test' /etc/hosts || echo '127.0.0.1 burrow-try.test auth.burrow-try.test' >> /etc/hosts
mkdir -p /root/burrow-owner && cd /root/burrow-owner
trap 'rm -f api-key oidc-secret' EXIT
sed -n 's/^STATIC_API_KEY=//p' /opt/burrow/secrets.env > api-key
sed -n 's/^OIDC_CLIENT_SECRET=//p' /opt/burrow/secrets.env > oidc-secret
SSL_CERT_FILE=/opt/burrow/tls/root.crt PYTHONPATH=/root/burrow-installer \
  python3 -m burrow_install bootstrap-admin \
  --base https://auth.burrow-try.test --primary burrow-try.test \
  --api-key-file api-key --oidc-secret-file oidc-secret \
  --email you@example.com --link-file sign-in-link
EOF
```

The sign-in link is in the VM at `/root/burrow-owner/sign-in-link`. To open it, copy it into
the workdir, then start Chrome or Chromium with a throwaway profile that sends both `.test` names
to `$addr:$port` (a hosts entry cannot carry the port) and trusts only the certificates that
`openssl` has just verified against the install's root. Run this on the machine that runs the VM:
the port forward listens on 127.0.0.1 there.

```bash
(umask 077; guest sudo cat /root/burrow-owner/sign-in-link > $wd/sign-in-link)
spki=$(for name in burrow-try.test auth.burrow-try.test; do
  openssl s_client -connect $addr:$port -servername $name \
    -CAfile $wd/root.crt -verify_return_error </dev/null 2>/dev/null \
  | openssl x509 -pubkey -noout | openssl pkey -pubin -outform der \
  | openssl dgst -sha256 -binary | base64
done | paste -sd, -)
echo "$spki"    # 47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU= means a certificate did not verify
browser=google-chrome    # or chromium
$browser --user-data-dir="$(mktemp -d)" \
  --host-resolver-rules="MAP burrow-try.test $addr:$port, MAP auth.burrow-try.test $addr:$port" \
  --ignore-certificate-errors-spki-list="$spki" \
  "$(cat $wd/sign-in-link)"
```

Click **Sign in** on the "Sign in to Burrow" page. You land on Burrow's first-run setup
(`/setup/connect-ai`). The link works once; run the bootstrap block again for a fresh one. The
pins name the certificates the install serves now, which it renews about every 12 hours, so
recompute `spki` if the browser later shows a certificate error.

When you are done, remove the VM and everything the scripts created, the workdir with the
sign-in link included:

```bash
deployment/installer/proof/vm-down.sh --name $id --workdir $wd
```

## Container log limits on an install created before log limits

A server rendered now writes `/etc/docker/daemon.json` before Docker starts, setting Docker's
`local` log driver. It rotates and compresses each container's log, keeping at most about 100 MB
per container (5 files of 20 MB), and `docker compose logs` still works. Without it Docker keeps
every log line forever and a busy container can fill the disk.

An install created before this change does not get it by itself:

- The host updater does not write Docker's settings. It only gives the proxy's container (`caddy`)
  the limit, once, with an update of core. Every other container stays as it is.
- Nothing re-renders `compose.yaml` or the user data on a running server.
- Docker applies a log driver only to containers created after it restarts. Existing containers
  keep the unlimited log until they are recreated.

To add the limit to an older install, run this as root on the server. If
`/etc/docker/daemon.json` already exists, merge the `log-driver` line into it instead of
overwriting it. Restarting Docker stops every container for a moment, so pick a quiet time.

```bash
printf '%s\n' '{"log-driver":"local"}' > /etc/docker/daemon.json
systemctl restart docker
cd /opt/burrow && docker compose up -d --force-recreate
systemctl start burrow-updater.service
```

The last line runs the updater once so it reapplies the core version it manages. Afterwards,
`docker inspect -f '{{.HostConfig.LogConfig.Type}}' <container>` prints `local`.

## Stopping and restarting core

When its container is stopped, for an update too, core goes on answering for up to 7 seconds
while requests that already run come to their end (an agent's model call, an upload). Then it
cuts what is left and stops. With nothing running it stops at once.

All of it fits into Docker's default of 10 seconds between the signal to stop and the kill, so
`compose.yaml` needs no setting for it. A smaller `stop_grace_period` cuts core off, and a larger
one changes nothing. If you run core without our `compose.yaml`, keep at least 10 seconds:
`docker stop --time 10`, or `StopTimeout=10` in a Podman quadlet (both are the default).

A stop during a database migration ends core at once, with exit status 1. What the next start does
depends on the migration that was running:

- Most migrations run in a transaction. The database rolls the migration back, it counts as not
  done, and the next start runs it again.
- A few build an index without a transaction, so that the table stays usable meanwhile. The next
  start runs them again, and that repairs or completes what is there.
- One old migration, `20260418120000` (April 2026), has no transaction either and can't be repeated
  once it has changed something. Core then fails at every start with
  `column "document" of relation "chat_canvases" already exists`. On a new install with nothing in
  it yet, stop core, drop and recreate its database `core_platform`, and start core again. On an
  older one you need the backup made before the update. Don't empty the database yourself first:
  follow [Updates](burrow/installs.md#updates), "Releases that cannot be rolled back", which checks
  the backup and saves the current database before it drops anything. Do steps 1 to 3 with the path
  of your backup in place of `pre-update.dump` (the updater only saves that file when **Update now**
  crosses such a release), leave out step 4, and do step 5.

## Runtime plugins

Runtime plugins are **on by default**. Core loads them from `/data/platform/plugins` on its data
volume. The folder is empty at first (core creates it), so nothing runs until a plugin is put
there.

- A plugin runs with **core's full authority**. It compiles into core and can read core's
  environment and database. Loading one is the same trust decision as deploying a core change.
- Only an agent owned by a root-org admin and holding `plugins.manage` can write one.
- Every member can see every plugin record. The plugin record store has no org, space or owner
  column and is not a boundary.
- **To turn them off**, set `[plugins] enabled = false` in your manifest and re-render (see
  [install-manifest.md](../deployment/schema/install-manifest.md)), or set
  `PLATFORM_PLUGINS_DIR=off` in core-platform's environment. An empty or unset value means on.
- An install on an update channel gets this default at its next core update, which recreates
  core (held while a meeting is live).
- The plugin directory's publisher (the `plugin` deploy strategy, ADR 0066) is **off by
  default**. Only the install that runs plugin deploys needs it: set
  `PLUGIN_PUBLISHER_ENABLED=true` in core-platform's environment there.

## Next

- Updates and the host updater: [docs/burrow/installs.md](burrow/installs.md), "Updates".
- Every other manifest setting (memory, voice, meetings, backups, agents, mail):
  [deployment/schema/install-manifest.md](../deployment/schema/install-manifest.md).
- Chat uploads made before core task `01a15070` that went missing after a restart or
  update: [docs/runbooks/installer-chat-uploads.md](runbooks/installer-chat-uploads.md),
  "Recovering uploads lost before the fix". Do not prune Docker volumes first.
