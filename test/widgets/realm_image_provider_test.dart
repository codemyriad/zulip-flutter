import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_checks/flutter_checks.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zulip/model/binding.dart';
import 'package:zulip/widgets/image.dart';
import 'package:zulip/widgets/realm_image_provider.dart';
import 'package:zulip/widgets/store.dart';

import '../example_data.dart' as eg;
import '../model/binding.dart';
import '../model/test_store.dart';
import '../test_images.dart';

void main() {
  TestZulipBinding.ensureInitialized();

  group('ImageDiskCachePolicy.forUrl', () {
    final realmUrl = Uri.parse('https://chat.example/');

    // As in the server's file name for an uploaded avatar.
    const avatarHash = 'ff062b0fee41738b38c4312bb33bdf3fe2aad463';

    void checkPolicy(String url, ImageDiskCachePolicy expected, {
      bool contentImmutable = false,
      bool versionTracksContent = false,
    }) {
      check(ImageDiskCachePolicy.forUrl(Uri.parse(url), realmUrl: realmUrl,
        contentImmutable: contentImmutable,
        versionTracksContent: versionTracksContent)).equals(expected);
    }

    test('cache-first for versioned URLs', () {
      checkPolicy('https://chat.example/user_avatars/2/abc.png?version=3',
        ImageDiskCachePolicy.cacheFirst);
      checkPolicy('https://chat.example/user_avatars/2/realm/icon.png?version=2',
        ImageDiskCachePolicy.cacheFirst);
    });

    test('cache-first for on-realm uploads and thumbnails', () {
      checkPolicy('https://chat.example/user_uploads/2/ab/xyz/image.png',
        ImageDiskCachePolicy.cacheFirst);
      checkPolicy('https://chat.example/user_uploads/thumbnail/2/ab/xyz/image.png/840x560.webp',
        ImageDiskCachePolicy.cacheFirst);
    });

    test('network-first otherwise', () {
      checkPolicy('https://chat.example/avatar/123',
        ImageDiskCachePolicy.networkFirst);
      checkPolicy('https://chat.example/user_avatars/2/emoji/images/1.png',
        ImageDiskCachePolicy.networkFirst);
      checkPolicy('https://chat.example/external_content/abc/def',
        ImageDiskCachePolicy.networkFirst);
      checkPolicy('https://other.example/user_uploads/2/ab/xyz/image.png',
        ImageDiskCachePolicy.networkFirst);
      checkPolicy('https://chat.example/static/image.png?versions=1',
        ImageDiskCachePolicy.networkFirst);
    });

    test('network-first for off-realm versioned URLs', () {
      // The server bumps a Gravatar URL's `version` only when the avatar
      // changes through Zulip, not when it changes on Gravatar.
      checkPolicy('https://secure.gravatar.com/avatar/abc?d=identicon&version=1',
        ImageDiskCachePolicy.networkFirst);
      checkPolicy('https://other.example/image.png?version=1',
        ImageDiskCachePolicy.networkFirst);
    });

    test('contentImmutable: cache-first wherever hosted', () {
      // As for uploaded avatars, on the realm or in S3-style storage.
      checkPolicy('https://chat.example/user_avatars/2/$avatarHash.png',
        ImageDiskCachePolicy.cacheFirst, contentImmutable: true);
      checkPolicy('https://chat.example/user_avatars/2/$avatarHash-medium.png',
        ImageDiskCachePolicy.cacheFirst, contentImmutable: true);
      checkPolicy('https://uploads.example/2/$avatarHash.png',
        ImageDiskCachePolicy.cacheFirst, contentImmutable: true);
      checkPolicy('https://uploads.example/2/$avatarHash-medium.png',
        ImageDiskCachePolicy.cacheFirst, contentImmutable: true);
    });

    test('network-first for uploaded avatars without contentImmutable', () {
      checkPolicy('https://chat.example/user_avatars/2/$avatarHash.png',
        ImageDiskCachePolicy.networkFirst);
      checkPolicy('https://uploads.example/2/$avatarHash.png',
        ImageDiskCachePolicy.networkFirst, versionTracksContent: true);
    });

    test('versionTracksContent: cache-first for off-realm versioned URLs', () {
      // As for the realm icon in S3-style storage,
      // and the default avatar at a configured URL.
      checkPolicy('https://uploads.example/2/realm/icon.png?version=2',
        ImageDiskCachePolicy.cacheFirst, versionTracksContent: true);
      checkPolicy('https://cdn.example/default-avatar.png?version=3',
        ImageDiskCachePolicy.cacheFirst, versionTracksContent: true);
    });

    test('versionTracksContent: no effect without version', () {
      checkPolicy('https://cdn.example/default-avatar.png',
        ImageDiskCachePolicy.networkFirst, versionTracksContent: true);
      checkPolicy('https://cdn.example/default-avatar.png?versions=1',
        ImageDiskCachePolicy.networkFirst, versionTracksContent: true);
      checkPolicy('https://chat.example/avatar/123',
        ImageDiskCachePolicy.networkFirst, versionTracksContent: true);
    });

    test('network-first for query with invalid percent-escape', () {
      checkPolicy('https://chat.example/static/image.png?a=%ff',
        ImageDiskCachePolicy.networkFirst);
    });

    test('network-first for non-http(s) or authority-less URLs', () {
      checkPolicy('data:image/png;base64,iVBORw0KGgo=',
        ImageDiskCachePolicy.networkFirst, contentImmutable: true);
      checkPolicy('about:blank',
        ImageDiskCachePolicy.networkFirst);
      checkPolicy('ftp://chat.example/user_uploads/2/ab/xyz/image.png',
        ImageDiskCachePolicy.networkFirst);
      checkPolicy('http:///user_uploads/2/ab/xyz/image.png',
        ImageDiskCachePolicy.networkFirst);
    });
  });

  group('RealmImageProvider', () {
    final cacheFirstUrl = Uri.parse('https://chat.example/user_uploads/2/ab/xyz/image.png');
    final networkFirstUrl = Uri.parse('https://chat.example/avatar/123');
    final imageBytes = Uint8List.fromList(kSolidBlueAvatar);

    late FakeImageHttpClient httpClient;

    final findError = find.text('error');

    void prepareImageHttpClient({int statusCode = HttpStatus.ok, List<int>? content}) {
      httpClient = prepareBoringImageHttpClient();
      httpClient.request.response
        ..statusCode = statusCode
        ..content = content ?? kSolidBlueAvatar;
    }

    Future<void> waitForImage(WidgetTester tester) async {
      // Let the image load, from the cache or network, and decode;
      // decoding happens outside the test's fake async.
      for (int i = 0; i < 50; i++) {
        if (findError.evaluate().isNotEmpty) break;
        final rawImages = tester.widgetList<RawImage>(find.byType(RawImage));
        if (rawImages.any((w) => w.image != null)) break;
        await tester.runAsync(() => Future<void>.delayed(Duration(milliseconds: 10)));
        await tester.pump();
      }
    }

    Future<void> mountImage(WidgetTester tester, Uri url) async {
      await tester.pumpWidget(GlobalStoreWidget(
        child: PerAccountStoreWidget(accountId: eg.selfAccount.id,
          child: RealmContentNetworkImage(url,
            errorBuilder: (_, _, _) => const Text('error',
              textDirection: TextDirection.ltr)))));
      await tester.pump(); // Load the store.
    }

    Future<void> pumpImage(WidgetTester tester, Uri url) async {
      await mountImage(tester, url);
      await waitForImage(tester);
    }

    Future<void> prepare() async {
      addTearDown(testBinding.reset);
      addTearDown(imageCache.clear);
      addTearDown(() => debugNetworkImageHttpClientProvider = null);
      await testBinding.globalStore.add(eg.selfAccount, eg.initialSnapshot());
    }

    void checkImageShown(WidgetTester tester) {
      check(findError).findsNothing();
      check(tester.widget<RawImage>(find.byType(RawImage)).image).isNotNull();
    }

    Map<Uri, Uint8List>? cachedEntries() =>
      testBinding.imageDiskCache.entries[eg.selfAccount.id];

    Future<void> putCached(Uri url, Uint8List bytes, [int? accountId]) =>
      testBinding.imageDiskCache.put(accountId ?? eg.selfAccount.id, url, bytes);

    testWidgets('cache miss: fetch and store', (tester) async {
      await prepare();
      prepareImageHttpClient();
      await pumpImage(tester, cacheFirstUrl);
      check(httpClient.requestedUrls).single.equals(cacheFirstUrl);
      checkImageShown(tester);
      check(cachedEntries()).isNotNull()[cacheFirstUrl].isNotNull()
        .deepEquals(imageBytes);
      debugNetworkImageHttpClientProvider = null;
    });

    testWidgets('cache-first, cache hit: no request', (tester) async {
      await prepare();
      prepareImageHttpClient();
      await putCached(cacheFirstUrl, imageBytes);
      await pumpImage(tester, cacheFirstUrl);
      check(httpClient.requestedUrls).isEmpty();
      checkImageShown(tester);
      debugNetworkImageHttpClientProvider = null;
    });

    testWidgets('cache-first, corrupt entry: fetch and replace', (tester) async {
      await prepare();
      prepareImageHttpClient();
      await putCached(cacheFirstUrl, Uint8List.fromList([1, 2, 3]));
      await pumpImage(tester, cacheFirstUrl);
      check(httpClient.requestedUrls).single.equals(cacheFirstUrl);
      checkImageShown(tester);
      check(cachedEntries()![cacheFirstUrl]).isNotNull().deepEquals(imageBytes);
      debugNetworkImageHttpClientProvider = null;
    });

    testWidgets('network-first, cache hit: fetch and store', (tester) async {
      await prepare();
      prepareImageHttpClient();
      await putCached(networkFirstUrl, Uint8List.fromList([1, 2, 3]));
      await pumpImage(tester, networkFirstUrl);
      check(httpClient.requestedUrls).single.equals(networkFirstUrl);
      checkImageShown(tester);
      check(cachedEntries()![networkFirstUrl]).isNotNull().deepEquals(imageBytes);
      debugNetworkImageHttpClientProvider = null;
    });

    testWidgets('network-first, fetch fails: show cached', (tester) async {
      await prepare();
      prepareImageHttpClient();
      httpClient.exception = SocketException('offline');
      await putCached(networkFirstUrl, imageBytes);
      await pumpImage(tester, networkFirstUrl);
      check(httpClient.requestedUrls).single.equals(networkFirstUrl);
      checkImageShown(tester);
      debugNetworkImageHttpClientProvider = null;
    });

    testWidgets('network-first, HTTP error: show cached', (tester) async {
      await prepare();
      prepareImageHttpClient(statusCode: HttpStatus.serviceUnavailable, content: []);
      await putCached(networkFirstUrl, imageBytes);
      await pumpImage(tester, networkFirstUrl);
      checkImageShown(tester);
      debugNetworkImageHttpClientProvider = null;
    });

    for (final status in [HttpStatus.unauthorized, HttpStatus.forbidden, HttpStatus.notFound, HttpStatus.gone]) {
      testWidgets('network-first, HTTP $status: discard the saved image', (tester) async {
        await prepare();
        prepareImageHttpClient(statusCode: status, content: []);
        await putCached(networkFirstUrl, imageBytes);

        await pumpImage(tester, networkFirstUrl);
        check(findError).findsOne();
        check(cachedEntries()?[networkFirstUrl]).isNull();
        debugNetworkImageHttpClientProvider = null;
      });
    }

    testWidgets('network-first, response not an image: show cached', (tester) async {
      // As from a captive portal, which answers with its login page.
      await prepare();
      prepareImageHttpClient(content: utf8.encode('<html>log in</html>'));
      await putCached(networkFirstUrl, imageBytes);
      await pumpImage(tester, networkFirstUrl);
      check(httpClient.requestedUrls).single.equals(networkFirstUrl);
      checkImageShown(tester);
      check(cachedEntries()![networkFirstUrl]).isNotNull().deepEquals(imageBytes);
      debugNetworkImageHttpClientProvider = null;
    });

    testWidgets('fetch fails, not cached: show error', (tester) async {
      await prepare();
      prepareImageHttpClient();
      httpClient.exception = SocketException('offline');
      await pumpImage(tester, networkFirstUrl);
      check(findError).findsOne();
      check(cachedEntries()).isNull();
      debugNetworkImageHttpClientProvider = null;
    });

    testWidgets('response not an image: show error, no store', (tester) async {
      await prepare();
      prepareImageHttpClient(content: [1, 2, 3]);
      await pumpImage(tester, cacheFirstUrl);
      check(findError).findsOne();
      check(cachedEntries()).isNull();
      debugNetworkImageHttpClientProvider = null;
    });

    testWidgets('cache fails: fetch and show', (tester) async {
      await prepare();
      prepareImageHttpClient();
      testBinding.imageDiskCache.exception = FileSystemException('disk full');
      await pumpImage(tester, cacheFirstUrl);
      check(httpClient.requestedUrls).single.equals(cacheFirstUrl);
      checkImageShown(tester);
      debugNetworkImageHttpClientProvider = null;
    });

    testWidgets('cache fails, fetch fails: show error', (tester) async {
      await prepare();
      prepareImageHttpClient();
      httpClient.exception = SocketException('offline');
      testBinding.imageDiskCache.exception = FileSystemException('disk broken');
      await pumpImage(tester, networkFirstUrl);
      check(findError).findsOne();
      debugNetworkImageHttpClientProvider = null;
    });

    test('policy not part of in-memory key', () {
      // The same URL can be shown both with and without
      // contentImmutable or versionTracksContent,
      // and it's fine to share the image.
      final cacheFirst = RealmImageProvider(cacheFirstUrl,
        accountId: eg.selfAccount.id, headers: {},
        policy: ImageDiskCachePolicy.cacheFirst);
      final networkFirst = RealmImageProvider(cacheFirstUrl,
        accountId: eg.selfAccount.id, headers: {},
        policy: ImageDiskCachePolicy.networkFirst);
      check(cacheFirst)
        ..equals(networkFirst)
        ..has((x) => x.hashCode, 'hashCode').equals(networkFirst.hashCode);
    });

    testWidgets('entries separate per account', (tester) async {
      await prepare();
      await testBinding.globalStore.add(eg.otherAccount, eg.initialSnapshot());
      prepareImageHttpClient();
      await putCached(cacheFirstUrl, imageBytes, eg.otherAccount.id);
      await pumpImage(tester, cacheFirstUrl);
      check(httpClient.requestedUrls).single.equals(cacheFirstUrl);
      check(cachedEntries()![cacheFirstUrl]).isNotNull();
      debugNetworkImageHttpClientProvider = null;
    });

    testWidgets('non-http(s) URL shows error without throwing in build', (tester) async {
      await prepare();
      prepareImageHttpClient();
      await pumpImage(tester, Uri.parse('data:image/png;base64,iVBORw0KGgo='));
      check(findError).findsOne();
      check(httpClient.requestedUrls).isEmpty();
      debugNetworkImageHttpClientProvider = null;
    });

    testWidgets('network-first offline fallback revalidates on later mount', (tester) async {
      await prepare();
      prepareImageHttpClient();
      httpClient.exception = SocketException('offline');
      await putCached(networkFirstUrl, imageBytes);
      await pumpImage(tester, networkFirstUrl);
      checkImageShown(tester);
      check(httpClient.requestedUrls).length.equals(1);

      // Unmount only the image (keeping GlobalStoreWidget mounted) so no live
      // image stream listener remains, then remount online: must fetch again.
      await tester.pumpWidget(GlobalStoreWidget(
        child: PerAccountStoreWidget(accountId: eg.selfAccount.id,
          child: const SizedBox.shrink())));
      await tester.pump();

      prepareImageHttpClient();
      await pumpImage(tester, networkFirstUrl);
      checkImageShown(tester);
      check(httpClient.requestedUrls).single.equals(networkFirstUrl);
    });

    testWidgets('removeAccount clears memory and disk image caches', (tester) async {
      await prepare();
      await putCached(cacheFirstUrl, imageBytes);
      check(testBinding.clearMemoryImageCacheCalls).equals(0);

      final removeFuture = testBinding.globalStore.removeAccount(eg.selfAccount.id);
      await tester.pump(TestGlobalStore.removeAccountDuration);
      await removeFuture;
      check(testBinding.clearMemoryImageCacheCalls).equals(1);
      check(cachedEntries()).isNull();
    });

    testWidgets('network-first uses disk cache without HTTP when offline', (tester) async {
      testBinding.connectivityResult = const [ConnectivityResult.none];
      await prepare();
      // Ensure lazy ConnectivityMonitor has resolved its baseline [none] state.
      testBinding.globalStore.connectivityMonitor;
      await tester.pump(Duration.zero);

      prepareImageHttpClient();
      await putCached(networkFirstUrl, imageBytes);
      await pumpImage(tester, networkFirstUrl);
      checkImageShown(tester);
      check(httpClient.requestedUrls).isEmpty();
      debugNetworkImageHttpClientProvider = null;
    });

    testWidgets('network-first displays a slow image while the download is making progress', (tester) async {
      await prepare();
      prepareImageHttpClient();
      final chunks = StreamController<List<int>>();
      httpClient.request.response.chunks = chunks.stream;
      await mountImage(tester, networkFirstUrl);
      await tester.pump();
      check(chunks.hasListener).isTrue();
      await tester.pump(const Duration(seconds: 6));
      chunks.add(imageBytes.sublist(0, 10));
      await tester.pump();
      await tester.pump(const Duration(seconds: 6));
      chunks.add(imageBytes.sublist(10));
      unawaited(chunks.close());
      await waitForImage(tester);
      checkImageShown(tester);
      check(httpClient.requestedUrls).single.equals(networkFirstUrl);
      check(cachedEntries()![networkFirstUrl]).isNotNull().deepEquals(imageBytes);
      debugNetworkImageHttpClientProvider = null;
    });

    testWidgets('network-first cancels a stalled image body and displays the saved copy', (tester) async {
      await prepare();
      prepareImageHttpClient();
      await putCached(networkFirstUrl, imageBytes);
      final chunks = StreamController<List<int>>();
      httpClient.request.response.chunks = chunks.stream;
      await mountImage(tester, networkFirstUrl);
      await tester.pump();
      check(chunks.hasListener).isTrue();

      chunks.add(imageBytes.sublist(0, 10));
      await tester.pump();
      await tester.pump(const Duration(seconds: 11));
      await waitForImage(tester);
      checkImageShown(tester);
      check(chunks.hasListener).isFalse();
      unawaited(chunks.close());
      debugNetworkImageHttpClientProvider = null;
    });

    testWidgets('network-first falls back to disk cache when response stalls past timeout', (tester) async {
      await prepare();
      final stalledHttpClient = FakeImageHttpClient();
      stalledHttpClient.request.responseCompleter = Completer<HttpClientResponse>();
      debugNetworkImageHttpClientProvider = () => stalledHttpClient;

      await putCached(networkFirstUrl, imageBytes);
      await mountImage(tester, networkFirstUrl);
      await tester.pump();
      await tester.pump(const Duration(seconds: 11));
      await waitForImage(tester);
      checkImageShown(tester);
      debugNetworkImageHttpClientProvider = null;
    });
  });
}
