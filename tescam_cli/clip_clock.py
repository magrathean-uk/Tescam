"""The instants behind the wall-clock times in clip names (domain contract, "Recording time")."""
from __future__ import annotations

from dataclasses import dataclass
from datetime import datetime, timedelta, timezone, tzinfo
from typing import List, Optional, Tuple


@dataclass(frozen=True)
class ClipClock:
    """Turns wall-clock times into instants and back.

    With ``fixed_offset`` every time has that offset from UTC. Without it the times
    follow ``zone``, or the zone of this computer when ``zone`` is ``None``.
    Instants are datetimes in UTC without a zone.
    """

    zone: Optional[tzinfo] = None
    fixed_offset: Optional[timedelta] = None

    def readings(self, wall: datetime) -> Tuple[datetime, datetime]:
        """The instants ``wall`` stands for before and after a clock change.

        Equal for an ordinary time, rising for one in a repeated hour, falling
        for one in a skipped hour.
        """
        wall = wall.replace(tzinfo=None, fold=0)
        if self.fixed_offset is not None:
            return wall - self.fixed_offset, wall - self.fixed_offset
        try:
            before, after = (
                wall.replace(tzinfo=self.zone, fold=fold).astimezone(timezone.utc).replace(tzinfo=None)
                for fold in (0, 1)
            )
        except (OverflowError, ValueError, OSError):
            return wall, wall  # outside the years the system can convert
        return before, after

    def is_repeated(self, wall: datetime) -> bool:
        before, after = self.readings(wall)
        return before < after

    def is_skipped(self, wall: datetime) -> bool:
        before, after = self.readings(wall)
        return before > after

    def instant(self, wall: datetime) -> datetime:
        """``fold=1`` means the second pass through a repeated hour."""
        before, after = self.readings(wall)
        return after if wall.fold and before < after else before

    def wall(self, instant: datetime) -> datetime:
        if self.fixed_offset is not None:
            return instant + self.fixed_offset
        try:
            wall = instant.replace(tzinfo=timezone.utc).astimezone(self.zone).replace(tzinfo=None, fold=0)
        except (ValueError, OSError):
            return instant
        before, after = self.readings(wall)
        return wall.replace(fold=1) if before < after and instant == after else wall

    def windows(self, start: datetime, end: datetime) -> List[Tuple[datetime, datetime]]:
        """The stretches of real time in which the clock showed ``start`` to ``end``, in order.

        Usually one. Two when both times lie in a repeated hour and do not say which
        pass is meant. None when ``end`` is not after ``start``.
        """
        if start.fold or end.fold:
            stretches = [(self.instant(start), self.readings(end)[1])]
        else:
            stretches = list(zip(self.readings(start), self.readings(end)))
            if self.is_skipped(start) or self.is_skipped(end):
                stretches = stretches[:1]
        result: List[Tuple[datetime, datetime]] = []
        for first, last in stretches:
            if last <= first:
                continue
            if result and first <= result[-1][1]:
                result[-1] = (result[-1][0], max(result[-1][1], last))
            else:
                result.append((first, last))
        return result


# Plain arithmetic on the times in the names.
WALL_CLOCK = ClipClock(fixed_offset=timedelta(0))
