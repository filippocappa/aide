"""The health tool: read-only, over the days the app uploads from Apple Health."""

from datetime import date, datetime, timedelta
from statistics import mean
from zoneinfo import ZoneInfo

from ..health import HealthStore, day_valence, feeling, hours, mood_line
from . import Tool

MAX_RANGE = 366  # days


def stages(sleep: dict) -> str:
    """The night's stages, time awake (and how many times, when the app counted them) and efficiency (asleep
    over in bed), as the model says them."""
    bits = [f"{label} {hours(sleep[key])}" for key, label in (("deep_min", "deep"), ("rem_min", "REM"),
                                                               ("core_min", "core/light"))
            if sleep.get(key) is not None]
    if sleep.get("awake_min") is not None:
        times = sleep.get("awakenings")
        bits.append(f"awake {sleep['awake_min']} min" + (f" over {times} awakenings" if times else ""))
    if sleep.get("in_bed_min") and sleep.get("asleep_min"):
        bits.append(f"efficiency {round(100 * sleep['asleep_min'] / sleep['in_bed_min'])}%")
    return "stages: " + ", ".join(bits) if bits else ""


def health_tools(store: HealthStore, tz: ZoneInfo) -> list[Tool]:
    def day_line(d: dict, scored: dict) -> str:
        parts = [f"{date.fromisoformat(d['date']):%a %d %b}"]
        got = [f"{name} {scored[key]}%" for key, name in (("recovery", "recovery"), ("sleep", "sleep score"),
                                                          ("strain", "strain")) if scored.get(key) is not None]
        if got:
            parts.append(", ".join(got))
        if sleep := d.get("sleep"):
            when = ""
            if "bedtime" in sleep and "wake" in sleep:
                when = (f" ({datetime.fromisoformat(sleep['bedtime']).astimezone(tz):%H:%M}–"
                        f"{datetime.fromisoformat(sleep['wake']).astimezone(tz):%H:%M})")
            parts.append(f"slept {hours(sleep.get('asleep_min'))}{when}")
            if detail := stages(sleep):
                parts.append(detail)
            before = store.get(date.fromisoformat(d["date"]) - timedelta(days=1))
            if before and (prev := (before.get("sleep") or {}).get("asleep_min")) and sleep.get("asleep_min"):
                diff = sleep["asleep_min"] - prev
                parts.append(f"night before {hours(prev)} ({'+' if diff >= 0 else '-'}{hours(abs(diff))})")
        for nap in d.get("naps", []):
            parts.append(f"nap {hours(nap.get('asleep_min'))} ({datetime.fromisoformat(nap['start']).astimezone(tz):%H:%M}–"
                         f"{datetime.fromisoformat(nap['end']).astimezone(tz):%H:%M})")
        for key, label in (("sleep_hr", "HR asleep {} bpm"), ("sleep_hr_low", "lowest {} bpm"),
                           ("resting_hr", "resting HR {} bpm"), ("hrv_ms", "HRV {} ms"), ("steps", "{} steps"),
                           ("exercise_min", "{} exercise min"), ("inhaler_usage", "inhaler usage {}")):
            if key in d:
                parts.append(label.format(d[key]))
        for w in d.get("workouts", []):
            parts.append(f"workout: {w.get('type', 'other')} {round(w['minutes']) if 'minutes' in w else '?'} min")
        for m in d.get("moods", []):
            parts.append("mood " + mood_line(m, tz))
        return " · ".join(parts)

    def averages(days: list[dict], scored: dict) -> dict[str, list]:
        """Each average's values over the days that have it."""
        return {"sleep": [d["sleep"]["asleep_min"] for d in days if "asleep_min" in d.get("sleep", {})],
                "sleep score": [s["sleep"] for s in scored.values() if s.get("sleep") is not None],
                "recovery": [s["recovery"] for s in scored.values() if s.get("recovery") is not None],
                "HR asleep": [d["sleep_hr"] for d in days if "sleep_hr" in d],
                "resting HR": [d["resting_hr"] for d in days if "resting_hr" in d],
                "HRV": [d["hrv_ms"] for d in days if "hrv_ms" in d],
                "steps": [d["steps"] for d in days if "steps" in d],
                "mood": [v for d in days if (v := day_valence(d)) is not None]}

    def against(now: dict[str, list], before: dict[str, list]) -> list[str]:
        """Each average now against before, with the difference worked out."""
        fmt = {"sleep": hours, "sleep score": lambda v: f"{v:.0f}%", "recovery": lambda v: f"{v:.0f}%",
               "HR asleep": lambda v: f"{v:.0f} bpm", "resting HR": lambda v: f"{v:.0f} bpm",
               "HRV": lambda v: f"{v:.0f} ms", "steps": lambda v: f"{v:.0f}",
               "mood": lambda v: f"{feeling(v).replace('_', ' ')} ({v:+.2f})"}
        out = []
        for key, show in fmt.items():
            a, b = now[key], before[key]
            if not a and not b:
                continue
            line = f"- {key}: {show(mean(a)) + f' ({len(a)} days)' if a else 'no data'} against " \
                   f"{show(mean(b)) + f' ({len(b)} days)' if b else 'no data'}"
            if a and b and key == "mood":
                line += f", {mean(a) - mean(b):+.2f}"
            elif a and b:
                diff = round(mean(a) - mean(b)) if key != "sleep" else round(mean(a)) - round(mean(b))
                line += f", {'+' if diff >= 0 else '-'}{hours(abs(diff)) if key == 'sleep' else abs(diff)}"
            out.append(line)
        return out

    async def health(from_date: str | None = None, to_date: str | None = None, compare: bool = False) -> str:
        end = date.fromisoformat(to_date) if to_date else datetime.now(tz).date()
        start = date.fromisoformat(from_date) if from_date else end - timedelta(days=6)
        if start > end:
            raise ValueError("from_date is after to_date")
        if (end - start).days >= MAX_RANGE:
            raise ValueError(f"ask for at most {MAX_RANGE} days at a time")
        days = store.settled(store.between(start, end))
        if not days:
            return f"No health data from {start:%a %d %b} to {end:%a %d %b}."

        def avg(values: list, fmt) -> str:
            return f"{fmt(mean(values))} (over {len(values)} days)" if values else "no data"

        sleep = [d["sleep"]["asleep_min"] for d in days if "asleep_min" in d.get("sleep", {})]
        # Inhaler Usage: where the user logs a limit habit. A day without data from the phone counts as empty too.
        have = {d["date"] for d in days if "inhaler_usage" in d}
        empty = [start + timedelta(days=i) for i in range((end - start).days + 1)]
        empty = [day for day in empty if day.isoformat() not in have]
        workouts = [w for d in days for w in d.get("workouts", [])]
        moods = [v for d in days if (v := day_valence(d)) is not None]
        scored = {s["date"]: s for s in store.score_history(start, end)}
        today = store.scores(end)
        load = today["load"]
        out = [f"Health from {start:%a %d %b} to {end:%a %d %b}, newest first:",
               *(day_line(d, scored.get(d["date"], {})) for d in days), "",
               f"{end:%a %d %b}: {today['line']}"
               + (f" Cardio load {load['label']} (last 7 days {load['ratio']}× the last 28)." if load else ""),
               *(["The night into today isn't in yet (they may be asleep, or not in bed yet), so there's no recovery "
                  "for today: the newest night above is the one before. Say which night it was; it isn't this morning's."]
                 if start <= store.today() <= end and store.night_pending() else []), "",
               "Averages:",
               f"- sleep: {avg(sleep, hours)}",
               f"- HR asleep: {avg([d['sleep_hr'] for d in days if 'sleep_hr' in d], lambda v: f'{v:.0f} bpm')}",
               f"- resting HR: {avg([d['resting_hr'] for d in days if 'resting_hr' in d], lambda v: f'{v:.0f} bpm')}",
               f"- HRV: {avg([d['hrv_ms'] for d in days if 'hrv_ms' in d], lambda v: f'{v:.0f} ms')}",
               f"- steps: {avg([d['steps'] for d in days if 'steps' in d], lambda v: f'{v:.0f}')}",
               f"- workouts: {len(workouts)} in {len(days)} days with data",
               *([f"- mood: {feeling(mean(moods)).replace('_', ' ')} on average ({mean(moods):+.2f}, "
                  f"over {len(moods)} days with a mood)"] if moods else []),
               f"- inhaler usage: logged on {len(have)} of {len(empty) + len(have)} days"
               + (f"; nothing on {', '.join(f'{day:%a %d %b}' for day in reversed(empty))}" if empty else "")]
        if compare:
            length = (end - start).days + 1
            before_end, before_start = start - timedelta(days=1), start - timedelta(days=length)
            before = store.between(before_start, before_end)
            before_scored = {s["date"]: s for s in store.score_history(before_start, before_end)}
            out += ["", f"Compared: {start:%a %d %b}–{end:%a %d %b} against the {length} days before, "
                    f"{before_start:%a %d %b}–{before_end:%a %d %b} (these are the two periods: give the dates and "
                    "these numbers as they are):",
                    *against(averages(days, scored), averages(before, before_scored))]
        return "\n".join(out)

    return [
        Tool("health", "Read the user's Apple Health summaries for a date range: the day's scores (recovery, sleep "
             "and strain, 0–100%, the same numbers the app shows; strain's target comes from recovery), sleep (time "
             "asleep, bedtime, wake, stages deep/REM/core, time awake, efficiency, the night before), naps, resting heart rate, HRV, steps, exercise minutes, workouts and Inhaler Usage (where the user "
             "logs a limit habit; the days with nothing logged are listed), per day and on average, and the moods "
             "they logged (State of Mind: a daily mood or a moment's emotion, very unpleasant to very pleasant, "
             "with feelings and what it was about; mood on average, valence -1 to +1). "
             "Default: the last 7 days. Data arrives from the phone, so the latest day may be partial. Compare with "
             "the user's own numbers; don't make medical claims. To compare two periods (this week against "
             "last week, this month against last), call once with compare: true over the recent one: the same "
             "number of days just before it is read too and every average worked out for both, so never "
             "average it yourself. 'This week' is the last 7 days to today unless the user names the days.",
             {"type": "object", "additionalProperties": False, "required": [], "properties": {
                 "from_date": {"type": "string", "description": "YYYY-MM-DD, first day (default 6 days before to_date)"},
                 "to_date": {"type": "string", "description": "YYYY-MM-DD, last day (default today)"},
                 "compare": {"type": "boolean", "description": "also the same number of days just before, "
                             "each average against theirs"}}},
             health),
    ]
