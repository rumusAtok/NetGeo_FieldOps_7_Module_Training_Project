
#!/usr/bin/env bash

set -Eeuo pipefail

APP_DIR="/home/ubuntu/fieldops"
BACKEND_DIR="$APP_DIR/backend"
WEB_DIR="$APP_DIR/web"
WEB_ROOT="/var/www/fieldops"
VENV="$BACKEND_DIR/.venv"
SERVICE="fieldops.service"

trap 'echo "Deployment failed at line $LINENO" >&2' ERR

echo "========================================"
echo " Starting FieldOps deployment"
echo "========================================"

cd "$APP_DIR"

# Pull only when running manually.
# GitHub Actions already resets to the required SHA.
if [[ "${SKIP_PULL:-0}" != "1" ]]; then
    echo "[1/9] Pulling latest source code"
    git pull --ff-only
else
    echo "[1/9] Git pull skipped by CI/CD"
fi

RELEASE_SHA="$(git rev-parse HEAD)"

echo "Deploying commit: $RELEASE_SHA"

# Load server-specific deployment settings.
source "$HOME/.config/fieldops/deploy.env"
: "${PUBLIC_URL:?PUBLIC_URL must be configured}"

# Ensure runtime configuration exists.
test -f "$BACKEND_DIR/.env"

echo "[2/9] Preparing Python environment"

cd "$BACKEND_DIR"

if [[ ! -x "$VENV/bin/python" ]]; then
    python3 -m venv "$VENV"
fi

echo "[3/9] Installing Python dependencies"

"$VENV/bin/python" -m pip install \
    --no-cache-dir \
    -r requirements.txt

"$VENV/bin/python" -m pip check

"$VENV/bin/python" -c \
    "import sqlalchemy, fastapi, uvicorn, boto3, sqlite3; print('Python dependencies OK')"

echo "[4/9] Loading Node.js"

export NVM_DIR="$HOME/.nvm"

if [[ -s "$NVM_DIR/nvm.sh" ]]; then
    set +u
    source "$NVM_DIR/nvm.sh"
    nvm use 22
    set -u
fi

node --version
npm --version

test "$(node -p 'process.versions.node.split(".")[0]')" = "22"

echo "[5/9] Building React frontend"

cd "$WEB_DIR"

npm ci --no-audit --no-fund

VITE_API_BASE_URL="$PUBLIC_URL" npm run build

test -f dist/index.html

echo "[6/9] Initializing database"

cd "$BACKEND_DIR"

# Load existing runtime settings without replacing them.
(
    set -a
    source .env
    set +a

    "$VENV/bin/python" -m app.init_db
)

# Record the deployed Git commit as the release version.
if grep -q '^RELEASE_VERSION=' .env; then
    sed -i "s/^RELEASE_VERSION=.*/RELEASE_VERSION=$RELEASE_SHA/" .env
else
    printf '\nRELEASE_VERSION=%s\n' "$RELEASE_SHA" >> .env
fi

chmod 600 .env

echo "[7/9] Restarting FastAPI backend"

sudo -n /usr/bin/systemctl restart "$SERVICE"

echo "[8/9] Verifying backend readiness"

curl -fsS \
    --retry 10 \
    --retry-delay 3 \
    --retry-all-errors \
    --max-time 10 \
    http://127.0.0.1:8000/health/ready

echo

echo "[9/9] Publishing React frontend"

rsync -a --delete \
    --chmod=D755,F644 \
    "$WEB_DIR/dist/" "$WEB_ROOT/"

echo "Checking Nginx and API"

curl -fsS -o /dev/null http://127.0.0.1/
curl -fsS http://127.0.0.1/api/config

echo
echo "========================================"
echo " Deployment completed successfully"
echo " Release: $RELEASE_SHA"
echo " URL: $PUBLIC_URL"
echo "========================================"