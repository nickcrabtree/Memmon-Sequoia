# Memmon-Sequoia: notes for agents

Read in this order: `~/code/AGENT_POLICY.md` (rules, all repos), `~/code/AGENTS.md`
(machines and cross-repo facts), then this file, then `WARP.md`.

`WARP.md` is the full guide to this repo: architecture of `src/main.swift`, build and
deploy steps, how to read the log, the display arrangements on Nick's desk, and known
limitations. Do not duplicate it here; this file holds only what an agent needs to get
oriented quickly and what was learned after `WARP.md` was written.

## Orientation in one minute

- Single Swift source: `src/main.swift` (about 1000 lines). `make` builds `Memmon.app`,
  `make test` runs the self-test (`--self-test`, no Accessibility needed).
- Installed copy: `/Applications/Memmon.app`. Build number = `git rev-list --count HEAD`
  at build time. Deploy procedure, including the Accessibility re-grant that every
  ad-hoc-signed build needs, is in `WARP.md` under "Deploy a new build".
- Log: `~/Library/Logs/Memmon/memmon.log`. Display signatures span several lines;
  `rg -v '^[0-9A-F]{8}-' memmon.log | tail -80` gives one line per event. To see a full
  event with its signature lines, `awk '/<start time>/,/<end time>/' memmon.log`.
- Automatic layouts and Save Current Layout live in memory only. Named saves (2026-11-27) survive a restart
  in `~/Library/Application Support/Memmon/named_layouts.json`; menu and matching details are in WARP.md.
- Killing the running app: `pgrep -fl Memmon.app`, then `kill <that pid>`. Never `pkill`
  or `killall` (global policy).

## How a lid close and reopen plays out (established 2026-10-11)

With external monitors and power connected, closing the lid does not sleep the Mac. It
is a display change only: the laptop display is removed (3 to 2 displays) and later
re-added (2 to 3). `willSleep` and `didWake` never fire; only
`applicationDidChangeScreenParameters` and, on reopen, `screensDidWake`. Expect no "Will
sleep" or "Did wake" lines in the log for this case.

What the log showed for a lid close while the screensaver was running, and a reopen
52 minutes later:

1. Lid close: the 3-display layout was preserved from the 2 s snapshot ("Preserved last
   stable snapshot", apps=6). The 2-display restore 1.6 s later logged
   `AX window mismatch ... ax=0` for every app: while the screensaver or lock screen is
   up, the Accessibility API exposes no windows, although `NSWindow.windowNumbers` still
   lists them. The dirty flag was cleared anyway, so retries 1 to 4 did nothing.
2. Lid open: one restore ran 2 s after `screensDidWake`, with `hasLayout=true` and no
   mismatch lines, almost certainly while the lock screen was still showing. Retries were
   skipped (restore-once design, commits 1157210 and cd48917). Nothing re-applied after
   unlock.
3. 75 s later the deferred auto save stored the un-restored positions as the 3-display
   layout, overwriting the good snapshot from step 1. From then on "Restore Saved Layout"
   reproduces the wrong positions.

Not established: whether the step 2 restore applied frames that macOS then undid, or
whether the set calls failed. The unified log (`log show ... process == "loginwindow"`)
gave no unlock timestamp.

Fixed 2026-10-11: Memmon now
tracks the lock state via the `com.apple.screenIsLocked` / `com.apple.screenIsUnlocked`
distributed notifications (initialised from the CGSession dictionary at launch). An
automatic restore while locked is deferred with the dirty flag left set, the settle save
is postponed, and the unlock handler runs whichever is owed. Every Accessibility set call
now logs its AXError and a read-back of the frame, so the next failure of this kind will
show in the log whether frames were applied, refused, or applied and then moved. Pure
decision logic (`restoreGate`, `unlockFollowUp`) is covered by `make test`. The lid
close and reopen case has not yet been exercised with the new build; the first real one
should be checked in the log for "Restore deferred", "Screen unlocked ... action=restore"
and the per-window "ok" lines.

Second finding, same day, from the first locked lid cycle on the new build: the lock gate worked
(deferred, then restored on unlock, 17 frames applied), but four Terminal windows went to the
wrong place. Their target frames were the good ones shifted by exactly the left monitor's origin
change between arrangements, so the 2 s snapshot preserved at lid close had been taken
mid-transition, after the window server moved Terminal's windows but before NSScreen reported
the display change. Fixed by rejecting any snapshot with a window off every display of its
signature (`windowsOffDisplays`, self-tested). The "set ok but readback=" log form is what
exposed this: the set calls succeeded and macOS clamped the frames to the menu bar.

## Reconnect flap stores the collapsed layout (established 2026-11-26)

Symptom: after disconnecting and later reconnecting the externals, windows stayed on the laptop screen.
What overwrote the 3-display layout, from the log:

1. 16:56:47 the laptop and one external appeared (1 to 2); on unlock at 16:56:49 the 2-display restore put
   every window at laptop positions (for example Calendar 3440 at (465,291 1330x952), Chrome 14540 1477 wide).
2. 16:56:50.5 the third display arrived (2 to 3); 16:56:52.196 it went again for a moment (3 to 2), and
   "Preserved last stable snapshot" stored the 2 s timer's snapshot as the 3-display layout (apps=14). That
   snapshot had been taken under the 3-display signature after step 1, with every window still on the laptop;
   it passes `windowsOffDisplays` because the laptop is a display of that signature.
3. 16:56:55 the 3-display restore applied exactly the step 1 frames (Calendar (465,291 1330x952), Chrome 1477
   wide; at 16:15:20 they were (3,39 1840x1202) and 1803 wide), so the layout was captured after 16:56:49, and
   the step 2 preserve is the only write to it in that interval. 16:58:09 the settle save stored it again.

A "Preserved" entry for the 3-display signature, with no other write to it before the next restore, also
preceded a 3-display restore of laptop-only frames on 2026-11-24 08:09:03 and 17:38:50 and on 2026-11-25
20:57:00. The 2026-11-25 case had no 2-display restore at all (macOS had simply left the windows on the
laptop), so step 1 is not needed for the failure. 2026-11-23 17:21 also restored laptop-only frames, but its
preserve named the 2-display signature; its cause was not checked. Whether the earlier writes that day (16:14:36 "Will
sleep" save and 16:14:37 preserve, both under the 3-display signature while locked) also stored collapsed
frames is unproven: step 2 replaced them before anything read them.

Fixed 2026-11-26: `layoutWriteGate` refuses an automatic write (the preserve on display removal and every
`saveState`: sleep, settle and post-unlock saves) when every window of the capture is on one display of a
multi-display signature and a window open in both was stored on another display. The preserve is the one
proven path; gating `saveState` (sleep, settle and post-unlock saves) is preventive (the 16:58:09 settle save
only re-stored frames already collapsed, which the gate allows). Logged as "Preserve refused
..." and "Auto save refused ...". Manual save is not gated, so a deliberate all-on-one-display arrangement
with externals connected must be saved from the menu. Self-tests replay both flaps. Not yet exercised live.

## Comparison case that worked

On 2026-10-11 at 09:13 a reopen produced a second screen-parameters change 3 s after the
first, which re-dirtied the layout and ran a second restore at 09:13:15. When only one
restore runs, as at 11:21 the same day, the windows stay where macOS put them.
