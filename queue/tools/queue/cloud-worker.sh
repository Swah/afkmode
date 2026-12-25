#!/usr/bin/env bash
# afkmode cloud worker: how a queued task running in a provider's cloud sandbox hands its work to the queue
# host (README.md, "Cloud execution"). The host puts this file, with the values below filled in, into the
# message of the commit the session starts from; the worker's first command extracts and runs it.
#
#   start <commit>          check out the task's starting state, then save the work every few minutes
#   checkpoint [note]       save the work now
#   evidence <file>...      upload images or videos as GitHub attachments for the review comment
#   finish <result.json>    save the final work together with the result: the only way a task is delivered
#
# Work is saved as commits on one recovery ref, always fast-forward and never forced. The host takes a session
# off its task by moving that ref: the next save sees a tip it did not write, stops and says so.
set -u

REF='{REF}'
EVERY_MINUTES='{EVERY_MINUTES}'
REPOSITORY_ID='{REPOSITORY_ID}'
# With no change to save, a commit this old is repeated so the host sees the session is still alive.
ALIVE_SECONDS=840
LOOP_HOURS=12

export GIT_AUTHOR_NAME='afkmode cloud worker' GIT_AUTHOR_EMAIL='cloud-worker@afkmode.invalid'
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME" GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"

self="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
state="${TMPDIR:-/tmp}/afkmode-${REF//\//-}"
mkdir -p "$state" || exit 1

fail() { echo "CLOUD WORKER FAILED: $*" >&2; exit 1; }
stopped() { echo 'STOP: the queue host took this task back. Nothing more is saved; end your turn now.' >&2; exit 3; }

# A session may hold several repositories: after start, every call works in the task's own, wherever it is
# run from. File arguments stay relative to where the call was made.
here="$PWD"
root="$(cat "$state/root" 2>/dev/null)"
if [ "${1:-}" = start ] || [ -z "$root" ]; then root="$(git rev-parse --show-toplevel)" || fail 'run this inside the repository'; fi
cd "$root" || fail "cannot open $root"
from_here() { case "$1" in /*) printf '%s' "$1" ;; *) printf '%s/%s' "$here" "$1" ;; esac; }

remote_tip() { git ls-remote origin "refs/heads/$REF" 2>"$state/git.err" | cut -f1; return "${PIPESTATUS[0]}"; }

# save <message file> [force]: commits the exact working tree (untracked files included, ignored ones not)
# through a temporary index, so the worker's own index and HEAD stay as they are, and pushes it.
save() (
  if command -v flock >/dev/null 2>&1; then exec 9>"$state/lock"; flock -w 180 9 || fail 'another save is stuck'; fi
  [ -e "$state/stopped" ] && stopped
  parent="$(cat "$state/tip" 2>/dev/null)" || fail 'run start first'
  cp "$(git rev-parse --git-path index)" "$state/index" || exit 1
  GIT_INDEX_FILE="$state/index" git add -A 2>"$state/git.err" || fail "git add: $(cat "$state/git.err")"
  tree="$(GIT_INDEX_FILE="$state/index" git write-tree)" || fail 'git write-tree'
  age=$(( $(date +%s) - $(cat "$state/saved" 2>/dev/null || echo 0) ))
  if [ "${2:-}" != force ] && [ "$tree" = "$(git rev-parse "$parent^{tree}")" ] && [ "$age" -lt "$ALIVE_SECONDS" ]; then exit 0; fi
  commit="$(git commit-tree "$tree" -p "$parent" -F "$1")" || fail 'git commit-tree'
  for try in 1 2 3 4; do
    if tip="$(remote_tip)"; then
      if [ "$tip" = "$commit" ]; then echo "$commit" >"$state/tip"; date +%s >"$state/saved"; exit 0; fi
      # Moved (the host took the task back) or gone (the issue is closed): never recreate or overwrite it.
      if [ "$tip" != "$parent" ]; then touch "$state/stopped"; stopped; fi
      if git push -q origin "$commit:refs/heads/$REF" 2>"$state/git.err"; then
        echo "$commit" >"$state/tip"; date +%s >"$state/saved"; exit 0
      fi
    fi
    sleep $((try * 4))
  done
  fail "could not push to $REF: $(tail -n 5 "$state/git.err")"
)

run_loop() {
  echo $$ >"$state/loop.pid"
  printf 'cloud checkpoint (automatic)\n' >"$state/loop.message"
  local end=$((SECONDS + LOOP_HOURS * 3600))
  while [ "$SECONDS" -lt "$end" ]; do
    sleep $((EVERY_MINUTES * 60))
    save "$state/loop.message" >/dev/null 2>&1
    [ $? -eq 3 ] && exit 0
  done
}

stop_loop() {
  [ -f "$state/loop.pid" ] && kill "$(cat "$state/loop.pid")" 2>/dev/null
  rm -f "$state/loop.pid"
}

# A sandbox may end a background command after a while: every call of this script starts it again.
ensure_loop() {
  [ -f "$state/loop.pid" ] && kill -0 "$(cat "$state/loop.pid")" 2>/dev/null && return 0
  local detach=''
  command -v setsid >/dev/null 2>&1 && detach=setsid
  nohup $detach bash "$self" loop >/dev/null 2>&1 </dev/null &
  echo $! >"$state/loop.pid"
}

# The size of this session's context, from Claude Code's own transcript: the host resumes a session only
# while it is small. Unknown (0) for other tools.
context_tokens() {
  command -v python3 >/dev/null 2>&1 || { echo 0; return; }
  python3 - <<'PY' 2>/dev/null || echo 0
import glob, json, os
files = glob.glob(os.path.expanduser('~/.claude/projects/*/*.jsonl'))
tokens = 0
if files:
    with open(max(files, key=os.path.getmtime), encoding='utf-8', errors='replace') as lines:
        for line in lines:
            if '"usage"' not in line:
                continue
            try:
                usage = json.loads(line)['message']['usage']
            except (ValueError, KeyError, TypeError):
                continue
            tokens = sum(int(usage.get(k) or 0) for k in ('input_tokens', 'cache_read_input_tokens', 'cache_creation_input_tokens'))
print(tokens)
PY
}

case "${1:-}" in
  start)
    expected="${2:?start needs the commit the host named}"
    stop_loop
    rm -f "$state/stopped" "$state/evidence"
    git fetch -q origin "refs/heads/$REF" 2>"$state/git.err" || fail "could not fetch $REF: $(cat "$state/git.err")"
    [ "$(git rev-parse FETCH_HEAD)" = "$expected" ] || fail 'the queue already took this task back'
    marker="$(git rev-parse --absolute-git-dir)/afkmode-cloud"
    if [ ! -e "$marker" ]; then
      # What the environment's setup left untracked in the clone belongs to the sandbox, never to the task.
      # File by file: a folder pattern would also hide what the task adds to that folder.
      git -c core.quotePath=false ls-files --others --exclude-standard | sed 's/[][*?\\]/\\&/g; s/^/\//' >>"$(git rev-parse --git-path info/exclude)"
      touch "$marker" || fail 'the repository is read-only'
    fi
    git checkout -q -f --detach "$expected" 2>"$state/git.err" || fail "could not check out the start: $(cat "$state/git.err")"
    git clean -fdq
    if git grep -q 'filter=lfs' -- '.gitattributes' '*/.gitattributes' 2>/dev/null; then
      if git lfs version >/dev/null 2>&1; then git lfs install --local >/dev/null; git lfs pull || echo 'WARNING: git lfs pull failed; some assets are pointer files.'
      else echo 'WARNING: Git LFS is not installed here, so LFS assets are pointer files. Do not edit them.'; fi
    fi
    echo "$expected" >"$state/tip"
    pwd >"$state/root"
    printf 'queue-cloud-start-v1:%s\n' "${CLAUDE_CODE_REMOTE_SESSION_ID:-}" >"$state/message"
    save "$state/message" force || exit $?
    ensure_loop
    echo "Ready. Your work is saved to $REF every $EVERY_MINUTES minutes."
    ;;
  checkpoint)
    shift
    printf 'cloud checkpoint: %s\n' "${*:-in progress}" >"$state/message"
    ensure_loop
    save "$state/message" force || exit $?
    echo 'Saved.'
    ;;
  evidence)
    shift
    case "${GH_TOKEN:-}" in ''|proxy-injected) fail 'no GitHub token of the owner in this environment (GH_TOKEN), so evidence cannot be attached; say so in limitations' ;; esac
    failed=0
    for file in "$@"; do
      file="$(from_here "$file")"
      name="$(basename "$file" | sed 's/[^A-Za-z0-9._-]/_/g')"
      case "$(printf '%s' "${name##*.}" | tr '[:upper:]' '[:lower:]')" in
        png) type=image/png ;; jpg|jpeg) type=image/jpeg ;; gif) type=image/gif ;; webp) type=image/webp ;; svg) type=image/svg%2Bxml ;;
        mp4) type=video/mp4 ;; mov) type=video/quicktime ;; webm) type=video/webm ;;
        *) echo "$file: only images and videos can be attached" >&2; failed=1; continue ;;
      esac
      # The request `gh issue comment --attach` makes. Its comment needs GraphQL, which Claude's sandbox
      # refuses, so the host posts the comment. The token goes in on stdin, never on a command line.
      reply="$(printf 'header = "Authorization: Bearer %s"\n' "$GH_TOKEN" | curl -sS --max-time 300 --config - -X POST \
        -H 'Content-Type: application/octet-stream' -H 'Accept: application/vnd.github+json' --data-binary "@$file" \
        "https://uploads.github.com/user-attachments/assets?name=$name&content_type=${type/\//%2F}&repository_id=$REPOSITORY_ID" 2>&1)"
      url="$(printf '%s' "$reply" | grep -o 'https://github\.com/user-attachments/assets/[0-9a-f-]*' | head -n 1)"
      if [ -n "$url" ]; then echo "$url $name" >>"$state/evidence"; echo "Attached $name"
      else echo "$file was not accepted: $(printf '%s' "$reply" | head -c 300)" >&2; failed=1; fi
    done
    exit "$failed"
    ;;
  finish)
    result="$(from_here "${2:?finish needs the result file}")"
    if command -v python3 >/dev/null 2>&1; then
      python3 -c 'import json,sys; json.load(open(sys.argv[1], encoding="utf-8"))' "$result" || fail 'the result is not valid JSON; fix it and run finish again'
    fi
    stop_loop
    {
      printf 'queue-cloud-result-v1:%s\n' "$(base64 <"$result" | tr -d '\r\n')"
      printf 'queue-cloud-context-v1:%s\n' "$(context_tokens)"
      [ -s "$state/evidence" ] && printf 'queue-cloud-evidence-v1:%s\n' "$(base64 <"$state/evidence" | tr -d '\r\n')"
    } >"$state/message"
    save "$state/message" force || exit $?
    echo 'Delivered to the queue host.'
    ;;
  loop) run_loop ;;
  *) fail 'use start, checkpoint, evidence or finish' ;;
esac
