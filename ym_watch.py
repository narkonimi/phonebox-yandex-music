import asyncio
import base64
import json
import time
import requests
from yandex_music import Client
from winrt.windows.media.control import GlobalSystemMediaTransportControlsSessionManager as MediaManager

try:
    from winrt.windows.storage.streams import Buffer, InputStreamOptions, DataReader
    HAS_STREAMS = True
except ImportError:
    HAS_STREAMS = False
    print("WARNING: winrt-Windows.Storage.Streams not installed")

try:
    from pycaw.pycaw import AudioUtilities, IAudioEndpointVolume
    from comtypes import CLSCTX_ALL
    HAS_PYCAW = True
    print("pycaw loaded")
except ImportError:
    HAS_PYCAW = False
    print("WARNING: pycaw not installed — volume unavailable. Run: pip install pycaw")

TOKEN = ""
PUSH_URL = "http://127.0.0.1:8765/api/push/yandex-music"
CMD_PORT = 8769

print("ym_watch SMTC started...")
print(f"CMD_PORT = {CMD_PORT}")
client = Client(TOKEN).init()
print("Yandex client initialized")

_search_cache = {}
_search_fail_cache = {}
SEARCH_FAIL_TTL = 30

_liked_ids = set()
_likes_updated = 0.0
LIKES_TTL = 60

_volume_cache = -1
_volume_time = 0.0
VOLUME_CACHE_TTL = 0.8
_last_known_volume = -1

_current_track_id = None
_last_title = ""
_last_artist = ""
_last_cover = ""
_last_cover_sent = ""
_lookup_gen = 0
_search_task = None

_pending_like = None
_pending_like_time = 0.0
PENDING_LIKE_TTL = 15.0

_cmd_queue = None


def td_to_ms(td):
    if td is None:
        return 0
    if hasattr(td, "total_seconds"):
        return int(td.total_seconds() * 1000)
    return int(td / 10000)


def norm(s):
    return (s or "").strip().lower()


def refresh_likes():
    global _liked_ids, _likes_updated
    try:
        d = client.users_likes_tracks()
        tracks = []
        if hasattr(d, "fetch_tracks"):
            tracks = d.fetch_tracks() or []
        elif isinstance(d, list):
            tracks = d
        elif hasattr(d, "tracks"):
            tracks = d.tracks or []
        ids = set()
        for t in tracks:
            if t is None:
                continue
            try:
                ids.add(str(t.id))
            except Exception:
                pass
        _liked_ids = ids
        _likes_updated = time.time()
        print(f"LIKES REFRESH: {len(ids)} ids")
    except Exception as e:
        print("likes refresh err:", e)


async def refresh_likes_async():
    if time.time() - _likes_updated < 10:
        return
    try:
        await asyncio.to_thread(refresh_likes)
    except Exception as e:
        print("refresh_likes_async err:", e)


async def refresh_likes_loop():
    while True:
        try:
            await asyncio.to_thread(refresh_likes)
        except Exception as e:
            print("likes loop err:", e)
        await asyncio.sleep(LIKES_TTL)


def _get_volume_interface():
    devices = AudioUtilities.GetSpeakers()
    if hasattr(devices, "EndpointVolume"):
        return devices.EndpointVolume
    if hasattr(devices, "Activate"):
        interface = devices.Activate(IAudioEndpointVolume._iid_, CLSCTX_ALL, None)
        return interface.QueryInterface(IAudioEndpointVolume)
    if hasattr(devices, "_dev"):
        interface = devices._dev.Activate(IAudioEndpointVolume._iid_, CLSCTX_ALL, None)
        return interface.QueryInterface(IAudioEndpointVolume)
    raise RuntimeError("Unknown pycaw AudioDevice API: " + repr(dir(devices)))


def get_volume():
    global _last_known_volume
    if not HAS_PYCAW:
        return -1
    try:
        volume = _get_volume_interface()
        v = int(round(volume.GetMasterVolumeLevelScalar() * 100))
        _last_known_volume = v
        return v
    except Exception as e:
        print("get_volume err:", repr(e))
        if _last_known_volume >= 0:
            return _last_known_volume
        return -1


def get_volume_cached():
    global _volume_cache, _volume_time
    now = time.time()
    if now - _volume_time < VOLUME_CACHE_TTL:
        return _volume_cache
    v = get_volume()
    _volume_cache = v
    _volume_time = now
    return v


def set_volume(percent):
    global _volume_time, _last_known_volume
    if not HAS_PYCAW:
        print("set_volume: HAS_PYCAW=False")
        return False
    try:
        volume = _get_volume_interface()
        target = max(0, min(100, percent)) / 100.0
        volume.SetMasterVolumeLevelScalar(target, None)
        _last_known_volume = max(0, min(100, percent))
        _volume_time = 0.0
        print(f"set_volume OK: {percent}%")
        return True
    except Exception as e:
        print("set_volume err:", repr(e))
        return False


def _get_cover_for_track(client_obj, track):
    """Достаёт cover_uri из Track, если пусто — пробует client.tracks([id])."""
    try:
        if track.cover_uri:
            return track.cover_uri
    except Exception:
        pass
    try:
        full = client_obj.tracks([track.id])
        if full and full[0].cover_uri:
            print(f"  got cover from full track: {full[0].cover_uri!r}")
            return full[0].cover_uri
    except Exception as e:
        print("  full track err:", repr(e))
    return ""


def find_yandex_track(title, artist):
    key = f"{title}|{artist}"
    cached = _search_cache.get(key)
    if cached and cached.get("id") and cached.get("cover"):
        return cached
    fail_ts = _search_fail_cache.get(key, 0)
    if time.time() - fail_ts < SEARCH_FAIL_TTL:
        print(f"SEARCH SKIP (cached fail): {title[:30]!r}")
        return cached or {}

    t0 = time.time()
    if artist:
        first_artist = artist.split(",")[0].strip()
        query = f"{title} {first_artist}".strip()
    else:
        query = title.strip()
    print(f"SEARCH START: {query!r}")
    try:
        res = client.search(query)
        tracks = []
        if res and res.tracks and res.tracks.results:
            tracks = res.tracks.results
        elif res and res.best and res.best.result:
            tracks = [res.best.result]
        if not tracks:
            print(f"SEARCH FAIL (no tracks) after {time.time()-t0:.2f}s: {query!r}")
            _search_fail_cache[key] = time.time()
            return {}

        print(f"SEARCH GOT {len(tracks)} tracks, top 3:")
        for i, t in enumerate(tracks[:3]):
            arts = ", ".join(a.name for a in (t.artists or []))
            print(f"  [{i}] {t.title!r} — {arts!r} (id={t.id}, cover={t.cover_uri!r})")

        target_title = norm(title)
        target_artists = []
        if artist:
            target_artists = [p.strip() for p in artist.split(",") if p.strip()]

        best = None
        for t in tracks[:10]:
            t_title = norm(t.title)
            arts = [norm(a.name) for a in (t.artists or [])]
            title_ok = target_title and (target_title in t_title or t_title in target_title)
            if not target_artists:
                artist_ok = True
            else:
                artist_ok = False
                for tp in target_artists:
                    for a in arts:
                        if tp in a or a in tp:
                            artist_ok = True
                            break
                    if artist_ok:
                        break
            if title_ok and artist_ok:
                best = t
                print(f"  MATCH at index: title_ok={title_ok} artist_ok={artist_ok}")
                break
        if not best:
            best = tracks[0]
            print(f"  FALLBACK to tracks[0] (no match)")

        cover_uri = _get_cover_for_track(client, best)
        info = {
            "id": best.id,
            "cover": cover_uri or "",
            "duration_ms": best.duration_ms or 0,
        }
        _search_cache[key] = info
        _search_fail_cache.pop(key, None)
        print(f"SEARCH OK after {time.time()-t0:.2f}s: id={info['id']} cover_raw={cover_uri!r}")
        return info
    except Exception as e:
        print(f"SEARCH ERR after {time.time()-t0:.2f}s: {e!r}")
        _search_fail_cache[key] = time.time()
    return {}


def _detect_mime(data):
    if data[:8] == b'\x89PNG\r\n\x1a\n':
        return 'image/png'
    if data[:2] == b'\xff\xd8':
        return 'image/jpeg'
    if data[:4] == b'GIF8':
        return 'image/gif'
    if data[:4] == b'RIFF' and len(data) >= 12 and data[8:12] == b'WEBP':
        return 'image/webp'
    if data[:2] == b'BM':
        return 'image/bmp'
    return 'image/jpeg'


async def read_thumbnail_data_url(thumb):
    if not thumb:
        print("thumb: thumb is None")
        return ""
    if not HAS_STREAMS:
        print("thumb: HAS_STREAMS=False")
        return ""
    try:
        stream = await thumb.open_read_async()
    except Exception as e:
        print("thumb open err:", repr(e))
        return ""
    if not stream:
        print("thumb: stream is None")
        return ""
    size = stream.size
    print(f"thumb stream size={size}")
    if size <= 0 or size > 5_000_000:
        print(f"thumb size invalid: {size}")
        return ""
    data = None
    try:
        buffer = Buffer(size)
        await stream.read_async(buffer, size, InputStreamOptions.NONE)
        data = bytes(memoryview(buffer))
        print(f"thumb method1 ok: {len(data)} bytes")
    except Exception as e1:
        print("thumb method1 err:", repr(e1))
    if not data:
        try:
            reader = DataReader(stream.get_input_stream_at(0))
            await reader.load_async(size)
            arr = bytearray(size)
            reader.read_bytes(arr)
            data = bytes(arr)
            print(f"thumb method2 ok: {len(data)} bytes")
        except Exception as e2:
            print("thumb method2 err:", repr(e2))
    if not data:
        print("thumb ALL METHODS FAILED")
        return ""
    mime = _detect_mime(data)
    b64 = base64.b64encode(data).decode('ascii')
    print(f"thumb OK: {len(data)} bytes {mime}")
    return f"data:{mime};base64,{b64}"


async def search_async(title, artist, gen):
    """Фоновый поиск в Яндексе. Обновляет _current_track_id."""
    global _current_track_id
    try:
        y = await asyncio.to_thread(find_yandex_track, title, artist)
        if gen == _lookup_gen and y and y.get("id"):
            _current_track_id = y.get("id")
            print(f"TRACK ID SET: {_current_track_id}")
        return y
    except Exception as e:
        print("search_async err:", repr(e))
        return None


async def thumb_async(thumb, title, artist, gen, search_task):
    """Приоритет: API-обложка (быстрая). Fallback: SMTC thumb (если API не дал)."""
    global _last_cover
    print(f"thumb_async START: {title!r} (thumb={'Y' if thumb else 'N'})")

    # Читаем thumb в фоне (не ждём)
    thumb_task = None
    if thumb:
        thumb_task = asyncio.create_task(read_thumbnail_data_url(thumb))

    # Ждём search (он быстрый — 0.4s)
    try:
        y = await search_task
    except Exception as e:
        print("search_task err:", repr(e))
        y = None

    if gen != _lookup_gen:
        if thumb_task and not thumb_task.done():
            thumb_task.cancel()
        print("COVER discarded (track changed)")
        return

    # Приоритет — API-обложка
    if y and y.get("cover"):
        _last_cover = y["cover"]
        print(f"COVER SET from API: {_last_cover[:80]!r}")
        if thumb_task and not thumb_task.done():
            thumb_task.cancel()
        return

    # Fallback — thumb (если API не дал)
    if thumb_task:
        try:
            data_url = await asyncio.wait_for(thumb_task, timeout=3.0)
            if data_url and gen == _lookup_gen:
                _last_cover = data_url
                print("COVER SET from SMTC")
                return
            print("thumb returned empty")
        except asyncio.TimeoutError:
            thumb_task.cancel()
            print("THUMB TIMEOUT 3s")
        except Exception as e:
            print("thumb err:", repr(e))

    print("COVER FAIL: no API cover, no thumb")


async def dislike_by_title_async(title, artist):
    """Фоновый дизлайк: ищет трек по названию и пишет в API. Переключение уже сделано."""
    try:
        y = await asyncio.to_thread(find_yandex_track, title, artist)
        if y and y.get("id"):
            tid = y.get("id")
            print(f"DISLIKE BG: found tid={tid}, sending API")
            try:
                res = await asyncio.to_thread(client.users_dislikes_tracks_add, [tid])
                print(f"DISLIKE BG {tid} res={res}")
            except Exception as e:
                print("DISLIKE BG api err:", repr(e))
        else:
            print(f"DISLIKE BG: no tid for {title!r} / {artist!r}")
    except Exception as e:
        print("DISLIKE BG err:", repr(e))


async def execute_like(tid, cmd):
    """Выполняет like/unlike для tid."""
    global _liked_ids
    tid_str = str(tid)
    if cmd == 'like':
        if tid_str in _liked_ids:
            try:
                res = await asyncio.to_thread(client.users_likes_tracks_remove, [tid])
                print(f"CMD unlike {tid} res={res}")
                _liked_ids.discard(tid_str)
            except Exception as e:
                print("unlike err:", repr(e))
        else:
            try:
                res = await asyncio.to_thread(client.users_likes_tracks_add, [tid])
                print(f"CMD like {tid} res={res}")
                _liked_ids.add(tid_str)
            except Exception as e:
                print("like err:", repr(e))


async def process_command(session, cmd_data):
    global _current_track_id, _pending_like, _pending_like_time
    cmd = cmd_data.get("cmd")
    print(f"PROCESS CMD: {cmd_data}")
    if not session:
        print("CMD NO SESSION:", cmd)
        return
    try:
        if cmd == "toggle":
            await session.try_toggle_play_pause_async()
            print("CMD toggle")
        elif cmd == "next":
            await session.try_skip_next_async()
            print("CMD next")
        elif cmd == "prev":
            await session.try_skip_previous_async()
            print("CMD prev")
        elif cmd == "seek":
            percent = float(cmd_data.get("percent", 0))
            timeline = session.get_timeline_properties()
            if timeline and timeline.end_time:
                dur_ms = int(timeline.end_time.total_seconds() * 1000)
                if dur_ms > 0:
                    pos_ms = int(dur_ms * percent / 100)
                    await session.try_change_playback_position_async(int(pos_ms * 10000))
                    print(f"CMD seek {percent} -> {pos_ms}")
        elif cmd == "volume":
            try:
                value = int(round(float(cmd_data.get("value", 50))))
            except Exception:
                value = 50
            value = max(0, min(100, value))
            ok = await asyncio.to_thread(set_volume, value)
            print(f"CMD volume {value} -> {ok}")
        elif cmd == "like":
            tid = _current_track_id
            if not tid:
                print(f"CMD like: tid not ready, PENDING (title={_last_title!r})")
                _pending_like = 'like'
                _pending_like_time = time.time()
                return
            print(f"CMD like: tid={tid}")
            await execute_like(tid, 'like')
        elif cmd == "dislike":
            tid = _current_track_id
            title_now = _last_title
            artist_now = _last_artist
            if tid:
                print(f"CMD dislike: tid={tid}, sending API")
                try:
                    res = await asyncio.to_thread(client.users_dislikes_tracks_add, [tid])
                    print(f"CMD dislike {tid} res={res}")
                except Exception as e:
                    print("dislike err:", repr(e))
            else:
                print(f"CMD dislike: tid not ready, will search in bg (title={title_now!r})")
                asyncio.create_task(dislike_by_title_async(title_now, artist_now))
            try:
                await session.try_skip_next_async()
                print("CMD dislike -> skip next (immediate)")
            except Exception as e:
                print("dislike skip err:", repr(e))
    except Exception as e:
        print("CMD err:", cmd, repr(e))


async def handle_client(reader, writer):
    try:
        try:
            data = await asyncio.wait_for(reader.read(4096), timeout=1.0)
        except asyncio.TimeoutError:
            data = b""
        text = data.decode("utf-8", errors="ignore")
        body = ""
        if "\r\n\r\n" in text:
            body = text.split("\r\n\r\n", 1)[1]
        try:
            payload = json.loads(body) if body else {}
        except Exception:
            payload = {}
        if payload.get("cmd"):
            if _cmd_queue is not None:
                await _cmd_queue.put(payload)
                print(f"HTTP QUEUED: {payload}")
            else:
                print("HTTP ERROR: _cmd_queue is None")
        response = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}"
        writer.write(response.encode())
        await writer.drain()
    except Exception as e:
        print("http handler err:", repr(e))
    finally:
        try:
            writer.close()
        except Exception:
            pass


async def start_http_server():
    try:
        server = await asyncio.start_server(handle_client, "127.0.0.1", CMD_PORT)
        print(f"HTTP command server on 127.0.0.1:{CMD_PORT}")
        async with server:
            await server.serve_forever()
    except Exception as e:
        print("http server err:", repr(e))


async def push_async(data):
    try:
        await asyncio.to_thread(requests.post, PUSH_URL, json={"value": data}, timeout=1)
    except Exception as e:
        print("push err:", e)


async def watch():
    global _current_track_id, _last_title, _last_artist, _last_cover, _last_cover_sent
    global _lookup_gen, _search_task, _pending_like, _pending_like_time
    manager = await MediaManager.request_async()
    last_title = ""
    last_artist = ""
    last_pos = 0
    last_pos_time = time.time()
    last_playing = False
    last_duration = 0
    last_push_time = 0.0

    await push_async({})
    print("watch() loop started")

    while True:
        try:
            session = manager.get_current_session()

            while not _cmd_queue.empty():
                try:
                    cmd_data = _cmd_queue.get_nowait()
                except Exception:
                    break
                await process_command(session, cmd_data)

            if not session:
                await push_async({})
                await asyncio.sleep(0.3)
                continue

            props = await session.try_get_media_properties_async()
            if not props or not props.title:
                await push_async({})
                await asyncio.sleep(0.3)
                continue

            title = props.title or ""
            artist = props.artist or ""
            timeline = session.get_timeline_properties()
            info = session.get_playback_info()
            try:
                playing = int(info.playback_status) == 4
            except Exception:
                playing = False

            pos_ms = td_to_ms(timeline.position)
            dur_ms = td_to_ms(timeline.end_time)
            now = time.time()

            track_changed = (title != last_title) or (artist != last_artist)

            if track_changed:
                print(f"TRACK CHANGED: title={title!r} artist={artist!r} dur={dur_ms}")
                last_pos = pos_ms
                last_pos_time = now
                last_title = title
                last_artist = artist
                last_playing = playing
                last_duration = dur_ms
                _last_title = title
                _last_artist = artist
                _last_cover = ""
                _last_cover_sent = ""
                _current_track_id = None
                last_push_time = 0.0
                _lookup_gen += 1
                gen = _lookup_gen
                if _search_task and not _search_task.done():
                    try:
                        _search_task.cancel()
                        print("previous search_task cancelled")
                    except Exception:
                        pass
                try:
                    thumb = props.thumbnail
                except Exception:
                    thumb = None
                _search_task = asyncio.create_task(search_async(title, artist, gen))
                asyncio.create_task(thumb_async(thumb, title, artist, gen, _search_task))
                asyncio.create_task(refresh_likes_async())
            else:
                if pos_ms != last_pos or playing != last_playing:
                    last_pos = pos_ms
                    last_pos_time = now
                    last_playing = playing
                if dur_ms > 0:
                    last_duration = dur_ms

            if _pending_like:
                if time.time() - _pending_like_time > PENDING_LIKE_TTL:
                    print(f"pending {_pending_like} expired ({PENDING_LIKE_TTL}s)")
                    _pending_like = None
                elif _current_track_id:
                    cmd = _pending_like
                    _pending_like = None
                    print(f"EXECUTING PENDING {cmd} for tid={_current_track_id}")
                    await execute_like(_current_track_id, cmd)

            if playing:
                cur_pos = last_pos + int((now - last_pos_time) * 1000)
            else:
                cur_pos = last_pos
            if last_duration > 0 and cur_pos > last_duration:
                cur_pos = last_duration

            if now - last_push_time >= 0.3:
                img_for_push = ""
                if _last_cover and _last_cover != _last_cover_sent:
                    img_for_push = _last_cover
                    _last_cover_sent = _last_cover

                liked = bool(_current_track_id and str(_current_track_id) in _liked_ids)
                volume = await asyncio.to_thread(get_volume_cached)

                data = {
                    "title": title,
                    "artist": artist,
                    "img": img_for_push,
                    "progress_ms": cur_pos,
                    "duration_ms": last_duration,
                    "playing": playing,
                    "liked": liked,
                    "volume": volume,
                }
                await push_async(data)
                last_push_time = now
                print(f"PUSH {title[:25]} pos={cur_pos} dur={last_duration} play={playing} img={'SENT' if img_for_push else '-'} liked={liked} vol={volume} tid={_current_track_id}")
        except Exception as e:
            print("ERR:", repr(e))
        await asyncio.sleep(0.15)


async def main():
    global _cmd_queue
    _cmd_queue = asyncio.Queue()
    print(f"_cmd_queue created, id={id(_cmd_queue)}")
    results = await asyncio.gather(
        watch(),
        start_http_server(),
        refresh_likes_loop(),
        return_exceptions=True,
    )
    print("gather returned:", results)


asyncio.run(main())