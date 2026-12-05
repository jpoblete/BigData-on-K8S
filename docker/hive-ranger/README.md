# Hive + Ranger Hive plugin image (`secure` and `warehouse`)

Stock `apache/hive:nightly` does not ship Ranger jars. This image layers the Ranger Hive plugin (built from Ranger
master for the Hive 4 API) onto `apache/hive`. Both profiles pull `jpoblete73/hive-ranger:4-nightly` (public on
Docker Hub), pinned by digest in `overlays/<profile>/hiveserver2-ranger/kustomization.yaml`.

## Build and publish

```bash
cd docker/hive-ranger
./build-ranger-hive-plugin.sh          # git + Maven (Java 17), in Docker; fills dist/jars
docker buildx build --platform linux/amd64 --build-arg HIVE_BASE=apache/hive@<digest HMS runs> \
  -t jpoblete73/hive-ranger:4-nightly --push .
```

Then update the digest in both kustomizations. `build-ranger-hive-plugin.sh` patches the Ranger source so a null
action type (Hive 4 sends none for `USE <db>`) maps to `OTHER` instead of throwing a NullPointerException.

When the Hive build has a `hive-beeline-*-standalone.jar`, the image moves it to `/opt/hive/beeline-client/` (off
the HiveServer2 classpath) and replaces `/opt/hive/bin/beeline` with a wrapper that runs it. Otherwise the stock
`bin/beeline` stays.

## Deploy

Nothing to do by hand: `./hiveCtl.sh start secure|warehouse` starts Ranger, creates `<profile>_hive` and the lab
policies (`scripts/ranger-bootstrap-hive.sh`), and starts HiveServer2 with this image. See
[docs/secure-ranger.md](../../docs/secure-ranger.md).
