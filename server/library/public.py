"""Public mode: the anonymous "Music of the 20's" server.

Turned on with ``[server] public = true`` in ~/.radioserver.conf. In public mode:

* Anyone can register as a Listener and get a token (no API key needed); each
  listener has a separate queue.
* Only recordings from years that are already public domain in the US are ever
  queued, downloaded or shown (see ``pd_cutoff_year``).
* Every endpoint the app doesn't need (browse, search, raw track downloads,
  decade stations, video, splitter) is switched off, so the library can't be
  reached any other way.
"""
from __future__ import annotations

import datetime

from django.conf import settings
from django.http import HttpResponse, JsonResponse

# The app calls only these. Anything else returns 404 in public mode.
PUBLIC_PATH_PREFIXES = (
    "/admin/",
    "/static/",
    "/library/api/server_info/",
    "/library/api/listeners/",
    "/library/api/client_sync/",
    "/library/api/reset_queue/",
    "/library/api/download_song/",
    "/library/api/download_song_lowbitrate/",
    "/library/api/channels/",
    "/library/cover/",
)

API_VERSION = 2


def is_public() -> bool:
    return getattr(settings, "PUBLIC_MODE", False)


def pd_cutoff_year(today: datetime.date | None = None) -> int:
    """Latest recording year that is public domain in the US today.

    Under the Music Modernization Act, pre-1972 sound recordings published
    1923–1946 are protected for 100 years after publication, through the end of
    that calendar year. A 1925 recording became free on 2026-01-01, a 1926
    recording on 2027-01-01, and so on. So the cutoff is the current year
    minus 101.
    """
    today = today or datetime.date.today()
    return today.year - 101


def year_is_public_domain(year: int | None) -> bool:
    return year is not None and year <= pd_cutoff_year()


def public_track_filter(qs):
    """Narrow a Track queryset to the years we may serve. Tracks with no year are
    excluded: if we can't date a recording, we can't call it public domain."""
    return qs.filter(year__isnull=False, year__lte=pd_cutoff_year())


class PublicModeMiddleware:
    def __init__(self, get_response):
        self.get_response = get_response

    def __call__(self, request):
        if is_public():
            path = request.path
            if path == "/":
                return landing_page(request)
            if not path.startswith(PUBLIC_PATH_PREFIXES):
                return JsonResponse({"error": "Not available on this server"}, status=404)
        return self.get_response(request)


def landing_page(request):
    name = settings.SERVER_NAME
    cutoff = pd_cutoff_year()
    html = f"""<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{name}</title>
<style>
body {{ font-family: Georgia, serif; max-width: 36em; margin: 4em auto; padding: 0 1em;
       background: #f6efe0; color: #2b2118; line-height: 1.5; }}
h1 {{ font-weight: normal; letter-spacing: .02em; }}
</style></head><body>
<h1>{name}</h1>
<p>Free radio made from 1920s recordings that are in the public domain in the
United States. A recording enters the public domain 100 years after the end of the
year it was published. Right now that means everything from {cutoff} or earlier,
and each January 1 another year of the decade becomes free.</p>
<p>Listen with the <em>Music of the 20's</em> app for iPhone.</p>
</body></html>"""
    return HttpResponse(html)


def server_info_payload() -> dict:
    payload = {
        "server": "radioserver",
        "api_version": API_VERSION,
        "name": settings.SERVER_NAME,
        "public": is_public(),
        "requires_api_key": not is_public(),
    }
    if is_public():
        payload["public_domain_through_year"] = pd_cutoff_year()
    return payload
