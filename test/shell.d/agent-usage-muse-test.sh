#!/bin/bash

# The Muse collector: CLI-based subscription limits (`muse usage --json`) and
# local metering (both native session-log shapes, retained frames, `.msp-view`
# exclusion, event-id dedup, subagent rollup, attribution records,
# session-index prompt deltas across midnight and multi-day gaps, and shared
# pi/opencode filtering). The unused-machine record is held centrally by the
# partition test, and shared store mechanics by the shared test.

set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"
source "$SHELL_TEST_DIR/agent-usage-helpers.sh"

agent_sandbox
require_command rg

python3 - <<'PY'
import shutil
import sqlite3
import subprocess
from datetime import date, timedelta
from unittest.mock import patch

from agent_usage_fixtures import *

NOW_US = int(time.time()) * 1_000_000
NOW_MS = NOW_US // 1000
OLD_US = NOW_US - 8 * 86400 * 1_000_000
OLD_DATE = datetime.fromtimestamp(OLD_US / 1_000_000).astimezone().date().isoformat()
RG_DIR = str(Path(shutil.which("rg")).parent)

RESET_SESSION_MS = 4102444800000  # 2100-01-01T00:00:00+00:00
RESET_WEEKLY_MS = 4103049600000   # 2100-01-08T00:00:00+00:00

POPULATED_LIVE = {
  "schemaVersion": 1,
  "allowance": {
    "asOfMs": NOW_MS,
    "source": "mint",
    "tier": "muse_code_power_v1",
    "window": {"usedPercent": 8, "resetsAtMs": RESET_SESSION_MS},
    "weekly": {"usedPercent": 15, "resetsAtMs": RESET_WEEKLY_MS},
  },
  "reason": None,
  "hint": None,
}

POPULATED_WITH_DURATIONS = {
  "schemaVersion": 1,
  "allowance": {
    "observedAtMs": NOW_MS,
    "tier": "synthetic-tier",
    "window": {"usedPercent": 42, "windowDurationMins": 300, "resetsAtMs": RESET_SESSION_MS},
    "weekly": {"usedPercent": 61, "windowDurationMins": 10080, "resetsAtMs": RESET_WEEKLY_MS},
  },
}

NO_USAGE = {
  "schemaVersion": 1,
  "allowance": None,
  "reason": "server_sent_no_usage",
  "hint": "the server sent no usage data for this subscription",
}


def muse_dir():
  return Path(os.environ["MUSE_DATA_DIR"])


def set_path(*dirs):
  os.environ["PATH"] = os.pathsep.join(str(d) for d in dirs if d)


def new_muse_home(with_cli=False):
  sandbox()
  os.environ["MUSE_DATA_DIR"] = str(home() / "muse-data")
  if with_cli:
    set_path(home() / "bin", RG_DIR)
  else:
    set_path(RG_DIR)


def plant_muse_cli(script):
  cli = home() / "bin" / "muse"
  cli.parent.mkdir(parents=True, exist_ok=True)
  cli.write_text(script)
  cli.chmod(0o755)
  set_path(cli.parent, RG_DIR)
  return cli


def completion(model=None, recorded_at=NOW_US, input=0, output=0, reasoning=0, cache_read=0, cache_write=0, event_id=None, **usage):
  event = {"kind": "model_completed", "usage": {"input_tokens": input, "output_tokens": output, "reasoning_tokens": reasoning,
                                                 "cache_read_tokens": cache_read, "cache_write_tokens": cache_write, **usage}}
  if model is not None:
    event["model"] = model
  line = {"payload": {"kind": "run", "event": event}}
  if recorded_at is not None:
    line["recorded_at"] = recorded_at
  if event_id is not None:
    line["id"] = event_id
  return line


def current_event(input, output, cache_read=None, cache_write=None, offset=0, model="muse-wonder-1.0", event_id=None):
  usage = {"input_tokens": input, "output_tokens": output}
  if cache_read is not None:
    usage.update(cache_read_tokens=cache_read, cache_write_tokens=cache_write)
  line = {"schema_version": 1, "recorded_at": NOW_US + offset, "record_type": "event", "payload_type": "runtime.session",
          "payload": {"event": {"kind": "model_completed", "model": model, "usage": usage}}}
  if event_id is not None:
    line["id"] = event_id
  return line


def model_record(kind, model):
  return {"recorded_at": NOW_US, "payload": {"kind": kind, "record": {"model_id": model}}}


def session(relative, *lines, root=None):
  path = (root or muse_dir() / "sessions") / relative / "session.jsonl"
  path.parent.mkdir(parents=True, exist_ok=True)
  path.write_text("".join((line if isinstance(line, str) else json.dumps(line)) + "\n" for line in lines))
  return path


def oc_tokens(input, output=0, reasoning=0, read=0, write=0):
  return {"input": input, "output": output, "reasoning": reasoning, "cache": {"read": read, "write": write}}


def muse(*args):
  return collect("muse", *(args or ("--force",)))


def pick(record, *keys):
  return {key: record[key] for key in keys}


# ------------------------------------------------------ CLI limits contract

new_muse_home(with_cli=True)
cli_path = plant_muse_cli("#!/bin/bash\nexit 0\n")

# Keychain-only auth.json (no access_token) and a bogus MUSE_KEY_ENDPOINT must
# never block the CLI path or trigger any HTTP request.
write_json(config_home() / "muse" / "auth.json", {"schema_version": 1, "storage": "keychain", "providers": {"meta": {}}})
os.environ["MUSE_KEY_ENDPOINT"] = "http://muse.example.com/key"

real_run = subprocess.run
cli_state = {"mode": "up", "payload": POPULATED_WITH_DURATIONS, "calls": [], "http": None}


def fake_cli_run(cmd, **kwargs):
  if not isinstance(cmd, list) or not cmd or cmd[0] != str(cli_path):
    return real_run(cmd, **kwargs)
  cli_state["calls"].append({"cmd": list(cmd), "kwargs": kwargs})
  mode = cli_state["mode"]
  if mode == "timeout":
    raise subprocess.TimeoutExpired(cmd, kwargs.get("timeout", 30))
  if mode == 401 or mode == "signed_out":
    return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="muse usage: not logged in: run `muse login` first\n")
  if mode == 500:
    return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="muse usage: upstream error\n")
  if mode == "cut":
    return subprocess.CompletedProcess(cmd, 0, stdout='{"schemaVersion":1,"allow', stderr="")
  if mode == "garbage":
    return subprocess.CompletedProcess(cmd, 0, stdout="not json at all\n", stderr="")
  if mode == "up":
    return subprocess.CompletedProcess(cmd, 0, stdout=json.dumps(cli_state["payload"]) + "\n", stderr="")
  if isinstance(mode, dict):
    return subprocess.CompletedProcess(cmd, mode.get("rc", 0), stdout=mode.get("stdout", ""), stderr=mode.get("stderr", ""))
  return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="unexpected mode\n")


@contextlib.contextmanager
def serve_cli(mode):
  previous = cli_state["mode"]
  cli_state["mode"] = mode
  with FakeHttp() as http, patch.object(subprocess, "run", side_effect=fake_cli_run):
    cli_state["http"] = http
    yield http
  cli_state["mode"] = previous


fresh = check_limits_contract(Adapter(
  "muse",
  serve=serve_cli,
  count=lambda: len(cli_state["calls"]),
  retry_modes=("timeout",),
  refused_status="Waiting for auth",
))

expect("Muse maps allowance.window and allowance.weekly with durations and reset times, without guessing tierLabel",
       [fresh["tierLabel"], [[w["label"], w["percent"], w["resetsAt"]] for w in fresh["limits"]]],
       ["", [["Session (5-hour)", 0.42, "2100-01-01T00:00:00+00:00"], ["Weekly (7-day)", 0.61, "2100-01-08T00:00:00+00:00"]]], fresh)
expect("Muse makes zero direct HTTP requests even when MUSE_KEY_ENDPOINT is set", cli_state["http"].requests, [])

last_call = cli_state["calls"][-1]
expect("Muse invokes `muse usage --json` without a shell, with stdin closed, timeout, and no auto-update/login",
       [
         last_call["cmd"],
         bool(last_call["kwargs"].get("shell", False)),
         last_call["kwargs"].get("stdin") is subprocess.DEVNULL,
         (last_call["kwargs"].get("timeout") or 0) > 0,
         last_call["kwargs"]["env"].get("MUSE_NO_AUTO_UPDATE"),
         last_call["kwargs"]["env"].get("MUSE_LOGIN"),
       ],
       [[str(cli_path), "usage", "--json"], False, True, True, "1", "0"])

# ---------------------------------------- live shape, weekly frames, tierLabel

# Live 1.5.0 output omits windowDurationMins on both window and weekly:
# never hardcode "7-day" or guess a plan name from allowance.tier.
cli_state["payload"] = POPULATED_LIVE
with serve_cli("up"):
  live = muse()
expect("Muse labels omitted durations as Session and Weekly without hardcoding 7-day or guessing tierLabel",
       [live["tierLabel"], [[w["label"], w["percent"], w["resetsAt"]] for w in live["limits"]]],
       ["", [["Session", 0.08, "2100-01-01T00:00:00+00:00"], ["Weekly", 0.15, "2100-01-08T00:00:00+00:00"]]], live)

# Weekly window frame is labeled from its actual length (days, hours, minutes).
for mins, want_weekly in ((20160, "Weekly (14-day)"), (1440, "Weekly (1-day)"), (720, "Weekly (12-hour)"), (90, "Weekly (90m)")):
  cli_state["payload"] = {
    "schemaVersion": 1,
    "allowance": {
      "tier": "tier-id-only",
      "window": {"usedPercent": 5, "windowDurationMins": 120, "resetsAtMs": RESET_SESSION_MS},
      "weekly": {"usedPercent": 10, "windowDurationMins": mins, "resetsAtMs": RESET_WEEKLY_MS},
    },
  }
  with serve_cli("up"):
    framed = muse()
  expect(f"Muse labels weekly window length {mins}m as {want_weekly}",
         [framed["limits"][0]["label"], framed["limits"][1]["label"], framed["tierLabel"]],
         ["Session (2-hour)", want_weekly, ""], framed)

# Preserve a previously cached tierLabel across fresh, reused, and stale runs.
cache_file = limits_cache_files("muse")[0]
cached_data = json.loads(cache_file.read_text())
cached_data["tierLabel"] = "Power Usage"
cache_file.write_text(json.dumps(cached_data))
cli_state["payload"] = POPULATED_LIVE
with serve_cli("up"):
  kept_tier = muse()
with serve_cli(500):
  reused_tier = collect("muse")
  stale_tier = muse()
expect("Muse preserves the last known tierLabel instead of overwriting it with tier id",
       [kept_tier["tierLabel"], reused_tier["tierLabel"], stale_tier["tierLabel"], stale_tier["limitsStale"]],
       ["Power Usage", "Power Usage", "Power Usage", True], stale_tier)

# ---------------------------------------------------- no windows & edge CLI paths

# server_sent_no_usage: silent, ready, clears old windows, keeps cached tierLabel,
# and is reused inside the probe interval without respawning the CLI.
cli_state["payload"] = NO_USAGE
with serve_cli("up"):
  no_usage = muse()
  calls_before = len(cli_state["calls"])
  reused_no_usage = collect("muse")
expect("Muse stays silent on server_sent_no_usage, keeps tierLabel, and reuses the empty answer",
       [
         no_usage["ready"], no_usage["hasLocalStats"], no_usage["limits"], no_usage["tierLabel"],
         no_usage["usageStatusText"], no_usage["authHelpText"], "retryAdvised" in no_usage,
         len(cli_state["calls"]) - calls_before, reused_no_usage["limits"],
       ],
       [True, False, [], "Power Usage", "", "", False, 0, []], no_usage)

# After clearing old windows on server_sent_no_usage, a later failure does not resurrect them.
with serve_cli(500):
  after_empty = muse()
expect("a failure after server_sent_no_usage does not bring back old windows",
       [after_empty["limits"], after_empty["usageStatusText"], "retryAdvised" in after_empty],
       [[], "Muse limits unavailable", False], after_empty)

# no_allowance and api_key (exit 0 or 1): silent local-metering-only, empty tierLabel.
for reason, rc in (("no_allowance", 0), ("api_key", 1)):
  cached_data = json.loads(limits_cache_files("muse")[0].read_text())
  cached_data["tierLabel"] = "Old Plan"
  limits_cache_files("muse")[0].write_text(json.dumps(cached_data))
  with serve_cli({"rc": rc, "stdout": json.dumps({"schemaVersion": 1, "allowance": None, "reason": reason})}):
    payg = muse()
  expect(f"Muse stays silent with empty tierLabel on reason={reason} (exit {rc})",
         [payg["ready"], payg["limits"], payg["tierLabel"], payg["usageStatusText"], payg["authHelpText"], "retryAdvised" in payg],
         [True, [], "", "", "", False], payg)

# Signed out: asks for `muse login`, clears limits and tierLabel, no retryAdvised.
cli_state["payload"] = POPULATED_LIVE
with serve_cli("up"):
  muse()
with serve_cli("signed_out"):
  signed_out = muse()
expect("Muse asks for muse login only when the CLI reports it is signed out",
       [signed_out["ready"], signed_out["limits"], signed_out["tierLabel"], signed_out["usageStatusText"],
        "muse login" in signed_out["authHelpText"], "retryAdvised" in signed_out],
       [True, [], "", "Waiting for auth", True, False], signed_out)

# Timeout with no cached limits: reports unavailable and sets retryAdvised.
with serve_cli("timeout"):
  timed_out = muse()
expect("Muse timeout with no cached windows reports unavailable and sets retryAdvised",
       [timed_out["limits"], timed_out["usageStatusText"], timed_out.get("retryAdvised")],
       [[], "Muse limits unavailable", True], timed_out)

# Non-JSON and invalid UTF-8 output from real subprocess without cache: reports
# unavailable and never crashes or sets retryAdvised.
plant_muse_cli("#!/bin/bash\nprintf '\\377not-json\\n'\n")
bad_utf8 = muse()
expect("Muse handles non-JSON / invalid UTF-8 CLI output cleanly without retryAdvised",
       [bad_utf8["limits"], bad_utf8["usageStatusText"], "retryAdvised" in bad_utf8],
       [[], "Muse limits unavailable", False], bad_utf8)

# Unsupported schema version and negative percent fail closed without retryAdvised.
cli_path = plant_muse_cli("#!/bin/bash\nexit 0\n")
for label, bad_payload in (
  ("unsupported schemaVersion", {"schemaVersion": 2, "allowance": POPULATED_LIVE["allowance"]}),
  ("negative usedPercent", {"schemaVersion": 1, "allowance": {"window": {"usedPercent": -5, "resetsAtMs": RESET_SESSION_MS}}}),
):
  with serve_cli({"rc": 0, "stdout": json.dumps(bad_payload)}):
    bad = muse()
  expect(f"Muse rejects {label}", [bad["limits"], bad["usageStatusText"], "retryAdvised" in bad], [[], "Muse limits unavailable", False], bad)

# CLI missing: local metering only, no "Waiting for auth" even when ~/.config/muse exists.
new_muse_home(with_cli=False)
write_json(config_home() / "muse" / "auth.json", {"storage": "keychain"})
session("sess-local-only", completion("muse-spark-1.3", input=100, output=20))
local_only = muse()
expect("without muse CLI installed, Muse shows local metering only and never asks for muse login",
       pick(local_only, "ready", "hasLocalStats", "todayTotalTokens", "limits", "tierLabel", "usageStatusText", "authHelpText"),
       {"ready": True, "hasLocalStats": True, "todayTotalTokens": 120, "limits": [], "tierLabel": "", "usageStatusText": "", "authHelpText": ""}, local_only)

# A lazy mise wrapper on PATH is ignored so background refreshes never install Muse.
marker = home() / "lazy-ran"
plant_muse_cli(f"#!/bin/bash\n: > \"{marker}\"\nexec mise x muse -- muse \"$@\"\n")
lazy_res = muse()
expect("a lazy mise launcher is treated as uninstalled and never executed",
       [marker.exists(), lazy_res["limits"], lazy_res["usageStatusText"]],
       [False, [], ""], lazy_res)

# ---------------------------------------------------------- edge times

# A zoneless time at the edge of the calendar, in a zone off UTC, dates
# nothing: that row goes undated, and the record still prints.
new_muse_home()
saved_tz = os.environ.get("TZ")
os.environ["TZ"] = "Asia/Tokyo"
time.tzset()
session("sess-edge", completion("muse-spark-1.3-contributor", "0001-01-01T00:00:00", input=10), completion("muse-spark-1.3-contributor", "9999-12-31T23:59:59", input=20))
try:
  record = muse()
finally:
  if saved_tz is None:
    os.environ.pop("TZ")
  else:
    os.environ["TZ"] = saved_tz
  time.tzset()
expect("Muse reads zoneless times at year 1 and 9999 off UTC as undated", [record["ready"], record["modelUsage"]["muse-spark-1.3-contributor"]["inputTokens"]], [True, 30], record)

# ---------------------------------------------------------- native and opencode

# One main session with a completion and a subagent under it, one session from
# 8 days ago, and opencode rows: Meta's own (counted), Muse Spark through Zen
# (the opencode record's), another provider, and a prompt.
new_muse_home()
session("sess-A",
        {"recorded_at": NOW_US, "payload": {"kind": "metadata", "record": {"model_id": "muse-spark-1.3-contributor", "provider_id": "meta"}}},
        completion("muse-spark-1.3-contributor", input=1000, output=100, reasoning=20, cache_read=600))
session("sess-A/subagent/sub-1", completion("muse-spark-1.3-contributor", input=500, output=50, cache_read=100))
session("sess-B", completion("muse-spark-1.2-contributor", OLD_US, input=2000, output=200))
opencode_db(message=[
  ("op-1", "op-1", oc_v1("meta", oc_tokens(300, 60, 10, 90, 7), model="muse-spark-1.2-contributor", created=NOW_MS)),
  ("op-2", "op-2", oc_v1("opencode", oc_tokens(100, 20, read=30), model="muse-spark-1.3-contributor-free", created=NOW_MS)),
  ("op-3", "op-3", oc_v1("openai", oc_tokens(999, 999), model="gpt-5.4", created=NOW_MS)),
  ("op-4", "op-4", oc_v1("opencode", oc_tokens(0), model="muse-spark-1.3-contributor-free", created=NOW_MS, role="user")),
])
record = muse()
expect("Muse sums native sessions and Meta's opencode rows, with metering only",
       pick(record, "ready", "hasPromptStats", "limits", "todayTotalTokens", "todayPrompts") | {"balance": "balance" in record},
       {"ready": True, "hasPromptStats": True, "limits": [], "todayTotalTokens": 2117, "todayPrompts": 3, "balance": False}, record)
expect("Muse rolls subagents into their parent session",
       pick(record, "todaySessions", "totalSessions", "totalPrompts"), {"todaySessions": 2, "totalSessions": 3, "totalPrompts": 4}, record)
expect("Muse splits cached tokens out of native input without counting reasoning twice, and keeps opencode input as it is", {
  "today13": record["todayTokensByModel"]["muse-spark-1.3-contributor"],
  "m13": record["modelUsage"]["muse-spark-1.3-contributor"],
  "m12input": record["modelUsage"]["muse-spark-1.2-contributor"]["inputTokens"],
}, {
  "today13": 1650,
  "m13": {"cacheCreationInputTokens": 0, "cacheReadInputTokens": 700, "inputTokens": 800, "outputTokens": 150},
  "m12input": 2300,
}, record)
check("Muse keeps active dates from before the recent week", OLD_DATE in record["activeDates"], record["activeDates"])

# Symlinks, oversized model names, and negative token fields.
outside = session("evil", completion("evil-model", input=100, output=10), root=home() / "outside")
(muse_dir() / "sessions" / "sess-link").mkdir()
(muse_dir() / "sessions" / "sess-link" / "session.jsonl").symlink_to(muse_dir() / "sessions" / "sess-A" / "session.jsonl")
(muse_dir() / "sessions" / "sess-dangling").mkdir()
(muse_dir() / "sessions" / "sess-dangling" / "session.jsonl").symlink_to(muse_dir() / "sessions" / "nope" / "session.jsonl")
(muse_dir() / "sessions" / "sess-evildir").symlink_to(outside.parent)
big_model = "x" * 500
session("sess-huge", completion(big_model, input=100, output=10))
session("sess-huge-metadata", model_record("metadata", big_model), completion(input=100, output=10))
record = muse()
expect("Muse skips symlinked sessions, escapes, and oversized model names",
       [record["todayTotalTokens"], len(record["modelUsage"]), "evil-model" in record["modelUsage"]],
       [2117, 2, False], record)

session("sess-negative", completion("negative-model", input=-100, output=10, reasoning=-5, cache_read=-20, cache_write=-30))
record = muse()
expect("Muse clamps negative token fields", record["modelUsage"]["negative-model"],
       {"cacheCreationInputTokens": 0, "cacheReadInputTokens": 0, "inputTokens": 0, "outputTokens": 10}, record)

# ------------------------------------------------ both log shapes & retained frames

# Without MUSE_DATA_DIR the native sessions are under XDG_DATA_HOME.
sandbox()
set_path(RG_DIR)
session("xdg-session", completion("muse-spark-1.3", input=10, output=2, reasoning=1, cache_read=4), root=data_home() / "muse" / "sessions")
record = muse()
expect("Muse follows XDG_DATA_HOME", record["todayTotalTokens"], 12, record)

# Legacy payload.kind=="run" shape, run_model inheritance, retained frames,
# ISO timestamps, and mtime fallback.
new_muse_home()
child_frame = completion("model-via-child", input=20, output=2)
session("sess-events",
        model_record("run_model", "model-via-run-model"),
        completion(input=100, output=10),
        completion("model-explicit", datetime.now().astimezone().isoformat(timespec="seconds"), input=50, output=5),
        {"children": [{"record_json": json.dumps(child_frame)}]},
        completion("model-via-mtime", None, input=7))
record = muse()
expect("Muse counts legacy run logs, run_model, retained frames, ISO stamps, and mtime fallback",
       pick(record, "todayTotalTokens", "todayPrompts", "todaySessions") | {
         "runModel": record["modelUsage"]["model-via-run-model"]["inputTokens"] + record["modelUsage"]["model-via-run-model"]["outputTokens"],
         "child": record["modelUsage"]["model-via-child"]["inputTokens"] + record["modelUsage"]["model-via-child"]["outputTokens"],
         "today": sorted(record["todayTokensByModel"]),
       }, {
         "todayTotalTokens": 194, "todayPrompts": 4, "todaySessions": 1, "runModel": 110, "child": 22,
         "today": ["model-explicit", "model-via-child", "model-via-mtime", "model-via-run-model"],
       }, record)

# Current record_type=="event" shape (no payload kind) + cache clamping.
new_muse_home()
session("2026/10/12/demo",
        current_event(38219, 290, 0, 0),
        current_event(42901, 357, 38132, 0, 1000),
        current_event(10, 1, 50, 7, 2000),
        {"payload": {"event": {"kind": "model_completed", "model": "muse", "usage": {"estimated_tokens": 5}}}},
        {"payload": {"event": {"kind": "tool_completed", "usage": {"input_tokens": 999}}}})
record = muse()
expect("Muse reads current event logs and clamps cache tokens to input",
       pick(record, "totalPrompts", "totalSessions", "todayPrompts", "todayTotalTokens") | {"m": record["modelUsage"]["muse-wonder-1.0"]},
       {"totalPrompts": 3, "totalSessions": 1, "todayPrompts": 3, "todayTotalTokens": 81778,
        "m": {"cacheCreationInputTokens": 0, "cacheReadInputTokens": 38142, "inputTokens": 42988, "outputTokens": 648}}, record)

# ---------------------------------- session-index prompts across midnight & gaps

index = sqlite3.connect(muse_dir() / "session-index.db")
index.execute("CREATE TABLE sessions (session_id TEXT PRIMARY KEY, prompt_count INTEGER NOT NULL DEFAULT 0, created_at_us INTEGER)")
index.executemany("INSERT INTO sessions VALUES (?, ?, ?)", [("demo", 2, NOW_US), ("earlier", 5, OLD_US), ("opened", 0, NOW_US), ("undated", 1, "soon")])
index.commit()
index.close()
record = muse()
expect("Muse takes prompt and session counts from the session index",
       pick(record, "totalPrompts", "totalSessions", "todayPrompts", "todaySessions", "todayTotalTokens") | {"old": OLD_DATE in record["activeDates"]},
       {"totalPrompts": 8, "totalSessions": 3, "todayPrompts": 2, "todaySessions": 1, "todayTotalTokens": 81778, "old": True}, record)

# Native session not yet in session-index.db falls back to completion prompts.
unindexed = session("2026/10/12/fresh", current_event(10, 1))
record = muse()
unindexed.unlink()
expect("Muse counts a native session the index hasn't seen yet",
       pick(record, "totalPrompts", "totalSessions", "todayPrompts", "todaySessions", "todayTotalTokens"),
       {"totalPrompts": 9, "totalSessions": 4, "todayPrompts": 3, "todaySessions": 2, "todayTotalTokens": 81789}, record)

# Across midnight: an earlier-day session counts today only what its prompt
# count grew by since yesterday's last scan.
prompts_files = list(cache_root().glob("muse-prompts-*.json"))
check("Muse keeps the session prompt counts it saw", prompts_files, sorted(path.name for path in cache_root().iterdir()))
kept = json.loads(prompts_files[0].read_text())
kept.update(day=(date.today() - timedelta(days=1)).isoformat(), last={"earlier": 3})
prompts_files[0].write_text(json.dumps(kept))
record = muse()
expect("Muse counts today the prompts an earlier-day session grew by across midnight",
       pick(record, "totalPrompts", "todayPrompts", "todaySessions"), {"totalPrompts": 8, "todayPrompts": 4, "todaySessions": 2}, record)
index = sqlite3.connect(muse_dir() / "session-index.db")
index.execute("UPDATE sessions SET prompt_count = 7 WHERE session_id = 'earlier'")
index.commit()
index.close()
record = muse()
expect("Muse keeps counting today from the start-of-day baseline",
       pick(record, "totalPrompts", "todayPrompts", "todaySessions"), {"totalPrompts": 10, "todayPrompts": 6, "todaySessions": 2}, record)

# After a gap of days: growth over the gap is not attributed to today.
kept = json.loads(prompts_files[0].read_text())
kept.update(day=(date.today() - timedelta(days=3)).isoformat(), last={"earlier": 3})
prompts_files[0].write_text(json.dumps(kept))
record = muse()
expect("Muse puts nothing a session grew by over a gap of days on today",
       pick(record, "totalPrompts", "todayPrompts", "todaySessions"), {"totalPrompts": 10, "todayPrompts": 2, "todaySessions": 1}, record)

# Unreadable session-index.db falls back to completions and skips scan cache.
(muse_dir() / "session-index.db").write_text("not a database")
for path in scan_cache_files("muse"):
  path.unlink()
record = collect("muse")
expect("Muse counts completions past an unreadable session index", pick(record, "totalPrompts", "totalSessions"), {"totalPrompts": 3, "totalSessions": 1}, record)
check("Muse doesn't cache a scan past an unreadable session index", not scan_cache_files("muse"), scan_cache_files("muse"))

# ------------------------------------ event-id dedup & .msp-view exclusion

new_muse_home()
# Only .msp-view directories below sessions root are excluded; a data parent
# starting with .msp-view is still read.
os.environ["MUSE_DATA_DIR"] = str(home() / ".msp-view-parent" / "muse")
views = (".msp-view", ".msp-view.saved", "2026/09/08/session/.msp-view-backup")

first = completion("muse-test", input=110, event_id="first")
child = completion("muse-test", input=55, event_id="child")
rejected = completion("muse-test", input=0, event_id="later-valid")
rejected["payload"]["event"]["usage"] = []

session("2026/09/08/session",
        {"id": "first", "payload": {"kind": "metadata", "record": {"model_id": "muse-test"}}},
        first, first,
        {"children": [{"record_json": json.dumps(first)}, {"record_json": json.dumps(child)}]},
        completion("muse-test", input=7), completion("muse-test", input=7),
        completion("muse-test", input=3, event_id=[]),
        rejected, completion("muse-test", input=5, event_id="later-valid"))
session("2026/09/08/session/subagent/child", child)
session("2026/09/08/copied-session", first)
for view in views:
  session(view, completion("muse-test", input=9000))

# 110 + 55 + 7 + 7 + 3 + 5 = 187.
record = muse()
expect("Muse deduplicates event IDs across plain records, retained frames, subagents, and copies while excluding .msp-view",
       [record["todayTotalTokens"], record["totalPrompts"], record["modelUsage"]["muse-test"]["inputTokens"]], [187, 6, 187], record)

for view in views:
  shutil.rmtree(muse_dir() / "sessions" / view)
record = muse()
expect("Muse preserves records with missing or malformed IDs once .msp-view copies are removed",
       [record["todayTotalTokens"], record["totalPrompts"]], [187, 6], record)

# Schema version bump forces rescan even on --limits-only.
edit_scan_cache("muse", lambda cached: cached.update(museSchema=cached.get("museSchema", 0) - 1, stats={**cached["stats"], "todayTotalTokens": 999999}))
record = collect("muse", "--limits-only")
expect("Muse rescans a scan cached under an older museSchema", record["todayTotalTokens"], 187, record)

# ------------------------------------------------ attribution records & pi

new_muse_home()


def attribution(owner_id, owner_type, input, cached, output, usage_id):
  rec = {"goal_attribution": {"mode": "none"}, "owner": {"owner_id": owner_id, "owner_type": owner_type, "requester_kind": "reminder",
         "run_id": "run-1", "session_id": "run-1"}, "quantity": {"cached_tokens": cached, "input_tokens": input, "main_llm_steps": 0,
         "output_tokens": output, "reasoning_tokens": 5, "reported": True, "unit": "tokens"}, "schema_version": 1,
         "usage_family": "provider", "usage_id": usage_id}
  return {"schema_version": 1, "id": "rec-" + usage_id, "recorded_at": NOW_US, "record_type": "event", "payload_type": "runtime.session",
          "payload": {"event": {"kind": "goal_usage_attribution", "record": rec}, "kind": "run", "run_id": "run-1"}}


skill_reminder = attribution("child-skill", "reminder_child", 4000, 400, 40, "usage-skill")
session("sess-C",
        {"recorded_at": NOW_US, "payload": {"kind": "metadata", "record": {"model_id": "muse-spark-1.3-contributor", "provider_id": "meta"}}},
        completion("muse-spark-1.3-contributor", input=1000, output=10, cache_read=100),
        attribution("main-root", "main_root", 1000, 100, 10, "usage-main"),
        attribution("child-logged", "reminder_child", 2000, 200, 20, "usage-logged"),
        skill_reminder,
        {"id": "frame-1", "children": [{"record_json": json.dumps(skill_reminder)}]})
session("sess-C/subagent/child-logged",
        completion("muse-spark-1.3-contributor", input=2000, output=20, cache_read=200),
        attribution("child-logged", "reminder_child", 2000, 200, 20, "usage-logged-call"))
record = muse()
# Main 1010 + logged child 2020 + skill reminder 4040 = 7070.
expect("Muse counts unlogged child attribution records once with no prompt and rolls up logged subagents",
       pick(record, "todayTotalTokens", "todayPrompts", "todaySessions") | {"cached": record["modelUsage"]["muse-spark-1.3-contributor"]["cacheReadInputTokens"]},
       {"todayTotalTokens": 7070, "todayPrompts": 2, "todaySessions": 1, "cached": 700}, record)

# pi sessions count on Meta's provider alone (never Zen).
new_muse_home()
prompt = pi_reply("meta", 5000, id="user", model="muse-spark")
prompt["message"]["role"] = "user"
write_pi_session(home() / ".pi" / "agent" / "sessions" / "p" / "a.jsonl", [
  prompt,
  pi_reply("meta", 10, id="meta", model="muse-spark"),
  pi_reply("opencode", 5000, id="zen", model="muse-spark"),
])
record = muse()
expect("Muse counts Meta's pi replies alone", [record["todayTotalTokens"], record["totalPrompts"]], [10, 1], record)

# Corrupt opencode DB and unreadable native session serve partial stats uncached.
new_muse_home()
session("sess-native", completion("native-model", input=30, output=3))
(data_home() / "opencode").mkdir(parents=True)
(data_home() / "opencode" / "opencode.db").write_text("not a database")
record = muse()
again = collect("muse")
expect("Muse serves native stats past a corrupt opencode database, uncached",
       [record["todayTotalTokens"], record["ready"], again["todayTotalTokens"], scan_cache_files("muse")], [33, True, 33, []], record)

if os.geteuid() != 0:
  new_muse_home()
  session("sess-readable", completion("native-model", input=30, output=3))
  unreadable = session("sess-unreadable", completion("native-model", input=500, output=50))
  unreadable.chmod(0)
  record = muse()
  again = collect("muse")
  unreadable.chmod(0o644)
  expect("Muse serves readable native sessions past an unreadable one, uncached",
         [record["todayTotalTokens"], again["todayTotalTokens"], scan_cache_files("muse")], [33, 33, []], record)
  record = collect("muse")
  expect("Muse counts the session once it can be read", record["todayTotalTokens"], 583, record)

# ------------------------------------------------------- scan cache contract

new_muse_home()


def add_session():
  add_session.count = getattr(add_session, "count", 0) + 1
  session(f"grown-{add_session.count}", completion("muse-spark", input=10))


check_scan_cache(Adapter("muse", grow=add_session, pi_root=lambda: home() / ".pi" / "agent" / "sessions"))
PY
