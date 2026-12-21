#!/bin/sh

closed=$(git log -1 --pretty=%B | grep -oiE 'clos(e|es|ed)\s+#[0-9]+' | grep -oE '[0-9]+')

# pick the mentioned closed issue instead of the given
if test -n "$closed"; then
  issue=$closed
else
  issue=$1
fi

if test -z "$issue"; then
  echo "provide PR number that was merged"
  exit
fi

token=$(cat .github-token)

git push && \
  curl --silent -L \
  -H "Accept: application/vnd.github+json" \
  -H "Authorization: Bearer $token" \
  -H "X-GitHub-Api-Version: 2022-11-28" \
  https://api.github.com/repos/curl/curl/issues/$issue/comments \
  -d '{"body":"Thanks, merged!"}' --out-null && \
  echo "Thanked in $issue"
