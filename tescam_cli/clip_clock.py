"""The instants behind the wall-clock times in clip names (domain contract, "Recording time")."""
from __future__ import annotations

from dataclasses import dataclass
from datetime import datetime, timedelta, timezone, tzinfo
from typing import Iterable, List, Optional, Tuple

# From one instant to another, the end not included.
Stretch = Tuple[datetime, datetime]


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
        # Up to Python 3.11 the zone of this computer gives the two readings of a
        # skipped time the wrong way round. Only a repeated time leads back to itself.
        if before < after and self._shown(before) != wall:
            return after, before
        return before, after

    def _shown(self, instant: datetime) -> datetime:
        return instant.replace(tzinfo=timezone.utc).astimezone(self.zone).replace(tzinfo=None, fold=0)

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
            wall = self._shown(instant)
        except (ValueError, OSError):
            return instant
        before, after = self.readings(wall)
        return wall.replace(fold=1) if before < after and instant == after else wall

    def windows(
        self,
        start: Optional[datetime],
        end: Optional[datetime],
        first: datetime = datetime.min,
        last: datetime = datetime.max,
    ) -> List[Stretch]:
        """The stretches of real time in which the clock showed ``start`` to ``end``, in order.

        Usually one. Two when a time lies in a repeated hour, because the clock showed
        it in both passes. None when ``end`` is not after ``start``, or when the clock
        skipped the whole range. Without ``start`` the range begins at the instant
        ``first``, without ``end`` it ends at the instant ``last``.
        """
        starts = [(first, datetime.max)] if start is None else self._from(start)
        ends = [(datetime.min, last)] if end is None else self._until(end)
        return _joined(
            (max(begin, earliest), min(latest, finish)) for begin, latest in starts for earliest, finish in ends
        )

    def windows_around(self, moment: datetime, before: timedelta, after: timedelta) -> List[Stretch]:
        """Real time from ``before`` a moment to ``after`` it, for each instant the moment can mean."""
        instants = self.readings(moment) if self.is_repeated(moment) else (self.instant(moment),)
        return _joined((instant - before, instant + after) for instant in instants)

    def _from(self, wall: datetime) -> List[Stretch]:
        """When the clock showed ``wall`` or later."""
        before, after = self.readings(wall)
        if before == after:
            return [(before, datetime.max)]
        change = self._change(wall)
        return [(before, change), (after, datetime.max)] if before < after else [(change, datetime.max)]

    def _until(self, wall: datetime) -> List[Stretch]:
        """When the clock showed a time before ``wall``."""
        before, after = self.readings(wall)
        if before == after:
            return [(datetime.min, before)]
        change = self._change(wall)
        return [(datetime.min, before), (change, after)] if before < after else [(datetime.min, change)]

    def _change(self, wall: datetime) -> datetime:
        """The instant of the clock change that repeated or skipped ``wall``. It is a whole second."""
        early, late = sorted(reading.replace(microsecond=0) for reading in self.readings(wall))
        old = self._offset(early)
        while late - early > timedelta(seconds=1):
            middle = early + timedelta(seconds=(late - early) // timedelta(seconds=2))
            early, late = (middle, late) if self._offset(middle) == old else (early, middle)
        return late

    def _offset(self, instant: datetime) -> timedelta:
        return self.wall(instant).replace(fold=0) - instant


def _joined(stretches: Iterable[Stretch]) -> List[Stretch]:
    """The stretches in order, without empty ones, and as one where they touch."""
    result: List[Stretch] = []
    for first, last in sorted(item for item in stretches if item[0] < item[1]):
        if result and first <= result[-1][1]:
            result[-1] = (result[-1][0], max(result[-1][1], last))
        else:
            result.append((first, last))
    return result


# Plain arithmetic on the times in the names.
WALL_CLOCK = ClipClock(fixed_offset=timedelta(0))
