# Keeping a Quantumnet baker's tz6 key rotating by itself

We run a baker on Quantumnet, Nomadic Labs' post-quantum shownet. The tz6 (XMSS)
consensus key there can only sign about 131,000 times, roughly four days of baking,
and then it is dead. Nomadic's docs explain all of that well, so this repo does not
repeat them. Read the [tutorial](https://quantumnet-tutorial.pqpark.dal.nomadic-labs.com/)
and the [key rotation runbook](https://tz6-key-rotation.pqpark.dal.nomadic-labs.com) first.

What this repo adds is the part the docs leave to you: a script that rotates the key on
its own, and a few things we learned running it since late September 2026.

## What we learned

- **You don't have to babysit it.** Keep a spare key loaded in the baker at all times.
  When the active key gets low, register the spare. When the spare activates, load the
  next one. Our baker has done this on its own since 9/29, about every three days, and
  has never been deactivated.
- **Rotate much earlier than the runbook's 1,200 slots.** That is 40 minutes of margin
  at a normal burn rate. We register the spare with a day of signatures left. Nothing is
  lost by rotating early; the signatures left in the old key were never worth anything.
- **The burn rate is not fixed.** Every extra round costs the key another signature.
  During a network stall in October 2026, blocks went to rounds 30-50 and our key burned
  about 14 signatures per level instead of 2. At that rate the runbook's 1,200-slot margin
  runs out before the new key activates. The script measures the real burn rate and keeps
  a floor in slots, not minutes.
- **Each rotation costs one baker restart**, about a minute of missed attestations.
  Nomadic's own bakers pay the same. We looked for a way around it and found none: the
  baker reads its keys once at startup, so a new key only gets in with a restart.
- **The bakers that died here died in ordinary ways.** One ran its key dry three times.
  One did a rotation that never landed on-chain. One re-registered an old key. Details in
  [docs/NOTES.md](docs/NOTES.md).

## What's in here

- `xmss_rotate.sh` - the script. A systemd timer runs it every 10 minutes. Most runs it
  does nothing. When needed it generates the next key, registers it, or restarts the baker
  with the new key list, one step per run.
- `xmss-rotate.example` - the config. Copy it to `/etc/default/xmss-rotate` and set your
  tz5 address and paths.
- `install.sh` - puts the script and timer in place.

## Using it with your baker

This assumes Nomadic's tutorial layout: `/opt/pqnet`, the `octez-pq` build, the baker as a
systemd unit running as its own user. We run Ubuntu 24.04. Needs `jq`, `curl` and `flock`.

1. Make the baker read its key list from a file, so the script can change it:
   ```
   # /opt/pqnet/baker_keys  (owned by the baker user)
   BAKER_KEYS="mykey consensus-1"

   # systemctl edit pqnet-baker
   [Service]
   EnvironmentFile=/opt/pqnet/baker_keys
   ExecStart=
   ExecStart=/opt/pqnet/bin/octez-baker --base-dir /opt/pqnet/client --endpoint http://127.0.0.1:18732 run with local node /opt/pqnet/l1 $BAKER_KEYS --dal-node http://127.0.0.1:10733 --liquidity-baking-toggle-vote pass
   ```
   Put your own active key alias in place of `consensus-1`. If you already have an unused
   spare loaded, list it too; the script keeps any loaded key that has never signed as the spare.
2. `cp xmss-rotate.example /etc/default/xmss-rotate` and set `DELEGATE`.
3. `sudo ./install.sh`. It installs the script and timer and prints a status line. If that
   shows your active key, its slot count and `action=IDLE` (or `PREPARE` when no spare is
   loaded yet), run `systemctl enable --now xmss-rotate.timer`. The first run generates a
   spare and restarts the baker once.
4. `xmss_rotate.sh status` any time. `dry-run` shows what it would do without doing it.

If anything fails, it alerts (optional Discord webhook), creates `/opt/pqnet/rotate.disabled`
and stops. Look, fix, delete that file. It never retries a key operation on its own, and it
only ever writes the live wallet while the baker is stopped.

Our baker runs an earlier version of this script that has done eight rotations on its own
(the latest on 2026-10-24). This copy moves the paths into a config file and adds what we
learned since: the slot floor, the measured burn rate, the slow-chain check and a guard
against a half-finished merge. This exact file has not done a rotation yet. Read it before
you trust it.

**Questions or something broke?** Open an issue. If you run this on your own baker, an
issue saying so, and how it went, would be useful to the next person.

## License

MIT, see [LICENSE](LICENSE). No warranty: these are keys that, handled wrong, can sign the
same slot twice, so test on a throwaway setup first.
