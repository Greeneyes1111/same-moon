#!/usr/bin/env bash
# One-time setup: lets GitHub put Same Moon live by itself, so nobody has to
# paste anything into Cloud Shell again.
#
# How: GitHub Actions proves who it is to Google with a short-lived token
# (Workload Identity Federation). Google only accepts it from the main branch
# of the Greeneyes1111/same-moon repository (matched by its fixed GitHub ID,
# so a renamed or copied repo cannot use it), and then lets it act as one
# deploy-only service account, sm-deployer. No password or key is stored
# anywhere. The workflow is .github/workflows/deploy.yml.
#
# Safe to run again. Run from Cloud Shell:  bash infra/github-deploy-setup.sh
set -euo pipefail
export CLOUDSDK_CORE_DISABLE_PROMPTS=1
cd "$(dirname "$0")/.."
REGION="${REGION:-europe-west1}"
GITHUB_REPO_ID=1456451860          # Greeneyes1111/same-moon
EXPECTED_PROJECT=same-moon-stories # must match deploy.yml
EXPECTED_NUMBER=499926794406       # must match deploy.yml
POOL=github
PROVIDER=github
SA_NAME=sm-deployer

if [ -z "${PROJECT:-}" ]; then
  for p in $(gcloud projects list --format='value(projectId)'); do
    if gcloud run services describe web --region "$REGION" --project "$p" --format='value(metadata.name)' >/dev/null 2>&1 &&
       gcloud artifacts repositories describe samemoon --location "$REGION" --project "$p" >/dev/null 2>&1; then
      PROJECT="$p"; break
    fi
  done
fi
: "${PROJECT:?Could not find the Same Moon project; run again with PROJECT=its-id}"
NUMBER="$(gcloud projects describe "$PROJECT" --format='value(projectNumber)')"
echo "== Project $PROJECT ($NUMBER)"
if [ "$PROJECT" != "$EXPECTED_PROJECT" ] || [ "$NUMBER" != "$EXPECTED_NUMBER" ]; then
  echo "!! The GitHub workflow expects project $EXPECTED_PROJECT ($EXPECTED_NUMBER). Send Claude a screenshot of this line."
  exit 1
fi
g() { gcloud "$@" --project "$PROJECT"; }

echo "== Switching on the services this needs"
g services enable iam.googleapis.com iamcredentials.googleapis.com sts.googleapis.com \
  run.googleapis.com cloudbuild.googleapis.com artifactregistry.googleapis.com >/dev/null

echo "== Deploy account $SA_NAME"
SA="$SA_NAME@$PROJECT.iam.gserviceaccount.com"
g iam service-accounts describe "$SA" >/dev/null 2>&1 ||
  g iam service-accounts create "$SA_NAME" --display-name "Same Moon deploys from GitHub" >/dev/null
# What a deploy needs: build the image (Cloud Build, its source bucket and its
# log), and point the web and studio services at it, running as their own
# accounts.
for role in roles/run.admin roles/cloudbuild.builds.editor roles/storage.admin \
            roles/serviceusage.serviceUsageConsumer roles/logging.viewer roles/viewer \
            roles/iam.serviceAccountUser; do
  g projects add-iam-policy-binding "$PROJECT" --member "serviceAccount:$SA" --role "$role" \
    --condition None >/dev/null
done

echo "== Trust link with GitHub"
gcloud iam workload-identity-pools describe "$POOL" --location global --project "$PROJECT" >/dev/null 2>&1 ||
  gcloud iam workload-identity-pools create "$POOL" --location global --project "$PROJECT" \
    --display-name "GitHub" >/dev/null
CONDITION="assertion.repository_id=='$GITHUB_REPO_ID' && assertion.ref=='refs/heads/main'"
MAPPING="google.subject=assertion.sub,attribute.repository_id=assertion.repository_id,attribute.ref=assertion.ref"
if gcloud iam workload-identity-pools providers describe "$PROVIDER" --workload-identity-pool "$POOL" \
     --location global --project "$PROJECT" >/dev/null 2>&1; then
  gcloud iam workload-identity-pools providers update-oidc "$PROVIDER" --workload-identity-pool "$POOL" \
    --location global --project "$PROJECT" --attribute-mapping "$MAPPING" --attribute-condition "$CONDITION" >/dev/null
else
  gcloud iam workload-identity-pools providers create-oidc "$PROVIDER" --workload-identity-pool "$POOL" \
    --location global --project "$PROJECT" --display-name "GitHub same-moon" \
    --issuer-uri "https://token.actions.githubusercontent.com" \
    --attribute-mapping "$MAPPING" --attribute-condition "$CONDITION" >/dev/null
fi
g iam service-accounts add-iam-policy-binding "$SA" --role roles/iam.workloadIdentityUser \
  --member "principalSet://iam.googleapis.com/projects/$NUMBER/locations/global/workloadIdentityPools/$POOL/attribute.repository_id/$GITHUB_REPO_ID" \
  >/dev/null

echo "== DONE: GitHub can now put Same Moon live by itself"
