"""Usenet downloads through SABnzbd, with the same calls as the qBittorrent client so both run through one flow.

Jobs are named "<title> [<request id>]": the id finds the job again and marks the folder as ours to delete.
"""

import asyncio
import os
import re
import shutil
from pathlib import Path
from typing import Any, Self

import httpx

from app.services.server_config import ServerConfig
from app.services.torrents import TorrentError

# Waiting for something other than data: not a stall.
_WAITING = {"queued", "paused", "grabbing", "propagating"}


def check_nzb(source: str | bytes) -> None:
    """Indexers answer with an error page instead of the file when a limit is reached."""
    if isinstance(source, str) or b"<nzb" not in source[:4096].lower():
        raise TorrentError("Keine gültige NZB-Datei")


class SABnzbd:
    def __init__(self, cfg: ServerConfig) -> None:
        self._cfg = cfg
        self._client = httpx.AsyncClient(base_url=cfg.downloads.sabnzbd_url, timeout=60)

    async def __aenter__(self) -> Self:
        return self

    async def __aexit__(self, *args: object) -> None:
        await self._client.aclose()

    async def _api(self, mode: str, files: dict | None = None, **params: Any) -> dict:
        # The key goes into the body, so it does not end up in the access logs of a proxy.
        data = {"mode": mode, "output": "json", "apikey": self._cfg.downloads.sabnzbd_api_key, **params}
        try:
            response = await self._client.post("/api", data=data, files=files)
            if response.status_code == 403:
                if "hostname" in response.text.casefold():
                    raise TorrentError("SABnzbd lehnt den Hostnamen ab (in SABnzbd unter „host_whitelist“ eintragen)")
                if "api key" in response.text.casefold():
                    raise TorrentError("SABnzbd-API-Schlüssel ist falsch")
                raise TorrentError("SABnzbd verweigert den Zugriff (API-Schlüssel und „host_whitelist“ prüfen)")
            response.raise_for_status()
            body = response.json()
            if not isinstance(body, dict):
                raise TypeError()
        except httpx.HTTPStatusError as e:
            raise TorrentError(f"SABnzbd-Anfrage fehlgeschlagen (HTTP {e.response.status_code})") from e
        except httpx.HTTPError as e:
            raise TorrentError("SABnzbd nicht erreichbar") from e
        except (ValueError, TypeError) as e:
            raise TorrentError("Ungültige SABnzbd-Antwort") from e
        if body.get("status") is False:
            error = str(body.get("error") or "")
            if "api key" in error.casefold():
                raise TorrentError("SABnzbd-API-Schlüssel ist falsch")
            raise TorrentError(f"SABnzbd-Fehler: {error}"[:500])
        return body

    async def add(
        self, source: str | bytes, tag: str, category: str = "resonance", savepath: str = "", name: str = ""
    ) -> None:
        check_nzb(source)
        # SABnzbd reads "name / password" and "name{{password}}" in job names.
        title = " ".join(re.sub(r"[/\\{}\[\]<>:\"|?*\x00-\x1f]+", " ", name).split())[:120].strip()
        job = f"{title} [{tag}]".strip()
        await self.create_category(category)
        body = await self._api(
            "addfile", files={"name": (f"{tag}.nzb", source, "application/x-nzb")}, nzbname=job, cat=category
        )
        if not body.get("nzo_ids"):
            raise TorrentError("SABnzbd hat die NZB-Datei nicht angenommen")

    async def create_category(self, name: str, save_path: str = "") -> None:
        """Its own folder in SABnzbd's folder for finished downloads; an existing category stays as it is."""
        if name not in ((await self._api("get_cats")).get("categories") or []):
            await self._api("set_config", section="categories", name=name, dir=name)

    async def info(self, tag: str, category: str = "resonance") -> dict | None:
        return next((job for job in await self.all(category, tag) if tag in job["name"]), None)

    async def all(self, category: str = "resonance", search: str = "") -> list[dict]:
        jobs = []
        # The queue first: a job that finishes in between is then found in the history.
        for section in ("queue", "history"):
            body = await self._api(section, search=search, cat=category, limit="1000")
            try:
                for slot in body[section]["slots"]:
                    if (slot.get("cat") or slot.get("category") or category) == category:
                        jobs.append(_queued(slot, body[section]) if section == "queue" else _finished(slot))
            except (KeyError, TypeError, ValueError) as e:
                raise TorrentError("Ungültige SABnzbd-Antwort") from e
        return jobs

    async def files(self, hash: str) -> list[dict]:
        job = next((job for job in await self.all_history(hash) if job["hash"] == hash), None)
        if job is None:
            return []
        root = Path(job["storage"])
        return await asyncio.to_thread(_list_files, root)

    async def all_history(self, nzo_id: str) -> list[dict]:
        body = await self._api("history", nzo_ids=nzo_id, limit="10")
        try:
            return [_finished(slot) for slot in body["history"]["slots"]]
        except (KeyError, TypeError, ValueError) as e:
            raise TorrentError("Ungültige SABnzbd-Antwort") from e

    async def delete(self, hash: str, delete_files: bool) -> None:
        job = next((job for job in await self.all_history(hash) if job["hash"] == hash), None)
        if job is None:
            await self._api("queue", name="delete", value=hash, del_files=str(int(delete_files)))
            return
        # SABnzbd only deletes the files of failed jobs itself.
        await self._api("history", name="delete", value=hash, del_files=str(int(delete_files)), archive="0")
        if delete_files and job["storage"]:
            await asyncio.to_thread(_remove_job_folder, Path(job["storage"]))

    async def version(self) -> str:
        """The version, after checking the key and that finished downloads can be read from here."""
        version = str((await self._api("version")).get("version") or "")
        body = await self._api("fullstatus", skip_dashboard="1")
        try:
            folder = str(body["status"]["completedir"])
        except (KeyError, TypeError) as e:
            raise TorrentError("Ungültige SABnzbd-Antwort") from e
        if not Path(folder).is_absolute() or not await asyncio.to_thread(os.access, folder, os.R_OK | os.W_OK):
            raise TorrentError(f"SABnzbd-Ordner hier nicht erreichbar: {folder}")
        return version


def _queued(slot: dict, queue: dict) -> dict:
    status = str(slot.get("status") or "").casefold()
    waiting = status in _WAITING or bool(queue.get("paused"))
    return {
        "hash": slot["nzo_id"],
        "name": str(slot.get("filename") or ""),
        # 1 means finished and unpacked, which only the history knows.
        "progress": min(float(slot.get("percentage") or 0) / 100, 0.99),
        "state": "queuedDL" if waiting else "downloading",
        "save_path": "",
        "storage": "",
    }


def _finished(slot: dict) -> dict:
    status = str(slot.get("status") or "").casefold()
    storage = str(slot.get("storage") or "")
    done, failed = status == "completed", status == "failed"
    return {
        "hash": slot["nzo_id"],
        "name": str(slot.get("name") or ""),
        "progress": 1 if done else 0.99,
        # Verifying, repairing and unpacking take their time without progress.
        "state": "finished" if done else "error" if failed else "queuedDL",
        "error": str(slot.get("fail_message") or "")[:300],
        "save_path": storage,
        "storage": storage,
    }


def _list_files(root: Path) -> list[dict]:
    if not root.exists():
        raise TorrentError(f"SABnzbd-Ordner hier nicht erreichbar: {root}")
    if root.is_file():
        return [{"name": str(root), "size": root.stat().st_size}]
    return [
        {"name": str(path.relative_to(root)), "size": path.stat().st_size}
        for path in sorted(root.rglob("*"))
        if path.is_file() and not path.is_symlink()
    ]


def _remove_job_folder(path: Path) -> None:
    # Only a folder named after one of our requests, never a shared one.
    while path.name and not re.search(r"\[[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\]", path.name):
        path = path.parent
    if path.name and path.is_dir():
        shutil.rmtree(path, ignore_errors=True)
