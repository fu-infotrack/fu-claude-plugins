#!/usr/bin/env bash
# Tests for pr_review_preflight's stdout contract in scripts/lib.sh — the whole of
# what reaches the orchestrator's context: `SKIP`, or `PROCEED` followed by the
# ready-to-pass Task prompt, and never a log line on stderr. No framework — run:
#   bash plugins/fu-review-prs/test/preflight.test.sh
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

SANDBOX=""
new_sandbox() {
  SANDBOX=$(mktemp -d)
  export HOME="$SANDBOX/home"
  mkdir -p "$HOME" "$SANDBOX/bin"
  # gh stub. The real gh applies --jq itself, so the stub answers post-jq values.
  #   PR_STATE   — the PR's REST state (default open); "none" makes the info fetch fail
  #   HEAD_FAIL  — non-empty makes the head-commit lookup fail
  #   HEAD_TREE  — the head's tree SHA (default cafef00d)
  #   PR_FILES   — the PR's files, one per line (`new<TAB>old` for a rename; a
  #                third field is the patch, `\n` for its newlines, or
  #                `submodule` for a submodule pointer's patch),
  #                served as raw JSON pages honouring per_page (default 30) and
  #                page, as GitHub does. --paginate fails past page 1, as in a
  #                cloud session (see the stub). Pages asked for go to $GH_PAGES
  #   FILES_FAIL — non-empty makes the PR file-list fetch fail
  #   FILES_FAIL_PAGE — fail only that page of the file list
  #   COMPARE_FILES / COMPARE_FAIL — the compare's files, or make it fail;
  #                the compare's range is recorded in $GH_COMPARE
  export GH_COMPARE="$SANDBOX/gh-compare.txt" GH_PAGES="$SANDBOX/gh-pages.txt" GIT_FETCH="$SANDBOX/git-fetch.txt"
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
if [ "$1" = "api" ] && [[ "$2" == *"/commits/"* ]]; then echo "${HEAD_TREE:-cafef00d}"; exit 0; fi
if [ "$1" = "api" ] && [[ "$2" == *"/pulls/"*"/files"* ]]; then
  [ -n "${FILES_FAIL:-}" ] && exit 1
  files=${PR_FILES-$'src/a.cs\nsrc/b.cs'}
  per=30 page=1
  [[ "&${2#*\?}&" =~ \&per_page=([0-9]+)\& ]] && per=${BASH_REMATCH[1]}
  [[ "&${2#*\?}&" =~ \&page=([0-9]+)\& ]] && page=${BASH_REMATCH[1]}
  echo "$page" >> "$GH_PAGES"
  [ "$page" = "${FILES_FAIL_PAGE:-}" ] && exit 1
  # gh --paginate follows GitHub's Link: rel="next", a repositories/{id}/... URL,
  # which a cloud session's GitHub proxy rejects: page 1 lands, the call fails.
  if [[ "$*" == *"--paginate"* ]] && [ "$(printf '%s\n' "$files" | grep -c .)" -gt "$per" ]; then
    echo "HTTP 403: Numeric-ID repository paths (repositories/{id}/...) are not supported through this proxy." >&2
    exit 1
  fi
  printf '%s\n' "$files" \
    | jq -R 'select(length > 0) | split("\t")
             | {filename: .[0]} + (if (.[1] // "") != "" then {previous_filename: .[1]} else {} end)
               + (if .[2] == "submodule"
                  then {patch: "@@ -1 +1 @@\n-Subproject commit \("a" * 40)\n+Subproject commit \("b" * 40)"}
                  elif (.[2] // "") != "" then {patch: (.[2] | gsub("\\\\n"; "\n"))} else {} end)' \
    | jq -s --argjson p "$page" --argjson n "$per" '.[($p - 1) * $n : $p * $n]' | respond
  exit 0
fi
if [ "$1" = "api" ] && [[ "$2" == *"/compare/"* ]]; then
  echo "${2##*/compare/}" > "$GH_COMPARE"
  [ -n "${COMPARE_FAIL:-}" ] && exit 1
  printf '%s\n' "${COMPARE_FILES-}"
  exit 0
fi
if [ "$1" = "api" ] && [[ "$2" == *"/reviews" ]]; then echo "[]"; exit 0; fi
# The paged reviews lookup (prior_manual_approval): REVIEWS is page 1's JSON.
if [ "$1" = "api" ] && [[ "$2" == *"/reviews?"* ]]; then
  [ -n "${REVIEWS_FAIL:-}" ] && exit 1
  printf '%s\n' "${REVIEWS:-[]}" | respond
  exit 0
fi
exit 0
STUB
  cat >"$SANDBOX/bin/git" <<'STUB'
#!/usr/bin/env bash
for a in "$@"; do [ "$a" = "remote.origin.url" ] && { echo "https://github.com/acme/widgets.git"; exit 0; }; done
for a in "$@"; do [ "$a" = "--is-inside-work-tree" ] && exit 1; done
for a in "$@"; do [ "$a" = "rev-parse" ] && { echo "/nonexistent/review-clone"; exit 0; }; done
# prepare_since_approval: FETCH_FAIL fails a fetch that names APPROVED_SHA; each
# such fetch's args go to $GIT_FETCH. MERGE_BASE answers every merge-base.
if [[ " $* " == *" fetch "* ]] && [ -n "${APPROVED_SHA:-}" ] && [[ " $* " == *" $APPROVED_SHA"* ]]; then
  echo "$*" >> "$GIT_FETCH"
  [ -n "${FETCH_FAIL:-}" ] && { echo "fatal: not our ref" >&2; exit 1; }
fi
for a in "$@"; do [ "$a" = "merge-base" ] && { [ -n "${MERGE_BASE:-}" ] && echo "$MERGE_BASE"; exit 0; }; done
exit 0
STUB
  chmod +x "$SANDBOX/bin/gh" "$SANDBOX/bin/git"
  export PATH="$SANDBOX/bin:$PATH"
  # Let lib.sh resolve review-task.md beside itself, not from an installed plugin.
  unset PR_STATE HEAD_FAIL HEAD_TREE PR_FILES FILES_FAIL FILES_FAIL_PAGE COMPARE_FILES COMPARE_FAIL \
        REVIEWS REVIEWS_FAIL APPROVED_SHA FETCH_FAIL MERGE_BASE \
        CLAUDE_PLUGIN_ROOT REVIEW_TASK_FILE
  STATE="$HOME/.claude/pr-review/state/acme-widgets"
}
cleanup() { [ -n "$SANDBOX" ] && [ -d "$SANDBOX" ] && rm -rf "$SANDBOX"; }
trap cleanup EXIT

# Run pre-flight in a fresh shell (lib.sh computes its paths at source time),
# stdout and stderr captured to separate files. preflight <pr> <reason>
preflight() {
  bash -c 'source "$1"; pr_review_preflight "$2" "$3"' _ "$LIB" "$1" "$2" \
    > "$SANDBOX/out" 2> "$SANDBOX/err"
}
out() { cat "$SANDBOX/out"; }
err() { cat "$SANDBOX/err"; }
scope() { cat "$STATE/scope-7.txt" 2>/dev/null; }
# A prior review of PR 7 at commit 0ldc0mm1t / tree <tree>. reviewed <tree>
reviewed() { mkdir -p "$STATE"; printf '0ldc0mm1t\n%s\n' "$1" > "$STATE/last-reviewed-7"; }
# scope_file <mode> <delta_base> <files...>
scope_file() {
  local mode=$1 base=$2; shift 2
  printf 'REPO=acme/widgets\nHEAD=deadbeef\nMODE=%s\nDELTA_BASE=%s\n\n' "$mode" "$base"
  printf '%s\n' "$@"
}

echo "== PROCEED is followed by the ready Task prompt =="
new_sandbox
preflight 7 review_requested
expected="PROCEED
Read $ROOT/review-task.md and follow it exactly. Review PR #7.
Use these absolute paths verbatim — do not construct your own:
  SCOPE_FILE = $STATE/scope-7.txt
  PRIOR_FILE = $STATE/prior-7.json
  APPROVAL_FILE = $STATE/approval-7.txt
  FINDINGS_FILE = $STATE/findings-7.json
  REVIEW_DIR = $HOME/.claude/pr-review/worktrees/acme-widgets"
eq "stdout is PROCEED + prompt" "$expected" "$(out)"
eq "stderr is empty" "" "$(err)"
eq "pending written for finish" "commit=deadbeef
tree=cafef00d" "$(sed '/^reviewed_at=/d' "$STATE/pending-7" 2>/dev/null)"
eq "pending stamps the dispatch time, for finish's duplicate check" "1" \
  "$(grep -cE '^reviewed_at=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$' "$STATE/pending-7")"
eq "log went to the file instead" "1" \
  "$(grep -c 'PR #7: FULL review (first review), 2 file(s)' "$HOME/.claude/pr-review/review-acme-widgets.log")"
eq "first review: FULL scope, every PR file" "$(scope_file FULL '' src/a.cs src/b.cs)" "$(scope)"
cleanup

echo "== approval gate: a code file anywhere in the PR is recorded =="
new_sandbox
preflight 7 review_requested
eq "first non-low-risk path" "src/a.cs" "$(cat "$STATE/gate-7.txt" 2>/dev/null)"
eq "nothing on the one-way list" "clear" "$(cat "$STATE/oneway-7.txt" 2>/dev/null)"
cleanup

echo "== one-way list: a migration anywhere in the PR is recorded =="
new_sandbox
PR_FILES=$'src/a.cs\nsrc/Data/Migrations/20261026_DropNotes.cs' preflight 7 review_requested
eq "first one-way path" "src/Data/Migrations/20261026_DropNotes.cs" "$(cat "$STATE/oneway-7.txt" 2>/dev/null)"
cleanup

for f in azure-pipelines-api.yml .github/workflows/ci.yml api-dotnet/Dockerfile ops/azure-pipelines/release.yml; do
  echo "== one-way list: $f (runs with deploy rights) is recorded =="
  new_sandbox
  PR_FILES="src/a.cs"$'\n'"$f" preflight 7 review_requested
  eq "flagged" "$f" "$(cat "$STATE/oneway-7.txt" 2>/dev/null)"
  cleanup
done

echo "== one-way list: a rename's old path counts (a contract moved away) =="
new_sandbox
PR_FILES=$'src/a.proto.bak\tapi/orders.proto' preflight 7 review_requested
eq "old path flagged" "api/orders.proto" "$(cat "$STATE/oneway-7.txt" 2>/dev/null)"
cleanup

echo "== one-way list: fu-tools one_way_paths replaces the defaults =="
new_sandbox
mkdir -p "$HOME/.claude/fu-tools"
echo '{"review-prs":{"one_way_paths":["src/Billing/*"]}}' > "$HOME/.claude/fu-tools/config.json"
(cd "$SANDBOX" && PR_FILES=$'db/Migrations/1.sql\nsrc/Billing/Charge.cs' preflight 7 review_requested)
eq "only the configured list applies" "src/Billing/Charge.cs" "$(cat "$STATE/oneway-7.txt" 2>/dev/null)"
cleanup

echo "== nits gate: plain code is clear =="
new_sandbox
preflight 7 review_requested
eq "clear" "clear" "$(cat "$STATE/nitsway-7.txt" 2>/dev/null)"
cleanup

for f in src/Api/appsettings.Production.json src/Api/Api.csproj web/package.json web/package-lock.json \
         scripts/deploy.sh build/ci.YAML CLAUDE.md .claude/settings.json src/Data/MIGRATIONS/1.cs \
         .github/CODEOWNERS; do
  echo "== nits gate: $f is on the wider one-way list =="
  new_sandbox
  PR_FILES="src/a.cs"$'\n'"$f" preflight 7 review_requested
  eq "flagged (case-insensitive)" "$f" "$(cat "$STATE/nitsway-7.txt" 2>/dev/null)"
  want=clear; [ "$f" = .github/CODEOWNERS ] && want=$f
  eq "the merge-danger list is unchanged" "$want" "$(cat "$STATE/oneway-7.txt" 2>/dev/null)"
  cleanup
done

echo "== nits gate: a rename's old path counts =="
new_sandbox
PR_FILES=$'src/Build.cs\tBuild.props' preflight 7 review_requested
eq "old path flagged" "Build.props" "$(cat "$STATE/nitsway-7.txt" 2>/dev/null)"
cleanup

echo "== nits gate: a submodule the PR moves blocks it, whatever its name =="
new_sandbox
PR_FILES=$'src/a.cs\nvendor/lib\t\tsubmodule' preflight 7 review_requested
eq "submodule flagged" "vendor/lib (submodule)" "$(cat "$STATE/nitsway-7.txt" 2>/dev/null)"
eq "the gate record still reads the first path only" "src/a.cs" "$(cat "$STATE/gate-7.txt" 2>/dev/null)"
cleanup

echo "== nits gate: a text patch that mentions a submodule is not one =="
new_sandbox
PR_FILES=$'docs/a.txt\t\t@@ -1,2 +1,2 @@\\n-x\\n+Subproject commit is a phrase' preflight 7 review_requested
eq "clear" "clear" "$(cat "$STATE/nitsway-7.txt" 2>/dev/null)"
cleanup

echo "== nits gate: fu-tools nits_one_way_paths replaces the defaults =="
new_sandbox
mkdir -p "$HOME/.claude/fu-tools"
echo '{"review-prs":{"nits_one_way_paths":["src/Billing/*"]}}' > "$HOME/.claude/fu-tools/config.json"
(cd "$SANDBOX" && PR_FILES=$'web/package.json\nsrc/billing/Charge.cs' preflight 7 review_requested)
eq "only the configured list applies, case-insensitively" "src/billing/Charge.cs" "$(cat "$STATE/nitsway-7.txt" 2>/dev/null)"
cleanup

echo "== approval gate: docs + tests + UI only is low-risk =="
new_sandbox
PR_FILES=$'README.md\ndocs/guide/setup.png\nsrc/Api.Tests/OrderTests.cs\nweb/src/app.test.ts\nsrc/Acme.UI/src/hooks/useOrders.ts\nweb/src/Button.tsx\nweb/styles/site.scss\nweb/src/types/order.ts\nweb/src/site.css' \
  preflight 7 review_requested
eq "low-risk" "low-risk" "$(cat "$STATE/gate-7.txt" 2>/dev/null)"
cleanup

echo "== approval gate: a lowercase *-tests/ project is low-risk (EntityPlatform api-dotnet-tests/) =="
new_sandbox
PR_FILES=$'api-dotnet-tests/Consumers/BackfillConsumerTests.cs\nsrc/web-tests/smoke.cs' preflight 7 review_requested
eq "low-risk" "low-risk" "$(cat "$STATE/gate-7.txt" 2>/dev/null)"
cleanup

echo "== approval gate: judges every PR file, not just a DELTA =="
new_sandbox
reviewed 01dtree
PR_FILES=$'README.md\nsrc/a.cs' COMPARE_FILES='README.md' preflight 7 review_requested
eq "DELTA scope is docs only" "$(scope_file DELTA 0ldc0mm1t README.md)" "$(scope)"
eq "gate still sees the code file" "src/a.cs" "$(cat "$STATE/gate-7.txt" 2>/dev/null)"
cleanup

echo "== approval gate: a rename's old path counts (code moved into docs/) =="
new_sandbox
PR_FILES=$'docs/a.cs\tsrc/a.cs' preflight 7 review_requested
eq "scope lists the new path only" "$(scope_file FULL '' docs/a.cs)" "$(scope)"
eq "gate flags the old path" "src/a.cs" "$(cat "$STATE/gate-7.txt" 2>/dev/null)"
cleanup

echo "== approval gate: fu-tools low_risk_paths replaces the defaults =="
new_sandbox
mkdir -p "$HOME/.claude/fu-tools"
echo '{"review-prs":{"low_risk_paths":["src/*"]}}' > "$HOME/.claude/fu-tools/config.json"
(cd "$SANDBOX" && PR_FILES=$'src/a.cs\nREADME.md' preflight 7 review_requested)
eq "README.md no longer low-risk" "README.md" "$(cat "$STATE/gate-7.txt" 2>/dev/null)"
cleanup

echo "== the PR file list is read page by page (EntityPlatform #3333, 252 files) =="
new_sandbox
many=$(seq -f 'src/f%03g.cs' 152)
PR_FILES=$many preflight 7 review_requested
eq "stdout starts PROCEED" "PROCEED" "$(out | head -1)"
eq "every file of both pages in scope" "$(scope_file FULL '' $many)" "$(scope)"
eq "pages 1 and 2 asked for, by number" "1
2" "$(cat "$GH_PAGES" 2>/dev/null)"
cleanup

echo "== a full last page: the empty page after it ends the list =="
new_sandbox
many=$(seq -f 'src/f%03g.cs' 100)
PR_FILES=$many preflight 7 review_requested
eq "stdout starts PROCEED" "PROCEED" "$(out | head -1)"
eq "all 100 files in scope" "$(scope_file FULL '' $many)" "$(scope)"
cleanup

echo "== the page loop stops at GitHub's 3000-file cap =="
new_sandbox
PR_FILES=$(seq -f 'src/f%04g.cs' 3050) preflight 7 review_requested
eq "stdout starts PROCEED" "PROCEED" "$(out | head -1)"
eq "30 pages asked for" "30" "$(grep -c . "$GH_PAGES")"
eq "3000 files in scope" "3000" "$(scope | tail -n +6 | grep -c .)"
cleanup

echo "== a later page fails: SKIP, never a partial scope =="
new_sandbox
PR_FILES=$(seq -f 'src/f%03g.cs' 152) FILES_FAIL_PAGE=2 preflight 7 review_requested
eq "stdout is SKIP" "SKIP" "$(out)"
eq "no pending file" "absent" "$([ -e "$STATE/pending-7" ] && echo present || echo absent)"
eq "no scope file" "" "$(scope)"
cleanup

echo "== tree unchanged (a re-request): FULL, no compare =="
new_sandbox
reviewed cafef00d
preflight 7 review_re_requested
eq "stdout starts PROCEED" "PROCEED" "$(out | head -1)"
eq "FULL scope" "$(scope_file FULL '' src/a.cs src/b.cs)" "$(scope)"
eq "compare never called" "absent" "$([ -e "$GH_COMPARE" ] && echo present || echo absent)"
cleanup

echo "== tree changed: DELTA over PR files ∩ changed files =="
new_sandbox
reviewed 01dtree
COMPARE_FILES=$'src/b.cs\nlib/from-main.cs' preflight 7 review_re_requested
eq "DELTA scope, rebased-in file excluded" "$(scope_file DELTA 0ldc0mm1t src/b.cs)" "$(scope)"
eq "compare from last reviewed commit to head" "0ldc0mm1t...deadbeef" "$(cat "$GH_COMPARE")"
cleanup

echo "== tree changed but no PR file did: FULL =="
new_sandbox
reviewed 01dtree
COMPARE_FILES='lib/from-main.cs' preflight 7 review_re_requested
eq "falls back to FULL" "$(scope_file FULL '' src/a.cs src/b.cs)" "$(scope)"
cleanup

echo "== compare fails: FULL =="
new_sandbox
reviewed 01dtree
COMPARE_FAIL=1 preflight 7 review_re_requested
eq "stdout starts PROCEED" "PROCEED" "$(out | head -1)"
eq "falls back to FULL" "$(scope_file FULL '' src/a.cs src/b.cs)" "$(scope)"
cleanup

echo "== compare at its 300-file cap: FULL =="
new_sandbox
reviewed 01dtree
COMPARE_FILES=$(printf 'src/a.cs\n'; seq -f 'gen/f%g.cs' 299) preflight 7 review_re_requested
eq "falls back to FULL" "$(scope_file FULL '' src/a.cs src/b.cs)" "$(scope)"
cleanup

echo "== the PR file list can't be fetched: SKIP, nothing pending =="
new_sandbox
FILES_FAIL=1 preflight 7 review_requested
eq "stdout is SKIP" "SKIP" "$(out)"
eq "stderr is empty" "" "$(err)"
eq "no pending file" "absent" "$([ -e "$STATE/pending-7" ] && echo present || echo absent)"
eq "no scope file" "" "$(scope)"
cleanup

echo "== the PR changes no files: SKIP, recorded as empty, nothing pending =="
new_sandbox
PR_FILES='' preflight 7 review_requested
eq "stdout is SKIP" "SKIP" "$(out)"
eq "stderr is empty" "" "$(err)"
eq "empty record at the head" "commit=deadbeef
tree=cafef00d" "$(cat "$STATE/empty-7" 2>/dev/null)"
eq "no pending file" "absent" "$([ -e "$STATE/pending-7" ] && echo present || echo absent)"
eq "logged as no changes, not a fetch failure" "1" \
  "$(grep -c 'PR #7: changes no files' "$HOME/.claude/pr-review/review-acme-widgets.log")"
cleanup

echo "== a fetch failure writes no empty record =="
new_sandbox
FILES_FAIL=1 preflight 7 review_requested
eq "no empty record" "absent" "$([ -e "$STATE/empty-7" ] && echo present || echo absent)"
cleanup

echo "== a closed PR is a bare SKIP =="
new_sandbox
PR_STATE=closed preflight 7 review_requested
eq "stdout is SKIP" "SKIP" "$(out)"
eq "stderr is empty" "" "$(err)"
cleanup

echo "== an unfetchable PR is a bare SKIP =="
new_sandbox
PR_STATE=none preflight 7 review_requested
eq "stdout is SKIP" "SKIP" "$(out)"
eq "stderr is empty" "" "$(err)"
cleanup

echo "== a pending record that can't be written is a SKIP, not a PROCEED =="
new_sandbox
mkdir -p "$STATE/pending-7"   # a directory where the record goes: the write fails
preflight 7 review_requested
eq "stdout is SKIP" "SKIP" "$(out)"
eq "stderr is empty" "" "$(err)"
cleanup

echo "== an unresolvable head is a bare SKIP, with nothing pending =="
new_sandbox
STATE="$HOME/.claude/pr-review/state/acme-widgets"
HEAD_FAIL=1 preflight 7 review_requested
eq "stdout is SKIP" "SKIP" "$(out)"
eq "stderr is empty" "" "$(err)"
eq "no pending file" "absent" "$([ -e "$STATE/pending-7" ] && echo present || echo absent)"
cleanup

# rv <login> <state> <submitted_at> <commit> [body] — one review object.
rv() { jq -nc --arg u "$1" --arg s "$2" --arg t "$3" --arg c "$4" --arg b "${5-}" \
  '{user: {login: $u}, state: $s, submitted_at: $t, commit_id: $c, body: $b}'; }
reviews() { printf '%s\n' "$@" | jq -sc .; }
approval() { cat "$STATE/approval-7.txt" 2>/dev/null || echo "(no record)"; }

echo "== prior approval: none when the user never approved =="
new_sandbox
preflight 7 review_requested
eq "none" "none" "$(approval)"
cleanup

echo "== prior approval: a manual approval at an older head is recorded =="
new_sandbox
REVIEWS=$(reviews "$(rv bot APPROVED 2026-10-01T00:00:00Z 0ldc0mm1t)") preflight 7 review_requested
eq "approved at its commit" "approved 0ldc0mm1t" "$(approval)"
cleanup

echo "== prior approval: a push-dismissed approval still counts =="
new_sandbox
REVIEWS=$(reviews "$(rv bot DISMISSED 2026-10-01T00:00:00Z 0ldc0mm1t)") preflight 7 review_requested
eq "dismissed counts" "approved 0ldc0mm1t" "$(approval)"
cleanup

echo "== prior approval: the bot's own marked approval does not count =="
new_sandbox
REVIEWS=$(reviews "$(rv bot APPROVED 2026-10-01T00:00:00Z 0ldc0mm1t $'<!-- claude-pr-review -->\nFound 0 issues')") \
  preflight 7 review_requested
eq "marked approval ignored" "none" "$(approval)"
cleanup

echo "== prior approval: someone else's approval does not count =="
new_sandbox
REVIEWS=$(reviews "$(rv carol APPROVED 2026-10-01T00:00:00Z 0ldc0mm1t)") preflight 7 review_requested
eq "other user ignored" "none" "$(approval)"
cleanup

echo "== prior approval: a later changes-request cancels it, a later approval restores it =="
new_sandbox
REVIEWS=$(reviews "$(rv bot APPROVED 2026-10-01T00:00:00Z c1)" "$(rv bot CHANGES_REQUESTED 2026-10-02T00:00:00Z c2)") \
  preflight 7 review_requested
eq "cancelled: recorded as a changes-request, which shuts the nits gate" "changes-requested" "$(approval)"
cleanup
new_sandbox
REVIEWS=$(reviews "$(rv bot CHANGES_REQUESTED 2026-10-02T00:00:00Z c2)" "$(rv bot COMMENTED 2026-10-04T00:00:00Z c3)" \
                  "$(rv bot APPROVED 2026-10-03T00:00:00Z c3)") preflight 7 review_requested
eq "latest decisive wins, comments ignored, order-independent" "approved c3" "$(approval)"
cleanup

echo "== prior approval: a failed lookup writes no record (finish reads it as no) =="
new_sandbox
REVIEWS_FAIL=1 preflight 7 review_requested
eq "no record" "(no record)" "$(approval)"
eq "pre-flight still proceeds" "PROCEED" "$(out | head -n 1)"
cleanup

echo "== since approval: an earlier approved head gets its merge bases =="
new_sandbox
APPROVED_SHA=0ldc0mm1t MERGE_BASE=ba5e REVIEWS=$(reviews "$(rv bot APPROVED 2026-10-01T00:00:00Z 0ldc0mm1t)") \
  preflight 7 review_requested
eq "record + bases" "approved 0ldc0mm1t
approved_base=ba5e
head_base=ba5e" "$(approval)"
eq "fetched the base branch and the approved commit" \
  "-C $HOME/.claude/pr-review/worktrees/acme-widgets fetch --quiet origin +refs/heads/main:refs/remotes/origin/main 0ldc0mm1t" \
  "$(cat "$GIT_FETCH" 2>/dev/null)"
eq "stdout still PROCEED + prompt" "PROCEED" "$(out | head -n 1)"
eq "stderr is empty" "" "$(err)"
cleanup

echo "== since approval: an approval of the head itself needs no bases =="
new_sandbox
APPROVED_SHA=deadbeef MERGE_BASE=ba5e REVIEWS=$(reviews "$(rv bot APPROVED 2026-10-01T00:00:00Z deadbeef)") \
  preflight 7 review_requested
eq "record only" "approved deadbeef" "$(approval)"
eq "nothing fetched" "" "$(cat "$GIT_FETCH" 2>/dev/null)"
cleanup

echo "== since approval: an unfetchable approved commit appends no bases (fails closed) =="
new_sandbox
APPROVED_SHA=0ldc0mm1t FETCH_FAIL=1 MERGE_BASE=ba5e REVIEWS=$(reviews "$(rv bot APPROVED 2026-10-01T00:00:00Z 0ldc0mm1t)") \
  preflight 7 review_requested
eq "record only" "approved 0ldc0mm1t" "$(approval)"
eq "pre-flight still proceeds" "PROCEED" "$(out | head -n 1)"
eq "stderr is empty" "" "$(err)"
cleanup

echo "== since approval: no merge base appends no bases =="
new_sandbox
APPROVED_SHA=0ldc0mm1t REVIEWS=$(reviews "$(rv bot APPROVED 2026-10-01T00:00:00Z 0ldc0mm1t)") \
  preflight 7 review_requested
eq "record only" "approved 0ldc0mm1t" "$(approval)"
cleanup

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
