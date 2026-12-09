#!/usr/bin/env bash
# Tests for the posting-policy gate in scripts/lib.sh — COMMENT is the default and
# APPROVE requires an explicit opt-in. No framework — run:
#   bash plugins/fu-review-prs/test/auto-approve.test.sh
#
# Hermetic: a throwaway HOME holds the state dir, and `gh`/`git` are stubbed on
# PATH, so nothing here touches the real ~/.claude/pr-review or hits GitHub.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
LIB="$ROOT/scripts/lib.sh"

pass=0 fail=0
ok()  { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); printf 'FAIL: %s\n' "$1" >&2; }

eq() { # eq <desc> <expected> <actual>
  if [ "$2" = "$3" ]; then ok; else bad "$1
    expected: <$2>
    actual:   <$3>"; fi
}
has()    { if grep -qF -- "$2" <<<"$3"; then ok; else bad "$1 (missing <$2>)"; fi; }
has_no() { if grep -qF -- "$2" <<<"$3"; then bad "$1 (unexpected <$2>)"; else ok; fi; }

SANDBOX=""
new_sandbox() {
  SANDBOX=$(mktemp -d)
  export HOME="$SANDBOX/home"
  mkdir -p "$HOME" "$SANDBOX/bin"
  export GH_POST="$SANDBOX/gh-post.txt" GH_DEL="$SANDBOX/gh-del.txt"
  # gh stub: answers the repo lookup and records a posted review's flags.
  cat >"$SANDBOX/bin/gh" <<'STUB'
#!/usr/bin/env bash
# REST endpoints answer raw JSON and apply --jq with the real jq, as gh does, so
# lib.sh's filters run for real. GraphQL-backed gh commands are not stubbed:
# cloud sessions reject them, and lib.sh must never call them.
jqf="" prev=""
for a in "$@"; do [ "$prev" = "--jq" ] && jqf=$a; prev=$a; done
respond() { if [ -n "$jqf" ]; then jq -r "$jqf"; else cat; fi; }
case "$1 $2" in
  "api user") echo "bot"; exit 0 ;;
  "pr "*|"repo "*|"issue "*) echo "GraphQL is not available" >&2; exit 1 ;;
esac
if [ "$1" = "api" ] && [[ "$2" == *"/pulls?state=open"* ]]; then
  [ -n "${OPEN_PRS_FAIL:-}" ] && exit 1
  printf '%s\n' "${OPEN_PRS-7}" \
    | jq -R 'select(length > 0) | {number: tonumber, requested_reviewers: [{login: "bot"}]}' \
    | jq -s . | respond
  exit 0
fi
if [ "$1" = "api" ] && [[ "$2" =~ /pulls/[0-9]+$ ]]; then
  [ "${PR_STATE:-open}" = "none" ] && exit 1
  [ -n "${HEAD_FAIL:-}" ] && [[ "$jqf" == *head* ]] && exit 1
  jq -n --arg state "${PR_STATE:-open}" --arg sha "${HEAD_SHA:-deadbeef}" \
        --arg title "${PR_TITLE-Some PR}" \
    '{user: {login: "alice"}, state: $state, head: {sha: $sha}, title: $title}' | respond
  exit 0
fi
if [ "$1" = "api" ] && [[ "$2" == *"/reviews" ]]; then
  # A POST is a review being submitted; a GET is the prior-review lookup (none).
  if [[ "$*" == *"--method POST"* ]]; then
    [ -n "${GH_FAIL_REVIEW:-}" ] && exit 1
    printf '%s\n' "$@" > "$GH_POST"
  fi
  exit 0
fi
# Reactions: the eyes lookup answers a raw page holding our reaction and someone
# else's, so lib.sh's own user filter picks the id; a DELETE is recorded.
if [ "$1" = "api" ] && [[ "$2" == *"/reactions/"* ]]; then
  [[ "$*" == *"--method DELETE"* ]] && echo "$2" >> "$GH_DEL"
  exit 0
fi
if [ "$1" = "api" ] && [[ "$2" == *"/reactions?content=eyes"* ]]; then
  echo '[{"id": 11, "user": {"login": "bot"}}, {"id": 12, "user": {"login": "carol"}}]' | respond
  exit 0
fi
exit 0
STUB
  # git stub: lib.sh asks for the toplevel at source time, then whether the review
  # clone is a work tree — answering "no" makes pr_review_reset_tree a no-op.
  cat >"$SANDBOX/bin/git" <<'STUB'
#!/usr/bin/env bash
for a in "$@"; do [ "$a" = "remote.origin.url" ] && { echo "https://github.com/acme/widgets.git"; exit 0; }; done
for a in "$@"; do
  [ "$a" = "--is-inside-work-tree" ] && exit 1
done
for a in "$@"; do
  [ "$a" = "rev-parse" ] && { echo "/nonexistent/review-clone"; exit 0; }
done
exit 0
STUB
  chmod +x "$SANDBOX/bin/gh" "$SANDBOX/bin/git"
  export PATH="$SANDBOX/bin:$PATH"
  unset PR_REVIEW_AUTO_APPROVE GH_FAIL_REVIEW
}
cleanup() { [ -n "$SANDBOX" ] && [ -d "$SANDBOX" ] && rm -rf "$SANDBOX"; }
trap cleanup EXIT

# Source lib.sh in a fresh shell per case (it computes its paths at source time),
# seed one PR's sub-agent findings on disk, then run the requested commands. The
# verdict is derived from the findings: APPROVE seeds none, COMMENT one BLOCKER.
# GATE is pre-flight's file check (default `low-risk`; `none` seeds no file), and
# ONEWAY its one-way-list check (default `clear`; `none` seeds no file), and
# APPROVAL its prior-manual-approval check (default `none`: no file). DANGER
# adds a merge_danger object to the findings, SINCE a since_approval object.
# NITSWAY is the nits gate's one-way check (default `clear`; `none` seeds no
# file); NITS=1 adds a NIT to the findings.
# run <pr> <APPROVE|COMMENT> <shell-snippet>
run() {
  local pr=$1 findings='{"findings":[]}' snippet=$3
  [ "${NITS:-}" = 1 ] && findings='{"findings":[{"severity":"NIT","text":"Rename x"}]}'
  [ "$2" = COMMENT ] && findings='{"findings":[{"severity":"BLOCKER","text":"Boom"}]}'
  [ -n "${DANGER:-}" ] && findings=$(jq -c --argjson d "$DANGER" '. + {merge_danger: $d}' <<< "$findings")
  [ -n "${SINCE:-}" ] && findings=$(jq -c --argjson d "$SINCE" '. + {since_approval: $d}' <<< "$findings")
  bash -c '
    set -uo pipefail
    source "$1"
    pr=$2
    printf "%s\n" "$3" > "$(pr_path findings "$pr")"
    record_write pending "$pr" deadbeef cafef00d
    [ "$5" = none ] || printf "%s\n" "$5" > "$(pr_path gate "$pr")"
    [ "$6" = none ] || printf "%s\n" "$6" > "$(pr_path oneway "$pr")"
    [ "$7" = none ] || printf "%s\n" "$7" > "$(pr_path approval "$pr")"
    [ "$8" = none ] || printf "%s\n" "$8" > "$(pr_path nitsway "$pr")"
    eval "$4"
  ' _ "$LIB" "$pr" "$findings" "$snippet" "${GATE-low-risk}" "${ONEWAY-clear}" "${APPROVAL-none}" \
    "${NITSWAY-clear}" 2>/dev/null
}

# Drive pr_review_init end-to-end (real flock holder, stubbed gh/git) and report
# both its queue output and whether it recorded the auto-approve mode.
# Its output goes to a FILE, never a command substitution: the background lock
# holder inherits stdout, so `$(pr_review_init)` would block until the holder's
# 7200s timeout. run_init <args...>
run_init() {
  local out="$SANDBOX/init.out"
  bash -c '
    set -uo pipefail
    source "$1"; out=$2; shift 2
    pr_review_init "$@" > "$out"
    auto_approve_enabled && mode=on || mode=off
    pr_review_release_lock
    printf "mode=%s\n" "$mode" >> "$out"
  ' _ "$LIB" "$out" "$@" 2>/dev/null
  cat "$out"
}

posted_event() { sed -n '/^event=/{s/^event=//p;}' "$GH_POST" 2>/dev/null; }
posted_body()  { cat "$GH_POST" 2>/dev/null; }

echo "== default (no flag): a zero-blocker review posts as COMMENT =="
new_sandbox
out=$(run 7 APPROVE 'pr_review_set_mode; pr_review_finish 7')
eq "status token" "POSTED COMMENT" "$out"
eq "posted event" "COMMENT" "$(posted_event)"
has "body explains the downgrade" "auto-approve is off" "$(posted_body)"
has "findings still posted" "Found 0 issues" "$(posted_body)"
cleanup

echo "== --auto-approve: a zero-blocker review posts as APPROVE =="
new_sandbox
out=$(run 7 APPROVE 'pr_review_set_mode --auto-approve; pr_review_finish 7')
eq "status token" "POSTED APPROVE" "$out"
eq "posted event" "APPROVE" "$(posted_event)"
has_no "no downgrade note" "auto-approve is off" "$(posted_body)"
cleanup

echo "== --approve is accepted as an alias =="
new_sandbox
run 7 APPROVE 'pr_review_set_mode --approve; pr_review_finish 7'
eq "posted event" "APPROVE" "$(posted_event)"
cleanup

echo "== PR_REVIEW_AUTO_APPROVE=1 enables it without a flag =="
new_sandbox
PR_REVIEW_AUTO_APPROVE=1 run 7 APPROVE 'pr_review_set_mode; pr_review_finish 7'
eq "posted event" "APPROVE" "$(posted_event)"
cleanup

echo "== a review with a blocker is never upgraded, even with the flag =="
new_sandbox
run 7 COMMENT 'pr_review_set_mode --auto-approve; pr_review_finish 7'
eq "posted event" "COMMENT" "$(posted_event)"
has_no "no downgrade note (nothing was downgraded)" "auto-approve is off" "$(posted_body)"
cleanup

echo "== the flag does not leak: a later tick without it re-declares COMMENT =="
new_sandbox
run 7 APPROVE 'pr_review_set_mode --auto-approve; pr_review_set_mode; pr_review_finish 7'
eq "posted event" "COMMENT" "$(posted_event)"
cleanup

echo "== cleanup clears the flag =="
new_sandbox
out=$(run 7 APPROVE 'pr_review_set_mode --auto-approve
  auto_approve_enabled && echo BEFORE=on
  pr_review_cleanup >/dev/null
  auto_approve_enabled && echo AFTER=on || echo AFTER=off')
has "flag set before cleanup" "BEFORE=on" "$out"
has "flag cleared by cleanup" "AFTER=off" "$out"
cleanup

echo "== an unknown argument is ignored, not treated as opt-in =="
new_sandbox
run 7 APPROVE 'pr_review_set_mode --yolo; pr_review_finish 7'
eq "posted event" "COMMENT" "$(posted_event)"
cleanup

echo "== --auto-approve: a clean PR that touches code posts as COMMENT =="
new_sandbox
out=$(GATE=src/a.cs run 7 APPROVE 'pr_review_set_mode --auto-approve; pr_review_finish 7')
eq "status token" "POSTED COMMENT" "$out"
eq "posted event" "COMMENT" "$(posted_event)"
has "body explains the downgrade" "or two-way doors with a contained or local blast radius" "$(posted_body)"
has_no "not blamed on the flag" "auto-approve is off" "$(posted_body)"
cleanup

echo "== --auto-approve: no gate record fails closed =="
new_sandbox
GATE=none run 7 APPROVE 'pr_review_set_mode --auto-approve; pr_review_finish 7' >/dev/null
eq "posted event" "COMMENT" "$(posted_event)"
cleanup

two_local='{"door":"two-way","blast_radius":"local","why":"Only the cart page calls it"}'

echo "== --auto-approve: code PR judged two-way + local posts as APPROVE =="
new_sandbox
out=$(GATE=src/a.cs DANGER=$two_local run 7 APPROVE 'pr_review_set_mode --auto-approve; pr_review_finish 7')
eq "status token" "POSTED APPROVE" "$out"
has "body shows the judgement" "**Door:** two-way · **Blast radius:** local — Only the cart page calls it" "$(posted_body)"
cleanup

echo "== --auto-approve: two-way + contained also approves =="
new_sandbox
GATE=src/a.cs DANGER='{"door":"two-way","blast_radius":"contained","why":"New code"}' \
  run 7 APPROVE 'pr_review_set_mode --auto-approve; pr_review_finish 7' >/dev/null
eq "posted event" "APPROVE" "$(posted_event)"
cleanup

echo "== merge danger never upgrades without the flag =="
new_sandbox
GATE=src/a.cs DANGER=$two_local run 7 APPROVE 'pr_review_set_mode; pr_review_finish 7' >/dev/null
eq "posted event" "COMMENT" "$(posted_event)"
cleanup

echo "== merge danger never overrides a blocker =="
new_sandbox
GATE=src/a.cs DANGER=$two_local run 7 COMMENT 'pr_review_set_mode --auto-approve; pr_review_finish 7' >/dev/null
eq "posted event" "COMMENT" "$(posted_event)"
cleanup

for d in '{"door":"one-way","blast_radius":"local","why":"Drops a column"}' \
         '{"door":"two-way","blast_radius":"wide","why":"Base class"}' \
         '{"door":"two-way","blast_radius":"external","why":"Public API"}'; do
  echo "== --auto-approve: code PR judged $(jq -r '"\(.door) + \(.blast_radius)"' <<< "$d") posts as COMMENT =="
  new_sandbox
  GATE=src/a.cs DANGER=$d run 7 APPROVE 'pr_review_set_mode --auto-approve; pr_review_finish 7' >/dev/null
  eq "posted event" "COMMENT" "$(posted_event)"
  has "generic downgrade note" "or two-way doors with a contained or local blast radius" "$(posted_body)"
  cleanup
done

echo "== --auto-approve: a bad label posts the review as COMMENT, not nothing =="
new_sandbox
out=$(GATE=src/a.cs DANGER='{"door":"two-way","blast_radius":"medium","why":"x"}' \
  run 7 APPROVE 'pr_review_set_mode --auto-approve; pr_review_finish 7; cat "$LOG_FILE"')
has "posted" "POSTED COMMENT" "$out"
has "reason logged" "invalid: blast_radius must be contained, local, wide or external" "$out"
cleanup

echo "== --auto-approve: a one-way path vetoes a two-way judgement =="
new_sandbox
GATE=src/Migrations/1_drop.cs ONEWAY=src/Migrations/1_drop.cs DANGER=$two_local \
  run 7 APPROVE 'pr_review_set_mode --auto-approve; pr_review_finish 7' >/dev/null
eq "posted event" "COMMENT" "$(posted_event)"
has "names the one-way path" '`src/Migrations/1_drop.cs` is on the one-way list' "$(posted_body)"
cleanup

echo "== --auto-approve: no one-way record fails closed =="
new_sandbox
GATE=src/a.cs ONEWAY=none DANGER=$two_local run 7 APPROVE 'pr_review_set_mode --auto-approve; pr_review_finish 7' >/dev/null
eq "posted event" "COMMENT" "$(posted_event)"
cleanup

echo "== --auto-approve: code PR with no merge danger judged posts as COMMENT =="
new_sandbox
GATE=src/a.cs run 7 APPROVE 'pr_review_set_mode --auto-approve; pr_review_finish 7' >/dev/null
eq "posted event" "COMMENT" "$(posted_event)"
has_no "no judgement line" "**Door:**" "$(posted_body)"
cleanup

echo "== a low-risk PR approves whatever the merge danger says =="
new_sandbox
DANGER='{"door":"one-way","blast_radius":"external","why":"Edits the published API docs"}' \
  run 7 APPROVE 'pr_review_set_mode --auto-approve; pr_review_finish 7' >/dev/null
eq "posted event" "APPROVE" "$(posted_event)"
cleanup

echo "== finish clears the gate records =="
new_sandbox
out=$(run 7 APPROVE 'pr_review_set_mode --auto-approve; pr_review_finish 7 >/dev/null
  [ -e "$(pr_path gate 7)" ] && echo gate=present || echo gate=absent
  [ -e "$(pr_path oneway 7)" ] && echo oneway=present || echo oneway=absent')
has "gate cleared" "gate=absent" "$out"
has "oneway cleared" "oneway=absent" "$out"
cleanup

echo "== pr_review_init records the mode from its arguments =="
new_sandbox
out=$(run_init --auto-approve)
has "queue detected" "7 review_requested" "$out"
has "--auto-approve recorded" "mode=on" "$out"
cleanup

echo "== pr_review_init with no arguments records comment-only =="
new_sandbox
out=$(run_init)
has "queue detected" "7 review_requested" "$out"
has "no flag recorded" "mode=off" "$out"
cleanup

echo "== a posted review clears our eyes reaction =="
new_sandbox
run 7 COMMENT 'pr_review_set_mode; pr_review_finish 7' >/dev/null
eq "eyes reaction deleted" "repos/acme/widgets/issues/7/reactions/11" "$(cat "$GH_DEL" 2>/dev/null)"
cleanup

echo "== a failed post leaves the eyes reaction in place =="
new_sandbox
out=$(GH_FAIL_REVIEW=1 run 7 COMMENT 'pr_review_set_mode; pr_review_finish 7')
eq "status token" "FAILED" "$out"
eq "nothing deleted" "" "$(cat "$GH_DEL" 2>/dev/null)"
cleanup

prior='approved abc1234def5678'
export SINCE='{"commit":"abc1234def5678","intent_changed":false,"why":"Only a rebase."}'
changed='{"commit":"abc1234def5678","intent_changed":true,"why":"Adds a retry setting."}'

echo "== --auto-approve: a code PR you approved by hand before, intent unchanged, is re-approved =="
new_sandbox
out=$(GATE=src/a.cs APPROVAL=$prior run 7 APPROVE 'pr_review_set_mode --auto-approve; pr_review_finish 7')
eq "status token" "POSTED APPROVE" "$out"
has "footer names the earlier approval" 'Re-approved: you approved this PR by hand before (at `abc1234`)' "$(posted_body)"
has "body shows the judgement" 'Since your approval at `abc1234`:** intent unchanged — Only a rebase.' "$(posted_body)"
cleanup

echo "== a prior approval whose intent changed since is not re-approved =="
new_sandbox
out=$(SINCE=$changed GATE=src/a.cs APPROVAL=$prior run 7 APPROVE 'pr_review_set_mode --auto-approve; pr_review_finish 7')
eq "status token" "POSTED COMMENT" "$out"
has_no "no re-approve note" "Re-approved" "$(posted_body)"
has "body shows why" "intent changed — Adds a retry setting." "$(posted_body)"
cleanup

echo "== a prior approval with no judgement is not re-approved (fails closed) =="
new_sandbox
out=$(SINCE= GATE=src/a.cs APPROVAL=$prior run 7 APPROVE 'pr_review_set_mode --auto-approve; pr_review_finish 7')
eq "status token" "POSTED COMMENT" "$out"
cleanup

echo "== a judgement of a different commit does not count =="
new_sandbox
out=$(SINCE='{"commit":"0ther","intent_changed":false,"why":"x"}' GATE=src/a.cs APPROVAL=$prior \
  run 7 APPROVE 'pr_review_set_mode --auto-approve; pr_review_finish 7')
eq "status token" "POSTED COMMENT" "$out"
cleanup

echo "== an invalid judgement does not count, and the findings still post =="
new_sandbox
out=$(SINCE='{"commit":"abc1234def5678","intent_changed":"no","why":"x"}' GATE=src/a.cs APPROVAL=$prior \
  run 7 APPROVE 'pr_review_set_mode --auto-approve; pr_review_finish 7')
eq "status token" "POSTED COMMENT" "$out"
has "body says not judged" "**Since your approval:** not judged (invalid: intent_changed must be true or false)" "$(posted_body)"
cleanup

echo "== an approval of this very head re-approves with no judgement =="
new_sandbox
out=$(SINCE= GATE=src/a.cs APPROVAL='approved deadbeef' run 7 APPROVE 'pr_review_set_mode --auto-approve; pr_review_finish 7')
eq "status token" "POSTED APPROVE" "$out"
cleanup

echo "== a prior approval with intent unchanged re-approves even past the one-way list (the user's call) =="
new_sandbox
GATE=src/Migrations/1_add.cs ONEWAY=src/Migrations/1_add.cs APPROVAL=$prior \
  run 7 APPROVE 'pr_review_set_mode --auto-approve; pr_review_finish 7' >/dev/null
eq "posted event" "APPROVE" "$(posted_event)"
cleanup

echo "== a prior approval never overrides a blocker =="
new_sandbox
GATE=src/a.cs APPROVAL=$prior run 7 COMMENT 'pr_review_set_mode --auto-approve; pr_review_finish 7' >/dev/null
eq "posted event" "COMMENT" "$(posted_event)"
has_no "no re-approve note" "Re-approved" "$(posted_body)"
cleanup

echo "== a prior approval never upgrades without the flag =="
new_sandbox
GATE=src/a.cs APPROVAL=$prior run 7 APPROVE 'pr_review_set_mode; pr_review_finish 7' >/dev/null
eq "posted event" "COMMENT" "$(posted_event)"
has "blamed on the flag" "auto-approve is off" "$(posted_body)"
cleanup

echo "== --auto-approve: an approval record of none posts as COMMENT =="
new_sandbox
GATE=src/a.cs APPROVAL=none run 7 APPROVE 'pr_review_set_mode --auto-approve; pr_review_finish 7' >/dev/null
eq "posted event" "COMMENT" "$(posted_event)"
has "downgrade note lists the prior-approval route" "PRs you approved before" "$(posted_body)"
cleanup

echo "== a low-risk PR approves through the file gate, not as a re-approval =="
new_sandbox
APPROVAL=$prior run 7 APPROVE 'pr_review_set_mode --auto-approve; pr_review_finish 7' >/dev/null
eq "posted event" "APPROVE" "$(posted_event)"
has_no "no re-approve note" "Re-approved" "$(posted_body)"
cleanup

echo "== finish clears the approval record =="
new_sandbox
out=$(GATE=src/a.cs APPROVAL=$prior run 7 APPROVE 'pr_review_set_mode --auto-approve; pr_review_finish 7 >/dev/null
  [ -e "$(pr_path approval 7)" ] && echo approval=present || echo approval=absent')
has "approval cleared" "approval=absent" "$out"
cleanup

# ── --auto-approve-nits ──────────────────────────────────────────────────────

echo "== --auto-approve: a nits-only code PR still posts as COMMENT (the nits gate is opt-in) =="
new_sandbox
GATE=src/a.cs NITS=1 run 7 APPROVE 'pr_review_set_mode --auto-approve; pr_review_finish 7' >/dev/null
eq "posted event" "COMMENT" "$(posted_event)"
cleanup

echo "== --auto-approve-nits: a nits-only code PR with no one-way path approves =="
new_sandbox
out=$(GATE=src/a.cs NITS=1 run 7 APPROVE 'pr_review_set_mode --auto-approve-nits; pr_review_finish 7')
eq "status token" "POSTED APPROVE" "$out"
eq "posted event" "APPROVE" "$(posted_event)"
has "footer says why" "Auto-approved: no blockers found, and no path is on the one-way list." "$(posted_body)"
has "the nit still posts" "Rename x" "$(posted_body)"
cleanup

echo "== --auto-approve-nits: PR_REVIEW_AUTO_APPROVE=nits enables it without a flag =="
new_sandbox
GATE=src/a.cs PR_REVIEW_AUTO_APPROVE=nits run 7 APPROVE 'pr_review_set_mode; pr_review_finish 7' >/dev/null
eq "posted event" "APPROVE" "$(posted_event)"
cleanup

echo "== --auto-approve-nits never overrides a blocker =="
new_sandbox
GATE=src/a.cs run 7 COMMENT 'pr_review_set_mode --auto-approve-nits; pr_review_finish 7' >/dev/null
eq "posted event" "COMMENT" "$(posted_event)"
cleanup

echo "== --auto-approve-nits: a path on the wider one-way list posts as COMMENT =="
new_sandbox
GATE=src/a.cs NITSWAY=src/Api/appsettings.json run 7 APPROVE 'pr_review_set_mode --auto-approve-nits; pr_review_finish 7' >/dev/null
eq "posted event" "COMMENT" "$(posted_event)"
has "footer names the path" "\`src/Api/appsettings.json\` is on the one-way list" "$(posted_body)"
cleanup

echo "== --auto-approve-nits: a moved submodule posts as COMMENT =="
new_sandbox
GATE=src/a.cs NITSWAY='vendor/lib (submodule)' run 7 APPROVE 'pr_review_set_mode --auto-approve-nits; pr_review_finish 7' >/dev/null
eq "posted event" "COMMENT" "$(posted_event)"
has "footer names the submodule" "\`vendor/lib\` is a submodule" "$(posted_body)"
cleanup

echo "== --auto-approve-nits: a missing nitsway record fails closed =="
new_sandbox
GATE=src/a.cs NITSWAY=none run 7 APPROVE 'pr_review_set_mode --auto-approve-nits; pr_review_finish 7' >/dev/null
eq "posted event" "COMMENT" "$(posted_event)"
has "footer says it could not check" "could not be checked against the one-way list" "$(posted_body)"
cleanup

echo "== --auto-approve-nits: never over your own changes-request =="
new_sandbox
GATE=src/a.cs APPROVAL=changes-requested run 7 APPROVE 'pr_review_set_mode --auto-approve-nits; pr_review_finish 7' >/dev/null
eq "posted event" "COMMENT" "$(posted_event)"
has "footer says why" "you requested changes by hand" "$(posted_body)"
cleanup

echo "== --auto-approve-nits keeps the earlier gates: a low-risk PR approves via the file gate =="
new_sandbox
NITSWAY=CLAUDE.md run 7 APPROVE 'pr_review_set_mode --auto-approve-nits; pr_review_finish 7' >/dev/null
eq "posted event" "APPROVE" "$(posted_event)"
has_no "not the nits gate's line" "Auto-approved:" "$(posted_body)"
cleanup

echo "== --auto-approve-nits: re-approval still comes first =="
new_sandbox
GATE=src/a.cs APPROVAL='approved deadbeef' NITSWAY=web/package.json \
  run 7 APPROVE 'pr_review_set_mode --auto-approve-nits; pr_review_finish 7' >/dev/null
eq "posted event" "APPROVE" "$(posted_event)"
has "re-approve note" "Re-approved" "$(posted_body)"
cleanup

echo "== /review-pr --auto-approve-nits records the nits mode per PR, not tick-wide =="
new_sandbox
out=$(run 7 APPROVE 'printf "single\nauto-approve\nauto-approve-nits\n" > "$(pr_path mode 7)"
  auto_approve_nits_enabled 7 && echo pr=on || echo pr=off
  auto_approve_nits_enabled 8 && echo other=on || echo other=off')
has "this PR has it" "pr=on" "$out"
has "the tick flag is untouched" "other=off" "$out"
cleanup

echo "== a plain --auto-approve /review-pr does not inherit a loop's nits flag =="
new_sandbox
out=$(run 7 APPROVE 'pr_review_set_mode --auto-approve-nits
  printf "single\nauto-approve\n" > "$(pr_path mode 7)"
  auto_approve_nits_enabled 7 && echo pr=on || echo pr=off')
has "per-PR mode wins" "pr=off" "$out"
cleanup

echo "== finish clears the nitsway record =="
new_sandbox
out=$(GATE=src/a.cs run 7 APPROVE 'pr_review_set_mode --auto-approve-nits; pr_review_finish 7 >/dev/null
  [ -e "$(pr_path nitsway 7)" ] && echo nitsway=present || echo nitsway=absent')
has "nitsway cleared" "nitsway=absent" "$out"
cleanup

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
