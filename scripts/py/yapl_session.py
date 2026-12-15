# Pick the best yapl session id for a pane's workspace (select_yapl_session_id).
# Invoked as: python3 yapl_session.py <cwd> <process_start_epoch> <used_ids> <session_dir>...
# yapl stores one flat JSONL file per session under <workspace>/.yapl/sessions/;
# the header line is
#   {"type":"header","id":<file-stem>,"workspace":<abs path>,"created":<epoch-ms>}
# The session id is the FILE STEM (what `yapl --resume` accepts: exact id or
# unique prefix). The header workspace must equal the pane cwd, so sessions
# never leak across workspaces. Scoring mirrors select_jsonl_session.py:
# prefer ids not used by another pane, then a file touched around the process
# start, then a session created at/ before it, then the smallest |created -
# process_start| distance, then mtime.
# The broad `except Exception` guards below are deliberate (hence the noqa):
# this runs inside the save hook against files written by another process,
# and one unreadable or malformed file must be skipped, never propagated.
import glob
import json
import os
import sys

MAX_HEADER_BYTES = 1024 * 1024

cwd = sys.argv[1]
start_raw = sys.argv[2].strip()
used = {sid for sid in sys.argv[3].split("\t") if sid}
session_dirs = []
seen_dirs = set()
for session_dir in sys.argv[4:]:
    if not session_dir or not os.path.isdir(session_dir):
        continue
    key = os.path.abspath(session_dir)
    if key in seen_dirs:
        continue
    seen_dirs.add(key)
    session_dirs.append(session_dir)

# Absolute epoch of the assistant process start (empty when undeterminable).
try:
    process_start = float(start_raw) if start_raw else None
except ValueError:
    process_start = None


def read_header(path):
    with open(path, "rb") as f:
        first = f.readline(MAX_HEADER_BYTES + 1)
        second = f.readline(MAX_HEADER_BYTES + 1)
    for raw in (first, second if first else b""):
        if not raw or len(raw) > MAX_HEADER_BYTES:
            return None
        try:
            header = json.loads(raw.decode("utf-8"))
        except ValueError:
            continue
        if isinstance(header, dict) and header.get("type") == "header":
            return header
    return None


candidates = []
for session_dir in session_dirs:
    for path in glob.glob(os.path.join(session_dir, "*.jsonl")):
        try:
            header = read_header(path)
            if not header:
                continue
            workspace = header.get("workspace")
            if not isinstance(workspace, str) or not workspace or workspace != cwd:
                continue
            sid = os.path.splitext(os.path.basename(path))[0]
            if not sid:
                continue
            created = header.get("created")
            created_s = (
                created / 1000.0 if isinstance(created, (int, float)) else None
            )
            candidates.append((sid, created_s, os.path.getmtime(path)))
        except Exception:  # noqa: BLE001, S112
            continue

if not candidates:
    sys.exit(0)


def score(item):
    sid, created_at, mtime = item
    reused = sid in used
    if process_start is None:
        active = 0
        prior = 0
        distance = float("inf")
    else:
        active = 1 if mtime >= process_start - 300 else 0
        prior = 1 if created_at is not None and created_at <= process_start + 120 else 0
        distance = (
            abs(process_start - created_at) if created_at is not None else float("inf")
        )
    return (
        0 if reused else 1,
        active,
        prior,
        -distance,
        mtime,
    )


best = max(candidates, key=score)
print(best[0])