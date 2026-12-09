# Docker image blueprint for Symfony development

## ⚠️ Upgrade auf den Stand vom 26.11.2026 – auf jedem Server, auf dem der Blueprint läuft

Ein `git pull` allein ändert an laufenden Containern **nichts**. Die neue Konfiguration greift erst, wenn Container neu erstellt werden (`docker compose up -d`; `deploy.sh` erstellt nur den `worker` neu, `web` wird nur neu gestartet und behält die alte Konfiguration).

### 🔴 Wichtig bei mehreren Projekten auf einem Server: Netzwerk-Kollision

Bis zu diesem Stand hieß das Docker-Netz **fest** `symfony-network`. Laufen mehrere Blueprint-Projekte auf einem Server, teilen sie sich dieses Netz – und der Dienstname `db` zeigt dann zufällig auf die Datenbank **eines anderen Projekts** (Fehler wie `Access denied for user …`). Jetzt heißt das Netz `${APP_NAME}-network`.

Prüfen, ob ein Server betroffen ist:
```bash
docker network inspect symfony-network --format '{{range .Containers}}{{.Name}} {{end}}'
```
Stehen dort Container mehrerer Projekte: in **jedem** dieser Projektordner nach dem `git pull` `docker compose down && docker compose up -d` ausführen (nicht nur `up -d`, damit die Container das alte Netz verlassen).

**Achtung:** Ein Projekt mit `APP_NAME=symfony` (Vorgabe aus `.env.dist`) bekommt als neues Netz wieder genau `symfony-network` – es bleibt darin, nur ohne die anderen Projekte. Das Netz `symfony-network` deshalb **nur** löschen, wenn danach kein Container mehr darin hängt:
```bash
docker network inspect symfony-network --format '{{range .Containers}}{{.Name}} {{end}}'   # leer?
docker network rm symfony-network                                                          # nur dann
```
`APP_NAME` muss je Projekt eindeutig sein (ist es ohnehin, da die Containernamen davon abhängen).

### Vor dem `git pull` (bzw. vor dem nächsten Deploy) – `.env` prüfen

1. **`DEPLOY_BRANCH` setzen.** `./deploy.sh` ohne Argument deployt jetzt den Branch aus `DEPLOY_BRANCH` (früher fest `main/prod`; der Wert in der `.env` wurde ignoriert und steht oft noch auf `master`).
   ```dotenv
   DEPLOY_BRANCH=main/prod   # bzw. der Branch, der auf diesem Server bisher deployt wurde
   ```
   Wer `deploy.sh` immer mit Branch aufruft (`./deploy.sh main/prod`), muss nichts tun.
2. **`HEALTH_URL` setzen** (optional). Früher wurde fest `https://buerofueralles.berlin` geprüft. Ohne `HEALTH_URL` wird der Check mit Warnung übersprungen.
   ```dotenv
   HEALTH_URL=https://<domain-dieses-projekts>/
   ```
3. **nginx prüfen:** Der Web-Container lauscht künftig nur noch auf `127.0.0.1`. nginx muss also auf `127.0.0.1:<APACHE_PORT>` weiterleiten (so wie in `nginx.conf`):
   ```bash
   grep -R "proxy_pass" /etc/nginx/sites-enabled/
   ```
   Steht dort die öffentliche IP oder ein Hostname statt `127.0.0.1`, vorher auf `http://127.0.0.1:<APACHE_PORT>` umstellen.
4. **Datenbank-Zugriff von außen:** MariaDB (`MYSQL_PORT`) lauscht künftig nur noch auf `127.0.0.1`. Wer bisher von außen (z. B. vom eigenen Rechner) auf den Port zugegriffen hat, nutzt ab jetzt einen SSH-Tunnel:
   ```bash
   ssh -L 3305:127.0.0.1:3305 <user>@<server>   # dann lokal auf 127.0.0.1:3305 verbinden
   ```
5. **Nichts zu tun** für: `WORKER_TRANSPORTS` (Standard bleibt `async` für Mails), Importmap/AssetMapper (laufen weiter, wenn das Projekt sie nutzt), `APP_SECRET` (bleibt in `symfony/.env.local`).

### Nach dem `git pull`

```bash
docker compose up -d          # web, worker und db mit neuer Konfiguration neu erstellen (kurze Unterbrechung, Daten bleiben)
docker compose ps             # Ports müssen als 127.0.0.1:<port>->… erscheinen
ss -tlnp | grep -E ':(8085|3305) '   # bzw. eigene Ports: nur 127.0.0.1, nicht 0.0.0.0
curl -I https://<domain-dieses-projekts>/   # über nginx erreichbar?
./deploy.sh --dry-run         # zeigt Branch und Health-URL, ändert nichts
```

Danach wie gewohnt `./deploy.sh`.

---

To simply update the running Symfony application run

```bash
./deploy.sh            # branch from DEPLOY_BRANCH in .env
./deploy.sh my-branch  # or explicitly
./deploy.sh --dry-run  # show what would happen
```

in the main directory.

Download:

```bash
git clone https://juergenarne@github.com/juergenarne/symfony-docker-blueprint.git .
```

Tweak:

Create your `.env` from the template and fill in real values (passwords!):

```bash
cp .env.dist .env
```

The `.env` is not in git. On a server with an existing database, its `MYSQL_*` values must match that database -
MariaDB only reads them when its data directory is still empty.

Project-specific settings in `.env`:

| Variable | Purpose |
|---|---|
| `WORKER_TRANSPORTS` | Messenger transport(s) the worker consumes: `async` (queued mails), `scheduler_<name>` (Symfony Scheduler) or several separated by spaces |
| `DEPLOY_BRANCH` | branch `deploy.sh` deploys when called without argument |
| `HEALTH_URL` | URL checked after each deploy (empty = skip) |
| `NODE_VERSION` | fallback Node version for the npm step, if the app pins none (default `24`) |
| `COMPOSE_PROFILES` | `ollama` switches on the optional Ollama container (empty = off) |
| `OLLAMA_MODEL` | model `deploy.sh` pulls into Ollama (default `qwen2.5vl:3b`) |

### npm / Node in `deploy.sh`

If the app has a `package.json`, `deploy.sh` runs npm after Composer in a throwaway `node:<version>-alpine`
container (the web image needs no Node). The versions are an optional agreement with the app - the first match wins:

| | 1st | 2nd | Fallback |
|---|---|---|---|
| Node | `.nvmrc` / `.node-version` | `engines.node` in `package.json` | `NODE_VERSION` in `.env`, else `24` |
| npm | `"packageManager": "npm@x.y.z"` | `engines.npm` | the npm bundled with the Node image |

- Usable: fixed versions (`24`, `24.23`, `24.23.0`, with or without `v`), for Node also `lts/*`. Ranges like `^24` or `>=20` are replaced by the fallback with a warning.
- A pinned version that does not exist as Docker image aborts the deploy.
- With `package-lock.json`: `npm ci` (exactly the lockfile). Without: `npm install --no-package-lock` plus warning.
- `npm run build` only runs if the app has a `build` script.
- Then `sass:build` (if the SymfonyCasts Sass bundle is installed) and `asset-map:compile` (if AssetMapper is used).
- `./deploy.sh --dry-run` shows which versions would be used.

Web (`APACHE_PORT`) and database (`MYSQL_PORT`) are bound to `127.0.0.1` only: the web app is reached through the nginx on the host (see `nginx.conf`), the database e.g. via SSH tunnel.

### Ollama (optional, photo recognition)

An own vision model next to the app, e.g. for the "Foto" tab of b4a. Off unless switched on - other projects are not
affected. It has no port: only the app containers reach it, as `http://ollama:11434`.

1. RAM: `free -h` - `qwen2.5vl:3b` needs about 3.5 GB in the column *available*; with less use `moondream`.
2. In `.env`: `COMPOSE_PROFILES=ollama` (and `OLLAMA_MODEL` if not `qwen2.5vl:3b`).
3. In the app's `symfony/.env.local`: `RECOGNITION_URL=http://ollama:11434` (b4a; plus `RECOGNITION_MODEL` for
   another model).
4. In the host nginx `proxy_read_timeout 120s;` (see `nginx.conf`), then `nginx -t && systemctl reload nginx` -
   a recognition takes up to a minute on a CPU.
5. `./deploy.sh` - starts Ollama and pulls the model (about 3 GB the first time, kept in `docker/ollama`).

Check: `docker compose ps ollama`, `docker compose exec ollama ollama list`.

Recurring jobs: use Symfony Scheduler in the app and set `WORKER_TRANSPORTS=scheduler_<name>` - no host crontab needed.

The app needs a `public/.htaccess` for Apache (`composer require symfony/apache-pack`).

App secrets (e.g. `APP_SECRET`) stay in the app: `symfony/.env.local` on the server (not in git). Real environment variables would override it, so the blueprint deliberately does not pass `APP_SECRET` to the containers.

Run:

```bash
docker compose up -d --build
```

Check:

``````bash
docker compose ps
docker compose logs -f
``````

Optionally you can use the included start script:

```bash
./start.sh
```

To clone your repo into the  `symfony`  directory:

```bash
./install.sh
```

Open: <http://localhost:8085/> and start coding.

To update the code:

```bash
./deploy.sh
```
