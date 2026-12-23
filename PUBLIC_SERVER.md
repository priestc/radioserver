# The public "Music of the 20's" server

The iOS app's built-in channel plays from a radioserver running in **public mode**
on its own domain (default `https://musicofthe20s.com`, set in
`TwentiesLibrary.defaultServerURL`). It holds every 1920s recording the importer
can find but only serves years that are already public domain in the US.

## What public mode does

Turned on with `[server] public = true` in `~/.radioserver.conf`
(`server/library/public.py`):

- App installs register at `POST /library/api/listeners/` for an anonymous token.
  Each token has its own queue and play history. No API key is needed.
- Only tracks with `year <= current year - 101` are queued or downloaded. That
  means 1925 and earlier during 2026, then 1926 from 2027-01-01, and so on. It
  rolls over by itself each January 1. Undated tracks are never served. Downloads
  of anything newer return 451.
- Every endpoint the app doesn't use is switched off (browse, search, track
  downloads, decade stations, video, splitter). `/` shows a short landing page.
  `/admin/` still works for the operator.

## Server setup (VPS)

Any small Linux VPS with Python 3.12, ffmpeg and enough disk space will do. The
George Blood 1920s collection re-encoded to 96 kbps mono AAC comes to about
2.5 MB per side, roughly **60 GB for about 23,000 sides**. A block-storage volume
mounted for the library is cheaper than a big root disk.

```sh
sudo apt install pipx ffmpeg nginx certbot python3-certbot-nginx
pipx install git+https://github.com/priestc/radioserver.git
```

`~/.radioserver.conf`:

```ini
[server]
public = true
public_url = https://musicofthe20s.com
secret_key = <python3 -c "import secrets; print(secrets.token_urlsafe(50))">

[library]
path = /srv/music
```

```sh
radioserver migrate
radioserver collectstatic --noinput
radioserver createsuperuser
radioserver install_service          # systemd unit, as on tank2
```

In the admin, create one Channel named "Music of the 20's" (years 1920–1929). The
app plays the server's first channel.

nginx in front of gunicorn. `X-Real-IP` is what the registration rate limit
uses:

```nginx
server {
    server_name musicofthe20s.com;
    client_max_body_size 1m;
    location / {
        proxy_pass http://127.0.0.1:9437;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-Proto $scheme;
    }
}
```

Then run `sudo certbot --nginx -d musicofthe20s.com`. The service binds
0.0.0.0:9437, so firewall that port off (`ufw allow 22,80,443/tcp && ufw enable`)
to keep all traffic going through nginx.

## Building the library

```sh
radioserver import_1920s discover               # lists George Blood 78s dated 1920–1929
radioserver import_1920s fetch --limit 200      # try a batch first
radioserver import_1920s fetch                  # everything, oldest years first
radioserver import_1920s status                 # counts per year, and when each year goes live
```

- Recordings from 1926–1929 are imported now and go live automatically on their
  January 1.
- Copies of the same disc side are imported once; the rest are marked `duplicate`.
- Spoken-word records are kept but left out of the radio queue.
- Everything can be reviewed in the admin under *Imported recordings*.
- Other Internet Archive 78 collections (`--collection …`) have uneven metadata,
  and some are rips of modern reissues. Review a collection before importing it.
- **Library of Congress National Jukebox is not imported yet.** Its metadata gives
  recording dates, but copyright runs from publication. Unissued takes (common in
  the Jukebox) stay protected until 2067. It needs issue data (for example from
  DAHR) before it can be added safely.

## Scheduled jobs

```cron
# Forget listeners idle for 4 months (their queues and history go with them).
30 4 * * *  ~/.local/bin/radioserver prune_listeners --days 120
```
