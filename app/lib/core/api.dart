import '../player/engine.dart' show CustomTransition, MixPoints;

import 'dart:typed_data';

import 'package:flutter/widgets.dart';

import '../l10n/locale.dart';
import '../l10n/l10n.dart';

import 'package:dio/dio.dart';

import 'models.dart';
import 'review.dart';
import 'podcasts.dart';

class ApiException implements Exception {
  ApiException(this.message, [this.statusCode]);
  final String message;
  final int? statusCode;

  @override
  String toString() => message;

  static ApiException from(Object e, [AppLocalizations? localizations]) {
    final l10n =
        localizations ?? lookupAppLocalizations(resolveAppLocale(WidgetsBinding.instance.platformDispatcher.locales));
    if (e is ApiException) return e;
    if (e is DioException) {
      final data = e.response?.data;
      final detail = data is Map ? data['detail'] : null;
      final msg = switch (detail) {
        String s => s,
        List l when l.isNotEmpty => (l.first as Map)['msg']?.toString() ?? l10n.errorInvalidInput,
        _ =>
          e.response == null ? l10n.errorServerUnreachable : l10n.errorHttpStatus((e.response!.statusCode).toString()),
      };
      return ApiException(msg, e.response?.statusCode);
    }
    return ApiException(e.toString());
  }
}

/// Thin typed wrapper around the server's REST API.
class ApiClient {
  ApiClient(this.baseUrl, this.token, {this.languageCode = 'en'})
    : _dio = Dio(
        BaseOptions(
          baseUrl: baseUrl,
          connectTimeout: const Duration(seconds: 10),
          receiveTimeout: const Duration(seconds: 30),
          headers: {'Accept-Language': languageCode, if (token != null) 'Authorization': 'Bearer $token'},
        ),
      );

  final String baseUrl;
  final String languageCode;
  final String? token;
  final Dio _dio;

  Map<String, String> get mediaHeaders => Map<String, String>.from(_dio.options.headers);

  Future<T> _call<T>(Future<T> Function() fn) async {
    try {
      return await fn();
    } catch (e) {
      throw ApiException.from(e, lookupAppLocalizations(Locale(languageCode)));
    }
  }

  Future<dynamic> _get(String path, [Map<String, dynamic>? query]) =>
      _call(() async => (await _dio.get(path, queryParameters: query)).data);
  Future<dynamic> _post(String path, [Object? body]) => _call(() async => (await _dio.post(path, data: body)).data);
  Future<dynamic> _patch(String path, Object body) => _call(() async => (await _dio.patch(path, data: body)).data);
  Future<dynamic> _put(String path, [Object? body]) => _call(() async => (await _dio.put(path, data: body)).data);
  Future<dynamic> _delete(String path) => _call(() async => (await _dio.delete(path)).data);

  /// Keep the server response intact for the on-device collection cache.
  Future<dynamic> offlineCollection(String kind, String id) => _get(switch (kind) {
    'album' => '/api/albums/$id',
    'playlist' => '/api/playlists/$id',
    'liked' => '/api/me/likes/tracks',
    _ => throw ArgumentError.value(kind, 'kind'),
  });

  /// Uses the authenticated client, streaming directly to disk rather than buffering audio in memory.
  Future<void> downloadMedia(
    String url,
    String Function(String? contentType) destination, {
    CancelToken? cancelToken,
    void Function(int received, int total)? onProgress,
  }) => _call(() async {
    await _dio.download(
      url,
      (Headers headers) => destination(headers.value('content-type')),
      cancelToken: cancelToken,
      onReceiveProgress: onProgress,
      options: Options(receiveTimeout: const Duration(minutes: 10)),
    );
  });

  // --- media URLs (token in query so players/images work without headers) ---

  /// `auto` lets the server pass through natively playable files and transcode the rest.
  String streamUrl(String trackId, {String format = 'auto', int? bitrate}) =>
      '$baseUrl/api/tracks/$trackId/stream?format=$format${bitrate == null ? '' : '&bitrate=$bitrate'}&token=$token';

  /// A ringtone cut (MP3 with fades); also the preview's source.
  String ringtoneUrl(String trackId, double start, int length) =>
      '$baseUrl/api/tracks/$trackId/ringtone?start=${start.toStringAsFixed(1)}&length=$length&token=$token';

  /// Where a ringtone should start (the song's fullest part), the song's length in seconds and its loudness per
  /// second (0..1, empty from older servers).
  Future<({double start, double duration, List<double> levels})> ringtoneSuggestion(String trackId, int length) async {
    final data = await _get('/api/tracks/$trackId/ringtone/suggestion', {'length': length});
    return (
      start: (data['start'] as num).toDouble(),
      duration: (data['duration'] as num).toDouble(),
      levels: [for (final level in data['levels'] as List? ?? const []) (level as num).toDouble()],
    );
  }

  String artistImageUrl(String id, {int size = 300}) => '$baseUrl/api/artists/$id/image?size=$size&token=$token';

  String coverUrl(String albumId, {int size = 300}) => '$baseUrl/api/albums/$albumId/cover?size=$size&token=$token';

  String stationStreamUrl(String id) => '$baseUrl/api/worldradio/stations/$id/stream?token=$token';

  Future<StationNowPlaying?> stationNowPlaying(String id) async {
    final data = await _get('/api/worldradio/stations/$id/now');
    return data == null ? null : StationNowPlaying.fromJson(data);
  }

  Future<List<Map<String, dynamic>>> worldRadioCountries() async => [
    for (final item in await _get('/api/worldradio/countries')) Map<String, dynamic>.from(item),
  ];

  Future<List<String>> worldRadioTags() async => List<String>.from(await _get('/api/worldradio/tags'));

  Future<List<Station>> worldRadioStations({String? country, String? tag, String? q, int offset = 0}) async => [
    for (final item in await _get('/api/worldradio/stations', {
      'country': ?country,
      'tag': ?tag,
      'q': ?q,
      'offset': offset,
    }))
      Station.fromJson(item),
  ];

  Future<List<Station>> worldRadioFavorites() async => [
    for (final item in await _get('/api/worldradio/favorites')) Station.fromJson(item),
  ];

  Future<void> addWorldRadioFavorite(String id) => _put('/api/worldradio/favorites/$id');
  Future<void> removeWorldRadioFavorite(String id) => _delete('/api/worldradio/favorites/$id');

  // --- podcasts -------------------------------------------------------------

  String episodeStreamUrl(String id) => '$baseUrl/api/podcasts/episodes/$id/stream?token=$token';

  Future<List<Podcast>> podcastSubscriptions() async => [
    for (final item in await _get('/api/podcasts/subscriptions')) Podcast.fromJson(item),
  ];
  Future<List<PodcastEpisode>> podcastContinue() async => [
    for (final item in await _get('/api/podcasts/continue')) PodcastEpisode.fromJson(item),
  ];
  Future<List<PodcastEpisode>> podcastLatest() async => [
    for (final item in await _get('/api/podcasts/latest')) PodcastEpisode.fromJson(item),
  ];
  Future<PodcastDiscover> podcastDiscover() async => PodcastDiscover.fromJson(await _get('/api/podcasts/discover'));
  Future<List<PodcastSearchResult>> podcastGenre(int id) async => [
    for (final item in await _get('/api/podcasts/genres/$id')) PodcastSearchResult.fromJson(item),
  ];
  Future<Podcast> podcast(String id, {int offset = 0, int limit = 50, bool oldestFirst = false}) async =>
      Podcast.fromJson(
        await _get('/api/podcasts/$id', {'offset': offset, 'limit': limit, if (oldestFirst) 'order': 'oldest'}),
      );

  /// Marks all episodes of a podcast as played, or all as new again.
  Future<void> markPodcastPlayed(String id, {required bool completed}) =>
      _put('/api/podcasts/$id/played', {'completed': completed});
  Future<void> setPodcastRemoveAds(String id, {required bool enabled}) =>
      _put('/api/podcasts/$id/remove-ads', {'enabled': enabled});
  Future<PodcastEpisode> podcastEpisode(String id) async =>
      PodcastEpisode.fromJson(await _get('/api/podcasts/episodes/$id'));
  Future<List<PodcastSearchResult>> podcastSearch(String query) async => [
    for (final item in await _get('/api/podcasts/search', {'q': query})) PodcastSearchResult.fromJson(item),
  ];
  Future<Podcast> openPodcast(String feedUrl) async =>
      Podcast.fromJson(await _get('/api/podcasts/preview', {'feed_url': feedUrl}));
  Future<Podcast> subscribePodcast(String feedUrl) async =>
      Podcast.fromJson(await _post('/api/podcasts/subscriptions', {'feed_url': feedUrl}));
  Future<void> unsubscribePodcast(String id) => _delete('/api/podcasts/subscriptions/$id');
  Future<void> saveEpisodeProgress(String id, double position, {required bool completed}) =>
      _put('/api/podcasts/episodes/$id/progress', {'position_seconds': position, 'completed': completed});

  // --- jam ------------------------------------------------------------------

  Future<Map<String, dynamic>> jamStart({
    required List<String> trackIds,
    required int index,
    required int positionMs,
    required bool playing,
  }) async => Map<String, dynamic>.from(
    await _post('/api/jam', {'track_ids': trackIds, 'index': index, 'position_ms': positionMs, 'playing': playing}),
  );

  Future<Map<String, dynamic>> jamCurrent() async => Map<String, dynamic>.from(await _get('/api/jam/current'));
  Future<Map<String, dynamic>> jamJoin(String code) async =>
      Map<String, dynamic>.from(await _post('/api/jam/${Uri.encodeComponent(code.trim())}/join'));
  Future<void> jamLeave() => _post('/api/jam/leave');
  Future<void> jamKick(String code, String userId) => _post('/api/jam/$code/kick/$userId');

  Uri jamSocketUri() {
    final base = Uri.parse(baseUrl);
    return base.replace(
      scheme: base.scheme == 'https' ? 'wss' : 'ws',
      path: '${base.path.replaceFirst(RegExp(r'/$'), '')}/api/jam/ws',
      queryParameters: {'token': token ?? ''},
    );
  }

  Uri devicesSocketUri(String id, String name, String kind) {
    final base = jamSocketUri();
    return base.replace(
      path: base.path.replaceFirst('/api/jam/ws', '/api/devices/ws'),
      queryParameters: {'token': token ?? '', 'device_id': id, 'name': name, 'kind': kind},
    );
  }

  // --- auth -----------------------------------------------------------------

  Future<AuthStatus> status() async => AuthStatus.fromJson(await _get('/api/auth/status'));

  Future<bool> checkInvite(String token) async => (await _get('/api/auth/invites/$token'))['valid'] as bool;

  Future<(String, User)> login(String username, String password, String device) async {
    final j = await _post('/api/auth/login', {'username': username, 'password': password, 'device_name': device});
    return (j['token'] as String, User.fromJson(j['user']));
  }

  Future<(String, User)> register(String username, String password, String device, {String? invite}) async {
    final j = await _post('/api/auth/register', {
      'username': username,
      'password': password,
      'device_name': device,
      'invite': ?invite,
    });
    return (j['token'] as String, User.fromJson(j['user']));
  }

  Future<void> logout() => _post('/api/auth/logout');

  Future<String> discordClientId() async => (await _get('/api/client-config'))['discord_client_id'] as String;

  // --- me -------------------------------------------------------------------

  Future<User> me() async => User.fromJson(await _get('/api/me'));

  Future<String> generateSubsonicPassword() async => (await _post('/api/me/subsonic-password'))['password'] as String;

  Future<void> removeSubsonicPassword() => _delete('/api/me/subsonic-password');

  Future<User> updateMe(Map<String, dynamic> patch) async => User.fromJson(await _patch('/api/me', patch));

  /// A code for setting a new password on another device without the old one (valid at least ten minutes).
  Future<({String code, int expiresIn})> passwordResetCode() async {
    final j = await _post('/api/me/reset-code', {});
    return (code: j['code'] as String, expiresIn: j['expires_in'] as int);
  }

  /// Sets a new password with a code from a signed-in device and signs this device in.
  Future<(String, User)> resetPassword(String username, String code, String password, String device) async {
    final j = await _post('/api/auth/reset-password', {
      'username': username,
      'code': code,
      'new_password': password,
      'device_name': device,
    });
    return (j['token'] as String, User.fromJson(j['user']));
  }

  Future<List<Map<String, dynamic>>> sessions() async => [
    for (final s in await _get('/api/me/sessions')) Map<String, dynamic>.from(s),
  ];

  Future<void> revokeSession(String id) => _delete('/api/me/sessions/$id');

  Future<List<Track>> likedTracks() async => [for (final t in await _get('/api/me/likes/tracks')) Track.fromJson(t)];

  Future<List<Track>> recommendations({
    required List<String> trackIds,
    List<String> excludeIds = const [],
    int limit = 20,
  }) async => [
    for (final t in await _post('/api/recommendations', {
      'track_ids': trackIds,
      'exclude_ids': excludeIds,
      'limit': limit,
    }))
      Track.fromJson(t),
  ];

  Future<void> setLiked(String trackId, bool liked) =>
      liked ? _put('/api/me/likes/tracks/$trackId') : _delete('/api/me/likes/tracks/$trackId');

  Future<void> setPlaylistSaved(String playlistId, bool saved) =>
      saved ? _put('/api/playlists/$playlistId/saved') : _delete('/api/playlists/$playlistId/saved');
  Future<void> setAlbumSaved(String albumId, bool saved) =>
      saved ? _put('/api/me/albums/$albumId') : _delete('/api/me/albums/$albumId');

  /// What was playing last (see the player's playbackSnapshot), with the queue's songs; null when nothing was.
  Future<Map<String, dynamic>?> lastPlayback() async {
    final data = await _get('/api/me/playback');
    return data == null ? null : Map<String, dynamic>.from(data as Map);
  }

  Future<void> savePlayback(Map<String, dynamic> state) => _put('/api/me/playback', state);

  Future<void> reportPlay(String trackId, double seconds, {String? context}) =>
      _post('/api/me/plays', {'track_id': trackId, 'seconds_played': seconds, 'context': context});

  // --- library --------------------------------------------------------------

  Future<Track> track(String id) async => Track.fromJson(await _get('/api/tracks/$id'));

  Future<Home> home() async => Home.fromJson(await _get('/api/home'));

  Future<Lyrics> lyrics(String trackId) async => Lyrics.fromJson(await _get('/api/tracks/$trackId/lyrics'));

  Future<List<Album>> albums({String sort = 'recent', bool saved = false, int offset = 0, int limit = 200}) async {
    final j = await _get('/api/albums', {'sort': sort, 'saved': saved, 'offset': offset, 'limit': limit});
    return [for (final a in j['items']) Album.fromJson(a)];
  }

  Future<AlbumDetail> album(String id) async => AlbumDetail.fromJson(await _get('/api/albums/$id'));

  Future<List<Artist>> artists({int offset = 0, int limit = 500}) async {
    final j = await _get('/api/artists', {'offset': offset, 'limit': limit});
    return [for (final a in j['items']) Artist.fromJson(a)];
  }

  Future<ArtistDetail> artist(String id) async => ArtistDetail.fromJson(await _get('/api/artists/$id'));

  Future<SearchResult> search(String q) async => SearchResult.fromJson(await _get('/api/search', {'q': q}));
  Future<List<SearchHistoryItem>> searchHistory() async => [
    for (final item in await _get('/api/search/history') as List) SearchHistoryItem.fromJson(item),
  ];
  Future<void> addSearchHistory(String kind, String id) => _put('/api/search/history', {'kind': kind, 'id': id});
  Future<void> removeSearchHistory(String kind, String id) => _delete('/api/search/history/$kind/$id');
  Future<void> clearSearchHistory() => _delete('/api/search/history');

  // --- playlists ------------------------------------------------------------

  Future<List<Playlist>> playlists() async => [for (final p in await _get('/api/playlists')) Playlist.fromJson(p)];

  Future<PlaylistDetail> playlist(String id) async => PlaylistDetail.fromJson(await _get('/api/playlists/$id'));

  Future<Playlist> createPlaylist(String name, {String? description, bool collaborative = false}) async =>
      Playlist.fromJson(
        await _post('/api/playlists', {'name': name, 'description': description, 'collaborative': collaborative}),
      );

  Future<void> updatePlaylist(String id, Map<String, dynamic> patch) => _patch('/api/playlists/$id', patch);

  Future<void> deletePlaylist(String id) => _delete('/api/playlists/$id');

  /// Playlists without their own cover: the server renders their album covers as one mosaic (Android Auto).
  String playlistMosaicUrl(String id, List<String> albumIds, {int size = 600}) =>
      '$baseUrl/api/playlists/$id/cover?size=$size&token=$token&v=${Object.hashAll(albumIds).toUnsigned(32)}';
  String likedCoverUrl({int size = 600}) => '$baseUrl/api/me/likes/cover?size=$size&token=$token';
  String playlistCoverUrl(String id, String key, {int size = 300}) =>
      '$baseUrl/api/playlists/$id/cover?size=$size&v=$key&token=$token';

  Future<void> uploadPlaylistCover(String id, List<int> bytes, String filename) =>
      _put('/api/playlists/$id/cover', FormData.fromMap({'file': MultipartFile.fromBytes(bytes, filename: filename)}));

  Future<void> deletePlaylistCover(String id) => _delete('/api/playlists/$id/cover');

  Future<void> setPlaylistShares(String id, List<String> userIds) =>
      _put('/api/playlists/$id/shares', {'user_ids': userIds});

  /// Other (active) users of this server, e.g. to share a playlist with.
  Future<List<NamedRef>> otherUsers() async => [for (final u in await _get('/api/users')) NamedRef.fromJson(u)];

  /// The yearly review of [year] (this year without one).
  Future<Wrapped> wrapped([int? year]) async => Wrapped.fromJson(await _get('/api/me/wrapped', {'year': ?year}));

  /// The year's most played songs as a playlist of the user's; returns its id.
  Future<String> saveWrappedPlaylist(int year, {required String name, String? description}) async =>
      (await _put('/api/me/wrapped/$year/playlist', {'name': name, 'description': description}))['id'] as String;

  Future<List<Blend>> blends() async => [for (final b in await _get('/api/blends')) Blend.fromJson(b)];

  Future<Blend> createBlend(String userId) async => Blend.fromJson(await _post('/api/blends', {'user_id': userId}));

  Future<void> leaveBlend(String id) => _delete('/api/blends/$id');

  Future<Credits> credits(String trackId) async => Credits.fromJson(await _get('/api/tracks/$trackId/credits'));

  /// Catalog id of a library album (to download its missing songs).
  Future<String> albumCatalogId(String albumId) async =>
      (await _get('/api/library/albums/$albumId/catalog'))['catalog_id'] as String;

  /// Catalog songs of a library album that are not in the library: (catalog album id, songs).
  Future<(String, List<CatalogTrack>)> albumMissing(String albumId) async {
    final j = await _get('/api/library/albums/$albumId/missing');
    return (j['catalog_id'] as String, [for (final t in j['tracks']) CatalogTrack.fromJson(t)]);
  }

  /// Builds (or reuses) a radio for a library song or album: (radio playlist, number of requested downloads).
  Future<(Playlist, int)> startRadio(String seedType, String id) async {
    final j = await _post('/api/radio', {'seed_type': seedType, 'id': id});
    return (Playlist.fromJson(j['playlist']), j['requested'] as int);
  }

  /// Radio: turns it into a normal playlist. Mix: creates a dated normal copy. Returns the normal playlist.
  Future<Playlist> keepPlaylist(String playlistId) async =>
      Playlist.fromJson(await _post('/api/playlists/$playlistId/keep'));

  /// Generated playlists of the current user: (made for you, genre mixes, Discover Weekly, decade mixes, charts).
  Future<(List<Playlist>, List<Playlist>, Playlist?, List<Playlist>, List<Playlist>)> mixes() async {
    final j = await _get('/api/mixes');
    return (
      [for (final p in j['made_for_you']) Playlist.fromJson(p)],
      [for (final p in j['genres']) Playlist.fromJson(p)],
      j['discover'] == null ? null : Playlist.fromJson(j['discover']),
      [for (final p in j['decades'] ?? const []) Playlist.fromJson(p)],
      [for (final p in j['charts'] ?? const []) Playlist.fromJson(p)],
    );
  }

  Future<void> deleteLibraryTrack(String id) => _delete('/api/admin/library/tracks/$id');

  Future<void> deleteLibraryAlbum(String id) => _delete('/api/admin/library/albums/$id');

  Future<void> addToPlaylist(String id, List<String> trackIds) =>
      _post('/api/playlists/$id/tracks', {'track_ids': trackIds});

  Future<void> removeFromPlaylist(String id, String entryId) => _delete('/api/playlists/$id/entries/$entryId');

  Future<void> moveInPlaylist(String id, String entryId, String? beforeEntryId) =>
      _post('/api/playlists/$id/move', {'entry_id': entryId, 'before_entry_id': beforeEntryId});

  /// Every entry of the playlist in a new order.
  Future<void> setPlaylistOrder(String id, List<String> entryIds) =>
      _put('/api/playlists/$id/order', {'entry_ids': entryIds});

  /// Orders the playlist like a DJ set; [arc] is peak, rise, down or flow.
  Future<void> djSetOrder(String id, String arc) => _post('/api/playlists/$id/set-order', {'arc': arc});

  /// Starts rendering the playlist as one MP3 mix (or finds it ready): state idle|running|done|failed and progress.
  Future<({String state, double progress})> renderMix(String id) async =>
      _renderState(await _post('/api/playlists/$id/render'));

  Future<({String state, double progress})> renderMixStatus(String id) async =>
      _renderState(await _get('/api/playlists/$id/render'));

  ({String state, double progress}) _renderState(dynamic j) =>
      (state: j['state'] as String, progress: (j['progress'] as num).toDouble());

  String renderedMixUrl(String id) => '$baseUrl/api/playlists/$id/render/file';

  /// The song's start without its voice (desktop vocal swap): state ready|pending|unavailable and its seconds.
  Future<({String state, double seconds})> prepareStem(String trackId) async {
    final j = await _post('/api/tracks/$trackId/stems');
    return (state: j['state'] as String, seconds: (j['seconds'] as num).toDouble());
  }

  String stemUrl(String trackId) => '$baseUrl/api/tracks/$trackId/stems/intro?token=$token';

  /// The whole song without its voice for karaoke: ready | pending | failed | unavailable (off on the server).
  Future<String> prepareKaraoke(String trackId) async =>
      (await _post('/api/tracks/$trackId/karaoke'))['state'] as String;

  String karaokeUrl(String trackId) => '$baseUrl/api/tracks/$trackId/karaoke?token=$token';

  // --- catalog & requests ---------------------------------------------------

  Future<CatalogSearch> catalogSearch(String q, {int limit = 10}) async =>
      CatalogSearch.fromJson(await _get('/api/catalog/search', {'q': q, 'limit': limit}));

  /// Public playlists of Deezer, Apple Music and Spotify.
  Future<List<CatalogPlaylist>> catalogPlaylists(String q) async => [
    for (final p in await _get('/api/catalog/playlists', {'q': q}))
      CatalogPlaylist.fromJson(Map<String, dynamic>.from(p)),
  ];

  Future<CatalogPlaylistDetail> catalogPlaylist(String link) async =>
      CatalogPlaylistDetail.fromJson(Map<String, dynamic>.from(await _get('/api/catalog/playlist', {'link': link})));

  Future<CatalogSearch> editorSearch(String q, {required String types}) async =>
      CatalogSearch.fromJson(await _get('/api/admin/library/search', {'q': q, 'types': types, 'limit': 25}));

  Future<CatalogArtistDetail> catalogArtist(String id) async =>
      CatalogArtistDetail.fromJson(await _get('/api/catalog/artists/$id'));

  Future<CatalogAlbumDetail> catalogAlbum(String id) async =>
      CatalogAlbumDetail.fromJson(await _get('/api/catalog/albums/$id'));

  /// [catalogId] is the catalog (Deezer) id of the track or album.
  Future<DownloadRequest> createRequest(String kind, String catalogId) async =>
      DownloadRequest.fromJson(await _post('/api/requests', {'kind': kind, 'id': catalogId}));

  Future<DownloadRequest> redownload(String trackId, {String? youtubeUrl}) async =>
      DownloadRequest.fromJson(await _post('/api/tracks/$trackId/redownload', {'youtube_url': youtubeUrl}));

  /// The newest [limit] requests (fetched in pages of up to 200) and how many there are in total.
  Future<({List<DownloadRequest> items, int total})> requests({
    String scope = 'mine',
    String state = 'all',
    int limit = 100,
  }) async {
    final items = <DownloadRequest>[];
    var total = 0;
    do {
      final page = (limit - items.length).clamp(1, 200);
      final j = await _get('/api/requests', {'scope': scope, 'state': state, 'limit': page, 'offset': items.length});
      total = j['total'] as int;
      final batch = [for (final r in j['items']) DownloadRequest.fromJson(r)];
      items.addAll(batch);
      if (batch.length < page) break;
    } while (items.length < limit && items.length < total);
    return (items: items, total: total);
  }

  Future<DownloadRequest> request(String id) async => DownloadRequest.fromJson(await _get('/api/requests/$id'));

  Future<DownloadSummary> downloadSummary() async => DownloadSummary.fromJson(await _get('/api/requests/summary'));

  /// Retries every failed song of the admin (scope `mine`) or of everyone (`all`).
  Future<({int requests, int songs})> retryAllFailed(String scope) async {
    final j = await _post('/api/requests/retry-failed?scope=$scope');
    return (requests: j['requests'] as int, songs: j['songs'] as int);
  }

  /// [action] is one of approve, cancel, retry.
  Future<void> requestAction(String id, String action) => _post('/api/requests/$id/$action');

  /// Retries a failed song with a YouTube/SoundCloud link instead of searching.
  Future<void> setItemSource(String requestId, String itemId, String url) =>
      _post('/api/requests/$requestId/items/$itemId/source', {'url': url});

  Future<void> rejectRequest(String id, {String? note}) => _post('/api/requests/$id/reject', {'note': note});

  Future<void> deleteRequest(String id) => _delete('/api/requests/$id');

  // --- admin ----------------------------------------------------------------

  Future<Map<String, dynamic>> adminConfig() async => Map<String, dynamic>.from(await _get('/api/admin/config'));

  Future<Map<String, dynamic>> patchAdminConfig(Map<String, dynamic> patch) async =>
      Map<String, dynamic>.from(await _patch('/api/admin/config', patch));

  Future<List<User>> users() async => [for (final u in await _get('/api/admin/users')) User.fromJson(u)];

  Future<User> updateUser(String id, Map<String, dynamic> patch) async =>
      User.fromJson(await _patch('/api/admin/users/$id', patch));

  Future<void> deleteUser(String id) => _delete('/api/admin/users/$id');

  Future<List<Invite>> invites() async => [for (final i in await _get('/api/admin/invites')) Invite.fromJson(i)];

  Future<Invite> createInvite({String? note, String role = 'user', int? expiresInHours = 72}) async => Invite.fromJson(
    await _post('/api/admin/invites', {'note': note, 'role': role, 'expires_in_hours': expiresInHours}),
  );

  Future<void> deleteInvite(String id) => _delete('/api/admin/invites/$id');

  Future<LibraryStats> libraryStats() async => LibraryStats.fromJson(await _get('/api/admin/library/stats'));

  Future<List<DuplicateGroup>> duplicates() async => [
    for (final group in await _get('/api/admin/library/duplicates')) DuplicateGroup.fromJson(group),
  ];

  Future<DuplicateMergeResult> mergeDuplicates(List<String> keepIds, {String? kind}) async =>
      DuplicateMergeResult.fromJson(
        await _post('/api/admin/library/duplicates/merge', {'keep_ids': keepIds, 'kind': ?kind}),
      );

  Future<Job> startScan({bool full = false}) async => Job.fromJson(
    await _call(() async => (await _dio.post('/api/admin/library/scan', queryParameters: {'full': full})).data),
  );

  Future<ImportInfo> importInfo() async => ImportInfo.fromJson(await _get('/api/admin/imports/info'));

  Future<List<ImportBatch>> importBatches() async => [
    for (final b in await _get('/api/admin/imports')) ImportBatch.fromJson(b),
  ];

  /// [kind] is `import` (import folder) or `cleanup` (library in place).
  Future<ImportBatch> startImport(String kind) async =>
      ImportBatch.fromJson(await _post('/api/admin/imports', {'kind': kind}));

  Future<void> cancelImport(String id) => _post('/api/admin/imports/$id/cancel');

  Future<List<ImportFile>> importFiles(String batchId, {String? status, int limit = 200}) async {
    final j = await _get('/api/admin/imports/$batchId/files', {'status': ?status, 'limit': limit});
    return [for (final f in j['items']) ImportFile.fromJson(f)];
  }

  Future<Map<String, dynamic>> torrentStatus() async =>
      Map<String, dynamic>.from(await _get('/api/admin/torrents/status'));

  /// Asks a service whether the saved key works: acoustid, discogs, lastfm, fanarttv, spotify or discord.
  Future<Map<String, dynamic>> checkKey(String service) async =>
      Map<String, dynamic>.from(await _get('/api/admin/keys/$service/check'));

  Future<void> runQualityUpgrades() => _post('/api/admin/upgrades/run');

  Future<Map<String, dynamic>> youtubeCookies() async =>
      Map<String, dynamic>.from(await _get('/api/admin/youtube-cookies'));

  Future<Map<String, dynamic>> uploadYoutubeCookies(List<int> bytes) async => Map<String, dynamic>.from(
    await _put(
      '/api/admin/youtube-cookies',
      FormData.fromMap({'file': MultipartFile.fromBytes(bytes, filename: 'cookies.txt')}),
    ),
  );

  Future<Map<String, dynamic>> deleteYoutubeCookies() async =>
      Map<String, dynamic>.from(await _delete('/api/admin/youtube-cookies'));

  // --- Ebooks (/api/books) ------------------------------------------------

  /// AutoMix analysis per track id (null where a song cannot be analyzed).
  Future<Map<String, MixPoints?>> mixPoints(List<String> ids) async {
    final j = await _get('/api/mixpoints', {'ids': ids.join(',')}) as Map<String, dynamic>;
    return {for (final e in j.entries) e.key: e.value == null ? null : MixPoints.fromJson(e.value)};
  }

  /// Transitions made in the transition editor for a playlist, by "fromId>toId".
  Future<Map<String, CustomTransition>> transitions(String playlistId) async => {
    for (final t in await _get('/api/playlists/$playlistId/transitions'))
      '${t['from_track_id']}>${t['to_track_id']}': ?CustomTransition.fromJson(Map<String, dynamic>.from(t)),
  };

  Future<void> saveTransition(String playlistId, String fromId, String toId, CustomTransition transition) => _put(
    '/api/playlists/$playlistId/transitions',
    {'from_track_id': fromId, 'to_track_id': toId, ...transition.toJson()},
  );

  Future<void> resetTransition(String playlistId, String fromId, String toId) =>
      _delete('/api/playlists/$playlistId/transitions?from_track_id=$fromId&to_track_id=$toId');

  Future<({int total, int analyzed, int failed})> mixAnalysisStatus() async {
    final j = await _get('/api/mixpoints/status');
    return (total: j['total'] as int, analyzed: j['analyzed'] as int, failed: j['failed'] as int);
  }

  /// The optional Japanese dictionary for lyrics: enabled, state ('off', 'installing', 'ready', 'failed'), message.
  Future<Map<String, dynamic>> japaneseDictionaryStatus() async =>
      Map<String, dynamic>.from(await _get('/api/admin/lyrics/japanese') as Map);

  /// The optional song analysis (vocal detection): state ('off', 'installing', 'ready', 'failed'), message and counts.
  Future<Map<String, dynamic>> vocalAnalysisStatus() async =>
      Map<String, dynamic>.from((await _get('/api/mixpoints/status'))['vocals'] as Map);

  Future<({int total, int synced, int plainOnly, int instrumental, int none, int missing})> lyricsStatus() async {
    final j = await _get('/api/admin/lyrics/status');
    return (
      total: j['total'] as int,
      synced: j['synced'] as int,
      plainOnly: j['plain_only'] as int,
      instrumental: j['instrumental'] as int,
      none: j['none'] as int,
      missing: j['missing'] as int,
    );
  }

  Future<Map<String, ({String? key, double? bpm})?>> mixKeys(List<String> ids) async {
    final result = <String, ({String? key, double? bpm})?>{};
    for (var offset = 0; offset < ids.length; offset += 500) {
      final chunk = ids.skip(offset).take(500);
      final j = await _get('/api/mixpoints/keys', {'ids': chunk.join(',')}) as Map<String, dynamic>;
      for (final entry in j.entries) {
        final value = entry.value;
        result[entry.key] = value == null
            ? null
            : (key: value['key'] as String?, bpm: (value['bpm'] as num?)?.toDouble());
      }
    }
    return result;
  }

  /// The visualizer's spectrum of a song (binary, see `player/spectrum.dart`); null when it cannot be analyzed.
  Future<Uint8List?> spectrum(String trackId) => _call(() async {
    final response = await _dio.get<List<int>>(
      '/api/tracks/$trackId/spectrum',
      options: Options(responseType: ResponseType.bytes, validateStatus: (status) => status == 200 || status == 404),
    );
    return response.statusCode == 200 && response.data != null ? Uint8List.fromList(response.data!) : null;
  });

  Future<dynamic> booksGet(String path, [Map<String, dynamic>? query]) => _get('/api/books$path', query);
  Future<dynamic> booksPost(String path, [Object? body]) => _post('/api/books$path', body);
  Future<dynamic> booksPatch(String path, Object body) => _patch('/api/books$path', body);
  Future<dynamic> booksDelete(String path) => _delete('/api/books$path');
  Future<Map<String, dynamic>> booksAdminStatus() async =>
      Map<String, dynamic>.from(await _get('/api/admin/books/status'));

  Future<List<dynamic>> booksUpload(List<({String name, List<int> bytes})> files) async => await _call(
    () async => (await _dio.post(
      '/api/books/import/upload',
      data: FormData.fromMap({
        'files': [for (final f in files) MultipartFile.fromBytes(f.bytes, filename: f.name)],
      }),
      options: Options(sendTimeout: const Duration(minutes: 10), receiveTimeout: const Duration(minutes: 10)),
    )).data,
  );

  /// Where the user is in a book, also with another device or KOReader.
  Future<Map<String, dynamic>> bookProgress(String id) async =>
      Map<String, dynamic>.from(await booksGet('/library/$id/progress'));
  Future<void> saveBookProgress(String id, Map<String, dynamic> place) =>
      _put('/api/books/library/$id/progress', place);

  Future<Uint8List> bookBytes(String id, {void Function(int received, int total)? onProgress}) => _call(
    () async => Uint8List.fromList(
      (await _dio.get<List<int>>(
        '/api/books/library/$id/file',
        options: Options(responseType: ResponseType.bytes, receiveTimeout: const Duration(minutes: 10)),
        onReceiveProgress: onProgress,
      )).data!,
    ),
  );

  /// File and cover URLs carry the token so browsers and image widgets can load them.
  String bookFileUrl(String id) => '$baseUrl/api/books/library/$id/file?token=$token';
  String bookCoverUrl(String id) => '$baseUrl/api/books/library/$id/cover?token=$token';

  // --- Audiobookshelf (proxied by the server, see /api/abs) ---------------

  Future<Map<String, dynamic>> absStatus() async => Map<String, dynamic>.from(await _get('/api/abs/status'));

  Future<void> absLogin(String username, String password) =>
      _post('/api/abs/login', {'username': username, 'password': password});

  Future<Map<String, dynamic>> absAdminStatus() async => Map<String, dynamic>.from(await _get('/api/admin/abs/status'));

  Future<void> absLogout() => _delete('/api/abs/login');

  /// Raw Audiobookshelf API call; [path] is relative to ABS's `/api/`, e.g. `libraries`.
  Future<dynamic> absGet(String path, [Map<String, dynamic>? query]) => _get('/api/abs/api/$path', query);

  Future<dynamic> absPost(String path, [Object? body]) => _post('/api/abs/api/$path', body);

  Future<dynamic> absPatch(String path, Object body) => _patch('/api/abs/api/$path', body);

  /// URL for media (covers, audio files) with the token in the query string.
  String absUrl(String path, [Map<String, String> query = const {}]) {
    final q = {...query, 'token': ?token};
    return '$baseUrl/api/abs/api/$path?${Uri(queryParameters: q).query}';
  }

  // --- app updates (Android) ------------------------------------------------

  /// Latest APK uploaded to the server, or null if there is none.
  Future<({String versionName, int versionCode})?> androidRelease() async {
    try {
      final j = await _get('/api/app/android');
      return (versionName: j['version_name'] as String, versionCode: j['version_code'] as int);
    } on ApiException catch (e) {
      if (e.statusCode == 404) return null;
      rethrow;
    }
  }

  String get androidApkUrl => '$baseUrl/api/app/android/apk?token=$token';

  // --- Spotify import ----------------------------------------------------------

  Future<Map<String, dynamic>> spotifyStatus() async => Map<String, dynamic>.from(await _get('/api/spotify/status'));

  Future<String> spotifyLoginUrl() async => (await _get('/api/spotify/login'))['url'] as String;

  Future<void> spotifyDisconnect() => _delete('/api/spotify/login');

  Future<Map<String, dynamic>> spotifyPlaylists() async =>
      Map<String, dynamic>.from(await _get('/api/spotify/playlists'));

  Future<Map<String, dynamic>> startSpotifyImport({
    required bool liked,
    required List<String> playlistIds,
    required bool downloadMissing,
    List<String> links = const [],
  }) async => Map<String, dynamic>.from(
    await _post('/api/spotify/imports', {
      'liked': liked,
      'playlist_ids': playlistIds,
      'links': links,
      'download_missing': downloadMissing,
    }),
  );

  Future<List<Map<String, dynamic>>> spotifyImports() async => [
    for (final i in await _get('/api/spotify/imports')) Map<String, dynamic>.from(i),
  ];

  /// Spotify link of a playlist (export / two-way sync); null when not linked.
  Future<Map<String, dynamic>?> spotifySync(String playlistId) async {
    final j = await _get('/api/playlists/$playlistId/spotify');
    return j == null ? null : Map<String, dynamic>.from(j);
  }

  /// [spotifyPlaylistId] null creates a new Spotify playlist.
  Future<void> linkSpotify(String playlistId, {String? spotifyPlaylistId, required bool twoWay}) =>
      _post('/api/playlists/$playlistId/spotify', {'spotify_playlist_id': spotifyPlaylistId, 'two_way': twoWay});

  Future<void> updateSpotifySync(String playlistId, {required bool twoWay}) =>
      _patch('/api/playlists/$playlistId/spotify', {'two_way': twoWay});

  Future<void> runSpotifySync(String playlistId) => _post('/api/playlists/$playlistId/spotify/sync');

  Future<void> unlinkSpotify(String playlistId) => _delete('/api/playlists/$playlistId/spotify');

  Future<Map<String, dynamic>> spotifyImport(String id) async =>
      Map<String, dynamic>.from(await _get('/api/spotify/imports/$id'));

  // --- metadata editor (admin) -----------------------------------------------

  Future<TrackFile> trackFile(String trackId) async =>
      TrackFile.fromJson(await _get('/api/admin/library/tracks/$trackId/file'));

  Future<List<FingerprintMatch>> trackFingerprint(String trackId) async => [
    for (final m in await _get('/api/admin/library/tracks/$trackId/fingerprint')) FingerprintMatch.fromJson(m),
  ];

  /// [body] is one of `{source: deezer, deezer_id}`, `{source: musicbrainz, recording_id, release_id?}`,
  /// `{source: manual, meta: {...}}`.
  Future<Track> matchTrack(String trackId, Map<String, dynamic> body) async =>
      Track.fromJson(await _post('/api/admin/library/tracks/$trackId/match', body));

  Future<AlbumMatchResult> matchAlbum(String albumId, String source, String id) async =>
      AlbumMatchResult.fromJson(await _post('/api/admin/library/albums/$albumId/match', {'source': source, 'id': id}));

  Future<List<CoverOption>> coverOptions(String albumId) async => [
    for (final o in await _get('/api/admin/library/albums/$albumId/cover-options')) CoverOption.fromJson(o),
  ];

  Future<void> setCoverFromUrl(String albumId, String url) =>
      _post('/api/admin/library/albums/$albumId/cover', {'url': url});

  Future<void> uploadCover(String albumId, List<int> bytes, String filename) => _post(
    '/api/admin/library/albums/$albumId/cover',
    FormData.fromMap({'file': MultipartFile.fromBytes(bytes, filename: filename)}),
  );

  Future<(List<ReviewTrack>, int)> review({String kind = 'unidentified', int offset = 0, int limit = 50}) async {
    final j = await _get('/api/editor/review', {'kind': kind, 'offset': offset, 'limit': limit});
    return ([for (final t in j['items']) ReviewTrack.fromJson(t)], j['total'] as int);
  }

  Future<void> markTrackReviewed(String id) => _post('/api/editor/tracks/$id/reviewed');

  Future<Job> fillGenres() async => Job.fromJson(await _post('/api/admin/genres/fill'));

  Future<Job?> genreFillStatus() async {
    final j = await _get('/api/admin/genres/fill');
    return j == null ? null : Job.fromJson(j);
  }

  Future<List<Job>> jobs() async => [for (final j in await _get('/api/admin/jobs')) Job.fromJson(j)];
}
