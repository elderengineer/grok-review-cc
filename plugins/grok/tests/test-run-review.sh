#!/usr/bin/env bash
#
# Tests for run-review.sh: lens resolution and override, the brief gates, the usage discipline
# (delta scoping, the size budget, the ledger, the one-run marker), and the post-run contract gates.
#
# Everything runs against a FAKE grok (a script this test writes, handed over as GROK_BIN) and a
# THROWAWAY git repo. No real grok is ever invoked, no provider is ever billed, and this repository's
# own history is never touched. The fake is identified to the harness by GROK_BIN, never by name, and
# nothing here kills a process it did not start.
#
# The throwaway repo deliberately does NOT live in $TMPDIR: run-review.sh refuses to run when the
# repo root is under /tmp or /var/tmp, because the read-only grok profile still permits writes there.
# It lives under the REAL $HOME/.cache instead — captured before $HOME is redirected for the
# ~/.grok/sandbox.toml collision check — and one dedicated case does create a repo under /tmp,
# purely to assert that refusal fires.
#
#   plugins/grok/tests/test-run-review.sh
#
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_DIR="$(dirname "$TEST_DIR")"
SCRIPT="$PLUGIN_DIR/scripts/run-review.sh"
SENTINEL='<!-- END OF REVIEW -->'

REAL_HOME="$HOME"
TMP="$(mktemp -d "$REAL_HOME/.cache/grok-review-test.XXXXXX")" || exit 1
REPO="$TMP/repo"
FAKE="$TMP/bin/grok"
export FAKE_LOG="$TMP/calls.log"
export FAKE_MSG="$TMP/last-brief.txt"
export HOME="$TMP/home"          # so a real ~/.grok/sandbox.toml never shadows the reviewed profile
export GROK_BIN="$FAKE"
mkdir -p "$TMP/bin" "$HOME/.grok"
: >"$FAKE_LOG"
printf '{"fake":true}\n' >"$HOME/.grok/auth.json"

PASS=0 FAIL=0
TMPROOT=""
cleanup() { rm -rf "$TMP" ${TMPROOT:+"$TMPROOT"}; }
trap cleanup EXIT

ok()  { PASS=$((PASS + 1)); echo "  ok   $*"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL $*"; }
check() { if [ "$2" -eq 0 ]; then ok "$1"; else bad "$1"; fi; }
died()  { [ "$1" -ne 0 ] && echo 0 || echo 1; }   # rc -> the 0/1 `check` wants
lived() { [ "$1" -eq 0 ] && echo 0 || echo 1; }
have()  { grep -qF -- "$2" "$1"; }
# The lens's closing instruction must be the line immediately above the sentinel the reviewer reads
# last — not buried under the harness's injected sections, which is what the reviewer then ends on.
closing_above_sentinel() { # <file>
  [ "$(tail -1 "$1")" = "$SENTINEL" ] &&
    [ "$(tail -2 "$1" | head -1)" = 'End the response with this exact line, on its own, and nothing after it:' ]
}

# --- the fake grok ---------------------------------------------------------------------------------
# It emits the documented headless JSON result shape (14-headless-mode.md § json): text, stopReason,
# num_turns, usage{…}, modelUsage{…} and — only when the server reported a COMPLETE cost —
# total_cost_usd. FAKE_MODE picks the failure a case wants to drill.
cat >"$FAKE" <<'FAKEEOF'
#!/usr/bin/env bash
brief="" resume_id=""
while [ $# -gt 0 ]; do
  case "$1" in
    --prompt-file) brief="$2"; shift 2 ;;
    --effort) printf 'effort %s\n' "$2" >>"$FAKE_LOG"; shift 2 ;;
    --resume) resume_id="$2"; printf 'resume %s\n' "$2" >>"$FAKE_LOG"; shift 2 ;;
    --no-memory|--no-subagents|--disable-web-search) printf 'flag %s\n' "$1" >>"$FAKE_LOG"; shift ;;
    --help)
      echo "Usage: grok [OPTIONS]"
      if [ "${FAKE_MODERN_FLAGS:-0}" = "1" ]; then
        echo "  -r, --resume [<SESSION_ID>]"
        echo "      --no-memory"
        echo "      --no-subagents"
        echo "      --disable-web-search"
      fi
      exit 0
      ;;
    --version) echo "grok 1.0.5 (fake)"; exit 0 ;;
    *) shift ;;
  esac
done
[ -n "$brief" ] && cp "$brief" "$FAKE_MSG"
echo "call ${FAKE_MODE:-ok}${resume_id:+ resume:$resume_id}" >>"$FAKE_LOG"

body_ok() {
  cat <<'TXT'
### F1 — a finding

- **Severity** — major
- **Location** — src/a.txt:1
- **Failure scenario** — the concrete sequence that goes wrong, spelled out at enough length that
  the harness's minimum-bytes gate is comfortably cleared by a genuine review rather than by luck.
- **Suggested fix** — the direction, not a patch.

Verdict: mergeable with the listed changes.

## Claim table

- BROKEN F1 — the first load-bearing claim
- HOLDS — the second load-bearing claim

<!-- END OF REVIEW -->
TXT
}

emit() { # <text> <stopReason> [sessionId]
  python3 -c '
import json, sys
d = {
  "text": sys.argv[1], "stopReason": sys.argv[2], "num_turns": 7,
  "usage": {"input_tokens": 1000, "cache_read_input_tokens": 40000,
            "output_tokens": 2000, "total_tokens": 43000},
  "modelUsage": {"grok-fake-1": {"modelCalls": 7}},
  "total_cost_usd": 0.1234,
}
if len(sys.argv) > 3 and sys.argv[3]:
  d["sessionId"] = sys.argv[3]
print(json.dumps(d))' "$1" "$2" "${3:-}"
}

case "${FAKE_MODE:-ok}" in
  ok)          emit "$(body_ok)" end_turn "${FAKE_SESSION_ID:-}" ;;
  glued)
    emit "I'll inspect the diff.Next I'll check the claims.### F1 — glued finding

- **Severity** — major
- **Location** — src/a.txt:1
- **Failure scenario** — multi-turn JSON text concatenated without a newline before \`foo## not-a-heading\` and before the claim table heading, reproducing the grok 1.0.x headless bug on real multi-turn runs.
- **Suggested fix** — split glued headings outside backticks.

Verdict: mergeable with changes.## Claim table

- BROKEN F1 — the first load-bearing claim
- HOLDS — the second load-bearing claim<!-- END OF REVIEW -->" end_turn "sess-glued-1" ;;
  salvage_ok)
    if [ -n "$resume_id" ]; then
      emit "## Claim table

- BROKEN F1 — the first load-bearing claim
- HOLDS — the second load-bearing claim

<!-- END OF REVIEW -->" end_turn "$resume_id"
    else
      emit "$(body_ok | sed '/## Claim table/,$d')
Additional context verified across callers and edge cases so this completed review clears the 400-byte minimum gate before salvage runs." end_turn "sess-salvage-1"
    fi ;;
  salvage_bad)
    emit "$(body_ok | sed '/## Claim table/,$d')
Additional context verified across callers and edge cases so this completed review clears the 400-byte minimum gate before salvage runs." end_turn "sess-salvage-bad" ;;
  reply_ok)
    emit "Clarification on F1: the race triggers when two callers interleave on line 1." end_turn "${resume_id:-sess-reply-1}" ;;
  reply_dirty)
    touch "$FAKE_REPO/reply-injected.txt"
    emit "Clarification that mutated the tree." end_turn "${resume_id:-sess-reply-1}" ;;
  short)       emit "too short" end_turn ;;
  nosentinel)  emit "$(body_ok | grep -v 'END OF REVIEW')" end_turn ;;
  noclaims)    emit "$(body_ok | sed '/## Claim table/,$d')$(printf '\n<!-- END OF REVIEW -->\n')" end_turn ;;
  badstop)     emit "$(body_ok)" max_tokens ;;
  notext)      emit "" end_turn ;;
  badjson)     echo "not json at all" ;;
  exit7)       echo "provider exploded" >&2; exit 7 ;;
  denymount)   echo "required read-deny mounts are not in effect (read-deny path /run/docker.sock could not be opened: Permission denied)" >&2; exit 1 ;;
  unenforced)  echo "sandbox profile applied without enforcement" >&2; emit "$(body_ok)" end_turn ;;
  treechange)  touch "$FAKE_REPO/injected.txt"; emit "$(body_ok)" end_turn ;;
  hang)        sleep 30 ;;
esac
FAKEEOF
chmod +x "$FAKE"

# --- the throwaway repository ------------------------------------------------------------------------
export FAKE_REPO="$REPO"
mkdir -p "$REPO/src"
git -C "$REPO" init -q -b main
git -C "$REPO" config user.email t@t.test
git -C "$REPO" config user.name Test
seed_repo() {
  git -C "$REPO" checkout -q main
  echo base > "$REPO/src/a.txt"
  git -C "$REPO" add -A && git -C "$REPO" commit -qm base
}
seed_repo

run() { ( cd "$REPO" && bash "$SCRIPT" "$@" ); }

# Write a brief that passes every gate, for <lens> [round]
good_brief() { # <path> [extra-section]
  cat > "$1" <<EOF
# Review — the thing

## The artifact

- Branch \`feat-x\`, head abc1234.

## Scope

1. Correctness of the change.

**Out of scope:** naming and formatting.

${2:-}

## Settled decisions — do not re-litigate

1. We keep the existing storage engine, because migrating it is a separate ticket.

## Load-bearing claims — check each against the code

1. The new writer is idempotent — check src/a.txt.

## Claim table

Fill one row per claim.

End the response with this exact line, on its own, and nothing after it:

$SENTINEL
EOF
}

banner() { echo; echo "== $1"; }

# ==================================================================================================
banner "setup"
out="$(run setup --no-probe 2>&1)"; rc=$?
check "setup --no-probe succeeds" "$(lived $rc)"
check "setup renders the custom profile" "$(grep -q '\[profiles.grok-review\]' "$REPO/.grok/sandbox.toml" && echo 0 || echo 1)"
check "setup gitignores .grok-review/" "$(grep -qxF '.grok-review/' "$REPO/.gitignore" && echo 0 || echo 1)"
check "setup says the probe was skipped" "$(grep -q 'SKIPPED' <<<"$out" && echo 0 || echo 1)"
check "setup lists the shipped lenses" "$(grep -q 'adversarial' <<<"$out" && echo 0 || echo 1)"
out2="$(run setup --no-probe 2>&1)"
check "setup is idempotent (keeps the existing profile)" "$(grep -q 'already in' <<<"$out2" && echo 0 || echo 1)"
check "setup does not duplicate the gitignore line" "$([ "$(grep -cxF '.grok-review/' "$REPO/.gitignore")" = 1 ] && echo 0 || echo 1)"
git -C "$REPO" add -A && git -C "$REPO" commit -qm "setup"

# a branch with something to review
git -C "$REPO" checkout -q -b feat-x
printf 'line %s\n' 1 2 3 4 5 >> "$REPO/src/a.txt"
git -C "$REPO" commit -qam "change"

# ==================================================================================================
banner "lenses: shipped, overridden, project-only"
out="$(run lenses 2>&1)"
check "lists the six shipped lenses" "$(for l in code architecture adversarial simplicity security coverage; do grep -q "^$l " <<<"$out" || exit 1; done; echo 0)"
check "shipped lenses report WHERE=default" "$(grep -qE '^code +default' <<<"$out" && echo 0 || echo 1)"
check "a lens summary is shown" "$(grep -q 'Does the diff implement' <<<"$out" && echo 0 || echo 1)"

run new-lens security >/dev/null 2>&1
check "new-lens seeds an override from the shipped lens" "$([ -f "$REPO/.grok-review/lenses/security.md" ] && echo 0 || echo 1)"
out="$(run lenses 2>&1)"
check "the override reports WHERE=overridden" "$(grep -qE '^security +overridden' <<<"$out" && echo 0 || echo 1)"
rc=$(run new-lens security >/dev/null 2>&1; echo $?)
check "new-lens refuses to clobber without --force" "$(died $rc)"

run new-lens fund-safety >/dev/null 2>&1
out="$(run lenses 2>&1)"
check "a repo-only lens reports WHERE=project" "$(grep -qE '^fund-safety +project' <<<"$out" && echo 0 || echo 1)"
check "the scaffold carries the sentinel contract" "$(have "$REPO/.grok-review/lenses/fund-safety.md" "$SENTINEL" && echo 0 || echo 1)"
rc=$(run new-lens "../escape" >/dev/null 2>&1; echo $?)
check "new-lens refuses a path-shaped name" "$(died $rc)"
rm -f "$REPO/.grok-review/lenses/fund-safety.md"

# ==================================================================================================
banner "init"
out="$(run init code 2>&1)"; rc=$?
BRIEF="$REPO/.grok-review/feat-x/code-review-prompt.md"
check "init seeds the brief at the topic path" "$([ -f "$BRIEF" ] && echo 0 || echo 1)"
check "init strips the lens frontmatter" "$(head -1 "$BRIEF" | grep -qv -- '---' && echo 0 || echo 1)"
check "init keeps the sentinel" "$(have "$BRIEF" "$SENTINEL" && echo 0 || echo 1)"
check "the topic defaults to the branch" "$(grep -q '/feat-x/' <<<"$out" && echo 0 || echo 1)"
rc=$(run init code >/dev/null 2>&1; echo $?)
check "init refuses to clobber an existing brief" "$(died $rc)"
rc=$(run init code --force >/dev/null 2>&1; echo $?)
check "init --force resets it" "$(lived $rc)"
rc=$(run init no-such-lens >/dev/null 2>&1; echo $?)
check "an unknown lens is refused" "$(died $rc)"
err="$(run init code --force --fix 2>&1)"; rc=$?
check "--fix is tolerated, not a usage error" "$(lived $rc)"
check "…and says Claude applies it host-side" "$(grep -q 'host-side' <<<"$err" && echo 0 || echo 1)"

# ==================================================================================================
banner "brief gates"
err="$(run review code 2>&1)"; rc=$?
check "an unfilled brief is refused" "$(died $rc)"
check "…and it names the placeholders" "$(grep -q 'placeholder' <<<"$err" && echo 0 || echo 1)"

good_brief "$BRIEF"
sed -i '/^\*\*Out of scope/d' "$BRIEF"
rc=$(run review code >/dev/null 2>&1; echo $?)
check "a brief with no 'Out of scope' is refused" "$(died $rc)"

good_brief "$BRIEF"
python3 - "$BRIEF" <<'PY'
import sys,re
p=sys.argv[1]; s=open(p).read()
s=s.replace("1. We keep the existing storage engine, because migrating it is a separate ticket.\n","")
open(p,'w').write(s)
PY
err="$(run review code 2>&1)"; rc=$?
check "an empty 'settled decisions' is refused" "$(died $rc)"
check "…naming that section" "$(grep -qi 'settled decisions' <<<"$err" && echo 0 || echo 1)"

good_brief "$BRIEF"
python3 - "$BRIEF" <<'PY'
import sys
p=sys.argv[1]; s=open(p).read()
open(p,'w').write(s.replace("<!-- END OF REVIEW -->",""));
PY
rc=$(run review code >/dev/null 2>&1; echo $?)
check "a brief without the sentinel is refused" "$(died $rc)"

# A lens declares its own required sections: `adversarial` refuses an empty claim list.
run init adversarial >/dev/null 2>&1
ADV="$REPO/.grok-review/feat-x/adversarial-review-prompt.md"
good_brief "$ADV" "## The claims to attack — this is the scope
"
err="$(run review adversarial 2>&1)"; rc=$?
check "adversarial refuses an empty 'claims to attack'" "$(died $rc)"
check "…because the LENS required that section" "$(grep -qi 'claims to attack' <<<"$err" && echo 0 || echo 1)"
good_brief "$ADV" "## The claims to attack — this is the scope

1. The writer is idempotent — src/a.txt.
"
rc=$(FAKE_MODE=ok run review adversarial >/dev/null 2>&1; echo $?)
check "adversarial runs once the claim list is filled" "$(lived $rc)"

# ==================================================================================================
banner "sandbox gates"
good_brief "$BRIEF"
mv "$REPO/.grok/sandbox.toml" "$TMP/sandbox.toml.bak"
rc=$(run review code >/dev/null 2>&1; echo $?)
check "a missing .grok/sandbox.toml is refused" "$(died $rc)"
printf '[profiles.other]\nextends = "read-only"\n' >"$REPO/.grok/sandbox.toml"
rc=$(run review code >/dev/null 2>&1; echo $?)
check "a file without the named profile is refused" "$(died $rc)"
cp "$TMP/sandbox.toml.bak" "$REPO/.grok/sandbox.toml"
mkdir -p "$HOME/.grok"
printf '[profiles.grok-review]\nextends = "workspace"\n' >"$HOME/.grok/sandbox.toml"
err="$(run review code 2>&1)"; rc=$?
check "a shadowing ~/.grok profile is refused" "$(died $rc)"
check "…saying the user file wins" "$(grep -qi 'user file' <<<"$err" && echo 0 || echo 1)"
rm -f "$HOME/.grok/sandbox.toml"

# ==================================================================================================
banner "the happy path"
rm -f "$REPO/.grok-review/feat-x/code-review.md"
good_brief "$BRIEF"
out="$(FAKE_MODE=ok run review code 2>"$TMP/err.txt")"; rc=$?
OUTFILE="$REPO/.grok-review/feat-x/code-review.md"
check "the review is promoted" "$(lived $rc)"
check "…at the review path" "$([ -f "$OUTFILE" ] && echo 0 || echo 1)"
check "…and the last stdout line is that path" "$([ "$(tail -1 <<<"$out")" = "$OUTFILE" ] && echo 0 || echo 1)"
check "the model that answered is stamped on it" "$(have "$OUTFILE" 'grok-fake-1' && echo 0 || echo 1)"
check "the head it reviewed is recorded" "$([ "$(cat "$REPO/.grok-review/feat-x/code-review.head")" = "$(git -C "$REPO" rev-parse HEAD)" ] && echo 0 || echo 1)"
check "the claim table is extracted for the next round" "$(have "$REPO/.grok-review/feat-x/code-review.claims.md" 'HOLDS' && echo 0 || echo 1)"
check "'last' points at it" "$([ "$(run last)" = "$OUTFILE" ] && echo 0 || echo 1)"
check "a ledger row is written" "$(awk -F'\t' '$6=="ok"{n++} END{exit !(n>=1)}' "$REPO/.grok-review/usage.log" && echo 0 || echo 1)"
check "the ledger records the topic and lens" "$(awk -F'\t' '$2=="feat-x" && $3=="code"{n++} END{exit !(n>=1)}' "$REPO/.grok-review/usage.log" && echo 0 || echo 1)"
check "the accounting is printed" "$(grep -q 'run accounting' "$TMP/err.txt" && echo 0 || echo 1)"
check "the reading assignment is printed before the spend" "$(grep -q 'reading assignment' "$TMP/err.txt" && echo 0 || echo 1)"
check "the brief handed over names the diff range" "$(have "$FAKE_MSG" 'Reading assignment' && echo 0 || echo 1)"
check "…and re-appends the sentinel the comment strip removed" "$(have "$FAKE_MSG" "$SENTINEL" && echo 0 || echo 1)"
check "…with the closing instruction immediately above the sentinel" "$(closing_above_sentinel "$FAKE_MSG" && echo 0 || echo 1)"
check "…and the injected sections sit before that instruction, not after it" \
  "$(awk 'index($0,"Reading assignment"){r=NR} index($0,"End the response with this exact line"){i=NR} END{exit !(r && i && r<i)}' "$FAKE_MSG" && echo 0 || echo 1)"
check "no scratch is left at the review path" "$(! ls "$REPO/.grok-review/feat-x/"*.partial.* >/dev/null 2>&1 && echo 0 || echo 1)"
rc=$(run review code >/dev/null 2>&1; echo $?)
check "a second run refuses to overwrite the review" "$(died $rc)"

# ==================================================================================================
banner "project context"
mkdir -p "$REPO/.grok-review/lenses"
echo "This repository stores money; never churn the ledger code." >"$REPO/.grok-review/lenses/_context.md"
good_brief "$REPO/.grok-review/feat-x/simplicity-review-prompt.md"
FAKE_MODE=ok run review simplicity >/dev/null 2>&1
check "_context.md is appended to the brief" "$(have "$FAKE_MSG" 'never churn the ledger code' && echo 0 || echo 1)"
check "…under a Project context heading" "$(have "$FAKE_MSG" '## Project context' && echo 0 || echo 1)"
rm -f "$REPO/.grok-review/lenses/_context.md"

# ==================================================================================================
banner "rounds and delta scoping"
rc=$(run review code --round 3 >/dev/null 2>&1; echo $?)
check "a round with no recorded previous head refuses" "$(died $rc)"

printf 'more\n' >> "$REPO/src/a.txt"
git -C "$REPO" commit -qam "round 2 work"
R2="$REPO/.grok-review/feat-x/code-review-r2-prompt.md"
run init code --round 2 >/dev/null 2>&1
good_brief "$R2"
cat > "$REPO/.grok-review/feat-x/code-review-response.md" <<'EOF'
- F1 FIXED in deadbee — the writer is idempotent now
EOF
err="$(FAKE_MODE=ok run review code --round 2 2>&1 >/dev/null)"; rc=$?
check "round 2 runs" "$(lived $rc)"
check "…defaulting --since to round 1's head" "$(grep -q 'since defaulted' <<<"$err" && echo 0 || echo 1)"
check "…telling the reviewer to diff the delta" "$(have "$FAKE_MSG" 'review the DELTA' && echo 0 || echo 1)"
check "…seeding it with round 1's claim table" "$(have "$FAKE_MSG" 'Previous round' && echo 0 || echo 1)"
check "…and with the dispositions" "$(have "$FAKE_MSG" 'F1 FIXED in deadbee' && echo 0 || echo 1)"
check "…without pasting the previous review" "$(! have "$FAKE_MSG" 'Suggested fix' && echo 0 || echo 1)"
check "round 2 writes its own review file" "$([ -f "$REPO/.grok-review/feat-x/code-review-r2.md" ] && echo 0 || echo 1)"

rc=$(run review code --round 2 --since HEAD --full >/dev/null 2>&1; echo $?)
check "--since and --full together are refused" "$(died $rc)"
rc=$(run review code --round 3 --since HEAD >/dev/null 2>&1; echo $?)
check "--since HEAD is refused (nothing changed)" "$(died $rc)"
rc=$(run review code --round 3 --since main~99 >/dev/null 2>&1; echo $?)
check "--since a nonexistent ref is refused" "$(died $rc)"

# ==================================================================================================
banner "the size budget and the empty range"
git -C "$REPO" checkout -q main
mkdir -p "$REPO/.grok-review/empty"
good_brief "$REPO/.grok-review/empty/code-review-prompt.md"
before="$(grep -c call "$FAKE_LOG")"
rc=$(run review code --topic empty >/dev/null 2>&1; echo $?)
check "an empty diff range is refused before anything is spent" "$(died $rc)"
check "…and nothing was sent to the model" "$([ "$(grep -c call "$FAKE_LOG")" = "$before" ] && echo 0 || echo 1)"
git -C "$REPO" checkout -q feat-x

mkdir -p "$REPO/.grok-review/sizebudget"
good_brief "$REPO/.grok-review/sizebudget/code-review-prompt.md"
err="$(GROK_REVIEW_MAX_DIFF_LINES=1 run review code --topic sizebudget 2>&1 >/dev/null)"; rc=$?
check "over the size budget a run is refused by default" "$(died $rc)"
check "…printing the budget message" "$(grep -q 'budget' <<<"$err" && echo 0 || echo 1)"
check "…naming --force-size as the deliberate override" "$(grep -q 'force-size' <<<"$err" && echo 0 || echo 1)"
err="$(GROK_REVIEW_MAX_DIFF_LINES=1 FAKE_MODE=ok run review code --topic sizebudget --force-size 2>&1 >/dev/null)"; rc=$?
check "--force-size runs the over-budget review anyway" "$(lived $rc)"

# ==================================================================================================
banner "linguist-generated files are excluded from the budget"
git -C "$REPO" checkout -q main
git -C "$REPO" checkout -q -b gen-y
printf 'gen/*.json linguist-generated\ngen/valued.snap linguist-generated=1\ngen/plain.snap linguist-generated=false\n' > "$REPO/.gitattributes"
mkdir -p "$REPO/gen"
python3 -c 'import sys; open(sys.argv[1] + "/gen/snap.json", "w").write("{\n" * 300)' "$REPO"
printf 'v\nv\nv\nv\nv\n' > "$REPO/gen/valued.snap"
printf 'p\np\np\np\np\n' > "$REPO/gen/plain.snap"
printf 'a hand-written note\n' > "$REPO/gen/note.txt"
git -C "$REPO" add -A && git -C "$REPO" commit -qm "migration plus generated snapshots"
mkdir -p "$REPO/.grok-review/geny"
good_brief "$REPO/.grok-review/geny/code-review-prompt.md"
err="$(GROK_REVIEW_MAX_DIFF_LINES=50 FAKE_MODE=ok run review code --topic geny 2>&1 >/dev/null)"; rc=$?
check "300 generated lines are excluded: the run fits a 50-line budget" "$(lived $rc)"
check "…the assignment names the excluded files and lines saved" "$(grep -qE '2 generated file\(s), ~[0-9]+ lines excluded: gen/snap\.json gen/valued\.snap' <<<"$err" && echo 0 || echo 1)"
check "…the reviewer's command carries the exclude pathspecs" "$(grep -qF ':(exclude,literal)gen/snap.json' "$FAKE_MSG" && grep -qF ':(exclude,literal)gen/valued.snap' "$FAKE_MSG" && echo 0 || echo 1)"
check "…a valued attribute form (=1) counts as generated" "$(grep -qF ':(exclude,literal)gen/valued.snap' "$FAKE_MSG" && echo 0 || echo 1)"
check "…but linguist-generated=false does NOT exclude" "$(! grep -qF ':(exclude,literal)gen/plain.snap' "$FAKE_MSG" && echo 0 || echo 1)"
check "…the brief keeps generated files readable as context only" "$(grep -q 'only as context for a' "$FAKE_MSG" && echo 0 || echo 1)"
check "…and says the command must not be widened back out" "$(grep -qi 'widen the command back out' "$FAKE_MSG" && echo 0 || echo 1)"
check "…the ledger counts the post-exclusion diff" "$(awk -F'\t' '$2=="geny" && $6=="ok" && $7 < 50 {n++} END{exit !(n>=1)}' "$REPO/.grok-review/usage.log" && echo 0 || echo 1)"

rm -f "$REPO/.grok-review/geny/code-review.md"
err="$(GROK_REVIEW_MAX_DIFF_LINES=50 GROK_REVIEW_INCLUDE_GENERATED=1 run review code --topic geny 2>&1 >/dev/null)"; rc=$?
check "GROK_REVIEW_INCLUDE_GENERATED=1 counts generated files again" "$(died $rc)"
check "…and says so before the spend" "$(grep -q 'GROK_REVIEW_INCLUDE_GENERATED=1' <<<"$err" && echo 0 || echo 1)"

# 14 generated files: the assignment lists 12 and folds the rest
git -C "$REPO" checkout -q -b gen-many main
printf 'many/* linguist-generated\n' > "$REPO/.gitattributes"
mkdir -p "$REPO/many"
for i in $(seq 1 14); do printf 'x\n' > "$REPO/many/f$i.json"; done
printf 'hand-written\n' > "$REPO/keep.txt"
git -C "$REPO" add -A && git -C "$REPO" commit -qm "fourteen generated files"
mkdir -p "$REPO/.grok-review/genmany"
good_brief "$REPO/.grok-review/genmany/code-review-prompt.md"
err="$(GROK_REVIEW_MAX_DIFF_LINES=50 FAKE_MODE=ok run review code --topic genmany 2>&1 >/dev/null)"; rc=$?
check "14 generated files exclude and the review runs" "$(lived $rc)"
check "…the assignment lists 12 and folds the rest" "$(grep -q '14 generated file(s)' <<<"$err" && grep -q '(+2 more)' <<<"$err" && echo 0 || echo 1)"
check "…the brief folds its list the same way" "$(grep -qF '…and 2 more' "$FAKE_MSG" && echo 0 || echo 1)"

# 101 generated paths: past the command-spec cap the command stays plain and the note
# carries the recipe instead — the count still excludes (the budget passes at 50)
git -C "$REPO" checkout -q -b gen-bulk main
printf 'bulk/* linguist-generated\n' > "$REPO/.gitattributes"
mkdir -p "$REPO/bulk"
for i in $(seq 1 101); do printf 'x\n' > "$REPO/bulk/f$i.json"; done
printf 'hand-written\n' > "$REPO/keep.txt"
git -C "$REPO" add -A && git -C "$REPO" commit -qm "a hundred and one generated files"
mkdir -p "$REPO/.grok-review/genbulk"
good_brief "$REPO/.grok-review/genbulk/code-review-prompt.md"
err="$(GROK_REVIEW_MAX_DIFF_LINES=50 FAKE_MODE=ok run review code --topic genbulk 2>&1 >/dev/null)"; rc=$?
check "101 generated paths still exclude: the run fits the budget" "$(lived $rc)"
check "…the command stays plain and the note carries the recipe" "$(grep -qF 'Run `git diff main...HEAD` yourself' "$FAKE_MSG" && grep -q 'not pathspec-filtered' "$FAKE_MSG" && grep -qF 'git check-attr -z --stdin linguist-generated' "$FAKE_MSG" && echo 0 || echo 1)"
check "…the assignment still names the exclusion" "$(grep -q '101 generated file(s)' <<<"$err" && echo 0 || echo 1)"

# a check-attr failure fails open, loudly, to yesterday's counting
mkdir -p "$TMP/fakegit"
REAL_GIT="$(command -v git)"
cat > "$TMP/fakegit/git" <<FAKEGIT
#!/usr/bin/env bash
if [ "\$1" = "check-attr" ]; then echo "check-attr exploded" >&2; exit 9; fi
exec "$REAL_GIT" "\$@"
FAKEGIT
chmod +x "$TMP/fakegit/git"
rm -f "$REPO/.grok-review/genbulk/code-review.md"
err="$(PATH="$TMP/fakegit:$PATH" FAKE_MODE=ok run review code --topic genbulk 2>&1 >/dev/null)"; rc=$?
check "a check-attr failure fails open to counting everything" "$(lived $rc)"
check "…loudly" "$(grep -q 'failed open' <<<"$err" && echo 0 || echo 1)"
check "…with no exclusion in the assignment" "$(grep -q 'generated file(s)' <<<"$err" && echo 1 || echo 0)"

git -C "$REPO" checkout -q -b gen-all
printf '* linguist-generated\n' > "$REPO/.gitattributes"
git -C "$REPO" add -A && git -C "$REPO" commit -qm "mark everything generated"
mkdir -p "$REPO/.grok-review/genall"
good_brief "$REPO/.grok-review/genall/code-review-prompt.md"
err="$(run review code --topic genall 2>&1 >/dev/null)"; rc=$?
check "an all-generated diff refuses with its own message" "$(died $rc)"
check "…naming the escape hatch" "$(grep -q 'GROK_REVIEW_INCLUDE_GENERATED=1' <<<"$err" && echo 0 || echo 1)"
git -C "$REPO" checkout -q feat-x

banner "effort is pinned"
mkdir -p "$REPO/.grok-review/effort"
good_brief "$REPO/.grok-review/effort/code-review-prompt.md"
: >"$FAKE_LOG"
run review code --topic effort >/dev/null 2>&1 || true
check "a review passes --effort medium by default" "$(grep -q 'effort medium' "$FAKE_LOG" && echo 0 || echo 1)"
: >"$FAKE_LOG"
run review code --topic effort --force --effort xhigh >/dev/null 2>&1 || true
check "…and --effort forwards another level" "$(grep -q 'effort xhigh' "$FAKE_LOG" && echo 0 || echo 1)"

# ==================================================================================================
banner "the repo-wide run marker"
mkdir -p "$REPO/.grok-review"
echo "$$ $(awk '{print $22}' /proc/$$/stat) code 'other' now" >"$REPO/.grok-review/.running"
good_brief "$REPO/.grok-review/feat-x/security-review-prompt.md"
err="$(run review security 2>&1 >/dev/null)"; rc=$?
check "a live marker makes a second run refuse" "$(died $rc)"
check "…naming --parallel as the override" "$(grep -q 'parallel' <<<"$err" && echo 0 || echo 1)"
err="$(FAKE_MODE=ok run review security --parallel 2>&1 >/dev/null)"; rc=$?
check "--parallel runs anyway" "$(lived $rc)"
check "…and says it doubles the burn" "$(grep -qi 'doubles the burn' <<<"$err" && echo 0 || echo 1)"
check "…and leaves the other run's marker alone" "$([ -f "$REPO/.grok-review/.running" ] && echo 0 || echo 1)"

echo "999999 12345 code 'gone' then" >"$REPO/.grok-review/.running"
good_brief "$REPO/.grok-review/feat-x/architecture-review-prompt.md"
err="$(FAKE_MODE=ok run review architecture 2>&1 >/dev/null)"; rc=$?
check "a stale marker is cleared with a note" "$(lived $rc)"
check "…saying so" "$(grep -q 'stale run marker' <<<"$err" && echo 0 || echo 1)"
check "the marker is released on exit" "$([ ! -f "$REPO/.grok-review/.running" ] && echo 0 || echo 1)"

# ==================================================================================================
banner "post-run contract gates"
gate_case() { # <mode> <topic> <description> <expected-ledger-outcome>
  local mode="$1" topic="$2" desc="$3" want="$4" p rc
  p="$REPO/.grok-review/$topic/code-review-prompt.md"
  mkdir -p "$(dirname "$p")"
  good_brief "$p"
  rc=$(FAKE_MODE="$mode" run review code --topic "$topic" >/dev/null 2>&1; echo $?)
  check "$desc" "$(died $rc)"
  check "…nothing is promoted at the review path" "$([ ! -f "$REPO/.grok-review/$topic/code-review.md" ] && echo 0 || echo 1)"
  if [ -n "$want" ]; then
    check "…and the attempt is in the ledger" "$(awk -F'\t' -v t="$topic" '$2==t{n++} END{exit !(n>=1)}' "$REPO/.grok-review/usage.log" && echo 0 || echo 1)"
  fi
}
gate_case short      g-short   "a response too short to be a review is refused"      1
gate_case nosentinel g-nosent  "a response with no end-of-review sentinel is refused" 1
gate_case noclaims   g-noclaim "a response with no claim table is refused"            1
gate_case badstop    g-badstop "a response that stopped early is refused"             1
gate_case notext     g-notext  "a result with no text is refused"                     1
gate_case badjson    g-badjson "a result that is not JSON is refused"                 1
gate_case exit7      g-exit7   "a non-zero grok exit is refused"                      1
gate_case unenforced g-unenf   "a run that reported no enforcement is refused"        1

p="$REPO/.grok-review/g-deny/code-review-prompt.md"; mkdir -p "$(dirname "$p")"; good_brief "$p"
err="$(FAKE_MODE=denymount run review code --topic g-deny 2>&1 >/dev/null)"
check "the bwrap read-deny failure names the version fix" "$(grep -q 'GROK_BIN' <<<"$err" && echo 0 || echo 1)"
check "…and says it is not Docker" "$(grep -qi 'NOT Docker' <<<"$err" && echo 0 || echo 1)"

p="$REPO/.grok-review/g-tree/code-review-prompt.md"; mkdir -p "$(dirname "$p")"; good_brief "$p"
err="$(FAKE_MODE=treechange run review code --topic g-tree 2>&1 >/dev/null)"; rc=$?
check "a tree changed under the reviewer is refused" "$(died $rc)"
check "…the review itself is kept for hand promotion" "$(ls "$REPO/.grok-review/g-tree/"*.partial.* >/dev/null 2>&1 && echo 0 || echo 1)"
check "…but not at the review path" "$([ ! -f "$REPO/.grok-review/g-tree/code-review.md" ] && echo 0 || echo 1)"
check "…and it names the rev-parse that repairs the next round" "$(grep -q 'rev-parse HEAD' <<<"$err" && echo 0 || echo 1)"
rm -f "$REPO/injected.txt"

p="$REPO/.grok-review/g-timeout/code-review-prompt.md"; mkdir -p "$(dirname "$p")"; good_brief "$p"
rc=$(GROK_REVIEW_TIMEOUT=1 FAKE_MODE=hang run review code --topic g-timeout >/dev/null 2>&1; echo $?)
check "a timeout is refused" "$(died $rc)"
check "…and recorded as an attempt" "$(awk -F'\t' '$6=="timeout"{n++} END{exit !(n>=1)}' "$REPO/.grok-review/usage.log" && echo 0 || echo 1)"

# ==================================================================================================
banner "status, usage, cancel, assert-clean"
out="$(run status 2>&1)"
check "status reports no running review" "$(grep -q 'no review is running' <<<"$out" && echo 0 || echo 1)"
check "status names the last promoted review" "$(grep -q 'last promoted review' <<<"$out" && echo 0 || echo 1)"
out="$(run usage 2>&1)"
check "usage prints the ledger" "$(grep -q 'per-lens totals' <<<"$out" && echo 0 || echo 1)"
check "usage explains the token columns" "$(grep -q 'UNCACHED' <<<"$out" && echo 0 || echo 1)"
out="$(run usage --topic feat-x 2>&1)"
check "usage --topic filters" "$(! grep -q 'g-short' <<<"$out" && echo 0 || echo 1)"
rc=$(run cancel >/dev/null 2>&1; echo $?)
check "cancel with nothing running aborts" "$(died $rc)"

# A real cancel: launch a run whose fake grok hangs, wait for it to claim the marker, TERM it, and
# check the harness recorded the attempt and released the marker rather than leaving one behind.
mkdir -p "$REPO/.grok-review/cancelme"
good_brief "$REPO/.grok-review/cancelme/code-review-prompt.md"
( GROK_REVIEW_TIMEOUT=60 FAKE_MODE=hang run review code --topic cancelme >/dev/null 2>&1 ) &
launched=$!
for _ in $(seq 40); do [ -f "$REPO/.grok-review/.running" ] && break; sleep 0.25; done
check "a live run claims the repo-wide marker" "$([ -f "$REPO/.grok-review/.running" ] && echo 0 || echo 1)"
out="$(run status 2>&1)"
check "status reports it as RUNNING" "$(grep -q 'RUNNING' <<<"$out" && echo 0 || echo 1)"
out="$(run cancel 2>&1)"; rc=$?
wait "$launched" 2>/dev/null
check "cancel succeeds" "$(lived $rc)"
check "…and says it signalled the run" "$(grep -q 'sent TERM' <<<"$out" && echo 0 || echo 1)"
check "…the marker is released" "$([ ! -f "$REPO/.grok-review/.running" ] && echo 0 || echo 1)"
check "…the attempt is recorded as cancelled" "$(awk -F'\t' '$6=="cancelled"{n++} END{exit !(n>=1)}' "$REPO/.grok-review/usage.log" && echo 0 || echo 1)"
check "…and nothing was promoted" "$([ ! -f "$REPO/.grok-review/cancelme/code-review.md" ] && echo 0 || echo 1)"

rc=$(run assert-clean >/dev/null 2>&1; echo $?)
check "assert-clean passes on a clean index" "$(lived $rc)"
mkdir -p "$REPO/.grok-review/x" && echo hi >"$REPO/.grok-review/x/note.md"
git -C "$REPO" add -f .grok-review/x/note.md
rc=$(run assert-clean >/dev/null 2>&1; echo $?)
check "assert-clean refuses a staged .grok-review file" "$(died $rc)"
git -C "$REPO" reset -q

# ==================================================================================================
banner "a repo under /tmp"
TMPROOT="$(mktemp -d /tmp/grok-review-tmptest.XXXXXX)"
git -C "$TMPROOT" init -q -b main
git -C "$TMPROOT" config user.email t@t.test; git -C "$TMPROOT" config user.name Test
echo a >"$TMPROOT/a.txt"; git -C "$TMPROOT" add -A; git -C "$TMPROOT" commit -qm base
git -C "$TMPROOT" checkout -q -b feat; echo b >>"$TMPROOT/a.txt"; git -C "$TMPROOT" commit -qam b
mkdir -p "$TMPROOT/.grok" "$TMPROOT/.grok-review/feat"
printf '[profiles.grok-review]\nextends = "read-only"\ndeny = ["**/*.pem"]\n' >"$TMPROOT/.grok/sandbox.toml"
good_brief "$TMPROOT/.grok-review/feat/code-review-prompt.md"
rc=$( ( cd "$TMPROOT" && bash "$SCRIPT" review code ) >/dev/null 2>&1; echo $?)
check "a repo under /tmp is refused (read-only still permits writes there)" "$(died $rc)"

# ==================================================================================================
banner "hardened sandbox profile, idempotent --force, and expired auth warning"
check "rendered profile denies host ~/.ssh" "$(have "$REPO/.grok/sandbox.toml" '"~/.ssh"' && echo 0 || echo 1)"
check "rendered profile denies depth-2 .vault_pass" "$(have "$REPO/.grok/sandbox.toml" '"*/*/.vault_pass"' && echo 0 || echo 1)"
check "rendered profile avoids bare **/ globs that hit 2M-entry bwrap ceiling" "$(! grep -q '\*\*/' "$REPO/.grok/sandbox.toml" && echo 0 || echo 1)"
run setup --no-probe --force >/dev/null 2>&1
run setup --no-probe --force >/dev/null 2>&1
check "setup --force does not duplicate the comment header" \
  "$([ "$(grep -c '^# Sandbox profile for the grok review harness' "$REPO/.grok/sandbox.toml")" = 1 ] && echo 0 || echo 1)"
printf '{"https://auth.x.ai::u1":{"expires_at":1000,"secret":"DO-NOT-PRINT-SECRET"}}\n' >"$HOME/.grok/auth.json"
exp_out="$(run setup --no-probe 2>&1)"
check "setup warns when auth.json token is expired" "$(grep -q 'WARNING.*expired' <<<"$exp_out" && echo 0 || echo 1)"
check "setup never echoes auth.json contents" "$(! grep -q 'DO-NOT-PRINT-SECRET' <<<"$exp_out" && echo 0 || echo 1)"
printf '{"fake":true}\n' >"$HOME/.grok/auth.json"
git -C "$REPO" checkout -q -- .grok/sandbox.toml 2>/dev/null || git -C "$REPO" commit -qam "refresh profile"

# ==================================================================================================
banner "glued multi-turn headings, 1-turn --resume salvage, and 2-way reply"
p="$REPO/.grok-review/glued/code-review-prompt.md"; mkdir -p "$(dirname "$p")"; good_brief "$p"
rc=$(FAKE_MODERN_FLAGS=1 FAKE_MODE=glued run review code --topic glued >/dev/null 2>&1; echo $?)
check "glued multi-turn JSON headings and sentinel are normalized and promoted" "$(lived $rc)"
check "…inline backtick ## inside prose is left untouched" "$(have "$REPO/.grok-review/glued/code-review.md" '`foo## not-a-heading`' && echo 0 || echo 1)"
check "…sessionId is recorded in .session" "$([ "$(cat "$REPO/.grok-review/glued/code-review.session")" = "sess-glued-1" ] && echo 0 || echo 1)"
check "…modern isolation flags are forwarded when grok supports them" \
  "$(grep -q 'flag --no-memory' "$FAKE_LOG" && grep -q 'flag --no-subagents' "$FAKE_LOG" && grep -q 'flag --disable-web-search' "$FAKE_LOG" && echo 0 || echo 1)"

p="$REPO/.grok-review/salvage/code-review-prompt.md"; mkdir -p "$(dirname "$p")"; good_brief "$p"
rc=$(FAKE_MODERN_FLAGS=1 FAKE_MODE=salvage_ok run review code --topic salvage >/dev/null 2>&1; echo $?)
check "a finished review missing its claim table is salvaged in 1 --resume turn" "$(lived $rc)"
check "…the salvage turn is recorded in the ledger" "$(awk -F'\t' '$2=="salvage" && $6=="salvage"{n++} END{exit !(n==1)}' "$REPO/.grok-review/usage.log" && echo 0 || echo 1)"
check "…and the salvaged claim table is extracted" "$(have "$REPO/.grok-review/salvage/code-review.claims.md" 'BROKEN F1' && echo 0 || echo 1)"

p="$REPO/.grok-review/salvage-bad/code-review-prompt.md"; mkdir -p "$(dirname "$p")"; good_brief "$p"
rc=$(FAKE_MODERN_FLAGS=1 FAKE_MODE=salvage_bad run review code --topic salvage-bad >/dev/null 2>&1; echo $?)
check "when salvage still produces no claim table, the run still aborts" "$(died $rc)"
check "…after attempting the 1-turn salvage once" "$(awk -F'\t' '$2=="salvage-bad" && $6=="salvage"{n++} END{exit !(n==1)}' "$REPO/.grok-review/usage.log" && echo 0 || echo 1)"

reply_out="$(FAKE_MODERN_FLAGS=1 FAKE_MODE=reply_ok run reply code --topic glued --message "Explain F1 in more detail" 2>/dev/null)"; rc=$?
check "reply resumes the saved session and succeeds" "$(lived $rc)"
check "…writing code-review-reply-1.md" "$([ "$reply_out" = "$REPO/.grok-review/glued/code-review-reply-1.md" ] && [ -f "$reply_out" ] && echo 0 || echo 1)"
check "…passing --resume with the saved sessionId" "$(grep -q 'resume sess-glued-1' "$FAKE_LOG" && echo 0 || echo 1)"
check "…and recording a reply row in the ledger" "$(awk -F'\t' '$2=="glued" && $6=="reply"{n++} END{exit !(n==1)}' "$REPO/.grok-review/usage.log" && echo 0 || echo 1)"

rc=$(FAKE_MODERN_FLAGS=1 FAKE_MODE=reply_dirty run reply code --topic glued --message "Mutate tree" >/dev/null 2>&1; echo $?)
check "reply refuses when the working tree changes" "$(died $rc)"
rm -f "$REPO/reply-injected.txt"

( GROK_REVIEW_TIMEOUT=60 FAKE_MODERN_FLAGS=1 FAKE_MODE=hang run reply code --topic glued --message "Hang reply" >/dev/null 2>&1 ) &
reply_launched=$!
for _ in $(seq 40); do [ -f "$REPO/.grok-review/.running" ] && break; sleep 0.25; done
out="$(run cancel 2>&1)"; rc=$?
wait "$reply_launched" 2>/dev/null || true
check "cancel stops an in-flight reply and releases the marker" "$(lived $rc)"
check "…leaving no .running marker behind" "$([ ! -f "$REPO/.grok-review/.running" ] && echo 0 || echo 1)"

# ==================================================================================================
banner "tracked .grok/lenses, path-gated project review lenses, and remote-first detect_base"
run new-lens tracked-audit --tracked >/dev/null 2>&1
check "new-lens --tracked writes under .grok/lenses/" "$([ -f "$REPO/.grok/lenses/tracked-audit.md" ] && echo 0 || echo 1)"
out="$(run lenses 2>&1)"
check "tracked lens appears in lenses list as project" "$(grep -qE '^tracked-audit +project' <<<"$out" && echo 0 || echo 1)"
rm -rf "$REPO/.grok/lenses"

mkdir -p "$REPO/.opencode/code-review/lenses"
cat >"$REPO/.opencode/code-review/lenses/code.md" <<'EOF'
Always-on repo house rule: money is integer cents.
EOF
cat >"$REPO/.opencode/code-review/lenses/src-area.md" <<'EOF'
---
paths:
  - 'src/**'
---
Path-gated src rule: check idempotency in src.
EOF
cat >"$REPO/.opencode/code-review/lenses/billing-area.md" <<'EOF'
---
paths:
  - 'billing/**'
---
Path-gated billing rule: must not activate on src-only diffs.
EOF
cat >"$REPO/.opencode/code-review/lenses/dotfile-area.md" <<'EOF'
---
paths:
  - '.trivyignore'
  - '.github/workflows/**'
---
Dot-prefixed path rule: review workflow and scanner ignore changes.
EOF
mkdir -p "$REPO/.github/workflows"
echo "name: ci" >"$REPO/.github/workflows/ci.yml"
git -C "$REPO" add .opencode .github && git -C "$REPO" commit -qm "add project lenses"
p="$REPO/.grok-review/plens/code-review-prompt.md"; mkdir -p "$(dirname "$p")"; good_brief "$p"
FAKE_MODE=ok run review code --topic plens >/dev/null 2>&1
check "always-on project lens (no paths:) is appended" "$(have "$FAKE_MSG" 'money is integer cents' && echo 0 || echo 1)"
check "matching path-gated project lens is appended" "$(have "$FAKE_MSG" 'check idempotency in src' && echo 0 || echo 1)"
check "dot-prefixed path-gated project lens (.github/workflows/**) is appended" "$(have "$FAKE_MSG" 'review workflow and scanner ignore changes' && echo 0 || echo 1)"
check "non-matching path-gated project lens is omitted" "$(! have "$FAKE_MSG" 'must not activate on src-only diffs' && echo 0 || echo 1)"

p="$REPO/.grok-review/plens-off/code-review-prompt.md"; mkdir -p "$(dirname "$p")"; good_brief "$p"
FAKE_MODE=ok run review code --topic plens-off --no-project-lenses >/dev/null 2>&1
check "--no-project-lenses skips project review lenses" "$(! have "$FAKE_MSG" 'money is integer cents' && echo 0 || echo 1)"

# Remote-first detect_base: advance origin/main past local main so only a 2-line delta remains.
BARE="$TMP/origin.git"
git init -q --bare "$BARE"
git -C "$REPO" remote add origin "$BARE"
git -C "$REPO" push -q origin feat-x:main
printf 'post-origin-1\npost-origin-2\n' >>"$REPO/src/a.txt"
git -C "$REPO" commit -qam "after origin/main"
p="$REPO/.grok-review/remote-base/code-review-prompt.md"; mkdir -p "$(dirname "$p")"; good_brief "$p"
FAKE_MODE=ok run review code --topic remote-base >/dev/null 2>&1
check "detect_base prefers origin/main over stale local main" "$(have "$FAKE_MSG" 'git diff origin/main...HEAD' && echo 0 || echo 1)"

# ==================================================================================================
echo
echo "passed $PASS, failed $FAIL"
[ "$FAIL" -eq 0 ]
