# Upgrading an install's Postgres image on purpose

An installer-rendered install runs its database as the `core-postgres`
service. This runbook covers moving that service to a different **pg16** image
on purpose: a new digest of the same major version, which may sit on a
different Debian base and C library. Doing that safely needs a backup, a check
of collation versions, and usually a `REINDEX`.

A **major** Postgres version change (pg16 to pg17) is out of scope. That is a
dump and restore into a new data directory. Do not do it by changing the image.

## Why the image is pinned

**The rule: a stateful service is pinned by digest and is never auto-updated.**
`core-postgres` changes image only through the steps below.

- `burrow_install/registry.py` pins `POSTGRES_IMAGE` as
  `docker.io/pgvector/pgvector:pg16@sha256:<index digest>`. That is the
  multi-arch index, covering linux/amd64 and linux/arm64. The backup helper
  image (`HELPER_IMAGE` in `backup.conf`) is the same string.
- The `pg16` tag moves. On 2026-12-08 an upstream republish of the pg16 tag
  moved its base from Debian 12 to 13 (glibc 2.36 to 2.41).
- glibc 2.28 and later changed string collation for many locales. A data
  directory initialised under one glibc and opened under another can have
  b-tree indexes on text columns that are silently mis-ordered. Postgres warns
  about a collation version mismatch, but it does not fix the indexes.
- The host updater never moves the database. It recreates `core-platform`
  only, with `--no-deps` (`updater/burrow_update.py`, `db_safe`).
- An existing install keeps the database image it runs. Every path that
  brings an existing install up from a compose.yaml checks the running
  `core-postgres` first (`burrow_install/db_image.py`). The paths are `setup
  run up`, `setup run migrate`, `burrow_install support enable-host` and
  `bin/burrow-migrate`. When the running image is not the one compose.yaml
  names, the path:
  - rewrites `core-postgres`'s `image:` line in the compose.yaml it leaves on
    disk to the running image, using the reference the container was created
    from (or its repo digest), so the next plain `docker compose up`, such as
    the stack unit at boot, leaves the database alone;
  - brings up every other service as usual, and never pulls, stops, removes
    or recreates `core-postgres`. `bin/burrow-migrate` restarts the whole
    stack under its new unit name, so `core-postgres` comes back on that same
    image;
  - prints one notice that names the running digest and points here.
- A Mac `setup run render` writes the pin into compose.yaml again. The next
  `setup run up` keeps the running image again and repeats the notice. To
  silence the notice without upgrading, pin the running image in the
  manifest:

  ```toml
  [images.refs]
  core-postgres = "docker.io/pgvector/pgvector@sha256:<running digest>"
  ```

  If the container was created from the `pg16` tag, the next `up` restarts it
  once, on the same image, because the image string changed. Do that in a
  quiet moment.
- The paths fail closed only when the running image cannot be read
  (`db_image_unreadable`). Nothing is changed in that case.

Nothing in this runbook runs by itself. Each step is an operator action, in a
maintenance window, on one install at a time.

## 1. Choose the new digest by a registry read only

Read the index digest without pulling, from any machine:

```sh
docker buildx imagetools inspect docker.io/pgvector/pgvector:pg16
# or: skopeo inspect --raw docker://docker.io/pgvector/pgvector:pg16 | sha256sum
```

- Use the **index** digest at the top of the output, never a single-platform
  manifest digest. Mac installs are arm64; most servers are amd64.
- Confirm the index lists both `linux/amd64` and `linux/arm64`.
- Record the digest, the UTC time you read it, and the base it reports. The
  image config's `PG_VERSION` ends in `pgdg12` on Debian 12 and `pgdg13` on
  Debian 13.

## 2. Take a backup and prove it restores

Do not continue until a restore has succeeded.

- **Server installs:** run `/opt/burrow/bin/burrow-backup`, then
  `/opt/burrow/bin/burrow-restore-drill <backup dir>`. The drill must print
  `restored <db> <rows>` for every database and exit 0.
- **Mac installs:** run the backup job once (`setup run backup` installs and
  runs it; dumps land in `~/BurrowBackups/<name>/`). Check every dump with
  `pg_restore --list` (the job does this), and keep a copy off the machine.

## 3. Compare the C libraries and record the collation state

Find out whether the libc changes. For the running image:

```sh
docker exec core-postgres ldd --version | head -n 1
docker exec core-postgres cat /etc/debian_version
```

For the new image, read its base from step 1. Or, once it is pulled during the
window, run `docker run --rm --entrypoint ldd <new ref> --version`.

Record each database's collation and versions. Keep this output with the
change record:

```sh
docker exec core-postgres psql -U core_platform -d postgres -c \
  "SELECT datname, datcollate, datctype, datcollversion,
          pg_database_collation_actual_version(oid) AS actual_version
     FROM pg_database ORDER BY datname;"
```

List the indexes that depend on a libc collation. Run this in **every**
database (`core_platform`, `memory` and `pocketid` where they exist, plus
`postgres` and `template1`):

```sql
SELECT i.indrelid::regclass  AS table_name,
       i.indexrelid::regclass AS index_name,
       c.collname
  FROM pg_index i
  JOIN pg_attribute a ON a.attrelid = i.indexrelid
  JOIN pg_collation c ON c.oid = a.attcollation
 WHERE (c.collprovider = 'c' AND c.collname NOT IN ('C', 'POSIX'))
    OR (c.collprovider = 'd'
        AND (SELECT datcollate FROM pg_database
              WHERE datname = current_database()) NOT IN ('C', 'POSIX'))
 ORDER BY 1, 2;
```

- **The glibc version is the same** in both images: no index is affected. Skip
  the `REINDEX` in step 5. Still run the `REFRESH COLLATION VERSION` step only
  if step 6 shows a mismatch warning.
- **It differs and the list is empty:** step 5 is a no-op. Still refresh the
  collation versions.
- **It differs and the list is not empty:** plan a window long enough to
  `REINDEX` every index listed.

Optional, read-only, before deciding a `REINDEX` is unnecessary: export the
distinct values of each listed index's columns sorted under the old image.
Sort the same list under the new image's libc and compare. Any difference
means the index must be rebuilt.

## 4. Point the install at the new image

In the window, set the new image in the manifest:

```toml
[images.refs]
core-postgres = "docker.io/pgvector/pgvector@sha256:<new index digest>"
```

Then re-render, and replace the database container on purpose. While the old
container runs, `setup run up` would keep it on its image (and name that image
in compose.yaml again), so the deliberate step is to remove that container
first, with plain `docker compose` commands. Its data volume
(`core-postgres-data`) is kept: `rm` without `-v` never deletes a volume.

- **Mac:** `setup run render`, then from the install dir
  (`~/burrow/<name>`) run the commands below.
- **Server installs:** re-render to a scratch directory, and copy only the
  `core-postgres` `image:` line into `/opt/burrow/compose.yaml`. Then, as
  root, run the commands below from `/opt/burrow`.

```sh
docker compose stop        # every service: nothing writes during the window
docker compose rm -f core-postgres
docker compose up -d --no-deps core-postgres
```

Only the database starts, on the image you chose. Nothing writes to it until
step 7 brings the rest back.

Wait until Postgres answers:

```sh
docker compose exec core-postgres pg_isready -U core_platform
```

## 5. Rebuild the affected indexes

For each database, rebuild every index from the step 3 list:

```sh
docker exec core-postgres psql -U core_platform -d <db> -c 'REINDEX INDEX <index_name>;'
```

Or rebuild the whole database. This is simpler but locks longer:

```sh
docker exec core-postgres psql -U core_platform -d <db> -c 'REINDEX DATABASE <db>;'
```

## 6. Refresh the recorded collation versions

Run this for every database, **including `template1` and `postgres`**:

```sh
for db in core_platform memory pocketid postgres template1; do
  docker exec core-postgres psql -U core_platform -d postgres \
    -c "ALTER DATABASE $db REFRESH COLLATION VERSION;"
done
```

Skip a database that does not exist on this install. Then re-run the
`pg_database` query from step 3: `datcollversion` must equal
`actual_version` everywhere. Read the logs and confirm that no
`collation version mismatch` warning remains:

```sh
docker compose logs --since 15m core-postgres | grep -i 'collation version' || echo clean
```

## 7. Bring the rest back and verify

- **Mac:** `setup run up`, then `setup run verify`. No notice this time: the
  running `core-postgres` carries the digest compose.yaml names.
- **Server installs:** `docker compose up -d`. Check `/health`, sign in, and
  open a few channels with long histories (their ordering uses text indexes).

Take a fresh backup on the new image (step 2) and keep the pre-upgrade backup
until it has been verified.

## Rolling back

Keep the old digest from step 3's record. Rolling back is the same procedure
in reverse: set `images.refs.core-postgres` to the old digest, re-render, bring
`core-postgres` up, `REINDEX` the same indexes, and refresh the collation
versions. If anything was written under the new libc, the indexes it touched
must be rebuilt again. When in doubt, restore the step 2 backup into a fresh
data directory on the old image.
