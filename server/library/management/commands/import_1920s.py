from __future__ import annotations

import traceback

from django.core.management.base import BaseCommand
from django.db.models import Count

from library.importers import internet_archive
from library.models import ImportedRecording
from library.public import pd_cutoff_year


class Command(BaseCommand):
    help = (
        "Build the public 1920s library. "
        "'discover' lists recordings at the source; 'fetch' downloads, re-encodes, tags "
        "and adds them as Tracks; 'status' summarizes progress. Recordings from years "
        "not yet public domain are imported too (so they're ready on January 1), but "
        "public mode never serves them early."
    )

    def add_arguments(self, parser):
        sub = parser.add_subparsers(dest="action", required=True)

        d = sub.add_parser("discover")
        d.add_argument("--from", dest="year_from", type=int, default=1920)
        d.add_argument("--to", dest="year_to", type=int, default=1929)
        d.add_argument("--collection", default="georgeblood",
                       help="Internet Archive collection (default georgeblood; others need reviewing first)")

        f = sub.add_parser("fetch")
        f.add_argument("--limit", type=int, default=0, help="Stop after this many (0 = all)")
        f.add_argument("--through-year", type=int, default=1929)
        f.add_argument("--retry-failed", action="store_true")

        sub.add_parser("status")

    def handle(self, *args, action, **options):
        getattr(self, f"_{action}")(**options)

    def _discover(self, year_from, year_to, collection, **_):
        new = internet_archive.discover(year_from, year_to, collection=collection, log=self.stdout.write)
        self.stdout.write(self.style.SUCCESS(f"Discovered {new} new recordings"))

    def _fetch(self, limit, through_year, retry_failed, **_):
        statuses = [ImportedRecording.STATUS_DISCOVERED]
        if retry_failed:
            statuses.append(ImportedRecording.STATUS_FAILED)
        # Oldest first, so the years that are already public domain fill in first.
        pending = ImportedRecording.objects.filter(
            source=internet_archive.SOURCE, status__in=statuses, year__lte=through_year
        ).order_by("year", "id")
        total = pending.count() if not limit else min(limit, pending.count())
        done = 0
        for rec in pending.iterator():
            if limit and done >= limit:
                break
            done += 1
            try:
                internet_archive.fetch(rec, log=self.stdout.write)
            except KeyboardInterrupt:
                raise
            except Exception as e:
                rec.status = ImportedRecording.STATUS_FAILED
                rec.error = f"{type(e).__name__}: {e}\n{traceback.format_exc(limit=3)}"[:4000]
                rec.save()
            line = f"[{done}/{total}] {rec.status:<10} {rec.year} {rec.title[:50]} — {', '.join(rec.performers)[:40]}"
            if rec.status == ImportedRecording.STATUS_FAILED:
                self.stderr.write(line + f"  ({rec.error.splitlines()[0]})")
            else:
                self.stdout.write(line)

    def _status(self, **_):
        cutoff = pd_cutoff_year()
        rows = (
            ImportedRecording.objects.values("year", "status").annotate(n=Count("id")).order_by("year", "status")
        )
        by_year: dict = {}
        for row in rows:
            by_year.setdefault(row["year"], {})[row["status"]] = row["n"]
        statuses = [s for s, _ in ImportedRecording.STATUS_CHOICES]
        self.stdout.write("year  " + "".join(f"{s:>12}" for s in statuses) + "   served?")
        for year, counts in by_year.items():
            served = "yes" if year is not None and year <= cutoff else f"from {year + 101}-01-01" if year else "no"
            self.stdout.write(f"{year or '?':<6}" + "".join(f"{counts.get(s, 0):>12}" for s in statuses) + f"   {served}")
