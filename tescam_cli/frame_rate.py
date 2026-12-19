"""Export frame-rate selection shared with the native app (#39).

The rule, also written in docs/architecture/domain-contract.md and pinned by
fixtures/domain/frame_rate.json:

* A source's metadata rate is accepted when it is finite and between 12 and 60
  fps inclusive. Anything else (missing, zero, absurd) is ignored.
* The export rate is the highest accepted rate across the rendered cameras of
  the selected clip sets, rounded half up to three decimals. The slowest source
  is repeated; no source is ever decimated.
* With no accepted rate the export uses 36.027 fps, the Tesla nominal rate.
"""
from __future__ import annotations

import math
from dataclasses import dataclass
from typing import Iterable, List, Optional

DEFAULT_EXPORT_FPS = 36.027
MIN_EXPORT_FPS = 12.0
MAX_EXPORT_FPS = 60.0
FRAME_RATE_POLICY = "highest-accepted-metadata-rate-else-36.027"


@dataclass(frozen=True)
class ResolvedFrameRate:
    fps: float
    source: str  # "metadata" or "default"
    mixed: bool
    accepted_rates: List[float]  # distinct, ascending
    ignored_sources: int

    def manifest(self) -> dict:
        return {
            "fps": self.fps,
            "source": self.source,
            "mixed": self.mixed,
            "accepted_rates": list(self.accepted_rates),
            "ignored_sources": self.ignored_sources,
            "policy": FRAME_RATE_POLICY,
        }


def round_rate(value: float) -> float:
    """Round half up to three decimals."""
    return math.floor(value * 1000.0 + 0.5) / 1000.0


def accepted_rate(value: Optional[float]) -> Optional[float]:
    if value is None or not math.isfinite(value):
        return None
    if value < MIN_EXPORT_FPS or value > MAX_EXPORT_FPS:
        return None
    return round_rate(value)


def resolve_export_fps(rates: Iterable[Optional[float]]) -> ResolvedFrameRate:
    accepted: List[float] = []
    ignored = 0
    for rate in rates:
        rounded = accepted_rate(rate)
        if rounded is None:
            ignored += 1
        else:
            accepted.append(rounded)
    distinct = sorted(set(accepted))
    if not distinct:
        return ResolvedFrameRate(DEFAULT_EXPORT_FPS, "default", False, [], ignored)
    return ResolvedFrameRate(distinct[-1], "metadata", len(distinct) > 1, distinct, ignored)
