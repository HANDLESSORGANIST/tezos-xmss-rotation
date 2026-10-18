# tz6 (XMSS) key rotation for Quantumnet bakers

A short guide, plus the script we use, for keeping a baker alive on the Tezos
post-quantum shownet (Quantumnet) without babysitting its consensus key.

Since late September our baker has rotated its tz6 key about every 3.2 days.
Every rotation since 9/29 happened with nobody touching it, and the
largest baker outside Nomadic's own has stayed up the whole time. Of the outside bakers
that dropped off the network, the ones still trying all went down over key management.
This writes down what we learned so others don't have to learn it the same way.

> Quantumnet is an experimental Nomadic Labs shownet. Parameters (key size, cycle length,
> even the signature scheme) may change before anything like this reaches mainnet.
> The habits should transfer. The exact numbers may not.

## The three facts that change how you bake

1. **A tz6 key can only sign a fixed number of times.** XMSS is a stateful,
   hash-based one-time-signature scheme. A key made with `--xmss-slot-end 131071`
   has ~131k signatures. On Quantumnet a baker burns ~2 per block (6 s blocks), so a key
   lasts **~3.5 days**. When it runs out, the baker logs an error and stops signing,
   **but the systemd unit stays "active"**. Watch the log or the chain, not the service.
2. **A new consensus key takes effect only after `consensus_rights_delay + 1` cycles.**
   On Quantumnet that is 3 cycles = 30 minutes. On mainnet-length cycles (~1 day) it
   would be ~3 days, roughly the whole life of a key. So **the next key always has
   to be registered before the current one gets low**.
3. **Never restore or copy a wallet that holds a tz6 key.** The signature counter
   lives in `<base-dir>/xmss_slots`. Restoring an old copy rewinds it, so the key reuses
   one-time signatures it has already spent (forgery risk). This includes re-importing:
   `import secret key ... "unencrypted:xmsk...?xmss_slot=N" --force` sets the counter
   to exactly N, **even if N is lower than the real value, with no warning**. Your old
   backup/snapshot/restore habits are now the dangerous move.

## Rotating by hand

```bash
C="octez-client --base-dir /opt/pqnet/client --endpoint http://127.0.0.1:18732"

# how many signatures are left: compare "slot" for your key's uri with its slot-end
jq . /opt/pqnet/client/xmss_slots

# 1. make the next key (new alias every time; never reuse an old one)
$C gen keys consensus-2 --sig xmss --xmss-slot-start 0 --xmss-slot-end 131071

# 2. restart the baker holding BOTH keys, so it can sign with whichever is active
octez-baker ... run with local node /opt/pqnet/l1 mykey consensus-1 consensus-2 ...

# 3. register it (costs a manager-op fee, burns no XMSS signature)
$C set consensus key for mykey to consensus-2

# 4. confirm it is pending and note the activation cycle
curl -s http://127.0.0.1:18732/chains/main/blocks/head/context/delegates/<tz5>/consensus_key | jq
```

Do it with **at least a day of signatures left**. Nomadic's runbook rotates at
~1,200 slots (~40 min). That works if nothing goes wrong, but leaves no time to fix
anything that does.

Two gotchas from step 1: generating a key while the baker is running writes to the
wallet the baker is using. Either stop the baker first, or generate into a separate
`--base-dir` and merge (which is what the script does). Also, the
loaded keys cost RAM: about 345 MB per tz6 key, so active + spare is ~700 MB. That is
not a leak.

## The script

`xmss_rotate.sh` runs from a 10-minute systemd timer and keeps one unused spare key
loaded in the baker at all times:

| State | When | What it does |
|---|---|---|
| PREPARE | no spare loaded, or a retired key still loaded | generates the next `consensus-N` in a staging wallet while the baker runs, stops the baker, merges the key into the live wallet, verifies every existing counter is unchanged, writes `BAKER_KEYS="<manager> <active> <spare>"`, starts the baker, waits until it injects again |
| REGISTER | active key has < 24 h of signatures left | `set consensus key` to the spare. No restart, the baker already holds it |
| WAIT | a replacement is pending | nothing. After activation the next run PREPAREs |

Safety rules it enforces:
- the live wallet is only written while the baker is **stopped**
- key aliases only count up and are never re-registered (tracked in `/var/lib/xmss-rotate/registered`)
- the rollback copy of the wallet is deleted before the baker restarts
- key operations are **never retried automatically**. Any failure sends an alert
  (optional Discord webhook) and the script stops until a person looks
- it alerts and halts if a pending key is not loaded in the baker (the baker would
  stop signing the moment that key activates)
- registering never waits below 4x the activation lead, whatever `ROTATE_MIN` says
- `touch /opt/pqnet/rotate.disabled` pauses it

**Cost:** one baker restart per rotation. On our baker that shows up as ~1 minute of
missed attestations (~10 levels) in the cycle the new key activates, about 0.02% over a
3-day key life. Overall we missed 0.38% of attestations across ~3,000 cycles.

### Compared with Nomadic's own bakers

From public TzKT data (October 2026). Same tools, different policy:

| | Nomadic's bakers | This script |
|---|---|---|
| When to rotate | fixed schedule, every ~75 cycles (~12.5 h) | by usage: when < 24 h of signatures are left (~460 cycles, ~3.2 days) |
| Order | restart to load the new key, then register it | spare already loaded; register (no restart); after activation, restart to drop the old key and load the next spare |
| Where the ~1 min of missed attestations lands | the registration cycle | the activation cycle |
| Rotations per key-lifetime | ~6 | 1 |

Both approaches pay the same price per rotation: one baker restart, about a minute.
Rotating by usage just pays it ~6x less often, and every extra PREPARE (stop the baker,
write the wallet) is one more chance to get the slot counter wrong. A fixed schedule is
simpler to reason about and never runs a key near empty. Pick one on purpose.

### Install

Tested only on our setup: Ubuntu 24.04, the `octez-pq-871f30cb` build, Nomadic's
tutorial layout under `/opt/pqnet`, baker as a systemd unit running as user `pqnet`.
Needs `jq`, `curl`, `flock`.

1. `cp xmss-rotate.example /etc/default/xmss-rotate` and set `DELEGATE` (your tz5) and paths.
2. Make the baker read its keys from a file so the script can change them:
   ```
   # /opt/pqnet/baker_keys  (owned by the baker user)
   BAKER_KEYS="mykey consensus-1"

   # systemctl edit pqnet-baker
   [Service]
   EnvironmentFile=/opt/pqnet/baker_keys
   ExecStart=
   ExecStart=/opt/pqnet/bin/octez-baker --base-dir /opt/pqnet/client --endpoint http://127.0.0.1:18732 run with local node /opt/pqnet/l1 $BAKER_KEYS --dal-node http://127.0.0.1:10733
   ```
   Use your current active key alias in place of `consensus-1`.
3. `sudo ./install.sh` installs the script and timer and prints a dry run. Read it, then
   `systemctl enable --now xmss-rotate.timer`.
4. `xmss_rotate.sh status` any time shows slots left, the spare, pending keys and the next action.

Spare keys are named `consensus-N`, counting up from the highest existing one. The first
run generates a spare and restarts the baker once.

## How other bakers went down

Read from public chain data (TzKT missed attestations vs. consensus-key operations),
covering the outside bakers that tried Quantumnet in its first month:

- **Ran out of signatures**, three times on one baker, each at a key age of ~500-640
  cycles. It recovered twice by registering a new key 10-20 cycles later; the third time it
  was deactivated and only came back about a week later. *Fix: register the next key early, alert on slots
  left, not on service state.*
- **A rotation that did not land.** One baker died exactly when its fixed-schedule
  rotation was due and the consensus-key op never appeared on-chain. *Fix: check
  the key is actually pending; alert if not.*
- **Reusing an old key.** One baker's last rotation pointed back at its first tz6
  key, and it never baked again. *Fix: aliases only count up; never re-register a key.*

None of these are exotic. They are the normal ways a stateful key goes wrong.
The fix is the same each time: have the next key ready early and alert loudly before it's needed.

## License

MIT. Use at your own risk: this manages keys that, handled wrong, can sign twice.
