import httpx
from fastapi import APIRouter, Request

from app.config import get_settings
from app.deps import DB, AdminUser
from app.i18n import language, translate
from app.services.server_config import ServerConfig, load_config
from app.services.torrents import TorrentError
from app.services.torrents.qbittorrent import QBittorrent
from app.services.torrents.sabnzbd import SABnzbd

router = APIRouter(prefix="/api/admin/torrents", tags=["admin"])


async def _prowlarr(cfg: ServerConfig) -> dict[str, bool | str]:
    try:
        async with httpx.AsyncClient(
            base_url=get_settings().prowlarr_url.rstrip("/"),
            timeout=60,
            headers={"X-Api-Key": cfg.downloads.prowlarr_api_key},
        ) as client:
            response = await client.get("/api/v1/system/status")
            response.raise_for_status()
            version = response.json()["version"]
            if cfg.downloads.usenet_enabled:
                response = await client.get("/api/v1/indexer")
                response.raise_for_status()
                if not any(i.get("protocol") == "usenet" and i.get("enable") for i in response.json()):
                    return {"ok": False, "message": "Kein Usenet-Indexer in Prowlarr"}
        return {"ok": True, "message": f"Version {version}"}
    except httpx.HTTPStatusError as e:
        return {"ok": False, "message": f"Prowlarr-Anfrage fehlgeschlagen (HTTP {e.response.status_code})"}
    except (httpx.HTTPError, ValueError, KeyError, TypeError, AttributeError):
        return {"ok": False, "message": "Prowlarr nicht erreichbar oder ungültige Antwort"}


async def _sabnzbd(cfg: ServerConfig) -> dict[str, bool | str]:
    if not cfg.downloads.sabnzbd_url:
        return {"ok": False, "message": "Keine SABnzbd-Adresse eingetragen"}
    try:
        async with SABnzbd(cfg) as sab:
            return {"ok": True, "message": f"Version {await sab.version()}"}
    except TorrentError as e:
        return {"ok": False, "message": str(e)}


async def _qbittorrent(cfg: ServerConfig) -> dict[str, bool | str]:
    try:
        async with QBittorrent(cfg) as qb:
            return {"ok": True, "message": f"Version {await qb.version()}"}
    except TorrentError as e:
        return {"ok": False, "message": str(e)}


@router.get("/status")
async def status(admin: AdminUser, db: DB, request: Request) -> dict[str, dict[str, bool | str]]:
    """The connection to Prowlarr and to SABnzbd and qBittorrent as far as they are used."""
    cfg = await load_config(db)
    results = {"prowlarr": await _prowlarr(cfg)}
    if cfg.downloads.usenet_enabled:
        results["sabnzbd"] = await _sabnzbd(cfg)
    if cfg.downloads.torrent_enabled or not cfg.downloads.usenet_enabled:
        results["qbittorrent"] = await _qbittorrent(cfg)
    for result in results.values():
        result["message"] = translate(str(result["message"]), language(request))
    return results
