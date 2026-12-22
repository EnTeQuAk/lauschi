"""Regression tests for SpotifyProvider.artist_albums group filtering.

The endpoint's filter parameter is ``include_groups``; the provider
previously sent ``album_type`` which Spotify silently ignores, so
``appears_on`` albums (other artists' releases the artist features on)
flooded every discography — 31% of all cached albums were appears_on,
and several music-series curations included foreign compilation albums.
See https://developer.spotify.com/documentation/web-api/reference/get-an-artists-albums
"""

from unittest.mock import MagicMock

import pytest
import requests

from lauschi_catalog.providers.spotify import SpotifyProvider


@pytest.fixture
def provider(monkeypatch):
    monkeypatch.setenv("SPOTIFY_CLIENT_ID", "test-id")
    monkeypatch.setenv("SPOTIFY_CLIENT_SECRET", "test-secret")
    monkeypatch.setattr(SpotifyProvider, "_fetch_token", lambda self: "test-token")
    return SpotifyProvider(use_cache=False)


def _album_item(album_id: str, name: str, group: str) -> dict:
    return {
        "id": album_id,
        "name": name,
        "album_group": group,
        "album_type": "album" if group != "appears_on" else "compilation",
        "release_date": "2024-01-01",
        "total_tracks": 12,
        "images": [],
    }


def _make_response(json_data: dict):
    r = MagicMock(spec=requests.Response)
    r.status_code = 200
    r.headers = {}
    r.json = MagicMock(return_value=json_data)
    r.raise_for_status = MagicMock(return_value=None)
    return r


def test_each_group_is_asked_for_on_its_own(provider, monkeypatch):
    """Asked for all groups at once, Spotify leaves out compilations of some
    artists (24 of Rolf Zuckowski's). The filter param is include_groups;
    album_type is only a response field and gets silently ignored."""
    by_group = {
        "album": [_album_item("a", "Album", "album")],
        "single": [_album_item("s", "Single", "single")],
        "compilation": [_album_item("c", "Sammlung", "compilation")],
    }

    def fake_get(url, *, headers=None, params=None, timeout=None):
        assert "album_type" not in params
        items = by_group.get(params["include_groups"], by_group["album"])
        return _make_response({"items": items, "next": None})

    monkeypatch.setattr(requests, "get", fake_get)
    assert [a.id for a in provider.artist_albums("artist123")] == ["a", "s", "c"]


def test_every_page_of_a_group_is_read(provider, monkeypatch):
    def fake_get(url, *, headers=None, params=None, timeout=None):
        if url == "https://api.spotify.com/v1/page2":
            return _make_response(
                {"items": [_album_item("c2", "Zwei", "compilation")], "next": None}
            )
        if params["include_groups"] != "compilation":
            return _make_response({"items": [], "next": None})
        first = [_album_item("c1", "Eins", "compilation")]
        return _make_response(
            {"items": first, "next": "https://api.spotify.com/v1/page2"}
        )

    monkeypatch.setattr(requests, "get", fake_get)
    assert [a.id for a in provider.artist_albums("artist123")] == ["c1", "c2"]


def test_an_album_two_groups_list_comes_once(provider, monkeypatch):
    def fake_get(url, *, headers=None, params=None, timeout=None):
        return _make_response(
            {"items": [_album_item("a", "Album", "album")], "next": None}
        )

    monkeypatch.setattr(requests, "get", fake_get)
    assert [a.id for a in provider.artist_albums("artist123")] == ["a"]


def test_filters_appears_on_items(provider, monkeypatch):
    """Safety net for stale cache entries fetched before the param fix:
    appears_on items are dropped even if present in the response."""
    items = [
        _album_item("own1", "Folge 1: Eigenes Album", "album"),
        _album_item("foreign1", "Kinderlieder Fasching 2026", "appears_on"),
        _album_item("own2", "Eigene Single", "single"),
    ]

    def fake_get(url, *, headers=None, params=None, timeout=None):
        return _make_response({"items": items, "next": None})

    monkeypatch.setattr(requests, "get", fake_get)
    albums = provider.artist_albums("artist123")

    assert [a.id for a in albums] == ["own1", "own2"]
