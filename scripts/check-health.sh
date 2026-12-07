#!/usr/bin/env bash
set -euo pipefail

# Проверка здоровья стенда: /api/health/ready (200, db=up, redis=up, без Set-Cookie),
# доступность Next.js (/favicon.ico) и свободное место на диске (<80%).
# Использование:
#   ./scripts/check-health.sh [https://app.trackup.uz]
# Для локального стенда с self-signed TLS:
#   CURL_INSECURE=1 ./scripts/check-health.sh https://localhost:8443

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
ENV_FILE="${ENV_FILE:-${DEPLOY_DIR}/.env.prod}"

if [[ -f "${ENV_FILE}" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "${ENV_FILE}"
  set +a
fi

BASE_URL="${1:-https://${APP_DOMAIN:-localhost}}"
BASE_URL="${BASE_URL%/}"
DISK_WARN_PCT="${DISK_WARN_PCT:-80}"

CURL_OPTS=(-sS --max-time 5)
if [[ "${CURL_INSECURE:-0}" == "1" ]]; then
  CURL_OPTS+=(-k)
fi

HEADERS_FILE="$(mktemp)"
BODY_FILE="$(mktemp)"
trap 'rm -f "${HEADERS_FILE}" "${BODY_FILE}"' EXIT

HTTP_CODE="$(curl "${CURL_OPTS[@]}" -D "${HEADERS_FILE}" -o "${BODY_FILE}" -w '%{http_code}' "${BASE_URL}/api/health/ready")"
BODY="$(cat "${BODY_FILE}")"

if [[ "${HTTP_CODE}" != "200" ]]; then
  echo "[check-health] FAIL: ${BASE_URL}/api/health/ready вернул HTTP ${HTTP_CODE}: ${BODY}" >&2
  exit 1
fi

if ! grep -q '"db":"up"' "${BODY_FILE}" || ! grep -q '"redis":"up"' "${BODY_FILE}"; then
  echo "[check-health] FAIL: нездоровый ответ ready: ${BODY}" >&2
  exit 1
fi

if grep -iq '^set-cookie:' "${HEADERS_FILE}"; then
  echo "[check-health] FAIL: /api/health/ready вернул Set-Cookie (нарушен bypass сессии)." >&2
  exit 1
fi

CLIENT_CODE="$(curl "${CURL_OPTS[@]}" -o /dev/null -w '%{http_code}' "${BASE_URL}/favicon.ico")"
if [[ "${CLIENT_CODE}" != "200" ]]; then
  echo "[check-health] FAIL: клиент ${BASE_URL}/favicon.ico вернул HTTP ${CLIENT_CODE}." >&2
  exit 1
fi

DISK_USED_PCT="$(df -P / | awk 'NR==2 {gsub("%",""); print $5}')"
if [[ "${DISK_USED_PCT}" -ge "${DISK_WARN_PCT}" ]]; then
  echo "[check-health] WARN/FAIL: диск заполнен на ${DISK_USED_PCT}% (порог ${DISK_WARN_PCT}%)." >&2
  exit 1
fi

echo "[check-health] OK: ready=200 (${BODY}), client=200, disk=${DISK_USED_PCT}%"
