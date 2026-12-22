"""CLI entry point for lauschi-catalog tools."""

import click

from lauschi_catalog.commands.add import add
from lauschi_catalog.commands.apply import apply
from lauschi_catalog.commands.apply_splits import apply_splits
from lauschi_catalog.commands.audit import audit
from lauschi_catalog.commands.audit_status import audit_status
from lauschi_catalog.commands.curate import curate
from lauschi_catalog.commands.delete import delete
from lauschi_catalog.commands.discover import discover
from lauschi_catalog.commands.drift import drift
from lauschi_catalog.commands.edit import edit
from lauschi_catalog.commands.eval import eval_cmd
from lauschi_catalog.commands.lint import lint
from lauschi_catalog.commands.number import number
from lauschi_catalog.commands.qa import qa
from lauschi_catalog.commands.reconcile import reconcile
from lauschi_catalog.commands.reference import reference
from lauschi_catalog.commands.report import report
from lauschi_catalog.commands.review_human import review_human
from lauschi_catalog.commands.validate import validate
from lauschi_catalog.observability import configure_observability


@click.group()
@click.version_option(version="0.1.0")
def cli():
    """lauschi catalog management tools.

    Multi-provider Hörspiel catalog discovery, curation, and validation.
    """


cli.add_command(add)
cli.add_command(apply)
cli.add_command(apply_splits)
cli.add_command(audit)
cli.add_command(audit_status)
cli.add_command(curate)
cli.add_command(delete)
cli.add_command(discover)
cli.add_command(edit)
cli.add_command(eval_cmd)
cli.add_command(lint)
cli.add_command(number)
cli.add_command(qa)
cli.add_command(reconcile)
cli.add_command(reference)
cli.add_command(report)
cli.add_command(review_human)
cli.add_command(validate)
cli.add_command(drift)

# Lazy-load web UI command (requires the 'web' optional extra).
try:
    from lauschi_catalog.web.main import web_cli
except ModuleNotFoundError as e:
    if e.name and e.name.split(".")[0] not in ("fastapi", "uvicorn", "jinja2"):
        raise
else:
    cli.add_command(web_cli)


def main() -> None:
    """The `lauschi-catalog` console script."""
    configure_observability()
    cli()
