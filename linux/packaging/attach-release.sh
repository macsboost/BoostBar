#!/usr/bin/env bash
# Puts the Linux .deb (and its .sha256) on the GitHub release for this version. It never creates, publishes,
# edits or deletes a release, and never touches the Mac or Windows files: the Mac workflow (or windows.yml)
# makes the release; this only adds the two Linux files when they're missing.
#
#   linux/packaging/attach-release.sh [--dry-run] [--wait MINUTES]
#
# Runs for real only on a push of a v* tag or a push to main (GITHUB_EVENT_NAME=push). Anything else (a pull
# request, a manual run, another branch) logs that it skipped, then does a read-only dry run of the lookup.
# Releases are found by listing them, so a draft (PR #16's scripts/release-draft.sh makes drafts) is found too:
# `gh release view <tag>` can't see drafts. Needs GH_TOKEN and GITHUB_REPOSITORY.
set -euo pipefail
DRY=0; WAIT=60
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY=1; shift ;;
    --wait) WAIT="$2"; shift 2 ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done
R="$GITHUB_REPOSITORY"
VERSION="$(tr -d '[:space:]' < VERSION)"
FILES=()
for a in amd64 arm64; do
  DEB="build/linux/boostbar_${VERSION}_${a}.deb"
  FILES+=("$DEB" "$DEB.sha256")
done

if [[ "${GITHUB_EVENT_NAME:-}" == "push" && "${GITHUB_REF_TYPE:-}" == "tag" && "${GITHUB_REF_NAME:-}" == v* ]]; then
  TAG="$GITHUB_REF_NAME"
  # a tag for another version than VERSION: the .deb's name wouldn't match the release; leave it alone
  if [[ "$TAG" != "v$VERSION" ]]; then echo "Tag $TAG doesn't match VERSION $VERSION: not attaching"; exit 0; fi
elif [[ "${GITHUB_EVENT_NAME:-}" == "push" && "${GITHUB_REF_TYPE:-}" == "branch" && "${GITHUB_REF_NAME:-}" == "main" ]]; then
  TAG="v$VERSION"
else
  echo "Not a release ref (${GITHUB_EVENT_NAME:-local} on ${GITHUB_REF_NAME:-?}): skipping the release attach. Dry run of the lookup:"
  TAG="v$VERSION"; DRY=1; WAIT=0
fi
for f in "${FILES[@]}"; do [[ -f "$f" ]] || { echo "::error::$f is missing"; exit 1; }; done

# "<id> <draft>" of the release (published or draft) for $TAG, or nothing
lookup() { gh api "repos/$R/releases?per_page=100" --paginate --jq ".[] | select(.tag_name == \"$TAG\") | \"\(.id) \(.draft)\"" | head -1; }

FOUND="$(lookup)"
if [[ -z "$FOUND" && "$WAIT" -gt 0 ]]; then
  echo "No release for $TAG yet; waiting up to $WAIT minutes for the Mac or Windows workflow to create it."
  for _ in $(seq 1 "$WAIT"); do sleep 60; FOUND="$(lookup)"; [[ -n "$FOUND" ]] && break; done
fi
if [[ -z "$FOUND" ]]; then
  echo "No release for $TAG: not creating one (the Mac and Windows workflows do that). Nothing attached."
  exit 0
fi

ID="${FOUND%% *}"; DRAFT="${FOUND##* }"
echo "Release $TAG found (id $ID, draft: $DRAFT)"
HAVE="$(gh api "repos/$R/releases/$ID/assets?per_page=100" --paginate --jq '.[].name')"
for f in "${FILES[@]}"; do
  name="$(basename "$f")"
  if grep -qxF "$name" <<<"$HAVE"; then
    echo "$name is already on $TAG: leaving it alone"
    continue
  fi
  if [[ "$DRY" == 1 ]]; then echo "Would attach $name to $TAG"; continue; fi
  # uploads by release id (works for drafts); a 422 means another run attached it a moment ago
  code="$(curl -sS -o /tmp/attach.json -w '%{http_code}' -X POST -H "Authorization: Bearer $GH_TOKEN" \
    -H "Content-Type: application/octet-stream" --data-binary @"$f" \
    "https://uploads.github.com/repos/$R/releases/$ID/assets?name=$name")"
  case "$code" in
    201) echo "Attached $name to $TAG" ;;
    422) echo "$name was attached by another run just now: leaving it alone" ;;
    *) echo "::error::uploading $name failed (HTTP $code)"; cat /tmp/attach.json; exit 1 ;;
  esac
done
