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
  local trusted_url="https://app.lifna.io"
  local legacy_trusted_url="https://app.lifna.com"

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

  if [ "${lifna_base_url}" != "${trusted_url}" ] && [ "${lifna_base_url}" != "${legacy_trusted_url}" ]; then
    echo "Refusing untrusted Lifna URL: ${lifna_base_url}" >&2
    echo "Expected ${trusted_url}. Set LIFNA_DEV_MODE=1 only for local Lifna development." >&2
    exit 64
  fi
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
    cat "${response}" >&2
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

environment_type() {
  local status
  if ! status="$(curl_lifna "${lifna_base_url}${api_path}")"; then
    printf '%s\n' "${status}" >&2
    return 1
  fi
  # shellcheck disable=SC2016
  printf '%s' "${status}" | php -r '
    $type = json_decode(stream_get_contents(STDIN), true)["environment"]["type"] ?? "";
    if ($type === "") { exit(1); }
    echo $type;
  '
}

# Lifna says whether an environment is production. Its slug can't: production is not always called main.
# DDEV gives provider commands no terminal, so the confirmation is a value people pass, not a prompt.
confirm_production() {
  local confirmation="$1"
  local question="$2"
  local how="$3"
  local type

  if ! type="$(environment_type)"; then
    echo "Could not check whether ${lifna_site}/${lifna_environment} is production, so nothing was changed." >&2
    exit 1
  fi

  if [ "${type}" != "production" ] || [ "${confirmation}" = "${lifna_site}/${lifna_environment}" ]; then
    return 0
  fi

  {
    echo "${lifna_site}/${lifna_environment} is a production environment. ${question}"
    echo "To go ahead, run:"
    echo "  ${how}"
  } >&2
  exit 67
}

confirm_production_push() {
  confirm_production "${LIFNA_CONFIRM_PUSH:-}" \
    "A push replaces its live database and public files, and Lifna does not take a backup first." \
    "ddev push lifna --environment=LIFNA_CONFIRM_PUSH=${lifna_site}/${lifna_environment}"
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
    echo "  ${lifna_base_url}/sites/${lifna_site}/export"
    ;;
  status)
    curl_lifna "${lifna_base_url}${api_path}"
    ;;
  spinup)
    post_lifna spinup
    ;;
  pause)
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
    download pull/database "${downloads}/db.sql.gz"
    echo "Downloaded Lifna database to ${downloads}/db.sql.gz"
    ;;
  pull-files)
    mkdir -p "${downloads}"
    download pull/files "${downloads}/files.tar.gz"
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
    push_database_chunks "${downloads}/db.sql.gz"
    ;;
  push-files)
    mkdir -p "${downloads}"
    confirm_production_push
    files_parent="${DDEV_DOCROOT:-web}/sites/default"
    if [ ! -d "${files_parent}/files" ]; then
      echo "No Drupal files directory found at ${files_parent}/files." >&2
      exit 66
    fi
    tar -czf "${downloads}/files-push.tar.gz" -C "${files_parent}" files
    validate_tar_paths "${downloads}/files-push.tar.gz"
    push_file_chunks "${downloads}/files-push.tar.gz"
    ;;
  *)
    echo "Unknown Lifna command: $1" >&2
    exit 64
    ;;
esac
