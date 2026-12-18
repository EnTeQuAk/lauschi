"""Library functions for the 4-eye audit pipeline.

Reads a curated series and asks a different model to independently
review. Returns structured results via callbacks for progress.

Pipeline: curated -> audited -> approved / escalated
"""

import asyncio
import json
from dataclasses import dataclass, field
from datetime import UTC, datetime
from pathlib import Path
from typing import Literal

from pydantic import BaseModel, Field
from pydantic_ai import Agent, ModelRetry, RunContext, ToolOutput
from pydantic_ai.messages import ModelMessage, ModelMessagesTypeAdapter
from pydantic_ai.usage import RunUsage

from lauschi_catalog._opencode import (
    build_model,
    get_model_profile,
    get_model_settings,
    model_api_key,
)
from lauschi_catalog.agent_deps import AgentDeps, Progress, _noop
from lauschi_catalog.agent_hooks import build_progress_hooks
from lauschi_catalog.agent_tools import build_agent_tools, build_tool_budgets
from lauschi_catalog.catalog.analysis import analyze_series, group_by_shape
from lauschi_catalog.catalog.canonical import album_sort_key, canonicalize
from lauschi_catalog.catalog.curate_ops import ONLY_RELEASE
from lauschi_catalog.catalog.episode_range import covered_episodes
from lauschi_catalog.catalog.facts import (
    EraBoundaryProposal,
    KnownGapProposal,
    SubSeriesProposal,
    fact_provenance,
)
from lauschi_catalog.catalog.io import load_curation, safe_write_json
from lauschi_catalog.catalog.lifecycle import (
    CurationState,
    audit_is_stale,
    needs_audit,
)
from lauschi_catalog.catalog.lint_ops import (
    compress_runs,
    critical_issues,
    lint_curation,
)
from lauschi_catalog.catalog.loader import load_catalog
from lauschi_catalog.catalog.partition import AWAITS_SPLIT, bleed_owner
from lauschi_catalog.catalog.paths import curation_path, log_dir
from lauschi_catalog.catalog.reconcile import normalize_exclude_reason
from lauschi_catalog.fanout import run_bounded
from lauschi_catalog.prompts import load_curate_skill
from lauschi_catalog.rate_limit import run_with_rate_limit_retry
from lauschi_catalog.retry import describe_failure
from lauschi_catalog.run import (
    END_STRATEGY,
    run_agent,
    run_with_attempts,
    usage_summary,
)
from lauschi_catalog.run_events import (
    OUTCOME_FAILED,
    OUTCOME_OK,
    OUTCOME_SKIPPED,
    RunEvent,
    record_event,
)

# Another family than the curator, so the audit is a second pair of eyes.
# Chosen 2026-10-14: as auditor of two whole-catalog runs its escalations
# caught the big slips in 30 minutes per run, where minimax-m2.7 took
# about 40 for a twelve-series sample and excluded real episodes.
_DEFAULT_MODEL = "gemma4:31b"

AuditRoute = Literal["one_shot", "chunked"]

Provider = Literal["spotify", "apple_music"]

# -- Output models --


class AuditOverride(BaseModel):
    album_id: str
    provider: Provider
    action: Literal["exclude", "include"]
    reason: str


class AuditFactUpdate(BaseModel):
    mode: Literal["merge", "replace"] = "merge"
    era_boundaries: list[EraBoundaryProposal] = Field(default_factory=list)
    known_gaps: list[KnownGapProposal] = Field(default_factory=list)
    sub_series: list[SubSeriesProposal] = Field(default_factory=list)


class AuditResult(BaseModel):
    approve: bool = Field(
        description="True if the curation is sound overall. "
        "False when significant problems need human attention. "
        "Use concerns and overrides for targeted fixes even when "
        "approving; approval with minor overrides is normal.",
    )
    concerns: list[str] = Field(
        default_factory=list,
        description="Issues found, even if still approving. "
        "Each concern is a human-readable sentence.",
    )
    overrides: list[AuditOverride] = Field(default_factory=list)
    fact_updates: list[AuditFactUpdate] = Field(default_factory=list)


# -- Agent --


@dataclass
class AuditDeps(AgentDeps):
    series_id: str = ""
    curation: dict = field(default_factory=dict)
    lint_issues: list[str] = field(default_factory=list)
    #: requests and tokens across every chunk of this audit
    usage: RunUsage = field(default_factory=RunUsage)
    # Query -> how many times search_included_albums has answered it. A
    # repeated identical query returns an identical answer, so past the
    # allowance the tool says so instead of re-computing; see the guard.
    _search_counts: dict[str, int] = field(default_factory=dict, init=False)


def _build_audit_agent(
    model,
    *,
    model_name: str = "",
    content_type: str = "hoerspiel",
    discography_span_years: int | None = None,
    on_progress: Progress = _noop,
):
    skill_instructions = load_curate_skill(
        phase="audit",
        content_type=content_type,
        discography_span_years=discography_span_years,
    )
    profile = get_model_profile(model_name)
    agent: Agent[AuditDeps, AuditResult] = Agent(
        model,
        name="audit",
        output_type=ToolOutput(
            AuditResult,
            name="submit_audit",
            description=(
                "Submit your audit verdict. Use overrides and fact_updates "
                "for targeted fixes; concerns for anything worth flagging."
            ),
        ),
        instructions=skill_instructions,
        model_settings=get_model_settings("audit", model_name),
        retries={"tools": 2, "output": 2},
        toolsets=[build_agent_tools()],
        capabilities=[build_progress_hooks(), build_tool_budgets()],
        end_strategy=END_STRATEGY,
    )

    @agent.tool
    def search_included_albums(
        ctx: RunContext[AuditDeps],
        query: str,
    ) -> list[dict[str, str]]:
        """Search included albums by title keyword (case-insensitive).

        Use this to find album_ids when writing overrides or verifying
        sub_series membership.
        """
        q = query.lower()
        albums = ctx.deps.curation.get("albums", [])
        results = [
            {
                "album_id": a["album_id"],
                "provider": a.get("provider", "?"),
                "title": a["title"],
            }
            for a in albums
            if a.get("include") and q in a["title"].lower()
        ]
        seen = ctx.deps._search_counts.get(q, 0) + 1
        ctx.deps._search_counts[q] = seen
        if seen > profile.search_repeat_allowance:
            ctx.deps.on_progress(
                f"  search_included_albums({query!r}) -> repeated {seen}x, refused",
            )
            raise ModelRetry(
                f"You already searched {query!r} {seen - 1} times and got the "
                f"same {len(results)} hit(s) each time; the result cannot change "
                "within this audit. Use those hits, or submit your verdict."
            )
        ctx.deps.on_progress(
            f"  search_included_albums({query!r}) -> {len(results)} hits",
        )
        return results

    @agent.tool
    def lint_current_curation(ctx: RunContext[AuditDeps]) -> list[str]:
        """Run deterministic structural checks on the current curation."""
        issues = lint_curation(ctx.deps.curation)
        ctx.deps.on_progress(f"  lint_current_curation -> {len(issues)} issues")
        return issues

    return agent


# -- Prompt builder --
#
# The one-shot prompt and the chunked audit's overview are built from the
# same section builders, so the two cannot drift apart. build_prompt's
# output is pinned byte-for-byte by a test: it is what the size boundary
# was probed against and what most series are audited with.


def _sorted_included(albums: list[dict]) -> list[dict]:
    return sorted(
        [a for a in albums if a.get("include")],
        key=album_sort_key,
    )


def _audit_scope(curation: dict) -> tuple[dict, dict[str, int]]:
    """The curation as this series' audit reviews it, and what it leaves out.

    Every member of a split family carries the whole shared artist page.
    Rows another member owns were decided by code from that member's
    applied albums and are audited in its curation, so they are counted
    per owner instead of listed. Everything this series or its model
    decided stays in.
    """
    own_id = curation.get("id")
    kept: list[dict] = []
    owned: dict[str, int] = {}
    for a in curation.get("albums", []):
        owner = None if a.get("include") else bleed_owner(a.get("notes"))
        if owner is not None and owner != own_id:
            owned[owner] = owned.get(owner, 0) + 1
        else:
            kept.append(a)
    if not owned:
        return curation, {}
    return {**curation, "albums": kept}, owned


def _owned_lines(owned: dict[str, int]) -> list[str]:
    if not owned:
        return []
    lines = [
        f"\n### Owned by other family members ({sum(owned.values())}, "
        "audited in their own curations, not listed)"
    ]
    for owner, n in sorted(owned.items(), key=lambda kv: (-kv[1], kv[0])):
        lines.append(f"  {owner}: {n}")
    return lines


def _header_lines(curation: dict) -> list[str]:
    lines = [
        f"## Series: {curation.get('title', '?')} (id: {curation.get('id', '?')})",
        f"Episode pattern: {curation.get('episode_pattern', 'none')}",
    ]
    split_from = curation.get("split_from")
    if split_from:
        lines.append(
            f"Note: This series was split from '{split_from}' and shares its "
            "artist pages with that family. Albums excluded as "
            "sub_series_bleed with no owner belong to the family's root: "
            "check only whether one of them is really this series' own "
            "episode, and propose no split for them."
        )
    children = curation.get("split_children") or []
    if children:
        lines.append(
            f"Note: These lines were split off into their own series: "
            f"{', '.join(children)}. Each is audited in its own curation, so "
            "its albums and gaps are not missing here."
        )
    awaiting = sum(
        1
        for a in curation.get("albums", [])
        if a.get("include") and a.get("decided_by") == AWAITS_SPLIT
    )
    if awaiting:
        albums = "album awaits its" if awaiting == 1 else "albums await their"
        lines.append(
            f"Note: {awaiting} included {albums} split, marked "
            "[awaits split]. The curator read each as a line "
            "the catalog has no entry for. This series ships them today, and "
            "they stay in it until a person accepts the split. Do not exclude "
            "one as sub_series_bleed. Any other finding on them is yours to "
            "make."
        )
    only = sum(
        1
        for a in curation.get("albums", [])
        if a.get("include") and a.get("decided_by") == ONLY_RELEASE
    )
    if only:
        singles = "single is" if only == 1 else "singles are"
        lines.append(
            f"Note: {only} included {singles} marked [only release]. Code "
            "read every album's track list, and no album this artist ships "
            "has the song, so the single is its only release here. Do not "
            "exclude one as music_single. Any other finding on them is "
            "yours to make."
        )
    return lines


#: How the audit prompt marks an included album a deterministic step settled.
_SETTLED_TAGS = {AWAITS_SPLIT: " [awaits split]", ONLY_RELEASE: " [only release]"}


def _included_line(a: dict) -> str:
    ep = a.get("episode_num")
    ep_str = f"Ep {ep}: " if ep is not None else ""
    rel = a.get("release_date") or ""
    rel_str = f" ({rel})" if rel else ""
    conf = a.get("confidence", "high")
    conf_tag = f" [{conf}]" if conf != "high" else ""
    awaits = a.get("decided_by") == AWAITS_SPLIT
    settled_tag = _SETTLED_TAGS.get(a.get("decided_by", ""), "")
    notes = a.get("notes", "")
    notes_str = f" -- notes: {notes}" if notes and (conf != "high" or awaits) else ""
    return f"  [{a.get('provider', '?')}:{a['album_id']}] {ep_str}{a['title']}{rel_str}{conf_tag}{settled_tag}{notes_str}"


def _excluded_line(a: dict) -> str:
    reason = a.get("exclude_reason", "")
    rel = a.get("release_date") or ""
    rel_str = f" ({rel})" if rel else ""
    reason_str = f" -- {reason}" if reason else ""
    notes = a.get("notes", "")
    notes_str = f" (notes: {notes})" if notes else ""
    return f"  [{a.get('provider', '?')}:{a['album_id']}] {a['title']}{rel_str}{reason_str}{notes_str}"


def _album_line(a: dict) -> str:
    return _included_line(a) if a.get("include") else _excluded_line(a)


def _album_lines(albums: list[dict]) -> list[str]:
    included = _sorted_included(albums)
    excluded = [a for a in albums if not a.get("include")]
    lines = ["", f"### Included albums ({len(included)})"]
    lines.extend(_included_line(a) for a in included)
    lines.append(f"\n### Excluded albums ({len(excluded)})")
    lines.extend(_excluded_line(a) for a in excluded)
    return lines


def _coverage_lines(albums: list[dict]) -> list[str]:
    """Per-provider included episodes as compressed runs, plus what each
    provider is excluding and why. This is the whole-series picture the
    chunked audit carries into every chunk in place of the album list."""
    included_by_provider: dict[str, list[dict]] = {}
    reasons_by_provider: dict[str, dict[str, int]] = {}
    for a in albums:
        prov = a.get("provider", "?")
        if a.get("include"):
            included_by_provider.setdefault(prov, []).append(a)
        else:
            key = (a.get("exclude_reason") or "unspecified").split(":")[0].strip()
            counts = reasons_by_provider.setdefault(prov, {})
            counts[key] = counts.get(key, 0) + 1
    lines = ["", "### Coverage"]
    for prov in sorted(included_by_provider):
        eps = sorted(covered_episodes(included_by_provider[prov]))
        if eps:
            lines.append(
                f"  {prov} included episodes ({len(eps)}): {compress_runs(eps)}"
            )
    for prov in sorted(reasons_by_provider):
        top = sorted(reasons_by_provider[prov].items(), key=lambda kv: (-kv[1], kv[0]))
        summary = ", ".join(f"{r} {n}" for r, n in top)
        lines.append(f"  {prov} excluded: {summary}")
    return lines


#: A sub-series fact names a line, not its members: the overview rides
#: along with every chunk of a chunked audit, so it lists a sample of the
#: ids and the count. The auditor searches for the rest.
_SUB_SERIES_ID_SAMPLE = 5


def _facts_lines(curation: dict) -> list[str]:
    facts = curation.get("series_facts")
    if not facts:
        return []
    lines = ["\n### Series facts"]
    for e in facts.get("era_boundaries", []):
        aud = e.get("audited_by")
        status = f" [audited by {aud}]" if aud else " [unaudited]"
        lines.append(
            f"  Era: {e.get('label', '?')} ({e.get('release_date_range', '?')}){status}"
        )
    for g in facts.get("known_gaps", []):
        aud = g.get("audited_by")
        status = f" [audited by {aud}]" if aud else " [unaudited]"
        num = g.get("number", "?")
        rend = g.get("range_end")
        ep_label = f"{num}-{rend}" if rend else str(num)
        lines.append(
            f"  Known gap: episode {ep_label} -- {g.get('reason', '')}{status}"
        )
    for s in facts.get("sub_series", []):
        aud = s.get("audited_by")
        status = f" [audited by {aud}]" if aud else " [unaudited]"
        aids = s.get("album_ids", [])
        more = (
            f" +{len(aids) - _SUB_SERIES_ID_SAMPLE} more"
            if len(aids) > _SUB_SERIES_ID_SAMPLE
            else ""
        )
        ids_str = (
            f" (album_ids: {aids[:_SUB_SERIES_ID_SAMPLE]}{more})"
            if aids
            else " (no album_ids)"
        )
        lines.append(
            f"  Sub-series: {s.get('label', '?')} -- {s.get('reason', '')}{ids_str}{status}"
        )
    return lines


def _analysis_lines(curation: dict, *, max_clusters: int | None = None) -> list[str]:
    """Deterministic structural summary.

    ``max_clusters`` caps the title-cluster listing. Clusters are sorted
    by size, so the cap keeps the big shapes and folds the long tail of
    one-off titles into a single count line. The one-shot prompt leaves
    it unlimited (it has room); the overview caps it, because on a
    fragmented discography (stephen_janetzko: 174 clusters) listing every
    shape with examples is the album dump under another name.
    """
    analysis = analyze_series(curation)
    parts: list[str] = []
    if analysis.get("gaps"):
        parts.append(
            f"  Gaps: {len(analysis['gaps'])} missing episodes ({analysis['gaps']})"
        )
    dupes = analysis.get("duplicates_within_provider") or []
    if dupes:
        by_prov: dict[str, list[int]] = {}
        for d in dupes:
            by_prov.setdefault(d["provider"], []).append(d["episode_num"])
        for prov, eps in by_prov.items():
            parts.append(f"  Duplicates on {prov}: episodes {sorted(eps)}")
    xpc = analysis.get("cross_provider_coverage") or {}
    for prov, missing_eps in (xpc.get("missing_per_provider") or {}).items():
        if missing_eps:
            parts.append(f"  {prov} missing: {missing_eps}")
    clusters = analysis.get("title_clusters") or []
    if clusters:
        parts.append(f"  Title clusters ({len(clusters)} groups):")
        shown = clusters if max_clusters is None else clusters[:max_clusters]
        for c in shown:
            examples = ", ".join(c["examples"][:3])
            parts.append(f"    {c['shape']!r} ({c['count']} albums): {examples}")
        rest = clusters[len(shown) :]
        if rest:
            parts.append(
                f"    ... and {len(rest)} smaller shapes covering "
                f"{sum(c['count'] for c in rest)} albums"
            )
    pc = analysis.get("pattern_coverage")
    if isinstance(pc, dict):
        parts.append(f"  Pattern coverage: {pc['percentage']}%")
    if not parts:
        return []
    return ["\n### Structural analysis (deterministic)", *parts]


def _lint_lines(lint_issues: list[str]) -> list[str]:
    if not lint_issues:
        return []
    return [
        f"\n### Lint findings ({len(lint_issues)})",
        "Each finding below is a data-driven structural warning. "
        "For each one: fix it (override/fact_update), record as a "
        "concern, or explain why it's a false positive.",
        *[f"  {issue}" for issue in lint_issues],
    ]


# Title clusters shown in the overview before the tail is folded into one
# count line. Clusters are size-sorted, so this keeps every shape that
# describes a real sub-line and drops only the one-off titles, which the
# chunked audit sees in full inside their own packed chunk anyway.
_OVERVIEW_MAX_CLUSTERS = 15

_PROMPT_FOOTER = (
    "\nAudit the above. Flag genuine errors, propose targeted fixes, "
    "and approve when sound."
)


def build_prompt(curation: dict, lint_issues: list[str]) -> str:
    """The one-shot audit prompt: the whole series, every album it owns listed."""
    scoped, owned = _audit_scope(curation)
    lines = [
        *_header_lines(scoped),
        *_album_lines(scoped.get("albums", [])),
        *_owned_lines(owned),
        *_facts_lines(scoped),
        *_analysis_lines(scoped),
        *_lint_lines(lint_issues),
        _PROMPT_FOOTER,
    ]
    return "\n".join(lines)


def build_overview(curation: dict, lint_issues: list[str]) -> str:
    """The whole-series picture without the album list.

    Carried into every chunk of a chunked audit so each judgment is made
    with the total story in view: per-provider coverage as runs, what is
    excluded and why, the series facts, the deterministic structural
    analysis, and the lint findings. It shares every section with
    build_prompt except the album lines, which the model pulls on demand
    through its tools instead.
    """
    scoped, owned = _audit_scope(curation)
    lines = [
        *_header_lines(scoped),
        *_coverage_lines(scoped.get("albums", [])),
        *_owned_lines(owned),
        *_facts_lines(scoped),
        *_analysis_lines(scoped, max_clusters=_OVERVIEW_MAX_CLUSTERS),
        *_lint_lines(lint_issues),
    ]
    return "\n".join(lines)


# -- Chunk planner --
#
# Only series whose one-shot prompt is past the model profile's
# one_shot_max_tokens are chunked. A chunk is a small one-shot audit: the
# overview plus a subset of albums, and it must itself fit the one-shot
# limit. Albums are grouped so the judgment each chunk is asked for stays
# possible:
#
# - a title cluster that fits is one chunk, included and excluded members
#   together, so a split line (Kartoffelbrei parts 1-4 in, 5-11 out) is
#   seen whole;
# - a cluster too large to fit (a main line of hundreds of 'Folge N') is
#   subdivided by episode number, in order; a homogeneous numbered line
#   is "more of the same" and the overview already holds the range facts;
# - clusters too small to stand alone are packed together up to the
#   budget, which puts the outliers and one-offs side by side.
#
# Every album lands in exactly one chunk. Nothing is sampled or skipped.


@dataclass
class Chunk:
    label: str
    albums: list[dict]


# Per-chunk framing (the "Albums in this chunk" header, the rolling
# summary of earlier chunks, the closing instruction) that the budget
# must leave room for on top of the overview and the album lines.
_CHUNK_FRAMING_TOKENS = 600

# Size a chunk fills toward. The model profile's one_shot_max_tokens is
# the hard cap a chunk may never exceed, but a chunk filled to the cap is
# a slightly smaller copy of the prompt that failed. The audit's
# comfortable working size is far lower: across the 275 series the
# one-shot handles, the prompt median is 1,163 tokens and the 90th
# percentile 6,035. Chunks fill to that 90th percentile, so each is a
# judgment the model is known to make well, and stop before the cap on
# the rare oversized album.
_CHUNK_TARGET_TOKENS = 6_000

# Members a title cluster needs to be a sub-line that gets its own chunk.
# On the chunked series, two-member clusters are cross-provider pairs of
# one album (wieso_weshalb_warum: 163 of 163; stephen_janetzko: 255 of
# 264), which must pack. Real sub-lines start at eight (Bibi: Kampf um
# Kartoffelbrei 20, Kurzgeschichte 22, Kurzhörspiele 24). Six sits in
# the observed gap.
_SUB_LINE_MIN_MEMBERS = 6


def _album_cost(a: dict) -> int:
    """Size of this album's line in the same units as the budget.

    Measured by rendering the real line, because per-album cost varies
    several-fold across series (short titles vs long notes) and a fixed
    estimate would let a chunk overflow.
    """
    return prompt_size(_album_line(a)) + 1


def _episode_key(a: dict) -> tuple[int, int, str]:
    ep = a.get("episode_num")
    return (ep is None, ep if ep is not None else 0, a.get("title", ""))


def _split_by_range(
    shape: str,
    members: list[dict],
    target: int,
    max_included: int,
) -> list[Chunk]:
    """Subdivide one oversized cluster into episode-ordered chunks that
    each fill toward ``target`` and never exceed ``max_included`` albums.
    """
    ordered = sorted(members, key=_episode_key)
    chunks: list[Chunk] = []
    cur: list[dict] = []
    cur_cost = 0
    for a in ordered:
        cost = _album_cost(a)
        if cur and (cur_cost + cost > target or len(cur) >= max_included):
            chunks.append(Chunk(label=_range_label(shape, cur), albums=cur))
            cur, cur_cost = [], 0
        cur.append(a)
        cur_cost += cost
    if cur:
        chunks.append(Chunk(label=_range_label(shape, cur), albums=cur))
    return chunks


def _range_label(shape: str, albums: list[dict]) -> str:
    eps = [a["episode_num"] for a in albums if a.get("episode_num") is not None]
    if eps:
        return f"{shape} episodes {min(eps)}-{max(eps)}"
    return f"{shape} (unnumbered)"


def plan_chunks(
    curation: dict,
    lint_issues: list[str],
    *,
    model_name: str = _DEFAULT_MODEL,
) -> list[Chunk]:
    """Group a chunked series' albums into chunks that each fit the
    one-shot limit alongside the overview. Pure; no model call."""
    profile = get_model_profile(model_name)
    albums = _audit_scope(curation)[0].get("albums", [])
    overview_cost = prompt_size(build_overview(curation, lint_issues))
    fixed = overview_cost + _CHUNK_FRAMING_TOKENS
    cap = profile.one_shot_max_tokens - fixed
    if cap <= 0:
        raise ValueError(
            f"overview alone ({overview_cost} tokens) leaves no room for albums "
            f"under one_shot_max_tokens={profile.one_shot_max_tokens}"
        )
    # what a chunk fills toward; never above what fits under the cap
    budget = min(_CHUNK_TARGET_TOKENS - fixed, cap)
    if budget <= 0:
        budget = cap

    by_shape = group_by_shape(albums)
    # largest clusters first, so the big sub-lines get their own chunks
    # and the tail of small shapes is what gets packed
    ordered = sorted(by_shape.items(), key=lambda kv: (-len(kv[1]), kv[0]))

    chunks: list[Chunk] = []
    pack: list[dict] = []
    pack_shapes: list[str] = []
    pack_cost = 0

    def flush_pack() -> None:
        nonlocal pack, pack_shapes, pack_cost
        if pack:
            chunks.append(
                Chunk(
                    label=f"{len(pack_shapes)} small title groups",
                    albums=pack,
                )
            )
        pack, pack_shapes, pack_cost = [], [], 0

    for shape, members in ordered:
        cost = sum(_album_cost(a) for a in members)
        if cost > budget:
            flush_pack()
            chunks.extend(
                _split_by_range(shape, members, budget, profile.chunk_max_included)
            )
        elif len(members) >= _SUB_LINE_MIN_MEMBERS:
            # a real sub-line: judged whole, in its own chunk
            flush_pack()
            if len(members) > profile.chunk_max_included:
                chunks.extend(
                    _split_by_range(shape, members, budget, profile.chunk_max_included)
                )
            else:
                chunks.append(Chunk(label=shape, albums=list(members)))
        else:
            if pack and (
                pack_cost + cost > budget or len(pack) >= profile.chunk_max_included
            ):
                flush_pack()
            pack.extend(members)
            pack_shapes.append(shape)
            pack_cost += cost
    flush_pack()
    return chunks


def prompt_size(prompt: str) -> int:
    """Estimate a prompt's size in tokens as ``len(prompt) // 4``.

    Deliberately the same crude measure the one-shot boundary was probed
    with, so the model profile's one_shot_max_tokens keeps meaning what
    the probes established. A real tokenizer would be more accurate and
    would silently invalidate that boundary.
    """
    return len(prompt) // 4


def audit_route(
    curation: dict,
    lint_issues: list[str],
    *,
    model_name: str = _DEFAULT_MODEL,
) -> AuditRoute:
    """Decide whether a series gets the one-shot audit or the chunked one.

    Pure and free: it builds the prompt the one-shot audit would send and
    measures it. No model call is spent on the decision. One-shot is the
    default because a model that sees the whole series at once gives the
    best judgment; chunking is paid for only where the prompt is past the
    size the one-shot audit has been shown to handle.
    """
    profile = get_model_profile(model_name)
    size = prompt_size(build_prompt(curation, lint_issues))
    return "one_shot" if size <= profile.one_shot_max_tokens else "chunked"


# -- Core audit --


@dataclass
class _PreparedAudit:
    curation: dict
    lint_issues: list[str]
    agent: Agent[AuditDeps, AuditResult]
    deps: AuditDeps
    model_name: str = ""


def _prepare_audit(
    series_id: str,
    *,
    model_name: str,
    force: bool,
    providers: list | None,
    on_progress: Progress,
) -> _PreparedAudit | None:
    """Everything both audit paths share before the model runs: load,
    skip checks, lint, agent and deps. Returns None when there is nothing
    to audit (and has already said why)."""
    try:
        api_key = model_api_key()
    except ValueError as exc:
        on_progress(str(exc))
        return None

    path = curation_path(series_id)
    if not path.exists():
        on_progress(f"Not found: {path}")
        return None

    curation = load_curation(series_id)
    children = [e.id for e in load_catalog() if e.split_from == series_id]
    if children:
        curation["split_children"] = children
    state = CurationState.from_curation(curation)
    stale = audit_is_stale(curation)
    if not force and not stale and not needs_audit(state):
        on_progress(f"Skipping {series_id} (already {state.status})")
        return None
    if stale:
        on_progress(f"  Re-auditing {series_id} (audit stale after re-curate)")

    lint_issues = lint_curation(curation)
    if lint_issues:
        on_progress(f"  Lint: {len(lint_issues)} issues")
        for issue in lint_issues:
            on_progress(f"    - {issue}")

    content_type = curation.get("content_type", "hoerspiel")
    albums = curation.get("albums", [])
    years = [
        int(str(rd)[:4])
        for a in albums
        if (rd := a.get("release_date")) and len(str(rd)) >= 4 and str(rd)[:4].isdigit()
    ]
    discography_span_years = (max(years) - min(years)) if len(years) >= 2 else None

    model = build_model(model_name, api_key)
    agent = _build_audit_agent(
        model,
        model_name=model_name,
        content_type=content_type,
        discography_span_years=discography_span_years,
        on_progress=on_progress,
    )
    deps = AuditDeps(
        series_id=series_id,
        curation=curation,
        lint_issues=lint_issues,
        providers=providers or [],
        on_progress=on_progress,
    )
    return _PreparedAudit(
        curation=curation,
        lint_issues=lint_issues,
        agent=agent,
        deps=deps,
        model_name=model_name,
    )


async def _run_audit_prompt(
    prepared: _PreparedAudit,
    prompt: str,
    *,
    phase: str,
    timeout: int,
    on_progress: Progress,
) -> AuditResult:
    profile = get_model_profile(prepared.model_name)
    return await run_with_rate_limit_retry(
        lambda: asyncio.wait_for(
            run_agent(
                prepared.agent,
                prompt,
                prepared.deps,
                request_limit=profile.request_limit,
                tally=prepared.deps.usage,
            ),
            timeout=timeout,
        ),
        phase=phase,
        retry_timeout=False,
        on_progress=on_progress,
    )


def dump_audit_failure(
    series_id: str,
    phase: str,
    prompt: str,
    messages: list[ModelMessage],
    exc: BaseException,
) -> Path:
    """Write what the model saw and answered for an audit call that failed.

    Chunks fail on their own like batches do (a chunk that exhausts its
    output budget abandons the rest of the series), so the exchange that
    led there is worth keeping: the exact prompt and every
    request/response, including retry prompts. Returns the file written.
    """
    safe_phase = phase.replace("/", "-")
    parent = log_dir() / "audit-failures"
    parent.mkdir(parents=True, exist_ok=True)
    path = parent / f"{series_id}-{safe_phase}.json"
    payload = {
        "series_id": series_id,
        "phase": phase,
        "error": describe_failure(exc),
        "prompt": prompt,
        "messages": json.loads(ModelMessagesTypeAdapter.dump_json(messages)),
    }
    path.write_text(json.dumps(payload, indent=1, ensure_ascii=False), encoding="utf-8")
    return path


# -- Chunked audit --


def _rolling_summary(partials: list[AuditResult]) -> list[str]:
    """What earlier chunks already decided, carried into the next chunk so
    it stays consistent with them. Same idea as curate's batch summary."""
    overrides = [o for r in partials for o in r.overrides]
    facts = [u for r in partials for u in r.fact_updates]
    if not overrides and not facts:
        return []
    lines = ["", "### Decisions from earlier chunks of this audit"]
    for o in overrides:
        lines.append(f"  {o.action} {o.provider}:{o.album_id} -- {o.reason}")
    for u in facts:
        n = len(u.era_boundaries) + len(u.known_gaps) + len(u.sub_series)
        lines.append(f"  proposed {n} fact update(s)")
    lines.append(
        "Do not contradict these. Extend them only if this chunk shows something new."
    )
    return lines


def _chunk_prompt(
    overview: str,
    chunk: Chunk,
    index: int,
    total: int,
    partials: list[AuditResult],
) -> str:
    """One chunk's prompt: the whole-series overview, what earlier chunks
    decided, this chunk's albums, and what is being asked."""
    included = _sorted_included(chunk.albums)
    excluded = [a for a in chunk.albums if not a.get("include")]
    lines = [
        overview,
        "",
        f"### This chunk ({index} of {total}): {chunk.label}",
        "This series is too large to audit in one request, so it is audited in "
        "chunks. The overview above is the whole series; the albums below are "
        "the only ones this chunk decides. Judge them against the overview. "
        "Use search_included_albums and get_album_details for any album "
        "outside this chunk you need to see.",
        "",
        f"#### Included in this chunk ({len(included)})",
        *[_included_line(a) for a in included],
        f"\n#### Excluded in this chunk ({len(excluded)})",
        *[_excluded_line(a) for a in excluded],
        *_rolling_summary(partials),
        "",
        "Audit the albums in this chunk. Propose overrides only for them. "
        "Propose fact updates in merge mode only: you see one chunk, so never "
        "replace the series facts. Record concerns for anything worth human "
        "attention, and approve when this chunk is sound.",
    ]
    return "\n".join(lines)


def keep_chunk_overrides(result: AuditResult, chunk: Chunk) -> AuditResult:
    """A chunk's result with overrides limited to the chunk's own albums.

    An album outside the chunk was never shown to it with its neighbours
    (it reached it through a search tool), so an override of it is
    recorded as a concern and not applied.
    """
    own = {(a.get("provider"), a.get("album_id")) for a in chunk.albums}
    kept = [o for o in result.overrides if (o.provider, o.album_id) in own]
    outside = [o for o in result.overrides if (o.provider, o.album_id) not in own]
    if not outside:
        return result
    sample = ", ".join(
        f"{o.provider}:{o.album_id} {o.action}" for o in outside[:_OUTSIDE_SAMPLE]
    )
    more = (
        f" +{len(outside) - _OUTSIDE_SAMPLE} more"
        if len(outside) > _OUTSIDE_SAMPLE
        else ""
    )
    concern = (
        f"[out_of_chunk] chunk '{chunk.label}': {len(outside)} override(s) outside "
        f"it not applied ({sample}{more})"
    )
    return result.model_copy(
        update={"overrides": kept, "concerns": [*result.concerns, concern]}
    )


#: out-of-chunk overrides named in the concern, the rest are counted.
_OUTSIDE_SAMPLE = 5


def merge_results(partials: list[AuditResult]) -> AuditResult:
    """Fold per-chunk results into one verdict without losing a finding
    or silently resolving a disagreement.

    - The same album overridden by two chunks with different actions is a
      contradiction. Neither override is applied; the conflict becomes a
      concern and the audit does not approve, so a human decides.
    - Fact updates are forced to merge mode. A chunk sees one slice; a
      replace from it would wipe facts other chunks or earlier audits
      established.
    - Concerns are deduplicated first, so a finding every chunk repeats
      (the same known gap) does not escalate on volume alone.
    """
    approve = all(r.approve for r in partials) if partials else False
    concerns: list[str] = []
    seen_concerns: set[str] = set()
    for r in partials:
        for c in r.concerns:
            if c not in seen_concerns:
                seen_concerns.add(c)
                concerns.append(c)

    by_album: dict[tuple[str, str], list[AuditOverride]] = {}
    for r in partials:
        for o in r.overrides:
            by_album.setdefault((o.provider, o.album_id), []).append(o)
    overrides: list[AuditOverride] = []
    for (prov, aid), group in by_album.items():
        actions = {o.action for o in group}
        if len(actions) == 1:
            overrides.append(group[0])
            continue
        approve = False
        concerns.append(
            f"[chunk_conflict] {prov}:{aid} was overridden both ways by different "
            f"chunks ({'; '.join(f'{o.action}: {o.reason}' for o in group)}); "
            "neither applied, needs a human decision"
        )

    fact_updates: list[AuditFactUpdate] = []
    for r in partials:
        for u in r.fact_updates:
            if u.mode == "replace":
                note = (
                    "[chunk_facts] a chunk proposed replacing the series facts; "
                    "applied as a merge instead, since a chunk sees one slice"
                )
                if note not in seen_concerns:
                    seen_concerns.add(note)
                    concerns.append(note)
                u = u.model_copy(update={"mode": "merge"})
            fact_updates.append(u)

    return AuditResult(
        approve=approve,
        concerns=concerns,
        overrides=overrides,
        fact_updates=fact_updates,
    )


# Attempts per audit call (one-shot series or single chunk) before the
# series fails. A call fails on its own, independent of size: MiniMax
# M2.7 at low effort spent its whole output budget reasoning on a
# 30-album chunk, a 25-album chunk and one-shot Die Playmos (2026-08-30)
# after passing larger prompts. With 17-20 chunks per series, a per-call
# failure rate of a few percent made series failure near certain when
# one failed call ended the series. Benjamin Blümchen and Die Playmos
# both passed on their first fresh attempt.
_AUDIT_ATTEMPTS = 3


async def _audit_chunked(
    prepared: _PreparedAudit,
    series_id: str,
    *,
    timeout: int,
    on_progress: Progress,
) -> AuditResult:
    overview = build_overview(prepared.curation, prepared.lint_issues)
    chunks = plan_chunks(
        prepared.curation, prepared.lint_issues, model_name=prepared.model_name
    )
    on_progress(
        f"  Chunked audit: {len(prepared.curation.get('albums', []))} albums in "
        f"{len(chunks)} chunks (overview {prompt_size(overview)} tokens)"
    )
    partials: list[AuditResult] = []
    for i, chunk in enumerate(chunks, 1):
        on_progress(
            f"  Chunk {i}/{len(chunks)}: {chunk.label} ({len(chunk.albums)} albums)"
        )
        # Search-repeat allowance is per chunk, not across the whole series.
        prepared.deps._search_counts = {}
        prompt = _chunk_prompt(overview, chunk, i, len(chunks), partials)
        result = await run_with_attempts(
            lambda p=prompt, i=i: _run_audit_prompt(
                prepared,
                p,
                phase=f"audit {series_id} chunk {i}/{len(chunks)}",
                timeout=timeout,
                on_progress=on_progress,
            ),
            attempts=_AUDIT_ATTEMPTS,
            label=f"chunk {i}",
            on_progress=on_progress,
            on_failure=lambda attempt, exc, messages: dump_audit_failure(
                series_id,
                f"chunk {i}/{len(chunks)}",
                prompt,
                messages,
                exc,
            ),
        )
        result = keep_chunk_overrides(result, chunk)
        on_progress(
            f"    -> {'approve' if result.approve else 'disapprove'}, "
            f"{len(result.overrides)} overrides, {len(result.concerns)} concerns"
        )
        partials.append(result)
    return merge_results(partials)


async def audit_one(
    series_id: str,
    *,
    model_name: str = _DEFAULT_MODEL,
    timeout: int = 600,
    force: bool = False,
    providers: list | None = None,
    on_progress: Progress = _noop,
    usage: RunUsage | None = None,
) -> AuditResult | None:
    """``usage``, when given, accumulates the requests and tokens of
    every model call this audit makes."""
    prepared = _prepare_audit(
        series_id,
        model_name=model_name,
        force=force,
        providers=providers,
        on_progress=on_progress,
    )
    if prepared is None:
        return None
    if usage is not None:
        prepared.deps.usage = usage

    route = audit_route(
        prepared.curation, prepared.lint_issues, model_name=prepared.model_name
    )
    if route == "chunked":
        return await _audit_chunked(
            prepared, series_id, timeout=timeout, on_progress=on_progress
        )

    prompt = build_prompt(prepared.curation, prepared.lint_issues)
    return await run_with_attempts(
        lambda: _run_audit_prompt(
            prepared,
            prompt,
            phase=f"audit {series_id}",
            timeout=timeout,
            on_progress=on_progress,
        ),
        attempts=_AUDIT_ATTEMPTS,
        label="audit",
        on_progress=on_progress,
        on_failure=lambda attempt, exc, messages: dump_audit_failure(
            series_id,
            "one-shot",
            prompt,
            messages,
            exc,
        ),
    )


# -- Apply audit --

_FACT_IDENTITY_KEY: dict[str, str] = {
    "era_boundaries": "label",
    "known_gaps": "number",
    "sub_series": "label",
}


#: What a fact says besides its identity. A restatement that matches these
#: confirms the curator's fact; free-text reasons are left out.
_FACT_CONTENT: dict[str, str] = {
    "era_boundaries": "release_date_range",
    "known_gaps": "range_end",
    "sub_series": "album_ids",
}


def _same_fact_content(key: str, held: dict, proposed: dict) -> bool:
    field_name = _FACT_CONTENT[key]
    if key == "sub_series":
        return set(held.get(field_name) or []) == set(proposed.get(field_name) or [])
    return held.get(field_name) == proposed.get(field_name)


def _confirm_or_flag_facts(
    series_facts: dict, update: AuditFactUpdate, *, by: str, at: str
) -> list[str]:
    """Confirm the curator's facts the auditor restates, flag the rest.

    A restated fact with the same content gets the auditor's stamp, which
    is the second pair of eyes apply waits for. A fact the auditor would
    add, change, or (in replace mode) remove leaves the facts as they are
    and comes back as a ``[fact_flag]`` concern for a person.
    """
    flags: list[str] = []
    for key, items in [
        ("era_boundaries", update.era_boundaries),
        ("known_gaps", update.known_gaps),
        ("sub_series", update.sub_series),
    ]:
        id_field = _FACT_IDENTITY_KEY[key]
        held = {e.get(id_field): e for e in series_facts.get(key, [])}
        named: set[object] = set()
        for item in items:
            ident = getattr(item, id_field)
            named.add(ident)
            proposed = item.model_dump()
            current = held.get(ident)
            if current is not None and _same_fact_content(key, current, proposed):
                current["audited_by"] = by
                current["audited_at"] = at
                continue
            verb = "add" if current is None else "change"
            detail = ", ".join(
                f"{k}={v}" for k, v in proposed.items() if k != id_field and v
            )
            flags.append(
                f"[fact_flag] the auditor would {verb} {key} {ident}: {detail}"
            )
        if update.mode == "replace":
            flags.extend(
                f"[fact_flag] the auditor would remove {key} {ident}"
                for ident in held
                if ident not in named
            )
    return flags


def _merge_facts(
    series_facts: dict,
    update: AuditFactUpdate,
    prov: dict,
) -> None:
    for key, items in [
        ("era_boundaries", update.era_boundaries),
        ("known_gaps", update.known_gaps),
        ("sub_series", update.sub_series),
    ]:
        id_field = _FACT_IDENTITY_KEY[key]
        existing = {e.get(id_field): e for e in series_facts.get(key, [])}
        for item in items:
            ident = getattr(item, id_field)
            existing[ident] = {**item.model_dump(), **prov}
        series_facts[key] = list(existing.values())


def _drop_included_gaps(
    update: AuditFactUpdate,
    included_eps: set[int],
    existing_eras: list[dict],
) -> tuple[AuditFactUpdate, list[str]]:
    """Leave out proposed known gaps for episodes that are included.

    A known gap means the episode does not exist; an episode included on
    any provider is not one (the 2026-10-02 audit wrote 95 such gaps,
    "Spotify-only; no Apple Music entry"). Same rule as
    reconcile.drop_stale_known_gaps: only for a series with at most one
    era, where a classic-versus-new numbering clash cannot make a real
    gap look filled. Returns the update and a concern per gap left out.
    """
    if len(existing_eras) + len(update.era_boundaries) > 1:
        return update, []
    kept: list[KnownGapProposal] = []
    refused: list[str] = []
    for g in update.known_gaps:
        span = set(range(g.number, (g.range_end or g.number) + 1))
        hit = sorted(span & included_eps)
        if hit:
            refused.append(
                f"[gap_included] known gap {g.number}"
                f"{'-' + str(g.range_end) if g.range_end else ''} not recorded: "
                f"episode(s) {', '.join(map(str, hit))} included ({g.reason})"
            )
        else:
            kept.append(g)
    if not refused:
        return update, []
    return update.model_copy(update={"known_gaps": kept}), refused


def _ignored_override(
    o: AuditOverride, album: dict | None, series_id: str | None
) -> str | None:
    """Why the audit leaves this override alone, as a concern, or None
    when it is one to flag or apply."""
    if album is None:
        return (
            f"[unknown_album_id] {o.provider}:{o.album_id} is not an album "
            f"in this curation; override ignored"
        )
    owner = None if album.get("include") else bleed_owner(album.get("notes"))
    if owner is not None and owner != series_id:
        return (
            f"[owned_elsewhere] {o.provider}:{o.album_id} belongs to "
            f"'{owner}' and is audited there; override ignored"
        )
    if album.get("decided_by") == "operator":
        # A person decided this album and knows what the auditor does
        # not. The disagreement is theirs to read, not ours to apply.
        return (
            f"[decided_by_hand] {o.provider}:{o.album_id} "
            f"({album.get('title', '')}) was decided by hand; the auditor "
            f"would {o.action} it ({o.reason}); override ignored"
        )
    if (
        album.get("include")
        and album.get("decided_by") == AWAITS_SPLIT
        and o.action == "exclude"
        and normalize_exclude_reason(o.reason) == "sub_series_bleed"
    ):
        # The main series ships it and its line has no entry yet, so
        # leaving it to that line would take it out of the catalog.
        return (
            f"[awaits_split] {o.provider}:{o.album_id} "
            f"({album.get('title', '')}) stays in this series until its "
            f"line has an entry; the auditor would leave it to that line "
            f"({o.reason}); override ignored"
        )
    if (
        album.get("include")
        and album.get("decided_by") == ONLY_RELEASE
        and o.action == "exclude"
        and normalize_exclude_reason(o.reason) == "music_single"
    ):
        # Code read every album's track list: none the artist ships has
        # this song, so the single is its only release here.
        return (
            f"[only_release] {o.provider}:{o.album_id} "
            f"({album.get('title', '')}) ships as the only release of its "
            f"song; the auditor would leave it out ({o.reason}); override "
            f"ignored"
        )
    return None


def apply_audit(
    series_id: str,
    result: AuditResult,
    *,
    model_name: str = _DEFAULT_MODEL,
    dry_run: bool = False,
    on_progress: Progress = _noop,
    usage: dict[str, int] | None = None,
    apply_overrides: bool = False,
) -> str:
    """Store audit result. Returns 'approved', 'flagged', 'overridden' or
    'escalated'.

    The overrides of an approving audit are flags for a person: recorded
    in ``review.overrides`` and as concerns, while every album keeps the
    curator's decision (``lifecycle.open_flags`` lists them). Fact updates
    follow the same rule: one that restates a curator's fact confirms it,
    any other is a ``[fact_flag]`` concern. With ``apply_overrides`` they
    flip the albums and write the facts instead. gemma4:31b's
    overrides went against the reviewed catalog about two to one in the
    whole-catalog runs of 2026-10, so a person decides.

    ``usage`` (requests / input_tokens / output_tokens) is recorded in
    the review block next to who audited and when.
    """
    path = curation_path(series_id)
    data = json.loads(path.read_text())
    if data.get("review") is None:
        data["review"] = {}
    review = data["review"]
    now = datetime.now(tz=UTC).isoformat()

    # Verdict first: an escalated run must not touch album state.
    # Its overrides are recorded in the trail as a proposal for the
    # human reviewer; only an approving run materializes them.
    hard_flags = critical_issues(data.get("regression_flags") or [])
    gate_concerns = [f"[hard-gate] {f}" for f in hard_flags]

    # A critic's overrides are checked before they are trusted: flipping
    # more than 5% of the reviewed albums escalates instead of applying.
    # A split child's include needs no rule of its own: it curates its own
    # line, and overrides on rows another series owns are ignored below.
    albums = data.get("albums", [])
    reviewed = _audit_scope(data)[0].get("albums", [])
    override_cap = max(5, len(reviewed) // 20)
    albums_by_key = {(a.get("provider"), a["album_id"]): a for a in albums}
    # Only a flip changes what ships; naming the reason of an album that
    # is already excluded does not, and neither does an override the
    # audit ignores.
    flips = [
        o
        for o in result.overrides
        if (album := albums_by_key.get((o.provider, o.album_id))) is not None
        and _ignored_override(o, album, data.get("id")) is None
        and bool(album.get("include")) != (o.action == "include")
    ]
    cap_concerns: list[str] = []
    if len(flips) > override_cap:
        cap_concerns.append(
            f"[override-volume] {len(flips)} overrides flip include/exclude, "
            f"over the cap of {override_cap} (>5% of {len(reviewed)} albums); "
            f"not applied"
        )

    escalated = bool(hard_flags) or not result.approve or bool(cap_concerns)

    unknown_concerns: list[str] = []
    flag_concerns: list[str] = []
    flipping = {(o.provider, o.album_id) for o in flips}
    existing_overrides = {o["album_id"]: o for o in review.get("overrides", [])}
    for o in result.overrides:
        album = albums_by_key.get((o.provider, o.album_id))
        ignored = _ignored_override(o, album, data.get("id"))
        if ignored is not None:
            unknown_concerns.append(ignored)
            continue
        assert album is not None  # an unknown album is always ignored
        # Materialize into the album record: include flags are the one
        # source of truth for apply and later audit rounds. The
        # overrides list below is an audit trail only.
        if escalated:
            pass
        elif not apply_overrides:
            if (o.provider, o.album_id) in flipping:
                flag_concerns.append(
                    f"[flag] {o.provider}:{o.album_id} "
                    f"({album.get('title', '')}): the auditor would "
                    f"{o.action} it ({o.reason})"
                )
        elif o.action == "exclude":
            album["include"] = False
            # The auditor explains in free text, and the album carries the
            # vocabulary key a later curate can re-enter.
            album["exclude_reason"] = normalize_exclude_reason(o.reason)
        else:
            album["include"] = True
            album["exclude_reason"] = ""
        if not escalated and apply_overrides:
            album["decided_by"] = model_name
            album["decided_at"] = now
        existing_overrides[o.album_id] = {
            "album_id": o.album_id,
            "provider": o.provider,
            "action": o.action,
            "reason": o.reason,
            "audited_by": model_name,
            "audited_at": now,
        }
    if result.overrides:
        review["overrides"] = list(existing_overrides.values())

    series_facts = data.setdefault("series_facts", {})
    prov = fact_provenance(by=model_name, at=now, audited=True)
    # An escalated run must not touch state; facts are state too.
    included_eps = {
        a.get("episode_num")
        for a in albums
        if a.get("include") and a.get("episode_num") is not None
    }
    for update in [] if escalated else result.fact_updates:
        update, refused = _drop_included_gaps(
            update, included_eps, series_facts.get("era_boundaries") or []
        )
        unknown_concerns.extend(refused)
        if not apply_overrides:
            flag_concerns.extend(
                _confirm_or_flag_facts(series_facts, update, by=model_name, at=now)
            )
            continue
        if update.mode == "replace":
            series_facts["era_boundaries"] = [
                {**e.model_dump(), **prov} for e in update.era_boundaries
            ]
            series_facts["known_gaps"] = [
                {**g.model_dump(), **prov} for g in update.known_gaps
            ]
            series_facts["sub_series"] = [
                {**s.model_dump(), **prov} for s in update.sub_series
            ]
        else:
            _merge_facts(series_facts, update, prov)

    # Hard gate: critical deterministic regressions (include-collapse,
    # facts-wipe vs the previous curation) force escalation no matter
    # what the audit model concluded. Approval is necessary, not
    # sufficient; a human resolves these via catalog-review.
    # The auditor's own verdict, apart from the gates that may override it.
    # It replaces a person's verdict on the previous audit.
    review["auditor_approved"] = result.approve
    review.pop("resolved", None)
    if escalated:
        for c in gate_concerns:
            on_progress(f"  {c}")
        review["status"] = "escalated"
        action = "escalated"
    elif flag_concerns:
        review["status"] = "approved"
        action = "flagged"
    elif (apply_overrides and result.overrides) or result.fact_updates:
        review["status"] = "approved"
        action = "overridden"
    else:
        review["status"] = "approved"
        action = "approved"

    review["audited_by"] = model_name
    review["audited_at"] = now
    if usage is not None:
        review["usage"] = usage
    review["concerns"] = (
        result.concerns
        + gate_concerns
        + cap_concerns
        + flag_concerns
        + unknown_concerns
    )

    if not dry_run:
        canonicalize(data)
        safe_write_json(path, data)
    else:
        # A dry run has to show *what* it would change, not just how
        # much: an override on an already hand-edited album replaces
        # that album's trail entry, so the reviewer needs the targets.
        on_progress(f"Dry-run for {series_id}")
        on_progress(f"  Action: {action}")
        on_progress(f"  Concerns: {len(result.concerns)}")
        for c in result.concerns:
            on_progress(f"    - {c}")
        on_progress(f"  Overrides: {len(result.overrides)}")
        for o in result.overrides:
            on_progress(f"    - {o.action} {o.provider}:{o.album_id}: {o.reason}")
        on_progress(f"  Fact updates: {len(result.fact_updates)}")
        for update in result.fact_updates:
            on_progress(
                f"    - mode={update.mode} eras={len(update.era_boundaries)} "
                f"gaps={len(update.known_gaps)} sub_series={len(update.sub_series)}"
            )

    return action


@dataclass
class AuditAllResult:
    """Summary of auditing multiple series."""

    approved: int = 0
    flagged: int = 0
    escalated: int = 0
    overridden: int = 0
    failed: list[str] = field(default_factory=list)


async def audit_series(
    series_ids: list[str],
    *,
    model_name: str = _DEFAULT_MODEL,
    timeout: int = 600,
    force: bool = False,
    dry_run: bool = False,
    providers: list | None = None,
    on_progress: Progress = _noop,
    concurrency: int = 1,
    apply_overrides: bool = False,
) -> AuditAllResult:
    """Audit one or more series. Returns summary counts.

    ``concurrency`` series may run at once (2 is the tested default in
    the pipeline; more parallel LLM interactions only ever change
    progress interleaving, never results). Per-series failures are
    caught here and recorded, so one dead series cannot choose its
    neighbours.
    """

    async def audit_one_series(sid: str) -> str:
        on_progress(f"\n{sid}")
        try:
            usage = RunUsage()
            result = await audit_one(
                sid,
                model_name=model_name,
                timeout=timeout,
                force=force,
                providers=providers,
                on_progress=on_progress,
                usage=usage,
            )
            if result is None:
                record_event(
                    RunEvent(
                        series_id=sid,
                        phase="audit",
                        outcome=OUTCOME_SKIPPED,
                        detail="already up to date (see audit logs for the reason)",
                    )
                )
                return "skipped"
            on_progress(
                f"  [{sid}] Usage: {usage.requests} requests, "
                f"{usage.input_tokens} in / {usage.output_tokens} out tokens"
            )
            action = apply_audit(
                sid,
                result,
                model_name=model_name,
                dry_run=dry_run,
                on_progress=on_progress,
                usage=usage_summary(usage),
                apply_overrides=apply_overrides,
            )
            record_event(
                RunEvent(
                    series_id=sid,
                    phase="audit",
                    outcome=OUTCOME_OK,
                    detail=(
                        f"{action}: approve={result.approve}, "
                        f"{len(result.overrides)} overrides, "
                        f"{len(result.concerns)} concerns"
                    ),
                    usage=usage_summary(usage),
                )
            )
            return action
        except Exception as e:
            err = f"{type(e).__name__}: {e}" if str(e) else type(e).__name__
            on_progress(f"Failed: {err}")
            record_event(
                RunEvent(
                    series_id=sid, phase="audit", outcome=OUTCOME_FAILED, detail=err
                )
            )
            summary.failed.append(sid)
            return "failed"

    summary = AuditAllResult()

    on_progress(f"Auditing {len(series_ids)} series with {model_name}")
    results = await run_bounded(
        audit_one_series,
        series_ids,
        concurrency=concurrency,
    )
    for sid, action in zip(series_ids, results, strict=True):
        if action in ("skipped", "failed"):
            continue
        if action == "approved":
            summary.approved += 1
        elif action == "flagged":
            summary.flagged += 1
        elif action == "escalated":
            summary.escalated += 1
        else:
            summary.overridden += 1

    on_progress(
        f"\nDone: {summary.approved} approved, "
        f"{summary.flagged} flagged, "
        f"{summary.overridden} overridden, "
        f"{summary.escalated} escalated, "
        f"{len(summary.failed)} failed"
    )
    return summary
