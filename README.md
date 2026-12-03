# tezos-xmss-rotation

Automatic tz6 (XMSS) consensus key rotation for a Tezos Quantumnet baker.

A tz6 key can only sign a fixed number of times. When it runs out, the baker stops.
This script keeps a spare key loaded, registers it before the active key runs low,
and switches the baker over when the new key activates.

Start with Nomadic Labs' [Quantumnet tutorial](https://quantumnet-tutorial.pqpark.dal.nomadic-labs.com/)
and [key rotation runbook](https://tz6-key-rotation.pqpark.dal.nomadic-labs.com).

## Files

- `xmss_rotate.sh` - the rotation script, run by a systemd timer every 10 minutes
- `xmss-rotate.example` - config, copy to `/etc/default/xmss-rotate`
- `install.sh` - installs the script and timer
- `docs/DOCKER.md` - setup when the baker runs in Docker

## The one hard rule

**Never restore, copy, rsync or snapshot-roll-back the wallet directory** (`/opt/pqnet/client`).
Each tz6 key's slot counter lives in `xmss_slots` there. An older copy has lower counters, and
the baker would sign slots it already used. That is a forgery risk, not just downtime. This
includes VPS snapshot restores. If you lose the wallet, generate new keys; do not restore one.
The script checks every key's counter on each run: if one ever goes down, it stops the
baker, pauses and alerts.

## What to expect

- The baker restarts **once per rotation** (to load the new spare key), about 1-3 minutes
  without signing while it reloads the tz6 keys.
- Rotations happen every few days (a key lasts ~3.5-4.5 days on Quantumnet).
- Registering the new key is a normal operation from your manager key, so the manager
  needs a little tez for fees.

## Requirements

- Linux with **systemd** (the script runs from a systemd timer, also in Docker mode), root, `sudo`
- `bash`, `jq`, `curl`, `flock` (util-linux), `timeout`/`stat`/`date` (GNU coreutils), GNU `grep` (`-P`), `awk`
- Docker mode only: `docker` on the host, and the baker image already pulled
- Consensus keys must be **unencrypted** in the wallet and named `consensus-N` (the script
  counts up from the highest N). Your manager can be any alias (`MANAGER=`).
- If your current key was generated with a non-default `--xmss-slot-end`, add a line
  `<alias> <last slot>` to `/opt/pqnet/xmss_ends` before you start. Keys not listed there
  are assumed to end at 131071 (status marks that as ASSUMED). Keys the script generates are
  added automatically.

## Setup

Assumes the tutorial layout (`/opt/pqnet`, baker as a systemd unit).

1. Have the baker read its keys from a file:
   ```
   # /opt/pqnet/baker_keys
   BAKER_KEYS="mykey consensus-1"

   # systemctl edit pqnet-baker
   [Service]
   EnvironmentFile=/opt/pqnet/baker_keys
   ExecStart=
   ExecStart=/opt/pqnet/bin/octez-baker --base-dir /opt/pqnet/client --endpoint http://127.0.0.1:18732 run with local node /opt/pqnet/l1 $BAKER_KEYS --dal-node http://127.0.0.1:10733 --liquidity-baking-toggle-vote pass
   ```
   Use your own active key alias in place of `consensus-1`.
2. `cp xmss-rotate.example /etc/default/xmss-rotate && chmod 600 /etc/default/xmss-rotate`, then
   set `DELEGATE` (and `WEBHOOK_URL` if you want alerts; the 600 keeps that URL private).
3. `sudo ./install.sh`, check the status line it prints, then
   `systemctl enable --now xmss-rotate.timer`.

`xmss_rotate.sh status` shows the current state. `xmss_rotate.sh dry-run` shows what it would do.

If a step fails, the script stops, creates `/opt/pqnet/rotate.disabled` and (optionally)
posts to a Discord webhook. **While paused, nothing rotates**: with the defaults you have
about 24 hours of key left when it registers, so the script re-alerts every 4 hours
(`REMIND_HOURS`) with the slots remaining. Fix the problem and delete that file to resume.
Without a webhook the alerts only go to the journal (`journalctl -u xmss-rotate`), so set
one or watch the journal.

Every `octez-client` call has a timeout (`CL_TIMEOUT`, 300 s). A timed-out registration may
still land on-chain, so check the delegate's pending consensus key before resuming.

## Questions

Reach out on X: [@handlesswallace](https://x.com/handlesswallace)

## License

MIT, see [LICENSE](LICENSE). No warranty. Test on a throwaway setup first.
