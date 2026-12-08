#!/usr/bin/env bash
# ============================================================================
# PCB Vision AI — one-time setup so GitHub Actions can deploy to Cloud Run.
#
# Run AFTER the standard gcloud commands (project, APIs, first deploy) and
# from the repo root:   bash deploy/setup-cicd.sh
#
# What it does:
#   1. Creates a "pcb-deployer" service account with only the roles CI needs
#   2. Sets up Workload Identity Federation (GitHub → GCP login, no JSON keys)
#   3. Adds an Artifact Registry cleanup policy (keep only the last 2 images)
#   4. Optionally creates a $5/month budget alert (set BILLING_ACCOUNT)
#   5. Sets the GitHub repository variables the workflow reads (needs `gh`)
#
# Every value below can be overridden with an environment variable.
# ============================================================================
set -euo pipefail

PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null)}"
REGION="${REGION:-us-central1}"
AR_REPO="${AR_REPO:-pcb-vision-ai}"
GITHUB_REPO="${GITHUB_REPO:-vedantmishra17/PCB-VISION-AI}"   # exact case matters
DEPLOY_SA_NAME="${DEPLOY_SA_NAME:-pcb-deployer}"
BILLING_ACCOUNT="${BILLING_ACCOUNT:-}"                       # optional, for the budget alert
BUDGET_USD="${BUDGET_USD:-5}"

[ -n "$PROJECT_ID" ] || { echo "No project set. Run: gcloud config set project <PROJECT_ID>"; exit 1; }

PROJECT_NUMBER="$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)')"
DEPLOY_SA="${DEPLOY_SA_NAME}@${PROJECT_ID}.iam.gserviceaccount.com"
RUNTIME_SA="${PROJECT_NUMBER}-compute@developer.gserviceaccount.com"  # Cloud Run's default runtime SA
POOL="github-pool"
PROVIDER="github-provider"
WIF_PROVIDER="projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/${POOL}/providers/${PROVIDER}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

echo "Project: $PROJECT_ID ($PROJECT_NUMBER)   Region: $REGION   Repo: $GITHUB_REPO"

echo "→ Enabling IAM / WIF APIs"
gcloud services enable iam.googleapis.com iamcredentials.googleapis.com sts.googleapis.com \
  cloudresourcemanager.googleapis.com --project "$PROJECT_ID"

echo "→ Deployer service account"
gcloud iam service-accounts describe "$DEPLOY_SA" --project "$PROJECT_ID" >/dev/null 2>&1 \
  || gcloud iam service-accounts create "$DEPLOY_SA_NAME" --project "$PROJECT_ID" \
       --display-name="PCB Vision AI - GitHub Actions deployer"

# Deploy new revisions (run.developer is enough: the service already exists and is public).
gcloud projects add-iam-policy-binding "$PROJECT_ID" --condition=None --quiet \
  --member="serviceAccount:${DEPLOY_SA}" --role="roles/run.developer" >/dev/null
# Push images to this one repository only.
gcloud artifacts repositories add-iam-policy-binding "$AR_REPO" --location="$REGION" --project "$PROJECT_ID" \
  --member="serviceAccount:${DEPLOY_SA}" --role="roles/artifactregistry.writer" >/dev/null
# Deploy revisions that run as the Cloud Run runtime service account.
gcloud iam service-accounts add-iam-policy-binding "$RUNTIME_SA" --project "$PROJECT_ID" \
  --member="serviceAccount:${DEPLOY_SA}" --role="roles/iam.serviceAccountUser" >/dev/null

echo "→ Workload Identity Federation (only $GITHUB_REPO, branch main)"
gcloud iam workload-identity-pools describe "$POOL" --location=global --project "$PROJECT_ID" >/dev/null 2>&1 \
  || gcloud iam workload-identity-pools create "$POOL" --location=global --project "$PROJECT_ID" \
       --display-name="GitHub Actions"
gcloud iam workload-identity-pools providers describe "$PROVIDER" --workload-identity-pool="$POOL" \
  --location=global --project "$PROJECT_ID" >/dev/null 2>&1 \
  || gcloud iam workload-identity-pools providers create-oidc "$PROVIDER" --project "$PROJECT_ID" \
       --location=global --workload-identity-pool="$POOL" \
       --display-name="GitHub OIDC" \
       --issuer-uri="https://token.actions.githubusercontent.com" \
       --attribute-mapping="google.subject=assertion.sub,attribute.repository=assertion.repository,attribute.ref=assertion.ref" \
       --attribute-condition="assertion.repository=='${GITHUB_REPO}' && assertion.ref=='refs/heads/main'"
gcloud iam service-accounts add-iam-policy-binding "$DEPLOY_SA" --project "$PROJECT_ID" \
  --role="roles/iam.workloadIdentityUser" \
  --member="principalSet://iam.googleapis.com/projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/${POOL}/attribute.repository/${GITHUB_REPO}" >/dev/null

echo "→ Artifact Registry cleanup policy (keep last 2 images)"
gcloud artifacts repositories set-cleanup-policies "$AR_REPO" --location="$REGION" --project "$PROJECT_ID" \
  --policy="${SCRIPT_DIR}/ar-cleanup-policy.json" --no-dry-run --quiet >/dev/null

if [ -n "$BILLING_ACCOUNT" ]; then
  echo "→ Budget alert: \$${BUDGET_USD}/month (emails only, not a hard cap)"
  gcloud services enable billingbudgets.googleapis.com --project "$PROJECT_ID"
  gcloud billing budgets create --billing-account="$BILLING_ACCOUNT" \
    --display-name="pcb-vision-ai-monthly" --budget-amount="${BUDGET_USD}USD" \
    --filter-projects="projects/${PROJECT_ID}" \
    --threshold-rule=percent=0.5 --threshold-rule=percent=0.9 --threshold-rule=percent=1.0
else
  echo "→ Skipping budget alert (set BILLING_ACCOUNT=XXXXXX-XXXXXX-XXXXXX to create one)"
fi

echo "→ GitHub repository variables"
if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
  gh variable set GCP_PROJECT_ID   --repo "$GITHUB_REPO" --body "$PROJECT_ID"
  gh variable set GCP_REGION       --repo "$GITHUB_REPO" --body "$REGION"
  gh variable set GCP_DEPLOY_SA    --repo "$GITHUB_REPO" --body "$DEPLOY_SA"
  gh variable set GCP_WIF_PROVIDER --repo "$GITHUB_REPO" --body "$WIF_PROVIDER"
  echo "  Done."
else
  cat <<EOF
  'gh' not available/logged in. Add these in GitHub → Settings → Secrets and variables → Actions → Variables:
    GCP_PROJECT_ID   = ${PROJECT_ID}
    GCP_REGION       = ${REGION}
    GCP_DEPLOY_SA    = ${DEPLOY_SA}
    GCP_WIF_PROVIDER = ${WIF_PROVIDER}
EOF
fi

echo "✔ CI/CD setup complete. Every push to main now tests, builds and deploys."
