# Why the niri + NVIDIA + JetBrains (JBR Vulkan) stall happens, and why the fix works

This is the mechanism writeup — *why* Rider stalls only when its Vulkan pipeline is
active, and *why* explicit sync + fast continuous frame callbacks fixes it. For the
chronological investigation, dead ends, and current build state, see
[`NVIDIA_JBR_VULKAN_STALL_INVESTIGATION.md`](./NVIDIA_JBR_VULKAN_STALL_INVESTIGATION.md).

Throughout, "well-established" = standard Wayland/Vulkan WSI behavior; "inferred" =
specific to this setup and not fully proven.

---

## Building

Build a release binary:

```sh
cargo build --release
```

The binary lands in `target/release/niri`. Install it to `/usr/bin/niri` with the
helper script:

```sh
./install-niri.sh
```

### Building with a custom version

By default `niri --version` reports the crate version plus the git commit. To stamp a
custom string instead (handy for distinguishing this NVIDIA-fix fork from upstream), set
`NIRI_BUILD_VERSION_STRING` at build time:

```sh
NIRI_BUILD_VERSION_STRING="26.04-nvidia-jbr-fix" cargo build --release
```

`niri --version` will then print exactly that string. You can also override just the
commit (keeping the generated version format) with `NIRI_BUILD_COMMIT`:

```sh
NIRI_BUILD_COMMIT="$(git rev-parse --short HEAD)" cargo build --release
```

Both variables are read via `option_env!` (see `src/utils/mod.rs`), so a rebuild is
required for a change to take effect — touch `build.rs` or run `cargo clean -p niri` if
Cargo doesn't pick up the new value.

---

## 0. Background: GPU buffer sharing 101

The rest of this doc assumes a few terms from the GPU buffer-sharing layer (below
frame callbacks). If those are already familiar, skip to §1.

The basic situation: Rider draws pixels, niri puts them on screen. They are
**separate processes** and the pixels live in **GPU memory**, so they need (1) a way
to *share* that memory and (2) a way to *coordinate* who may touch it when. Every term
below is one of those two things.

- **dmabuf** ("DMA buffer") — a Linux kernel handle to a chunk of memory (usually GPU
  memory) shareable between processes as a file descriptor. Rider renders a frame into
  a dmabuf and passes the fd to niri, which reads those pixels directly — zero-copy.
  Think: *one image's worth of pixels both processes can see.*

- **swapchain** — an app can't use just one dmabuf: it couldn't draw frame N+1 while
  niri still displays frame N. So it rotates through several buffers (double/triple
  buffering). Vulkan formalizes this as a **swapchain**: a fixed, small set of images
  (typically 2–3). The render loop is **acquire** a free image
  (`vkAcquireNextImageKHR`) → render into it → **present** it (hand the dmabuf to the
  compositor). An image is *not free* while niri is still displaying/reading it; if all
  2–3 are tied up, `vkAcquireNextImageKHR` **blocks** — the render thread just waits
  (the "0% CPU, frozen" state in the stall).

- **The sync problem** — GPU work is **asynchronous**: "render this" / "composite
  this" return on the CPU *before* the GPU has actually finished. So passing the dmabuf
  isn't enough; you must know *when* pixels are ready and *when* everyone's done. Two
  questions:
  - **(A) producer→consumer:** before niri *reads* Rider's buffer, Rider's render into
    it must be finished, or niri shows a half-drawn frame.
  - **(B) consumer→producer:** before Rider *reuses* a buffer, niri must be done
    reading it, or Rider overwrites pixels still on screen.

- **fence** (a.k.a. sync object) — a GPU flag that gets **signaled** when some GPU work
  finishes; others can **wait** on it. The **acquire fence** answers (A) (signaled when
  Rider's render finishes; niri waits on it before compositing). The
  **buffer-release fence** answers (B) (signaled when niri's read finishes; Rider waits
  on it before reusing that swapchain image). **The release fence is the one that
  matters for the stall** — it's niri telling Rider "I'm done with image #2, you may
  render into it again."

- **implicit vs explicit sync** — *how* those fences are communicated, and the crux of
  the NVIDIA issue:
  - **Implicit sync:** the fences ride on the **dmabuf itself**, automatically, via the
    kernel/driver. You just pass the buffer and the driver silently makes reader wait
    for writer and vice-versa. Wayland historically relied on this; **AMD/Intel** do it
    correctly.
  - **Explicit sync:** the fences are passed as **separate objects** alongside the
    buffer. On Wayland that's the `wp_linux_drm_syncobj_v1` protocol — the client names
    an *acquire point* to wait on and a *release point* to signal. Nothing is hidden in
    the dmabuf.
  - **Why NVIDIA forces it:** the NVIDIA proprietary driver does **not** populate
    working implicit fences on its dmabufs. On an implicit-only compositor the release
    side never reliably fires → Rider's swapchain images are never marked free →
    `vkAcquireNextImageKHR` blocks → stall. NVIDIA needs **explicit** sync, which niri
    didn't implement (added in `d5b8576b`).

- **pre-commit hook** — when a client shows a new buffer it does a `wl_surface.commit`.
  niri (via smithay) registers a function that runs *just before* the commit is
  applied: it reads the incoming buffer's **acquire fence** and installs a "blocker" so
  niri won't composite the buffer until rendering is done (question A). The fix changed
  this hook to prefer the explicit-sync **acquire point** over the implicit dmabuf
  fence (the implicit one is unusable on NVIDIA); the matching **release point** is
  what frees Rider's swapchain image afterward.

One-line summary: *dmabuf* = the shared image, *swapchain* = Rider's rotating set of
them, a buffer isn't reusable until a *release fence* fires, that fence travels either
*implicitly* (broken on NVIDIA) or *explicitly* (what we added), and the *pre-commit
hook* is where niri consumes the acquire fence.

---

## 1. Rider has two completely different rendering paths

**Without Vulkan** (default Java2D / software / X11-GL via JBR): the UI is
**damage-driven**. AWT/Swing repaints *only* when something changes — input, caret
blink, model update. When idle it paints nothing, commits nothing, and needs nothing
from the compositor to stay alive. Frame callbacks are just a throttle it can take or
leave.

**With Vulkan** (`-Dsun.java2d.vulkan=True -Dsun.java2d.vulkan.accelsd=true`):
rendering goes through a Vulkan **swapchain** presented via the Wayland **WSI**
(window-system integration) layer. This changes the liveness model fundamentally,
because of how Vulkan presentation is paced on Wayland.

---

## 2. What a frame callback is, and how Vulkan FIFO uses it

`wl_surface.frame` is the compositor telling a client *"now is a good moment to draw
your next frame."* It is the standard vsync/throttle signal on Wayland.

A Vulkan swapchain in **FIFO** present mode (the vsync-locked default, "safe" mode)
must be throttled to the display. On Wayland there is no hardware vblank exposed to
the client, so the WSI implements FIFO throttling **by waiting on `wl_surface.frame`
callbacks**. Concretely the present thread does roughly:

```
vkAcquireNextImageKHR  → may block until a swapchain image is free
record + submit
vkQueuePresentKHR      → attaches buffer, requests wl_surface.frame, commits,
                          and won't let the next present proceed until the
                          frame callback arrives
```

So with Vulkan, **the render thread's forward progress is gated on receiving frame
callbacks.** No callbacks → the thread blocks in acquire/present → 0% CPU, just
waiting. That is exactly the "Rider does no CPU work during the stall" symptom. The
software path never has this dependency.

A swapchain also has a **fixed, small number of images** (typically 2–3). Once they
are all in flight and not released, `vkAcquireNextImageKHR` blocks hard. That is the
difference from a casual GL app — Vulkan turns "no callback" into a full deadlock,
not just a slow framerate.

---

## 3. The reveal trap: B gains primary scan-out but can't keep it

Throughout this writeup, **A and B are two separate instances of JetBrains Rider**
(each its own Vulkan client) running fullscreen on the same monitor. The stall is
triggered by switching focus/visibility from one to the other.

niri sends frame callbacks in two ways:

- **During a redraw**, to the surface that is the **primary scan-out output**.
- A **slow ~1 Hz fallback timer** for everything else.

And niri only redraws when there is **damage or an animation**.

The crucial, easy-to-get-wrong detail is what "primary scan-out output" actually
means. It is **not** "the focused window" or "the window on top." From smithay's
`PrimaryScanoutOutput::update_from_render_element_states`, it is driven entirely by
**`element_was_presented`** — *"was this surface's buffer actually composited into the
frame we just presented?"* — and it is **recomputed on every redraw**. A surface that
stops being composited gets its primary-scanout **actively cleared**:

```rust
// element was NOT presented this frame, on the same output we had → forget it
if !element_was_presented && same_output {
    *primary_scanout_output = None;
}
```

So primary scan-out is a property you have to **keep earning every frame** by being
composited, not a flag that sticks because you're visible.

Now switch A→B (both fullscreen, same monitor). Here is what actually happens to B
(this corrects an earlier, sloppier telling that claimed B never gets a redraw-path
callback at all):

1. **At the reveal**, the A→B switch is a layout change — that's damage, so niri
   redraws. In that redraw B is on top and gets composited (even if it's only B's
   *stale* last buffer) → `element_was_presented = true` → **B becomes primary
   scan-out and does get a frame callback via the redraw path.** This is exactly what
   intuition expects.
2. **B tries to present a fresh frame** off that callback. On NVIDIA it can't — its
   swapchain images are still held un-released (see §4), so `vkAcquireNextImageKHR`
   blocks. B produces **no new buffer, no new damage.**
3. **niri has nothing new to composite, so it stops redrawing** and goes idle once the
   reveal settles. The next time the scan-out state is evaluated, B was *not*
   presented → the branch above fires → **B's primary-scanout is cleared.**
4. With primary-scanout gone, the redraw path no longer targets B, so B drops back to
   the **1 Hz fallback** → the 1 fps grind.

So it is not that B is *denied* primary scan-out — it is that **B can't hold onto it.**
Keeping it (and the steady callback stream that comes with it) requires B to keep
getting composited every frame, which requires it to keep presenting fresh buffers,
which on NVIDIA is exactly what's blocked. The "keep refreshing itself" loop you'd
expect is real; the NVIDIA buffer wall is what stops it from closing.

> **B can only stay primary-scanout by producing fresh frames; it can only produce
> fresh frames by acquiring released buffers; on NVIDIA those buffers aren't being
> released.**

This is also why it's NVIDIA-specific: on AMD/Intel implicit sync releases the
buffers, so B keeps presenting, keeps being composited, keeps primary-scanout, and the
loop sustains itself — the trap never springs.

A normal damage-driven app sidesteps the whole thing — on reveal it just repaints and
commits, which keeps waking the compositor. Vulkan's present thread is blocked
independently of the AWT thread, so "I want to repaint" cannot help — the swapchain is
jammed.

---

## 4. Why this is NVIDIA-specific (the buffer-release half)

"The client can render the next frame" actually needs **two** things: pacing (frame
callbacks) **and** buffer release (the compositor telling the client "I am done
reading buffer N, you may reuse it").

Buffer release needs a sync mechanism:

- AMD / Intel work with **implicit sync** (fences travel with the dmabuf).
- The NVIDIA proprietary driver has **no working implicit sync** — it requires
  **explicit sync** (`wp_linux_drm_syncobj_v1`).

niri had not implemented explicit sync, so on NVIDIA it could not hand back release
fences → B's swapchain images were never released → even when a callback arrived,
`vkAcquireNextImageKHR` had nothing to acquire → frozen content. (This is exactly the
"red but frozen" we saw when we tried fast callbacks *without* explicit sync.)

So on NVIDIA you hit **both** failure modes at once. On AMD/Intel the buffer-release
half would work via implicit sync, masking part of the problem — which is consistent
with this being NVIDIA-specific.

---

## 5. Why it grinds at 1 fps and then "recovers" on its own (~10 s)

This looks paradoxical — a deadlock that fixes itself — but it isn't a true deadlock,
and "primary scan-out is recomputed every frame" (§3) is the key.

- **It never fully freezes.** niri's 1 Hz fallback timer fires every ~second and hands
  B a frame callback unconditionally. So B presents roughly **one frame per second**.
  That 1 fps *is* the "10 seconds of choppiness" — not a freeze, a grind.
- **The callback/scan-out side would recover in ~one cycle.** As shown in §3, the
  moment B presents a fresh buffer it gets composited → regains primary-scanout →
  starts getting redraw-path callbacks again. If this were the only factor it would
  snap back after the *first* fallback callback, not after ten seconds.
- **The buffer side is the slow part — and it's the actual ~10 s.** Each cycle B can
  only advance if a swapchain image is free to acquire. On stock niri (no explicit
  sync) the compositor releases a client buffer only when its **implicit dmabuf fence**
  signals; on NVIDIA those fences are broken/unreliable, so releases trickle out only
  as the GPU idles or a fence-wait **times out**. Until enough of B's 2–3 swapchain
  images are freed, B keeps collapsing back to the 1 Hz path. Once the backlog finally
  clears, B can present a fresh frame every cycle, primary-scanout sticks, and the
  redraw→callback loop locks in → it snaps to smooth.

So: the **1 Hz fallback** prevents a hard freeze, and the **~10 s** is the NVIDIA
swapchain images slowly getting released through broken implicit-sync fences. That is
also why explicit sync is half the fix — it frees buffers *immediately*, so there is
no backlog to wait out — and fast callbacks are the other half, removing the 1 fps
grind in the meantime.

(The "~10 s = implicit-fence release timeout/idle behavior" is the *inferred* part;
see §9. To confirm, run `WAYLAND_DEBUG=1` during the stall and check whether recovery
coincides with a burst of `wl_buffer.release` events.)

---

## 6. Why the fix works

It addresses both halves:

- **Explicit sync** (`wp_linux_drm_syncobj`, committed in `d5b8576b`) gives NVIDIA
  proper release fences → swapchain images get freed → the client can actually
  acquire and render. Fixes the *buffer* half.
- **Fast, continuous fallback frame callbacks** (the timer change) feed the blocked
  Vulkan WSI thread callbacks at a high rate **regardless of whether the window
  committed damage**. That breaks B out of the reveal trap: B's present thread unblocks,
  presents a real frame, which produces damage, and from there the normal
  redraw→callback loop can sustain itself. Fixes the *pacing* half.

Neither alone is enough:

- explicit sync alone → still stalls (no pacing);
- fast callbacks alone → froze (no buffer release).

That matches everything observed.

---

## 7. Why KDE / COSMIC don't have it

They do both things niri did not: they implement explicit sync (so NVIDIA buffer
release works), **and** their redraw/callback scheduling delivers callbacks to the
freshly-revealed window promptly instead of leaning on a 1 Hz safety net. So the
trap never springs there.

---

## 8. Why a "static" Rider is still constantly redrawing

Because Vulkan FIFO is a **continuous, callback-driven render loop**, not a
damage-driven one. Its thread is essentially:

```
present → request wl_surface.frame → block until callback → repaint → present → …
```

It repaints on *every* callback whether or not anything changed. To keep it
un-stalled we must keep feeding it callbacks — and when we feed it, it renders. So a
visually static Rider still emits a fresh (identical) frame per callback → constant
damage ("constantly red" in the compose/damage overlay).

This is inherent to the pacing fix, not a separate bug. You would see the same on
KDE/COSMIC (they just deliver callbacks at the monitor refresh rate, so it is less
obvious). The only knob worth tuning is the **rate**: the current build feeds at a
fixed ~4 ms (~250 Hz), which is faster than the display can present, so Rider renders
more redundant frames than necessary. Capping the fast interval to the output's
refresh rate cuts that waste without reintroducing the stall. It cannot be made truly
static (zero redraws) without breaking the fix.

---

## 9. Honest caveats / not fully proven

- **"Feed *all* windows, not just the visible one" is empirical.** Feeding only the
  focused window failed in testing, so the working build sprays every window. The
  most likely explanation is that the occluded instance's blocked present thread also
  needs callbacks (and possibly NVIDIA serializes the two Vulkan clients on the shared
  GPU), but this mechanism is *inferred*, not proven — the earlier focused-only
  attempts also had logic bugs, so they don't cleanly isolate the cause. The global
  spray definitely works; the precise reason it is *necessary* is not nailed down.
- **The "~10 s then it recovers" timing** (§5): the *framing* is grounded — the 1 Hz
  fallback keeps it at 1 fps, and recovery requires B to sustain fresh-frame
  presentation. What is *inferred* is that the specific ~10 s is the NVIDIA
  implicit-fence release timing (idle/timeout-driven) clearing the swapchain backlog.
  Confirm via `WAYLAND_DEBUG=1`: recovery should coincide with a burst of
  `wl_buffer.release` events, not with anything on the frame-callback stream.
- The exact internals of JBR's Vulkan present thread and NVIDIA's Wayland WSI are
  treated here as black boxes; the FIFO-throttled-via-frame-callbacks model is the
  well-established Wayland WSI behavior and fits all observations, but was not
  verified against JBR/NVIDIA source.





