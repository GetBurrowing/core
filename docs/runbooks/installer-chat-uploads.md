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
