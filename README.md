# Docker image blueprint for Symfony development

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
| `APP_SECRET` | Symfony secret, e.g. `openssl rand -hex 16` |
| `WORKER_TRANSPORTS` | Messenger transport(s) the worker consumes: `async` (queued mails), `scheduler_<name>` (Symfony Scheduler) or several separated by spaces |
| `DEPLOY_BRANCH` | branch `deploy.sh` deploys when called without argument |
| `HEALTH_URL` | URL checked after each deploy (empty = skip) |

Web (`APACHE_PORT`) and database (`MYSQL_PORT`) are bound to `127.0.0.1` only: the web app is reached through the nginx on the host (see `nginx.conf`), the database e.g. via SSH tunnel.

Recurring jobs: use Symfony Scheduler in the app and set `WORKER_TRANSPORTS=scheduler_<name>` - no host crontab needed.

The app needs a `public/.htaccess` for Apache (`composer require symfony/apache-pack`).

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
