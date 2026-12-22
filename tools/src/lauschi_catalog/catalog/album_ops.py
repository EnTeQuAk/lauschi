"""Album-level curation operations."""

import json
from dataclasses import dataclass

from lauschi_catalog.catalog.curate_ops import album_provenance
from lauschi_catalog.catalog.episode_range import title_number
from lauschi_catalog.catalog.io import safe_write_json
from lauschi_catalog.catalog.loader import lookup_catalog_entry
from lauschi_catalog.catalog.paths import curation_path
from lauschi_catalog.providers import Album


@dataclass
class AlbumResult:
    ok: bool
    error: str | None = None


_SENTINEL = object()


def update_album(
    series_id: str,
    album_id: str,
    *,
    include: bool | None = None,
    exclude_reason: str | None = None,
    episode_num: int | str | None = _SENTINEL,
    title: str | None = _SENTINEL,
) -> AlbumResult:
    """Update fields on a single album in a curation JSON.

    Only provided fields are written. ``_SENTINEL`` default means
    "not provided" so we can distinguish None (clear the field)
    from absent. The album is then a person's decision, which a
    re-curate keeps and an audit leaves alone.
    """
    path = curation_path(series_id)
    if not path.exists():
        return AlbumResult(ok=False, error="curation not found")

    data = json.loads(path.read_text())
    for album in data.get("albums", []):
        if album.get("album_id") == album_id:
            if include is not None:
                album["include"] = include
                if include:
                    album.pop("exclude_reason", None)
                elif exclude_reason:
                    album["exclude_reason"] = exclude_reason
            elif exclude_reason is not None:
                album["exclude_reason"] = exclude_reason

            if episode_num is not _SENTINEL:
                album["episode_num"] = episode_num
                album.pop("number_from", None)

            if title is not _SENTINEL:
                album["title"] = title

            album.update(album_provenance("operator"))
            safe_write_json(path, data)
            return AlbumResult(ok=True)

    return AlbumResult(ok=False, error="album not found")


def include_unlisted_album(
    series_id: str, album: Album, note: str | None
) -> AlbumResult:
    """Include an album the curation does not hold, as a person's decision.

    Some albums no artist page lists (Benjamin Blümchen's Folge 39 on
    Apple Music), so curate never saw them. The album is numbered by the
    entry's own pattern, and its ``provider:album_id`` goes into
    ``unlisted_albums``, so the next curate looks it up and keeps it.
    """
    path = curation_path(series_id)
    if not path.exists():
        return AlbumResult(ok=False, error="curation not found")
    data = json.loads(path.read_text())
    for row in data.get("albums", []):
        if row.get("album_id") == album.id and row.get("provider") == album.provider:
            return AlbumResult(ok=False, error="the curation already holds it")

    entry = lookup_catalog_entry(series_id)
    pattern = entry.effective_pattern(album.provider) if entry else None
    record: dict[str, object] = {
        "album_id": album.id,
        "provider": album.provider,
        "title": album.name,
        "release_date": album.release_date,
        "barcode": album.barcode,
        "include": True,
        "episode_num": title_number(pattern, album.name),
        "confidence": "high",
    }
    if note is not None:
        record["notes"] = note
    record.update(album_provenance("operator"))
    data.setdefault("albums", []).append(record)
    ref = f"{album.provider}:{album.id}"
    unlisted = data.setdefault("unlisted_albums", [])
    if ref not in unlisted:
        unlisted.append(ref)
    safe_write_json(path, data)
    return AlbumResult(ok=True)
