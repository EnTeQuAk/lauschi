"""Spotify provider with disk caching."""

import logging
import os
import sys
import time

import requests

from lauschi_catalog.catalog.paths import cache_dir
from lauschi_catalog.providers._retry import describe_wait, parse_retry_after
from lauschi_catalog.providers.base import (
    _NOT_FOUND,
    Album,
    Artist,
    CachedHttpProvider,
    Track,
    _is_not_found,
)

log = logging.getLogger(__name__)

CACHE_DIR = cache_dir("spotify")


def _album_type(raw: dict) -> str:
    """The release type, with EPs named as such.

    The API knows only album, single and compilation and returns EPs as
    singles. Spotify's own release types make a single one to three
    tracks, so a "single" of four or more is the EP it is.
    """
    kind = raw.get("album_type", "")
    if kind == "single" and raw.get("total_tracks", 0) >= 4:
        return "ep"
    return kind


def _artists(raw: dict) -> str:
    return ", ".join(a["name"] for a in raw.get("artists") or [] if a.get("name"))


def _barcode(raw: dict) -> str:
    """The UPC, or the EAN where a record has no UPC. Only full album
    records carry them."""
    ids = raw.get("external_ids") or {}
    return ids.get("upc") or ids.get("ean") or ""


def _pick_image(images: list[dict]) -> str:
    """Pick a ~300px image URL from Spotify's images array (sorted largest-first)."""
    if not images:
        return ""
    for img in images:
        if img.get("width", 0) <= 300:
            return img.get("url", "")
    return images[-1].get("url", "")


class SpotifyProvider(CachedHttpProvider):
    """Spotify Web API with transparent disk caching and auto token refresh."""

    request_timeout = 20.0  # the API reliably answers within that
    batch_size = 20  # API maximum for /albums?ids=
    row_cache_prefix = "spotify:albums:"
    detail_cache_prefix = "album:"

    def __init__(self, *, use_cache: bool = True) -> None:
        self._cid = os.environ.get("SPOTIFY_CLIENT_ID", "")
        self._csec = os.environ.get("SPOTIFY_CLIENT_SECRET", "")
        if not self._cid or not self._csec:
            print(
                "SPOTIFY_CLIENT_ID / SPOTIFY_CLIENT_SECRET not set.",
                file=sys.stderr,
            )
            sys.exit(1)
        super().__init__(cache_dir=CACHE_DIR, use_cache=use_cache)

    def _fetch_token(self) -> str:
        """Get a fresh client credentials token.

        Retries on transient infrastructure failures so a brief
        Spotify hiccup doesn't crash the entire provider on
        construction. Two failure modes seen in a 26-entry catalog
        loop:
          - 503 Service Unavailable from accounts.spotify.com
          - ReadTimeout against the same endpoint

        Both were transient, but the original 3-attempt budget
        (1+2+4 = 7s) wasn't enough for a sustained wobble: two
        entries in a later 18-entry retry loop still died on 503.
        Bumped to 5 attempts with doubled base sleep
        (2+4+8+16+32 = 62s), which covers an outage of about a
        minute before giving up.

        Retries: ConnectionError, Timeout, HTTP 429, HTTP 5xx.
        Does NOT retry: 400/401/403 — those are bad-credentials
        errors that won't fix themselves.
        """
        max_attempts = 5
        r = None
        for attempt in range(max_attempts):
            try:
                r = requests.post(
                    "https://accounts.spotify.com/api/token",
                    data={
                        "grant_type": "client_credentials",
                        "client_id": self._cid,
                        "client_secret": self._csec,
                    },
                    timeout=10,
                )
            except requests.ConnectionError, requests.Timeout:
                if attempt == max_attempts - 1:
                    raise
                time.sleep(2 * 2**attempt)
                continue

            if r.status_code == 429 and attempt < max_attempts - 1:
                wait = parse_retry_after(r.headers.get("Retry-After"))
                log.warning(
                    "429 for the Spotify token (attempt %d/%d, waiting %s)",
                    attempt + 1,
                    max_attempts,
                    describe_wait(wait),
                )
                time.sleep(wait)
                continue
            if 500 <= r.status_code < 600 and attempt < max_attempts - 1:
                time.sleep(2 * 2**attempt)
                continue

            r.raise_for_status()
            return r.json()["access_token"]
        # All attempts saw a retryable response; surface the last
        # one as a real error so the caller knows what failed.
        r.raise_for_status()
        return ""  # unreachable

    @property
    def name(self) -> str:
        return "spotify"

    def _api_url(self, url: str) -> str:
        return url if url.startswith("http") else f"https://api.spotify.com/v1/{url}"

    def _get(self, url: str, **params) -> dict:
        return self._request(self._api_url(url), params=params or None)

    def artist_details(self, artist_id: str) -> Artist | None:
        try:
            a = self._get(f"artists/{artist_id}")
        except requests.HTTPError as e:
            if e.response is not None and e.response.status_code == 404:
                return None
            raise
        return Artist(
            id=a["id"],
            name=a["name"],
            provider="spotify",
            genres=a.get("genres", []),
            followers=a.get("followers", {}).get("total", 0)
            if isinstance(a.get("followers"), dict)
            else a.get("followers", 0),
            image_url=_pick_image(a.get("images", [])),
        )

    def search_artists(self, query: str, limit: int = 8) -> list[Artist]:
        def fetch():
            data = self._get("search", q=query, type="artist", market="DE", limit=limit)
            return data.get("artists", {}).get("items", [])

        raw = self._cached(f"search_artists:{query.lower()}:{limit}", fetch)
        return [
            Artist(
                id=a["id"],
                name=a["name"],
                provider="spotify",
                genres=a.get("genres", []),
                followers=a.get("followers", {}).get("total", 0)
                if isinstance(a.get("followers"), dict)
                else a.get("followers", 0),
                image_url=_pick_image(a.get("images", [])),
            )
            for a in raw
        ]

    def artist_albums(self, artist_id: str) -> list[Album]:
        def fetch():
            # The filter param is include_groups; album_type is only a
            # response field and gets silently ignored as a query param,
            # which floods the result with appears_on albums (other
            # artists' releases this artist features on).
            # Each group gets its own request, since Spotify leaves
            # compilations out for some artists when it is asked for
            # all groups at once.
            found: dict[str, dict] = {}
            for group in ("album", "single", "compilation"):
                # Pagination URLs from ``data["next"]`` already encode the
                # query params, so only the first page passes them.
                data = self._get(
                    f"artists/{artist_id}/albums",
                    market="DE",
                    limit=50,
                    include_groups=group,
                )
                while True:
                    for album in data.get("items", []):
                        found.setdefault(album["id"], album)
                    if not data.get("next"):
                        break
                    time.sleep(0.1)
                    data = self._get(data["next"])
            return list(found.values())

        raw = self._cached(f"artist_albums_by_group:{artist_id}", fetch)
        return [
            Album(
                id=a["id"],
                name=a["name"],
                provider="spotify",
                release_date=a.get("release_date", ""),
                total_tracks=a.get("total_tracks", 0),
                artists=_artists(a),
                album_type=_album_type(a),
                image_url=_pick_image(a.get("images", [])),
            )
            for a in raw
            # Safety net for cache entries fetched before the
            # include_groups fix: drop appears_on items here too.
            if a.get("album_group") != "appears_on"
        ]

    def album_details(self, album_id: str) -> Album | None:
        def fetch():
            time.sleep(0.1)
            try:
                return self._complete_details(
                    self._get(f"albums/{album_id}", market="DE")
                )
            except requests.HTTPError as e:
                status = e.response.status_code if e.response is not None else None
                if status == 404:
                    return _NOT_FOUND
                raise

        data = self._cached(f"{self.detail_cache_prefix}{album_id}", fetch)
        if data is None or _is_not_found(data) or "error" in data:
            return None

        return self._album_from_details(self._cache_details(album_id, data))

    def _complete_details(self, raw: dict) -> dict:
        """The album entry with every track. The album endpoints embed the
        first 50 and link the rest, and a reading can have well over 50:
        without them the running time comes out too short."""
        tracks = raw.get("tracks") or {}
        url = tracks.get("next")
        if not url:
            return raw
        items = list(tracks.get("items", []))
        while url:
            time.sleep(0.1)
            page = self._get(url)
            items.extend(page.get("items", []))
            url = page.get("next")
        return {**raw, "tracks": {**tracks, "items": items, "next": None}}

    def _album_from_details(self, data: dict) -> Album:
        """Full album entry with track list (album_details response)."""
        return Album(
            id=data["id"],
            name=data["name"],
            provider="spotify",
            release_date=data.get("release_date", ""),
            total_tracks=data.get("total_tracks", 0),
            artists=_artists(data),
            label=data.get("label", ""),
            album_type=_album_type(data),
            image_url=_pick_image(data.get("images", [])),
            barcode=_barcode(data),
            tracks=[
                Track(name=t["name"], duration_ms=t.get("duration_ms", 0))
                for t in data.get("tracks", {}).get("items", [])
            ],
        )

    def album_rows(self, data: dict) -> list[dict]:
        return [raw for raw in (data or {}).get("albums") or [] if raw]

    def raw_to_album(self, raw: dict) -> Album:
        return Album(
            id=raw["id"],
            name=raw["name"],
            provider="spotify",
            release_date=raw.get("release_date", ""),
            total_tracks=raw.get("total_tracks", 0),
            artists=_artists(raw),
            label=raw.get("label", ""),
            album_type=_album_type(raw),
            image_url=_pick_image(raw.get("images", [])),
            barcode=_barcode(raw),
        )

    def _album_chunk_url(self, ids: list[str]) -> str:
        return "https://api.spotify.com/v1/albums"

    def _album_chunk_params(self, ids: list[str]) -> dict:
        return {"ids": ",".join(ids), "market": "DE"}

    def search_albums(self, query: str, limit: int = 10) -> list[Album]:
        def fetch():
            data = self._get("search", q=query, type="album", market="DE", limit=limit)
            return data.get("albums", {}).get("items", [])

        raw = self._cached(f"search_albums:{query.lower()}:{limit}", fetch)
        return [
            Album(
                id=a["id"],
                name=a["name"],
                provider="spotify",
                total_tracks=a.get("total_tracks", 0),
                artists=_artists(a),
                image_url=_pick_image(a.get("images", [])),
            )
            for a in raw
        ]

    def albums_by_barcode(self, barcode: str) -> list[Album]:
        def fetch():
            data = self._get(
                "search", q=f"upc:{barcode}", type="album", market="DE", limit=5
            )
            return data.get("albums", {}).get("items", [])

        return [
            Album(
                id=a["id"],
                name=a["name"],
                provider="spotify",
                release_date=a.get("release_date", ""),
                total_tracks=a.get("total_tracks", 0),
                artists=_artists(a),
                album_type=_album_type(a),
                image_url=_pick_image(a.get("images", [])),
            )
            for a in self._cached(f"albums_by_barcode:{barcode}", fetch)
        ]
