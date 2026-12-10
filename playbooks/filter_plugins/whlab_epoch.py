# Filter for remediate.yml: an RFC 3339 timestamp (Grafana startsAt, IRM created_at) as epoch seconds.
# Returns 0 for anything that is not a valid timestamp after the year 2000, which includes the Go zero time
# (0001-01-01T00:00:00Z) Grafana sends for "not set". The playbook treats 0 as "refuse".
from __future__ import annotations

import re
from datetime import datetime, timedelta, timezone

_RFC3339 = re.compile(r"(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.\d+)?(Z|[+-]\d{2}:\d{2})")
_YEAR_2000 = 946684800


def whlab_epoch(value):
    match = _RFC3339.fullmatch(str(value))
    if not match:
        return 0
    try:
        moment = datetime.strptime(match.group(1), "%Y-%m-%dT%H:%M:%S").replace(tzinfo=timezone.utc)
        offset = match.group(2)
        if offset != "Z":
            shift = timedelta(hours=int(offset[1:3]), minutes=int(offset[4:6]))
            moment = moment - shift if offset[0] == "+" else moment + shift
        epoch = int(moment.timestamp())
    except (ValueError, OverflowError):
        return 0
    return epoch if epoch > _YEAR_2000 else 0


class FilterModule:
    def filters(self):
        return {"whlab_epoch": whlab_epoch}
