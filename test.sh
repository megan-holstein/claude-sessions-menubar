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

# ---- stopped_at: the plugin tells one turn from the next by it ------------
STOP1="$(field .stopped_at)"
assert_eq "Stop -> stopped_at recorded as a number" "$(field '.stopped_at | type')" "number"
send '{"session_id":"'"$SID"'","hook_event_name":"PreToolUse","agent_id":"agentA","agent_type":"general-purpose","tool_name":"Bash","cwd":"'"$CWD"'"}'
assert_eq "a subagent event leaves stopped_at alone" "$(field .stopped_at)" "$STOP1"
send '{"session_id":"'"$SID"'","hook_event_name":"UserPromptSubmit","cwd":"'"$CWD"'"}'
assert_eq "UserPromptSubmit leaves stopped_at alone" "$(field .stopped_at)" "$STOP1"
sleep 1
send '{"session_id":"'"$SID"'","hook_event_name":"Stop","cwd":"'"$CWD"'"}'
assert_eq "the next Stop moves stopped_at on" "$([ "$(field .stopped_at)" -gt "$STOP1" ] && echo later || echo same)" "later"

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
import importlib.util, subprocess, sys, time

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

# schedules and the other live work count as pending
for name, r, bg, kw, want in [
    ("done, 1 scheduled",                rec("done"),                 0, {"scheduled": 1},  ("busy", "⏳", "waiting on 1 scheduled wakeup")),
    ("done, 2 scheduled",                rec("done"),                 0, {"scheduled": 2},  ("busy", "⏳", "waiting on 2 scheduled wakeups")),
    ("done, subagent, bg and scheduled", rec("done", 2, "subagents"), 3, {"scheduled": 1},  ("busy", "⏳", "waiting on 2 subagents, 3 background tasks, 1 scheduled wakeup")),
    ("working ignores scheduled",        rec("working"),              0, {"scheduled": 2},  ("busy", "⏳", "working")),
]:
    got = plugin.classify(r, bg, now=NOW, **kw)
    if got == want:
        print("PASS: classify: %s" % name)
    else:
        bad += 1
        print("FAIL: classify: %s" % name)
        print("      expected %r got %r" % (want, got))

# a finished session that was waiting: the remembered state decides
import json, os, tempfile
def stopped(main, turn, subs=0):
    r = rec(main, subs, "subagents" if subs else None)
    r["stopped_at"] = turn
    return r
TURN = NOW - 900
def wstate(idle_ago=None, turn=TURN):
    st = {"turn": turn, "last_pending": NOW - 30}
    if idle_ago is not None:
        st["idle_since"] = NOW - idle_ago
    return st
JUST_ENDED = "work it was waiting on just ended"
WOKE_NOT = "was waiting, nothing woke it"
for name, r, bg, kw, want in [
    ("was waiting, still 1 subagent",        stopped("done", TURN, 1), 0, {"wait_state": wstate()},          ("busy", "⏳", "waiting on 1 subagent")),
    ("was waiting, still 1 bg task",         stopped("done", TURN),    1, {"wait_state": wstate()},          ("busy", "⏳", "waiting on 1 background task")),
    ("was waiting, still 1 scheduled",       stopped("done", TURN),    0, {"wait_state": wstate(), "scheduled": 1}, ("busy", "⏳", "waiting on 1 scheduled wakeup")),
    ("was waiting, pending again after idle", stopped("done", TURN),   1, {"wait_state": wstate(idle_ago=500)}, ("busy", "⏳", "waiting on 1 background task")),
    ("nothing pending, first run",           stopped("done", TURN),    0, {"wait_state": wstate()},          ("busy", "⏳", JUST_ENDED)),
    ("nothing pending, 10 s in grace",       stopped("done", TURN),    0, {"wait_state": wstate(10)},        ("busy", "⏳", JUST_ENDED)),
    ("nothing pending, 119 s in grace",      stopped("done", TURN),    0, {"wait_state": wstate(119)},       ("busy", "⏳", JUST_ENDED)),
    ("nothing pending, grace over (120 s)",  stopped("done", TURN),    0, {"wait_state": wstate(120)},       ("stuck", "🟡", WOKE_NOT)),
    ("nothing pending, grace over (1 h)",    stopped("done", TURN),    0, {"wait_state": wstate(3600)},      ("stuck", "🟡", WOKE_NOT)),
    ("new turn ended since, grace over",     stopped("done", TURN + 500), 0, {"wait_state": wstate(3600)},   ("done", "🟢", "finished")),
    ("new turn running",                     stopped("working", TURN), 0, {"wait_state": wstate(3600)},      ("busy", "⏳", "working")),
    ("new turn needs you",                   stopped("needs_input", TURN), 0, {"wait_state": wstate(3600)},  ("needs_you", "🔴", "needs your answer")),
    ("never seen waiting",                   stopped("done", TURN),    0, {},                                ("done", "🟢", "finished")),
    ("state without a turn matches a record without one", {"state": "done", "main": "done"}, 0, {"wait_state": {"turn": None, "last_pending": NOW - 30, "idle_since": NOW - 500}}, ("stuck", "🟡", WOKE_NOT)),
    ("idle session ignores state",           stopped("idle", TURN),    0, {"wait_state": wstate(3600)},      ("new", "⚪", "new, nothing asked yet")),
]:
    got = plugin.classify(r, bg, now=NOW, **kw)
    if got == want:
        print("PASS: classify: %s" % name)
    else:
        bad += 1
        print("FAIL: classify: %s" % name)
        print("      expected %r got %r" % (want, got))

# next_wait_state: what the plugin keeps after each run
for name, r, waits, prev, want in [
    ("finished and waiting, no state yet",  stopped("done", TURN), ["1 subagent"], None,
        {"turn": TURN, "last_pending": NOW}),
    ("still waiting, state fresh: unchanged", stopped("done", TURN), ["1 subagent"], wstate(),
        wstate()),
    ("still waiting, state old: refreshed",   stopped("done", TURN), ["1 subagent"], {"turn": TURN, "last_pending": NOW - 90},
        {"turn": TURN, "last_pending": NOW}),
    ("pending again after idle: idle cleared", stopped("done", TURN), ["1 subagent"], wstate(idle_ago=30),
        {"turn": TURN, "last_pending": NOW}),
    ("work ended: idle_since set",            stopped("done", TURN), [], wstate(),
        {"turn": TURN, "last_pending": NOW - 30, "idle_since": NOW}),
    ("idle continues: idle_since kept",       stopped("done", TURN), [], wstate(idle_ago=30),
        {"turn": TURN, "last_pending": NOW - 30, "idle_since": NOW - 30}),
    ("new turn ended: state dropped",         stopped("done", TURN + 500), [], wstate(30), None),
    ("new turn ended and waiting: restarted", stopped("done", TURN + 500), ["1 background task"], wstate(30),
        {"turn": TURN + 500, "last_pending": NOW}),
    ("working: state dropped",                stopped("working", TURN), [], wstate(30), None),
    ("never waited: no state",                stopped("done", TURN), [], None, None),
    ("idle session: no state",                stopped("idle", TURN), ["1 subagent"], None, None),
]:
    got = plugin.next_wait_state(r, waits, NOW, prev)
    if got == want:
        print("PASS: next_wait_state: %s" % name)
    else:
        bad += 1
        print("FAIL: next_wait_state: %s" % name)
        print("      expected %r got %r" % (want, got))

# the state file: written beside the records, never fatal
status = tempfile.mkdtemp()
real_status = plugin.STATUS_DIR
plugin.STATUS_DIR = status
try:
    def check(name, got, want):
        global bad
        if got == want:
            print("PASS: wait state file: %s" % name)
        else:
            bad += 1
            print("FAIL: wait state file: %s" % name)
            print("      expected %r got %r" % (want, got))
    sid = "sess-1"
    path = os.path.join(status, sid + ".waiting")
    check("missing file reads as no state", plugin.read_wait_state(sid), None)
    plugin.write_wait_state(sid, {"turn": 5, "last_pending": 7.5})
    check("written state reads back", plugin.read_wait_state(sid), {"turn": 5, "last_pending": 7.5})
    check("state file sits beside the records, not named *.json", os.path.exists(path) and not path.endswith(".json"), True)
    for label, text in [
        ("empty file", ""),
        ("malformed JSON", "{not json"),
        ("not an object", "[1, 2]"),
        ("no last_pending", '{"turn": 5}'),
        ("text last_pending", '{"turn": 5, "last_pending": "soon"}'),
        ("text turn", '{"turn": "x", "last_pending": 7}'),
        ("text idle_since", '{"turn": 5, "last_pending": 7, "idle_since": "x"}'),
    ]:
        with open(path, "w") as fh:
            fh.write(text)
        check("%s reads as no state" % label, plugin.read_wait_state(sid), None)
    with open(path, "wb") as fh:
        fh.write(b"\xff\xfe\x00")
    check("binary garbage reads as no state", plugin.read_wait_state(sid), None)
    check("an id with a path separator has no file", plugin.read_wait_state("../x"), None)
    plugin.write_wait_state("../x", {"turn": 1, "last_pending": 1})
    check("an id with a path separator is not written", os.listdir(status), [sid + ".waiting"])
    plugin.write_wait_state(sid, None)
    check("None removes the file", os.path.exists(path), False)
    plugin.write_wait_state(sid, None)
    check("removing a missing file is fine", os.path.exists(path), False)
    plugin.STATUS_DIR = os.path.join(status, "no-such-dir")
    plugin.write_wait_state(sid, {"turn": 1, "last_pending": 1})
    check("a failed write is ignored", os.path.exists(plugin.STATUS_DIR), False)
    plugin.prune_wait_states({"x"})
    check("pruning a missing folder is fine", os.path.exists(plugin.STATUS_DIR), False)
    plugin.STATUS_DIR = status
    # pruning: the file of a session whose record is gone is removed, others stay
    for name in ("live", "gone"):
        plugin.write_wait_state(name, {"turn": 1, "last_pending": 1})
    other = os.path.join(status, "gone.json")
    with open(other, "w") as fh:
        fh.write("{}")
    plugin.prune_wait_states({"live"})
    check("record gone: its state file is removed", sorted(os.listdir(status)), ["gone.json", "live.waiting"])
finally:
    plugin.STATUS_DIR = real_status

# end to end: the menu for a finished session that was waiting
e2e = tempfile.mkdtemp()
try:
    # the plugin accepts only a live `claude` process, so the run stubs the
    # process checks and drives main() in-process against a throwaway folder
    mod_spec = importlib.util.spec_from_file_location("claude_sessions_e2e", sys.argv[1])
    m = importlib.util.module_from_spec(mod_spec)
    mod_spec.loader.exec_module(m)
    m.STATUS_DIR = e2e
    m.is_alive = lambda pid, procs: True
    m.live_pids = lambda: {}
    m.background_counts = lambda: {}
    m.session_label = lambda rec: "e2e"
    import io, contextlib
    def menu():
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            m.main()
        return buf.getvalue().splitlines()
    sid = "e2e-1"
    rec_path = os.path.join(e2e, sid + ".json")
    wait_path = os.path.join(e2e, sid + ".waiting")
    now = time.time()
    def put(main, stopped_at, agents=0):
        r = {"session_id": sid, "pid": 1, "state": "subagents" if agents else main, "main": main,
             "subagents": agents, "agents": {"a": {"type": "x", "since": now, "seen": now}} if agents else {},
             "state_since": now - 300, "updated_at": now, "stopped_at": stopped_at}
        with open(rec_path, "w") as fh:
            json.dump(r, fh)
    def row():
        return [l for l in menu() if "e2e" in l][0]
    put("done", 100, agents=1)
    r1 = row()
    results = []
    results.append(("waiting on a subagent shows busy", "⏳" in r1 and "waiting on 1 subagent" in r1))
    results.append(("the state file was written", os.path.exists(wait_path)))
    put("done", 100)
    results.append(("work ended: busy, work just ended", "work it was waiting on just ended" in row()))
    st = json.load(open(wait_path))
    st["idle_since"] = now - 500
    json.dump(st, open(wait_path, "w"))
    results.append(("after the grace period: stuck", "🟡" in row() and "was waiting, nothing woke it" in row()))
    put("done", 200)
    results.append(("a new turn ended: finished", "🟢" in row() and "finished" in row()))
    results.append(("a new turn ended: state file removed", not os.path.exists(wait_path)))
    put("done", 200, agents=1); row()
    results.append(("waiting again: state file written", os.path.exists(wait_path)))
    os.unlink(rec_path)
    menu()
    results.append(("record gone: state file removed", not os.path.exists(wait_path)))
    for name, ok in results:
        if ok:
            print("PASS: menu: %s" % name)
        else:
            bad += 1
            print("FAIL: menu: %s" % name)
finally:
    pass

home = tempfile.mkdtemp()
os.makedirs(os.path.join(home, ".claude", "projects", "-p"))
real_home = plugin.HOME

def entry(text):
    return {"type": "assistant", "isSidechain": False,
            "message": {"content": [{"type": "text", "text": text}]}}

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
import shutil
for d in (home, e2e, status):
    shutil.rmtree(d, ignore_errors=True)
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
