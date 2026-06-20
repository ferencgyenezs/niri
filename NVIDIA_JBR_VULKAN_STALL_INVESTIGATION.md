# niri + NVIDIA + JetBrains (JBR Vulkan) frame-callback stall — investigation notes

## Problem statement

On the niri Wayland compositor, switching between two **fullscreen JetBrains Rider
instances on the same monitor** causes the just-revealed instance to be extremely
choppy / nearly frozen for ~10+ seconds, then it suddenly recovers and renders
smoothly. During the stall the affected Rider process does **no CPU work** — it is
blocked, waiting.

Conditions for the repro:

- Rider launched with the Java2D Vulkan pipeline:
  `-Dsun.java2d.vulkan=True -Dsun.java2d.vulkan.accelsd=true`
- Both instances **fullscreen on the same output**, then switch A→B and scroll.
- Side-by-side (tiled, not fullscreen) windows do **not** trigger it.
- Does **not** happen on KDE or COSMIC (they implement explicit sync and deliver
  callbacks to the visible window correctly).
- `vkcube` (FIFO and mailbox) is smooth — it uses the standard Mesa/WSI present
  path and self-recovers.

Hardware: multi-GPU laptop — NVIDIA RTX 3060 (`renderD129`/`card0`, external 4K
monitors DP-3/DP-4) + AMD Renoir (`renderD128`/`card1`, internal eDP-1). Both niri
and Rider render on the **NVIDIA** GPU for the affected monitor (not cross-GPU).
NVIDIA proprietary driver 595.80.

### Damage/tint diagnostic (key evidence)

With niri's damage tint debug enabled, after an A→B switch:

- Window B is **green** (composited, static) and only **flashes red** roughly once
  per second when a new frame is produced.
- After the ~10s recovery, B is **continuously red** while scrolling.

Interpretation: during the stall, B produces a new frame only ~once per second,
which matches niri's **1-second fallback frame-callback timer**. Rider's render
thread is gated on `wl_surface.frame` callbacks and only gets one per second.

## Root cause (confirmed)

Two independent niri gaps that only bite **together**, and only on NVIDIA + the JBR
Java2D Vulkan pipeline:

1. **No explicit sync.** niri had not implemented
   `wp_linux_drm_syncobj_v1`. NVIDIA has no working implicit dmabuf-fence sync, so
   without explicit sync the compositor cannot correctly cycle the client's
   swapchain buffers (frozen / stale content).

2. **Frame-callback starvation.** niri only sends frame callbacks to a surface that
   is detected as the **primary scan-out output** (visible) *during a redraw*, plus
   a slow ~1 Hz fallback timer for everything else. The JBR Vulkan render thread
   **blocks on `wl_surface.frame` before committing any damage**, so it never wakes
   the compositor to redraw, so the redraw path never runs for it — it falls back to
   the 1 Hz timer → ~1 fps. Most Wayland apps (and Mesa WSI) commit a buffer with
   damage immediately, which wakes the compositor; JBR does not.

Both are required for the fix:

- Explicit sync alone → still stalls.
- Fast callbacks alone (on `main`, without explicit sync) → "red but frozen": the
  compositor tries to present but NVIDIA can't cycle buffers, so content doesn't
  update.

### Important refinement discovered during the fix attempts

The frame-callback delivery cannot be **scoped to the visible/focused window**. The
*occluded* Rider instance also needs to keep receiving frame callbacks. When the
occluded instance's render thread is left blocked, it stalls the **visible**
instance too — most likely NVIDIA serializing the two Vulkan clients on the shared
GPU. The only delivery strategy that reliably works is feeding **all** windows
(global spray), bypassing the primary-scanout/focus checks.

## What works

**Commit `b802ed34`** (`syncfix-combined-1` / `syncfix-working`), on branch
`explicit-sync-nvidia`:

- Explicit sync implemented (committed separately as `d5b8576b`).
- `FRAME_CALLBACK_THROTTLE = 4ms` and the fallback timer fires every `4ms`.
- The fallback path sends to **all** surfaces via smithay's `frame_overdue`
  mechanism (closure returns `None`, so the per-surface throttle elapsing is what
  triggers the send) — i.e. ~250 Hz callbacks to every surface regardless of
  visibility.

This is the known-good baseline. It is "dirty": it bombards every surface
(including occluded windows) at ~250 Hz and wakes the event loop at 250 Hz
constantly, even on a fully idle system.

## How the relevant niri machinery actually works (reference)

- `FRAME_CALLBACK_THROTTLE` is passed to smithay's `send_frames_surface_tree` as the
  `throttle`. In smithay:
  `send_frame_callback = on_primary_scanout_output || frame_overdue`.
  - `on_primary_scanout_output` = the `should_send` closure returned `Some(output)`
    equal to the target output (i.e. surface is visible on it).
  - `frame_overdue` = `SurfaceFrameThrottlingState::update(time, throttle)` returns
    true when `now - last_sent > throttle` (always false when `throttle` is `None`).
- `Niri::send_frame_callbacks` (redraw path, `src/niri.rs`) sends to visible
  surfaces via the real primary-scanout check, deduped by `frame_callback_sequence`
  (incremented per vblank in `src/backend/tty.rs`, `winit.rs`, `headless.rs`). It
  runs only when a redraw happens (`Niri::redraw`).
- `Niri::send_frame_callbacks_on_fallback_timer` is the safety-net timer. Upstream
  it used `throttle = 995ms` and a `1s` timer, and relied on `frame_overdue` +
  `Mapped::needs_frame_callback` (set when a window is configured) with a **bogus
  output**, so the primary-scanout check is bypassed.
- `Mapped::send_frame` (`src/window/mapped.rs`) wraps the closure: it sends to all
  of the window's surfaces unconditionally when `needs_frame_callback` is set.
- `Mapped::is_focused` is set in `src/niri.rs` (~line 1286) on keyboard-focus change
  (`set_is_focused`). It **does** correctly track the focused window — focus is not
  the problem.

Why the global spray works where scoping fails: the stalling window is **not**
reliably detected as primary-scanout during the stall, and the occluded instance
also needs callbacks. Any scoping by visibility *or* focus therefore misses a
surface that needs feeding. The global `frame_overdue` spray ignores all those
checks and feeds everyone.

## What was tried and did NOT work

1. **`disable-direct-scanout` debug flag** — no change.
2. **Disabling animations** — no change.
3. **Explicit sync alone** (no callback change) — still stalls.
4. **Fast callbacks alone, on `main` (no explicit sync)** — "red but frozen";
   NVIDIA can't cycle buffers without explicit sync. *Also a process hazard:*
   several `nvidia-fifo-fix-*` branches were accidentally built on `main`, which
   lacked the explicit-sync code (it lived only on `explicit-sync-nvidia`), causing
   "no change at all" results until the branch mistake was found.
5. **`is_focused` scoping in `Mapped::send_frame`** (`needs_frame_callback ||
   is_focused`) — did nothing. Reasons: (a) it was exercised mainly via the redraw
   path, which runs at ~1 Hz during the idle stall; and (b) scoping to the focused
   window is fundamentally insufficient because the occluded instance also needs
   callbacks.
6. **`syncfix-final-1`** — optimized version: restored `995ms` throttle + an
   `is_focused` force + an adaptive timer. Regressed to "no change, initial issue
   still exists." The `995ms` throttle broke the `frame_overdue` fast path, and the
   `is_focused` scoping was insufficient. Reverted via `git reset --hard b802ed34`.
7. **`syncfix-clean-1`** — adaptive timer (fast `8ms` while focused window starving,
   else `1s`), focus-scoped fast feed (focused window via zero-throttle, others slow).
   Result: switching **to B was smooth, but switching back to A lagged**
   (asymmetric). Cause: scoping to the focused window + an **instantaneous**
   "has pending callbacks right now?" check. When a window's frame render takes
   longer than the 8ms tick, the tick catches it mid-render with an empty callback
   queue, concludes "not starving," and drops back to 1 Hz. A lighter window renders
   fast enough to look continuously busy; a heavier one (or the occluded one) does
   not.
8. **`syncfix-clean-2`** — added hysteresis (`fast_until` grace deadline) + immediate
   timer **re-arm on focus change**. Result: **both directions slow.** Cause: the
   grace expires whenever the *focused* window isn't the one holding pending
   callbacks — and the stalling/pending surface is often **not** the focused window
   (it's the occluded instance, or a surface not detected as primary-scanout). So
   the adaptive logic concluded "not starving" and relaxed to 1 Hz. This is the
   result that confirmed scoping-by-focus is the wrong approach.

## Current state / latest attempt

Branch: `explicit-sync-nvidia`. Only `src/niri.rs` is modified relative to
`b802ed34` (explicit sync stays committed; `src/window/mapped.rs` is upstream-clean).

**`syncfix-adaptive-global`** (current working-tree build):

- Keeps the proven **global spray** — the fallback feeds **all** windows every tick
  via `frame_overdue` with a zero throttle (closure returns `None`).
- Makes only the **cadence** adaptive: poll fast (`4ms`) while **any** window has
  frame callbacks queued, drop to `1s` when none do, with a `500ms` hysteresis grace
  (`FRAME_CALLBACK_FAST_GRACE`) so a slow frame doesn't flap it back to slow.
- Restores `FRAME_CALLBACK_THROTTLE = 995ms` for the redraw path (upstream value);
  the fast servicing uses its own zero throttle in the fallback only.
- Re-arms the fallback timer immediately on keyboard-focus change
  (`rearm_frame_callback_fallback_timer(Duration::ZERO)`) so a switch responds
  instantly instead of waiting out the current interval.

New `Niri` fields: `frame_callback_fallback_timer: Option<RegistrationToken>`,
`frame_callback_fast_until: Option<Duration>`.

Goal of this version: behave identically to `b802ed34` during active use (so it
keeps the fix) while not waking at 250 Hz on a fully idle system. Known limitation:
if the occluded JBR instance keeps rendering whenever it is fed callbacks, this
stays at `4ms` the whole time Rider is open (same as the working build); it only
relaxes to `1s` once nothing requests callbacks. **This build's smoothness has not
yet been confirmed by the user as of these notes.**

## Open questions / next steps if this regresses

- Confirm `syncfix-adaptive-global` against plain `b802ed34` to isolate whether any
  remaining slowness is in the new cadence logic vs. the environment.
- Instrument *which* surfaces hold pending `frame_callbacks` during the stall
  (focused vs. occluded vs. subsurface) to nail the exact serialization mechanism
  between the two NVIDIA Vulkan clients.
- For upstreaming: the explicit-sync implementation is the clearly-correct,
  separable part. The frame-callback change needs framing as "JBR-style clients that
  block on `wl_surface.frame` before committing" — but note the global-spray
  requirement makes a clean, narrowly-scoped patch hard to justify upstream without
  the serialization mechanism understood.

## Key files touched

- `src/niri.rs` — `FRAME_CALLBACK_THROTTLE`, the new
  `FRAME_CALLBACK_FALLBACK_SLOW/FAST` + `FRAME_CALLBACK_FAST_GRACE` consts, the
  fallback timer registration, `send_frame_callbacks_on_fallback_timer`,
  `rearm_frame_callback_fallback_timer`, the focus-change kick, and the two new
  `Niri` fields.
- `src/window/mapped.rs` — `Mapped::send_frame` / `needs_frame_callback` (reference;
  currently upstream-clean on `b802ed34`).
- Explicit sync (committed in `d5b8576b`): `src/niri.rs` (`drm_syncobj_state`),
  `src/backend/tty.rs` (`device_added`), `src/handlers/mod.rs` (`DrmSyncobjHandler`,
  `delegate_drm_syncobj!`), `src/handlers/compositor.rs` and
  `src/handlers/xdg_shell.rs` (pre-commit hooks preferring `acquire_point`
  blockers).
