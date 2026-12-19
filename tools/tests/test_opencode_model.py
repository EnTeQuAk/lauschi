"""Pin that build_model wires the inline-defs schema transformer
into the OpenAIChatModel profile.

Without that transformer, pydantic-ai sends schemas with $defs/$ref
chains; opencode-zen's relay can't resolve them and crashes with:

    Error from provider: Error resolving schema reference
    '#/$defs/OverrideVerdict':
    AttributeError("'NoneType' object has no attribute 'lookup'")

That's how the old verify step failed on kleiner_rabe_socke when the curation
carried a split proposal. The transformer flattens $defs inline so
the relay never has to follow a $ref. Same fix pydantic-ai uses
for Meta, Amazon, Qwen, and OpenRouter providers.
"""

import re

import pydantic_ai
import pytest
from pydantic_ai import InlineDefsJsonSchemaTransformer

from lauschi_catalog._opencode import (
    build_model,
    get_model_settings,
    model_api_key,
    model_host,
)
from lauschi_catalog.catalog import audit_ops, curate_ops


def test_helper_returns_chat_model_with_inline_defs_transformer():
    """The whole reason this helper exists. If a refactor swaps out
    InlineDefsJsonSchemaTransformer, every agent talking to opencode-
    zen breaks the next time a curation hits a complex schema."""
    model = build_model("minimax-m2.5", api_key="test-key")
    assert model.profile["json_schema_transformer"] is InlineDefsJsonSchemaTransformer


@pytest.mark.parametrize(
    ("setting", "base_url", "key_env"),
    [
        (None, "https://ollama.com/v1", "OLLAMA_API_KEY"),
        ("ollama", "https://ollama.com/v1", "OLLAMA_API_KEY"),
        ("opencode", "https://opencode.ai/zen/v1", "OPENCODE_API_KEY"),
    ],
)
def test_the_model_host_follows_the_setting(
    monkeypatch: pytest.MonkeyPatch, setting: str | None, base_url: str, key_env: str
) -> None:
    """Ollama Cloud serves the same model ids (kimi-k2.6, minimax-m2.7)
    since Zen's Kimi K2 upstream went away (2026-09-28); Zen stays one
    setting away."""
    if setting is None:
        monkeypatch.delenv("LAUSCHI_MODEL_HOST", raising=False)
    else:
        monkeypatch.setenv("LAUSCHI_MODEL_HOST", setting)
    host = model_host()
    assert (host.base_url, host.key_env) == (base_url, key_env)
    model = build_model("kimi-k2.6", api_key="test-key")
    assert str(model.client.base_url).rstrip("/") == base_url


def test_an_unknown_model_host_names_the_choices(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setenv("LAUSCHI_MODEL_HOST", "zen")
    with pytest.raises(ValueError, match="ollama.*opencode"):
        model_host()


def test_the_api_key_comes_from_the_hosts_variable(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setenv("LAUSCHI_MODEL_HOST", "ollama")
    monkeypatch.setenv("OLLAMA_API_KEY", "ollama-key")
    monkeypatch.setenv("OPENCODE_API_KEY", "zen-key")
    assert model_api_key() == "ollama-key"
    monkeypatch.delenv("OLLAMA_API_KEY")
    with pytest.raises(ValueError, match="OLLAMA_API_KEY not set"):
        model_api_key()


def test_helper_passes_through_arbitrary_model_name():
    """The relay fronts both kimi-k2.6 (curate) and minimax-m2.5/m2.7
    (audit). The helper must work for any string the callers pick."""
    for name in ("kimi-k2.6", "minimax-m2.5", "minimax-m2.7"):
        model = build_model(name, api_key="test-key")
        assert model.model_name == name


def test_minimax_audit_uses_low_reasoning_and_caps_output():
    """MiniMax M2.x started returning extended reasoning it did not in
    June. The audit sends a whole series in one request; on Bibi
    Blocksberg (~490 albums) full reasoning spent the entire output
    budget narrating albums and never produced a verdict, even at
    max_tokens=32768. Disabling reasoning outright broke the other way:
    with no working memory across turns the model re-ran the same
    search 18 times until it hit the request budget. Low effort is the
    middle that June's working audits effectively ran at."""
    from lauschi_catalog._opencode import get_model_settings

    s = get_model_settings("audit", "minimax-m2.7")
    assert s.get("openai_reasoning_effort") == "low"
    assert s.get("max_tokens") == 32768
    assert "extra_body" not in s


def test_minimax_override_matches_any_m2_variant():
    """The relay fronts minimax-m2.5 and m2.7 for audit; the fix must
    not silently lapse when the default audit model is bumped."""
    from lauschi_catalog._opencode import get_model_settings

    for name in ("minimax-m2.5", "minimax-m2.7", "minimax-m3"):
        assert (
            get_model_settings("audit", name).get("openai_reasoning_effort") == "low"
        ), name


def test_non_minimax_audit_model_keeps_plain_default():
    """The thinking switch is a MiniMax request field. Sending it to
    another audit model would be an invalid request, so the override is
    scoped by model prefix and every other model gets the plain default."""
    from lauschi_catalog._opencode import get_model_settings

    s = get_model_settings("audit", "kimi-k2.6")
    assert "openai_reasoning_effort" not in s
    assert "max_tokens" not in s


def test_curate_and_finalize_carry_the_same_backstop_as_audit():
    """Curate survived the July run without a cap, so the setting was
    left alone. On 2026-09-05 a batch of 30 Wieso? Weshalb? Warum?
    albums died twice with "token limit (provider default) exceeded
    before any response was generated", so curate and finalize now carry
    the backstop the audit already had."""
    from lauschi_catalog._opencode import get_model_settings

    assert get_model_settings("curate", "kimi-k2.6").get("max_tokens") == 32768
    assert get_model_settings("finalize", "kimi-k2.6").get("max_tokens") == 32768


# ── transport follows the model ───────────────────────────────────────


def test_gpt_5_6_routes_to_the_responses_api():
    """opencode-zen serves the GPT-5.6 family on /responses; on
    /chat/completions it returns "Internal server error" (verified live
    2026-08-30). The transport must follow the model name."""
    from pydantic_ai.models.openai import OpenAIResponsesModel

    from lauschi_catalog._opencode import uses_responses_api

    assert uses_responses_api("gpt-5.6-luna")
    model = build_model("gpt-5.6-luna", api_key="test-key")
    assert isinstance(model, OpenAIResponsesModel)
    assert model.model_name == "gpt-5.6-luna"


def test_everything_else_stays_on_chat_completions():
    """Every audit was probed on chat completions and the 276 one-shot
    series run on it. Adding a Responses-API route must not move them."""
    from pydantic_ai.models.openai import OpenAIChatModel

    from lauschi_catalog._opencode import uses_responses_api

    for name in ("kimi-k2.6", "minimax-m2.7", "minimax-m3", "glm-5.2"):
        assert not uses_responses_api(name), name
        assert isinstance(build_model(name, api_key="test-key"), OpenAIChatModel), name


def test_chat_completions_keeps_the_inline_defs_transformer():
    """The chat-completions relay cannot resolve $ref; InlineDefs is why
    build_model exists. The 276 one-shot audits run on this path."""
    model = build_model("kimi-k2.6", api_key="test-key")
    assert model.profile["json_schema_transformer"] is InlineDefsJsonSchemaTransformer


def test_responses_api_uses_the_strict_mode_transformer():
    """Zen's Responses endpoint enforces strict tool schemas: every object
    must carry additionalProperties: false, which InlineDefs does not
    emit ("'additionalProperties' is required to be supplied and to be
    false", verified live 2026-08-30). pydantic-ai's strict transformer
    emits it. It leaves $ref in place, and that is fine here: the same
    probe showed the Responses path resolves a $ref-bearing strict
    schema for the nested batch answer, unlike the chat relay."""
    from pydantic_ai.profiles.openai import OpenAIJsonSchemaTransformer

    model = build_model("gpt-5.6-luna", api_key="test-key")
    assert model.profile["json_schema_transformer"] is OpenAIJsonSchemaTransformer


def test_gpt_5_6_runs_every_phase_at_low_reasoning():
    """Luna's effort dial is honored on /responses (reasoning_tokens 0 at
    low, verified live). Curation is classification against provider
    data; low keeps the output budget for the verdict, on every phase."""
    from lauschi_catalog._opencode import get_model_settings

    for phase in ("curate", "finalize", "audit"):
        s = get_model_settings(phase, "gpt-5.6-luna")
        assert s.get("openai_reasoning_effort") == "low", phase


def test_gpt_5_6_sends_no_sampling_parameters():
    """The endpoint rejects temperature, seed and top_p for this family
    ("'temperature' is not supported with this model", verified live
    2026-08-30). The phase defaults carry temperature and seed; the Luna
    override must not inherit them or every curate call fails with 400."""
    from lauschi_catalog._opencode import get_model_settings

    for phase in ("curate", "finalize", "audit"):
        s = get_model_settings(phase, "gpt-5.6-luna")
        assert "temperature" not in s, phase
        assert "seed" not in s, phase


def test_gemma_curates_with_thinking_on_and_its_vendors_sampling() -> None:
    """Gemma 4 answers without thinking unless asked to, and it got the
    Das Sams case wrong in every run that way. With thinking on, the
    vendor's sampling kept a sub-series from claiming the main series'
    titles in 15 of 16 runs, temperature 0 in 9 of 16."""
    s = get_model_settings("curate", "gemma4:31b")
    assert s.get("openai_reasoning_effort") == "high"
    assert s.get("temperature") == 1.0
    assert s.get("top_p") == 0.95
    assert s.get("extra_body") == {"top_k": 64}
    assert s.get("max_tokens") == 32768


def test_glm_curates_at_low_thinking_effort() -> None:
    """GLM-5.3 always thinks, at low, high or max, and the host's default
    is max. On the eval cases the three efforts got the same share
    right, and a round took 2 minutes at low, 7 at high and over an
    hour at max."""
    s = get_model_settings("curate", "glm-5.3-flash")
    assert s.get("openai_reasoning_effort") == "low"
    assert s.get("temperature") == 0.0
    assert s.get("seed") == 42
    assert s.get("max_tokens") == 32768


@pytest.mark.parametrize("model", ["gemma4:31b", "glm-5.3-flash"])
def test_finalize_and_audit_take_the_measured_curate_settings(model: str) -> None:
    """Only the curate settings of Gemma 4 and GLM-5.3 are measured.
    Left to the host, Gemma would finalize and audit without thinking
    and GLM at max effort, the two settings the eval cases ruled out
    for curate."""
    curate = get_model_settings("curate", model)
    assert get_model_settings("finalize", model) == curate
    assert get_model_settings("audit", model) == curate


_DEEPSEEK_MODELS = pytest.mark.parametrize(
    "model", ["deepseek-v4-pro:0813", "deepseek-v4.1-flash:1214"]
)


@_DEEPSEEK_MODELS
def test_deepseek_names_its_low_thinking_effort(model: str) -> None:
    """DeepSeek V4 Pro and V4.1 Flash think at low, high or max, or not at
    all. Without a named effort the host runs V4 Pro at low and V4.1
    Flash at high, so the effort is sent and a changed default cannot
    move the results. On the eval cases low got V4 Pro 571 of 585, 561 of
    573 and 569 of 585 albums right, with 2, 0 and 3 albums of wrong
    content. With thinking off it shipped 6 of wrong content, and high
    got 570 right for more than twice the output tokens. V4.1 Flash got
    every album right at low and at high, and high took about half again
    as many tokens."""
    for phase in ("curate", "finalize", "audit"):
        s = get_model_settings(phase, model)
        assert s.get("openai_reasoning_effort") == "low", phase


@_DEEPSEEK_MODELS
@pytest.mark.parametrize("phase", ["curate", "finalize", "audit"])
def test_deepseek_keeps_the_phase_defaults_besides_the_effort(
    phase: str, model: str
) -> None:
    """Its measured runs used the pipeline's defaults, so the entry adds
    the effort and changes nothing else."""
    named = dict(get_model_settings(phase, model))
    assert named.pop("openai_reasoning_effort") == "low"
    assert named == dict(get_model_settings(phase, "kimi-k2.6"))


def test_the_cli_owns_its_output() -> None:
    """pydantic-ai prints a first-run banner to stderr while no
    observability is configured. The catalog CLI writes progress and
    transcripts there, so importing the model module switches it off."""
    assert pydantic_ai.BANNER_ENABLED is False


def test_the_curator_and_the_auditor_come_from_different_model_families() -> None:
    """The audit is a second pair of eyes only when another family's model
    reads the curation. DeepSeek curates and Gemma audits since 2026-10-14,
    after the eval cases and two whole-catalog runs. V4.1 Flash curates
    since 2026-12-19, as Ollama Cloud retires V4 Pro on 2027-01-07."""
    family = re.compile(r"[a-z]+")
    curator = curate_ops._DEFAULT_MODEL
    auditor = audit_ops._DEFAULT_MODEL
    assert (curator, auditor) == ("deepseek-v4.1-flash:1214", "gemma4:31b")
    assert family.match(curator).group() != family.match(auditor).group()
    # Both run with the settings their rounds were measured at.
    assert get_model_settings("curate", curator).get("openai_reasoning_effort") == "low"
    assert get_model_settings("audit", auditor).get("openai_reasoning_effort") == "high"
