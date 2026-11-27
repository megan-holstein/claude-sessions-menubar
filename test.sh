#!/bin/bash
# claude-sessions-menubar :: regression test
#
# Self-contained: points CLAUDE_AGENT_STATUS_DIR at a throwaway temp dir,
# pipes synthetic Claude Code hook payloads through ./hook.sh, and asserts
# the resulting status record with jq after each step. Never touches
# ~/.claude/agent-status or a real session. Safe to run anytime.
#
# Usage: ./test.sh

set -u

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
HOOK="$SCRIPT_DIR/hook.sh"

PASS_COUNT=0
FAIL_COUNT=0

pass() {
  PASS_COUNT=$((PASS_COUNT + 1))
  printf 'PASS: %s\n' "$1"
}

fail() {
  FAIL_COUNT=$((FAIL_COUNT + 1))
  printf 'FAIL: %s\n' "$1"
  shift
  for line in "$@"; do
    printf '      %s\n' "$line"
  done
}

assert_eq() {
  # assert_eq <description> <actual> <expected>
  if [ "$2" = "$3" ]; then
    pass "$1"
  else
    fail "$1" "expected [$3] got [$2]"
  fi
}

check_bash_syntax() {
  local desc="$1" file="$2" out
  out="$(bash -n "$file" 2>&1)"
  if [ $? -eq 0 ]; then
    pass "$desc"
  else
    fail "$desc" "$out"
  fi
}

check_py_compile() {
  local desc="$1" file="$2" out
  out="$(python3 -m py_compile "$file" 2>&1)"
  if [ $? -eq 0 ]; then
    pass "$desc"
  else
    fail "$desc" "$out"
  fi
}

# ============================================================================
# Static checks
# ============================================================================
check_bash_syntax "bash -n hook.sh" "$SCRIPT_DIR/hook.sh"
check_bash_syntax "bash -n hook-impl.sh" "$SCRIPT_DIR/hook-impl.sh"
PLUGIN="$SCRIPT_DIR/plugins/claude-sessions.5s.py"
check_py_compile "python3 -m py_compile plugins/claude-sessions.5s.py" "$PLUGIN"

# ============================================================================
# Hook state-machine scenario
# ============================================================================
TMP_STATUS_DIR="$(mktemp -d)"
BROKEN_DIR=""
cleanup() {
  rm -rf "$TMP_STATUS_DIR" 2>/dev/null
  [ -n "$BROKEN_DIR" ] && rm -rf "$BROKEN_DIR" 2>/dev/null
}
trap cleanup EXIT

export CLAUDE_AGENT_STATUS_DIR="$TMP_STATUS_DIR"

# Stub the SwiftBar refresh push: each push appends a line to REFRESH_LOG, and
# the real SwiftBar is never asked to refresh by a test.
REFRESH_LOG="$TMP_STATUS_DIR/refresh.log"
REFRESH_STUB="$TMP_STATUS_DIR/refresh-stub.sh"
printf '#!/bin/bash\necho refresh >> "%s"\n' "$REFRESH_LOG" > "$REFRESH_STUB"
chmod +x "$REFRESH_STUB"
export CLAUDE_AGENT_STATUS_REFRESH_CMD="$REFRESH_STUB"
refreshes() { [ -f "$REFRESH_LOG" ] && wc -l < "$REFRESH_LOG" | tr -d ' ' || echo 0; }

SID="11111111-1111-1111-1111-111111111111"
CWD="/tmp/claude-sessions-menubar-test-proj"
REC="$TMP_STATUS_DIR/$SID.json"

send() {
  # send <json-payload> -- pipes it through hook.sh, returns hook.sh's exit code
  printf '%s' "$1" | "$HOOK"
  return $?
}

field() {
  # field <jq filter> -- reads the current record
  jq -r "$1" "$REC" 2>/dev/null
}

# ---- SessionStart -> idle --------------------------------------------------
send '{"session_id":"'"$SID"'","hook_event_name":"SessionStart","cwd":"'"$CWD"'"}'
rc=$?
assert_eq "hook.sh always exits 0 (normal payload)" "$rc" "0"
assert_eq "SessionStart -> state idle" "$(field .state)" "idle"
assert_eq "SessionStart -> main idle" "$(field .main)" "idle"

# ---- UserPromptSubmit -> working -------------------------------------------
send '{"session_id":"'"$SID"'","hook_event_name":"UserPromptSubmit","cwd":"'"$CWD"'"}'
assert_eq "UserPromptSubmit -> state working" "$(field .state)" "working"
assert_eq "UserPromptSubmit -> main working" "$(field .main)" "working"

# ---- refresh push: on a visible change only --------------------------------
n0="$(refreshes)"
send '{"session_id":"'"$SID"'","hook_event_name":"PreToolUse","tool_name":"Bash","cwd":"'"$CWD"'"}'
assert_eq "PreToolUse while working -> no refresh pushed" "$(refreshes)" "$n0"
send '{"session_id":"'"$SID"'","hook_event_name":"Stop","cwd":"'"$CWD"'"}'
assert_eq "Stop -> one refresh pushed" "$(refreshes)" "$((n0 + 1))"
send '{"session_id":"'"$SID"'","hook_event_name":"UserPromptSubmit","cwd":"'"$CWD"'"}'
assert_eq "UserPromptSubmit after Stop -> one more refresh pushed" "$(refreshes)" "$((n0 + 2))"

# ---- SubagentStart -> subagents --------------------------------------------
send '{"session_id":"'"$SID"'","hook_event_name":"SubagentStart","agent_id":"agentA","agent_type":"general-purpose","cwd":"'"$CWD"'"}'
assert_eq "SubagentStart -> state subagents" "$(field .state)" "subagents"
assert_eq "SubagentStart -> main left alone (still working)" "$(field .main)" "working"
assert_eq "SubagentStart -> subagents count 1" "$(field .subagents)" "1"
assert_eq "SubagentStart -> agentA recorded with its type" "$(field '.agents.agentA.type')" "general-purpose"

# ---- Stop with a live agent -> state subagents / main done ----------------
send '{"session_id":"'"$SID"'","hook_event_name":"Stop","cwd":"'"$CWD"'"}'
assert_eq "Stop w/ live agent -> state stays subagents" "$(field .state)" "subagents"
assert_eq "Stop w/ live agent -> main becomes done" "$(field .main)" "done"

# ---- PreToolUse with agent_id for an unseen agent --------------------------
# self-heals the agent into `agents`, but must not touch cwd/project.
send '{"session_id":"'"$SID"'","hook_event_name":"PreToolUse","agent_id":"agentB","agent_type":"code-reviewer","tool_name":"Bash","cwd":"/tmp/should-not-apply"}'
assert_eq "PreToolUse unseen agent -> self-healed into agents" "$(field '.agents.agentB.type')" "code-reviewer"
assert_eq "PreToolUse unseen agent -> subagents count 2" "$(field .subagents)" "2"
assert_eq "PreToolUse unseen agent -> cwd NOT overwritten by subagent cwd" "$(field .cwd)" "$CWD"
assert_eq "PreToolUse unseen agent -> project NOT overwritten" "$(field .project)" "$(basename "$CWD")"

# ---- SubagentStop with an unknown id -> no change --------------------------
send '{"session_id":"'"$SID"'","hook_event_name":"SubagentStop","agent_id":"unknown-agent-id","cwd":"'"$CWD"'"}'
assert_eq "SubagentStop unknown id -> subagents count unchanged" "$(field .subagents)" "2"
assert_eq "SubagentStop unknown id -> agentA still present" "$(field '.agents | has("agentA")')" "true"
assert_eq "SubagentStop unknown id -> agentB still present" "$(field '.agents | has("agentB")')" "true"

# ---- SubagentStop for known ids -> removes them ----------------------------
send '{"session_id":"'"$SID"'","hook_event_name":"SubagentStop","agent_id":"agentA","cwd":"'"$CWD"'"}'
assert_eq "SubagentStop known id (agentA) -> removed" "$(field '.agents | has("agentA")')" "false"
assert_eq "SubagentStop known id (agentA) -> subagents count 1" "$(field .subagents)" "1"
assert_eq "SubagentStop known id (agentA) -> state still subagents (agentB live)" "$(field .state)" "subagents"

# last live agent goes, main is already "done" -> state should become done
send '{"session_id":"'"$SID"'","hook_event_name":"SubagentStop","agent_id":"agentB","cwd":"'"$CWD"'"}'
assert_eq "SubagentStop last agent (agentB) -> subagents count 0" "$(field .subagents)" "0"
assert_eq "SubagentStop last agent, main==done -> state becomes done" "$(field .state)" "done"

# ---- SubagentStop with no agent_id -> removes the oldest -------------------
send '{"session_id":"'"$SID"'","hook_event_name":"SubagentStart","agent_id":"agentC","agent_type":"typeC","cwd":"'"$CWD"'"}'
sleep 1.1
send '{"session_id":"'"$SID"'","hook_event_name":"SubagentStart","agent_id":"agentD","agent_type":"typeD","cwd":"'"$CWD"'"}'
assert_eq "setup: two agents live before oldest-removal test" "$(field .subagents)" "2"
send '{"session_id":"'"$SID"'","hook_event_name":"SubagentStop","cwd":"'"$CWD"'"}'
assert_eq "SubagentStop no agent_id -> removes the oldest (agentC)" "$(field '.agents | has("agentC")')" "false"
assert_eq "SubagentStop no agent_id -> keeps the newer one (agentD)" "$(field '.agents | has("agentD")')" "true"
assert_eq "SubagentStop no agent_id -> subagents count 1" "$(field .subagents)" "1"

# ---- Notification permission_prompt -> needs_input -------------------------
MSG="Claude needs your permission to run: rm -rf /"
send '{"session_id":"'"$SID"'","hook_event_name":"Notification","notification_type":"permission_prompt","message":"'"$MSG"'","cwd":"'"$CWD"'"}'
assert_eq "Notification permission_prompt -> state needs_input" "$(field .state)" "needs_input"
assert_eq "Notification permission_prompt -> main needs_input" "$(field .main)" "needs_input"
assert_eq "Notification permission_prompt -> message stored" "$(field .message)" "$MSG"

# ---- Notification idle_prompt -> no change ---------------------------------
send '{"session_id":"'"$SID"'","hook_event_name":"Notification","notification_type":"idle_prompt","cwd":"'"$CWD"'"}'
assert_eq "Notification idle_prompt -> state unchanged (needs_input)" "$(field .state)" "needs_input"
assert_eq "Notification idle_prompt -> main unchanged (needs_input)" "$(field .main)" "needs_input"
assert_eq "Notification idle_prompt -> earlier prompt message preserved" "$(field .message)" "$MSG"
assert_eq "Notification idle_prompt -> notification_type not overwritten" "$(field .notification_type)" "permission_prompt"

# ---- PermissionRequest -> needs_input, with no Notification -------------------
# The dangerous-rm dialog fires PermissionRequest and no Notification, so the
# session must turn red on PermissionRequest alone.
send '{"session_id":"'"$SID"'","hook_event_name":"UserPromptSubmit","cwd":"'"$CWD"'"}'
send '{"session_id":"'"$SID"'","hook_event_name":"PreToolUse","tool_name":"Bash","cwd":"'"$CWD"'"}'
assert_eq "setup: main working before PermissionRequest" "$(field .main)" "working"
send '{"session_id":"'"$SID"'","hook_event_name":"PermissionRequest","tool_name":"Bash","cwd":"'"$CWD"'"}'
assert_eq "PermissionRequest -> state needs_input" "$(field .state)" "needs_input"
assert_eq "PermissionRequest -> main needs_input" "$(field .main)" "needs_input"
assert_eq "PermissionRequest -> message names the tool" "$(field .message)" "Claude needs your permission to use Bash"
assert_eq "PermissionRequest -> notification_type permission_prompt" "$(field .notification_type)" "permission_prompt"
send '{"session_id":"'"$SID"'","hook_event_name":"PreToolUse","tool_name":"Bash","cwd":"'"$CWD"'"}'
assert_eq "PreToolUse after an answered PermissionRequest -> main working" "$(field .main)" "working"
assert_eq "PreToolUse after an answered PermissionRequest -> message cleared" "$(field 'has("message")')" "false"

# A subagent's permission dialog blocks the session too.
send '{"session_id":"'"$SID"'","hook_event_name":"PermissionRequest","agent_id":"agentP","agent_type":"general-purpose","tool_name":"Bash","cwd":"'"$CWD"'"}'
assert_eq "PermissionRequest from a subagent -> state needs_input" "$(field .state)" "needs_input"
send '{"session_id":"'"$SID"'","hook_event_name":"PreToolUse","agent_id":"agentP","agent_type":"general-purpose","tool_name":"Bash","cwd":"'"$CWD"'"}'
assert_eq "subagent resumes after its PermissionRequest -> no longer needs_input" "$(field .state)" "subagents"

# A question's own PermissionRequest keeps the question's message and type.
send '{"session_id":"'"$SID"'","hook_event_name":"PreToolUse","tool_name":"AskUserQuestion","cwd":"'"$CWD"'"}'
send '{"session_id":"'"$SID"'","hook_event_name":"PermissionRequest","tool_name":"AskUserQuestion","cwd":"'"$CWD"'"}'
assert_eq "PermissionRequest for AskUserQuestion -> still needs_input" "$(field .state)" "needs_input"
assert_eq "PermissionRequest for AskUserQuestion -> question message kept" "$(field .message)" "Claude asked you a question"
assert_eq "PermissionRequest for AskUserQuestion -> type stays ask_user_question" "$(field .notification_type)" "ask_user_question"

# ============================================================================
# Question dialogs: AskUserQuestion and ExitPlanMode fire no Notification
# ============================================================================
SID_Q="22222222-2222-2222-2222-222222222222"
REC_Q="$TMP_STATUS_DIR/$SID_Q.json"
qfield() { jq -r "$1" "$REC_Q" 2>/dev/null; }

send '{"session_id":"'"$SID_Q"'","hook_event_name":"UserPromptSubmit","cwd":"'"$CWD"'"}'
send '{"session_id":"'"$SID_Q"'","hook_event_name":"PreToolUse","tool_name":"AskUserQuestion","cwd":"'"$CWD"'"}'
rc=$?
assert_eq "AskUserQuestion PreToolUse -> hook.sh exits 0" "$rc" "0"
assert_eq "AskUserQuestion -> state needs_input" "$(qfield .state)" "needs_input"
assert_eq "AskUserQuestion -> main needs_input" "$(qfield .main)" "needs_input"
assert_eq "AskUserQuestion -> message recorded" "$(qfield .message)" "Claude asked you a question"

# a subagent tool call while the main loop is asking must not clear the question
send '{"session_id":"'"$SID_Q"'","hook_event_name":"PreToolUse","agent_id":"agentQ","agent_type":"general-purpose","tool_name":"Bash","cwd":"'"$CWD"'"}'
assert_eq "subagent PreToolUse during AskUserQuestion -> still needs_input" "$(qfield .state)" "needs_input"
assert_eq "subagent PreToolUse during AskUserQuestion -> message kept" "$(qfield .message)" "Claude asked you a question"
send '{"session_id":"'"$SID_Q"'","hook_event_name":"SubagentStop","agent_id":"agentQ","cwd":"'"$CWD"'"}'

# the next main-context tool call moves it on and clears the message
send '{"session_id":"'"$SID_Q"'","hook_event_name":"PreToolUse","tool_name":"Read","cwd":"'"$CWD"'"}'
assert_eq "next main PreToolUse after AskUserQuestion -> working" "$(qfield .state)" "working"
assert_eq "next main PreToolUse after AskUserQuestion -> message cleared" "$(qfield 'has("message")')" "false"
assert_eq "next main PreToolUse after AskUserQuestion -> notification_type cleared" "$(qfield 'has("notification_type")')" "false"

send '{"session_id":"'"$SID_Q"'","hook_event_name":"PreToolUse","tool_name":"ExitPlanMode","cwd":"'"$CWD"'"}'
assert_eq "ExitPlanMode -> state needs_input" "$(qfield .state)" "needs_input"
assert_eq "ExitPlanMode -> message recorded" "$(qfield .message)" "Claude is waiting for you to approve a plan"
send '{"session_id":"'"$SID_Q"'","hook_event_name":"Stop","cwd":"'"$CWD"'"}'
assert_eq "Stop after ExitPlanMode -> main done" "$(qfield .main)" "done"
assert_eq "Stop after ExitPlanMode -> message cleared" "$(qfield 'has("message")')" "false"

send '{"session_id":"'"$SID_Q"'","hook_event_name":"PreToolUse","tool_name":"AskUserQuestion","cwd":"'"$CWD"'"}'
send '{"session_id":"'"$SID_Q"'","hook_event_name":"UserPromptSubmit","cwd":"'"$CWD"'"}'
assert_eq "UserPromptSubmit after AskUserQuestion -> working" "$(qfield .state)" "working"

# a subagent's own AskUserQuestion is not the main loop asking
send '{"session_id":"'"$SID_Q"'","hook_event_name":"PreToolUse","agent_id":"agentR","agent_type":"general-purpose","tool_name":"AskUserQuestion","cwd":"'"$CWD"'"}'
assert_eq "subagent AskUserQuestion -> main not moved to needs_input" "$(qfield .main)" "working"

# ============================================================================
# Plugin: classify() maps a record (plus background-task count) to a mark
# ============================================================================
PY_OUT="$(python3 - "$PLUGIN" <<'PYEOF'
import importlib.util, subprocess, sys

spec = importlib.util.spec_from_file_location("claude_sessions_plugin", sys.argv[1])
plugin = importlib.util.module_from_spec(spec)
spec.loader.exec_module(plugin)

def rec(main, subs=0, state=None):
    return {"state": state or main, "main": main, "subagents": subs, "agents": {}}

cases = [
    ("needs_input",                       rec("needs_input"),          0, ("needs_you", "🔴", "needs your answer")),
    ("needs_input with subagents and bg", rec("needs_input", 2),       3, ("needs_you", "🔴", "needs your answer")),
    ("done, nothing live",                rec("done"),                 0, ("done", "🟢", "finished")),
    ("working",                           rec("working"),              0, ("busy", "⏳", "working")),
    ("working, 1 subagent",               rec("working", 1),           0, ("busy", "⏳", "working · 1 subagent")),
    ("working, 3 subagents",              rec("working", 3),           0, ("busy", "⏳", "working · 3 subagents")),
    ("working ignores background tasks",  rec("working"),              4, ("busy", "⏳", "working")),
    ("working + subagents ignores bg",    rec("working", 2),           4, ("busy", "⏳", "working · 2 subagents")),
    ("done, 1 subagent",                  rec("done", 1, "subagents"), 0, ("busy", "⏳", "waiting on 1 subagent")),
    ("done, 2 subagents",                 rec("done", 2, "subagents"), 0, ("busy", "⏳", "waiting on 2 subagents")),
    ("done, 1 background task",           rec("done"),                 1, ("busy", "⏳", "waiting on 1 background task")),
    ("done, 3 background tasks",          rec("done"),                 3, ("busy", "⏳", "waiting on 3 background tasks")),
    ("done, subagents and bg",            rec("done", 1, "subagents"), 2, ("busy", "⏳", "waiting on 1 subagent, 2 background tasks")),
    ("idle, nothing live",                rec("idle"),                 0, ("new", "⚪", "new, nothing asked yet")),
    ("idle, 1 background task",           rec("idle"),                 1, ("busy", "⏳", "waiting on 1 background task")),
    ("idle, 1 subagent",                  rec("idle", 1, "subagents"), 0, ("busy", "⏳", "waiting on 1 subagent")),
]

# a subagent stopped by hand fires no SubagentStop: silent past QUIET_AFTER with
# no shell running, it no longer counts; with a shell running, it still does
bad = 0
NOW = 1_000_000.0
def with_agents(main, *seen_ago):
    r = rec(main, len(seen_ago), "subagents")
    r["agents"] = {"a%d" % i: {"type": "general-purpose", "since": NOW - 9999, "seen": NOW - ago}
                   for i, ago in enumerate(seen_ago)}
    return r
for name, r, bg, want in [
    ("done, stale subagent, no shell",       with_agents("done", 3600 - 60), 0, ("done", "🟢", "finished")),
    ("done, stale subagent, shell running",  with_agents("done", 3600 - 60), 1, ("busy", "⏳", "waiting on 1 subagent, 1 background task")),
    ("done, one fresh one stale subagent",   with_agents("done", 30, 3000),  0, ("busy", "⏳", "waiting on 1 subagent")),
    ("working, stale subagent, no shell",    with_agents("working", 3000),   0, ("busy", "⏳", "working")),
]:
    got = plugin.classify(r, bg, now=NOW)
    if got == want:
        print("PASS: classify: %s" % name)
    else:
        bad += 1
        print("FAIL: classify: %s" % name)
        print("      expected %r got %r" % (want, got))
for name, r, bg, want in cases:
    got = plugin.classify(r, bg)
    if got == want:
        print("PASS: classify: %s" % name)
    else:
        bad += 1
        print("FAIL: classify: %s" % name)
        print("      expected %r got %r" % (want, got))

# stuck: a busy session silent past SILENT_AFTER with no shell child alive
def silent_rec(main, mins, subs=0, key="updated_at"):
    r = rec(main, subs, "subagents" if subs else None)
    r[key] = NOW - mins * 60
    return r
for name, r, bg, kw, want in [
    ("working, silent 61m, no shell",     silent_rec("working", 61),          0, {}, ("stuck", "🟡", "working, silent 1h01m")),
    ("working, silent 61m, shell alive",  silent_rec("working", 61),          1, {}, ("busy", "⏳", "working")),
    ("working, silent 59m",               silent_rec("working", 59),          0, {}, ("busy", "⏳", "working")),
    ("working, silent exactly 1h",        silent_rec("working", 60),          0, {}, ("stuck", "🟡", "working, silent 1h00m")),
    ("working, silent, state_since only", silent_rec("working", 125, key="state_since"), 0, {}, ("stuck", "🟡", "working, silent 2h05m")),
    ("working, no timestamps",            rec("working"),                     0, {}, ("busy", "⏳", "working")),
    ("working + subagent, silent 61m",    silent_rec("working", 61, 1),       0, {}, ("stuck", "🟡", "working · 1 subagent, silent 1h01m")),
    ("done, 1 subagent, silent 61m",      silent_rec("done", 61, 1),          0, {}, ("stuck", "🟡", "waiting on 1 subagent, silent 1h01m")),
    ("done, 1 subagent, silent 59m",      silent_rec("done", 59, 1),          0, {}, ("busy", "⏳", "waiting on 1 subagent")),
    ("done, 1 bg task, silent 3h",        silent_rec("done", 180),            1, {}, ("busy", "⏳", "waiting on 1 background task")),
    ("done, subagent + bg, silent 3h",    silent_rec("done", 180, 1),         1, {}, ("busy", "⏳", "waiting on 1 subagent, 1 background task")),
    ("done, 1 scheduled, silent 3h",      silent_rec("done", 180),            0, {"scheduled": 1}, ("busy", "⏳", "waiting on 1 scheduled wakeup")),
    ("done, subagent + scheduled, silent 3h", silent_rec("done", 180, 1),     0, {"scheduled": 1}, ("busy", "⏳", "waiting on 1 subagent, 1 scheduled wakeup")),
    ("done, nothing live, silent 3h",     silent_rec("done", 180),            0, {}, ("done", "🟢", "finished")),
    ("idle, nothing live, silent 3h",     silent_rec("idle", 180),            0, {}, ("new", "⚪", "new, nothing asked yet")),
    ("needs_input, silent 3h",            silent_rec("needs_input", 180),     0, {}, ("needs_you", "🔴", "needs your answer")),
]:
    got = plugin.classify(r, bg, now=NOW, **kw)
    if got == want:
        print("PASS: classify: %s" % name)
    else:
        bad += 1
        print("FAIL: classify: %s" % name)
        print("      expected %r got %r" % (want, got))

# a finished session whose last reply is the wait line, with nothing live
WAITING_TEXT = "said it's waiting, nothing is running"
for name, r, bg, kw, want in [
    ("done, says waiting, nothing live", rec("done"),                 0, {},                ("stuck", "🟡", WAITING_TEXT)),
    ("done, says waiting, 1 bg task",    rec("done"),                 1, {},                ("busy", "⏳", "waiting on 1 background task")),
    ("done, says waiting, 1 subagent",   rec("done", 1, "subagents"), 0, {},                ("busy", "⏳", "waiting on 1 subagent")),
    ("done, says waiting, 1 scheduled",  rec("done"),                 0, {"scheduled": 1},  ("busy", "⏳", "waiting on 1 scheduled wakeup")),
    ("done, 2 scheduled",                rec("done"),                 0, {"scheduled": 2},  ("busy", "⏳", "waiting on 2 scheduled wakeups")),
    ("done, subagent, bg and scheduled", rec("done", 2, "subagents"), 3, {"scheduled": 1},  ("busy", "⏳", "waiting on 2 subagents, 3 background tasks, 1 scheduled wakeup")),
    ("idle, says waiting",               rec("idle"),                 0, {},                ("new", "⚪", "new, nothing asked yet")),
    ("working, says waiting",            rec("working"),              0, {},                ("busy", "⏳", "working")),
    ("working ignores scheduled",        rec("working"),              0, {"scheduled": 2},  ("busy", "⏳", "working")),
]:
    got = plugin.classify(r, bg, says_waiting=True, **kw)
    if got == want:
        print("PASS: classify: %s" % name)
    else:
        bad += 1
        print("FAIL: classify: %s" % name)
        print("      expected %r got %r" % (want, got))

# says_waiting reads the last main-loop reply from the transcript
import json, os, tempfile
home = tempfile.mkdtemp()
os.makedirs(os.path.join(home, ".claude", "projects", "-p"))
real_home = plugin.HOME
plugin.HOME = home
def entry(text=None, tool=False, side=False):
    content = []
    if text is not None:
        content.append({"type": "text", "text": text})
    if tool:
        content.append({"type": "tool_use", "name": "Bash", "input": {}})
    return {"type": "assistant", "isSidechain": side, "message": {"content": content}}
try:
    for name, lines, want in [
        ("reply ends with the wait line",    [entry("Waiting on #954.\n\n🔄 Waiting")],                     True),
        ("reply is the wait line alone",     [entry("🔄 Waiting\n")],                                      True),
        ("reply is a finished report",       [entry("🔄 Waiting"), entry("Merged.\n\n✅ Done")],           False),
        ("wait line mid-reply only",         [entry("🔄 Waiting was wrong; it's done.")],                  False),
        ("tool-only entry after the reply",  [entry("🔄 Waiting"), entry(tool=True)],                       True),
        ("sidechain entry ignored",          [entry("Done."), entry("🔄 Waiting", side=True)],              False),
        ("no transcript",                    None,                                                          False),
    ]:
        sid = "s-" + name.replace(" ", "-")
        if lines is not None:
            with open(os.path.join(home, ".claude", "projects", "-p", sid + ".jsonl"), "w") as fh:
                for l in lines:
                    fh.write(json.dumps(l, ensure_ascii=False, separators=(",", ":")) + "\n")
                fh.write("not json\n")
        got = plugin.says_waiting(sid)
        if got == want:
            print("PASS: says_waiting: %s" % name)
        else:
            bad += 1
            print("FAIL: says_waiting: %s" % name)
            print("      expected %r got %r" % (want, got))
finally:
    plugin.HOME = real_home

# scheduled_count reads pending wakeups and cron jobs from the transcript
import datetime
SNOW = 1_800_000_000.0
def iso(t):
    return datetime.datetime.fromtimestamp(t, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")
def tool_use(name, inp, tid, t, kind="assistant"):
    return {"type": kind, "timestamp": iso(t),
            "message": {"content": [{"type": "tool_use", "id": tid, "name": name, "input": inp}]}}
def create(job, tid, t, fire_in, recurring=False):
    return [tool_use("CronCreate", {"cron": "* * * * *", "prompt": "x", "recurring": recurring}, tid, t),
            {"type": "user", "timestamp": iso(t),
             "message": {"content": [{"type": "tool_result", "tool_use_id": tid, "content": "Scheduled task " + job}]},
             "toolUseResult": {"id": job, "humanSchedule": "* * * * *", "recurring": recurring,
                               "durable": False, "nextFireAt": int((t + fire_in) * 1000)}}]
def delete(job, tid, t):
    return [tool_use("CronDelete", {"id": job}, tid, t),
            {"type": "user", "timestamp": iso(t),
             "message": {"content": [{"type": "tool_result", "tool_use_id": tid, "content": "Deleted " + job}]},
             "toolUseResult": {"id": job}}]
def wake(delay, t, stop=False):
    return [tool_use("ScheduleWakeup", {"stop": True} if stop else
                     {"delaySeconds": delay, "prompt": "x", "reason": "y"}, "w%d" % t, t)]
def blob(lines):
    return [{"type": "api-request-blob", "timestamp": iso(SNOW), "body": json.dumps(l)} for l in lines]
real_home = plugin.HOME
plugin.HOME = home
try:
    one_shot = create("aaaa1111", "t1", SNOW - 600, 1800)
    for name, lines, want in [
        ("pending one-shot cron",            one_shot,                                                   1),
        ("fired one-shot cron",              create("aaaa1111", "t1", SNOW - 3600, 3600 - 300),          0),
        ("one-shot cron inside fire slack",  create("aaaa1111", "t1", SNOW - 3600, 3600 - 60),           1),
        ("pending recurring cron",           create("bbbb2222", "t2", SNOW - 3600, 60, recurring=True),  1),
        ("recurring cron deleted",           create("bbbb2222", "t2", SNOW - 3600, 60, recurring=True)
                                             + delete("bbbb2222", "t3", SNOW - 60),                      0),
        ("one-shot cron deleted",            one_shot + delete("aaaa1111", "t3", SNOW - 60),             0),
        ("other job deleted, this one stays", one_shot + delete("cccc3333", "t3", SNOW - 60),            1),
        ("recurring cron older than 7 days", create("bbbb2222", "t2", SNOW - 8 * 86400, 60, recurring=True), 0),
        ("two cron jobs",                    one_shot + create("bbbb2222", "t2", SNOW - 60, 60, recurring=True), 2),
        ("pending ScheduleWakeup",           wake(1200, SNOW - 600),                                     1),
        ("expired ScheduleWakeup",           wake(1200, SNOW - 1500),                                    0),
        ("short delay clamps up to 60 s",    wake(5, SNOW - 100),                                        1),
        ("long delay clamps down to 1 h",    wake(86400, SNOW - 4000),                                   0),
        ("last ScheduleWakeup is stop",      wake(1200, SNOW - 600) + wake(0, SNOW - 300, stop=True),    0),
        ("last ScheduleWakeup replaces old", wake(1200, SNOW - 3000) + wake(1200, SNOW - 300),           1),
        ("wakeup and cron together",         wake(1200, SNOW - 600) + one_shot,                          2),
        ("api-request-blob ignored",         one_shot + blob(one_shot + wake(1200, SNOW - 600)),         1),
        ("no scheduling at all",             [entry("hello")],                                           0),
    ]:
        sid = "c-" + name.replace(" ", "-")
        with open(os.path.join(home, ".claude", "projects", "-p", sid + ".jsonl"), "w") as fh:
            fh.write("not json but mentions CronCreate\n")
            for l in lines:
                fh.write(json.dumps(l, ensure_ascii=False, separators=(",", ":")) + "\n")
            fh.write("{\"type\":\"assistant\",\"name\":\"ScheduleWakeup\"\n")
        got = plugin.scheduled_count(sid, now=SNOW)
        if got == want:
            print("PASS: scheduled_count: %s" % name)
        else:
            bad += 1
            print("FAIL: scheduled_count: %s" % name)
            print("      expected %r got %r" % (want, got))
    # a line that straddles a chunk boundary is still read whole
    plugin.TRANSCRIPT_CHUNK = 64
    try:
        got = plugin.scheduled_count("c-pending-one-shot-cron", now=SNOW)
    finally:
        plugin.TRANSCRIPT_CHUNK = 1024 * 1024
    print(("PASS" if got == 1 else "FAIL") + ": scheduled_count: lines spanning chunk boundaries")
    bad += 0 if got == 1 else 1
    got = plugin.scheduled_count("no-such-session", now=SNOW)
    print(("PASS" if got == 0 else "FAIL") + ": scheduled_count: no transcript")
    bad += 0 if got == 0 else 1
finally:
    plugin.HOME = real_home

real_run = subprocess.run

# a failing ps must give a count of 0, never a crash
def boom(*a, **k):
    raise OSError("ps unavailable")
subprocess.run = boom
try:
    ok = plugin.background_counts() == {}
finally:
    subprocess.run = real_run
print(("PASS" if ok else "FAIL") + ": background_counts returns {} when ps fails")
bad += 0 if ok else 1

class Fake:
    stdout = (
        " 100 /bin/zsh -c source /Users/x/.claude/shell-snapshots/snapshot-zsh-1-a.sh && cmd\n"
        " 100 /bin/zsh -c source /Users/x/.claude/shell-snapshots/snapshot-zsh-1-a.sh && other\n"
        " 200 /bin/zsh -c source /Users/x/.claude/shell-snapshots/snapshot-zsh-2-b.sh && cmd\n"
        " 100 /usr/bin/python3 something-else\n"
        " garbage\n"
    )
subprocess.run = lambda *a, **k: Fake()
try:
    counts = plugin.background_counts()
finally:
    subprocess.run = real_run
ok = counts == {100: 2, 200: 1}
print(("PASS" if ok else "FAIL") + ": background_counts counts snapshot children per parent pid")
if not ok:
    print("      got %r" % (counts,))
bad += 0 if ok else 1
sys.exit(1 if bad else 0)
PYEOF
)"
PY_RC=$?
while IFS= read -r line; do
  case "$line" in
    PASS:*) PASS_COUNT=$((PASS_COUNT + 1)) ;;
    FAIL:*) FAIL_COUNT=$((FAIL_COUNT + 1)) ;;
  esac
  printf '%s\n' "$line"
done <<< "$PY_OUT"
assert_eq "plugin test script exits 0" "$PY_RC" "0"

# ============================================================================
# SessionEnd drops the record and pushes a refresh
# ============================================================================
SID_END="33333333-3333-3333-3333-333333333333"
send '{"session_id":"'"$SID_END"'","hook_event_name":"SessionStart","cwd":"'"$CWD"'"}'
n0="$(refreshes)"
send '{"session_id":"'"$SID_END"'","hook_event_name":"SessionEnd","cwd":"'"$CWD"'"}'
assert_eq "SessionEnd -> record removed" "$([ -f "$TMP_STATUS_DIR/$SID_END.json" ] && echo present || echo gone)" "gone"
assert_eq "SessionEnd -> one refresh pushed" "$(refreshes)" "$((n0 + 1))"

# ============================================================================
# Launcher safety: a broken hook-impl.sh must still exit 0
# ============================================================================
BROKEN_DIR="$(mktemp -d)"
cp "$SCRIPT_DIR/hook.sh" "$BROKEN_DIR/hook.sh"
cat > "$BROKEN_DIR/hook-impl.sh" <<'EOF'
#!/bin/bash
fi   # deliberately invalid syntax -- bash exits 2 on this
EOF
chmod +x "$BROKEN_DIR/hook.sh" "$BROKEN_DIR/hook-impl.sh"
printf '%s' '{"session_id":"'"$SID"'","hook_event_name":"SessionStart"}' | "$BROKEN_DIR/hook.sh"
rc=$?
assert_eq "broken hook-impl.sh -> launcher still exits 0" "$rc" "0"

# ============================================================================
# Summary
# ============================================================================
echo "----------------------------------------"
echo "$PASS_COUNT passed, $FAIL_COUNT failed"

if [ "$FAIL_COUNT" -gt 0 ]; then
  exit 1
fi
exit 0
