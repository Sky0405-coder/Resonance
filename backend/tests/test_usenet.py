"""Usenet (Prowlarr + SABnzbd) before torrents, for albums and ebooks."""

import uuid
from datetime import UTC, datetime, timedelta
from email.parser import BytesParser
from pathlib import Path
from types import SimpleNamespace
from urllib.parse import parse_qs

import httpx
import pytest

from app.db import SessionLocal
from app.models import DownloadRequest
from app.services.books.select import choose_book
from app.services.server_config import DownloadConfig, ServerConfig, update_config
from app.services.torrents import TorrentError
from app.services.torrents.sabnzbd import SABnzbd, _remove_job_folder
from app.services.torrents.select import ranked
from tests.conftest import make_track
from tests.test_torrents import detail, env, gateway, request_album, result  # noqa: F401

NZB = b'<?xml version="1.0"?><nzb xmlns="http://www.newzbin.com/DTD/2003/nzb"></nzb>'


def usenet_result(guid: str = "u1", **updates: object) -> dict:
    values = {
        "protocol": "usenet",
        "guid": guid,
        "seeders": None,
        "grabs": 3,
        "magnetUrl": None,
        "downloadUrl": f"http://prowlarr.test/nzb/{guid}",
    }
    return result(**{**values, **updates})


def fields(request: httpx.Request) -> dict[str, str]:
    kind = request.headers["Content-Type"]
    if kind.startswith("application/x-www-form-urlencoded"):
        return {k: v[0] for k, v in parse_qs(request.content.decode(), keep_blank_values=True).items()}
    message = BytesParser().parsebytes(b"Content-Type: " + kind.encode() + b"\r\n\r\n" + request.content)
    return {
        part.get_param("name", header="content-disposition"): part.get_payload(decode=True).decode()
        for part in message.get_payload()
    }


class Sab:
    """The parts of SABnzbd's API that are used, answers recorded from SABnzbd 5.2."""

    def __init__(self, root: Path) -> None:
        self.root = root
        self.jobs: dict[str, dict] = {}
        self.categories = ["*"]
        self.deleted: list[str] = []
        self.up = True
        self.forbidden = ""
        self.nzb = NZB
        self.delivers = True
        self.indexers = [{"protocol": "usenet", "enable": True}]

    def handle(self, request: httpx.Request) -> httpx.Response:
        assert request.method == "POST" and not request.url.query, "the key must not end up in an access log"
        if not self.up:
            raise httpx.ConnectError("down")
        if self.forbidden:
            return httpx.Response(403, text=self.forbidden)
        data = fields(request)
        assert data["apikey"] == "sab-key"
        mode = data["mode"]
        if mode == "version":
            return httpx.Response(200, json={"version": "5.2.0"})
        if mode == "fullstatus":
            return httpx.Response(200, json={"status": {"completedir": str(self.root)}})
        if mode == "get_cats":
            return httpx.Response(200, json={"categories": self.categories})
        if mode == "set_config":
            assert data["section"] == "categories" and data["name"] == data["dir"]
            self.categories.append(data["name"])
            return httpx.Response(200, json={"config": {}})
        if mode == "addfile":
            assert data["cat"] in self.categories and "<nzb" in data["name"]
            id = f"nzo-{len(self.jobs)}"
            self.jobs[id] = {"name": data["nzbname"], "cat": data["cat"], "status": "Downloading", "percentage": "0"}
            return httpx.Response(200, json={"status": True, "nzo_ids": [id]})
        if data.get("name") == "delete":
            self.deleted.append(data["value"])
            self.jobs.pop(data["value"], None)
            return httpx.Response(200, json={"status": True})
        done = {"Completed", "Failed", "Extracting"}
        slots = []
        for id, job in self.jobs.items():
            if (job["status"] in done) != (mode == "history") or data.get("search", "") not in job["name"]:
                continue
            if data.get("nzo_ids", id) != id:
                continue
            if mode == "queue":
                slots.append({"nzo_id": id, "filename": job["name"], **job})
            else:
                slots.append({"nzo_id": id, "category": job["cat"], "fail_message": "Not on your server(s)", **job})
        return httpx.Response(200, json={mode: {"paused": False, "slots": slots}})

    def finish(self, status: str = "Completed") -> Path:
        """Finishes the newest job; returns its folder."""
        job = list(self.jobs.values())[-1]
        folder = self.root / job["cat"] / job["name"]
        folder.mkdir(parents=True, exist_ok=True)
        job.update(status=status, storage=str(folder))
        return folder


def add_sab(sab: Sab, monkeypatch: pytest.MonkeyPatch, gateway: object) -> None:  # noqa: F811
    before = gateway.handle

    def handle(request: httpx.Request) -> httpx.Response:
        if request.url.host == "sab.test":
            return sab.handle(request)
        if request.url.path.startswith("/nzb/"):
            # Prowlarr redirects to the indexer; NZBFinder sits behind a filter that refuses httpx's own name.
            if request.url.host != "indexer.test":
                return httpx.Response(302, headers={"Location": f"https://indexer.test{request.url.path}"})
            if not sab.delivers or "httpx" in request.headers["User-Agent"]:
                return httpx.Response(403)
            return httpx.Response(200, content=sab.nzb)
        if request.url.path == "/api/v1/indexer":
            return httpx.Response(200, json=sab.indexers)
        return before(request)

    monkeypatch.setattr(gateway, "handle", handle)


async def switch(**downloads: object) -> None:
    async with SessionLocal() as db:
        await update_config(
            db,
            {
                "downloads": {
                    "usenet_enabled": True,
                    "sabnzbd_url": "http://sab.test/",
                    "sabnzbd_api_key": "sab-key",
                    **downloads,
                }
            },
        )


@pytest.fixture
async def usenet(env: SimpleNamespace, monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> SimpleNamespace:  # noqa: F811
    env.sab = Sab(tmp_path / "complete")
    env.sab.root.mkdir()
    add_sab(env.sab, monkeypatch, env.gateway)
    env.gateway.results = [result(), usenet_result()]
    await switch()
    return env


def test_ranking_by_protocol() -> None:
    releases = [result(), usenet_result("mp3", title="Test Artist Test Album MP3"), usenet_result("flac")]
    wanted = (releases, "Test Artist", "Test Album", 100, 5)
    # Usenet has no seeders, so the minimum does not apply.
    assert [r["guid"] for r in ranked(*wanted, "usenet")] == ["flac", "mp3"]
    assert [r["guid"] for r in ranked(*wanted)] == ["test"]
    book = usenet_result("b", title="Frank Schaetzing Der Schwarm german epub", size=20000)
    wanted = ([book], "Der Schwarm", ["Frank Schätzing"], "de", 1)
    assert choose_book(*wanted, [], "usenet") is book
    assert choose_book(*wanted, ["b"], "usenet") is None and choose_book(*wanted, []) is None


async def test_album_comes_from_usenet_first(client: httpx.AsyncClient, usenet: SimpleNamespace) -> None:
    request = await request_album(client, usenet)
    id = uuid.UUID(request["id"])
    assert await usenet.manager.process_one()
    row = await detail(client, usenet, request)
    assert (row["torrent_status"], row["protocol"]) == ("downloading", "usenet")
    assert {i["source"] for i in row["items"]} == {"usenet"} and not usenet.gateway.added
    job = usenet.sab.jobs["nzo-0"]
    assert job["name"] == f"Test Artist Test Album FLAC [{id}]" and job["cat"] == "resonance"
    job["percentage"] = "40"
    await usenet.manager._torrent_poll(id)
    assert (await detail(client, usenet, request))["torrent_progress"] == 0.4

    # Unpacking takes its time and is not a stall.
    folder = usenet.sab.finish("Extracting")
    async with SessionLocal() as db:
        (await db.get(DownloadRequest, id)).torrent_progress_at = datetime.now(UTC) - timedelta(hours=9)
        await db.commit()
    await usenet.manager._torrent_poll(id)
    assert (await detail(client, usenet, request))["torrent_status"] == "downloading"

    for n, meta in enumerate(usenet.metas):
        track = make_track(f"../usenet/{n}.flac", title=meta.title, artist="Test Artist", album="Test Album")
        (folder / "CD1").mkdir(exist_ok=True)
        track.rename(folder / "CD1" / track.name)
    usenet.sab.finish()
    await usenet.manager._torrent_poll(id)
    row = await detail(client, usenet, request)
    assert row["status"] == "done" and row["torrent_status"] == "done"
    assert {(i["status"], i["source"]) for i in row["items"]} == {("done", "usenet")}
    # The library has its copies, so the job and its folder are gone.
    assert usenet.sab.deleted == ["nzo-0"] and not folder.exists() and usenet.sab.root.exists()


async def test_broken_uploads_go_on_to_the_next_then_torrents(
    client: httpx.AsyncClient, usenet: SimpleNamespace
) -> None:
    usenet.gateway.results = [result(), *(usenet_result(f"u{i}", grabs=9 - i) for i in range(5))]
    request = await request_album(client, usenet)
    id = uuid.UUID(request["id"])
    for attempt in range(3):
        assert await usenet.manager.process_one()
        row = await detail(client, usenet, request)
        assert row["protocol"] == "usenet" and row["torrent_status"] == "downloading"
        if attempt < 2:
            usenet.sab.finish("Failed")
        else:
            usenet.sab.finish()  # complete, but without the songs
        await usenet.manager._torrent_poll(id)
        assert not usenet.sab.jobs
    async with SessionLocal() as db:
        assert (await db.get(DownloadRequest, id)).usenet_tried == ["u0", "u1", "u2"]
    assert await usenet.manager.process_one()
    row = await detail(client, usenet, request)
    assert row["protocol"] == "torrent" and len(usenet.gateway.added) == 1
    assert {i["source"] for i in row["items"]} == {"torrent"}


@pytest.mark.parametrize("problem", ["down", "key", "no_nzb", "nothing"])
async def test_torrents_take_over_without_usenet(
    client: httpx.AsyncClient, usenet: SimpleNamespace, problem: str
) -> None:
    if problem == "down":
        usenet.sab.up = False
    elif problem == "key":
        usenet.sab.forbidden = "API Key Incorrect"
    elif problem == "no_nzb":
        usenet.sab.nzb = b'<error code="500" description="Request limit reached"/>'
    else:
        usenet.gateway.results = [result()]
    request = await request_album(client, usenet)
    assert await usenet.manager.process_one()
    assert (await detail(client, usenet, request))["protocol"] == "torrent" and usenet.gateway.added


async def test_usenet_alone_falls_back_to_youtube(client: httpx.AsyncClient, usenet: SimpleNamespace) -> None:
    await switch(torrent_enabled=False)
    usenet.gateway.results = [result()]
    request = await request_album(client, usenet)
    assert await usenet.manager.process_one()
    row = await detail(client, usenet, request)
    assert row["torrent_status"] == "failed" and row["torrent_error"] == "Kein passender Download gefunden"
    assert not usenet.gateway.added and {i["status"] for i in row["items"]} == {"queued"}
    assert await usenet.manager.process_one()
    assert "done" in {i["status"] for i in (await detail(client, usenet, request))["items"]}


async def test_cancel_and_leftovers(client: httpx.AsyncClient, usenet: SimpleNamespace) -> None:
    request = await request_album(client, usenet)
    assert await usenet.manager.process_one()
    assert await usenet.manager.torrent_cleanup() == 0, "a running download is kept"
    usenet.sab.jobs["other"] = {"name": "Show S01", "cat": "tv", "status": "Downloading"}
    usenet.sab.jobs["old"] = {"name": f"Old [{uuid.uuid4()}]", "cat": "resonance", "status": "Failed", "storage": ""}
    assert await usenet.manager.torrent_cleanup() == 1
    response = await client.post(f"/api/requests/{request['id']}/cancel", headers=usenet.admin)
    assert response.status_code == 200
    assert usenet.sab.deleted == ["old", "nzo-0"] and list(usenet.sab.jobs) == ["other"]


async def test_status(client: httpx.AsyncClient, usenet: SimpleNamespace) -> None:
    async def status() -> dict:
        return (await client.get("/api/admin/torrents/status", headers=usenet.admin)).json()

    assert (await status())["sabnzbd"] == {"ok": True, "message": "Version 5.2.0"}
    usenet.sab.indexers = [{"protocol": "torrent", "enable": True}, {"protocol": "usenet", "enable": False}]
    assert (await status())["prowlarr"] == {"ok": False, "message": "Kein Usenet-Indexer in Prowlarr"}
    usenet.sab.root = Path("/not/mounted")
    assert (await status())["sabnzbd"]["message"] == "SABnzbd-Ordner hier nicht erreichbar: /not/mounted"
    await switch(sabnzbd_url="")
    assert (await status())["sabnzbd"]["message"] == "Keine SABnzbd-Adresse eingetragen"
    assert "qbittorrent" in await status()
    await switch(torrent_enabled=False)
    assert "qbittorrent" not in await status()
    await switch(usenet_enabled=False)
    assert "sabnzbd" not in await status()


@pytest.mark.parametrize(
    "text,message",
    [
        ("API Key Incorrect", "SABnzbd-API-Schlüssel ist falsch"),
        ("Access denied - Hostname verification failed: https://sabnzbd.org/hostname-check", "Hostnamen"),
        ("", "verweigert den Zugriff"),
    ],
)
async def test_refusals_say_what_to_do(usenet: SimpleNamespace, text: str, message: str) -> None:
    usenet.sab.forbidden = text or " "
    cfg = ServerConfig(downloads=DownloadConfig(sabnzbd_url="http://sab.test", sabnzbd_api_key="sab-key"))
    async with SABnzbd(cfg) as sab:
        with pytest.raises(TorrentError, match=message):
            await sab.all()


def test_only_own_folders_are_removed(tmp_path: Path) -> None:
    shared = tmp_path / "complete" / "tv"
    own = tmp_path / "complete" / f"Album [{uuid.uuid4()}]"
    for folder in (shared, own / "CD1"):
        folder.mkdir(parents=True)
        (folder / "file").write_text("x")
    _remove_job_folder(shared)
    _remove_job_folder(own / "CD1" / "file")
    assert (shared / "file").exists() and not own.exists()
