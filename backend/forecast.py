"""Early warning: fit a straight line to recent history and say when a
metric will hit its limit.

Example: disk was 50% seven days ago and is 57% today. That is about 1% a day,
so with a 90% limit it has about 33 days left.
"""
from __future__ import annotations

import sqlite3

# How much history each metric looks at, and the shortest span worth trusting.
WINDOWS = {
    # metric: (look back seconds, bucket seconds, min span seconds, max eta seconds)
    # Disk: a full day at least, so one backup (several GB for an hour) does not
    # look like a trend on a fresh install.
    "disk": (7 * 86400, 600, 24 * 3600, 365 * 86400),
    "mem": (30 * 60, 30, 10 * 60, 6 * 3600),
    "cpu": (30 * 60, 30, 10 * 60, 6 * 3600),
}


def fit(points: list[tuple[float, float]]) -> tuple[float, float] | None:
    """Least squares line. Returns (slope per second, value at the last point)."""
    n = len(points)
    if n < 5:
        return None
    mean_t = sum(t for t, _ in points) / n
    mean_v = sum(v for _, v in points) / n
    var = sum((t - mean_t) ** 2 for t, _ in points)
    if var == 0:
        return None
    slope = sum((t - mean_t) * (v - mean_v) for t, v in points) / var
    last_t = points[-1][0]
    return slope, mean_v + slope * (last_t - mean_t)


def eta(points: list[tuple[float, float]], limit: float, min_span: float, max_eta: float) -> dict:
    """Seconds until `limit`, plus the trend. `eta` is None when not rising."""
    out = {"eta": None, "rate_per_hour": None}
    if len(points) < 2 or points[-1][0] - points[0][0] < min_span:
        return out
    line = fit(points)
    if not line:
        return out
    slope, now_value = line
    out["rate_per_hour"] = round(slope * 3600, 3)
    if slope <= 0:
        return out
    if now_value >= limit:
        out["eta"] = 0
        return out
    seconds = (limit - now_value) / slope
    if seconds <= max_eta:
        out["eta"] = int(seconds)
    return out


def compute(db: sqlite3.Connection, now: float, limits: dict[str, float]) -> dict:
    """Forecast for disk, mem and cpu from the `samples` table."""
    result = {}
    for metric, (back, bucket, min_span, max_eta) in WINDOWS.items():
        rows = db.execute(
            f"""SELECT (ts / ?) * ? AS t, AVG({metric}) FROM samples
                WHERE ts >= ? AND {metric} IS NOT NULL GROUP BY t ORDER BY t""",
            (bucket, bucket, int(now - back)),
        ).fetchall()
        points = [(float(t), float(v)) for t, v in rows if v is not None]
        result[metric] = {"limit": limits[metric], **eta(points, limits[metric], min_span, max_eta)}
    return result
