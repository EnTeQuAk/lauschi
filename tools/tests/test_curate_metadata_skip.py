"""A run of a series the catalog holds with its pattern asks no metadata agent.

Its id, title, aliases and pattern are the catalog's, so all the agent
added was an age note and a few notes for the web UI. It still ran on
every re-curate, also when no album was left to decide.
"""

from typing import Any

import pytest
from pydantic_ai import Agent
from pydantic_ai.models.test import TestModel

from lauschi_catalog.catalog import curate_ops
from lauschi_catalog.catalog.curate_ops import (
    CurateDeps,
    DiscoveryResult,
    SeriesFacts,
    SeriesMetadata,
)
from tests.factories import entry

pytestmark = pytest.mark.anyio

PRIOR = {
    "albums": [],
    "age_note": "ab 6 Jahren",
    "curator_notes": "Hörspiel nach den Büchern.",
}


@pytest.fixture
def metadata_runs(monkeypatch: pytest.MonkeyPatch) -> list[str]:
    """No discovery, no albums, and a record of every metadata agent built."""
    monkeypatch.setattr(
        curate_ops, "build_model", lambda _name, _key: TestModel(call_tools=[])
    )

    async def no_albums(*_a: Any, **_k: Any) -> DiscoveryResult:
        return DiscoveryResult(
            all_albums=[], artist_ids={}, provider_errors=[], incomplete=False
        )

    monkeypatch.setattr(curate_ops, "_run_discovery", no_albums)
    built: list[str] = []

    def metadata_agent(model: Any, **_k: Any) -> Agent[CurateDeps, SeriesMetadata]:
        built.append("metadata")
        return Agent(model, output_type=SeriesMetadata, instructions="")

    monkeypatch.setattr(curate_ops, "_build_metadata_agent", metadata_agent)
    return built


def _catalog(monkeypatch: pytest.MonkeyPatch, **kw: Any) -> None:
    held = entry("kira", "Kira Kolumna", aliases=["Kira"], **kw)
    monkeypatch.setattr(curate_ops, "lookup_catalog_entry", lambda _id: held)
    monkeypatch.setattr(curate_ops, "load_catalog", lambda: [held])
    monkeypatch.setattr(curate_ops, "albums_left_by_lines", lambda _id: {})


async def _run() -> curate_ops.CuratedSeries:
    return await curate_ops._run_large(
        "Kira Kolumna",
        [],
        model_name="test",
        api_key="test",
        timeout=60,
        existing_curation=PRIOR,
        existing_facts=SeriesFacts(),
        series_id="kira",
    )


async def test_a_series_the_catalog_holds_with_its_pattern_asks_no_agent(
    metadata_runs: list[str], monkeypatch: pytest.MonkeyPatch
) -> None:
    _catalog(monkeypatch, episode_pattern=r"^Folge (\d+):")

    result = await _run()

    assert metadata_runs == []
    assert (result.id, result.title, result.aliases) == (
        "kira",
        "Kira Kolumna",
        ["Kira"],
    )
    assert result.episode_pattern == r"^Folge (\d+):"
    assert (result.age_note, result.curator_notes) == (
        "ab 6 Jahren",
        "Hörspiel nach den Büchern.",
    )
    assert result.usage_by_phase["metadata"]["requests"] == 0


async def test_a_series_without_a_pattern_still_asks_the_agent_for_one(
    metadata_runs: list[str], monkeypatch: pytest.MonkeyPatch
) -> None:
    _catalog(monkeypatch)

    await _run()

    assert metadata_runs == ["metadata"]
