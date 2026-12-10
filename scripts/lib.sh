# Shared helpers, sourced by the other scripts.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Defaults for this project. Override any of them for one run, e.g. ENVIRONMENT=staging ./scripts/bootstrap.sh sync
# (deployments/<env>/*.yaml hold the same values for Git sync).
PROJECT="${PROJECT:-onward}"
ENVIRONMENT="${ENVIRONMENT:-dev}"
PRIMARY_REGION="${PRIMARY_REGION:-eu-west-1}"
DR_REGION="${DR_REGION:-eu-central-1}"
GITHUB_OWNER="${GITHUB_OWNER:-RUYANGA}"
REPO_NAME="${REPO_NAME:-AWS-Onward-Delivery-Photos-Storage-Infra}"
APP_REPO_NAME="${APP_REPO_NAME:-AWS-Onward-Delivery-Photos-Storage-App}"
# GitHub's immutable OIDC subject pins numeric IDs; looked up with gh when not given.
github_id() { gh api "$1" -q .id 2>/dev/null | grep -E '^[0-9]+$' || true; }  # empty if missing
GITHUB_OWNER_ID="${GITHUB_OWNER_ID:-$(github_id "users/$GITHUB_OWNER")}"
REPO_ID="${REPO_ID:-$(github_id "repos/$GITHUB_OWNER/$REPO_NAME")}"
APP_REPO_ID="${APP_REPO_ID:-$(github_id "repos/$GITHUB_OWNER/$APP_REPO_NAME")}"
# The default owner's and repositories' IDs, used when gh is not signed in. They never change.
if [[ "$GITHUB_OWNER" == RUYANGA && "$REPO_NAME" == AWS-Onward-Delivery-Photos-Storage-Infra \
      && "$APP_REPO_NAME" == AWS-Onward-Delivery-Photos-Storage-App ]]; then
  GITHUB_OWNER_ID="${GITHUB_OWNER_ID:-144314245}"
  REPO_ID="${REPO_ID:-1466915218}"
  APP_REPO_ID="${APP_REPO_ID:-1466915915}"
fi
# Reuse AVAILABLE GitHub connections instead of creating onward-<env>-github (skips the console step).
# Connections are Regional, so each Region needs its own:
#   PRIMARY_CONNECTION_ARN=arn:aws:codeconnections:eu-west-1:... DR_CONNECTION_ARN=arn:aws:codeconnections:eu-central-1:... \
#     ./scripts/bootstrap.sh sync
PRIMARY_CONNECTION_ARN="${PRIMARY_CONNECTION_ARN:-}"
DR_CONNECTION_ARN="${DR_CONNECTION_ARN:-}"

BOOTSTRAP_STACK="${PROJECT}-${ENVIRONMENT}-bootstrap"
DR_STACK="${PROJECT}-${ENVIRONMENT}-photos-dr"
PIPELINE_STACK="${PROJECT}-${ENVIRONMENT}-pipeline"
PLATFORM_STACK="${PROJECT}-${ENVIRONMENT}-platform"
ECR_REPOSITORY="${PROJECT}-${ENVIRONMENT}/delivery-photos-app"
TAGS=(Project=onward-delivery-photos "Environment=$ENVIRONMENT" Owner=platform-team
      CostCenter=logistics-proof-of-delivery DataClassification=confidential ManagedBy=cloudformation-gitsync)

# Retry throttling and dropped connections instead of failing a long run on one blip.
export AWS_RETRY_MODE="${AWS_RETRY_MODE:-standard}" AWS_MAX_ATTEMPTS="${AWS_MAX_ATTEMPTS:-8}"

say() { printf '\n\033[1m== %s\033[0m\n' "$*"; }

# out <region> <stack> <output-key>
out() {
  aws cloudformation describe-stacks --region "$1" --stack-name "$2" \
    --query "Stacks[0].Outputs[?OutputKey=='$3'].OutputValue" --output text
}

stack_status() {
  aws cloudformation describe-stacks --region "$1" --stack-name "$2" \
    --query 'Stacks[0].StackStatus' --output text 2>/dev/null || echo MISSING
}

# Git sync only updates stacks that already exist: create an empty placeholder first.
# placeholder <region> <stack>
placeholder() {
  [[ "$(stack_status "$1" "$2")" != MISSING ]] && return 0
  say "Creating the empty placeholder stack $2 in $1 (Git sync only updates existing stacks)"
  aws cloudformation deploy --region "$1" --stack-name "$2" \
    --template-file "$ROOT/templates/gitsync-placeholder.yaml" --no-fail-on-empty-changeset --tags "${TAGS[@]}"
}

is_placeholder() {  # is_placeholder <region> <stack>
  aws cloudformation describe-stack-resource --region "$1" --stack-name "$2" \
    --logical-resource-id GitSyncPlaceholder >/dev/null 2>&1
}

# wait_for_sync <region> <stack> <minutes>: the placeholder is CREATE_COMPLETE; Git sync's
# real template arrives as an update. A stack already built by deploy-direct.sh is adopted as is.
wait_for_sync() {
  local s
  say "Waiting for Git sync to build $2 in $1 (up to $3 minutes)"
  for _ in $(seq 1 $(( $3 * 3 ))); do
    s="$(stack_status "$1" "$2")"
    echo "$(date +%T) $s"
    case "$s" in
      UPDATE_COMPLETE) return 0 ;;
      CREATE_COMPLETE) is_placeholder "$1" "$2" || return 0 ;;
      *ROLLBACK*|*FAILED) echo "See the stack events: aws cloudformation describe-stack-events --region $1 --stack-name $2"; return 1 ;;
    esac
    sleep 20
  done
  echo "Timed out waiting for $2"; return 1
}

# deploy_bootstrap <region> <primary|dr> <ConnectionReady> <ExistingConnectionArn> [extra overrides...]
deploy_bootstrap() {
  local region="$1" role="$2" ready="$3" connection="$4"; shift 4
  say "Deploying $BOOTSTRAP_STACK in $region (StackRole=$role, ConnectionReady=$ready $*)"
  # GitHub owner names are case-insensitive, but the repository link only accepts lowercase.
  aws cloudformation deploy --region "$region" --stack-name "$BOOTSTRAP_STACK" \
    --template-file "$ROOT/bootstrap/bootstrap.yaml" --capabilities CAPABILITY_NAMED_IAM \
    --no-fail-on-empty-changeset --tags "${TAGS[@]}" \
    --parameter-overrides "ProjectName=$PROJECT" "Environment=$ENVIRONMENT" "StackRole=$role" \
      "GitHubOwner=${GITHUB_OWNER,,}" "RepoName=$REPO_NAME" "AppRepoName=$APP_REPO_NAME" \
      "GitHubOwnerId=$GITHUB_OWNER_ID" "RepoId=$REPO_ID" "AppRepoId=$APP_REPO_ID" "ConnectionReady=$ready" \
      "ExistingConnectionArn=$connection" "$@"
}
