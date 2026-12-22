"""Library functions for AI-assisted series curation.

Pydantic models, agent builders, async orchestration, and persistence.
Interactive prompts and Rich display stay in the CLI layer
(commands/curate.py). Progress is reported via callbacks so both CLI
and web UI can consume it.
"""

import asyncio
import json
import re
import time
from collections import Counter
from collections.abc import Collection, Iterator, Mapping, Sequence
from contextlib import contextmanager
from dataclasses import dataclass, field
from datetime import UTC, datetime
from pathlib import Path
from typing import ClassVar, Literal

import requests
from pydantic import BaseModel, Field, field_validator, model_validator
from pydantic_ai import Agent, ModelRetry, RunContext, ToolOutput
from pydantic_ai.messages import ModelMessage, ModelMessagesTypeAdapter
from pydantic_ai.usage import RunUsage

from lauschi_catalog._opencode import (
    build_model,
    get_model_settings,
    model_api_key,
)
from lauschi_catalog.agent_deps import AgentDeps, Progress, _noop
from lauschi_catalog.agent_tools import build_agent_capabilities, build_agent_tools
from lauschi_catalog.catalog.add_ops import title_to_id
from lauschi_catalog.catalog.analysis import analyze_series, normalize_title
from lauschi_catalog.catalog.canonical import album_sort_key, canonicalize
from lauschi_catalog.catalog.episode_range import (
    RangeFact,
    episode_range,
    numbers_released_alone,
    range_facts,
    title_number,
)
from lauschi_catalog.catalog.facts import (
    EraBoundary,
    EraBoundaryProposal,
    KnownGap,
    KnownGapProposal,
    SeriesFacts,
    SubSeriesFact,
    SubSeriesProposal,
    fact_provenance,
    facts_from_curation,
    merge_facts,
)
from lauschi_catalog.catalog.io import load_curation, safe_write_json
from lauschi_catalog.catalog.lint_ops import (
    compress_runs,
    lint_curation,
    lint_provenance_flips,
    lint_regression,
)
from lauschi_catalog.catalog.loader import (
    load_catalog,
    lookup_catalog_entry,
    sibling_series,
)
from lauschi_catalog.catalog.matcher import (
    compute_pattern_coverage as _compute_pattern_coverage,
)
from lauschi_catalog.catalog.matcher import (
    extract_episode,
    spread_sample,
)
from lauschi_catalog.catalog.models import CatalogEntry
from lauschi_catalog.catalog.partition import (
    AWAITS_SPLIT,
    bleed_owner,
    catalog_album_owners,
    family_of,
)
from lauschi_catalog.catalog.paths import (
    cover_cache_dir,
    cover_cache_path,
    curation_path,
    log_dir,
)
from lauschi_catalog.catalog.prompt import (
    album_to_dict,
    format_albums_xml,
    format_reference_lines,
)
from lauschi_catalog.catalog.reasons import carried_reason
from lauschi_catalog.catalog.reference_map import barcode_key
from lauschi_catalog.catalog.series_ops import SERIES_ID_PATTERN
from lauschi_catalog.fanout import run_bounded
from lauschi_catalog.prompts import load_curate_skill
from lauschi_catalog.providers import Album, CatalogProvider
from lauschi_catalog.rate_limit import run_with_rate_limit_retry
from lauschi_catalog.reference import ReferenceIndex
from lauschi_catalog.retry import describe_failure
from lauschi_catalog.run import (
    END_STRATEGY,
    run_agent,
    run_with_attempts,
    usage_delta,
    usage_summary,
)
from lauschi_catalog.run_events import (
    OUTCOME_FAILED,
    OUTCOME_OK,
    OUTCOME_SKIPPED,
    RunEvent,
    record_event,
)

# DeepSeek was chosen 2026-10-14 over kimi-k2.6, GLM-5.3 Flash, Gemma 4 and
# Mistral Large 4 on the eval cases and two whole-catalog runs. The version
# is named, since the bare name follows the host's latest version. Its
# settings live in `_opencode._OVERRIDES["deepseek-v4"]`.
_DEFAULT_MODEL = "deepseek-v4.1-flash:1214"

_BATCH_SIZE = 30


#: Leads the note of an album `_keep_shipped_bleed` kept, before what the
#: model wrote about its line.
_AWAITS_SPLIT_NOTE = "Stays in this series until its line has an entry."


def album_provenance(source: str) -> dict[str, str]:
    return {"decided_by": source, "decided_at": datetime.now(UTC).isoformat()}


# ── Pure helpers ──────────────────────────────────────────────────────────


#: ``\\d`` and friends: a literal backslash followed by a class letter.
#: Compiles, never matches. Rejected at entry so no repair is needed
#: downstream (see docs/catalog-episode-numbers.md).
_DOUBLE_ESCAPED_SHORTCUT = re.compile(r"\\\\[dDwWsShHbB]")

#: How "no pattern" arrives as a string. The prompts write
#: `episode_pattern=None`, and a model answering in JSON may send the word.
_NO_PATTERN_SPELLINGS = frozenset({"", "none", "null"})


def _validate_episode_pattern(v: str | list[str] | None) -> str | list[str] | None:
    """Validate an episode_pattern before it can reach the catalog.

    Requires a pattern that compiles and has a capture group, and refuses
    double-escaped shortcuts: they compile but match a literal backslash,
    so they silently never fire.
    """
    if v is None:
        return None
    if isinstance(v, str) and v.strip().lower() in _NO_PATTERN_SPELLINGS:
        return None
    patterns = [v] if isinstance(v, str) else v
    for p in patterns:
        try:
            c = re.compile(p)
        except re.error as e:
            # A ValueError goes back to the agent as a retry, re.error
            # would end the run.
            msg = f"Pattern {p!r}: not a valid regular expression ({e})"
            raise ValueError(msg) from e
        if c.groups < 1:
            msg = f"Pattern {p!r}: needs at least 1 capture group"
            raise ValueError(msg)
        if _DOUBLE_ESCAPED_SHORTCUT.search(p):
            msg = (
                f"Pattern {p!r}: double-escaped shortcut matches a literal "
                f"backslash and never an episode number. Use one backslash."
            )
            raise ValueError(msg)
    return v


def curation_from_decisions(
    decisions: Sequence[AlbumDecision],
    pattern: str | list[str] | None,
    series_facts: dict | None = None,
) -> dict:
    """The partial-curation dict lint and analyze read.

    Three inline copies of this shape existed (batch structural hints,
    the finalize lint tool, the finalize analysis); one builder feeds
    all so the key set cannot drift between them. analyze ignores the
    exclude_reason key, lint requires it, so it is always carried.
    """

    def fields(d: AlbumDecision) -> dict:
        return {
            "album_id": d.album_id,
            "provider": d.provider,
            "include": d.include,
            "title": d.title,
            "episode_num": d.episode_num,
            "release_date": d.release_date,
            "exclude_reason": d.exclude_reason,
            "decided_by": d.decided_by,
            "decided_at": d.decided_at,
        }

    partial: dict = {
        "albums": [fields(d) for d in decisions],
        "episode_pattern": pattern,
    }
    if series_facts is not None:
        partial["series_facts"] = series_facts
    return partial


def build_structural_hints(analysis: dict) -> list[str]:
    """Human-readable analysis signals fed back into the next batch."""
    hints: list[str] = []
    if analysis.get("gaps"):
        hints.append(f"Missing episodes so far: {analysis['gaps']}")
    for dup in analysis.get("duplicates_within_provider") or []:
        hints.append(
            f"Duplicate episodes on {dup['provider']}: ep {dup['episode_num']}"
        )
    xpc = analysis.get("cross_provider_coverage") or {}
    missing_per = xpc.get("missing_per_provider") or {}
    for prov, missing_eps in missing_per.items():
        if missing_eps:
            hints.append(f"{prov} missing episodes: {missing_eps}")
    clusters = analysis.get("title_clusters") or []
    for c in clusters:
        examples = ", ".join(c["examples"][:3])
        hints.append(f"Title cluster {c['shape']!r} ({c['count']} albums): {examples}")
    return hints


def format_batch_albums(
    batch: list[dict],
    seen_details: dict[str, dict],
    run_facts: Mapping[tuple[str, str], RangeFact] | None = None,
    left_by_lines: Mapping[str, Collection[tuple[str, str]]] | None = None,
) -> list[dict]:
    """Normalize a batch to unified album dicts for the prompt XML.

    Full details where the prefetch has them; explicit fallback keys
    (the same shape prompt.album_to_dict emits) where it does not. An
    album that holds a run of episodes carries its fact from
    ``run_facts`` as ``episode_range``. In a series with split-off lines
    every album names each line that curated the page: as ``left_by``
    when the line saw the album and left it, as ``not_left_by`` when it
    did not.
    """
    albums: list[dict] = []
    for a in batch:
        key = f"{a['provider']}:{a['id']}"
        detail = seen_details.get(key)
        if detail:
            albums.append(album_to_dict(detail))
            continue
        albums.append(
            {
                "provider": a["provider"],
                "id": a["id"],
                "title": a["name"],
                "episode_num": None,
                "release_date": a.get("release_date", ""),
                "album_type": a.get("album_type", ""),
                "total_tracks": a.get("total_tracks", 0),
                "duration_min": None,
                "label": "",
                "artist": "",
                "tracks": [],
            }
        )
    for a, album in zip(batch, albums, strict=True):
        fact = (run_facts or {}).get((a["provider"], a["id"]))
        if fact is not None:
            album["episode_range"] = fact
        if left_by_lines:
            key = (a["provider"], a["id"])
            left_by = sorted(t for t, left in left_by_lines.items() if key in left)
            if left_by:
                album["left_by"] = left_by
            album["not_left_by"] = sorted(set(left_by_lines) - set(left_by))
    return albums


#: Shipped titles the metadata prompt lists before it samples them.
_METADATA_SHIPPED_TITLES = 15


def build_metadata_prompt(
    *,
    query: str,
    provider_list: str,
    sample_lines: str,
    series_id: str | None = None,
    line_of: str | None = None,
    sibling_titles: Sequence[str] = (),
    shipped_titles: Sequence[str] = (),
) -> str:
    """Assemble the metadata agent's user prompt. Pure.

    The sample is drawn from the whole artist page. Where the catalog has
    an entry for the series, the prompt states what it holds: the root a
    split-off line came from (``line_of``), the other entries on the
    page and the titles the series ships. Without them a
    line of a shared page cannot tell its own albums from the root's.
    """
    prompt = f"Series: {query!r}\nProviders: {provider_list}\n"
    if series_id:
        prompt += f"Its catalog id is `{series_id}`. Return it as `id`.\n"
    if line_of:
        prompt += f"This series is a line split off from {line_of!r}.\n"
    if sibling_titles:
        prompt += (
            "Its artist pages also carry these catalog entries: "
            f"{', '.join(repr(t) for t in sibling_titles)}.\n"
            "The sample albums are drawn from the whole page, so many of them "
            "belong to those entries and not to this series.\n"
        )
    own = list(dict.fromkeys(shipped_titles))
    if own:
        shown = spread_sample(own, _METADATA_SHIPPED_TITLES)
        among = ", among them" if len(shown) < len(own) else ""
        titles = "title" if len(own) == 1 else "titles"
        prompt += (
            f"The catalog ships {len(own)} {titles} in this series today{among}:\n"
            + "".join(f"  - {t}\n" for t in shown)
        )
    return f"{prompt}Sample albums (title | tracks | release_date):\n{sample_lines}"


def build_batch_prompt(
    *,
    series_title: str,
    pattern: str | list[str] | None,
    progress_text: str,
    rolling: str,
    structural_hints: list[str],
    sibling_titles: list[str],
    batch_num: int,
    n_batches: int,
    n_albums: int,
    albums_xml: str,
    line_of: str | None = None,
    lines: Sequence[str] = (),
) -> str:
    """Assemble the per-batch user prompt. Pure; snapshot-tested.

    ``line_of`` is the root's title when the series is a split-off line.
    ``lines`` is for a series that has split-off lines: the titles of the
    lines that curated the page, which the albums' ``<left_by>`` and
    ``<not_left_by>`` name.
    """
    prompt = f"Series: {series_title!r}\nEpisode pattern: {pattern}\n{progress_text}\n"
    if line_of:
        prompt += (
            f"This series is a line split off from {line_of!r}. The artist "
            f"page carries {line_of!r} and its other lines too (see "
            f"'Curating a split-off line').\n"
        )
    if rolling:
        prompt += f"{rolling}\n"
    if structural_hints:
        prompt += (
            "Structural signals from prior batches:\n"
            + "\n".join(f"  {h}" for h in structural_hints)
            + "\n\n"
        )
    if sibling_titles:
        prompt += (
            "Sibling series that exist as their own catalog entries. An album "
            "that belongs to one of them is sub_series_bleed, not part of this "
            "series:\n" + "\n".join(f"  - {t}" for t in sibling_titles) + "\n\n"
        )
    if lines:
        prompt += (
            "These lines of the series curated this page before you and took "
            "their albums:\n"
            + "".join(f"  - {title}\n" for title in lines)
            + "An album marked `<left_by>` was seen by that line and not taken. "
            "`<not_left_by>` names the lines it can still belong to, or `none` "
            "(see 'Curating a series that has split-off lines').\n\n"
        )
    prompt += f"\nBatch {batch_num}/{n_batches} ({n_albums} albums):\n\n{albums_xml}"
    return prompt


def batch_prompt(
    batch: list[dict],
    decisions: list["AlbumDecision"],
    *,
    series_title: str,
    pattern: str | list[str] | None,
    seen_details: dict[str, dict],
    run_facts: Mapping[tuple[str, str], RangeFact],
    sibling_titles: list[str],
    line_of: str | None,
    batch_num: int,
    n_batches: int,
    left_by_lines: Mapping[str, Collection[tuple[str, str]]] | None = None,
) -> str:
    """The prompt for one batch, with what the run has decided so far.

    ``decisions`` is everything decided before this batch: the pre-seed
    and the earlier batches. The progress line, the rolling summary and
    the structural hints are read from it, so a later batch stays
    consistent with the earlier ones. ``left_by_lines`` is what
    albums_left_by_lines returns for the series.
    """
    included = [d for d in decisions if d.include]
    episode_nums = [d.episode_num for d in included if d.episode_num is not None]
    n_excluded = len(decisions) - len(included)
    if episode_nums:
        progress_text = (
            f"Progress: {len(included)} included (episodes "
            f"{min(episode_nums)}-{max(episode_nums)}), "
            f"{n_excluded} excluded."
        )
    else:
        progress_text = f"Progress: {len(included)} included, {n_excluded} excluded."

    structural_hints: list[str] = []
    if decisions:
        partial = curation_from_decisions(decisions, pattern)
        structural_hints = build_structural_hints(analyze_series(partial))

    batch_albums = format_batch_albums(batch, seen_details, run_facts, left_by_lines)
    return build_batch_prompt(
        series_title=series_title,
        pattern=pattern,
        progress_text=progress_text,
        rolling=_build_batch_summary(decisions, pattern, batch_num),
        structural_hints=structural_hints,
        sibling_titles=sibling_titles,
        line_of=line_of,
        lines=sorted(left_by_lines or {}),
        batch_num=batch_num,
        n_batches=n_batches,
        n_albums=len(batch),
        albums_xml=format_albums_xml(batch_albums, include_tracks=True),
    )


def _build_batch_summary(
    decisions: list["AlbumDecision"],
    pattern: str | list[str] | None,
    batch_num: int,
) -> str:
    """Produce a concise rolling summary for the next batch prompt.

    Prior batches' decisions are summarized so the agent can stay
    consistent: which episode numbers are already included, what
    pattern is active, what kinds of albums are being excluded.

    Episodes are grouped by provider so the agent knows whether a
    given episode has been included on the CURRENT provider or only
    on another one.  This prevents cross-provider duplicates from
    being wrongly excluded.
    """
    included = [d for d in decisions if d.include]
    excluded = [d for d in decisions if not d.include]

    lines: list[str] = []

    if included:
        eps_by_provider: dict[str, list[int]] = {}
        for d in included:
            if d.episode_num is not None:
                eps_by_provider.setdefault(d.provider, []).append(d.episode_num)

        if eps_by_provider:
            lines.append("Prior included episodes (by provider):")
            for prov in sorted(eps_by_provider):
                eps = sorted(set(eps_by_provider[prov]))
                lines.append(f"  {prov}: {compress_runs(eps)}")

    if pattern is not None:
        pat_str = pattern if isinstance(pattern, str) else " | ".join(pattern)
        lines.append(f"Active pattern: {pat_str!r}")

    if excluded:
        reasons: dict[str, int] = {}
        for d in excluded:
            r = d.exclude_reason or "unspecified"
            reasons[r] = reasons.get(r, 0) + 1
        top = sorted(reasons.items(), key=lambda kv: kv[1], reverse=True)[:3]
        if top:
            reason_lines = [f"  {r} ({n})" for r, n in top]
            lines.append("Prior exclusions:")
            lines.extend(reason_lines)

    if batch_num > 1 and not lines:
        lines.append("No decisions from prior batches yet.")

    return "\n".join(lines) if lines else ""


class _AlbumRows:
    """A curation's album rows, indexed by (provider, album_id), for the
    injection steps that add what the catalog already knows."""

    def __init__(self, albums: list[dict]) -> None:
        self.albums = albums
        self._index = {
            (a.get("provider"), a.get("album_id")): i for i, a in enumerate(albums)
        }

    def add(self, record: dict) -> None:
        """Add a record unless the album already has one."""
        key = (record["provider"], record["album_id"])
        if key in self._index:
            return
        self._index[key] = len(self.albums)
        self.albums.append(record)

    def claim(self, record: dict) -> None:
        """Add an album another series owns. A carried exclusion that
        names no owner (it predates the family being known) takes the
        owner's record, and so does an album that stayed only until its
        line had an entry; any other inclusion or an operator's call
        stays."""
        i = self._index.get((record["provider"], record["album_id"]))
        if i is None:
            self.add(record)
            return
        carried = self.albums[i]
        if carried.get("decided_by") != AWAITS_SPLIT and (
            carried.get("include")
            or carried.get("decided_by") == "operator"
            or bleed_owner(carried.get("notes")) is not None
        ):
            return
        self.albums[i] = record


def _inject_split_children(
    existing_curation: dict | None,
    series_id: str | None,
) -> dict | None:
    """Add split children's albums as pre-excluded to the parent curation.

    Looks up the catalog for entries with split_from == series_id,
    loads their curation files, and injects their albums as excluded
    with sub_series_bleed. This way _preseed_decisions carries them
    forward and the batch agent never sees them as undecided.
    """
    if not series_id:
        return existing_curation

    catalog = load_catalog()
    me = next((e for e in catalog if e.id == series_id), None)
    if me is None:
        return existing_curation
    children = list(family_of(me, catalog).children_of(me.id))
    if not children:
        return existing_curation

    if existing_curation is None:
        existing_curation = {"albums": []}

    claims = {child.id: _child_album_records(child) for child in children}
    # A carried exclusion naming a child that no longer claims the album
    # would keep it from everyone: the parent decides it again.
    claimed = {
        child_id: {(provider, album_id) for provider, album_id, _ in records}
        for child_id, records in claims.items()
    }
    existing_curation["albums"] = [
        a
        for a in existing_curation.get("albums", [])
        if a.get("include")
        or a.get("decided_by") == "operator"
        or (owner := bleed_owner(a.get("notes"))) not in claimed
        or (a.get("provider"), a.get("album_id")) in claimed[owner]
    ]
    rows = _AlbumRows(existing_curation["albums"])
    for child in children:
        prov = album_provenance("split")
        for provider, album_id, title in claims[child.id]:
            rows.claim(
                {
                    "album_id": album_id,
                    "provider": provider,
                    "title": title,
                    "include": False,
                    "exclude_reason": "sub_series_bleed",
                    "confidence": "high",
                    "notes": f"Belongs to split series '{child.id}'",
                    "release_date": None,
                    **prov,
                }
            )

    return existing_curation


def _child_album_records(child) -> list[tuple[str, str, str]]:
    """(provider, album_id, title) for what a split child claims.

    The child's current curation is its claim: children curate before
    their root, so it holds what the child took this run, including a new
    line album series.json does not ship yet, and leaves out an album the
    child gave back. series.json stands in for a child with no curation
    yet, such as one a split acceptance just created.
    """
    child_path = curation_path(child.id)
    if child_path.exists():
        child_data = json.loads(child_path.read_text())
        return [
            (a.get("provider", ""), a.get("album_id", ""), a.get("title", ""))
            for a in child_data.get("albums", [])
            if a.get("album_id") and a.get("include")
        ]
    return [
        (provider, album["id"], album.get("title", ""))
        for provider, cfg in child.providers.items()
        for album in cfg.albums
    ]


def albums_left_by_lines(series_id: str | None) -> dict[str, set[tuple[str, str]]]:
    """Per split-off line of a series: the albums that line saw and left.

    A line's curation holds the whole shared page. What it excludes as
    ``sub_series_bleed`` it has seen and called not its own, which is a
    fact the root's run can be told. A line without a curation has seen
    nothing and is not in the result.
    """
    catalog = load_catalog()
    me = next((e for e in catalog if e.id == series_id), None)
    if me is None:
        return {}
    left: dict[str, set[tuple[str, str]]] = {}
    for child in family_of(me, catalog).children_of(me.id):
        child_path = curation_path(child.id)
        if not child_path.exists():
            continue
        left[child.title] = {
            (a["provider"], a["album_id"])
            for a in json.loads(child_path.read_text()).get("albums", [])
            if not a.get("include") and a.get("exclude_reason") == "sub_series_bleed"
        }
    return left


def core_title(title: str, series_names: list[str]) -> str:
    """The album title with the series' own name stripped.

    A provider ships the same episode as "Wieso? Weshalb? Warum? Alles
    über die Feuerwehr" and as "Alles über die Feuerwehr (Wieso? Weshalb?
    Warum? Folge 2)". The series name and its aliases are catalog facts;
    removing them as a prefix or inside a parenthetical leaves the part
    that identifies the episode.
    """
    t = normalize_title(title)
    for name in sorted(
        (n.casefold() for n in series_names if n), key=len, reverse=True
    ):
        # parentheticals that carry the series name, e.g. "(… Folge 2)"
        while True:
            start = t.find("(")
            found = False
            while start != -1:
                end = t.find(")", start)
                if end == -1:
                    # providers truncate long titles, closing paren and all
                    if name in t[start:]:
                        t = t[:start].strip()
                        found = True
                    break
                if name in t[start : end + 1]:
                    t = (t[:start] + t[end + 1 :]).strip()
                    found = True
                    break
                start = t.find("(", end)
            if not found:
                break
        if t.startswith(name):
            t = t[len(name) :].lstrip(" :-–")
    core = " ".join(t.split())
    # What is left outside parentheses names the episode. When nothing is,
    # the stripping took that part too: Sing's alias is its second film's
    # title, and both films came down to "(das original-hörspiel zum
    # kinofilm)". The whole title is what tells such albums apart.
    if not re.sub(r"\([^)]*\)?", "", core).strip(" :-–"):
        return normalize_title(title)
    return core


def _settle_same_provider_duplicates(
    decisions: list["AlbumDecision"],
    era_boundaries: list[EraBoundary],
    *,
    series_names: list[str] | None = None,
) -> list["AlbumDecision"]:
    """Resolve same-provider duplicates by the era fact, not a year window.

    Two included albums on one provider with the same episode number and
    the same title are the same release twice (a re-pressing, a remaster)
    unless an era_boundary fact places them in different eras (a
    re-recording decades apart). Without such a fact the newest wins and
    the other is marked duplicate; with one, both stay. The fact is the
    authority, so the outcome is the same on every run. A person's
    include outranks the newest: it stays, and a copy that turns up later
    is the duplicate.
    """
    names = series_names or []
    groups: dict[tuple[str, str], list[int]] = {}
    for i, d in enumerate(decisions):
        if not d.include:
            continue
        if d.episode_num is None and not names:
            continue
        key = (
            d.provider,
            core_title(d.title, names) if names else normalize_title(d.title),
        )
        groups.setdefault(key, []).append(i)

    def era_of(d: "AlbumDecision") -> int | None:
        year = _release_year(d.release_date)
        if year is None:
            return None
        for n, era in enumerate(era_boundaries):
            if era.contains_year(year):
                return n
        return None

    settled = list(decisions)
    for members in groups.values():
        if len(members) < 2:
            continue
        # Two different numbered episodes sharing a title are not twins.
        numbers = {decisions[i].episode_num for i in members} - {None}
        if len(numbers) > 1:
            continue
        eras = {era_of(decisions[i]) for i in members}
        if len(eras) > 1 and None not in eras:
            continue  # an era fact separates them: different recordings
        kept = max(
            members,
            key=lambda i: (
                decisions[i].decided_by == "operator",
                decisions[i].episode_num is not None,
                decisions[i].release_date or "",
            ),
        )
        why = (
            "a person chose that one"
            if decisions[kept].decided_by == "operator"
            else "the newest release is kept"
        )
        for i in members:
            if i == kept or decisions[i].decided_by == "operator":
                continue
            settled[i] = decisions[i].model_copy(
                update={
                    "include": False,
                    "exclude_reason": "duplicate",
                    "confidence": "high",
                    "notes": (
                        f"Same episode and title on this provider as "
                        f"{decisions[kept].album_id} "
                        f"({decisions[kept].release_date}); no era_boundary "
                        f"separates them, {why}."
                    ),
                    **album_provenance("duplicate"),
                }
            )
    return settled


def _release_year(release_date: str | None) -> int | None:
    if release_date and len(release_date) >= 4 and release_date[:4].isdigit():
        return int(release_date[:4])
    return None


def _inject_for_split_child(
    existing_curation: dict | None,
    entry: "CatalogEntry",
) -> dict | None:
    """Carry a split-off child's own applied albums into its run.

    A child shares its artist pages with the family and decides every
    album on them against its own line, inheriting nothing from the
    parent or a sibling: an inherited rejection once kept Hexe Lilli's
    Erstleser books and Ninjago's Band 13 out of the very lines made for
    them. Its own applied albums are its own content, so they arrive
    included with their numbers. Returns None for a series that is not a
    split-off.
    """
    if not entry.split_from:
        return existing_curation
    if existing_curation is None:
        existing_curation = {"albums": []}
    rows = _AlbumRows(existing_curation.setdefault("albums", []))
    prov = album_provenance("split")
    for provider, album_id, title, episode, release_date in _applied_records(entry):
        rows.add(
            {
                "album_id": album_id,
                "provider": provider,
                "title": title,
                "include": True,
                "episode_num": episode,
                "confidence": "high",
                "notes": f"Applied album of '{entry.id}'",
                "release_date": release_date,
                **prov,
            }
        )
    return existing_curation


def _applied_records(
    entry: "CatalogEntry",
) -> list[tuple[str, str, str, int | None, str | None]]:
    """(provider, album_id, title, episode, release_date) for an entry's applied albums."""
    return [
        (provider, a["id"], a.get("title", ""), a.get("episode"), a.get("release_date"))
        for provider, cfg in entry.providers.items()
        for a in cfg.albums
    ]


def _line_owning(album_ids: list[str], members: list["CatalogEntry"]) -> str | None:
    """The family member that already holds every album of a proposal,
    if there is one. Proposal ids are "provider:id" or bare ids."""
    wanted = {ref.rpartition(":")[2] for ref in album_ids if ref}
    if not wanted:
        return None
    for member in members:
        held = {album_id for _prov, album_id, _title in _child_album_records(member)}
        if wanted <= held:
            return member.id
    return None


def _drop_proposals_for_existing_lines(
    proposed: "SeriesFacts | None",
    entry: "CatalogEntry | None",
    catalog: list["CatalogEntry"],
    on_progress: Progress,
) -> "SeriesFacts | None":
    """Drop a sub-series proposal that names a line the family already
    has as a split-off child. The child entry is the fact; its albums
    were pre-excluded from this run as bleed, so the proposal would only
    re-propose the split and fail on the existing id."""
    if proposed is None or entry is None or not proposed.sub_series:
        return proposed
    root_id = family_of(entry, catalog).root_id
    # family members, plus entries named as this root's lines that keep
    # their own artist page (wieso_weshalb_warum_junior): both exist
    others = [
        m
        for m in catalog
        if m.id != entry.id
        and (
            m.id == root_id or m.split_from == root_id or m.id.startswith(root_id + "_")
        )
    ]
    existing = {m.id for m in others}
    kept = []
    for sub in proposed.sub_series:
        child_id = f"{root_id}_{sub.label.strip().lower().replace(' ', '_')}"
        owner = (
            child_id if child_id in existing else _line_owning(sub.album_ids, others)
        )
        if owner:
            on_progress(
                f"  Dropped sub-series proposal {sub.label!r}: {owner} "
                f"already is its own entry.\n"
            )
            continue
        kept.append(sub)
    if len(kept) == len(proposed.sub_series):
        return proposed
    return proposed.model_copy(update={"sub_series": kept})


def _regression_baseline(
    existing_curation: dict | None,
    entry: "CatalogEntry | None",
    catalog: list["CatalogEntry"],
) -> dict | None:
    """The previous curation as this run's regression check reads it.

    A run drops the prior curation's sub-series fact for a line that has
    its own entry now, since the entry is the fact. That fact moved, it
    was not lost, so it is left out of the comparison: Feuerwehrmann Sam
    tripped the facts-lost gate once its film line had an entry.
    """
    facts = facts_from_curation(existing_curation)
    if existing_curation is None or facts is None:
        return existing_curation
    kept = _drop_proposals_for_existing_lines(facts, entry, catalog, _noop)
    if kept is facts or kept is None:
        return existing_curation
    return {**existing_curation, "series_facts": kept.model_dump()}


def _route_by_family_patterns(
    remaining: list[dict],
    entry: "CatalogEntry",
    catalog: list["CatalogEntry"],
) -> tuple[list["AlbumDecision"], list[dict]]:
    """Settle new releases on a shared page by the family's own patterns.

    Every member of a split family carries its episode_pattern as a
    catalog fact. An undecided album that matches exactly one member's
    pattern belongs to that member: another member's pattern means
    sub_series_bleed; a child's own pattern means include with the
    captured number (its line is narrow by definition); the parent's own
    matches still go to the model, which judges compilations, variants
    and duplicates among them. Matching none or several leaves it to
    the model. Two clean runs of the LEGO Ninjago Hörbuch child both
    excluded the line's own new "(Band 13-20)" books before this existed.
    """
    family = list(family_of(entry, catalog).members)
    if len(family) < 2:
        return [], remaining
    decided: list[AlbumDecision] = []
    still: list[dict] = []
    for album in remaining:
        provider, title = album["provider"], album.get("name", "")
        hits = []
        for member in family:
            pattern = member.effective_pattern(provider)
            number = extract_episode(pattern, title) if pattern else None
            if number is not None:
                hits.append((member, number))
        if len(hits) != 1:
            still.append(album)
            continue
        member, number = hits[0]
        if member.id == entry.id and not entry.split_from:
            # A pattern proves ownership, not validity: the parent's own
            # matches still go to the model, which judges compilations,
            # variants and duplicates among them.
            still.append(album)
            continue
        if member.id == entry.id:
            decided.append(
                AlbumDecision(
                    album_id=album["id"],
                    provider=provider,
                    include=True,
                    episode_num=number,
                    title=title,
                    release_date=album.get("release_date"),
                    confidence="high",
                    notes="Matches this entry's own episode pattern.",
                    **album_provenance("route"),
                )
            )
        else:
            decided.append(
                AlbumDecision(
                    album_id=album["id"],
                    provider=provider,
                    include=False,
                    episode_num=None,
                    title=title,
                    release_date=album.get("release_date"),
                    exclude_reason="sub_series_bleed",
                    confidence="high",
                    notes=f"Matches the episode pattern of '{member.id}'.",
                    **album_provenance("route"),
                )
            )
    return decided, still


def _route_to_catalog_owners(
    remaining: list[dict], owners: dict[tuple[str, str], str]
) -> tuple[list["AlbumDecision"], list[dict]]:
    """Settle undecided albums another catalog series ships as its bleed.

    See partition.catalog_album_owners. Returns the decisions and the
    albums still left for the model.
    """
    decided: list[AlbumDecision] = []
    still: list[dict] = []
    for album in remaining:
        owner = owners.get((album["provider"], album["id"]))
        if owner is None:
            still.append(album)
            continue
        decided.append(
            AlbumDecision(
                album_id=album["id"],
                provider=album["provider"],
                include=False,
                episode_num=None,
                title=album.get("name", ""),
                release_date=album.get("release_date"),
                exclude_reason="sub_series_bleed",
                confidence="high",
                notes=f"Belongs to '{owner}'",
                **album_provenance("route"),
            )
        )
    return decided, still


def _leave_doubt_to_root(
    decisions: list["AlbumDecision"], entry: "CatalogEntry | None"
) -> list["AlbumDecision"]:
    """Turn a split child's unsure claims into bleed for the root.

    A child's claim takes the album from the root, so it needs the
    model's full confidence. Anything less is the doubt the split-off
    line is told to leave to the root, which owns what no line claims
    and loses nothing by keeping it. What the child already ships and
    what an operator included are the child's own. Returns the decisions
    it changed, for the run to list.
    """
    if entry is None or not entry.split_from:
        return []
    shipped = {
        (provider, album_id) for provider, album_id, *_ in _applied_records(entry)
    }
    provenance = album_provenance("split")
    left: list[AlbumDecision] = []
    for d in decisions:
        if not d.include or d.confidence == "high":
            continue
        if d.decided_by == "operator" or (d.provider, d.album_id) in shipped:
            continue
        d.include = False
        d.exclude_reason = "sub_series_bleed"
        d.episode_num = None
        d.decided_by = provenance["decided_by"]
        d.decided_at = provenance["decided_at"]
        left.append(d)
    return left


def _claim_twins(
    decisions: list["AlbumDecision"],
    entry: "CatalogEntry | None",
    series_names: list[str],
) -> int:
    """Claim for a split child the twin of every title it claims.

    One batch can call a title the line's own and another batch call the
    same title on the other provider not its line. The root would take
    the second, and the title would ship in two series by provider. A
    twin is the same core title with the same release date, as for
    episode numbers. Bleed another member owns and an operator's
    exclusion stay. Returns how many were claimed.
    """
    if entry is None or not entry.split_from:
        return 0
    claimed = {
        (core_title(d.title, series_names), d.release_date, d.provider)
        for d in decisions
        if d.include
    }
    provenance = album_provenance("split")
    count = 0
    for d in decisions:
        if d.include or d.exclude_reason != "sub_series_bleed":
            continue
        if d.decided_by == "operator" or bleed_owner(d.notes) is not None:
            continue
        title = core_title(d.title, series_names)
        if not title or not any(
            (t, date) == (title, d.release_date) and provider != d.provider
            for t, date, provider in claimed
        ):
            continue
        d.include = True
        d.exclude_reason = None
        d.notes = "The line claims this title on the other provider."
        d.decided_by = provenance["decided_by"]
        d.decided_at = provenance["decided_at"]
        count += 1
    return count


def _root_title(entry: "CatalogEntry | None") -> str | None:
    """The family root's title for a split-off line, else None. A
    dissolved root has no entry left, so its id stands in."""
    if entry is None or not entry.split_from:
        return None
    root = next((e for e in load_catalog() if e.id == entry.split_from), None)
    return root.title if root is not None else entry.split_from


def _name_root_as_owner(
    decisions: list["AlbumDecision"], entry: "CatalogEntry | None"
) -> int:
    """Name the family root on what a split child called not its line.

    The root owns whatever no member claims, and decides and audits it in
    its own curation. Named, the child's audit and lint leave it there
    instead of reviewing the shared page a second time. Only a child's
    ownerless bleed changes; an operator's call stays. Returns how many
    were named.
    """
    if entry is None or not entry.split_from:
        return 0
    named = 0
    for d in decisions:
        if d.include or d.exclude_reason != "sub_series_bleed":
            continue
        if d.decided_by == "operator" or bleed_owner(d.notes) is not None:
            continue
        owner = f"Belongs to '{entry.split_from}'"
        d.notes = f"{owner}. {d.notes}" if d.notes else owner
        named += 1
    return named


#: Reasons that compare a release with what else its store has. A single
#: is out where an album has its song, and the other store may lack it.
_REASONS_OF_ONE_STORE = frozenset(
    {"duplicate", "music_single", "partial_release", "compilation"}
)


def _carry_hand_exclusions(
    decisions: list["AlbumDecision"], prior_albums: Sequence[dict]
) -> int:
    """Exclude every copy of a release a person excluded.

    A barcode names one release on both stores, and it stays the same when
    a store moves the release to a new id. ``prior_albums`` are the rows of
    the curation before this run, which still hold an id the page dropped.
    A copy the model excluded takes the person's reason as well, since a
    music single could otherwise return as the only release of its song.
    A release the person included in another copy is theirs to settle.
    Returns how many decisions changed.
    """
    by_hand = [
        a
        for a in prior_albums
        if a.get("decided_by") == "operator" and a.get("barcode")
    ]
    kept = {barcode_key(a["barcode"]) for a in by_hand if a["include"]}
    excluded = {
        barcode_key(a["barcode"]): a
        for a in by_hand
        if not a["include"] and a.get("exclude_reason") not in _REASONS_OF_ONE_STORE
    }
    carried = 0
    for d in decisions:
        chosen = excluded.get(barcode_key(d.barcode))
        if chosen is None or barcode_key(d.barcode) in kept:
            continue
        if d.decided_by == "operator" or bleed_owner(d.notes) is not None:
            continue
        d.include = False
        d.exclude_reason = carried_reason(chosen.get("exclude_reason")) or "unspecified"
        d.episode_num = None
        d.number_from = None
        d.notes = (
            f"Decided by hand on the copy {chosen['provider']}:{chosen['album_id']}: "
            f"{chosen.get('notes') or 'no note'}"
        )
        d.confidence = "high"
        d.decided_by, d.decided_at = "operator", chosen.get("decided_at")
        carried += 1
    return carried


def _settle_barcode_twins(
    decisions: list["AlbumDecision"], entry: "CatalogEntry | None"
) -> int:
    """One release on one provider ships once, however its copies are titled.

    A barcode names a release, so two albums on one provider with the same
    barcode are that release twice. Spotify moves releases to new ids, at
    times under another title (Die Playmos 81 as "Prinzessin in Not" and
    "Prinzessin in höchster Not", Heidi's Swiss German Hörspiele without
    "(Schwizer Dütsch)"). A person's decision on one copy is their call on
    the release, so an included copy follows it. Excluding a copy as a
    duplicate is a call between the copies, not on the release, so it
    leaves the others as they are. Without a call on the release, the copy
    the entry ships stays, else the first on the page, and the other
    included copies are duplicates. Returns how many copies were excluded.
    """
    shipped = (
        {(provider, album_id) for provider, album_id, *_ in _applied_records(entry)}
        if entry is not None
        else set()
    )
    groups: dict[tuple[str, str], list[AlbumDecision]] = {}
    for d in decisions:
        if d.barcode:
            groups.setdefault((d.provider, d.barcode), []).append(d)
    excluded = 0
    for (_provider, barcode), copies in groups.items():
        included = [d for d in copies if d.include and d.decided_by != "operator"]
        if len(copies) < 2 or not included:
            continue
        by_hand = [
            d
            for d in copies
            if d.decided_by == "operator"
            and (d.include or d.exclude_reason != "duplicate")
        ]
        if len({d.include for d in by_hand}) > 1:
            continue  # a person kept one copy and dropped another: theirs to settle
        if by_hand:
            chosen = by_hand[0]
            reason = "duplicate" if chosen.include else chosen.exclude_reason
            why = "chose" if chosen.include else f"excluded as {chosen.exclude_reason}"
            losers = included
        else:
            chosen = next(
                (d for d in included if (d.provider, d.album_id) in shipped),
                included[0],
            )
            reason, why = "duplicate", "ships"
            losers = [d for d in included if d is not chosen]
        for d in losers:
            d.include = False
            d.exclude_reason = reason
            d.notes = (
                f"The same release (barcode {barcode}) as {chosen.album_id}, "
                f"which {'a person ' if by_hand else 'the series '}{why}."
            )
            d.confidence = "high"
            provenance = album_provenance("duplicate")
            d.decided_by, d.decided_at = (
                provenance["decided_by"],
                provenance["decided_at"],
            )
            excluded += 1
    return excluded


#: Provenance of a single the code ships as its song's only release.
ONLY_RELEASE = "only_release"


def _song_key(track_name: str) -> str:
    """A track name without what tells its versions apart: the bracketed
    credits, the " - " suffixes ("(feat. Phela)", "- Community Version")
    and punctuation ("Hurra, wir schlafen!" is "Hurra wir schlafen")."""
    name = re.sub(r"\s*[(\[][^)\]]*[)\]]", "", track_name.casefold())
    name = re.sub(r"[^\w\s]", " ", name.split(" - ")[0])
    return " ".join(name.split())


def _settle_only_releases(
    decisions: list["AlbumDecision"], seen_details: dict[str, dict]
) -> tuple[list["AlbumDecision"], int]:
    """A music artist's single ships when no album it ships has its song.

    A single is left out because its song is on the artist's albums, and
    many artists release songs only as singles. Whether an album has the
    song is in the track lists, which the model sees one batch at a time,
    so code answers it for every single the model left out as
    ``music_single``, per provider. Of two singles of one song the
    earlier ships. A single shipped this way leaves again once an album
    brings its song, and a person's exclusion stays. Returns the singles
    that now ship and how many left again.
    """

    def songs(d: AlbumDecision) -> set[str]:
        detail = seen_details.get(f"{d.provider}:{d.album_id}") or {}
        return {_song_key(t.get("name", "")) for t in detail.get("tracks") or []}

    singles = [
        d
        for d in decisions
        if d.decided_by == ONLY_RELEASE
        or (
            not d.include
            and d.exclude_reason == "music_single"
            and d.decided_by != "operator"
        )
    ]
    single_ids = {id(d) for d in singles}
    shipped: dict[str, set[str]] = {}
    for d in decisions:
        if d.include and id(d) not in single_ids:
            shipped.setdefault(d.provider, set()).update(songs(d))

    included: list[AlbumDecision] = []
    left_again = 0
    for d in sorted(singles, key=lambda d: (d.release_date or "", d.album_id)):
        own = songs(d) - {""}
        on_shelf = shipped.setdefault(d.provider, set())
        if own and own.isdisjoint(on_shelf):
            on_shelf.update(own)
            if not d.include:
                d.include, d.exclude_reason = True, None
                d.notes = "No album the artist ships has this song."
                d.confidence = "high"
                provenance = album_provenance(ONLY_RELEASE)
                d.decided_by, d.decided_at = (
                    provenance["decided_by"],
                    provenance["decided_at"],
                )
                included.append(d)
        elif d.include:
            d.include, d.exclude_reason = False, "music_single"
            d.notes = "An album the artist ships has this song."
            provenance = album_provenance(ONLY_RELEASE)
            d.decided_by, d.decided_at = (
                provenance["decided_by"],
                provenance["decided_at"],
            )
            left_again += 1
    return included, left_again


def _keep_shipped_bleed(
    decisions: list["AlbumDecision"], entry: "CatalogEntry | None"
) -> list["AlbumDecision"]:
    """Keep in a main series what it ships of a line without an entry.

    The model leaves such an album to its line, and finalize proposes the
    entry for it. Until a person accepts that split the album would ship
    nowhere, so it stays where parents find it today. What the series
    does not ship yet waits for the split. A sub-series leaves its bleed
    to the main series, and bleed another entry owns or an operator
    excluded stays out. Returns the decisions it changed, for the run to
    list.
    """
    if entry is None or entry.split_from:
        return []
    shipped = {
        (provider, album_id) for provider, album_id, *_ in _applied_records(entry)
    }
    provenance = album_provenance(AWAITS_SPLIT)
    kept: list[AlbumDecision] = []
    for d in decisions:
        if d.include or d.exclude_reason != "sub_series_bleed":
            continue
        if d.decided_by == "operator" or bleed_owner(d.notes) is not None:
            continue
        if (d.provider, d.album_id) not in shipped:
            continue
        d.include = True
        d.exclude_reason = None
        d.notes = f"{_AWAITS_SPLIT_NOTE} {d.notes}" if d.notes else _AWAITS_SPLIT_NOTE
        d.decided_by = provenance["decided_by"]
        d.decided_at = provenance["decided_at"]
        kept.append(d)
    return kept


def settle_batch_decisions(
    decisions: list["AlbumDecision"],
    *,
    discovered: list[dict],
    pattern: str | list[str] | None,
    entry: "CatalogEntry | None",
    line_of: str | None,
    series_names: list[str],
    seen_details: dict[str, dict],
    prior_albums: Sequence[dict] = (),
    content_type: str = "hoerspiel",
    on_progress: Progress = _noop,
) -> None:
    """Bring the model's batch decisions into the state the catalog ships.

    The steps are deterministic and their order matters. Identity comes
    first, since every later step reads titles. What a person excluded
    stays out in every copy of the release, and a release the page lists
    twice under one barcode keeps one copy. A split-off line then
    leaves its doubt to the root, claims the twins of what it kept, and
    names the root on the rest. A main series keeps what it ships of a
    line without an entry. Numbers come last, from the title, the track
    names and the twin on the other provider, so they follow the albums
    that are still included. ``decisions`` is changed in place.
    ``line_of`` is the root's title for a split-off line, for the
    progress lines, and ``prior_albums`` are the rows of the curation
    before this run.
    """
    # Identity fields come from the provider record, also on a carried
    # decision; the episode number must follow the true title.
    restored = _restore_identity(decisions, discovered, pattern)
    if restored:
        on_progress(
            f"  Restored {restored} title(s) that were not the provider's; episode "
            f"numbers follow the provider's titles.\n"
        )
    by_hand = _carry_hand_exclusions(decisions, prior_albums)
    if by_hand:
        on_progress(
            f"  {by_hand} copy/copies of a release a person excluded (same "
            f"barcode) left out.\n"
        )
    left_out = _settle_barcode_twins(decisions, entry)
    if left_out:
        on_progress(
            f"  {left_out} copy/copies of a release the page lists twice (same "
            f"barcode) left out.\n"
        )

    doubted = _leave_doubt_to_root(decisions, entry)
    if doubted:
        on_progress(
            f"  {len(doubted)} unsure claim(s) left to {line_of!r}: "
            + ", ".join(sorted({d.title for d in doubted}))
            + "\n"
        )
    twins = _claim_twins(decisions, entry, series_names)
    if twins:
        on_progress(
            f"  {twins} album(s) claimed as the twin of a title this line "
            f"claims on the other provider.\n"
        )
    rooted = _name_root_as_owner(decisions, entry)
    if rooted:
        on_progress(
            f"  {rooted} album(s) this line left to {line_of!r}, which owns "
            f"what no line claims.\n"
        )
    kept = _keep_shipped_bleed(decisions, entry)
    if kept:
        on_progress(
            f"  {len(kept)} shipped album(s) of a line without an entry stay "
            "until the split is accepted: "
            + ", ".join(sorted({d.title for d in kept}))
            + "\n"
        )
    if content_type == "music":
        only, back = _settle_only_releases(decisions, seen_details)
        if only:
            on_progress(
                f"  {len(only)} single(s) ship as the only release of their song: "
                + ", ".join(sorted({d.title for d in only}))
                + "\n"
            )
        if back:
            on_progress(f"  {back} single(s) left out again, an album has the song.\n")

    # Always run deterministic episode extraction on the decided albums.
    if pattern is None:
        return
    re_extracted = _reextract_episode_numbers(decisions, pattern)
    if re_extracted:
        on_progress(
            f"  Deterministic extraction set {re_extracted} episode "
            f"numbers from pattern.\n",
        )
    from_tracks = _derive_numbers_from_tracks(decisions, seen_details, pattern)
    if from_tracks:
        on_progress(
            f"  Track names numbered {from_tracks} album(s) the title did not.\n"
        )
    unsupported = _drop_unsupported_numbers(decisions, seen_details, pattern)
    if unsupported:
        on_progress(
            f"  Dropped {unsupported} carried episode number(s) neither the "
            f"title nor the track names support.\n"
        )
    boxes = _number_boxes_by_their_own_episodes(decisions)
    if boxes:
        on_progress(
            f"  {boxes} box(es) beside singles numbered with the first episode "
            f"only they release.\n"
        )
    from_twins = _derive_numbers_from_twins(decisions, series_names)
    if from_twins:
        on_progress(f"  Twins on the other provider numbered {from_twins} album(s).\n")
    reused = _settle_number_reuse(decisions, series_names)
    if reused:
        on_progress(
            f"  {reused} reused number(s) stay with the newest story; the "
            f"older ones keep their titles only.\n"
        )


def _name_catalog_owners(
    decisions: list["AlbumDecision"], owners: dict[tuple[str, str], str]
) -> int:
    """Name the owner on carried bleed exclusions another series ships.

    Only an exclusion that names no owner yet changes; an inclusion or
    an operator's call stays. Returns how many were named.
    """
    named = 0
    for d in decisions:
        if d.include or d.exclude_reason != "sub_series_bleed":
            continue
        if d.decided_by == "operator" or bleed_owner(d.notes) is not None:
            continue
        owner = owners.get((d.provider, d.album_id))
        if owner is None:
            continue
        d.notes = f"Belongs to '{owner}'"
        named += 1
    return named


def _preseed_decisions(
    all_albums: list[dict],
    existing_curation: dict | None,
) -> tuple[list["AlbumDecision"], list[dict]]:
    """Carry forward decisions from a prior (possibly incomplete) curation.

    Returns (carried_decisions, remaining_albums) where remaining_albums
    is the subset of all_albums not already decided.

    Invalid carried albums are surfaced as curation errors rather than
    silently dropped, so a bad `exclude_reason` or malformed field does
    not get re-decided by the model behind the operator's back.
    """
    if not existing_curation or not existing_curation.get("albums"):
        return [], all_albums

    discovered_ids = {(a["provider"], a["id"]) for a in all_albums}
    carried: list["AlbumDecision"] = []
    errors: list[str] = []
    for ea in existing_curation["albums"]:
        key = (ea.get("provider", ""), ea.get("album_id", ""))
        if key not in discovered_ids:
            continue
        try:
            carried.append(
                AlbumDecision(
                    album_id=ea["album_id"],
                    provider=ea["provider"],
                    include=ea["include"],
                    episode_num=ea.get("episode_num"),
                    title=ea.get("title", ""),
                    exclude_reason=carried_reason(ea.get("exclude_reason")),
                    release_date=ea.get("release_date"),
                    confidence=ea.get("confidence", "high"),
                    notes=ea.get("notes"),
                    decided_by=ea.get("decided_by", "unknown"),
                    decided_at=ea.get("decided_at"),
                    barcode=ea.get("barcode") or "",
                    number_from=ea.get("number_from"),
                )
            )
        except Exception as exc:
            errors.append(f"{key}: {exc}")

    if errors:
        raise ValueError(
            "Prior curation contains invalid album records; fix or re-curate with --force.\n"
            + "\n".join(errors)
        )

    if not carried:
        return [], all_albums

    carried_ids = {(d.provider, d.album_id) for d in carried}
    remaining = [a for a in all_albums if (a["provider"], a["id"]) not in carried_ids]
    return carried, remaining


def decisions_from_answer(
    answer: "BatchAnswer",
    batch: list[dict],
    *,
    pattern: str | list[str] | None,
    decided_by: str,
    on_progress: Progress = _noop,
) -> tuple[list["AlbumDecision"], list[str]]:
    """Turn the model's answer for a batch into the decisions a curation stores.

    The model decides, the provider record identifies: title and release
    date come from the batch's discovery rows. An included album takes
    the number its title carries, so the next batch's prompt can read
    what the run has numbered so far. settle_batch_decisions later reads
    every number again, from the track names and the twin as well.

    A model can answer with an id it was never given: a plausible
    provider id attached to a real title. Luna did this once on Bibi
    Blocksberg (apple_music 1143565835, "Folge 75: Die neue Lehrerin",
    an id Apple Music does not have). Such a decision is an invented
    album; kept, it would ship into series.json through apply and the
    app would show a tile that cannot play. Returns the decisions and
    the dropped ``provider:album_id`` keys.
    """
    rows = {(a["provider"], a["id"]): a for a in batch}
    decided_at = datetime.now(UTC).isoformat()
    decisions: list[AlbumDecision] = []
    orphans: list[str] = []
    for a in answer.albums:
        row = rows.get((a.provider, a.id))
        if row is None:
            key = f"{a.provider}:{a.id}"
            orphans.append(key)
            on_progress(f"  Dropped decision for {key}: not an album in this batch")
            continue
        decisions.append(
            AlbumDecision(
                album_id=a.id,
                provider=a.provider,
                include=a.include,
                episode_num=title_number(pattern, row["name"]) if a.include else None,
                title=row["name"],
                exclude_reason=a.exclude_reason,
                release_date=row.get("release_date") or None,
                confidence=a.confidence,
                notes=a.notes,
                decided_by=decided_by,
                decided_at=decided_at,
            )
        )
    return decisions, orphans


def _stratified_sample(items: list, n: int) -> list:
    """Pick ``n`` items spread evenly across ``items`` rather than
    taking the head.

    Provider APIs return albums in some order (Spotify: roughly
    newest-first). Taking the first N can blind the metadata agent
    to era-specific naming conventions.
    """
    return spread_sample(items, n)


def _restore_identity(
    decisions: list["AlbumDecision"],
    discovered: list[dict],
    pattern: str | list[str] | None,
) -> int:
    """Put the provider's title, release date and barcode on every decision.

    A carried decision can hold a title that is not the provider's: a
    model that was asked to echo titles slipped by one on a run of
    similar ones (LEGO Ninjago, 2026-09: 18 and 14 wrong titles in two
    clean runs), and a provider renames albums. The episode number then
    follows the wrong title, which would ship a tile that plays a
    different episode than it names. Identity comes from the discovery
    record by id; a number derived from a wrong title is re-derived from
    the true one (None when the true title carries no number). Returns
    the number of titles corrected.
    """
    by_key = {(a["provider"], a["id"]): a for a in discovered}
    corrected = 0
    for d in decisions:
        found = by_key.get((d.provider, d.album_id))
        if found is None:
            continue
        if found.get("release_date") and d.release_date != found["release_date"]:
            d.release_date = found["release_date"]
        if found.get("barcode"):
            d.barcode = found["barcode"]
        if d.title == found["name"]:
            continue
        d.title = found["name"]
        d.episode_num = extract_episode(pattern, d.title) if pattern else None
        d.number_from = None
        corrected += 1
    return corrected


def _ownerless_bleed(
    decisions: list["AlbumDecision"],
) -> tuple[list[str], dict[str, list[tuple[str, str]]]]:
    """Titles and provider:id pairs of the bleed nobody owns yet.

    That is what a run left to a line without an entry, and what a main
    series ships of such a line and keeps until the split.
    """
    titles: list[str] = []
    records: dict[str, list[tuple[str, str]]] = {}
    for d in decisions:
        if d.include:
            if d.decided_by != AWAITS_SPLIT:
                continue
        elif d.exclude_reason != "sub_series_bleed" or bleed_owner(d.notes) is not None:
            continue
        if d.title not in records:
            titles.append(d.title)
        records.setdefault(d.title, []).append((d.provider, d.album_id))
    return titles, records


def _split_candidates(
    decisions: list["AlbumDecision"],
    entry: "CatalogEntry | None",
) -> tuple[list[str], dict[str, list[tuple[str, str]]]]:
    """The bleed finalize weighs for a split proposal.

    What nobody owns on a shared page belongs to the family's root: the
    root's run proposes splits for it, and a dissolved root's leftovers
    were settled when it was dissolved. A split child has none.
    """
    if entry is not None and entry.split_from:
        return [], {}
    return _ownerless_bleed(decisions)


def render_sub_series_exclusions(
    records: dict[str, list[tuple[str, str]]], *, cap: int = 60
) -> str:
    """The sub-series exclusions as a list the finalize agent can act on.

    Each title with its provider:album_id pairs, so a split proposal
    carries ids without a single search. Told only a count, the agent
    searched keyword by keyword until it hit the request budget.
    """
    lines = [
        f"- Sub-series: {len(records)} unique titles excluded as "
        f"sub_series_bleed, listed with their album ids (no search needed); "
        f"group them into sub_series facts using these ids:"
    ]
    for i, (title, ids) in enumerate(records.items()):
        if i == cap:
            lines.append(
                f"    ... and {len(records) - cap} more "
                f"(search_excluded_albums finds those)"
            )
            break
        joined = ", ".join(f"{p}:{a}" for p, a in ids)
        lines.append(f'    - "{title}" [{joined}]')
    return "\n".join(lines)


def _numbered_by_a_person(d: "AlbumDecision") -> bool:
    """Whether the number on a decision is a person's.

    The number steps read numbers from titles, tracks and twins and
    correct the ones the model gave. A number a person left on their
    decision stays as it is, so a store's wrong title can be corrected by
    hand (Spirit's third story, which Apple Music titles "Folge 2") and a
    title without a number can carry one (the Wilde Hühner readings, by
    book). A person's decision without a number is numbered as usual.
    """
    return d.decided_by == "operator" and d.episode_num is not None


def _derive_numbers_from_tracks(
    decisions: list["AlbumDecision"],
    seen_details: dict[str, dict],
    pattern: str | list[str] | None,
) -> int:
    """Number an unnumbered included album from its track names, in code.

    The provider's track names are the only other place an episode
    number is written down. The series' own pattern is applied to them;
    when the tracks agree on exactly one number it is the number,
    otherwise the album stays unnumbered and the app orders it by
    release date. Nothing is inferred beyond that. Returns how many
    albums got a number.
    """
    if not pattern:
        return 0
    numbered = 0
    for d in decisions:
        if not d.include or d.episode_num is not None:
            continue
        detail = seen_details.get(f"{d.provider}:{d.album_id}")
        if not detail or not detail.get("tracks"):
            continue
        found = {
            n
            for n in (
                extract_episode(pattern, t.get("name", "")) for t in detail["tracks"]
            )
            if n is not None
        }
        if len(found) == 1:
            d.episode_num = found.pop()
            numbered += 1
    return numbered


def _derive_numbers_from_twins(
    decisions: list["AlbumDecision"], series_names: list[str]
) -> int:
    """Number an included album from its twin on the other provider.

    A twin is the same core title on the other provider with the same
    release date. Its title is provider metadata like our own, so the
    number it carries is not a guess. The twins must agree on one
    number. Returns how many albums were numbered.
    """
    filled = 0
    for d in decisions:
        if not d.include or d.episode_num is not None:
            continue
        key = (core_title(d.title, series_names), d.release_date)
        twins = {
            o.episode_num
            for o in decisions
            if o.include
            and o.episode_num is not None
            and o.provider != d.provider
            and (core_title(o.title, series_names), o.release_date) == key
        }
        if len(twins) == 1:
            d.episode_num = twins.pop()
            filled += 1
    return filled


def _number_boxes_by_their_own_episodes(decisions: list["AlbumDecision"]) -> int:
    """Number a box beside singles with the first episode only it releases.

    A box ships as the release of the episodes its store has nowhere
    else. Feuerwehrmann Sam "Folgen 151-154" on Apple Music is the only
    release of 154, since 151 to 153 ship alone. Its first episode belongs
    to the single, so the box carries 154: the number its title names that
    no other album there holds. A box whose every episode ships alone keeps
    its number, and so does one whose first episode is only in the box.
    Returns how many boxes were renumbered.
    """
    alone = numbers_released_alone(d for d in decisions if d.include)
    renumbered = 0
    for d in decisions:
        run = episode_range(d.title)
        if not d.include or run is None or d.episode_num != run.first:
            continue
        own = [n for n in run.episodes if n not in alone.get(d.provider, set())]
        if own and own[0] != run.first:
            d.episode_num = own[0]
            renumbered += 1
    return renumbered


def _settle_number_reuse(
    decisions: list["AlbumDecision"], series_names: list[str]
) -> int:
    """A number two different stories carry stays with the newest one.

    Long series reuse numbers across eras (Wieso? Weshalb? Warum? Folge
    40 is a 2007 story and a 2019 story). The app shows one tile per
    number; the newest release keeps it, the older story keeps its title
    and loses the number. A number a person set stays with their story,
    however old, and one from the reference index gives way to the store's.
    Release dates decide, so a group without them is left
    alone. Same-title twins are the duplicate settle's business.
    Returns how many numbers were cleared.
    """
    groups: dict[tuple[str, int], list["AlbumDecision"]] = {}
    for d in decisions:
        if d.include and d.episode_num is not None:
            groups.setdefault((d.provider, d.episode_num), []).append(d)
    cleared = 0
    for members in groups.values():
        titles = {core_title(m.title, series_names) for m in members}
        if len(titles) < 2 or any(not m.release_date for m in members):
            continue
        newest = max(
            members,
            key=lambda m: (
                _numbered_by_a_person(m),
                m.number_from is None,
                m.release_date or "",
            ),
        )
        for m in members:
            if (
                m is newest
                or _numbered_by_a_person(m)
                or core_title(m.title, series_names)
                == core_title(newest.title, series_names)
            ):
                continue
            number = m.episode_num
            m.episode_num = None
            m.number_from = None
            m.notes = (
                f"Number {number} reused by the newer {newest.title!r} "
                f"({newest.release_date}); this story keeps its title only."
            )
            cleared += 1
    return cleared


def _drop_unsupported_numbers(
    decisions: list["AlbumDecision"],
    seen_details: dict[str, dict],
    pattern: str | list[str] | None,
) -> int:
    """Drop a carried episode number that neither the title nor the known
    track names support.

    A re-curation carries prior decisions forward, numbers included, so a
    number the model once guessed would live forever. A number comes from
    the title or the track names via the pattern, a person, the reference
    index (``reference_numbers``), or nothing.
    When the tracks are unknown the number stays: dropping on missing
    data would be a guess the other way. Returns how many were dropped.
    """
    if not pattern:
        return 0
    dropped = 0
    for d in decisions:
        if not d.include or d.episode_num is None or _numbered_by_a_person(d):
            continue
        if d.number_from is not None or title_number(pattern, d.title) == d.episode_num:
            continue
        detail = seen_details.get(f"{d.provider}:{d.album_id}")
        if not detail or not detail.get("tracks"):
            continue
        from_tracks = {
            n
            for n in (
                extract_episode(pattern, t.get("name", "")) for t in detail["tracks"]
            )
            if n is not None
        }
        if d.episode_num in from_tracks:
            continue
        d.episode_num = None
        dropped += 1
    return dropped


def _reextract_episode_numbers(
    decisions: list["AlbumDecision"],
    pattern: str | list[str] | None,
) -> int:
    """Re-run episode extraction on all decisions with a (possibly revised)
    pattern, except on a number a person set. Returns the number of
    decisions whose episode_num changed."""
    if pattern is None:
        return 0
    changed = 0
    for d in decisions:
        if _numbered_by_a_person(d):
            continue
        new_ep = title_number(pattern, d.title)
        if new_ep is not None and new_ep != d.episode_num:
            d.episode_num = new_ep
            d.number_from = None
            changed += 1
    return changed


# ── Output models ─────────────────────────────────────────────────────────


ExcludeReason = Literal[
    "compilation",
    "kinderlieder_compilation",
    "multi_artist_compilation",
    "wrong_content_type",
    "music_single",
    "format_variant",
    "sub_series_bleed",
    "duplicate",
    "not_kids_content",
    "different_series",
    "partial_release",
    "unspecified",
]


_NOTES_DESCRIPTION = (
    "Required when confidence != 'high'. Name the failure-"
    "taxonomy pattern that almost matched, or describe what's "
    "missing. Empty/None when confidence == 'high'."
)


def _require_notes_when_unsure(confidence: str, notes: str | None) -> None:
    if confidence != "high" and not notes:
        raise ValueError("confidence != 'high' requires `notes` describing why")


class AlbumDecision(BaseModel):
    """Decision for a single album from any provider."""

    album_id: str
    provider: str  # "spotify" or "apple_music"
    include: bool
    episode_num: int | None = Field(
        description="Episode number extracted from the album title using the series episode_pattern regex"
    )
    title: str
    exclude_reason: ExcludeReason | None = None
    release_date: str | None = None
    confidence: Literal["high", "medium", "low"] = "high"
    notes: str | None = Field(default=None, description=_NOTES_DESCRIPTION)
    decided_by: str = "unknown"
    decided_at: str | None = None
    #: the release's barcode from the provider record, empty while unknown
    barcode: str = ""
    #: set where the number is the reference index's, not the store's
    number_from: Literal["reference_index"] | None = Field(
        default=None, exclude_if=lambda v: v is None
    )

    @model_validator(mode="after")
    def _notes_required_when_unsure(self) -> "AlbumDecision":
        _require_notes_when_unsure(self.confidence, self.notes)
        return self

    @model_validator(mode="after")
    def _exclude_reason_required_when_excluded(self) -> "AlbumDecision":
        if not self.include and not self.exclude_reason:
            self.exclude_reason = "unspecified"
        return self


_EPISODE_PATTERN_DESCRIPTION = (
    "Regex(es) with one capture group that yields an integer episode "
    "number (`int(group)` MUST succeed). Use None when titles carry "
    "no digit-string episode markers — e.g. named episodes (fairy "
    "tales, themed releases), sequel markers like 'Inside Out 2', or "
    "story-based titles. When None, albums display sorted by "
    "release_date in the UI; there is NO penalty for None and no "
    "benefit to inventing a catch-all. Do NOT emit '(\\\\d+)' just "
    "to populate this field: that captures any digit anywhere in a "
    "title and silently breaks when the catalog grows to include "
    "albums with years, volume counts, or anniversary numbers."
)

_EPISODE_PATTERN_EXAMPLES = [
    None,
    r"^Folge (\d+):",
    [r"^(\d{3})/", r"^Folge (\d+):"],
]


class CuratedSeries(BaseModel):
    """Complete curation result for a series or music artist."""

    id: str = Field(pattern=rf"^{SERIES_ID_PATTERN}$")
    title: str
    aliases: list[str] = Field(default_factory=list)
    episode_pattern: str | list[str] | None = Field(
        default=None,
        description=_EPISODE_PATTERN_DESCRIPTION,
        examples=_EPISODE_PATTERN_EXAMPLES,
    )
    albums: list[AlbumDecision]
    provider_artist_ids: dict[str, list[str]] = Field(default_factory=dict)
    age_note: str = ""
    curator_notes: str = ""
    content_type: Literal["hoerspiel", "music", "audiobook"] = "hoerspiel"
    series_facts: SeriesFacts = Field(default_factory=SeriesFacts)
    incomplete: bool = False
    incomplete_reason: str = ""
    curated_by: str = ""
    #: requests / input_tokens / output_tokens spent producing this
    usage: dict[str, int] = Field(default_factory=dict)
    usage_by_phase: dict[str, dict[str, int]] = Field(default_factory=dict)
    #: ``provider:album_id`` decisions the model returned for albums it
    #: was never given; dropped, see decisions_from_answer
    orphan_ids: list[str] = Field(default_factory=list)
    #: ``provider:album_id`` of the albums no artist page lists that the
    #: curation holds by id: shipped ones a page dropped, and ones an
    #: audit or a person named. The next curate looks them up again.
    unlisted_albums: list[str] = Field(default_factory=list)
    # Deterministic regressions vs the previous curation (see
    # lint_ops.lint_regression). CRITICAL entries hard-gate audit
    # approval.
    regression_flags: list[str] = Field(default_factory=list)

    @field_validator("episode_pattern")
    @classmethod
    def _valid_pattern(cls, v: str | list[str] | None) -> str | list[str] | None:
        return _validate_episode_pattern(v)

    def included(self) -> list[AlbumDecision]:
        return sorted(
            [a for a in self.albums if a.include],
            key=lambda a: album_sort_key(a.model_dump()),
        )

    def by_provider(self, provider: str) -> list[AlbumDecision]:
        return [a for a in self.included() if a.provider == provider]


class AlbumAnswer(BaseModel):
    """What the model decides about one album of a batch.

    The album is named the way the batch shows it, ``<album provider=".."
    id="..">``. Title, release date and episode number are not asked
    for: the provider record and the pattern hold them (see
    decisions_from_answer).
    """

    provider: str  # "spotify" or "apple_music"
    id: str
    include: bool
    exclude_reason: ExcludeReason | None = None
    confidence: Literal["high", "medium", "low"] = "high"
    notes: str | None = Field(default=None, description=_NOTES_DESCRIPTION)

    @field_validator("confidence", mode="before")
    @classmethod
    def _confidence_in_any_case(cls, value: object) -> object:
        """The skill's confidence table writes HIGH, MEDIUM and LOW."""
        return value.lower() if isinstance(value, str) else value

    @model_validator(mode="after")
    def _notes_required_when_unsure(self) -> "AlbumAnswer":
        _require_notes_when_unsure(self.confidence, self.notes)
        return self


class BatchAnswer(BaseModel):
    """The model's decisions for one batch of albums."""

    albums: list[AlbumAnswer]


class SeriesMetadata(BaseModel):
    """Metadata extracted in the first phase (no album decisions)."""

    id: str = Field(
        pattern=rf"^{SERIES_ID_PATTERN}$",
        description=(
            "The catalog id where the prompt gives one. For a series the "
            "catalog does not hold: snake_case ASCII, lower-case letters, "
            "digits and underscores."
        ),
        examples=["die_drei_fragezeichen", "5_geschwister"],
    )
    title: str
    aliases: list[str] = Field(
        default_factory=list,
        description=(
            "Other names parents search this series by: a short form, "
            "another spelling, the original title. Never the title of one "
            "album, book or episode. They count only for a series the "
            "catalog does not hold. A catalog entry keeps its own."
        ),
        examples=[["Die drei Fragezeichen", "DDF"]],
    )
    episode_pattern: str | list[str] | None = Field(
        default=None,
        description=_EPISODE_PATTERN_DESCRIPTION,
        examples=_EPISODE_PATTERN_EXAMPLES,
    )
    age_note: str = ""
    curator_notes: str = ""

    @field_validator("episode_pattern")
    @classmethod
    def _valid_pattern(cls, v: str | list[str] | None) -> str | list[str] | None:
        return _validate_episode_pattern(v)


# ── Agent dependencies ────────────────────────────────────────────────────


@dataclass
class CurateDeps(AgentDeps):
    """Dependency container for all curate-phase agents."""

    pattern: str | list[str] | None = None
    #: the pattern is the entry's own from series.json, a fact a revision may extend but not narrow
    pattern_from_catalog: bool = False
    pattern_revisions: list[str | list[str]] = field(default_factory=list)
    titles: list[str] = field(default_factory=list)
    #: what an episode pattern is measured against (see coverage_titles);
    #: empty means every discovered title
    coverage_titles: list[str] = field(default_factory=list)
    existing_facts: SeriesFacts = field(default_factory=SeriesFacts)
    proposed_facts: SeriesFacts | None = field(default=None, init=False)
    all_decisions: list[AlbumDecision] = field(default_factory=list)
    current_batch_ids: set[tuple[str, str]] = field(default_factory=set, init=False)
    #: requests and tokens across every agent run that shares these deps
    usage: RunUsage = field(default_factory=RunUsage)
    _pattern_check_count: int = field(default=0, init=False)
    _MAX_PATTERN_CHECKS: ClassVar[int] = 5


class PatternCoverageReport(BaseModel):
    """Result of testing an episode_pattern against the full discography."""

    pattern: str | list[str] | None = None
    matched: int = 0
    total: int = 0
    coverage: float = 0.0
    unmatched_regex_samples: list[str] = Field(default_factory=list)
    non_numeric_capture_samples: list[dict[str, str]] = Field(default_factory=list)
    limit_reached: bool = False
    message: str = ""


class FinalizeResult(BaseModel):
    """The call that closes the finalize phase.

    Facts and pattern changes arrive through the tools; episode numbers
    come from titles and track names in code, never from this result. It
    carries only what the agent wants the run log to keep.
    """

    notes: str = Field(
        default="",
        description=(
            "For the run log: batch decisions that look inconsistent, lint "
            "findings the facts explain. May be empty."
        ),
    )


def _finalize_notes_line(closing: FinalizeResult) -> str:
    """The run log's line for the notes finalize closed with, if any."""
    notes = closing.notes.strip()
    return f"  Finalize notes: {notes}\n" if notes else ""


def _pattern_coverage_report(
    titles: list[str],
    pattern: str | list[str],
    *,
    max_samples: int = 15,
) -> PatternCoverageReport:
    """Run compute_pattern_coverage and map the result to a report.

    Errors (invalid regex, missing capture group) land in ``message``
    so the model can read what went wrong; an all-zeros report with no
    explanation reads as "the pattern matched nothing" and sends the
    model down wrong paths.
    """
    raw = _compute_pattern_coverage(titles, pattern, max_samples=max_samples)
    if "error" in raw:
        return PatternCoverageReport(pattern=pattern, message=raw["error"])
    return PatternCoverageReport(
        pattern=raw.get("pattern"),
        matched=raw.get("matched", 0),
        total=raw.get("total", 0),
        coverage=raw.get("coverage", 0.0),
        unmatched_regex_samples=raw.get("unmatched_regex_samples", []),
        non_numeric_capture_samples=raw.get("non_numeric_capture_samples", []),
    )


def _name_as_catalog(
    meta: "SeriesMetadata", entry: "CatalogEntry", on_progress: Progress
) -> None:
    """Give the run of a catalog entry the entry's id, title and aliases.

    They are catalog facts, like the pattern. The title is what every
    batch is asked about: an agent that names a split-off line after its
    root turns the line into the root for the rest of the run. The id is
    what the run files its cover cache and failure dumps under. The
    aliases are what parents search by, and a person keeps them.
    """
    if (meta.id, meta.title) != (entry.id, entry.title):
        on_progress(
            f"  Kept the catalog's id and title {entry.id!r}, {entry.title!r} "
            f"(the agent proposed {meta.id!r}, {meta.title!r}).\n"
        )
    meta.id = entry.id
    meta.title = entry.title
    meta.aliases = list(entry.aliases)


def _metadata_of_entry(
    entry: "CatalogEntry", existing_curation: dict | None
) -> "SeriesMetadata":
    """The metadata of a series the catalog holds with its pattern.

    Id, title, aliases and pattern are the entry's. The age note and the
    curator's notes stay as the last run wrote them.
    """
    prior = existing_curation or {}
    return SeriesMetadata(
        id=entry.id,
        title=entry.title,
        aliases=list(entry.aliases),
        episode_pattern=entry.episode_pattern,
        age_note=prior.get("age_note") or "",
        curator_notes=prior.get("curator_notes") or "",
    )


def _series_names(meta: "SeriesMetadata", entry: "CatalogEntry | None") -> list[str]:
    """The names `core_title` strips from the album titles of a run.

    They are the catalog's: the title, and the aliases of the entry where
    there is one. The aliases the metadata agent proposes in this run are
    not among them. An agent that lists a work or an album as an alias
    ("Tintenherz" for Tintenwelt) takes away what tells two albums apart,
    and the duplicate settle then keeps one of them.
    """
    return [meta.title, *(entry.aliases if entry else [])]


#: Share of the series' own titles an episode pattern must number. Below
#: it the pattern misses its own line, and "no pattern" is the honest
#: answer for a line of named titles.
MIN_PATTERN_COVERAGE = 0.3


def pattern_update_impact(
    old: str | list[str] | None,
    new: str | list[str],
    included_titles: list[str],
    excluded_titles: list[str],
    frozen: bool = False,
) -> dict:
    """Compare a proposed episode_pattern against the current one.

    Two axes: coverage of included titles (a drop means episodes lose
    their numbers, which can be deliberate denoising) and matches on
    excluded titles (an increase means stray digits would be captured;
    the merged-regex failure mode). ``rejected`` is set only when the
    new pattern is below MIN_PATTERN_COVERAGE AND worse than the old
    one; improving from a bad baseline is always allowed.
    """

    def _cov(pattern, titles):
        if pattern is None:
            return 0
        return sum(1 for t in titles if extract_episode(pattern, t) is not None)

    old_inc = _cov(old, included_titles)
    new_inc = _cov(new, included_titles)
    old_exc = _cov(old, excluded_titles)
    new_exc = _cov(new, excluded_titles)
    total = len(included_titles)

    lines = [f"Coverage on included titles: {new_inc}/{total} (was {old_inc}/{total})."]
    if new_inc < old_inc:
        lines.append(
            f"WARNING: {old_inc - new_inc} included title(s) lose their "
            f"episode number under the new pattern. Intentional denoising "
            f"is fine; verify those titles are noise, not episodes."
        )
    if new_exc > old_exc:
        lines.append(
            f"WARNING: the new pattern matches {new_exc} excluded title(s) "
            f"(was {old_exc}). Digits captured from non-episode content "
            f"corrupt episode numbers; prefer one anchored regex per "
            f"naming convention."
        )

    rejected = None
    if frozen and new_inc < old_inc:
        rejected = (
            f"The current pattern comes from the catalog and numbers "
            f"{old_inc}/{total} included titles; the proposal numbers only "
            f"{new_inc}. A catalog pattern may be extended, not narrowed."
        )
    elif total and new_inc < total * MIN_PATTERN_COVERAGE and new_inc < old_inc:
        rejected = (
            f"Coverage {new_inc}/{total} is below the "
            f"{MIN_PATTERN_COVERAGE:.0%} floor and worse "
            f"than the current pattern ({old_inc}/{total}). Keep the "
            f"current pattern or extend it instead."
        )

    return {
        "old_included": old_inc,
        "new_included": new_inc,
        "old_excluded_matches": old_exc,
        "new_excluded_matches": new_exc,
        "report": " ".join(lines),
        "rejected": rejected,
    }


# ── Agent builders ────────────────────────────────────────────────────────


def _build_metadata_agent(
    model,
    *,
    model_name: str = "",
    content_type: str = "hoerspiel",
    discography_span_years: int | None = None,
) -> Agent[CurateDeps, SeriesMetadata]:
    """Metadata-extraction agent.

    For Hoerspiel series, the agent must call check_pattern_coverage
    before finalizing. For music and audiobook artists, episode_pattern
    is meaningless so the tool isn't registered.
    """
    skill_instructions = load_curate_skill(
        phase="metadata",
        content_type=content_type,
        discography_span_years=discography_span_years,
    )
    agent: Agent[CurateDeps, SeriesMetadata] = Agent(
        model,
        name="curate_metadata",
        # The phase prompt names this tool.
        output_type=ToolOutput(
            SeriesMetadata,
            name="submit_metadata",
            description="Hand in the series metadata. This call is the answer.",
        ),
        instructions=skill_instructions,
        model_settings=get_model_settings("curate", model_name),
        retries={"tools": 2, "output": 2},
        toolsets=[build_agent_tools()],
        capabilities=build_agent_capabilities(),
        end_strategy=END_STRATEGY,
    )

    if content_type in ("music", "audiobook"):
        return agent

    @agent.output_validator
    def _validate_metadata(
        ctx: RunContext[CurateDeps], meta: SeriesMetadata
    ) -> SeriesMetadata:
        """Post-output validation: the pattern was tested and fits."""
        titles = ctx.deps.coverage_titles or ctx.deps.titles
        problem = metadata_problem(
            meta.episode_pattern, titles, checks=ctx.deps._pattern_check_count
        )
        if problem:
            raise ModelRetry(problem)
        return meta

    @agent.tool
    def check_pattern_coverage(
        ctx: RunContext[CurateDeps],
        pattern: str | list[str],
    ) -> PatternCoverageReport:
        """Test a proposed episode_pattern against this series' own titles:
        the albums it ships, or every discovered title for a series that
        ships nothing yet.

        Accepts a single regex or a list of regexes (tried in order,
        first match wins). Use a list when naming conventions changed
        across eras; do NOT merge eras into one broad regex.

        Returns coverage stats. Each pattern's first capture group MUST
        capture a digit string (the episode number). A title can fail
        in two distinct ways:
          - unmatched_regex_samples: no regex found a match at all
          - non_numeric_capture_samples: a regex matched but capture
            group 1 wasn't an integer

        If ``message`` is non-empty, the pattern was rejected (invalid
        regex or missing capture group); fix it and check again.

        Limited to 5 calls per run.
        """
        ctx.deps._pattern_check_count += 1
        if ctx.deps._pattern_check_count > ctx.deps._MAX_PATTERN_CHECKS:
            return PatternCoverageReport(
                limit_reached=True,
                message=f"Maximum {ctx.deps._MAX_PATTERN_CHECKS} pattern checks reached. "
                "Set episode_pattern=None if coverage is below 80%, "
                "or use your best pattern if coverage is acceptable.",
            )
        return _pattern_coverage_report(
            ctx.deps.coverage_titles or ctx.deps.titles, pattern, max_samples=15
        )

    return agent


def shared_page_reference(brand: str) -> str:
    """The reference index's view of a brand, for a run on a shared artist page.

    Whether a batch came out right hung on the model looking the brand
    up, and it did so in one run of three. The lines are a fact the run
    can hand over, like the sibling entries. Empty when the index is not
    configured, does not know the brand or cannot be reached: the run
    goes on without it.
    """
    index = ReferenceIndex()
    if not index.configured:
        return ""
    try:
        series = index.lines_for(brand)
        if series is None:
            return ""
        return format_reference_lines(series, index.without_a_line(series))
    except requests.RequestException:
        return ""


def _build_batch_agent(
    model,
    *,
    model_name: str = "",
    content_type: str = "hoerspiel",
    discography_span_years: int | None = None,
    page_reference: str = "",
) -> Agent[CurateDeps, BatchAnswer]:
    """Agent for processing one batch of albums.

    ``page_reference`` is the reference index's view of the brand for a series
    on a shared page (see shared_page_reference). It goes into the
    instructions, which stay the same for every batch of a run.
    """
    skill_instructions = load_curate_skill(
        phase="batch",
        content_type=content_type,
        discography_span_years=discography_span_years,
    )
    if page_reference:
        skill_instructions = f"{skill_instructions}\n\n{page_reference}"
    agent: Agent[CurateDeps, BatchAnswer] = Agent(
        model,
        name="curate_batch",
        output_type=BatchAnswer,
        instructions=skill_instructions,
        model_settings=get_model_settings("curate", model_name),
        retries={"tools": 2, "output": 2},
        toolsets=[build_agent_tools()],
        capabilities=build_agent_capabilities(),
        end_strategy=END_STRATEGY,
    )

    @agent.output_validator
    def _validate_batch_completeness(
        ctx: RunContext[CurateDeps], result: BatchAnswer
    ) -> BatchAnswer:
        """Every album in the batch must have one decision, and no extras."""
        if not ctx.deps.current_batch_ids:
            return result
        answered = Counter((a.provider, a.id) for a in result.albums)
        batch_ids = ctx.deps.current_batch_ids
        problems = {
            "omitted {n} album(s). Missing: {keys}": batch_ids - answered.keys(),
            "added {n} extra album(s). Extra: {keys}": answered.keys() - batch_ids,
            "answered {n} album(s) twice: {keys}": {
                key for key, count in answered.items() if count > 1
            },
        }
        parts = [
            message.format(
                n=len(keys),
                keys=", ".join(f"{p}:{aid}" for p, aid in sorted(keys)[:5])
                + ("..." if len(keys) > 5 else ""),
            )
            for message, keys in problems.items()
            if keys
        ]
        if parts:
            raise ModelRetry(
                f"Your output does not match the batch exactly. "
                f"{'; '.join(parts)}. "
                f"Return one decision for every album in the batch and no others.",
            )
        return result

    return agent


def _search_included_albums(
    decisions: list["AlbumDecision"],
    query: str,
) -> list[dict]:
    """Search included albums by title keyword (case-insensitive).

    Returns dicts with album_id, provider, title, episode_num for each match.
    Used by the finalize agent to look up album IDs when building
    sub_series proposals and to check numbering state without needing
    get_album_details.
    """
    q = query.lower()
    return [
        {
            "album_id": d.album_id,
            "provider": d.provider,
            "title": d.title,
            "episode_num": d.episode_num,
        }
        for d in decisions
        if d.include and q in d.title.lower()
    ]


def _build_finalize_agent(
    model,
    *,
    model_name: str = "",
    content_type: str = "hoerspiel",
    discography_span_years: int | None = None,
) -> Agent[CurateDeps, FinalizeResult]:
    """Agent for post-batch metadata finalization."""
    skill_instructions = load_curate_skill(
        phase="finalize",
        content_type=content_type,
        discography_span_years=discography_span_years,
    )
    agent: Agent[CurateDeps, FinalizeResult] = Agent(
        model,
        name="curate_finalize",
        # The phase prompt names this tool.
        output_type=ToolOutput(
            FinalizeResult,
            name="finish_finalize",
            description=(
                "Close the finalize phase. Facts and pattern changes have "
                "gone through their tools."
            ),
        ),
        instructions=skill_instructions,
        model_settings=get_model_settings("finalize", model_name),
        retries={"tools": 2, "output": 2},
        toolsets=[build_agent_tools()],
        capabilities=build_agent_capabilities(),
        end_strategy=END_STRATEGY,
    )

    @agent.tool
    def search_included_albums(
        ctx: RunContext[CurateDeps],
        query: str,
    ) -> list[dict]:
        """Search included albums by title keyword (case-insensitive).

        Returns album_id, provider, title, and episode_num for each match.
        Use this to find album_ids for sub_series proposals and to check
        numbering state without needing get_album_details.
        """
        return _search_included_albums(ctx.deps.all_decisions, query)

    @agent.tool
    def search_excluded_albums(
        ctx: RunContext[CurateDeps],
        query: str,
    ) -> list[dict]:
        """Search excluded albums by title keyword (case-insensitive).

        Returns results grouped by title. Each entry has title,
        exclude_reason, and album_ids (list of {album_id, provider}).
        Use this to collect album_ids for sub_series proposals.
        """
        q = query.lower()
        by_title: dict[str, dict] = {}
        for d in ctx.deps.all_decisions:
            if d.include or q not in d.title.lower():
                continue
            if d.title not in by_title:
                by_title[d.title] = {
                    "title": d.title,
                    "exclude_reason": d.exclude_reason,
                    "album_ids": [],
                }
            by_title[d.title]["album_ids"].append(
                {"album_id": d.album_id, "provider": d.provider},
            )
        return sorted(by_title.values(), key=lambda x: x["title"])

    @agent.tool
    def propose_pattern_update(
        ctx: RunContext[CurateDeps],
        patterns: list[str],
    ) -> str:
        """Propose an updated episode_pattern regex.

        Only use if track listings reveal a systematic new format that
        the current pattern doesn't catch. Verify the new pattern
        actually extracts digit/integer episode numbers from album
        titles. Extend the pattern list rather than merging conventions
        into one broad regex. Returns a deterministic impact report
        (coverage delta on included titles, matches on excluded
        titles); read its warnings.
        """
        if not patterns:
            raise ModelRetry("patterns list cannot be empty")
        for p in patterns:
            try:
                compiled = re.compile(p)
            except re.error as e:
                raise ModelRetry(f"invalid regex {p!r}: {e}")
            if compiled.groups < 1:
                raise ModelRetry(f"pattern {p!r}: needs >=1 capture group")

        if ctx.deps.titles:
            check = _compute_pattern_coverage(ctx.deps.titles, patterns)
            if "error" in check:
                raise ModelRetry(check["error"])
            if check["matched"] == 0:
                raise ModelRetry(
                    f"pattern {patterns!r}: didn't match any album titles. "
                    f"Track-name-only patterns are not useful here."
                )

        new_pattern: str | list[str] = (
            patterns[0] if len(patterns) == 1 else list(patterns)
        )
        impact = pattern_update_impact(
            ctx.deps.pattern,
            new_pattern,
            included_titles=[d.title for d in ctx.deps.all_decisions if d.include],
            excluded_titles=[d.title for d in ctx.deps.all_decisions if not d.include],
            frozen=ctx.deps.pattern_from_catalog,
        )
        if impact["rejected"]:
            raise ModelRetry(impact["rejected"])

        ctx.deps.pattern = new_pattern
        return f"Pattern updated to {new_pattern}. {impact['report']}"

    @agent.tool
    def lint_current_curation(
        ctx: RunContext[CurateDeps],
    ) -> list[str]:
        """Run deterministic structural checks on the current curation."""
        partial_curation = curation_from_decisions(
            ctx.deps.all_decisions,
            ctx.deps.pattern,
            series_facts=(
                ctx.deps.proposed_facts.model_dump()
                if ctx.deps.proposed_facts
                else None
            ),
        )
        return lint_curation(partial_curation)

    @agent.tool
    def propose_series_facts(
        ctx: RunContext[CurateDeps],
        era_boundaries: list[EraBoundaryProposal] = [],
        known_gaps: list[KnownGapProposal] = [],
        sub_series: list[SubSeriesProposal] = [],
    ) -> str:
        """Propose structured facts about the series."""
        empty_subs = [p.label for p in sub_series if not p.album_ids]
        if empty_subs:
            raise ModelRetry(
                f"sub_series {empty_subs} have no album_ids. "
                f"Without album_ids, downstream tools can't act on them. "
                f"Use search_included_albums to find matching albums, "
                f"then call propose_series_facts again with album_ids populated."
            )

        existing = ctx.deps.existing_facts
        if ctx.deps.proposed_facts is None:
            ctx.deps.proposed_facts = SeriesFacts()
        accumulated = ctx.deps.proposed_facts
        recorded: list[str] = []
        prov = fact_provenance(by="curate", at=datetime.now(UTC).isoformat())

        all_labels = {e.label for e in existing.era_boundaries} | {
            e.label for e in accumulated.era_boundaries
        }
        for proposal in era_boundaries:
            if proposal.label in all_labels:
                continue
            accumulated.era_boundaries.append(
                EraBoundary(**proposal.model_dump(), **prov),
            )
            recorded.append(f"era: {proposal.label}")
            all_labels.add(proposal.label)

        all_nums: set[int] = set()
        for g in existing.known_gaps:
            all_nums |= g.episode_numbers()
        for g in accumulated.known_gaps:
            all_nums |= g.episode_numbers()
        for proposal in known_gaps:
            prop_nums = set(
                range(proposal.number, (proposal.range_end or proposal.number) + 1)
            )
            if prop_nums & all_nums:
                continue
            accumulated.known_gaps.append(
                KnownGap(**proposal.model_dump(), **prov),
            )
            label = (
                f"{proposal.number}-{proposal.range_end}"
                if proposal.range_end
                else str(proposal.number)
            )
            recorded.append(f"gap: {label}")
            all_nums |= prop_nums

        all_labels = {s.label for s in existing.sub_series} | {
            s.label for s in accumulated.sub_series
        }
        for proposal in sub_series:
            if proposal.label in all_labels:
                continue
            accumulated.sub_series.append(
                SubSeriesFact(**proposal.model_dump(), **prov),
            )
            recorded.append(f"sub: {proposal.label}")
            all_labels.add(proposal.label)

        if not recorded:
            return "No new facts proposed (all already documented or empty)."
        return f"Recorded {len(recorded)} new fact(s): {', '.join(recorded)}"

    return agent


# ── Async core ────────────────────────────────────────────────────────────


async def _run_agent(agent, prompt, deps):
    """Run an agent and return its structured output."""
    return await run_agent(
        agent, prompt, deps, request_limit=200, tally=getattr(deps, "usage", None)
    )


# Fresh-context attempts per batch before the series loses that batch. A
# batch fails on its own, not because of its prompt: Luna omitted one
# of 30 albums on Fünf Freunde batch 3 in two runs and passed the same
# batch in a third; it returned 1 of 30 on Bibi Blocksberg batch 8 and
# passed on the rerun; Kimi K2.5 hit its token limit on Hanni und Nanni
# batch 2. A second attempt starts from a fresh context (the in-run
# output retries keep the failed context, and failed again each time).
# Three fresh-context attempts, like the audit's chunk retry: a batch that
# reasons its output budget away usually passes on a clean retry, and one
# lost batch ends the run.
_BATCH_ATTEMPTS = 3


def dump_curate_failure(
    series_id: str,
    stage: str,
    prompt: str,
    messages: list[ModelMessage],
    exc: BaseException,
) -> Path:
    """Write what the model saw and answered for a stage that failed.

    A failed batch or finalize leaves the run incomplete, so the
    exchange that led there is worth keeping: the exact prompt and
    every request/response, including the retry prompts and what the
    model returned to each. ``stage`` names the file ("batch03",
    "finalize"). Returns the file written.
    """
    path = log_dir() / "curate-failures" / f"{series_id}-{stage}.json"
    path.parent.mkdir(parents=True, exist_ok=True)
    payload = {
        "series_id": series_id,
        "stage": stage,
        "error": describe_failure(exc),
        "prompt": prompt,
        "messages": json.loads(ModelMessagesTypeAdapter.dump_json(messages)),
    }
    path.write_text(json.dumps(payload, indent=1, ensure_ascii=False), encoding="utf-8")
    return path


@contextmanager
def curate_transcript(
    series_key: str, on_progress: Progress
) -> Iterator[tuple[Path, Progress]]:
    """Pass progress lines on and keep a copy in a per-series log file.

    A successful run leaves no failure dump, so without the transcript a
    run that spent a hundred requests could not be read back. The file
    is logs/catalog/curate/<series>-<stamp>.log.
    """
    stamp = datetime.now(UTC).strftime("%Y%m%d-%H%M%S")
    path = log_dir() / "curate" / f"{series_key}-{stamp}.log"
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", encoding="utf-8") as f:

        def tee(msg: str) -> None:
            f.write(msg.rstrip("\n") + "\n")
            f.flush()
            on_progress(msg)

        yield path, tee


def _fmt_elapsed(seconds: float) -> str:
    s = int(seconds)
    if s < 60:
        return f"{s}s"
    return f"{s // 60}m {s % 60:02d}s"


def _dedupe_albums(albums: list[dict]) -> list[dict]:
    """Drop repeated (provider, id) entries, keeping first occurrence.

    Series with multiple artist IDs per provider (e.g. a trio whose
    albums are credited to every member) fetch the same album once per
    artist page.
    """
    seen: set[tuple[str, str]] = set()
    result: list[dict] = []
    for a in albums:
        key = (a["provider"], a["id"])
        if key in seen:
            continue
        seen.add(key)
        result.append(a)
    return result


def _discovery_album_dict(provider_name: str, album) -> dict:
    """Convert a provider Album to the dict shape the curate flow uses.

    album_type (album/single/ep/compilation, the store's own label) is
    part of the batch prompt: it lets the agent tell artist-own primary
    albums from repackaged compilations and EPs from singles.
    """
    return {
        "provider": provider_name,
        "id": album.id,
        "name": album.name,
        "release_date": album.release_date,
        "total_tracks": album.total_tracks,
        "album_type": album.album_type,
        "image_url": album.image_url,
        "barcode": album.barcode,
    }


def _fill_barcodes(albums: list[dict], details: dict[str, Album]) -> None:
    """Give each discovered album the barcode of its full record, keyed
    ``provider:id`` in ``details``. Spotify's artist page lists none."""
    for a in albums:
        detail = details.get(f"{a['provider']}:{a['id']}")
        if not a.get("barcode") and detail is not None:
            a["barcode"] = detail.barcode


def keep_unlisted_albums(
    all_albums: list[dict],
    providers: list[CatalogProvider],
    entry: "CatalogEntry | None",
    *,
    unlisted: Sequence[str],
    on_progress: Progress,
) -> tuple[list[dict], list[str]]:
    """Carry albums the artist page does not list, while they exist.

    A provider can drop an album from the artist page and keep serving
    it by id (Spotify, Volker Rosin, 2026-09-30), and some albums no page
    lists at all (Benjamin Blümchen's Folge 39 on Apple Music). So the
    albums the entry ships and the ``provider:album_id`` refs the
    curation keeps in ``unlisted`` are looked up when discovery misses
    them. One that exists joins the discovered albums, and preseed
    carries its decision. One the provider no longer knows is dropped.
    One that cannot be checked is returned as an error that makes the
    run incomplete. Returns the albums and those errors.
    """
    listed = {(a["provider"], a["id"]) for a in all_albums}
    kept = list(all_albums)
    errors: list[str] = []
    for provider in providers:
        cfg = entry.providers.get(provider.name) if entry is not None else None
        known = [x["id"] for x in cfg.albums] if cfg else []
        for ref in unlisted:
            name, _, album_id = ref.partition(":")
            if name == provider.name:
                known.append(album_id)
        missing = [i for i in dict.fromkeys(known) if (provider.name, i) not in listed]
        if not missing:
            continue
        batch = provider.albums_by_ids(missing)
        kept.extend(_discovery_album_dict(provider.name, a) for a in batch.albums)
        found = {a.id for a in batch.albums}
        gone = [i for i in missing if i not in found and i not in batch.unverified]
        if batch.albums:
            on_progress(
                f"  [{provider.name}] Kept {len(batch.albums)} album(s) the "
                f"artist page does not list but that still exist"
            )
        if gone:
            on_progress(
                f"  [{provider.name}] Dropped {len(gone)} album(s) the "
                f"provider no longer knows: {', '.join(gone)}"
            )
        if batch.unverified:
            errors.append(
                f"{provider.name}: could not check album(s) "
                f"{', '.join(batch.unverified)}"
            )
    return kept, errors


async def _run_with_retry(
    coro_factory,
    *,
    phase: str = "",
    on_progress: Progress = _noop,
):
    return await run_with_rate_limit_retry(
        coro_factory,
        phase=phase,
        # The per-batch/phase timeout is an operation deadline, not a
        # transient blip: replaying a 3600 s timeout 12 times with
        # backoff could park one batch for close to a day. It counts
        # as one failed fresh-context attempt instead.
        retry_timeout=False,
        on_progress=on_progress,
    )


@dataclass
class DiscoveryResult:
    """Result of the provider discovery step in _run_large."""

    all_albums: list[dict]
    artist_ids: dict[str, list[str]]
    provider_errors: list[str]
    incomplete: bool


async def _run_discovery(
    query: str,
    providers: list[CatalogProvider],
    *,
    known_artist_ids: dict[str, list[str]] | None = None,
    no_artist_page: Mapping[str, str] | None = None,
    on_progress: Progress = _noop,
) -> DiscoveryResult:
    """Discover albums for each configured/searched artist.

    A provider in ``no_artist_page`` is not searched: the catalog says it
    has no artist page for the series, and every artist of the name there
    is someone else. Its shipped albums are kept by id afterwards.

    Returns the raw discovery albums, the chosen artist ids, any
    provider errors, and whether the run should be considered
    incomplete (e.g. one provider returned zero albums while another
    returned some).
    """
    on_progress("\n== Discovery ==\n")

    all_albums: list[dict] = []
    artist_ids: dict[str, list[str]] = {}
    known_artist_ids = known_artist_ids or {}
    provider_errors: list[str] = []
    provider_album_counts: dict[str, int] = {}

    for p in providers:
        known = known_artist_ids.get(p.name) or []
        reason = (no_artist_page or {}).get(p.name)
        if reason and not known:
            on_progress(f"  [{p.name}] no artist page: {reason}")
            continue
        try:
            if known:
                for aid in known:
                    artist_ids.setdefault(p.name, []).append(aid)
                    albums = p.artist_albums(aid)
                    on_progress(
                        f"  [{p.name}] canonical artist: [{aid}] -> {len(albums)} albums",
                    )
                    all_albums.extend(_discovery_album_dict(p.name, a) for a in albums)
                    provider_album_counts[p.name] = provider_album_counts.get(
                        p.name, 0
                    ) + len(albums)
                continue

            artists = p.search_artists(query)
            if not artists:
                on_progress(f"  [{p.name}] No artist found")
                continue

            artist = artists[0]
            artist_ids.setdefault(p.name, []).append(artist.id)
            if len(artists) > 1:
                others = ", ".join(a.name for a in artists[1:4])
                on_progress(
                    f"  [{p.name}] chose {artist.name} "
                    f"[{artist.id}] (also matched: {others})",
                )
            else:
                on_progress(
                    f"  [{p.name}] Artist: {artist.name} [{artist.id}]",
                )

            albums = p.artist_albums(artist.id)
            all_albums.extend(_discovery_album_dict(p.name, a) for a in albums)
            on_progress(f"  [{p.name}] {len(albums)} albums")
            provider_album_counts[p.name] = len(albums)
        except Exception as e:
            err = describe_failure(e)
            on_progress(f"  [{p.name}] Discovery failed: {err}")
            provider_errors.append(f"{p.name}: {err}")

    incomplete = bool(provider_errors)
    if not incomplete and provider_album_counts:
        max_count = max(provider_album_counts.values())
        for name, count in provider_album_counts.items():
            if count == 0 and max_count > 0:
                incomplete = True
                provider_errors.append(
                    f"{name}: 0 albums while another provider has {max_count}"
                )

    if incomplete:
        on_progress(
            f"  Curation marked incomplete: {'; '.join(provider_errors)}",
        )

    fetched = len(all_albums)
    all_albums = _dedupe_albums(all_albums)
    if len(all_albums) < fetched:
        on_progress(
            f"  Deduplicated {fetched - len(all_albums)} albums shared "
            f"across artist pages",
        )

    on_progress(
        f"\n  Total: {len(all_albums)} albums across {len(providers)} providers\n"
    )

    return DiscoveryResult(
        all_albums=all_albums,
        artist_ids=artist_ids,
        provider_errors=provider_errors,
        incomplete=incomplete,
    )


async def _run_large(
    query: str,
    providers: list[CatalogProvider],
    *,
    model_name: str,
    api_key: str,
    timeout: int,
    existing_curation: dict | None = None,
    content_type: str = "hoerspiel",
    known_artist_ids: dict[str, list[str]] | None = None,
    existing_facts: SeriesFacts,
    series_id: str | None = None,
    on_progress: Progress = _noop,
) -> CuratedSeries:
    model = build_model(model_name, api_key)

    catalog_entry = lookup_catalog_entry(series_id) if series_id else None
    discovery = await _run_discovery(
        query,
        providers,
        known_artist_ids=known_artist_ids,
        no_artist_page={
            p.name: reason
            for p in providers
            if catalog_entry and (reason := catalog_entry.no_artist_page(p.name))
        },
        on_progress=on_progress,
    )
    artist_ids = discovery.artist_ids
    provider_errors = discovery.provider_errors
    incomplete = discovery.incomplete
    all_albums, unchecked = keep_unlisted_albums(
        discovery.all_albums,
        providers,
        catalog_entry,
        unlisted=(existing_curation or {}).get("unlisted_albums", []),
        on_progress=on_progress,
    )
    on_page = {(a["provider"], a["id"]) for a in discovery.all_albums}
    unlisted_albums = [
        f"{a['provider']}:{a['id']}"
        for a in all_albums
        if (a["provider"], a["id"]) not in on_page
    ]
    if unchecked:
        provider_errors.extend(unchecked)
        incomplete = True

    # The catalog knows which other entries live on these artist pages;
    # the batch prompt states them so sibling albums are not guessed at.
    sibling_titles = sibling_series(series_id, artist_ids, load_catalog())
    if sibling_titles:
        on_progress(
            f"  Sibling entries on these artist pages: {', '.join(sibling_titles)}\n"
        )
    line_of = _root_title(catalog_entry)
    # A series with split-off lines is told which albums they saw and left,
    # so it does not hand one back to a line that passed on it.
    left_by_lines = albums_left_by_lines(series_id)

    # -- Step 2a: Pre-fetch full album details
    on_progress("  Pre-fetching album details...")
    prefetch_details: dict[str, dict] = {}
    full_records: dict[str, Album] = {}
    for provider in providers:
        ids = [a["id"] for a in all_albums if a["provider"] == provider.name]
        if not ids:
            continue
        for album_id, detail in provider.album_details_many(ids).items():
            prefetch_details[f"{provider.name}:{album_id}"] = album_to_dict(detail)
            full_records[f"{provider.name}:{album_id}"] = detail
    _fill_barcodes(all_albums, full_records)
    on_progress(f"  -> {len(prefetch_details)} albums with full metadata\n")

    # -- Step 2: Metadata extraction
    t_overall = time.monotonic()
    t0 = time.monotonic()
    on_progress("== Metadata ==\n")

    all_titles = [a["name"] for a in all_albums]
    years = []
    for a in all_albums:
        rd = a.get("release_date")
        if rd and len(str(rd)) >= 4 and str(rd)[:4].isdigit():
            years.append(int(str(rd)[:4]))
    discography_span_years = (max(years) - min(years)) if len(years) >= 2 else None

    entry_pattern = catalog_entry.episode_pattern if catalog_entry else None
    meta_deps = CurateDeps(
        providers=providers,
        titles=all_titles,
        coverage_titles=coverage_titles(catalog_entry, all_titles),
        on_progress=on_progress,
    )
    if catalog_entry is not None and entry_pattern:
        # Name and pattern are the catalog's, the agent would only add notes.
        meta = _metadata_of_entry(catalog_entry, existing_curation)
        on_progress("  The catalog holds the series and its pattern.\n")
    else:
        metadata_agent = _build_metadata_agent(
            model,
            model_name=model_name,
            content_type=content_type,
            discography_span_years=discography_span_years,
        )
        sample_lines = "\n".join(
            f"  - {a['name']} | {a['total_tracks']} tracks | "
            f"{a.get('release_date') or '?'}"
            for a in _stratified_sample(all_albums, 40)
        )
        metadata_prompt = build_metadata_prompt(
            query=query,
            provider_list=", ".join(f"{k}: {v}" for k, v in artist_ids.items()),
            sample_lines=sample_lines,
            series_id=catalog_entry.id if catalog_entry else None,
            line_of=line_of,
            sibling_titles=sibling_titles,
            shipped_titles=shipped_titles(catalog_entry),
        )
        meta = await _run_with_retry(
            lambda: asyncio.wait_for(
                _run_agent(metadata_agent, metadata_prompt, deps=meta_deps),
                timeout=timeout,
            ),
            phase="metadata",
            on_progress=on_progress,
        )
        if catalog_entry is not None:
            _name_as_catalog(meta, catalog_entry, on_progress)

    # Discovery artist IDs are the ground truth. The metadata model no
    # longer has access to provider_artist_ids so it cannot override
    # them; if we later need to add an id discovered by the model, it
    # must go through a tool gated by provider.artist_exists().
    provider_artist_ids: dict[str, list[str]] = artist_ids

    on_progress(
        f"  id={meta.id}  title={meta.title!r}  "
        f"pattern={meta.episode_pattern}  age={meta.age_note}\n",
    )
    on_progress(f"  ({_fmt_elapsed(time.monotonic() - t0)})\n")
    usage_after_metadata = usage_summary(meta_deps.usage)

    # -- Step 3: Batched curation
    all_discovered = all_albums  # full list for cover cache
    all_decisions, all_albums = _preseed_decisions(all_albums, existing_curation)
    if series_id:
        owners = catalog_album_owners(load_catalog(), series_id)
        named = _name_catalog_owners(all_decisions, owners)
        claimed, all_albums = _route_to_catalog_owners(all_albums, owners)
        all_decisions.extend(claimed)
        if named or claimed:
            on_progress(
                f"  Albums other catalog series ship: {len(claimed)} settled as "
                f"theirs, {named} carried exclusion(s) now name their owner.\n"
            )
    if catalog_entry is not None:
        routed, all_albums = _route_by_family_patterns(
            all_albums, catalog_entry, load_catalog()
        )
        if routed:
            all_decisions.extend(routed)
            on_progress(
                f"  Routed {len(routed)} album(s) by the family's episode patterns.\n"
            )
    total_inc = sum(1 for d in all_decisions if d.include)
    total_exc = sum(1 for d in all_decisions if not d.include)
    if all_decisions:
        on_progress(
            f"  Carried forward {len(all_decisions)} decisions from "
            f"prior run ({total_inc} included, {total_exc} excluded). "
            f"{len(all_albums)} albums remaining.\n",
        )

    batches = [
        all_albums[i : i + _BATCH_SIZE] for i in range(0, len(all_albums), _BATCH_SIZE)
    ]

    orphan_ids: list[str] = []
    t_curation = time.monotonic()
    on_progress(
        f"== Curation == {len(all_albums)} albums in "
        f"{len(batches)} batches of <={_BATCH_SIZE}\n",
    )

    if not all_albums:
        on_progress("  All albums already decided, skipping batches.\n")
    page_reference = ""
    if sibling_titles or line_of:
        page_reference = shared_page_reference(line_of or meta.title)
        if page_reference:
            on_progress(
                f"  Shared page: the reference index's lines for "
                f"{line_of or meta.title!r} go into the batch instructions.\n"
            )
    batch_agent = _build_batch_agent(
        model,
        model_name=model_name,
        content_type=content_type,
        discography_span_years=discography_span_years,
        page_reference=page_reference,
    )
    shared_deps = CurateDeps(
        providers=providers,
        pattern=meta.episode_pattern,
        pattern_from_catalog=bool(entry_pattern),
        titles=all_titles,
        seen_details=prefetch_details,
        on_progress=on_progress,
        usage=meta_deps.usage,
    )

    # Whether a box's episodes also exist on their own is a page-wide fact
    # that no batch of 30 can see.
    run_facts = range_facts(
        all_discovered, shared_deps.pattern, numbers_released_alone(all_decisions)
    )

    for batch_num, batch in enumerate(batches, 1):
        prompt = batch_prompt(
            batch,
            all_decisions,
            series_title=meta.title,
            pattern=shared_deps.pattern,
            seen_details=shared_deps.seen_details,
            run_facts=run_facts,
            sibling_titles=sibling_titles,
            line_of=line_of,
            left_by_lines=left_by_lines,
            batch_num=batch_num,
            n_batches=len(batches),
        )

        shared_deps.current_batch_ids = {(a["provider"], a["id"]) for a in batch}
        t_batch = time.monotonic()
        try:
            answer: BatchAnswer = await run_with_attempts(
                lambda p=prompt: _run_with_retry(
                    lambda: asyncio.wait_for(
                        _run_agent(batch_agent, p, shared_deps),
                        timeout=timeout,
                    ),
                    phase=f"batch {batch_num}/{len(batches)}",
                    on_progress=on_progress,
                ),
                attempts=_BATCH_ATTEMPTS,
                label=f"Batch {batch_num}/{len(batches)}",
                on_progress=on_progress,
                on_failure=lambda _attempt, exc, messages: dump_curate_failure(
                    meta.id,
                    f"batch{batch_num:02d}",
                    prompt,
                    messages,
                    exc,
                ),
            )
        except Exception as exc:
            # A lost batch means the albums in it stay undecided. The run
            # comes out incomplete, which blocks apply; the next run
            # re-queues them through the batch loop.
            on_progress(f"  Saving {len(all_decisions)} partial results.\n")
            incomplete = True
            provider_errors.append(
                f"batch {batch_num}/{len(batches)}: {describe_failure(exc)}"
            )
            break

        decided, dropped = decisions_from_answer(
            answer,
            batch,
            pattern=shared_deps.pattern,
            decided_by=model_name,
            on_progress=on_progress,
        )
        orphan_ids.extend(dropped)

        n_inc = sum(1 for d in decided if d.include)
        n_exc = len(decided) - n_inc
        total_inc += n_inc
        total_exc += n_exc

        batch_elapsed = _fmt_elapsed(time.monotonic() - t_batch)
        on_progress(
            f"  Batch {batch_num}/{len(batches)}: "
            f"+{n_inc} -{n_exc}  "
            f"(total: {total_inc} included, {total_exc} excluded) "
            f"[{batch_elapsed}]",
        )

        all_decisions.extend(decided)

    curation_elapsed = _fmt_elapsed(time.monotonic() - t_curation)
    usage_after_batches = usage_summary(shared_deps.usage)
    on_progress(
        f"\n  Total: {total_inc} included  "
        f"{total_exc} excluded  [{curation_elapsed}]\n",
    )

    final_pattern = shared_deps.pattern
    if shared_deps.pattern_revisions and final_pattern is not None:
        on_progress(
            f"  Pattern revised mid-run: {meta.episode_pattern!r} "
            f"-> {final_pattern!r}\n",
        )

    # Undecided albums (dropped by the model or lost to a failed batch)
    # are left absent. They make the run incomplete, which blocks apply.
    # On the next run _preseed_decisions carries forward whatever was
    # decided and re-queues the rest naturally.
    settle_batch_decisions(
        all_decisions,
        discovered=all_discovered,
        pattern=final_pattern,
        entry=catalog_entry,
        line_of=line_of,
        series_names=_series_names(meta, catalog_entry),
        seen_details=shared_deps.seen_details,
        prior_albums=(existing_curation or {}).get("albums", []),
        content_type=content_type,
        on_progress=on_progress,
    )

    # -- Finalize metadata: facts discovery + episode extraction
    t_finalize = time.monotonic()
    final_pattern = shared_deps.pattern
    proposed_facts: SeriesFacts | None = None
    if content_type not in ("music", "audiobook"):
        # Only include era evidence when no era_boundaries exist yet.
        # When eras are already documented, the agent wastes 20-30 tool
        # calls re-investigating collisions it can't resolve. The
        # existing eras are shown in the facts section; the agent can
        # still propose genuinely new eras if it discovers them.
        era_evidence = (
            [] if existing_facts.era_boundaries else era_evidence_lines(all_decisions)
        )

        analysis_lines: list[str] = []
        if all_decisions:
            partial_curation = curation_from_decisions(
                all_decisions, shared_deps.pattern
            )
            analysis = analyze_series(partial_curation)
            if analysis.get("gaps"):
                analysis_lines.append(
                    f"Gaps: {len(analysis['gaps'])} missing episodes "
                    f"({analysis['gaps']})"
                )
            dupes = analysis.get("duplicates_within_provider") or []
            if dupes:
                by_prov: dict[str, list[int]] = {}
                for d in dupes:
                    by_prov.setdefault(d["provider"], []).append(d["episode_num"])
                for prov, eps in by_prov.items():
                    analysis_lines.append(
                        f"Duplicates on {prov}: episodes {sorted(eps)}"
                    )
            xpc = analysis.get("cross_provider_coverage") or {}
            missing_per = xpc.get("missing_per_provider") or {}
            for prov, missing_eps in missing_per.items():
                if missing_eps:
                    analysis_lines.append(f"{prov} missing: {missing_eps}")
            if analysis.get("outliers"):
                analysis_lines.append(
                    f"Outlier title shapes: {len(analysis['outliers'])}"
                )
            pc = analysis.get("pattern_coverage")
            if isinstance(pc, dict):
                analysis_lines.append(f"Pattern coverage: {pc['percentage']}%")

        sub_bleed_titles, sub_bleed_records = _split_candidates(
            all_decisions, catalog_entry
        )
        has_sub_bleed = bool(sub_bleed_titles)
        if has_sub_bleed:
            analysis_lines.append(
                f"Sub-series exclusions: {len(sub_bleed_titles)} unique "
                f"titles excluded as sub_series_bleed or sub_series."
            )

        needs_finalize = bool(era_evidence) or has_sub_bleed
        if needs_finalize:
            facts_lines = existing_facts_lines(existing_facts)

            header_parts: list[str] = []
            if era_evidence:
                header_parts.append("era evidence found")
            if has_sub_bleed:
                header_parts.append(
                    f"{len(sub_bleed_titles)} sub-series exclusions to evaluate for splits"
                )
            header = (
                f"== Finalize == {' AND '.join(header_parts)}. "
                f"Inspecting track listings and proposing facts...\n"
            )
            on_progress(header)

            finalize_agent = _build_finalize_agent(
                model,
                model_name=model_name,
                content_type=content_type,
                discography_span_years=discography_span_years,
            )

            # Build a concise work-item summary so the agent
            # knows exactly what to focus on.
            work_items: list[str] = []
            if era_evidence:
                work_items.append(
                    "- Era evidence: propose era_boundaries from flagged albums"
                )
            elif existing_facts.era_boundaries and era_evidence_lines(all_decisions):
                work_items.append(
                    f"- Era: {len(existing_facts.era_boundaries)} era_boundaries "
                    f"already documented, skip Step 2"
                )
            if has_sub_bleed:
                work_items.append(render_sub_series_exclusions(sub_bleed_records))

            prompt_parts: list[str] = [
                f"Series: {meta.title!r}",
                f"Episode pattern: {shared_deps.pattern}",
            ]
            if work_items:
                prompt_parts.append("## Work items\n" + "\n".join(work_items))
            prompt_parts.extend(
                [
                    "",
                    "\n".join(facts_lines),
                    "",
                    "\n".join(era_evidence),
                ]
            )
            if analysis_lines:
                prompt_parts.append(
                    "### Structural analysis (deterministic)\n"
                    + "\n".join(analysis_lines)
                )
            finalize_prompt = "\n".join(prompt_parts)
            finalize_deps = CurateDeps(
                providers=providers,
                seen_details=shared_deps.seen_details,
                pattern=shared_deps.pattern,
                titles=all_titles,
                existing_facts=existing_facts,
                all_decisions=all_decisions,
                on_progress=on_progress,
                usage=shared_deps.usage,
            )
            try:
                closing = await run_with_attempts(
                    lambda: _run_with_retry(
                        lambda: asyncio.wait_for(
                            _run_agent(
                                finalize_agent,
                                finalize_prompt,
                                finalize_deps,
                            ),
                            timeout=timeout,
                        ),
                        phase="finalize",
                        on_progress=on_progress,
                    ),
                    attempts=1,
                    label="Finalize",
                    on_progress=on_progress,
                    on_failure=lambda _attempt, exc, messages: dump_curate_failure(
                        meta.id, "finalize", finalize_prompt, messages, exc
                    ),
                )
                if line := _finalize_notes_line(closing):
                    on_progress(line)
                # Pattern updates are side effects of the
                # propose_pattern_update tool; the output field is gone.
                if finalize_deps.pattern != shared_deps.pattern:
                    shared_deps.pattern = finalize_deps.pattern
                    shared_deps.pattern_revisions.append(finalize_deps.pattern)
                    on_progress(
                        f"  Finalize proposed pattern update -> "
                        f"{finalize_deps.pattern}\n",
                    )
                proposed_facts = finalize_deps.proposed_facts
                if proposed_facts:
                    n_new = (
                        len(proposed_facts.era_boundaries)
                        + len(proposed_facts.known_gaps)
                        + len(proposed_facts.sub_series)
                    )
                    if n_new:
                        on_progress(
                            f"  Finalize proposed {n_new} new fact(s)\n",
                        )
            except Exception as exc:
                incomplete = True
                err = describe_failure(exc)
                provider_errors.append(f"finalize: {err}")
                on_progress(
                    f"  Finalize phase failed: {err}. "
                    f"Proceeding with batch results (marked incomplete).\n",
                )

        final_pattern = shared_deps.pattern
        if shared_deps.pattern_revisions and final_pattern is not None:
            re_extracted = _reextract_episode_numbers(all_decisions, final_pattern)
            if re_extracted:
                on_progress(
                    f"  Pattern revised: {meta.episode_pattern!r} "
                    f"-> {final_pattern!r}. Re-extracted {re_extracted} episode "
                    f"numbers across all batches.\n",
                )

    # Merge existing + proposed facts, deduped by natural key.
    merged_facts = _drop_proposals_for_existing_lines(
        merge_facts(existing_facts, proposed_facts),
        catalog_entry,
        load_catalog(),
        on_progress,
    )

    # With the eras known, same-provider duplicates are settled by fact.
    eras = merged_facts.era_boundaries if merged_facts else []
    before = sum(1 for d in all_decisions if d.include)
    all_decisions = _settle_same_provider_duplicates(
        all_decisions, eras, series_names=_series_names(meta, catalog_entry)
    )
    total_inc = sum(1 for d in all_decisions if d.include)
    total_exc = len(all_decisions) - total_inc
    if total_inc < before:
        on_progress(
            f"  Settled {before - total_inc} same-provider duplicate(s) by era fact.\n"
        )

    on_progress(f"  Finalize: {_fmt_elapsed(time.monotonic() - t_finalize)}\n")

    overall = _fmt_elapsed(time.monotonic() - t_overall)
    usage_total = usage_summary(shared_deps.usage)
    usage_by_phase = {
        "metadata": usage_after_metadata,
        "batches": usage_delta(usage_after_metadata, usage_after_batches),
        "finalize": usage_delta(usage_after_batches, usage_total),
    }
    on_progress(
        f"\n== Done == {total_inc} included, {total_exc} excluded [{overall}] "
        f"{shared_deps.usage.requests} requests, "
        f"{shared_deps.usage.input_tokens} in / "
        f"{shared_deps.usage.output_tokens} out tokens\n"
    )
    for phase, u in usage_by_phase.items():
        on_progress(
            f"  {phase}: {u['requests']} requests, "
            f"{u['input_tokens']} in / {u['output_tokens']} out\n"
        )

    write_cover_cache(meta.id, all_discovered)

    return CuratedSeries(
        id=meta.id,
        title=meta.title,
        aliases=meta.aliases,
        episode_pattern=final_pattern,
        albums=all_decisions,
        provider_artist_ids=provider_artist_ids,
        age_note=meta.age_note,
        curator_notes=meta.curator_notes,
        series_facts=merged_facts or SeriesFacts(),
        incomplete=incomplete,
        incomplete_reason="; ".join(provider_errors) if incomplete else "",
        curated_by=model_name,
        usage=usage_total,
        usage_by_phase=usage_by_phase,
        orphan_ids=orphan_ids,
        unlisted_albums=unlisted_albums,
    )


# ── Save / display ────────────────────────────────────────────────────────


def write_cover_cache(series_id: str, albums: list[dict]) -> None:
    """Write album_id -> image_url mapping to the gitignored cover cache.

    Accepts the raw album dicts from discovery (key: "id") or curation
    JSON (key: "album_id"). Skips albums without an image_url.
    """
    covers = {}
    for a in albums:
        album_id = a.get("album_id") or a.get("id")
        url = a.get("image_url", "")
        if album_id and url:
            covers[album_id] = url
    if not covers:
        return
    cache = cover_cache_dir()
    cache.mkdir(parents=True, exist_ok=True)
    safe_write_json(cover_cache_path(series_id), covers)


def save_curation(
    series: CuratedSeries,
    on_progress: Progress = _noop,
) -> Path:
    """Persist curate's findings into the curation JSON.

    Reads the existing file (if any) and overwrites only curate-owned
    fields. Anything we don't touch (review/audit block, future fields)
    is naturally preserved.

    Raises ValueError if the existing file is corrupt.
    """
    path = curation_path(series.id)
    path.parent.mkdir(parents=True, exist_ok=True)

    data: dict = {}
    if path.exists():
        try:
            data = json.loads(path.read_text())
        except (OSError, json.JSONDecodeError) as exc:
            raise ValueError(
                f"Refusing to overwrite unreadable curation file: {path}. "
                f"Error: {type(exc).__name__}: {exc}. "
                f"This file may contain approved audit state. "
                f"Inspect it before re-curating."
            ) from exc

    old_albums = data.get("albums", [])
    new_album_ids = {a.album_id for a in series.albums}
    old_album_ids = {a.get("album_id") for a in old_albums if a.get("album_id")}
    if old_album_ids and new_album_ids != old_album_ids:
        on_progress(
            f"  Album set changed ({len(old_album_ids)} -> {len(new_album_ids)})."
        )

    # Any re-curation invalidates the prior audit: the agent may have
    # changed include/exclude decisions, episode numbers, or facts even
    # when the album ID set is identical. Clearing forces re-audit.
    data.pop("review", None)

    # series.json decides the family; the audit reads it from here.
    entry = lookup_catalog_entry(series.id)
    if entry is not None:
        if entry.split_from:
            data["split_from"] = entry.split_from
        else:
            data.pop("split_from", None)

    data.update(
        {
            "id": series.id,
            "title": series.title,
            "content_type": series.content_type,
            "aliases": series.aliases,
            "episode_pattern": series.episode_pattern,
            "provider_artist_ids": series.provider_artist_ids,
            "age_note": series.age_note,
            "curator_notes": series.curator_notes,
            "series_facts": series.series_facts.model_dump(),
            "regression_flags": series.regression_flags,
            "curated_at": datetime.now(UTC).isoformat(),
            "albums": [a.model_dump() for a in series.albums],
            "incomplete": series.incomplete,
            "incomplete_reason": series.incomplete_reason,
            "curated_by": series.curated_by,
            "usage": series.usage,
            "usage_by_phase": series.usage_by_phase,
            "orphan_ids": series.orphan_ids,
            "unlisted_albums": series.unlisted_albums,
        }
    )

    canonicalize(data)
    safe_write_json(path, data)
    return path


# ── Utility functions ─────────────────────────────────────────────────────


def resolve_content_type(
    entry_content_type: str | None,
    entry_has_pattern: bool,
    existing_content_type: str | None,
) -> Literal["hoerspiel", "music", "audiobook"]:
    """Decide the content_type for curation.

    series.json is canonical: an explicit content_type there wins.
    """
    if entry_content_type in ("hoerspiel", "music", "audiobook"):
        return entry_content_type  # type: ignore[return-value]
    if entry_content_type is not None:
        raise ValueError(
            f"unknown content_type {entry_content_type!r} in series.json. "
            f"Use one of: hoerspiel, music, audiobook.",
        )
    if entry_has_pattern:
        return "hoerspiel"
    if existing_content_type in ("hoerspiel", "music", "audiobook"):
        return existing_content_type  # type: ignore[return-value]
    if existing_content_type is not None:
        raise ValueError(
            f"unknown content_type {existing_content_type!r} in existing "
            f"curation. Use one of: hoerspiel, music, audiobook.",
        )
    return "hoerspiel"


def existing_facts_lines(facts: SeriesFacts) -> list[str]:
    """The series' existing facts as the finalize prompt lists them."""
    lines: list[str] = []
    if facts.era_boundaries:
        lines.append("Existing era_boundaries:")
        lines.extend(
            f"  - {e.label}: {e.release_date_range}" for e in facts.era_boundaries
        )
    if facts.known_gaps:
        lines.append("Existing known_gaps:")
        for g in facts.known_gaps:
            label = f"{g.number}-{g.range_end}" if g.range_end else str(g.number)
            lines.append(f"  - Episode {label}: {g.reason}")
    if facts.sub_series:
        lines.append("Existing sub_series:")
        lines.extend(f"  - {s.label}: {s.reason}" for s in facts.sub_series)
    return lines or ["Existing facts: (none)"]


_ERA_NOTE = re.compile(r"\bera\b", re.IGNORECASE)


def era_evidence_lines(decisions: list["AlbumDecision"]) -> list[str]:
    """The finalize section listing the batch phase's era collisions.

    An included, numbered album whose notes name an era (the word, not a
    substring of "several" or "literary") is evidence. Without any, no
    section: an announced list with nothing under it sent finalize
    searching for it.
    """
    by_provider: dict[str, list[tuple[int, str, str]]] = {}
    for d in decisions:
        if (
            not d.include
            or d.episode_num is None
            or not _ERA_NOTE.search(d.notes or "")
        ):
            continue
        by_provider.setdefault(d.provider, []).append(
            (d.episode_num, d.title, d.release_date or "?")
        )
    if not by_provider:
        return []
    lines = [
        "### Batch-phase era evidence (consider before proposing facts)",
        "The batch phase flagged the following albums as era "
        "collisions (same episode number, different title / "
        "release date). Group them into distinct eras by "
        "release_date and title pattern, then propose era_boundary "
        "facts. Look for ~3 distinct clusters (e.g. 1977 classics, "
        "2015 CGI reboot, 2025 continuation).",
    ]
    for prov, items in sorted(by_provider.items()):
        items.sort(key=lambda x: x[0])
        lines.append(f"  {prov} ({len(items)} albums):")
        for ep, title, date in items:
            lines.append(f"    ep {ep} | {date} | {title}")
    lines.append("")
    return lines


def coverage_titles(entry: "CatalogEntry | None", discovered: list[str]) -> list[str]:
    """The titles an episode pattern is measured against.

    A series that ships albums is measured against those: on a shared
    artist page most titles belong to other series, and a pattern for
    the series' own line could never cover them. A series that ships
    nothing yet has no own line to go by and is measured against every
    discovered title.
    """
    return shipped_titles(entry) or discovered


def shipped_titles(entry: "CatalogEntry | None") -> list[str]:
    """The titles of the albums a catalog entry ships, on every provider."""
    if entry is None:
        return []
    return [a.get("title", "") for cfg in entry.providers.values() for a in cfg.albums]


def metadata_problem(
    pattern: str | list[str] | None, titles: list[str], *, checks: int
) -> str | None:
    """Why proposed metadata is sent back to the agent, or None.

    A proposed pattern must have been tested and must cover at least
    MIN_PATTERN_COVERAGE of the titles it is measured against. No
    pattern (named titles) needs neither.
    """
    if not pattern:
        return None
    if checks == 0:
        return (
            "You must call check_pattern_coverage with your proposed "
            "episode_pattern before returning. If titles genuinely carry "
            "no episode numbers, set episode_pattern=None."
        )
    matched = sum(1 for t in titles if extract_episode(pattern, t) is not None)
    coverage = matched / len(titles) if titles else 0
    if coverage < MIN_PATTERN_COVERAGE:
        return (
            f"Coverage only {coverage:.0%} ({matched}/{len(titles)}). "
            f"Legitimate episodes are being missed. Add a new regex pattern "
            f"that matches the unmatched titles, or set episode_pattern=None "
            f"if this series truly has no numbered episodes."
        )
    return None


def _carry_facts(
    catalog_facts: "SeriesFacts | None", existing_curation: dict | None
) -> "SeriesFacts":
    """Facts a re-curation starts from: the frozen series.json facts
    plus the prior curation's, series.json winning on conflict.

    Re-curation is an incremental update, not a rediscovery from
    scratch. A series without any facts starts from empty facts, never
    from None.
    """
    return (
        merge_facts(catalog_facts, facts_from_curation(existing_curation))
        or SeriesFacts()
    )


def load_existing_facts(entry) -> SeriesFacts:
    """Load frozen facts from a CatalogEntry, if any."""
    if entry.series_facts:
        return SeriesFacts.model_validate(entry.series_facts)
    return SeriesFacts()


def lock_series_id(
    series: CuratedSeries,
    canonical_id: str | None,
    on_progress: Progress = _noop,
) -> CuratedSeries:
    """Force ``series.id`` to the canonical value when one is known."""
    if canonical_id and series.id != canonical_id:
        on_progress(
            f"  Locked id to canonical: {series.id!r} -> "
            f"{canonical_id!r} (model output overridden by series.json)",
        )
        series.id = canonical_id
    return series


# ── Top-level library functions ───────────────────────────────────────────


@dataclass
class CurateOneResult:
    """Result of curating a single series."""

    ok: bool = True
    series: CuratedSeries | None = None
    path: Path | None = None
    error: str | None = None


@dataclass
class CurateAllResult:
    """Result of curating all series in the catalog."""

    total: int = 0
    succeeded: int = 0
    skipped: int = 0
    failed: int = 0
    failed_ids: list[str] = field(default_factory=list)


@dataclass
class CurateEntryPrepared:
    """Everything curate_one needs, resolved from the catalog entry.

    One place decides how the prior curation, the catalog's content type,
    split protection, and the canonical id interact.
    """

    entry: CatalogEntry
    requested_type: str
    entry_content_type: str = "hoerspiel"
    existing: dict | None = None

    @property
    def series_id(self) -> str:
        return self.entry.id


def prepare_curation(
    entry_or_query: CatalogEntry | str,
    *,
    cli_content_type: str | None = None,
) -> CurateEntryPrepared:
    """Resolve everything an entry-level curation run needs.

    Loads the entry from the catalog when given only a query string,
    refuses split-off children, loads the prior curation record, and
    resolves the content type (CLI override > series.json > inference).
    """
    if isinstance(entry_or_query, CatalogEntry):
        entry: CatalogEntry = entry_or_query
    else:
        found = lookup_catalog_entry(entry_or_query)
        if found is None:
            raise KeyError(f"series {entry_or_query!r} not in the catalog")
        entry = found

    existing: dict | None = None
    if curation_path(entry.id).exists():
        try:
            existing = load_curation(entry.id)
        except (OSError, ValueError) as exc:
            raise ValueError(
                f"prior curation for {entry.id} is unreadable "
                f"({type(exc).__name__}: {exc}); inspect it before "
                f"re-curating, it may hold approved audit state"
            ) from exc

    entry_content_type = resolve_content_type(
        entry_content_type=entry.content_type,
        entry_has_pattern=bool(entry.episode_pattern),
        existing_content_type=(existing or {}).get("content_type"),
    )
    requested = cli_content_type or entry_content_type
    return CurateEntryPrepared(
        entry=entry,
        existing=existing,
        requested_type=requested,
        entry_content_type=entry_content_type,
    )


async def curate_entry(
    prepared: CurateEntryPrepared,
    providers: list[CatalogProvider],
    *,
    model: str = _DEFAULT_MODEL,
    timeout: int = 3600,
    on_progress: Progress = _noop,
) -> CurateOneResult:
    """Curate one catalog entry end to end, from a prepared context.

    The single path the CLI, the web job runner, and curate --all use:
    one place decides content type, the canonical id, known artist
    ids, and the frozen-facts merge.
    """
    return await curate_one(
        prepared.entry.title,
        providers,
        model=model,
        timeout=timeout,
        series_id=prepared.series_id,
        known_artist_ids=prepared.entry.all_artist_ids() or None,
        existing_curation=prepared.existing,
        content_type=prepared.requested_type,
        existing_facts=load_existing_facts(prepared.entry),
        on_progress=on_progress,
    )


async def curate_one(
    query: str,
    providers: list[CatalogProvider],
    *,
    model: str = _DEFAULT_MODEL,
    timeout: int = 3600,
    series_id: str | None = None,
    known_artist_ids: dict[str, list[str]] | None = None,
    existing_curation: dict | None = None,
    content_type: str = "hoerspiel",
    existing_facts: SeriesFacts | None = None,
    on_progress: Progress = _noop,
) -> CurateOneResult:
    """Curate a single series (non-interactive), keeping a transcript.

    Runs the AI curation pipeline: discovery, metadata extraction,
    batched album decisions, finalization. Writes the curation JSON,
    the cover cache and the run transcript (see curate_transcript).
    """
    with curate_transcript(series_id or title_to_id(query), on_progress) as (
        transcript,
        tee,
    ):
        return await _curate_one(
            query,
            providers,
            model=model,
            timeout=timeout,
            series_id=series_id,
            known_artist_ids=known_artist_ids,
            existing_curation=existing_curation,
            content_type=content_type,
            existing_facts=existing_facts,
            on_progress=tee,
            transcript=transcript,
        )


async def _curate_one(
    query: str,
    providers: list[CatalogProvider],
    *,
    model: str = _DEFAULT_MODEL,
    timeout: int = 3600,
    series_id: str | None = None,
    known_artist_ids: dict[str, list[str]] | None = None,
    existing_curation: dict | None = None,
    content_type: str = "hoerspiel",
    existing_facts: SeriesFacts | None = None,
    on_progress: Progress = _noop,
    transcript: Path | None = None,
) -> CurateOneResult:
    """The work behind curate_one; ``on_progress`` already feeds the transcript.

    Runs the AI curation pipeline: discovery, metadata extraction,
    batched album decisions, finalization. Writes the curation JSON
    and cover cache.
    """
    try:
        if content_type == "music":
            on_progress("  Mode: music artist (not Hoerspiel)")
        existing_curation = _inject_split_children(
            existing_curation,
            series_id,
        )
        entry = lookup_catalog_entry(series_id) if series_id else None
        if entry is not None and entry.split_from:
            existing_curation = _inject_for_split_child(existing_curation, entry)
            on_progress(
                f"  Split-off of {entry.split_from}: its own albums carried as "
                f"included, every other album judged against its line.\n"
            )
        existing_facts = _carry_facts(existing_facts, existing_curation)
        api_key = model_api_key()
        series = await _run_large(
            query,
            providers,
            model_name=model,
            api_key=api_key,
            timeout=timeout,
            existing_curation=existing_curation,
            content_type=content_type,
            known_artist_ids=known_artist_ids,
            existing_facts=existing_facts,
            on_progress=on_progress,
            series_id=series_id,
        )
        series.content_type = content_type
        lock_series_id(series, series_id, on_progress=on_progress)
        current_dict = {
            "albums": [a.model_dump() for a in series.albums],
            "series_facts": series.series_facts.model_dump(),
        }
        series.regression_flags = lint_regression(
            _regression_baseline(existing_curation, entry, load_catalog()),
            current_dict,
        )
        series.regression_flags.extend(
            lint_provenance_flips(existing_curation, current_dict)
        )
        for flag in series.regression_flags:
            on_progress(f"  [regression] {flag}")
        path = save_curation(series, on_progress=on_progress)
        on_progress(f"Saved to {path}")
        record_event(
            RunEvent(
                series_id=series.id,
                phase="curate",
                outcome=OUTCOME_OK,
                detail=f"{len(series.included())} included / "
                f"{len(series.albums) - len(series.included())} excluded"
                + (" [incomplete run]" if series.incomplete else ""),
                usage=series.usage,
                usage_by_phase=series.usage_by_phase,
                evidence=str(path),
                transcript=str(transcript) if transcript else None,
            )
        )
        return CurateOneResult(ok=True, series=series, path=path)
    except Exception as e:
        import traceback

        msg = f"{type(e).__name__}: {e}" if str(e) else type(e).__name__
        on_progress(f"Failed to curate {query}: {msg}")
        on_progress(traceback.format_exc())
        record_event(
            RunEvent(
                series_id=series_id or title_to_id(query),
                phase="curate",
                outcome=OUTCOME_FAILED,
                detail=msg,
                transcript=str(transcript) if transcript else None,
            )
        )
        return CurateOneResult(ok=False, error=msg)


def children_first(entries: list["CatalogEntry"]) -> list["CatalogEntry"]:
    """Split-off children ahead of everything else, each group in catalog
    order. A root takes its children's claims from their curations."""
    return [e for e in entries if e.split_from] + [
        e for e in entries if not e.split_from
    ]


async def curate_all(
    providers: list[CatalogProvider],
    *,
    model: str = _DEFAULT_MODEL,
    timeout: int = 3600,
    force: bool = False,
    on_progress: Progress = _noop,
    concurrency: int = 1,
) -> CurateAllResult:
    """Curate all series in the catalog.

    ``concurrency`` series may run at once; 2 overlaps two model waits
    without leaning on unknown relay limits. Each result lands in its
    own curation JSON and run event, so interleaved progress is the
    only observable difference.
    """
    entries = children_first(load_catalog())
    total = len(entries)
    result = CurateAllResult(total=total)

    on_progress(
        f"Curating {total} series with {model}\n"
        f"Providers: {', '.join(p.name for p in providers)}\n"
        f"Force: {force}"
    )

    # Filter the cheap skips first: split-offs and already-curated
    # entries never touch the model, so they stay in this sync pass.
    todo: list[tuple[int, CurateEntryPrepared]] = []
    for i, entry in enumerate(entries):
        if curation_path(entry.id).exists() and not force:
            result.skipped += 1
            record_event(
                RunEvent(
                    series_id=entry.id,
                    phase="curate",
                    outcome=OUTCOME_SKIPPED,
                    detail="curation exists (no --force)",
                )
            )
            continue
        try:
            todo.append((i, prepare_curation(entry)))
        except (OSError, ValueError) as exc:
            result.failed += 1
            result.failed_ids.append(entry.id)
            on_progress(f"  Failed to prepare {entry.id}: {exc}")
            record_event(
                RunEvent(
                    series_id=entry.id,
                    phase="curate",
                    outcome=OUTCOME_FAILED,
                    detail=str(exc),
                )
            )
            continue

    async def run_one(item: tuple[int, CurateEntryPrepared]) -> None:
        i, prepared = item
        on_progress(
            f"\n[{prepared.series_id}] ({i + 1}/{total}) {prepared.entry.title} "
            f"({result.succeeded} done, {result.failed} failed, "
            f"{result.skipped} skipped)",
        )
        one_result = await curate_entry(
            prepared,
            providers,
            model=model,
            timeout=timeout,
            on_progress=on_progress,
        )
        if one_result.ok:
            result.succeeded += 1
        else:
            result.failed += 1
            result.failed_ids.append(prepared.series_id)

    # Children run as a wave of their own: with two series at once, the
    # last child would otherwise overlap its root, which reads the
    # child's curation as its claim.
    children = [item for item in todo if item[1].entry.split_from]
    await run_bounded(run_one, children, concurrency=concurrency)
    await run_bounded(
        run_one,
        [item for item in todo if not item[1].entry.split_from],
        concurrency=concurrency,
    )

    on_progress(
        f"\nResults: {result.succeeded} curated, "
        f"{result.skipped} skipped, {result.failed} failed",
    )
    if result.failed_ids:
        on_progress(f"Failed: {', '.join(result.failed_ids)}")

    return result
