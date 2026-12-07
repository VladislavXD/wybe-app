#!/usr/bin/env bash
set -euo pipefail

# Ежедневный и преддеплойный бэкап PostgreSQL из Docker Compose (custom-формат pg_dump).
# Использование:
#   ./scripts/backup-pg.sh
# Переменные окружения (можно переопределить):
#   COMPOSE_FILE  — путь к compose-файлу (по умолчанию ../docker-compose.prod.yml)
#   ENV_FILE      — путь к .env файлу (по умолчанию ../.env.prod)
#   BACKUP_DIR    — каталог хранения дампов (по умолчанию /var/backups/trackup/pg)
#   KEEP_DAILY    — сколько ежедневных дампов хранить (по умолчанию 7)
#   KEEP_WEEKLY   — сколько воскресных дампов хранить (по умолчанию 4)
#   RCLONE_REMOTE — если задан (например r2-backups:trackup-pg), выгрузит копию off-site

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

COMPOSE_FILE="${COMPOSE_FILE:-${DEPLOY_DIR}/docker-compose.prod.yml}"
ENV_FILE="${ENV_FILE:-${DEPLOY_DIR}/.env.prod}"
BACKUP_DIR="${BACKUP_DIR:-/var/backups/trackup/pg}"
KEEP_DAILY="${KEEP_DAILY:-7}"
KEEP_WEEKLY="${KEEP_WEEKLY:-4}"

if [[ -f "${ENV_FILE}" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "${ENV_FILE}"
  set +a
fi

POSTGRES_USER="${POSTGRES_USER:-trackup}"
POSTGRES_DB="${POSTGRES_DB:-trackup}"

DAILY_DIR="${BACKUP_DIR}/daily"
WEEKLY_DIR="${BACKUP_DIR}/weekly"
mkdir -p "${DAILY_DIR}" "${WEEKLY_DIR}"

STAMP="$(date -u +%Y%m%d_%H%M%S)"
TMP_FILE="${DAILY_DIR}/pg_${POSTGRES_DB}_${STAMP}.dump.tmp"
OUT_FILE="${DAILY_DIR}/pg_${POSTGRES_DB}_${STAMP}.dump"

trap 'rm -f "${TMP_FILE}"' EXIT

COMPOSE_ARGS=(-f "${COMPOSE_FILE}")
if [[ -f "${ENV_FILE}" ]]; then
  COMPOSE_ARGS+=(--env-file "${ENV_FILE}")
fi

echo "[backup-pg] Создаю дамп базы '${POSTGRES_DB}'..."
docker compose "${COMPOSE_ARGS[@]}" exec -T postgres \
  pg_dump -U "${POSTGRES_USER}" -d "${POSTGRES_DB}" --format=custom --compress=9 --no-owner \
  > "${TMP_FILE}"

if [[ ! -s "${TMP_FILE}" ]]; then
  echo "[backup-pg] ОШИБКА: получен пустой дамп." >&2
  exit 1
fi

# Быстрая проверка читаемости оглавления архива pg_restore
docker compose "${COMPOSE_ARGS[@]}" exec -T postgres pg_restore --list < "${TMP_FILE}" >/dev/null

mv "${TMP_FILE}" "${OUT_FILE}"
chmod 600 "${OUT_FILE}"
echo "[backup-pg] Дамп готов: ${OUT_FILE} ($(du -h "${OUT_FILE}" | cut -f1))"

# Воскресный (день недели = 7) снимок копируем в weekly
if [[ "$(date -u +%u)" == "7" ]]; then
  cp -p "${OUT_FILE}" "${WEEKLY_DIR}/$(basename "${OUT_FILE}")"
fi

# Ротация локальных копий
find "${DAILY_DIR}" -maxdepth 1 -type f -name 'pg_*.dump' -mtime +"${KEEP_DAILY}" -delete
find "${WEEKLY_DIR}" -maxdepth 1 -type f -name 'pg_*.dump' -mtime +$((KEEP_WEEKLY * 7)) -delete

# Опциональная выгрузка off-site через rclone
if [[ -n "${RCLONE_REMOTE:-}" ]]; then
  if command -v rclone >/dev/null 2>&1; then
    echo "[backup-pg] Выгружаю копию в ${RCLONE_REMOTE}..."
    rclone copy "${OUT_FILE}" "${RCLONE_REMOTE}/daily/"
    if [[ "$(date -u +%u)" == "7" ]]; then
      rclone copy "${OUT_FILE}" "${RCLONE_REMOTE}/weekly/"
    fi
  else
    echo "[backup-pg] ПРЕДУПРЕЖДЕНИЕ: RCLONE_REMOTE задан, но утилита rclone не установлена." >&2
  fi
fi

if [[ "${1:-}" == "--with-minio" || "${BACKUP_MINIO:-false}" == "true" ]]; then
  echo "[backup-pg] Запускаю зеркалирование бакета MinIO..."
  "${SCRIPT_DIR}/backup-minio.sh"
fi

echo "[backup-pg] Успешно завершено."
