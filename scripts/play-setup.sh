#!/usr/bin/env bash
# One-time Google Cloud setup for the automatic Google Play uploads (docs/google-play.md). Run it in Google Cloud Shell,
# signed in as the owner of the Play Console account:
#
#   bash play-setup.sh [an existing project's id]
#
# It makes a service account and lets one workflow, google-play.yml on this repository's main branch, act as it. No
# key or password is made, so there is nothing to keep secret. Safe to run again: what is already there is kept.
set -euo pipefail

REPO=macsboost/BoostBar
REPO_ID=1466522948          # the number, so a repository that later takes the same name gets nothing
WORKFLOW=.github/workflows/google-play.yml
POOL=github PROVIDER=boostbar ACCOUNT=play-uploads

say() { printf '\n== %s\n' "$*"; }
q() { gcloud --quiet "$@"; }

PROJECT="${1:-}"
if [[ -z "$PROJECT" ]]; then
  PROJECT="$(q projects list --filter='projectId:boostbar-play-* AND lifecycleState:ACTIVE' --format='value(projectId)' --limit=1)"
fi
if [[ -z "$PROJECT" ]]; then
  PROJECT="boostbar-play-$(printf '%06d' $(( (RANDOM * 32768 + RANDOM) % 1000000 )))"
  say "Making the project $PROJECT"
  q projects create "$PROJECT" --name="BoostBar Play uploads"
fi
say "Using the project $PROJECT"
NUMBER="$(q projects describe "$PROJECT" --format='value(projectNumber)')"

say "Turning on the services (about a minute)"
q services enable androidpublisher.googleapis.com iam.googleapis.com iamcredentials.googleapis.com sts.googleapis.com --project="$PROJECT"

EMAIL="$ACCOUNT@$PROJECT.iam.gserviceaccount.com"
say "Service account $EMAIL"
q iam service-accounts describe "$EMAIL" --project="$PROJECT" > /dev/null 2>&1 ||
  q iam service-accounts create "$ACCOUNT" --project="$PROJECT" --display-name="BoostBar Play uploads"

say "Trusting GitHub, for $WORKFLOW on main only"
q iam workload-identity-pools describe "$POOL" --project="$PROJECT" --location=global > /dev/null 2>&1 ||
  q iam workload-identity-pools create "$POOL" --project="$PROJECT" --location=global --display-name="GitHub"
RULES=(--project="$PROJECT" --location=global --workload-identity-pool="$POOL"
  --issuer-uri="https://token.actions.githubusercontent.com"
  --attribute-mapping="google.subject=assertion.sub,attribute.repository_id=assertion.repository_id"
  --attribute-condition="assertion.repository_id == '$REPO_ID' && assertion.ref == 'refs/heads/main' && assertion.job_workflow_ref.startsWith('$REPO/$WORKFLOW@')")
if q iam workload-identity-pools providers describe "$PROVIDER" --project="$PROJECT" --location=global --workload-identity-pool="$POOL" > /dev/null 2>&1; then
  q iam workload-identity-pools providers update-oidc "$PROVIDER" "${RULES[@]}"
else
  q iam workload-identity-pools providers create-oidc "$PROVIDER" "${RULES[@]}"
fi

# a new service account can take a few seconds to be found
for try in 1 2 3 4 5 6; do
  q iam service-accounts add-iam-policy-binding "$EMAIL" --project="$PROJECT" --role=roles/iam.workloadIdentityUser \
    --member="principalSet://iam.googleapis.com/projects/$NUMBER/locations/global/workloadIdentityPools/$POOL/attribute.repository_id/$REPO_ID" > /dev/null && break
  [[ $try == 6 ]] && { echo "Couldn't connect GitHub to the service account. Run this again in a minute."; exit 1; }
  sleep 10
done

cat <<END

=======================================================================
Done. Two things are left.

1. In Play Console > Users and permissions > Invite new users, invite:

   $EMAIL

2. Send these two lines to Claude (neither is a secret):

   PLAY_PROVIDER: projects/$NUMBER/locations/global/workloadIdentityPools/$POOL/providers/$PROVIDER
   PLAY_ACCOUNT: $EMAIL
=======================================================================
END
