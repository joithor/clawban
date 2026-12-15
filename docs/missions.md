# Missions (design)

Status: proposal. Nothing here is built yet. This doc captures the design and
the mockups so we can agree on it before writing code.

## The problem

A board has one mate thread, and one thread has one context window. A big job
such as the security audit fills it, and the mate starts to lose track. A mate
that can't hold a big job can't follow it up either: nothing owns the
follow-up, so it depends on the mate remembering.

## The idea

Watch the 80-second explainer: [missions-explainer.mp4](missions/missions-explainer.mp4).

A **mission** is a goal the mate works on over days. Each mission has its own
thread and its own page (a canvas). The canvas is the memory, so a thread can
stop and another can pick the work back up from it.

A mission has:

- **Goal**: one sentence from you.
- **Done when**: a checklist the mate writes and ticks off.
- **Waiting on**: what the mission is blocked on (a PR review, an answer from
  you, a Linear milestone). Clawban watches this and wakes the mate when it
  changes. A canvas alone can't wake anything.
- **Decisions**: a short list the mate reads first, every time ("squash-merge
  only", "ask before touching billing").
- **Linear milestone** (optional): link one, and its progress updates the
  mission by itself. The milestone's owner shows on the mission, because not
  every milestone is engineering work.
- **Autonomy**: how much the mate may do without asking.

![The app with missions](missions/app-overview.svg)

## Decisions made

- **Clean switching, not parallel threads.** One mission is live per board.
  Switching pauses the current mission by writing its state to its canvas, and
  resumes the next one from its canvas. No collisions, no extra cost.
- **One mate per board.** A board's missions share that board's mate. A global
  mate that sees every board is a later question.
- **Ask first by default.** Merging and anything outward-facing is always the
  user's call, whatever the autonomy setting is.

![Switching missions](missions/switching.svg)

## Starting a mission

![New mission](missions/new-mission.svg)

## Inbox

The inbox collects every open decision across missions, so you answer them in
one place. A finished mission shows up there too, with a link to its canvas.

![Inbox](missions/inbox.svg)

## Wake-ups

Each live mission has a "waiting on" list. Clawban already polls PRs and
watches threads, so the wake-up reuses that: when something on the list changes
(a PR merges, a review lands, a milestone moves), Clawban sends the mate an
update, the way `clawban_watch_pr` does today. A paused mission doesn't get
woken. Its events are held and replayed when you switch back to it.

## Risks

- A mate running unattended can do the wrong thing for hours. The default
  stays on "ask first", and every action the mate takes on its own is logged
  on the canvas.
- Resuming from a canvas is only as good as the canvas. The mate has to write
  state as it goes, not only when it pauses.
- Held events can pile up on a long-paused mission. Cap them and say so on the
  mission when they overflow.

## Suggested first version

1. Mission model per board: goal, done-when, waiting on, decisions, autonomy.
2. The mission canvas as the page, written by the mate.
3. Sidebar list of missions and the switch (pause, resume).
4. "Waiting on" wake-ups for PRs and Linear milestones.
5. Pickers from every mission in the inbox.

Not in the first version: mission templates, mate-to-mate handoffs between
boards, parallel live missions.

## Open questions

- Does the Linear link go both ways (ticking an item on the mission updates
  the milestone), or only milestone to mission?
- Who can own a mission when the Linear milestone owner isn't the board's user?
- What should "done" mean when the done-when checklist and the Linear milestone
  disagree?
