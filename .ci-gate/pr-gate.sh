#!/usr/bin/env bash
# pr-gate.sh - run in the codespace BEFORE every push / gh pr create.
# Each check is a past mistake turned into a rule (see HANDOVER.md history).
#   usage: bash pr-gate.sh [base-ref] [pr-body-file] [pr-title]
#   base-ref defaults to upstream/main (falls back to origin/main).
# Exit 0 = all pass; 1 = at least one FAIL. WARN does not fail.
set -u
EMAIL="148805811+Blacksujit@users.noreply.github.com"
BASE="${1:-}"; BODY="${2:-}"; TITLE="${3:-}"
fail=0
ok()   { printf '  PASS  %s\n' "$1"; }
bad()  { printf '  FAIL  %s\n' "$1"; fail=1; }
warn() { printf '  WARN  %s\n' "$1"; }

if [ -z "$BASE" ]; then
  if git rev-parse -q --verify upstream/main >/dev/null; then BASE=upstream/main; else BASE=origin/main; fi
fi
git fetch -q "${BASE%%/*}" 2>/dev/null || warn "could not fetch ${BASE%%/*} (offline?)"
range="$BASE..HEAD"
n=$(git rev-list --count "$range")
echo "pr-gate: $n commit(s) in $range"
[ "$n" -gt 0 ] || bad "no commits ahead of $BASE"

# 1. Identity: codespace /etc/gitconfig once set the wrong email.
[ "$(git config user.email)" = "$EMAIL" ] && ok "git user.email" || bad "git user.email is '$(git config user.email)' (want $EMAIL)"
for c in $(git rev-list "$range"); do
  s=$(git log -1 --format=%s "$c"); ae=$(git log -1 --format=%ae "$c"); msg=$(git log -1 --format=%B "$c")
  [ "$ae" = "$EMAIL" ] || bad "$c author email $ae"
  # 2. DCO sign-off matching the author (optics + kestra need it).
  echo "$msg" | grep -q "^Signed-off-by: .*<$EMAIL>" || bad "$c missing Signed-off-by <$EMAIL>"
  # 3. No AI attribution on OSS commits.
  echo "$msg" | grep -qiE 'co-authored-by: *claude|generated with \[?claude|noreply@anthropic' && bad "$c has AI attribution"
  # onnx#8646: GitHub's "Copilot Autofix" commit added an AI co-author and a double-spaced sign-off (DCO failed).
  echo "$msg" | grep -qiE '^co-authored-by:.*copilot' && bad "$c has Copilot co-author"
  echo "$msg" | grep -qE '^Signed-off-by:.*  ' && bad "$c Signed-off-by has a double space"
  # 4. Conventional Commits subject under 72 chars.
  echo "$s" | grep -qE '^(feat|fix|test|docs|refactor|perf|chore|build|ci|style|revert)(\([^)]+\))?!?: .+' || warn "$c subject not conventional: $s"
  [ ${#s} -le 72 ] || bad "$c subject ${#s} chars (>72)"
done

# 5. Branch must sit on the current base tip (#1639/#1598/#1651 went CONFLICTING).
behind=$(git rev-list --count "HEAD..$BASE")
[ "$behind" -eq 0 ] && ok "rebased on $BASE" || bad "$behind commit(s) behind $BASE - rebase (optics: rebase-only)"
git merge-tree --write-tree "$BASE" HEAD >/dev/null 2>&1 || warn "merge-tree reports conflicts with $BASE"

# 6. Nothing local-only or junk in the diff (VaultDockerE2ETest nearly got committed).
files=$(git diff --name-only "$BASE...HEAD")
echo "$files" | grep -E '(E2ETest|Scratch|\.local\.|\.env$|\.log$|/tmp/|\.orig$|\.rej$)' && bad "local-only/junk files in diff (above)"
git status --porcelain | grep -q . && warn "uncommitted/untracked files present (git status)"
git diff "$BASE...HEAD" | grep -nE '^\+.*(ghp_|gho_|github_pat_|sk-[A-Za-z0-9]{20}|BEGIN [A-Z ]*PRIVATE KEY)' && bad "possible secret in diff"
echo "  INFO  diff: $(git diff --shortstat "$BASE...HEAD")"

# 7. PR title / body.
if [ -n "$TITLE" ]; then
  [ ${#TITLE} -le 72 ] && ok "PR title length" || bad "PR title ${#TITLE} chars"
fi
if [ -n "$BODY" ] && [ -f "$BODY" ]; then
  grep -qiE '(closes|fixes|resolves) +([a-z0-9_.-]+/[a-z0-9_.-]+)?#[0-9]+' "$BODY" && ok "body links issue" || bad "body has no 'closes #N'"
  # CLAUDE.md / test_claude_md_* are repo file names (optics), not attribution.
  sed -E 's/[Cc][Ll][Aa][Uu][Dd][Ee][._][Mm][Dd]//g' "$BODY" | grep -qiE 'generated with|claude|co-authored-by|as an ai' && bad "body mentions AI/Claude"
  # Kestra flows use {{ secret('X') }}: allow {{ inside fenced code, never in prose.
  { grep -qE 'TODO|TBD|<placeholder>|XXX' "$BODY" || awk '/^[ 	]*```/{f=!f;next} !f' "$BODY" | grep -qF '{{'; } && bad "body has placeholders"
  grep -qiE 'how (it was |i )?(tested|qa)|## (testing|how)|pytest|gradlew|go test' "$BODY" && ok "body has test evidence" || bad "body lacks how-tested evidence"
fi

# 8. Java style on ADDED lines (kestra plugin-ansible#199 review rounds 1+2, Malaydewangan09):
#    no '+' string concat (use "...%s".formatted), no ';' in // comments, one-line // comments,
#    var for locals (no 'int i'/'char c'), IdUtils.create() for task ids in tests (no literals/nanoTime).
#    A '+' line that edits a removed line with the same start is pre-existing: WARN only.
if git diff --name-only "$BASE...HEAD" -- '*.java' | grep -q .; then
  PY=python3; "$PY" -c 1 2>/dev/null || PY=python
  git diff -U0 "$BASE...HEAD" -- '*.java' | "$PY" -c '
import re, sys
bad = warn = 0
file = None; removed = []; prev_comment = None
def out(kind, msg):
    global bad, warn
    print("  %s  %s" % (kind, msg))
    if kind == "FAIL": bad += 1
    else: warn += 1
for raw in sys.stdin.read().splitlines():
    if raw.startswith("+++ "):
        file = raw[6:] if raw.startswith("+++ b/") else None; prev_comment = None; continue
    if raw.startswith("@@"):
        removed = []; prev_comment = None; m = re.search(r"\+(\d+)", raw); ln = int(m.group(1)) if m else 0; continue
    if raw.startswith("-") and not raw.startswith("---"):
        removed.append(raw[1:].strip()); continue
    if not raw.startswith("+") or file is None: continue
    line = raw[1:]; s = line.strip(); cur = ln; where = "%s:%d" % (file, cur); ln += 1
    is_test = "/src/test/" in "/" + file
    if s.startswith("//"):
        if ";" in s: out("FAIL", "%s semicolon in // comment, use a comma or two sentences: %s" % (where, s[:90]))
        if prev_comment == cur - 1: out("FAIL", "%s multi-line // comment, keep it to one line" % where)
        prev_comment = cur
        continue
    prev_comment = None
    code = re.sub(r"\"(?:\\.|[^\"\\])*\"", "\"\"", line)
    if s.startswith("*") or s.startswith("/*"): continue
    if re.search(r"\"\"\s*\+|\+\s*\"\"", code) or re.match(r"\s*\+\s*\"", line):
        ops = lambda t: len(re.findall(r"\+", re.sub(r"\"(?:\\.|[^\"\\])*\"", "", t)))
        old = [r for r in removed if r[:25] == s[:25]]
        if old and ops(line) <= min(ops(r) for r in old): out("WARN", "%s edits a pre-existing concat (ok)" % where)
        else: out("FAIL", "%s string concat, use \"...%%s\".formatted(...): %s" % (where, s[:90]))
    if re.search(r"(^|[(;]\s*)(int|char|long|short|byte|float|double|boolean|String)\s+\w+\s*[=:]", s):
        out("FAIL", "%s explicit local type, use var: %s" % (where, s[:90]))
    if is_test and (re.search(r"\.id\(\s*\"", line) or "nanoTime" in line):
        out("FAIL", "%s task id literal/nanoTime in test, use IdUtils.create()" % where)
sys.exit(1 if bad else 0)
' && ok "java style on added lines" || bad "java style on added lines (above)"
fi

# Repo lint scripts (optics): #1793 went red on sonar S3776 because only ruff was run.
if [ -f scripts/sonar_lint.py ]; then
  [ -d .venv/bin ] && PATH="$PWD/.venv/bin:$PATH"
  py=$(git diff --name-only --diff-filter=d "$BASE...HEAD" -- '*.py'); tests=$(echo "$py" | grep '^tests/')
  command -v complexipy >/dev/null || bad "complexipy missing (pip install complexipy==9.0.0), sonar_lint can't check complexity"
  if [ -n "$py" ]; then
    SONAR_LINT_BASE="$BASE" python scripts/sonar_lint.py $py && ok "sonar_lint" || bad "sonar_lint"
    python scripts/check_layers.py && ok "check_layers" || bad "check_layers"
  fi
  [ -z "$tests" ] || { python scripts/check_tests.py $tests && ok "check_tests" || bad "check_tests"; }
fi

[ $fail -eq 0 ] && echo "pr-gate: ALL PASS" || echo "pr-gate: FAILED - fix before pushing"
exit $fail
