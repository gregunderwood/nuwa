#!/usr/bin/env bash
# Usage: deploy-to-host.sh, from the app's checkout, with REGISTRY, IMAGE_TAG, deploy-role credentials, and
# NUWA_CONFIG naming the app's nuwa.env. Releases IMAGE_TAG, or with RELEASE_ON=request stages it for the app to ask for.
set -euo pipefail
host_directory=$(dirname "$(readlink -f "$0")")
# shellcheck source=host/nuwa-config.sh
. "$host_directory/nuwa-config.sh"
load_nuwa_config
# shellcheck source=host/host-units.sh
. "$host_directory/host-units.sh"
: "${REGISTRY:?}" "${IMAGE_TAG:?}" "${SITE_DOMAIN:?}" "${AWS_REGION:?}" "${IMAGES:?}"
if has_database; then
  : "${BACKUP_BUCKET:?}" "${ALERTS_TOPIC_ARN:?}"
fi
if releases_on_request && ! is_release_version "$IMAGE_TAG"; then
  echo "An app that releases on request stages versions such as v1.2.3, not $IMAGE_TAG." >&2
  exit 1
fi

ssm_execution_timeout_seconds=900
command_poll_attempts=180
command_poll_interval_seconds=5

main() {
  assert_host_units_are_valid "$HOST_UNITS"
  local instance public_ip release_bundle command_id status
  read -r instance public_ip < <(find_running_host)
  [ -n "${instance:-}" ] || { echo "no running host tagged $HOST_TAG_KEY=$HOST_TAG_VALUE"; exit 1; }
  if releases_on_request; then
    echo "Staging $IMAGE_TAG on $instance ($public_ip); it goes live when the app asks for it"
  else
    echo "Deploying $IMAGE_TAG to $instance ($public_ip)"
  fi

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

# The app's release files, nuwa's host scripts as host/, the config they run with, and the app's own host units.
build_release_bundle() {
  local staging_dir
  staging_dir=$(mktemp -d)
  # shellcheck disable=SC2086 # RELEASE_FILES is a space-separated list of paths.
  cp -R --parents $RELEASE_FILES "$staging_dir/"
  mkdir -p "$staging_dir/host"
  cp -R "$host_directory"/*.sh "$host_directory/systemd" "$host_directory/release-request" "$staging_dir/host/"
  print_nuwa_config >"$staging_dir/host/nuwa.env"
  [ -z "$HOST_UNITS" ] || cp -R "$HOST_UNITS/." "$staging_dir/host/app-units"
  chmod 0755 "$staging_dir"
  tar czf - -C "$staging_dir" . | base64 -w0
  rm -rf "$staging_dir"
}

# Unpacks under the release lock, so a release still running keeps its own scripts and units. activate-release.sh
# inherits the descriptor.
release_script() {
  local release_bundle=$1
  cat <<SCRIPT
set -euo pipefail
mountpoint -q '$DATA_DIRECTORY' || { echo 'the data volume is not mounted at $DATA_DIRECTORY'; exit 1; }
exec 9>'$DATA_DIRECTORY/release.lock'
flock --nonblock 9 || { echo 'Another release is running; waiting for it to end.'; flock 9; }
mkdir -p '$APP_DIRECTORY' && cd '$APP_DIRECTORY'
rm -rf host
echo '$release_bundle' | base64 -d | tar xzf -
host/activate-release.sh '$IMAGE_TAG' '$REGISTRY'
SCRIPT
}

# Each version unpacks into releases/<version>, which stage-release.sh records and the app may later ask for.
stage_script() {
  local release_bundle=$1 staged_release=releases/$IMAGE_TAG
  cat <<SCRIPT
set -euo pipefail
mkdir -p '$APP_DIRECTORY/releases' && cd '$APP_DIRECTORY'
rm -rf '$staged_release.incoming' && mkdir '$staged_release.incoming'
echo '$release_bundle' | base64 -d | tar xzf - -C '$staged_release.incoming'
'$staged_release.incoming/host/stage-release.sh' '$IMAGE_TAG' '$REGISTRY'
SCRIPT
}

send_release_command() {
  local instance=$1 release_bundle=$2 remote_script command_comment
  if releases_on_request; then
    remote_script=$(stage_script "$release_bundle")
    command_comment="stage $IMAGE_TAG"
  else
    remote_script=$(release_script "$release_bundle")
    command_comment="deploy $IMAGE_TAG"
  fi
  aws ssm send-command \
    --instance-ids "$instance" \
    --document-name AWS-RunShellScript \
    --comment "$command_comment" \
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
