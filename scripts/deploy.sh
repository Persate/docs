#!/usr/bin/env bash
# From the docs checkout on persate-fe. A missing SHA means the current main.
set -euo pipefail
umask 077

requested=${1:-}
if (( $# > 1 )) || [[ -n "$requested" && ! "$requested" =~ ^[0-9a-f]{40}$ ]]; then
  echo "usage: scripts/deploy.sh [<full-main-sha>]" >&2
  exit 2
fi
cd "$(git rev-parse --show-toplevel)"
exec 9>>"$HOME/.persate-docs-deploy.lock"
flock -w 600 9 || exit 75
git fetch --quiet origin main
sha=$(git rev-parse --verify 'origin/main^{commit}')
if [[ -n "$requested" && "$requested" != "$sha" ]]; then
  echo "Refusing an outdated job for $requested. Main is $sha." >&2
  exit 2
fi
old=$(git rev-parse HEAD)
if [[ $(git branch --show-current) != main ]] || ! git merge-base --is-ancestor "$old" "$sha" ||
   ! git diff --quiet HEAD --; then
  echo "The docs checkout has local changes or has diverged from main." >&2
  exit 2
fi

check() {
  local url=$1 headers
  headers=$(curl --silent --head --max-time 5 "$url" | tr -d '\r') || return 1
  grep -Eq '^HTTP/[^ ]+ 200( |$)' <<<"$headers" &&
    grep -Fxiq "X-Persate-Docs-Sha: $sha" <<<"$headers"
}

verify() {
  local i
  for i in {1..10}; do
    if check "http://127.0.0.1:3001/docs/" && check "https://persate.com/docs/" &&
       check "https://persate.com/docs/pl"; then
      echo "Verified $sha on both documentation languages after ${SECONDS}s"
      return 0
    fi
    if (( i < 10 )); then sleep 1; fi
  done
  echo "The live documentation did not confirm $sha" >&2
  return 1
}

if [[ "$old" == "$sha" && -f .next/DEPLOYED_SHA && $(cat .next/DEPLOYED_SHA) == "$sha" ]] &&
    check "http://127.0.0.1:3001/docs/"; then
  verify
  exit
fi

# Stage a local clone so the sitemap can still read each page's Git history.
# Keep the environment file private and leave all live dependencies in place.
temp=$(mktemp -d "$HOME/.docs-deploy.XXXXXXXX")
stage="$temp/new"
previous="$temp/old"
moving=false
finish() {
  local rc=$? item
  trap - EXIT INT TERM HUP
  if [[ "$moving" == true ]]; then
    echo "Switch failed. Restoring $old from $previous." >&2
    for item in .next .source node_modules; do
      if [[ -d "$previous/$item" ]]; then
        if [[ -d "$item" ]]; then mv "$item" "$temp/failed-$item"; fi
        mv "$previous/$item" "$item"
      fi
    done
    git reset --keep --quiet "$old"
    pm2 restart persate-docs --update-env 9>&-
    if [[ -f .next/DEPLOYED_SHA ]]; then
      sha=$old
      verify
    fi
    rc=1
  fi
  rm -rf -- "${temp:?}"
  exit "$rc"
}
trap finish EXIT
trap 'exit 130' INT TERM HUP
mkdir "$previous"
git clone --quiet --local --no-checkout . "$stage"
git -C "$stage" checkout --quiet --detach "$sha"
cp .env.production.local "$stage/.env.production.local"
(
  cd "$stage"
  npm ci --no-fund --no-audit --prefer-offline
  PERSATE_DOCS_SHA="$sha" npm run build
  test -s .next/BUILD_ID && test -s .next/required-server-files.js || exit 1
  printf '%s\n' "$sha" >.next/DEPLOYED_SHA
)
echo "Built $sha off the live path in ${SECONDS}s"
# Only replace a complete release. The previous directories stay here until
# both public routes confirm the requested SHA through the running process.
for item in .next .source node_modules; do
  test -d "$item" && test -d "$stage/$item" || exit 1
done
git diff --quiet HEAD --
[[ $(git rev-parse HEAD) == "$old" ]]
git merge --ff-only --quiet "$sha"
moving=true
for item in node_modules .source .next; do
  mv "$item" "$previous/$item"
  mv "$stage/$item" "$item"
done
pm2 restart persate-docs --update-env 9>&-
verify
moving=false
