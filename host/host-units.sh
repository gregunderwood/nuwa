# shellcheck shell=bash
# Sourced by the scripts that ship and activate a release: installs the systemd units an app keeps in its HOST_UNITS folder.
# Needs nuwa-config.sh loaded.
: "${host_directory:?}"

# The folder may hold other files, such as the script a service runs, but none of nuwa's own unit names.
assert_host_units_are_valid() {
  local folder=$1 unit
  [ -n "$HOST_UNITS" ] || return 0
  [ -n "$(units_in "$folder")" ] || { echo "HOST_UNITS names $HOST_UNITS, which has no .service or .timer file." >&2; return 1; }
  for unit in $(units_in "$folder"); do
    if [ -e "$host_directory/systemd/$unit" ] || [ -e "$host_directory/release-request/$unit" ]; then
      echo "$HOST_UNITS/$unit has the name of a unit nuwa installs itself; rename it." >&2
      return 1
    fi
  done
}

# Changes the units only once all the new ones are ready, and puts the previous ones back if systemd refuses any.
install_host_units() {
  local folder=$1 incoming=$HOST_UNITS_DIRECTORY.incoming previous=$HOST_UNITS_DIRECTORY.previous
  finish_interrupted_swap "$previous"
  [ -n "$HOST_UNITS" ] || [ -d "$HOST_UNITS_DIRECTORY" ] || return 0
  rm -rf "$incoming" "$previous"
  mkdir -p "$HOST_UNITS_DIRECTORY" "$incoming"
  cp -a "$HOST_UNITS_DIRECTORY" "$previous"
  [ -z "$HOST_UNITS" ] || copy_and_render_units "$folder" "$incoming"
  if ! replace_host_units_with "$incoming"; then
    put_back_host_units "$previous"
    return 1
  fi
  rm -rf "$previous"
  [ -n "$HOST_UNITS" ] || rm -rf "$HOST_UNITS_DIRECTORY"
}

finish_interrupted_swap() {
  [ -d "$HOST_UNITS_DIRECTORY" ] || [ ! -d "$1" ] || mv "$1" "$HOST_UNITS_DIRECTORY"
}

put_back_host_units() {
  if replace_host_units_with "$1"; then
    echo "The new host units could not be installed, so the previous ones are back."
  else
    echo "ROLLBACK INCOMPLETE: neither the new host units nor the previous ones could be installed."
  fi
}

copy_and_render_units() {
  local folder=$1 destination=$2 unit
  cp -R "$folder/." "$destination/"
  for unit in $(units_in "$folder"); do
    render_unit "$folder/$unit" >"$destination/$unit"
  done
}

# HOST_UNITS_DIRECTORY names every unit installed at each step, so the next release finishes one that was cut off.
# Bash ignores `set -e` in a function called as a condition, so each step says what its failure does.
replace_host_units_with() {
  local folder=$1 unit
  for unit in $(units_in "$HOST_UNITS_DIRECTORY"); do
    [ -e "$folder/$unit" ] || [ ! -e "$SYSTEMD_DIRECTORY/$APP_NAME-$unit" ] || remove_host_unit "$unit" || return 1
  done
  rm -rf "$HOST_UNITS_DIRECTORY" && mv "$folder" "$HOST_UNITS_DIRECTORY" || return 1
  for unit in $(units_in "$HOST_UNITS_DIRECTORY"); do
    install_unit_file "$unit" || return 1
  done
  systemctl daemon-reload || return 1
  for unit in $(units_in "$HOST_UNITS_DIRECTORY" timer); do
    systemctl enable --now "$APP_NAME-$unit" || return 1
  done
}

install_unit_file() {
  local installed_unit=$SYSTEMD_DIRECTORY/$APP_NAME-$1
  cp "$HOST_UNITS_DIRECTORY/$1" "$installed_unit.new" && mv -f "$installed_unit.new" "$installed_unit"
}

# systemd cannot stop a unit it refused to load, which is only a failure if that unit is running.
remove_host_unit() {
  local unit_name=$APP_NAME-$1
  systemctl disable --now "$unit_name" || ! systemctl is-active --quiet "$unit_name" || return 1
  rm -f "$SYSTEMD_DIRECTORY/$unit_name"
}

units_in() {
  local folder=$1 unit_types=${2:-service timer} unit_type unit
  for unit_type in $unit_types; do
    for unit in "$folder"/*."$unit_type"; do
      [ ! -f "$unit" ] || basename "$unit"
    done
  done
}
