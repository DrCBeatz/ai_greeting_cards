#!/bin/bash
# Run as root through SSM; deploy only the commit that passed CI.
set -euo pipefail
trap 'echo "Deployment failed at line $LINENO." >&2' ERR

REVISION=${1:-}
if [ "$EUID" -ne 0 ] || [[ ! "$REVISION" =~ ^[0-9a-f]{40}$ ]]; then
  echo "Usage: run as root with one full, lowercase Git commit SHA." >&2
  exit 1
fi
REPOSITORY=https://github.com/DrCBeatz/ai_greeting_cards.git
# Local plugins take precedence over older plugins bundled with the OS package.
PLUGIN_DIR=/usr/local/lib/docker/cli-plugins

echo "Preparing Docker and Git."
if ! command -v docker >/dev/null || ! command -v git >/dev/null; then
  yum install -q -y docker git
fi
if ! command -v curl >/dev/null; then yum install -q -y curl; fi
systemctl enable --now docker
case "$(uname -m)" in
  x86_64) ARCH=x86_64; BUILDX_ARCH=amd64 ;;
  aarch64) ARCH=aarch64; BUILDX_ARCH=arm64 ;;
  *) echo "Unsupported CPU architecture." >&2; exit 1 ;;
esac
mkdir -p "$PLUGIN_DIR" /usr/local/bin
install_plugin() {
  local name=$1 url=$2 temporary
  temporary=$(mktemp "$PLUGIN_DIR/.$name.XXXXXX")
  if ! curl -fsSL --retry 5 "$url" -o "$temporary"; then
    rm -f "$temporary"
    return 1
  fi
  chmod 0755 "$temporary"
  mv -f "$temporary" "$PLUGIN_DIR/$name"
}
if ! docker buildx version 2>/dev/null | python3 -c '
import re, sys
version = re.search(r"\bv?(\d+)\.(\d+)\.(\d+)\b", sys.stdin.read())
sys.exit(0 if version and tuple(map(int, version.groups())) >= (0, 17, 0) else 1)
'; then
  install_plugin docker-buildx "https://github.com/docker/buildx/releases/download/v0.17.1/buildx-v0.17.1.linux-$BUILDX_ARCH"
fi
if ! docker compose version >/dev/null 2>&1; then
  install_plugin docker-compose "https://github.com/docker/compose/releases/download/v5.8.1/docker-compose-linux-$ARCH"
fi
if [ -x "$PLUGIN_DIR/docker-compose" ] && ! /usr/local/bin/docker-compose version >/dev/null 2>&1; then
  ln -sf "$PLUGIN_DIR/docker-compose" /usr/local/bin/docker-compose
fi
docker version
docker buildx version
docker compose version

echo "Locating the application checkout."
APP_DIR=
for candidate in /opt/ai_greeting_cards /ai_greeting_cards /home/ec2-user/ai_greeting_cards /root/ai_greeting_cards; do
  if [ -e "$candidate" ]; then
    if [ ! -e "$candidate/.git" ] || [ -n "$APP_DIR" ]; then
      echo "Ambiguous or incomplete application directories; preserving them for inspection." >&2
      exit 1
    fi
    APP_DIR=$candidate
  fi
done
if [ -z "$APP_DIR" ]; then
  APP_DIR=/opt/ai_greeting_cards
  git clone "$REPOSITORY" "$APP_DIR"
  if id ec2-user >/dev/null 2>&1; then chown -R ec2-user:ec2-user "$APP_DIR"; fi
fi
OWNER=$(stat -c '%U' "$APP_DIR")
repo_git() {
  if [ "$OWNER" = root ]; then git -C "$APP_DIR" "$@";
  else sudo -u "$OWNER" git -C "$APP_DIR" "$@"; fi
}
case "$(repo_git remote get-url origin)" in
  "$REPOSITORY"|https://github.com/DrCBeatz/ai_greeting_cards|git@github.com:DrCBeatz/ai_greeting_cards.git) ;;
  *) echo "Unexpected Git remote; refusing to change this checkout." >&2; exit 1 ;;
esac
if [ -n "$(repo_git status --porcelain --untracked-files=no)" ]; then
  echo "Tracked local changes found; preserving the checkout." >&2
  exit 1
fi
repo_git fetch origin "$REVISION"
repo_git checkout --detach "$REVISION"
cd "$APP_DIR"

echo "Checking production configuration without displaying its values."
python3 - "$APP_DIR/.env" /var/lib/cloud/instance/user-data.txt <<'PY'
import os
from pathlib import Path
import re
import sys

target, user_data = map(Path, sys.argv[1:])
try:
    if not target.exists():
        lines = user_data.read_text().splitlines(keepends=True)
        openings = []
        for index, line in enumerate(lines):
            # Accept only the two .env heredoc forms used by this project.
            match = re.fullmatch(r"\s*cat\s+(?:>\s*\.env\s+<<\s*(['\"]?)(\w+)\1|<<\s*(['\"]?)(\w+)\3\s+>>?\s*\.env)\s*", line)
            if match:
                openings.append((index, match.group(2) or match.group(4)))
        if len(openings) != 1:
            raise ValueError("Cannot identify exactly one production .env heredoc.")
        start, delimiter = openings[0]
        end = next((i for i in range(start + 1, len(lines)) if lines[i].strip() == delimiter), None)
        if end is None:
            raise ValueError("Production .env heredoc is incomplete.")
        content = ''.join(lines[start + 1:end])
    else:
        content = target.read_text()
    required = set('OPENAI_API_KEY DJANGO_SECRET_KEY POSTGRES_USER POSTGRES_PASSWORD POSTGRES_DB POSTGRES_HOST EMAIL_HOST_USER EMAIL_HOST_PASSWORD AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_STORAGE_BUCKET_NAME BACKEND_DOMAIN PAYMENT_SUCCESS_URL PAYMENT_CANCEL_URL STRIPE_PUBLISHABLE_KEY STRIPE_SECRET_KEY STRIPE_WEBHOOK_SECRET'.split())
    names = set(re.findall(r'^\s*(?:export\s+)?([A-Za-z_]\w*)\s*=', content, re.MULTILINE))
    if required - names:
        raise ValueError('Production configuration is missing required variable names: ' + ', '.join(sorted(required - names)))
    if not target.exists():
        descriptor = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(descriptor, 'w') as output:
            output.write(content)
    target.chmod(0o600)
except (OSError, UnicodeError):
    sys.exit('Unable to read or write production configuration; no values were displayed.')
except ValueError as error:
    sys.exit(str(error))
PY

echo "Building the tested revision and applying migrations."
build_log=$(mktemp /var/log/ai-greeting-cards-build.XXXXXX)
if ! docker compose --progress plain -f docker-compose.prod.yml build --pull >"$build_log" 2>&1; then
  tail -n 80 "$build_log" >&2
  echo "Full build log: $build_log" >&2
  exit 1
fi
rm -f "$build_log"
# Compose attaches stdin even with -T; migrations must never consume shell input.
docker compose -f docker-compose.prod.yml run --rm --no-deps -T web python manage.py migrate --noinput </dev/null
docker compose -f docker-compose.prod.yml up -d
echo "Waiting for the application's health endpoint."
for attempt in $(seq 1 30); do
  status=$(curl --silent --output /dev/null --write-out '%{http_code}' --noproxy '*' \
    --connect-timeout 3 --max-time 5 -H 'Host: ai-greeting-cards.com' \
    http://127.0.0.1/health/ || true)
  if [ "$status" = 200 ]; then
    docker compose -f docker-compose.prod.yml ps
    echo "Application health check passed for $REVISION."
    exit 0
  fi
  sleep 5
done
docker compose -f docker-compose.prod.yml ps
echo "Application health check did not return HTTP 200." >&2
exit 1
