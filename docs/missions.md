# Missions (design)

Status: proposal. Nothing here is built yet. This doc captures the design and
the mockups so we can agree on it before writing code. The mockups are drawn on
top of real screenshots of the app, so they use the real layout and colors.

Watch the 80-second explainer: [missions-explainer.mp4](missions/missions-explainer.mp4).
(It predates two decisions below: the mate starting missions, and missions as
slices of the board.)

## The problem

A board has one mate thread, and one thread has one context window. A big job
such as the security audit fills it, and the mate starts to lose track. A mate
that can't hold a big job can't follow it up either: nothing owns the
follow-up, so it depends on the mate remembering.

## The idea: a mission is a slice of the board

The mate belongs to a board, so a mission belongs to a board too. A mission is
a goal plus a set of that board's cards. It is done when its cards are done.
There is no separate checklist: the board's real progress is the mission's
progress.

A mission has:

- **Goal**: one sentence.
- **Cards**: the board's cards that make up the work. The mate can add cards to
  the board for the mission as it goes. A card belongs to at most one mission.
- **Waiting on**: what the mission is blocked on (a PR review, an answer from
  you). Clawban watches this and wakes the mate when it changes.
- **Decisions**: a short list the mate reads first, every time ("squash-merge
  only", "ask before touching the sync server").
- **Autonomy**: how much the mate may do without asking.
- **A canvas**: the mission's page, which holds the goal, what it's waiting on,
  the decisions, and an activity log. It is the memory a paused mission resumes
  from.

## Linear: milestones are missions

A board already links to a Linear project, and Linear milestones live inside
projects. So a Linear milestone maps to a mission, and the milestone's issues
are the mission's cards. The milestone's owner shows on the mission, because not
every milestone is engineering work. Boards without Linear still get missions,
made by the mate from the board's own cards.

## The mate starts missions

You don't fill in a form. You talk to the board's mate, and when a job is big
enough it proposes a mission in the chat. You can also say "make this a
mission".

The mate calls a new tool, `clawban_start_mission`, with the goal, the cards it
would use (existing ones, plus new ones it would add), an optional Linear
milestone, and the autonomy it suggests. Clawban shows that as a confirm card.
Nothing starts until you press **Start mission**. **Edit first** lets you change
any of it, and **Not now** drops it.

![The mate proposes a mission](missions/mate-proposes.png)

## Missions on the board

The board's missions list in the sidebar. Picking one filters the board to that
mission's cards: the rest fade back, and the status row shows the mission and how
many of its cards are done. "Show all cards" clears the filter. A mission waiting
on you shows an "asks" badge, like the "Needs you" badge boards have today.

![The board filtered to one mission](missions/board-sidebar.png)

## The mission canvas

![The mission canvas](missions/mission-canvas.png)

## Switching

One mission is live per board, and the board's one mate works on it. Switching
is a change of focus: the mate writes the live mission's state to its canvas,
then picks up the next mission from that mission's canvas. Events a paused
mission waits on are held and replayed when you switch back to it.

![Switching missions](missions/switching.png)

## Decisions made

- **A mission is a slice of its board**: a goal and a set of the board's cards.
  Done when its cards are done.
- **Linear milestones map to missions**, with their issues as the cards.
- **The mate starts missions**, with a confirm card. No manual form.
- **One mate per board, clean switching.** One mission is live per board. No
  parallel threads.
- **Ask first by default.** Merging and anything outward-facing is always the
  user's call, whatever the autonomy setting is.

## Inbox

A mission's questions go to the inbox the app already has, with the mission
named on each item. A finished mission files an item there too, with a link to
its canvas.

## Wake-ups

Clawban already polls PRs and watches threads, so the wake-up reuses that: when
a card of the live mission changes column, its PR merges or gets a review, or a
milestone moves, Clawban sends the mate an update, the way `clawban_watch_pr`
does today.

## Risks

- A mate running unattended can do the wrong thing for hours. The default stays
  on "ask first", and every action the mate takes on its own is logged on the
  canvas.
- Resuming from a canvas is only as good as the canvas. The mate has to write
  state as it goes, not only when it pauses.
- Held events can pile up on a long-paused mission. Cap them and say so on the
  mission when they overflow.
- A mate that proposes missions too eagerly is noise. "Not now" should teach it
  to back off for that board.

## Suggested first version

1. Mission model per board: goal, cards, waiting on, decisions, autonomy.
2. `clawban_start_mission` and the confirm card in the mate chat.
3. Sidebar list of missions, and filtering the board to one mission.
4. The mission canvas, written by the mate, and the switch (pause, resume).
5. Wake-ups when a mission's cards or PRs change.
6. Linear milestone to mission mapping.

Not in the first version: mission templates, mate-to-mate handoffs between
boards, parallel live missions.

## Open questions

- Should a card be able to belong to two missions? This doc says no.
- When a Linear milestone gains an issue, does the card join the mission on its
  own, or does the mate ask?
- What happens to a mission's cards when the mission is cancelled?
