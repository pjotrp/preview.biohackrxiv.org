# Deploying the preview service

Three things live on the host and are not in this repository: the reverse proxy, the packet
filter, and whatever watches the logs. This file says what each is for, gives the configuration
we use, and — more usefully — says **which layer should own which limit**, because the obvious
answer (rate-limit everything at the edge) is wrong in a way that costs users.

Everything here assumes the topology we run: **nginx on the host terminates HTTP(S)** and
proxies to the container on `127.0.0.1:9292`. The container shares the host's network
namespace, so every request arrives at the service *from 127.0.0.1* and the caller's real
address is only in the header nginx sets.

## Which layer limits what

| layer | counts | sees | answers |
|---|---|---|---|
| **nftables** | connections | source address | drops the packet (a hung page) |
| **nginx** | HTTP requests, per address and in total | URL, method | `429` + `Retry-After` + a page |
| **fail2ban** | log lines | behaviour over time | a ban, after the fact |
| **the service** | *renders* | cost, cache, claims | `429`/`422` + the reason in words |

The rule of thumb:

- **Packets**: nftables. Cheap, kernel-level, protects the whole host including sshd.
- **Requests**: nginx. It can say *no* politely, key on the caller, and cap the total.
- **Behaviour**: fail2ban, once the log carries the address it needs.
- **Work**: the service. Only it knows that a cached preview is free, that a render costs
  three seconds of CPU, and that a deposit mails the board.

A limit in the wrong layer does damage: an edge rate limit that counts requests will `429` the
hundredth person asking for the *same* paper, which the cache answers in 0.4 s and costs
nothing.

## The service's own limits

Configured in the container's environment (`/etc/preview/env` or the container definition):

| variable | default | what it does |
|---|---|---|
| `PREVIEW_MAX_RENDERS` | `2` | renders at once, for every caller together |
| `PREVIEW_RENDER_WAIT` | `120` | seconds a caller waits for a free slot before `render_busy` |
| `PREVIEW_RENDER_BUDGET` | `120` | **renders started per hour in total**, whatever the addresses |
| `PREVIEW_RENDER_BUDGET_SECONDS` | `3600` | the window for that budget |
| `PREVIEW_DEPOSIT_BUDGET` | `3` | deposits per address per hour |
| `PREVIEW_MAX_REPO_BYTES` | `200 MiB` | repository size, refused after the clone |
| `PREVIEW_MAX_PDF_BYTES` | `50 MiB` | rendered PDF, refused after rendering |
| `PREVIEW_MAX_PAGES` | `500` | page count, when poppler is there to count |
| `PREVIEW_MIN_FREE_BYTES` | `2 GiB` | below this, renders are refused before they start |

Two properties worth keeping when changing them:

- **A cache hit costs nothing and is not limited.** `PREVIEW_RENDER_BUDGET` is spent when a
  render *starts*, after the cache has been consulted, so re-previewing unchanged sources and
  a room full of people opening the same paper are free.
- **A refusal that will pass is `429` with `Retry-After`**, and one that will not (a paper the
  generator refuses) is `422`. The words come from `lib/problems.rb`, the same dictionary the
  API answers with, so the page and the JSON never disagree.

## The access log

`/var/lib/preview/access.log`, which is the host's `$PREVIEW_DATA/access.log`:

```
2026-12-06T13:20:39.757Z 80.115.1.132   POST /gen-pdf                              started range=-
2026-12-06T13:20:42.154Z 80.115.1.132   POST /gen-pdf                              303 14387ms
```

Two lines per request — a start and an end — so a request that never finished is visible as a
start without an end, and a burst is visible as a column of addresses. This is the file
fail2ban reads.

Behind nginx the address is taken from `X-Forwarded-For` (first hop) and then `X-Real-IP`;
without either, `request.ip`. **If nginx stops setting those headers, every line says
`127.0.0.1`** and fail2ban becomes useless — the two files have to be read together.

## nginx

Sites live in `/etc/nginx/sites-available/preview`, enabled by symlink into `sites-enabled`.
The complete server block we run is in `container/nginx.conf`; the parts that matter for
deployments and limits:

### Rate limits, per caller and in total

In `http` context (`/etc/nginx/nginx.conf` or a file in `/etc/nginx/conf.d/`):

```nginx
# Per caller, on the two endpoints that start a render.
limit_req_zone  $binary_remote_addr zone=renders:10m rate=6r/m;
# Concurrent connections per caller: a render is expensive, two tabs are enough.
limit_conn_zone $binary_remote_addr zone=perip:10m;
# One bucket for everybody. A zone keyed on a constant is the only limit that works against
# a thousand addresses, and it counts requests, not work -- which is why the service also
# keeps a render budget of its own.
limit_req_zone  $server_name zone=global:1m rate=120r/m;

limit_req_status 429;
limit_conn_status 429;
```

In the `server` block:

```nginx
location = /gen-pdf {
    limit_req  zone=renders burst=3 nodelay;
    limit_conn perip 2;
    limit_req  zone=global burst=30 nodelay;
    proxy_pass http://127.0.0.1:9292;
    include /etc/nginx/snippets/preview-proxy.conf;
}

location = /api/gen-pdf {
    limit_req  zone=renders burst=3 nodelay;
    limit_conn perip 2;
    limit_req  zone=global burst=30 nodelay;
    proxy_pass http://127.0.0.1:9292;
    include /etc/nginx/snippets/preview-proxy.conf;
}

location / {
    proxy_pass http://127.0.0.1:9292;
    include /etc/nginx/snippets/preview-proxy.conf;
}
```

`/etc/nginx/snippets/preview-proxy.conf`:

```nginx
proxy_http_version 1.1;
proxy_set_header Host              $host;
proxy_set_header X-Real-IP         $remote_addr;
proxy_set_header X-Forwarded-For   $proxy_add_x_forwarded_for;
proxy_set_header X-Forwarded-Proto $scheme;
# /gen-pdf clones a repository and runs LaTeX: minutes, not seconds.
proxy_connect_timeout 10s;
proxy_send_timeout   300s;
proxy_read_timeout   300s;
```

Those `X-*` headers are not decoration: they are what the access log and the service's own
budgets key on.

### Answering when the service is not there

The container warms pandoc and LaTeX before it opens its port (about 40 seconds), and a
deploy restarts it. Without this, a click in that window gets nginx's bare `502`, which
Cloudflare replaces with its own page:

```nginx
# /etc/nginx/snippets/preview-starting.conf, included in the server block
error_page 502 503 504 = @preview_starting;
location @preview_starting {
    internal;
    default_type text/html;
    add_header Retry-After 30 always;
    add_header Cache-Control "no-store" always;
    return 503 '<!DOCTYPE html><html lang="en"><head><meta charset="utf-8">
<title>BioHackrXiv preview is starting</title>
<style>body{font-family:sans-serif;max-width:34em;margin:4em auto;padding:0 1em;line-height:1.6}</style>
</head><body><h2>The preview service is starting</h2>
<p>This page retries itself every 10 seconds.</p>
<p>It renders one sample paper when it starts, to prove that pandoc and LaTeX work before it
accepts yours. That takes up to a minute after a restart.</p>
<script>setTimeout(function(){location.reload()},10000)</script></body></html>';
}
```

A `503` with `Retry-After` passes through Cloudflare; an origin `5xx` without a body does not.
The same rule is why the service answers a failed render with `422` instead of `502`.

### TLS

Certificates are managed by certbot (`/etc/letsencrypt/live/<name>`), which also writes the
`listen 443 ssl` lines and the port-80 redirect. After any edit:

```sh
sudo nginx -t && sudo systemctl reload nginx
```

`reload` is enough for configuration. It is **not** enough for a new nginx binary — that needs
`systemctl restart`, because SIGHUP re-reads configuration, not the executable.

## nftables

`/etc/nftables.conf`, loaded at boot by `nftables.service` (`Before=network-pre.target`, so
there is no window with the ports open). The ruleset below is the one we run on ischia:

```nft
#!/usr/sbin/nft -f
flush ruleset

table inet filter {
    set http_flood {
        type ipv4_addr
        flags dynamic, timeout
        timeout 1h
    }

    chain input {
        type filter hook input priority filter; policy drop;

        ct state established,related accept
        ct state invalid drop
        iif lo accept

        meta l4proto icmp accept
        meta l4proto icmpv6 accept

        tcp dport { 22, 80, 443 } accept
        tcp dport 2224 ip  saddr { 127.0.0.1, 216.37.76.0/24 } accept
        tcp dport 2224 ip6 saddr { ::1, fe80::/10 } accept

        # Connection-level flooding: more than 60 new connections a minute from one address
        # is not a person reading papers.  This is the cheapest limit we have and it runs in
        # the kernel, before nginx or the container see anything.
        tcp dport { 80, 443 } ct state new \
            add @http_flood { ip saddr limit rate over 60/minute } drop

        counter drop
    }

    chain forward { type filter hook forward priority filter; policy drop; }
    chain output  { type filter hook output  priority filter; policy accept; }
}
```

Notes learned the hard way:

- **`drop` is silent**, so a limited caller sees a hung page. That is acceptable for
  connection floods and unacceptable for request floods — hence the two layers.
- `flush ruleset` at the top makes the file a complete replacement and makes `systemctl
  reload nftables` idempotent.
- A path that is `--share`d into the container that does not exist on the host is dropped
  silently by the container tools; the same class of mistake here shows up as a port that
  "should be open".
- Check before applying: `sudo nft -c -f /etc/nftables.conf`.

## fail2ban

Not installed by default on these hosts. It earns its place once the access log carries
addresses: it is the only layer that reacts to *behaviour* — an address that starts thirty
renders in five minutes, or whose requests all fail — and it needs no restart of anything else.

```sh
sudo apt install fail2ban
```

`/etc/fail2ban/filter.d/bhxiv-preview.conf`:

```ini
[Definition]
# The access log writes a line when a request starts and another when it ends, with the
# caller's address first.  A render is "started" only by POST; counting those is counting
# work, not page views.
failregex = ^\S+ \s+<HOST>\s+POST\s+/gen-pdf\s+started
            ^\S+ \s+<HOST>\s+POST\s+/api/gen-pdf\s+started
ignoreregex =
datepattern = ^%%Y-%%m-%%dT%%H:%%M:%%S
```

`/etc/fail2ban/jail.d/bhxiv-preview.local`:

```ini
[bhxiv-preview]
enabled  = true
filter   = bhxiv-preview
logpath  = /var/lib/preview/access.log
# Ten renders in ten minutes is a person exploring; thirty is a script.
maxretry = 20
findtime = 600
bantime  = 3600
# Never lock out the machine itself, the LAN, or the board's own network.
ignoreip = 127.0.0.1/8 ::1 216.37.76.0/24
```

```sh
sudo fail2ban-client status bhxiv-preview    # who is banned, and why
sudo fail2ban-client set bhxiv-preview unbanip 203.0.113.7
```

Two cautions. **CGNAT**: a single address can be a whole campus, so a short ban with a small
`maxretry` window is safer than a long ban. And the filter is a regex on a file we write — if
the log format changes, the jail stops matching *silently*; `fail2ban-regex` against the real
file is the check:

```sh
sudo fail2ban-regex /var/lib/preview/access.log /etc/fail2ban/filter.d/bhxiv-preview.conf
```

## Operator tools

```sh
# the brake: renders stop, viewing and deposits keep working
#   add PREVIEW_RENDER_PAUSED=1 to the container environment and restart the service
# a single address, without fail2ban
sudo nft add element inet filter http_flood { 203.0.113.7 }
# what the service thinks it is doing
tail -f /var/lib/preview/access.log
curl -s https://<host>/api/version
```

## The deploy loop

```sh
# on the host that builds
cd <checkout>/preview.biohackrxiv.org && git pull
cd container
export PREVIEW_PORT=9292 PREVIEW_HOST=127.0.0.1 \
       PREVIEW_BASE_URL=https://preview.systemsgenetics.org \
       PREVIEW_DATA=/export/containers/bhxiv PREVIEW_ENV_DIR=/export/containers/bhxiv/env \
       CONTAINER_ROOT_DIR=/export/containers/bhxiv/roots
./root-container.sh                      # builds; prints the start command
# then, through the container daemon (it must run as root):
run-guix-container.rb --daemon 127.0.0.1:8989 --fingerprint <fp> \
    "$(readlink -f /export/containers/bhxiv/roots/bhxiv-container)"
```

The daemon takes a **store path or a hash**, never the GC-root symlink. The container's service
runs as the host user's uid, and a one-shot shepherd job `chown`s `/var/lib/preview` at boot so
that the ledger and the previews belong to that user on the host as well.

Two directories matter and are easy to forget: `$PREVIEW_DATA/cache` (renders by repository and
commit — a missing directory is a cache that never hits, quietly) and `$PREVIEW_DATA/access.log`
(created on first request, but the fail2ban jail needs its path to exist).
