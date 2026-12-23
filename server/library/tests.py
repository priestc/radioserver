from __future__ import annotations

import datetime
import json
import tempfile
from pathlib import Path

from django.test import TestCase, override_settings

from library.models import ApiKey, Channel, Listener, PlaylistItem, Track
from library.public import pd_cutoff_year


class PdCutoffTests(TestCase):
    def test_cutoff_rolls_on_new_year(self):
        self.assertEqual(pd_cutoff_year(datetime.date(2026, 12, 31)), 1925)
        self.assertEqual(pd_cutoff_year(datetime.date(2027, 1, 1)), 1926)
        self.assertEqual(pd_cutoff_year(datetime.date(2030, 1, 1)), 1929)


@override_settings(PUBLIC_MODE=True, PUBLIC_URL="")
class PublicModeTests(TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.channel = Channel.objects.create(name="Music of the 20's", year_min=1920, year_max=1929)
        cutoff = pd_cutoff_year()
        self.free = [self._track(f"Free {i}", cutoff - i % 5) for i in range(12)]
        self.not_yet = [self._track(f"Not yet {i}", cutoff + 1) for i in range(5)]
        self.undated = self._track("Undated", None)

    def tearDown(self):
        self.tmp.cleanup()

    def _track(self, title, year):
        path = Path(self.tmp.name) / f"{title}.mp3"
        path.write_bytes(b"\0" * 1000)
        return Track.objects.create(
            title=title, year=year, duration=600, file_path=str(path), file_size=1000
        )

    def _register(self):
        r = self.client.post("/library/api/listeners/")
        self.assertEqual(r.status_code, 201)
        return {"HTTP_AUTHORIZATION": "Bearer " + r.json()["token"]}

    def _sync(self, auth, **body):
        body.setdefault("channel_id", self.channel.id)
        body.setdefault("buffer_cache_mb", 1)
        return self.client.post(
            "/library/api/client_sync/", json.dumps(body), content_type="application/json", **auth
        )

    def test_server_info_is_open(self):
        info = self.client.get("/library/api/server_info/").json()
        self.assertTrue(info["public"])
        self.assertFalse(info["requires_api_key"])
        self.assertEqual(info["public_domain_through_year"], pd_cutoff_year())

    def test_listeners_get_separate_queues_of_public_domain_years_only(self):
        a, b = self._register(), self._register()
        items_a = self._sync(a).json()["download"]
        items_b = self._sync(b).json()["download"]
        self.assertTrue(items_a and items_b)
        for item in items_a + items_b:
            self.assertIsNotNone(item["year"])
            self.assertLessEqual(item["year"], pd_cutoff_year())
        ids_a = {i["id"] for i in items_a}
        self.assertFalse(ids_a & {i["id"] for i in items_b})
        self.assertFalse(
            PlaylistItem.objects.filter(track__in=self.not_yet + [self.undated]).exists()
        )

        # B can't download or mark A's items.
        item_id = items_a[0]["id"]
        self.assertEqual(self.client.get(f"/library/api/download_song/{item_id}/", **b).status_code, 404)
        self.assertEqual(self.client.get(f"/library/api/download_song/{item_id}/", **a).status_code, 200)
        self._sync(b, played=[{"id": item_id, "played_at": "2026-12-23T00:00:00Z"}])
        self.assertIsNone(PlaylistItem.objects.get(pk=item_id).played_at)

    def test_not_yet_public_domain_download_refused(self):
        a = self._register()
        listener = Listener.objects.get(token=a["HTTP_AUTHORIZATION"][7:])
        item = PlaylistItem.objects.create(track=self.not_yet[0], channel=self.channel, listener=listener)
        r = self.client.get(f"/library/api/download_song/{item.id}/", **a)
        self.assertEqual(r.status_code, 451)

    def test_other_endpoints_closed(self):
        a = self._register()
        for url in ("/library/browse/", "/library/api/browse/albums/",
                    f"/library/api/browse/stream/{self.not_yet[0].id}/",
                    f"/library/api/tracks/{self.not_yet[0].id}/download/"):
            self.assertEqual(self.client.get(url, **a).status_code, 404, url)
        self.assertEqual(self.client.get("/").status_code, 200)

    def test_bad_token_rejected(self):
        r = self._sync({"HTTP_AUTHORIZATION": "Bearer l_nope"})
        self.assertEqual(r.status_code, 401)


class PrivateModeTests(TestCase):
    def test_listener_registration_refused_and_owner_key_still_works(self):
        self.assertEqual(self.client.post("/library/api/listeners/").status_code, 403)
        key = ApiKey.objects.create().key
        r = self.client.get("/library/api/channels/", HTTP_AUTHORIZATION="Bearer " + key)
        self.assertEqual(r.status_code, 200)
        self.assertFalse(self.client.get("/library/api/server_info/").json()["public"])


class ImporterHelperTests(TestCase):
    def test_fix_caps(self):
        from library.importers.common import fix_caps

        self.assertEqual(fix_caps("A BUNCH OF KEYS"), "A Bunch of Keys")
        self.assertEqual(fix_caps("SYMPHONY NO. IX IN D MINOR"), "Symphony No. IX in D Minor")
        self.assertEqual(fix_caps("J.R. MCDONALD"), "J.R. McDonald")
        self.assertEqual(fix_caps("Already Mixed case"), "Already Mixed case")

    def test_classify_genre(self):
        from library.importers.common import classify_genre

        self.assertEqual(classify_genre("Fox Trot with Vocal Chorus"), "Dance Band")
        self.assertEqual(classify_genre("Piano Solo."), "Classical")
        self.assertEqual(classify_genre("Blues; Contralto with piano"), "Blues")
        self.assertEqual(classify_genre("Comic monologue"), "Spoken Word")
        self.assertEqual(classify_genre("Jewish Comic Wedding Scene; Orch. & Choir Acc."), "Spoken Word")

    def test_dedupe_key(self):
        from library.importers.common import dedupe_key

        self.assertEqual(
            dedupe_key("Victrola", "1137-B", "A Brown Bird Singing", ["John McCormack"], 1925),
            dedupe_key("Victrola", "1137B", "A BROWN BIRD SINGING", ["John McCormack"], 1925),
        )
        self.assertEqual(
            dedupe_key("", "", "A Bunch of Keys", ["Kentucky Favorites"], 1922),
            dedupe_key("", "", "A BUNCH OF KEYS", ["KENTUCKY FAVORITES"], 1922),
        )


class ServerLinkTests(TestCase):
    def test_link_carries_key_and_address(self):
        from django.test import RequestFactory

        from library.qr import server_link

        request = RequestFactory().get("/admin/", HTTP_HOST="192.168.1.50:9437")
        link = server_link("abc123", request)
        self.assertTrue(link.startswith("radioserver://add?"))
        self.assertIn("key=abc123", link)
        self.assertIn("local=http%3A%2F%2F192.168.1.50%3A9437", link)
