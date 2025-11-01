#!/usr/bin/env bash

# This script is designed to collect SMART data from various types of
# disks (ATA, NVMe) and format it for Prometheus monitoring.

smartmon_version="0.3.17"

# Configurable flag to indicate Seagate-specific behavior
seagate_special=false

# Function to parse command line arguments for Seagate flag
parse_command_line_arguments() {
  while [[ "$#" -gt 0 ]]; do
    case $1 in
      -v|--version)
        echo "smartmon_version: $smartmon_version"
        exit 0
        ;;
      --seagate_special)
        seagate_special=true
        shift
        ;;
      *)
        # Ignore unknown options when in Bats test mode
        if [ -z "$BATS_RUN_SKIP" ]; then
          echo "Unknown option: $1"
          exit 1
        else
          shift
        fi
        ;;
    esac
  done
}

# Check if this script is run as root
# Do not exit if test is run by bats
check_root() {
  if [ "$EUID" -ne 0 ] && [ -z "$BATS_RUN_SKIP" ]; then
      echo "This script must be run as root"
      exit 1
  fi
}

# Check if the 'jq' command is available.
ensure_jq_installed() {
  if ! command -v jq &>/dev/null; then
    echo "jq could not be found. Please install it:"
    echo "https://jqlang.github.io/jq/download/"
    exit 1
  fi
}

# Parse and extract SMART information from the provided JSON.
# The function extracts various fields and prints them in a formatted manner.
# Arguments:
#   $1 - Disk name
#   $2 - Disk type
#   $3 - JSON string containing SMART information
parse_smartctl_info_json() {
  local device_infos=""
  local disk="$1"
  local disk_type="$2"
  local json="$3"
  local labels="disk=\"${disk}\",type=\"${disk_type}\""

  declare -a keys_general=("model_family" "model_name" "device_model" "serial_number" "firmware_version" "vendor" "product" "revision" "lun_id" "user_capacity.bytes")
  declare -a keys_binary=("smart_support.available" "smart_support.enabled" "smart_status.passed")

  # Print the extracted information in Prometheus format
  # Note: use TABS for indentation
  device_infos=$(cat <<-EOF
device_info{${labels},
EOF
)

  for key in "${keys_general[@]}"; do
  # Added escaping for special characters
  # Replace dots with underscores in label names for Prometheus compatibility
  	label_name="${key//./_}"
  	device_infos+="$label_name="\"$(jq -r --arg key "$key" 'getpath($key | split(".")) // empty' <<< "$json" | sed 's/"/\\"/g')\"\,
  done

  # Remove the last comma
  device_infos_jsonized=${device_infos%,}

  echo "$device_infos_jsonized""}" "1"

  for key in "${keys_binary[@]}"; do
    value=$(jq -r --arg key "$key" 'getpath($key | split(".")) // "not_found"' <<< "$json")
    if [ "$value" == "not_found" ]; then
      echo "Warning: Key $key not found in JSON" >&2
      continue
    fi
    if [ "$value" == "true" ]; then
        value=1
    elif [ "$value" == "false" ]; then
        value=0
    fi
    echo "$(echo "$key" | tr '.' '_'){${labels}} ${value}"
  done
  
  local disk_size_bytes	
  disk_size_bytes=$(echo "$json" | jq -r '.user_capacity.bytes // empty')
  if [[ -n "$disk_size_bytes" && "$disk_size_bytes" != "null" ]]; then
    echo "user_capacity_bytes{${labels}} ${disk_size_bytes}"
  fi
}

# Parse and extract ATA SMART attributes from the provided JSON.
# The function extracts various fields and prints them in a formatted manner.
# Arguments:
#   $1 - Disk name
#   $2 - Disk type
#   $3 - JSON string containing SMART attributes
#   $4 - Sector size for calculating written_bytes
parse_smartctl_attributes_json() {
  local disk="$1"
  local disk_type="$2"
  local sector_size="$3"
  local json="$4"
  local labels="disk=\"${disk}\",type=\"${disk_type}\""

  # return early if no input
  if [ "$json" == {} ]; then
    return 0
  fi

  # Extract and format SMART attributes using jq
  echo "$json" | jq -r '
    .ata_smart_attributes.table[] |
    select(
      .id and
      .name and
      (.value | type != "array") and
      (.worst | type != "array") and
      (.thresh | type != "array") and
      (.raw.value | type != "array")
    ) |
    [
      .id,
      (.name | gsub("-"; "_")),
      .value,
      .worst,
      .thresh,
      (.raw.string | capture("(?<num>^[0-9]+)") | .num)
    ] | @tsv
  ' | while IFS=$'\t' read -r id name value worst thresh raw; do

    local metric_name

    metric_name="${name//\//_}_value"
    printf "%s{%s,smart_id=\"%s\"} %s\n" \
      "$(echo "$metric_name" | awk '{print tolower($0)}')" \
      "$labels" \
      "$id" \
      "$value"

    metric_name="${name//\//_}_worst"
    printf "%s{%s,smart_id=\"%s\"} %s\n" \
      "$(echo "$metric_name" | awk '{print tolower($0)}')" \
      "$labels" \
      "$id" \
      "$worst"

    metric_name="${name//\//_}_threshold"
    printf "%s{%s,smart_id=\"%s\"} %s\n" \
      "$(echo "$metric_name" | awk '{print tolower($0)}')" \
      "$labels" \
      "$id" \
      "$thresh"

    metric_name="${name//\//_}_raw_value"
    printf "%s{%s,smart_id=\"%s\"} %s\n" \
      "$(echo "$metric_name" | awk '{print tolower($0)}')" \
      "$labels" \
      "$id" \
      "$raw"

    # Calculate written_bytes for SATA devices
    if [[ "$name" =~ ^Total_LBAs_Written$ ]]; then
      local written_bytes=$((raw * sector_size))
      printf "written_bytes{%s} %s\n" "$labels" "$written_bytes"
    fi
  done

  # Extract and format temperature
  local temperature
  temperature=$(echo "$json" | jq -r '.temperature.current // empty')

  if [[ -n "$temperature" ]]; then
    printf "temperature_current{%s} %s\n" "$labels" "$temperature"
  fi
}

# Parse and extract NVMe SMART attributes from the provided JSON.
# The function extracts various fields and prints them in a formatted manner.
# Arguments:
#   $1 - Disk name
#   $2 - Disk type
#   $3 - JSON string containing NVMe SMART attributes
parse_smartctl_nvme_attributes_json() {
  local disk="$1"
  local disk_type="$2"
  local json="$3"
  local labels="disk=\"${disk}\",type=\"${disk_type}\""

  # return early if no input
  if [ "$json" == {} ]; then
    return 0
  fi

  # Extract and format NVMe SMART attributes using jq
  echo "$json" | jq -r '
    .nvme_smart_health_information_log |
    to_entries[] |
    select(.key and (.value | type != "array")) |
    [
      (.key | gsub("-"; "_")),
      .value
    ] | @tsv
  ' | while IFS=$'\t' read -r key value; do
    local metric_name="${key}"
    # Data Units Written: Represents the number of 512-byte data units written.
    # It is reported as thousends 1 = 1000 units of 512 bytes)
    # Block-sizes different from 512 will be converted to 512
    if [ "${metric_name}" == "data_units_written" ]; then
      local written_bytes=$((value * 512 *1000))
      echo "written_bytes{${labels}} ${written_bytes}"
    fi
    echo "$(echo "${metric_name}" | awk '{print tolower($0)}'){${labels}} ${value}"
  done
}

# AWK script to format the output in Prometheus format.
# This script processes the sorted output to add HELP and TYPE comments
# for each unique metric.
# v = $1 is used to store last metric and avoid duplicates in the next run
# This is used to track the last seen metric name to avoid printing duplicate help and type lines.
format_output_awk="$(
  cat <<'OUTPUTAWK'
BEGIN { v = "" }
(v != $1 && $0 != $1 ){
  print "# HELP smartmon_" $1 " SMART metric " $1;
  print "# TYPE smartmon_" $1 " gauge";
  v = $1
}
($0 != $1 ) {print "smartmon_" $0}
OUTPUTAWK
)"

# Format the output using awk.
# This function sorts the input and processes it using the awk script defined above.
format_output() {
  sort |
    awk -F'{' "${format_output_awk}"
}

# Get the smartctl version and output it in Prometheus format.
# Exits if version is too old.
output_smartctl_version() {
  # Get the smartctl version
  local smartctl_version
  smartctl_version=$(/usr/sbin/smartctl -V | head -n1 | awk '$1 == "smartctl" {print $2}')

  # Output the smartctl version in Prometheus format
  echo "smartctl_version{version=\"${smartctl_version}\"} 1" | format_output

  # Exit if smartctl version is less than 6
  if [[ "$(expr "${smartctl_version}" : '\([0-9]*\)\..*')" -lt 6 ]]; then
    echo "Error: smartctl version is less than 6." >&2
    exit 1
  fi
}

# Check if a storage device is active.
# Arguments:
#   $1 - Disk name
#   $2 - Disk type
# Returns 0 if the device is active, and a non-zero value otherwise.
is_device_active() {
  local disk=$1
  local type=$2
  /usr/sbin/smartctl -n standby "${disk}" > /dev/null
}

# This function processes a single storage device.
# Arguments:
#   $1 - Disk name
#   $2 - Disk type
# Performed operations:
# - Record the time of the smartctl run
# - Check if the device is active
# - Skip inactive devices
# - Get and parses SMART information
# - Get and parses SMART attributes
# Returns nothing
process_device() {
  local disk=$1
  local type=$2
  local active=1

  # Record the time of smartctl run
  local metric_name="smartctl_run"
  echo "$(echo "${metric_name}" | awk '{print tolower($0)}'){disk=\"${disk}\",type=\"${type}\"}" "$(TZ=UTC date '+%s')"

  # Check if the device is active
  if is_device_active "${disk}" "${type}"; then
    active=1
  else
    active=0
  fi
  metric_name="device_active"
  # make metric names lowercase
  echo "$(echo "${metric_name}" | awk '{print tolower($0)}'){disk=\"${disk}\",type=\"${type}\"}" "${active}"

  # Skip inactive devices
  test ${active} -eq 0 && return

  # Get and parse SMART information
  local info_json
  info_json=$(/usr/sbin/smartctl -i -j "${disk}")

  parse_smartctl_info_json "${disk}" "${type}" "${info_json}"

  # Get and parse SMART attributes
  # This part contains a special case for some Seagate drives
  local attributes_json
  if [ "$seagate_special" = true ] && [[ "$type" == sat* ]]; then
    local model_name
    model_name=$(echo "$info_json" | jq -r '.model_name // empty')

    if [[ "$model_name" == ST* ]]; then
      attributes_json=$(/usr/sbin/smartctl -A -j -v 1,raw48:54 -v 7,raw48:54 "${disk}")
    else
      attributes_json=$(/usr/sbin/smartctl -A -j "${disk}")
    fi
  else
    attributes_json=$(/usr/sbin/smartctl -A -j "${disk}")
  fi

  case ${type} in
    sat|sat+megaraid*)
      # Extract sector size from info_json for SATA devices
      local sector_size=512
      local extracted_sector_size
      extracted_sector_size=$(echo "$info_json" | jq -r '.logical_block_size')
      if [ "$extracted_sector_size" != "null" ]; then
        sector_size="$extracted_sector_size"
      fi

      parse_smartctl_attributes_json "${disk}" "${type}" "${sector_size}" "${attributes_json}"
      ;;
    nvme)
      parse_smartctl_nvme_attributes_json "${disk}" "${type}" "${attributes_json}"
      ;;
    *)
      echo "disk type is not supported: ${type}"
      exit 1
      ;;
  esac
}

# Main function to orchestrate the script.
main() {
  parse_command_line_arguments "$@"
  check_root
  ensure_jq_installed

  output_smartctl_version

  # Get the list of devices
  local device_list
  device_list=$(/usr/sbin/smartctl --scan-open | awk '/^\/dev/{print $1 "|" $3}')

  # Iterate over each device and gather SMART information
  for device in ${device_list}; do
    local disk; disk=$(echo "${device}" | cut -f1 -d'|')
    local type; type=$(echo "${device}" | cut -f2 -d'|')

    process_device "${disk}" "${type}"
  done | format_output
}

# Run the main function
main "$@"
