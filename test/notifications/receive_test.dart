import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;

import 'package:checks/checks.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;
import 'package:zulip/api/backoff.dart';
import 'package:zulip/api/model/initial_snapshot.dart';
import 'package:zulip/api/model/model.dart';
import 'package:zulip/api/notifications.dart';
import 'package:zulip/codemyriad.dart';
import 'package:zulip/model/message.dart';
import 'package:zulip/model/message_coverage.dart';
import 'package:zulip/model/message_list.dart';
import 'package:zulip/model/narrow.dart';
import 'package:zulip/model/presence.dart';
import 'package:zulip/model/push_device.dart';
import 'package:zulip/model/settings.dart';
import 'package:zulip/model/store.dart';
import 'package:zulip/notifications/receive.dart';

import '../api/fake_api.dart';
import '../example_data.dart' as eg;
import '../fake_async.dart';
import '../model/binding.dart';
import '../model/test_store.dart';
import '../test_images.dart';
import 'android_display_test.dart'
  show encryptNotification, legacyMessageFcmMessage, notifPayloadNewMessage;

Map<String, dynamic> _snapshotToJson(InitialSnapshot snap) {
  final json = jsonDecode(jsonEncode(snap)) as Map<String, dynamic>;
  final subs = json['subscriptions'];
  if (subs is List) {
    for (final sub in subs) {
      if (sub is Map<String, dynamic> && sub['color'] is int) {
        final color = sub['color'] as int;
        sub['color'] = '#${(color & 0xffffff).toRadixString(16).padLeft(6, '0')}';
      }
    }
  }
  return json;
}

Future<RemoteMessage> _encodeFcmForStore(
  GlobalStore globalStore,
  NotifPayloadWithIdentity data,
) async {
  if (data is LegacyFcmMessageWithIdentity) {
    return RemoteMessage(data: data.toJson());
  }
  final account = globalStore.accounts.singleWhere((a) =>
    a.realmUrl.origin == data.realmUrl.origin && a.userId == data.userId);
  final pushKey = globalStore.pushKeys.perAccount(account.id).latestPushKey!;
  final encrypted = await encryptNotification(
    pushKey.pushKey,
    utf8.encode(jsonEncode(data)),
  );
  return RemoteMessage(data: {
    'push_key_id': pushKey.pushKeyId.toString(),
    'encrypted_data': base64Encode(encrypted),
  });
}

void main() {
  TestZulipBinding.ensureInitialized();

  Future<void> init() async {
    addTearDown(testBinding.reset);
    testBinding.firebaseMessagingInitialToken = '012abc';
    addTearDown(NotificationService.debugReset);
    NotificationService.debugBackgroundIsolateIsLive = false;
    await NotificationService.instance.start();
  }

  T runWithAvatarHttp<T>(T Function() body) {
    final client = http_testing.MockClient((_) async =>
      http.Response.bytes(kSolidBlueAvatar, HttpStatus.ok));
    return http.runWithClient(body, () => client);
  }

  // The calls to firebaseMessagingOnMessage and firebaseMessagingOnBackgroundMessage
  // for notification display are also tested in `android_display_test.dart`.
  // The token logic is tested end-to-end in `test/model/push_device_test.dart`.

  group('permissions', () {
    testWidgets('request permission', (tester) async {
      await init();
      check(testBinding.firebaseMessaging.takeRequestPermissionCalls())
        .length.equals(1);
    }, variant: const TargetPlatformVariant({TargetPlatform.android, TargetPlatform.iOS}));
  });

  group('notification message prefetching', () {
    final baseTime = DateTime.utc(2026, 11, 16, 9, 0);

    Future<UpdateMachineTestGlobalStore> createConfiguredStore({
      TestGlobalStoreBackend? backend,
      required bool messageDatabase,
      Account? account,
    }) async {
      final acct = account ?? eg.selfAccount;
      final store = UpdateMachineTestGlobalStore(
        backend: backend,
        accounts: [acct],
        boolGlobalSettings: {BoolGlobalSetting.messageDatabase: messageDatabase},
      );
      await store.pushKeys.perAccount(acct.id).insertPushKey(
        eg.pushKey(account: acct).toCompanion(false));
      return store;
    }

    void setupNotifTestEnvironment() {
      addTearDown(testBinding.reset);
      BackoffMachine.debugDuration = const Duration(seconds: 1);
      addTearDown(() => BackoffMachine.debugDuration = null);
      Presence.debugEnable = false;
      addTearDown(() => Presence.debugEnable = true);
      PushDeviceManager.debugAutoPause = true;
      addTearDown(() => PushDeviceManager.debugAutoPause = false);
      testBinding.packageInfoResult = eg.packageInfo();
      testBinding.firebaseMessagingInitialToken = '012abc';
      addTearDown(NotificationService.debugReset);
      NotificationService.debugBackgroundIsolateIsLive = false;
    }

    test('does not prefetch when BoolGlobalSetting.messageDatabase is false', () =>
      runWithAvatarHttp(() => awaitFakeAsync(initialTime: baseTime, (async) async {
        setupNotifTestEnvironment();
        final stream = eg.stream(streamId: 10, name: 'general');
        final globalStore = await createConfiguredStore(messageDatabase: false);
        testBinding.customGlobalStore = globalStore;
        globalStore.prepareRegisterQueueResponse = (conn) => conn.prepare(
          json: _snapshotToJson(eg.initialSnapshot(
            queueId: 'q1',
            lastEventId: 1,
            maxMessageId: 100,
            streams: [stream],
            subscriptions: [eg.subscription(stream)],
          )),
        );
        final store = await globalStore.perAccount(eg.selfAccount.id);
        final connection = store.connection as FakeApiConnection;
        async.elapse(Duration.zero);
        connection.takeRequests();

        await NotificationService.instance.start();
        final notifiedMsg = eg.streamMessage(
          id: 105,
          stream: stream,
          topic: 'deploy',
          content: '<p>Ship it</p>',
        );
        final fcm = await _encodeFcmForStore(
          globalStore,
          notifPayloadNewMessage(notifiedMsg, streamName: stream.name),
        );
        testBinding.firebaseMessaging.onMessage.add(fcm);
        async.flushMicrotasks();

        // Notification displayed, zero API requests made.
        check(testBinding.androidNotificationHost.takeNotifyCalls()).isNotEmpty();
        check(connection.takeRequests()).isEmpty();
        check(globalStore.backend.debugMessageDatabase).isNull();
      })));

    test('foreground notification prefetches messages without delaying display, enabling offline open', () =>
      runWithAvatarHttp(() => awaitFakeAsync(initialTime: baseTime, (async) async {
        setupNotifTestEnvironment();
        final stream = eg.stream(streamId: 10, name: 'general');
        final globalStore = await createConfiguredStore(messageDatabase: true);
        testBinding.customGlobalStore = globalStore;
        globalStore.prepareRegisterQueueResponse = (conn) => conn.prepare(
          json: _snapshotToJson(eg.initialSnapshot(
            queueId: 'q1',
            lastEventId: 1,
            maxMessageId: 100,
            streams: [stream],
            subscriptions: [eg.subscription(stream)],
          )),
        );
        final store = await globalStore.perAccount(eg.selfAccount.id);
        final connection = store.connection as FakeApiConnection;
        async.elapse(Duration.zero);
        connection.takeRequests();

        await NotificationService.instance.start();

        final m1 = eg.streamMessage(id: 101, stream: stream, topic: 'deploy', content: '<p>Context 1</p>');
        final m2 = eg.streamMessage(id: 102, stream: stream, topic: 'deploy', content: '<p>Context 2</p>');
        final m3 = eg.streamMessage(id: 105, stream: stream, topic: 'deploy', content: '<p>Ping!</p>');

        // Delay getMessages by 2 seconds to verify OS notification posts immediately.
        connection.prepare(
          delay: const Duration(seconds: 2),
          json: eg.newestGetMessagesResult(
            foundOldest: true,
            messages: [m1, m2, m3],
          ).toJson()..['anchor'] = 105,
        );

        final fcm = await _encodeFcmForStore(
          globalStore,
          notifPayloadNewMessage(m3, streamName: stream.name),
        );
        testBinding.firebaseMessaging.onMessage.add(fcm);
        async.flushMicrotasks();

        // Notification is shown immediately before the 2s getMessages response arrives.
        check(testBinding.androidNotificationHost.takeNotifyCalls()).length.equals(2);
        final req = connection.takeRequests().single as http.Request;
        check(req.url.path).equals('/api/v1/messages');
        check(req.url.queryParameters['anchor']).equals('105');
        check(req.url.queryParameters['num_before'])
          .equals(kNotificationPrefetchBefore.toString());
        check(req.url.queryParameters['num_after'])
          .equals(kNotificationPrefetchAfter.toString());

        // Let the prefetch complete and commit to SQLite.
        async.elapse(const Duration(seconds: 2));
        await globalStore.backend.messageDbWriterForAccount(eg.selfAccount.id).drainForTesting();
        async.flushMicrotasks();

        // Now go offline and open the notified conversation anchored at 105.
        connection.clearPreparedResponses();
        connection.prepare(httpException: const SocketException('offline'));
        final view = MessageListView.init(
          store: store,
          narrow: TopicNarrow(stream.streamId, TopicName('deploy')),
          anchor: const NumericAnchor(105),
        );
        unawaited(view.fetchInitial());
        async.elapse(Duration.zero);

        check(view.fetched).isTrue();
        check(view.messages.map((m) => m.id)).deepEquals([101, 102, 105]);
        view.dispose();
      })));

    test('prefetches preceding context when MessageEvent arrived first, then skips once covered', () =>
      runWithAvatarHttp(() => awaitFakeAsync(initialTime: baseTime, (async) async {
        setupNotifTestEnvironment();
        final stream = eg.stream(streamId: 10, name: 'general');
        final globalStore = await createConfiguredStore(messageDatabase: true);
        testBinding.customGlobalStore = globalStore;
        globalStore.prepareRegisterQueueResponse = (conn) => conn.prepare(
          json: _snapshotToJson(eg.initialSnapshot(
            queueId: 'q1',
            lastEventId: 1,
            maxMessageId: 100,
            streams: [stream],
            subscriptions: [eg.subscription(stream)],
          )),
        );
        final store = await globalStore.perAccount(eg.selfAccount.id);
        final connection = store.connection as FakeApiConnection;
        async.elapse(Duration.zero);
        connection.takeRequests();

        await NotificationService.instance.start();

        final mOld = eg.streamMessage(id: 90, stream: stream, topic: 'deploy', content: '<p>Earlier</p>');
        final m105 = eg.streamMessage(id: 105, stream: stream, topic: 'deploy', content: '<p>Mention</p>');

        // MessageEvent(105) arrives first on the event queue (opening only [105, ∞)).
        await store.handleEvent(eg.messageEvent(m105));
        await globalStore.backend.messageDbWriterForAccount(eg.selfAccount.id).drainForTesting();

        // Notification for 105 arrives: because preceding context (< 105) is not covered,
        // it still prefetches and learns mOld (90) + foundOldest.
        connection.prepare(
          json: eg.newestGetMessagesResult(
            foundOldest: true,
            messages: [mOld, m105],
          ).toJson()..['anchor'] = 105,
        );
        testBinding.firebaseMessaging.onMessage.add(await _encodeFcmForStore(
          globalStore,
          notifPayloadNewMessage(m105, streamName: stream.name),
        ));
        async.elapse(Duration.zero);
        await globalStore.backend.messageDbWriterForAccount(eg.selfAccount.id).drainForTesting();
        check(connection.takeRequests()).length.equals(1);
        check(store.messages.keys).contains(90);

        // Now m106 arrives via MessageEvent in the same fully-covered topic;
        // a notification for 106 needs zero network requests.
        final m106 = eg.streamMessage(id: 106, stream: stream, topic: 'deploy', content: '<p>Followup</p>');
        await store.handleEvent(eg.messageEvent(m106));
        await globalStore.backend.messageDbWriterForAccount(eg.selfAccount.id).drainForTesting();

        testBinding.firebaseMessaging.onMessage.add(await _encodeFcmForStore(
          globalStore,
          notifPayloadNewMessage(m106, streamName: stream.name),
        ));
        async.elapse(Duration.zero);
        check(connection.takeRequests()).isEmpty();
      })));

    test('background notification when store unloaded persists to DB for offline cold start', () =>
      runWithAvatarHttp(() => awaitFakeAsync(initialTime: baseTime, (async) async {
        setupNotifTestEnvironment();
        final backend = TestGlobalStoreBackend();
        addTearDown(backend.closeMessageDb);
        final stream = eg.stream(streamId: 10, name: 'general');

        // Session 1: User opens app online; snapshot + MessageDatabase epoch 1 are saved.
        final session1Global = await createConfiguredStore(
          backend: backend,
          messageDatabase: true,
        );
        final mEarly = eg.streamMessage(id: 95, stream: stream, topic: 'other', content: '<p>Other</p>');
        session1Global.prepareRegisterQueueResponse = (conn) => conn.prepare(
          json: _snapshotToJson(eg.initialSnapshot(
            queueId: 'q1',
            lastEventId: 1,
            maxMessageId: 100,
            streams: [stream],
            subscriptions: [eg.subscription(stream)],
          )),
        );
        final session1Store = await session1Global.perAccount(eg.selfAccount.id);
        async.elapse(Duration.zero);
        // Open channel:10 interval [101, ∞) in epoch 1 via an event at id 101,
        // to also verify that post-watermark background prefetch closes it on cold start!
        final m101 = eg.streamMessage(id: 101, stream: stream, topic: 'other', content: '<p>At 101</p>');
        final raw101 = jsonDecode(jsonEncode(eg.messageEvent(m101))) as Map<String, dynamic>;
        raw101['id'] = 3;
        (session1Store.connection as FakeApiConnection).prepare(
          json: {'events': [raw101], 'queue_id': 'q1'},
        );
        session1Store.updateMachine!.debugAdvanceLoop();
        async.elapse(Duration.zero);
        await backend.messageDbWriterForAccount(eg.selfAccount.id).drainForTesting();
        check(mEarly.id).equals(95);
        session1Global.dispose();

        // Session 2: App is terminated (no PerAccountStore loaded). Background FCM arrives
        // for message 150 in #general > deploy (while e.g. message 120 in #general > other
        // happened on the server without being fetched).
        final bgGlobal = await createConfiguredStore(
          backend: backend,
          messageDatabase: true,
        );
        testBinding.customGlobalStore = bgGlobal;
        check(bgGlobal.perAccountSync(eg.selfAccount.id)).isNull();

        await NotificationService.instance.start();

        final m148 = eg.streamMessage(id: 148, stream: stream, topic: 'deploy', content: '<p>Step 1</p>');
        final m149 = eg.streamMessage(id: 149, stream: stream, topic: 'deploy', content: '<p>Step 2</p>');
        final m150 = eg.streamMessage(
          id: 150,
          stream: stream,
          topic: 'deploy',
          content: '<p>UniqueOfflineToken42</p>',
        );

        final bgConn = bgGlobal.apiConnectionFromAccount(eg.selfAccount) as FakeApiConnection;
        bgConn.prepare(
          json: eg.newestGetMessagesResult(
            foundOldest: true,
            messages: [m148, m149, m150],
          ).toJson()..['anchor'] = 150,
        );

        final fcm = await _encodeFcmForStore(
          bgGlobal,
          notifPayloadNewMessage(m150, streamName: stream.name),
        );
        testBinding.firebaseMessaging.onBackgroundMessage.add(fcm);
        async.elapse(Duration.zero);
        await backend.messageDbWriterForAccount(eg.selfAccount.id).drainForTesting();
        check(testBinding.androidNotificationHost.takeNotifyCalls()).length.equals(2);
        check(bgConn.takeRequests()).length.equals(1);

        // Duplicate background notification for 150 skips network (already covered in DB!).
        testBinding.firebaseMessaging.onBackgroundMessage.add(fcm);
        async.elapse(Duration.zero);
        await backend.messageDbWriterForAccount(eg.selfAccount.id).drainForTesting();
        check(bgConn.takeRequests()).isEmpty();

        testBinding.customGlobalStore = null;
        bgGlobal.dispose();

        // Session 3: User goes OFFLINE in the subway and cold-starts the app by tapping
        // the notification!
        final coldOfflineGlobal = await createConfiguredStore(
          backend: backend,
          messageDatabase: true,
        );
        testBinding.customGlobalStore = coldOfflineGlobal;
        coldOfflineGlobal.expectedLoad = ExpectedLoad.persisted;
        coldOfflineGlobal.prepareResumedPollResponse = (conn) =>
          conn.prepare(httpException: const SocketException('offline'));

        final offlineStore = await coldOfflineGlobal.perAccount(eg.selfAccount.id);
        final offlineConn = offlineStore.connection as FakeApiConnection;
        async.elapse(Duration.zero);
        offlineConn.takeRequests();

        // Verify channel:10's old open interval [101, ∞) was closed at highWater (101)
        // rather than falsely claiming [101, 150] (which would miss message 120 in 'other')!
        final channelChains = offlineStore.debugCoverage.chains(
          CoverageKeys.channel(stream.streamId));
        check(channelChains.single.isOpen).isFalse();
        check(channelChains.single.hi).equals(101);

        // Open MessageListView for #general > deploy anchored at 150 while completely offline!
        offlineConn.clearPreparedResponses();
        offlineConn.prepare(httpException: const SocketException('offline'));
        final view = MessageListView.init(
          store: offlineStore,
          narrow: TopicNarrow(stream.streamId, TopicName('deploy')),
          anchor: const NumericAnchor(150),
        );
        unawaited(view.fetchInitial());
        async.elapse(Duration.zero);

        check(view.fetched).isTrue();
        check(view.messages.map((m) => m.id)).deepEquals([148, 149, 150]);

        // Offline FTS search also finds the background-prefetched notification message!
        final searchRes = await offlineStore.searchSavedMessages(
          query: 'UniqueOfflineToken42',
          limit: 20,
        );
        check(searchRes).isNotNull();
        check(searchRes!.messages.map((m) => m.id)).deepEquals([150]);
        view.dispose();
      })));

    test('background DM notification and legacy plaintext notification prefetch for offline cold start', () =>
      runWithAvatarHttp(() => awaitFakeAsync(initialTime: baseTime, (async) async {
        setupNotifTestEnvironment();
        final backend = TestGlobalStoreBackend();
        addTearDown(backend.closeMessageDb);
        final legacyAccount = eg.selfAccount.copyWith(zulipFeatureLevel: 467);

        // Session 1: Initialize account in MessageDatabase.
        final session1Global = await createConfiguredStore(
          backend: backend,
          messageDatabase: true,
          account: legacyAccount,
        );
        session1Global.prepareRegisterQueueResponse = (conn) => conn.prepare(
          json: _snapshotToJson(eg.initialSnapshot(
            zulipFeatureLevel: 467,
            queueId: 'q1',
            lastEventId: 1,
            maxMessageId: 200,
            realmUsers: [eg.selfUser, eg.otherUser],
          )),
        );
        await session1Global.perAccount(legacyAccount.id);
        async.elapse(Duration.zero);
        await backend.messageDbWriterForAccount(legacyAccount.id).drainForTesting();
        session1Global.dispose();

        // Session 2: Unloaded background legacy plaintext DM notification arrives.
        final bgGlobal = await createConfiguredStore(
          backend: backend,
          messageDatabase: true,
          account: legacyAccount,
        );
        testBinding.customGlobalStore = bgGlobal;
        await NotificationService.instance.start();

        final dm1 = eg.dmMessage(id: 210, from: eg.otherUser, to: [eg.selfUser], content: '<p>Hey</p>');
        final dm2 = eg.dmMessage(id: 211, from: eg.otherUser, to: [eg.selfUser], content: '<p>Are you offline?</p>');
        final bgConn = bgGlobal.apiConnectionFromAccount(legacyAccount) as FakeApiConnection;
        bgConn.prepare(
          json: eg.newestGetMessagesResult(
            foundOldest: true,
            messages: [dm1, dm2],
          ).toJson()..['anchor'] = 211,
        );

        final legacyFcm = await _encodeFcmForStore(
          bgGlobal,
          legacyMessageFcmMessage(dm2, account: legacyAccount),
        );
        testBinding.firebaseMessaging.onBackgroundMessage.add(legacyFcm);
        async.elapse(Duration.zero);
        await backend.messageDbWriterForAccount(legacyAccount.id).drainForTesting();
        check(bgConn.takeRequests()).length.equals(1);

        testBinding.customGlobalStore = null;
        bgGlobal.dispose();

        // Session 3: Offline cold start opens the DM conversation from cache.
        final coldGlobal = await createConfiguredStore(
          backend: backend,
          messageDatabase: true,
          account: legacyAccount,
        );
        testBinding.customGlobalStore = coldGlobal;
        coldGlobal.expectedLoad = ExpectedLoad.persisted;
        coldGlobal.prepareResumedPollResponse = (conn) =>
          conn.prepare(httpException: const SocketException('offline'));

        final offlineStore = await coldGlobal.perAccount(legacyAccount.id);
        final offlineConn = offlineStore.connection as FakeApiConnection;
        async.elapse(Duration.zero);
        offlineConn.takeRequests();

        offlineConn.clearPreparedResponses();
        offlineConn.prepare(httpException: const SocketException('offline'));
        final view = MessageListView.init(
          store: offlineStore,
          narrow: DmNarrow.withUser(eg.otherUser.userId, selfUserId: legacyAccount.userId),
          anchor: const NumericAnchor(211),
        );
        unawaited(view.fetchInitial());
        async.elapse(Duration.zero);

        check(view.fetched).isTrue();
        check(view.messages.map((m) => m.id)).deepEquals([210, 211]);
        view.dispose();
      })));

    test('coalesces burst notifications in same conversation and tolerates network failure', () =>
      runWithAvatarHttp(() => awaitFakeAsync(initialTime: baseTime, (async) async {
        setupNotifTestEnvironment();
        final stream = eg.stream(streamId: 10, name: 'general');
        final globalStore = await createConfiguredStore(messageDatabase: true);
        testBinding.customGlobalStore = globalStore;
        globalStore.prepareRegisterQueueResponse = (conn) => conn.prepare(
          json: _snapshotToJson(eg.initialSnapshot(
            queueId: 'q1',
            lastEventId: 1,
            maxMessageId: 100,
            streams: [stream],
            subscriptions: [eg.subscription(stream)],
          )),
        );
        final store = await globalStore.perAccount(eg.selfAccount.id);
        final connection = store.connection as FakeApiConnection;
        async.elapse(Duration.zero);
        connection.takeRequests();

        await NotificationService.instance.start();

        final m150 = eg.streamMessage(id: 150, stream: stream, topic: 'burst', content: '<p>First</p>');
        final m151 = eg.streamMessage(id: 151, stream: stream, topic: 'burst', content: '<p>Second</p>');

        // First response takes 500ms and already includes both 150 and 151 (via numAfter: 20).
        connection.prepare(
          delay: const Duration(milliseconds: 500),
          json: eg.newestGetMessagesResult(
            foundOldest: true,
            messages: [m150, m151],
          ).toJson()..['anchor'] = 150,
        );

        // Both notifications arrive while the first fetch is in flight.
        testBinding.firebaseMessaging.onMessage.add(await _encodeFcmForStore(
          globalStore,
          notifPayloadNewMessage(m150, streamName: stream.name),
        ));
        testBinding.firebaseMessaging.onMessage.add(await _encodeFcmForStore(
          globalStore,
          notifPayloadNewMessage(m151, streamName: stream.name),
        ));
        async.elapse(const Duration(milliseconds: 600));
        await globalStore.backend.messageDbWriterForAccount(eg.selfAccount.id).drainForTesting();

        // Coalesced into a single getMessages request; both messages stored!
        check(connection.takeRequests()).length.equals(1);
        check(store.messages.keys).contains(150);
        check(store.messages.keys).contains(151);

        // Now test a network failure on another topic: notification displays, DB stays active.
        final mFail = eg.streamMessage(id: 160, stream: stream, topic: 'offline-topic', content: '<p>Fail</p>');
        connection.prepare(httpException: const SocketException('network down'));
        testBinding.androidNotificationHost.takeNotifyCalls();
        testBinding.firebaseMessaging.onMessage.add(await _encodeFcmForStore(
          globalStore,
          notifPayloadNewMessage(mFail, streamName: stream.name),
        ));
        async.elapse(Duration.zero);
        check(testBinding.androidNotificationHost.takeNotifyCalls()).length.equals(2);
        check(store.dbActive).isTrue();
      })));

    test('IsolateNameServer port forwarding delegates prefetch and falls back on dead port', () async {
      setupNotifTestEnvironment();
      final stream = eg.stream(streamId: 10, name: 'general');
      final globalStore = await createConfiguredStore(messageDatabase: true);
      addTearDown(globalStore.backend.closeMessageDb);
      testBinding.customGlobalStore = globalStore;
      globalStore.prepareRegisterQueueResponse = (conn) => conn.prepare(
        json: _snapshotToJson(eg.initialSnapshot(
          queueId: 'q1',
          lastEventId: 1,
          maxMessageId: 100,
          streams: [stream],
          subscriptions: [eg.subscription(stream)],
        )),
      );
      final store = await globalStore.perAccount(eg.selfAccount.id);
      final connection = store.connection as FakeApiConnection;
      await Future<void>.delayed(Duration.zero);
      connection.takeRequests();

      NotificationService.registerMainIsolatePrefetchPort();
      final port = IsolateNameServer.lookupPortByName('zulip_notification_prefetch_main_v1');
      check(port).isNotNull();

      final m110 = eg.streamMessage(id: 110, stream: stream, topic: 'ipc', content: '<p>Via port</p>');
      connection.prepare(
        json: eg.newestGetMessagesResult(
          foundOldest: true,
          messages: [m110],
        ).toJson()..['anchor'] = 110,
      );

      final handled = await NotificationService.forwardPrefetchToPort(
        port!,
        notifPayloadNewMessage(m110, streamName: stream.name),
        eg.selfAccount,
      );
      check(handled).isTrue();
      check(store.messages.keys).contains(110);

      // Dead/closed port returns false after ack timeout.
      final deadPort = ReceivePort();
      final deadSendPort = deadPort.sendPort;
      deadPort.close();
      final deadHandled = await NotificationService.forwardPrefetchToPort(
        deadSendPort,
        notifPayloadNewMessage(m110, streamName: stream.name),
        eg.selfAccount,
        ackTimeout: const Duration(milliseconds: 50),
      );
      check(deadHandled).isFalse();

      // Port that acks promptly returns true even if 'done' never arrives,
      // preventing a duplicate unloaded prefetch on slow main-isolate fetches.
      final ackOnlyPort = ReceivePort();
      addTearDown(ackOnlyPort.close);
      ackOnlyPort.listen((raw) {
        final replyPort = (raw as Map<Object?, Object?>)['replyPort'] as SendPort;
        replyPort.send('ack');
      });
      final ackHandled = await NotificationService.forwardPrefetchToPort(
        ackOnlyPort.sendPort,
        notifPayloadNewMessage(m110, streamName: stream.name),
        eg.selfAccount,
        doneTimeout: const Duration(milliseconds: 50),
      );
      check(ackHandled).isTrue();
    });

    test('background notification falls back to unloaded DB prefetch when IsolateNameServer holds a dead port', () =>
      runWithAvatarHttp(() => awaitFakeAsync(initialTime: baseTime, (async) async {
        setupNotifTestEnvironment();
        final stream = eg.stream(streamId: 10, name: 'general');
        final backend = TestGlobalStoreBackend();
        addTearDown(backend.closeMessageDb);

        // Session 1: Initialize account in MessageDatabase.
        final session1Global = await createConfiguredStore(
          backend: backend,
          messageDatabase: true,
        );
        session1Global.prepareRegisterQueueResponse = (conn) => conn.prepare(
          json: _snapshotToJson(eg.initialSnapshot(
            queueId: 'q1',
            lastEventId: 1,
            maxMessageId: 100,
            streams: [stream],
            subscriptions: [eg.subscription(stream)],
          )),
        );
        await session1Global.perAccount(eg.selfAccount.id);
        async.elapse(Duration.zero);
        await backend.messageDbWriterForAccount(eg.selfAccount.id).drainForTesting();
        session1Global.dispose();

        // Simulate a cached Android OS process after MainActivity was destroyed
        // without unregistering its ReceivePort, then an FCM background isolate runs.
        final bgGlobal = await createConfiguredStore(
          backend: backend,
          messageDatabase: true,
        );
        testBinding.customGlobalStore = bgGlobal;
        await NotificationService.instance.start();
        NotificationService.debugIsMainIsolate = false;

        final deadPort = ReceivePort();
        IsolateNameServer.removePortNameMapping('zulip_notification_prefetch_main_v1');
        IsolateNameServer.registerPortWithName(
          deadPort.sendPort,
          'zulip_notification_prefetch_main_v1',
        );
        deadPort.close();
        addTearDown(() => IsolateNameServer.removePortNameMapping('zulip_notification_prefetch_main_v1'));

        final m175 = eg.streamMessage(
          id: 175,
          stream: stream,
          topic: 'dead-port',
          content: '<p>Recovered after dead port</p>',
        );
        final bgConn = bgGlobal.apiConnectionFromAccount(eg.selfAccount) as FakeApiConnection;
        bgConn.prepare(
          json: eg.newestGetMessagesResult(
            foundOldest: true,
            messages: [m175],
          ).toJson()..['anchor'] = 175,
        );

        final notifPayload = notifPayloadNewMessage(m175, streamName: stream.name);
        final fcm = await _encodeFcmForStore(bgGlobal, notifPayload);
        testBinding.firebaseMessaging.onBackgroundMessage.add(fcm);

        // Advance past the 2.5s ack timeout so forwarding gives up and unloaded prefetch runs.
        async.elapse(const Duration(seconds: 3));
        await backend.messageDbWriterForAccount(eg.selfAccount.id).drainForTesting();

        check(bgConn.takeRequests()).length.equals(1);
        check(await testBinding.imageDiskCache.get(
          eg.selfAccount.id, notifPayload.senderAvatarUrl)).isNotNull();

        testBinding.customGlobalStore = null;
        bgGlobal.dispose();

        // Cold-start offline and verify message 175 is immediately available!
        final offlineGlobal = await createConfiguredStore(
          backend: backend,
          messageDatabase: true,
        );
        testBinding.customGlobalStore = offlineGlobal;
        offlineGlobal.expectedLoad = ExpectedLoad.persisted;
        offlineGlobal.prepareResumedPollResponse = (conn) =>
          conn.prepare(httpException: const SocketException('offline'));
        final offlineStore = await offlineGlobal.perAccount(eg.selfAccount.id);
        final offlineConn = offlineStore.connection as FakeApiConnection;
        async.elapse(Duration.zero);
        offlineConn.clearPreparedResponses();
        offlineConn.prepare(httpException: const SocketException('offline'));

        final view = MessageListView.init(
          store: offlineStore,
          narrow: TopicNarrow(stream.streamId, TopicName('dead-port')),
          anchor: const NumericAnchor(175),
        );
        unawaited(view.fetchInitial());
        async.elapse(Duration.zero);
        check(view.fetched).isTrue();
        check(view.messages.map((m) => m.id)).deepEquals([175]);
        view.dispose();
      })));

    test('stalled avatar HTTP request times out without blocking notification display', () =>
      awaitFakeAsync(initialTime: baseTime, (async) async {
        final stalledClient = http_testing.MockClient((_) => Completer<http.Response>().future);
        await http.runWithClient(() async {
          setupNotifTestEnvironment();
          final stream = eg.stream(streamId: 10, name: 'general');
          final globalStore = await createConfiguredStore(messageDatabase: false);
          testBinding.customGlobalStore = globalStore;
          await NotificationService.instance.start();

          final msg = eg.streamMessage(id: 180, stream: stream, topic: 'avatar-stall');
          final fcm = await _encodeFcmForStore(
            globalStore,
            notifPayloadNewMessage(msg, streamName: stream.name),
          );
          testBinding.firebaseMessaging.onMessage.add(fcm);
          async.elapse(const Duration(seconds: 5));

          check(testBinding.androidNotificationHost.takeNotifyCalls()).length.equals(2);
        }, () => stalledClient);
      }));

    test('background notification for newly created private channel survives offline cold start and >24h snapshot replacement', () =>
      runWithAvatarHttp(() => awaitFakeAsync(
        initialTime: baseTime,
        flushTimeout: const Duration(days: 3),
        (async) async {
        setupNotifTestEnvironment();
        final general = eg.stream(streamId: 10, name: 'general');
        final goCassini = eg.stream(
          streamId: 99,
          name: 'GoCassini',
          inviteOnly: true,
          historyPublicToSubscribers: false,
        );
        final backend = TestGlobalStoreBackend();
        addTearDown(backend.closeMessageDb);

        // Session 1 (Day 0): App runs before #GoCassini exists.
        final session1Global = await createConfiguredStore(
          backend: backend,
          messageDatabase: true,
        );
        session1Global.prepareRegisterQueueResponse = (conn) => conn.prepare(
          json: _snapshotToJson(eg.initialSnapshot(
            queueId: 'q1',
            lastEventId: 1,
            maxMessageId: 100,
            streams: [general],
            subscriptions: [eg.subscription(general)],
          )),
        );
        await session1Global.perAccount(eg.selfAccount.id);
        async.elapse(Duration.zero);
        await backend.messageDbWriterForAccount(eg.selfAccount.id).drainForTesting();
        session1Global.dispose();

        // 2 hours later: #GoCassini > Gadget receives a message and push notification
        // while the app is terminated.
        async.elapse(const Duration(hours: 2));
        final bgGlobal = await createConfiguredStore(
          backend: backend,
          messageDatabase: true,
        );
        testBinding.customGlobalStore = bgGlobal;
        await NotificationService.instance.start();
        NotificationService.debugIsMainIsolate = false;

        final m201 = eg.streamMessage(
          id: 201,
          stream: goCassini,
          topic: 'Gadget',
          content: '<p>Context before mention</p>',
        );
        final m202 = eg.streamMessage(
          id: 202,
          stream: goCassini,
          topic: 'Gadget',
          content: '<p>CassiniOfflineMentionToken</p>',
          flags: [MessageFlag.mentioned],
        );
        final bgConn = bgGlobal.apiConnectionFromAccount(eg.selfAccount) as FakeApiConnection;
        bgConn.prepare(
          json: eg.newestGetMessagesResult(
            foundOldest: true,
            messages: [m201, m202],
          ).toJson()..['anchor'] = 202,
        );

        final fcm = await _encodeFcmForStore(
          bgGlobal,
          notifPayloadNewMessage(m202, streamName: goCassini.name),
        );
        testBinding.firebaseMessaging.onBackgroundMessage.add(fcm);
        async.elapse(Duration.zero);
        await backend.messageDbWriterForAccount(eg.selfAccount.id).drainForTesting();
        check(bgConn.takeRequests()).length.equals(1);
        testBinding.customGlobalStore = null;
        bgGlobal.dispose();

        // Phase A: Cold-start completely OFFLINE (#GoCassini is not in the persisted snapshot yet!).
        final offlineGlobal = await createConfiguredStore(
          backend: backend,
          messageDatabase: true,
        );
        testBinding.customGlobalStore = offlineGlobal;
        offlineGlobal.expectedLoad = ExpectedLoad.persisted;
        offlineGlobal.prepareResumedPollResponse = (conn) =>
          conn.prepare(httpException: const SocketException('offline'));
        final offlineStore = await offlineGlobal.perAccount(eg.selfAccount.id);
        final offlineConn = offlineStore.connection as FakeApiConnection;
        async.elapse(const Duration(milliseconds: 10));
        offlineConn.takeRequests();

        check(offlineStore.streams[goCassini.streamId]).isNull();
        offlineConn.clearPreparedResponses();
        offlineConn.prepare(httpException: const SocketException('offline'));
        final view1 = MessageListView.init(
          store: offlineStore,
          narrow: TopicNarrow(goCassini.streamId, TopicName('Gadget')),
          anchor: const NumericAnchor(202),
        );
        unawaited(view1.fetchInitial());
        async.elapse(Duration.zero);
        check(view1.fetched).isTrue();
        check(view1.messages.map((m) => m.id)).deepEquals([201, 202]);

        final search1 = await offlineStore.searchSavedMessages(
          query: 'CassiniOfflineMentionToken',
          limit: 20,
        );
        check(search1).isNotNull();
        check(search1!.messages.map((m) => m.id)).deepEquals([202]);
        view1.dispose();
        offlineStore.updateMachine?.dispose();
        testBinding.customGlobalStore = null;
        offlineGlobal.dispose();

        // Phase B (>24h later): User opens app briefly ONLINE (>24h persisted load followed
        // immediately by /register replacement with protected-history #GoCassini), then goes
        // offline without opening #GoCassini > Gadget first!
        async.elapse(const Duration(days: 2));
        final onlineThenOfflineGlobal = await createConfiguredStore(
          backend: backend,
          messageDatabase: true,
        );
        testBinding.customGlobalStore = onlineThenOfflineGlobal;
        onlineThenOfflineGlobal.expectedLoad = ExpectedLoad.persistedReplaced;
        onlineThenOfflineGlobal.prepareRegisterQueueResponse = (conn) => conn.prepare(
          json: _snapshotToJson(eg.initialSnapshot(
            queueId: 'q2',
            lastEventId: 10,
            maxMessageId: 202,
            streams: [general, goCassini],
            subscriptions: [eg.subscription(general), eg.subscription(goCassini)],
          )),
        );
        await onlineThenOfflineGlobal.perAccount(eg.selfAccount.id);
        // Let _replaceStoreImmediately complete /register and initMessageDbFromRegister.
        async.elapse(const Duration(milliseconds: 50));
        await backend.messageDbWriterForAccount(eg.selfAccount.id).drainForTesting();
        async.elapse(Duration.zero);

        final replacedStore = onlineThenOfflineGlobal.perAccountSync(eg.selfAccount.id)!;
        check(replacedStore.queueId).equals('q2');
        final replacedConn = replacedStore.connection as FakeApiConnection;
        replacedConn.clearPreparedResponses();
        replacedConn.prepare(httpException: const SocketException('offline'));

        final view2 = MessageListView.init(
          store: replacedStore,
          narrow: TopicNarrow(goCassini.streamId, TopicName('Gadget')),
          anchor: const NumericAnchor(202),
        );
        unawaited(view2.fetchInitial());
        async.elapse(Duration.zero);
        check(view2.fetched).isTrue();
        check(view2.messages.map((m) => m.id)).deepEquals([201, 202]);
        view2.dispose();
        replacedStore.updateMachine?.dispose();
        testBinding.customGlobalStore = null;
        onlineThenOfflineGlobal.dispose();
      })));

    test('online connect and poll recovery prefetch recent uncovered unread DMs, mentions, and followed topics', () =>
      awaitFakeAsync(initialTime: baseTime, (async) async {
        UpdateMachine.debugEnableFetchEmojiData = false;
        addTearDown(() => UpdateMachine.debugEnableFetchEmojiData = true);
        UpdateMachine.debugEnablePrefetchUnreadNotifications = true;
        Presence.debugEnable = false;
        addTearDown(() => Presence.debugEnable = true);

        final general = eg.stream(streamId: 10, name: 'general');
        final alerts = eg.stream(streamId: 11, name: 'alerts');
        final global = eg.globalStore();
        addTearDown(() async {
          await global.backend.closeMessageDb();
          global.dispose();
        });
        await global.settings.setBool(BoolGlobalSetting.messageDatabase, true);
        await global.insertAccount(eg.selfAccount.toCompanion(false));
        global.useCachedApiConnections = true;
        final conn = global.apiConnectionFromAccount(eg.selfAccount) as FakeApiConnection;

        final dmMsg1 = eg.dmMessage(id: 249, from: eg.otherUser, to: [eg.selfUser], content: '<p>Earlier DM</p>');
        final dmMsg2 = eg.dmMessage(id: 250, from: eg.otherUser, to: [eg.selfUser], content: '<p>Unread DM</p>');
        final mentionCtx = eg.streamMessage(id: 301, stream: general, topic: 'deploy', content: '<p>Deploy started</p>');
        final mentionMsg = eg.streamMessage(
          id: 302,
          stream: general,
          topic: 'deploy',
          content: '<p>@self check logs</p>',
          flags: [MessageFlag.mentioned],
        );
        final followedCtx = eg.streamMessage(id: 219, stream: alerts, topic: 'pager', content: '<p>CPU spike</p>');
        final followedMsg = eg.streamMessage(id: 220, stream: alerts, topic: 'pager', content: '<p>Still elevated</p>');

        final snap = eg.initialSnapshot(
          queueId: 'q1',
          lastEventId: 10,
          maxMessageId: 302,
          realmUsers: [eg.selfUser, eg.otherUser],
          streams: [general, alerts],
          subscriptions: [eg.subscription(general), eg.subscription(alerts)],
          userTopics: [
            eg.userTopicItem(alerts, 'pager', UserTopicVisibilityPolicy.followed),
          ],
          unreadMsgs: eg.unreadMsgs(
            dms: [UnreadDmSnapshot(otherUserId: eg.otherUser.userId, unreadMessageIds: [250])],
            channels: [
              UnreadChannelSnapshot(streamId: general.streamId, topic: TopicName('deploy'), unreadMessageIds: [302]),
              UnreadChannelSnapshot(streamId: alerts.streamId, topic: TopicName('pager'), unreadMessageIds: [220]),
              // Unfollowed, non-mentioned channel unread — must NOT be prefetched.
              UnreadChannelSnapshot(streamId: general.streamId, topic: TopicName('chatter'), unreadMessageIds: [290]),
            ],
            mentions: [302],
          ),
        );

        // 1. /register
        conn.prepare(json: _snapshotToJson(snap));
        // 2. initial getEvents poll
        conn.prepare(
          delay: const Duration(seconds: 30),
          json: {'result': 'success', 'msg': '', 'events': <Object>[], 'queue_id': 'q1'},
        );
        // 3..5. Sequential prefetches ordered descending by sortMessageId: 302 (mention), 250 (DM), 220 (followed).
        conn.prepare(json: eg.newestGetMessagesResult(foundOldest: true, messages: [mentionCtx, mentionMsg]).toJson()..['anchor'] = 302);
        conn.prepare(json: eg.newestGetMessagesResult(foundOldest: true, messages: [dmMsg1, dmMsg2]).toJson()..['anchor'] = 250);
        conn.prepare(json: eg.newestGetMessagesResult(foundOldest: true, messages: [followedCtx, followedMsg]).toJson()..['anchor'] = 220);

        final um = await UpdateMachine.load(global, eg.selfAccount.id, allowPersisted: false);
        um.debugPauseLoop();
        async.elapse(const Duration(milliseconds: 50));
        final writer = global.backend.messageDbWriterForAccount(eg.selfAccount.id);
        await writer.drainForTesting();
        async.elapse(Duration.zero);

        final store = um.store;
        final requests = conn.takeRequests();
        // 1 register + 1 events + 3 getMessages (chatter topic 290 was skipped).
        check(requests).length.equals(5);

        // Verify all 3 conversations (with preceding context!) are available offline,
        // while unfollowed 'chatter' is not cached.
        final dmNarrow = DmNarrow.withUser(eg.otherUser.userId, selfUserId: eg.selfUser.userId);
        final mentionWin = await store.localWindowAsync(
          TopicNarrow(general.streamId, TopicName('deploy')),
          const NumericAnchor(302),
          50,
          20,
          afterFailure: true,
        );
        check(mentionWin).isNotNull();
        check(mentionWin!.messages.map((m) => m.id)).deepEquals([301, 302]);

        final dmWin = await store.localWindowAsync(dmNarrow, const NumericAnchor(250), 50, 20, afterFailure: true);
        check(dmWin).isNotNull();
        check(dmWin!.messages.map((m) => m.id)).deepEquals([249, 250]);

        final followedWin = await store.localWindowAsync(
          TopicNarrow(alerts.streamId, TopicName('pager')),
          const NumericAnchor(220),
          50,
          20,
          afterFailure: true,
        );
        check(followedWin).isNotNull();
        check(followedWin!.messages.map((m) => m.id)).deepEquals([219, 220]);

        check(await store.localWindowAsync(
          TopicNarrow(general.streamId, TopicName('chatter')),
          const NumericAnchor(290),
          50,
          20,
          afterFailure: true,
        )).isNull();

        // Calling maybePrefetchUnreadNotifications again when already covered makes zero HTTP requests.
        await um.maybePrefetchUnreadNotifications();
        check(conn.takeRequests()).isEmpty();

        store.dispose();
      }));

    test('historyLimited unread topic does not abort subsequent followed/global-push prefetches or repeat fetches', () =>
      awaitFakeAsync(initialTime: baseTime, (async) async {
        UpdateMachine.debugEnableFetchEmojiData = false;
        addTearDown(() => UpdateMachine.debugEnableFetchEmojiData = true);
        UpdateMachine.debugEnablePrefetchUnreadNotifications = true;
        Presence.debugEnable = false;
        addTearDown(() => Presence.debugEnable = true);

        final privateTeam = eg.stream(
          streamId: 20,
          name: 'private-team',
          inviteOnly: true,
          historyPublicToSubscribers: false,
        );
        final edible = eg.stream(streamId: 21, name: 'edible');
        final announcements = eg.stream(streamId: 22, name: 'announcements');

        final global = eg.globalStore();
        addTearDown(() async {
          await global.backend.closeMessageDb();
          global.dispose();
        });
        await global.settings.setBool(BoolGlobalSetting.messageDatabase, true);
        await global.insertAccount(eg.selfAccount.toCompanion(false));
        global.useCachedApiConnections = true;
        final conn = global.apiConnectionFromAccount(eg.selfAccount) as FakeApiConnection;

        final privCtx = eg.streamMessage(id: 399, stream: privateTeam, topic: 'standup', content: '<p>Joined</p>');
        final privMsg = eg.streamMessage(
          id: 400,
          stream: privateTeam,
          topic: 'standup',
          content: '<p>@self welcome</p>',
          flags: [MessageFlag.mentioned],
        );
        final opsCtx = eg.streamMessage(id: 349, stream: edible, topic: 'ops', content: '<p>Pool ready</p>');
        final opsMsg = eg.streamMessage(id: 350, stream: edible, topic: 'ops', content: '<p>Deploying runner</p>');
        final annCtx = eg.streamMessage(id: 309, stream: announcements, topic: 'release', content: '<p>RC1</p>');
        final annMsg = eg.streamMessage(id: 310, stream: announcements, topic: 'release', content: '<p>Shipped</p>');

        final snap = eg.initialSnapshot(
          queueId: 'q1',
          lastEventId: 10,
          maxMessageId: 400,
          userSettings: eg.userSettings(enableStreamPushNotifications: true),
          realmUsers: [eg.selfUser, eg.otherUser],
          streams: [privateTeam, edible, announcements],
          subscriptions: [
            eg.subscription(privateTeam, pushNotifications: false),
            eg.subscription(edible, pushNotifications: false),
            // Inherits global enableStreamPushNotifications = true (pushNotifications == null).
            eg.subscription(announcements)..pushNotifications = null,
          ],
          userTopics: [
            eg.userTopicItem(edible, 'ops', UserTopicVisibilityPolicy.followed),
          ],
          unreadMsgs: eg.unreadMsgs(
            channels: [
              UnreadChannelSnapshot(streamId: privateTeam.streamId, topic: TopicName('standup'), unreadMessageIds: [400]),
              UnreadChannelSnapshot(streamId: edible.streamId, topic: TopicName('ops'), unreadMessageIds: [350]),
              UnreadChannelSnapshot(streamId: announcements.streamId, topic: TopicName('release'), unreadMessageIds: [310]),
            ],
            mentions: [400],
          ),
        );

        conn.prepare(json: _snapshotToJson(snap));
        conn.prepare(
          delay: const Duration(seconds: 30),
          json: {'result': 'success', 'msg': '', 'events': <Object>[], 'queue_id': 'q1'},
        );
        // 400 is in a protected-history channel: historyLimited: true with <50 messages!
        conn.prepare(json: eg.newestGetMessagesResult(
          foundOldest: true,
          historyLimited: true,
          messages: [privCtx, privMsg],
        ).toJson()..['anchor'] = 400);
        // Followed topic #edible > ops (350) and global-push-inherited #announcements > release (310) MUST still be prefetched!
        conn.prepare(json: eg.newestGetMessagesResult(foundOldest: true, messages: [opsCtx, opsMsg]).toJson()..['anchor'] = 350);
        conn.prepare(json: eg.newestGetMessagesResult(foundOldest: true, messages: [annCtx, annMsg]).toJson()..['anchor'] = 310);

        final um = await UpdateMachine.load(global, eg.selfAccount.id, allowPersisted: false);
        um.debugPauseLoop();
        async.elapse(const Duration(milliseconds: 50));
        final writer = global.backend.messageDbWriterForAccount(eg.selfAccount.id);
        await writer.drainForTesting();
        async.elapse(Duration.zero);

        final store = um.store;
        check(conn.takeRequests()).length.equals(5);

        final opsWin = await store.localWindowAsync(
          TopicNarrow(edible.streamId, TopicName('ops')),
          const NumericAnchor(350),
          50,
          20,
          afterFailure: true,
        );
        check(opsWin).isNotNull();
        check(opsWin!.messages.map((m) => m.id)).deepEquals([349, 350]);

        final annWin = await store.localWindowAsync(
          TopicNarrow(announcements.streamId, TopicName('release')),
          const NumericAnchor(310),
          50,
          20,
          afterFailure: true,
        );
        check(annWin).isNotNull();
        check(annWin!.messages.map((m) => m.id)).deepEquals([309, 310]);

        // Re-running maybePrefetchUnreadNotifications does NOT re-fetch the historyLimited topic!
        await um.maybePrefetchUnreadNotifications();
        check(conn.takeRequests()).isEmpty();

        store.dispose();
      }));

    test('live MessageEvent in followed topic prefetches context so offline open never shows a 1-message island', () =>
      awaitFakeAsync(initialTime: baseTime, (async) async {
        UpdateMachine.debugEnableFetchEmojiData = false;
        addTearDown(() => UpdateMachine.debugEnableFetchEmojiData = true);
        UpdateMachine.debugEnablePrefetchUnreadNotifications = true;
        Presence.debugEnable = false;
        addTearDown(() => Presence.debugEnable = true);

        final edible = eg.stream(streamId: 21, name: 'edible');
        final global = eg.globalStore();
        addTearDown(() async {
          await global.backend.closeMessageDb();
          global.dispose();
        });
        await global.settings.setBool(BoolGlobalSetting.messageDatabase, true);
        await global.insertAccount(eg.selfAccount.toCompanion(false));
        global.useCachedApiConnections = true;
        final conn = global.apiConnectionFromAccount(eg.selfAccount) as FakeApiConnection;

        final snap = eg.initialSnapshot(
          queueId: 'q1',
          lastEventId: 10,
          maxMessageId: 499,
          realmUsers: [eg.selfUser, eg.otherUser],
          streams: [edible],
          subscriptions: [eg.subscription(edible)],
          userTopics: [
            eg.userTopicItem(edible, 'ops', UserTopicVisibilityPolicy.followed),
          ],
        );

        final ctx1 = eg.streamMessage(id: 498, stream: edible, topic: 'ops', content: '<p>Context 1</p>');
        final ctx2 = eg.streamMessage(id: 499, stream: edible, topic: 'ops', content: '<p>Context 2</p>');
        final liveMsg1 = eg.streamMessage(id: 500, stream: edible, topic: 'ops', content: '<p>New followed message</p>');
        final liveMsg2 = eg.streamMessage(id: 501, stream: edible, topic: 'ops', content: '<p>Follow-up</p>');

        conn.prepare(json: _snapshotToJson(snap));
        // Poll 1 delivers liveMsg1 (500), triggering context prefetch [498, 499, 500].
        conn.prepare(json: {
          'result': 'success',
          'msg': '',
          'events': [eg.messageEvent(liveMsg1).toJson()],
          'queue_id': 'q1',
        });
        // Poll 2 delivers liveMsg2 (501); since 498..500 reached oldest, NO second getMessages is needed!
        conn.prepare(
          delay: const Duration(milliseconds: 100),
          json: {
            'result': 'success',
            'msg': '',
            'events': [eg.messageEvent(liveMsg2).toJson()],
            'queue_id': 'q1',
          },
        );
        // Context prefetch for 500:
        conn.prepare(json: eg.newestGetMessagesResult(
          foundOldest: true,
          messages: [ctx1, ctx2, liveMsg1],
        ).toJson()..['anchor'] = 500);
        // Poll 3 parked:
        conn.prepare(
          delay: const Duration(seconds: 30),
          json: {'result': 'success', 'msg': '', 'events': <Object>[], 'queue_id': 'q1'},
        );

        final um = await UpdateMachine.load(global, eg.selfAccount.id, allowPersisted: false);
        async.elapse(const Duration(milliseconds: 200));
        um.debugPauseLoop();
        final writer = global.backend.messageDbWriterForAccount(eg.selfAccount.id);
        await writer.drainForTesting();
        async.elapse(Duration.zero);

        final store = um.store;
        // Simulate going offline and opening #edible > ops at message 500:
        conn.clearPreparedResponses();
        conn.prepare(httpException: const SocketException('offline'));
        final view = MessageListView.init(
          store: store,
          narrow: TopicNarrow(edible.streamId, TopicName('ops')),
          anchor: const NumericAnchor(500),
        );
        unawaited(view.fetchInitial());
        async.elapse(Duration.zero);
        check(view.fetched).isTrue();
        check(view.anchorFallback).isFalse();
        check(view.messages.map((m) => m.id)).deepEquals([498, 499, 500, 501]);

        view.dispose();
        store.dispose();
      }));

    test('background push waking process during BAD_EVENT_QUEUE_ID reload retries on new store, and active Android notifications recover on reconnect', () =>
      runWithAvatarHttp(() => awaitFakeAsync(initialTime: baseTime, (async) async {
        setupNotifTestEnvironment();
        UpdateMachine.debugEnablePrefetchUnreadNotifications = true;
        Presence.debugEnable = false;
        addTearDown(() => Presence.debugEnable = true);

        final edible = eg.stream(streamId: 21, name: 'edible');
        final backend = TestGlobalStoreBackend();
        addTearDown(backend.closeMessageDb);

        final global = await createConfiguredStore(
          backend: backend,
          messageDatabase: true,
        );
        testBinding.customGlobalStore = global;
        await NotificationService.instance.start();

        // Load initial PerAccountStore + UpdateMachine (simulating app running before sleep).
        final snap1 = eg.initialSnapshot(
          queueId: 'q-expired',
          lastEventId: 10,
          maxMessageId: 590,
          realmUsers: [eg.selfUser, eg.otherUser],
          streams: [edible],
          subscriptions: [eg.subscription(edible)],
        );
        global.prepareRegisterQueueResponse = (conn) => conn.prepare(json: _snapshotToJson(snap1));
        final oldStore = await global.perAccount(eg.selfAccount.id);
        async.elapse(Duration.zero);
        await backend.messageDbWriterForAccount(eg.selfAccount.id).drainForTesting();
        async.elapse(Duration.zero);
        final initConn = oldStore.connection as FakeApiConnection;
        initConn.clearPreparedResponses();

        // oldStore's getMessages takes 100ms, so oldStore.dispose() during _reloadPerAccount aborts/supersedes it!
        initConn.prepare(
          delay: const Duration(milliseconds: 100),
          httpException: const SocketException('aborted by store replacement'),
        );

        final ctxMsg = eg.streamMessage(id: 599, stream: edible, topic: 'ops', content: '<p>Prior context</p>');
        final notifMsg = eg.streamMessage(id: 600, stream: edible, topic: 'ops', content: '<p>Urgent ops update</p>');

        // Prepare replacement store load (allowPersisted: false) triggered by _reloadPerAccount!
        // Even if message 600 was already marked read on desktop (unreadMsgs empty!),
        // both the pending prefetch handoff AND active Android shade notification cover it!
        final snap2 = eg.initialSnapshot(
          queueId: 'q-fresh',
          lastEventId: 20,
          maxMessageId: 600,
          realmUsers: [eg.selfUser, eg.otherUser],
          streams: [edible],
          subscriptions: [eg.subscription(edible)],
        );
        global.prepareRegisterQueueResponse = (conn) {
          conn.prepare(
            delay: const Duration(milliseconds: 50),
            json: _snapshotToJson(snap2),
          );
          unawaited(Future.microtask(() {
            conn.prepare(json: eg.newestGetMessagesResult(
              foundOldest: true,
              messages: [ctxMsg, notifMsg],
            ).toJson()..['anchor'] = 600);
          }));
        };

        final fcm = await _encodeFcmForStore(
          global,
          notifPayloadNewMessage(notifMsg, streamName: edible.name),
        );
        testBinding.firebaseMessaging.onMessage.add(fcm);
        async.flushMicrotasks();

        // Simulate poll waking and receiving BAD_EVENT_QUEUE_ID while notification prefetch is in flight on oldStore!
        oldStore.updateMachine!
          ..debugPrepareLoopError(eg.apiExceptionBadEventQueueId())
          ..debugAdvanceLoop();

        async.elapse(const Duration(milliseconds: 100));
        await backend.messageDbWriterForAccount(eg.selfAccount.id).drainForTesting();
        async.elapse(const Duration(milliseconds: 200));
        await backend.messageDbWriterForAccount(eg.selfAccount.id).drainForTesting();
        async.elapse(Duration.zero);
        final reloadedStore = global.perAccountSync(eg.selfAccount.id)!;
        check(identical(reloadedStore, oldStore)).isFalse();
        await backend.messageDbWriterForAccount(eg.selfAccount.id).drainForTesting();
        async.elapse(Duration.zero);

        // Verify offline open at NumericAnchor(600) has BOTH 599 (context) and 600 (notified message)!
        final reloadConn = reloadedStore.connection as FakeApiConnection;
        reloadConn.clearPreparedResponses();
        reloadConn.prepare(httpException: const SocketException('offline'));
        final view = MessageListView.init(
          store: reloadedStore,
          narrow: TopicNarrow(edible.streamId, TopicName('ops')),
          anchor: const NumericAnchor(600),
        );
        unawaited(view.fetchInitial());
        async.elapse(Duration.zero);
        check(view.fetched).isTrue();
        check(view.anchorFallback).isFalse();
        check(view.messages.map((m) => m.id)).deepEquals([599, 600]);

        view.dispose();
        testBinding.customGlobalStore = null;
        global.dispose();
      })));

    test('direct push displays and prefetches plaintext FCM payload at FL 468+', () =>
      runWithAvatarHttp(() => awaitFakeAsync(initialTime: baseTime, (async) async {
        setupNotifTestEnvironment();
        debugDirectPushNotificationsEnabled = true;
        final channel = eg.stream(streamId: 10, name: 'general');
        final modernAccount = eg.selfAccount.copyWith(zulipFeatureLevel: 501);
        final globalStore = await createConfiguredStore(
          account: modernAccount,
          messageDatabase: true,
        );
        testBinding.customGlobalStore = globalStore;
        globalStore.prepareRegisterQueueResponse = (conn) => conn.prepare(
          json: _snapshotToJson(eg.initialSnapshot(
            zulipFeatureLevel: 501,
            queueId: 'q1',
            lastEventId: 1,
            maxMessageId: 100,
            streams: [channel],
            subscriptions: [eg.subscription(channel)],
          )),
        );
        final store = await globalStore.perAccount(modernAccount.id);
        final connection = store.connection as FakeApiConnection;
        async.elapse(Duration.zero);
        connection.takeRequests();

        await NotificationService.instance.start();
        final notifiedMsg = eg.streamMessage(
          id: 105,
          stream: channel,
          topic: 'deploy',
          content: '<p>Direct push</p>',
        );
        connection.prepare(
          json: eg.newestGetMessagesResult(
            foundOldest: true,
            messages: [notifiedMsg],
          ).toJson()..['anchor'] = 105,
        );

        final directFcm = await _encodeFcmForStore(
          globalStore,
          legacyMessageFcmMessage(notifiedMsg, account: modernAccount),
        );
        testBinding.firebaseMessaging.onMessage.add(directFcm);
        async.elapse(Duration.zero);
        await globalStore.backend.messageDbWriterForAccount(modernAccount.id).drainForTesting();
        async.flushMicrotasks();

        check(testBinding.androidNotificationHost.takeNotifyCalls()).isNotEmpty();
        check(store.messages.keys).contains(105);
      })));
  });
}
