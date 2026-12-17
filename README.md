# Solana Hot-Swap Operator Kit

Upgrade, restart or reboot a staked Solana validator **without missing votes**:
rent a temporary bare-metal spare, move the staked identity to it, do whatever the
main needs, move the identity back, give the spare back.

```text
hs spare provision -> hs deploy -> hs swap to-spare -> hs restart -> hs swap to-main -> hs spare release
```

or in one go: `hs upgrade`.

Plain bash, one config file, no daemons and no agents. Tested on mainnet with
Jito-Solana 4.4–4.5 under Alpenglow. A typical run: identity swaps of ~2.0–2.5 s
each way, zero voting downtime, the spare billed for 1–1.5 hours.

## What it does

| Command | |
|---|---|
| `hs build <tag>` | Builds the client on the control host: a portable tarball for the spare and an `agave-validator` tuned for the main's CPU. Takes `--patch` (repeatable `git am`) and `--prepare <script>` for urgent patches. Runs at low priority. Never builds on the main. |
| `hs spare stock` / `provision` / `status` / `release` | Rents one hourly Cherry Servers machine: the first plan/region with stock from your preference lists. It is tagged, and only tagged servers can ever be released. `provision` refuses while one exists. `release` refuses while the spare holds the staked identity or parked keys. |
| `hs deploy` | Installs the spare from the tarball with [solana-validator-setup](https://github.com/web3validator/solana-validator-setup) in FAST mode: keys in tmpfs, no reboot, started **without** `--authorized-voter`. Exempts the main and the control host from the spare's ssh rate limit, pre-fetches a snapshot with [solana-snapshot-finder](https://github.com/web3validator/solana-snapshot-finder) and waits for the tip. |
| `hs swap to-spare` / `to-main` | Moves the staked identity. Full pre-flight first: clients, keys, gossip collision, on-chain state, replay lag, binaries, consensus-state age, leader schedule and disk. Then demote → copy the tower / vote history (md5 on both ends) → promote, and finally verify that votes advance. The staked key is streamed into the target's running agave over ssh stdin and never written to the spare's disk. |
| `hs restart [--binary f] [--apt] [--reboot]` | Upgrades/restarts the main while the spare votes. Refuses if the main is the voter or the cluster's delinquent stake is ≥ 5%. Parse-tests the new binary against the unit's command line, keeps the old one for rollback, sets XDP caps and restarts via `exit` + a one-off `--no-snapshot-fetch` drop-in (fastboot, 2–3 min). It can run `apt full-upgrade` during the exit wait and reboot. Keys are parked on the spare's tmpfs and restored with md5 verification. |
| `hs keys park` / `restore` / `verify` / `shred` | The key parking on its own: tar over ssh pipes, tmpfs on both ends. |
| `hs upgrade` | All of the above in order, a confirmation per step, resumable with `--from <step>`. |
| `hs status` | Main, spare and the staked identity on one screen. |

## Requirements

- **Control host:** any Linux box that can ssh to both validators, with `bash`, `ssh`, `curl`, `jq`, `zstd` and the `solana` CLI. Building also needs `git`, `rustup`/`cargo` and enough cores. Keep it off the main.
- **Main:** Agave or Jito-Solana under systemd. Keys must sit in a tmpfs (`/mnt/ramdisk`): the unit's `--identity` is the unstaked key, and `--authorized-voter` is the staked key. Passwordless `sudo` is needed for the validator user.
- **Spare:** a [Cherry Servers](https://www.cherryservers.com/) account with an API token, a project and an ssh key registered. Use a plan with enough RAM and NVMe for mainnet (512 GB / 2 × 4 TB NVMe class).

## Quick start

```bash
git clone https://github.com/web3validator/solana-hot-swap-operator-kit.git
cd solana-hot-swap-operator-kit
cp hotswap.env.example hotswap.env && chmod 600 hotswap.env && $EDITOR hotswap.env
ln -s "$PWD/bin/hs" ~/.local/bin/hs

hs status                                   # sanity check, read-only
hs build v4.5.1-jito                        # prints PKG=... MAIN_BINARY=...
hs upgrade --pkg <PKG> --tag v4.5.1-jito --binary <MAIN_BINARY>              # binary upgrade
hs upgrade --pkg <PKG> --tag v4.5.1-jito --binary <MAIN_BINARY> --apt --reboot  # + OS updates
```

Step by step and what to check at each point: [docs/runbook.md](docs/runbook.md).

## Safety model

- **Never two voters.** Each host's unit runs its unstaked identity; `set-identity` is live-only. Any restart brings a host back unstaked.
- **Never a half swap.** Demote, state copy and promote run in that order, and only after every pre-flight check passes. A failed promote prints the exact rollback command, and the source still has its state.
- **Staked key off disk.** It lives in the main's tmpfs, reaches the spare only through ssh stdin (into a running process) or a tmpfs park dir, and is shredded after restore.
- **Paid actions are explicit.** Ordering and deleting servers ask for a typed word, unless you pass `--yes`. Only one tagged server can exist, and untagged servers are invisible to the tool.
- **No secrets in the repo.** `hotswap.env` is git-ignored. Nothing here stores tokens or keys.

## Layout

```text
bin/hs               entry point
libexec/hs-*         one script per command
lib/common.sh        config, ssh multiplexing, cluster queries
hotswap.env.example  every setting, documented
docs/                runbook, troubleshooting
```

## License

MIT
