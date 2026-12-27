"""Shared pieces of the engines' capability descriptors: parameter schema, validation, seeding.

Each engine module describes what its engine really honours (extra settings and samples) in a
`capabilities(model, voice, language)` function next to the engine code. This module holds the pieces they share. It is pure Python (no torch, no
transformers) so `GET /models/{id}/capabilities` and request validation stay cheap.

Parameter descriptor (JSON, see CONTRACT.md):
    {"id", "label", "type": "float|int|bool|enum|string", "default", "group": "basic|advanced",
     "help"?, "unit"?, "min"?, "max"?, "step"?, "nullable"?, "options"?, "max_length"?,
     "requires_reload"?}
"""

from __future__ import annotations

import json
import math
from contextlib import contextmanager
from pathlib import Path
from typing import Any, Iterator

Param = dict[str, Any]

SEED_MAX = 2_147_483_647


class ParamError(ValueError):
    """A `params` value the schema rejects. The message is shown to the user as-is."""


# --------------------------------------------------------------------------- builders


def number(pid: str, label: str, *, kind: str = "float", min: float, max: float, default: Any,
           step: float | None = None, group: str = "advanced", help: str | None = None,
           unit: str | None = None, nullable: bool = False) -> Param:
    p: Param = {"id": pid, "label": label, "type": kind, "min": min, "max": max, "default": default,
                "group": group}
    if step is not None:
        p["step"] = step
    if unit:
        p["unit"] = unit
    if nullable:
        p["nullable"] = True
    if help:
        p["help"] = help
    return p


def enum(pid: str, label: str, options: list[tuple[str, str]], default: str, *,
         group: str = "basic", help: str | None = None) -> Param:
    p: Param = {"id": pid, "label": label, "type": "enum", "default": default, "group": group,
                "options": [{"value": v, "label": lbl} for v, lbl in options]}
    if help:
        p["help"] = help
    return p


def string(pid: str, label: str, *, max_length: int, group: str = "advanced",
           help: str | None = None) -> Param:
    p: Param = {"id": pid, "label": label, "type": "string", "default": None, "nullable": True,
                "max_length": max_length, "group": group}
    if help:
        p["help"] = help
    return p


def speed(default: float = 1.0, help: str = "Speaking rate.") -> Param:
    return number("speed", "Speed", min=0.5, max=2.0, step=0.05, default=default, group="basic",
                  unit="×", help=help)


def seed(help: str = "Fix the seed to get the same take every time. Leave empty for random.") -> Param:
    return number("seed", "Seed", kind="int", min=0, max=SEED_MAX, default=None, nullable=True,
                  group="advanced", help=help)


def sample(sid: str, title: str, symbol: str, text: str) -> dict[str, str]:
    return {"id": sid, "title": title, "symbol": symbol, "text": text}


# --------------------------------------------------------------------------- validation


def _fmt(x: float) -> str:
    return str(int(x)) if float(x).is_integer() else f"{x:g}"


def _coerce_number(p: Param, value: Any) -> float:
    label = p["label"]
    if isinstance(value, bool):
        raise ParamError(f"{label} must be a number.")
    if isinstance(value, str):
        try:
            value = float(value.strip())
        except ValueError:
            raise ParamError(f"{label} must be a number.") from None
    if not isinstance(value, (int, float)) or not math.isfinite(float(value)):
        raise ParamError(f"{label} must be a number.")
    return float(value)


def _validate_one(p: Param, value: Any) -> Any:
    label, kind = p["label"], p["type"]
    if kind in ("float", "int"):
        x = _coerce_number(p, value)
        if kind == "int":
            if x != int(x):
                raise ParamError(f"{label} must be a whole number.")
            x = int(x)
        lo, hi = p.get("min"), p.get("max")
        if (lo is not None and x < lo) or (hi is not None and x > hi):
            raise ParamError(f"{label} must be between {_fmt(lo)} and {_fmt(hi)}.")
        return x
    if kind == "bool":
        if isinstance(value, bool):
            return value
        if isinstance(value, (int, float)) and value in (0, 1):
            return bool(value)
        if isinstance(value, str) and value.strip().lower() in {"true", "false", "1", "0", "yes", "no", "on", "off"}:
            return value.strip().lower() in {"true", "1", "yes", "on"}
        raise ParamError(f"{label} must be on or off.")
    if kind == "enum":
        allowed = [o["value"] for o in p["options"]]
        v = str(value).strip().lower() if isinstance(value, (str, int, float)) and not isinstance(value, bool) else None
        if v not in allowed:
            choices = ", ".join(f"'{a}'" for a in allowed)
            raise ParamError(f"{label} must be one of {choices}.")
        return v
    if kind == "string":
        if not isinstance(value, str):
            raise ParamError(f"{label} must be text.")
        v = value.strip()
        limit = p.get("max_length")
        if limit and len(v) > limit:
            raise ParamError(f"{label} is too long (max {limit} characters).")
        return v or None
    raise ParamError(f"{label} has an unknown type.")  # pragma: no cover - schema bug


def validate(params: Any, schema: list[Param], model_name: str) -> dict[str, Any]:
    """Check `params` against `schema`; return cleaned values (defaults and nulls dropped).

    Raises ParamError with a plain-language message for unknown keys, wrong types and
    out-of-range values. `null` means "use the default" for every setting.
    """
    if params is None:
        return {}
    if not isinstance(params, dict):
        raise ParamError("Settings must be a JSON object.")
    by_id = {p["id"]: p for p in schema}
    clean: dict[str, Any] = {}
    for key, value in params.items():
        p = by_id.get(key)
        if p is None:
            raise ParamError(f"Unknown setting '{key}' for {model_name}.")
        if value is None:
            continue
        v = _validate_one(p, value)
        if v is not None:
            clean[key] = v
    return clean


def parse_json_object(raw: str | None) -> dict[str, Any] | None:
    """Parse the `/stt` multipart `params` field (a JSON object, or empty)."""
    if raw is None or not raw.strip():
        return None
    try:
        value = json.loads(raw)
    except json.JSONDecodeError:
        raise ParamError("Settings must be a JSON object.") from None
    if value is None:
        return None
    if not isinstance(value, dict):
        raise ParamError("Settings must be a JSON object.")
    return value


# --------------------------------------------------------------------------- runtime helpers


@contextmanager
def seeded(seed_value: int | None) -> Iterator[None]:
    """Seed torch (CPU + MPS/CUDA) for one generation, then re-randomise.

    Callers run inside the engine lock + DEVICE_LOCK (and the server's inference lock), so
    no other generation can draw from the generator while it is seeded. Afterwards the
    generator is re-seeded from OS entropy so later unseeded requests stay random.
    """
    if seed_value is None:
        yield
        return
    import torch

    torch.manual_seed(int(seed_value))
    try:
        yield
    finally:
        torch.seed()


# --------------------------------------------------------------------------- cheap metadata


def snapshot_json(repo_id: str, filename: str) -> dict[str, Any] | None:
    """Read a small JSON file (config.json, ...) from the local HF cache, if downloaded.

    No network, no huggingface_hub import: used by capability resolution, which must stay cheap.
    """
    try:
        from . import config

        repo = config.hf_hub_cache() / ("models--" + repo_id.replace("/", "--"))
        snaps = repo / "snapshots"
        ref = repo / "refs" / "main"
        candidates: list[Path] = []
        if ref.is_file():
            candidates.append(snaps / ref.read_text().strip() / filename)
        if snaps.is_dir():
            candidates.extend(sorted(snaps.glob(f"*/{filename}")))
        for path in candidates:
            if path.is_file():
                with path.open() as fh:
                    data = json.load(fh)
                return data if isinstance(data, dict) else None
    except Exception:  # noqa: BLE001 - unreadable cache: fall back to library defaults
        return None
    return None
