#!/usr/bin/env bash

set -Eeuo pipefail

# ============================================
# CONFIGURATION
# ============================================

BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SYMFONY_DIR="$BASE_DIR/symfony"
BACKUP_DIR="$BASE_DIR/backups"

# Fallback, falls weder Argument noch DEPLOY_BRANCH in .env gesetzt ist
DEFAULT_BRANCH="ollama"

# Fallback für den npm-Schritt, falls weder die App (.nvmrc, .node-version, engines.node)
# noch NODE_VERSION in .env eine Node-Version vorgibt
DEFAULT_NODE_VERSION="24"

WEB_SERVICE="web"
DB_SERVICE="db"
WORKER_SERVICE="worker"
OLLAMA_SERVICE="ollama"

DRY_RUN=false
BRANCH=""

# ============================================
# COLORS
# ============================================

GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
BLUE='\033[0;34m'
RESET='\033[0m'

info() {
    echo -e "${BLUE}➜ $1${RESET}"
}

success() {
    echo -e "${GREEN}✓ $1${RESET}"
}

warning() {
    echo -e "${YELLOW}⚠ $1${RESET}"
}

error() {
    echo -e "${RED}✗ $1${RESET}" >&2
}

# ============================================
# ERROR HANDLING
# ============================================

on_error() {
    local exit_code=$?

    error "Deployment fehlgeschlagen!"
    error "Zeile: $1"
    error "Exit-Code: $exit_code"

    echo
    warning "Ein automatisches Rollback wurde NICHT ausgeführt."
    warning "Prüfe den Zustand der Anwendung."

    exit "$exit_code"
}

trap 'on_error $LINENO' ERR

# Liest einen Wert aus der .env (ohne sie auszuführen); leer, wenn nicht gesetzt
env_wert() {
    local zeile
    zeile="$(grep -E "^$1=" "$BASE_DIR/.env" 2>/dev/null | tail -n 1 || true)"
    zeile="${zeile#*=}"
    zeile="${zeile%\"}"; zeile="${zeile#\"}"
    printf '%s' "$zeile"
}

# ============================================
# NODE / NPM VERSIONEN
# ============================================
# Vereinbarung mit der App (alles optional, erste Fundstelle gewinnt):
#   Node: .nvmrc > .node-version > engines.node > NODE_VERSION aus .env > DEFAULT_NODE_VERSION
#   npm:  packageManager ("npm@x.y.z") > engines.npm > npm aus dem Node-Image
# Verwertbar sind feste Versionen (24, 24.23, 24.23.0, auch mit "v") und für Node "lts/*".
# Bereiche wie "^24" oder ">=20" werden mit Warnung durch den Fallback ersetzt.

# Liest ein einfaches String-Feld aus einer JSON-Datei, optional nur innerhalb eines Blocks (z. B. engines);
# leer, wenn nicht vorhanden. Bewusst ohne jq/node, weil beides auf dem Server fehlen kann.
json_feld() {
    local datei="$1" feld="$2" block="${3:-}" inhalt
    [[ -f "$datei" ]] || return 0
    if [[ -n "$block" ]]; then
        inhalt="$(sed -n "/\"$block\"[[:space:]]*:/,/}/p" "$datei")"
    else
        inhalt="$(cat "$datei")"
    fi
    printf '%s' "$inhalt" \
        | grep -oE "\"$feld\"[[:space:]]*:[[:space:]]*\"[^\"]*\"" \
        | head -n 1 \
        | sed -E 's/.*:[[:space:]]*"([^"]*)"$/\1/' || true
}

# Node-Version in nvm-Schreibweise -> Docker-Tag; leer, wenn nicht verwertbar
node_tag() {
    local v="${1//[[:space:]]/}"
    v="${v#v}"
    if [[ "$v" == "lts/*" || "$v" == "lts" ]]; then
        printf 'lts'
    elif [[ "$v" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then
        printf '%s' "$v"
    fi
}

# npm-Version (auch "11.6.2+sha512...." aus packageManager) -> feste Version; leer, wenn nicht verwertbar
npm_tag() {
    local v="${1//[[:space:]]/}"
    v="${v#v}"
    v="${v%%+*}"
    if [[ "$v" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then
        printf '%s' "$v"
    fi
}

# Setzt NODE_VERSION/NODE_QUELLE und NPM_VERSION/NPM_QUELLE (NPM_VERSION leer = npm aus dem Image)
ermittle_node_versionen() {
    local paket="$SYMFONY_DIR/package.json" roh="" datei

    NODE_VERSION="" NODE_QUELLE="" NPM_VERSION="" NPM_QUELLE=""

    for datei in .nvmrc .node-version; do
        if [[ -f "$SYMFONY_DIR/$datei" ]]; then
            roh="$(head -n 1 "$SYMFONY_DIR/$datei")"
            NODE_QUELLE="$datei"
            break
        fi
    done
    if [[ -z "$NODE_QUELLE" ]]; then
        roh="$(json_feld "$paket" node engines)"
        if [[ -n "$roh" ]]; then NODE_QUELLE="engines.node"; fi
    fi
    if [[ -n "$NODE_QUELLE" ]]; then
        NODE_VERSION="$(node_tag "$roh")"
        if [[ -z "$NODE_VERSION" ]]; then
            warning "Node-Version '$roh' aus $NODE_QUELLE nicht verwertbar (erwartet z. B. 24, 24.23.0 oder lts/*) – nehme Fallback"
        fi
    fi
    if [[ -z "$NODE_VERSION" ]]; then
        roh="$(env_wert NODE_VERSION)"
        NODE_VERSION="$(node_tag "$roh")"
        NODE_QUELLE="NODE_VERSION aus .env"
        if [[ -z "$NODE_VERSION" ]]; then
            if [[ -n "$roh" ]]; then
                warning "NODE_VERSION '$roh' aus .env nicht verwertbar – nehme Blueprint-Default"
            fi
            NODE_VERSION="$DEFAULT_NODE_VERSION"
            NODE_QUELLE="Blueprint-Default"
        fi
    fi

    roh="$(json_feld "$paket" packageManager)"
    if [[ -n "$roh" ]]; then
        if [[ "$roh" == npm@* ]]; then
            roh="${roh#npm@}"
            NPM_QUELLE="packageManager"
        else
            warning "packageManager '$roh' ist nicht npm – wird ignoriert"
        fi
    fi
    if [[ -z "$NPM_QUELLE" ]]; then
        roh="$(json_feld "$paket" npm engines)"
        if [[ -n "$roh" ]]; then NPM_QUELLE="engines.npm"; fi
    fi
    if [[ -n "$NPM_QUELLE" ]]; then
        NPM_VERSION="$(npm_tag "$roh")"
        if [[ -z "$NPM_VERSION" ]]; then
            warning "npm-Version '$roh' aus $NPM_QUELLE nicht verwertbar (erwartet z. B. 11.6.2) – nehme npm aus dem Node-Image"
        fi
    fi
    if [[ -z "$NPM_VERSION" ]]; then
        NPM_QUELLE="aus dem Node-Image"
    fi
}

# ============================================
# ARGUMENTS
# ============================================

for arg in "$@"; do
    case "$arg" in
        --dry-run)
            DRY_RUN=true
            ;;
        --help|-h)
            echo "Usage: ./deploy.sh [branch] [--dry-run]"
            echo "Ohne Branch gilt DEPLOY_BRANCH aus .env (sonst $DEFAULT_BRANCH)."
            exit 0
            ;;
        -*)
            error "Unbekannte Option: $arg"
            exit 1
            ;;
        *)
            BRANCH="$arg"
            ;;
    esac
done

# Branch: Argument > DEPLOY_BRANCH aus .env > Fallback
if [[ -z "$BRANCH" ]]; then
    BRANCH="$(env_wert DEPLOY_BRANCH)"
    BRANCH="${BRANCH:-$DEFAULT_BRANCH}"
fi
HEALTH_URL="$(env_wert HEALTH_URL)"

# optional Ollama container: only with the profile "ollama" in COMPOSE_PROFILES
OLLAMA_AN=false
if [[ ",$(env_wert COMPOSE_PROFILES | tr -d ' ')," == *",ollama,"* ]]; then
    OLLAMA_AN=true
fi
OLLAMA_MODEL="$(env_wert OLLAMA_MODEL)"

# ============================================
# START
# ============================================

echo
echo "============================================"
echo "       SYMFONY PRODUCTION DEPLOYMENT"
echo "============================================"
echo
echo "Branch:  $BRANCH"
echo "Dry-run: $DRY_RUN"
echo

cd "$BASE_DIR"

# ============================================
# 1. PREREQUISITES
# ============================================

info "Prüfe Voraussetzungen..."

command -v git >/dev/null
command -v docker >/dev/null

docker compose version >/dev/null

test -d "$SYMFONY_DIR/.git"
test -f "$SYMFONY_DIR/composer.json"
test -f "$BASE_DIR/docker-compose.yml"

# .env is not in git - without the real values the containers would be recreated with wrong DB credentials
if [[ ! -f "$BASE_DIR/.env" ]]; then
    error ".env fehlt! Vorlage: cp .env.dist .env - und die echten Werte eintragen."
    exit 1
fi

if grep -qE '^MYSQL_(ROOT_)?PASSWORD=(CHANGE_ME|password)?$' "$BASE_DIR/.env"; then
    error ".env enthält noch Platzhalter-Passwörter (CHANGE_ME/password)!"
    exit 1
fi

success "Voraussetzungen erfüllt"

# ============================================
# 2. GIT STATUS
# ============================================

info "Prüfe Git-Repository..."

cd "$SYMFONY_DIR"

if [[ -n "$(git status --porcelain)" ]]; then
    error "Lokale Änderungen im Symfony-Repository!"
    echo
    git status --short
    echo
    error "Bitte Änderungen zuerst sichern."
    exit 1
fi

success "Git-Working-Tree sauber"

# ============================================
# 3. DRY RUN
# ============================================

if [[ "$DRY_RUN" == true ]]; then

    echo
    warning "DRY-RUN: Es werden keine Änderungen vorgenommen."
    echo

    echo "Folgende Schritte würden ausgeführt:"
    echo
    echo "1. Git-Branch $BRANCH aktualisieren"
    echo "2. MariaDB-Backup erstellen"
    echo "3. Composer-Abhängigkeiten installieren"
    if [[ -f "$SYMFONY_DIR/package.json" ]]; then
        ermittle_node_versionen
        echo "4. npm-Abhängigkeiten installieren (Stand des aktuellen Checkouts):"
        echo "     Node ${NODE_VERSION} (${NODE_QUELLE}), npm ${NPM_VERSION:-aus Image} (${NPM_QUELLE})"
    else
        echo "4. npm (keine package.json – übersprungen)"
    fi
    echo "5. Importmap, Sass, Assets (je nachdem, was die App nutzt)"
    echo "6. Doctrine-Migrationen ausführen"
    echo "7. Symfony Cache aktualisieren"
    echo "8. Web-Container und Worker neu starten"
    if [[ "$OLLAMA_AN" == true ]]; then
        echo "   Ollama starten, Modell ${OLLAMA_MODEL:-(kein OLLAMA_MODEL – übersprungen)} laden"
    else
        echo "   Ollama: aus (COMPOSE_PROFILES ohne ollama)"
    fi
    echo "9. Anwendung überprüfen (${HEALTH_URL:-keine HEALTH_URL – übersprungen})"

    echo
    success "Dry-run abgeschlossen"
    exit 0
fi

# ============================================
# 4. CONTAINER CHECK
# ============================================

cd "$BASE_DIR"

info "Prüfe Docker-Container..."

WEB_RUNNING="$(docker compose ps --status running -q "$WEB_SERVICE")"
DB_RUNNING="$(docker compose ps --status running -q "$DB_SERVICE")"

if [[ -z "$WEB_RUNNING" ]]; then
    error "Web-Container läuft nicht!"
    exit 1
fi

if [[ -z "$DB_RUNNING" ]]; then
    error "Datenbank-Container läuft nicht!"
    exit 1
fi

success "Web und Datenbank laufen"

# ============================================
# 5. FETCH GIT
# ============================================

info "Hole neuesten Git-Stand..."

cd "$SYMFONY_DIR"

git fetch origin "$BRANCH"

TARGET_COMMIT="$(git rev-parse FETCH_HEAD)"
CURRENT_COMMIT="$(git rev-parse HEAD)"

echo "Aktuell: $CURRENT_COMMIT"
echo "Ziel:    $TARGET_COMMIT"

if [[ "$CURRENT_COMMIT" == "$TARGET_COMMIT" ]]; then
    success "Code bereits aktuell"
else
    git checkout --detach "$TARGET_COMMIT"
    success "Code aktualisiert"
fi

# ============================================
# 6. DATABASE BACKUP
# ============================================

cd "$BASE_DIR"

info "Erstelle MariaDB-Backup..."

mkdir -p "$BACKUP_DIR"
chmod 700 "$BACKUP_DIR"

TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
BACKUP_FILE="$BACKUP_DIR/mariadb_${TIMESTAMP}.sql"

# Zugangsdaten werden aus der Container-Umgebung gelesen.
# Sie werden nicht im Skript gespeichert.

docker compose exec -T "$DB_SERVICE" sh -c '
    exec mariadb-dump \
        -h 127.0.0.1 \
        -u"$MYSQL_USER" \
        -p"$MYSQL_PASSWORD" \
        --single-transaction \
        --quick \
        --routines \
        --triggers \
        --events \
        "$MYSQL_DATABASE"
' > "$BACKUP_FILE"

if [[ ! -s "$BACKUP_FILE" ]]; then
    error "Datenbank-Backup ist leer!"
    exit 1
fi

chmod 600 "$BACKUP_FILE"

success "Backup erstellt: $BACKUP_FILE"

# ============================================
# 7. COMPOSER
# ============================================

info "Installiere Composer-Abhängigkeiten..."

docker compose exec -T \
    -e APP_ENV=prod \
    -e APP_DEBUG=0 \
    "$WEB_SERVICE" \
    composer install \
        --no-dev \
        --prefer-dist \
        --optimize-autoloader \
        --no-interaction \
        --no-progress

success "Composer abgeschlossen"

# ============================================
# 8. NPM (nur wenn die App eine package.json hat)
# ============================================
# Läuft in einem Wegwerf-Container mit der vereinbarten Node-Version, damit das Web-Image
# kein Node braucht. Nach Composer, weil package.json oft auf vendor/ verweist (Symfony UX).

if [[ -f "$SYMFONY_DIR/package.json" ]]; then
    ermittle_node_versionen

    NODE_IMAGE="node:${NODE_VERSION}-alpine"
    NPM_CMD="npm"
    if [[ -n "$NPM_VERSION" ]]; then
        NPM_CMD="npx --yes npm@${NPM_VERSION}"
    fi

    info "npm: Node ${NODE_VERSION} (${NODE_QUELLE}), npm ${NPM_VERSION:-aus Image} (${NPM_QUELLE})"

    if ! docker pull -q "$NODE_IMAGE" >/dev/null; then
        error "Docker-Image $NODE_IMAGE nicht gefunden – Node-Version '${NODE_VERSION}' (${NODE_QUELLE}) prüfen!"
        exit 1
    fi

    # npm ci installiert exakt das Lockfile und ändert es nie; ohne Lockfile darf keins entstehen,
    # sonst ist der Git-Tree beim nächsten Deploy nicht mehr sauber
    if [[ -f "$SYMFONY_DIR/package-lock.json" || -f "$SYMFONY_DIR/npm-shrinkwrap.json" ]]; then
        NPM_INSTALL="ci"
    else
        warning "Kein package-lock.json – Paketversionen sind nicht exakt reproduzierbar"
        NPM_INSTALL="install --no-package-lock"
    fi

    if [[ -z "$(json_feld "$SYMFONY_DIR/package.json" build scripts)" ]]; then
        info "Kein build-Script in package.json – nur Installation"
    fi

    docker run --rm \
        -v "$SYMFONY_DIR":/app \
        -w /app \
        --user "$(id -u):$(id -g)" \
        -e HOME=/tmp \
        -e npm_config_update_notifier=false \
        "$NODE_IMAGE" \
        sh -c "echo \"Tatsächlich: node \$(node -v), npm \$($NPM_CMD -v)\" \
            && $NPM_CMD $NPM_INSTALL --no-audit --no-fund \
            && $NPM_CMD run build --if-present"

    success "npm abgeschlossen"
else
    info "Keine package.json – npm übersprungen"
fi

# ============================================
# 9. IMPORTMAP + SASS + ASSET MAPPER (nur wenn genutzt)
# ============================================

if [[ -f "$SYMFONY_DIR/importmap.php" ]]; then
    info "Installiere Importmap-Abhängigkeiten..."

    docker compose exec -T \
        -e APP_ENV=prod \
        -e APP_DEBUG=0 \
        "$WEB_SERVICE" \
        php bin/console importmap:install --env=prod

    success "Importmap aktualisiert"
else
    info "Keine importmap.php – Importmap übersprungen"
fi

# SymfonyCasts Sass-Bundle: CSS muss vor asset-map:compile gebaut sein (nutzt ggf. node_modules aus Schritt 8)
if docker compose exec -T -e APP_ENV=prod -e APP_DEBUG=0 "$WEB_SERVICE" \
        php bin/console list sass --raw --env=prod 2>/dev/null | grep '^sass:build' >/dev/null; then
    info "Baue Sass..."

    docker compose exec -T \
        -e APP_ENV=prod \
        -e APP_DEBUG=0 \
        "$WEB_SERVICE" \
        php bin/console sass:build --env=prod

    success "Sass gebaut"
else
    info "Kein Sass-Bundle – sass:build übersprungen"
fi

if [[ -f "$SYMFONY_DIR/config/packages/asset_mapper.yaml" ]]; then
    info "Kompiliere Frontend-Assets..."

    docker compose exec -T \
        -e APP_ENV=prod \
        -e APP_DEBUG=0 \
        "$WEB_SERVICE" \
        php bin/console asset-map:compile --env=prod

    success "Frontend-Assets kompiliert"
else
    info "Kein AssetMapper – Asset-Kompilierung übersprungen"
fi

# ============================================
# 10. DATABASE MIGRATIONS
# ============================================

info "Führe Doctrine-Migrationen aus..."

docker compose exec -T \
    -e APP_ENV=prod \
    -e APP_DEBUG=0 \
    "$WEB_SERVICE" \
    php bin/console doctrine:migrations:migrate \
        --no-interaction \
        --env=prod

success "Migrationen abgeschlossen"

# ============================================
# 11. SYMFONY CACHE
# ============================================

info "Aktualisiere Symfony Cache..."

docker compose exec -T \
    -e APP_ENV=prod \
    -e APP_DEBUG=0 \
    "$WEB_SERVICE" \
    php bin/console cache:clear --env=prod

docker compose exec -T \
    -e APP_ENV=prod \
    -e APP_DEBUG=0 \
    "$WEB_SERVICE" \
    php bin/console cache:warmup --env=prod

success "Cache aktualisiert"

# ============================================
# 12. RESTART WEB CONTAINER + WORKER
# ============================================

info "Starte Web-Container neu..."

docker compose restart "$WEB_SERVICE"

success "Web-Container neu gestartet"

info "Starte Worker (neu)..."

# Legt den Worker beim ersten Deploy an, danach Neustart, damit er den neuen Code lädt.
docker compose up -d "$WORKER_SERVICE"
docker compose restart "$WORKER_SERVICE"

success "Worker gestartet"

if [[ "$OLLAMA_AN" == true ]]; then
    info "Starte Ollama..."

    docker compose up -d "$OLLAMA_SERVICE"

    # holt das Modell beim ersten Mal (einige GB), danach nur ein kurzer Abgleich;
    # ein Fehler bricht den Deploy nicht ab - die App läuft auch ohne Erkennung
    if [[ -z "$OLLAMA_MODEL" ]]; then
        warning "Kein OLLAMA_MODEL in .env – Modell nicht geladen"
    elif docker compose exec -T "$OLLAMA_SERVICE" ollama pull "$OLLAMA_MODEL" >/dev/null; then
        success "Ollama läuft, Modell $OLLAMA_MODEL bereit"
    else
        warning "Modell $OLLAMA_MODEL konnte nicht geladen werden – Log: docker compose logs --tail=50 $OLLAMA_SERVICE"
    fi
fi

# ============================================
# 13. HEALTH CHECK
# ============================================

info "Prüfe Anwendung..."

sleep 3

docker compose ps

if [[ -z "$(docker compose ps --status running -q "$WORKER_SERVICE")" ]]; then
    warning "Worker läuft nicht - Hintergrundaufgaben (Mails, Zeitpläne) werden nicht ausgeführt!"
    warning "Log: docker compose logs --tail=50 $WORKER_SERVICE"
    exit 1
fi

success "Worker läuft"

if [[ -z "$HEALTH_URL" ]]; then
    warning "Keine HEALTH_URL in .env – Erreichbarkeit nicht geprüft"
else
    HTTP_CODE="$(curl -k -L -s -o /dev/null -w '%{http_code}' \
        --max-time 20 \
        "$HEALTH_URL" || true)"

    echo
    echo "HTTP Status ($HEALTH_URL): $HTTP_CODE"

    if [[ "$HTTP_CODE" =~ ^(200|301|302)$ ]]; then
        success "Anwendung erreichbar"
    else
        warning "Anwendung liefert HTTP $HTTP_CODE"
        warning "Bitte Anwendung prüfen!"
        exit 1
    fi
fi

# ============================================
# FINISHED
# ============================================

echo
echo "============================================"
echo -e "${GREEN}       DEPLOYMENT ERFOLGREICH${RESET}"
echo "============================================"
echo
echo "Branch:  $BRANCH"
echo "Commit:  $TARGET_COMMIT"
echo "Backup:  $BACKUP_FILE"
echo
