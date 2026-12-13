import uuid
from collections.abc import AsyncIterator
from types import SimpleNamespace

import httpx
import pytest

from app.api.library import SEARCH_HISTORY_SIZE
from app.db import Base, SessionLocal, engine
from app.models import Album, Artist, Track
from tests.conftest import auth, register


@pytest.fixture
async def env(client: httpx.AsyncClient) -> AsyncIterator[SimpleNamespace]:
    async def reset() -> None:
        async with engine.begin() as conn:
            await conn.run_sync(Base.metadata.drop_all)
            await conn.run_sync(Base.metadata.create_all)

    await reset()
    owner = auth((await register(client, "owner"))["token"])
    invite = (await client.post("/api/admin/invites", headers=owner, json={})).json()["token"]
    other = auth((await register(client, "other", invite))["token"])
    async with SessionLocal() as db:
        artist = Artist(name="Linked Horizon", name_key="linked horizon")
        db.add(artist)
        await db.flush()
        album = Album(title="Jiyuu e no Shingeki", title_key="jiyuu e no shingeki", artist_id=artist.id)
        db.add(album)
        await db.flush()
        tracks = []
        for i in range(12):
            track = Track(
                path=f"Linked Horizon/{i}.flac", title=f"Song {i}", album_id=album.id, artist_id=artist.id,
                artist_credit="Linked Horizon", duration=200, mtime=0,
            )
            db.add(track)
            tracks.append(track)
        await db.commit()
        ids = SimpleNamespace(artist=str(artist.id), album=str(album.id), tracks=[str(t.id) for t in tracks])
    playlist = (await client.post("/api/playlists", headers=owner, json={"name": "Anime", "is_public": True})).json()
    yield SimpleNamespace(client=client, owner=owner, other=other, playlist=playlist["id"], **vars(ids))
    await reset()


async def _history(env: SimpleNamespace, headers: dict) -> list[tuple[str, str]]:
    response = await env.client.get("/api/search/history", headers=headers)
    assert response.status_code == 200
    return [(item["kind"], item[item["kind"]]["id"]) for item in response.json()]


async def _pick(env: SimpleNamespace, headers: dict, kind: str, id: str) -> None:
    response = await env.client.put("/api/search/history", headers=headers, json={"kind": kind, "id": id})
    assert response.status_code == 204, response.text


async def test_picks_show_newest_first_without_duplicates(env: SimpleNamespace) -> None:
    assert await _history(env, env.owner) == []
    await _pick(env, env.owner, "track", env.tracks[0])
    await _pick(env, env.owner, "album", env.album)
    await _pick(env, env.owner, "artist", env.artist)
    await _pick(env, env.owner, "playlist", env.playlist)
    # Picked again: moves to the top instead of showing twice.
    await _pick(env, env.owner, "track", env.tracks[0])
    assert await _history(env, env.owner) == [
        ("track", env.tracks[0]),
        ("playlist", env.playlist),
        ("artist", env.artist),
        ("album", env.album),
    ]
    item = (await env.client.get("/api/search/history", headers=env.owner)).json()[0]
    assert item["track"]["title"] == "Song 0"
    assert item["album"] is None
    # Each user has their own.
    assert await _history(env, env.other) == []


async def test_only_the_last_ten_are_kept(env: SimpleNamespace) -> None:
    for track in env.tracks:
        await _pick(env, env.owner, "track", track)
    history = await _history(env, env.owner)
    assert len(history) == SEARCH_HISTORY_SIZE == 10
    assert history == [("track", t) for t in reversed(env.tracks[-10:])]


async def test_removing_one_and_clearing(env: SimpleNamespace) -> None:
    await _pick(env, env.owner, "album", env.album)
    await _pick(env, env.owner, "artist", env.artist)
    response = await env.client.delete(f"/api/search/history/artist/{env.artist}", headers=env.owner)
    assert response.status_code == 204
    assert await _history(env, env.owner) == [("album", env.album)]
    assert (await env.client.delete("/api/search/history", headers=env.owner)).status_code == 204
    assert await _history(env, env.owner) == []


async def test_gone_or_hidden_items_are_left_out(env: SimpleNamespace) -> None:
    await _pick(env, env.other, "playlist", env.playlist)
    await _pick(env, env.other, "track", str(uuid.uuid4()))
    await _pick(env, env.other, "album", env.album)
    assert await _history(env, env.other) == [("album", env.album), ("playlist", env.playlist)]
    # Made private, the other user's pick disappears from their history.
    await env.client.patch(f"/api/playlists/{env.playlist}", headers=env.owner, json={"is_public": False})
    assert await _history(env, env.other) == [("album", env.album)]


async def test_unknown_kinds_are_rejected(env: SimpleNamespace) -> None:
    response = await env.client.put("/api/search/history", headers=env.owner, json={"kind": "user", "id": env.artist})
    assert response.status_code == 422
