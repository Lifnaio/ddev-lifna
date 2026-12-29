#!/usr/bin/env bash
#ddev-generated
set -euo pipefail

manifest=".lifna/environment.json"
env_file=".ddev/lifna/.env"
downloads=".ddev/.downloads"
database_chunk_size="${LIFNA_DATABASE_CHUNK_SIZE:-768k}"
files_chunk_size="${LIFNA_FILES_CHUNK_SIZE:-${database_chunk_size}}"

if [ -f "${env_file}" ]; then
  # shellcheck disable=SC1090
  source "${env_file}"
fi

json_value() {
  # shellcheck disable=SC2016
  php -r '
    $path = explode(".", $argv[1]);
    $file = $argv[2];
    if (! is_file($file)) {
        echo "";
        exit(0);
    }
    $data = json_decode(file_get_contents($file), true);
    $value = $data;
    foreach ($path as $part) {
        if (! is_array($value) || ! array_key_exists($part, $value)) {
            echo "";
            exit(0);
        }
        $value = $value[$part];
    }
    echo is_scalar($value) ? $value : "";
  ' "$1" "$manifest"
}

lifna_site="${LIFNA_SITE:-$(json_value site.slug)}"
lifna_environment="${LIFNA_ENVIRONMENT:-$(json_value environment.slug)}"
lifna_base_url="${LIFNA_BASE_URL:-$(json_value lifna.base_url)}"
lifna_token="${LIFNA_TOKEN:-}"
api_path="/api/ddev/v1/sites/${lifna_site}/environments/${lifna_environment}"

require_context() {
  if [ -z "${lifna_base_url}" ] || [ -z "${lifna_site}" ] || [ -z "${lifna_environment}" ]; then
    echo "Missing Lifna context. Run: ddev lifna connect --site=<site-slug> --environment=<env-slug>" >&2
    exit 64
  fi
}

validate_base_url() {
  if [ "${LIFNA_DEV_MODE:-0}" = "1" ]; then
    case "${lifna_base_url}" in
      https://*|http://localhost:*|http://localhost|http://127.0.0.1:*|http://127.0.0.1)
        return 0
        ;;
      *)
        echo "Dev mode allows HTTPS and local HTTP URLs only." >&2
        exit 64
        ;;
    esac
  fi

  case "${lifna_base_url}" in
    https://cloud.lifna.io|https://app.lifna.io|https://app.lifna.com) return 0 ;;
  esac
  echo "Refusing untrusted Lifna URL: ${lifna_base_url}" >&2
  echo "Expected https://cloud.lifna.io. Set LIFNA_DEV_MODE=1 only for local Lifna development." >&2
  exit 64
}

require_token() {
  if [ -z "${lifna_token}" ]; then
    cat >&2 <<'TOKEN'
Missing LIFNA_TOKEN.

Create a Lifna DDEV token, then run:
  ddev lifna connect --site=<site-slug> --environment=<env-slug>

Do not commit tokens to Git.
TOKEN
    exit 64
  fi
}

curl_lifna() {
  require_context
  validate_base_url
  require_token
  curl --fail-with-body --silent --show-error \
    -H "Authorization: Bearer ${lifna_token}" \
    -H "Accept: application/json" \
    "$@"
}

curl_lifna_quiet() {
  local response
  response="$(mktemp)"

  if curl_lifna "$@" > "${response}"; then
    rm -f "${response}"
    return 0
  fi

  if [ -s "${response}" ]; then
    lifna_error "$(cat "${response}")" "the request failed."
  fi

  rm -f "${response}"
  return 1
}

post_lifna() {
  curl_lifna -X POST "${lifna_base_url}${api_path}/$1"
}

upload_id() {
  php -r 'echo bin2hex(random_bytes(16));' 2>/dev/null || printf '%s-%s' "$(date +%s)" "$$"
}

file_size() {
  wc -c < "$1" | tr -d '[:space:]'
}

push_database_chunks() {
  local database_file="$1"
  local id
  local chunk_dir
  local chunk_total
  local index
  local size
  local chunk

  id="$(upload_id)"
  chunk_dir="${downloads}/db-push-chunks-${id}"
  rm -rf "${chunk_dir}"
  mkdir -p "${chunk_dir}"

  split -b "${database_chunk_size}" -d -a 6 "${database_file}" "${chunk_dir}/"
  chunk_total="$(find "${chunk_dir}" -type f | wc -l | tr -d '[:space:]')"
  size="$(file_size "${database_file}")"

  if [ "${chunk_total}" -lt 1 ]; then
    echo "Database dump is empty; nothing to push." >&2
    exit 66
  fi

  index=0
  for chunk in "${chunk_dir}"/*; do
    echo "Uploading database chunk $((index + 1))/${chunk_total}..."
    curl_lifna_quiet -X POST \
      -F "upload_id=${id}" \
      -F "chunk_index=${index}" \
      -F "chunk_total=${chunk_total}" \
      -F "database_chunk=@${chunk}" \
      "${lifna_base_url}${api_path}/push/database/chunk"
    index=$((index + 1))
  done

  curl_lifna -X POST \
    -F "upload_id=${id}" \
    -F "chunk_total=${chunk_total}" \
    -F "size=${size}" \
    "${lifna_base_url}${api_path}/push/database/complete"

  rm -rf "${chunk_dir}"
}

push_file_chunks() {
  local files_archive="$1"
  local id
  local chunk_dir
  local chunk_total
  local index
  local size
  local chunk

  id="$(upload_id)"
  chunk_dir="${downloads}/files-push-chunks-${id}"
  rm -rf "${chunk_dir}"
  mkdir -p "${chunk_dir}"

  split -b "${files_chunk_size}" -d -a 6 "${files_archive}" "${chunk_dir}/"
  chunk_total="$(find "${chunk_dir}" -type f | wc -l | tr -d '[:space:]')"
  size="$(file_size "${files_archive}")"

  if [ "${chunk_total}" -lt 1 ]; then
    echo "Files archive is empty; nothing to push." >&2
    exit 66
  fi

  index=0
  for chunk in "${chunk_dir}"/*; do
    echo "Uploading files chunk $((index + 1))/${chunk_total}..."
    curl_lifna_quiet -X POST \
      -F "upload_id=${id}" \
      -F "chunk_index=${index}" \
      -F "chunk_total=${chunk_total}" \
      -F "files_chunk=@${chunk}" \
      "${lifna_base_url}${api_path}/push/files/chunk"
    index=$((index + 1))
  done

  curl_lifna -X POST \
    -F "upload_id=${id}" \
    -F "chunk_total=${chunk_total}" \
    -F "size=${size}" \
    "${lifna_base_url}${api_path}/push/files/complete"

  rm -rf "${chunk_dir}"
}

# What Lifna says about the environment: its type, whether it takes transfers, and whether it accepts uploads.
load_environment() {
  local status
  if ! status="$(curl_lifna "${lifna_base_url}${api_path}")"; then
    printf '%s\n' "${status}" >&2
    return 1
  fi
  environment_type="$(json_field environment.type <<< "${status}")"
  environment_transfers="$(json_field environment.transfers <<< "${status}")"
  environment_accepts_uploads="$(json_field environment.accepts_uploads <<< "${status}")"
  environment_backs_up_first="$(json_field environment.backs_up_first <<< "${status}")"
  [ -n "${environment_type}" ]
}

# Reads one value from JSON on standard input. True is 1; false and missing are empty.
json_field() {
  # shellcheck disable=SC2016
  php -r '
    $value = json_decode(stream_get_contents(STDIN), true);
    foreach (explode(".", $argv[1]) as $part) {
        $value = is_array($value) ? ($value[$part] ?? null) : null;
    }
    echo is_scalar($value) ? $value : "";
  ' "$1"
}

# Lifna says whether an environment is production. Its slug can't: production is not always called main.
# DDEV gives provider commands no terminal, so the confirmation is a value people pass, not a prompt.
confirm_production() {
  local confirmation="$1"
  local question="$2"
  local how="$3"

  if [ "${environment_type}" != "production" ] || [ "${confirmation}" = "${lifna_site}/${lifna_environment}" ]; then
    return 0
  fi

  {
    echo "${lifna_site}/${lifna_environment} is a production environment. ${question}"
    echo "To go ahead, run:"
    echo "  ${how}"
  } >&2
  exit 67
}

require_environment() {
  if ! load_environment; then
    echo "Could not check whether ${lifna_site}/${lifna_environment} is production, so nothing was changed." >&2
    exit 1
  fi
}

confirm_production_push() {
  local backup="and Lifna does not take a backup first."

  require_environment
  # An older Lifna sends neither, and then nothing backs the environment up or keeps production locked.
  if [ -n "${environment_transfers}" ] || [ -n "${environment_backs_up_first}" ]; then
    backup="after Lifna has taken a backup."
    if [ -z "${environment_accepts_uploads}" ]; then
      echo "Uploads to ${lifna_site}/${lifna_environment} are off because it is production. Nothing was changed." >&2
      echo "The site's owner can allow them for an hour at ${lifna_base_url}/sites/${lifna_site}/export?tab=import&environment=${lifna_environment}" >&2
      exit 67
    fi
  fi
  confirm_production "${LIFNA_CONFIRM_PUSH:-}" \
    "A push replaces its live database and public files, ${backup}" \
    "ddev push lifna --environment=LIFNA_CONFIRM_PUSH=${lifna_site}/${lifna_environment}"
}

lifna_error() {
  local message
  message="$(json_field message <<< "$1")"
  echo "Lifna: ${message:-$2}" >&2
}

# Asks Lifna about a transfer, riding out short network drops.
transfer_request() {
  curl_lifna --retry 5 --retry-delay 2 --retry-connrefused --max-time 60 "$@"
}

# Follows a transfer until Lifna is done with it, and leaves its last answer in transfer_answer.
wait_for_transfer() {
  local id="$1"
  local shown=""
  local message
  local misses=0

  while true; do
    if transfer_answer="$(transfer_request "${lifna_base_url}${api_path}/transfers/${id}")"; then
      misses=0
      case "$(json_field status <<< "${transfer_answer}")" in
        complete) return 0 ;;
        failed|expired)
          lifna_error "${transfer_answer}" "the transfer failed."
          return 1
          ;;
      esac
      message="$(json_field message <<< "${transfer_answer}")"
      if [ -n "${message}" ] && [ "${message}" != "${shown}" ]; then
        echo "${message}"
        shown="${message}"
      fi
    else
      misses=$((misses + 1))
      if [ "${misses}" -ge 10 ]; then
        echo "Lost contact with Lifna, which carries on by itself. See the site's activity at ${lifna_base_url}/sites/${lifna_site}" >&2
        return 1
      fi
    fi
    sleep "${LIFNA_POLL_SECONDS:-5}"
  done
}

# One line for each part that hasn't arrived: number, offset, bytes, link and headers, separated by tabs.
missing_parts() {
  # shellcheck disable=SC2016
  php -r '
    $upload = json_decode(stream_get_contents(STDIN), true)["uploads"][$argv[1]] ?? null;
    if (! is_array($upload)) { exit(1); }
    foreach ($upload["parts"] as $part) {
        $fields = [$part["number"], ($part["number"] - 1) * $upload["part_bytes"], $part["bytes"], $part["url"]];
        foreach ($part["headers"] ?? [] as $name => $value) { $fields[] = "$name: $value"; }
        echo implode("\t", $fields), "\n";
    }
  ' "$1"
}

# The links go straight to object storage and carry their own permission, so the token stays out of these requests.
upload_part() {
  local archive="$1"
  local offset="$2"
  local bytes="$3"
  local url="$4"
  shift 4
  local part="${archive}.part"
  local options=()
  local header

  for header in "$@"; do
    options+=(-H "${header}")
  done
  tail -c "+$((offset + 1))" "${archive}" 2>/dev/null | head -c "${bytes}" > "${part}" || true
  curl --fail --silent --show-error --retry 5 --retry-all-errors --retry-delay "${LIFNA_RETRY_SECONDS:-5}" --connect-timeout 30 \
    --speed-limit 1024 --speed-time 120 "${options[@]}" -T "${part}" "${url}" > /dev/null
}

upload_parts() {
  local archive="$1"
  local kind="$2"
  local answer="$3"
  local id="$4"
  local bytes="$5"
  local round
  local parts
  local total
  local fields

  # Links expire, so a part that fails gets a fresh one before this gives up.
  for round in 1 2 3; do
    parts="$(missing_parts "${kind}" <<< "${answer}")" || return 1
    if [ -z "${parts}" ]; then
      return 0
    fi
    while IFS=$'\t' read -r -a fields; do
      total=$(( (fields[1] + fields[2]) * 100 / bytes ))
      if ! upload_part "${archive}" "${fields[1]}" "${fields[2]}" "${fields[@]:3}"; then
        echo "Part ${fields[0]} did not arrive (attempt ${round} of 3)." >&2
        break
      fi
      echo "Uploading ${kind}: ${total}%"
    done <<< "${parts}"
    answer="$(transfer_request "${lifna_base_url}${api_path}/transfers/${id}")" || return 1
  done
  [ -z "$(missing_parts "${kind}" <<< "${answer}")" ]
}

# Sends one archive to an environment on a Lifna Pod. Lifna backs the environment up before it imports anything.
push_transfer() {
  local archive="$1"
  local kind="$2"
  # Not in the downloads folder, which DDEV empties before every push.
  local state=".ddev/lifna/push-${kind}"
  local bytes
  local sha256
  local key
  local answer=""
  local id=""
  local status=""

  bytes="$(file_size "${archive}")"
  sha256="$(sha256sum "${archive}" | cut -d ' ' -f 1)"
  key="${lifna_base_url} ${lifna_site} ${lifna_environment} ${sha256}"

  # The same archive as last time carries on where it stopped.
  if [ -f "${state}" ] && [ "$(sed -n 1p "${state}")" = "${key}" ]; then
    id="$(sed -n 2p "${state}")"
    answer="$(transfer_request "${lifna_base_url}${api_path}/transfers/${id}" 2>/dev/null)" || answer=""
    status="$(json_field status <<< "${answer}")"
    case "${status}" in
      uploading) echo "Carrying on with the upload that was interrupted." ;;
      working) ;;
      *) status="" ;;
    esac
  fi

  if [ -z "${status}" ]; then
    if ! answer="$(curl_lifna -X POST -H "Content-Type: application/json" \
      --data "{\"direction\":\"push\",\"archives\":{\"${kind}\":{\"bytes\":${bytes},\"sha256\":\"${sha256}\"}},\"confirm\":\"${LIFNA_CONFIRM_PUSH:-}\"}" \
      "${lifna_base_url}${api_path}/transfers" 2>/dev/null)"; then
      lifna_error "${answer}" "the upload could not be started. Nothing was changed."
      exit 1
    fi
    id="$(json_field id <<< "${answer}")"
    mkdir -p "$(dirname "${state}")"
    printf '%s\n%s\n' "${key}" "${id}" > "${state}"
    status="uploading"
  fi

  if [ "${status}" = "uploading" ]; then
    if ! upload_parts "${archive}" "${kind}" "${answer}" "${id}" "${bytes}"; then
      rm -f "${archive}.part"
      echo "The upload stopped. Nothing on ${lifna_site}/${lifna_environment} was changed. Run the command again to try once more." >&2
      exit 1
    fi
    rm -f "${archive}.part"
    if ! answer="$(transfer_request -X POST "${lifna_base_url}${api_path}/transfers/${id}/complete" 2>/dev/null)"; then
      lifna_error "${answer}" "the import could not be started. Nothing was changed."
      exit 1
    fi
  fi

  if ! wait_for_transfer "${id}"; then
    rm -f "${state}"
    exit 1
  fi
  rm -f "${state}"
  json_field message <<< "${transfer_answer}"
  echo
}

# Has Lifna make a copy, then downloads it. A copy of production has personal data removed before it leaves.
pull_transfer() {
  local kind="$1"
  local target="$2"
  local answer
  local id
  local expected

  rm -f "${target}" "${target}.part"
  if ! answer="$(curl_lifna -X POST -H "Content-Type: application/json" \
    --data "{\"direction\":\"pull\",\"kinds\":[\"${kind}\"]}" "${lifna_base_url}${api_path}/transfers" 2>/dev/null)"; then
    lifna_error "${answer}" "the copy could not be started."
    return 1
  fi
  id="$(json_field id <<< "${answer}")"
  wait_for_transfer "${id}" || return 1

  expected="$(json_field "downloads.${kind}.sha256" <<< "${transfer_answer}")"
  if ! curl --fail --silent --show-error --retry 5 --retry-all-errors --connect-timeout 30 \
    --speed-limit 1024 --speed-time 120 -C - -o "${target}.part" "$(json_field "downloads.${kind}.url" <<< "${transfer_answer}")" \
    || [ "$(sha256sum "${target}.part" | cut -d ' ' -f 1)" != "${expected}" ]; then
    rm -f "${target}.part"
    echo "Lifna: the download did not complete. Run the command again." >&2
    return 1
  fi
  mv "${target}.part" "${target}"
  if [ "${kind}" = "db" ] && [ "$(json_field scrubbed <<< "${transfer_answer}")" = "1" ]; then
    echo "Personal data was removed from this copy, so everyone's password is different. Use \`ddev drush uli\` to sign in."
  fi
  # Lifna deletes the copy after a day anyway.
  curl_lifna_quiet -X DELETE "${lifna_base_url}${api_path}/transfers/${id}" 2>/dev/null || true
}

pull_archive() {
  local kind="$1"
  local path="$2"
  local target="$3"

  if ! load_environment; then
    echo "Could not reach ${lifna_site}/${lifna_environment} on Lifna." >&2
    return 1
  fi
  if [ -n "${environment_transfers}" ]; then
    pull_transfer "${kind}" "${target}"
  else
    download "${path}" "${target}"
  fi
}

# With -o, curl writes an error response to the output file, which hides Lifna's reason.
download() {
  local path="$1"
  local target="$2"

  rm -f "${target}"
  if curl_lifna -L "${lifna_base_url}${api_path}/${path}" -o "${target}.part" && gzip -t "${target}.part"; then
    mv "${target}.part" "${target}"
    return 0
  fi

  # shellcheck disable=SC2016
  php -r '
    $body = is_file($argv[1]) ? json_decode((string) file_get_contents($argv[1], false, null, 0, 65536), true) : null;
    fwrite(STDERR, "Lifna: " . ($body["message"] ?? "the download did not complete. Run the command again.") . "\n");
  ' "${target}.part"
  rm -f "${target}.part"
  return 1
}

validate_tar_paths() {
  local archive="$1"

  tar -tzf "${archive}" | while IFS= read -r entry; do
    case "${entry}" in
      /*|../*|*/../*|..|*/..)
        echo "Unsafe path in Lifna files archive: ${entry}" >&2
        exit 1
        ;;
    esac
  done
}

case "${1:-status}" in
  info)
    require_context
    echo "${lifna_site}.${lifna_environment} @ ${lifna_base_url}"
    ;;
  doctor)
    require_context
    echo "Lifna site: ${lifna_site}"
    echo "Lifna environment: ${lifna_environment}"
    echo "Lifna base URL: ${lifna_base_url}"
    if [ -n "${lifna_token}" ]; then
      echo "Token: present"
    else
      echo "Token: missing"
    fi
    ;;
  auth)
    curl_lifna_quiet "${lifna_base_url}${api_path}"
    echo "Authenticated to Lifna as ${lifna_site}/${lifna_environment}."
    ;;
  login)
    require_context
    echo "Open Lifna and create a local access token for ${lifna_site}/${lifna_environment}:"
    echo "  ${lifna_base_url}/sites/${lifna_site}/export?tab=ddev&environment=${lifna_environment}"
    ;;
  status)
    require_context
    validate_base_url
    require_token
    if ! answer="$(curl_lifna "${lifna_base_url}${api_path}")"; then
      lifna_error "${answer}" "could not check ${lifna_site}/${lifna_environment}."
      exit 1
    fi
    printf '%s\n' "${answer}"
    ;;
  check)
    # For connect, which has to tell a refusal from a Lifna it can't reach.
    if answer="$(curl_lifna --max-time 20 "${lifna_base_url}${api_path}" 2>/dev/null)"; then
      echo "accepted $(json_field environment.name <<< "${answer}")"
    elif [ -n "$(json_field message <<< "${answer}")" ]; then
      echo "refused $(json_field message <<< "${answer}")"
    else
      echo "unreachable"
    fi
    ;;
  spinup)
    post_lifna spinup
    ;;
  pause)
    require_environment
    confirm_production "${2:-}" "Pausing it takes the live site offline." \
      "ddev lifna pause ${lifna_site}/${lifna_environment}"
    post_lifna pause
    ;;
  open)
    require_context
    # shellcheck disable=SC2016
    curl_lifna "${lifna_base_url}${api_path}" | php -r '
      $payload = json_decode(stream_get_contents(STDIN), true);
      echo $payload["environment"]["url"] ?? "";
      echo "\n";
    '
    ;;
  pull-db)
    mkdir -p "${downloads}"
    pull_archive db pull/database "${downloads}/db.sql.gz"
    echo "Downloaded Lifna database to ${downloads}/db.sql.gz"
    ;;
  pull-files)
    mkdir -p "${downloads}"
    pull_archive files pull/files "${downloads}/files.tar.gz"
    validate_tar_paths "${downloads}/files.tar.gz"
    rm -rf "${downloads}/files" "${downloads}/files-extracted"
    mkdir -p "${downloads}/files-extracted"
    tar -xzf "${downloads}/files.tar.gz" -C "${downloads}/files-extracted"
    # Lifna archives the files directory itself. DDEV copies what is inside .downloads/files into the
    # project's files directory, so the archive's own top level has to go or files end up in files/files.
    if [ -d "${downloads}/files-extracted/files" ]; then
      mv "${downloads}/files-extracted/files" "${downloads}/files"
    else
      mkdir -p "${downloads}/files"
    fi
    rm -rf "${downloads}/files-extracted" "${downloads}/files.tar.gz"
    echo "Downloaded Lifna files to ${downloads}/files"
    ;;
  push-db)
    if [ ! -f "${downloads}/db.sql.gz" ]; then
      echo "DDEV did not provide ${downloads}/db.sql.gz for push." >&2
      exit 66
    fi
    confirm_production_push
    if [ -n "${environment_transfers}" ]; then
      # The dump ends with the time it was made, which would make an unchanged database look like a new upload.
      gzip -dc "${downloads}/db.sql.gz" | LC_ALL=C sed '$ s/^-- Dump completed on .*/-- Dump completed/' | gzip -n > "${downloads}/db-push.sql.gz"
      push_transfer "${downloads}/db-push.sql.gz" db
      rm -f "${downloads}/db-push.sql.gz"
    else
      push_database_chunks "${downloads}/db.sql.gz"
    fi
    ;;
  push-files)
    mkdir -p "${downloads}"
    confirm_production_push
    files_parent="${DDEV_DOCROOT:-web}/sites/default"
    if [ ! -d "${files_parent}/files" ]; then
      echo "No Drupal files directory found at ${files_parent}/files." >&2
      exit 66
    fi
    # In name order, so an interrupted upload of unchanged files can carry on.
    tar --sort=name -czf "${downloads}/files-push.tar.gz" -C "${files_parent}" files
    validate_tar_paths "${downloads}/files-push.tar.gz"
    if [ -n "${environment_transfers}" ]; then
      push_transfer "${downloads}/files-push.tar.gz" files
      rm -f "${downloads}/files-push.tar.gz"
    else
      push_file_chunks "${downloads}/files-push.tar.gz"
    fi
    ;;
  *)
    echo "Unknown Lifna command: $1" >&2
    exit 64
    ;;
esac
