#!/usr/bin/env bash
# Usage: deploy-to-host.sh, from the app's checkout, with REGISTRY, IMAGE_TAG (a git SHA),
# deploy-role credentials, and NUWA_CONFIG naming the app's nuwa.env.
set -euo pipefail
host_directory=$(dirname "$(readlink -f "$0")")
# shellcheck source=host/nuwa-config.sh
. "$host_directory/nuwa-config.sh"
load_nuwa_config
: "${REGISTRY:?}" "${IMAGE_TAG:?}" "${SITE_DOMAIN:?}" "${AWS_REGION:?}" "${IMAGES:?}"
if has_database; then
  : "${BACKUP_BUCKET:?}" "${ALERTS_TOPIC_ARN:?}"
fi

ssm_execution_timeout_seconds=900
command_poll_attempts=180
command_poll_interval_seconds=5

main() {
  local instance public_ip release_bundle command_id status
  read -r instance public_ip < <(find_running_host)
  [ -n "${instance:-}" ] || { echo "no running host tagged $HOST_TAG_KEY=$HOST_TAG_VALUE"; exit 1; }
  echo "Deploying $IMAGE_TAG to $instance ($public_ip)"

  release_bundle=$(build_release_bundle)
  command_id=$(send_release_command "$instance" "$release_bundle")
  status=$(wait_for_command "$instance" "$command_id")
  aws ssm get-command-invocation --command-id "$command_id" --instance-id "$instance" \
    --query '[StandardOutputContent, StandardErrorContent]' --output text
  echo "SSM status: $status"
  [ "$status" = Success ] || exit 1
  share_public_ip "$public_ip"
}

find_running_host() {
  aws ec2 describe-instances \
    --filters "Name=tag:$HOST_TAG_KEY,Values=$HOST_TAG_VALUE" Name=instance-state-name,Values=running \
    --query 'Reservations[].Instances[].[InstanceId,PublicIpAddress]' --output text
}

# The app's release files, nuwa's host scripts as host/, and the config they run with.
build_release_bundle() {
  local staging_dir
  staging_dir=$(mktemp -d)
  # shellcheck disable=SC2086 # RELEASE_FILES is a space-separated list of paths.
  cp -R --parents $RELEASE_FILES "$staging_dir/"
  mkdir -p "$staging_dir/host"
  cp -R "$host_directory"/*.sh "$host_directory/systemd" "$staging_dir/host/"
  print_nuwa_config >"$staging_dir/host/nuwa.env"
  chmod 0755 "$staging_dir"
  tar czf - -C "$staging_dir" . | base64 -w0
  rm -rf "$staging_dir"
}

send_release_command() {
  local instance=$1 release_bundle=$2 remote_script
  remote_script=$(
    cat <<SCRIPT
set -euo pipefail
mkdir -p '$APP_DIRECTORY' && cd '$APP_DIRECTORY'
rm -rf host
echo '$release_bundle' | base64 -d | tar xzf -
host/activate-release.sh '$IMAGE_TAG' '$REGISTRY'
SCRIPT
  )
  aws ssm send-command \
    --instance-ids "$instance" \
    --document-name AWS-RunShellScript \
    --comment "deploy $IMAGE_TAG" \
    --parameters "$(jq -n --arg script "$remote_script" --arg timeout "$ssm_execution_timeout_seconds" \
      '{commands: [$script], executionTimeout: [$timeout]}')" \
    --query Command.CommandId --output text
}

# The built-in waiter gives up after 100 s; a cold image pull takes longer.
wait_for_command() {
  local instance=$1 command_id=$2 status poll_attempt=0
  while [ "$poll_attempt" -lt "$command_poll_attempts" ]; do
    poll_attempt=$((poll_attempt + 1))
    status=$(aws ssm get-command-invocation --command-id "$command_id" \
      --instance-id "$instance" --query Status --output text 2>/dev/null || echo Pending)
    is_still_running "$status" || break
    sleep "$command_poll_interval_seconds"
  done
  echo "$status"
}

is_still_running() {
  case "$1" in
    Pending | InProgress | Delayed) return 0 ;;
    *) return 1 ;;
  esac
}

share_public_ip() {
  echo "HOST_PUBLIC_IP=$1"
  if [ -n "${GITHUB_ENV:-}" ]; then
    echo "HOST_PUBLIC_IP=$1" >>"$GITHUB_ENV"
  fi
}

main
