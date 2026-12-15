# Lessons from real integrations

What we learned building Tide as a Chrono replacement and putting it into Acid's own games: a football
match game (players, bots and the ball, with tackles judged on the timeline) and a football manager sim
(match bodies across several venues, plus a hub). It is for anyone using Tide in a game or working on
Tide itself. Dates are when the lesson was learned.

Tide is the motion member of the Harbor family: [Current](https://acidgorgon.github.io/Current/)
(networking), [Ripple](https://acidgorgon.github.io/Ripple/) (state sync),
[Anchor](https://acidgorgon.github.io/Anchor/) (saving), Tide (motion) and
[Lighthouse](https://acidgorgon.github.io/Lighthouse/) (profiling).

## 1. Why Tide exists

Before Tide, the football match game ran a patched Chrono 2.2.0. What we found there shaped Tide's design
(2026-11-05 to 2026-11-17):

| Found in Chrono | Effect | What Tide does |
|---|---|---|
| Client sent only when `now - lastSent >= tick`, then set `lastSent = now` | 48 to 51 sends/s with uneven gaps, whatever the frame rate | Fixed send schedule (`last + tick`) |
| Server relayed only the newest packet per player per frame | Dropped samples, jumpy remote players | Relays every sample, encoded once, copied to each receiver |
| Buffer = tick + 2 x latency deviation | Batched relay (1 to 2 packets per 60 Hz frame) looks like jitter, so the buffer grew to ~37 ms | Batch-aware buffer: offset from the newest sample of each batch, size = 95th percentile of real need |
| 22 B per relayed player update | 22 nearby players ~45 KB/s download | 10 B records, interest tiers, byte budget |
| Characters in native mode | Roblox still replicated characters too (two streams), and the server judged tackles on Roblox's copy, 0 to 60 ms off from what clients drew | The lock: one timeline, judged with `Tide.at` |
| No velocity, spin or events | No ball, no animations | Ball channel, animation channel, timeline state |

Lessons worth keeping from that work:

- **Latency was not the main win.** The patched Chrono drew remote players ~55 to 65 ms behind at 27 ms
  ping; the floor without prediction is ~45 to 50 ms. The real gains were bytes, one timeline, and bots,
  ball and NPCs on the same system.
- **The 60 Hz server relay is a structural floor** (~17 ms). A higher send rate buys only a few ms for a
  lot more receive bytes.
- **Measure before tuning.** An in-game readout of "ms behind = net + buffer + drift + extra" per remote
  player (updates/s, gaps, jitter) made every change checkable. Write such readouts with `warn`, not
  `print`: one game's anti-cheat flagged client `print` output on live.
- **Keep a kill switch** for any new buffer logic (a workspace attribute every client reads), so it can be
  turned off on live without a publish.

## 2. Design rules for the library

- **Very easy to use.** `Tide.start({ players = true })` must be enough for a normal game. Everything else
  (lock, animations, state, ball) is opt-in.
- **Zero allocations in steady state**, checked by `tests/test_alloc.luau`. That test once flaked because
  of GC stack regrowth; make allocation tests robust to the VM, not lenient.
- **Checked, never thrown.** Bad uploads are counted and dropped; `Tide.onSuspicious` reports them.
- **Benchmark against what it replaces** (patched Chrono) in the shared harness: on 22 players Tide used
  13.8 vs 20.2 KB/s and 171 vs 689 us of server time (2026-11-17).
- **Made with Claude notice.** README and docs home keep the short notice: "**Made with Claude.** Most of
  Tide was written with [Claude](https://claude.ai), Anthropic's AI, to speed up my own Roblox workflow.
  Issues and pull requests are welcome." README: a `> [!NOTE]` alert after the intro. Docs home: a
  `::: tip Made with Claude` block right after the frontmatter. Every Harbor library and every docs rebuild
  keeps it (Acid 2026-11-16).

## 3. Integration lessons

### Turn every piece on behind its own switch

The football match game used separate switches for Tide players, bots, ball motion, view-time judging
and the lock (`LibsConfig.Tide`, `TideBots`, `TideBall`, `TideJudge`, `TideLock`). Rules that held up:

- All switches off must equal the live game exactly. Test the off path too.
- Migrate in a test place first, never the live place.
- The lock and view-time judging together need their own review and test; do not flip both at once.

### Judge at view time, but bound what the client claims

Judging tackles at the time the client saw them (`Tide.at(target, seenAt)`, see
[Time and rewind](./guide/time-and-rewind.md)) removes the gap between what players see and what the
server checks. An attack review found a hooked client could then fake its own pose and back-date its
time claim. What closed it in the football match game (2026-11-27):

- Clamp the claimed time (as in the docs example).
- Believe the client's Tide pose only within a tolerance of the server's own copy (it used 1.5 studs and
  0.10 s late); outside it, fall back to the old answer. Log the mismatch, never kick on it.
- Honest slides, dives and frames after a hitch break a tight tolerance. Allow slack forward along the
  body's own path and a short grace (1.5 s) after the server places a character.
- Ship a compare mode first: judge both ways, count where they differ, calibrate the numbers from those
  counts in real play.

### Low ping should not be a disadvantage

Players in the football match game reported that very low ping lost duels. The cause was a ping-based "lag
help" (up to 0.3 s) that favoured laggy players, not the network. Do not fake ping. View-time judging is
the fix; if not enough, lower the lag-help cap (2026-11-29).

### Animations with an AnimationController

The football match game loaded animation tracks at `CharacterAdded` on an `AnimationController`. Switching
on `animationsOwnerLocal` there would have orphaned those tracks, so it stayed off for that game. Check how
your game loads tracks first (see [Animations](./guide/animations.md)).

### Ball on Tide

The ball moved to its own Tide channel with the game's touch prediction kept. Repeat the rest state a few
times (the game used 4) and send a keep-alive (1 s), or a client that missed the last packet keeps
drawing a ball that is still rolling.

### Bots and crowds

- Do not write `WalkSpeed` or call `MoveTo` every frame on bots (one game did during staggers); throttle
  it. Re-assert the network owner of server bots.
- An ambient crowd that already replicates as routes (start, end, speed) costs ~0 B/s steady. Keep that
  model; do not stream crowd NPCs per frame through Tide. The client draw cost is the real limit there.

### Several venues in one server

In the football manager sim's Studio test (server + 2 clients, 2026-11-18): the hub had no Tide traffic, a
spectator drew all 10 bodies in ~1 s, two matches at once each drew only their own, returning to a
streamed-out venue rebound all 10 models in 0.6 s, and hand-overs popped at most 0.15 studs. A bug found
there (`removed` firing with a nil model at match end) was fixed in v0.4.2.

### Vendoring

Games vendor Tide's `src`. Re-vendor after every Tide change and keep the vendored commit in the game's
notes, so you know which fixes the game has.

## 4. Developing Tide

- After resolving a merge conflict in the GitHub web editor, run CI before merging: one such resolution
  silently dropped `StateApply.step` and `flushReliable` and turned CI red (2026-11-17).
- Review found real bugs in every release (8 in v0.2, 6 in v0.3). Keep an independent review pass per PR.
- Studio tests with several clients: tool calls to the server and client windows run one after another,
  not in parallel.

## 5. Open issues

- `RESEND` asks for at most 64 missing models per message. Not tested with 4 or more busy venues.
- Lock + view-time judging together is not yet reviewed as a pair.
- The judging tolerances above need calibrating from compare-mode counters in real play.
