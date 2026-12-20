"""An album that ships in another catalog series belongs to that series.

Each Astrid Lindgren child carried Ferien auf Saltkrokan albums and each
Cornelia Funke child Wilde Hühner ones as ownerless bleed (2026-09-30):
the series share an artist page but not a family. Which series ships an
album is a catalog fact, so ownership follows it, family or not.
"""

from lauschi_catalog.catalog.curate_ops import (
    _name_catalog_owners,
    _route_to_catalog_owners,
)
from lauschi_catalog.catalog.models import CatalogEntry, ProviderConfig
from lauschi_catalog.catalog.partition import bleed_owner, catalog_album_owners
from tests.factories import decision


def _entry(sid: str, *album_ids: str, content_type: str | None = None) -> CatalogEntry:
    albums = [{"id": i, "title": f"Titel {i}"} for i in album_ids]
    return CatalogEntry(
        id=sid,
        title=sid,
        content_type=content_type,
        providers={
            "spotify": ProviderConfig(
                artist_ids=["lindgren"], album_ids=list(album_ids), albums=albums
            )
        },
    )


CATALOG = [
    _entry("madita", "m1"),
    _entry("ferien_auf_saltkrokan", "s1", "s2"),
    _entry("pippi", "p1", "shared"),
    _entry("michel", "shared"),
]


def test_owners_are_the_other_series_that_ship_the_album() -> None:
    owners = catalog_album_owners(CATALOG, "madita")
    assert owners[("spotify", "s1")] == "ferien_auf_saltkrokan"
    assert ("spotify", "m1") not in owners
    # shipped by two other series: no single owner to name
    assert ("spotify", "shared") not in owners


def test_a_music_artist_shares_what_another_music_artist_ships() -> None:
    # A collaboration album stands on every credited artist's page and
    # ships under each of them. A Hörspiel that ships an album still owns it.
    catalog = [
        _entry("schnabi_schnabel", "schlaflied", content_type="music"),
        _entry("senta", content_type="music"),
        _entry("sentas_welt", "hoerspiel"),
    ]
    assert catalog_album_owners(catalog, "senta") == {
        ("spotify", "hoerspiel"): "sentas_welt"
    }


def test_a_music_sibling_still_owns_what_it_ships() -> None:
    lernland = _entry("lichterkinder_lernland", content_type="music")
    lernland.split_from = "lichterkinder"
    weihnacht = _entry("lichterkinder_weihnacht", "advent", content_type="music")
    weihnacht.split_from = "lichterkinder"
    catalog = [
        _entry("lichterkinder", content_type="music"),
        lernland,
        weihnacht,
    ]
    assert catalog_album_owners(catalog, "lichterkinder_lernland") == {
        ("spotify", "advent"): "lichterkinder_weihnacht"
    }


def test_an_undecided_album_another_series_ships_is_its_bleed() -> None:
    owners = catalog_album_owners(CATALOG, "madita")
    remaining = [
        {"provider": "spotify", "id": "s1", "name": "Ferien auf Saltkrokan 1"},
        {"provider": "spotify", "id": "new", "name": "Madita 9"},
    ]
    decided, still = _route_to_catalog_owners(remaining, owners)
    assert [a["id"] for a in still] == ["new"]
    (d,) = decided
    assert (d.album_id, d.include, d.exclude_reason) == (
        "s1",
        False,
        "sub_series_bleed",
    )
    assert bleed_owner(d.notes) == "ferien_auf_saltkrokan"
    assert d.decided_by == "route"


def test_a_carried_ownerless_exclusion_names_its_owner() -> None:
    owners = catalog_album_owners(CATALOG, "madita")
    stray = decision("s1", include=False, exclude_reason="sub_series_bleed")
    kept_in = decision("s2", include=True)
    operator = decision("p1", include=False, exclude_reason="sub_series_bleed")
    operator.decided_by = "operator"
    named = _name_catalog_owners([stray, kept_in, operator], owners)
    assert named == 1
    assert bleed_owner(stray.notes) == "ferien_auf_saltkrokan"
    assert kept_in.include and not kept_in.notes
    assert bleed_owner(operator.notes) is None


def _family_member(sid: str, split_from: str | None, *album_ids: str) -> CatalogEntry:
    albums = [{"id": i, "title": f"Titel {i}"} for i in album_ids]
    return CatalogEntry(
        id=sid,
        title=sid,
        split_from=split_from,
        providers={
            "spotify": ProviderConfig(
                artist_ids=["lilli"], album_ids=list(album_ids), albums=albums
            )
        },
    )


FAMILY = [
    _family_member("hexe_lilli", None, "main1"),
    _family_member("hexe_lilli_erstleser", "hexe_lilli", "erst1"),
    _family_member("hexe_lilli_kinofilm", "hexe_lilli", "film1"),
    _entry("wilde_huehner", "wh1"),
]


def test_the_root_takes_its_childrens_claims_from_their_curations() -> None:
    """The root's claims come from its children's current curations, not
    from what series.json shipped at the last apply. A series outside the
    family still owns what it ships."""
    owners = catalog_album_owners(FAMILY, "hexe_lilli")
    assert ("spotify", "main1") not in owners
    assert ("spotify", "erst1") not in owners
    assert ("spotify", "film1") not in owners
    assert owners[("spotify", "wh1")] == "wilde_huehner"


def test_a_child_leaves_what_a_sibling_ships_to_that_sibling() -> None:
    """Otfried Preußler's Hörbücher line claimed the readings of "Die
    kleine Hexe" and "Der kleine Wassermann", which their own entries
    ship, so they would have shipped twice."""
    owners = catalog_album_owners(FAMILY, "hexe_lilli_erstleser")
    assert owners[("spotify", "film1")] == "hexe_lilli_kinofilm"
    assert ("spotify", "main1") not in owners
    assert ("spotify", "erst1") not in owners
    assert owners[("spotify", "wh1")] == "wilde_huehner"
