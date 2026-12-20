"""Library functions for catalog validation.

L1  SYNTAX      required fields, regex compiles, unique IDs, no pattern
                line left over from a split
L5  ARTIST      full discography via artist ID (per provider)

Pure business logic with no console output.
"""

import re
from collections.abc import Callable
from dataclasses import dataclass, field

import requests

from lauschi_catalog.catalog.loader import load_catalog
from lauschi_catalog.catalog.matcher import extract_episode
from lauschi_catalog.catalog.models import CatalogEntry
from lauschi_catalog.catalog.partition import families
from lauschi_catalog.fanout import map_providers
from lauschi_catalog.providers import Album, CatalogProvider
from lauschi_catalog.run_events import OUTCOME_OK, RunEvent, record_event

Progress = Callable[[str], None]

#: ``\\d`` and friends: a literal backslash followed by a class letter.
#: Compiles, never matches.
_DOUBLE_ESCAPED = re.compile(r"\\\\[dDwWsShHbB]")


def _noop(_msg: str) -> None:
    pass


@dataclass
class L5ProviderResult:
    """L5 validation result for a single series/provider pair."""

    provider: str
    matched: int = 0
    total: int = 0
    unmatched: list[str] = field(default_factory=list)
    album_check: bool = False
    unverified: list[str] = field(default_factory=list)
    pattern_matched: int = 0
    pattern_total: int = 0
    pattern_unmatched: list[str] = field(default_factory=list)
    has_pattern: bool = False

    @property
    def rate(self) -> float:
        return self.matched / self.total if self.total > 0 else 0.0

    @property
    def pattern_rate(self) -> float:
        return (
            self.pattern_matched / self.pattern_total if self.pattern_total > 0 else 0.0
        )

    @property
    def is_perfect(self) -> bool:
        return self.total > 0 and self.matched == self.total


@dataclass
class SeriesValidation:
    """Validation result for a single series."""

    series_id: str
    title: str
    pattern: str | list[str] | None = None
    l5_results: dict[str, L5ProviderResult] = field(default_factory=dict)


@dataclass
class ValidationResult:
    """Full catalog validation result."""

    l1_issues: list[str] = field(default_factory=list)
    series_results: list[SeriesValidation] = field(default_factory=list)
    perfect: dict[str, int] = field(default_factory=dict)
    tested: dict[str, int] = field(default_factory=dict)


def validate_l1(entries: list[CatalogEntry]) -> list[str]:
    """L1: syntax checks."""
    issues: list[str] = []
    ids_seen: set[str] = set()
    for e in entries:
        if not e.id:
            issues.append(f"Entry missing id: {e.title}")
        if e.id in ids_seen:
            issues.append(f"Duplicate id: {e.id}")
        ids_seen.add(e.id)
        if e.episode_pattern:
            patterns = (
                [e.episode_pattern]
                if isinstance(e.episode_pattern, str)
                else e.episode_pattern
            )
            for p in patterns:
                try:
                    re.compile(p)
                except re.error as err:
                    issues.append(f"{e.id}: bad pattern {p!r}: {err}")
                # A double-escaped shortcut compiles fine but matches a
                # literal backslash, so it silently never fires. It went
                # unnoticed for months in the YAML catalog because the
                # extractor repaired it in passing instead of rejecting it.
                if _DOUBLE_ESCAPED.search(p):
                    issues.append(
                        f"{e.id}: double-escaped shortcut in pattern {p!r}: "
                        f"it matches a literal backslash, never an episode "
                        f"number (the pattern needs one backslash, which the "
                        f"JSON file writes as two)"
                    )

    # A store without an artist page for the series has no artist id for it:
    # one there is an artist of the same name, which curate would read.
    for e in entries:
        for provider, cfg in e.providers.items():
            if cfg.no_artist_page and cfg.artist_ids:
                issues.append(
                    f"{e.id}/{provider}: artist ids {cfg.artist_ids} on a store "
                    f"marked no_artist_page ({cfg.no_artist_page})"
                )

    # Cross-series album uniqueness. A collaboration album ships under every
    # credited music artist, and the app matches it to each of them
    # (CatalogService._buildAlbumIndex). Any other album in two series puts
    # the kid's episode under a tile it doesn't belong to, and a split family
    # gives each album to one member.
    owners: dict[tuple[str, str], list[CatalogEntry]] = {}
    for e in entries:
        for provider, cfg in e.providers.items():
            for album_id in cfg.album_ids:
                owners.setdefault((provider, album_id), []).append(e)
    for (provider, album_id), shippers in sorted(owners.items()):
        if len(shippers) < 2:
            continue
        roots = {e.split_from or e.id for e in shippers}
        if len(roots) == len(shippers) and all(
            e.content_type == "music" for e in shippers
        ):
            continue
        series_ids = sorted(e.id for e in shippers)
        issues.append(
            f"Album {provider}:{album_id} ships in "
            f"{len(series_ids)} series: {', '.join(series_ids)}"
        )
    issues.extend(_leftover_pattern_issues(entries))
    return issues


def _shipped_titles(entry: CatalogEntry) -> list[str]:
    return [
        album["title"]
        for cfg in entry.providers.values()
        for album in cfg.albums
        if album.get("title")
    ]


def _leftover_pattern_issues(entries: list[CatalogEntry]) -> list[str]:
    """Pattern lines that number a family member's titles and none of the
    entry's own.

    A split leaves them behind: the new entry starts with a copy of the
    main series' pattern, and the main series keeps the lines of the titles
    it gave away. A curation run reads the pattern as a fact about the
    entry, so such a line says that another line's titles belong here.
    """
    issues: list[str] = []
    titles = {e.id: _shipped_titles(e) for e in entries}
    for family in families(entries).values():
        for member in family.members:
            own = titles[member.id]
            if not own or not member.episode_pattern:
                continue
            patterns = (
                [member.episode_pattern]
                if isinstance(member.episode_pattern, str)
                else member.episode_pattern
            )
            for p in patterns:
                if any(extract_episode(p, t) is not None for t in own):
                    continue
                fits = {
                    other.id: sum(
                        extract_episode(p, t) is not None for t in titles[other.id]
                    )
                    for other in family.siblings_of(member.id)
                }
                best = max(fits, key=lambda sid: fits[sid], default=None)
                if best is None or not fits[best]:
                    continue
                issues.append(
                    f"{member.id}: pattern {p!r} numbers 0/{len(own)} of its "
                    f"own titles and {fits[best]}/{len(titles[best])} of {best}"
                )
    return issues


def validate_l5(
    entry: CatalogEntry,
    provider: CatalogProvider,
) -> L5ProviderResult:
    """L5: full discography validation via artist ID + configured album existence."""
    aids = entry.artist_ids(provider.name)
    pattern = entry.effective_pattern(provider.name)
    configured_ids = entry.provider_album_ids(provider.name)

    result = L5ProviderResult(provider=provider.name)

    # Always check configured album IDs for existence, even when a pattern
    # exists. `albums_by_ids` is batched and distinguishes "not found"
    # from "could not verify" (unverified).
    if configured_ids:
        result.album_check = True
        result.total = len(configured_ids)
        batch = provider.albums_by_ids(configured_ids)
        found_ids = {a.id for a in batch.albums}
        result.matched = sum(1 for cid in configured_ids if cid in found_ids)
        result.unmatched = [
            cid
            for cid in configured_ids
            if cid not in found_ids and cid not in batch.unverified
        ]
        result.unverified = list(batch.unverified)

    # Pattern match rate over the artist discography, kept as a second metric.
    if pattern and aids:
        result.has_pattern = True
        all_albums: list[Album] = []
        for aid in aids:
            try:
                all_albums.extend(provider.artist_albums(aid))
            except requests.HTTPError as e:
                status = e.response.status_code if e.response is not None else None
                if status == 404:
                    continue
                raise

        if all_albums:
            result.pattern_total = len(all_albums)
            result.pattern_matched = sum(
                1 for a in all_albums if extract_episode(pattern, a.name) is not None
            )
            result.pattern_unmatched = [
                a.name for a in all_albums if extract_episode(pattern, a.name) is None
            ]

    return result


def validate_catalog(
    providers: list[CatalogProvider],
    *,
    series_filter: str | None = None,
    stamp_curations: bool = True,
    on_progress: Progress = _noop,
) -> ValidationResult:
    """Validate catalog syntax and discography match rates.

    When ``stamp_curations`` is True (default), records a run event
    per validated series (the web pipeline's validate step reads it).
    """
    entries = load_catalog()
    l1_entries = entries

    l1_issues = validate_l1(l1_entries)
    if l1_issues:
        for issue in l1_issues:
            on_progress(f"L1 SYNTAX: {issue}")
    else:
        on_progress(f"L1 SYNTAX: {len(l1_entries)} series, no issues")

    result = ValidationResult(l1_issues=l1_issues)

    if not providers:
        return result

    result.perfect = {p.name: 0 for p in providers}
    result.tested = {p.name: 0 for p in providers}

    if series_filter:
        q = series_filter.lower()
        l5_entries = [e for e in entries if q in e.title.lower() or q in e.id]
    else:
        l5_entries = entries

    for entry in l5_entries:
        has_any = any(
            entry.artist_ids(p.name) or entry.provider_album_ids(p.name)
            for p in providers
        )
        if not has_any:
            continue

        sv = SeriesValidation(
            series_id=entry.id,
            title=entry.title,
            pattern=entry.episode_pattern,
        )

        # The two providers validate concurrently: independent HTTP
        # sweeps, own disk caches. Result values identical to the old
        # sequential loop, wall clock is the slower provider not the sum.
        provider_results = map_providers(
            lambda p: (
                None
                if not entry.artist_ids(p.name) and not entry.provider_album_ids(p.name)
                else validate_l5(entry, p)
            ),
            providers,
        )
        for p_name, l5 in provider_results.items():
            if l5 is None:
                continue
            sv.l5_results[p_name] = l5
            result.tested[p_name] += 1

            if l5.is_perfect:
                result.perfect[p_name] += 1

            if l5.total > 0:
                prefix = "ids:" if l5.album_check else ""
                on_progress(
                    f"  {entry.title}/{p_name}: {prefix}{l5.matched}/{l5.total}"
                )

        result.series_results.append(sv)

        if stamp_curations:
            record_event(
                RunEvent(
                    series_id=entry.id,
                    phase="validate",
                    outcome=OUTCOME_OK,
                    detail=", ".join(
                        f"{p.name}: {sv.l5_results[p.name].matched}/"
                        f"{sv.l5_results[p.name].total}"
                        for p in providers
                        if p.name in sv.l5_results
                    ),
                )
            )

    for p in providers:
        if result.tested[p.name] > 0:
            on_progress(
                f"{p.name}: {result.perfect[p.name]}/{result.tested[p.name]} "
                f"series with perfect match rate"
            )

    return result
