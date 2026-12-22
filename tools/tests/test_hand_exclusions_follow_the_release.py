"""A person's exclusion holds for every copy of the release.

Reinhard Horn's translations were excluded by hand on Apple Music. When
Spotify's copies turned up in a later run, the run shipped them: each is
the only release of its song. A barcode names one release on both stores,
so the exclusion holds there too, and also when a store moves the release
to a new id.
"""

from typing import Any

import pytest

from lauschi_catalog.catalog.curate_ops import AlbumDecision, settle_batch_decisions
from tests.factories import album_record, decision

BARCODE = "0196873115320"


def _settle(
    decisions: list[AlbumDecision],
    prior: list[dict[str, Any]],
    *,
    content_type: str = "hoerspiel",
) -> None:
    settle_batch_decisions(
        decisions,
        discovered=[],
        pattern=None,
        entry=None,
        line_of=None,
        series_names=["Reinhard Horn"],
        seen_details={
            f"{d.provider}:{d.album_id}": {"tracks": [{"name": d.title}]}
            for d in decisions
        },
        prior_albums=prior,
        content_type=content_type,
    )


def _by_hand(album_id: str = "am", **fields: Any) -> dict[str, Any]:
    row: dict[str, Any] = {
        "provider": "apple_music",
        "include": False,
        "exclude_reason": "format_variant",
        "notes": "A translation.",
        "barcode": BARCODE,
        "decided_by": "operator",
        "decided_at": "2026-12-01T00:00:00+00:00",
    }
    return album_record(album_id, **(row | fields))


def _copy(album_id: str = "sp", **fields: Any) -> AlbumDecision:
    d = decision(album_id, title="I am super", **fields)
    d.barcode = BARCODE
    return d


def test_the_other_stores_copy_is_excluded_for_the_same_reason() -> None:
    d = _copy()
    _settle([d], [_by_hand()])
    assert (d.include, d.exclude_reason, d.decided_by) == (
        False,
        "format_variant",
        "operator",
    )
    assert d.notes == "Decided by hand on the copy apple_music:am: A translation."


def test_a_single_excluded_by_hand_does_not_return_as_the_only_release() -> None:
    d = _copy(include=False, exclude_reason="music_single")
    _settle([d], [_by_hand()], content_type="music")
    assert (d.include, d.exclude_reason) == (False, "format_variant")


def test_the_copy_a_store_moved_to_a_new_id_stays_out() -> None:
    d = _copy("new-id")
    _settle([d], [_by_hand("old-id", provider="spotify")])
    assert not d.include


def test_a_upc_and_its_ean_are_one_barcode() -> None:
    d = _copy()
    _settle([d], [_by_hand(barcode=BARCODE.lstrip("0"))])
    assert not d.include


@pytest.mark.parametrize(
    "reason", ["duplicate", "music_single", "partial_release", "compilation"]
)
def test_a_reason_about_what_else_the_store_has_stays_on_its_store(reason: str) -> None:
    d = _copy()
    _settle([d], [_by_hand(exclude_reason=reason)])
    assert d.include


def test_without_a_barcode_nothing_is_carried() -> None:
    d = decision("sp", title="I am super")
    _settle([d], [_by_hand(barcode="")])
    assert d.include


def test_a_person_who_included_another_copy_settled_it_themselves() -> None:
    kept = _by_hand("kept", include=True, exclude_reason=None)
    d = _copy()
    _settle([d], [_by_hand(), kept])
    assert d.include


def test_the_models_exclusion_is_not_carried() -> None:
    d = _copy()
    _settle([d], [_by_hand(decided_by="kimi-k2.6")])
    assert d.include


def test_an_album_of_another_entry_keeps_its_owner() -> None:
    d = _copy(
        include=False, exclude_reason="sub_series_bleed", notes="Belongs to 'horn_live'"
    )
    _settle([d], [_by_hand()])
    assert (d.exclude_reason, d.notes) == (
        "sub_series_bleed",
        "Belongs to 'horn_live'",
    )
