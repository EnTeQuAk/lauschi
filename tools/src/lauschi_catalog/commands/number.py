"""Number albums by the reference index where the store names no number."""

import click
from rich.console import Console

from lauschi_catalog.catalog.loader import load_catalog
from lauschi_catalog.catalog.paths import curation_path
from lauschi_catalog.catalog.reference_map import load_overrides, map_catalog
from lauschi_catalog.catalog.reference_numbers import index_numbers, write_numbers
from lauschi_catalog.reference import ReferenceIndex

console = Console()


@click.command()
@click.argument("series_ids", nargs=-1)
@click.option(
    "--dry-run", "-n", is_flag=True, help="Show the numbers without writing them"
)
def number(series_ids: tuple[str, ...], dry_run: bool) -> None:
    """Number albums by the reference index (all entries by default).

    An album without a number takes the one the index gives the same title.
    A number the store names always stays. The numbers go into the curations,
    so run apply for the entries it names afterwards.
    """
    index = ReferenceIndex()
    if not index.configured:
        console.print(
            "[yellow]REFERENCE_INDEX_SOURCE is not set (see .env.example)[/yellow]"
        )
        raise SystemExit(1)
    catalog = load_catalog()
    entries = {entry.id: entry for entry in catalog}
    unknown = [series_id for series_id in series_ids if series_id not in entries]
    if unknown:
        console.print(f"[red]Not in the catalog: {', '.join(unknown)}[/red]")
        raise SystemExit(1)

    mapping = map_catalog(catalog, index, load_overrides())
    total = 0
    for series_id in series_ids or entries:
        entry, mapped = entries[series_id], mapping[series_id]
        if mapped.series is None or not curation_path(series_id).exists():
            continue
        brand = [mapped.series.name, entry.title]
        if entry.split_from in entries:
            brand.append(entries[entry.split_from].title)
        numbers = index_numbers(entry, mapped.lines, brand=brand)
        if not numbers:
            continue
        console.print(f"[bold]{series_id}[/bold]: {len(numbers)} album(s)")
        titles = {
            (provider, album["id"]): album["title"]
            for provider, config in entry.providers.items()
            for album in config.albums
        }
        for key, episode in sorted(numbers.items(), key=lambda item: item[1]):
            console.print(f"  {episode:>3}  {key[0]}  {titles[key]}", markup=False)
        total += len(numbers) if dry_run else len(write_numbers(series_id, numbers))
    console.print(f"\n{total} album(s) {'to number' if dry_run else 'numbered'}")
