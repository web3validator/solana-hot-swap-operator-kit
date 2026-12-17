# Runbook

The procedure `hs upgrade` automates, step by step, with what to look at in between.
All commands run on the control host. `hs <cmd> --help` lists the options.

## 0. Before you start

```bash
hs status                     # main active, at the tip, STAKED / voting; no leftover drop-in
hs spare stock                # is a suitable plan in stock? (plans/regions from hotswap.env)
```

Check the release notes of the new version for changed flags and value ranges.
The parse test catches unknown flags, but not out-of-range values. Agave 4.5, for
example, refuses `--limit-blockstore-size` below 100000000.

## 1. Build (on the control host)

```bash
hs build v4.5.1-jito
# urgent patch: hs build v4.5.1-jito --patch agave.patch --prepare vendor-quinn.sh
```

Output: `PKG=` (portable tarball for the spare) and `MAIN_BINARY=` (tuned for
`MAIN_TARGET_CPU`). Verify every hash an advisory gives you inside `--prepare` or
before passing `--patch`. The build fails if the version string does not carry the
worktree commit.

## 2. Rent and deploy the spare

```bash
hs spare provision            # ~10-15 min until deployed
hs deploy --pkg <PKG> --tag v4.5.1-jito
```

`deploy` runs `upload`, `setup`, `harden`, `snapshot` and `watch`. Any of them can be
re-run alone with `--stage <name>`. Expect 10–20 min to the tip with
snapshot-finder; agave's own snapshot pick can be 4× slower.

Check: `hs status` shows the spare active, with a small lag and unstaked.

## 3. Swap to the spare

```bash
hs swap to-spare --dry-run    # every check PASS, read the plan
hs swap to-spare              # type SWAP
```

The script waits if your own leader slot is less than 40 slots away. It ends by
watching three vote rounds and the gossip address.

## 4. Upgrade / restart the main

```bash
hs restart --binary <MAIN_BINARY>                    # binary only
hs restart --binary <MAIN_BINARY> --apt --reboot     # with OS updates and a reboot
```

`exit` waits for the next snapshot, normally a few minutes. A second restart soon
after a fresh start can wait much longer: the first snapshot after a start is a
full archive. With `--reboot`, the main's tmpfs keys are parked on the spare and
restored after the boot. Kernel command line changes, such as GRUB edits, belong
to you, before this step.

Check: the main is back at the tip on the new version. `hs status` shows no leftover drop-in.

## 5. Swap back and release

```bash
hs swap to-main --dry-run && hs swap to-main
hs spare release              # refuses while the spare votes or holds parked keys
```

## Rollback

- **Bad new binary on the main:** `hs restart --binary $AGAVE_BIN/agave-validator.prev-<stamp>` while the spare still votes.
- **Promote failed during a swap:** the script prints the exact `set-identity` command that re-promotes the source. The source still has its tower / vote history.
- **Main did not come back from a reboot:** the spare keeps voting. Fix the main through the provider console, then run `hs keys restore`, start the validator and `hs swap to-main`.

## Resuming

`hs upgrade ... --from <step>` with step `provision`, `deploy`, `to-spare`,
`restart`, `to-main` or `release`. The spare id and IP are kept in
`$STATE_DIR/spare.env`. `hs spare adopt <id>` records an existing tagged server.
