#!/usr/bin/env bash
set -euo pipefail

# Проверка восстановления последнего (или указанного) бэкапа PostgreSQL во временную БД.
# Использование:
#   ./scripts/restore-check.sh [/путь/к/файлу.dump]

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

COMPOSE_FILE="${COMPOSE_FILE:-${DEPLOY_DIR}/docker-compose.prod.yml}"
ENV_FILE="${ENV_FILE:-${DEPLOY_DIR}/.env.prod}"
BACKUP_DIR="${BACKUP_DIR:-/var/backups/trackup/pg}"

if [[ -f "${ENV_FILE}" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "${ENV_FILE}"
  set +a
fi

POSTGRES_USER="${POSTGRES_USER:-trackup}"
DUMP_FILE="${1:-}"

if [[ -z "${DUMP_FILE}" ]]; then
  DUMP_FILE="$(find "${BACKUP_DIR}/daily" -maxdepth 1 -type f -name 'pg_*.dump' 2>/dev/null | sort -r | head -n 1 || true)"
fi

if [[ -z "${DUMP_FILE}" || ! -f "${DUMP_FILE}" ]]; then
  echo "[restore-check] ОШИБКА: файл дампа не найден (передайте путь аргументом или проверьте ${BACKUP_DIR}/daily)." >&2
  exit 1
fi

COMPOSE_ARGS=(-f "${COMPOSE_FILE}")
if [[ -f "${ENV_FILE}" ]]; then
  COMPOSE_ARGS+=(--env-file "${ENV_FILE}")
fi

VERIFY_DB="restore_verify_$(date -u +%Y%m%d_%H%M%S)"

cleanup() {
  docker compose "${COMPOSE_ARGS[@]}" exec -T postgres \
    psql -U "${POSTGRES_USER}" -d postgres -v ON_ERROR_STOP=1 \
    -c "DROP DATABASE IF EXISTS \"${VERIFY_DB}\";" >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "[restore-check] Проверяю восстановление дампа: ${DUMP_FILE}"
docker compose "${COMPOSE_ARGS[@]}" exec -T postgres \
  psql -U "${POSTGRES_USER}" -d postgres -v ON_ERROR_STOP=1 \
  -c "CREATE DATABASE \"${VERIFY_DB}\";" >/dev/null

docker compose "${COMPOSE_ARGS[@]}" exec -T postgres \
  pg_restore -U "${POSTGRES_USER}" -d "${VERIFY_DB}" --no-owner --exit-on-error \
  < "${DUMP_FILE}"

echo "[restore-check] Проверка таблиц и применённых миграций в ${VERIFY_DB}:"
docker compose "${COMPOSE_ARGS[@]}" exec -T postgres \
  psql -U "${POSTGRES_USER}" -d "${VERIFY_DB}" -v ON_ERROR_STOP=1 -c "
    SELECT 'migrations' AS entity, count(*) FROM _prisma_migrations
    UNION ALL SELECT 'users', count(*) FROM users
    UNION ALL SELECT 'venues', count(*) FROM venues
    UNION ALL SELECT 'qr_codes', count(*) FROM qr_codes
    UNION ALL SELECT 'music_requests', count(*) FROM music_requests;
  "

echo "[restore-check] OK: восстановление дампа прошло без ошибок."
