"""Shared model construction for AI providers.

All models route through one OpenAI-compatible host, Ollama Cloud by
default and opencode-zen on request (``LAUSCHI_MODEL_HOST``). Both
serve the pipeline's models under the same ids. Model-specific tuning
(temperature, seed) is centralized here so agents don't carry
per-model configuration.
"""

import os
from dataclasses import dataclass

import pydantic_ai
from pydantic_ai import InlineDefsJsonSchemaTransformer
from pydantic_ai.models import Model
from pydantic_ai.models.openai import OpenAIChatModel, OpenAIResponsesModel
from pydantic_ai.profiles.openai import OpenAIJsonSchemaTransformer, OpenAIModelProfile
from pydantic_ai.providers.openai import OpenAIProvider
from pydantic_ai.settings import ModelSettings

# The CLI and the web jobs own their output: progress and transcripts go
# to stderr, where pydantic-ai prints a first-run banner while no
# observability is configured.
pydantic_ai.BANNER_ENABLED = False


@dataclass(frozen=True)
class ModelHost:
    """An OpenAI-compatible endpoint and the variable holding its key."""

    base_url: str
    key_env: str


# opencode-zen was the only host until its Kimi K2 upstream started
# answering 410 "Endpoint is unavailable" (2026-09-28) while its own
# model list still offered kimi-k2.6. Ollama Cloud serves the same ids.
_HOSTS: dict[str, ModelHost] = {
    "ollama": ModelHost("https://ollama.com/v1", "OLLAMA_API_KEY"),
    "opencode": ModelHost("https://opencode.ai/zen/v1", "OPENCODE_API_KEY"),
}
_DEFAULT_HOST = "ollama"


def model_host() -> ModelHost:
    """The host every model call goes to, chosen by ``LAUSCHI_MODEL_HOST``."""
    name = os.environ.get("LAUSCHI_MODEL_HOST") or _DEFAULT_HOST
    try:
        return _HOSTS[name]
    except KeyError:
        raise ValueError(
            f"LAUSCHI_MODEL_HOST={name!r} is not a known host; "
            f"use one of: {', '.join(_HOSTS)}"
        ) from None


def model_api_key() -> str:
    """The configured host's API key. Raises when it is not set."""
    key_env = model_host().key_env
    key = os.environ.get(key_env, "")
    if not key:
        raise ValueError(f"{key_env} not set")
    return key


# Per-phase defaults for deterministic analytical classification.
# temperature=0.0 everywhere for reproducibility. Finalize was 0.1 on
# a clustering-exploration hunch; nothing measured a benefit, and a
# stochastic finalize made split/era facts non-reproducible run to run.
# Same seed across phases because prompts always differ.
# max_tokens is a backstop for reasoning models: without it the provider
# default output cap applied, and a batch of 30 Wieso? Weshalb? Warum?
# albums died twice with "token limit exceeded before any response was
# generated" (2026-09-05). 32768 matches the audit's probed backstop.
_DEFAULT_CURATE = ModelSettings(temperature=0.0, seed=42, max_tokens=32768)
_DEFAULT_FINALIZE = ModelSettings(temperature=0.0, seed=42, max_tokens=32768)
_DEFAULT_AUDIT = ModelSettings(temperature=0.0, seed=42)


@dataclass(frozen=True)
class ModelProfile:
    """Provider-agnostic limits for a model family.

    These are empirically probed values, not theoretical maxima. A
    model that fails at the default should get its own entry in
    _PROFILES with measured numbers.
    """

    request_limit: int = 200
    #: How many times an identical audit query may be answered before the
    # tool refuses (repeated queries are a reasoning-loop signal).
    search_repeat_allowance: int = 2
    #: Largest one-shot audit prompt known to produce a verdict, in the
    # same units prompt_size() reports.
    one_shot_max_tokens: int = 14_000
    #: Second stop for chunking: even if a cluster fits the token budget,
    # very large included-album counts can still fail because the model
    # narrates instead of judging. Bound the chunk by count too.
    chunk_max_included: int = 200


# Model-specific profiles. Keyed by model-name prefix; first match wins.
_PROFILES: dict[str, ModelProfile] = {
    # MiniMax M2.7 (audit model): at low reasoning the audit needs enough
    # turns to verify the whole series but not so many that it narrates
    # albums. 40 is the probed backstop. The one-shot boundary was probed
    # alongside the size limit. For chunked audits, M2.7 failed at 163
    # included albums on Benjamin and passed at 179 on another shape, so
    # 60 bounds the narration-driven failure without removing it.
    "minimax-": ModelProfile(
        request_limit=40,
        search_repeat_allowance=2,
        one_shot_max_tokens=14_000,
        chunk_max_included=60,
    ),
}


_PHASES = ("curate", "finalize", "audit")

# Model-specific overrides. Keyed by model-name prefix; first match wins.
# Use this to tune per-model behavior as we discover what each model
# needs. Format: {prefix: {phase: ModelSettings(...)}}.
_OVERRIDES: dict[str, dict[str, ModelSettings]] = {
    # MiniMax M2.x started returning extended reasoning it did not in
    # June. The audit sends a whole series in one request, and on a
    # large one (Bibi Blocksberg, ~490 albums) full reasoning spent the
    # entire output budget narrating albums and never produced a
    # verdict, even at max_tokens=32768. Disabling reasoning outright
    # (MiniMax's thinking switch) fixed that but broke the other way:
    # with no working memory across turns the model re-ran the same
    # search_included_albums query 18 times until it hit the request
    # budget. Low effort is the middle: enough reasoning to remember
    # what it already checked and stop (June's audits, which worked,
    # reasoned lightly and finished in ~9 calls), bounded enough to
    # leave room for the verdict. max_tokens stays as a backstop.
    "minimax-": {
        "audit": ModelSettings(
            temperature=0.0,
            seed=42,
            max_tokens=32768,
            openai_reasoning_effort="low",
        ),
    },
    # Gemma 4 answers without thinking unless asked to: the host's
    # default for it is off, and `reasoning_effort` switches it on
    # (verified with one hand request 2026-10-11, the thinking comes
    # back in `message.reasoning`). It has no levels, any effort is on.
    # Without thinking it shipped three Hörspiel albums in the Das Sams
    # readings entry in every run of the eval cases.
    #
    # Sampling is the vendor's advice for every use of the model
    # (ollama.com/library/gemma4), not the pipeline's temperature 0. On
    # the eval cases a sub-series kept its hands off the main series'
    # titles in 15 of 16 runs with it and in 9 of 16 at temperature 0,
    # and the other cases came out the same. Runs at temperature 0
    # differed from each other too, so nothing reproducible is given up.
    #
    # Finalize and audit take the same settings. Neither is measured,
    # and the host's default for them is the thinking-off setting the
    # cases ruled out for curate.
    "gemma4": dict.fromkeys(
        _PHASES,
        ModelSettings(
            temperature=1.0,
            top_p=0.95,
            extra_body={"top_k": 64},
            seed=42,
            max_tokens=32768,
            openai_reasoning_effort="high",
        ),
    ),
    # GLM-5.3 always thinks. `reasoning_effort` picks low, high or max,
    # and without one the host runs max (ollama.com/library/glm-5.3-flash,
    # verified with hand requests 2026-10-11). On the eval cases the
    # three got the same share right: 569 and 563 of 585 at low, 569 and
    # 570 at high, 562 and 568 at max. With ten more runs of the five
    # cases where low and high differed, low got 69 of 1,740 albums
    # wrong and high 68. A round took 2 minutes at low, 7 at high and
    # 68 to 113 at max, so low it is. The vendor advises temperature 1
    # and top_p 0.95 (docs.z.ai/guides/vlm/glm-5.3-flash). Two rounds at
    # low with those got 565 and 568 right, the same within the spread
    # between rounds, so the pipeline's temperature 0 and seed stay.
    #
    # Finalize and audit take the same settings. Neither is measured,
    # and the host's default for them is the max effort the cases ruled
    # out for curate.
    "glm-5.3": dict.fromkeys(
        _PHASES,
        ModelSettings(
            temperature=0.0,
            seed=42,
            max_tokens=32768,
            openai_reasoning_effort="low",
        ),
    ),
    # DeepSeek V4 Pro and V4.1 Flash think at low, high or max, or not at
    # all. The effort is named here, so a changed default cannot move
    # results and cost. Everything else is the phase default, which is
    # what their eval rounds ran with.
    #
    # V4.1 Flash: without an effort the host runs high (the model's entry
    # at ollama.com/api/show). It got every album of the eval cases right
    # at low and at high, and high took about half again as many input
    # and output tokens.
    #
    # V4 Pro: without an effort the host runs low and the vendor's own API
    # high. It got 571 of 585, 561 of 573 and 569 of 585 albums right
    # without an effort, 563 of 574 with it named. With thinking off it
    # shipped more wrong content, and high got 570 right for more than
    # twice the output tokens.
    #
    # The vendor's API ignores temperature in thinking mode
    # (api-docs.deepseek.com/api/create-chat-completion), and its rounds
    # differ from each other, so temperature 0 and the seed buy no
    # repeatable runs here.
    "deepseek-v4": {
        "curate": ModelSettings(**_DEFAULT_CURATE, openai_reasoning_effort="low"),
        "finalize": ModelSettings(**_DEFAULT_FINALIZE, openai_reasoning_effort="low"),
        "audit": ModelSettings(**_DEFAULT_AUDIT, openai_reasoning_effort="low"),
    },
    # GPT-5.6 Luna is a reasoning model with an explicit effort dial
    # (none/low/medium/high/xhigh/max). Verified against Zen's
    # /responses endpoint 2026-08-30: at "low" it returns
    # reasoning_tokens 0 and still makes strict tool calls correctly.
    # Curation is classification against provider data, not open-ended
    # reasoning, so low keeps the output budget for the verdict.
    #
    # No temperature, seed or top_p: the endpoint rejects all three for
    # this family ("'temperature' is not supported with this model",
    # verified live 2026-08-30). The pipeline's temperature=0/seed=42
    # determinism principle cannot be applied here; run-to-run variance
    # on Luna is measured by the eval harness rather than assumed away.
    "gpt-5.6-": {
        "curate": ModelSettings(openai_reasoning_effort="low"),
        "finalize": ModelSettings(openai_reasoning_effort="low"),
        "audit": ModelSettings(openai_reasoning_effort="low"),
    },
}

# Model-name prefixes that opencode-zen serves on the OpenAI Responses
# API (`/responses`) rather than chat completions. Verified 2026-08-30:
# gpt-5.6-luna returns "Internal server error" on /chat/completions and
# works on /responses, with strict function calling and reasoning
# effort honored. Everything not listed uses chat completions, which is
# what the whole pipeline has run on and what every audit was probed on.
_RESPONSES_API_PREFIXES = ("gpt-5.6-",)


def uses_responses_api(model_name: str) -> bool:
    return model_name.startswith(_RESPONSES_API_PREFIXES)


def get_model_profile(model_name: str) -> ModelProfile:
    """Return the operational profile for a model family."""
    for prefix, profile in _PROFILES.items():
        if model_name.startswith(prefix):
            return profile
    return ModelProfile()


def get_model_settings(phase: str, model_name: str) -> ModelSettings:
    """Return ModelSettings for a given pipeline phase and model.

    Looks up model-specific overrides by prefix match, falls back to
    phase defaults. Use this in every Agent constructor so tuning is
    centralized and model-aware.
    """
    defaults = {
        "curate": _DEFAULT_CURATE,
        "finalize": _DEFAULT_FINALIZE,
        "audit": _DEFAULT_AUDIT,
    }
    for prefix, phases in _OVERRIDES.items():
        if model_name.startswith(prefix):
            return phases.get(phase, defaults[phase])
    return defaults[phase]


def build_model(model_name: str, api_key: str) -> Model:
    """Construct a model on the configured host with ``$defs`` inlined
    in the output schema.

    The transport follows the model: the GPT-5.6 family is served on
    Zen's Responses API, everything else on chat completions. Both get
    the same provider and the same profile, so a model swap changes
    nothing but the wire format.

    The inlined-defs transformer drops every ``$ref`` indirection
    in favour of the resolved value, so the schema we send is
    flat and self-contained. No-op when the schema has no nested
    pydantic models; correctness-preserving when it does.
    """
    provider = OpenAIProvider(base_url=model_host().base_url, api_key=api_key)
    if uses_responses_api(model_name):
        # The Responses API enforces strict tool schemas: every object
        # needs additionalProperties: false, which InlineDefs does not
        # emit (verified live 2026-08-30: "'additionalProperties' is
        # required to be supplied and to be false"). pydantic-ai's
        # strict-mode transformer emits it and also resolves $ref, so
        # the relay's $defs limitation is covered on this path too.
        return OpenAIResponsesModel(
            model_name,
            provider=provider,
            profile=OpenAIModelProfile(
                json_schema_transformer=OpenAIJsonSchemaTransformer,
            ),
        )
    return OpenAIChatModel(
        model_name,
        provider=provider,
        profile=OpenAIModelProfile(
            json_schema_transformer=InlineDefsJsonSchemaTransformer,
        ),
    )
