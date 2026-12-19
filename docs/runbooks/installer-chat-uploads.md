# Chat uploads on an installer install

Chat uploads live in the `core-data` volume under `/data/platform/chat_uploads`
(task `01a15070`). The nightly `bin/burrow-backup` tars every volume in
`backup.conf` `VOLUMES`, so `<install>_core-data.tar.gz` in each backup carries
the uploads. Its `MANIFEST` has a line

    uploads <install>_core-data files <n>

and `bin/burrow-restore-drill <backup dir>` checks it, printing

    verified uploads <install>_core-data <n>

or `error: uploads <install>_core-data has <got> files, manifest says <want>`
(exit 1). Backups taken before this change have no `uploads` line; they drill
as before.

Paths below use `/opt/burrow` for the install directory and `<install>` for
the compose project name (the prefix on the volume names, see
`docker volume ls`). `<backup dir>/<stamp>` is one backup snapshot; for an
s3-compatible target, copy that prefix down to the host first.

## Check a backup holds the uploads

    grep '^uploads ' <backup dir>/<stamp>/MANIFEST
    sudo /opt/burrow/bin/burrow-restore-drill <backup dir> <stamp>

The drill restores into a temp dir and a throwaway database only. It never
touches the running install.

## Restoring uploads from a backup

This replaces the contents of the `core-data` volume with the backup's. Nothing
here runs on its own; do each step by hand.

1. Stop the stack:

       cd /opt/burrow && sudo docker compose stop

2. Extract the backup into the `core-data` volume with a helper container. Use
   the install's own helper image (`HELPER_IMAGE` in `/opt/burrow/backup.conf`).
   `--same-owner` keeps the uid 1000 ownership the tarball recorded, which the
   app runs as:

       sudo docker run --rm -i \
         -v <install>_core-data:/dst \
         --entrypoint tar <helper image> \
         --same-owner -xzpf - -C /dst \
         < <backup dir>/<stamp>/<install>_core-data.tar.gz

   Then confirm ownership and the count against `MANIFEST`:

       sudo docker run --rm -v <install>_core-data:/dst --entrypoint sh <helper image> \
         -c 'stat -c "%u:%g" /dst/chat_uploads; find /dst/chat_uploads -type f | wc -l'

   If the owner is not `1000:1000`, fix it before starting:

       sudo docker run --rm -v <install>_core-data:/dst --entrypoint chown <helper image> \
         -R 1000:1000 /dst/chat_uploads

3. Start the stack:

       cd /opt/burrow && sudo docker compose up -d

To restore only the uploads and leave the rest of `core-data` as it is, add
`./chat_uploads` after `-C /dst` in step 2 so tar extracts that path only.

## Installs that bind a host folder at the uploads path

The compose backup covers named volumes only, and of those only `core-data`
carries uploads. An install whose compose override binds a host directory at
`/data/platform/chat_uploads` keeps its uploads outside every volume the
backup reads: its `MANIFEST` `uploads` line counts only what sits in the
volume under the bind (usually 0), not the host folder. That install must back
the folder up itself with its own job. (`HOST_DIRS` in `backup.conf` is
written by the render, so a hand edit there does not survive the next render.)

## An uploads dir the app cannot write

The app runs as uid 1000. If `/data/platform/chat_uploads` is root-owned (a
`core-data` volume made before the image created that directory can hold one),
the platform refuses to start, and the boot check error ends with a one-line
fix:

    docker run --rm -v <install name>_core-data:/data/platform alpine chown 1000:1000 /data/platform /data/platform/chat_uploads

Run that line on the host, then start the stack again. For a bind-mounted
host folder, `chown 1000:1000` the host folder itself instead.

## Recovering uploads lost before the fix

### Get the tool

An install that existed before this fix does not have
`bin/burrow-recover-uploads`, and nothing puts it there on its own:

- The updater replaces images and its own `bin/burrow-update`, nothing else.
- `bin/burrow-host-files` (hosted and vendor-support renders) fetches the
  file list baked into it at render time, from the core commit that render
  was made from, and only at first boot. An existing hosted install does not
  re-fetch, and a re-run would fetch the old commit's list, which has no
  `burrow-recover-uploads`. There is no host-files refresh command.
- A single-host render's files reach the server through cloud-init
  user-data, which runs at first boot only. Rendering again does not reach a
  running server.
- An install managed by the `setup` CLI with a backup target gets it from
  `setup run render`, which rewrites the install's files. The `mac` target
  does not render it at all: run the repo copy,
  `deployment/installer/backup/burrow-recover-uploads.sh`, with
  `BURROW_CORE_DATA_VOLUME` set.

So on an existing single-host install, hosted ones included, fetch it pinned
to the core commit the install now runs (the core image's revision label,
which names a commit with the fix once the updater has pulled a fixed
image):

    cd /opt/burrow && sudo docker inspect \
      --format '{{ index .Config.Labels "org.opencontainers.image.revision" }}' \
      "$(sudo docker compose ps -q core-platform)"

    sudo curl --fail --proto '=https' --location -o /opt/burrow/bin/burrow-recover-uploads \
      https://raw.githubusercontent.com/GetBurrowing/core/<ref>/deployment/installer/backup/burrow-recover-uploads.sh
    sudo chmod +x /opt/burrow/bin/burrow-recover-uploads

`<ref>` is the 40-hex commit the first command printed. On an install with no
backup job there is no `backup.conf` to read, so set
`BURROW_CORE_DATA_VOLUME=<install>_core-data` when you run it (the helper
image then defaults to `busybox:1.36`; `BURROW_RECOVER_HELPER_IMAGE` overrides
it).

### Why it happened

Core images before task `01a15070` declared `VOLUME /data/platform/chat_uploads`.
Docker gave that path its own anonymous volume, so uploads never reached
`core-data` and no backup carried them. The stack unit's `ExecStop` runs
`docker compose down`, and every `down` left that anonymous volume dangling
with its uploads inside; the next `up` made a fresh, empty one. The first
`up -d` onto a fixed image does the same to the volume in use at that moment
(measured on Docker 29.8 / compose 5.5: a recreate onto an image without the
`VOLUME` drops the anonymous mount). After that, uploads written before the
fix sit in one or more dangling volumes with 64-hex names. Nothing copies
them forward on its own, so an operator does it with
`bin/burrow-recover-uploads`. Nothing runs that script automatically.

### List the candidates

    sudo /opt/burrow/bin/burrow-recover-uploads

It mounts each dangling volume read-only in a throwaway helper container and
prints the ones whose top level holds an uploads directory (`chat`, `files`,
`agent-avatars`, `install-branding` or `prototypes`), one line each:

    <volume> files <n> kib <size> newest <utc time>

then `candidates <n>` and the copy target. List mode writes nothing.

The copy target is `STATUS_VOLUME` from `/opt/burrow/backup.conf`
(`<install>_core-data`). To name it yourself, set
`BURROW_CORE_DATA_VOLUME=<install>_core-data`. The helper image is
`HELPER_IMAGE` from the same file; `BURROW_RECOVER_HELPER_IMAGE` overrides it.

### Copy one back

Run it once for each listed volume. The stack can stay up, because upload
paths are id-unique:

    sudo /opt/burrow/bin/burrow-recover-uploads --copy <volume>

It copies into `<install>_core-data` under `chat_uploads/`, file by file,
with `cp -an`: no-clobber, so a file already in `core-data` is skipped and
never replaced, and owner, mode and mtime are kept (uid 1000 stays 1000). It
prints

    copied <n> skipped <n> failed <n>

and exits non-zero if any file failed. It refuses (exit 2) when the core-data
volume does not exist, when the source is the core-data volume itself, and
when the source does not look like an uploads root. Running it again is safe:
everything already copied is skipped.

### Check an attachment loads again

1. Count what landed, and check the owner:

       sudo docker run --rm -v <install>_core-data:/dst:ro --entrypoint sh <helper image> \
         -c 'stat -c "%u:%g" /dst/chat_uploads; find /dst/chat_uploads -type f | wc -l'

2. Pick an attachment from before the fix and check its file is on disk:

       cd /opt/burrow && sudo docker compose exec core-postgres \
         psql -U <postgres user> -d <core database> -Atc \
         "select id, storage_key from chat_attachments order by inserted_at limit 5"
       sudo docker compose exec core-platform \
         test -f /data/platform/chat_uploads/<storage key> && echo present

3. Open `https://<your install>/chat/attachments/<id>` signed in as a member
   of that space (or click the attachment in its message). It should load,
   not 404.

### Do not prune these volumes

Do not run `docker volume prune` or `docker system prune --volumes` on an
install that ran an image from before the fix: those dangling volumes may be
the only copy of the uploads. `bin/burrow-recover-uploads` never deletes
anything. Delete a recovered volume by hand, by its exact name, and only after
you have checked the copy as above:

    sudo docker volume rm <volume>
