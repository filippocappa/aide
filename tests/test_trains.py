import json
from datetime import datetime
from zoneinfo import ZoneInfo

import httpx
import pytest

from aide.agents import AGENTS
from aide.tools.trains import BASE, PAGE, TrainError, Trenitalia, train_tools

ROME = ZoneInfo("Europe/Rome")

STATIONS = {
    "Torino": [{"id": 830000996, "name": "Torino ( Tutte Le Stazioni )"},
               {"id": 830000219, "name": "Torino Porta Nuova"}],
    "Milano Centrale": [{"id": 830001650, "name": "Milano ( Tutte Le Stazioni )"},
                        {"id": 830001700, "name": "Milano Centrale"}],
    "Lingotto": [{"id": 830014846, "name": "LINGOTTO BUS"}, {"id": 830000452, "name": "Torino Lingotto"}],
}


def solution(hhmm: str, minutes: int, kind: str, number: str, price: float | None, legs: int = 1,
             status: str = "SALEABLE") -> dict:
    h, m = map(int, hhmm.split(":"))
    end = h * 60 + m + minutes
    return {"solution": {
        "origin": "Torino Porta Nuova", "destination": "Milano Centrale",
        "departureTime": f"2027-01-08T{h:02d}:{m:02d}:00.000+01:00",
        "arrivalTime": f"2027-01-08T{end // 60:02d}:{end % 60:02d}:00.000+01:00",
        "duration": f"{minutes}min", "status": status,
        "trains": [{"trainCategory": kind, "acronym": kind[:2].upper(), "name": number}],
        "price": {"amount": price} if price is not None else None, "nodes": [{}] * legs}}


# 07:00 to 12:00, 23 trains (three pages); one listed twice
DAY = [solution(f"{7 + i * 13 // 60:02d}:{i * 13 % 60:02d}", 56 if i % 2 else 110,
                "Frecciarossa" if i % 2 else "Regionale Veloce", str(9500 + i), 13.9 if i % 2 else 12.9,
                1 if i % 3 else 2) for i in range(23)]
DAY.insert(1, DAY[0])


class Site:
    def __init__(self):
        self.bodies = []

    def handle(self, request: httpx.Request) -> httpx.Response:
        if request.url.path.endswith("/locations/search"):
            return httpx.Response(200, json=STATIONS.get(request.url.params["name"], []))
        body = json.loads(request.content)
        self.bodies.append(body)
        off = body["criteria"]["offset"]
        return httpx.Response(200, json={"solutions": DAY[off:off + PAGE]})


@pytest.fixture
def rail():
    site = Site()
    return Trenitalia(ROME, httpx.AsyncClient(transport=httpx.MockTransport(site.handle))), site


async def test_every_train_in_the_window_in_one_call(rail):
    trenitalia, site = rail
    [tool] = train_tools(trenitalia, ROME)
    out = await tool.handler(origin="Torino", destination="Milano Centrale", day="2027-01-08", from_time="07:00",
                             until_time="11:00")
    # the city's every station, the exact one for Milano Centrale; pages until a train leaves after 11:00
    assert [b["departureLocationId"] for b in site.bodies] == [830000996] * 3
    assert site.bodies[0]["arrivalLocationId"] == 830001700
    assert site.bodies[0]["departureTime"] == "2027-01-08T07:00:00.000"
    lines = [l for l in out.splitlines() if l.startswith("- ")]
    assert len(lines) == 19  # 07:00 … 10:54, the one listed twice once
    assert lines[0] == ("- 07:00–08:50 (110min) Regionale Veloce 9500, Torino Porta Nuova → Milano Centrale, "
                        "1 change: €12.90")
    assert "1 change: €13.90" in out and "direct: €13.90" in out
    assert "Cheapest €12.90: 07:00–08:50 RE 9500 from Torino Porta Nuova; 07:26–" in out
    assert "and 6 more." in out  # ten at that fare: four named
    assert "Fastest: 07:13–08:09" in out
    assert "Italo isn't in this" in out


async def test_bus_stops_aside_and_errors(rail):
    trenitalia, site = rail
    assert (await trenitalia.station("Lingotto"))["name"] == "Torino Lingotto"
    with pytest.raises(TrainError):
        await trenitalia.station("Nowhere")
    broken = Trenitalia(ROME, httpx.AsyncClient(transport=httpx.MockTransport(lambda r: httpx.Response(503))))
    with pytest.raises(TrainError):
        await broken.trains(1, 2, datetime(2027, 1, 8, 7, tzinfo=ROME), datetime(2027, 1, 8, 11, tzinfo=ROME))


async def test_aide_and_the_errands_have_it():
    assert "trenitalia_trains" in AGENTS["aide"].tools and "trenitalia_trains" in AGENTS["secretary"].tools
    [tool] = train_tools(Trenitalia(ROME), ROME)
    assert tool.step({"destination": "Milano"}) == "Looking up trains to Milano"
