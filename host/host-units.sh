# shellcheck shell=bash
# Sourced by the scripts that ship and activate a release: installs the systemd units an app keeps in its HOST_UNITS folder.
# Needs nuwa-config.sh loaded.
: "${host_directory:?}"

incoming_units=$HOST_UNITS_DIRECTORY.incoming
previous_units=$HOST_UNITS_DIRECTORY.previous
outgoing_units=$HOST_UNITS_DIRECTORY.outgoing
# Units on the host under the same names that nuwa did not install, such as an app's own.
replaced_units=$HOST_UNITS_DIRECTORY.replaced

# The folder may hold other files, such as the script a service runs, but none of nuwa's own unit names.
assert_host_units_are_valid() {
  local folder=$1 unit
  [ -n "$HOST_UNITS" ] || return 0
  [ -n "$(units_in "$folder")" ] || { echo "HOST_UNITS names $HOST_UNITS, which has no .service or .timer file." >&2; return 1; }
  for unit in $(units_in "$folder"); do
    if is_named_like_nuwas_own "$unit"; then
      echo "$HOST_UNITS/$unit has the name of a unit nuwa installs itself; rename it." >&2
      return 1
    fi
  done
}

# A timer starts the service of its own name, so the names count without their suffix.
is_named_like_nuwas_own() {
  local own_unit own_name
  for own_unit in "$host_directory"/systemd/* "$host_directory"/release-request/*; do
    own_name=$(basename "$own_unit")
    [ "${own_name%.*}" != "${1%.*}" ] || return 0
  done
  return 1
}

# Changes the units only once all the new ones are ready, and puts the previous ones back if systemd refuses any.
# The caller then keeps the change with forget_previous_host_units, or undoes it with put_back_host_units.
install_host_units() {
  local folder=$1
  finish_interrupted_swap
  rm -rf "$incoming_units" "$previous_units" "$outgoing_units" "$replaced_units"
  [ -n "$HOST_UNITS" ] || [ -d "$HOST_UNITS_DIRECTORY" ] || return 0
  mkdir -p "$HOST_UNITS_DIRECTORY" "$incoming_units" "$replaced_units"
  [ -z "$HOST_UNITS" ] || copy_and_render_units "$folder" "$incoming_units"
  keep_units_installed_another_way
  cp -a "$HOST_UNITS_DIRECTORY" "$previous_units"
  if ! replace_host_units_with "$incoming_units"; then
    put_back_host_units
    echo "The new host units could not be installed."
    return 1
  fi
}

put_back_host_units() {
  [ -d "$previous_units" ] || return 0
  if replace_host_units_with "$previous_units" && install_units_from "$replaced_units"; then
    echo "The previous host units are back."
    forget_previous_host_units
  else
    echo "ROLLBACK INCOMPLETE: the previous host units could not be put back."
  fi
}

forget_previous_host_units() {
  rm -rf "$previous_units" "$replaced_units"
  # An empty folder records nothing.
  [ -n "$(units_in "$HOST_UNITS_DIRECTORY")" ] || rm -rf "$HOST_UNITS_DIRECTORY"
}

finish_interrupted_swap() {
  [ -d "$HOST_UNITS_DIRECTORY" ] || [ ! -d "$previous_units" ] || mv "$previous_units" "$HOST_UNITS_DIRECTORY"
}

copy_and_render_units() {
  local folder=$1 destination=$2 unit
  cp -R "$folder/." "$destination/"
  for unit in $(units_in "$folder"); do
    render_unit "$folder/$unit" >"$destination/$unit"
  done
}

keep_units_installed_another_way() {
  local unit installed_unit
  for unit in $(units_in "$incoming_units"); do
    installed_unit=$SYSTEMD_DIRECTORY/$APP_NAME-$unit
    [ ! -e "$installed_unit" ] || cmp -s "$HOST_UNITS_DIRECTORY/$unit" "$installed_unit" || cp -a "$installed_unit" "$replaced_units/$unit"
  done
}

# HOST_UNITS_DIRECTORY names every unit installed at each step, so the next release finishes one that was cut off.
# Bash ignores `set -e` in a function called as a condition, so each step says what its failure does.
replace_host_units_with() {
  local folder=$1 unit
  for unit in $(units_in "$HOST_UNITS_DIRECTORY"); do
    [ -e "$folder/$unit" ] || [ ! -e "$SYSTEMD_DIRECTORY/$APP_NAME-$unit" ] || remove_host_unit "$unit" || return 1
  done
  mv "$HOST_UNITS_DIRECTORY" "$outgoing_units" && mv "$folder" "$HOST_UNITS_DIRECTORY" || return 1
  rm -rf "$outgoing_units"
  install_units_from "$HOST_UNITS_DIRECTORY"
}

install_units_from() {
  local folder=$1 unit
  for unit in $(units_in "$folder"); do
    install_unit_file "$folder/$unit" || return 1
  done
  systemctl daemon-reload || return 1
  for unit in $(units_in "$folder" timer); do
    systemctl enable --now "$APP_NAME-$unit" || return 1
  done
}

install_unit_file() {
  local installed_unit
  installed_unit=$SYSTEMD_DIRECTORY/$APP_NAME-$(basename "$1")
  cp "$1" "$installed_unit.new" && mv -f "$installed_unit.new" "$installed_unit"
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
