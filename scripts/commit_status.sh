#!/usr/bin/env bash
# Apply every recorded signal to the newest status.json and push the result.
#
# Where the signals come from: scripts/record_signal.sh leaves one ref per
# dispatch under refs/status-signals/. This script reads all of them, applies
# them to status.json in dispatch order together with the /livez probe, pushes,
# and only then deletes the refs it applied. Whichever run holds the lock
# therefore applies the signals of every run that was cancelled while it waited,
# and a run that fails before its push leaves the refs for the next run (the
# schedule runs every 5 minutes). A signal is gone only after it is on main.
#
# Why apply and push are one loop: apply_signals.py computes status.json from
# (the file as it is now) + (the recorded signals and the /livez probe). When
# the push is rejected, someone else has changed status.json since this run read
# it, and replaying our commit on top (git pull --rebase) conflicts on
# `updated_at` and `signals` every time. The commit is not worth keeping: drop
# it, take the new tip, read the refs again, and apply them to that file.
#
# Applying a signal twice is harmless (the second time changes nothing), and
# apply_signals.py ignores a signal that is older than what status.json already
# applied for the same alarm, so a ref that outlives its push is not a problem.
#
# Environment (all optional): LIVEZ_URL is read by apply_signals.py; REMOTE,
# BRANCH, SIGNAL_REF_NAMESPACE, MAX_ATTEMPTS and RETRY_SLEEP_MAX (seconds, 0 for
# none) are for the tests. The caller sets git user.name and user.email. The
# updater passes --require-github-tests and supplies GH_TOKEN for Actions REST.
set -euo pipefail

remote=${REMOTE:-origin}
branch=${BRANCH:-main}
ns=${SIGNAL_REF_NAMESPACE:-refs/status-signals}
max_attempts=${MAX_ATTEMPTS:-10}
sleep_max=${RETRY_SLEEP_MAX:-3}
require_tests=false
case "${1:-}" in
  --require-github-tests) require_tests=true ;;
  '') ;;
  *) printf 'Unknown option: %s\n' "$1" >&2; exit 2 ;;
esac

inbox=$(mktemp -d)
export SIGNAL_INBOX_DIR=$inbox
consumed=()
candidate_ref=''

clear_candidate() {
  if [ -n "$candidate_ref" ]; then
    if ! git push --quiet "$remote" ":$candidate_ref"; then
      echo "::warning::Could not remove temporary ref $candidate_ref"
    fi
    candidate_ref=''
  fi
}

trap 'clear_candidate; rm -rf "$inbox"' EXIT

# A GITHUB_TOKEN push does not trigger CI. Dispatch the existing Tests workflow
# on a temporary branch instead, then publish the very same commit, not a
# cherry-pick or a new merge commit. This is not a protection bypass.
run_candidate_tests() {
  local sha=$1 candidate=$2 run_id run jobs deadline remaining
  local repo=${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}
  local api=(gh api -H 'X-GitHub-Api-Version: 2026-03-10')
  git push --quiet "$remote" "$sha:refs/heads/$candidate" || return 1
  candidate_ref="refs/heads/$candidate"

  run_id=$("${api[@]}" -X POST "repos/$repo/actions/workflows/tests.yml/dispatches" -f "ref=$candidate" |
    jq -er '.workflow_run_id | select(type == "number" and . > 0)') || return 1
  echo "Testing $sha in https://github.com/$repo/actions/runs/$run_id"
  deadline=$((SECONDS + 240))
  # A newly dispatched run can be briefly unreadable. Retry GETs only;
  # dispatching again could start another run for the same candidate.
  while (( (remaining = deadline - SECONDS) > 0 )); do
    if run=$(timeout "$remaining" "${api[@]}" "repos/$repo/actions/runs/$run_id"); then
      if ! jq -e --arg sha "$sha" --arg branch "$candidate" \
        '.head_sha == $sha and .head_branch == $branch and .event == "workflow_dispatch"' <<<"$run" >/dev/null; then
        echo "Tests run does not match the candidate" >&2
        return 1
      fi
      if jq -e '.status == "completed"' <<<"$run" >/dev/null; then
        jq -e '.conclusion == "success"' <<<"$run" >/dev/null || return 1
        if (( (remaining = deadline - SECONDS) > 0 )) &&
          jobs=$(timeout "$remaining" "${api[@]}" "repos/$repo/actions/runs/$run_id/jobs") &&
          (( SECONDS < deadline )); then
          jq -e '[.jobs[] | select(.name == "tests")] | length == 1 and
            .[0].conclusion == "success" and
            any(.[0].steps[]; .name == "Run the tests" and .conclusion == "success")' <<<"$jobs" >/dev/null
          return $?
        fi
      fi
    fi
    remaining=$((deadline - SECONDS))
    (( remaining > 0 )) || break
    sleep "$(( remaining < 5 ? remaining : 5 ))"
  done
  echo "Timed out waiting for the exact candidate Tests run" >&2
  return 1
}

# Copy every recorded signal into $inbox and remember its ref.
read_inbox() {
  rm -f "$inbox"/*.json
  consumed=()
  # --prune: a ref another run deleted since the last attempt is not ours any more.
  git fetch --quiet --prune "$remote" "+${ns}/*:${ns}/*"
  local ref
  while IFS= read -r ref; do
    if ! git show "${ref}:signal.json" > "$inbox/${ref##*/}.json" 2>/dev/null; then
      # Nothing in it can be applied; consuming it keeps it from blocking the rest.
      echo "::warning::${ref} has no signal.json; discarding it"
      rm -f "$inbox/${ref##*/}.json"
    fi
    consumed+=("$ref")
  done < <(git for-each-ref --format='%(refname)' "$ns")
  echo "inbox: ${#consumed[@]} recorded signal(s)"
}

# Delete the refs that were applied (all in one atomic push, skipping any that
# are already gone).
drain_inbox() {
  if [ "${#consumed[@]}" -eq 0 ]; then
    return 0
  fi
  local ref present args
  for _ in 1 2 3; do
    present=$(git ls-remote "$remote" "${ns}/*" | awk '{print $2}')
    args=()
    for ref in "${consumed[@]}"; do
      if grep -qxF "$ref" <<<"$present"; then
        args+=(":${ref}")
      fi
    done
    if [ "${#args[@]}" -eq 0 ]; then
      return 0
    fi
    if git push --quiet --atomic "$remote" "${args[@]}"; then
      echo "applied and removed ${#args[@]} recorded signal(s)"
      return 0
    fi
  done
  echo "status.json is pushed, but the applied signals could not be removed; the next run applies them again (harmless)" >&2
  return 1
}

for attempt in $(seq 1 "$max_attempts"); do
  read_inbox
  python3 scripts/apply_signals.py

  if git diff --quiet -- status.json; then
    echo "status.json unchanged"
    drain_inbox
    exit 0
  fi

  git add status.json
  git commit --quiet -m "chore(status): refresh automated signals"
  sha=$(git rev-parse HEAD)
  if "$require_tests"; then
    candidate="status-ci/${GITHUB_RUN_ID:?}-${GITHUB_RUN_ATTEMPT:?}-${attempt}-${sha}"
    if ! run_candidate_tests "$sha" "$candidate"; then
      echo "Candidate Tests did not succeed for $sha; recorded signals stay for the next run" >&2
      exit 1
    fi
  fi

  if git push --quiet "$remote" "$sha:refs/heads/$branch"; then
    echo "pushed on attempt ${attempt}: $sha"
    drain_inbox
    exit 0
  fi

  clear_candidate
  echo "push rejected (attempt ${attempt}/${max_attempts}); applying the signals again on the new ${branch} tip"
  git fetch --quiet "$remote" "$branch"
  git reset --quiet --hard FETCH_HEAD
  if [ "$sleep_max" -gt 0 ]; then
    sleep $((RANDOM % sleep_max + 1))
  fi
done

echo "push failed after ${max_attempts} attempts; the recorded signals stay for the next run" >&2
exit 1
