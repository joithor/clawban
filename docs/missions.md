# Missions (design)

Status: v1 is built (see "Built so far" below). This doc captures the design and
the mockups. The mockups are drawn on
top of real screenshots of the app, so they use the real layout and colors.

Videos: [missions-quick.mp4](missions/missions-quick.mp4) (28 s, the plan-first
flow) and the older [missions-explainer.mp4](missions/missions-explainer.mp4),
which predates it.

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

- **Phase**: Plan, Approve, Build or Closing checks.
- **Goal**: one sentence.
- **Cards**: the board's cards that make up the work. The mate can add cards to
  the board for the mission as it goes. A card belongs to at most one mission.
- **Waiting on**: what the mission is blocked on (a PR review, an answer from
  you). Clawban watches this and wakes the mate when it changes.
- **Decisions**: numbered (D1, D2, ...), each tagged *owner decision* (your
  words) or *agent default*. The mate reads them first, every time. Untagged
  assumptions go to open questions, never into the plan.
- **Closing checks**: the performance and bug sweeps that must pass before the
  mission is done.
- **Autonomy**: how much the mate may do without asking.
- **A thread in the mate chat**: where you talk to the mate about this mission,
  and where its updates and questions show up.
- **A canvas for notes**: each mission is linked to its own Clawban canvas,
  the same kind boards link today. The mate keeps its working notes there as it
  goes (goal, waiting on, decisions, what it tried, activity log), and you can
  read or edit it. You see it as the mission's header and its Details; the mate
  resumes from it after a switch.

## In the chat: one line, and a canvas for the plan

The selected mission sits above the mate chat as one line: phase, title,
progress, the mission's canvas and Show on board. Its chevron folds the
mission's cards away (remembered per board); folded, the one thing it needs
from the user stays in reach (Review plan, Continue S<n>), and decisions the
mate asks always show. Unfolded it adds the goal, the stage list, and a Details
disclosure (decisions, assumptions, how it runs, Linear sync).

The big picture lives on the mission's canvas: the mate publishes it with
`clawban_canvas_publish {mission}` once planning starts and keeps it current
(goal, a diagram of the stages, decisions, assumptions, where each stage
stands). A mission without one shows **Make canvas**, which asks the mate for it.

## Linear: milestones are missions

A board already links to a Linear project, and Linear milestones live inside
projects. So a Linear milestone maps to a mission, and the milestone's issues
are the mission's cards. Boards without Linear still get missions, made by the
mate from the board's own cards, and nothing about a mission ever needs Linear.

**Mirroring is opt-in, per mission.** A mission writes nothing to Linear until
the user turns on **Sync to Linear** under its header's Details (off by default, also for
missions saved before the switch existed). A board without Linear shows no
switch; a Linear board without a project shows "Pick a Linear project for this
board to sync missions". Turning it off stops syncing and leaves the milestone
in Linear as it is. The mate is told the switch exists, and not to manage it.

What syncs, once on and the mission has reached Build (or Checks or Done):

- The mission gets a milestone in the board's project, named after its title
  with its goal as the description. Title and goal sync both ways, field by
  field: Linear's change is taken unless the mission changed that field too,
  in which case the mission wins and is pushed.
- Its cards' issues are put in the milestone: an edited card carries it on its
  next push, and other cards are moved by a small separate call (one failure
  ends that loop until the next pass). A card taken out of the mission is taken
  out of the milestone.
- Moving an issue to another synced mission's milestone in Linear moves the
  card to that mission; taking it out of the mission's milestone takes the card
  out of the mission. A new issue in a synced milestone arrives in its mission.
  Milestones no mission mirrors are never imported.
  A move in Linear to a milestone no mission mirrors also takes the card out of
  its mission. A card with unpushed local edits keeps its mission, and its issue
  is put back in the mission's milestone (local wins, as for every field).
- A milestone deleted in Linear turns sync off for that mission, with a note in
  its header ("The Linear milestone was deleted, so sync was turned off.").

What never syncs: the phase, stages, checks, decisions, plan and notes stay in
Clawban. A milestone error never fails the board's sync; it shows in the
board's sync status until the next clean pass. Demo runs never reach Linear.

## How a mission runs: plan first, then build

This copies the workflow Joi built and uses day to day (`system-design`,
`autoplan`, `specToProvenPR` in
[jthorare/agentic-workflow](https://github.com/jthorare/agentic-workflow)):
build a big plan, grill it, then build autonomously. A mission has four phases.

1. **Plan.** You talk to the board's mate. When a job is big, it offers a
   mission (`clawban_start_mission`, shown as a confirm card). Nothing is built.
   The mate asks one decision at a time, with background, a concrete example
   and options, and records each answer in your words as **D1, D2, ...**. Every
   number or rule it has to assume is tagged **agent default** and listed as an
   open question until you decide it. No cards exist yet.
2. **Approve.** Five reviews run on the plan in parallel (product,
   architecture, design, developer experience, security) and merge into one
   verdict (PASS, NEEDS_WORK, BLOCKED) that names where the lenses disagree.
   You approve the plan. **Only then are the cards created**, one per stage.
3. **Build.** One PR per card. Each card's agent proves the change in the
   running app before it opens its PR; green tests alone don't count. The
   mission stops at each stage or runs on, per its autonomy setting, and always
   stops for you to merge.
4. **Closing checks.** A performance sweep and a bug sweep. They are checks,
   not PRs. The mission is done when its cards are done **and** both pass.

![The mate proposes a mission](missions/mate-proposes.png)

![Planning: one decision at a time, agent defaults kept apart](missions/mate-plan.png)

![Approve: the review verdict, the stages, the closing checks](missions/mate-approve.png)

**Autonomy** is asked once, up front, as in Joi's `specToProvenPR`: *pause after
each stage* (a checkpoint per PR, the default) or *run to the end* (the
autonomous contract). Merging, and anything outward-facing, is always your call.

**When the build finds something new.** Tanner asked how you stay in the loop as
things are uncovered. Beyond the per-stage checkpoint, a finding that shows the
plan is wrong (not a style or error-path issue) stops the card and sends the
mission back to Plan: the mate asks you the new decision in the thread, and the
mission shows "Plan" again until you answer. Blocking questions never run on a
guessed default, even under "run to the end".

A mission can start from a Linear project or milestone. Its decisions, plan and
notes sync to a Linear document so teammates can read them (see open questions).

## Missions live in the mate chat

The mate chat is where you spend most of your time, so that is where missions
live. Each mission is a thread in the board's mate chat, next to the general
"Board" thread. There is no separate mission page to go to.

A mission's thread has:

- **A pinned header**: the goal, the mission's cards as status chips, how many
  are done, the Linear milestone and its owner, the autonomy setting, and Pause
  and Details. Details opens the decisions and the full activity log.
- **Updates as quiet rows**: a card moving column, a PR merging, an agent
  failing. They come from the same polling Clawban already does.
- **Questions as cards you answer in place**: a question names the card it
  blocks and offers the likely answers as buttons, plus Reply. Your answer
  unblocks the mate and is saved as a decision if it is one.
- **A composer tied to the mission**, so whatever you type goes to that mission.

### What a click opens

Clicking a mission, in the sidebar or as a tab, opens the mate on that
mission's thread. It does not open an agent. Agents stay per card: each card's
agent is its own T3 thread, which the mate starts and retries. You reach a
card's agent from the card, or from "Open in T3" on an update row in the
thread.

### Full view

The mate gets a full-window view (⌘B toggles back to the board):

- **Left**: the mate's threads: Board chat, then each mission with its
  progress, and an "asks" badge on any mission waiting on you. Finished missions
  stay listed, greyed out.
- **Middle**: the selected mission's thread.
- **Right**: the mission's cards, drawn as the real board cards, grouped by
  column. "Filter board" jumps to the board filtered to them.

![Full view: the mate chat, with missions as threads](missions/mate-home.png)

### Docked beside the board

With the board open, the mate panel has a tab per mission at the top. Picking
a mission's tab also filters the board to that mission's cards: the rest fade
back, and the status row says how many of the mission's cards are done. The
board's sidebar lists the same missions, and clicking one opens its tab.

![Docked: a mission tab, with the board filtered to its cards](missions/mate-docked.png)

## Switching

One mission is live per board, and the board's one mate works on it. Picking a
mission's thread or tab is the switch, and the switch is a change of focus: the mate writes the live mission's state to its canvas,
then picks up the next mission from that mission's canvas. Events a paused
mission waits on are held and replayed when you switch back to it.

![Switching missions](missions/switching.png)

## Decisions made

- **A mission is a slice of its board**: a goal and a set of the board's cards.
  Done when its cards are done.
- **Linear milestones map to missions**, with their issues as the cards, only
  for missions the user opts in.
- **Plan first, then build** (from Joi's workflow): decisions, then an
  approved plan, then cards. The mate starts missions, with a confirm card.
- **Missions live in the mate chat.** Each mission is a thread with a pinned
  header, its questions answered in place. The board and the canvas are views
  of the same mission, not separate places you have to go.
- **One mate per board, clean switching.** One mission is live per board. No
  parallel threads.
- **Ask first by default**: pause after each stage. Merging and anything outward-facing is always the
  user's call, whatever the autonomy setting is.

## Inbox

A mission's questions appear in its thread first, and the thread gets an "asks"
badge. They also go to the inbox the app already has, with the mission named on
each item; answering in either place answers both. A finished mission files an item there too, with a link to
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

## Built so far

Steps 1 to 4 below are built (branch `missions-v1`): the mission model on a
board, `clawban_start_mission` with the proposal card, the planning thread
(`clawban_mission_ask` decision cards, numbered D1, D2, ..., and agent defaults
kept apart via `clawban_update_mission`), and mission tabs in the docked mate
panel, with clean switching (picking a tab tells the mate).

Step 3, Approve, is built in a first form. The mate submits the plan with
`clawban_submit_plan` (a summary and stages, each a full card brief; thin
briefs are refused, and it waits until no decision is pending). Clawban asks
the board's minion to vet it cold with `clawban_review_plan`, which reads the
whole plan and then records one verdict (PASS, NEEDS WORK, BLOCKED) with
findings; the mate hears it. Without a minion the mate vets it itself. The
user sees an approve card: the plan, the verdict and findings, the stages
S1..Sn, the closing checks and how many things are still assumed. **Approve**
makes one card per stage in To Do, linked to the mission, and moves it to
Build; the mate is told the card ids, how far to build before stopping, that
each PR needs proof in the running app, and never to merge. **Keep planning**
(with an optional note) sends it back to Plan with its stages kept. A BLOCKED
verdict disables Approve. The review is one pass, not yet five lenses.

Step 7, Build, is built in a first form. Stage briefs must carry a **Proof**
section (steps to run in the app, what to see, a screenshot path) or
`clawban_submit_plan` refuses them. Each stage's status comes from its card
(not started, agent working, PR open, merged). A stage's agent is told to put
its proof in the PR description under a `## Proof` heading, and Clawban takes it
from there: when the PR poll reads a PR, the first section headed Proof, Proof
of work, Verification, Verified or Screenshots (any level, any case; up to the
next heading of the same or a higher level, headings inside code blocks and
HTML comments ignored, capped at 1500 characters, links kept as written) fills
the stage's proof when it has none, and is taken again while that proof came
from the PR and the section's text changes. If the section is later removed or
emptied, the proof already taken is kept. Proof the mate records with
`clawban_stage_proof` (for a PR without the section) always wins and is never
replaced by the PR; recording again also replaces one taken from the PR.
Capture runs only in Build and reads only the PR description the poll already
fetched: it is the agent's own claim, trusted like the mate's, and Clawban
takes no screenshots and runs nothing itself. The checkpoint note says when the
proof was taken from the PR description, and the mate's mission info marks it
(`proof_source: pr`). The Build card in the mission tray lists S1..Sn with
status, proof ("proof", "proof · from PR", or "no proof"; a click shows the
whole text) and PR number. Stages build on top of each other
and `clawban_start_agent` has no base branch, so **the next stage never starts
before the previous stage's PR is merged**. Clawban tells the mate once per
stage when its PR is up (record proof if missing, tell the user). With *pause
after each stage* the mate then stops, the Build card offers **Continue to S<n>**
once the previous PR is up, and the Continue message tells the mate to start the
next agent only after the previous PR has merged (if it hasn't, the mate says it
is waiting on that merge; if the user already pressed Continue, Clawban tells it
when the merge lands). With *run to the end* the mate is told once when a stage
has merged and starts the next one then. When every stage is merged the mission
moves to Checks and the mate is told once. Merging is never automated. If the
build shows the plan is wrong, the mate stops the card and asks a new decision
with `clawban_mission_ask`; the stepper shows Plan and the Build card says
"Waiting on your decision" until it is answered. `-demo-build` seeds a mission in
Build (S1 merged with proof taken from its PR, S2 with its PR open and no
proof, S3 not started).

**Closing checks.** When every stage is merged the mission moves to Checks and
each check (performance sweep, bug sweep) is pending. Clawban sends the board's
minion (the mate when there is no minion) one request, once, and marks both
running; a failed send is tried again on the next poll without duplicates. The
request lists the goal, the user's decisions, each stage with its card, PR and
proof, and what each sweep means: the performance sweep looks at the merged
PRs for regressions (main-thread work, extra redraws, repeated network or disk
work, unbounded lists, memory) and measures in the running app where it can; the
bug sweep reads every PR's diff together for bugs, edge cases, error paths and
how the stages fit, and runs the tests. They are checks, not PRs: they never
open, merge or push anything. The runner calls `clawban_check_result` (minion or
mate only; Checks phase only): with just `mission` it returns everything the
sweeps need, then once per check with `check`, `result` (pass or fail),
`summary` and `findings`. The mate hears each result a minion records. When both
pass the mission is done and the mate is told once to say so in the chat; the
tab goes away, so that message is the user's confirmation. A failed check tells
the mate to propose fixes to the user: fix work is new cards the mate adds with
`clawban_add_cards` and attaches with `clawban_update_mission` add_cards, and
merging them is the user's call. The Checks card shows each check's state
(Running…, PASS, FAIL), summary, findings and who ran it. **Run checks again**
(after fix cards merge) clears both results and sends the request again;
**Finish anyway** (shown only while a check failed or is unfinished, with a
confirmation) closes the mission and tells the mate, which confirms it to the
user. `-demo-checks` seeds a mission in Checks (stages merged, performance
passed with two findings, bug sweep failed with three).

**Board filter and full view.** In a mission's header in the mate panel, **Show on
board** makes the board show only that mission's cards; the status row under the
toolbar then shows a chip "Mission: <title> · N cards, D done" and its ✕ (or
**Showing on board** in the header) turns the filter off. The filter follows you
when you switch to another mission's tab; the Board tab, or the mission
finishing or being cancelled, clears it. The mate's **full view** is opt-in: the
expand button in the docked panel's header makes the mate cover the board, with
the Board chat, the open missions (phase, done/total, "asks" and "approve"
badges) and the recently done ones on the left, and the selected mission's tray
and chat on the right. Esc (also from the composer), **Show board**, the header
button or the toolbar Mate button go back to the board with the docked panel as
it was.

**Linear milestones (opt-in).** Built as described under "Linear" above: the
**Sync to Linear** switch in the mission header, the milestone made and kept in
step by the board's Linear sync (before the card push), cards following their
issues' milestones, and the deleted-milestone note. Cards remember their issue's
last known milestone (`CardLinear.milestoneID`). The GraphQL path is checked by
tests against a fake server; the MCP tool names it uses (`list_milestones`,
`save_milestone`, `save_issue` with `milestone`) are unverified against Linear's
MCP server, so an MCP reply it can't read is treated as unknown, never as a
deleted milestone or a cleared issue. `-demo -demo-missions-linear` makes
Trailhead a Linear board with a project and a synced Build mission.

The mate prompt teaches all of it (`MateUpdates` v15). Not built yet: the
five-lens review and starting a mission from an existing Linear project or
milestone. Proof capture is built in the form above: from the PR description's
Proof section only, with no screenshots or app runs of Clawban's own. `-demo -demo-missions` seeds Trailhead with three missions to
look at; add `-demo-approve` to open on the one waiting for approval,
`-demo-build` for one in Build, `-demo-checks` for one in Checks, `-demo-filter`
to start with the board filtered to the mission it opens on, or `-demo-full` to
start in the full view.

## Suggested first version

1. Mission model per board: goal, phase, decisions (tagged), cards, autonomy.
2. `clawban_start_mission` and the confirm card; the planning thread with
   decision cards answered in place.
3. Approve step: the five-lens review, then creating the cards.
4. Mission threads in the mate chat: tabs when docked, a pinned header with
   the phase, updates as rows.
5. The mate's full view, and filtering the board to one mission.
6. The canvas behind each thread, written by the mate, and the switch.
7. Build: proof before each PR, pause per stage, wake-ups on PR changes.
8. Closing checks (built), then Linear milestone sync (built, opt-in).

Not in the first version: mission templates, mate-to-mate handoffs between
boards, parallel live missions. Later, from Joi's workflow: a check that two
cards that aren't ordered don't write the same files (so a mission's cards can
run in parallel), and a token and time budget per card.

## Open questions

- Should a card be able to belong to two missions? This doc says no.
- When a Linear milestone gains an issue, does the card join the mission on its
  own, or does the mate ask?
- What happens to a mission's cards when the mission is cancelled?
- Should the full view be the default when you open a board that has missions,
  or should the board stay the default?
- Where should the mission live for teammates: a Linear project (Joi), a
  milestone (Tanner), or either? The plan and decisions would sync there so it
  works for more than one person.
- **Should missions be mates that talk to each other on a message board?** Each
  mission would have its own mate (and context), and mates would post to a
  shared board to hand off or ask each other. It fixes context limits and
  allows parallel missions, but it breaks "one mate per board, one mission
  live", and it needs rules for who may ask whom and what a human sees. This
  doc keeps one mate per board for the first version and revisits this after.
