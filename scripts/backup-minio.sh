#!/usr/bin/env bash
set -euo pipefail

# Зеркальный бэкап бакета MinIO (mc mirror внутри сети Compose без открытия порта 9000 наружу)
# и опциональная синхронизация копии вне сервера через rclone.
# Использование:
#   ./scripts/backup-minio.sh
# Переменные окружения (можно переопределить):
#   COMPOSE_FILE        — путь к compose-файлу (по умолчанию ../docker-compose.prod.yml)
#   ENV_FILE            — путь к .env файлу (по умолчанию ../.env.prod)
#   MINIO_BACKUP_DIR    — локальный каталог зеркала (по умолчанию /var/backups/trackup/minio)
#   MINIO_CLIENT_IMAGE  — закреплённый образ mc (по умолчанию Chainguard minio-client по digest)
#   RCLONE_MINIO_REMOTE — если задан (например offsite:trackup-minio), синхронизирует зеркало off-site

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

COMPOSE_FILE="${COMPOSE_FILE:-${DEPLOY_DIR}/docker-compose.prod.yml}"
ENV_FILE="${ENV_FILE:-${DEPLOY_DIR}/.env.prod}"
MINIO_BACKUP_DIR="${MINIO_BACKUP_DIR:-/var/backups/trackup/minio}"

if [[ -f "${ENV_FILE}" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "${ENV_FILE}"
  set +a
fi

MINIO_CLIENT_IMAGE="${MINIO_CLIENT_IMAGE:-cgr.dev/chainguard/minio-client@sha256:6e5e793e3197a0a5135a3f8fcbddfdef3fb7bdcaf43b1da742387ada1f6c7a98}"
MINIO_BUCKET_NAME="${MINIO_BUCKET_NAME:-trackup-storage}"
MINIO_ROOT_USER="${MINIO_ROOT_USER:?MINIO_ROOT_USER должен быть задан в .env или окружении}"
MINIO_ROOT_PASSWORD="${MINIO_ROOT_PASSWORD:?MINIO_ROOT_PASSWORD должен быть задан в .env или окружении}"

COMPOSE_ARGS=(-f "${COMPOSE_FILE}")
if [[ -f "${ENV_FILE}" ]]; then
  COMPOSE_ARGS+=(--env-file "${ENV_FILE}")
fi

# Определяем реальное имя Docker-сети internal, к которой подключён контейнер minio
MINIO_CONTAINER_ID="$(docker compose "${COMPOSE_ARGS[@]}" ps -q minio)"
if [[ -z "${MINIO_CONTAINER_ID}" ]]; then
  echo "[backup-minio] ОШИБКА: контейнер minio не запущен." >&2
  exit 1
fi

INTERNAL_NET="$(docker inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}}{{"\n"}}{{end}}' "${MINIO_CONTAINER_ID}" | grep -E 'internal$' | head -n 1 || true)"
if [[ -z "${INTERNAL_NET}" ]]; then
  INTERNAL_NET="$(docker inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}}{{"\n"}}{{end}}' "${MINIO_CONTAINER_ID}" | head -n 1)"
fi

TARGET_DIR="${MINIO_BACKUP_DIR}/${MINIO_BUCKET_NAME}"
mkdir -p "${TARGET_DIR}"

echo "[backup-minio] Копирую объекты бакета '${MINIO_BUCKET_NAME}' в ${TARGET_DIR} (сеть ${INTERNAL_NET}, без переноса удалений)..."
# Передаём креды через MC_HOST_src (без попадания пароля в аргументы командной строки ps).
# Флаг --remove намеренно НЕ используется: случайное удаление в MinIO не должно стирать файлы из бэкапа.
docker run --rm \
  --network "${INTERNAL_NET}" \
  --user "$(id -u):$(id -g)" \
  -e "MC_CONFIG_DIR=/tmp/mc" \
  -e "MC_HOST_src=http://${MINIO_ROOT_USER}:${MINIO_ROOT_PASSWORD}@minio:9000" \
  -v "${TARGET_DIR}:/backup" \
  "${MINIO_CLIENT_IMAGE}" \
  mirror --overwrite "src/${MINIO_BUCKET_NAME}" /backup

echo "[backup-minio] Локальная резервная копия обновлена: $(du -sh "${TARGET_DIR}" | cut -f1)"

if [[ -n "${RCLONE_MINIO_REMOTE:-}" ]]; then
  if command -v rclone >/dev/null 2>&1; then
    echo "[backup-minio] Копирую файлы вне сервера -> ${RCLONE_MINIO_REMOTE}/${MINIO_BUCKET_NAME} (rclone copy, без переноса удалений)..."
    rclone copy "${TARGET_DIR}" "${RCLONE_MINIO_REMOTE}/${MINIO_BUCKET_NAME}"
  else
    echo "[backup-minio] ПРЕДУПРЕЖДЕНИЕ: RCLONE_MINIO_REMOTE задан, но утилита rclone не установлена." >&2
  fi
fi

echo "[backup-minio] Успешно завершено."
