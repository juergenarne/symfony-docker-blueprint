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

Web (`APACHE_PORT`) and database (`MYSQL_PORT`) are bound to `127.0.0.1` only: the web app is reached through the nginx on the host (see `nginx.conf`), the database e.g. via SSH tunnel.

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
