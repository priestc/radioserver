from __future__ import annotations

from datetime import timedelta

from django.core.management.base import BaseCommand
from django.utils import timezone

from library.models import Listener


class Command(BaseCommand):
    help = (
        "Public mode: delete anonymous listeners (and their queues and play history) "
        "that haven't synced in --days days. Run it daily from cron."
    )

    def add_arguments(self, parser):
        parser.add_argument("--days", type=int, default=120)
        parser.add_argument("--dry-run", action="store_true")

    def handle(self, *args, days, dry_run, **options):
        stale = Listener.objects.filter(last_seen_at__lt=timezone.now() - timedelta(days=days))
        count = stale.count()
        if dry_run:
            self.stdout.write(f"Would delete {count} listener(s) idle for over {days} days")
            return
        stale.delete()
        self.stdout.write(f"Deleted {count} listener(s) idle for over {days} days")
