"""Internet Archive 78 rpm discs.

The default collection is ``georgeblood``: the Great 78 Project's own transfers of
physical discs, with clean performer / writer / label / catalog / matrix metadata.
Other 78rpm collections are user uploads with inconsistent metadata (and some are
rips of modern reissues), so they're only imported when asked for by name.
"""
from __future__ import annotations

import json
import re
import tempfile
import time
import urllib.parse
import urllib.request
from pathlib import Path

from library.importers import common

SOURCE = "ia"
SCRAPE_URL = "https://archive.org/services/search/v1/scrape"
METADATA_URL = "https://archive.org/metadata/{id}"
DOWNLOAD_URL = "https://archive.org/download/{id}/{name}"
DETAILS_URL = "https://archive.org/details/{id}"

_last_request = 0.0


def _get(url: str, timeout: int = 60, attempts: int = 4) -> bytes:
    """GET with a polite pace (at most ~2 requests a second) and retries."""
    global _last_request
    for attempt in range(attempts):
        wait = 0.5 - (time.monotonic() - _last_request)
        if wait > 0:
            time.sleep(wait)
        _last_request = time.monotonic()
        req = urllib.request.Request(url, headers={"User-Agent": common.USER_AGENT})
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                return resp.read()
        except urllib.error.HTTPError as e:
            if e.code in (429, 500, 502, 503, 504) and attempt < attempts - 1:
                time.sleep(5 * (attempt + 1))
                continue
            raise
        except (urllib.error.URLError, TimeoutError):
            if attempt < attempts - 1:
                time.sleep(5 * (attempt + 1))
                continue
            raise
    raise RuntimeError("unreachable")


def discover(year_from: int, year_to: int, collection: str = "georgeblood", log=print) -> int:
    """Lists every item in *collection* dated year_from..year_to and records the new
    ones as ImportedRecording rows. Returns how many were new."""
    from library.models import ImportedRecording

    new = 0
    for year in range(year_from, year_to + 1):
        cursor = None
        seen = 0
        while True:
            params = {
                "q": f"collection:{collection} AND year:{year} AND mediatype:audio",
                "fields": "identifier,title,creator,date",
                "count": "10000",
            }
            if cursor:
                params["cursor"] = cursor
            data = json.loads(_get(SCRAPE_URL + "?" + urllib.parse.urlencode(params)))
            items = data.get("items", [])
            existing = set(
                ImportedRecording.objects.filter(
                    source=SOURCE, source_id__in=[i["identifier"] for i in items]
                ).values_list("source_id", flat=True)
            )
            rows = []
            for item in items:
                if item["identifier"] in existing:
                    continue
                creators = item.get("creator") or []
                if isinstance(creators, str):
                    creators = [creators]
                rows.append(ImportedRecording(
                    source=SOURCE,
                    source_id=item["identifier"],
                    source_url=DETAILS_URL.format(id=item["identifier"]),
                    title=(item.get("title") or "")[:500],
                    performers=creators[:1],
                    date=str(item.get("date") or year)[:10],
                    year=year,
                    extra={"collection": collection},
                ))
            ImportedRecording.objects.bulk_create(rows, ignore_conflicts=True)
            new += len(rows)
            seen += len(items)
            cursor = data.get("cursor")
            if not cursor or not items:
                break
        log(f"{collection} {year}: {seen} items, {new} new so far")
    return new


def _as_list(value) -> list[str]:
    if value is None:
        return []
    if isinstance(value, list):
        return [str(v).strip() for v in value if str(v).strip()]
    return [str(value).strip()] if str(value).strip() else []


def _parse_people(description: str, label: str) -> list[str]:
    match = re.search(rf"{label}:\s*(.+)", description)
    if not match:
        return []
    return [p.strip() for p in match.group(1).split(";") if p.strip()]


def _pick_audio(files: list[dict], identifier: str) -> dict | None:
    """The item's main transfer. George Blood items sometimes carry extra transfers
    made with other styli; the main one has the shortest name."""
    mp3s = [f for f in files if f.get("format") == "VBR MP3"]
    if not mp3s:
        mp3s = [f for f in files if f["name"].lower().endswith(".mp3")]
    if not mp3s:
        mp3s = [f for f in files if f.get("format") in ("Flac", "24bit Flac", "Ogg Vorbis")]
    if not mp3s:
        return None
    return min(mp3s, key=lambda f: len(f["name"]))


def _pick_label_image(files: list[dict], identifier: str) -> dict | None:
    """The photo of the disc label: the item's own JPEG (derived from the TIFF scan)."""
    by_name = {f["name"]: f for f in files}
    for name in (f"{identifier}.jpg", f"{identifier}_itemimage.jpg"):
        if name in by_name:
            return by_name[name]
    jpgs = [f for f in files if f.get("format") == "JPEG"]
    return jpgs[0] if jpgs else None


def apply_metadata(rec, metadata: dict, files: list[dict]) -> None:
    """Fills *rec* from the item's full metadata."""
    description = common.strip_html(str(metadata.get("description") or ""))
    notes = common.strip_html(str(metadata.get("notes") or ""))

    performers = _parse_people(description, "Performer") or _as_list(metadata.get("creator"))[:1]
    writers = _parse_people(description, "Writer")

    matrix = ""
    for ext_id in _as_list(metadata.get("external-identifier")):
        if ext_id.startswith("urn:matrix_no:"):
            matrix = ext_id[len("urn:matrix_no:"):]
            break

    date = str(metadata.get("date") or "").strip()[:10]
    year_match = re.match(r"(\d{4})", date)
    year = int(year_match.group(1)) if year_match else None

    # The description's second paragraph is the label's own wording ("Fox Trot with
    # Vocal Chorus"), which is the best genre evidence there is.
    # Boilerplate about the transfer itself says nothing about the music.
    boilerplate = ("Performer:", "Writer:", "Digitized at", "The preferred version", "Matrix number:",
                   "Catalog number:", "Technical Notes:")
    style = "\n".join(line for line in description.splitlines()
                      if line.strip() and not line.strip().startswith(boilerplate))

    rec.title = common.fix_caps(str(metadata.get("title") or rec.title).strip())[:500]
    rec.performers = [common.fix_caps(p) for p in performers]
    rec.writers = [common.fix_caps(w) for w in writers]
    labels = _as_list(metadata.get("publisher"))
    rec.label = common.fix_caps(labels[0] if labels else "")[:200]
    catalog = _as_list(metadata.get("publisher-catalog-number"))
    rec.catalog_number = (catalog[0] if catalog else "")[:100]
    rec.matrix_number = matrix[:100]
    rec.date = date
    rec.year = year
    # Not the item's subject/genre fields: they're often wrong ("Film", "LP").
    rec.genre = common.classify_genre(style, rec.title)
    rec.description = style.strip()[:2000]
    rec.dedupe_key = common.dedupe_key(rec.label, rec.matrix_number, rec.title, rec.performers, year)
    audio = _pick_audio(files, rec.source_id)
    image = _pick_label_image(files, rec.source_id)
    rec.extra = {
        **(rec.extra or {}),
        "collections": _as_list(metadata.get("collection")),
        "condition": str(metadata.get("condition") or ""),
        "notes": notes[:1000],
        "audio_file": audio["name"] if audio else "",
        "label_image": image["name"] if image else "",
    }


def fetch(rec, log=print) -> None:
    """Downloads, re-encodes, tags and adds one discovered recording to the library.
    Sets rec.status to imported / duplicate / skipped / failed."""
    from library.models import ImportedRecording

    meta = json.loads(_get(METADATA_URL.format(id=urllib.parse.quote(rec.source_id))))
    if not meta or "metadata" not in meta:
        rec.status = ImportedRecording.STATUS_SKIPPED
        rec.error = "The Internet Archive has no metadata for this item (removed or dark)"
        rec.save()
        return
    if meta.get("is_dark") or meta["metadata"].get("access-restricted-item"):
        rec.status = ImportedRecording.STATUS_SKIPPED
        rec.error = "Item is dark or access-restricted"
        rec.save()
        return

    files = meta.get("files", [])
    apply_metadata(rec, meta["metadata"], files)

    if rec.year is None or not (1920 <= rec.year <= 1929):
        rec.status = ImportedRecording.STATUS_SKIPPED
        rec.error = f"Dated {rec.date or 'nothing'}, outside the 1920s"
        rec.save()
        return

    original = (
        ImportedRecording.objects.filter(dedupe_key=rec.dedupe_key, status=ImportedRecording.STATUS_IMPORTED)
        .exclude(pk=rec.pk).first()
    )
    if original:
        rec.status = ImportedRecording.STATUS_DUPLICATE
        rec.duplicate_of = original
        rec.save()
        return

    audio_name = rec.extra.get("audio_file")
    if not audio_name:
        rec.status = ImportedRecording.STATUS_SKIPPED
        rec.error = "No audio file in the item"
        rec.save()
        return

    dest_dir = common.recording_dir(rec)
    dest = dest_dir / (common.safe_name(rec.title) + "." + common.AUDIO_EXT)
    with tempfile.TemporaryDirectory() as tmp:
        src = Path(tmp) / ("source" + Path(audio_name).suffix.lower())
        src.write_bytes(_get(DOWNLOAD_URL.format(id=rec.source_id, name=urllib.parse.quote(audio_name)), timeout=300))
        common.transcode(src, dest)

    embedded = None
    image_name = rec.extra.get("label_image")
    if image_name:
        try:
            cover, embedded = common.prepare_cover(
                _get(DOWNLOAD_URL.format(id=rec.source_id, name=urllib.parse.quote(image_name)), timeout=120)
            )
            (dest_dir / "cover.jpg").write_bytes(cover)
        except Exception as e:  # a missing label photo doesn't stop the import
            log(f"  label image failed for {rec.source_id}: {e}")
            rec.extra["label_image_error"] = str(e)[:300]

    common.write_tags(dest, rec, embedded)
    common.add_to_library(rec, dest)
