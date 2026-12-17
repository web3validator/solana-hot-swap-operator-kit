# Troubleshooting

Field notes from real runs. Each one cost time once.

**`Host key ... has changed` on a fresh spare.** You connected while the server was
still being installed, so the installer's host key was recorded. `hs spare provision`
waits for `deployed` and drops the old key. By hand: `ssh-keygen -R <ip>`, both on
the control host and on the main.

**"Connection refused" on the spare after a few ssh calls.** The setup enables `ufw
limit 22/tcp`: the 7th new connection within 30 s is rejected. `hs` keeps one
multiplexed connection per host, and `hs deploy --stage harden` exempts the
main and the control host.

**The spare restart-loops with "capabilities ... not permitted".** Agave 4.4.2+
enables XDP by default. The binary needs `setcap
cap_net_raw,cap_net_admin,cap_bpf,cap_perfmon=p`. The setup script and `hs
restart` set it; a binary you copy by hand does not get it.

**The snapshot download crawls at 40 MB/s.** Agave picked a slow peer. Use
`SNAPSHOT_FINDER=true` (the default) or rerun `hs deploy --stage snapshot`.

**`exit` waits for a long time.** It waits for the next snapshot. Right after a
start the first one is a full archive (~120 GB), which can take half an hour.

**A swap stops with an md5 mismatch.** The source rewrote its tower / vote history
after the demote: a vote was decided just before. `hs swap` waits for the file to
hold still for 0.8 s, so this means something kept writing for 10 s. Re-promote
the source with the printed rollback command and investigate.

**`Voting notarize` lines on the demoted host.** They are harmless, and each is
followed by `Failed to generate vote message: HotSpare`.

**BAM `PermissionDenied: Validator is not on the leader schedule`.** This is normal
on any host that runs an unstaked identity.

**The new binary accepted the command line but the validator does not start.** The
parse test checks flag names, not value ranges. Read the release notes for new
minimums.

**A wait loop never ends.** `pgrep -f "<pattern>"` inside `ssh '...'` matches the
remote shell that runs it. `hs` waits on rc files instead.

**Nothing in stock.** Add more plans to `CHERRY_PLANS` (any machine with ~512 GB RAM
and 2 fast NVMe drives works as a spare) or leave `CHERRY_REGIONS` empty.
