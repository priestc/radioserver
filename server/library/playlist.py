from __future__ import annotations

import random
from collections import deque

from library.models import GenreGroup, PlaylistItem, PlaylistSettings, Track


def _passes(
    track,
    recent_artists,
    recent_genres,
    recent_decades,
    get_genre_group,
    get_decade,
    relaxation,
):
    """Check skip rules with progressive relaxation.

    relaxation 0: all rules
    relaxation 1: drop decade rule
    relaxation 2: drop decade + genre rules
    relaxation 3: drop all rules
    """
    if relaxation < 3:
        track_artist_ids = track._artist_ids
        if any(track_artist_ids & s for s in recent_artists):
            return False
    if relaxation < 2:
        group = get_genre_group(track)
        if group is not None and group in recent_genres:
            return False
    if relaxation < 1:
        decade = get_decade(track)
        if decade is not None and decade in recent_decades:
            return False
    return True


def generate_playlist(target_seconds: float, channel=None, listener=None) -> tuple[int, float]:
    """Generate playlist items to fill *target_seconds* of audio.

    Returns (items_created, total_duration_seconds).
    If *channel* is given, only tracks matching its filters are used.
    *listener* is the anonymous public-mode listener whose queue this is (None for
    the server owner). On a public server only public-domain years are picked.
    """
    from library.public import is_public, public_track_filter

    settings, _ = PlaylistSettings.objects.get_or_create(pk=1)

    qs = Track.objects.filter(exclude_from_playlist=False).exclude(duration__isnull=True)
    if is_public():
        qs = public_track_filter(qs)

    if channel is not None:
        if channel.year_min is not None:
            qs = qs.filter(year__gte=channel.year_min)
        if channel.year_max is not None:
            qs = qs.filter(year__lte=channel.year_max)
        if channel.genre_group is not None:
            qs = qs.filter(genre__in=channel.genre_group.genre_list())
        if channel.genre:
            qs = qs.filter(genre__iexact=channel.genre)
        if channel.artist is not None:
            qs = qs.filter(artists=channel.artist)

    # Exclude tracks already in the unplayed queue for this channel
    mine = PlaylistItem.objects.filter(listener=listener)
    already_queued = mine.filter(
        played_at__isnull=True, channel=channel
    ).values_list("track_id", flat=True)
    qs = qs.exclude(id__in=already_queued)

    # Exclude tracks played recently for this channel (within 30 days)
    from django.utils import timezone
    from datetime import timedelta
    recently_played = mine.filter(
        channel=channel,
        played_at__gte=timezone.now() - timedelta(days=30),
    ).values_list("track_id", flat=True)
    qs = qs.exclude(id__in=recently_played)

    tracks = list(qs.select_related("album").prefetch_related("artists"))
    if not tracks:
        return 0, 0.0

    # Cache artist IDs on each track to avoid repeated queries
    for t in tracks:
        t._artist_ids = set(a.id for a in t.artists.all())

    # Build genre -> genre-group lookup
    genre_to_group: dict[str, str] = {}
    for gg in GenreGroup.objects.all():
        for genre in gg.genre_list():
            genre_to_group[genre] = gg.name

    def get_decade(track):
        year = track.year or (track.album.year if track.album else None)
        return (year // 10 * 10) if year else None

    def get_genre_group(track):
        return genre_to_group.get(track.genre)

    recent_artists: deque[set[int]] = deque(maxlen=settings.artist_skip)
    recent_genres: deque[str | None] = deque(maxlen=settings.genre_skip)
    recent_decades: deque[int | None] = deque(maxlen=settings.decade_skip)

    # Seed the skip windows from the tail of this channel's existing queue, so the
    # rules carry across batches instead of resetting at every top-up (which let the
    # first pick of a batch repeat the artist that ended the previous one).
    tail_size = max(settings.artist_skip, settings.genre_skip, settings.decade_skip)
    if tail_size > 0:
        tail = list(
            mine.filter(channel=channel, station__isnull=True)
            .select_related("track__album")
            .prefetch_related("track__artists")
            .order_by("-id")[:tail_size]
        )
        for item in reversed(tail):
            recent_artists.append(set(a.id for a in item.track.artists.all()))
            recent_genres.append(get_genre_group(item.track))
            recent_decades.append(get_decade(item.track))

    total_duration = 0.0
    items_created = 0

    while total_duration < target_seconds:
        candidates = None
        for relaxation in range(4):
            candidates = [t for t in tracks if _passes(
                t, recent_artists, recent_genres, recent_decades,
                get_genre_group, get_decade, relaxation,
            )]
            if candidates:
                break

        if not candidates:
            break

        pick = random.choice(candidates)
        PlaylistItem.objects.create(track=pick, channel=channel, listener=listener)
        items_created += 1
        total_duration += pick.duration

        recent_artists.append(pick._artist_ids)
        recent_genres.append(get_genre_group(pick))
        recent_decades.append(get_decade(pick))

    return items_created, total_duration
