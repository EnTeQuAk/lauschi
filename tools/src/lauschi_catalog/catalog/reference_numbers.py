"""Episode numbers from the reference index, where a store names none.

The Conni readings are numbered books, and both stores list them by title
alone. Without a number the app sorts them by release date. The index
numbers them, so an album without a number takes the index's when its
title is exactly the index's title.

A number is shown to families as "Folge 7", so everything less certain
stays unnumbered: a title that two albums or two episodes share, a title
that names another number, a number the entry already ships, and a line
whose numbers are not the ones the entry counts by (Specials, or a
Hörbuch line next to the Hörspiele).
"""

import json
import re
from collections import Counter
from collections.abc import Iterable, Sequence

from lauschi_catalog.catalog.io import safe_write_json
from lauschi_catalog.catalog.models import CatalogEntry
from lauschi_catalog.catalog.paths import curation_path
from lauschi_catalog.catalog.reference_map import (
    FILLER_WORDS,
    brand_words,
    fold_word,
    same_story,
)
from lauschi_catalog.reference import ReferenceLine

#: (provider, album id)
AlbumKey = tuple[str, str]

_BRACKETS = re.compile(r"\(.*?\)|\[.*?\]")
_WORDS = re.compile(r"[a-zäöüß]+|\d+")
_OWN_NUMBER = re.compile(r"\b(?:folge|teil|band|nr\.?)\s*(\d+)", re.IGNORECASE)


def _title_key(title: str, brand: frozenset[str]) -> tuple[str, ...]:
    """The words and digits that name a story, in their order, without the
    brand's own. A title that is only the brand keeps all its words."""
    text = _BRACKETS.sub(" ", title.lower())
    words = [fold_word(w) for w in _WORDS.findall(text) if w not in FILLER_WORDS]
    return tuple(w for w in words if w not in brand) or tuple(words)


def _numbered_titles(
    line: ReferenceLine, brand: frozenset[str]
) -> dict[tuple[str, ...], int]:
    """The line's episodes by title, without the titles and the numbers it
    holds twice."""
    keys = [_title_key(episode.title, brand) for episode in line.episodes]
    times = Counter(keys)
    uses = Counter(episode.number for episode in line.episodes)
    return {
        key: int(episode.number)
        for key, episode in zip(keys, line.episodes, strict=True)
        if times[key] == 1
        and uses[episode.number] == 1
        and episode.number
        and episode.number.isdigit()
    }


def _counts_like_the_entry(
    entry: CatalogEntry,
    lines: Iterable[ReferenceLine],
    numbers: dict[tuple[str, ...], int],
    brand: frozenset[str],
) -> bool:
    """Whether the numbers the entry has already are these lines' numbers.
    An entry without numbers has nothing to disagree with."""
    titles = {
        int(e.number): e.title
        for line in lines
        for e in line.episodes
        if e.number and e.number.isdigit()
    }
    agree = differ = 0
    for config in entry.providers.values():
        for album in config.albums:
            number, title = album.get("episode"), album.get("title") or ""
            if number is None:
                continue
            if number in titles and same_story(titles[number], title, brand):
                agree += 1
            elif numbers.get(_title_key(title, brand), number) != number:
                differ += 1
    if agree == differ == 0:
        return not any(
            album.get("episode") is not None
            for config in entry.providers.values()
            for album in config.albums
        )
    return agree > differ


def index_numbers(
    entry: CatalogEntry, lines: Sequence[ReferenceLine], *, brand: Iterable[str]
) -> dict[AlbumKey, int]:
    """The number of each unnumbered album whose title is an index title.

    The line that names most of the entry's albums gives the numbers.
    Another line adds its own only where it counts on from there, as the
    seasons of a TV series do. ``brand`` holds the names whose words say
    nothing about a story: the index series', the entry's, its family's.
    """
    words = frozenset(fold_word(w) for w in brand_words(*brand))
    keys: dict[AlbumKey, tuple[str, ...]] = {}
    shared: set[AlbumKey] = set()
    for provider, config in entry.providers.items():
        titles = {
            (provider, album["id"]): _title_key(album.get("title") or "", words)
            for album in config.albums
        }
        times = Counter(titles.values())
        keys.update(titles)
        shared.update(album for album, key in titles.items() if times[key] > 1)

    per_line = [(line, _numbered_titles(line, words)) for line in lines]
    per_line.sort(
        key=lambda item: sum(key in item[1] for key in keys.values()), reverse=True
    )
    numbers: dict[tuple[str, ...], int] = {}
    chosen: list[ReferenceLine] = []
    for line, titled in per_line:
        counts_on = not set(titled.values()) & set(numbers.values())
        if counts_on and not titled.keys() & numbers.keys():
            numbers.update(titled)
            chosen.append(line)
    if not _counts_like_the_entry(entry, chosen, numbers, words):
        return {}

    found: dict[AlbumKey, int] = {}
    for provider, config in entry.providers.items():
        taken = {album.get("episode") for album in config.albums}
        for album in config.albums:
            key = (provider, album["id"])
            number = numbers.get(keys[key])
            if number is None or number in taken or key in shared:
                continue
            own = {int(n) for n in _OWN_NUMBER.findall(album.get("title") or "")}
            if album.get("episode") is None and (not own or number in own):
                found[key] = number
    return found


def write_numbers(series_id: str, numbers: dict[AlbumKey, int]) -> list[dict]:
    """Put the numbers into the curation and return the albums that took
    one. The decision on an album stays as it is, only its number is the
    index's. series.json changes with the next apply."""
    path = curation_path(series_id)
    data = json.loads(path.read_text())
    numbered: list[dict] = []
    for album in data["albums"]:
        number = numbers.get((album["provider"], album["album_id"]))
        if number is None or not album["include"] or album["episode_num"] is not None:
            continue
        album["episode_num"] = number
        album["number_from"] = "reference_index"
        numbered.append(album)
    if numbered:
        safe_write_json(path, data)
    return numbered
