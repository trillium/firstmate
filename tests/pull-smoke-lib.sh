#!/usr/bin/env bash
# tests/pull-smoke-lib.sh - the pull-queue end-to-end smoke flow, shared by
# tests/fm-pull-smoke.test.sh (stub agent, always runs) and
# tests/fm-pull-claude-live-e2e.test.sh (headless claude on this host's own
# login, opt-in). Source it after tests/lib.sh.
#
# The flow uses a throwaway local bare git repository as the fork, the fake
# queue store, a trivial task, and a PR opener that only records its request:
# no network, no GitHub, no upstream. GIT_ALLOW_PROTOCOL=file makes git refuse
# every transport but a local path, so a stray remote could not be reached even
# by mistake. Nothing here prints or copies a token, and the agent's own output
# stays in the worker's private log.
#
# PULL_SMOKE_PERMISSION_MODE=auto selects claude's auto permission mode for the
# built-in agent (the flow writes it to the throwaway home's
# config/claude-permission-mode); unset keeps the worker's default.
#
# pull_smoke_flow <agent-mode> [<proof-dir>]
#   agent-mode  stub   a scripted agent that does the trivial task
#               claude the worker's built-in agent: headless claude on this host
#   proof-dir   optional: write the worker transcript, status log, store record
#               and the pushed commit here (still no environment, no token)

pull_smoke_flow() {
  local mode=$1 proof=${2:-}
  local tmp remote seed home state data config store repo_map out sid head msg worker_out=""
  tmp=$(fm_test_tmproot fm-pull-smoke)
  remote="$tmp/fork.git"; seed="$tmp/seed"
  home="$tmp/home"; state="$home/state"; data="$home/data"; config="$home/config"
  store="$tmp/store"
  mkdir -p "$state" "$data" "$config" "$home/projects"
  touch "$state/.last-watcher-beat"
  printf '%s\n' manual > "$config/backlog-backend"
  # The built-in agent reads config/claude-permission-mode (bypass by default).
  [ -z "${PULL_SMOKE_PERMISSION_MODE:-}" ] || printf '%s\n' "$PULL_SMOKE_PERMISSION_MODE" > "$config/claude-permission-mode"
  fm_git_identity
  fm_git_init_commit "$seed"
  git clone -q --bare "$seed" "$remote"
  repo_map="$tmp/pull-repos"
  printf 'demo file://%s\n' "$remote" > "$repo_map"
  local main_sha
  main_sha=$(git -C "$remote" rev-parse refs/heads/main)

  cat > "$tmp/intent.md" <<'EOF'
Create a file named hello.txt at the repository root containing exactly one line: hello from the pull queue.
Commit it on the current branch with the commit message: Add hello.txt
EOF
  cat > "$tmp/spec.md" <<'EOF'
Add only hello.txt and make a single commit.
Change nothing else.
EOF
  cat > "$tmp/agent.sh" <<'SH'
#!/usr/bin/env bash
printf 'hello from the pull queue\n' > hello.txt
git add hello.txt
git commit -q -m "Add hello.txt"
SH
  cat > "$tmp/opener.sh" <<'SH'
#!/usr/bin/env bash
printf '%s|%s|%s|%s\n' "$FM_PULL_TASK" "$FM_PULL_BRANCH" "$FM_PULL_BASE" "$FM_PULL_TITLE" >> "$PULL_SMOKE_PRLOG"
echo "https://pr.invalid/demo/pull/1"
SH
  chmod +x "$tmp/agent.sh" "$tmp/opener.sh"

  local -a env_prefix=(
    FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data" FM_CONFIG_OVERRIDE="$config"
    FM_PULL_STORE="$ROOT/tests/pull-fake-store.sh" FM_PULL_FAKE_DIR="$store"
    GIT_ALLOW_PROTOCOL=file PULL_SMOKE_PRLOG="$tmp/prlog"
  )
  local -a worker_env=(
    FM_PULL_REPOS="$repo_map" FM_PULL_WORKER=smoke-machine FM_PULL_WORK_ROOT="$tmp/work"
    FM_PULL_PR_OPENER="$tmp/opener.sh" FM_PULL_TTL=120 FM_PULL_HEARTBEAT=20 FM_PULL_TICK=1
    FM_PULL_AGENT_TIMEOUT="${PULL_SMOKE_AGENT_TIMEOUT:-600}"
  )
  [ "$mode" != stub ] || worker_env+=(FM_PULL_AGENT="$tmp/agent.sh")

  # 1. firstmate side: queue the task.
  out=$(env "${env_prefix[@]}" bash "$ROOT/bin/fm-pull.sh" enqueue --task smoke-1 --repo demo \
    --intent "$tmp/intent.md" --spec "$tmp/spec.md" --title "Add hello.txt" 2>&1) || fail "enqueue failed: $out"
  assert_contains "$out" "queued: smoke-1 as q1" "the task is queued"
  sid=q1
  assert_equals "q1" "$(env "${env_prefix[@]}" bash "$ROOT/tests/pull-fake-store.sh" ready)" "the queued task is ready"

  # 2. machine side: one worker pass claims it, runs the agent, pushes, opens the PR.
  out=$(env "${env_prefix[@]}" "${worker_env[@]}" bash "$ROOT/bin/fm-pull-worker.sh" once 2>&1) \
    || fail "the worker pass failed: $out"
  worker_out=$out
  assert_contains "$out" "q1 claimed by smoke-machine" "the worker claimed the task with a lease"
  assert_contains "$out" "q1 done: pr=https://pr.invalid/demo/pull/1 branch=fm/smoke-1" "the worker reported a finished task"

  # 3. the delivery: branch on the fork with the agent's commit, base untouched.
  head=$(git -C "$remote" rev-parse refs/heads/fm/smoke-1) || fail "fm/smoke-1 must be on the fork"
  assert_equals "$main_sha" "$(git -C "$remote" rev-parse refs/heads/main)" "the fork's base branch is untouched"
  assert_equals "hello from the pull queue" "$(git -C "$remote" show refs/heads/fm/smoke-1:hello.txt)" "the pushed commit carries hello.txt"
  assert_equals "$main_sha" "$(git -C "$remote" rev-parse "refs/heads/fm/smoke-1~1")" "the branch is one commit past main"
  msg=$(git -C "$remote" log -1 --format=%B refs/heads/fm/smoke-1)
  assert_not_contains "$msg" "Co-Authored-By" "the pushed commit carries no agent attribution"
  assert_equals "smoke-1|fm/smoke-1|main|Add hello.txt" "$(cat "$tmp/prlog")" "the PR opener got the task, branch, base and title"
  assert_absent "$tmp/work/smoke-machine/$sid" "the worker's clone is cleaned up"

  # 4. back on the firstmate side: the result is visible and the sweeper has nothing to do.
  out=$(env "${env_prefix[@]}" bash "$ROOT/bin/fm-pull.sh" check smoke-1) || fail "check failed"
  assert_contains "$out" "PR https://pr.invalid/demo/pull/1 opened from fm/smoke-1" "check wakes firstmate with the PR"
  out=$(env "${env_prefix[@]}" bash "$ROOT/bin/fm-pull.sh" status smoke-1)
  assert_contains "$out" "status=done" "status shows the task done"
  assert_contains "$out" "attempts=1" "status shows one attempt"
  out=$(env "${env_prefix[@]}" bash "$ROOT/bin/fm-pull-sweep.sh" --no-reap 2>&1) || fail "sweep failed: $out"
  assert_equals "" "$out" "a finished task leaves the sweeper nothing to do"
  if grep -rIlE "$FM_PULL_TOKEN_RE" "$state" "$data" 2>/dev/null | grep -q .; then fail "no token-shaped string may reach the home's records"; fi

  if [ -n "$proof" ]; then
    mkdir -p "$proof"
    {
      echo "agent mode: $mode"
      echo "--- worker output (the agent's own output stays in its private log) ---"
      printf '%s\n' "$worker_out"
      echo "fork head: $head"
      echo "--- pushed commit ---"
      git -C "$remote" log -1 --format='%H%n%an <%ae>%n%B' refs/heads/fm/smoke-1
      echo "--- files on the branch ---"
      git -C "$remote" ls-tree -r --name-only refs/heads/fm/smoke-1
      echo "--- store record ---"
      env "${env_prefix[@]}" bash "$ROOT/tests/pull-fake-store.sh" show q1 | sed -n '1,/^--$/p'
      echo "--- firstmate status log ---"
      cat "$state/smoke-1.status"
      echo "--- queued task document header ---"
      env "${env_prefix[@]}" bash "$ROOT/tests/pull-fake-store.sh" show q1 | sed '1,/^--$/d' | sed '/^$/q'
    } > "$proof/smoke-$mode.txt"
  fi
  pass "smoke ($mode agent): queued, claimed with a lease, worked, pushed to a local fork, PR recorded, result visible"
}
