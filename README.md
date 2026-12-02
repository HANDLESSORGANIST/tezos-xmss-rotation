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

## Setup

Assumes the tutorial layout (`/opt/pqnet`, baker as a systemd unit). Needs `jq`, `curl` and `flock`.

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
2. `cp xmss-rotate.example /etc/default/xmss-rotate` and set `DELEGATE`.
3. `sudo ./install.sh`, check the status line it prints, then
   `systemctl enable --now xmss-rotate.timer`.

`xmss_rotate.sh status` shows the current state. `xmss_rotate.sh dry-run` shows what it would do.

If a step fails, the script stops, creates `/opt/pqnet/rotate.disabled` and (optionally)
posts to a Discord webhook. Fix the problem and delete that file to resume.

## Questions

Reach out on X: [@handlesswallace](https://x.com/handlesswallace)

## License

MIT, see [LICENSE](LICENSE). No warranty. Test on a throwaway setup first.
