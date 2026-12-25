# Деплой стенда Wybe (VPS + Docker Compose + Caddy + MinIO)

Инфраструктура развёртывания `client` (Next.js 16 standalone), `server` (NestJS ESM + Prisma 7), PostgreSQL, Redis и локального MinIO на одном origin за reverse-proxy **Caddy 2** с автоматическим HTTPS.

---

## 1. Хранилище файлов (MinIO на VPS)

MinIO является основным хранилищем медиа (логотипы, обложки, аватары), внешнее S3 не требуется.

- **Закреплённый образ**: `cgr.dev/chainguard/minio@sha256:7cba7a29c46ea160cf4680fec4071732fb46837c2ef403bd322cd8ed8a7c2589` (`RELEASE.2026-11-23T00-10-37Z`, `USER 65532`, встроенный `mc`).
  - Официальные образы `docker.io/minio/minio` и `quay.io/minio/minio` закрыли анонимный pull (`pull access denied`), а прямые бинарники на `dl.min.io` возвращают `HTTP 410 Gone`.
  - Для зеркальных бэкапов используется закреплённый `cgr.dev/chainguard/minio-client@sha256:6e5e793e3197a0a5135a3f8fcbddfdef3fb7bdcaf43b1da742387ada1f6c7a98`.
- **Публичные URL и Caddy**:
  - `MINIO_ENDPOINT=http://minio:9000` (внутри Docker-сети), `MINIO_BUCKET_NAME=trackup-storage`, `MINIO_PUBLIC_URL=https://<APP_DOMAIN>/media`, `STORAGE_INCLUDE_BUCKET_IN_URL=false`.
  - API возвращает URL вида `https://<APP_DOMAIN>/media/venues/<id>/logo-*.png`.
  - Caddy в `handle_path /media/*` пропускает только `GET`/`HEAD` (на `PUT`/`POST`/`DELETE` отвечает `405`) и переписывает путь в `/trackup-storage/...` на `minio:9000`.
  - Порты MinIO `9000` и консоль `9001` **наружу не публикуются** (при необходимости админ-доступ открывается только через SSH-туннель).
- **Почему `backup-minio.sh` использует `mc mirror --overwrite` без `--remove` и `rclone copy` (а не снимки 7d/4w)**:
  - Все загружаемые файлы в приложении имеют уникальные имена (UUID/timestamp: `logo-<uuid>.png`, `cover-<uuid>.png`, `<name>_<ts>.png`), поэтому перезаписи существующих объектов по тому же ключу нет — основной риск потери данных в MinIO это случайное удаление бакета или объектов.
  - Режим без `--remove` и `rclone copy` (вместо `rclone sync`) гарантирует, что случайное удаление в MinIO **не сотрёт файлы из локальной и внешней копий**, при этом на диске 80 ГБ хранится ровно 1× объёма медиа (а не 11× при полных датированных снимках).
  - При необходимости плановой зачистки давно удалённых медиа выполните ручную синхронизацию после проверки содержимого копии.

### Зеркало образа MinIO (уход от зависимости от `cgr.dev`)

Чтобы деплой и `backup-minio.sh` на VPS не зависели от доступности `cgr.dev`, скопируйте закреплённые образы `minio` и `minio-client` один раз в свой приватный реестр (например GHCR):

```bash
export REGISTRY="ghcr.io/<github-org-or-user>"
echo "$GHCR_WRITE_TOKEN" | docker login ghcr.io -u <github-user> --password-stdin

# Вариант A (multi-arch: сохраняет amd64 + arm64 без скачивания слоёв на локальный диск):
docker buildx imagetools create \
  -t "${REGISTRY}/minio:RELEASE.2026-11-23T00-10-37Z" \
  "cgr.dev/chainguard/minio@sha256:7cba7a29c46ea160cf4680fec4071732fb46837c2ef403bd322cd8ed8a7c2589"

docker buildx imagetools create \
  -t "${REGISTRY}/minio-client:2026-11-23" \
  "cgr.dev/chainguard/minio-client@sha256:6e5e793e3197a0a5135a3f8fcbddfdef3fb7bdcaf43b1da742387ada1f6c7a98"

# Вариант B (если нужен только linux/amd64 без buildx):
# docker pull --platform linux/amd64 cgr.dev/chainguard/minio@sha256:7cba7a29c46ea160cf4680fec4071732fb46837c2ef403bd322cd8ed8a7c2589
# docker tag cgr.dev/chainguard/minio@sha256:7cba7a29c46ea160cf4680fec4071732fb46837c2ef403bd322cd8ed8a7c2589 "${REGISTRY}/minio:RELEASE.2026-11-23T00-10-37Z"
# docker push "${REGISTRY}/minio:RELEASE.2026-11-23T00-10-37Z"
# docker pull --platform linux/amd64 cgr.dev/chainguard/minio-client@sha256:6e5e793e3197a0a5135a3f8fcbddfdef3fb7bdcaf43b1da742387ada1f6c7a98
# docker tag cgr.dev/chainguard/minio-client@sha256:6e5e793e3197a0a5135a3f8fcbddfdef3fb7bdcaf43b1da742387ada1f6c7a98 "${REGISTRY}/minio-client:2026-11-23"
# docker push "${REGISTRY}/minio-client:2026-11-23"
```

После публикации получите итоговые digest в вашем реестре (`docker buildx imagetools inspect "${REGISTRY}/minio:RELEASE.2026-11-23T00-10-37Z"`) и переключите переменные в `deploy/.env.prod`:

```env
MINIO_IMAGE=ghcr.io/<github-org-or-user>/minio@sha256:<digest_from_ghcr>
MINIO_CLIENT_IMAGE=ghcr.io/<github-org-or-user>/minio-client@sha256:<digest_from_ghcr>
```

После `docker compose -f docker-compose.prod.yml --env-file .env.prod pull minio && docker compose -f docker-compose.prod.yml --env-file .env.prod up -d --no-deps --wait minio` стенд и `scripts/backup-minio.sh` полностью независимы от `cgr.dev`.

---

## 2. Профили памяти и соединений (2 GB / 4 GB / 8 GB RAM)

В [docker-compose.prod.yml](docker-compose.prod.yml) и [.env.prod.example](.env.prod.example) значения по умолчанию настроены **безопасно для VPS 2 GB RAM / 2 vCPU**. Для более мощного сервера переопределите переменные в `.env.prod`:

| Переменная | 2 GB RAM / 2 vCPU *(дефолт)* | 4 GB RAM / 2–4 vCPU | 8 GB RAM / 4 vCPU |
|---|---:|---:|---:|
| `PG_SHARED_BUFFERS` | `256MB` | `512MB` | `1024MB` |
| `PG_EFFECTIVE_CACHE_SIZE` | `768MB` | `1536MB` | `3072MB` |
| `PG_WORK_MEM` | `4MB` | `8MB` | `16MB` |
| `PG_MAINTENANCE_WORK_MEM` | `64MB` | `128MB` | `256MB` |
| `PG_MAX_CONNECTIONS` | `50` | `80` | `120` |
| `PG_WAL_BUFFERS` | `8MB` | `16MB` | `16MB` |
| `REDIS_MAXMEMORY` | `128mb` | `256mb` | `384mb` |
| `REDIS_MAXMEMORY_POLICY` | `noeviction` | `noeviction` | `noeviction` |
| `POSTGRES_MEM_LIMIT` / `POSTGRES_CPUS` | `512m` / `0.75` | `1024m` / `1.0` | `2048m` / `1.5` |
| `REDIS_MEM_LIMIT` / `REDIS_CPUS` | `192m` / `0.25` | `384m` / `0.5` | `512m` / `0.5` |
| `SERVER_MEM_LIMIT` / `SERVER_CPUS` | `512m` / `1.0` | `1024m` / `1.0` | `1536m` / `1.5` |
| `CLIENT_MEM_LIMIT` / `CLIENT_CPUS` | `384m` / `0.5` | `512m` / `1.0` | `1024m` / `1.0` |
| `MINIO_MEM_LIMIT` / `MINIO_CPUS` | `256m` / `0.5` | `512m` / `0.5` | `1024m` / `0.5` |
| `PROXY_MEM_LIMIT` / `PROXY_CPUS` | `128m` / `0.5` | `192m` / `0.5` | `256m` / `0.5` |
| `MIGRATE_MEM_LIMIT` | `256m` | `512m` | `512m` |

> На VPS с 2 GB RAM обязательно включите swap 1–2 GB и **не собирайте Docker-образы на самом VPS** (`next build` и `tsc` требуют 2–3 GB RAM) — используйте раздел 5 (сборка локально → реестр → `pull`).

---

## 3. Диск 80 ГБ: контроль места и хранение бэкапов

### Что занимает место на VPS
1. **Docker-образы, слои и BuildKit-кэш** (`/var/lib/docker`): старые теги образов и кэш сборки могут быстро занять 10–30 ГБ.
2. **Том PostgreSQL** (`pg_data`): таблицы, индексы, WAL-сегменты (при активной работе растут в основном `audit_logs`, `music_requests`, `music_request_status_logs`).
3. **Том MinIO** (`minio_data`): загруженные логотипы, обложки и авто-аватары (при замене старые логотипы/обложки удаляются сервером автоматически).
4. **Локальные бэкапы** (`/var/backups/trackup/pg` и `/var/backups/trackup/minio`): 7 ежедневных + 4 еженедельных дампа PG + зеркало бакета.
5. **Логи контейнеров**: ограничены в Compose (`json-file`, `20m × 5` = максимум ~100 МБ на сервис, суммарно <= 700 МБ).

### Как проверять и чистить
```bash
# Общая заполненность разделов (порог тревоги: >= 80%)
df -h /

# Сколько занимает Docker (образы, контейнеры, тома, build cache)
docker system df

# Топ каталогов данных и бэкапов
du -sh /var/backups/trackup/* /var/lib/docker/volumes/* 2>/dev/null | sort -h

# Безопасная очистка старых неиспользуемых образов и build-кэша (тома НЕ трогает)
docker image prune -af --filter "until=168h"
docker builder prune -af --filter "until=168h"
```

### Порог тревоги и правило хранения бэкапов
- **Порог тревоги**: `80%` заполнения диска (`scripts/check-health.sh` по умолчанию завершается с ошибкой при `>= 80%`, параметр `DISK_WARN_PCT`). При `>= 85%` немедленно проверьте `docker system df` и размер дампов.
- **Хранение бэкапов вне сервера — обязательно**: локальная копия на том же диске VPS не защищает от потери/повреждения сервера или диска. Настройте `rclone` и укажите `RCLONE_REMOTE` (дампы PG) и `RCLONE_MINIO_REMOTE` (зеркало MinIO) в `.env.prod`, чтобы `backup-pg.sh` и `backup-minio.sh` отправляли копии на внешний сервер/хранилище.

---

## 4. Важные особенности сборки и маршрутизации

1. **Единый origin в Caddy (`Caddyfile`)**:
   - `wybe.uz` → постоянный редирект (`301`) на `https://app.wybe.uz{uri}`.
   - `/api/*` → `server:5000` со **strip префикса `/api`** (у NestJS нет `globalPrefix`).
   - `/socket.io/*` → `server:5000` **без strip** (WebSocket Upgrade; клиент с `NEXT_PUBLIC_WS_URL=https://<domain>/ws` использует `/ws` как namespace, а handshake идёт на `/socket.io/`).
   - `/q/*` → `server:5000` **без strip** (`302` на `/g/<id>?...`).
   - `/media/*` → `minio:9000` (только `GET`/`HEAD`, rewrite на `/<MINIO_BUCKET_NAME>/*`).
   - Всё остальное (`/*`) → `client:3000`.
   - Лимит тела запроса в Caddy — `15MB` (для загрузки медиа), JSON-эндпоинты в NestJS дополнительно ограничены `100kb`.
2. **Шрифты Google при сборке `client`**:
   - `Geist` и `Geist_Mono` подключены через `next/font/google`, поэтому на этапе `next build` сборочной машине **нужен исходящий HTTPS-доступ к `fonts.googleapis.com`**.
   - Для офлайн-сборки шрифты можно перевести на `next/font/local` в отдельной задаче.
3. **Флаги пилота и единый Redis**:
   - `OWNER_MUSIC_OPS_ENABLED=true`, `PAYMENTS_ENABLED=false`, `NEXT_PUBLIC_PAYMENTS_ENABLED=false`, `NODE_ENV=production`, `TRUST_PROXY=1` (или `2` за Cloudflare), `SESSION_NAME=session`, `SESSION_SAME_SITE=lax`, `SESSION_DOMAIN` пустой.
   - Задавать **только `REDIS_URI`** (без `REDIS_URL`/`REDIS_HOST`), чтобы `express-session` и `ioredis` работали с одним Redis.

---

## 5. Сборка не на VPS (локально → приватный реестр GHCR → VPS)

Рекомендуемый способ деплоя (не нагружает CPU/RAM на VPS и не требует хранить исходники/ключи сборки на сервере).

### Шаг 1. Авторизация в приватном реестре (GHCR) на своём компьютере
Создайте Personal Access Token (classic) в GitHub с правами `write:packages` (для сборки) и отдельный read-only токен `read:packages` (для VPS).

```bash
echo "$GHCR_WRITE_TOKEN" | docker login ghcr.io -u <github-user> --password-stdin
```

### Шаг 2. Локальная сборка и публикация образов под `linux/amd64`
Задайте целевой домен и тег релиза (например `v1.0.0`). Обратите внимание: переменные **`NEXT_PUBLIC_*` запекаются в бандл клиента именно здесь**, при смене домена образ `client` нужно пересобрать.

```bash
export REGISTRY="ghcr.io/<github-org-or-user>"
export TAG="v1.0.0"
export DOMAIN="app.wybe.uz"

# Сборка server
docker build --platform linux/amd64 \
  -t "${REGISTRY}/trackup-server:${TAG}" \
  ./server

# Сборка client с build-args под целевой домен
docker build --platform linux/amd64 \
  --build-arg "NEXT_PUBLIC_SERVER_URL=https://${DOMAIN}/api" \
  --build-arg "NEXT_PUBLIC_WS_URL=https://${DOMAIN}/ws" \
  --build-arg "NEXT_PUBLIC_APP_URL=https://${DOMAIN}" \
  --build-arg "NEXT_PUBLIC_BRAND_NAME=Wybe" \
  --build-arg "NEXT_PUBLIC_PAYMENTS_ENABLED=false" \
  -t "${REGISTRY}/trackup-client:${TAG}" \
  ./client

# Публикация в приватный реестр
docker push "${REGISTRY}/trackup-server:${TAG}"
docker push "${REGISTRY}/trackup-client:${TAG}"
```

*(Убедитесь в GitHub Packages, что видимость пакетов `trackup-server` и `trackup-client` установлена в `Private`.)*

### Шаг 3. Деплой на VPS командами `pull` и `up`
На VPS достаточно скопировать только каталог `deploy/`.

```bash
# Однократно на VPS: вход read-only токеном в GHCR
echo "$GHCR_READ_TOKEN" | docker login ghcr.io -u <github-user> --password-stdin

cd /opt/trackup/deploy
# В .env.prod заданы:
#   SERVER_IMAGE=ghcr.io/<github-org-or-user>/trackup-server
#   CLIENT_IMAGE=ghcr.io/<github-org-or-user>/trackup-client
#   IMAGE_TAG=v1.0.0

# 1. Преддеплойный бэкап (при обновлении действующего стенда)
./scripts/backup-pg.sh --with-minio

# 2. Скачивание готовых образов
IMAGE_TAG=v1.0.0 docker compose -f docker-compose.prod.yml --env-file .env.prod pull

# 3. Запуск базовых хранилищ (при первом старте)
docker compose -f docker-compose.prod.yml --env-file .env.prod up -d --wait postgres redis minio

# 4. Применение миграций Prisma
IMAGE_TAG=v1.0.0 docker compose -f docker-compose.prod.yml --env-file .env.prod run --rm migrate

# 5. Поочерёдный запуск/обновление приложений и прокси
IMAGE_TAG=v1.0.0 docker compose -f docker-compose.prod.yml --env-file .env.prod up -d --no-deps --wait server
IMAGE_TAG=v1.0.0 docker compose -f docker-compose.prod.yml --env-file .env.prod up -d --no-deps --wait client
docker compose -f docker-compose.prod.yml --env-file .env.prod up -d --no-deps --wait proxy

# 6. Проверка здоровья
./scripts/check-health.sh
```

---

## 6. Чек-лист первого запуска на VPS и бэкапы (cron)

1. **Подготовка сервера**: Docker Engine + Compose v2, `ufw` (только `22/tcp`, `80/tcp`, `443/tcp`, `443/udp`), каталоги бэкапов:
   ```bash
   sudo mkdir -p /var/backups/trackup/pg /var/backups/trackup/minio
   sudo chown -R "$USER:$USER" /var/backups/trackup
   ```
2. **DNS**: `dig +short app.wybe.uz` и `dig +short wybe.uz` возвращают IP VPS.
3. **Окружение**:
   ```bash
   cd /opt/trackup/deploy
   cp .env.prod.example .env.prod
   chmod 600 .env.prod
   # Заполнить APP_DOMAIN, ACME_EMAIL, NEXT_PUBLIC_*, профиль памяти (раздел 2), SMTP и SECRETS
   # Генерация SESSION_SECRET: openssl rand -hex 32
   ```
4. **Запуск** — по разделу 5 (`pull` → `up postgres redis minio` → `run --rm migrate` → `up server client proxy`).
5. **Cron на VPS**:
   ```cron
   # Ежедневный бэкап PG + зеркало бакета MinIO в 03:15 UTC
   15 3 * * * /opt/trackup/deploy/scripts/backup-pg.sh --with-minio >> /var/log/trackup-backup.log 2>&1
   # Еженедельная проверка восстановления PG в воскресенье в 04:00 UTC
   0 4 * * 0 /opt/trackup/deploy/scripts/restore-check.sh >> /var/log/trackup-restore-check.log 2>&1
   # Локальная проверка health и диска каждые 5 минут
   */5 * * * * /opt/trackup/deploy/scripts/check-health.sh >> /var/log/trackup-health.log 2>&1
   ```
   Подключите внешний uptime-мониторинг на `GET https://<APP_DOMAIN>/api/health/ready`.

### Проверки после запуска (Smoke-тест)
1. `./scripts/check-health.sh https://<APP_DOMAIN>` и `curl -i https://<APP_DOMAIN>/api/health/ready` → `HTTP/2 200`, `db: up`, `redis: up`, без `Set-Cookie`.
2. Снаружи открыты только `80/443` (и `22`); `5432`, `6379`, `9000`, `9001`, `3000`, `5000` недоступны.
3. Регистрация владельца (`VENUE_OWNER`) на `/ru/auth` → пришло письмо с `BRAND_NAME`, загружен аватар → подтверждение email → cookie `session` с `HttpOnly`, `Secure`, `SameSite=Lax`.
4. WebSocket в DevTools → `wss://<APP_DOMAIN>/socket.io/?EIO=4&transport=websocket` (`101 Switching Protocols`).
5. Заведение → загрузка логотипа/обложки → файл открывается по `https://<APP_DOMAIN>/media/venues/...` (`HTTP 200`), `PUT`/`DELETE` на `/media/...` возвращают `405`.
6. Смена + QR → `curl -I https://<APP_DOMAIN>/q/<code>` → `302` на `/g/<id>?type=music&...`; отправка заявки с телефона появляется в кабинете без обновления страницы.

### План отката
- **Обратно совместимые миграции**:
  ```bash
  IMAGE_TAG=<prev_tag> docker compose -f docker-compose.prod.yml --env-file .env.prod up -d --no-deps --wait server client
  ./scripts/check-health.sh
  ```
- **Несовместимая миграция БД**:
  ```bash
  docker compose -f docker-compose.prod.yml --env-file .env.prod stop server
  docker compose -f docker-compose.prod.yml --env-file .env.prod exec -T postgres \
    pg_restore -U "$POSTGRES_USER" -d "$POSTGRES_DB" --clean --if-exists --no-owner \
    < /var/backups/trackup/pg/daily/pg_<db>_<timestamp>.dump
  IMAGE_TAG=<prev_tag> docker compose -f docker-compose.prod.yml --env-file .env.prod up -d --no-deps --wait server client
  ./scripts/check-health.sh
  ```

---

## 7. Демонстрация с телефона без VPS (временный HTTPS-туннель)

Для быстрого показа работы с реального смартфона можно опубликовать локальный Caddy (`http://localhost:8080`) через любой временный HTTPS-туннель (типа quick-tunnel / reverse HTTPS tunnel на локальный порт `8080`).

### Порядок действий
1. Запустите временный HTTPS-туннель на `http://127.0.0.1:8080` и получите выданный временный URL, например `https://<temp-host>`.
2. Пересоберите `client` и перезапустите `docker-compose.local.yml`, подставив этот URL и `LOCAL_TRUST_PROXY=2` (цепочка: `Туннель → Caddy → Server`):
   ```bash
   cd deploy
   export LOCAL_ORIGIN="https://<temp-host>"
   export LOCAL_ALLOWED_ORIGIN="https://<temp-host>,http://localhost:8080"
   export LOCAL_TRUST_PROXY="2"
   docker compose -f docker-compose.local.yml up -d --build
   ```
3. Какие переменные меняются при работе через туннель:
   - `ALLOWED_ORIGIN` — добавить `https://<temp-host>` (иначе заблокируются CORS и WebSocket handshake).
   - `APPLICATION_URL` — `https://<temp-host>` (чтобы ссылки QR вели на туннель).
   - `CLIENT_URL` — `https://<temp-host>` (чтобы 302-редирект `/q/<code>` и ссылки в письмах вели на туннель).
   - `MINIO_PUBLIC_URL` — `https://<temp-host>/media` (чтобы логотипы/обложки открывались с телефона).
   - `NEXT_PUBLIC_APP_URL`, `NEXT_PUBLIC_SERVER_URL` (`.../api`), `NEXT_PUBLIC_WS_URL` (`.../ws`) — пересобрать `client` (запекаются при `next build`).
   - `TRUST_PROXY=2` — перед NestJS стоят два прокси (туннель + локальный Caddy).
4. После демонстрации сразу остановите туннель и локальный стенд (`docker compose -f docker-compose.local.yml down`).

> **ПРЕДУПРЕЖДЕНИЕ:** временный туннель **не подходит для боевого пилота и тем более для печати QR-кодов**. Адрес туннеля непостоянен (смена URL сделает все напечатанные QR нерабочими), пропускная способность и WebSocket ограничены провайдером туннеля, добавляется лишняя точка отказа и задержки, а трафик идёт через стороннюю инфраструктуру без SLA.

---

## 8. Перед печатью QR

Перед отправкой макетов (наклеек / тейбл-тентов) в типографию проверьте каждый пункт:

1. **Фиксированный боевой домен**: в `APPLICATION_URL` указан постоянный домен (например `https://app.wybe.uz`, **не** временный туннель, **не** IP-адрес и **не** `/api`). В QR зашита только короткая ссылка `https://<domain>/q/<code>` (без id стола/заведения).
2. **Валидный HTTPS**: открывается в браузере без предупреждений о сертификате (валидная цепочка Let's Encrypt, автопродление Caddy работает, HSTS включён).
3. **Проверка редиректа `/q/<code>`**:
   - `curl -sI https://<domain>/q/<code>` возвращает `HTTP/2 302` с `Location: https://<domain>/g/<id>?type=music&...`.
   - Повторная проверка в админке: `scanCount` увеличился на `1`.
   - Деактивированный QR перенаправляет на экран с `status=disabled` и не ломается.
4. **Тихая зона и графика QR**:
   - Тёмный код `#0C0B0F` на чистом белом `#FFFFFF`, коррекция ошибок `H`, без инверсии, без фонового рисунка и без логотипа внутри матрицы.
   - Тихая зона (белое поле вокруг QR) — **не меньше 4 модулей** со всех сторон. *Примечание:* текущий генератор на сервере ([qrcode.service.ts](../server/src/qrcode/qrcode.service.ts)) задаёт `margin: 2`, поэтому при вёрстке макета обязательно добавляйте белую рамку минимум ещё на 2–4 модуля вокруг вставленного SVG/PNG (или увеличьте `margin` до `4` до массовой выгрузки).
5. **Пробный скан с нескольких телефонов**:
   - Распечатать пробный экземпляр в реальном масштабе (1:1).
   - Отсканировать минимум с 2–3 разных смартфонов (iOS встроенная Камера + Android Камера / сканер Telegram) при приглушённом освещении зала и с реального расстояния стола (30–60 см).
   - Проверить полный путь: скан → загрузка страницы гостя → логотип заведения отображается → поиск трека → отправка заявки → заявка мгновенно появляется в кабинете DJ по WebSocket.

---

## 9. Локальная проверка стенда (Caddy на localhost)

```bash
cd deploy
docker compose -f docker-compose.local.yml up -d --build
./scripts/check-health.sh http://localhost:8080
CURL_INSECURE=1 ./scripts/check-health.sh https://localhost:8443
```

Остановка и очистка временных томов:
```bash
docker compose -f docker-compose.local.yml down -v
```
