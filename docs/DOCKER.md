# Running the rotation against a baker in Docker

The script normally controls a systemd unit. If your baker runs as a container instead
(Nomadic's docker tutorial layout or similar), set `BAKER_CONTAINER` in
`/etc/default/xmss-rotate` and the script switches to:

- `docker stop -t 30` / `docker start` instead of `systemctl stop/start`
- `docker logs --since` instead of `journalctl` to confirm the baker is injecting again
- `octez-client` in a throwaway container of `DOCKER_IMAGE`, with only the wallet dir that
  call needs mounted (the live `$PQ/client`, or the staging dir for a new key), on
  `DOCKER_NET`, talking to `CLIENT_RPC`

The image in `DOCKER_IMAGE` must already be pulled (the script does not pull it). Each client
container is capped (`CLIENT_CPUS`, default 1; `CLIENT_MEM`, default 1g; 256 processes) so a
misbehaving client cannot starve the baker or anything else on the host. It is named
`xmss-rotate-cl-*` and removed if it hits `CL_TIMEOUT`.

The script itself still runs on the host as root from the systemd timer, and still reads the
wallet JSON files directly from `$PQ/client`. `RPC` must be the node RPC as reachable from the
host (publish it on 127.0.0.1).

## The container must read its keys from a file

The key list cannot live in the container's command, because the script changes it. Start the
baker through a shell that sources the keys file from the mounted dir:

```
# $PQ/baker_keys on the host, owned by RUN_AS (the host user with the image's uid, 1000 for tezos/tezos)
BAKER_KEYS="mykey consensus-1"

docker run -d --name pq-baker --restart unless-stopped --network pqnet \
  -v $PQ:/home/tezos/pqnet -v pqnet-l1:/home/tezos/pqnet/l1 -w /home/tezos/pqnet \
  --entrypoint /bin/sh tezos/tezos:octez-pq-871f30cb -c \
  '. ./baker_keys && exec octez-baker --base-dir client --endpoint http://pq-l1:8732 run with local node l1 $BAKER_KEYS --dal-node http://pq-dal:10733 --liquidity-baking-toggle-vote pass'
```

`exec` matters: it makes the baker PID 1 so `docker stop` reaches it with SIGTERM.

Example config:

```
DELEGATE=tz5...
PQ=/home/organist/pqnet-tezos
RUN_AS=organist
RPC=http://127.0.0.1:18732
KEYS_FILE=/home/organist/pqnet-tezos/baker_keys
BAKER_CONTAINER=pq-baker
DOCKER_IMAGE=tezos/tezos:octez-pq-871f30cb
DOCKER_NET=pqnet
CLIENT_RPC=http://pq-l1:8732
```

The same safety rules apply: the live wallet is only written while the container is stopped.
Never `docker cp` or back up the wallet directory; a restored copy has stale XMSS counters.
