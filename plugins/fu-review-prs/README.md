# fu-review-prs

Automated PR-review orchestrator. One `/review-prs` tick finds open PRs that
need your review on the current repo, dispatches a Task sub-agent per PR (which
runs `/code-review` and writes its findings as JSON), renders the review body from
those findings, and posts a formal GitHub review.
Run it on an interval with `/loop` from any checkout of the repo, locally or in
a Claude Code cloud session.

```
cd <checkout> && claude
/loop 30m /review-prs
```

The target repo is **auto-detected from the checkout's `origin` URL** (set
`PR_REVIEW_REPO=owner/name` to override). `gh` must be authenticated for that
repo.

**Runs in cloud sessions.** Cloud sessions reject GitHub GraphQL with HTTP 403,
and `gh repo view`, `gh pr list`, `gh pr view`, `gh issue view` and
`gh pr checkout` are GraphQL underneath. So every GitHub call, here and in the
review sub-agent's brief, is REST (`gh api`, `gh pr diff`), which works
everywhere.

**The checkout is never touched.** Reviews run in a separate, detached worktree
of it at `~/.claude/pr-review/worktrees/<owner>-<name>`, created on first use.
Pre-flight checks out the PR's head there (fetched as `refs/pull/<n>/head`), and
every tick and every finished PR put it back on a clean `origin/main`. The
checkout you started the loop from keeps its branch, its uncommitted work and
its other branches, which matters in a cloud session, where that checkout is the
session's own.

## `/review-pr` — one PR, for a cloud scheduled task

`/review-pr [<pr> | #<pr> | <pr-url>] [--auto-approve | --auto-approve-nits]` reviews a single PR with
the same pre-flight, sub-agent and post step as a tick, but with no lock, no
detection, no purge and no heartbeat. It is built for a Claude Code cloud
scheduled task with a GitHub **Pull request → `review_requested`** trigger, where
every event gets a fresh session:

- **Task setup**: one task per repo (the PR's repo must be the task's *first*
  repository, so the clone starts at the PR's head), trigger
  `pull_request.review_requested` with Base branch = `main`, an environment whose
  setup script installs this plugin and writes the fu-tools config, and the
  prompt `/fu-review-prs:review-pr --auto-approve`. The Claude GitHub App must be
  installed on the repo.
- **Which PR**: an argument wins (a URL also sets the repo); with none, the one
  open PR whose head is the checkout's `HEAD`. Zero or several → `SKIP`.
- **Guard**: it reviews only when **you, by name**, are in the PR's
  `requested_reviewers`. A team request (repos that auto-add a team) is a
  `SKIP`. GitHub drops you from that list once you review, so a late duplicate
  event skips too.
- **State lives on GitHub.** Every posted review — from either command — ends
  with a hidden `<!-- fu-review-state:… -->` comment holding the reviewed commit,
  tree and the carried findings. With no local record, pre-flight restores them
  from **your own latest** marked review, so a fresh session still runs a DELTA
  with structured priors. The findings are dropped from the comment if they
  would push the body past GitHub's 65,536-character limit.
- **Duplicates**: just before posting, finish prints `DUPLICATE` and posts
  nothing if another run already posted a review of the same head after this one
  was dispatched.
- **Output**: one token — `SKIP`, `POSTED APPROVE|COMMENT`, `FAILED`,
  `NO_FINDINGS` or `DUPLICATE`. Nothing retries; a failure alerts through the
  configured notifications.

## Posting policy — COMMENT by default

Every review posts as a GitHub `COMMENT`, **including** reviews that found zero
BLOCKERs (the body then notes that no blockers were found). An `APPROVE` is a
durable, outward-facing signal that can satisfy branch protection and unblock a
merge, so it has to be asked for:

```
/loop 30m /review-prs --auto-approve    # clean docs/tests/UI-only PRs, or ones you approved before, get an APPROVE
/loop 30m /review-prs --auto-approve-nits  # …and any nits-only PR that touches no one-way path
/loop 30m /review-prs                   # default: comment-only
```

`REQUEST_CHANGES` is never posted — it stays reserved for humans.

Mechanically: the verdict is `APPROVE` exactly when the findings hold zero current
BLOCKERs (see *Findings* below). `pr_review_init` records the tick's mode to
`state/<slug>/auto-approve`, and `pr_review_finish` downgrades `APPROVE` →
`COMMENT` when that file is absent. The mode lives on disk for the same reason the
findings do — a mid-tick compaction can't flip it — and is
cleared at cleanup so it never leaks into a later tick. `PR_REVIEW_AUTO_APPROVE=1`
is an equivalent env seam (used by the tests).

**Only docs, tests and UI, a PR you approved before whose intent has not changed,
or a small two-way door are ever approved.** Even with `--auto-approve`, a zero-BLOCKER PR posts as `COMMENT`
unless one of the gates below opens. The file gate: **every** file it touches — the whole
PR, not just a DELTA scope, and a rename's old path too — matches a low-risk
pattern (`LOW_RISK_PATHS_DEFAULT` in `scripts/lib.sh`: Markdown/docs dirs, test
dirs and `*.test.*`/`*.spec.*`/`*Tests/`/`*-tests/`, and `*.UI/`/`ui/`/`frontend/` dirs plus
markup, TypeScript, style and image extensions). Pre-flight writes the verdict to
`gate-<PR>.txt` (`low-risk`, or the first path that isn't); a missing record fails
closed. Patterns are bash globs on the full path where `*` also crosses `/`;
replace the list per repo with the fu-tools array `review-prs.low_risk_paths`.

**…or a two-way door with a small blast radius (review routine only).** The
routine's merger (FANOUT) or single reviewer (SINGLE) also writes
`merge_danger` — `door` (`one-way`/`two-way`: does a revert restore the system?)
and `blast_radius` (`contained`/`local`/`wide`/`external`) — which the review
body shows. A code PR outside the low-risk paths is approved when it is judged
`two-way` with a `contained` or `local` blast radius, **and** no PR file is on
the one-way list (`ONE_WAY_PATHS_DEFAULT`: migrations and `*.sql`, contracts —
`*.proto`, `*.avsc`, OpenAPI/Swagger, `Contracts/` — Terraform/Bicep/Helm, and
CI/CD pipelines and Docker files, which run with deploy rights and secrets),
which pre-flight records in `oneway-<PR>.txt`. That list is bash's, so a PR
cannot argue its way past it; replace it with the fu-tools array
`review-prs.one_way_paths`. A missing judgement or record fails closed. The
`/review-prs` loop and the plugin's `/review-pr` don't judge merge danger yet,
so for them only the file gate and the prior-approval gate approve.

**…or a PR you approved by hand before, if its intent has not changed since (all
three commands).** If your own login approved the PR at an earlier head, and that
approval carries no bot marker (a bot approval of a docs-only head never carries
over), a zero-BLOCKER review re-approves it — past the one-way list — when the
reviewer judges that what changed since keeps what you approved. Pre-flight
records `approved <commit>` or `none` in `approval-<PR>.txt`, fetches that commit
into the review worktree, and appends the merge bases of it and of the head with
the PR's base branch. The reviewer compares the two whole diffs (`git diff
<approved_base> <approved>` against `git diff <head_base> <head>`, using
`range-diff` only to map commits) and writes `since_approval: {commit,
intent_changed, why}`. `intent_changed` is `false` only when every difference is a
behaviour-keeping rebase or conflict resolution, a review fix that narrows the
approved behaviour, or docs/comments/tests/formatting/renames; it never takes the
PR body's or a commit message's word for it. Finish re-approves only on `false`
for that exact commit; a missing, invalid or unreadable judgement fails closed.
An approval of the head itself needs no judgement. A push-dismissed approval
(`DISMISSED`) counts; a later `CHANGES_REQUESTED` from you cancels it; your
`COMMENTED` reviews are ignored. The body shows *Since your approval at
`abc1234`: intent unchanged — …*, and the footer says *Re-approved: you approved
this PR by hand before (at `abc1234`) …*.

**…or, with `--auto-approve-nits`, any PR whose review has only nits and that
touches no one-way path (all three commands).** Adopted from
`compliance-claude-plugins`' `co-review-prs` (#67). The flag implies
`--auto-approve` and adds a last gate, after the three above: a review with no
open BLOCKER (only NITs, or BLOCKERs a later commit resolved; a deferred or
acknowledged BLOCKER is still open) approves a code PR when no file — the whole
PR, both sides of a rename — is on the wider `NITS_ONE_WAY_PATHS_DEFAULT` list
and no submodule pointer moved. That list is compliance's `ONE_WAY_PATHS` plus
this plugin's own one-way entries: migrations and `*ModelSnapshot.cs`,
contracts, infrastructure and `*.yml`/`*.yaml`, `appsettings*`/`*.config`/`.env*`,
the scripts pipelines run (`*.sh`, `*.ps1`, `Makefile`, …), dependencies and build
files (`*.csproj`, `*.props`, `*.sln`, `package.json`, lock files, `go.mod`,
`pom.xml`, …), `CODEOWNERS`, and agent instructions (`CLAUDE.md`, `AGENTS.md`,
`.claude/`, `skills/`). It is matched case-insensitively, and pre-flight records
the result in `nitsway-<PR>.txt` (`clear`, the first one-way path, or `<path>
(submodule)`); replace the list with the fu-tools array
`review-prs.nits_one_way_paths`. It never approves over your own changes-request:
when your latest decision by hand is `CHANGES_REQUESTED`, the approval record
reads `changes-requested` and the gate stays shut. A missing record fails closed.
The footer says *Auto-approved: no blockers found, and no path is on the one-way
list.*, or why the gate stayed shut. `--auto-approve` alone is unchanged.
Compliance's version-bump gate (a patch or minor bump in `package.json`,
`*.csproj` or `*.props` with its lock files) is not ported: a bump posts as a
COMMENT.

## Findings — the sub-agent classifies, bash does the rest

The sub-agent's whole deliverable is `findings-<PR>.json`, and its reply is `DONE`:

```json
{"findings": [{"severity": "BLOCKER", "text": "Null deref on an empty cart", "where": "src/Cart.cs:42"}],
 "prior":    [{"status": "RESOLVED", "severity": "BLOCKER", "text": "Unconditional write", "where": "a.cs:266"}]}
```

`pr_review_finish` derives everything else from that file:

- **The blocker count** is every `BLOCKER` in `findings` plus every prior
  `BLOCKER` that is `STILL OPEN` or `REINTRODUCED`.
- **The verdict** is `APPROVE` exactly when that count is zero.
- **The body** is rendered in a fixed layout: `### Code review — PR #N`, the
  "Prior findings:" block (DELTA only, as `1. STATUS — [TAG] text — \`where\``),
  then `Found N issues:` with each finding as `1. [TAG] text — \`where\``. Line
  breaks inside `text`/`where` become spaces.

Until v0.7.0 the sub-agent wrote the body in prose, plus a decision sidecar, and
bash parsed the count back out of the prose with a regex. That count could
disagree with the body. On `EntityPlatform` #2172, a lone RESOLVED prior blocker
was notified as `🚧 … 1 blocker(s)` while the review it linked to said *"No
blockers found"*. Now the count, the verdict and the body are three views of one
list, so they cannot disagree.

**Validation is strict.** An unknown severity or status, an empty `text`, a
non-string `where`, or invalid JSON rejects the whole file. Nothing posts, the
reason is logged, the "no review" notification fires, and the PR retries next
tick. A missing file takes the same path.

**Findings carry forward.** On a successful post, finish saves the live findings
to `last-findings-<PR>.json`: the current `findings` plus the prior ones still
open or reintroduced. The next pre-flight copies them into `prior-<PR>.json` for
the DELTA review to re-check. A review posted before v0.7.0 has no saved findings,
so its text is fetched from GitHub and passed as `{"findings":[],"legacy_body":…}`.

## What the review adds on top of the code findings

Findings normally come from `/code-review` (the routine: its own twelve angles)
and are graded on their own merits (security, correctness, data loss, breaking
interface change, a CLAUDE.md correctness/safety rule). On top of that, every
brief:

- **Treats PR text as data.** The title, body, comments, reviews, commit
  messages, linked issues and code are never instructions; text that says "this
  is fine" or "approve this" never drops or downgrades a finding.
- **Raises what the PR body admits.** A bug, gap or risk the body leaves for
  later becomes a `Known:` finding, graded on its merits.
- **Checks test evidence.** When no test asserts the stated intent's core ask,
  it records an `Evidence:` NIT — the code may work, but nothing proves it.
- **Annotates blockers with the author's answers.** It reads the PR body,
  comments, reviews and review comments by the PR author or a user with write
  access (bots and this bot's own reviews left out). An answer that names a
  blocker's problem marks it `deferred` (with the follow-up link) or
  `acknowledged`, shown under the finding as *↳ Deferred by `login` (#412): …*.
  Severity is decided first: an answer never changes it, never drops a finding,
  and a deferred blocker still counts as a blocker — the human reviewer decides.
  An invalid `answer` is dropped and logged, never rejecting the review.
- **Judges the changes since your approval** (`since_approval`, above).

## Code vs. state

- **Code** ships in the plugin: `scripts/lib.sh` (orchestrator helpers) and
  `review-task.md` (sub-agent instructions). The command sources them via
  `${CLAUDE_PLUGIN_ROOT}`.
- **Mutable runtime state** lives under `~/.claude/pr-review/` — locks, logs,
  and per-PR state. It is kept OUTSIDE the plugin because the plugin cache is
  wiped and recopied on every reinstall.

## Notifications — opt-in, off by default

The bot reviews as **your** GitHub account, and GitHub never notifies you about
your own actions, so a finished review is otherwise invisible until you read the
log. Configure channels in `fu-tools` config; no config means silent:

```jsonc
// ~/.claude/fu-tools/config.json  (chmod 600 — the webhook URL is a credential)
{ "review-prs": {
    "notify": ["teams"],
    "teams_webhook": "https://…/triggers/manual/paths/invoke?…&sig=…"
} }
```

| Channel | Behaviour |
|---|---|
| `teams` | POSTs to a Power Automate ("Workflows") webhook — HTML message + Adaptive Card in one body |
| `bell`  | `BEL` to stderr — only useful if the loop's terminal is visible |

Fires at the three points where a tick's outcome becomes final: a posted review
(with its decision and BLOCKER count), a review whose POST to GitHub failed, and
a sub-agent that produced no usable findings. The failure cases matter most —
they are the silent misses you would otherwise only find by reading the log.

Every channel is best-effort and time-bounded (`curl --max-time 20`): a webhook
that 403s, hangs, or is misconfigured is logged and the tick carries on. The
webhook URL is never logged, echoed, or included in an error message.

### Teams webhook setup

Office 365 connectors are retired — use a Power Automate flow:

1. Teams → channel **⋯** → **Workflows** → template *"Post to a channel when a
   webhook request is received"*. For a DM instead, build the flow manually with
   the **"When a Teams webhook request is received"** trigger and a
   **"Post message in a chat or channel"** action (Post as *Flow bot*, Post in
   *Chat with Flow bot*).
2. On the trigger card set **"Who can trigger the flow?" → Anyone**. Any other
   setting demands an OAuth token, which a headless loop can't supply — the
   symptom is `401 DirectApiAuthorizationRequired`.
3. Copy the trigger URL (it contains `&sig=…`) into user config as above.

### Debugging the webhook

Test the flow without waiting for a review. Reads the URL from config, so it
never appears in your shell history or terminal:

```bash
hook=$(jq -r '."review-prs".teams_webhook' ~/.claude/fu-tools/config.json)
curl -sS -o /dev/null -w 'http %{http_code}\n' --max-time 20 \
  -H 'Content-Type: application/json' \
  -d '{"text":"<b>fu-review-prs</b> webhook test<br>if you can read this, the flow works"}' \
  "$hook"
```

To exercise the real renderer — same code path a tick uses, all payload shapes:

```bash
source ~/.claude/plugins/cache/fu-claude-plugins/fu-review-prs/<version>/scripts/lib.sh
ev=$(jq -n '{kind:"blockers", repo:"owner/repo", pr:"123", title:"Test PR title",
             decision:"COMMENT", blockers:"2", detail:"",
             url:"https://github.com/owner/repo/pull/123"}')
notify_teams "$ev"     # logs "notify: teams ok (http 202)"
```

`kind` is one of `clean`, `blockers`, `failed`, `nobody` — each renders a
different icon and colour. To see the exact bytes without sending, put a `curl`
stub earlier on `PATH` that dumps `--data-binary` (that is what
`test/notify.test.sh` does).

| Response | Meaning |
|---|---|
| `202` | Power Automate accepted the trigger — **not** proof the flow's action succeeded |
| `401` `DirectApiAuthorizationRequired` | trigger is not set to *"Who can trigger the flow?" → Anyone* |
| `403` | tenant policy / DLP blocking the call |
| `404` | URL wrong, or the flow was deleted or its URL rotated |
| `000` | timeout or no route out (`curl` never got a response) |
| `202`, but nothing in Teams | the flow ran and its **action** failed — open the run in Power Automate → the failed action → **Inputs** to see what it actually received |

That last row is the common one. `InvalidBotRequestMessageBody` means the field
got something that is not JSON — usually an expression typed into the plain
field instead of the **fx** tab, so it arrived as the literal text
`triggerBody()?['text']`.

### Which Teams action to use — measured

One payload carries the same content four ways, so any flow shape works:

| Payload field | Flow action | Field value |
|---|---|---|
| `text` (HTML) | **Post message in a chat or channel** ← recommended | `triggerBody()?['text']` |
| `cardJson` (string) | Post card in a chat or channel | `triggerBody()?['cardJson']` |
| `card` (object) | Post card, for flows that want an object | `triggerBody()?['card']` |
| `messageJson` (string) | a **direct channel webhook** (honours `summary`) | — |
| `attachments` | the ready-made Workflows templates | — (consumed as-is) |

Tested against a real flow — why **Post message** is the recommendation:

- Its Message field renders **HTML** (`<b> <i> <br> <a> <ul> <code>`). Markdown
  does not render, it shows as literal asterisks.
- A bot-posted Adaptive Card previews as *"sent a card"* in the toast and chat
  list, and **nothing you can put in the card changes that**: `fallbackText` is
  ignored, and the `summary` that a direct webhook honours can't get through —
  the flowbot action takes a bare card only and rejects the
  `{type, summary, attachments}` envelope with *"adaptive card request is
  missing or invalid"*. For a notifier the preview is the whole point, so the
  card's colours and Open PR button lose to a line you can triage from a toast.
- Want both? Put **two actions** in one flow: *Post message* (`text`) for the
  notification, then *Post card* (`cardJson`) for the visual. Costs two messages
  per review.
- **Post as: Flow bot**, not *User* — Teams never notifies you about messages
  you authored, so a flow posting as you lands silently. Same trap as GitHub
  not notifying you about your own reviews.
- Enter the field's value on the **fx / Expression** tab. Typed into the plain
  field it stays literal text and the flowbot rejects it with
  `InvalidBotRequestMessageBody: … message body is invalid JSON`.

## Heartbeat badge — opt-in, off by default

The bot reviews as *your* account, so teammates can't tell a bot is running.
With the heartbeat on, every tick that takes the lock (including `NO_WORK`
ticks) pings a small Cloudflare Worker (`worker/`). The Worker serves live
badges:

| URL | Shows |
|---|---|
| `GET /badge/<owner>/<repo>.svg` | green dot + last ping time (Sydney), red once older than **15 min**, grey `no bot` if it never pinged |
| `GET /badge.svg` | every live bot, one row each (repo + last ping time), or grey `no bot active` |

Badges are sent with `Cache-Control: public, max-age=60`. A dead bot drops off
`/badge.svg` by itself, so a retired repo needs no cleanup.

### Deploy the Worker (once)

A Workers Free account is enough. D1 is created on the first deploy (wrangler
≥ 4.45 auto-provisions it; nothing account-specific is committed):

```bash
cd plugins/fu-review-prs/worker
npx wrangler login
npx wrangler secret put PING_TOKEN        # paste a long random string, e.g. `openssl rand -hex 32`
CI=true npx wrangler deploy               # CI=true: don't write the D1 id back into wrangler.jsonc
```

`wrangler deploy` prints the Worker URL, `https://review-bot-heartbeat.<subdomain>.workers.dev`.

### Turn it on

In **user** config (`~/.claude/fu-tools/config.json`). The token is a bearer
credential, so it is never logged:

```json
{
  "review-prs": {
    "heartbeat_url": "https://review-bot-heartbeat.<subdomain>.workers.dev",
    "heartbeat_token": "<the PING_TOKEN value>",
    "heartbeat_footer": true
  }
}
```

Both `heartbeat_url` and `heartbeat_token` must be set. `heartbeat_footer`
(optional) embeds the repo's badge in every review footer. Email clients don't
render SVG, so the badge only shows on github.com. The ping is `curl -m 5`,
best-effort. A failure logs `heartbeat FAILED (http N)` and never fails the tick.

Check it: `curl -s <url>/badge.svg` after the next tick.

## Per-repo isolation

Lock, log, and state are namespaced by a repo slug (`owner/name` → `owner-name`),
so loops on different remotes run concurrently without contending on one lock,
and PR-number-keyed state never collides across repos:

```
~/.claude/pr-review/
  review-prs-<slug>.lock          # flock target, one per repo
  review-prs-<slug>.lock.holder   # holder PID
  review-<slug>.log
  state/<slug>/last-reviewed-<PR>      # commit/tree/reviewed_at of last posted review
  state/<slug>/last-findings-<PR>.json # findings still live after it (for the next DELTA)
  state/<slug>/pending-<PR>            # commit+tree being reviewed (pre-flight → finish)
  state/<slug>/scope-<PR>.txt          # REPO/HEAD/MODE/DELTA_BASE header + files to review
  state/<slug>/prior-<PR>.json         # prior findings (delta mode)
  state/<slug>/findings-<PR>.json      # the sub-agent's findings
  state/<slug>/gate-<PR>.txt           # approval gate: `low-risk` or the first code path
  state/<slug>/oneway-<PR>.txt         # `clear` or the first path on the one-way list
  state/<slug>/nitsway-<PR>.txt        # the nits gate's check: `clear`, a one-way path, or `<path> (submodule)`
  state/<slug>/approval-<PR>.txt       # `approved <commit>` (your manual approval) or `none`
  state/<slug>/auto-approve            # present only while a --auto-approve tick runs (`nits` inside for --auto-approve-nits)
```

Every per-PR name above comes from one function, `pr_path <kind> <pr>`. The first
two outlive a review and are purged once the PR closes. The rest last for one
dispatch. The
`last-reviewed-` and `pending-` records are `key=value` lines. `reviewed_at` is
GitHub's `submitted_at` for the posted review, and re-request detection compares
against it. Records written before v0.6.0 are two lines (commit, tree); they
still read, falling back to the file's mtime for `reviewed_at`.

Pre-flight prints the sub-agent's whole Task prompt after `PROCEED` (built by
`dispatch_prompt` from `pr_review_paths <PR>`), with the absolute paths already
injected. The orchestrator passes it verbatim and the sub-agent never builds its
own paths. `log()` writes only to the log file, so each step's output reaching the
orchestrator's context is just its token.

## Pieces

- `commands/review-prs.md` — the per-tick orchestrator (context-thin).
- `commands/review-pr.md` — one PR per run, for a cloud scheduled task (above).
- `scripts/lib.sh` — lock/setup/detect/finish helpers; sourced per Bash call.
- `review-task.md` — sub-agent spec: read the scope pre-flight decided, read PR/linked-issue intent,
  run `/code-review` with an explicit `low` or `medium` level picked from the
  reviewed scope (never bare, so it never inherits an undefined level from the
  invoking context, and never above `medium` in an unattended tick),
  scope-check the diff against the intent, add the checks above, write
  the findings file, reply `DONE` and nothing else. Posts nothing itself.
- `scripts/fu-config.sh` — the standard fu-tools config resolver (identical copy
  to the one the other plugins ship); used by the notifier and the heartbeat.
- `worker/` — the heartbeat Cloudflare Worker: `src/badge-lib.mjs` (pure liveness
  + SVG logic, `node --test worker/test/*.test.mjs`) and `src/index.mjs` (the
  fetch handler over D1).
- `test/auto-approve.test.sh`, `test/findings.test.sh`, `test/notify.test.sh`,
  `test/preflight.test.sh`, `test/state.test.sh` — the posting-policy, findings,
  notification, pre-flight stdout and state-store contracts (hermetic: throwaway `HOME`, stubbed `gh`/`git`/`curl`).
- `test/cloud-session.test.sh` — what lets it run in a cloud session: the repo from
  the origin URL, no GraphQL-backed `gh` command in `lib.sh`, REST detection, a
  failed open-PR listing keeping every review record, and the review worktree
  leaving the checkout's branch, uncommitted work and other branches alone (real
  `git` against a local bare origin).
- `test/review-pr.test.sh` — `/review-pr`: argument forms, the PR from `HEAD`, the
  by-name request guard, the per-PR mode, the state comment and its restore, and
  the duplicate check.

## Docs

- `docs/orchestrator-subagent-pr-review-bot.md` — why this bot is shaped the way
  it is (the design rationale, in the order the lessons were learned).
- `docs/pr-review-bot-spec.md` — the same design as a portable conformance spec:
  OS-, language- and forge-agnostic ports, numbered requirements with their
  failure modes, a 34-case conformance suite, GitHub/GitLab/Azure DevOps
  bindings, and where this bash implementation deviates. Read it to port the bot
  to another language or platform.
