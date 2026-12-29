#!/usr/bin/env bats

setup() {
  set -eu -o pipefail
  export DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." >/dev/null 2>&1 && pwd)"
  export PROJNAME="lifna-addon-${BATS_TEST_NUMBER:-0}-${RANDOM:-0}"
  export TESTDIR="${BATS_TMPDIR}/${PROJNAME}"
  export TEST_BASH="${BASH:-bash}"
  rm -rf "${TESTDIR}"
  mkdir -p "${TESTDIR}"
  cd "${TESTDIR}"
}

teardown() {
  set +e
  if [ -n "${FAKE_LIFNA_PID:-}" ]; then
    kill "${FAKE_LIFNA_PID}"
  fi
  if command -v ddev >/dev/null 2>&1; then
    ddev stop --unlist "${PROJNAME}" >/dev/null 2>&1
    ddev delete -Oy "${PROJNAME}" >/dev/null 2>&1
  fi
  cd "${DIR}"
  rm -rf "${TESTDIR}"
}

create_fake_curl() {
  mkdir -p "${TESTDIR}/bin"
  cat > "${TESTDIR}/bin/curl" <<'SH'
#!/usr/bin/env bash
set -eu

out=""
if [ -n "${FAKE_CURL_LOG:-}" ]; then
  printf '%s\n' "$*" >> "${FAKE_CURL_LOG}"
fi

while [ "$#" -gt 0 ]; do
  case "$1" in
    -o)
      out="$2"
      shift 2
      ;;
    *)
      shift
      ;;
  esac
done

if [ -n "${out}" ]; then
  if [ -n "${FAKE_CURL_ERROR:-}" ]; then
    printf '%s' "${FAKE_CURL_ERROR}" > "${out}"
    exit 22
  fi
  cp "${FAKE_CURL_ARCHIVE}" "${out}"
else
  printf '{"environment":{"url":"https://example.com","type":"%s"}}\n' "${FAKE_ENVIRONMENT_TYPE-development}"
fi
SH
  chmod +x "${TESTDIR}/bin/curl"
}

create_tar() {
  local archive="$1"
  local entry="$2"
  command -v python3 >/dev/null 2>&1 || skip "python3 is required for tar fixture creation"

  python3 - "$archive" "$entry" <<'PY'
import io
import sys
import tarfile

archive, entry = sys.argv[1], sys.argv[2]
payload = b"fixture"
info = tarfile.TarInfo(entry)
info.size = len(payload)

with tarfile.open(archive, "w:gz") as tar:
    tar.addfile(info, io.BytesIO(payload))
PY
}

@test "generated files carry ddev-generated markers" {
  grep -q '#ddev-generated' "${DIR}/providers/lifna.yaml"
  grep -q '#ddev-generated' "${DIR}/commands/host/lifna"
  grep -q '#ddev-generated' "${DIR}/lifna/client.sh"
  grep -q '#ddev-generated' "${DIR}/lifna/.gitignore"
}

@test "connect writes scoped manifest and local token file from environment token" {
  run env DDEV_APPROOT="${TESTDIR}" DDEV_SITENAME="unit" LIFNA_TOKEN="lft_test_secret" \
    "${DIR}/commands/host/lifna" connect \
    --site=dream-site \
    --environment=main

  [ "$status" -eq 0 ]
  [ -f "${TESTDIR}/.lifna/environment.json" ]
  [ -f "${TESTDIR}/.ddev/lifna/.env" ]
  grep -q '"base_url": "https://cloud.lifna.io"' "${TESTDIR}/.lifna/environment.json"
  grep -q '"slug": "dream-site"' "${TESTDIR}/.lifna/environment.json"
  grep -q "LIFNA_TOKEN='lft_test_secret'" "${TESTDIR}/.ddev/lifna/.env"
}

@test "connect rejects command-line tokens" {
  run env DDEV_APPROOT="${TESTDIR}" DDEV_SITENAME="unit" \
    "${DIR}/commands/host/lifna" connect \
    --site=dream-site \
    --environment=main \
    --token=lft_leaky

  [ "$status" -eq 64 ]
  [[ "$output" == *"Do not pass Lifna tokens"* ]]
  [ ! -f "${TESTDIR}/.ddev/lifna/.env" ]
}

@test "connect rejects tenant site URLs as base URLs" {
  run env DDEV_APPROOT="${TESTDIR}" DDEV_SITENAME="unit" LIFNA_TOKEN="lft_test_secret" \
    "${DIR}/commands/host/lifna" connect \
    --site=dream-site \
    --environment=main \
    --base-url=https://dream-site.lifna.site

  [ "$status" -eq 64 ]
  [[ "$output" == *"--base-url should be the Lifna app URL"* ]]
}

@test "connect rejects untrusted production base URLs" {
  run env DDEV_APPROOT="${TESTDIR}" DDEV_SITENAME="unit" LIFNA_TOKEN="lft_test_secret" \
    "${DIR}/commands/host/lifna" connect \
    --site=dream-site \
    --environment=main \
    --base-url=https://evil.example

  [ "$status" -ne 0 ]
  [[ "$output" == *"Refusing untrusted Lifna URL"* ]]
}

@test "connect links to the token form for this environment" {
  run env -u LIFNA_TOKEN DDEV_APPROOT="${TESTDIR}" DDEV_SITENAME="unit" \
    "${DIR}/commands/host/lifna" connect --site=dream-site --environment=develop <<< "lft_test_secret"

  [ "$status" -eq 0 ]
  [[ "$output" == *"Token URL: https://cloud.lifna.io/sites/dream-site/export?tab=ddev&environment=develop"* ]]
}

@test "connect accepts the addresses Lifna has used" {
  for address in https://cloud.lifna.io https://app.lifna.io; do
    run env DDEV_APPROOT="${TESTDIR}" DDEV_SITENAME="unit" LIFNA_TOKEN="lft_test_secret" \
      "${DIR}/commands/host/lifna" connect --site=dream-site --base-url="${address}"
    [ "$status" -eq 0 ]
    rm .ddev/lifna/.env
    run env LIFNA_SITE=dream-site LIFNA_ENVIRONMENT=main LIFNA_BASE_URL="${address}" "${TEST_BASH}" "${DIR}/lifna/client.sh" status
    [[ "$output" != *"untrusted"* ]]
    [[ "$output" == *"Missing LIFNA_TOKEN"* ]]
  done
}

@test "connect allows localhost only when dev mode is explicit" {
  run env DDEV_APPROOT="${TESTDIR}" DDEV_SITENAME="unit" LIFNA_TOKEN="lft_test_secret" \
    "${DIR}/commands/host/lifna" connect \
    --site=dream-site \
    --environment=main \
    --base-url=http://127.0.0.1:8080 \
    --dev

  [ "$status" -eq 0 ]
  grep -q '"base_url": "http://127.0.0.1:8080"' "${TESTDIR}/.lifna/environment.json"
}

@test "doctor reports token presence without printing token value" {
  run env LIFNA_SITE=dream-site LIFNA_ENVIRONMENT=main LIFNA_BASE_URL=https://app.lifna.io LIFNA_TOKEN=lft_super_secret \
    "${TEST_BASH}" "${DIR}/lifna/client.sh" doctor

  [ "$status" -eq 0 ]
  [[ "$output" == *"Token: present"* ]]
  [[ "$output" != *"lft_super_secret"* ]]
}

@test "client refuses untrusted base URL before making a request" {
  run env LIFNA_SITE=dream-site LIFNA_ENVIRONMENT=main LIFNA_BASE_URL=https://evil.example LIFNA_TOKEN=lft_test_secret \
    "${TEST_BASH}" "${DIR}/lifna/client.sh" status

  [ "$status" -eq 64 ]
  [[ "$output" == *"Refusing untrusted Lifna URL"* ]]
}

run_client() {
  run env PATH="${TESTDIR}/bin:${PATH}" FAKE_CURL_LOG="${TESTDIR}/curl.log" LIFNA_SITE=dream-site LIFNA_BASE_URL=https://app.lifna.io \
    LIFNA_TOKEN=lft_test_secret "$@"
}

@test "production push is refused without confirmation, whatever the environment is called" {
  create_fake_curl
  mkdir -p .ddev/.downloads web/sites/default/files
  printf 'fake-db' > .ddev/.downloads/db.sql.gz

  for action in push-db push-files; do
    run_client FAKE_ENVIRONMENT_TYPE=production LIFNA_ENVIRONMENT=www "${TEST_BASH}" "${DIR}/lifna/client.sh" "${action}"

    [ "$status" -eq 67 ]
    [[ "$output" == *"dream-site/www is a production environment"* ]]
    [[ "$output" == *"ddev push lifna --environment=LIFNA_CONFIRM_PUSH=dream-site/www"* ]]
  done
  [ "$(grep -c '/push/' "${TESTDIR}/curl.log" || true)" -eq 0 ]
}

@test "production push needs the confirmation to name the same environment" {
  create_fake_curl
  mkdir -p .ddev/.downloads
  printf 'fake-db' > .ddev/.downloads/db.sql.gz

  run_client FAKE_ENVIRONMENT_TYPE=production LIFNA_ENVIRONMENT=main LIFNA_CONFIRM_PUSH=dream-site/develop \
    "${TEST_BASH}" "${DIR}/lifna/client.sh" push-db
  [ "$status" -eq 67 ]

  run_client FAKE_ENVIRONMENT_TYPE=production LIFNA_ENVIRONMENT=main LIFNA_CONFIRM_PUSH=dream-site/main \
    "${TEST_BASH}" "${DIR}/lifna/client.sh" push-db
  [ "$status" -eq 0 ]
  [ "$(grep -c '/push/database/complete' "${TESTDIR}/curl.log")" -eq 1 ]
}

@test "push stops when Lifna does not say what type the environment is" {
  create_fake_curl
  mkdir -p .ddev/.downloads
  printf 'fake-db' > .ddev/.downloads/db.sql.gz

  run_client FAKE_ENVIRONMENT_TYPE= LIFNA_ENVIRONMENT=develop "${TEST_BASH}" "${DIR}/lifna/client.sh" push-db

  [ "$status" -eq 1 ]
  [[ "$output" == *"nothing was changed"* ]]
  [ "$(grep -c '/push/' "${TESTDIR}/curl.log" || true)" -eq 0 ]
}

@test "pausing production needs its name" {
  create_fake_curl

  run_client FAKE_ENVIRONMENT_TYPE=production LIFNA_ENVIRONMENT=main "${TEST_BASH}" "${DIR}/lifna/client.sh" pause
  [ "$status" -eq 67 ]
  [[ "$output" == *"ddev lifna pause dream-site/main"* ]]
  [ "$(grep -c '/pause' "${TESTDIR}/curl.log" || true)" -eq 0 ]

  run_client FAKE_ENVIRONMENT_TYPE=production LIFNA_ENVIRONMENT=main "${TEST_BASH}" "${DIR}/lifna/client.sh" pause dream-site/main
  [ "$status" -eq 0 ]
  [ "$(grep -c '/pause' "${TESTDIR}/curl.log")" -eq 1 ]
}

@test "a failed pull shows Lifna's reason and leaves no file behind" {
  create_fake_curl

  run_client FAKE_CURL_ERROR='{"message":"An export for this site is already in progress."}' LIFNA_ENVIRONMENT=develop \
    "${TEST_BASH}" "${DIR}/lifna/client.sh" pull-db

  [ "$status" -ne 0 ]
  [[ "$output" == *"An export for this site is already in progress."* ]]
  [ -z "$(find .ddev/.downloads -type f)" ]
}

@test "a truncated download is refused" {
  create_fake_curl
  create_tar "${TESTDIR}/safe.tar.gz" "files/example.txt"
  head -c 60 "${TESTDIR}/safe.tar.gz" > "${TESTDIR}/cut.tar.gz"

  run_client FAKE_CURL_ARCHIVE="${TESTDIR}/cut.tar.gz" LIFNA_ENVIRONMENT=develop "${TEST_BASH}" "${DIR}/lifna/client.sh" pull-db

  [ "$status" -ne 0 ]
  [[ "$output" == *"did not complete"* ]]
  [ -z "$(find .ddev/.downloads -type f)" ]
}

@test "files push uses the project's own docroot" {
  create_fake_curl
  mkdir -p docroot/sites/default/files
  printf 'x' > docroot/sites/default/files/example.txt

  run_client DDEV_DOCROOT=docroot LIFNA_ENVIRONMENT=develop "${TEST_BASH}" "${DIR}/lifna/client.sh" push-files

  [ "$status" -eq 0 ]
  [ "$(tar -tzf .ddev/.downloads/files-push.tar.gz | tail -1)" = "files/example.txt" ]
}

@test "connect remembers dev mode for later commands" {
  run env DDEV_APPROOT="${TESTDIR}" DDEV_SITENAME="unit" LIFNA_TOKEN="lft_test_secret" \
    "${DIR}/commands/host/lifna" connect --site=dream-site --base-url=http://127.0.0.1:8080 --dev

  [ "$status" -eq 0 ]
  grep -q '^LIFNA_DEV_MODE=1$' "${TESTDIR}/.ddev/lifna/.env"
}

@test "database push uploads dumps in chunks" {
  create_fake_curl
  mkdir -p .ddev/.downloads
  printf 'abcdefghijklmnop' > .ddev/.downloads/db.sql.gz

  run env PATH="${TESTDIR}/bin:${PATH}" FAKE_CURL_LOG="${TESTDIR}/curl.log" LIFNA_DATABASE_CHUNK_SIZE=4 \
    LIFNA_SITE=dream-site LIFNA_ENVIRONMENT=develop LIFNA_BASE_URL=https://app.lifna.io LIFNA_TOKEN=lft_test_secret \
    "${TEST_BASH}" "${DIR}/lifna/client.sh" push-db

  [ "$status" -eq 0 ]
  [[ "$output" == *"Uploading database chunk 1/4"* ]]
  [[ "$output" == *"Uploading database chunk 4/4"* ]]
  [ "$(grep -c '/push/database/chunk' "${TESTDIR}/curl.log")" -eq 4 ]
  [ "$(grep -c '/push/database/complete' "${TESTDIR}/curl.log")" -eq 1 ]
  [ -z "$(find .ddev/.downloads -maxdepth 1 -type d -name 'db-push-chunks-*' -print -quit)" ]
}

@test "files push uploads archives in chunks" {
  create_fake_curl
  mkdir -p web/sites/default/files
  printf 'abcdefghijklmnop' > web/sites/default/files/example.txt

  run env PATH="${TESTDIR}/bin:${PATH}" FAKE_CURL_LOG="${TESTDIR}/curl.log" LIFNA_FILES_CHUNK_SIZE=64 \
    LIFNA_SITE=dream-site LIFNA_ENVIRONMENT=develop LIFNA_BASE_URL=https://app.lifna.io LIFNA_TOKEN=lft_test_secret \
    "${TEST_BASH}" "${DIR}/lifna/client.sh" push-files

  [ "$status" -eq 0 ]
  [[ "$output" == *"Uploading files chunk"* ]]
  [ "$(grep -c '/push/files/chunk' "${TESTDIR}/curl.log")" -ge 1 ]
  [ "$(grep -c '/push/files/complete' "${TESTDIR}/curl.log")" -eq 1 ]
  [ "$(grep -c '/push/files$' "${TESTDIR}/curl.log" || true)" -eq 0 ]
  [ -z "$(find .ddev/.downloads -maxdepth 1 -type d -name 'files-push-chunks-*' -print -quit)" ]
}

@test "pull-files rejects tar archives with traversal paths" {
  create_fake_curl
  create_tar "${TESTDIR}/malicious.tar.gz" "../evil.txt"

  run env PATH="${TESTDIR}/bin:${PATH}" FAKE_CURL_ARCHIVE="${TESTDIR}/malicious.tar.gz" \
    LIFNA_SITE=dream-site LIFNA_ENVIRONMENT=develop LIFNA_BASE_URL=https://app.lifna.io LIFNA_TOKEN=lft_test_secret \
    "${TEST_BASH}" "${DIR}/lifna/client.sh" pull-files

  [ "$status" -ne 0 ]
  [[ "$output" == *"Unsafe path in Lifna files archive"* ]]
  [ -z "$(find .ddev/.downloads/files -mindepth 1 -print -quit 2>/dev/null)" ]
}

@test "pull-files extracts safe tar archives" {
  create_fake_curl
  create_tar "${TESTDIR}/safe.tar.gz" "files/example.txt"

  run env PATH="${TESTDIR}/bin:${PATH}" FAKE_CURL_ARCHIVE="${TESTDIR}/safe.tar.gz" \
    LIFNA_SITE=dream-site LIFNA_ENVIRONMENT=develop LIFNA_BASE_URL=https://app.lifna.io LIFNA_TOKEN=lft_test_secret \
    "${TEST_BASH}" "${DIR}/lifna/client.sh" pull-files

  [ "$status" -eq 0 ]
  [ -f .ddev/.downloads/files/example.txt ]
  [ ! -e .ddev/.downloads/files/files ]
}

start_fake_lifna() {
  env "$@" python3 "${DIR}/tests/fake_lifna.py" "${TESTDIR}" >/dev/null 2>&1 3>&- &
  FAKE_LIFNA_PID=$!
  for _ in $(seq 50); do
    [ -f "${TESTDIR}/address" ] && return 0
    sleep 0.1
  done
  return 1
}

run_transfer() {
  run env LIFNA_DEV_MODE=1 LIFNA_POLL_SECONDS=0 LIFNA_RETRY_SECONDS=1 LIFNA_SITE=dream-site LIFNA_ENVIRONMENT=develop \
    LIFNA_BASE_URL="$(cat "${TESTDIR}/address")" LIFNA_TOKEN=lft_test_secret "$@"
}

create_dump() {
  mkdir -p .ddev/.downloads
  printf 'INSERT INTO node VALUES (1);\n-- Dump completed on %s\n' "$1" | gzip > .ddev/.downloads/db.sql.gz
}

@test "a transfer sends the database in parts, without the token, and waits for the import" {
  create_dump 2026-01-01
  start_fake_lifna

  run_transfer "${TEST_BASH}" "${DIR}/lifna/client.sh" push-db

  [ "$status" -eq 0 ]
  [[ "$output" == *"Uploading db: 100%"* ]]
  [[ "$output" == *"It is complete."* ]]
  [ "$(gzip -dc received)" = "$(printf 'INSERT INTO node VALUES (1);\n-- Dump completed')" ]
  [ "$(grep -c 'PUT /storage/' requests.log)" -gt 1 ]
  [ "$(grep '/storage/' requests.log | grep -c 'auth=yes' || true)" -eq 0 ]
  [ "$(ls .ddev/.downloads)" = "db.sql.gz" ]
  [ -z "$(ls .ddev/lifna)" ]
}

@test "an interrupted transfer carries on with the missing parts, even after a new dump of the same data" {
  create_dump 2026-01-01
  start_fake_lifna FAKE_DROP_PART=3

  run_transfer "${TEST_BASH}" "${DIR}/lifna/client.sh" push-db
  [ "$status" -eq 1 ]
  [[ "$output" == *"was changed. Run the command again"* ]]
  [ ! -f received ]

  touch storage-up
  rm -rf .ddev/.downloads
  create_dump 2026-02-02
  run_transfer "${TEST_BASH}" "${DIR}/lifna/client.sh" push-db
  [ "$status" -eq 0 ]
  [[ "$output" == *"Carrying on with the upload that was interrupted."* ]]
  [ "$(grep -c 'PUT /storage/t1/1?' requests.log)" -eq 1 ]
  [ "$(grep -c 'POST .*/transfers ' requests.log)" -eq 1 ]
}

@test "a transfer that fails on Lifna fails the command and says why" {
  create_dump 2026-01-01
  start_fake_lifna FAKE_RESULT=failed

  run_transfer "${TEST_BASH}" "${DIR}/lifna/client.sh" push-db

  [ "$status" -eq 1 ]
  [[ "$output" == *"Lifna: It is failed."* ]]
}

@test "production that does not accept uploads is refused before anything is sent" {
  create_dump 2026-01-01
  start_fake_lifna FAKE_TYPE=production FAKE_ACCEPTS=0

  run_transfer LIFNA_CONFIRM_PUSH=dream-site/develop "${TEST_BASH}" "${DIR}/lifna/client.sh" push-db

  [ "$status" -eq 67 ]
  [[ "$output" == *"The site's owner can allow them for an hour"* ]]
  [ "$(grep -c 'POST' requests.log || true)" -eq 0 ]
}

@test "production without transfers is locked too" {
  create_dump 2026-01-01
  start_fake_lifna FAKE_TYPE=production FAKE_TRANSFERS=0 FAKE_ACCEPTS=0

  run_transfer LIFNA_CONFIRM_PUSH=dream-site/develop "${TEST_BASH}" "${DIR}/lifna/client.sh" push-db
  [ "$status" -eq 67 ]
  [[ "$output" == *"The site's owner can allow them for an hour"* ]]
  [ "$(grep -c 'POST' requests.log || true)" -eq 0 ]
}

@test "production without transfers says it is backed up before a push" {
  create_dump 2026-01-01
  start_fake_lifna FAKE_TYPE=production FAKE_TRANSFERS=0

  run_transfer "${TEST_BASH}" "${DIR}/lifna/client.sh" push-db
  [ "$status" -eq 67 ]
  [[ "$output" == *"after Lifna has taken a backup"* ]]
}

@test "production on an older Lifna is not said to be backed up" {
  create_dump 2026-01-01
  start_fake_lifna FAKE_TYPE=production FAKE_TRANSFERS=0 FAKE_BACKS_UP=0 FAKE_ACCEPTS=0

  run_transfer "${TEST_BASH}" "${DIR}/lifna/client.sh" push-db
  [ "$status" -eq 67 ]
  [[ "$output" == *"Lifna does not take a backup first"* ]]
}

@test "production that accepts uploads still has to be named" {
  create_dump 2026-01-01
  start_fake_lifna FAKE_TYPE=production

  run_transfer "${TEST_BASH}" "${DIR}/lifna/client.sh" push-db
  [ "$status" -eq 67 ]
  [[ "$output" == *"after Lifna has taken a backup"* ]]

  run_transfer LIFNA_CONFIRM_PUSH=dream-site/develop "${TEST_BASH}" "${DIR}/lifna/client.sh" push-db
  [ "$status" -eq 0 ]
  grep -q '"confirm": "dream-site/develop"' asked.json
}

@test "a transfer pulls files and has the copy deleted" {
  create_tar "${TESTDIR}/safe.tar.gz" "files/example.txt"
  start_fake_lifna FAKE_ARCHIVE="${TESTDIR}/safe.tar.gz"

  run_transfer "${TEST_BASH}" "${DIR}/lifna/client.sh" pull-files

  [ "$status" -eq 0 ]
  [ -f .ddev/.downloads/files/example.txt ]
  grep -q '^DELETE .*/transfers/t1 auth=yes' requests.log
  grep -q '^GET /storage/copy auth=no' requests.log
}

@test "a pulled database that was damaged on the way is refused" {
  printf 'dump' | gzip > "${TESTDIR}/db.gz"
  start_fake_lifna FAKE_ARCHIVE="${TESTDIR}/db.gz" FAKE_DAMAGED=1

  run_transfer "${TEST_BASH}" "${DIR}/lifna/client.sh" pull-db

  [ "$status" -ne 0 ]
  [[ "$output" == *"did not complete"* ]]
  [ -z "$(find .ddev/.downloads -type f)" ]
}

# Stands in for ddev, which runs the client inside the web container.
create_fake_ddev() {
  mkdir -p "${TESTDIR}/bin"
  printf '#!/usr/bin/env bash\necho "%s"\n' "$1" > "${TESTDIR}/bin/ddev"
  chmod +x "${TESTDIR}/bin/ddev"
}

connect_with_answer() {
  create_fake_ddev "$1"
  run env PATH="${TESTDIR}/bin:${PATH}" DDEV_APPROOT="${TESTDIR}" DDEV_SITENAME="unit" LIFNA_TOKEN="lft_test_secret" \
    "${DIR}/commands/host/lifna" connect --site=dream-site --environment=main
}

@test "connect says connected only when Lifna accepts the token" {
  connect_with_answer "accepted Production"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Lifna accepted the token"* ]]

  connect_with_answer "refused This access token expired on 1 Jan 2026."
  [ "$status" -eq 1 ]
  [[ "$output" == *"Not connected to dream-site/main"* ]]
  [[ "$output" == *"expired on 1 Jan 2026"* ]]

  connect_with_answer "unreachable"
  [ "$status" -eq 0 ]
  [[ "$output" == *"not checked yet"* ]]
  [[ "$output" != *"Connected unit"* ]]
}

@test "the check tells a refusal from a Lifna it cannot reach" {
  start_fake_lifna
  run_transfer "${TEST_BASH}" "${DIR}/lifna/client.sh" check
  [ "$status" -eq 0 ]
  [[ "$output" == accepted* ]]

  kill "${FAKE_LIFNA_PID}"
  FAKE_LIFNA_PID=""
  sleep 0.5
  run_transfer "${TEST_BASH}" "${DIR}/lifna/client.sh" check
  [ "$output" = "unreachable" ]
}

@test "install from directory creates Lifna provider and command" {
  command -v ddev >/dev/null 2>&1 || skip "DDEV is not available"

  mkdir -p web
  ddev config --project-name="${PROJNAME}" --project-type=drupal11 --docroot=web

  run ddev add-on get "${DIR}"

  [ "$status" -eq 0 ]
  [ -f .ddev/providers/lifna.yaml ]
  [ -f .ddev/commands/host/lifna ]
  [ -x .ddev/commands/host/lifna ]
  [ -f .ddev/lifna/client.sh ]
  [ -x .ddev/lifna/client.sh ]
  grep -q '#ddev-generated' .ddev/providers/lifna.yaml
  grep -q 'ddev lifna connect' .ddev/commands/host/lifna
}
