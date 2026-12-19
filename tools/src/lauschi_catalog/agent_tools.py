"""Shared tools for pipeline agents.

Builds a FunctionToolset with web_search, fetch_page, get_album_details
and lookup_reference_lines. All pipeline agents (curate metadata, batch,
finalize, audit) use these via toolsets=[build_agent_tools()], and
attach the capabilities that report and limit their tool calls with
capabilities=build_agent_capabilities().

The toolset is typed as FunctionToolset[AgentDeps]. Since pydantic-ai's
AgentDepsT is contravariant, this is compatible with Agent[CurateDeps]
and Agent[AuditDeps] where both inherit from AgentDeps.
"""

from pydantic_ai import FunctionToolset, RunContext
from pydantic_ai.capabilities import AbstractCapability
from pydantic_ai_harness import DetectLoops, ToolBudgets

from lauschi_catalog.agent_deps import AgentDeps
from lauschi_catalog.agent_hooks import build_progress_hooks
from lauschi_catalog.providers._validate import explain_invalid, is_valid_id
from lauschi_catalog.reference import ReferenceIndex
from lauschi_catalog.search import brave_search
from lauschi_catalog.search import fetch_page as _fetch_page


def build_agent_capabilities() -> list[AbstractCapability[AgentDeps]]:
    """What every pipeline agent runs with, in this order.

    The progress hooks come first, so they wrap the budgets and see the
    calls those refuse. `DetectLoops` tells the model when it repeats a
    tool call that keeps getting the same answer, and the hooks write
    that nudge to the transcript.
    """
    return [build_progress_hooks(), build_tool_budgets(), DetectLoops()]


def build_tool_budgets() -> ToolBudgets[AgentDeps]:
    """How often one agent run may call each of the shared tools.

    The budget is per run, so every batch of a series and every retry of
    a batch starts with all of it. A call past it is answered with how
    much was used, not raised as ModelRetry: a retry counts against
    pydantic-ai's per-tool cap, and the third call past the budget would
    end the whole run. PHASE_metadata.md and PHASE_finalize.md name the
    search and fetch budgets, so a change here belongs there too.
    """
    return ToolBudgets(
        per_tool={
            "web_search": 10,
            "fetch_page": 2,
            # It stops a loop, it does not save calls.
            "get_album_details": 40,
            "lookup_reference_lines": 5,
        }
    )


def build_agent_tools() -> FunctionToolset[AgentDeps]:
    """Build a toolset with web search, page fetching, and album details."""
    ts: FunctionToolset[AgentDeps] = FunctionToolset()

    @ts.tool
    def web_search(ctx: RunContext[AgentDeps], query: str) -> list[dict]:
        """Search the web for series information (e.g. episode lists, background)."""
        return brave_search(query, count=5)

    @ts.tool
    def fetch_page(ctx: RunContext[AgentDeps], url: str) -> str:
        """Fetch a web page for detailed information. Max 4000 chars returned."""
        return _fetch_page(url, max_chars=4000)

    @ts.tool
    def get_album_details(
        ctx: RunContext[AgentDeps],
        provider: str,
        album_ids: list[str],
    ) -> list[dict]:
        """Fetch full album details (track listing) from a provider."""
        results: list[dict] = []
        invalid = [aid for aid in album_ids if not is_valid_id(provider, aid)]
        valid_ids = [aid for aid in album_ids if is_valid_id(provider, aid)]
        for bad in invalid:
            results.append({"id": bad, "error": explain_invalid(provider, bad)})

        target = next((p for p in ctx.deps.providers if p.name == provider), None)
        for aid in valid_ids:
            key = f"{provider}:{aid}"
            if key in ctx.deps.seen_details:
                results.append(ctx.deps.seen_details[key])
                continue
            if target is None:
                results.append(
                    {
                        "id": aid,
                        "error": f"This run cannot look albums up on {provider}.",
                    }
                )
                continue
            album = target.album_details(aid)
            if album is None:
                results.append(
                    {"id": aid, "error": f"{provider} has no album with this id."}
                )
                continue
            detail = {
                "provider": provider,
                "id": album.id,
                "name": album.name,
                "release_date": album.release_date,
                "total_tracks": album.total_tracks,
                "label": album.label,
                "artists": album.artists,
                "tracks": [
                    {"name": t.name, "duration_ms": t.duration_ms} for t in album.tracks
                ],
            }
            ctx.deps.seen_details[key] = detail
            results.append(detail)
        return results

    @ts.tool
    def lookup_reference_lines(ctx: RunContext[AgentDeps], series_name: str) -> dict:
        """Look a brand up in the public reference index: its lines, each with
        the episode titles that belong to it.

        Use it to place an album in a line and for the names of a
        brand's lines. It carries no episode numbers on purpose: numbers
        come from the provider metadata, never from here. The index
        lags behind new releases and lists only licensed titles: an
        absent title proves nothing.

        The index also holds releases of the brand that it files under
        no line. They come back as ``products_without_a_line``, with
        label and running time. They are the brand's. Which line each
        belongs to the index does not say: compare label, running time
        and the form of the title with the titles that are in a line.
        """
        if ctx.deps.reference is None:
            ctx.deps.reference = ReferenceIndex()
        index = ctx.deps.reference
        if not index.configured:
            return {
                "error": "The public reference index is not configured (REFERENCE_INDEX_SOURCE)."
            }
        found = index.lines_for(series_name)
        if found is None:
            return {"error": f"No series named {series_name!r} in the index."}
        return {
            "series": found.name,
            "lines": [
                {"name": line.name, "titles": [e.title for e in line.episodes]}
                for line in found.lines
            ],
            "products_without_a_line": [
                {
                    "title": product.title,
                    "label": product.label,
                    "kind": product.kind,
                    "minutes": (product.seconds or 0) // 60,
                }
                for product in index.without_a_line(found)
            ],
        }

    return ts
