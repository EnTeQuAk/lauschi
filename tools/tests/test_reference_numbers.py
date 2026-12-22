"""Episode numbers from the reference index, for albums whose store names none.

The Conni readings are numbered books, but both stores list them by title
alone. The index has the number, and an album takes it when its title is
exactly the index's title. A wrong number shows up in the app as "Folge 7",
so everything less certain stays unnumbered.
"""

import pytest
from click.testing import CliRunner

from lauschi_catalog.catalog.curate_ops import (
    _drop_unsupported_numbers,
    _preseed_decisions,
    _reextract_episode_numbers,
    _settle_number_reuse,
)
from lauschi_catalog.catalog.models import CatalogEntry, ProviderConfig
from lauschi_catalog.catalog.reference_numbers import index_numbers
from lauschi_catalog.commands import number as number_cmd
from lauschi_catalog.reference import (
    ReferenceEpisode,
    ReferenceIndex,
    ReferenceLine,
    ReferenceProduct,
    ReferenceSeries,
)
from tests.conftest import ScratchCatalog
from tests.factories import album_record, decision


def _line(name: str, episodes: dict[int, str]) -> ReferenceLine:
    return ReferenceLine(
        name, [ReferenceEpisode(str(n), title, None) for n, title in episodes.items()]
    )


def _entry(*albums: tuple[str, int | None], title: str = "Conni") -> CatalogEntry:
    """An entry on Spotify, its album ids being the titles."""
    rows = [{"id": name, "title": name, "episode": n} for name, n in albums]
    return CatalogEntry(
        id="conni", title=title, providers={"spotify": ProviderConfig(albums=rows)}
    )


def _numbers(entry: CatalogEntry, *lines: ReferenceLine) -> dict[str, int]:
    found = index_numbers(entry, lines, brand=[entry.title])
    return {album_id: number for (_, album_id), number in found.items()}


BOOKS = _line(
    "Hörbücher", {1: "Conni macht Musik", 2: "Conni auf dem Reiterhof", 3: "Der Brief"}
)


@pytest.mark.parametrize(
    ("title", "number"),
    [
        ("Conni macht Musik", 1),
        ("Macht Musik! (Ungekürzt)", 1),
        ("Conni - Auf dem Reiterhof - Das Hörspiel", 2),
        ("Conni macht laute Musik", None),
        ("Conni macht", None),
    ],
)
def test_only_the_exact_title_takes_the_index_number(
    title: str, number: int | None
) -> None:
    expected = {} if number is None else {title: number}
    assert _numbers(_entry((title, None)), BOOKS) == expected


def test_titles_that_share_their_words_in_another_order_are_different() -> None:
    line = _line("Hörbücher", {1: "Hund jagt Katze"})
    assert _numbers(_entry(("Katze jagt Hund", None)), line) == {}


def test_a_number_of_the_store_stays_and_is_not_given_twice() -> None:
    entry = _entry(("Der Brief", 3), ("Folge 1", 1), ("Conni macht Musik", None))
    assert _numbers(entry, BOOKS) == {}


def test_a_title_that_names_its_own_number_does_not_take_another() -> None:
    other = _entry(("Der Brief (Conni, Folge 12)", None))
    assert _numbers(other, BOOKS) == {}
    same = _entry(("Der Brief (Conni, Band 3)", None))
    assert _numbers(same, BOOKS) == {"Der Brief (Conni, Band 3)": 3}


def test_two_albums_or_two_episodes_of_one_title_stay_unnumbered() -> None:
    twice = _entry(("Der Brief", None), ("Der Brief (Gekürzt)", None))
    assert _numbers(twice, BOOKS) == {}
    line = _line("Hörbücher", {1: "Der Brief", 2: "Der Brief"})
    assert _numbers(_entry(("Der Brief", None)), line) == {}


def test_a_number_the_line_gives_two_titles_goes_to_neither() -> None:
    line = ReferenceLine(
        "Hörbücher",
        [
            ReferenceEpisode("1", "Das Einhorn", None),
            ReferenceEpisode("1", "Der Stern", None),
            ReferenceEpisode("2", "Der Drache", None),
        ],
    )
    entry = _entry(("Das Einhorn", None), ("Der Stern", None), ("Der Drache", None))
    assert _numbers(entry, line) == {"Der Drache": 2}


def test_a_second_line_that_counts_from_one_again_gives_no_numbers() -> None:
    specials = _line("Specials", {1: "Weihnachten"})
    entry = _entry(
        ("Conni macht Musik", None), ("Der Brief", None), ("Weihnachten", None)
    )
    assert _numbers(entry, specials, BOOKS) == {
        "Conni macht Musik": 1,
        "Der Brief": 3,
    }


def test_a_line_that_counts_on_from_the_first_one_gives_its_numbers_too() -> None:
    second_season = _line("Staffel 2", {4: "Weihnachten"})
    entry = _entry(
        ("Conni macht Musik", None), ("Der Brief", None), ("Weihnachten", None)
    )
    assert _numbers(entry, second_season, BOOKS) == {
        "Conni macht Musik": 1,
        "Der Brief": 3,
        "Weihnachten": 4,
    }


def test_an_entry_the_index_numbers_differently_stays_as_it_is() -> None:
    entry = _entry(("Conni auf dem Reiterhof", 7), ("Der Brief", None))
    assert _numbers(entry, BOOKS) == {}


def test_a_numbered_entry_needs_one_number_the_line_agrees_with() -> None:
    other_line = _entry(("Ganz anders", 9), ("Der Brief", None))
    assert _numbers(other_line, BOOKS) == {}
    same_line = _entry(("Conni auf dem Reiterhof", 2), ("Der Brief", None))
    assert _numbers(same_line, BOOKS) == {"Der Brief": 3}


# ── A re-curate keeps the number ──────────────────────────────────────────

PATTERN = r"^Folge (\d+)"
NO_NUMBER_IN_TRACKS = {"spotify:x": {"tracks": [{"name": "Kapitel 1"}]}}


def test_an_index_number_is_carried_into_the_next_run() -> None:
    row = album_record(
        "x", title="Der Brief", episode_num=3, number_from="reference_index"
    )
    page = [{"provider": "spotify", "id": "x"}]
    carried, _ = _preseed_decisions(page, {"albums": [row]})
    assert _drop_unsupported_numbers(carried, NO_NUMBER_IN_TRACKS, PATTERN) == 0
    assert (carried[0].episode_num, carried[0].number_from) == (3, "reference_index")


def test_the_number_in_a_title_replaces_the_index_number() -> None:
    d = decision(
        "x", title="Folge 5: Der Brief", episode_num=3, number_from="reference_index"
    )
    assert _reextract_episode_numbers([d], PATTERN) == 1
    assert (d.episode_num, d.number_from) == (5, None)


def test_an_index_number_gives_way_to_a_store_number() -> None:
    from_index = decision(
        "x",
        title="Der Brief",
        episode_num=3,
        release_date="2024-01-01",
        number_from="reference_index",
    )
    from_title = decision(
        "y", title="Folge 3: Musik", episode_num=3, release_date="2010-01-01"
    )
    assert _settle_number_reuse([from_index, from_title], ["Conni"]) == 1
    assert (from_index.episode_num, from_index.number_from) == (None, None)
    assert from_title.episode_num == 3


# ── The command ───────────────────────────────────────────────────────────


class _Source:
    def names(self) -> dict[int, str]:
        return {1: "Conni"}

    def series(self, series_id: int) -> ReferenceSeries:
        return ReferenceSeries(series_id, "Conni", [BOOKS])

    def products(self, query: str) -> list[ReferenceProduct]:
        return []

    def barcodes(self, series_id: int) -> dict[int, str]:
        return {}


@pytest.fixture
def conni(
    scratch_catalog: ScratchCatalog, monkeypatch: pytest.MonkeyPatch
) -> ScratchCatalog:
    monkeypatch.setattr(
        number_cmd, "ReferenceIndex", lambda: ReferenceIndex(_Source(), use_cache=False)
    )
    monkeypatch.delenv("REFERENCE_INDEX_MAP", raising=False)
    titles = ("Conni macht Musik", "Conni auf dem Reiterhof", "Neu")
    scratch_catalog.write_series(
        {
            "id": "conni",
            "title": "Conni",
            "providers": {
                "spotify": {"albums": [{"id": t, "title": t} for t in titles]}
            },
        }
    )
    scratch_catalog.write_curation(
        {
            "id": "conni",
            "albums": [
                album_record("Conni macht Musik", decided_by="kimi-k2.6"),
                album_record("Conni auf dem Reiterhof", include=False),
                album_record("Neu"),
            ],
        }
    )
    return scratch_catalog


def test_number_writes_the_numbers_and_where_they_come_from(
    conni: ScratchCatalog,
) -> None:
    result = CliRunner().invoke(number_cmd.number, ["conni"])
    assert result.exit_code == 0, result.output
    music, stables, other = conni.read_curation("conni")["albums"]
    assert (music["episode_num"], music["number_from"]) == (1, "reference_index")
    assert music["decided_by"] == "kimi-k2.6"
    assert stables["episode_num"] is None
    assert other["episode_num"] is None


def test_a_dry_run_shows_the_numbers_and_writes_nothing(conni: ScratchCatalog) -> None:
    before = conni.read_curation("conni")
    result = CliRunner().invoke(number_cmd.number, ["conni", "--dry-run"])
    assert result.exit_code == 0, result.output
    assert "Conni macht Musik" in result.output
    assert conni.read_curation("conni") == before


def test_number_refuses_an_unknown_entry(conni: ScratchCatalog) -> None:
    result = CliRunner().invoke(number_cmd.number, ["connni"])
    assert result.exit_code == 1
    assert "connni" in result.output
