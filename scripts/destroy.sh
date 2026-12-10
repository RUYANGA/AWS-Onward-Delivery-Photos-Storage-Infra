#!/usr/bin/env bash
# Remove everything this project created in AWS, in both Regions, INCLUDING ITS DATA:
# stacks, photos and their replica, the database and its snapshots, backup vaults, the ECR
# images, release bundles, templates, task definitions, logs, parameters and secrets.
# Nothing can be recovered afterwards. To keep the data, use ./scripts/teardown.sh instead.
# Rebuild later with ./scripts/redeploy.sh.
#
#   ./scripts/destroy.sh            asks you to type "destroy <project>-<environment>"
#   CONFIRM=destroy-onward-dev ./scripts/destroy.sh   non-interactive
#
# Safe to run again: every step skips what is already gone.
# Shared account resources are left alone (the GitHub OIDC provider, other projects' stacks).
source "$(dirname "$0")/lib.sh"
NAME="$PROJECT-$ENVIRONMENT"
ACCOUNT="$(aws sts get-caller-identity --query Account --output text)"

say "This permanently deletes $NAME in $PRIMARY_REGION and $DR_REGION (account $ACCOUNT), including all photos and the database."
if [[ "${CONFIRM:-}" != "destroy-$NAME" ]]; then
  read -r -p "Type \"destroy $NAME\" to continue: " answer
  [[ "$answer" == "destroy $NAME" ]] || { echo "Cancelled. Nothing was changed."; exit 1; }
fi

# ---------------------------------------------------------------------------- helpers
delete_stack() {  # delete_stack <region> <stack>
  local status attempt
  status="$(stack_status "$1" "$2")"
  [[ "$status" == MISSING ]] && { echo "  $2 ($1): already gone"; return 0; }
  say "Deleting stack $2 in $1 (was $status)"
  # A second attempt clears ordering races, e.g. a blue/green target group that CodeDeploy moved
  # onto the listener is "in use" until the load balancer in the same delete has gone.
  for attempt in 1 2; do
    aws cloudformation delete-stack --region "$1" --stack-name "$2"
    aws cloudformation wait stack-delete-complete --region "$1" --stack-name "$2" 2>/dev/null && return 0
    [[ $attempt == 1 ]] && echo "  the first attempt left resources behind; retrying"
  done
  echo "Stack $2 did not delete. Failed resources:"
  aws cloudformation describe-stack-events --region "$1" --stack-name "$2" --max-items 30 \
    --query 'StackEvents[?ResourceStatus==`DELETE_FAILED`].[LogicalResourceId,ResourceStatusReason]' --output text
  exit 1
}

# Buckets are versioned and the photo buckets deny version and bucket deletion in their policy
# (evidence protection), so: remove the policy, delete every version and delete marker, then the bucket.
delete_bucket() {  # delete_bucket <region> <bucket>
  local batch count
  aws s3api head-bucket --region "$1" --bucket "$2" >/dev/null 2>&1 || { echo "  s3://$2: already gone"; return 0; }
  say "Emptying and deleting s3://$2"
  aws s3api delete-bucket-policy --region "$1" --bucket "$2"
  aws s3api delete-bucket-replication --region "$1" --bucket "$2" 2>/dev/null || true
  batch="$(mktemp)"
  while :; do
    aws s3api list-object-versions --region "$1" --bucket "$2" --max-items 1000 --output json |
      jq '{Objects: ([.Versions[]?, .DeleteMarkers[]?] | map({Key, VersionId})), Quiet: true}' > "$batch"
    count="$(jq '.Objects | length' "$batch")"
    [[ "$count" == 0 ]] && break
    aws s3api delete-objects --region "$1" --bucket "$2" --delete "file://$batch" \
      --query 'length(Errors || `[]`)' --output text | grep -qx 0 || { echo "Could not delete some objects in $2"; exit 1; }
    echo "  deleted $count object version(s)"
  done
  rm -f "$batch"
  aws s3api delete-bucket --region "$1" --bucket "$2"
  echo "  deleted s3://$2"
}

delete_backup_vault() {  # delete_backup_vault <region> <vault>
  local arn
  aws backup describe-backup-vault --region "$1" --backup-vault-name "$2" >/dev/null 2>&1 || return 0
  say "Deleting backup vault $2 in $1"
  for arn in $(aws backup list-recovery-points-by-backup-vault --region "$1" --backup-vault-name "$2" \
                 --query 'RecoveryPoints[].RecoveryPointArn' --output text); do
    aws backup delete-recovery-point --region "$1" --backup-vault-name "$2" --recovery-point-arn "$arn"
  done
  aws backup delete-backup-vault --region "$1" --backup-vault-name "$2"
}

delete_log_groups() {  # delete_log_groups <region> <prefix>...
  local region="$1" prefix group; shift
  for prefix in "$@"; do
    for group in $(aws logs describe-log-groups --region "$region" --log-group-name-prefix "$prefix" \
                     --query 'logGroups[].logGroupName' --output text); do
      aws logs delete-log-group --region "$region" --log-group-name "$group" && echo "  deleted log group $group"
    done
  done
}

# ---------------------------------------------------------------------------- 1. stacks
# Git sync only updates stacks that exist, so deleting them is enough; the sync configurations
# go with the bootstrap stacks at the end.
DB_ID="$NAME-photos-db"
if [[ "$(aws rds describe-db-instances --region "$PRIMARY_REGION" --db-instance-identifier "$DB_ID" \
          --query 'DBInstances[0].DeletionProtection' --output text 2>/dev/null)" == True ]]; then
  say "Turning off deletion protection on $DB_ID"
  aws rds modify-db-instance --region "$PRIMARY_REGION" --db-instance-identifier "$DB_ID" \
    --no-deletion-protection --apply-immediately --query 'DBInstance.DBInstanceIdentifier' --output text
fi

# The artifact bucket belongs to the pipeline stack, which can't delete it while it holds objects.
delete_bucket "$PRIMARY_REGION" "$NAME-pipeline-artifacts-$ACCOUNT-$PRIMARY_REGION"
delete_stack "$PRIMARY_REGION" "$PIPELINE_STACK"     # imports the platform's exports, so first
delete_stack "$PRIMARY_REGION" "$PLATFORM_STACK"     # nested: edge, application, storage, database, network
delete_stack "$DR_REGION" "$DR_STACK"

# ---------------------------------------------------------------------------- 2. database leftovers
say "Deleting database snapshots and retained backups of $DB_ID"
for snap in $(aws rds describe-db-snapshots --region "$PRIMARY_REGION" --db-instance-identifier "$DB_ID" \
                --snapshot-type manual --query 'DBSnapshots[].DBSnapshotIdentifier' --output text); do
  aws rds delete-db-snapshot --region "$PRIMARY_REGION" --db-snapshot-identifier "$snap" >/dev/null && echo "  deleted snapshot $snap"
done
for region in "$PRIMARY_REGION" "$DR_REGION"; do
  for arn in $(aws rds describe-db-instance-automated-backups --region "$region" --db-instance-identifier "$DB_ID" \
                 --query 'DBInstanceAutomatedBackups[].DBInstanceAutomatedBackupsArn' --output text 2>/dev/null); do
    aws rds delete-db-instance-automated-backup --region "$region" --db-instance-automated-backups-arn "$arn" >/dev/null \
      && echo "  deleted retained automated backup in $region"
  done
done
delete_backup_vault "$PRIMARY_REGION" "$NAME-db-backups-$PRIMARY_REGION"
delete_backup_vault "$DR_REGION" "$NAME-db-backups-$DR_REGION"

# ---------------------------------------------------------------------------- 3. bootstrap stacks
delete_stack "$PRIMARY_REGION" "$BOOTSTRAP_STACK"    # connection, Git sync and CI roles
delete_stack "$DR_REGION" "$BOOTSTRAP_STACK"

# ---------------------------------------------------------------------------- 4. retained resources
delete_bucket "$PRIMARY_REGION" "$NAME-photos-$ACCOUNT-$PRIMARY_REGION"
delete_bucket "$DR_REGION" "$NAME-photos-replica-$ACCOUNT-$DR_REGION"
delete_bucket "$PRIMARY_REGION" "$NAME-deploy-bundles-$ACCOUNT-$PRIMARY_REGION"
delete_bucket "$PRIMARY_REGION" "$NAME-cfn-templates-$ACCOUNT-$PRIMARY_REGION"

if aws ecr describe-repositories --region "$PRIMARY_REGION" --repository-names "$ECR_REPOSITORY" >/dev/null 2>&1; then
  say "Deleting ECR repository $ECR_REPOSITORY and its images"
  aws ecr delete-repository --region "$PRIMARY_REGION" --repository-name "$ECR_REPOSITORY" --force \
    --query 'repository.repositoryName' --output text
fi

# CodeDeploy registers a task definition revision on every release; CloudFormation removes only its own.
say "Deleting task definitions of $NAME-delivery-photos"
for td in $(aws ecs list-task-definitions --region "$PRIMARY_REGION" --family-prefix "$NAME-delivery-photos" \
              --status ACTIVE --query 'taskDefinitionArns' --output text); do
  aws ecs deregister-task-definition --region "$PRIMARY_REGION" --task-definition "$td" >/dev/null
done
mapfile -t inactive < <(aws ecs list-task-definitions --region "$PRIMARY_REGION" --family-prefix "$NAME-delivery-photos" \
                          --status INACTIVE --query 'taskDefinitionArns' --output text | tr '\t' '\n' | grep . || true)
for ((i = 0; i < ${#inactive[@]}; i += 10)); do     # the API takes at most 10 at a time
  aws ecs delete-task-definitions --region "$PRIMARY_REGION" --task-definitions "${inactive[@]:i:10}" >/dev/null
done
echo "  ${#inactive[@]} revision(s) deleted"

say "Deleting log groups, parameters and secrets"
delete_log_groups "$PRIMARY_REGION" "/ecs/$NAME/" "/aws/ecs/containerinsights/$NAME-cluster/" "/aws/rds/instance/$DB_ID/"
for region in "$PRIMARY_REGION" "$DR_REGION"; do
  mapfile -t params < <(aws ssm get-parameters-by-path --region "$region" --path "/$PROJECT/$ENVIRONMENT" --recursive \
                          --query 'Parameters[].Name' --output text | tr '\t' '\n' | grep . || true)
  for ((i = 0; i < ${#params[@]}; i += 10)); do
    aws ssm delete-parameters --region "$region" --names "${params[@]:i:10}" >/dev/null
  done
  [[ ${#params[@]} -gt 0 ]] && echo "  deleted ${#params[@]} parameter(s) in $region"
  # Deleted without the 30-day recovery window, so a rebuild can create the same names at once.
  for secret in $(aws secretsmanager list-secrets --region "$region" --include-planned-deletion \
                    --filters Key=name,Values="$PROJECT/$ENVIRONMENT/" --query 'SecretList[].ARN' --output text); do
    aws secretsmanager delete-secret --region "$region" --secret-id "$secret" --force-delete-without-recovery \
      --query Name --output text | sed 's/^/  deleted secret /'
  done
done

# ---------------------------------------------------------------------------- 5. verify
say "Checking for anything left"
left=0
for region in "$PRIMARY_REGION" "$DR_REGION"; do
  stacks="$(aws cloudformation list-stacks --region "$region" \
    --query "StackSummaries[?StackStatus!='DELETE_COMPLETE' && starts_with(StackName, '$NAME-')].StackName" --output text)"
  [[ -n "$stacks" ]] && { echo "  stacks in $region: $stacks"; left=1; }
  tagged="$(aws resourcegroupstaggingapi get-resources --region "$region" \
    --tag-filters Key=Project,Values=onward-delivery-photos Key=Environment,Values="$ENVIRONMENT" \
    --query 'ResourceTagMappingList[].ResourceARN' --output text)"
  [[ -n "$tagged" ]] && { echo "  tagged resources in $region (the tag index can lag a few minutes):"; tr '\t' '\n' <<<"$tagged" | sed 's/^/    /'; left=1; }
done
buckets="$(aws s3api list-buckets --query "Buckets[?starts_with(Name, '$NAME-')].Name" --output text)"
[[ -n "$buckets" ]] && { echo "  buckets: $buckets"; left=1; }

if [[ $left == 0 ]]; then
  say "Done: nothing of $NAME is left in AWS. Rebuild with ./scripts/redeploy.sh"
else
  echo "Some items are listed above. Run this script again in a few minutes; tagged items may only be a stale index."
fi
