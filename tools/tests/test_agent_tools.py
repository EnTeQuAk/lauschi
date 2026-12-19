"""Tests for the shared agent FunctionToolset."""

import asyncio
import unittest
from collections.abc import Callable
from types import SimpleNamespace
from typing import Any

import pytest
from pydantic_ai import Agent
from pydantic_ai.messages import (
    ModelMessage,
    ModelRequest,
    ModelResponse,
    RetryPromptPart,
    ToolCallPart,
    ToolReturnPart,
)
from pydantic_ai.models import Model
from pydantic_ai.models.function import AgentInfo, FunctionModel
from pydantic_ai_harness.detect_loops import LoopNudgePart

from lauschi_catalog.agent_deps import AgentDeps
from lauschi_catalog.agent_tools import build_agent_tools
from lauschi_catalog.catalog.audit_ops import AuditDeps, _build_audit_agent
from lauschi_catalog.catalog.curate_ops import (
    CurateDeps,
    _build_batch_agent,
    _build_finalize_agent,
    _build_metadata_agent,
)
from lauschi_catalog.providers.base import Album, CatalogProvider
from lauschi_catalog.reference import ReferenceIndex
from tests.test_drift_barcodes import _Store
from tests.test_reference_index import fake_source
from tests.test_reference_index import index as fake_index


class TestBuildAgentTools(unittest.TestCase):
    def test_toolset_has_expected_tools(self) -> None:
        ts = build_agent_tools()
        assert set(ts.tools.keys()) == {
            "web_search",
            "fetch_page",
            "get_album_details",
            "lookup_reference_lines",
        }

    def test_toolset_tools_take_context(self) -> None:
        ts = build_agent_tools()
        for name, tool in ts.tools.items():
            assert tool.function_schema.takes_ctx, f"{name} should take RunContext"


class TestReferenceLookup(unittest.TestCase):
    def _ctx(self, index: ReferenceIndex | None) -> SimpleNamespace:
        deps = AgentDeps()
        deps.reference = index
        return SimpleNamespace(deps=deps)

    def test_an_unconfigured_index_is_reported_not_raised(self) -> None:
        tool = build_agent_tools().tools["lookup_reference_lines"].function
        result = tool(self._ctx(ReferenceIndex()), "TKKG")
        assert "not configured" in result["error"]

    def test_a_brand_comes_back_as_lines_of_titles_without_numbers(self) -> None:
        tool = build_agent_tools().tools["lookup_reference_lines"].function
        index = ReferenceIndex(fake_source(), use_cache=False)
        result = tool(self._ctx(index), "Kommissar Kugelblitz")
        assert result["series"] == "Kommissar Kugelblitz"
        assert result["lines"][0]["name"] == "Hörspiele zu den Büchern"
        assert result["lines"][0]["titles"] == ["Die rote Socke", "Sammelband"]
        assert "number" not in str(result), "numbers never come from the index"

    def test_products_the_index_files_under_no_line_come_back_apart(self) -> None:
        """A title missing from every line can still be the brand's: the
        index holds products it files nowhere. Without them the curator
        took "not in a line" for "not this series"."""
        tool = build_agent_tools().tools["lookup_reference_lines"].function
        index = ReferenceIndex(fake_source(), use_cache=False)

        result = tool(self._ctx(index), "Kommissar Kugelblitz")

        assert result["products_without_a_line"] == [
            {
                "title": "Der grüne Schal",
                "label": "EUROPA mini",
                "kind": "RADIOPLAY",
                "minutes": 48,
            }
        ]
        assert "number" not in str(result), "numbers never come from the index"


class _Shelf(_Store):
    """A store whose album details are the albums it holds."""

    def album_details(self, album_id: str) -> Album | None:
        return next((a for a in self.albums if a.id == album_id), None)


@pytest.mark.parametrize(
    ("providers", "provider", "album_id", "error"),
    [
        ([], "spotify", "A" * 22, "This run cannot look albums up on spotify."),
        (
            [_Shelf([])],
            "apple_music",
            "1685880726",
            "apple_music has no album with this id.",
        ),
    ],
    ids=["no such provider in the run", "the store has no such album"],
)
def test_an_album_without_details_is_answered_with_why(
    providers: list[CatalogProvider], provider: str, album_id: str, error: str
) -> None:
    """An eval batch, whose run has no providers, asked for one album four
    times and got an empty list each time (2026-12-17). An empty list
    does not say whether the id is wrong or the details are just not
    there, so every id it asked for comes back with the reason."""
    tool = build_agent_tools().tools["get_album_details"].function
    deps = AgentDeps(providers=providers)

    result = tool(SimpleNamespace(deps=deps), provider, [album_id])

    assert result == [{"id": album_id, "error": error}]


def test_details_the_run_holds_come_back_without_a_provider() -> None:
    """An eval case holds its albums' details and runs without providers,
    so the tool answers from what the run holds before it asks a store."""
    tool = build_agent_tools().tools["get_album_details"].function
    detail = {"provider": "spotify", "id": "A" * 22, "name": "Folge 1"}
    deps = AgentDeps(seen_details={f"spotify:{'A' * 22}": detail})

    result = tool(SimpleNamespace(deps=deps), "spotify", ["A" * 22])

    assert result == [detail]


def _lookups(n: int) -> ModelResponse:
    return ModelResponse(
        parts=[
            ToolCallPart(
                "lookup_reference_lines",
                {"series_name": f"Serie {i}"},
                tool_call_id=f"lookup{i}",
            )
            for i in range(n)
        ]
    )


def _refused(part: ToolReturnPart | RetryPromptPart) -> bool:
    if not isinstance(part, ToolReturnPart):
        return False
    return (part.metadata or {}).get("origin", "").endswith("tool_budgets.refusal.v1")


async def _answer_first_tool_calls(
    agent: Agent[Any, Any], deps: AgentDeps
) -> list[ToolReturnPart | RetryPromptPart]:
    """Run until the model's first tool calls are answered, then stop."""
    async with agent.iter("go", deps=deps) as run:
        async for node in run:
            if Agent.is_model_request_node(node):
                answers = [
                    p
                    for p in node.request.parts
                    if isinstance(p, ToolReturnPart | RetryPromptPart)
                ]
                if answers:
                    return answers
    raise AssertionError("the run ended before any tool call was answered")


@pytest.mark.parametrize(
    ("build", "make_deps"),
    [
        (_build_metadata_agent, CurateDeps),
        (_build_batch_agent, CurateDeps),
        (_build_finalize_agent, CurateDeps),
        (_build_audit_agent, AuditDeps),
    ],
)
def test_a_call_past_the_budget_is_answered_and_written_to_the_transcript(
    build: Callable[[Model], Agent[Any, Any]], make_deps: Callable[[], AgentDeps]
) -> None:
    """A spent budget is an answer the model decides with, not a
    ModelRetry: a retry counts against pydantic-ai's per-tool cap, and
    the third call past the budget once ended a whole audit (Wieso?
    Weshalb? Warum?, chunk 7, 2026-09-06). The refusal goes to the
    transcript like any other tool call, or a run that starved shows
    nothing of it."""
    lines: list[str] = []
    deps = make_deps()
    deps.on_progress = lines.append
    agent = build(FunctionModel(lambda messages, info: _lookups(6)))

    returns = asyncio.run(_answer_first_tool_calls(agent, deps))

    assert [p.tool_call_id for p in returns if _refused(p)] == ["lookup5"]
    assert any(
        line.startswith("  lookup_reference_lines('Serie 5') -> refused:")
        for line in lines
    ), lines


def test_a_batch_after_a_busy_batch_has_its_whole_budget() -> None:
    """Every batch of a series runs on the same deps. A budget counted on
    the deps ran out for the whole series: Madita's last batch and
    Otfried Preußler's third (2026-11-15) had no reference lookups left."""

    def respond(messages: list[ModelMessage], info: AgentInfo) -> ModelResponse:
        last = messages[-1]
        if isinstance(last, ModelRequest) and any(
            isinstance(p, ToolReturnPart) for p in last.parts
        ):
            return ModelResponse(
                parts=[ToolCallPart(info.output_tools[0].name, {"albums": []})]
            )
        return _lookups(5)

    agent = _build_batch_agent(FunctionModel(respond))
    deps = CurateDeps(pattern=None, all_decisions=[])

    returns: list[ToolReturnPart] = []
    for _batch in range(2):
        result = asyncio.run(agent.run("batch", deps=deps))
        returns += [
            p
            for m in result.new_messages()
            for p in m.parts
            if isinstance(p, ToolReturnPart) and p.tool_name == "lookup_reference_lines"
        ]

    assert len(returns) == 10
    assert all("not configured" in p.content["error"] for p in returns), [
        p.content for p in returns
    ]


@pytest.mark.parametrize(
    ("build", "make_deps", "call", "line"),
    [
        (
            _build_finalize_agent,
            CurateDeps,
            ToolCallPart("search_excluded_albums", {"query": "Kinofilm"}),
            "  search_excluded_albums('Kinofilm') -> 0 results",
        ),
        (
            _build_finalize_agent,
            CurateDeps,
            ToolCallPart("propose_series_facts", {}),
            "  propose_series_facts([], [], []) -> No new facts proposed"
            " (all already documented or empty).",
        ),
        (
            _build_finalize_agent,
            CurateDeps,
            ToolCallPart("propose_pattern_update", {"patterns": []}),
            "  propose_pattern_update([]) -> retry: patterns list cannot be empty",
        ),
        (
            _build_metadata_agent,
            CurateDeps,
            ToolCallPart("check_pattern_coverage", {"pattern": "^Folge (\\d+)"}),
            "  check_pattern_coverage('^Folge (\\\\d+)') -> 0/0 = 0%",
        ),
    ],
    ids=["a list", "a text", "a retry", "its own line"],
)
def test_every_tool_call_is_written_to_the_transcript_once(
    build: Callable[[Model], Agent[Any, Any]],
    make_deps: Callable[[], AgentDeps],
    call: ToolCallPart,
    line: str,
) -> None:
    """A tool the hooks have no line for wrote nothing, unless it wrote
    its own, and a ModelRetry never reached the transcript: a finalize
    that kept proposing a pattern the run refused showed none of it."""
    lines: list[str] = []
    deps = make_deps()
    deps.on_progress = lines.append
    agent = build(FunctionModel(lambda m, i: ModelResponse(parts=[call])))

    asyncio.run(_answer_first_tool_calls(agent, deps))

    assert lines == [line]


async def _answers_before_nudge(
    agent: Agent[Any, Any], deps: AgentDeps
) -> list[ToolReturnPart | RetryPromptPart]:
    """Run until the model is nudged out of a loop, and return what its
    tool calls got back before that."""
    async with agent.iter("go", deps=deps) as run:
        async for _node in run:
            answers: list[ToolReturnPart | RetryPromptPart] = []
            for message in run.all_messages():
                for part in message.parts:
                    if isinstance(part, LoopNudgePart):
                        return answers
                    if isinstance(part, ToolReturnPart | RetryPromptPart):
                        answers.append(part)
    raise AssertionError("the run ended without a nudge")


@pytest.mark.parametrize(
    ("build", "make_deps"),
    [
        (_build_metadata_agent, CurateDeps),
        (_build_batch_agent, CurateDeps),
        (_build_finalize_agent, CurateDeps),
        (_build_audit_agent, AuditDeps),
    ],
)
def test_a_call_that_keeps_getting_the_same_answer_is_nudged(
    build: Callable[[Model], Agent[Any, Any]], make_deps: Callable[[], AgentDeps]
) -> None:
    """An eval batch asked for the details of one album four times and got
    the same empty answer each time (2026-12-17). The third identical
    answer is the cue to tell the model it is going in circles, and the
    transcript shows that it was told."""
    lines: list[str] = []
    deps = make_deps()
    deps.on_progress = lines.append
    call = ToolCallPart(
        "get_album_details",
        {"provider": "spotify", "album_ids": ["A" * 22]},
    )
    agent = build(FunctionModel(lambda m, i: ModelResponse(parts=[call])))

    answers = asyncio.run(_answers_before_nudge(agent, deps))

    assert len(answers) == 3
    assert any(line.startswith("  [loop] ") for line in lines), lines


@pytest.mark.parametrize(
    ("index", "series_name", "line"),
    [
        (
            fake_index,
            "Kommissar Kugelblitz",
            "  lookup_reference_lines('Kommissar Kugelblitz')"
            " -> 'Kommissar Kugelblitz', 2 line(s)",
        ),
        (
            fake_index,
            "Gibt es nicht",
            "  lookup_reference_lines('Gibt es nicht')"
            " -> error: No series named 'Gibt es nicht' in the index.",
        ),
        (
            ReferenceIndex,
            "TKKG",
            "  lookup_reference_lines('TKKG') -> error: The public reference"
            " index is not configured (REFERENCE_INDEX_SOURCE).",
        ),
    ],
    ids=["found", "not in the index", "not configured"],
)
def test_every_reference_lookup_is_written_to_the_transcript(
    index: Callable[[], ReferenceIndex], series_name: str, line: str
) -> None:
    """A lookup that finds nothing is part of why a batch decided as it
    did, so the transcript shows it like a lookup that found a brand."""
    lines: list[str] = []
    deps = CurateDeps()
    deps.reference = index()
    deps.on_progress = lines.append
    call = ToolCallPart("lookup_reference_lines", {"series_name": series_name})
    agent = _build_batch_agent(FunctionModel(lambda m, i: ModelResponse(parts=[call])))

    asyncio.run(_answer_first_tool_calls(agent, deps))

    assert lines == [line]
