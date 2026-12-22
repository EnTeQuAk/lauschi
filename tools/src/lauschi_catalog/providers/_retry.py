"""HTTP retry helpers for the provider APIs and the model hosts.

A server that limits our requests says in ``Retry-After`` how long to
wait. Every request that hits such a limit waits exactly that long, also
when it is hours: asking again earlier is refused, and the run would go
on without the answer.
"""

import math
import time
from email.utils import parsedate_to_datetime

_RETRY_AFTER_DEFAULT = 2.0


def parse_retry_after(raw: str | None) -> float:
    """Parse a Retry-After header value into seconds.

    The HTTP spec (RFC 7231 §7.1.3) allows two forms: a delta-seconds
    integer, or an HTTP-date. Apple has been observed to send floats
    too (``"1.5"``). All three need to round-trip here without raising,
    since an error here ends the whole run.

    Returns the default (2s) on anything unparseable.
    """
    if not raw:
        return _RETRY_AFTER_DEFAULT
    raw = raw.strip()
    try:
        seconds = float(raw)
    except ValueError:
        pass
    else:
        return max(seconds, 0.0) if math.isfinite(seconds) else _RETRY_AFTER_DEFAULT
    try:
        # parsedate_to_datetime returns aware datetime when the header
        # carries a timezone, naive otherwise. Compute remaining seconds
        # from now; clamp negative to 0.
        return max(parsedate_to_datetime(raw).timestamp() - time.time(), 0.0)
    except TypeError, ValueError:
        return _RETRY_AFTER_DEFAULT


def describe_wait(seconds: float) -> str:
    """The wait for the log, with the time it ends once it takes minutes."""
    if seconds < 60:
        return f"{seconds:.0f}s"
    end = time.localtime(time.time() + seconds)
    return f"{seconds:.0f}s, until {time.strftime('%Y-%m-%d %H:%M', end)}"
