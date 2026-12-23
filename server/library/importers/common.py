"""Shared steps of the 1920s importer: genre, dedupe, re-encoding, tagging, and
turning a downloaded recording into a Track."""
from __future__ import annotations

import html
import io
import re
import shutil
import subprocess
import unicodedata
from pathlib import Path

from django.conf import settings

USER_AGENT = "radioserver-importer/1.0 (+https://github.com/priestc/radioserver)"

# Re-encode everything to this: 78s are mono, and 96 kbps AAC is transparent for
# them at about a third of the size of the sources' VBR MP3s.
AUDIO_EXT = "m4a"
AAC_BITRATE = "96k"

COVER_MAX = 1200
EMBEDDED_COVER_MAX = 600


def import_root() -> Path:
    return Path(settings.MUSIC_LIBRARY_PATH) / "1920s-import"


def strip_html(text: str) -> str:
    text = re.sub(r"<br\s*/?>|</p>", "\n", text or "", flags=re.I)
    text = re.sub(r"<[^>]+>", "", text)
    return html.unescape(text).strip()


def normalize(text: str) -> str:
    text = unicodedata.normalize("NFKD", text or "").encode("ascii", "ignore").decode()
    text = re.sub(r"\b(the|and|his|her|their|orchestra|orch|band)\b", " ", text.lower())
    return re.sub(r"[^a-z0-9]+", "", text)


def safe_name(text: str, limit: int = 80) -> str:
    text = re.sub(r'[\\/:*?"<>|\x00-\x1f]+', " ", text or "").strip(" .")
    return re.sub(r"\s+", " ", text)[:limit] or "Untitled"


_SMALL_WORDS = {"a", "an", "and", "as", "at", "but", "by", "for", "from", "in", "into", "of",
                "on", "or", "the", "to", "with", "de", "la", "le", "les", "du", "del", "von", "van"}
_ROMAN = re.compile(r"^(?=[MDCLXVI]+$)M{0,3}(CM|CD|D?C{0,3})(XC|XL|L?X{0,3})(IX|IV|V?I{0,3})$")


def fix_caps(text: str) -> str:
    """Catalogers sometimes typed whole titles and names in capitals. Turn those into
    title case; text that already has lowercase letters is left alone."""
    letters = [c for c in text or "" if c.isalpha()]
    if not letters or any(c.islower() for c in letters):
        return text
    words = re.split(r"(\s+|-|/|\()", text.lower())
    out = []
    first = True
    for w in words:
        if not w or w.isspace() or w in "-/(":
            out.append(w)
            continue
        if _ROMAN.match(w.upper()) and len(w) > 1 and w not in {"mix", "dim", "liv", "mid"}:
            out.append(w.upper())
        elif not first and w in _SMALL_WORDS:
            out.append(w)
        else:
            # Capitalize after apostrophes only for O'/D'/Mc-style names.
            w = w[:1].upper() + w[1:]
            w = re.sub(r"^(O'|D'|Mc)(\w)", lambda m: m.group(1) + m.group(2).upper(), w)
            w = re.sub(r"(\.)(\w)", lambda m: m.group(1) + m.group(2).upper(), w)  # initials: J.R.
            out.append(w)
        first = False
    return "".join(out)


# Checked in order; the first match wins. Spoken word is kept in the library but
# left out of the radio queue (exclude_from_playlist).
_GENRE_RULES = [
    ("Spoken Word", r"\b(monologu?e?|recitation|speech|address|talking|vaudeville sketch|scene|comic dialogu?e?|lecture|sermon|reading)\b"),
    ("Blues", r"\bblues\b"),
    ("Jazz", r"\b(jazz|stomp|hot dance|rag(time)?|cakewalk)\b"),
    ("Hawaiian", r"\b(hawaiian|steel guitar|ukulele)\b"),
    ("Old-Time", r"\b(old time|old-time|fiddl|hillbilly|mountain|cowboy|square dance|breakdown)\b"),
    ("Sacred", r"\b(sacred|hymn|spiritual|gospel|religious|church|choir)\b"),
    ("Classical", r"\b(opera|operatic|aria|symphony|symphonic|philharmonic|concerto|sonata|string quartet|piano solo|pianoforte|violin|violoncello|cello|organ solo|harp solo|overture|nocturne|etude|prelude|mazurka|polonaise|op\. ?\d+)\b"),
    ("Latin", r"\b(tango|rumba|danzon|bolero|paso doble|habanera)\b"),
    ("Dance Band", r"\b(fox ?trot|one[- ]step|two[- ]step|shimmy|charleston|waltz|dance|black bottom|blues fox)\b"),
    ("Band", r"\b(march|military band|concert band|brass band)\b"),
    ("Vocal", r"\b(vocal|song|baritone|tenor|soprano|quartet|duet|with orchestra)\b"),
]


def classify_genre(*texts: str) -> str:
    haystack = " ".join(t for t in texts if t).lower()
    for genre, pattern in _GENRE_RULES:
        if re.search(pattern, haystack):
            return genre
    return "Popular"


def dedupe_key(label: str, matrix: str, title: str, performers: list[str], year: int | None) -> str:
    """Same label and matrix (master + take) is the same performance on another copy
    of the disc. Without a matrix number, fall back to title + lead performer + year."""
    if label and matrix:
        return f"m:{normalize(label)}:{re.sub(r'[^A-Za-z0-9]+', '', matrix).upper()}"
    lead = performers[0] if performers else ""
    return f"t:{normalize(title)}:{normalize(lead)}:{year or ''}"


def transcode(src: Path, dest: Path) -> None:
    if not shutil.which("ffmpeg"):
        raise RuntimeError("ffmpeg isn't installed")
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_suffix(".tmp." + AUDIO_EXT)
    result = subprocess.run(
        ["ffmpeg", "-nostdin", "-v", "error", "-y", "-i", str(src), "-vn", "-ac", "1",
         "-c:a", "aac", "-b:a", AAC_BITRATE, "-movflags", "+faststart", str(tmp)],
        capture_output=True, text=True, timeout=600,
    )
    if result.returncode != 0:
        tmp.unlink(missing_ok=True)
        raise RuntimeError(f"ffmpeg failed: {result.stderr.strip()[:500]}")
    tmp.replace(dest)


def prepare_cover(image_bytes: bytes) -> tuple[bytes, bytes]:
    """Returns (cover.jpg bytes, smaller bytes to embed)."""
    from PIL import Image

    def render(max_size: int) -> bytes:
        img = Image.open(io.BytesIO(image_bytes)).convert("RGB")
        img.thumbnail((max_size, max_size))
        out = io.BytesIO()
        img.save(out, "JPEG", quality=88)
        return out.getvalue()

    return render(COVER_MAX), render(EMBEDDED_COVER_MAX)


def album_title(rec) -> str:
    disc = " ".join(p for p in (rec.label, rec.catalog_number) if p).strip()
    return disc or rec.title or "Untitled"


def write_tags(path: Path, rec, embedded_cover: bytes | None) -> None:
    from mutagen.mp4 import MP4, MP4Cover, MP4FreeForm

    audio = MP4(str(path))
    if audio.tags is None:
        audio.add_tags()
    tags = audio.tags
    tags["\xa9nam"] = [rec.title or "Untitled"]
    tags["\xa9ART"] = rec.performers or ["Unknown Artist"]
    tags["aART"] = [rec.performers[0] if rec.performers else "Unknown Artist"]
    tags["\xa9alb"] = [album_title(rec)]
    if rec.writers:
        tags["\xa9wrt"] = ["; ".join(rec.writers)]
    if rec.date:
        tags["\xa9day"] = [rec.date]
    tags["\xa9gen"] = [rec.genre or "Popular"]
    comment = rec.description.strip()
    tags["\xa9cmt"] = [(comment + "\n\n" if comment else "") + f"Source: {rec.source_url}"]
    freeform = {
        "LABEL": rec.label,
        "CATALOGNUMBER": rec.catalog_number,
        "MATRIX": rec.matrix_number,
        "SOURCE_URL": rec.source_url,
    }
    for key, value in freeform.items():
        if value:
            tags[f"----:com.apple.iTunes:{key}"] = [MP4FreeForm(value.encode("utf-8"))]
    if embedded_cover:
        tags["covr"] = [MP4Cover(embedded_cover, imageformat=MP4Cover.FORMAT_JPEG)]
    audio.save()


def recording_dir(rec) -> Path:
    label = safe_name(rec.label or "Unknown Label", 40)
    year = str(rec.year or "unknown")
    return import_root() / label / year / safe_name(f"{rec.source}-{rec.source_id}", 120)


def add_to_library(rec, audio_path: Path) -> None:
    """Make the tagged file a Track (the same way the library scanner would) and
    link it to *rec*."""
    from library.models import ImportedRecording, Track
    from library.scanner import _upsert_track
    from library.tags import read_tags

    tag_data = read_tags(audio_path)
    if tag_data is None:
        raise RuntimeError(f"Couldn't read back the tags of {audio_path}")
    album_artist = rec.performers[0] if rec.performers else "Unknown Artist"
    _upsert_track(tag_data, album_artist, source=rec.source_url)
    track = Track.objects.get(file_path=str(audio_path))
    if rec.genre == "Spoken Word" and not track.exclude_from_playlist:
        track.exclude_from_playlist = True
        track.save(update_fields=["exclude_from_playlist"])
    rec.track = track
    rec.status = ImportedRecording.STATUS_IMPORTED
    rec.error = ""
    rec.save()
