#!/usr/bin/env bash
# Puts files on the release for a tag, creating it as a DRAFT if it doesn't exist yet. A person publishes the draft
# on GitHub (Releases > Edit > Publish release); until then the updaters (which read /releases/latest) can't see it.
#
#   scripts/release-draft.sh [--tag-push] [--dry-run] [--wait MINUTES] <tag> <file>...
#
#   --tag-push  the run was started by pushing the tag: replace the files even if they are already there
#   --dry-run   look the release up and say what would happen, change nothing (CI runs this on branches)
#   --wait N    wait up to N minutes for the other platform's workflow to create the release first
#   --replace-draft  while the release is still a draft, replace the files even if they are already there, so a
#               newer build for the same release (Android's own android/VERSION moves on between desktop releases)
#               is not skipped. A published release is never changed.
#
# Releases are looked up by listing them, because `gh release view <tag>` does not find drafts (a draft has no tag
# until it is published). Needs GH_TOKEN and GITHUB_REPOSITORY.
set -euo pipefail
TAG_PUSH=0; DRY=0; WAIT=0; REPLACE_DRAFT=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --tag-push) TAG_PUSH=1; shift ;;
    --dry-run) DRY=1; shift ;;
    --wait) WAIT="$2"; shift 2 ;;
    --replace-draft) REPLACE_DRAFT=1; shift ;;
    *) break ;;
  esac
done
TAG="$1"; shift
FILES=("$@")
R="$GITHUB_REPOSITORY"

# id and draft flag of the release (published or draft) for $TAG, or nothing
lookup() { gh api "repos/$R/releases?per_page=100" --paginate --jq ".[] | select(.tag_name == \"$TAG\") | \"\(.id) \(.draft)\"" | head -1; }

upload() {   # upload <release id> <files...>: replaces assets with the same name
  local id="$1"; shift
  for f in "$@"; do
    local name; name="$(basename "$f")"
    local old; old="$(gh api "repos/$R/releases/$id/assets?per_page=100" --jq ".[] | select(.name == \"$name\") | .id")"
    [[ -n "$old" ]] && gh api -X DELETE "repos/$R/releases/assets/$old" >/dev/null
    curl -fsS -X POST -H "Authorization: Bearer $GH_TOKEN" -H "Content-Type: application/octet-stream" \
      --data-binary @"$f" "https://uploads.github.com/repos/$R/releases/$id/assets?name=$name" >/dev/null
    echo "uploaded $name"
  done
}

FOUND="$(lookup)"
if [[ -z "$FOUND" && "$WAIT" -gt 0 ]]; then
  echo "No release for $TAG yet; waiting up to $WAIT minutes for the other workflow to create it."
  for _ in $(seq 1 "$WAIT"); do
    [[ "$DRY" == 1 ]] && break
    sleep 60; FOUND="$(lookup)"; [[ -n "$FOUND" ]] && break
  done
fi

if [[ -z "$FOUND" ]]; then
  echo "No release for $TAG: would create it as a draft with ${FILES[*]##*/}"
  [[ "$DRY" == 1 ]] && exit 0
  if ! gh release create "$TAG" "${FILES[@]}" --draft --target "${GITHUB_SHA:?}" --title "BoostBar $TAG" --generate-notes; then
    # the other workflow created it a moment ago: add to that one
    FOUND="$(lookup)"; [[ -n "$FOUND" ]] || exit 1
    upload "${FOUND%% *}" "${FILES[@]}"
  fi
  exit 0
fi

ID="${FOUND%% *}"; DRAFT="${FOUND##* }"
echo "Release $TAG found (id $ID, draft: $DRAFT)"
FIRST="$(basename "${FILES[0]}")"
if [[ "$REPLACE_DRAFT" == 1 && "$DRAFT" == "true" ]]; then
  echo "Still a draft: replacing ${FILES[*]##*/} with this build"
  [[ "$DRY" == 1 ]] && exit 0
  upload "$ID" "${FILES[@]}"
elif [[ "$TAG_PUSH" == 1 ]] || ! gh api "repos/$R/releases/$ID" --jq '.assets[].name' | grep -qx "$FIRST"; then
  echo "Would add ${FILES[*]##*/} to it"
  [[ "$DRY" == 1 ]] && exit 0
  upload "$ID" "${FILES[@]}"
else
  echo "Release $TAG already has $FIRST; bump VERSION to make a new one."
fi
