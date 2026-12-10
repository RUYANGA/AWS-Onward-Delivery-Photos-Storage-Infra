#!/usr/bin/env bash
# Rebuild the whole environment from nothing, for example after ./scripts/destroy.sh.
# Runs every step from this machine with the AWS CLI; Git sync and the GitHub Actions release
# take over afterwards. The infra and app repositories must be checked out side by side.
#
#   ./scripts/redeploy.sh [all]     every step below, in order (about 40 minutes)
#   ./scripts/redeploy.sh <step>    one step: bootstrap | templates | image | stacks | bundle | pipeline
#
#   bootstrap  bootstrap stacks in both Regions: GitHub connections (pending approval), Git sync
#              and CI roles, ECR, the template and deploy-bundle buckets
#   templates  publish the nested platform templates to S3
#   image      build the app image from APP_DIR (default ../onward-delivery-photos-app) and push it
#              to ECR as :<git-sha> and :latest; skipped if :latest already exists
#   stacks     replica stack (DR Region), then the platform stack (network, database, storage,
#              application, edge); the service starts with the :latest image
#   bundle     build the CodeDeploy bundle (taskdef + appspec) from the live task definition
#   pipeline   release pipeline stack (CodePipeline + CodeDeploy blue/green)
#
# Optional: ADMIN_PASSWORD=... sets the administrator's password (otherwise a random one is
# generated; read it from Secrets Manager: <project>/<env>/app/admin-password).
# Each step is safe to re-run: stacks that exist are updated, files that exist are kept.
source "$(dirname "$0")/lib.sh"
APP_DIR="$(cd "${APP_DIR:-$ROOT/../onward-delivery-photos-app}" && pwd)"
step="${1:-all}"
case "$step" in all|bootstrap|templates|image|stacks|bundle|pipeline) ;;
  *) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;; esac
run() { [[ $step == all || $step == "$1" ]]; }

for tool in aws jq docker zip python3; do
  command -v "$tool" >/dev/null || { echo "Missing tool: $tool"; exit 1; }
done
aws sts get-caller-identity --query Arn --output text >/dev/null || { echo "No AWS credentials. Run: aws login"; exit 1; }
[[ -n "$GITHUB_OWNER_ID" && -n "$REPO_ID" && -n "$APP_REPO_ID" ]] || {
  echo "GitHub IDs unknown. Sign in with gh auth login, or set GITHUB_OWNER_ID, REPO_ID and APP_REPO_ID."; exit 1; }

if run bootstrap; then
  "$ROOT/scripts/bootstrap.sh" connection
fi

if run templates; then
  say "Publishing the nested templates"
  "$ROOT/scripts/nested-templates.sh" publish
fi

if run image; then
  registry="$(out "$PRIMARY_REGION" "$BOOTSTRAP_STACK" AppRepositoryUri)"
  if aws ecr describe-images --region "$PRIMARY_REGION" --repository-name "$ECR_REPOSITORY" \
       --image-ids imageTag=latest >/dev/null 2>&1; then
    echo "$ECR_REPOSITORY:latest exists; keeping it."
  else
    sha="$(git -C "$APP_DIR" rev-parse HEAD)"
    [[ -z "$(git -C "$APP_DIR" status --porcelain)" ]] || echo "Note: $APP_DIR has uncommitted changes; they are not in the image."
    say "Building the app image ${sha:0:7} from $APP_DIR"
    (cd "$APP_DIR" && git archive --format=tar HEAD | docker build --pull --provenance=false \
       --build-arg APP_VERSION="$sha" -t "$registry:$sha" -)
    aws ecr get-login-password --region "$PRIMARY_REGION" | docker login --username AWS --password-stdin "${registry%%/*}"
    docker tag "$registry:$sha" "$registry:latest"
    docker push "$registry:$sha"
    docker push "$registry:latest"
  fi
fi

if run stacks; then
  "$ROOT/scripts/deploy-direct.sh" photos-dr
  "$ROOT/scripts/deploy-direct.sh" platform
  if [[ -n "${ADMIN_PASSWORD:-}" ]]; then
    say "Setting the administrator password"
    aws secretsmanager put-secret-value --region "$PRIMARY_REGION" \
      --secret-id "$PROJECT/$ENVIRONMENT/app/admin-password" --secret-string "$ADMIN_PASSWORD" --query Name --output text
    echo "It applies to tasks started from now on (the pipeline's first release replaces the running ones)."
  fi
fi

if run bundle; then
  say "Building the deployment bundle from the live task definition"
  bucket="$(out "$PRIMARY_REGION" "$BOOTSTRAP_STACK" DeployBundleBucketName)"
  work="$(mktemp -d)"
  (cd "$APP_DIR" && AWS_REGION="$PRIMARY_REGION" TASK_FAMILY="$PROJECT-$ENVIRONMENT-delivery-photos" \
     CONTAINER_NAME=app ./scripts/build-deploy-bundle.sh "$work")
  label="$(cd "$APP_DIR" && ./scripts/release-label.sh "$(git rev-parse HEAD)")"
  aws s3 cp --region "$PRIMARY_REGION" "$work/deploy-bundle.zip" "s3://$bucket/deploy/deploy-bundle.zip" \
    --metadata "codepipeline-artifact-revision-summary=$label"
  rm -rf "$work"
fi

if run pipeline; then
  "$ROOT/scripts/deploy-direct.sh" pipeline
fi

if [[ $step == all ]]; then
  say "Rebuilt: $(out "$PRIMARY_REGION" "$PLATFORM_STACK" ApplicationUrl)"
  cat <<EOF
To turn automatic deployments back on:
  1. Approve the two new GitHub connections: Console > Developer Tools > Settings > Connections >
     $PROJECT-$ENVIRONMENT-github > Update pending connection (in $PRIMARY_REGION and in $DR_REGION).
  2. In GitHub, check that the AWS Connector app can access $REPO_NAME.
  3. Run ./scripts/bootstrap.sh sync. Git sync adopts the stacks unchanged; from then on merges
     to main deploy the infrastructure, and app merges are released blue/green by the pipeline.
The GitHub Actions role ARNs keep their names, so the repositories' AWS_ROLE_ARN variables stay valid.
EOF
fi
