import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';
import 'package:zulip/api/backoff.dart';
import 'package:zulip/api/model/initial_snapshot.dart';
import 'package:zulip/api/model/model.dart';
import 'package:zulip/api/model/narrow.dart';
import 'package:zulip/api/route/messages.dart';
import 'package:zulip/model/binding.dart';
import 'package:zulip/model/internal_link.dart';
import 'package:zulip/model/localizations.dart';
import 'package:zulip/model/narrow.dart';
import 'package:zulip/model/settings.dart';
import 'package:zulip/model/store.dart';
import 'package:zulip/widgets/actions.dart';

import '../api/fake_api.dart';
import '../example_data.dart' as eg;
import '../flutter_checks.dart';
import '../model/binding.dart';
import '../model/test_store.dart';
import '../stdlib_checks.dart';
import '../test_clipboard.dart';
import 'dialog_checks.dart';
import 'test_app.dart';

void main() {
  group('ZulipActions', () {
    TestZulipBinding.ensureInitialized();

    late PerAccountStore store;
    late FakeApiConnection connection;
    late BuildContext context;

    Future<void> prepare(WidgetTester tester, {
      UnreadMessagesSnapshot? unreadMsgs,
      bool skipAssertAccountExists = false,
    }) async {
      addTearDown(testBinding.reset);
      await testBinding.globalStore.add(eg.selfAccount, eg.initialSnapshot(
        unreadMsgs: unreadMsgs));
      store = await testBinding.globalStore.perAccount(eg.selfAccount.id);
      connection = store.connection as FakeApiConnection;

      await tester.pumpWidget(TestZulipApp(
        accountId: eg.selfAccount.id,
        skipAssertAccountExists: skipAssertAccountExists,
        child: const Scaffold(body: Placeholder())));
      await tester.pump();
      context = tester.element(find.byType(Placeholder));
    }

    group('markNarrowAsRead', () {
      (Widget, Widget) checkConfirmDialog(WidgetTester tester, int unreadCount) {
        // TODO write tests for the nuances of what message this dialog shows
        final zulipLocalizations = GlobalLocalizations.zulipLocalizations;
        return checkSuggestedActionDialog(tester,
          expectedTitle: zulipLocalizations.markAllAsReadConfirmationDialogTitleNoCount,
          expectedMessage: zulipLocalizations.markAllAsReadConfirmationDialogMessage,
          expectDestructiveActionButton: false,
          expectedActionButtonText: zulipLocalizations.markAllAsReadConfirmationDialogConfirmButton);
      }

      testWidgets('smoke test on modern server', (tester) async {
        final narrow = TopicNarrow.ofMessage(eg.streamMessage());
        await prepare(tester);
        connection.prepare(json: UpdateMessageFlagsForNarrowResult(
          processedCount: 11, updatedCount: 3,
          firstProcessedId: null, lastProcessedId: null,
          foundOldest: true, foundNewest: true).toJson());
        final future = ZulipAction.markNarrowAsRead(context, narrow);
        await tester.pump(Duration.zero);
        await future;
        final apiNarrow = narrow.apiEncode()..add(ApiNarrowIs(IsOperand.unread));
        check(connection.lastRequest).isA<http.Request>()
          ..method.equals('POST')
          ..url.path.equals('/api/v1/messages/flags/narrow')
          ..bodyFields.deepEquals({
              'anchor': 'oldest',
              'include_anchor': 'false',
              'num_before': '0',
              'num_after': '1000',
              'narrow': jsonEncode(resolveApiNarrowForServer(apiNarrow, connection.zulipFeatureLevel!)),
              'op': 'add',
              'flag': 'read',
            });
      });

      testWidgets('use is:unread optimization', (tester) async {
        const narrow = CombinedFeedNarrow();
        await prepare(tester);
        connection.prepare(json: UpdateMessageFlagsForNarrowResult(
          processedCount: 11, updatedCount: 3,
          firstProcessedId: null, lastProcessedId: null,
          foundOldest: true, foundNewest: true).toJson());
        final unreadCount = store.unreads.countInCombinedFeedNarrow();
        final future = ZulipAction.markNarrowAsRead(context, narrow);
        await tester.pump(); // confirmation dialog appears
        final (confirmButton, _) = checkConfirmDialog(tester, unreadCount);
        await tester.tap(find.byWidget(confirmButton));
        await tester.pump(Duration.zero); // wait through API request
        await future;
        check(connection.lastRequest).isA<http.Request>()
          ..method.equals('POST')
          ..url.path.equals('/api/v1/messages/flags/narrow')
          ..bodyFields.deepEquals({
              'anchor': 'oldest',
              'include_anchor': 'false',
              'num_before': '0',
              'num_after': '1000',
              'narrow': json.encode([{'operator': 'is', 'operand': 'unread'}]),
              'op': 'add',
              'flag': 'read',
            });
      });

      testWidgets('on mark-all-as-read when Unreads.oldUnreadsMissing: true', (tester) async {
        const narrow = CombinedFeedNarrow();
        await prepare(tester);
        store.unreads.oldUnreadsMissing = true;

        connection.prepare(json: UpdateMessageFlagsForNarrowResult(
          processedCount: 11, updatedCount: 3,
          firstProcessedId: null, lastProcessedId: null,
          foundOldest: true, foundNewest: true).toJson());
        final unreadCount = store.unreads.countInCombinedFeedNarrow();
        final future = ZulipAction.markNarrowAsRead(context, narrow);
        await tester.pump(); // confirmation dialog appears
        final (confirmButton, _) = checkConfirmDialog(tester, unreadCount);
        await tester.tap(find.byWidget(confirmButton));
        await tester.pump(Duration.zero); // wait through API request
        await future;
        check(store.unreads.oldUnreadsMissing).isFalse();
      });

      testWidgets('on NetworkException marks narrow read locally without error dialog and queues sync', (tester) async {
        BackoffMachine.debugDuration = const Duration(seconds: 5);
        addTearDown(() => BackoffMachine.debugDuration = null);

        final channel = eg.stream(streamId: 42);
        final msg = eg.streamMessage(id: 100, stream: channel, topic: 'Cassini Live', flags: []);
        final narrow = TopicNarrow.ofMessage(msg);
        await prepare(tester, unreadMsgs: eg.unreadMsgs(channels: [
          eg.unreadChannelMsgs(
            streamId: channel.streamId,
            topic: 'Cassini Live',
            unreadMessageIds: [msg.id],
          ),
        ]));
        await store.addStream(channel);
        await store.addSubscription(eg.subscription(channel));
        await store.addMessage(msg);

        // First response fails the initial /messages/flags/narrow request;
        // second response fails the background flush loop's immediate attempt so it backs off.
        connection.prepare(httpException: http.ClientException('Failed host lookup'));
        connection.prepare(httpException: http.ClientException('Still offline'));
        final future = ZulipAction.markNarrowAsRead(context, narrow);
        await tester.pump(Duration.zero);
        await future;

        // No error dialog is shown; local unread state is immediately cleared.
        checkNoDialog(tester);
        check(store.unreads.countInNarrow(narrow)).equals(0);
        check(store.messages[msg.id]!.flags).contains(MessageFlag.read);
        connection.takeRequests();

        // After backoff expires, the queued read flag flushes cleanly.
        connection.prepare(json: UpdateMessageFlagsResult(messages: [msg.id]).toJson());
        await tester.pump(const Duration(seconds: 5));
        check(connection.takeRequests()).single.isA<http.Request>()
          ..method.equals('POST')
          ..url.path.equals('/api/v1/messages/flags')
          ..bodyFields.deepEquals({
            'messages': jsonEncode([msg.id]),
            'op': 'add',
            'flag': 'read',
          });
        await tester.pump(const Duration(milliseconds: 500));
      });

      testWidgets('queues narrow onto replacement store when store is replaced while confirmation dialog is open', (tester) async {
        final channel = eg.stream(streamId: 48);
        final msg = eg.streamMessage(id: 200, stream: channel, topic: 'Dialog Replace', flags: []);
        final narrow = ChannelNarrow(channel.streamId);
        await prepare(tester, unreadMsgs: eg.unreadMsgs(channels: [
          eg.unreadChannelMsgs(
            streamId: channel.streamId,
            topic: 'Dialog Replace',
            unreadMessageIds: [msg.id],
          ),
        ]));
        await store.addStream(channel);
        await store.addSubscription(eg.subscription(channel));

        // Open confirmation dialog for ChannelNarrow.
        final future = ZulipAction.markNarrowAsRead(context, narrow);
        await tester.pump();
        checkConfirmDialog(tester, 1);

        // Simulate device going offline and store being replaced while dialog is open!
        testBinding.globalStore.connectivityMonitor;
        await tester.pump();
        testBinding.notifyConnectivityChanged(const [ConnectivityResult.none]);
        await tester.pump();

        // Trigger store replacement via BAD_EVENT_QUEUE_ID on old store's UpdateMachine.
        final updateMachine = store.updateMachine!;
        updateMachine.debugPauseLoop();
        updateMachine.poll();
        updateMachine.debugPrepareLoopError(
          eg.apiExceptionBadEventQueueId(queueId: store.queueId));
        updateMachine.debugAdvanceLoop();
        await tester.pump();
        await tester.pump(Duration.zero);

        final newStore = testBinding.globalStore.perAccountSync(eg.selfAccount.id)!;
        check(newStore).not((it) => it.identicalTo(store));
        check(store.disposed).isTrue();
        await newStore.addStream(channel);
        await newStore.addSubscription(eg.subscription(channel));
        check(newStore.unreads.countInNarrow(narrow)).equals(1);

        // Re-locate confirm button after the GlobalStore rebuild and tap confirm —
        // must NOT crash on assert(!_disposed) and must apply to newStore!
        final (rebuiltConfirmButton, _) = checkConfirmDialog(tester, 1);
        await tester.tap(find.byWidget(rebuiltConfirmButton));
        await tester.pump(Duration.zero);
        await future;

        check(newStore.unreads.countInNarrow(narrow)).equals(0);
        await tester.pump(const Duration(seconds: 10));
      });

      testWidgets('resumes from partial batch anchor after retryable failure mid-pagination', (tester) async {
        BackoffMachine.debugDuration = const Duration(seconds: 5);
        addTearDown(() => BackoffMachine.debugDuration = null);

        final channel = eg.stream(streamId: 49);
        final m1 = eg.streamMessage(id: 100, stream: channel, topic: 'Resume', flags: []);
        final m2 = eg.streamMessage(id: 200, stream: channel, topic: 'Resume', flags: []);
        final narrow = TopicNarrow.ofMessage(m1);
        await prepare(tester, unreadMsgs: eg.unreadMsgs(channels: [
          eg.unreadChannelMsgs(
            streamId: channel.streamId,
            topic: 'Resume',
            unreadMessageIds: [m1.id, m2.id],
          ),
        ]));
        await store.addStream(channel);
        await store.addSubscription(eg.subscription(channel));
        await store.addMessages([m1, m2]);

        // Batch 1 succeeds up to lastProcessedId=100 (foundNewest: false);
        // Batch 2 hits a NetworkException; background flush immediate try also fails into backoff.
        connection.prepare(json: UpdateMessageFlagsForNarrowResult(
          processedCount: 1,
          updatedCount: 1,
          firstProcessedId: 100,
          lastProcessedId: 100,
          foundOldest: true,
          foundNewest: false,
        ).toJson());
        connection.prepare(httpException: http.ClientException('Dropped mid-pagination'));
        connection.prepare(httpException: http.ClientException('Still offline'));

        final future = ZulipAction.markNarrowAsRead(context, narrow);
        await tester.pump(Duration.zero);
        await future;

        checkNoDialog(tester);
        // Local update only touched > 100 (so m2 is marked read locally; m1 stayed untouched by fallback).
        check(store.unreads.isUnread(200)).equals(false);
        connection.takeRequests();

        // After 5s backoff, replay fetches unread matches forward from anchor=100
        // (never touching <= 100) and sends /messages/flags strictly for (100, 200]!
        connection.prepare(json: GetMessagesResult(
          anchor: 100,
          foundNewest: true,
          foundOldest: false,
          foundAnchor: false,
          historyLimited: false,
          messages: [m2],
        ).toJson());
        connection.prepare(json: UpdateMessageFlagsResult(messages: [200]).toJson());
        await tester.pump(const Duration(seconds: 5));
        final retryReqs = connection.takeRequests();
        check(retryReqs).length.equals(2);
        check(retryReqs[0]).isA<http.Request>()
          ..method.equals('GET')
          ..url.path.equals('/api/v1/messages')
          ..url.queryParameters['anchor'].equals('100')
          ..url.queryParameters['include_anchor'].equals('false')
          ..url.queryParameters['num_before'].equals('0')
          ..url.queryParameters['num_after'].equals('1000');
        check(retryReqs[1]).isA<http.Request>()
          ..method.equals('POST')
          ..url.path.equals('/api/v1/messages/flags')
          ..bodyFields['messages'].equals(jsonEncode([200]));
      });
    });

    group('updateMessageFlagsStartingFromAnchor', () {
      String onCompletedMessage(int count) => 'onCompletedMessage($count)';
      const progressMessage = 'progressMessage';
      const onFailedTitle = 'onFailedTitle';
      final narrow = TopicNarrow.ofMessage(eg.streamMessage());
      final apiNarrow = narrow.apiEncode()..add(ApiNarrowIs(IsOperand.unread));

      Future<bool> invokeUpdateMessageFlagsStartingFromAnchor() =>
        ZulipAction.updateMessageFlagsStartingFromAnchor(
          context: context,
          apiNarrow: apiNarrow,
          op: UpdateMessageFlagsOp.add,
          flag: MessageFlag.read,
          includeAnchor: false,
          anchor: AnchorCode.oldest,
          onCompletedMessage: onCompletedMessage,
          onFailedTitle: onFailedTitle,
          progressMessage: progressMessage);

      testWidgets('smoke test', (tester) async {
        await prepare(tester);
        connection.prepare(json: UpdateMessageFlagsForNarrowResult(
          processedCount: 11, updatedCount: 3,
          firstProcessedId: 1, lastProcessedId: 1980,
          foundOldest: true, foundNewest: true).toJson());
        final didPass = invokeUpdateMessageFlagsStartingFromAnchor();
        await tester.pump(Duration.zero);
        check(connection.lastRequest).isA<http.Request>()
          ..method.equals('POST')
          ..url.path.equals('/api/v1/messages/flags/narrow')
          ..bodyFields.deepEquals({
              'anchor': 'oldest',
              'include_anchor': 'false',
              'num_before': '0',
              'num_after': '1000',
              'narrow': jsonEncode(resolveApiNarrowForServer(apiNarrow, connection.zulipFeatureLevel!)),
              'op': 'add',
              'flag': 'read',
            });
        check(await didPass).isTrue();
      });

      testWidgets('pagination', (tester) async {
        // Check that `lastProcessedId` returned from an initial
        // response is used as `anchorId` for the subsequent request.
        await prepare(tester);

        connection.prepare(json: UpdateMessageFlagsForNarrowResult(
          processedCount: 1000, updatedCount: 890,
          firstProcessedId: 1, lastProcessedId: 1989,
          foundOldest: true, foundNewest: false).toJson());
        final didPass = invokeUpdateMessageFlagsStartingFromAnchor();
        check(connection.lastRequest).isA<http.Request>()
          ..method.equals('POST')
          ..url.path.equals('/api/v1/messages/flags/narrow')
          ..bodyFields.deepEquals({
              'anchor': 'oldest',
              'include_anchor': 'false',
              'num_before': '0',
              'num_after': '1000',
              'narrow': jsonEncode(resolveApiNarrowForServer(apiNarrow, connection.zulipFeatureLevel!)),
              'op': 'add',
              'flag': 'read',
            });

        connection.prepare(json: UpdateMessageFlagsForNarrowResult(
          processedCount: 20, updatedCount: 10,
          firstProcessedId: 2000, lastProcessedId: 2023,
          foundOldest: false, foundNewest: true).toJson());
        await tester.pump(Duration.zero);
        check(find.bySubtype<SnackBar>().evaluate()).length.equals(1);
        check(connection.lastRequest).isA<http.Request>()
          ..method.equals('POST')
          ..url.path.equals('/api/v1/messages/flags/narrow')
          ..bodyFields.deepEquals({
              'anchor': '1989',
              'include_anchor': 'false',
              'num_before': '0',
              'num_after': '1000',
              'narrow': jsonEncode(resolveApiNarrowForServer(apiNarrow, connection.zulipFeatureLevel!)),
              'op': 'add',
              'flag': 'read',
            });
        check(await didPass).isTrue();
      });

      testWidgets('on invalid response', (tester) async {
        final zulipLocalizations = GlobalLocalizations.zulipLocalizations;
        await prepare(tester);
        connection.prepare(json: UpdateMessageFlagsForNarrowResult(
          processedCount: 1000, updatedCount: 0,
          firstProcessedId: null, lastProcessedId: null,
          foundOldest: true, foundNewest: false).toJson());
        final didPass = invokeUpdateMessageFlagsStartingFromAnchor();
        await tester.pump(Duration.zero);
        check(connection.lastRequest).isA<http.Request>()
          ..method.equals('POST')
          ..url.path.equals('/api/v1/messages/flags/narrow')
          ..bodyFields.deepEquals({
              'anchor': 'oldest',
              'include_anchor': 'false',
              'num_before': '0',
              'num_after': '1000',
              'narrow': jsonEncode(resolveApiNarrowForServer(apiNarrow, connection.zulipFeatureLevel!)),
              'op': 'add',
              'flag': 'read',
            });
        checkErrorDialog(tester,
          expectedTitle: onFailedTitle,
          expectedMessage: zulipLocalizations.errorInvalidResponse);
        check(await didPass).isFalse();
      });

      testWidgets('catch-all api errors', (tester) async {
        await prepare(tester);
        connection.prepare(httpException: http.ClientException('Oops'));
        final didPass = invokeUpdateMessageFlagsStartingFromAnchor();
        await tester.pump(Duration.zero);
        checkErrorDialog(tester,
          expectedTitle: onFailedTitle,
          expectedMessage: 'NetworkException: Oops (ClientException: Oops)');
        check(await didPass).isFalse();
      });
    });

    group('getFileTemporaryUrl', () {
      testWidgets('smoke', (tester) async {
        await prepare(tester);
        connection.prepare(json: GetFileTemporaryUrlResult(
          url: '/temp/s3kr1t-auth-token/paper.pdf').toJson());
        final link = parseInternalLink(
          store.tryResolveUrl('/user_uploads/123/ab/paper.pdf')!, store);

        final future = ZulipAction.getFileTemporaryUrl(context,
          link as UserUploadLink);
        await tester.pump(Duration.zero);
        check(connection.lastRequest).isA<http.Request>()
          ..method.equals('GET')
          ..url.path.equals('/api/v1/user_uploads/123/ab/paper.pdf')
          ..url.query.isEmpty()
          ..body.isEmpty();
        check(await future).equals(
          store.tryResolveUrl('/temp/s3kr1t-auth-token/paper.pdf')!);
      });
    });

    group('updateSubscriptionSettings', () {
      final channel = eg.stream();

      testWidgets('smoke', (tester) async {
        await prepare(tester);
        connection.prepare(json: {});
        final future = ZulipAction.updateSubscriptionSettings(context,
          channelId: channel.streamId,
          property: .isMuted,
          value: true,
          errorDialogTitle: 'Failed to mute channel');
        await tester.pump(Duration.zero);
        await future;
        check(connection.lastRequest).isA<http.Request>()
          ..method.equals('POST')
          ..url.path.equals('/api/v1/users/me/subscriptions/properties')
          ..bodyFields.deepEquals({
            'subscription_data': jsonEncode([{
              'stream_id': channel.streamId,
              'property': 'is_muted',
              'value': true,
            }]),
          });
        checkNoDialog(tester);
      });

      testWidgets('request fails', (tester) async {
        await prepare(tester);
        connection.prepare(apiException: eg.apiBadRequest(message: 'oops'));
        final future = ZulipAction.updateSubscriptionSettings(context,
          channelId: channel.streamId,
          property: .isMuted,
          value: true,
          errorDialogTitle: 'Failed to mute channel');
        await tester.pump(Duration.zero);
        await future;
        checkErrorDialog(tester,
          expectedTitle: 'Failed to mute channel', expectedMessage: 'oops');
      });
    });
  });

  group('PlatformActions', () {
    TestZulipBinding.ensureInitialized();
    TestWidgetsFlutterBinding.ensureInitialized();

    tearDown(() async {
      testBinding.reset();
    });

    group('copyWithPopup', () {
      setUp(() async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          MockClipboard().handleMethodCall,
        );
      });

      Future<void> call(WidgetTester tester, {required String text}) async {
        await tester.pumpWidget(TestZulipApp(
          child: Scaffold(
            body: Builder(builder: (context) => Center(
              child: ElevatedButton(
                onPressed: () async {
                  PlatformActions.copyWithPopup(context: context,
                    successContent: const Text('Text copied'),
                    data: ClipboardData(text: text));
                },
                child: const Text('Copy')))))));
        await tester.pump();
        await tester.tap(find.text('Copy'));
        await tester.pump(); // copy
        await tester.pump(Duration.zero); // await platform info (awkwardly async)
      }

      Future<void> checkSnackBar(WidgetTester tester, {required bool expected}) async {
        if (!expected) {
          check(tester.widgetList(find.byType(SnackBar))).isEmpty();
          return;
        }
        final snackBar = tester.widget<SnackBar>(find.byType(SnackBar));
        check(snackBar.behavior).equals(SnackBarBehavior.floating);
        tester.widget(find.descendant(matchRoot: true,
          of: find.byWidget(snackBar.content), matching: find.text('Text copied')));
      }

      Future<void> checkClipboardText(String expected) async {
        check(await Clipboard.getData('text/plain')).isNotNull().text.equals(expected);
      }

      testWidgets('iOS', (tester) async {
        testBinding.deviceInfoResult = const IosDeviceInfo(systemVersion: '16.0');
        await call(tester, text: 'asdf');
        await checkClipboardText('asdf');
        await checkSnackBar(tester, expected: true);
      });

      testWidgets('Android', (tester) async {
        testBinding.deviceInfoResult = const AndroidDeviceInfo(sdkInt: 33, release: '13');
        await call(tester, text: 'asdf');
        await checkClipboardText('asdf');
        await checkSnackBar(tester, expected: false);
      });

      testWidgets('Android <13', (tester) async {
        testBinding.deviceInfoResult = const AndroidDeviceInfo(sdkInt: 32, release: '12');
        await call(tester, text: 'asdf');
        await checkClipboardText('asdf');
        await checkSnackBar(tester, expected: true);
      });
    });

    group('launchUrl', () {
      Future<void> call(WidgetTester tester, {required Uri url}) async {
        await tester.pumpWidget(TestZulipApp(
          child: Builder(builder: (context) => Center(
            child: ElevatedButton(
              onPressed: () async {
                await PlatformActions.launchUrl(context, url);
              },
              child: const Text('link'))))));
        await tester.pump();
        await tester.tap(find.text('link'));
        await tester.pump(Duration.zero);
      }

      final httpUrl = Uri.parse('https://chat.example');
      final nonHttpUrl = Uri.parse('mailto:chat@example');

      Future<void> runAndCheckSuccess(WidgetTester tester, {
        required Uri url,
        required UrlLaunchMode expectedModeAndroid,
        required UrlLaunchMode expectedModeIos,
      }) async {
        await call(tester, url: url);

        final expectedMode = switch (defaultTargetPlatform) {
          TargetPlatform.android => expectedModeAndroid,
          TargetPlatform.iOS =>     expectedModeIos,
          _ => throw StateError('attempted to test with $defaultTargetPlatform'),
        };
        check(testBinding.takeLaunchUrlCalls()).single
          .equals((url: url, mode: expectedMode));
      }

      final androidIosVariant = TargetPlatformVariant({TargetPlatform.iOS, TargetPlatform.android});

      testWidgets('globalSettings.browserPreference is null; use our per-platform defaults for HTTP links', (tester) async {
        await testBinding.globalStore.settings.setBrowserPreference(null);
        await runAndCheckSuccess(tester,
          url: httpUrl,
          expectedModeAndroid: UrlLaunchMode.inAppBrowserView,
          expectedModeIos: UrlLaunchMode.externalApplication);
      }, variant: androidIosVariant);

      testWidgets('globalSettings.browserPreference is null; use our per-platform defaults for non-HTTP links', (tester) async {
        await testBinding.globalStore.settings.setBrowserPreference(null);
        await runAndCheckSuccess(tester,
          url: nonHttpUrl,
          expectedModeAndroid: UrlLaunchMode.platformDefault,
          expectedModeIos: UrlLaunchMode.externalApplication);
      }, variant: androidIosVariant);

      testWidgets('globalSettings.browserPreference is inApp; follow the user preference for http links', (tester) async {
        await testBinding.globalStore.settings.setBrowserPreference(BrowserPreference.inApp);
        await runAndCheckSuccess(tester,
          url: httpUrl,
          expectedModeAndroid: UrlLaunchMode.inAppBrowserView,
          expectedModeIos: UrlLaunchMode.inAppBrowserView);
      }, variant: androidIosVariant);

      testWidgets('globalSettings.browserPreference is inApp; use platform default for non-http links', (tester) async {
        await testBinding.globalStore.settings.setBrowserPreference(BrowserPreference.inApp);
        await runAndCheckSuccess(tester,
          url: nonHttpUrl,
          expectedModeAndroid: UrlLaunchMode.platformDefault,
          expectedModeIos: UrlLaunchMode.platformDefault);
      }, variant: androidIosVariant);

      testWidgets('globalSettings.browserPreference is external; follow the user preference', (tester) async {
        await testBinding.globalStore.settings.setBrowserPreference(BrowserPreference.external);
        await runAndCheckSuccess(tester,
          url: httpUrl,
          expectedModeAndroid: UrlLaunchMode.externalApplication,
          expectedModeIos: UrlLaunchMode.externalApplication);
      }, variant: androidIosVariant);

      testWidgets('ZulipBinding.launchUrl returns false', (tester) async {
        testBinding.launchUrlResult = false;
        await call(tester, url: httpUrl);
        checkErrorDialog(tester, expectedTitle: 'Unable to open link');
      }, variant: androidIosVariant);

      testWidgets('ZulipBinding.launchUrl throws PlatformException', (tester) async {
        testBinding.launchUrlException = PlatformException(code: 'code', message: 'error message');
        await call(tester, url: httpUrl);
        checkErrorDialog(tester,
          expectedTitle: 'Unable to open link',
          expectedMessage: 'Link could not be opened: ${httpUrl.toString()}\n\nerror message');
      }, variant: androidIosVariant);
    });
  });
}
