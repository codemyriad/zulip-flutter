import 'dart:async';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';

import '../api/core.dart';
import '../model/avatar_url.dart';
import '../model/binding.dart';
import '../model/database.dart';
import '../model/image_disk_cache.dart';

/// How a [RealmImageProvider] uses the [ImageDiskCache].
enum ImageDiskCachePolicy {
  /// Use a cached copy if there is one; else fetch, and store the result.
  ///
  /// Appropriate for URLs whose content never changes.
  cacheFirst,

  /// Fetch, and store the result;
  /// use a cached copy only if the fetch fails.
  ///
  /// Appropriate for URLs whose content might change.
  networkFirst,
  ;

  /// The policy to use for [url], an image URL on [realmUrl] or elsewhere.
  ///
  /// Uses [cacheFirst] for URLs known to point to content
  /// that never changes:
  ///  * any URL, if [contentImmutable] is true;
  ///  * URLs with a `version` query parameter,
  ///    if on the realm or if [versionTracksContent] is true;
  ///  * on-realm `/user_uploads/` URLs, for uploaded files and their thumbnails,
  ///    whose paths include a random component chosen at upload.
  ///
  /// Otherwise uses [networkFirst].
  /// That includes the `/avatar/{user_id}` fallback avatar URL,
  /// realm emoji, and by default all images from outside the realm.
  ///
  /// Pass true for [contentImmutable] when [url] came from the server
  /// as an image whose URL the server changes whenever the image changes,
  /// wherever the image is hosted:
  /// an avatar the server stores (see [UploadedAvatarUrl.contentImmutable]).
  /// The server may keep those in S3-style storage, off the realm.
  ///
  /// Pass true for [versionTracksContent] when [url] came from the server
  /// as an image whose `version` query parameter, if any,
  /// the server bumps whenever the image changes,
  /// wherever the image is hosted:
  /// the realm icon, or an avatar URL other than Gravatar's
  /// (see [UploadedAvatarUrl.versionTracksContent]).
  /// Don't pass true for a Gravatar URL (see [GravatarUrl]):
  /// it has a `version`, but the user can change the image on Gravatar
  /// without the server bumping it.
  /// The parameter has no effect on a URL without a `version`.
  ///
  /// Off-realm URLs are network-first by default
  /// because a `version` there need not say anything about the content,
  /// as on Gravatar URLs, or on an external image linked from a message.
  static ImageDiskCachePolicy forUrl(Uri url, {
    required Uri realmUrl,
    bool contentImmutable = false,
    bool versionTracksContent = false,
  }) {
    final origin = tryGetOrigin(url);
    if (origin == null) return networkFirst;
    if (contentImmutable) return cacheFirst;
    final hasVersion = _hasQueryParameter(url, 'version');
    if (versionTracksContent && hasVersion) return cacheFirst;
    if (origin != realmUrl.origin) return networkFirst;
    if (hasVersion) return cacheFirst;
    if (url.path.startsWith('/user_uploads/')) return cacheFirst;
    return networkFirst;
  }

  /// Whether [url]'s query has a parameter named [name].
  ///
  /// Unlike [Uri.queryParameters], this doesn't decode the query,
  /// which would throw on an invalid percent-escape like `%ff`.
  /// A parameter whose name is percent-encoded is not recognized,
  /// which errs toward [networkFirst].
  static bool _hasQueryParameter(Uri url, String name) {
    return url.query.split('&')
      .any((param) => param == name || param.startsWith('$name='));
  }
}

/// Like [NetworkImage], but keeps fetched images in [ZulipBinding.imageDiskCache]
/// so that they can be shown later without a network connection.
///
/// The cache is consulted according to [policy].
/// Any failure of the cache is ignored,
/// so that loading then behaves as if the image were not cached.
///
/// In debug builds, HTTP requests go through
/// [debugNetworkImageHttpClientProvider] if set, as with [NetworkImage].
@immutable
class RealmImageProvider extends ImageProvider<RealmImageProvider> {
  const RealmImageProvider(this.url, {
    required this.accountId,
    required this.headers,
    required this.policy,
    this.hasConnectivity,
    this.scale = 1.0,
  });

  /// A [RealmImageProvider] configured for [account],
  /// including [authHeader] only when [url] is on [account]'s realm.
  factory RealmImageProvider.forAccount(
    Uri url, {
    required Account account,
    bool contentImmutable = false,
    bool versionTracksContent = false,
    bool Function()? hasConnectivity,
    double scale = 1.0,
  }) {
    return RealmImageProvider(
      url,
      accountId: account.id,
      headers: {
        if (tryGetOrigin(url) == account.realmUrl.origin) ...authHeader(
          email: account.email, apiKey: account.apiKey,
        ),
        ...userAgentHeader(),
      },
      policy: ImageDiskCachePolicy.forUrl(url, realmUrl: account.realmUrl,
        contentImmutable: contentImmutable,
        versionTracksContent: versionTracksContent),
      hasConnectivity: hasConnectivity,
      scale: scale,
    );
  }

  final Uri url;

  /// The account whose cache entries this image uses.
  ///
  /// This also distinguishes images in Flutter's in-memory [ImageCache],
  /// because [headers] may include that account's credentials.
  final int accountId;

  /// HTTP headers to send with the request for [url].
  ///
  /// These are not part of the [ImageCache] key; see [accountId].
  final Map<String, String> headers;

  /// How this image uses the disk cache.
  ///
  /// This is not part of the [ImageCache] key:
  /// two providers for the same URL and account share an in-memory image
  /// even if their policies differ.
  /// That's harmless because a policy only affects
  /// whether a stored copy of the same URL may be shown,
  /// and [ImageDiskCachePolicy.cacheFirst] is chosen only for a URL
  /// whose content never changes, wherever it is shown.
  final ImageDiskCachePolicy policy;

  /// Optional connectivity check; when provided and returning `false`,
  /// [ImageDiskCachePolicy.networkFirst] serves a cached copy immediately
  /// without waiting for a network request to fail.
  ///
  /// Not part of the [ImageCache] key (`==` / [hashCode]).
  final bool Function()? hasConnectivity;

  final double scale;

  @override
  Future<RealmImageProvider> obtainKey(ImageConfiguration configuration) {
    return SynchronousFuture<RealmImageProvider>(this);
  }

  @override
  ImageStreamCompleter loadImage(RealmImageProvider key, ImageDecoderCallback decode) {
    final chunkEvents = StreamController<ImageChunkEvent>();
    return MultiFrameImageStreamCompleter(
      codec: _loadAsync(key, chunkEvents, decode),
      chunkEvents: chunkEvents.stream,
      scale: key.scale,
      debugLabel: key.url.toString(),
      informationCollector: () => <DiagnosticsNode>[
        DiagnosticsProperty<ImageProvider>('Image provider', this),
        DiagnosticsProperty<RealmImageProvider>('Image key', key),
      ],
    );
  }

  Future<ui.Codec> _loadAsync(
    RealmImageProvider key,
    StreamController<ImageChunkEvent> chunkEvents,
    ImageDecoderCallback decode,
  ) async {
    try {
      assert(key == this);

      if (policy == ImageDiskCachePolicy.cacheFirst) {
        final codec = await _tryDecodeFromCache(decode);
        if (codec != null) return codec;
      } else if (hasConnectivity != null && !hasConnectivity!()) {
        final cached = await _tryDecodeFromCache(decode);
        if (cached != null) {
          // Don't keep an unvalidated fallback in the in-memory cache
          // once nothing is displaying it, so a later mount can revalidate.
          scheduleMicrotask(() {
            PaintingBinding.instance.imageCache.evict(key, includeLive: false);
          });
          return cached;
        }
      }

      final Uint8List bytes;
      final ui.Codec codec;
      try {
        bytes = await _fetch(chunkEvents);
        // A response that doesn't decode, like a captive portal's login page,
        // is a failure to get the image like any other.
        codec = await decode(await ui.ImmutableBuffer.fromUint8List(bytes));
      } catch (e) {
        if (e case NetworkImageLoadException(statusCode:
            HttpStatus.unauthorized || HttpStatus.forbidden || HttpStatus.notFound || HttpStatus.gone)) {
          // The server explicitly rejected this image. Discard its saved copy
          // so a later offline request also observes that result.
          await _tryRemove();
          rethrow;
        }
        if (policy == ImageDiskCachePolicy.networkFirst) {
          final cached = await _tryDecodeFromCache(decode);
          if (cached != null) {
            // Don't keep an unvalidated fallback in the in-memory cache
            // once nothing is displaying it, so a later mount can revalidate.
            scheduleMicrotask(() {
              PaintingBinding.instance.imageCache.evict(key, includeLive: false);
            });
            return cached;
          }
        }
        rethrow;
      }

      // Store only what decoded, so the cache holds no non-images.
      unawaited(_tryStore(bytes));
      return codec;
    } catch (e) {
      // As in [NetworkImage]: the image cache may not have had a chance
      // to track the key yet, so give it one before evicting.
      // This way a later attempt to show the image will try again.
      scheduleMicrotask(() {
        PaintingBinding.instance.imageCache.evict(key);
      });
      rethrow;
    } finally {
      unawaited(chunkEvents.close());
    }
  }

  ImageDiskCache get _diskCache => ZulipBinding.instance.imageDiskCache;

  /// The image decoded from the disk cache,
  /// or null if not cached or on any failure.
  Future<ui.Codec?> _tryDecodeFromCache(ImageDecoderCallback decode) async {
    final Uint8List? bytes;
    try {
      bytes = await _diskCache.get(accountId, url);
    } catch (e) {
      return null; // TODO(log)
    }
    if (bytes == null || bytes.isEmpty) return null;
    try {
      return await decode(await ui.ImmutableBuffer.fromUint8List(bytes));
    } catch (e) {
      // The entry is corrupt, perhaps from an interrupted write.
      await _tryRemove();
      return null;
    }
  }

  Future<void> _tryRemove() async {
    try {
      await _diskCache.remove(accountId, url);
    } catch (_) {} // Best effort, as for other disk-cache operations.
  }

  Future<void> _tryStore(Uint8List bytes) async {
    try {
      await _diskCache.put(accountId, url, bytes);
    } catch (e) {
      // TODO(log)
    }
  }

  static const _networkTimeout = Duration(seconds: 10);

  static final HttpClient _sharedHttpClient = HttpClient()
    ..autoUncompress = false // Report progress in bytes transferred.
    ..connectionTimeout = _networkTimeout;

  static HttpClient get _httpClient {
    HttpClient? client;
    assert(() {
      if (debugNetworkImageHttpClientProvider != null) {
        client = debugNetworkImageHttpClientProvider!();
      }
      return true;
    }());
    return client ?? _sharedHttpClient;
  }

  /// Fetch the image, as [NetworkImage] does.
  Future<Uint8List> _fetch(StreamController<ImageChunkEvent> chunkEvents) async {
    if (!url.isScheme('http') && !url.isScheme('https')) {
      throw UnsupportedError('Unsupported scheme ${url.scheme} in $url');
    }
    final request = await _httpClient.getUrl(url);
    headers.forEach((name, value) {
      request.headers.add(name, value);
    });
    final responseFuture = request.close();
    final mayFallBack = policy == ImageDiskCachePolicy.networkFirst;
    final response = mayFallBack
      ? await responseFuture.timeout(_networkTimeout, onTimeout: () {
          final error = TimeoutException('Timed out waiting for image headers');
          request.abort(error);
          throw error;
        })
      : await responseFuture;
    if (response.statusCode != HttpStatus.ok) {
      // We already know the result. Drop the error body so a slow response
      // does not delay a cached image or the caller's error widget.
      unawaited(response.listen(null).cancel().catchError((Object _) {}));
      throw NetworkImageLoadException(statusCode: response.statusCode, uri: url);
    }

    // Fall back after a gap between chunks. A large image on a slow link
    // can take longer than the timeout while still making progress.
    Stream<List<int>> body = mayFallBack ? response.timeout(_networkTimeout) : response;
    final compression = response.compressionState;
    final length = response.contentLength;
    final expected = length < 0 || compression == HttpClientResponseCompressionState.decompressed
      ? null : length;
    var received = 0;
    body = body.map((chunk) {
      received += chunk.length;
      chunkEvents.add(ImageChunkEvent(cumulativeBytesLoaded: received, expectedTotalBytes: expected));
      return chunk;
    });
    if (compression == HttpClientResponseCompressionState.compressed) {
      body = gzip.decoder.bind(body);
    }
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in body) {
      bytes.add(chunk);
    }
    if (bytes.isEmpty) throw Exception('RealmImageProvider got an empty file: $url');
    return bytes.takeBytes();
  }

  @override
  bool operator ==(Object other) {
    if (other.runtimeType != runtimeType) return false;
    return other is RealmImageProvider
      && other.url == url
      && other.accountId == accountId
      && other.scale == scale;
  }

  @override
  int get hashCode => Object.hash(url, accountId, scale);

  @override
  String toString() => '${objectRuntimeType(this, 'RealmImageProvider')}'
    '("$url", accountId: $accountId, scale: ${scale.toStringAsFixed(1)}, '
    'policy: ${policy.name})';
}
