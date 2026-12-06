# x-traefik-agent

A small Traefik instance that runs on an **agent host** and publishes that host's
containers to a **main Traefik**. The main Traefik forwards traffic to this agent,
and the agent only accepts the connection when the main Traefik presents a client
certificate signed by a trusted CA (mutual TLS, "mTLS").

```
 Internet ──► main Traefik ──(HTTPS + client cert)──► x-traefik-agent :8081 ──► containers on this host
                                                       (checks cert against local-ca.crt)
```

What the agent does:

- Listens on one HTTPS entrypoint (`websecure`, default port `8081`).
- Requires a client certificate on every router that uses the `mtls-agent@file` TLS option.
- Gets its own server certificate from Let's Encrypt through the Cloudflare DNS challenge.
- Discovers containers through the Docker socket (read-only); only containers with
  `traefik.enable=true` are exposed.
- Serves its own dashboard on `https://<TRAEFIK_AGENT_HOSTNAME><TRAEFIK_AGENT_DASH_PREFIX>/dashboard/`
  and a health check on `/ping`, both behind mTLS.

## Requirements

- Linux host with Docker Engine and the `docker compose` v2 plugin
- `openssl` (optional, used to check the CA certificate)
- A Cloudflare API token with **Zone → DNS → Edit** permission on the agent's domain
- The **CA certificate** (PEM) that signed the main Traefik's client certificate

## Repository layout

```
compose.yaml           # the stack
env.example            # template for .env
dynamic/0-mtls.yaml    # TLS option "mtls-agent" (requires a client cert signed by local-ca.crt)
dynamic/certs/         # put local-ca.crt here (not committed)
acme/                  # Let's Encrypt storage, acme.json (not committed)
bootstrap.sh           # creates the stack directory, validates, starts
```

## Quick start

The bootstrap runs in two steps: the first run prepares the directory, the second
run validates and starts the stack.

### 1. Prepare the stack directory

```bash
git clone https://github.com/iopsenv/traefik-agent.git
cd traefik-agent
sudo ./bootstrap.sh
```

It asks for the stack directory (press Enter for `/srv/stacks/x-traefik-agent`),
or pass it directly: `sudo ./bootstrap.sh /srv/stacks/x-traefik-agent`.

This creates:

```
/srv/stacks/x-traefik-agent/
├── .env                 # copied from env.example, mode 600 – fill it in
├── env.example
├── compose.yaml
├── bootstrap.sh
├── README.md
├── acme/                # mode 700
│   └── acme.json        # mode 600 (Traefik requires this)
└── dynamic/
    ├── 0-mtls.yaml
    └── certs/           # ← local-ca.crt goes here
```

The script stops here and prints what is still missing.

### 2. Fill in `.env`

```bash
sudo nano /srv/stacks/x-traefik-agent/.env
```

| Variable | Meaning | Example |
|---|---|---|
| `TRAEFIK_AGENT_HOSTNAME` | Public hostname of this agent (its DNS must be in Cloudflare) | `agent1.example.com` |
| `TRAEFIK_AGENT_DASH_PREFIX` | Path prefix for the dashboard, **must start with `/`** | `/agent1` |
| `TRAEFIK_BRIDGE` | Docker network shared by the agent and the containers it exposes | `traefik` |
| `TRAEFIK_AGENT_IP` | Host IP the port is published on (`0.0.0.0` = all) | `192.168.100.10` |
| `TRAEFIK_AGENT_PORT` | Port on the host | `8081` |
| `TRAEFIK_ENTRYPOINT_PORT` | Port inside the container | `8081` |
| `TRAEFIK_MAIN_TRUSTED_IPS` | IP(s) of the main Traefik; its `X-Forwarded-*` headers are trusted | `192.168.0.1/32` |
| `TRAEFIK_DYNAMIC_DIR` | Dynamic config dir (relative to the stack dir) | `./dynamic` |
| `TRAEFIK_ACME_DIR` | ACME storage dir (relative to the stack dir) | `./acme` |
| `CF_API_TOKEN` | Cloudflare API token (DNS edit) | – |
| `CF_USER_EMAIL` | E-mail for the Let's Encrypt account | `ops@example.com` |

Tip: restrict `TRAEFIK_AGENT_IP` and your firewall so that port `8081` is reachable
only from the main Traefik.

### 3. Copy the mTLS CA certificate

Copy the **CA** certificate (not the client certificate, never a private key):

```bash
sudo cp /path/to/your-ca.crt /srv/stacks/x-traefik-agent/dynamic/certs/local-ca.crt
```

The file name must be exactly `local-ca.crt` (it is referenced in `dynamic/0-mtls.yaml`).

### 4. Run the bootstrap again – this starts the stack

```bash
sudo /srv/stacks/x-traefik-agent/bootstrap.sh /srv/stacks/x-traefik-agent
```

The second run checks:

- every `.env` value is filled in (no `set_...` placeholders) and well-formed
- `local-ca.crt` exists, is a valid PEM certificate, contains no private key and is not expired
- Docker and `docker compose` work
- the external network `TRAEFIK_BRIDGE` exists (offers to create it)
- `docker compose config` passes

and then runs `docker compose pull` and `docker compose up -d`.
If something is wrong it says exactly what, and nothing is started.

## bootstrap.sh options

```
./bootstrap.sh [options] [STACK_DIR]

  -y, --yes       non-interactive: default dir if none given, create the network if missing
  -u, --update    replace compose.yaml, 0-mtls.yaml, bootstrap.sh, README.md in STACK_DIR
                  with the repo versions (keeps .bak copies); .env, certs, acme untouched
  -n, --no-start  validate only, do not start
  -h, --help      help
```

Running it again is safe: existing files (especially `.env`, the certificate and
`acme.json`) are never overwritten.

**Updating** after a `git pull` in the repo:

```bash
cd traefik-agent && git pull
sudo ./bootstrap.sh --update /srv/stacks/x-traefik-agent
```

## Exposing a container through the agent

Attach the container to the `TRAEFIK_BRIDGE` network and add labels, for example:

```yaml
services:
  whoami:
    image: traefik/whoami
    networks: [traefik]
    labels:
      - traefik.enable=true
      - traefik.http.routers.whoami.rule=Host(`whoami.example.com`)
      - traefik.http.routers.whoami.entrypoints=websecure
      - traefik.http.routers.whoami.tls=true
      - traefik.http.routers.whoami.tls.certresolver=cloudflare
      - traefik.http.routers.whoami.tls.options=mtls-agent@file
networks:
  traefik:
    external: true
    name: traefik   # = TRAEFIK_BRIDGE
```

Without `tls.options=mtls-agent@file` the router does **not** require a client certificate.

## Day-to-day commands

```bash
cd /srv/stacks/x-traefik-agent
sudo docker compose ps
sudo docker logs -f x-traefik-agent
sudo docker compose restart
sudo docker compose down
```

Test the mTLS check from the main Traefik host (needs its client cert and key):

```bash
curl --cert client.crt --key client.key https://agent1.example.com:8081/ping   # -> OK
curl https://agent1.example.com:8081/ping                                      # -> TLS error (no client cert)
```

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| `acme.json ... permissions 644 are too open` | Run the bootstrap again, it resets `acme.json` to 600 |
| TLS handshake fails with a client cert | Wrong CA in `local-ca.crt`, or the client cert is expired |
| Router errors about `mtls-agent@file` | `local-ca.crt` missing/unreadable – check `docker logs x-traefik-agent` |
| Certificate not issued | Cloudflare token lacks DNS edit permission, or the hostname is not in that Cloudflare zone |
| `network ... declared as external, but could not be found` | Create it: `docker network create <TRAEFIK_BRIDGE>` |
