"""Where the Apple Music provider reads the MusicKit key from."""

from lauschi_catalog.catalog.paths import checkout_root
from lauschi_catalog.providers import apple_music
from tests.conftest import ScratchCatalog


def test_a_run_against_a_scratch_root_reads_the_key_from_the_checkout(
    scratch_catalog: ScratchCatalog,
) -> None:
    # The whole-series eval curates in a scratch LAUSCHI_REPO_ROOT, which
    # holds catalog data and no MusicKit key.
    assert apple_music._key_path() == (
        checkout_root() / "android" / "app" / "AuthKey_PWHK2R76T9.p8"
    )
