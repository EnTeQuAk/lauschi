"""Regression tests for AppleMusicProvider.artist_albums.

The artist `albums` relationship includes albums where the artist is
only feature-credited: Simone Sommerland's page returned 728 albums of
which 600 were "… für [Name] (feat. Simone Sommerland)" releases by the
"Kinderlied für dich" brand family. The artist views full-albums,
singles, and compilation-albums return the artist's own releases, but
not all of them: Polly Pocket's Folge 27, 31 and 39 and the Schlümpfe's
two Kinofilm Hörspiele are only in the relationship. So the relationship
is read too, and an album from it counts when Apple credits the artist
on it and no view already lists an edition of the same title.
"""

from unittest.mock import MagicMock

import pytest
import requests

from lauschi_catalog.providers.apple_music import AppleMusicProvider


def _album_resource(
    album_id: str, name: str, artist: str, artist_ids: tuple[str, ...] = ()
) -> dict:
    resource: dict = {
        "id": album_id,
        "attributes": {
            "name": name,
            "artistName": artist,
            "releaseDate": "2020-01-01",
            "trackCount": 30,
        },
    }
    if artist_ids:
        resource["relationships"] = {
            "artists": {"data": [{"id": i, "type": "artists"} for i in artist_ids]}
        }
    return resource


def _http_404(url: str) -> requests.HTTPError:
    r = MagicMock(spec=requests.Response)
    r.status_code = 404
    return requests.HTTPError(f"404 Client Error: Not Found for url: {url}", response=r)


@pytest.fixture
def provider(monkeypatch):
    monkeypatch.setattr(AppleMusicProvider, "_generate_token", lambda *a: "tok")
    return AppleMusicProvider(use_cache=False)


def test_fetches_own_release_views_not_albums_relationship(provider, monkeypatch):
    def fake_request(self, url, *, params=None):
        if "/view/full-albums" in url:
            if "page2" in url:
                return {"data": [_album_resource("a3", "Album 3", "Trio")]}
            return {
                "data": [
                    _album_resource("a1", "Die 30 besten Kinderlieder", "Trio"),
                    _album_resource("a2", "Album 2", "Trio"),
                ],
                "next": "/v1/catalog/de/artists/x/view/full-albums?page2",
            }
        if "/view/singles" in url:
            return {"data": [_album_resource("s1", "Blinde Kuh - Single", "Trio")]}
        if "/view/compilation-albums" in url:
            return {
                "data": [_album_resource("c1", "Die 100 besten Winterlieder", "Trio")]
            }
        if "/view/live-albums" in url:
            raise _http_404(url)
        if url.endswith("/artists/397732566/albums"):
            return {"data": []}
        raise AssertionError(f"unexpected URL fetched: {url}")

    monkeypatch.setattr(AppleMusicProvider, "_request", fake_request)
    albums = provider.artist_albums("397732566")

    assert [a.id for a in albums] == ["a1", "a2", "a3", "s1", "c1"]
    assert albums[0].name == "Die 30 besten Kinderlieder"


def test_album_in_multiple_views_appears_once(provider, monkeypatch):
    shared = _album_resource("dup", "Die 30 besten Partylieder", "Trio")

    def fake_request(self, url, *, params=None):
        if "/view/full-albums" in url or "/view/compilation-albums" in url:
            return {"data": [shared]}
        return {"data": []}

    monkeypatch.setattr(AppleMusicProvider, "_request", fake_request)
    albums = provider.artist_albums("397732566")
    assert [a.id for a in albums] == ["dup"]


def test_missing_view_is_skipped(provider, monkeypatch):
    """Artists without live albums 404 on that view; other views still load."""

    def fake_request(self, url, *, params=None):
        if "/view/full-albums" in url:
            return {"data": [_album_resource("a1", "Album", "Trio")]}
        raise _http_404(url)

    monkeypatch.setattr(AppleMusicProvider, "_request", fake_request)
    albums = provider.artist_albums("397732566")
    assert [a.id for a in albums] == ["a1"]


def test_relationship_adds_own_albums_the_views_leave_out(provider, monkeypatch):
    def fake_request(self, url, *, params=None):
        if "/view/full-albums" in url:
            return {"data": [_album_resource("v1", "Folge 1: Im Park", "Polly Pocket")]}
        if "/view/" in url:
            return {"data": []}
        if url.endswith("/artists/420648529/albums"):
            assert params == {"limit": 100, "include": "artists"}
            return {
                "data": [
                    _album_resource(
                        "v1", "Folge 1: Im Park", "Polly Pocket", ("420648529",)
                    ),
                    _album_resource(
                        "r1", "Folge 39: Riesenbabys", "Polly Pocket", ("420648529",)
                    ),
                ],
                "next": "/v1/catalog/de/artists/420648529/albums?offset=2",
            }
        if url.endswith("/artists/420648529/albums?offset=2"):
            # Apple's next link drops the query, so the credits come only
            # when the request asks for them again.
            assert params == {"limit": 100, "include": "artists"}
            return {
                "data": [
                    _album_resource(
                        "r2",
                        "Folge 27: Die Königin von Halloween",
                        "Polly Pocket",
                        ("420648529", "1"),
                    )
                ]
            }
        raise AssertionError(f"unexpected URL fetched: {url}")

    monkeypatch.setattr(AppleMusicProvider, "_request", fake_request)
    albums = provider.artist_albums("420648529")
    assert [a.id for a in albums] == ["v1", "r1", "r2"]


def test_relationship_leaves_out_feature_credits(provider, monkeypatch):
    """A "feat." release credits another artist, not the page's."""

    def fake_request(self, url, *, params=None):
        if "/view/" in url:
            return {"data": []}
        return {
            "data": [
                _album_resource(
                    "f1",
                    "Kinderlied für Lina (feat. Simone Sommerland) - Single",
                    "Kinderlied für dich",
                    ("1416262410",),
                )
            ]
        }

    monkeypatch.setattr(AppleMusicProvider, "_request", fake_request)
    assert provider.artist_albums("397732566") == []


def test_relationship_leaves_out_another_edition_of_a_listed_title(
    provider, monkeypatch
):
    """The views list one edition per title, and the curation ships that one."""

    def fake_request(self, url, *, params=None):
        if "/view/full-albums" in url:
            return {
                "data": [_album_resource("v1", "Folge 10: Ein Geschenk", "Schlümpfe")]
            }
        if "/view/" in url:
            return {"data": []}
        return {
            "data": [
                _album_resource(
                    "e2", "Folge 10: Ein Geschenk", "Schlümpfe", ("264484536",)
                )
            ]
        }

    monkeypatch.setattr(AppleMusicProvider, "_request", fake_request)
    assert [a.id for a in provider.artist_albums("264484536")] == ["v1"]
