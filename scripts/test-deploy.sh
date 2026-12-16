#!/usr/bin/env bash
# Real clones, fast-forwards and filesystem swaps. No SSH, PM2 or network.
set -euo pipefail

src=$(cd "$(dirname "$0")" && pwd)
scratch=$(mktemp -d)
trap 'rm -rf -- "${scratch:?}"' EXIT
export HOME=$scratch
export PATH="$scratch/bin:$PATH"
mkdir "$scratch/bin"
cat >"$scratch/bin/npm" <<'STUB'
#!/usr/bin/env bash
set -eu
test -f .env.production.local
case "$1" in
  ci) mkdir node_modules .source; git rev-parse HEAD >node_modules/revision ;;
  run)
    test "$2" = build
    test "$PERSATE_DOCS_SHA" = "$(git rev-parse HEAD)"
    test -f "$HOME/live/.next/BUILD_ID"
    echo build >>"$HOME/builds"
    test "${FAILURE:-}" != build
    mkdir .next
    echo "$PERSATE_DOCS_SHA" >.next/BUILD_ID
    if [[ ${FAILURE:-} != partial ]]; then echo ok >.next/required-server-files.js; fi ;;
  *) exit 2 ;;
esac
STUB
cat >"$scratch/bin/pm2" <<'STUB'
#!/usr/bin/env bash
set -eu
test "$*" = "restart persate-docs --update-env"
git rev-parse HEAD >>"$HOME/restarts"
[[ ${FAILURE:-} != restart || -e "$HOME/retried" ]] || { touch "$HOME/retried"; exit 1; }
STUB
cat >"$scratch/bin/curl" <<'STUB'
#!/usr/bin/env bash
set -eu
sha=$(cat .next/BUILD_ID)
code=200
if [[ ${FAILURE:-} == wrong && ${!#} == https://persate.com/docs/pl ]]; then sha=stale; fi
if [[ ${FAILURE:-} == down && ${!#} == https://persate.com/docs/ ]]; then code=502; fi
printf 'HTTP/2 %s\r\nx-persate-docs-sha: %s\r\n\r\n' "$code" "$sha"
STUB
printf '#!/usr/bin/env bash\nexit 0\n' >"$scratch/bin/sleep"
chmod +x "$scratch"/bin/*
git init -q -b main "$scratch/origin"
cd "$scratch/origin"
git config user.name "Deploy fixture"
git config user.email "fixture@example.invalid"
echo first >page
git add page
git commit -qm first
old=$(git rev-parse HEAD)
git clone -q . "$scratch/live"
echo second >page
git commit -qam second
sha=$(git rev-parse HEAD)
cd "$scratch/live"
mkdir .next .source node_modules
touch .env.production.local
echo "$old" >.next/BUILD_ID
echo "$old" >node_modules/revision

expect_failure() {
  if bash "$src/deploy.sh" "$@" >"$scratch/log" 2>&1; then
    echo "Expected a refusal for $*" >&2
    exit 1
  fi
  test "$(git rev-parse HEAD)" = "$old"
  test "$(cat .next/BUILD_ID)" = "$old"
  test "$(cat node_modules/revision)" = "$old"
  test -f .env.production.local
  test -d .source
}

expect_failure invalid
expect_failure "$old"
echo pending >page
expect_failure "$sha"
test "$(cat page)" = pending
git restore page
test ! -e "$scratch/builds"
FAILURE=build expect_failure "$sha"
FAILURE=partial expect_failure "$sha"
test ! -e "$scratch/restarts"
for problem in restart wrong down; do
  FAILURE=$problem expect_failure "$sha"
  test "$(tail -1 "$scratch/restarts")" = "$old"
done
test "$(wc -l <"$scratch/restarts")" -eq 6
bash "$src/deploy.sh" "$sha"
test "$(git rev-parse HEAD)" = "$sha"
test "$(cat .next/DEPLOYED_SHA)" = "$sha"
test "$(cat node_modules/revision)" = "$sha"
test "$(tail -1 "$scratch/restarts")" = "$sha"
bash "$src/deploy.sh" "$sha"
test "$(wc -l <"$scratch/builds")" -eq 6
test "$(wc -l <"$scratch/restarts")" -eq 7
test -z "$(find "$scratch" -maxdepth 1 -name '.docs-deploy.*' -print)"
echo "Passed stale jobs, local changes, failed and partial builds, restart failure, stale and failed HTTP, switch and retry"
