# Missions (design)

Status: proposal. Nothing here is built yet. This doc captures the design and
the mockups so we can agree on it before writing code. The mockups are drawn on
top of real screenshots of the app, so they use the real layout and colors.

Watch the 80-second explainer: [missions-explainer.mp4](missions/missions-explainer.mp4).

## The problem

A board has one mate thread, and one thread has one context window. A big job
such as the security audit fills it, and the mate starts to lose track. A mate
that can't hold a big job can't follow it up either: nothing owns the
follow-up, so it depends on the mate remembering.

## The idea

A **mission** is a goal the mate works on over days. Each mission has its own
thread and its own page (a canvas). The canvas is the memory, so a thread can
stop and another can pick the work back up from it.

A mission has:

- **Goal**: one sentence.
- **Done when**: a checklist the mate writes and ticks off.
- **Waiting on**: what the mission is blocked on (a PR review, an answer from
  you, a Linear milestone). Clawban watches this and wakes the mate when it
  changes. A canvas alone can't wake anything.
- **Decisions**: a short list the mate reads first, every time ("squash-merge
  only", "ask before touching the sync server").
- **Linear milestone** (optional): link one, and its progress updates the
  mission by itself. The milestone's owner shows on the mission, because not
  every milestone is engineering work.
- **Autonomy**: how much the mate may do without asking.

## The mate starts missions

You don't fill in a form. You talk to the mate, and when a job is big enough it
proposes a mission in the chat. You can also say "make this a mission".

The mate calls a new tool, `clawban_start_mission`, with the goal, a done-when
list, an optional Linear milestone, and the autonomy it suggests. Clawban shows
that as a confirm card in the chat. Nothing starts until you press **Start
mission**. **Edit first** lets you change any field, and **Not now** drops it.

![The mate proposes a mission](missions/mate-proposes.png)

## Missions on the board

Missions list in the sidebar under the board's name. A mission that is waiting
on you shows an "asks" badge, the same idea as the "Needs you" badge boards have
today. The status row shows the live mission and how far along it is.

![Board with missions in the sidebar](missions/board-sidebar.png)

## The mission canvas

The mission's page is a canvas, so it reuses what canvases already do. It shows
the done-when checklist, what the mission is waiting on, the decisions the mate
reads first, the Linear milestone with its owner and progress, linked PRs and
cards, and an activity log of what the mate did.

![The mission canvas](missions/mission-canvas.png)

## Decisions made

- **The mate starts missions**, with a confirm card. No manual form.
- **Clean switching, not parallel threads.** One mission is live per board.
  Switching pauses the current mission by writing its state to its canvas, and
  resumes the next one from its canvas. No collisions, no extra cost.
- **One mate per board.** A board's missions share that board's mate. A global
  mate that sees every board is a later question.
- **Ask first by default.** Merging and anything outward-facing is always the
  user's call, whatever the autonomy setting is.

![Switching missions](missions/switching.png)

## Inbox

A mission's questions go to the inbox the app already has, with the mission
named on each item, so you answer everything in one place. A finished mission
files an item there too, with a link to its canvas.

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
- A mate that proposes missions too eagerly is noise. The proposal should be
  rare, and "Not now" should teach it to back off for that board.

## Suggested first version

1. Mission model per board: goal, done-when, waiting on, decisions, autonomy.
2. `clawban_start_mission` and the confirm card in the mate chat.
3. The mission canvas as the page, written by the mate.
4. Sidebar list of missions and the switch (pause, resume).
5. "Waiting on" wake-ups for PRs and Linear milestones.
6. Mission questions in the inbox.

Not in the first version: mission templates, mate-to-mate handoffs between
boards, parallel live missions.

## Open questions

- Does the Linear link go both ways (ticking an item on the mission updates
  the milestone), or only milestone to mission?
- Who can own a mission when the Linear milestone owner isn't the board's user?
- What should "done" mean when the done-when checklist and the Linear milestone
  disagree?
