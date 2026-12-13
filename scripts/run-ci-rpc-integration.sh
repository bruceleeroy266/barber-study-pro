#!/usr/bin/env bash
set -euo pipefail

# This runner owns only the throwaway Supabase stack on a hosted CI job.
if [[ ${GITHUB_ACTIONS:-} != true || ${ASCYN_CI_RUNNER_ENVIRONMENT:-} != github-hosted || ${ASCYN_TEST_ENVIRONMENT:-} != true || ${RUNNER_OS:-} != Linux ]]; then
  echo 'This certification runner requires a disposable GitHub-hosted Linux job.' >&2
  exit 1
fi
[[ -n ${GITHUB_WORKSPACE:-} && $PWD == "$GITHUB_WORKSPACE" ]]
grep -Fxq 'project_id = "ASCYN-PRO"' supabase/config.toml

verify_local_destinations() {
  node <<'NODE'
const api = new URL(process.env.NEXT_PUBLIC_SUPABASE_URL)
const db = new URL(process.env.TEST_DATABASE_URL)
if (api.href !== 'http://127.0.0.1:54321/' ||
    !['postgres:', 'postgresql:'].includes(db.protocol) ||
    !['127.0.0.1', 'localhost'].includes(db.hostname) ||
    db.port !== '54322' || db.pathname !== '/postgres' ||
    db.search || db.hash || !db.username || !db.password) {
  throw new Error('Unexpected destination for disposable certification database.')
}
NODE
}

verify_local_stack() {
  [[ $(docker inspect --format '{{.Name}} {{.State.Running}}' supabase_db_ASCYN-PRO) == '/supabase_db_ASCYN-PRO true' ]]
  [[ $(docker inspect --format '{{.Name}} {{.State.Running}}' supabase_kong_ASCYN-PRO) == '/supabase_kong_ASCYN-PRO true' ]]
}

suites=(
  direct-rpc
  sec-02a-cross-school
  sec-02b-role-boundaries
  sec-02c-disabled-revocation
  sec-02d-comprehensive-exam-revocation
)

verify_local_destinations
verify_local_stack
for suite in "${suites[@]}"; do
  # Recreate the whole stack so the auth gateway cannot retain stale addresses.
  # Discard fixtures with the volume, not by deleting evidence-linked users.
  verify_local_stack
  supabase stop --no-backup
  supabase start >/dev/null
  verify_local_stack

  (
    status_env=$(supabase status -o env)
    set -a
    source /dev/stdin <<< "$status_env"
    set +a
    export NEXT_PUBLIC_SUPABASE_URL="${API_URL:-${SUPABASE_URL:-}}"
    export NEXT_PUBLIC_SUPABASE_ANON_KEY="${PUBLISHABLE_KEY:-${ANON_KEY:-}}"
    export SUPABASE_SERVICE_ROLE_KEY="${SECRET_KEY:-${SERVICE_ROLE_KEY:-}}"
    export TEST_DATABASE_URL="${DB_URL:-}"
    verify_local_destinations
    export ASCYN_DISPOSABLE_RUNNER=true
    npx --no-install vitest run --config vitest.integration.config.ts "tests/integration/rls/$suite.test.ts"
  )
done
# The workflow's always-run cleanup discards the last disposable stack.
