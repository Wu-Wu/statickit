#!/usr/bin/env bash
# update-watch: watch the upstreams of tarballs pinned in the Dockerfile.
#
# Compares ARG <TOOL>_VERSION with the upstream's latest GitHub release and
# acts by delta tier:
#   patch / minor -> branch update/<tool>-<ver> + PR (Dockerfile: VERSION+SHA256,
#                   sha recomputed from the downloaded release tarball).
#                   Merge by hand only, after green build+smoke on the PR.
#   major         -> issue (API compatibility is a human decision).
# Dedup: existing branch/open PR -> skip; closed unmerged PR for the same
# update -> "skip earlier" issue (once per branch, no more PRs spawned).
#
# Environment: GITHUB_TOKEN, GITHUB_REPOSITORY (owner/name), DRY_RUN=1 (plan
# only), BASE_BRANCH (defaults to the current branch), DOCKERFILE (path).
set -euo pipefail
if [ -z "${GITHUB_TOKEN:-}" ]; then
  printf 'missing env: %s\n' "GITHUB_TOKEN" >&2; exit 1
fi
if [ -z "${GITHUB_REPOSITORY:-}" ]; then
  printf 'missing env: %s (owner/name)\n' "GITHUB_REPOSITORY" >&2; exit 1
fi

API="${GITHUB_API_URL:-https://api.github.com}"
REPO="$GITHUB_REPOSITORY"
OWNER="${REPO_OWNER:-${REPO%%/*}}"
DRY_RUN="${DRY_RUN:-0}"
DOCKERFILE="${DOCKERFILE:-Dockerfile}"
REPO_DIR=$(cd "$(dirname "$DOCKERFILE")" && pwd)
BASE_BRANCH="${BASE_BRANCH:-$(git -C "$REPO_DIR" branch --show-current 2>/dev/null || echo main)}"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

log() { printf '%s\n' "$*"; }

api() { # api <path> [curl args...] -> stdout; HTTP code in API_CODE
  local path=$1; shift
  API_CODE=$(curl -sS -o "$TMP/resp" -w '%{http_code}' \
    -H "Authorization: Bearer $GITHUB_TOKEN" -H 'Accept: application/vnd.github+json' \
    "$API$path" "$@")
  cat "$TMP/resp"
}

sha256() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
  else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

# sync_readme <TOOL> <new-ver> <new-sha> — keep the README "Version pins"
# table in step with the Dockerfile bump (row "| <anchor> (label) | ... |";
# OpenSSL is capitalized there)
sync_readme() {
  local anchor rd expr
  anchor=$([ "$1" = OPENSSL ] && echo OpenSSL || echo "$1" | tr 'A-Z' 'a-z')
  rd="$REPO_DIR/README.md"
  [ -f "$rd" ] || return 0
  # single quotes to keep the backticks literal; placeholders substituted after
  expr='s#^\| (ANCHOR) \(([^)]*)\) \| [^|]* \| `[^`]*`.*#| \1 (\2) | VER | `SHA` |#'
  expr=${expr//ANCHOR/$anchor}; expr=${expr//VER/$2}; expr=${expr//SHA/$3}
  sed -E "$expr" -i "$rd"
}

# tool | upstream | release-tarball URL pattern (VER — version, VERu — underscores instead of dots)
upstreams() {
  echo 'JQ   | jqlang/jq          | https://github.com/jqlang/jq/releases/download/jq-VER/jq-VER.tar.gz'
  echo 'XZ   | tukaani-project/xz | https://github.com/tukaani-project/xz/releases/download/vVER/xz-VER.tar.gz'
  echo 'CURL | curl/curl          | https://github.com/curl/curl/releases/download/curl-VERu/curl-VER.tar.gz'
  echo 'OPENSSL | openssl/openssl | https://github.com/openssl/openssl/releases/download/openssl-VER/openssl-VER.tar.gz'
}

tag_to_version() {
  case "$1" in
    JQ)      echo "${2#jq-}" ;;
    XZ)      echo "${2#v}" ;;
    CURL)    echo "${2#curl-}" | tr _ . ;;
    OPENSSL) echo "${2#openssl-}" ;;
  esac
}

# <ver> -> "M N P suffix"; non-three-component format -> output = input
semver_split() { echo "$1" | sed -E 's/^([0-9]+)\.([0-9]+)\.([0-9]+)(.*)$/\1 \2 \3 \4/'; }

# tier <cur> <new> -> skip | patch | minor | major | odd
tier() {
  local c n cm mm pm sm cn mn pn sn
  c=$(semver_split "$1"); n=$(semver_split "$2")
  { [ "$c" != "$1" ] && [ "$n" != "$2" ]; } || { echo odd; return; }
  read -r cm mm pm sm <<<"$c"
  read -r cn mn pn sn <<<"$n"
  # downgrade (pinned is newer than latest — prerelease etc.) — leave alone
  if [ "$cm" -gt "$cn" ] ||
     { [ "$cm" -eq "$cn" ] && [ "$mm" -gt "$mn" ]; } ||
     { [ "$cm" -eq "$cn" ] && [ "$mm" -eq "$mn" ] && [ "$pm" -gt "$pn" ]; }; then
    echo skip; return
  fi
  [ "$cm" -lt "$cn" ] && { echo major; return; }
  [ "$mm" -lt "$mn" ] && { echo minor; return; }
  [ "$pm" -lt "$pn" ] && { echo patch; return; }
  # numbers equal: a letter suffix (openssl 3.0.12a) = security patch
  [ "$sm" = "$sn" ] && { echo skip; return; }
  case "$sn" in
    ''|*[0-9]*) echo odd ;;
    *) echo patch ;;
  esac
}

# create_pr <tool-lower> <old> <new> <tier> <old-sha> <new-sha>
create_pr() {
  local tool=$1 old=$2 new=$3 tr=$4 osha=$5 nsha=$6
  local branch="update/$1-$3" st body
  st=$(api "/repos/$REPO/pulls?state=all&per_page=100&head=$OWNER:$branch" |
       jq -r '.[0].state // empty')
  if [ "$st" = open ]; then log "$tool: PR already open — skipping"; return; fi
  if [ "$st" = closed ]; then
    [ "$DRY_RUN" = 1 ] && { log "DRY: would create an issue about the closed PR"; return; }
    api "/repos/$REPO/issues" -X POST -d "$(jq -n \
      --arg t "update skipped earlier: $tool $old -> $new" \
      --arg b "A PR to \`$new\` was opened and closed without merging. Decision stands — close this issue; changed your mind — bump manually." \
      '{title:$t, body:$b}')" >/dev/null
    log "$tool: PR was closed before -> reminder issue"; return
  fi
  body="Upstream released \`$new\` (pinned \`$old\`; delta tier: **$tr**).

| | before | after |
|---|---|---|
| version | \`$old\` | \`$new\` |
| sha256 | \`$osha\` | \`$nsha\` |

sha256 recomputed from the downloaded upstream release tarball.
The build and smoke run on this PR are the only checks; merge by hand only
after both arches go green. No automatic merging."
  [ "$DRY_RUN" = 1 ] && { log "DRY: would create PR $branch ($tr)"; return; }
  api "/repos/$REPO/pulls" -X POST -d "$(jq -n \
    --arg t "build($tool): $old -> $new" --arg h "$branch" --arg b "$body" \
    '{title:$t, head:$h, base:env.BASE_BRANCH, body:$b}')" |
    jq -r '"  PR #" + (.number|tostring)' 2>/dev/null || log "  PR not created (HTTP $API_CODE)"
}

while IFS='|' read -r tool upstream url_tpl; do
  tool=$(echo "$tool" | tr -d ' '); upstream=$(echo "$upstream" | tr -d ' ')
  url_tpl=$(echo "$url_tpl" | tr -d ' ')
  [ -n "$tool" ] || continue
  pinned=$(sed -nE "s/^ARG ${tool}_VERSION=([0-9A-Za-z._-]+).*/\1/p" "$DOCKERFILE")
  pinned_sha=$(sed -nE "s/^ARG ${tool}_SHA256=([0-9a-f]+).*/\1/p" "$DOCKERFILE")
  [ -n "$pinned" ] || { log "$tool: version not found in $DOCKERFILE"; continue; }
  tag=$(api "/repos/$upstream/releases/latest" | jq -r .tag_name)
  { [ -n "$tag" ] && [ "$tag" != null ]; } || { log "$tool: $upstream did not return releases/latest"; continue; }
  new=$(tag_to_version "$tool" "$tag")
  tr=$(tier "$pinned" "$new")
  log "$tool: pinned=$pinned latest=$new -> $tr"
  case "$tr" in skip) continue ;; esac

  tool_l=$(echo "$tool" | tr 'A-Z' 'a-z')
  if [ "$tr" = odd ]; then log "$tool: could not parse format '$new' — needs a manual check"; continue; fi

  if [ "$tr" = major ]; then
    title="update available: $tool_l $pinned -> $new (major)"
    dup=$(api "/repos/$REPO/issues?state=open&per_page=100" |
          jq -r --arg t "$title" '[.[] | select(.title==$t)][0].number // empty')
    [ -n "$dup" ] && { log "$tool: issue #$dup already open"; continue; }
    [ "$DRY_RUN" = 1 ] && { log "DRY: would create issue: $title"; continue; }
    api "/repos/$REPO/issues" -X POST -d "$(jq -n --arg t "$title" \
      --arg b "Upstream [$upstream](https://github.com/$upstream) released \`$new\`; pinned \`$pinned\`. Major: compatibility is verified by hand, an auto PR is deliberately not created." \
      '{title:$t, body:$b, labels:["enhancement"]}')" >/dev/null
    log "$tool: issue created"; continue
  fi

  # patch | minor -> bump PR
  branch="update/${tool_l}-${new}"
  ref_code=$(curl -sS -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $GITHUB_TOKEN" \
    "$API/repos/$REPO/git/ref/heads/$branch")
  if [ "$ref_code" = 200 ]; then log "$tool: branch $branch already exists — skipping"; continue; fi
  tarurl=${url_tpl//VERu/$(echo "$new" | tr . _)}; tarurl=${tarurl//VER/$new}
  if [ "$DRY_RUN" = 1 ]; then log "DRY: branch $branch; tarball $tarurl"; continue; fi
  curl -sSLf --max-time 120 -o "$TMP/pkg.tar.gz" "$tarurl" || { log "$tool: failed to download $tarurl"; continue; }
  nsha=$(sha256 "$TMP/pkg.tar.gz")

  git -C "$REPO_DIR" fetch -q origin "$BASE_BRANCH" 2>/dev/null || true
  git -C "$REPO_DIR" checkout -q -b "$branch" "origin/$BASE_BRANCH" 2>/dev/null \
    || git -C "$REPO_DIR" checkout -q -b "$branch"
  sed -E "s|^ARG ${tool}_VERSION=.*|ARG ${tool}_VERSION=${new}|" -i "$DOCKERFILE"
  sed -E "s|^ARG ${tool}_SHA256=.*|ARG ${tool}_SHA256=${nsha}|" -i "$DOCKERFILE"
  sync_readme "$tool" "$new" "$nsha"
  git -C "$REPO_DIR" -c user.name='update-watch' -c user.email='update-watch@users.noreply.github.com' \
    commit -q -am "build($tool_l): $pinned -> $new (upstream $tr)"
  git -C "$REPO_DIR" push -q "https://x-access-token:${GITHUB_TOKEN}@github.com/${REPO}.git" "$branch" ||
    { log "$tool: failed to push $branch"; git -C "$REPO_DIR" checkout -q "$BASE_BRANCH"; continue; }
  create_pr "$tool_l" "$pinned" "$new" "$tr" "$pinned_sha" "$nsha"
  git -C "$REPO_DIR" checkout -q "$BASE_BRANCH"
done <<EOF
$(upstreams)
EOF
