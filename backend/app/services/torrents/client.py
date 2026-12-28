from app.services.server_config import ServerConfig
from app.services.torrents.qbittorrent import QBittorrent
from app.services.torrents.sabnzbd import SABnzbd


def download_client(cfg: ServerConfig, protocol: str | None) -> QBittorrent | SABnzbd:
    """The download program for a request's protocol; both answer the same calls."""
    return SABnzbd(cfg) if protocol == "usenet" else QBittorrent(cfg)
