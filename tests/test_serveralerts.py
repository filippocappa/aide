from datetime import datetime, timedelta, timezone
from zoneinfo import ZoneInfo

import pytest

from aide.db import Database
from aide.serveralerts import ServerAlerts, shape

ROME = ZoneInfo("Europe/Rome")
NOON = datetime(2026, 12, 10, 11, 0, tzinfo=timezone.utc)  # 12:00 in Rome
NIGHT = datetime(2026, 12, 10, 1, 0, tzinfo=timezone.utc)  # 02:00 in Rome


class Push:
    def __init__(self):
        self.sent = []

    async def send_server(self, key, alert, severity, title, body, url):
        self.sent.append((alert, severity, body))
        return True


def limits(week=10.0, five=10.0, hits=None, now=NOON):
    resets = (now + timedelta(days=3)).isoformat()
    return {"latest": {"week": {"pct": week, "live_pct": week, "resets_at": resets},
                       "five": {"pct": five, "resets_at": (now + timedelta(hours=2)).isoformat()}},
            "forecast": {"week": {"hits_at": hits.isoformat() if hits else None, "resets_at": resets}}}


@pytest.fixture
def db():
    d = Database(":memory:")
    yield d
    d.close()


def watcher(db, link="http://cappa:8765"):
    w = ServerAlerts(db.conn, ROME, Push(), link=link)
    w.answers = (limits(), {"alerts": []})

    async def fetch():
        if isinstance(w.answers, Exception):
            raise w.answers
        return w.answers

    w.fetch = fetch
    return w


async def test_the_weekly_limit_pushes_once_per_threshold_and_week(db):
    w = watcher(db)
    assert await w.tick(NOON) == []
    w.answers = (limits(week=82), {"alerts": []})
    [a] = await w.tick(NOON)
    assert a.alert == "week_80" and "82%" in a.text
    assert await w.tick(NOON + timedelta(minutes=5)) == []
    w.answers = (limits(week=96), {"alerts": []})
    [a] = await w.tick(NOON + timedelta(minutes=10))
    assert (a.alert, a.level) == ("week_95", "critical")
    assert len(w.push.sent) == 2


async def test_straight_to_95_says_it_once(db):
    w = watcher(db)
    w.answers = (limits(week=97), {"alerts": []})
    assert [a.alert for a in await w.tick(NOON)] == ["week_95"]
    assert await w.tick(NOON + timedelta(minutes=5)) == []


async def test_the_five_hour_window_and_the_forecast(db):
    w = watcher(db)
    w.answers = (limits(five=93, hits=NOON + timedelta(days=1)), {"alerts": []})
    assert sorted(a.alert for a in await w.tick(NOON)) == ["five_90", "week_forecast"]
    assert await w.tick(NOON + timedelta(hours=1)) == []  # the forecast: once a day


async def test_system_alerts_push_on_change_and_temperatures_on_a_second_look(db):
    w = watcher(db)
    w.answers = (limits(), {"alerts": [{"level": "warning", "text": "Disk / is 80% full (44 GB left)"},
                                       {"level": "warning", "text": "GPU is at 82 °C"}]})
    assert [a.text for a in await w.tick(NOON)] == ["Disk / is 80% full (44 GB left)"]
    w.answers = (limits(), {"alerts": [{"level": "warning", "text": "Disk / is 81% full (43 GB left)"},
                                       {"level": "warning", "text": "GPU is at 83 °C"}]})
    assert [a.text for a in await w.tick(NOON + timedelta(minutes=5))] == ["GPU is at 83 °C"]
    w.answers = (limits(), {"alerts": [{"level": "critical", "text": "Disk / is 91% full (20 GB left)"}]})
    [a] = await w.tick(NOON + timedelta(minutes=10))
    assert a.level == "critical"
    # gone, then back within 6 hours at the same level: quiet; after that: again
    w.answers = (limits(), {"alerts": []})
    await w.tick(NOON + timedelta(minutes=15))
    w.answers = (limits(), {"alerts": [{"level": "critical", "text": "Disk / is 90% full (21 GB left)"}]})
    assert await w.tick(NOON + timedelta(hours=1)) == []
    w.answers = (limits(), {"alerts": []})
    await w.tick(NOON + timedelta(hours=2))
    w.answers = (limits(), {"alerts": [{"level": "critical", "text": "Disk / is 90% full (21 GB left)"}]})
    assert len(await w.tick(NOON + timedelta(hours=7))) == 1


async def test_at_night_only_what_matters_and_the_rest_after(db):
    w = watcher(db)
    w.answers = (limits(week=85), {"alerts": [{"level": "critical", "text": "System sampler hasn't reported for 9 min"},
                                              {"level": "critical", "text": "Disk / is 92% full (15 GB left)"}]})
    assert [a.key for a in await w.tick(NIGHT)] == ["system:disk:/"]
    assert sorted(a.key for a in await w.tick(NOON)) == ["system:sampler", "week_80"]


async def test_the_dashboard_down_for_a_while(db):
    w = watcher(db)
    w.answers = (limits(), {"alerts": [{"level": "warning", "text": "Disk / is 80% full (44 GB left)"}]})
    await w.tick(NOON)
    w.answers = ConnectionError("refused")
    assert await w.tick(NOON + timedelta(minutes=5)) == []
    [a] = await w.tick(NOON + timedelta(minutes=25))
    assert a.alert == "dashboard_down"
    assert await w.tick(NOON + timedelta(minutes=30)) == []
    w.answers = (limits(), {"alerts": [{"level": "warning", "text": "Disk / is 80% full (44 GB left)"}]})
    assert await w.tick(NOON + timedelta(minutes=35)) == []  # the disk was said, and never cleared meanwhile


async def test_off_and_the_shapes(db):
    assert not ServerAlerts(db.conn, ROME, None, groups="off").enabled
    assert shape("Disk /home is 85% full (2 GB left)") == "disk:/home"
    assert shape("NVMe is at 70 °C") == "temp:nvme"
    assert shape("Memory is 93% used") == "memory"
    assert shape("No system samples yet") == "sampler"


async def test_the_push_payload():
    from aide.push import Push as PushService
    payload = PushService._alert_payload("server", "Server", "Disk / is 92% full", "time-sensitive",
                                         alert="system", severity="critical", url="http://cappa:8765")
    assert payload["aide"] == {"kind": "server", "alert": "system", "severity": "critical", "url": "http://cappa:8765"}


async def test_a_weekly_limit_that_dips_and_comes_back_isnt_pushed_again(db):
    w = watcher(db)
    w.answers = (limits(week=96), {"alerts": []})
    assert [a.alert for a in await w.tick(NOON)] == ["week_95"]
    w.answers = (limits(week=79), {"alerts": []})
    assert await w.tick(NOON + timedelta(minutes=5)) == []
    for hours, pct in ((7, 82), (8, 79), (16, 96)):  # the same week: 80% was said by the 95%, and that once
        w.answers = (limits(week=pct), {"alerts": []})
        assert await w.tick(NOON + timedelta(hours=hours)) == []
