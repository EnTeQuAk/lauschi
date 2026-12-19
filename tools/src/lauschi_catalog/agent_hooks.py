"""Shared progress hooks for pipeline agents.

Builds a Hooks capability that reports agent activity via
deps.on_progress:

- thinking snippets from model responses (>80 chars, truncated to 500)
- a line for every tool call: the tools in _TOOL_LINES have their own,
  every other tool shows its arguments and its result
- every tool call that ended in a ModelRetry, with its message
- every tool call another capability refused instead of running,
  such as a call past its budget (see agent_tools.build_tool_budgets)
- every nudge DetectLoops sends when the model goes in circles

Agents attach this through agent_tools.build_agent_capabilities(). It
has to come before the capability that refuses a call: a refused call
never reaches after_tool_execute, and only a capability listed earlier
wraps the one that refuses it.
"""

from collections.abc import Callable
from typing import Any

from pydantic_ai import RunContext
from pydantic_ai.capabilities import WrapToolExecuteHandler
from pydantic_ai.capabilities.hooks import Hooks
from pydantic_ai.exceptions import SkipToolExecution, ToolRetryError
from pydantic_ai.messages import ModelResponse, ThinkingPart, ToolCallPart, ToolReturn
from pydantic_ai.models import ModelRequestContext
from pydantic_ai.tools import ToolDefinition
from pydantic_ai_harness.detect_loops import LoopNudgePart


def build_progress_hooks() -> Hooks:
    """Build hooks that report agent progress via deps.on_progress."""
    hooks = Hooks()

    @hooks.on.after_model_request
    async def capture_thinking(
        ctx: RunContext[Any],
        /,
        *,
        request_context: ModelRequestContext,
        response: ModelResponse,
    ) -> ModelResponse:
        on_progress = getattr(ctx.deps, "on_progress", None)
        if not on_progress:
            return response
        for part in response.parts:
            if not isinstance(part, ThinkingPart):
                continue
            content = part.content.strip()
            if len(content) > 80:
                on_progress(f"  [reasoning] {content[:500]}")
        return response

    @hooks.on.before_model_request
    async def report_nudge(
        ctx: RunContext[Any], request_context: ModelRequestContext
    ) -> ModelRequestContext:
        on_progress = getattr(ctx.deps, "on_progress", None)
        if not on_progress:
            return request_context
        for part in request_context.messages[-1].parts:
            if isinstance(part, LoopNudgePart):
                on_progress(f"  [loop] {part.content}")
        return request_context

    @hooks.on.after_tool_execute
    async def report_tool_call(
        ctx: RunContext[Any],
        /,
        *,
        call: ToolCallPart,
        tool_def: ToolDefinition,
        args: dict[str, Any],
        result: Any,
    ) -> Any:
        on_progress = getattr(ctx.deps, "on_progress", None)
        if not on_progress:
            return result
        on_progress(_tool_line(call.tool_name, args, result))
        return result

    @hooks.on.tool_execute
    async def report_unanswered_call(
        ctx: RunContext[Any],
        /,
        *,
        call: ToolCallPart,
        tool_def: ToolDefinition,
        args: dict[str, Any],
        handler: WrapToolExecuteHandler,
    ) -> Any:
        on_progress = getattr(ctx.deps, "on_progress", None)
        try:
            return await handler(args)
        except SkipToolExecution as refusal:
            if on_progress:
                answer = refusal.result
                if isinstance(answer, ToolReturn):
                    answer = answer.return_value
                on_progress(f"{_call(call.tool_name, args)} -> refused: {answer}")
            raise
        except ToolRetryError as retry:
            if on_progress:
                on_progress(f"{_call(call.tool_name, args)} -> retry: {retry}")
            raise

    return hooks


def _call(name: str, args: dict[str, Any]) -> str:
    shown = ", ".join(repr(value) for value in args.values())
    return f"  {name}({shown[:80]})"


def _tool_line(name: str, args: dict[str, Any], result: Any) -> str:
    line = _TOOL_LINES.get(name)
    if line:
        return line(args, result)
    if isinstance(result, list):
        return f"{_call(name, args)} -> {len(result)} results"
    return f"{_call(name, args)} -> {result}"


def _web_search_line(args: dict[str, Any], result: Any) -> str:
    query = args.get("query", "?")
    if not isinstance(result, list):
        return f"  web_search({query!r}) -> ? results"
    errors = [r.get("error") for r in result if "error" in r]
    n = len(result) - len(errors)
    if errors:
        return f"  web_search({query!r}) -> {n} results, error: {errors[0]}"
    return f"  web_search({query!r}) -> {n} results"


def _fetch_page_line(args: dict[str, Any], result: Any) -> str:
    url = str(args.get("url", "?"))[:60]
    return f"  fetch_page({url}) -> {len(result)} chars"


def _album_details_line(args: dict[str, Any], result: Any) -> str:
    provider = args.get("provider", "?")
    ids = args.get("album_ids", [])
    missing = sum("error" in detail for detail in result)
    found = len(result) - missing
    summary = (
        f"{found} found, {missing} without details" if missing else f"{found} found"
    )
    return f"  get_album_details({provider}, {len(ids)} ids) -> {summary}"


def _reference_lines_line(args: dict[str, Any], result: Any) -> str:
    series_name = args.get("series_name", "?")
    if "error" in result:
        return f"  lookup_reference_lines({series_name!r}) -> error: {result['error']}"
    return (
        f"  lookup_reference_lines({series_name!r}) -> {result['series']!r}, "
        f"{len(result['lines'])} line(s)"
    )


def _pattern_coverage_line(args: dict[str, Any], result: Any) -> str:
    # The result is a curate_ops.PatternCoverageReport. Importing it here
    # would be circular, since curate_ops imports this module through
    # agent_tools.
    call = f"  check_pattern_coverage({args.get('pattern')!r})"
    if result.limit_reached:
        return f"{call} -> limit reached: {result.message}"
    if result.message:
        return f"{call} -> error: {result.message}"
    return f"{call} -> {result.matched}/{result.total} = {result.coverage:.0%}"


# Tools whose result needs its own line. Every other tool gets the
# default one from _tool_line.
_TOOL_LINES: dict[str, Callable[[dict[str, Any], Any], str]] = {
    "web_search": _web_search_line,
    "fetch_page": _fetch_page_line,
    "get_album_details": _album_details_line,
    "lookup_reference_lines": _reference_lines_line,
    "check_pattern_coverage": _pattern_coverage_line,
}
