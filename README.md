# tz6 (XMSS) key rotation for Quantumnet bakers

A short guide, plus the script we use, for keeping a baker alive on the Tezos
post-quantum shownet (Quantumnet) without babysitting its consensus key.

Since late September our baker has rotated its tz6 key about every 3.2 days. Every
rotation since 9/29 happened with nobody touching it, the baker has never been
deactivated, and it is the largest baker on the network outside Nomadic's own cluster.
Several bakers dropped off the network in its first month; the two that kept trying
both died around key events. This writes down what we learned
so others don't have to learn it the same way.

> Quantumnet is an experimental Nomadic Labs shownet. Parameters (key size, cycle length,
> even the signature scheme) may change before anything like this reaches mainnet.
> The habits should transfer. The exact numbers may not.

Nomadic's own docs are the primary source and worth reading first: the
[tutorial](https://quantumnet-tutorial.pqpark.dal.nomadic-labs.com/) and the
[tz6 key rotation runbook](https://tz6-key-rotation.pqpark.dal.nomadic-labs.com).
This repo is one baker's operational take on top of them.

## The three facts that change how you bake

1. **A tz6 key can only sign a fixed number of times.** XMSS is a stateful,
   hash-based one-time-signature scheme. A key made with `--xmss-slot-end 131071`
   has 131,072 signatures. A baker spends about 2 per level at round 0 (we measure ~2.2),
   **plus one more for every extra round**. At 6 s blocks that is a key life of roughly
   4-4.5 days; Nomadic quotes ~3 per level and ~3 days. During a network stall in
   October 2026, with blocks reaching rounds 30-50, our key burned ~14 signatures per level.
   When a key runs out, the baker logs an error and stops signing, **but the systemd unit
   stays "active"**. Watch the slot counter and the chain, not the service.
2. **A new consensus key takes effect only after `consensus_rights_delay + 1` cycles.**
   On Quantumnet that is 3 cycles = 30 minutes. On mainnet-length cycles (~1 day) it
   would be ~3 days, most of the life of a key. So **the next key always has to be
   registered before the current one gets low**.
3. **Never restore or copy a wallet that holds a tz6 key.** The signature counter
   lives in `<base-dir>/xmss_slots`. Octez writes `slot + 1` *before* it signs, so a
   crash never replays a slot, but restoring an old copy rewinds the counter and the key
   will reuse one-time signatures it has already spent (forgery risk). This includes
   re-importing: `import secret key ... "unencrypted:xmsk...?xmss_slot=N" --force` sets
   the counter to exactly N, **even if N is lower than the real value, with no warning**
   (we tested this on a throwaway wallet). Your old backup/snapshot/restore habits are now
   the dangerous move.

## Rotating by hand

```bash
C="octez-client --base-dir /opt/pqnet/client --endpoint http://127.0.0.1:18732"

# how many signatures are left: compare "slot" for your key's uri with its slot-end
jq . /opt/pqnet/client/xmss_slots

# 1. stop the baker, then make the next key (new alias every time; never reuse an old one)
systemctl stop pqnet-baker
$C gen keys consensus-2 --sig xmss --xmss-slot-start 0 --xmss-slot-end 131071

# 2. start the baker holding BOTH keys, so it can sign with whichever is active
octez-baker ... run with local node /opt/pqnet/l1 mykey consensus-1 consensus-2 ...

# 3. register the new key (a normal manager op signed by the tz5; burns no XMSS signature)
$C set consensus key for mykey to consensus-2

# 4. confirm it is pending and note the activation cycle
curl -s http://127.0.0.1:18732/chains/main/blocks/head/context/delegates/<tz5>/consensus_key | jq
```

Do it with **at least a day of signatures left**. Nomadic's runbook rotates at
~1,200 slots (~40 min). That works if nothing goes wrong, but leaves no time to fix
anything that does.

Why stop the baker in step 1: `gen keys` rewrites `xmss_slots`, the same file the running
baker is updating on every signature. Nomadic's tutorial generates with the baker running
and octez holds a wallet lock, so it is probably fine, but we have not verified that the
slot update happens inside that lock, and step 2 restarts the baker anyway. The script
below avoids the question by generating into a separate `--base-dir` and merging while
the baker is stopped.

Loaded keys cost RAM: about 345 MB per tz6 key (Merkle tree), so active + spare is
~700 MB. That is not a leak. Each key also takes ~9 s to warm up on start.

## The script

`xmss_rotate.sh` runs from a 10-minute systemd timer and keeps one unused spare key
loaded in the baker at all times:

| State | When | What it does |
|---|---|---|
| PREPARE | no spare loaded, or a retired key still loaded | generates the next `consensus-N` in a staging wallet while the baker runs, stops the baker, merges the key into the live wallet, verifies every existing counter is unchanged, writes `BAKER_KEYS="<manager> <active> <spare>"`, starts the baker, waits until it injects again |
| REGISTER | active key has < 24 h of signatures left, or fewer than 4x the activation lead in slots at the measured burn rate | `set consensus key` to the spare. No restart, the baker already holds it |
| WAIT | a replacement is pending | nothing. After activation the next run PREPAREs |

Safety rules it enforces:
- the live wallet is only written while the baker is **stopped**
- key aliases only count up and are never re-registered (tracked in `/var/lib/xmss-rotate/registered`)
- the rollback copy of the wallet is deleted before the baker restarts; if a crash leaves
  one behind, the next run refuses to do anything until a person has looked
- key operations are **never retried automatically**. Any failure sends an alert
  (optional Discord webhook) and **pauses the script** by creating `rotate.disabled`;
  remove that file to resume once you have looked
- it alerts and pauses if a pending key is not loaded in the baker (the baker would
  stop signing the moment that key activates)
- it measures the real burn rate between runs and never lets the active key drop below
  4x the activation lead in slots, whatever `ROTATE_MIN` says. Do not set `ROTATE_MIN`
  to less than a few hours; the wall-clock estimate is only as good as the burn rate,
  and high rounds can multiply it
- `touch /opt/pqnet/rotate.disabled` pauses it by hand

**Cost:** one baker restart per rotation. On our baker that shows up as ~1 minute of
missed attestations (~10 levels, 9-13% of a 100-block cycle) in the cycle the new key
activates. Spread over a ~3.2-day key life that is ~0.02%.

**Honest totals:** since cycle 1460 we have missed 0.38% of attestations (TzKT).
Nomadic's bakers sit at 0.15-0.26% over the same period, despite rotating about six
times as often. Our extra misses are not rotation: in roughly a third of our cycles the
baker misses exactly one level, which traces to a stuck RPC call in this octez build, not
to keys. If you only count rotation cost, ours is lower; if you count everything, theirs is.

### Compared with Nomadic's own bakers

From Nomadic's runbook and public TzKT data (October 2026):

| | Nomadic's cluster | This script |
|---|---|---|
| Key size | 16,383 slots (their in-cluster default) | 131,071 slots |
| Rotation | automatic loop, observed every 73-75 cycles (~12.5 h), 59 rotations per baker so far | by signatures left: register at < 24 h remaining, ~460 cycles (~3.2 days) apart |
| Where the ~1 min of missed attestations lands | the registration cycle (4.7k-8k missed in each of their recent ones; activation cycles clean) | the activation cycle (3.9k-5.8k missed; registration cycles clean) |
| Rotations per ~3.2 days | ~6 | 1 |

Both pay the same price per rotation: one baker restart, about a minute. Bigger keys
and a usage-based trigger pay it ~6x less often, and every PREPARE (stop the baker,
write the wallet) is one more chance to get the slot counter wrong. Small keys bound the
damage if a key is ever mishandled and keep the Merkle warm-up short. We cannot see
from the chain whether Nomadic's loop triggers on a schedule or on slots left. Pick a
policy on purpose; this script is one choice, not the only one.

### Install

Tested only on our setup: Ubuntu 24.04, the `octez-pq-871f30cb` build, Nomadic's
tutorial layout under `/opt/pqnet`, baker as a systemd unit running as user `pqnet`.
Needs `bash`, `jq`, `curl`, `flock`, GNU `grep`, `sudo`, systemd.

**The script in this repo is a generalized copy of the one running on our baker**
(paths and names moved into a config file, plus the fixes from a pre-publication
review). The live copy has run every 10 minutes since late September; this exact file
has not yet done a rotation. Read it before you trust it.

1. `cp xmss-rotate.example /etc/default/xmss-rotate` and set `DELEGATE` (your tz5) and paths.
2. Make the baker read its keys from a file so the script can change them:
   ```
   # /opt/pqnet/baker_keys  (owned by the baker user)
   BAKER_KEYS="mykey consensus-1"

   # systemctl edit pqnet-baker
   [Service]
   EnvironmentFile=/opt/pqnet/baker_keys
   ExecStart=
   ExecStart=/opt/pqnet/bin/octez-baker --base-dir /opt/pqnet/client --endpoint http://127.0.0.1:18732 run with local node /opt/pqnet/l1 $BAKER_KEYS --dal-node http://127.0.0.1:10733 --liquidity-baking-toggle-vote pass
   ```
   Use your current active key alias in place of `consensus-1`. If you already have an
   unused spare loaded (Nomadic's runbook style), list it too; the script keeps any
   loaded key that has never signed as the spare.
3. `sudo ./install.sh` installs the script and timer and prints `status`. Read it, then
   `systemctl enable --now xmss-rotate.timer`.
4. `xmss_rotate.sh status` any time shows slots left, the measured burn rate, the spare,
   pending keys and the next action. `dry-run` does the same decision without acting.

Spare keys are named `consensus-N`, counting up from the highest existing one. If no
spare is loaded, the first run generates one and restarts the baker once. If a key hash
ever has two aliases in the wallet (e.g. after a recovery re-import), the script will
fail safe and pause rather than guess.

Ops gotcha that is not about keys: at default verbosity the Quantumnet DAL node logs
every gossip message, ~2 GB/day. A 300 MB journald cap then holds about one hour of
history for the whole box. Drop that unit's log level or route it elsewhere before you
need the journal.

## How bakers went down

Read from public chain data (TzKT missed attestations vs. consensus-key operations),
covering bakers that dropped off Quantumnet in its first month, including one of
Nomadic's own twelve. The facts are on-chain; the causes are our inference, since the
chain does not record which slot signed what.

- **Ran out of signatures**, three times on one baker, each at a key age of ~500-640
  cycles (131k slots at ~210 per cycle is ~630 cycles). It recovered twice by registering
  a new key 10-20 cycles later; the third time it was deactivated and came back about a
  week later. *Fix: register the next key early, alert on slots left, not on service state.*
- **A rotation that did not land.** One of Nomadic's bakers died exactly when its
  ~75-cycle rotation was due and the consensus-key op never appeared on-chain. *Fix:
  after registering, check the key is actually pending; alert if not.*
- **Reusing an old key.** One baker's last rotation pointed back at its first tz6
  key, and it never baked again. We cannot prove the reuse killed it, but it is the
  one thing a stateful key must never do. *Fix: aliases only count up; never
  re-register a key.*

None of these are exotic. They are the normal ways a stateful key goes wrong.
The fix is the same each time: have the next key ready early and alert loudly before it's needed.

## License

MIT. Use at your own risk: this manages keys that, handled wrong, can sign twice.
