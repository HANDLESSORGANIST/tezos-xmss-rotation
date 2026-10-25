# Notes from running it

Numbers and observations behind the README. Quantumnet, October 2026, one outsider baker
(~6% of consensus power) plus public TzKT data. The shownet gets relaunched, so treat the
numbers as a snapshot.

## Burn rate

- Measured ~2.2 signatures per level at round 0 (Nomadic's runbook: 2.0 for an outsider,
  2.6 in their cluster, 3 as the sizing assumption). Each extra round adds one.
- Network stall from 2026-10-17 12:00Z: blocks minutes to an hour apart, rounds 25-52.
  Over 35 levels our key burned 505 slots, 14.4 per level. The runbook's 1,200-slot margin
  is 86 levels at that rate; a new key takes 300 levels to activate.
- A 131,072-slot key lasts 4-4.5 days at normal burn, not the ~3 days the runbook quotes
  (which uses the 3-per-level sizing assumption).
- The incoming key's counter stays at 0 until it activates. Registering it costs nothing.

## What a rotation costs

- One baker restart per rotation. TzKT shows every activation cycle of ours losing
  3,900-5,800 attestations, 10-13% of a 100-block cycle, about a minute. Over the ~3.2 days
  between rotations that is ~0.02%.
- Nomadic's bakers lose 4,700-8,000 per rotation, in the registration cycle instead (they
  restart to load the new key, then register). Same cost, different place.
- Our overall miss rate since cycle 1460 is 0.38%; Nomadic's 0.15-0.26%. The difference is
  not rotation: in about a third of our cycles the baker misses exactly one level, which we
  trace to a stuck RPC call in this octez build.
- The baker reads its key list once at startup (`get_delegates` in the baker's command code)
  and never re-reads the wallet, so there is no restart-free way to load a key. Loading
  several spares at once would cut the restarts proportionally; we have not done that.

## Nomadic's cluster vs this script

| | Nomadic's cluster | This script |
|---|---|---|
| Key size | 16,383 slots | 131,071 slots |
| Trigger | automatic loop, observed every 73-75 cycles (~12.5 h) | signatures left: register at < 24 h remaining, ~460 cycles apart |
| Rotations per ~3.2 days | ~6 | 1 |
| Where the missed minute lands | registration cycle | activation cycle |

Their loop is not published (it lives in their Kubernetes charts). Small keys bound the
damage if a key is ever mishandled; big keys and a usage-based trigger restart six times
less often. Both are reasonable. Pick one on purpose.

## How bakers went down

From TzKT missed attestations per cycle against consensus-key operations. The facts are
on-chain; the causes are our reading of them.

- **Ran out of signatures**, three times on one baker, at key ages of ~500-640 cycles
  (131k slots at ~210 per cycle is ~630 cycles). Recovered twice by registering a new key
  10-20 cycles later; the third time it was deactivated and came back a week later.
- **A rotation that did not land.** One of Nomadic's own twelve died exactly when its
  ~75-cycle rotation was due and the consensus-key operation never appeared on-chain.
- **Reusing an old key.** One baker's last rotation pointed back at its first tz6 key and
  it never baked again. We cannot prove the reuse killed it, but it is the one thing a
  stateful key must never do.

## Things we have not verified

- Whether octez updates `xmss_slots` inside the wallet lock. Nomadic's tutorial generates
  a key with the baker running; our script generates into a separate base dir and merges
  with the baker stopped, so the question does not arise for us.
- Whether Nomadic's loop triggers on a schedule or on slots left.
- `import secret key ... ?xmss_slot=N --force` sets the counter to exactly N with no
  warning even when N is lower than the real value. We tested this on a throwaway wallet,
  not on a key that had baked.

## Ops gotcha

At default verbosity the Quantumnet DAL node logs every gossip message, ~2 GB/day. A
300 MB journald cap then holds about an hour of history for the whole box, which is how
we lost the log of our own 10/16 rotation. Lower that unit's log level or route it to a
file before you need the journal.
