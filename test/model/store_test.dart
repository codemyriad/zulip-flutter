import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart' show WidgetTester, testWidgets;
import 'package:http/http.dart' as http;
import 'package:test/scaffolding.dart';
import 'package:zulip/api/backoff.dart';
import 'package:zulip/api/core.dart';
import 'package:zulip/api/exception.dart';
import 'package:zulip/api/model/events.dart';
import 'package:zulip/api/model/initial_snapshot.dart';
import 'package:zulip/api/model/model.dart';
import 'package:zulip/api/route/events.dart';
import 'package:zulip/api/route/messages.dart';
import 'package:zulip/api/route/realm.dart';
import 'package:zulip/log.dart';
import 'package:zulip/model/actions.dart';
import 'package:zulip/model/binding.dart';
import 'package:zulip/model/connectivity.dart';
import 'package:zulip/model/database.dart';
import 'package:zulip/model/message.dart';
import 'package:zulip/model/narrow.dart';
import 'package:zulip/model/presence.dart';
import 'package:zulip/model/server_support.dart';
import 'package:zulip/model/settings.dart';
import 'package:zulip/model/store.dart';
import 'package:zulip/model/stored_message_codec.dart';

import '../api/fake_api.dart';
import '../api/model/model_checks.dart';
import '../example_data.dart' as eg;
import '../fake_async.dart';
import '../stdlib_checks.dart';
import 'binding.dart';
import 'store_checks.dart';
import 'test_store.dart';

void main() {
  TestZulipBinding.ensureInitialized();
  Presence.debugEnable = false;

  final account1 = eg.selfAccount.copyWith(id: 1);
  final account2 = eg.otherAccount.copyWith(id: 2);

  test('GlobalStore.perAccount sequential case', () async {
    final accounts = [account1, account2];
    final globalStore = LoadingTestGlobalStore(accounts: accounts);
    List<Completer<PerAccountStore>> completers(int accountId) =>
      globalStore.completers[accountId]!;

    final future1 = globalStore.perAccount(1);
    final store1 = PerAccountStore.fromInitialSnapshot(
      globalStore: globalStore,
      accountId: 1,
      initialSnapshot: eg.initialSnapshot(realmUsers: [eg.selfUser]),
    );
    completers(1).single.complete(store1);
    check(await future1).identicalTo(store1);
    check(await globalStore.perAccount(1)).identicalTo(store1);
    check(completers(1)).length.equals(1);

    final future2 = globalStore.perAccount(2);
    final store2 = PerAccountStore.fromInitialSnapshot(
      globalStore: globalStore,
      accountId: 2,
      initialSnapshot: eg.initialSnapshot(realmUsers: [eg.otherUser]),
    );
    completers(2).single.complete(store2);
    check(await future2).identicalTo(store2);
    check(await globalStore.perAccount(2)).identicalTo(store2);
    check(await globalStore.perAccount(1)).identicalTo(store1);

    // Only one loadPerAccount call was made per account.
    check(completers(1)).length.equals(1);
    check(completers(2)).length.equals(1);
  });

  test('GlobalStore.perAccount concurrent case', () async {
    final accounts = [account1, account2];
    final globalStore = LoadingTestGlobalStore(accounts: accounts);
    List<Completer<PerAccountStore>> completers(int accountId) =>
      globalStore.completers[accountId]!;

    final future1a = globalStore.perAccount(1);
    final future1b = globalStore.perAccount(1);
    // These should produce just one loadPerAccount call.
    check(completers(1)).length.equals(1);

    final future2 = globalStore.perAccount(2);
    final store1 = PerAccountStore.fromInitialSnapshot(
      globalStore: globalStore,
      accountId: 1,
      initialSnapshot: eg.initialSnapshot(realmUsers: [eg.selfUser]),
    );
    final store2 = PerAccountStore.fromInitialSnapshot(
      globalStore: globalStore,
      accountId: 2,
      initialSnapshot: eg.initialSnapshot(realmUsers: [eg.otherUser]),
    );
    completers(1).single.complete(store1);
    completers(2).single.complete(store2);
    check(await future1a).identicalTo(store1);
    check(await future1b).identicalTo(store1);
    check(await future2).identicalTo(store2);
    check(await globalStore.perAccount(1)).identicalTo(store1);
    check(await globalStore.perAccount(2)).identicalTo(store2);
    check(completers(1)).length.equals(1);
    check(completers(2)).length.equals(1);
  });

  test('GlobalStore.perAccountSync', () async {
    final accounts = [account1, account2];
    final globalStore = LoadingTestGlobalStore(accounts: accounts);
    List<Completer<PerAccountStore>> completers(int accountId) =>
      globalStore.completers[accountId]!;

    check(globalStore.perAccountSync(1)).isNull();
    final future1 = globalStore.perAccount(1);
    check(globalStore.perAccountSync(1)).isNull();
    final store1 = PerAccountStore.fromInitialSnapshot(
      globalStore: globalStore,
      accountId: 1,
      initialSnapshot: eg.initialSnapshot(),
    );
    completers(1).single.complete(store1);
    await pumpEventQueue();
    check(globalStore.perAccountSync(1)).identicalTo(store1);
    check(await future1).identicalTo(store1);
    check(globalStore.perAccountSync(1)).identicalTo(store1);
    check(await globalStore.perAccount(1)).identicalTo(store1);
    check(completers(1)).length.equals(1);
  });

  test('GlobalStore get/setServerCompatBannerDismissed', () async {
    final globalStore = eg.globalStore(accounts: [account1]);

    check(globalStore.getServerCompatBannerDismissed(account1.id)).isFalse();
    globalStore.setServerCompatBannerDismissed(account1.id);
    check(globalStore.getServerCompatBannerDismissed(account1.id)).isTrue();
  });

  test('GlobalStore.perAccount loading fails with HTTP status code 401', () => awaitFakeAsync((async) async {
    final globalStore = LoadingTestGlobalStore(accounts: [eg.selfAccount]);
    final future = globalStore.perAccount(eg.selfAccount.id);

    globalStore.completers[eg.selfAccount.id]!
      .single.completeError(eg.apiExceptionUnauthorized());
    await check(future).throws<AccountNotFoundException>();
  }));

  test('GlobalStore.perAccount loading succeeds', () => awaitFakeAsync((async) async {
    final globalStore = UpdateMachineTestGlobalStore(accounts: [eg.selfAccount]);
    final connection = globalStore.apiConnectionFromAccount(eg.selfAccount) as FakeApiConnection;
    final future = globalStore.perAccount(eg.selfAccount.id);
    async.flushMicrotasks();
    check(connection.takeRequests()).length.equals(1); // register request

    await future;
    // poll and server-emoji-data requests
    check(connection.takeRequests()).length.equals(2);
    check(connection).isOpen.isTrue();
  }));

  test('GlobalStore.perAccount loading succeeds; InitialSnapshot has ancient server version', () => awaitFakeAsync((async) async {
    final globalStore = UpdateMachineTestGlobalStore(accounts: [eg.selfAccount]);
    final json = eg.initialSnapshot(zulipFeatureLevel: eg.ancientZulipFeatureLevel).toJson();
    globalStore.prepareRegisterQueueResponse = (connection) {
      connection.prepare(json: json);
    };
    final connection = globalStore.apiConnectionFromAccount(eg.selfAccount) as FakeApiConnection;
    final future = globalStore.perAccount(eg.selfAccount.id);
    async.flushMicrotasks();
    check(connection.takeRequests()).length.equals(1); // register request

    await check(future).throws<AccountNotFoundException>();
    check(globalStore.takeDoRemoveAccountCalls()).single.equals(eg.selfAccount.id);
    // no poll or other follow-up requests
    check(connection.takeRequests()).isEmpty();
    check(connection).isOpen.isFalse();
  }));

  test('GlobalStore.perAccount loading fails; malformed response with ancient server version', () => awaitFakeAsync((async) async {
    final globalStore = UpdateMachineTestGlobalStore(accounts: [eg.selfAccount]);
    final json = eg.initialSnapshot(zulipFeatureLevel: eg.ancientZulipFeatureLevel).toJson();
    json['realm_emoji'] = 123;
    check(() => InitialSnapshot.fromJson(json)).throws<void>();
    globalStore.prepareRegisterQueueResponse = (connection) {
      connection.prepare(json: json);
    };
    final connection = globalStore.apiConnectionFromAccount(eg.selfAccount) as FakeApiConnection;
    final future = globalStore.perAccount(eg.selfAccount.id);
    async.flushMicrotasks();
    check(connection.takeRequests()).length.equals(1); // register request

    await check(future).throws<AccountNotFoundException>();
    check(globalStore.takeDoRemoveAccountCalls()).single.equals(eg.selfAccount.id);
    // no poll or other follow-up requests
    check(connection.takeRequests()).isEmpty();
    check(connection).isOpen.isFalse();
  }));

  test('GlobalStore.perAccount account is logged out while loading; then succeeds', () => awaitFakeAsync((async) async {
    final globalStore = UpdateMachineTestGlobalStore(accounts: [eg.selfAccount]);
    globalStore.prepareRegisterQueueResponse = (connection) =>
      connection.prepare(
        delay: TestGlobalStore.removeAccountDuration + Duration(seconds: 1),
        json: eg.initialSnapshot().toJson());
    final connection = globalStore.apiConnectionFromAccount(eg.selfAccount) as FakeApiConnection;
    final future = globalStore.perAccount(eg.selfAccount.id);
    async.flushMicrotasks();
    check(connection.takeRequests()).length.equals(1); // register request

    globalStore.clearCachedApiConnections();
    await logOutAccount(globalStore, eg.selfAccount.id);
    check(globalStore.takeDoRemoveAccountCalls())
      .single.equals(eg.selfAccount.id);

    await check(future).throws<AccountNotFoundException>();
    check(globalStore.takeDoRemoveAccountCalls()).isEmpty();
    // no poll or other follow-up requests
    check(connection.takeRequests()).isEmpty();
    check(connection).isOpen.isFalse();
  }));

  test('GlobalStore.perAccount account is logged out while loading; then fails with HTTP status code 401', () => awaitFakeAsync((async) async {
    final globalStore = UpdateMachineTestGlobalStore(accounts: [eg.selfAccount]);
    globalStore.prepareRegisterQueueResponse = (connection) =>
      connection.prepare(
        delay: TestGlobalStore.removeAccountDuration + Duration(seconds: 1),
        apiException: eg.apiExceptionUnauthorized());
    final connection = globalStore.apiConnectionFromAccount(eg.selfAccount) as FakeApiConnection;
    final future = globalStore.perAccount(eg.selfAccount.id);
    async.flushMicrotasks();
    check(connection.takeRequests()).length.equals(1); // register request

    globalStore.clearCachedApiConnections();
    await logOutAccount(globalStore, eg.selfAccount.id);
    check(globalStore.takeDoRemoveAccountCalls())
      .single.equals(eg.selfAccount.id);

    await check(future).throws<AccountNotFoundException>();
    check(globalStore.takeDoRemoveAccountCalls()).isEmpty();
    // no poll or other follow-up requests
    check(connection.takeRequests()).isEmpty();
    check(connection).isOpen.isFalse();
  }));

  test('GlobalStore.perAccount account is logged out while loading; then succeeds; InitialSnapshot has ancient server version', () => awaitFakeAsync((async) async {
    final globalStore = UpdateMachineTestGlobalStore(accounts: [eg.selfAccount]);
    final json = eg.initialSnapshot(zulipFeatureLevel: eg.ancientZulipFeatureLevel).toJson();
    globalStore.prepareRegisterQueueResponse = (connection) {
      connection.prepare(
        delay: TestGlobalStore.removeAccountDuration + Duration(seconds: 1),
        json: json);
    };
    final connection = globalStore.apiConnectionFromAccount(eg.selfAccount) as FakeApiConnection;
    final future = globalStore.perAccount(eg.selfAccount.id);
    async.flushMicrotasks();
    check(connection.takeRequests()).length.equals(1); // register request

    globalStore.clearCachedApiConnections();
    await logOutAccount(globalStore, eg.selfAccount.id);
    check(globalStore.takeDoRemoveAccountCalls()).single.equals(eg.selfAccount.id);

    await check(future).throws<AccountNotFoundException>();
    check(globalStore.takeDoRemoveAccountCalls()).isEmpty();
    // no poll or other follow-up requests
    check(connection.takeRequests()).isEmpty();
    check(connection).isOpen.isFalse();
  }));

  test('GlobalStore.perAccount account is logged out while loading; then fails; malformed response with ancient server version', () => awaitFakeAsync((async) async {
    final globalStore = UpdateMachineTestGlobalStore(accounts: [eg.selfAccount]);
    final json = eg.initialSnapshot(zulipFeatureLevel: eg.ancientZulipFeatureLevel).toJson();
    json['realm_emoji'] = 123;
    check(() => InitialSnapshot.fromJson(json)).throws<void>();
    globalStore.prepareRegisterQueueResponse = (connection) {
      connection.prepare(
        delay: TestGlobalStore.removeAccountDuration + Duration(seconds: 1),
        json: json);
    };
    final connection = globalStore.apiConnectionFromAccount(eg.selfAccount) as FakeApiConnection;
    final future = globalStore.perAccount(eg.selfAccount.id);
    async.flushMicrotasks();
    check(connection.takeRequests()).length.equals(1); // register request

    globalStore.clearCachedApiConnections();
    await logOutAccount(globalStore, eg.selfAccount.id);
    check(globalStore.takeDoRemoveAccountCalls()).single.equals(eg.selfAccount.id);

    await check(future).throws<AccountNotFoundException>();
    check(globalStore.takeDoRemoveAccountCalls()).isEmpty();
    // no poll or other follow-up requests
    check(connection.takeRequests()).isEmpty();
    check(connection).isOpen.isFalse();
  }));

  test('GlobalStore.perAccount account is logged out during transient-error backoff', () => awaitFakeAsync((async) async {
    final globalStore = UpdateMachineTestGlobalStore(accounts: [eg.selfAccount]);
    globalStore.prepareRegisterQueueResponse = (connection) =>
      connection.prepare(
        delay: Duration(seconds: 1),
        httpException: http.ClientException('Oops'));
    final connection = globalStore.apiConnectionFromAccount(eg.selfAccount) as FakeApiConnection;
    final future = globalStore.perAccount(eg.selfAccount.id);
    BackoffMachine.debugDuration = Duration(seconds: 1);
    async.elapse(Duration(milliseconds: 1500));
    check(connection.takeRequests()).length.equals(1); // register request

    assert(TestGlobalStore.removeAccountDuration < Duration(milliseconds: 500));
    globalStore.clearCachedApiConnections();
    await logOutAccount(globalStore, eg.selfAccount.id);
    check(globalStore.takeDoRemoveAccountCalls())
      .single.equals(eg.selfAccount.id);

    await check(future).throws<AccountNotFoundException>();
    check(globalStore.takeDoRemoveAccountCalls()).isEmpty();
    // no retry-register, poll, or other follow-up requests
    check(connection.takeRequests()).isEmpty();
    check(connection).isOpen.isFalse();
  }));

  test('GlobalStore.perAccount throws if missing queueId', () async {
    final globalStore = UpdateMachineTestGlobalStore(accounts: [eg.selfAccount]);
    globalStore.prepareRegisterQueueResponse = (connection) {
      connection.prepare(json:
        deepToJson(eg.initialSnapshot()) as Map<String, dynamic>
          ..['queue_id'] = null);
    };
    await check(globalStore.perAccount(eg.selfAccount.id)).throws();
    await pumpEventQueue();
    check(globalStore.backend.serverSnapshotOf(eg.selfAccount.id)).isNull();
  });

  // TODO test insertAccount

  group('GlobalStore.updateAccount', () {
    test('basic', () async {
      // Update a nullable field, and a non-nullable one.
      final account = eg.selfAccount.copyWith(
        zulipFeatureLevel: 123,
        deviceId: const Value(3456),
      );
      final globalStore = eg.globalStore(accounts: [account]);
      final updated = await globalStore.updateAccount(account.id,
        const AccountsCompanion(
          zulipFeatureLevel: Value(234),
          deviceId: Value(null),
        ));
      check(globalStore.getAccount(account.id)).identicalTo(updated);
      check(updated).equals(account.copyWith(
        zulipFeatureLevel: 234,
        deviceId: const Value(null),
      ));
    });

    test('notifyListeners called', () async {
      final globalStore = eg.globalStore(accounts: [eg.selfAccount]);
      int updateCount = 0;
      globalStore.addListener(() => updateCount++);
      check(updateCount).equals(0);

      await globalStore.updateAccount(eg.selfAccount.id, const AccountsCompanion(
        zulipFeatureLevel: Value(234),
      ));
      check(updateCount).equals(1);
    });

    test('reject changing id, realmUrl, or userId', () async {
      final globalStore = eg.globalStore(accounts: [eg.selfAccount]);
      await check(globalStore.updateAccount(eg.selfAccount.id, const AccountsCompanion(
        id: Value(1234)))).throws();
      await check(globalStore.updateAccount(eg.selfAccount.id, AccountsCompanion(
        realmUrl: Value(Uri.parse('https://other.example'))))).throws();
      await check(globalStore.updateAccount(eg.selfAccount.id, const AccountsCompanion(
        userId: Value(1234)))).throws();
    });

    // TODO test database gets updated correctly (an integration test with sqlite?)
  });

  test('GlobalStore.updateZulipVersionData', () async {
    final [currentZulipVersion,          newZulipVersion             ]
        = ['10.0-beta2-302-gf5b08b11f4', '10.0-beta2-351-g75ac8fe961'];
    final [currentZulipMergeBase,        newZulipMergeBase           ]
        = ['10.0-beta2-291-g33ffd8c040', '10.0-beta2-349-g463dc632b3'];
    final [currentZulipFeatureLevel,     newZulipFeatureLevel        ]
        = [368,                          370                         ];

    final selfAccount = eg.selfAccount.copyWith(
      zulipVersion: currentZulipVersion,
      zulipMergeBase: Value(currentZulipMergeBase),
      zulipFeatureLevel: currentZulipFeatureLevel);
    final globalStore = eg.globalStore(accounts: [selfAccount]);
    final updated = await globalStore.updateZulipVersionData(selfAccount.id,
      ZulipVersionData(
        zulipVersion: newZulipVersion,
        zulipMergeBase: newZulipMergeBase,
        zulipFeatureLevel: newZulipFeatureLevel));
    check(globalStore.getAccount(selfAccount.id)).identicalTo(updated);
    check(updated).equals(selfAccount.copyWith(
      zulipVersion: newZulipVersion,
      zulipMergeBase: Value(newZulipMergeBase),
      zulipFeatureLevel: newZulipFeatureLevel));
  });

  test('GlobalStore.updateRealmData', () async {
    final selfAccount = eg.selfAccount.copyWith(
      realmName: Value('Organization A'),
      realmIcon: Value(Uri.parse('/image-a.png')));
    final globalStore = eg.globalStore(accounts: [selfAccount]);
    final updated = await globalStore.updateRealmData(selfAccount.id,
      realmName: 'Organization B',
      realmIcon: Uri.parse('/image-b.png'));
    check(globalStore.getAccount(selfAccount.id))
      ..identicalTo(updated)
      ..equals(selfAccount.copyWith(
        realmName: Value('Organization B'),
        realmIcon: Value(Uri.parse('/image-b.png'))));
  });

  group('GlobalStore.refreshRealmMetadata', () {
    test('smoke; populates/updates realm data', () => awaitFakeAsync((async) async {
      final account1 = eg.selfAccount.copyWith(
        realmUrl: Uri.parse('https://realm1.example.com'),
        realmName: const Value.absent(), // account without realm metadata
        realmIcon: const Value.absent());
      final account2 = eg.otherAccount.copyWith(
        realmUrl: Uri.parse('https://realm2.example.com'),
        realmName: Value('Old realm 2 name'), // account with old realm metadata
        realmIcon: Value(Uri.parse('/old-realm-2-image.png')));

      final globalStore = eg.globalStore(accounts: [account1, account2]);
      globalStore.useCachedApiConnections = true;

      final connection1 = globalStore.apiConnection(
        realmUrl: account1.realmUrl, zulipFeatureLevel: null);
      final serverSettings1 = eg.serverSettings(
        realmUrl: account1.realmUrl,
        realmName: 'Realm 1 name',
        realmIcon: Uri.parse('/realm-1-image.png'));
      connection1.prepare(json: serverSettings1.toJson());

      final connection2 = globalStore.apiConnection(
        realmUrl: account2.realmUrl, zulipFeatureLevel: null);
      final serverSettings2 = eg.serverSettings(
        realmUrl: account2.realmUrl,
        realmName: 'New realm 2 name',
        realmIcon: Uri.parse('/new-realm-2-image.png'));
      connection2.prepare(json: serverSettings2.toJson());

      globalStore.refreshRealmMetadata();
      async.elapse(Duration.zero);

      check(globalStore.getAccount(account1.id)).isNotNull()
        ..realmName.equals('Realm 1 name')
        ..realmIcon.equals(Uri.parse('/realm-1-image.png'));
      check(globalStore.getAccount(account2.id)).isNotNull()
        ..realmName.equals('New realm 2 name')
        ..realmIcon.equals(Uri.parse('/new-realm-2-image.png'));
    }));

    test('ignores per account store loaded account', () => awaitFakeAsync((async) async {
      final account1 = eg.selfAccount.copyWith(
        realmUrl: Uri.parse('https://realm1.example.com'),
        realmName: Value('Old realm 1 name'),
        realmIcon: Value(Uri.parse('/old-realm-1-image.png')));
      final account2 = eg.otherAccount.copyWith(
        realmUrl: Uri.parse('https://realm2.example.com'),
        realmName: Value('Old realm 2 name'),
        realmIcon: Value(Uri.parse('/old-realm-2-image.png')));

      final globalStore = eg.globalStore();
      await globalStore.add(account1, eg.initialSnapshot(
        realmName: account1.realmName,
        realmIconUrl: account1.realmIcon,
        realmUsers: [eg.selfUser]));
      await globalStore.add(account2, eg.initialSnapshot(
        realmName: account2.realmName,
        realmIconUrl: account2.realmIcon,
        realmUsers: [eg.otherUser]));
      globalStore.useCachedApiConnections = true;

      final connection1 = globalStore.apiConnection(
        realmUrl: account1.realmUrl, zulipFeatureLevel: null);
      final serverSettings1 = eg.serverSettings(
        realmUrl: account1.realmUrl,
        realmName: 'New realm 1 name',
        realmIcon: Uri.parse('/new-realm-1-image.png'));
      connection1.prepare(json: serverSettings1.toJson());

      await globalStore.perAccount(account2.id);

      globalStore.refreshRealmMetadata();
      async.elapse(Duration.zero);

      check(globalStore.getAccount(account1.id)).isNotNull()
        ..realmName.equals('New realm 1 name')
        ..realmIcon.equals(Uri.parse('/new-realm-1-image.png'));
      check(globalStore.getAccount(account2.id)).isNotNull()
        ..realmName.equals('Old realm 2 name')
        ..realmIcon.equals(Uri.parse('/old-realm-2-image.png'));
    }));
  });

  group('GlobalStore.removeAccount', () {
    void checkGlobalStore(GlobalStore store, int accountId, {
      required bool expectAccount,
      required bool expectStore,
    }) {
      expectAccount
        ? check(store.getAccount(accountId)).isNotNull()
        : check(store.getAccount(accountId)).isNull();
      expectStore
        ? check(store.perAccountSync(accountId)).isNotNull()
        : check(store.perAccountSync(accountId)).isNull();
    }

    test('when store loaded', () async {
      final globalStore = eg.globalStore();
      await globalStore.add(eg.selfAccount, eg.initialSnapshot());
      await globalStore.perAccount(eg.selfAccount.id);

      checkGlobalStore(globalStore, eg.selfAccount.id,
        expectAccount: true, expectStore: true);
      int notifyCount = 0;
      globalStore.addListener(() => notifyCount++);

      await globalStore.removeAccount(eg.selfAccount.id);

      // TODO test that the removed store got disposed and its connection closed
      checkGlobalStore(globalStore, eg.selfAccount.id,
        expectAccount: false, expectStore: false);
      check(notifyCount).equals(1);
    });

    test('when store not loaded', () async {
      final globalStore = eg.globalStore();
      await globalStore.add(eg.selfAccount, eg.initialSnapshot());

      checkGlobalStore(globalStore, eg.selfAccount.id,
        expectAccount: true, expectStore: false);
      int notifyCount = 0;
      globalStore.addListener(() => notifyCount++);

      await globalStore.removeAccount(eg.selfAccount.id);

      checkGlobalStore(globalStore, eg.selfAccount.id,
        expectAccount: false, expectStore: false);
      check(notifyCount).equals(1);
    });

    test('when store loading', () async {
      final globalStore = UpdateMachineTestGlobalStore(accounts: [eg.selfAccount]);
      checkGlobalStore(globalStore, eg.selfAccount.id,
        expectAccount: true, expectStore: false);

      assert(globalStore.useCachedApiConnections);
      // Cache a connection and get this reference to it,
      // so we can check later that it gets closed.
      final connection = globalStore.apiConnectionFromAccount(eg.selfAccount) as FakeApiConnection;

      globalStore.prepareRegisterQueueResponse = (connection) {
        connection.prepare(
          delay: TestGlobalStore.removeAccountDuration + Duration(seconds: 1),
          json: eg.initialSnapshot().toJson());
      };
      final loadingFuture = globalStore.perAccount(eg.selfAccount.id);

      checkGlobalStore(globalStore, eg.selfAccount.id,
        expectAccount: true, expectStore: false);
      int notifyCount = 0;
      globalStore.addListener(() => notifyCount++);

      await globalStore.removeAccount(eg.selfAccount.id);

      checkGlobalStore(globalStore, eg.selfAccount.id,
        expectAccount: false, expectStore: false);
      check(notifyCount).equals(1);

      await check(loadingFuture).throws<AccountNotFoundException>();
      checkGlobalStore(globalStore, eg.selfAccount.id,
        expectAccount: false, expectStore: false);
      check(notifyCount).equals(1); // no extra notify
      check(connection).isOpen.isFalse();

      check(globalStore.debugNumPerAccountStoresLoading).equals(0);
    });

    test('remove cached images', () async {
      addTearDown(testBinding.reset);
      final globalStore = eg.globalStore();
      await globalStore.add(eg.selfAccount, eg.initialSnapshot());
      await globalStore.add(eg.otherAccount, eg.initialSnapshot());
      final imageDiskCache = testBinding.imageDiskCache;
      final url = Uri.parse('https://chat.example/user_uploads/1/ab/x.png');
      await imageDiskCache.put(eg.selfAccount.id, url, Uint8List(1));
      await imageDiskCache.put(eg.otherAccount.id, url, Uint8List(1));

      await globalStore.removeAccount(eg.selfAccount.id);
      check(imageDiskCache.entries.keys).single.equals(eg.otherAccount.id);
    });
  });

  test('dispose connectivityMonitor with the GlobalStore', () => awaitFakeAsync((async) async {
    addTearDown(testBinding.reset);
    final globalStore = eg.globalStore();
    final monitor = globalStore.connectivityMonitor;
    async.flushMicrotasks();
    final countBefore = monitor.updateCount;

    globalStore.dispose();
    testBinding.notifyConnectivityChanged([.mobile]);
    async.flushMicrotasks();
    check(monitor.updateCount).equals(countBefore);
  }));

  test('PerAccountStore.disposed', () {
    final store = eg.store();
    check(store).disposed.isFalse();
    store.dispose();
    check(store).disposed.isTrue();
  });

  group('PerAccountStore.dispose closes connection after in-flight sends settle', () {
    test('no in-flight sends: closes connection synchronously', () {
      final store = eg.store();
      final connection = store.connection as FakeApiConnection;
      check(connection).isOpen.isTrue();
      store.dispose();
      check(connection).isOpen.isFalse();
    });

    test('in-flight send settles before timeout', () => awaitFakeAsync((async) async {
      final store = eg.store();
      final connection = store.connection as FakeApiConnection;
      connection.prepare(
        delay: const Duration(seconds: 2),
        json: SendMessageResult(id: 1).toJson(),
      );
      unawaited(store.sendMessage(
        destination: DmDestination(userIds: [eg.selfUser.userId]),
        content: 'hello',
      ));
      async.flushMicrotasks();

      store.dispose();
      check(connection).isOpen.isTrue();

      async.elapse(const Duration(seconds: 2));
      check(connection).isOpen.isFalse();
    }));

    test('in-flight send exceeds 10s timeout: closes connection at 10s', () => awaitFakeAsync((async) async {
      final store = eg.store();
      final connection = store.connection as FakeApiConnection;
      connection.prepare(
        delay: const Duration(seconds: 20),
        json: SendMessageResult(id: 1).toJson(),
      );
      unawaited(store.sendMessage(
        destination: DmDestination(userIds: [eg.selfUser.userId]),
        content: 'hello',
      ));
      async.flushMicrotasks();

      store.dispose();
      check(connection).isOpen.isTrue();

      async.elapse(const Duration(seconds: 9));
      check(connection).isOpen.isTrue();

      async.elapse(const Duration(seconds: 1));
      check(connection).isOpen.isFalse();

      async.elapse(const Duration(seconds: 10));
    }));
  });

  group('PerAccountStore.handleEvent', () {
    // Mostly this method just dispatches to ChannelStore and MessageStore etc.,
    // and so its tests generally live in the test files for those
    // (but they call the handleEvent method because it's the entry point).
  });

  group('UpdateMachine.load', () {
    late TestGlobalStore globalStore;
    late FakeApiConnection connection;

    Future<void> prepareStore({Account? account}) async {
      globalStore = eg.globalStore();
      account ??= eg.selfAccount;
      await globalStore.insertAccount(account.toCompanion(false));
      connection = (globalStore.apiConnectionFromAccount(account)
        as FakeApiConnection);
      UpdateMachine.debugEnableFetchEmojiData = false;
      addTearDown(() => UpdateMachine.debugEnableFetchEmojiData = true);
    }

    void checkLastRequest() {
      check(connection.takeRequests()).single.isA<http.Request>()
        ..method.equals('POST')
        ..url.path.equals('/api/v1/register')
        ..bodyFields['idle_queue_timeout'].equals(jsonEncode('mobile'));
    }

    test('smoke', () => awaitFakeAsync((async) async {
      await prepareStore();
      final users = [eg.selfUser, eg.otherUser];

      globalStore.useCachedApiConnections = true;
      connection.prepare(json: eg.initialSnapshot(realmUsers: users).toJson());
      final updateMachine = await UpdateMachine.load(
        globalStore, eg.selfAccount.id, allowPersisted: true);
      updateMachine.debugPauseLoop();

      // TODO UpdateMachine.debugPauseLoop is too late to prevent first poll attempt;
      //    the polling retry catches the resulting NetworkException from lack of
      //    `connection.prepare`, so that doesn't fail the test, but it does
      //    clobber the recorded registerQueue request so we can't check it.
      // checkLastRequest();

      check(updateMachine.store.allUsers).unorderedMatches(
        users.map((expected) => (it) => it.fullName.equals(expected.fullName)));
    }));

    test('updates account from snapshot', () => awaitFakeAsync((async) async {
      final account = eg.account(user: eg.selfUser,
        realmName: 'Organization A',
        realmIcon: Uri.parse('/image-a.png'),
        zulipVersion: '9.0+gabcd',
        zulipMergeBase: '9.0',
        zulipFeatureLevel: 277,
      );
      await prepareStore(account: account);
      check(globalStore.getAccount(account.id)).isNotNull()
        ..realmName.equals('Organization A')
        ..realmIcon.equals(Uri.parse('/image-a.png'))
        ..zulipVersion.equals('9.0+gabcd')
        ..zulipMergeBase.equals('9.0')
        ..zulipFeatureLevel.equals(277);

      globalStore.useCachedApiConnections = true;
      connection.prepare(json: eg.initialSnapshot(
        realmName: 'Organization B',
        realmIconUrl: Uri.parse('/image-b.png'),
        zulipVersion: '10.0+g9876',
        zulipMergeBase: '10.0',
        zulipFeatureLevel: 371,
      ).toJson());
      final updateMachine = await UpdateMachine.load(globalStore, account.id,
        allowPersisted: true);
      updateMachine.debugPauseLoop();
      check(globalStore.getAccount(account.id)).isNotNull()
        ..identicalTo(updateMachine.store.account)
        ..realmName.equals('Organization B')
        ..realmIcon.equals(Uri.parse('/image-b.png'))
        ..zulipVersion.equals('10.0+g9876')
        ..zulipMergeBase.equals('10.0')
        ..zulipFeatureLevel.equals(371);
    }));

    test('retries registerQueue on NetworkError', () => awaitFakeAsync((async) async {
      await prepareStore();

      // Try to load, inducing an error in the request.
      globalStore.useCachedApiConnections = true;
      connection.prepare(httpException: Exception('failed'));
      final future = UpdateMachine.load(globalStore, eg.selfAccount.id,
        allowPersisted: true);
      bool complete = false;
      unawaited(future.whenComplete(() => complete = true));
      async.flushMicrotasks();
      checkLastRequest();
      check(complete).isFalse();

      // The retry doesn't happen immediately; there's a timer.
      check(async.pendingTimers).length.equals(1);
      async.elapse(Duration.zero);
      check(connection.lastRequest).isNull();
      check(async.pendingTimers).length.equals(1);

      // After a timer, we retry.
      final users = [eg.selfUser, eg.otherUser];
      connection.prepare(json: eg.initialSnapshot(realmUsers: users).toJson());
      final updateMachine = await future;
      updateMachine.debugPauseLoop();
      check(complete).isTrue();
      // checkLastRequest(); TODO UpdateMachine.debugPauseLoop was too late; see comment above
      check(updateMachine.store.allUsers).unorderedMatches(
        users.map((expected) => (it) => it.fullName.equals(expected.fullName)));
    }));

    group('registerQueue error reporting', () {
      String? lastReportedError;

      Future<void> prepare() async {
        lastReportedError = null;
        reportErrorToUserBriefly = (message, {details}) async {
          if (message == null) return;
          lastReportedError = message;
        };
        addTearDown(() =>
          reportErrorToUserBriefly = defaultReportErrorToUserBriefly);
        await prepareStore();
        globalStore.useCachedApiConnections = true;
      }

      /// Load, with the first registerQueue attempt failing with [exception]
      /// and the retry succeeding.
      Future<void> loadWithFirstAttemptFailing(Object exception) async {
        connection.prepare(httpException: exception);
        connection.prepare(json: eg.initialSnapshot().toJson());
        final updateMachine = await UpdateMachine.load(
          globalStore, eg.selfAccount.id, allowPersisted: true);
        updateMachine.debugPauseLoop();
      }

      test('no report on failed connection', () => awaitFakeAsync((async) async {
        await prepare();
        await loadWithFirstAttemptFailing(const SocketException('failed'));
        check(lastReportedError).isNull();
      }));

      test('report other network error', () => awaitFakeAsync((async) async {
        await prepare();
        await loadWithFirstAttemptFailing(Exception('failed'));
        check(lastReportedError).isNotNull();
      }));
    });

    // TODO test UpdateMachine.load starts polling loop
  });

  group('UpdateMachine.fetchEmojiData', () {
    late UpdateMachine updateMachine;
    late PerAccountStore store;
    late FakeApiConnection connection;

    void prepareStore() {
      addTearDown(testBinding.reset);
      updateMachine = eg.updateMachine();
      store = updateMachine.store;
      connection = store.connection as FakeApiConnection;
    }

    final emojiDataUrl = Uri.parse('https://cdn.example/emoji.json');
    final data = {
      '1f642': ['slight_smile'],
      '1f34a': ['orange', 'tangerine', 'mandarin'],
    };

    void checkLastRequest() {
      check(connection.takeRequests()).single.isA<http.Request>()
        ..method.equals('GET')
        ..url.equals(emojiDataUrl)
        ..headers.deepEquals(kFallbackUserAgentHeader);
    }

    test('happy case', () => awaitFakeAsync((async) async {
      prepareStore();
      check(store.debugServerEmojiData).isNull();

      connection.prepare(json: ServerEmojiData(codeToNames: data).toJson());
      await updateMachine.fetchEmojiData(emojiDataUrl);
      checkLastRequest();
      check(store.debugServerEmojiData).deepEquals(data);
    }));

    test('retries on failure', () => awaitFakeAsync((async) async {
      prepareStore();
      check(store.debugServerEmojiData).isNull();

      // Try to fetch, inducing an error in the request.
      connection.prepare(httpException: Exception('failed'));
      final future = updateMachine.fetchEmojiData(emojiDataUrl);
      bool complete = false;
      unawaited(future.whenComplete(() => complete = true));
      async.flushMicrotasks();
      checkLastRequest();
      check(complete).isFalse();
      check(store.debugServerEmojiData).isNull();

      // The retry doesn't happen immediately; there's a timer.
      check(async.pendingTimers).length.equals(1);
      async.elapse(Duration.zero);
      check(connection.lastRequest).isNull();
      check(async.pendingTimers).length.equals(1);

      // After a timer, we retry.
      connection.prepare(json: ServerEmojiData(codeToNames: data).toJson());
      await future;
      check(complete).isTrue();
      checkLastRequest();
      check(store.debugServerEmojiData).deepEquals(data);
    }));

    test('stop when disposed during fetch', () => awaitFakeAsync((async) async {
      prepareStore();

      connection.prepare(delay: const Duration(seconds: 1),
        json: ServerEmojiData(codeToNames: data).toJson());
      final future = updateMachine.fetchEmojiData(emojiDataUrl);
      bool complete = false;
      unawaited(future.whenComplete(() => complete = true));
      async.flushMicrotasks();
      checkLastRequest();

      store.dispose();
      async.elapse(const Duration(seconds: 1));
      check(complete).isTrue();
      check(store.debugServerEmojiData).isNull();
    }));

    test('stop when disposed during backoff', () => awaitFakeAsync((async) async {
      prepareStore();

      connection.prepare(httpException: Exception('failed'));
      final future = updateMachine.fetchEmojiData(emojiDataUrl);
      bool complete = false;
      unawaited(future.whenComplete(() => complete = true));
      async.flushMicrotasks();
      checkLastRequest();
      check(complete).isFalse();

      store.dispose();
      async.elapse(const Duration(minutes: 5));
      check(complete).isTrue();
      check(connection.takeRequests()).isEmpty();
    }));

    test('uses disk cache immediately when offline on subsequent session', () => awaitFakeAsync((async) async {
      prepareStore();

      connection.prepare(json: ServerEmojiData(codeToNames: data).toJson());
      await updateMachine.fetchEmojiData(emojiDataUrl);
      checkLastRequest();
      check(store.debugServerEmojiData).deepEquals(data);
      store.dispose();

      // Simulate restart while offline; cached data loads immediately from disk.
      final offlineUm = eg.updateMachine();
      final offlineStore = offlineUm.store;
      final offlineConn = offlineStore.connection as FakeApiConnection;
      check(offlineStore.debugServerEmojiData).isNull();

      offlineConn.prepare(httpException: const SocketException('offline'));
      final future = offlineUm.fetchEmojiData(emojiDataUrl);
      async.flushMicrotasks();
      check(offlineStore.debugServerEmojiData).deepEquals(data);

      // Fresh network response updates the cached map once back online.
      final updatedData = {'1f680': ['rocket']};
      offlineConn.prepare(json: ServerEmojiData(codeToNames: updatedData).toJson());
      await future;
      check(offlineStore.debugServerEmojiData).deepEquals(updatedData);
      offlineStore.dispose();
    }));
  });

  group('UpdateMachine.poll', () {
    late TestGlobalStore globalStore;
    late PerAccountStore store;
    late UpdateMachine updateMachine;
    late FakeApiConnection connection;

    void updateFromGlobalStore() {
      store = globalStore.perAccountSync(eg.selfAccount.id)!;
      updateMachine = store.updateMachine!;
      connection = store.connection as FakeApiConnection;
    }

    Future<void> preparePoll({
      int? lastEventId,
      int? eventQueueLongpollTimeoutSeconds,
    }) async {
      // The poll loop subscribes to testBinding.appLifecycleStateChanges.
      addTearDown(testBinding.reset);
      globalStore = eg.globalStore();
      await globalStore.add(eg.selfAccount, eg.initialSnapshot(
        lastEventId: lastEventId,
        eventQueueLongpollTimeoutSeconds: eventQueueLongpollTimeoutSeconds));
      await globalStore.perAccount(eg.selfAccount.id);
      updateFromGlobalStore();
      updateMachine.debugPauseLoop();
      updateMachine.poll();
    }

    void checkLastRequest({required int lastEventId, bool expectDontBlock = false}) {
      check(connection.takeRequests()).single.isA<http.Request>()
        ..method.equals('GET')
        ..url.path.equals('/api/v1/events')
        ..url.queryParameters.deepEquals({
          'queue_id': store.queueId,
          'last_event_id': lastEventId.toString(),
          if (expectDontBlock) 'dont_block': 'true',
        });
    }

    void prepareHeartbeat(int eventId, {Duration delay = Duration.zero}) {
      connection.prepare(delay: delay, json: GetEventsResult(events: [
        HeartbeatEvent(id: eventId),
      ], queueId: null).toJson());
    }

    /// Prepare a response delayed past the poll request's timeout,
    /// as if the connection had died silently (see #514).
    void prepareStuckPollResponse() {
      connection.prepare(delay: const Duration(seconds: 300),
        json: GetEventsResult(events: [], queueId: null).toJson());
    }

    test('loops on success', () => awaitFakeAsync((async) async {
      await preparePoll(lastEventId: 1);
      check(updateMachine.lastEventId).equals(1);

      // Loop makes first request, and processes result.
      prepareHeartbeat(2);
      updateMachine.debugAdvanceLoop();
      async.flushMicrotasks();
      checkLastRequest(lastEventId: 1);
      async.elapse(Duration.zero);
      check(updateMachine.lastEventId).equals(2);

      // Loop makes second request, and processes result.
      prepareHeartbeat(3);
      updateMachine.debugAdvanceLoop();
      async.flushMicrotasks();
      checkLastRequest(lastEventId: 2);
      async.elapse(Duration.zero);
      check(updateMachine.lastEventId).equals(3);
    }));

    test('handles events', () => awaitFakeAsync((async) async {
      await preparePoll();

      // Pick some arbitrary event and check it gets processed on the store.
      check(store.userSettings.twentyFourHourTime)
        .equals(TwentyFourHourTimeMode.twelveHour);
      connection.prepare(json: GetEventsResult(events: [
        UserSettingsUpdateEvent(id: 2,
          property: UserSettingName.twentyFourHourTime, value: true),
      ], queueId: null).toJson());
      updateMachine.debugAdvanceLoop();
      async.elapse(Duration.zero);
      check(store.userSettings.twentyFourHourTime)
        .equals(TwentyFourHourTimeMode.twentyFourHour);
    }));

    void checkReload(FutureOr<void> Function() prepareError, {
      bool expectBackoff = true,
    }) {
      awaitFakeAsync((async) async {
        await preparePoll();
        check(globalStore.perAccountSync(store.accountId)).identicalTo(store);

        await prepareError();
        updateMachine.debugAdvanceLoop();
        async.elapse(Duration.zero);
        check(store)
          ..isRecoveringEventStream.isTrue()
          ..isEventStreamFailing.equals(expectBackoff);

        if (expectBackoff) {
          // The reload doesn't happen immediately; there's a timer.
          check(globalStore.perAccountSync(store.accountId)).identicalTo(store);
          check(async.pendingTimers).length.equals(1);
          async.flushTimers();
        }

        // The global store has a new store.
        check(globalStore.perAccountSync(store.accountId)).not((it) => it.identicalTo(store));
        updateFromGlobalStore();
        check(store)
          ..isRecoveringEventStream.isFalse()
          ..isEventStreamFailing.isFalse();

        // The new UpdateMachine updates the new store.
        updateMachine.debugPauseLoop();
        updateMachine.poll();
        check(store.userSettings.twentyFourHourTime)
          .equals(TwentyFourHourTimeMode.twelveHour);
        connection.prepare(json: GetEventsResult(events: [
          UserSettingsUpdateEvent(id: 2,
            property: UserSettingName.twentyFourHourTime, value: true),
        ], queueId: null).toJson());
        updateMachine.debugAdvanceLoop();
        async.elapse(Duration.zero);
        check(store.userSettings.twentyFourHourTime)
          .equals(TwentyFourHourTimeMode.twentyFourHour);
      });
    }

    /// Check the poll loop quietly retries when [prepareError]
    /// causes the request to fail.
    ///
    /// [elapse] is how long the request takes to fail:
    /// zero for an immediate error,
    /// or the poll timeout for a request that times out.
    void checkRetry(void Function() prepareError, {
      Duration elapse = Duration.zero,
      int? eventQueueLongpollTimeoutSeconds,
    }) {
      awaitFakeAsync((async) async {
        await preparePoll(lastEventId: 1,
          eventQueueLongpollTimeoutSeconds: eventQueueLongpollTimeoutSeconds);
        check(async.pendingTimers).length.equals(0);

        // Make the request, inducing an error in it.
        prepareError();
        updateMachine.debugAdvanceLoop();
        async.elapse(elapse);
        checkLastRequest(lastEventId: 1, expectDontBlock: false);
        check(store)
          ..isRecoveringEventStream.isTrue()
          ..isEventStreamFailing.isTrue();

        // Polling doesn't resume immediately; there's a timer.
        // (On a timed-out request, the fake's timer for the response
        // that never arrived is also still pending.)
        final pendingTimers = elapse == Duration.zero ? 1 : 2;
        check(async.pendingTimers).length.equals(pendingTimers);
        updateMachine.debugAdvanceLoop();
        async.flushMicrotasks();
        check(connection.lastRequest).isNull();
        check(async.pendingTimers).length.equals(pendingTimers);

        // Polling continues after a timer.
        prepareHeartbeat(2);
        async.flushTimers();
        checkLastRequest(lastEventId: 1, expectDontBlock: true);
        check(updateMachine.lastEventId).equals(2);
        check(store)
          ..isRecoveringEventStream.isFalse()
          ..isEventStreamFailing.isFalse();
      });
    }

    // These cases are ordered by how far the request got before it failed.

    void prepareUnexpectedLoopError() {
      updateMachine.debugPrepareLoopError(eg.nullCheckError());
    }

    /// Prepare an exception that [ApiConnection] will classify
    /// as [NetworkExceptionKind.connectionFailed].
    ///
    /// See also [prepareNetworkExceptionOther].
    void prepareNetworkExceptionConnectionFailed() {
      connection.prepare(httpException: const SocketException('failed'));
    }

    /// Prepare an exception that [ApiConnection] will classify
    /// as [NetworkExceptionKind.other].
    ///
    /// See also [prepareNetworkExceptionConnectionFailed].
    void prepareNetworkExceptionOther() {
      connection.prepare(httpException: const HandshakeException('handshake failed'));
    }

    void prepareServer5xxException() {
      connection.prepare(httpStatus: 500, body: 'splat');
    }

    void prepareMalformedServerResponseException() {
      connection.prepare(httpStatus: 200, body: 'nonsense');
    }

    void prepareRateLimitExceptionCode() {
      // Example from the Zulip API docs:
      //   https://zulip.com/api/rest-error-handling#rate-limit-exceeded
      // (The actual HTTP status should be 429, but that seems undocumented.)
      connection.prepare(httpStatus: 400, json: {
        'result': 'error', 'code': 'RATE_LIMIT_HIT',
        'msg': 'API usage exceeded rate limit',
        'retry-after': 28.706807374954224});
    }

    void prepareRateLimitExceptionStatus() {
      // The HTTP status code for hitting a rate limit,
      // but for some reason a boring BAD_REQUEST error body.
      connection.prepare(httpStatus: 429, json: {
        'result': 'error', 'code': 'BAD_REQUEST', 'msg': 'Bad request'});
    }

    void prepareRateLimitExceptionMalformed() {
      // The HTTP status code for hitting a rate limit,
      // but for some reason a non-JSON body.
      connection.prepare(httpStatus: 429,
        body: '<html><body>An error occurred.</body></html>');
    }

    void prepareZulipApiExceptionBadRequest() {
      connection.prepare(httpStatus: 400, json: {
        'result': 'error', 'code': 'BAD_REQUEST', 'msg': 'Bad request'});
    }

    void prepareExpiredEventQueue() {
      connection.prepare(apiException: eg.apiExceptionBadEventQueueId(
        queueId: store.queueId));
    }

    Future<void> prepareHandleEventError() async {
      final stream = eg.stream();
      await store.addStream(stream);
      // Set up a situation that breaks our data structures' invariants:
      // a stream/channel found in the by-ID map is missing in the by-name map.
      store.streamsByName.remove(stream.name);
      // Then prepare an event on which handleEvent will throw
      // because it hits that broken invariant.
      connection.prepare(json: GetEventsResult(events: [
        ChannelDeleteEvent(id: 1, channelIds: [stream.streamId]),
      ], queueId: null).toJson());
    }

    test('reloads on unexpected error within loop', () {
      checkReload(prepareUnexpectedLoopError);
    });

    test('retries on NetworkException from failed connection', () {
      // We skip reporting errors on these; check we retry them all the same.
      checkRetry(prepareNetworkExceptionConnectionFailed);
    });

    test('retries when request outlives the server-recommended timeout', () {
      // In the wild, this is a connection that died without erroring; see #514.
      checkRetry(
        eventQueueLongpollTimeoutSeconds: 85,
        elapse: const Duration(seconds: 85),
        prepareStuckPollResponse);
    });

    test('uses shorter 10s timeout when recovering event stream', () => awaitFakeAsync((async) async {
      await preparePoll(lastEventId: 1, eventQueueLongpollTimeoutSeconds: 85);
      store.isRecoveringEventStream = true;
      check(store.isEventStreamFailing).isFalse();

      prepareStuckPollResponse();
      updateMachine.debugAdvanceLoop();
      async.elapse(const Duration(seconds: 9));
      check(store.isEventStreamFailing).isFalse();

      async.elapse(const Duration(seconds: 1));
      check(store.isEventStreamFailing).isTrue();

      prepareHeartbeat(2);
      updateMachine.debugAdvanceLoop();
      async.flushTimers();
      check(store.isRecoveringEventStream).isFalse();
      check(store.isEventStreamFailing).isFalse();
    }));

    test('retries on NetworkException with NetworkExceptionKind.other', () {
      checkRetry(prepareNetworkExceptionOther);
    });

    test('retries on Server5xxException', () {
      checkRetry(prepareServer5xxException);
    });

    test('reloads on MalformedServerResponseException', () {
      checkReload(prepareMalformedServerResponseException);
    });

    test('retries on rate limit: code RATE_LIMIT_HIT', () {
      checkRetry(prepareRateLimitExceptionCode);
    });

    test('retries on rate limit: status 429 ZulipApiException', () {
      checkRetry(prepareRateLimitExceptionStatus);
    });

    test('retries on rate limit: status 429 MalformedServerResponseException', () {
      checkRetry(prepareRateLimitExceptionMalformed);
    });

    test('reloads on generic ZulipApiException', () {
      checkReload(prepareZulipApiExceptionBadRequest);
    });

    test('reloads immediately on expired queue', () {
      checkReload(expectBackoff: false, prepareExpiredEventQueue);
    });

    test('reloads on handleEvent error', () {
      checkReload(prepareHandleEventError);
    });

    group('abort backoff on app wake', () {
      test('abort wait in progress', () => awaitFakeAsync((async) async {
        // Regression test for: https://github.com/zulip/zulip-flutter/issues/1884
        BackoffMachine.debugDuration = const Duration(seconds: 10);
        addTearDown(() => BackoffMachine.debugDuration = null);
        await preparePoll(lastEventId: 1);

        // Make the request, inducing a network failure in it.
        prepareNetworkExceptionConnectionFailed();
        updateMachine.debugAdvanceLoop();
        async.elapse(Duration.zero);
        checkLastRequest(lastEventId: 1);
        check(store).isRecoveringEventStream.isTrue();
        check(async.pendingTimers).length.equals(1);

        // On coming to the foreground, polling resumes immediately,
        // well before the backoff duration has elapsed.
        // (The second, redundant resume event checks that
        // a duplicate doesn't complete the abort trigger twice.)
        prepareHeartbeat(2);
        updateMachine.debugAdvanceLoop();
        testBinding.notifyAppLifecycleStateChanged(.resumed);
        testBinding.notifyAppLifecycleStateChanged(.resumed);
        async.flushMicrotasks();
        checkLastRequest(lastEventId: 1, expectDontBlock: true);
        // The wake also discarded the accumulated backoff state.
        check(updateMachine.debugPollBackoffMachine).isNull();
        async.elapse(Duration.zero);
        check(updateMachine.lastEventId).equals(2);
        check(store)
          ..isRecoveringEventStream.isFalse()
          ..isEventStreamFailing.isFalse();
      }));

      test('reset backoff state on resume with no wait in progress', () => awaitFakeAsync((async) async {
        // A resume means the preceding connection failures were probably
        // sleep-induced, so the grown backoff state is discarded even when
        // there's no wait in progress to abort: if polling fails again
        // after the wake (the network can take a moment to come back),
        // backoff should start over small.
        BackoffMachine.debugDuration = const Duration(seconds: 10);
        addTearDown(() => BackoffMachine.debugDuration = null);
        await preparePoll(lastEventId: 1);

        // Fail, and wait out the backoff normally.
        prepareNetworkExceptionConnectionFailed();
        updateMachine.debugAdvanceLoop();
        async.elapse(Duration.zero);
        async.flushTimers();
        check(updateMachine.debugPollBackoffMachine).isNotNull();

        testBinding.notifyAppLifecycleStateChanged(.resumed);
        async.flushMicrotasks();
        check(updateMachine.debugPollBackoffMachine).isNull();
      }));

      test('no abort when backoff is from non-network error', () => awaitFakeAsync((async) async {
        BackoffMachine.debugDuration = const Duration(seconds: 10);
        addTearDown(() => BackoffMachine.debugDuration = null);
        await preparePoll(lastEventId: 1);

        prepareServer5xxException();
        updateMachine.debugAdvanceLoop();
        async.elapse(Duration.zero);
        checkLastRequest(lastEventId: 1);
        check(async.pendingTimers).length.equals(1);

        // Coming to the foreground doesn't cut the backoff short,
        // and doesn't discard the accumulated backoff state either.
        updateMachine.debugAdvanceLoop();
        testBinding.notifyAppLifecycleStateChanged(.resumed);
        async.flushMicrotasks();
        check(connection.lastRequest).isNull();
        check(async.pendingTimers).length.equals(1);
        check(updateMachine.debugPollBackoffMachine).isNotNull();

        // Polling continues after the backoff.
        prepareHeartbeat(2);
        async.flushTimers();
        checkLastRequest(lastEventId: 1, expectDontBlock: true);
        check(updateMachine.lastEventId).equals(2);
      }));

      test('no abort when backoff is from a non-connectionFailed network error', () => awaitFakeAsync((async) async {
        BackoffMachine.debugDuration = const Duration(seconds: 10);
        addTearDown(() => BackoffMachine.debugDuration = null);
        await preparePoll(lastEventId: 1);

        // Fail with a transport error that isn't a failed connection:
        // a TLS failure, as from an expired server certificate.
        // See #1884 for why an app resume should cut short only
        // failed-connection backoffs.
        prepareNetworkExceptionOther();
        updateMachine.debugAdvanceLoop();
        async.elapse(Duration.zero);
        checkLastRequest(lastEventId: 1);
        final machineBefore = updateMachine.debugPollBackoffMachine;
        check(machineBefore).isNotNull();

        // The app resuming doesn't cut the backoff short,
        // and doesn't discard the accumulated backoff state either.
        updateMachine.debugAdvanceLoop();
        testBinding.notifyAppLifecycleStateChanged(.resumed);
        async.flushMicrotasks();
        check(connection.lastRequest).isNull();
        check(updateMachine.debugPollBackoffMachine).identicalTo(machineBefore);

        // Polling continues after the backoff.
        prepareHeartbeat(2);
        async.flushTimers();
        checkLastRequest(lastEventId: 1, expectDontBlock: true);
        check(updateMachine.lastEventId).equals(2);
      }));

      test('no effect when no backoff in progress', () => awaitFakeAsync((async) async {
        await preparePoll(lastEventId: 1);

        testBinding.notifyAppLifecycleStateChanged(.resumed);
        async.flushMicrotasks();
        check(connection.lastRequest).isNull();
        check(async.pendingTimers).isEmpty();
      }));

      test('no effect after dispose', () => awaitFakeAsync((async) async {
        await preparePoll(lastEventId: 1);

        updateMachine.dispose();
        testBinding.notifyAppLifecycleStateChanged(.resumed);
        async.flushMicrotasks();
      }));
    });

    group('abort stalled poll on connectivity change', () {
      /// Start a poll request that gets stuck
      /// (see [prepareStuckPollResponse]).
      void startStuckPoll(FakeAsync async) {
        prepareStuckPollResponse();
        updateMachine.debugAdvanceLoop();
        async.flushMicrotasks();
        checkLastRequest(lastEventId: 1);
      }

      test('abort request stuck awaiting response', () => awaitFakeAsync((async) async {
        // Regression test for: https://github.com/zulip/zulip-flutter/issues/2415
        BackoffMachine.debugDuration = const Duration(seconds: 1);
        addTearDown(() => BackoffMachine.debugDuration = null);
        await preparePoll(lastEventId: 1);

        startStuckPoll(async);
        async.elapse(const Duration(seconds: 30));

        // On a connectivity change, the stuck request is aborted.
        // It fails like any failed request -- the recovering state
        // shows -- but with the backoff state discarded, so the retry
        // goes out after just the initial backoff.
        prepareHeartbeat(2);
        updateMachine.debugAdvanceLoop();
        testBinding.notifyConnectivityChanged([.mobile]);
        async.flushMicrotasks();
        check(store).isRecoveringEventStream.isTrue();
        async.elapse(const Duration(seconds: 1));
        checkLastRequest(lastEventId: 1, expectDontBlock: true);
        check(updateMachine.lastEventId).equals(2);
        check(store)
          ..isRecoveringEventStream.isFalse()
          ..isEventStreamFailing.isFalse();
      }));

      test('discard accumulated backoff state on abort', () => awaitFakeAsync((async) async {
        BackoffMachine.debugDuration = const Duration(seconds: 1);
        addTearDown(() => BackoffMachine.debugDuration = null);
        await preparePoll(lastEventId: 1);

        // Fail once, so that backoff state accumulates.
        prepareServer5xxException();
        updateMachine.debugAdvanceLoop();
        async.elapse(Duration.zero);
        checkLastRequest(lastEventId: 1);

        // The retry gets stuck.
        prepareStuckPollResponse();
        updateMachine.debugAdvanceLoop();
        async.elapse(const Duration(seconds: 1));
        checkLastRequest(lastEventId: 1, expectDontBlock: true);
        final machineBefore = updateMachine.debugPollBackoffMachine;
        check(machineBefore).isNotNull();

        // The abort discards the accumulated backoff state: after the
        // failed request, error handling creates a fresh backoff machine.
        updateMachine.debugAdvanceLoop();
        testBinding.notifyConnectivityChanged([.mobile]);
        async.flushMicrotasks();
        check(updateMachine.debugPollBackoffMachine)
          ..isNotNull()
          ..not((it) => it.identicalTo(machineBefore));
      }));

      test('abort backoff wait from a failed connection', () => awaitFakeAsync((async) async {
        BackoffMachine.debugDuration = const Duration(seconds: 10);
        addTearDown(() => BackoffMachine.debugDuration = null);
        await preparePoll(lastEventId: 1);

        // Fail to connect, entering a backoff wait.
        prepareNetworkExceptionConnectionFailed();
        updateMachine.debugAdvanceLoop();
        async.elapse(Duration.zero);
        checkLastRequest(lastEventId: 1);
        check(async.pendingTimers).length.equals(1);

        // A connectivity change cuts the wait short: the network
        // the request failed on may be gone, so retry on the new one.
        prepareHeartbeat(2);
        updateMachine.debugAdvanceLoop();
        testBinding.notifyConnectivityChanged([.mobile]);
        async.flushMicrotasks();
        checkLastRequest(lastEventId: 1, expectDontBlock: true);
        // The change also discarded the accumulated backoff state.
        check(updateMachine.debugPollBackoffMachine).isNull();
        async.elapse(Duration.zero);
        check(updateMachine.lastEventId).equals(2);
      }));

      void checkNoAbortOfBackoffWait(void Function() prepareError) {
        awaitFakeAsync((async) async {
          BackoffMachine.debugDuration = const Duration(seconds: 10);
          addTearDown(() => BackoffMachine.debugDuration = null);
          await preparePoll(lastEventId: 1);

          // Make the request, inducing an error in it,
          // and entering a backoff wait.
          prepareError();
          updateMachine.debugAdvanceLoop();
          async.elapse(Duration.zero);
          checkLastRequest(lastEventId: 1);
          check(async.pendingTimers).length.equals(1);
          final machineBefore = updateMachine.debugPollBackoffMachine;
          check(machineBefore).isNotNull();

          // A connectivity change neither cuts the wait short
          // nor discards the accumulated backoff state.
          updateMachine.debugAdvanceLoop();
          testBinding.notifyConnectivityChanged([.mobile]);
          async.flushMicrotasks();
          check(connection.lastRequest).isNull();
          check(updateMachine.debugPollBackoffMachine).identicalTo(machineBefore);

          // Polling continues after the backoff.
          prepareHeartbeat(2);
          async.flushTimers();
          checkLastRequest(lastEventId: 1, expectDontBlock: true);
          check(updateMachine.lastEventId).equals(2);
        });
      }

      test('no abort of backoff wait from a non-connectionFailed transport failure', () {
        // A transport error that isn't a failed connection
        // (a TLS failure, of kind [NetworkExceptionKind.other]).
        // As on app resume, a connectivity change leaves its wait alone.
        checkNoAbortOfBackoffWait(prepareNetworkExceptionOther);
      });

      test('no abort of backoff wait from a server error', () {
        // The server itself failed: the network demonstrably worked,
        // so a connectivity change is no reason to retry sooner.
        checkNoAbortOfBackoffWait(prepareServer5xxException);
      });

      test('deferred retry signal: abort a retry that predates the change', () => awaitFakeAsync((async) async {
        BackoffMachine.debugDuration = const Duration(seconds: 1);
        addTearDown(() => BackoffMachine.debugDuration = null);
        await preparePoll(lastEventId: 1);

        startStuckPoll(async);

        // The first change aborts the poll…
        prepareStuckPollResponse();
        updateMachine.debugAdvanceLoop();
        testBinding.notifyConnectivityChanged([.mobile]);
        async.elapse(const Duration(seconds: 1));
        checkLastRequest(lastEventId: 1, expectDontBlock: true);

        // …but another change soon after doesn't abort the retry
        // immediately…
        // (Let the loop run, so that an abort would show up as a retry.)
        prepareHeartbeat(2);
        updateMachine.debugAdvanceLoop();
        async.elapse(const Duration(seconds: 4));
        testBinding.notifyConnectivityChanged([.wifi]);
        async.elapse(const Duration(seconds: 4));
        check(connection.lastRequest).isNull();

        // …only when the deferred signal comes at the cooldown's end:
        // the retry predates that change, so its connection is suspect too.
        async.elapse(const Duration(seconds: 2));
        checkLastRequest(lastEventId: 1, expectDontBlock: true);
        check(updateMachine.lastEventId).equals(2);
      }));

      test('deferred retry signal: no abort once a fresh request has started', () => awaitFakeAsync((async) async {
        BackoffMachine.debugDuration = const Duration(seconds: 1);
        addTearDown(() => BackoffMachine.debugDuration = null);
        await preparePoll(lastEventId: 1);

        startStuckPoll(async);

        // A change aborts the poll; the retry is slow but healthy.
        prepareHeartbeat(2, delay: const Duration(seconds: 5));
        updateMachine.debugAdvanceLoop();
        testBinding.notifyConnectivityChanged([.mobile]);
        final cooldownEnd = async.elapsed + ConnectivityMonitor.retrySignalCooldown;
        async.elapse(const Duration(seconds: 1));
        checkLastRequest(lastEventId: 1, expectDontBlock: true);

        // Another change lands during the cooldown, deferred.
        async.elapse(const Duration(seconds: 2));
        testBinding.notifyConnectivityChanged([.wifi]);
        async.flushMicrotasks();
        check(connection.lastRequest).isNull();

        // The retry completes, and the next poll goes out --
        // a request made after the change, on the current network.
        prepareStuckPollResponse();
        updateMachine.debugAdvanceLoop();
        async.elapse(const Duration(seconds: 3));
        checkLastRequest(lastEventId: 2);
        check(updateMachine.lastEventId).equals(2);

        // So when the cooldown ends, the deferred change is moot:
        // the poll is left alone.
        async.elapse(cooldownEnd - async.elapsed);
        check(connection.lastRequest).isNull();
        check(store).isRecoveringEventStream.isFalse();
      }));

      test('no effect after dispose', () => awaitFakeAsync((async) async {
        await preparePoll(lastEventId: 1);

        updateMachine.dispose();
        testBinding.notifyConnectivityChanged([.mobile]);
        async.flushMicrotasks();
      }));
    });

    group('report error', () {
      String? lastReportedError;
      String? takeLastReportedError() {
        final result = lastReportedError;
        lastReportedError = null;
        return result;
      }

      Future<void> logReportedError(String? message, {String? details}) async {
        if (message == null) return;
        lastReportedError = '$message\n$details';
      }

      Future<void> prepare() async {
        reportErrorToUserBriefly = logReportedError;
        addTearDown(() => reportErrorToUserBriefly = defaultReportErrorToUserBriefly);
        await preparePoll(lastEventId: 1);
      }

      void pollAndFail(FakeAsync async, {bool shouldCheckRequest = true, bool expectDontBlock = false}) {
        updateMachine.debugAdvanceLoop();
        async.elapse(Duration.zero);
        if (shouldCheckRequest) {
          checkLastRequest(lastEventId: 1, expectDontBlock: expectDontBlock);
        }
        check(store).isRecoveringEventStream.isTrue();
      }

      Subject<String> checkReported(void Function() prepareError) {
        return awaitFakeAsync((async) async {
          await prepare();
          prepareError();
          // No need to check on the request; there's no later step of this test
          // for it to be needed as setup for.
          pollAndFail(async, shouldCheckRequest: false);
          return check(takeLastReportedError()).isNotNull();
        });
      }

      Subject<String> checkLateReported(void Function() prepareError) {
        return awaitFakeAsync((async) async {
          await prepare();

          bool expectDontBlock = false;
          for (int i = 0; i < UpdateMachine.transientFailureCountNotifyThreshold; i++) {
            prepareError();
            pollAndFail(async, expectDontBlock: expectDontBlock);
            expectDontBlock = true;
            check(takeLastReportedError()).isNull();
            async.flushTimers();
            if (!identical(store, globalStore.perAccountSync(store.accountId))) {
              // Store was reloaded.
              updateFromGlobalStore();
              updateMachine.debugPauseLoop();
              updateMachine.poll();
              // Loading indicator is cleared on successful /register;
              // we don't need dont_block for the new queue's first poll.
              expectDontBlock = false;
            }
          }

          prepareError();
          pollAndFail(async, expectDontBlock: expectDontBlock);
          return check(takeLastReportedError()).isNotNull();
        });
      }

      void checkNotReported(void Function() prepareError) {
        return awaitFakeAsync((async) async {
          await prepare();

          bool expectDontBlock = false;
          for (int i = 0; i < UpdateMachine.transientFailureCountNotifyThreshold; i++) {
            prepareError();
            pollAndFail(async, expectDontBlock: expectDontBlock);
            expectDontBlock = true;
            check(takeLastReportedError()).isNull();
            async.flushTimers();
            if (!identical(store, globalStore.perAccountSync(store.accountId))) {
              // Store was reloaded.
              updateFromGlobalStore();
              updateMachine.debugPauseLoop();
              updateMachine.poll();
              // Loading indicator is cleared on successful /register;
              // we don't need dont_block for the new queue's first poll.
              expectDontBlock = false;
            }
          }

          prepareError();
          pollAndFail(async, expectDontBlock: expectDontBlock);
          // Still no error reported, even after the same number of iterations
          // where other errors get reported (as [checkLateReported] checks).
          check(takeLastReportedError()).isNull();
        });
      }

      test('report unexpected error within loop', () {
        checkReported(prepareUnexpectedLoopError);
      });

      test('ignore NetworkException from failed connection', () {
        checkNotReported(prepareNetworkExceptionConnectionFailed);
      });

      test('eventually report NetworkException with NetworkExceptionKind.other', () {
        checkLateReported(prepareNetworkExceptionOther).startsWith(
          "Error connecting to Zulip. Retrying…\n"
          "Error connecting to Zulip at");
      });

      test('eventually report Server5xxException', () {
        checkLateReported(prepareServer5xxException).startsWith(
          "Error connecting to Zulip. Retrying…\n"
          "Error connecting to Zulip at");
      });

      test('report MalformedServerResponseException', () {
        checkReported(prepareMalformedServerResponseException).startsWith(
          "Error connecting to Zulip. Retrying…\n"
          "Error connecting to Zulip at");
      });

      test('report rate limit: code RATE_LIMIT_HIT', () {
        checkLateReported(prepareRateLimitExceptionCode).startsWith(
          "Error connecting to Zulip. Retrying…\n"
          "Error connecting to Zulip at");
      });

      test('report rate limit: status 429 ZulipApiException', () {
        checkLateReported(prepareRateLimitExceptionStatus).startsWith(
          "Error connecting to Zulip. Retrying…\n"
          "Error connecting to Zulip at");
      });

      test('report rate limit: status 429 MalformedServerResponseException', () {
        checkLateReported(prepareRateLimitExceptionMalformed).startsWith(
          "Error connecting to Zulip. Retrying…\n"
          "Error connecting to Zulip at");
      });

      test('report generic ZulipApiException', () {
        checkReported(prepareZulipApiExceptionBadRequest).startsWith(
          "Error connecting to Zulip. Retrying…\n"
          "Error connecting to Zulip at");
      });

      test('ignore expired queue', () {
        checkNotReported(prepareExpiredEventQueue);
      });

      test('nicely report handleEvent error', () {
        checkReported(prepareHandleEventError).matchesPattern(RegExp(
          r"Error handling a Zulip event\. Retrying connection…\n"
          r"Error handling a Zulip event from \S+; will retry\.\n"
          r"\n"
          r"Error: .*channel\.dart.. Failed assertion.*"
        ));
      });
    });
  });

  group('UpdateMachine.poll reload failure', () {
    late UpdateMachineTestGlobalStore globalStore;

    Future<void> prepareReload(FakeAsync async, {
      required void Function(FakeApiConnection) prepareRegisterQueueResponse,
    }) async {
      globalStore = UpdateMachineTestGlobalStore(accounts: [eg.selfAccount]);

      final store = await globalStore.perAccount(eg.selfAccount.id);
      final updateMachine = store.updateMachine!;

      final connection = store.connection as FakeApiConnection;
      connection.prepare(
        apiException: eg.apiExceptionBadEventQueueId());
      globalStore.prepareRegisterQueueResponse = prepareRegisterQueueResponse;
      // When we reload, we should get a new connection,
      // just like when the app runs live. This is more realistic,
      // and we don't want a glitch where we try to double-close a connection
      // just because of the test infrastructure. (One of the tests
      // logs out the account, and the connection shouldn't be used after that.)
      globalStore.clearCachedApiConnections();
      updateMachine.debugAdvanceLoop();
      async.elapse(Duration.zero); // the bad-event-queue error arrives
      check(store).isRecoveringEventStream.isTrue();
    }

    test('user logged out before new store is loaded', () => awaitFakeAsync((async) async {
      await prepareReload(async, prepareRegisterQueueResponse: (connection) {
        connection.prepare(
          delay: TestGlobalStore.removeAccountDuration + Duration(seconds: 1),
          json: eg.initialSnapshot().toJson());
      });

      globalStore.clearCachedApiConnections();
      await logOutAccount(globalStore, eg.selfAccount.id);
      check(globalStore.takeDoRemoveAccountCalls()).single.equals(eg.selfAccount.id);

      async.elapse(TestGlobalStore.removeAccountDuration);
      check(globalStore.perAccountSync(eg.selfAccount.id)).isNull();

      async.flushTimers();
      // Reload never succeeds and there are no unhandled errors.
      check(globalStore.perAccountSync(eg.selfAccount.id)).isNull();
    }));

    test('new store is not loaded, gets HTTP 401 error instead', () => awaitFakeAsync((async) async {
      await prepareReload(async, prepareRegisterQueueResponse: (connection) {
        connection.prepare(
          delay: Duration(seconds: 1),
          apiException: eg.apiExceptionUnauthorized());
      });

      async.elapse(const Duration(seconds: 1));
      check(globalStore.takeDoRemoveAccountCalls()).single.equals(eg.selfAccount.id);

      async.elapse(TestGlobalStore.removeAccountDuration);
      check(globalStore.perAccountSync(eg.selfAccount.id)).isNull();

      async.flushTimers();
      // Reload never succeeds and there are no unhandled errors.
      check(globalStore.perAccountSync(eg.selfAccount.id)).isNull();
    }));

    test('new store is not loaded, gets InitialSnapshot with ancient server version', () => awaitFakeAsync((async) async {
      final json = eg.initialSnapshot(zulipFeatureLevel: eg.ancientZulipFeatureLevel).toJson();
      await prepareReload(async, prepareRegisterQueueResponse: (connection) {
        connection.prepare(
          delay: Duration(seconds: 1),
          json: json);
      });

      async.elapse(const Duration(seconds: 1));
      check(globalStore.takeDoRemoveAccountCalls()).single.equals(eg.selfAccount.id);

      async.elapse(TestGlobalStore.removeAccountDuration);
      check(globalStore.perAccountSync(eg.selfAccount.id)).isNull();

      async.flushTimers();
      // Reload never succeeds and there are no unhandled errors.
      check(globalStore.perAccountSync(eg.selfAccount.id)).isNull();
    }));

    test('new store is not loaded, gets malformed response with ancient server version', () => awaitFakeAsync((async) async {
      final json = eg.initialSnapshot(zulipFeatureLevel: eg.ancientZulipFeatureLevel).toJson();
      json['realm_emoji'] = 123;
      check(() => InitialSnapshot.fromJson(json)).throws<void>();
      await prepareReload(async, prepareRegisterQueueResponse: (connection) {
        connection.prepare(
          delay: Duration(seconds: 1),
          json: json);
      });

      async.elapse(const Duration(seconds: 1));
      check(globalStore.takeDoRemoveAccountCalls()).single.equals(eg.selfAccount.id);

      async.elapse(TestGlobalStore.removeAccountDuration);
      check(globalStore.perAccountSync(eg.selfAccount.id)).isNull();

      async.flushTimers();
      // Reload never succeeds and there are no unhandled errors.
      check(globalStore.perAccountSync(eg.selfAccount.id)).isNull();
    }));
  });

  group('UpdateMachine stores server data', () {
    late UpdateMachineTestGlobalStore globalStore;
    late PerAccountStore store;
    late UpdateMachine updateMachine;
    late FakeApiConnection connection;
    String? lastReportedError;

    ServerSnapshot? storedSnapshot() =>
      globalStore.backend.serverSnapshotOf(eg.selfAccount.id);
    List<ServerEventBatch> storedEventBatches() =>
      globalStore.backend.serverEventBatchesOf(eg.selfAccount.id);

    String registerQueueBody({required String queueId}) =>
      jsonEncode(eg.initialSnapshot(queueId: queueId, lastEventId: 1));

    /// Load the store, with an event queue 'queue1' at last event ID 1.
    ///
    /// The first poll request gets a heartbeat event with ID 2;
    /// unless [handleFirstPoll] is false, that's handled before this returns.
    Future<void> prepare(FakeAsync async, {
      void Function(FakeApiConnection)? prepareRegisterQueueResponse,
      Object? storeServerSnapshotError,
      bool? messageDatabase,
      bool handleFirstPoll = true,
    }) async {
      addTearDown(testBinding.reset);
      lastReportedError = null;
      reportErrorToUserBriefly = (message, {details}) async {
        if (message == null) return;
        lastReportedError = message;
      };
      addTearDown(() => reportErrorToUserBriefly = defaultReportErrorToUserBriefly);

      globalStore = UpdateMachineTestGlobalStore(accounts: [eg.selfAccount]);
      if (messageDatabase != null) {
        await globalStore.settings.setBool(BoolGlobalSetting.messageDatabase, messageDatabase);
      }
      globalStore.backend.storeServerSnapshotError = storeServerSnapshotError;
      globalStore.prepareRegisterQueueResponse = prepareRegisterQueueResponse
        ?? (connection) => connection.prepare(body: registerQueueBody(queueId: 'queue1'));
      store = await globalStore.perAccount(eg.selfAccount.id);
      updateMachine = store.updateMachine!;
      connection = store.connection as FakeApiConnection;
      connection.takeRequests();
      async.flushMicrotasks();
      if (handleFirstPoll) {
        async.elapse(Duration.zero);
        check(updateMachine.lastEventId).equals(2);
      }
    }

    Map<String, dynamic> rawEvent(Event event) =>
      jsonDecode(jsonEncode(event)) as Map<String, dynamic>;

    List<Object?> decodeEvents(ServerEventBatch batch) =>
      jsonDecode(utf8.decode(batch.data)) as List<Object?>;

    void preparePollResponse(List<Map<String, dynamic>> rawEvents) {
      connection.prepare(json: {'events': rawEvents, 'queue_id': 'queue1'});
    }

    /// Let the poll loop make a request, and handle the response.
    void advancePoll(FakeAsync async) {
      updateMachine.debugAdvanceLoop();
      async.elapse(Duration.zero);
    }

    void checkPollRequest({required int lastEventId}) {
      check(connection.takeRequests()).single.isA<http.Request>()
        ..method.equals('GET')
        ..url.path.equals('/api/v1/events')
        ..url.queryParameters['last_event_id'].equals(lastEventId.toString());
    }

    void checkPollingContinues(FakeAsync async, {required int lastEventId}) {
      preparePollResponse([rawEvent(HeartbeatEvent(id: lastEventId + 1))]);
      advancePoll(async);
      checkPollRequest(lastEventId: lastEventId);
      check(updateMachine.lastEventId).equals(lastEventId + 1);
      check(globalStore.perAccountSync(eg.selfAccount.id)).identicalTo(store);
      check(store).isRecoveringEventStream.isFalse();
      check(lastReportedError).isNull();
    }

    final messageEvent = {
      ...rawEvent(eg.messageEvent(eg.dmMessage(id: 1003,
        from: eg.otherUser, to: [eg.selfUser]))),
      'id': 3,
      'some_unknown_field': [1, 2],
    };

    final now = DateTime.utc(2026, 11, 12, 10, 30);

    test('store register response', () => awaitFakeAsync(initialTime: now, (async) async {
      testBinding.packageInfoResult = eg.packageInfo(
        version: '2.3.4', buildNumber: '567');
      final body = jsonEncode({
        ...eg.initialSnapshot(queueId: 'queue1', lastEventId: 1).toJson(),
        'some_unknown_field': [1, 2],
      });
      await prepare(async, handleFirstPoll: false,
        prepareRegisterQueueResponse: (connection) => connection.prepare(body: body));
      check(storedSnapshot()).isNotNull()
        ..accountId.equals(eg.selfAccount.id)
        ..queueId.equals('queue1')
        ..lastEventId.equals(1)
        ..appVersion.equals('2.3.4+567')
        ..timestamp.equals(now.millisecondsSinceEpoch ~/ 1000);
      check(globalStore.backend.serverSnapshotDataOf(eg.selfAccount.id))
        .isNotNull().deepEquals(utf8.encode(body));
      check(storedEventBatches()).isEmpty();
    }));

    test('store response of successful register attempt only', () => awaitFakeAsync((async) async {
      final body = registerQueueBody(queueId: 'queue1');
      await prepare(async, handleFirstPoll: false,
        prepareRegisterQueueResponse: (connection) => connection
          ..prepare(body: body.substring(0, 100),
            bodyException: http.ClientException('connection reset'))
          ..prepare(body: body));
      check(globalStore.backend.serverSnapshotDataOf(eg.selfAccount.id))
        .isNotNull().deepEquals(utf8.encode(body));
    }));

    test('nothing stored when app version unknown', () => awaitFakeAsync((async) async {
      testBinding.packageInfoResult = null;
      await prepare(async);
      check(storedSnapshot()).isNull();

      preparePollResponse([messageEvent]);
      advancePoll(async);
      checkPollRequest(lastEventId: 2);
      check(storedSnapshot()).isNull();
      check(storedEventBatches()).isEmpty();
      checkPollingContinues(async, lastEventId: 3);
    }));

    test('heartbeat advances ack point, without storing batch', () => awaitFakeAsync((async) async {
      await prepare(async, handleFirstPoll: false);
      check(storedSnapshot()!).lastEventId.equals(1);

      async.elapse(Duration.zero);
      check(updateMachine.lastEventId).equals(2);
      check(storedSnapshot()!).lastEventId.equals(2);
      check(storedEventBatches()).isEmpty();
    }));

    test('append each batch, without ephemeral events', () => awaitFakeAsync((async) async {
      await prepare(async);

      preparePollResponse([
        messageEvent,
        {'id': 4, 'type': 'typing', 'op': 'start', 'message_type': 'direct',
          'sender': {'user_id': eg.otherUser.userId, 'email': eg.otherUser.email},
          'recipients': [eg.selfUser, eg.otherUser].map((user) =>
            {'user_id': user.userId, 'email': user.email}).toList()},
        rawEvent(PresenceEvent(id: 5, userId: eg.otherUser.userId,
          serverTimestamp: 1000,
          presence: {'website': PerClientPresence(client: 'website',
            status: PresenceStatus.active, timestamp: 1000, pushable: false)})),
      ]);
      advancePoll(async);
      checkPollRequest(lastEventId: 2);
      check(storedEventBatches()).single
        ..queueId.equals('queue1')
        ..lastEventId.equals(5)
        ..has(decodeEvents, 'events').deepEquals([messageEvent]);
      check(storedSnapshot()!).lastEventId.equals(5);

      final settingsEvent = rawEvent(UserSettingsUpdateEvent(id: 6,
        property: UserSettingName.twentyFourHourTime, value: true));
      preparePollResponse([settingsEvent]);
      advancePoll(async);
      checkPollRequest(lastEventId: 5);
      check(storedEventBatches()).deepEquals(<Condition<Object?>>[
        (it) => it.isA<ServerEventBatch>().lastEventId.equals(5),
        (it) => it.isA<ServerEventBatch>()
          ..lastEventId.equals(6)
          ..has(decodeEvents, 'events').deepEquals([settingsEvent]),
      ]);
      check(storedSnapshot()!).lastEventId.equals(6);
    }));

    test('append completes before next poll request', () => awaitFakeAsync((async) async {
      await prepare(async);
      final gate = Completer<void>();
      globalStore.backend.appendServerEventsGate = gate.future;

      preparePollResponse([messageEvent]);
      advancePoll(async);
      checkPollRequest(lastEventId: 2);
      updateMachine.debugAdvanceLoop();
      async.elapse(Duration.zero);
      check(connection.takeRequests()).isEmpty();
      check(updateMachine.lastEventId).equals(2);
      check(storedEventBatches()).isEmpty();

      preparePollResponse([rawEvent(HeartbeatEvent(id: 4))]);
      gate.complete();
      async.flushMicrotasks();
      check(storedEventBatches()).single.lastEventId.equals(3);
      checkPollRequest(lastEventId: 3);
    }));

    test('nothing appended when handling event fails', () => awaitFakeAsync((async) async {
      await prepare(async);
      final channel = eg.stream();
      await store.addStream(channel);
      // Break an invariant, so that handling the event throws;
      // compare `prepareHandleEventError` above.
      store.streamsByName.remove(channel.name);
      globalStore.clearCachedApiConnections();

      preparePollResponse([
        messageEvent,
        rawEvent(ChannelDeleteEvent(id: 4, channelIds: [channel.streamId])),
      ]);
      advancePoll(async);
      check(store).isRecoveringEventStream.isTrue();
      check(storedEventBatches()).isEmpty();
      check(storedSnapshot()!)
        ..queueId.equals('queue1')
        ..lastEventId.equals(2);
    }));

    test('reload replaces snapshot and drops batches', () => awaitFakeAsync((async) async {
      await prepare(async);
      preparePollResponse([messageEvent]);
      advancePoll(async);
      check(storedEventBatches()).length.equals(1);

      connection.prepare(apiException: eg.apiExceptionBadEventQueueId(
        queueId: store.queueId));
      globalStore.prepareRegisterQueueResponse = (connection) {
        connection.prepare(body: registerQueueBody(queueId: 'queue2'));
      };
      globalStore.clearCachedApiConnections();
      advancePoll(async);
      async.flushMicrotasks();
      check(globalStore.perAccountSync(eg.selfAccount.id))
        .isNotNull().not((it) => it.identicalTo(store));
      check(storedSnapshot()).isNotNull().queueId.equals('queue2');
      check(storedEventBatches()).isEmpty();
    }));

    test('reload carries pending markReadFromScroll IDs still unread in new snapshot', () => awaitFakeAsync((async) async {
      await prepare(async);
      final channel = eg.stream();
      await store.addStream(channel);
      final m1 = eg.streamMessage(id: 101, stream: channel, flags: []);
      final m2 = eg.streamMessage(id: 102, stream: channel, flags: []);
      await store.addMessages([m1, m2]);

      connection.prepare(apiException: eg.apiExceptionBadEventQueueId(
        queueId: store.queueId));
      globalStore.prepareRegisterQueueResponse = (newConn) {
        newConn.prepare(
          delay: const Duration(milliseconds: 50),
          json: eg.initialSnapshot(
            queueId: 'queue2',
            lastEventId: 1,
            streams: [channel],
            unreadMsgs: eg.unreadMsgs(channels: [
              eg.unreadChannelMsgs(
                streamId: channel.streamId,
                topic: m1.topic.apiName,
                unreadMessageIds: [m1.id],
              ),
            ]),
          ).toJson(),
        );
      };
      advancePoll(async);
      check(store).isRecoveringEventStream.isTrue();

      store.markReadFromScroll([m1.id, m2.id]);
      check(connection.takeRequests().where((r) => r.url.path == '/api/v1/messages/flags')).isEmpty();

      final newConnection = globalStore.apiConnectionFromAccount(eg.selfAccount) as FakeApiConnection;
      newConnection.prepare(json: UpdateMessageFlagsResult(messages: [m1.id]).toJson());

      async.elapse(const Duration(milliseconds: 50));
      final newStore = globalStore.perAccountSync(eg.selfAccount.id)!;
      check(newStore).not((it) => it.identicalTo(store));

      async.elapse(const Duration(milliseconds: 500));
      final flagRequests = newConnection.takeRequests()
        .where((r) => r.url.path == '/api/v1/messages/flags')
        .toList();
      check(flagRequests).single.isA<http.Request>()
        ..method.equals('POST')
        ..bodyFields.deepEquals({
          'messages': jsonEncode([m1.id]),
          'op': 'add',
          'flag': 'read',
        });
      // Replacement store also reflects the carried-over local read state immediately.
      check(newStore.unreads.isUnread(m1.id)).equals(false);
    }));

    test('persists offline read marking in MessageDatabase across cold restart and flushes when back online', () => awaitFakeAsync((async) async {
      final channel = eg.stream(streamId: 50, name: 'GoCassini');
      final m1 = eg.streamMessage(id: 501, stream: channel, topic: 'Cassini Live', flags: []);
      final m2 = eg.streamMessage(id: 502, stream: channel, topic: 'Cassini Live', flags: []);
      final m3 = eg.streamMessage(id: 503, stream: channel, topic: 'Other Topic', flags: []);

      final snapJson = jsonDecode(jsonEncode(eg.initialSnapshot(
        queueId: 'queue1',
        lastEventId: 1,
        maxMessageId: 503,
        streams: [channel],
        subscriptions: [eg.subscription(channel)],
        unreadMsgs: eg.unreadMsgs(channels: [
          eg.unreadChannelMsgs(
            streamId: channel.streamId,
            topic: 'Cassini Live',
            unreadMessageIds: [m1.id, m2.id],
          ),
          eg.unreadChannelMsgs(
            streamId: channel.streamId,
            topic: 'Other Topic',
            unreadMessageIds: [m3.id],
          ),
        ]),
      ))) as Map<String, dynamic>;
      for (final sub in (snapJson['subscriptions'] as List<dynamic>)) {
        if (sub is Map<String, dynamic> && sub['color'] is int) {
          final color = sub['color'] as int;
          sub['color'] = '#${(color & 0xffffff).toRadixString(16).padLeft(6, '0')}';
        }
      }

      await prepare(
        async,
        messageDatabase: true,
        prepareRegisterQueueResponse: (conn) => conn.prepare(json: snapJson),
      );
      final backend = globalStore.backend;
      final writer = backend.messageDbWriterForAccount(eg.selfAccount.id);

      // Seed m1..m2 into MessageDatabase via reconcileMessages while online.
      final ticket = store.openFetchTicket(channelId: channel.streamId);
      store.reconcileMessages(
        [m1, m2],
        ticket: ticket,
        coverageRequest: FetchCoverageRequest(
          narrow: TopicNarrow(channel.streamId, eg.t('Cassini Live')),
          numBefore: 50,
          numAfter: 50,
          includeAnchor: true,
          foundOldest: true,
          foundNewest: true,
          historyLimited: false,
          resolvedAnchor: m2.id,
        ),
      );
      store.closeFetchTicket(ticket);
      await writer.drainForTesting();

      // Go offline and read m1 by scrolling, then mark the topic as read.
      globalStore.connectivityMonitor;
      async.flushMicrotasks();
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.none]);
      async.flushMicrotasks();

      store.markReadFromScroll([m1.id]);
      store.markNarrowAsReadAndQueue(TopicNarrow(channel.streamId, eg.t('Cassini Live')));
      await writer.drainForTesting();

      check(store.unreads.countInTopicNarrow(channel.streamId, eg.t('Cassini Live'))).equals(0);
      check(store.unreads.countInTopicNarrow(channel.streamId, eg.t('Other Topic'))).equals(1);
      check(connection.takeRequests().where((r) => r.url.path.contains('/messages/flags'))).isEmpty();

      // Simulate killing the app and restarting cold while STILL offline, reusing the same backend/DB.
      testBinding.connectivityResult = const [ConnectivityResult.none];
      addTearDown(testBinding.reset);
      globalStore.dispose();

      final restartedGlobalStore = UpdateMachineTestGlobalStore(
        backend: backend,
        accounts: [eg.selfAccount],
      )
        ..expectedLoad = ExpectedLoad.persisted
        ..prepareResumedPollResponse = (conn) =>
            conn.prepare(httpException: const SocketException('offline'));
      await restartedGlobalStore.settings.setBool(BoolGlobalSetting.messageDatabase, true);
      restartedGlobalStore.connectivityMonitor;
      async.flushMicrotasks();

      final restartedConn =
        restartedGlobalStore.apiConnectionFromAccount(eg.selfAccount) as FakeApiConnection;
      final restartedStore = await restartedGlobalStore.perAccount(eg.selfAccount.id);
      async.elapse(Duration.zero);
      await writer.drainForTesting();

      // Persisted pending mark-read kept m1 and m2 read across cold restart!
      check(restartedStore.unreads.countInTopicNarrow(channel.streamId, eg.t('Cassini Live'))).equals(0);
      check(restartedStore.unreads.isUnread(m1.id)).equals(false);
      check(restartedStore.unreads.isUnread(m2.id)).equals(false);
      check(restartedStore.unreads.isUnread(m3.id)).equals(true);

      final localWindow = await restartedStore.localWindowAsync(
        TopicNarrow(channel.streamId, eg.t('Cassini Live')),
        AnchorCode.newest,
        50,
        50,
        afterFailure: true,
      );
      check(localWindow).isNotNull();
      check(localWindow!.messages.map((m) => m.flags.contains(MessageFlag.read)))
        .deepEquals([true, true]);

      // Reconnect: event stream recovers (first aborting the initial poll backoff,
      // then advancing the debug-paused loop) and pending mark-read IDs flush to server!
      restartedConn.clearPreparedResponses();
      restartedConn.prepare(json: GetEventsResult(events: [], queueId: restartedStore.queueId).toJson());
      restartedConn.prepare(json: UpdateMessageFlagsResult(messages: [m1.id, m2.id]).toJson());
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.wifi]);
      async.flushMicrotasks();
      restartedStore.updateMachine!.debugAdvanceLoop();

      async.elapse(Duration.zero);
      await writer.drainForTesting();

      final flagRequests = restartedConn.takeRequests()
        .where((http.BaseRequest r) => r.url.path == '/api/v1/messages/flags')
        .toList();
      check(flagRequests).single.isA<http.Request>()
        ..method.equals('POST')
        ..bodyFields.deepEquals({
          'messages': jsonEncode([m1.id, m2.id]),
          'op': 'add',
          'flag': 'read',
        });

      // Immediately after HTTP 200 (before the UpdateMessageFlagsAddEvent arrives on
      // getEvents), the IDs are retained as a sent-overlay bridge (so an offline kill
      // right here still shows them as read) and no longer queued as unsent messageIds!
      final bridgeInDb = await writer.runRead(
        (db) => db.loadPendingMarkReadInTxn(eg.selfAccount.id),
      );
      check(bridgeInDb).isNotNull()
        ..has((x) => x.messageIds, 'messageIds').isEmpty()
        ..has((x) => x.sentOverlayMessageIds, 'sentOverlayMessageIds').deepEquals([m1.id, m2.id])
        ..has((x) => x.narrows, 'narrows').isEmpty();

      // Once an event batch past lastEventId (which started at 2) is persisted,
      // the sent-overlay rows are pruned!
      restartedConn.prepare(json: GetEventsResult(
        events: [
          UpdateMessageFlagsAddEvent(
            id: 3,
            flag: MessageFlag.read,
            messages: [m1.id, m2.id],
            all: false,
          ),
        ],
        queueId: restartedStore.queueId,
      ).toJson());
      restartedStore.updateMachine!.debugAdvanceLoop();
      async.elapse(Duration.zero);
      await writer.drainForTesting();

      final remainingInDb = await writer.runRead(
        (db) => db.loadPendingMarkReadInTxn(eg.selfAccount.id),
      );
      check(remainingInDb).isNotNull()
        ..has((x) => x.messageIds, 'messageIds').isEmpty()
        ..has((x) => x.sentOverlayMessageIds, 'sentOverlayMessageIds').deepEquals([m1.id, m2.id])
        ..has((x) => x.narrows, 'narrows').isEmpty();

      restartedGlobalStore.dispose();
      await backend.closeMessageDb();
      async.elapse(const Duration(seconds: 15));
    }));

    test('persists narrow-level offline mark-as-read when oldUnreadsMissing is true across cold restart', () => awaitFakeAsync((async) async {
      final channel = eg.stream(streamId: 60, name: 'GoCassini');
      final m1 = eg.streamMessage(id: 601, stream: channel, topic: 'Cassini Live', flags: []);

      final snapJson = jsonDecode(jsonEncode(eg.initialSnapshot(
        queueId: 'queue-narrow-read',
        lastEventId: 1,
        maxMessageId: 601,
        streams: [channel],
        subscriptions: [eg.subscription(channel)],
        unreadMsgs: eg.unreadMsgs(
          oldUnreadsMissing: true,
          channels: [
            eg.unreadChannelMsgs(
              streamId: channel.streamId,
              topic: 'Cassini Live',
              unreadMessageIds: [m1.id],
            ),
          ],
        ),
      ))) as Map<String, dynamic>;
      for (final sub in (snapJson['subscriptions'] as List<dynamic>)) {
        if (sub is Map<String, dynamic> && sub['color'] is int) {
          final color = sub['color'] as int;
          sub['color'] = '#${(color & 0xffffff).toRadixString(16).padLeft(6, '0')}';
        }
      }

      await prepare(
        async,
        messageDatabase: true,
        prepareRegisterQueueResponse: (conn) => conn.prepare(json: snapJson),
      );
      final backend = globalStore.backend;
      final writer = backend.messageDbWriterForAccount(eg.selfAccount.id);

      globalStore.connectivityMonitor;
      async.flushMicrotasks();
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.none]);
      async.flushMicrotasks();

      final topicNarrow = TopicNarrow(channel.streamId, eg.t('Cassini Live'));
      store.markNarrowAsReadAndQueue(topicNarrow);
      await writer.drainForTesting();
      check(store.unreads.countInNarrow(topicNarrow)).equals(0);

      // Simulate cold restart while still offline.
      testBinding.connectivityResult = const [ConnectivityResult.none];
      addTearDown(testBinding.reset);
      globalStore.dispose();

      final restartedGlobalStore = UpdateMachineTestGlobalStore(
        backend: backend,
        accounts: [eg.selfAccount],
      )
        ..expectedLoad = ExpectedLoad.persisted
        ..prepareResumedPollResponse = (conn) =>
            conn.prepare(httpException: const SocketException('offline'));
      await restartedGlobalStore.settings.setBool(BoolGlobalSetting.messageDatabase, true);
      restartedGlobalStore.connectivityMonitor;
      async.flushMicrotasks();

      final restartedConn =
        restartedGlobalStore.apiConnectionFromAccount(eg.selfAccount) as FakeApiConnection;
      final restartedStore = await restartedGlobalStore.perAccount(eg.selfAccount.id);
      async.elapse(Duration.zero);
      await writer.drainForTesting();

      check(restartedStore.unreads.countInNarrow(topicNarrow)).equals(0);

      // Reconnect: narrow task replays via /api/v1/messages/flags/narrow and clears from SQLite.
      restartedConn.clearPreparedResponses();
      restartedConn.prepare(json: GetEventsResult(events: [], queueId: restartedStore.queueId).toJson());
      restartedConn.prepare(json: UpdateMessageFlagsForNarrowResult(
        processedCount: 1,
        updatedCount: 1,
        firstProcessedId: m1.id,
        lastProcessedId: m1.id,
        foundOldest: true,
        foundNewest: true,
      ).toJson());
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.wifi]);
      async.flushMicrotasks();
      restartedStore.updateMachine!.debugAdvanceLoop();

      async.elapse(Duration.zero);
      await writer.drainForTesting();

      final narrowRequests = restartedConn.takeRequests()
        .where((http.BaseRequest r) => r.url.path == '/api/v1/messages/flags/narrow')
        .toList();
      check(narrowRequests).single.isA<http.Request>()
        ..method.equals('POST')
        ..bodyFields['anchor'].equals('601')
        ..bodyFields['include_anchor'].equals('true')
        ..bodyFields['num_before'].equals('1000')
        ..bodyFields['num_after'].equals('0');

      // Immediately after HTTP 200 (before an event batch past lastEventId is persisted),
      // the narrow row is marked isSentOverlayOnly=true to bridge offline restarts, then
      // pruned once the subsequent event batch is persisted!
      final bridgeInDb = await writer.runRead(
        (db) => db.loadPendingMarkReadInTxn(eg.selfAccount.id),
      );
      check(bridgeInDb).isNotNull()
        ..has((x) => x.messageIds, 'messageIds').isEmpty()
        ..has((x) => x.narrows, 'narrows').single.has((r) => r.isSentOverlayOnly, 'isSentOverlayOnly').isTrue();

      restartedConn.prepare(json: GetEventsResult(
        events: [
          UpdateMessageFlagsAddEvent(
            id: 3,
            flag: MessageFlag.read,
            messages: [m1.id],
            all: false,
          ),
        ],
        queueId: restartedStore.queueId,
      ).toJson());
      restartedStore.updateMachine!.debugAdvanceLoop();
      async.elapse(Duration.zero);
      await writer.drainForTesting();

      final remainingInDb = await writer.runRead(
        (db) => db.loadPendingMarkReadInTxn(eg.selfAccount.id),
      );
      check(remainingInDb).isNotNull()
        ..has((x) => x.messageIds, 'messageIds').isEmpty()
        ..has((x) => x.sentOverlayMessageIds, 'sentOverlayMessageIds').isEmpty()
        ..has((x) => x.narrows.where((n) => !n.isSentOverlayOnly), 'unsent narrows').isEmpty()
        ..has((x) => x.narrows, 'all narrows').length.equals(1);

      restartedGlobalStore.dispose();
      await backend.closeMessageDb();
      async.elapse(const Duration(seconds: 15));
    }));

    test('persists offline pending reads across cold restart even when BoolGlobalSetting.messageDatabase is false (default)', () => awaitFakeAsync((async) async {
      final channel = eg.stream(streamId: 61, name: 'GoCassini');
      final m1 = eg.streamMessage(id: 611, stream: channel, topic: 'Default Off', flags: []);

      final snapJson = jsonDecode(jsonEncode(eg.initialSnapshot(
        queueId: 'queue-default-db-off',
        lastEventId: 1,
        maxMessageId: 611,
        streams: [channel],
        subscriptions: [eg.subscription(channel)],
        unreadMsgs: eg.unreadMsgs(channels: [
          eg.unreadChannelMsgs(
            streamId: channel.streamId,
            topic: 'Default Off',
            unreadMessageIds: [m1.id],
          ),
        ]),
      ))) as Map<String, dynamic>;
      for (final sub in (snapJson['subscriptions'] as List<dynamic>)) {
        if (sub is Map<String, dynamic> && sub['color'] is int) {
          final color = sub['color'] as int;
          sub['color'] = '#${(color & 0xffffff).toRadixString(16).padLeft(6, '0')}';
        }
      }

      // Note: messageDatabase is FALSE (default)!
      await prepare(
        async,
        messageDatabase: false,
        prepareRegisterQueueResponse: (conn) => conn.prepare(json: snapJson),
      );
      check(globalStore.settings.getBool(BoolGlobalSetting.messageDatabase)).isFalse();
      final backend = globalStore.backend;
      final writer = backend.messageDbWriterForAccount(eg.selfAccount.id);

      globalStore.connectivityMonitor;
      async.flushMicrotasks();
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.none]);
      async.flushMicrotasks();

      store.markNarrowAsReadAndQueue(TopicNarrow(channel.streamId, eg.t('Default Off')));
      await writer.drainForTesting();
      check(store.unreads.countInTopicNarrow(channel.streamId, eg.t('Default Off'))).equals(0);

      // Kill app and cold-restart offline with messageDatabase still FALSE.
      globalStore.dispose();

      final restartedGlobalStore = UpdateMachineTestGlobalStore(
        backend: backend,
        accounts: [eg.selfAccount],
      )
        ..expectedLoad = ExpectedLoad.persisted
        ..prepareResumedPollResponse = (conn) =>
            conn.prepare(httpException: const SocketException('offline'));
      restartedGlobalStore.connectivityMonitor;
      async.flushMicrotasks();

      final restartedConn =
        restartedGlobalStore.apiConnectionFromAccount(eg.selfAccount) as FakeApiConnection;
      final restartedStore = await restartedGlobalStore.perAccount(eg.selfAccount.id);
      async.elapse(Duration.zero);
      await writer.drainForTesting();

      check(restartedStore.unreads.countInTopicNarrow(channel.streamId, eg.t('Default Off'))).equals(0);

      restartedConn.clearPreparedResponses();
      restartedConn.prepare(json: GetEventsResult(events: [], queueId: restartedStore.queueId).toJson());
      restartedConn.prepare(json: UpdateMessageFlagsResult(messages: [m1.id]).toJson());
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.wifi]);
      restartedStore.updateMachine!.debugAdvanceLoop();

      async.elapse(Duration.zero);
      await writer.drainForTesting();

      final flagReqs = restartedConn.takeRequests()
        .where((http.BaseRequest r) => r.url.path == '/api/v1/messages/flags')
        .toList();
      check(flagReqs).single.isA<http.Request>()
        .bodyFields['messages'].equals(jsonEncode([m1.id]));

      restartedGlobalStore.dispose();
      await backend.closeMessageDb();
      async.elapse(const Duration(seconds: 15));
    }));

    test('persisted cold start with skipped event log does not discard unsent pending IDs missing from stale snapshot, and does not flush before catch-up', () => awaitFakeAsync((async) async {
      final channel = eg.stream(streamId: 62, name: 'GoCassini');
      // Snapshot at t=0 has maxMessageId=700 and NO unread messages.
      final snapJson = jsonDecode(jsonEncode(eg.initialSnapshot(
        queueId: 'queue-skip-log',
        lastEventId: 1,
        maxMessageId: 700,
        streams: [channel],
        subscriptions: [eg.subscription(channel)],
        unreadMsgs: eg.unreadMsgs(channels: []),
      ))) as Map<String, dynamic>;
      for (final sub in (snapJson['subscriptions'] as List<dynamic>)) {
        if (sub is Map<String, dynamic> && sub['color'] is int) {
          final color = sub['color'] as int;
          sub['color'] = '#${(color & 0xffffff).toRadixString(16).padLeft(6, '0')}';
        }
      }

      final backend = TestGlobalStoreBackend();
      backend.seedServerData(
        eg.selfAccount.id,
        realmUrl: eg.selfAccount.realmUrl.toString(),
        userId: eg.selfAccount.userId,
        snapshotJson: snapJson,
        eventLogTruncated: true, // Forces skipEventLog=true and replaceImmediately=true!
        lastEventId: 50,
      );
      final writer = backend.messageDbWriterForAccount(eg.selfAccount.id);
      // Seed pending ID 750 (a post-snapshot message read offline before event log truncated).
      await writer.enqueueWrite((db, {required removalOnly}) async {
        await db.transaction(() => db.insertPendingMarkReadIdsInTxn(
          eg.selfAccount.id,
          [750],
          realmUrl: eg.selfAccount.realmUrl,
          userId: eg.selfAccount.userId,
        ));
      });
      await writer.drainForTesting();

      // Replacement store prepares /messages/flags response BEFORE replacement completes!
      final freshSnapJson = jsonDecode(jsonEncode(eg.initialSnapshot(
        queueId: 'queue-fresh',
        lastEventId: 60,
        maxMessageId: 750,
        streams: [channel],
        subscriptions: [eg.subscription(channel)],
        unreadMsgs: eg.unreadMsgs(channels: [
          eg.unreadChannelMsgs(
            streamId: channel.streamId,
            topic: 'Post Snapshot',
            unreadMessageIds: [750],
          ),
        ]),
      ))) as Map<String, dynamic>;
      for (final sub in (freshSnapJson['subscriptions'] as List<dynamic>)) {
        if (sub is Map<String, dynamic> && sub['color'] is int) {
          final color = sub['color'] as int;
          sub['color'] = '#${(color & 0xffffff).toRadixString(16).padLeft(6, '0')}';
        }
      }

      // Start CONNECTED! The persisted store must NOT send /messages/flags before replacement,
      // and must NOT delete ID 750 despite 750 being absent from the stale persisted snapshot!
      final connectedGlobal = UpdateMachineTestGlobalStore(
        backend: backend,
        accounts: [eg.selfAccount],
      )
        ..expectedLoad = ExpectedLoad.persistedReplaced
        ..prepareRegisterQueueResponse = (conn) {
          conn.prepare(json: freshSnapJson);
          conn.prepare(json: UpdateMessageFlagsResult(messages: [750]).toJson());
        };
      await connectedGlobal.settings.setBool(BoolGlobalSetting.messageDatabase, true);
      connectedGlobal.connectivityMonitor;
      async.flushMicrotasks();

      final persistedConn =
        connectedGlobal.apiConnectionFromAccount(eg.selfAccount) as FakeApiConnection;
      final persistedStore = await connectedGlobal.perAccount(eg.selfAccount.id);

      // Before replacement triggers (Duration.zero), NO requests were sent on persistedConn!
      check(persistedConn.takeRequests()).isEmpty();
      final pendingBeforeReplace = await writer.runRead(
        (db) => db.loadPendingMarkReadInTxn(eg.selfAccount.id),
      );
      check(pendingBeforeReplace!.messageIds).deepEquals([750]);

      // Now let _replaceStoreImmediately trigger _reloadPerAccount -> fresh /register!
      async.elapse(Duration.zero);
      await writer.drainForTesting();

      final replacedStore = connectedGlobal.perAccountSync(eg.selfAccount.id)!;
      check(replacedStore).not((it) => it.identicalTo(persistedStore));
      // Replacement store immediately reflects 750 as read locally AND flushes /messages/flags!
      check(replacedStore.unreads.isUnread(750)).equals(false);
      final replacedConn = replacedStore.connection as FakeApiConnection;
      final flagReqs = replacedConn.takeRequests()
        .where((http.BaseRequest r) => r.url.path == '/api/v1/messages/flags')
        .toList();
      check(flagReqs).single.isA<http.Request>()
        .bodyFields['messages'].equals(jsonEncode([750]));

      connectedGlobal.dispose();
      await backend.closeMessageDb();
      async.elapse(const Duration(seconds: 15));
    }));

    test('store replacement with gated writer persists carried-over IDs and narrows so a second restart never loses them', () => awaitFakeAsync((async) async {
      final channel = eg.stream(streamId: 63, name: 'GoCassini');
      final m1 = eg.streamMessage(id: 801, stream: channel, topic: 'Handoff', flags: []);

      final snap1 = jsonDecode(jsonEncode(eg.initialSnapshot(
        queueId: 'q-handoff-1',
        lastEventId: 1,
        maxMessageId: 801,
        streams: [channel],
        subscriptions: [eg.subscription(channel)],
        unreadMsgs: eg.unreadMsgs(
          oldUnreadsMissing: true,
          channels: [
            eg.unreadChannelMsgs(
              streamId: channel.streamId,
              topic: 'Handoff',
              unreadMessageIds: [m1.id],
            ),
          ],
        ),
      ))) as Map<String, dynamic>;
      for (final sub in (snap1['subscriptions'] as List<dynamic>)) {
        if (sub is Map<String, dynamic> && sub['color'] is int) {
          final color = sub['color'] as int;
          sub['color'] = '#${(color & 0xffffff).toRadixString(16).padLeft(6, '0')}';
        }
      }

      await prepare(
        async,
        messageDatabase: true,
        prepareRegisterQueueResponse: (conn) => conn.prepare(json: snap1),
      );
      final backend = globalStore.backend;
      final writer = backend.messageDbWriterForAccount(eg.selfAccount.id);

      // Trigger BAD_EVENT_QUEUE_ID so replacement store starts loading; delay /register by 50ms.
      connection.prepare(apiException: eg.apiExceptionBadEventQueueId(queueId: store.queueId));
      final snap2 = Map<String, dynamic>.of(snap1)..['queue_id'] = 'q-handoff-2';
      globalStore.prepareRegisterQueueResponse = (newConn) {
        newConn.prepare(delay: const Duration(milliseconds: 50), json: snap2);
      };
      advancePoll(async);

      // Pause network connectivity right before queueing offline actions during the 50ms reload window,
      // and gate the DB writer right AFTER replacement finishes its initMessageDbFromRegister!
      globalStore.connectivityMonitor;
      async.flushMicrotasks();
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.none]);
      async.flushMicrotasks();

      // At t=50ms, replacement store finishes /register and starts initMessageDbFromRegister.
      // Queue offline read actions on the old store right before _setPerAccount disposes oldStore!
      final topicWith = TopicNarrow(channel.streamId, eg.t('Handoff'), with_: 801);
      store.markReadFromScroll([m1.id]);
      store.markNarrowAsReadAndQueue(topicWith, maxMessageId: 801);

      async.elapse(const Duration(milliseconds: 50));
      await writer.drainForTesting();

      final newStore = globalStore.perAccountSync(eg.selfAccount.id)!;
      check(newStore).not((it) => it.identicalTo(store));
      check(newStore.unreads.countInTopicNarrow(channel.streamId, eg.t('Handoff'))).equals(0);

      // Verify SQLite has exactly 1 narrow row (with withMessageId=801 preserved) and ID 801 persisted!
      final persistedAfterHandoff = await writer.runRead(
        (db) => db.loadPendingMarkReadInTxn(eg.selfAccount.id),
      );
      check(persistedAfterHandoff).isNotNull();
      check(persistedAfterHandoff!.messageIds).deepEquals([m1.id]);
      check(persistedAfterHandoff.narrows).single
        ..has((r) => r.kind, 'kind').equals('topic')
        ..has((r) => r.withMessageId, 'withMessageId').equals(801)
        ..has((r) => r.maxMessageId, 'maxMessageId').equals(801);

      globalStore.dispose();
      await backend.closeMessageDb();
      async.elapse(const Duration(seconds: 15));
    }));

    test('identity mismatch purges pending reads when messageDatabase is false and when MessageDbWriter is poisoned', () => awaitFakeAsync((async) async {
      final channel = eg.stream(streamId: 64, name: 'GoCassini');
      final m1 = eg.streamMessage(id: 810, stream: channel, topic: 'Identity', flags: []);

      Map<String, dynamic> buildSnap({required String queueId, required User selfUser}) {
        final snap = jsonDecode(jsonEncode(eg.initialSnapshot(
          queueId: queueId,
          lastEventId: 1,
          maxMessageId: 810,
          realmUsers: [selfUser],
          streams: [channel],
          subscriptions: [eg.subscription(channel)],
          unreadMsgs: eg.unreadMsgs(
            oldUnreadsMissing: true,
            channels: [
              eg.unreadChannelMsgs(
                streamId: channel.streamId,
                topic: 'Identity',
                unreadMessageIds: [m1.id],
              ),
            ],
          ),
        ))) as Map<String, dynamic>;
        for (final sub in (snap['subscriptions'] as List<dynamic>)) {
          if (sub is Map<String, dynamic> && sub['color'] is int) {
            final color = sub['color'] as int;
            sub['color'] = '#${(color & 0xffffff).toRadixString(16).padLeft(6, '0')}';
          }
        }
        return snap;
      }

      // Case A: messageDatabase == false. User A queues CombinedFeedNarrow mark-as-read offline.
      await prepare(
        async,
        messageDatabase: false,
        prepareRegisterQueueResponse: (conn) =>
          conn.prepare(json: buildSnap(queueId: 'q-user-a', selfUser: eg.selfUser)),
      );
      final backend = globalStore.backend;
      final writer = backend.messageDbWriterForAccount(eg.selfAccount.id);

      globalStore.connectivityMonitor;
      async.flushMicrotasks();
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.none]);
      async.flushMicrotasks();

      store.markNarrowAsReadAndQueue(const CombinedFeedNarrow());
      await writer.drainForTesting();
      globalStore.dispose();

      // Restart connected with the same local accountId=1, but a DIFFERENT userId (User B)!
      // ServerSnapshot identity mismatch forces fresh /register -> initPendingMarkReadOnly;
      // User A's pending CombinedFeedNarrow MUST be purged and never mark User B's messages read!
      testBinding.connectivityResult = const [ConnectivityResult.wifi];
      final otherUser = eg.user(userId: eg.selfUser.userId + 500, email: 'other@example.com');
      final otherAccount = eg.selfAccount.copyWith(
        userId: otherUser.userId,
        email: otherUser.email,
      );
      final otherGlobal = UpdateMachineTestGlobalStore(
        backend: backend,
        accounts: [otherAccount],
      )
        ..expectedLoad = ExpectedLoad.network
        ..prepareRegisterQueueResponse = (conn) =>
          conn.prepare(json: buildSnap(queueId: 'q-user-b', selfUser: otherUser));
      otherGlobal.connectivityMonitor;
      async.flushMicrotasks();

      final otherStore = await otherGlobal.perAccount(otherAccount.id);
      async.elapse(Duration.zero);
      await writer.drainForTesting();

      check(otherStore.unreads.isUnread(m1.id)).equals(true);
      final otherConn = otherStore.connection as FakeApiConnection;
      check(otherConn.takeRequests().where((r) => r.url.path.contains('/messages/flags'))).isEmpty();

      // Case B: messageDatabase == true with a POISONED writer across identity mismatch!
      await otherGlobal.settings.setBool(BoolGlobalSetting.messageDatabase, true);
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.none]);
      async.flushMicrotasks();
      otherStore.markNarrowAsReadAndQueue(const CombinedFeedNarrow());
      await writer.drainForTesting();
      await writer.markPoisoned();
      check(writer.isPoisoned).isTrue();
      otherGlobal.dispose();

      testBinding.connectivityResult = const [ConnectivityResult.wifi];
      final backToSelfGlobal = UpdateMachineTestGlobalStore(
        backend: backend,
        accounts: [eg.selfAccount],
      )
        ..expectedLoad = ExpectedLoad.network
        ..prepareRegisterQueueResponse = (conn) =>
          conn.prepare(json: buildSnap(queueId: 'q-user-a2', selfUser: eg.selfUser));
      await backToSelfGlobal.settings.setBool(BoolGlobalSetting.messageDatabase, true);
      backToSelfGlobal.connectivityMonitor;
      async.flushMicrotasks();

      final selfStoreAgain = await backToSelfGlobal.perAccount(eg.selfAccount.id);
      async.elapse(Duration.zero);
      await writer.drainForTesting();

      // Even though writer was poisoned, ensureAccountInTxn ran and cleared User B's pending narrow!
      check(selfStoreAgain.unreads.isUnread(m1.id)).equals(true);
      final selfConnAgain = selfStoreAgain.connection as FakeApiConnection;
      check(selfConnAgain.takeRequests().where((r) => r.url.path.contains('/messages/flags'))).isEmpty();

      backToSelfGlobal.dispose();
      await backend.closeMessageDb();
      async.elapse(const Duration(seconds: 15));
    }));

    test('turning off BoolGlobalSetting.messageDatabase at runtime keeps pending mark-read persistence and cleanup active', () => awaitFakeAsync((async) async {
      final channel = eg.stream(streamId: 65, name: 'GoCassini');
      final m1 = eg.streamMessage(id: 821, stream: channel, topic: 'Toggle', flags: []);
      final m2 = eg.streamMessage(id: 822, stream: channel, topic: 'Toggle', flags: []);

      final snapJson = jsonDecode(jsonEncode(eg.initialSnapshot(
        queueId: 'q-toggle-db',
        lastEventId: 1,
        maxMessageId: 822,
        streams: [channel],
        subscriptions: [eg.subscription(channel)],
        unreadMsgs: eg.unreadMsgs(channels: [
          eg.unreadChannelMsgs(
            streamId: channel.streamId,
            topic: 'Toggle',
            unreadMessageIds: [m1.id, m2.id],
          ),
        ]),
      ))) as Map<String, dynamic>;
      for (final sub in (snapJson['subscriptions'] as List<dynamic>)) {
        if (sub is Map<String, dynamic> && sub['color'] is int) {
          final color = sub['color'] as int;
          sub['color'] = '#${(color & 0xffffff).toRadixString(16).padLeft(6, '0')}';
        }
      }

      await prepare(
        async,
        messageDatabase: true,
        prepareRegisterQueueResponse: (conn) => conn.prepare(json: snapJson),
      );
      final backend = globalStore.backend;
      final writer = backend.messageDbWriterForAccount(eg.selfAccount.id);

      globalStore.connectivityMonitor;
      async.flushMicrotasks();
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.none]);
      async.flushMicrotasks();

      // Queue m1 while messageDatabase is ON, then turn messageDatabase OFF at runtime
      // (which poisons the cache writer in memory), and queue m2 while messageDatabase is OFF!
      store.markReadFromScroll([m1.id]);
      await writer.drainForTesting();

      await globalStore.settings.setBool(BoolGlobalSetting.messageDatabase, false);
      async.flushMicrotasks();
      await writer.drainForTesting();
      check(writer.isPoisoned).isTrue();
      check(store.dbActive).isFalse();

      store.markReadFromScroll([m2.id]);
      await writer.drainForTesting();

      // Both m1 and m2 MUST be durably persisted in SQLite!
      final inDbBeforeFlush = await writer.enqueueAuxiliary(
        (db) => db.loadPendingMarkReadInTxn(eg.selfAccount.id),
      );
      check(inDbBeforeFlush!.messageIds).deepEquals([m1.id, m2.id]);

      // Reconnect and flush while writer is still poisoned: rows transition to sent-overlay
      // (with zero remaining unsent pending IDs) and are pruned once a fresh snapshot is stored!
      connection.clearPreparedResponses();
      connection.prepare(json: UpdateMessageFlagsResult(messages: [m1.id, m2.id]).toJson());
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.wifi]);
      async.elapse(Duration.zero);
      await writer.drainForTesting();

      preparePollResponse([
        rawEvent(UpdateMessageFlagsAddEvent(
          id: 3,
          flag: MessageFlag.read,
          messages: [m1.id, m2.id],
          all: false,
        )),
      ]);
      advancePoll(async);
      await writer.drainForTesting();

      final inDbAfterFlush = await writer.enqueueAuxiliary(
        (db) => db.loadPendingMarkReadInTxn(eg.selfAccount.id),
      );
      check(inDbAfterFlush).isNotNull()
        ..has((x) => x.messageIds, 'messageIds').isEmpty()
        ..has((x) => x.sentOverlayMessageIds, 'sentOverlayMessageIds').deepEquals([m1.id, m2.id]);

      globalStore.dispose();
      await backend.closeMessageDb();
      async.elapse(const Duration(seconds: 15));
    }));

    test('store replacement with complete Unreads (oldUnreadsMissing: false) preserves pending IDs in SQLite, and gated in-flight narrow insert never duplicates rows', () => awaitFakeAsync((async) async {
      final channel = eg.stream(streamId: 66, name: 'GoCassini');
      final m1 = eg.streamMessage(id: 831, stream: channel, topic: 'CompleteHandoff', flags: []);

      final snap1 = jsonDecode(jsonEncode(eg.initialSnapshot(
        queueId: 'q-complete-1',
        lastEventId: 1,
        maxMessageId: 831,
        streams: [channel],
        subscriptions: [eg.subscription(channel)],
        unreadMsgs: eg.unreadMsgs(
          oldUnreadsMissing: false, // Complete snapshot!
          channels: [
            eg.unreadChannelMsgs(
              streamId: channel.streamId,
              topic: 'CompleteHandoff',
              unreadMessageIds: [m1.id],
            ),
          ],
        ),
      ))) as Map<String, dynamic>;
      for (final sub in (snap1['subscriptions'] as List<dynamic>)) {
        if (sub is Map<String, dynamic> && sub['color'] is int) {
          final color = sub['color'] as int;
          sub['color'] = '#${(color & 0xffffff).toRadixString(16).padLeft(6, '0')}';
        }
      }

      await prepare(
        async,
        messageDatabase: true,
        prepareRegisterQueueResponse: (conn) => conn.prepare(json: snap1),
      );
      final backend = globalStore.backend;
      final writer = backend.messageDbWriterForAccount(eg.selfAccount.id);

      globalStore.connectivityMonitor;
      async.flushMicrotasks();
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.none]);
      async.flushMicrotasks();

      // Persist ID 831 into SQLite BEFORE store replacement starts (exercising Codex R2 #4 / Claude R2 #1:
      // replacement store restores 831 during initMessageDbFromRegister, clearing it from unreads, and
      // then _setPerAccount hands off 831 from oldStore!).
      store.markReadFromScroll([m1.id]);
      await writer.drainForTesting();

      // Trigger store replacement via BAD_EVENT_QUEUE_ID WITHOUT turning connectivity
      // on (updateMachine.debugAdvanceLoop() polls directly regardless of connectivityMonitor),
      // so oldStore's markReadFlushLoop stays paused offline and still holds m1.id in RAM
      // across _setPerAccount handoff!
      connection.prepare(apiException: eg.apiExceptionBadEventQueueId(queueId: store.queueId));
      final snap2 = Map<String, dynamic>.of(snap1)..['queue_id'] = 'q-complete-2';
      globalStore.prepareRegisterQueueResponse = (newConn) {
        newConn.prepare(delay: const Duration(milliseconds: 50), json: snap2);
      };
      advancePoll(async);

      // Advance 50ms so replacement finishes `/register`; intercept `writer.debugBeforeWrite`
      // so replacement's `initMessageDbFromRegister` (write #1) runs unimpeded, and right as it
      // runs we enqueue `MentionsNarrow` on `oldStore` and GATE write #2 (`oldStore`'s narrow
      // SQLite insert) so `task.dbRowId` is genuinely `null` and in-flight across `_setPerAccount`!
      final narrowInsertGate = Completer<void>();
      var writeIndex = 0;
      writer.debugBeforeWrite = () {
        writeIndex++;
        if (writeIndex == 1) {
          // Replacement's initMessageDbFromRegister is running right now; enqueue a narrow on
          // oldStore whose insert will be write #2 (still pending when _setPerAccount runs!).
          store.markNarrowAsReadAndQueue(const MentionsNarrow(), maxMessageId: 831);
          return Future.value();
        }
        if (writeIndex == 2) {
          return narrowInsertGate.future;
        }
        return Future.value();
      };

      async.elapse(const Duration(milliseconds: 50));
      // At this moment, _setPerAccount has already run and replaced oldStore with newStore
      // while write #2 (the narrow SQLite insert) is STILL blocked on narrowInsertGate!
      final newStore = globalStore.perAccountSync(eg.selfAccount.id)!;
      check(newStore).not((it) => it.identicalTo(store));
      check(newStore.unreads.isUnread(m1.id)).equals(false);

      // Release the gated narrow insert and drain the writer!
      writer.debugBeforeWrite = null;
      narrowInsertGate.complete();
      async.elapse(Duration.zero);
      await writer.drainForTesting();

      // Verify ID 831 was NOT deleted from SQLite during handoff, and MentionsNarrow has AT MOST 1 row (no duplicate)!
      final afterHandoff = await writer.runRead(
        (db) => db.loadPendingMarkReadInTxn(eg.selfAccount.id),
      );
      check(afterHandoff).isNotNull();
      check(afterHandoff!.messageIds).deepEquals([m1.id]);
      check(afterHandoff.narrows).single
        ..has((r) => r.kind, 'kind').equals('mentions')
        ..has((r) => r.maxMessageId, 'maxMessageId').equals(831);

      // Now complete flushing on reconnect and verify zero orphaned narrow rows remain!
      final newConn = newStore.connection as FakeApiConnection;
      newConn.prepare(json: UpdateMessageFlagsForNarrowResult(
        processedCount: 0,
        updatedCount: 0,
        firstProcessedId: null,
        lastProcessedId: null,
        foundOldest: true,
        foundNewest: true,
      ).toJson());
      newConn.prepare(json: UpdateMessageFlagsResult(messages: [m1.id]).toJson());
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.wifi]);
      async.elapse(const Duration(milliseconds: 600));
      await writer.drainForTesting();

      final afterFlush = await writer.runRead(
        (db) => db.loadPendingMarkReadInTxn(eg.selfAccount.id),
      );
      check(afterFlush).isNotNull()
        ..has((x) => x.messageIds, 'messageIds').isEmpty()
        ..has((x) => x.narrows.where((n) => !n.isSentOverlayOnly), 'unsent narrows').isEmpty()
        ..has((x) => x.narrows, 'all narrows').length.equals(1);

      globalStore.dispose();
      await backend.closeMessageDb();
      async.elapse(const Duration(seconds: 15));
    }));

    test('offline restart between HTTP 200 and event-batch persistence preserves local read state via sent-overlay bridge without re-sending HTTP, and cached-only muted wildcard mention clears from Unreads', () => awaitFakeAsync((async) async {
      final mutedChannel = eg.stream(streamId: 67, name: 'MutedAlerts');
      final mutedWildcard = eg.streamMessage(
        id: 841,
        stream: mutedChannel,
        topic: 'CachedMention',
        flags: [MessageFlag.streamWildcardMentioned],
      );

      final snapJson = jsonDecode(jsonEncode(eg.initialSnapshot(
        queueId: 'q-bridge-mention',
        lastEventId: 1,
        maxMessageId: 841,
        streams: [mutedChannel],
        subscriptions: [eg.subscription(mutedChannel, isMuted: true)],
        unreadMsgs: eg.unreadMsgs(
          channels: [
            eg.unreadChannelMsgs(
              streamId: mutedChannel.streamId,
              topic: 'CachedMention',
              unreadMessageIds: [mutedWildcard.id],
            ),
          ],
          mentions: [], // Muted wildcard mention omitted from snapshot.mentions!
        ),
      ))) as Map<String, dynamic>;
      for (final sub in (snapJson['subscriptions'] as List<dynamic>)) {
        if (sub is Map<String, dynamic> && sub['color'] is int) {
          final color = sub['color'] as int;
          sub['color'] = '#${(color & 0xffffff).toRadixString(16).padLeft(6, '0')}';
        }
      }

      await prepare(
        async,
        messageDatabase: true,
        prepareRegisterQueueResponse: (conn) => conn.prepare(json: snapJson),
      );
      final backend = globalStore.backend;
      final writer = backend.messageDbWriterForAccount(eg.selfAccount.id);

      // Cache mutedWildcard in SQLite, then EVICT it from store.messages RAM!
      final topicNarrow = TopicNarrow(mutedChannel.streamId, eg.t('CachedMention'));
      final ticket = store.openFetchTicket(channelId: mutedChannel.streamId);
      store.reconcileMessages(
        [mutedWildcard],
        ticket: ticket,
        coverageRequest: FetchCoverageRequest(
          narrow: topicNarrow,
          numBefore: 20,
          numAfter: 20,
          includeAnchor: true,
          foundOldest: true,
          foundNewest: true,
          historyLimited: false,
          resolvedAnchor: mutedWildcard.id,
        ),
      );
      store.closeFetchTicket(ticket);
      await writer.drainForTesting();
      store.messages.remove(mutedWildcard.id);
      check(store.messages.containsKey(mutedWildcard.id)).isFalse();
      check(store.unreads.countInTopicNarrow(mutedChannel.streamId, eg.t('CachedMention'))).equals(1);

      // Go offline and mark MentionsNarrow as read: even though mutedWildcard is ONLY in SQLite
      // (outside RAM and absent from Unreads.mentions), markStoredNarrowAsReadInTxn returns [841]
      // and clears it from Unreads topic map so reopening the topic sees it as read!
      globalStore.connectivityMonitor;
      async.flushMicrotasks();
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.none]);
      async.flushMicrotasks();

      store.markNarrowAsReadAndQueue(const MentionsNarrow());
      await writer.drainForTesting();
      async.flushMicrotasks();

      check(store.unreads.countInTopicNarrow(mutedChannel.streamId, eg.t('CachedMention'))).equals(0);
      final windowOffline = await store.localWindowAsync(
        topicNarrow,
        AnchorCode.newest,
        20,
        20,
        afterFailure: true,
      );
      check(windowOffline).isNotNull();
      check(windowOffline!.messages.single.flags).contains(MessageFlag.read);

      // Reconnect just long enough for HTTP 200 on `/messages/flags/narrow` AND `/messages/flags`
      // (queued for cached-only mutable narrow match 841) to succeed, BEFORE `getEvents` delivers
      // or persists `UpdateMessageFlagsAddEvent`!
      connection.clearPreparedResponses();
      connection.prepare(json: UpdateMessageFlagsForNarrowResult(
        processedCount: 1,
        updatedCount: 1,
        firstProcessedId: mutedWildcard.id,
        lastProcessedId: mutedWildcard.id,
        foundOldest: true,
        foundNewest: true,
      ).toJson());
      connection.prepare(json: UpdateMessageFlagsResult(messages: [mutedWildcard.id]).toJson());
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.wifi]);
      async.elapse(Duration.zero);
      await writer.drainForTesting();

      // Sanity-check that the narrow row is marked isSentOverlayOnly=true in SQLite before kill.
      final bridgeBeforeKill = await writer.runRead(
        (db) => db.loadPendingMarkReadInTxn(eg.selfAccount.id),
      );
      check(bridgeBeforeKill!.narrows).single
        .has((r) => r.isSentOverlayOnly, 'isSentOverlayOnly').isTrue();

      // Kill the app right in the gap between HTTP 200 and event-log commit, and restart OFFLINE!
      testBinding.connectivityResult = const [ConnectivityResult.none];
      globalStore.dispose();

      final offlineRestartGlobal = UpdateMachineTestGlobalStore(
        backend: backend,
        accounts: [eg.selfAccount],
      )
        ..expectedLoad = ExpectedLoad.persisted
        ..prepareResumedPollResponse = (conn) =>
          conn.prepare(httpException: const SocketException('offline'));
      await offlineRestartGlobal.settings.setBool(BoolGlobalSetting.messageDatabase, true);
      offlineRestartGlobal.connectivityMonitor;
      async.flushMicrotasks();

      final restartedConn =
        offlineRestartGlobal.apiConnectionFromAccount(eg.selfAccount) as FakeApiConnection;
      final restartedStore = await offlineRestartGlobal.perAccount(eg.selfAccount.id);
      async.elapse(Duration.zero);
      await writer.drainForTesting();
      // Drain the `.then(reconcileNewlyMarkedCachedIds)` callback after SQLite marks 841 read!
      async.elapse(Duration.zero);
      await writer.drainForTesting();

      // Sent-overlay bridge re-applied the read state locally on offline restart!
      check(restartedStore.unreads.countInTopicNarrow(mutedChannel.streamId, eg.t('CachedMention'))).equals(0);
      final windowAfterRestart = await restartedStore.localWindowAsync(
        topicNarrow,
        AnchorCode.newest,
        20,
        20,
        afterFailure: true,
      );
      check(windowAfterRestart).isNotNull();
      check(windowAfterRestart!.messages.single.flags).contains(MessageFlag.read);

      // And when connectivity returns, it does NOT re-send `/messages/flags/narrow`,
      // and retains the same-queue sent-overlay rows without any unsent work!
      restartedConn.clearPreparedResponses();
      restartedConn.prepare(json: GetEventsResult(
        events: [
          UpdateMessageFlagsAddEvent(
            id: 3,
            flag: MessageFlag.read,
            messages: [mutedWildcard.id],
            all: false,
          ),
        ],
        queueId: restartedStore.queueId,
      ).toJson());
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.wifi]);
      async.flushMicrotasks();
      restartedStore.updateMachine!.debugAdvanceLoop();
      async.elapse(Duration.zero);
      await writer.drainForTesting();

      check(restartedConn.takeRequests().where((r) => r.url.path.contains('/messages/flags'))).isEmpty();
      final finalDb = await writer.runRead(
        (db) => db.loadPendingMarkReadInTxn(eg.selfAccount.id),
      );
      check(finalDb).isNotNull()
        ..has((x) => x.messageIds, 'messageIds').isEmpty()
        ..has((x) => x.narrows.where((n) => !n.isSentOverlayOnly), 'unsent narrows').isEmpty();

      offlineRestartGlobal.dispose();
      await backend.closeMessageDb();
      async.elapse(const Duration(seconds: 15));
    }));

    test('permanent 4xx rejection on background mark-read reports error briefly and triggers store reload to reconcile unread state', () => awaitFakeAsync((async) async {
      final channel = eg.stream(streamId: 68, name: 'GoCassini');
      final m1 = eg.streamMessage(id: 851, stream: channel, topic: 'Reject4xx', flags: []);

      Map<String, dynamic> buildSnap(String queueId) {
        final snap = jsonDecode(jsonEncode(eg.initialSnapshot(
          queueId: queueId,
          lastEventId: 1,
          maxMessageId: 851,
          streams: [channel],
          subscriptions: [eg.subscription(channel)],
          unreadMsgs: eg.unreadMsgs(channels: [
            eg.unreadChannelMsgs(
              streamId: channel.streamId,
              topic: 'Reject4xx',
              unreadMessageIds: [m1.id],
            ),
          ]),
        ))) as Map<String, dynamic>;
        for (final sub in (snap['subscriptions'] as List<dynamic>)) {
          if (sub is Map<String, dynamic> && sub['color'] is int) {
            final color = sub['color'] as int;
            sub['color'] = '#${(color & 0xffffff).toRadixString(16).padLeft(6, '0')}';
          }
        }
        return snap;
      }

      await prepare(
        async,
        messageDatabase: true,
        prepareRegisterQueueResponse: (conn) => conn.prepare(json: buildSnap('q-reject-1')),
      );
      final backend = globalStore.backend;
      final writer = backend.messageDbWriterForAccount(eg.selfAccount.id);

      globalStore.connectivityMonitor;
      async.flushMicrotasks();
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.none]);
      async.flushMicrotasks();

      // Optimistically mark m1 read offline.
      store.markReadFromScroll([m1.id]);
      await writer.drainForTesting();
      check(store.unreads.isUnread(m1.id)).equals(false);

      // Reconnect: server rejects `/messages/flags` with permanent 400 Bad Request,
      // and fresh `/register` returns m1 still unread on the server!
      connection.clearPreparedResponses();
      connection.prepare(apiException: eg.apiBadRequest(message: 'Invalid message(s)'));
      globalStore.prepareRegisterQueueResponse = (newConn) =>
        newConn.prepare(json: buildSnap('q-reject-2'));

      testBinding.notifyConnectivityChanged(const [ConnectivityResult.wifi]);
      async.elapse(Duration.zero);
      await writer.drainForTesting();

      // Error was reported briefly to the user AND the store reloaded from server,
      // restoring m1's unread state without re-queueing the dropped ID!
      check(lastReportedError).isNotNull();
      final reloadedStore = globalStore.perAccountSync(eg.selfAccount.id)!;
      check(reloadedStore).not((it) => it.identicalTo(store));
      check(reloadedStore.unreads.isUnread(m1.id)).equals(true);

      globalStore.dispose();
      await backend.closeMessageDb();
      async.elapse(const Duration(seconds: 15));
    }));

    test('empty account snapshot (maxMessageId == -1) bounds queued narrow to 0 and never marks future messages read', () => awaitFakeAsync((async) async {
      final channel = eg.stream(streamId: 69, name: 'EmptyRealm');
      final emptySnap = jsonDecode(jsonEncode(eg.initialSnapshot(
        queueId: 'q-empty-acct',
        lastEventId: 1,
        maxMessageId: -1, // Zulip server returns -1 when user has 0 messages!
        streams: [channel],
        subscriptions: [eg.subscription(channel)],
        unreadMsgs: eg.unreadMsgs(channels: []),
      ))) as Map<String, dynamic>;
      for (final sub in (emptySnap['subscriptions'] as List<dynamic>)) {
        if (sub is Map<String, dynamic> && sub['color'] is int) {
          final color = sub['color'] as int;
          sub['color'] = '#${(color & 0xffffff).toRadixString(16).padLeft(6, '0')}';
        }
      }

      await prepare(
        async,
        messageDatabase: false,
        prepareRegisterQueueResponse: (conn) => conn.prepare(json: emptySnap),
      );
      final backend = globalStore.backend;
      final writer = backend.messageDbWriterForAccount(eg.selfAccount.id);

      globalStore.connectivityMonitor;
      async.flushMicrotasks();
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.none]);
      async.flushMicrotasks();

      store.markNarrowAsReadAndQueue(const MentionsNarrow());
      await writer.drainForTesting();

      final saved = await writer.enqueueAuxiliary(
        (db) => db.loadPendingMarkReadInTxn(
          eg.selfAccount.id,
          realmUrl: eg.selfAccount.realmUrl,
          userId: eg.selfUser.userId,
        ),
      );
      check(saved!.narrows).single.has((r) => r.maxMessageId, 'maxMessageId').equals(0);

      connection.clearPreparedResponses();
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.wifi]);
      async.elapse(Duration.zero);
      await writer.drainForTesting();

      check(connection.takeRequests().where((r) => r.url.path.contains('/messages/flags'))).isEmpty();

      globalStore.dispose();
      await backend.closeMessageDb();
      async.elapse(const Duration(seconds: 15));
    }));

    test('cached mention loaded into RAM before queued SQLite update finishes is marked read in RAM, and unstarred offline message still syncs read ID', () => awaitFakeAsync((async) async {
      final channel = eg.stream(streamId: 70, name: 'RaceAndMutable');
      final mutedWildcard = eg.streamMessage(
        id: 861,
        stream: channel,
        topic: 'CachedRace',
        flags: [MessageFlag.streamWildcardMentioned],
      );
      final starredMsg = eg.streamMessage(
        id: 862,
        stream: channel,
        topic: 'StarRace',
        flags: [MessageFlag.starred],
      );

      final snapJson = jsonDecode(jsonEncode(eg.initialSnapshot(
        queueId: 'q-race-mutable',
        lastEventId: 1,
        maxMessageId: 862,
        streams: [channel],
        subscriptions: [eg.subscription(channel, isMuted: true)],
        starredMessages: [starredMsg.id],
        unreadMsgs: eg.unreadMsgs(
          channels: [
            eg.unreadChannelMsgs(
              streamId: channel.streamId,
              topic: 'CachedRace',
              unreadMessageIds: [mutedWildcard.id],
            ),
            eg.unreadChannelMsgs(
              streamId: channel.streamId,
              topic: 'StarRace',
              unreadMessageIds: [starredMsg.id],
            ),
          ],
          mentions: [],
        ),
      ))) as Map<String, dynamic>;
      for (final sub in (snapJson['subscriptions'] as List<dynamic>)) {
        if (sub is Map<String, dynamic> && sub['color'] is int) {
          final color = sub['color'] as int;
          sub['color'] = '#${(color & 0xffffff).toRadixString(16).padLeft(6, '0')}';
        }
      }

      await prepare(
        async,
        messageDatabase: true,
        prepareRegisterQueueResponse: (conn) => conn.prepare(json: snapJson),
      );
      final backend = globalStore.backend;
      final writer = backend.messageDbWriterForAccount(eg.selfAccount.id);

      final topicNarrow = TopicNarrow(channel.streamId, eg.t('CachedRace'));
      final t1 = store.openFetchTicket(channelId: channel.streamId);
      store.reconcileMessages(
        [mutedWildcard],
        ticket: t1,
        coverageRequest: FetchCoverageRequest(
          narrow: topicNarrow,
          numBefore: 20,
          numAfter: 20,
          includeAnchor: true,
          foundOldest: true,
          foundNewest: true,
          historyLimited: false,
          resolvedAnchor: mutedWildcard.id,
        ),
      );
      store.closeFetchTicket(t1);
      final t2 = store.openFetchTicket(channelId: channel.streamId);
      store.reconcileMessages([starredMsg], ticket: t2);
      store.closeFetchTicket(t2);
      await writer.drainForTesting();

      // Evict mutedWildcard from RAM while keeping starredMsg in RAM.
      store.messages.remove(mutedWildcard.id);

      globalStore.connectivityMonitor;
      async.flushMicrotasks();
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.none]);
      async.flushMicrotasks();

      // Gate the DB writer while marking MentionsNarrow read offline, AND open the topic
      // (`localWindowAsync`) BEFORE the writer finishes so 861 loads into RAM with its old unread flag!
      final writeGate = Completer<void>();
      writer.debugBeforeWrite = () => writeGate.future;
      store.markNarrowAsReadAndQueue(const MentionsNarrow());
      final earlyWindow = await store.localWindowAsync(
        topicNarrow,
        AnchorCode.newest,
        20,
        20,
        afterFailure: true,
      );
      check(earlyWindow).isNotNull();
      check(store.messages.containsKey(mutedWildcard.id)).isTrue();

      // Release the queued DB update: `reconcileNewlyMarkedCachedIds` MUST update the now-RAM-resident message!
      writer.debugBeforeWrite = null;
      writeGate.complete();
      async.elapse(Duration.zero);
      await writer.drainForTesting();
      async.elapse(Duration.zero);

      check(store.messages[mutedWildcard.id]!.flags).contains(MessageFlag.read);
      check(store.unreads.isUnread(mutedWildcard.id)).equals(false);

      // Mark StarredMessagesNarrow read offline, then suppose another device unstars 862 before reconnect
      // so server `/messages/flags/narrow` for `is:starred` finds 0 matches — explicit ID 862 still syncs!
      store.markNarrowAsReadAndQueue(const StarredMessagesNarrow());
      await writer.drainForTesting();

      connection.clearPreparedResponses();
      connection.prepare(json: UpdateMessageFlagsForNarrowResult(
        processedCount: 1,
        updatedCount: 1,
        firstProcessedId: 861,
        lastProcessedId: 861,
        foundOldest: true,
        foundNewest: true,
      ).toJson());
      connection.prepare(json: UpdateMessageFlagsForNarrowResult(
        processedCount: 0,
        updatedCount: 0,
        firstProcessedId: null,
        lastProcessedId: null,
        foundOldest: true,
        foundNewest: true,
      ).toJson());
      connection.prepare(json: UpdateMessageFlagsResult(messages: [861, 862]).toJson());
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.wifi]);
      async.elapse(Duration.zero);
      await writer.drainForTesting();

      final flagReqs = connection.takeRequests()
        .where((http.BaseRequest r) => r.url.path == '/api/v1/messages/flags')
        .toList();
      check(flagReqs).single.isA<http.Request>()
        .bodyFields['messages'].equals(jsonEncode([861, 862]));

      globalStore.dispose();
      await backend.closeMessageDb();
      async.elapse(const Duration(seconds: 15));
    }));

    test('sent-overlay narrow: later stored remove-read wins', () => awaitFakeAsync((async) async {
      final channel = eg.stream(streamId: 71, name: 'UnreadWins');
      final m1 = eg.streamMessage(id: 871, stream: channel, topic: 'MarkUnread', flags: []);

      final snapJson = jsonDecode(jsonEncode(eg.initialSnapshot(
        queueId: 'q-unread-wins',
        lastEventId: 1,
        maxMessageId: 871,
        streams: [channel],
        subscriptions: [eg.subscription(channel)],
        unreadMsgs: eg.unreadMsgs(
          oldUnreadsMissing: true,
          channels: [
            eg.unreadChannelMsgs(
              streamId: channel.streamId,
              topic: 'MarkUnread',
              unreadMessageIds: [m1.id],
            ),
          ],
        ),
      ))) as Map<String, dynamic>;
      for (final sub in (snapJson['subscriptions'] as List<dynamic>)) {
        if (sub is Map<String, dynamic> && sub['color'] is int) {
          final color = sub['color'] as int;
          sub['color'] = '#${(color & 0xffffff).toRadixString(16).padLeft(6, '0')}';
        }
      }

      await prepare(
        async,
        messageDatabase: true,
        prepareRegisterQueueResponse: (conn) => conn.prepare(json: snapJson),
      );
      final backend = globalStore.backend;
      final writer = backend.messageDbWriterForAccount(eg.selfAccount.id);

      // Mark topic as read and flush over HTTP so a sent-overlay narrow exists!
      connection.clearPreparedResponses();
      connection.prepare(json: UpdateMessageFlagsForNarrowResult(
        processedCount: 1,
        updatedCount: 1,
        firstProcessedId: m1.id,
        lastProcessedId: m1.id,
        foundOldest: true,
        foundNewest: true,
      ).toJson());
      store.markNarrowAsReadAndQueue(TopicNarrow(channel.streamId, eg.t('MarkUnread')));
      async.elapse(Duration.zero);
      await writer.drainForTesting();
      check(store.unreads.countInTopicNarrow(channel.streamId, eg.t('MarkUnread'))).equals(0);

      // Next poll delivers confirming `add read` (event 3) followed by explicit `remove read` (event 4)!
      preparePollResponse([
        rawEvent(UpdateMessageFlagsAddEvent(
          id: 3,
          flag: MessageFlag.read,
          messages: [m1.id],
          all: false,
        )),
        rawEvent(UpdateMessageFlagsRemoveEvent(
          id: 4,
          flag: MessageFlag.read,
          messages: [m1.id],
          messageDetails: {
            m1.id: UpdateMessageFlagsMessageDetail(
              type: MessageType.stream,
              mentioned: false,
              streamId: channel.streamId,
              topic: eg.t('MarkUnread'),
              userIds: null,
            ),
          },
        )),
      ]);
      advancePoll(async);
      await writer.drainForTesting();
      check(store.unreads.isUnread(m1.id)).equals(true);

      // Now kill and restart offline from persisted snapshot + event log:
      // m1 MUST remain UNREAD (sent-overlay narrow applied BEFORE replaying event 4)!
      testBinding.connectivityResult = const [ConnectivityResult.none];
      globalStore.dispose();

      final restartedGlobal = UpdateMachineTestGlobalStore(
        backend: backend,
        accounts: [eg.selfAccount],
      )
        ..expectedLoad = ExpectedLoad.persisted
        ..prepareResumedPollResponse = (conn) =>
          conn.prepare(httpException: const SocketException('offline'));
      await restartedGlobal.settings.setBool(BoolGlobalSetting.messageDatabase, true);
      restartedGlobal.connectivityMonitor;
      async.flushMicrotasks();

      final restartedStore = await restartedGlobal.perAccount(eg.selfAccount.id);
      async.elapse(Duration.zero);
      await writer.drainForTesting();
      async.elapse(Duration.zero);

      check(restartedStore.unreads.isUnread(m1.id)).equals(true);

      restartedGlobal.dispose();
      await backend.closeMessageDb();
      async.elapse(const Duration(seconds: 15));
    }));

    test('4xx rejection during reload: follow-up reconcile reload', () => awaitFakeAsync((async) async {
      final channel = eg.stream(streamId: 72, name: 'ReloadReject');
      final m1 = eg.streamMessage(id: 881, stream: channel, topic: 'MidReload', flags: []);

      Map<String, dynamic> buildSnap(String queueId) {
        final snap = jsonDecode(jsonEncode(eg.initialSnapshot(
          queueId: queueId,
          lastEventId: 1,
          maxMessageId: 881,
          streams: [channel],
          subscriptions: [eg.subscription(channel)],
          unreadMsgs: eg.unreadMsgs(channels: [
            eg.unreadChannelMsgs(
              streamId: channel.streamId,
              topic: 'MidReload',
              unreadMessageIds: [m1.id],
            ),
          ]),
        ))) as Map<String, dynamic>;
        for (final sub in (snap['subscriptions'] as List<dynamic>)) {
          if (sub is Map<String, dynamic> && sub['color'] is int) {
            final color = sub['color'] as int;
            sub['color'] = '#${(color & 0xffffff).toRadixString(16).padLeft(6, '0')}';
          }
        }
        return snap;
      }

      await prepare(
        async,
        messageDatabase: false,
        prepareRegisterQueueResponse: (conn) => conn.prepare(json: buildSnap('q-mid-1')),
      );
      final backend = globalStore.backend;
      final writer = backend.messageDbWriterForAccount(eg.selfAccount.id);

      globalStore.connectivityMonitor;
      async.flushMicrotasks();
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.none]);
      async.flushMicrotasks();

      // Queue m1 read while offline.
      store.markReadFromScroll([m1.id]);
      await writer.drainForTesting();

      // Start an event-queue expiry reload (`_reloadPerAccount` is now in `_reloadingPerAccountStores`)
      // while still offline so `oldStore` does NOT flush; once `newStore`'s `/register` (50ms) succeeds
      // and enters `initPendingMarkReadOnly` (BEFORE `_reloadPerAccount`'s `finally` removes `accountId`
      // from `_reloadingPerAccountStores`), reconnect so `newStore` flushes `/messages/flags` and
      // receives a permanent 400 rejection!
      connection.clearPreparedResponses();
      connection.prepare(apiException: eg.apiExceptionBadEventQueueId(queueId: store.queueId));
      var registerCount = 0;
      FakeApiConnection? midReloadConn;
      globalStore.prepareRegisterQueueResponse = (newConn) {
        registerCount++;
        if (registerCount == 1) {
          midReloadConn = newConn;
          newConn.prepare(delay: const Duration(milliseconds: 50), json: buildSnap('q-mid-2'));
        } else {
          newConn.prepare(json: buildSnap('q-mid-3'));
        }
      };

      // Gate `newStore`'s `initPendingMarkReadOnly` inside `UpdateMachine.load` so we can
      // re-enable Wi-Fi and prepare the 400 response right AFTER `/register` (while
      // `_reloadPerAccount` is STILL in `_reloadingPerAccountStores`)!
      final pendingLoadGate = Completer<void>();
      writer.debugBeforeWrite = () => pendingLoadGate.future;
      advancePoll(async);
      async.elapse(const Duration(milliseconds: 50));
      // Now `newStore` is waiting on `pendingLoadGate` inside `initPendingMarkReadOnly`!
      midReloadConn!.clearPreparedResponses();
      midReloadConn!.prepare(apiException: eg.apiBadRequest(message: 'Invalid message(s)'));
      midReloadConn!.prepare(json: GetEventsResult(events: [HeartbeatEvent(id: 2)], queueId: null).toJson());
      midReloadConn!.prepare(json: ServerEmojiData(codeToNames: {}).toJson());
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.wifi]);
      writer.debugBeforeWrite = null;
      pendingLoadGate.complete();
      async.elapse(Duration.zero);
      await writer.drainForTesting();
      async.elapse(const Duration(milliseconds: 50));

      // Both the expired-queue reload (q-mid-2) AND the follow-up reconcile reload (q-mid-3) completed!
      check(registerCount).equals(2);
      final finalStore = globalStore.perAccountSync(eg.selfAccount.id)!;
      check(finalStore.queueId).equals('q-mid-3');
      check(finalStore.unreads.isUnread(m1.id)).equals(true);
      // Wait past the 500ms debounce from the dropped m1 batch on `midReloadStore`
      // (actually `finalStore` is fresh, let's elapse 600ms so any timers settle cleanly!).
      async.elapse(const Duration(milliseconds: 600));

      // Also verify topic-move promotion while a narrow task (`oldUnreadsMissing: true`) is pending offline!
      testBinding.connectivityResult = const [ConnectivityResult.none];
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.none]);
      async.flushMicrotasks();
      final otherTopic = eg.t('MovedDestination');
      final mMove = eg.streamMessage(id: 882, stream: channel, topic: 'MidReload', flags: []);
      await finalStore.handleEvent(MessageEvent(id: 3, message: mMove, localMessageId: null));
      finalStore.unreads.oldUnreadsMissing = true;
      finalStore.markNarrowAsReadAndQueue(TopicNarrow(channel.streamId, eg.t('MidReload')));
      await writer.drainForTesting();
      // Now move mMove out of 'MidReload' into 'MovedDestination' before reconnecting!
      await finalStore.handleEvent(eg.updateMessageEventMoveFrom(
        origMessages: [mMove],
        newTopicStr: otherTopic.apiName,
      ));
      await writer.drainForTesting();
      final finalConn = finalStore.connection as FakeApiConnection;
      finalConn.clearPreparedResponses();
      finalConn.prepare(json: UpdateMessageFlagsForNarrowResult(
        processedCount: 1,
        updatedCount: 1,
        firstProcessedId: m1.id,
        lastProcessedId: m1.id,
        foundOldest: true,
        foundNewest: true,
      ).toJson());
      finalConn.prepare(json: UpdateMessageFlagsResult(messages: [mMove.id]).toJson());
      testBinding.connectivityResult = const [ConnectivityResult.wifi];
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.wifi]);
      async.elapse(const Duration(milliseconds: 600));
      await writer.drainForTesting();
      final allFinalReqs = finalConn.takeRequests();
      final moveFlagReqs = allFinalReqs
        .where((http.BaseRequest r) => r.url.path == '/api/v1/messages/flags')
        .toList();
      check(moveFlagReqs, because: 'reqs: ${allFinalReqs.map((r) => r.url.path).toList()}').single.isA<http.Request>()
        .bodyFields['messages'].equals(jsonEncode([mMove.id]));

      globalStore.dispose();
      await backend.closeMessageDb();
      async.elapse(const Duration(seconds: 15));
    }));

    test('post-snapshot offline read: preserved in Unreads, RAM, and cache', () => awaitFakeAsync((async) async {
      final channel = eg.stream(streamId: 73, name: 'PostSnapOfflineRead');
      final m0 = eg.streamMessage(id: 890, stream: channel, topic: 'PostSnap', flags: [MessageFlag.read]);
      final m1 = eg.streamMessage(id: 891, stream: channel, topic: 'PostSnap', flags: []);

      final snapJson = jsonDecode(jsonEncode(eg.initialSnapshot(
        queueId: 'q-post-snap',
        lastEventId: 1,
        maxMessageId: 890,
        streams: [channel],
        subscriptions: [eg.subscription(channel)],
        unreadMsgs: eg.unreadMsgs(),
      ))) as Map<String, dynamic>;
      for (final sub in (snapJson['subscriptions'] as List<dynamic>)) {
        if (sub is Map<String, dynamic> && sub['color'] is int) {
          final color = sub['color'] as int;
          sub['color'] = '#${(color & 0xffffff).toRadixString(16).padLeft(6, '0')}';
        }
      }

      await prepare(
        async,
        messageDatabase: true,
        prepareRegisterQueueResponse: (conn) => conn.prepare(json: snapJson),
      );
      final backend = globalStore.backend;
      final writer = backend.messageDbWriterForAccount(eg.selfAccount.id);

      // Seed topic coverage in SQLite cache with m0, then receive m1 via live MessageEvent (stored in eventBatches & SQLite).
      final topicNarrow = TopicNarrow(channel.streamId, eg.t('PostSnap'));
      final ticket = store.openFetchTicket(channelId: channel.streamId);
      store.reconcileMessages(
        [m0],
        ticket: ticket,
        coverageRequest: FetchCoverageRequest(
          narrow: topicNarrow,
          numBefore: 20,
          numAfter: 20,
          includeAnchor: true,
          foundOldest: true,
          foundNewest: true,
          historyLimited: false,
          resolvedAnchor: m0.id,
        ),
        rawMessages: [m0.toJson()],
      );
      store.closeFetchTicket(ticket);
      await writer.drainForTesting();

      // Deliver an older `remove read` on m0 (event 3) and a new unread MessageEvent m1 (event 4)!
      preparePollResponse([
        rawEvent(UpdateMessageFlagsRemoveEvent(
          id: 3,
          flag: MessageFlag.read,
          messages: [m0.id],
          messageDetails: {
            m0.id: UpdateMessageFlagsMessageDetail(
              type: MessageType.stream,
              mentioned: false,
              streamId: channel.streamId,
              topic: eg.t('PostSnap'),
              userIds: null,
            ),
          },
        )),
        rawEvent(MessageEvent(id: 4, message: m1, localMessageId: null)),
      ]);
      advancePoll(async);
      await writer.drainForTesting();
      check(store.unreads.isUnread(m0.id)).equals(true);
      check(store.unreads.isUnread(m1.id)).equals(true);

      // Go offline and read both m0 (which had an OLDER stored remove-read event 3) and m1 (which arrived in eventBatches event 4)!
      globalStore.connectivityMonitor;
      async.flushMicrotasks();
      testBinding.connectivityResult = const [ConnectivityResult.none];
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.none]);
      async.flushMicrotasks();

      store.markReadFromScroll([m0.id, m1.id]);
      await writer.drainForTesting();
      check(store.unreads.isUnread(m0.id)).equals(false);
      check(store.unreads.isUnread(m1.id)).equals(false);

      // Cold restart while STILL offline!
      globalStore.dispose();
      final restartedGlobal = UpdateMachineTestGlobalStore(
        backend: backend,
        accounts: [eg.selfAccount],
      )
        ..expectedLoad = ExpectedLoad.persisted
        ..prepareResumedPollResponse = (conn) =>
          conn.prepare(httpException: const SocketException('offline'));
      await restartedGlobal.settings.setBool(BoolGlobalSetting.messageDatabase, true);
      restartedGlobal.connectivityMonitor;
      async.flushMicrotasks();

      final restartedStore = await restartedGlobal.perAccount(eg.selfAccount.id);
      async.elapse(Duration.zero);
      await writer.drainForTesting();
      async.elapse(Duration.zero);

      // Both m0 and m1 must remain READ in Unreads, RAM, AND SQLite localWindowAsync!
      check(restartedStore.unreads.isUnread(m0.id)).equals(false);
      check(restartedStore.unreads.isUnread(m1.id)).equals(false);
      check(restartedStore.messages[m1.id]!.flags).contains(MessageFlag.read);
      final cachedWindow = await restartedStore.localWindowAsync(
        TopicNarrow(channel.streamId, eg.t('PostSnap')),
        AnchorCode.newest,
        20,
        0,
        afterFailure: true,
      );
      check(cachedWindow).isNotNull();
      check(cachedWindow!.messages.map((m) => m.id)).deepEquals([m0.id, m1.id]);
      for (final msg in cachedWindow.messages) {
        check(msg.flags).contains(MessageFlag.read);
      }

      // Reconnecting flushes BOTH [890, 891] to the server!
      final restartedConn = restartedStore.connection as FakeApiConnection;
      restartedConn.clearPreparedResponses();
      restartedConn.prepare(json: GetEventsResult(events: [HeartbeatEvent(id: 5)], queueId: null).toJson());
      restartedConn.prepare(json: UpdateMessageFlagsResult(messages: [m0.id, m1.id]).toJson());
      testBinding.connectivityResult = const [ConnectivityResult.wifi];
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.wifi]);
      restartedStore.updateMachine!.debugAdvanceLoop();
      async.elapse(const Duration(milliseconds: 600));
      await writer.drainForTesting();

      final flagReqs = restartedConn.takeRequests()
        .where((http.BaseRequest r) => r.url.path == '/api/v1/messages/flags')
        .toList();
      check(flagReqs).single.isA<http.Request>()
        .bodyFields['messages'].equals(jsonEncode([m0.id, m1.id]));

      restartedGlobal.dispose();
      await backend.closeMessageDb();
      async.elapse(const Duration(seconds: 15));
    }));

    test('sent-overlay narrow: unread exclusion across log truncation', () => awaitFakeAsync((async) async {
      UpdateMachine.debugMaxStoredEventCount = 3;
      addTearDown(() => UpdateMachine.debugMaxStoredEventCount = null);

      final channel = eg.stream(streamId: 74, name: 'TruncatedExclusion');
      final m1 = eg.streamMessage(id: 895, stream: channel, topic: 'TruncTopic', flags: []);
      final m2 = eg.streamMessage(id: 896, stream: channel, topic: 'TruncTopic', flags: []);

      final snapJson = jsonDecode(jsonEncode(eg.initialSnapshot(
        queueId: 'q-trunc-excl',
        lastEventId: 1,
        maxMessageId: 896,
        streams: [channel],
        subscriptions: [eg.subscription(channel)],
        unreadMsgs: eg.unreadMsgs(
          oldUnreadsMissing: true,
          channels: [
            eg.unreadChannelMsgs(
              streamId: channel.streamId,
              topic: 'TruncTopic',
              unreadMessageIds: [m1.id, m2.id],
            ),
          ],
        ),
      ))) as Map<String, dynamic>;
      for (final sub in (snapJson['subscriptions'] as List<dynamic>)) {
        if (sub is Map<String, dynamic> && sub['color'] is int) {
          final color = sub['color'] as int;
          sub['color'] = '#${(color & 0xffffff).toRadixString(16).padLeft(6, '0')}';
        }
      }

      await prepare(
        async,
        messageDatabase: true,
        prepareRegisterQueueResponse: (conn) => conn.prepare(json: snapJson),
      );
      final backend = globalStore.backend;
      final writer = backend.messageDbWriterForAccount(eg.selfAccount.id);

      // Mark topic as read and flush over HTTP -> creates sent-overlay narrow row.
      connection.clearPreparedResponses();
      connection.prepare(json: UpdateMessageFlagsForNarrowResult(
        processedCount: 2,
        updatedCount: 2,
        firstProcessedId: m1.id,
        lastProcessedId: m2.id,
        foundOldest: true,
        foundNewest: true,
      ).toJson());
      store.markNarrowAsReadAndQueue(TopicNarrow(channel.streamId, eg.t('TruncTopic')));
      async.elapse(Duration.zero);
      await writer.drainForTesting();

      // Event 3 marks m2 unread (persisting m2 into excluded_ids_json on the sent narrow row),
      // and event 5 truncates the stored event log (`lastEventId - snapshot.lastEventId == 4 > 3`)!
      preparePollResponse([
        rawEvent(UpdateMessageFlagsRemoveEvent(
          id: 3,
          flag: MessageFlag.read,
          messages: [m2.id],
          messageDetails: {
            m2.id: UpdateMessageFlagsMessageDetail(
              type: MessageType.stream,
              mentioned: false,
              streamId: channel.streamId,
              topic: eg.t('TruncTopic'),
              userIds: null,
            ),
          },
        )),
      ]);
      advancePoll(async);
      await writer.drainForTesting();

      preparePollResponse([
        rawEvent(UserSettingsUpdateEvent(
          id: 5,
          property: UserSettingName.twentyFourHourTime,
          value: true,
        )),
      ]);
      advancePoll(async);
      await writer.drainForTesting();
      check(storedSnapshot()!.eventLogTruncated).isTrue();

      // Cold restart offline (with eventLogTruncated == true, so eventBatches are NOT replayed):
      // m1 stays read via the sent-overlay narrow, while m2 stays UNREAD via excluded_ids_json!
      testBinding.connectivityResult = const [ConnectivityResult.none];
      globalStore.dispose();
      final replaceGate = Completer<void>();
      final restartedGlobal = UpdateMachineTestGlobalStore(
        backend: backend,
        accounts: [eg.selfAccount],
      )
        ..expectedLoad = ExpectedLoad.persistedReplaced
        ..prepareRegisterQueueResponse = (conn) {
          conn.prepare(
            delay: const Duration(seconds: 5),
            json: Map<String, dynamic>.of(snapJson)..['queue_id'] = 'q-trunc-fresh',
          );
        };
      await restartedGlobal.settings.setBool(BoolGlobalSetting.messageDatabase, true);
      restartedGlobal.connectivityMonitor;
      async.flushMicrotasks();

      final restartedStore = await restartedGlobal.perAccount(eg.selfAccount.id);
      async.elapse(Duration.zero);
      await writer.drainForTesting();
      async.elapse(Duration.zero);

      check(restartedStore.unreads.countInTopicNarrow(channel.streamId, eg.t('TruncTopic'))).equals(1);
      check(restartedStore.unreads.isUnread(m1.id)).isNull();
      check(restartedStore.unreads.isUnread(m2.id)).equals(true);

      // Let the delayed replacement `/register` complete cleanly before teardown.
      replaceGate.complete();
      async.elapse(const Duration(seconds: 5));
      await writer.drainForTesting();
      restartedGlobal.dispose();
      await backend.closeMessageDb();
      async.elapse(const Duration(seconds: 15));
    }));

    test('narrow exclusions, batch-commit cursor, and cross-restart moves', () => awaitFakeAsync((async) async {
      final channel = eg.stream(streamId: 75, name: 'Round6Fixes');
      final mA = eg.streamMessage(id: 901, stream: channel, topic: 'TopicA', flags: []);
      final mT = eg.streamMessage(id: 902, stream: channel, topic: 'TopicT', flags: []);
      final mB = eg.streamMessage(id: 903, stream: channel, topic: 'TopicB', flags: []);

      final snapJson = jsonDecode(jsonEncode(eg.initialSnapshot(
        queueId: 'q-r6',
        lastEventId: 1,
        maxMessageId: 903,
        streams: [channel],
        subscriptions: [eg.subscription(channel)],
        unreadMsgs: eg.unreadMsgs(
          oldUnreadsMissing: true,
          channels: [
            eg.unreadChannelMsgs(streamId: channel.streamId, topic: 'TopicA', unreadMessageIds: [mA.id]),
            eg.unreadChannelMsgs(streamId: channel.streamId, topic: 'TopicT', unreadMessageIds: [mT.id]),
            eg.unreadChannelMsgs(streamId: channel.streamId, topic: 'TopicB', unreadMessageIds: [mB.id]),
          ],
        ),
      ))) as Map<String, dynamic>;
      for (final sub in (snapJson['subscriptions'] as List<dynamic>)) {
        if (sub is Map<String, dynamic> && sub['color'] is int) {
          final color = sub['color'] as int;
          sub['color'] = '#${(color & 0xffffff).toRadixString(16).padLeft(6, '0')}';
        }
      }

      await prepare(
        async,
        messageDatabase: true,
        prepareRegisterQueueResponse: (conn) => conn.prepare(json: snapJson),
      );
      final backend = globalStore.backend;
      final writer = backend.messageDbWriterForAccount(eg.selfAccount.id);

      // 1. Cache mB so that delivering a move event for mB triggers the async
      // `_loadMoveDbLocationsForBatch` read before `_PendingEventBatch` commits.
      // Mark TopicA read online -> sent-overlay narrow row A (with locallyMarkedIds=[901], sentAfterEventId=2).
      // Server returned 0 updated because 901 moved on server just before narrow ran, and move event hasn't arrived yet.
      final ticketB = store.openFetchTicket(channelId: channel.streamId);
      store.reconcileMessages([mB], ticket: ticketB, rawMessages: [mB.toJson()]);
      store.closeFetchTicket(ticketB);
      await writer.drainForTesting();
      store.messages.remove(mB.id);

      connection.clearPreparedResponses();
      connection.prepare(json: UpdateMessageFlagsForNarrowResult(
        processedCount: 0,
        updatedCount: 0,
        firstProcessedId: null,
        lastProcessedId: null,
        foundOldest: true,
        foundNewest: true,
      ).toJson());
      store.markNarrowAsReadAndQueue(TopicNarrow(channel.streamId, eg.t('TopicA')));
      async.elapse(Duration.zero);
      await writer.drainForTesting();

      // 2. Gate ONLY the SQLite batch write (after `_loadMoveDbLocationsForBatch`'s read completes)
      // while delivering:
      //    - event 3: `remove read` on mT (902)
      //    - event 4: `move` of mB (903) from TopicB *into* TopicA (after TopicA narrow was sent!)
      // Mark TopicT read offline BEFORE the batch commit finishes (`updateMachine.lastEventId` is
      // still 2, while `dispatchedEventCursorId` is already 4!).
      final commitGate = Completer<void>();
      var interceptCount = 0;
      writer.debugBeforeWrite = () {
        interceptCount++;
        // Let job #1 (`_loadMoveDbLocationsForBatch` read) run immediately; gate job #2 (`_commitEventBatchAsync` write)!
        return interceptCount == 2 ? commitGate.future : Future.value();
      };
      preparePollResponse([
        rawEvent(UpdateMessageFlagsRemoveEvent(
          id: 3,
          flag: MessageFlag.read,
          messages: [mT.id],
          messageDetails: {
            mT.id: UpdateMessageFlagsMessageDetail(
              type: MessageType.stream,
              mentioned: false,
              streamId: channel.streamId,
              topic: eg.t('TopicT'),
              userIds: null,
            ),
          },
        )),
        {
          ...rawEvent(eg.updateMessageEventMoveFrom(
            origMessages: [mB],
            newTopicStr: 'TopicA',
          )),
          'id': 4,
          'stream_id': channel.streamId,
          'orig_subject': 'TopicB',
          'subject': 'TopicA',
          'propagate_mode': 'change_one',
        },
      ]);
      updateMachine.debugAdvanceLoop();
      async.elapse(Duration.zero);
      // Batch events 3 & 4 have dispatched to Unreads/MessageStore, while DB commit is STILL gated!
      check(updateMachine.lastEventId).equals(2);
      check(store.unreads.isUnread(mT.id)).equals(true);

      globalStore.connectivityMonitor;
      async.flushMicrotasks();
      testBinding.connectivityResult = const [ConnectivityResult.none];
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.none]);
      async.flushMicrotasks();

      // Mark TopicT read offline (narrow row B, queued after event 3 even while batch commit is gated!).
      store.markNarrowAsReadAndQueue(TopicNarrow(channel.streamId, eg.t('TopicT')));
      writer.debugBeforeWrite = null;
      commitGate.complete();
      async.elapse(Duration.zero);
      await writer.drainForTesting();

      // 3. First offline cold restart:
      // - Sent-overlay TopicA MUST NOT hide mB (903), which moved into TopicA at event 4 (> sentAfter=2)!
      // - Narrow row A's exclusions MUST NOT leak onto narrow row B (TopicT)!
      globalStore.dispose();
      UpdateMachineTestGlobalStore makeOfflineGlobal() {
        return UpdateMachineTestGlobalStore(
          backend: backend,
          accounts: [eg.selfAccount],
        )
          ..expectedLoad = ExpectedLoad.persisted
          ..prepareResumedPollResponse = (conn) =>
            conn.prepare(httpException: const SocketException('offline'));
      }

      final restart1Global = makeOfflineGlobal();
      await restart1Global.settings.setBool(BoolGlobalSetting.messageDatabase, true);
      restart1Global.connectivityMonitor;
      async.flushMicrotasks();
      final restart1Store = await restart1Global.perAccount(eg.selfAccount.id);
      async.elapse(Duration.zero);
      await writer.drainForTesting();
      async.elapse(Duration.zero);

      check(restart1Store.unreads.isUnread(mB.id)).equals(true);
      check(restart1Store.unreads.countInTopicNarrow(channel.streamId, eg.t('TopicT'))).equals(0);

      // 4. Second offline cold restart (proving row A's exclusion backfill did NOT taint row B on disk!):
      restart1Global.dispose();
      final restart2Global = makeOfflineGlobal();
      await restart2Global.settings.setBool(BoolGlobalSetting.messageDatabase, true);
      restart2Global.connectivityMonitor;
      async.flushMicrotasks();
      final restart2Store = await restart2Global.perAccount(eg.selfAccount.id);
      async.elapse(Duration.zero);
      await writer.drainForTesting();
      async.elapse(Duration.zero);

      check(restart2Store.unreads.isUnread(mB.id)).equals(true);
      check(restart2Store.unreads.countInTopicNarrow(channel.streamId, eg.t('TopicT'))).equals(0);

      // 5. Reconnect on restart2Store:
      // - Catch-up poll delivers the delayed move of mA (901) OUT of TopicA -> promoted via persisted `locally_marked_ids_json`!
      // - Narrow row B flushes TopicT (without excluding mT=902)!
      // - Promoted mA (901) flushes via `/api/v1/messages/flags`!
      final conn2 = restart2Store.connection as FakeApiConnection;
      conn2.takeRequests();
      conn2.clearPreparedResponses();
      conn2.prepare(json: {
        'result': 'success',
        'msg': '',
        'events': [
          {
            ...rawEvent(eg.updateMessageEventMoveFrom(
              origMessages: [mA],
              newTopicStr: 'MovedOutAfterRestart',
            )),
            'id': 5,
            'stream_id': channel.streamId,
            'orig_subject': 'TopicA',
            'subject': 'MovedOutAfterRestart',
            'propagate_mode': 'change_one',
          },
        ],
        'queue_id': 'q-r6',
      });
      conn2.prepare(json: UpdateMessageFlagsForNarrowResult(
        processedCount: 1,
        updatedCount: 1,
        firstProcessedId: mT.id,
        lastProcessedId: mT.id,
        foundOldest: true,
        foundNewest: true,
      ).toJson());
      conn2.prepare(json: UpdateMessageFlagsResult(messages: [mA.id]).toJson());
      testBinding.connectivityResult = const [ConnectivityResult.wifi];
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.wifi]);
      addTearDown(testBinding.reset);
      restart2Store.updateMachine!.debugAdvanceLoop();
      async.elapse(Duration.zero);
      await writer.drainForTesting();
      async.elapse(const Duration(milliseconds: 600));
      await writer.drainForTesting();

      final reqs2 = conn2.takeRequests();
      check(reqs2.where((r) => r.url.path == '/api/v1/messages/flags/narrow'),
        because: 'reqs2: ${reqs2.map((r) => r.url.path).toList()}').length.equals(1);
      final explicitFlagReqs = reqs2
        .where((http.BaseRequest r) => r.url.path == '/api/v1/messages/flags')
        .toList();
      check(explicitFlagReqs,
        because: 'reqs2: ${reqs2.map((r) => r.url.path).toList()}').single.isA<http.Request>()
        .bodyFields['messages'].equals(jsonEncode([mA.id]));

      restart2Global.dispose();
      await backend.closeMessageDb();
      async.elapse(const Duration(seconds: 15));
    }));

    test('channel topic-rename, starred add, cached-only move, and fresh-register promotion', () => awaitFakeAsync((async) async {
      final channel = eg.stream(streamId: 76, name: 'Round7Channel');
      final otherChannel = eg.stream(streamId: 77, name: 'OtherChannel');
      final mInCh = eg.streamMessage(id: 911, stream: channel, topic: 'OrigTopic', flags: []);
      final mStarredLater = eg.streamMessage(id: 912, stream: otherChannel, topic: 'Stars', flags: []);
      final mCachedOnly = eg.streamMessage(id: 913, stream: otherChannel, topic: 'CachedTopic', flags: []);

      Map<String, dynamic> buildSnap({
        required String queueId,
        required List<UnreadChannelSnapshot> unreadChannels,
      }) {
        final snap = jsonDecode(jsonEncode(eg.initialSnapshot(
          queueId: queueId,
          lastEventId: 1,
          maxMessageId: 913,
          streams: [channel, otherChannel],
          subscriptions: [eg.subscription(channel), eg.subscription(otherChannel)],
          unreadMsgs: eg.unreadMsgs(
            oldUnreadsMissing: true,
            channels: unreadChannels,
          ),
        ))) as Map<String, dynamic>;
        for (final sub in (snap['subscriptions'] as List<dynamic>)) {
          if (sub is Map<String, dynamic> && sub['color'] is int) {
            final color = sub['color'] as int;
            sub['color'] = '#${(color & 0xffffff).toRadixString(16).padLeft(6, '0')}';
          }
        }
        return snap;
      }

      await prepare(
        async,
        messageDatabase: true,
        prepareRegisterQueueResponse: (conn) => conn.prepare(json: buildSnap(
          queueId: 'q-r7',
          unreadChannels: [
            eg.unreadChannelMsgs(streamId: channel.streamId, topic: 'OrigTopic', unreadMessageIds: [mInCh.id]),
            eg.unreadChannelMsgs(streamId: otherChannel.streamId, topic: 'Stars', unreadMessageIds: [mStarredLater.id]),
          ],
        )),
      );
      final backend = globalStore.backend;
      final writer = backend.messageDbWriterForAccount(eg.selfAccount.id);

      // Cache mStarredLater and mCachedOnly (with mCachedOnly omitted from Unreads snapshot because oldUnreadsMissing=true,
      // and evicted from store.messages RAM so it exists ONLY in SQLite!).
      final ticket = store.openFetchTicket(channelId: otherChannel.streamId);
      store.reconcileMessages(
        [mStarredLater, mCachedOnly],
        ticket: ticket,
        rawMessages: [mStarredLater.toJson(), mCachedOnly.toJson()],
      );
      store.closeFetchTicket(ticket);
      await writer.drainForTesting();
      store.messages.remove(mCachedOnly.id);

      // 1. Mark ChannelNarrow(channel.streamId) and StarredMessagesNarrow read online (both complete over HTTP -> sent-overlay rows).
      connection.clearPreparedResponses();
      connection.prepare(json: UpdateMessageFlagsForNarrowResult(
        processedCount: 1,
        updatedCount: 1,
        firstProcessedId: mInCh.id,
        lastProcessedId: mInCh.id,
        foundOldest: true,
        foundNewest: true,
      ).toJson());
      connection.prepare(json: UpdateMessageFlagsForNarrowResult(
        processedCount: 0,
        updatedCount: 0,
        firstProcessedId: null,
        lastProcessedId: null,
        foundOldest: true,
        foundNewest: true,
      ).toJson());
      store.markNarrowAsReadAndQueue(ChannelNarrow(channel.streamId));
      store.markNarrowAsReadAndQueue(const StarredMessagesNarrow());
      async.elapse(Duration.zero);
      await writer.drainForTesting();

      // 2. Deliver:
      // - event 3: topic rename of mInCh (911) WITHIN `channel` (OrigTopic -> RenamedTopic)
      // - event 4: star addition on unread mStarredLater (912) AFTER StarredMessagesNarrow completed!
      preparePollResponse([
        {
          ...rawEvent(eg.updateMessageEventMoveFrom(
            origMessages: [mInCh],
            newTopicStr: 'RenamedTopic',
          )),
          'id': 3,
          'stream_id': channel.streamId,
          'orig_subject': 'OrigTopic',
          'subject': 'RenamedTopic',
          'propagate_mode': 'change_one',
        },
        rawEvent(UpdateMessageFlagsAddEvent(
          id: 4,
          flag: MessageFlag.starred,
          messages: [mStarredLater.id],
          all: false,
        )),
      ]);
      advancePoll(async);
      await writer.drainForTesting();

      // 3. Offline cold restart on same queue:
      // - mInCh (911) stayed in `channel`, so sent ChannelNarrow keeps it READ (`countInChannelNarrow == 0`)!
      // - mStarredLater (912) was starred AFTER StarredMessagesNarrow completed, so it stays UNREAD!
      globalStore.connectivityMonitor;
      async.flushMicrotasks();
      testBinding.connectivityResult = const [ConnectivityResult.none];
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.none]);
      async.flushMicrotasks();
      globalStore.dispose();

      final restartGlobal = UpdateMachineTestGlobalStore(
        backend: backend,
        accounts: [eg.selfAccount],
      )
        ..expectedLoad = ExpectedLoad.persisted
        ..prepareResumedPollResponse = (conn) =>
          conn.prepare(httpException: const SocketException('offline'));
      await restartGlobal.settings.setBool(BoolGlobalSetting.messageDatabase, true);
      restartGlobal.connectivityMonitor;
      async.flushMicrotasks();
      final restartStore = await restartGlobal.perAccount(eg.selfAccount.id);
      async.elapse(Duration.zero);
      await writer.drainForTesting();
      async.elapse(Duration.zero);
      await writer.drainForTesting();

      check(restartStore.unreads.countInChannelNarrow(channel.streamId)).equals(0);
      check(restartStore.unreads.isUnread(mStarredLater.id)).equals(true);

      // 4. Queue TopicNarrow(otherChannel, 'CachedTopic') offline: SQLite-only unread mCachedOnly (913)
      // is added to `locallyMarkedIds`, so moving 913 out of 'CachedTopic' promotes 913 to explicit ID queue!
      restartStore.markNarrowAsReadAndQueue(TopicNarrow(otherChannel.streamId, eg.t('CachedTopic')));
      await writer.drainForTesting();
      async.elapse(Duration.zero);
      await writer.drainForTesting();
      await restartStore.handleEvent(eg.updateMessageEventMoveFrom(
        origMessages: [mCachedOnly],
        newTopicStr: 'MovedFromCachedOnly',
      ));
      await writer.drainForTesting();

      // 5. Simulate queue expiry (`doClearServerData`) + fresh `/register` where mInCh (911) had moved on the server
      // to `otherChannel` BEFORE the earlier ChannelNarrow(channel) request executed (so fresh snapshot has 911 unread in `otherChannel`!):
      // Fresh-snapshot restore promotes 911 from the sent ChannelNarrow's `locally_marked_ids_json`, AND flushes both 911 and 913!
      restartGlobal.dispose();
      await backend.doClearServerData(eg.selfAccount.id);
      final freshGlobal = UpdateMachineTestGlobalStore(
        backend: backend,
        accounts: [eg.selfAccount],
      )
        ..expectedLoad = ExpectedLoad.network
        ..prepareRegisterQueueResponse = (conn) {
          conn.prepare(json: buildSnap(
            queueId: 'q-r7-fresh',
            unreadChannels: [
              // 911 moved out of `channel` into `otherChannel` before ChannelNarrow(channel) ran on server!
              eg.unreadChannelMsgs(streamId: otherChannel.streamId, topic: 'MovedAcrossChannel', unreadMessageIds: [mInCh.id]),
              eg.unreadChannelMsgs(streamId: otherChannel.streamId, topic: 'MovedFromCachedOnly', unreadMessageIds: [mCachedOnly.id]),
            ],
          ));
          conn.prepare(json: UpdateMessageFlagsForNarrowResult(
            processedCount: 0,
            updatedCount: 0,
            firstProcessedId: null,
            lastProcessedId: null,
            foundOldest: true,
            foundNewest: true,
          ).toJson());
          // Prepare heartbeat + emoji responses for UpdateMachine.poll & fetchEmojiData after load,
          // followed by the explicit UpdateMessageFlags response!
          conn.prepare(json: GetEventsResult(events: [HeartbeatEvent(id: 2)], queueId: null).toJson());
          conn.prepare(json: ServerEmojiData(codeToNames: {}).toJson());
          conn.prepare(json: UpdateMessageFlagsResult(messages: [mInCh.id, mCachedOnly.id]).toJson());
        };
      await freshGlobal.settings.setBool(BoolGlobalSetting.messageDatabase, true);
      testBinding.connectivityResult = const [ConnectivityResult.wifi];
      addTearDown(testBinding.reset);
      freshGlobal.connectivityMonitor;
      async.flushMicrotasks();

      final freshStore = await freshGlobal.perAccount(eg.selfAccount.id);
      async.elapse(const Duration(milliseconds: 600));
      await writer.drainForTesting();

      check(freshStore.unreads.countInTopicNarrow(otherChannel.streamId, eg.t('MovedAcrossChannel'))).equals(0);
      check(freshStore.unreads.countInTopicNarrow(otherChannel.streamId, eg.t('MovedFromCachedOnly'))).equals(0);
      final freshReqs = (freshStore.connection as FakeApiConnection).takeRequests();
      final explicitReqs = freshReqs
        .where((http.BaseRequest r) => r.url.path == '/api/v1/messages/flags')
        .toList();
      final explicitReq = explicitReqs.single as http.Request;
      final sentIds = (jsonDecode(explicitReq.bodyFields['messages']!) as List<dynamic>).cast<int>().toSet();
      check(sentIds).deepEquals({mInCh.id, mCachedOnly.id});

      freshGlobal.dispose();
      await backend.closeMessageDb();
      async.elapse(const Duration(seconds: 15));
    }));

    test('fresh-register promotion persists to SQLite and handles incomplete oldUnreadsMissing snapshot', () => awaitFakeAsync((async) async {
      final channel = eg.stream(streamId: 78, name: 'PromoChannel');
      final otherChannel = eg.stream(streamId: 79, name: 'PromoOther');
      final mMovedVisible = eg.streamMessage(id: 921, stream: channel, topic: 'T1', flags: []);
      final mOmittedAncient = eg.streamMessage(id: 922, stream: channel, topic: 'T1', flags: []);

      Map<String, dynamic> buildSnap({
        required String queueId,
        required List<UnreadChannelSnapshot> unreadChannels,
      }) {
        final snap = jsonDecode(jsonEncode(eg.initialSnapshot(
          queueId: queueId,
          lastEventId: 1,
          maxMessageId: 922,
          streams: [channel, otherChannel],
          subscriptions: [eg.subscription(channel), eg.subscription(otherChannel)],
          unreadMsgs: eg.unreadMsgs(
            oldUnreadsMissing: true,
            channels: unreadChannels,
          ),
        ))) as Map<String, dynamic>;
        for (final sub in (snap['subscriptions'] as List<dynamic>)) {
          if (sub is Map<String, dynamic> && sub['color'] is int) {
            final color = sub['color'] as int;
            sub['color'] = '#${(color & 0xffffff).toRadixString(16).padLeft(6, '0')}';
          }
        }
        return snap;
      }

      await prepare(
        async,
        messageDatabase: true,
        prepareRegisterQueueResponse: (conn) => conn.prepare(json: buildSnap(
          queueId: 'q-r8-promo',
          unreadChannels: [
            eg.unreadChannelMsgs(
              streamId: channel.streamId,
              topic: 'T1',
              unreadMessageIds: [mMovedVisible.id, mOmittedAncient.id],
            ),
          ],
        )),
      );
      final backend = globalStore.backend;
      final writer = backend.messageDbWriterForAccount(eg.selfAccount.id);

      // Cache `mMovedVisible` and `mOmittedAncient` so `markNarrowAsReadAndQueue`
      // records both in `locally_marked_ids_json` on the sent topic narrow.
      final seedTicket = store.openFetchTicket(channelId: channel.streamId);
      store.reconcileMessages(
        [mMovedVisible, mOmittedAncient],
        ticket: seedTicket,
        rawMessages: [mMovedVisible.toJson(), mOmittedAncient.toJson()],
      );
      store.closeFetchTicket(seedTicket);
      await writer.drainForTesting();

      connection.clearPreparedResponses();
      connection.prepare(json: UpdateMessageFlagsForNarrowResult(
        processedCount: 2,
        updatedCount: 2,
        firstProcessedId: mMovedVisible.id,
        lastProcessedId: mOmittedAncient.id,
        foundOldest: true,
        foundNewest: true,
      ).toJson());
      store.markNarrowAsReadAndQueue(TopicNarrow(channel.streamId, eg.t('T1')));
      async.elapse(Duration.zero);
      await writer.drainForTesting();

      // Expire the queue and load a fresh snapshot where 921 moved to otherChannel
      // and 922 is omitted because oldUnreadsMissing is true. Make the explicit-ID
      // HTTP request fail retryably, then check SQLite persistence.
      globalStore.dispose();
      await backend.doClearServerData(eg.selfAccount.id);

      UpdateMachine.debugEnablePrefetchUnreadNotifications = false;
      addTearDown(() => UpdateMachine.debugEnablePrefetchUnreadNotifications = true);
      FakeApiConnection? freshConn;
      final freshGlobal = UpdateMachineTestGlobalStore(
        backend: backend,
        accounts: [eg.selfAccount],
      )
        ..expectedLoad = ExpectedLoad.network
        ..prepareRegisterQueueResponse = (conn) {
          freshConn = conn;
          conn.prepare(json: buildSnap(
            queueId: 'q-r8-fresh1',
            unreadChannels: [
              eg.unreadChannelMsgs(
                streamId: otherChannel.streamId,
                topic: 'MovedDest',
                unreadMessageIds: [mMovedVisible.id],
              ),
            ],
          ));
          // Promoted explicit-ID send executes before `UpdateMachine.poll()`
          // and `fetchEmojiData()`, so prepare the transient failure right
          // after `/register`!
          conn.prepare(httpException: const SocketException('transient failure'));
        };
      await freshGlobal.settings.setBool(BoolGlobalSetting.messageDatabase, true);
      freshGlobal.connectivityMonitor;
      async.flushMicrotasks();

      await freshGlobal.perAccount(eg.selfAccount.id);
      async.elapse(Duration.zero);
      await writer.drainForTesting();

      final sentReqs = freshConn!.takeRequests();
      check(sentReqs.where((r) => r.url.path == '/api/v1/messages/flags')).length.equals(1);

      final db = backend.debugMessageDatabase!;
      final pendingAfterFail = await db.loadPendingMarkReadInTxn(
        eg.selfAccount.id,
        realmUrl: eg.selfAccount.realmUrl,
        userId: eg.selfUser.userId,
        persistedQueueId: 'q-r8-fresh1',
      );
      check(pendingAfterFail.messageIds.toSet()).unorderedEquals([mMovedVisible.id, mOmittedAncient.id]);

      addTearDown(testBinding.reset);
      freshGlobal.dispose();
      await backend.closeMessageDb();
      async.elapse(const Duration(seconds: 15));
    }));

    test('move arriving before SQLite narrow match completes promotes cached-only ID', () => awaitFakeAsync((async) async {
      final channel = eg.stream(streamId: 80, name: 'GateChannel');
      final mSqlOnly = eg.streamMessage(id: 931, stream: channel, topic: 'Orig', flags: []);

      final snap = jsonDecode(jsonEncode(eg.initialSnapshot(
        queueId: 'q-r8-gate',
        lastEventId: 1,
        maxMessageId: 931,
        streams: [channel],
        subscriptions: [eg.subscription(channel)],
        unreadMsgs: eg.unreadMsgs(oldUnreadsMissing: true),
      ))) as Map<String, dynamic>;
      for (final sub in (snap['subscriptions'] as List<dynamic>)) {
        if (sub is Map<String, dynamic> && sub['color'] is int) {
          final color = sub['color'] as int;
          sub['color'] = '#${(color & 0xffffff).toRadixString(16).padLeft(6, '0')}';
        }
      }

      await prepare(
        async,
        messageDatabase: true,
        prepareRegisterQueueResponse: (conn) => conn.prepare(json: snap),
      );
      final backend = globalStore.backend;
      final writer = backend.messageDbWriterForAccount(eg.selfAccount.id);

      final topicOrig = TopicNarrow(channel.streamId, eg.t('Orig'));
      final ticket = store.openFetchTicket(channelId: channel.streamId);
      store.reconcileMessages(
        [mSqlOnly],
        ticket: ticket,
        rawMessages: [mSqlOnly.toJson()],
        coverageRequest: FetchCoverageRequest(
          narrow: topicOrig,
          numBefore: 20,
          numAfter: 20,
          includeAnchor: true,
          foundOldest: true,
          foundNewest: true,
          historyLimited: false,
          resolvedAnchor: mSqlOnly.id,
        ),
      );
      store.closeFetchTicket(ticket);
      await writer.drainForTesting();
      store.messages.remove(mSqlOnly.id);

      // Gate SQLite writes (`writer.debugBeforeWrite`, NOT reads) so HTTP narrow
      // completion AND `handleEvent`'s read-location check + move handler run
      // before `reconcileNewlyMarkedCachedIds` receives `mSqlOnly.id`.
      final writeGate = Completer<void>();
      writer.debugBeforeWrite = () => writeGate.future;
      connection.takeRequests();
      connection.clearPreparedResponses();
      connection.prepare(json: UpdateMessageFlagsForNarrowResult(
        processedCount: 0,
        updatedCount: 0,
        firstProcessedId: null,
        lastProcessedId: null,
        foundOldest: true,
        foundNewest: true,
      ).toJson());
      connection.prepare(json: UpdateMessageFlagsResult(messages: [mSqlOnly.id]).toJson());

      store.markNarrowAsReadAndQueue(topicOrig);
      async.elapse(Duration.zero);

      unawaited(store.handleEvent(eg.updateMessageEventMoveFrom(
        origMessages: [mSqlOnly],
        newTopicStr: 'MovedBeforeSql',
      )));
      async.flushMicrotasks();

      writer.debugBeforeWrite = null;
      writeGate.complete();
      async.elapse(Duration.zero);
      await writer.drainForTesting();
      async.elapse(const Duration(milliseconds: 600));
      await writer.drainForTesting();

      final reqs = connection.takeRequests();
      final explicitReqs = reqs
        .where((http.BaseRequest r) => r.url.path == '/api/v1/messages/flags')
        .toList();
      check(explicitReqs).single.isA<http.Request>()
        .bodyFields['messages'].equals(jsonEncode([mSqlOnly.id]));

      addTearDown(testBinding.reset);
      globalStore.dispose();
      await backend.closeMessageDb();
      async.elapse(const Duration(seconds: 15));
    }));

    test('completed mentions read preserves mention added by later edit across restart', () => awaitFakeAsync((async) async {
      final channel = eg.stream(streamId: 81, name: 'EditMention');
      final mEditedToMention = eg.streamMessage(id: 941, stream: channel, topic: 'Edits', flags: []);

      final snap = jsonDecode(jsonEncode(eg.initialSnapshot(
        queueId: 'q-r8-mention',
        lastEventId: 1,
        maxMessageId: 941,
        streams: [channel],
        subscriptions: [eg.subscription(channel)],
        unreadMsgs: eg.unreadMsgs(
          channels: [
            eg.unreadChannelMsgs(
              streamId: channel.streamId,
              topic: 'Edits',
              unreadMessageIds: [mEditedToMention.id],
            ),
          ],
        ),
      ))) as Map<String, dynamic>;
      for (final sub in (snap['subscriptions'] as List<dynamic>)) {
        if (sub is Map<String, dynamic> && sub['color'] is int) {
          final color = sub['color'] as int;
          sub['color'] = '#${(color & 0xffffff).toRadixString(16).padLeft(6, '0')}';
        }
      }

      await prepare(
        async,
        messageDatabase: true,
        prepareRegisterQueueResponse: (conn) => conn.prepare(json: snap),
      );
      final backend = globalStore.backend;
      final writer = backend.messageDbWriterForAccount(eg.selfAccount.id);

      connection.clearPreparedResponses();
      connection.prepare(json: UpdateMessageFlagsForNarrowResult(
        processedCount: 0,
        updatedCount: 0,
        firstProcessedId: null,
        lastProcessedId: null,
        foundOldest: true,
        foundNewest: true,
      ).toJson());
      store.markNarrowAsReadAndQueue(const MentionsNarrow());
      async.elapse(Duration.zero);
      await writer.drainForTesting();

      final editEvent = eg.updateMessageEditEvent(
        mEditedToMention,
        flags: [MessageFlag.mentioned],
      );
      preparePollResponse([
        {
          ...rawEvent(editEvent),
          'id': 3,
        },
      ]);
      advancePoll(async);
      await writer.drainForTesting();
      check(store.unreads.countInMentionsNarrow()).equals(1);

      globalStore.connectivityMonitor;
      async.flushMicrotasks();
      testBinding.connectivityResult = const [ConnectivityResult.none];
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.none]);
      addTearDown(testBinding.reset);
      async.flushMicrotasks();
      globalStore.dispose();

      final restartGlobal = UpdateMachineTestGlobalStore(
        backend: backend,
        accounts: [eg.selfAccount],
      )
        ..expectedLoad = ExpectedLoad.persisted
        ..prepareResumedPollResponse = (conn) =>
          conn.prepare(httpException: const SocketException('offline'));
      await restartGlobal.settings.setBool(BoolGlobalSetting.messageDatabase, true);
      restartGlobal.connectivityMonitor;
      async.flushMicrotasks();

      final restartStore = await restartGlobal.perAccount(eg.selfAccount.id);
      async.elapse(Duration.zero);
      await writer.drainForTesting();

      check(restartStore.unreads.isUnread(mEditedToMention.id)).equals(true);
      check(restartStore.unreads.countInMentionsNarrow()).equals(1);

      restartGlobal.dispose();
      await backend.closeMessageDb();
      async.elapse(const Duration(seconds: 15));
    }));

    test('delayed restore after persisted-startup timeout preserves live star addition', () => awaitFakeAsync((async) async {
      final channel = eg.stream(streamId: 82, name: 'DelayedStar');
      final mLiveStarred = eg.streamMessage(id: 951, stream: channel, topic: 'TopicS', flags: []);

      final snap = jsonDecode(jsonEncode(eg.initialSnapshot(
        queueId: 'q-r8-timeout',
        lastEventId: 1,
        maxMessageId: 951,
        streams: [channel],
        subscriptions: [eg.subscription(channel)],
        unreadMsgs: eg.unreadMsgs(
          channels: [
            eg.unreadChannelMsgs(
              streamId: channel.streamId,
              topic: 'TopicS',
              unreadMessageIds: [mLiveStarred.id],
            ),
          ],
        ),
      ))) as Map<String, dynamic>;
      for (final sub in (snap['subscriptions'] as List<dynamic>)) {
        if (sub is Map<String, dynamic> && sub['color'] is int) {
          final color = sub['color'] as int;
          sub['color'] = '#${(color & 0xffffff).toRadixString(16).padLeft(6, '0')}';
        }
      }

      await prepare(
        async,
        messageDatabase: true,
        prepareRegisterQueueResponse: (conn) => conn.prepare(json: snap),
      );
      final backend = globalStore.backend;
      final writer = backend.messageDbWriterForAccount(eg.selfAccount.id);

      connection.clearPreparedResponses();
      connection.prepare(json: UpdateMessageFlagsForNarrowResult(
        processedCount: 0,
        updatedCount: 0,
        firstProcessedId: null,
        lastProcessedId: null,
        foundOldest: true,
        foundNewest: true,
      ).toJson());
      store.markNarrowAsReadAndQueue(const StarredMessagesNarrow());
      async.elapse(Duration.zero);
      await writer.drainForTesting();
      globalStore.dispose();

      // Stall `initMessageDbFromPersisted` beyond the 3s timeout so `poll()`
      // starts while `initPendingMarkReadOnly` is queued behind `startupGate`.
      final startupGate = Completer<void>();
      backend.messageDbWriteGate = startupGate.future;
      final restartGlobal = UpdateMachineTestGlobalStore(
        backend: backend,
        accounts: [eg.selfAccount],
      )
        ..expectedLoad = ExpectedLoad.persisted
        ..prepareResumedPollResponse = (conn) {
          conn.prepare(
            delay: const Duration(milliseconds: 200),
            json: {
              'result': 'success',
              'msg': '',
              'events': [
                rawEvent(UpdateMessageFlagsAddEvent(
                  id: 3,
                  flag: MessageFlag.starred,
                  messages: [mLiveStarred.id],
                  all: false,
                )),
              ],
              'queue_id': 'q-r8-timeout',
            },
          );
        };
      await restartGlobal.settings.setBool(BoolGlobalSetting.messageDatabase, true);
      final loadFuture = restartGlobal.perAccount(eg.selfAccount.id);
      async.elapse(const Duration(seconds: 3, milliseconds: 100));
      final restartStore = await loadFuture;

      // Put `mLiveStarred` in RAM via reconcileMessages BEFORE the delayed
      // resumed poll delivers the live star addition, while `startupGate` is
      // still holding the pending-read restore.
      final ticket = restartStore.openFetchTicket(channelId: channel.streamId);
      restartStore.reconcileMessages([mLiveStarred], ticket: ticket);
      restartStore.closeFetchTicket(ticket);
      async.elapse(const Duration(milliseconds: 250));
      check(restartStore.messages[mLiveStarred.id]!.flags).contains(MessageFlag.starred);
      check(restartStore.unreads.isUnread(mLiveStarred.id)).equals(true);

      backend.messageDbWriteGate = null;
      startupGate.complete();
      async.elapse(Duration.zero);
      await writer.drainForTesting();
      async.elapse(Duration.zero);

      check(restartStore.unreads.isUnread(mLiveStarred.id)).equals(true);
      check(restartStore.messages[mLiveStarred.id]!.flags).not((it) => it.contains(MessageFlag.read));

      addTearDown(testBinding.reset);
      restartGlobal.dispose();
      await backend.closeMessageDb();
      async.elapse(const Duration(seconds: 15));
    }));

    test('offline mark starred read with message cache disabled clears and queues known starred unreads', () => awaitFakeAsync((async) async {
      final channel = eg.stream(streamId: 83, name: 'NoCacheStarred');
      final mStarredFromSnap = eg.streamMessage(id: 961, stream: channel, topic: 'TopicX', flags: [MessageFlag.starred]);

      final snap = jsonDecode(jsonEncode(eg.initialSnapshot(
        queueId: 'q-r8-nocache',
        lastEventId: 1,
        maxMessageId: 961,
        streams: [channel],
        subscriptions: [eg.subscription(channel)],
        starredMessages: [mStarredFromSnap.id],
        unreadMsgs: eg.unreadMsgs(
          channels: [
            eg.unreadChannelMsgs(
              streamId: channel.streamId,
              topic: 'TopicX',
              unreadMessageIds: [mStarredFromSnap.id],
            ),
          ],
        ),
      ))) as Map<String, dynamic>;
      for (final sub in (snap['subscriptions'] as List<dynamic>)) {
        if (sub is Map<String, dynamic> && sub['color'] is int) {
          final color = sub['color'] as int;
          sub['color'] = '#${(color & 0xffffff).toRadixString(16).padLeft(6, '0')}';
        }
      }

      await prepare(
        async,
        messageDatabase: false,
        prepareRegisterQueueResponse: (conn) => conn.prepare(json: snap),
      );
      final backend = globalStore.backend;
      final writer = backend.messageDbWriterForAccount(eg.selfAccount.id);

      // Message 961 is absent from RAM (`store.messages`), known only from
      // `starredMessages` + `unreads`.
      check(store.messages[mStarredFromSnap.id]).isNull();
      globalStore.connectivityMonitor;
      async.flushMicrotasks();
      testBinding.connectivityResult = const [ConnectivityResult.none];
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.none]);
      addTearDown(testBinding.reset);
      async.flushMicrotasks();

      store.markNarrowAsReadAndQueue(const StarredMessagesNarrow());
      check(store.unreads.isUnread(mStarredFromSnap.id)).equals(false);
      await writer.drainForTesting();

      // Reconnect after another client unstarred 961 (`StarredMessagesNarrow`
      // matches 0 messages on server): explicit-ID request still marks 961 read.
      connection.takeRequests();
      connection.clearPreparedResponses();
      connection.prepare(json: UpdateMessageFlagsForNarrowResult(
        processedCount: 0,
        updatedCount: 0,
        firstProcessedId: null,
        lastProcessedId: null,
        foundOldest: true,
        foundNewest: true,
      ).toJson());
      connection.prepare(json: UpdateMessageFlagsResult(messages: [mStarredFromSnap.id]).toJson());
      testBinding.connectivityResult = const [ConnectivityResult.wifi];
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.wifi]);
      async.elapse(const Duration(milliseconds: 600));
      await writer.drainForTesting();

      final reqs = connection.takeRequests();
      final explicitReqs = reqs
        .where((http.BaseRequest r) => r.url.path == '/api/v1/messages/flags')
        .toList();
      check(explicitReqs).single.isA<http.Request>()
        .bodyFields['messages'].equals(jsonEncode([mStarredFromSnap.id]));

      globalStore.dispose();
      await backend.closeMessageDb();
      async.elapse(const Duration(seconds: 15));
    }));

    test('unsent narrow move before fresh register and atomic promotion transaction', () => awaitFakeAsync((async) async {
      final channel = eg.stream(streamId: 84, name: 'UnsentMove');
      final otherChannel = eg.stream(streamId: 85, name: 'UnsentDest');
      final mUnsentMoved = eg.streamMessage(id: 971, stream: channel, topic: 'OldTopic', flags: []);
      final mSentMoved = eg.streamMessage(id: 972, stream: channel, topic: 'SentTopic', flags: []);

      Map<String, dynamic> buildSnap({
        required String queueId,
        required List<UnreadChannelSnapshot> unreadChannels,
      }) {
        final snap = jsonDecode(jsonEncode(eg.initialSnapshot(
          queueId: queueId,
          lastEventId: 1,
          maxMessageId: 972,
          streams: [channel, otherChannel],
          subscriptions: [eg.subscription(channel), eg.subscription(otherChannel)],
          unreadMsgs: eg.unreadMsgs(
            oldUnreadsMissing: true,
            channels: unreadChannels,
          ),
        ))) as Map<String, dynamic>;
        for (final sub in (snap['subscriptions'] as List<dynamic>)) {
          if (sub is Map<String, dynamic> && sub['color'] is int) {
            final color = sub['color'] as int;
            sub['color'] = '#${(color & 0xffffff).toRadixString(16).padLeft(6, '0')}';
          }
        }
        return snap;
      }

      await prepare(
        async,
        messageDatabase: true,
        prepareRegisterQueueResponse: (conn) => conn.prepare(json: buildSnap(
          queueId: 'q-r9-unsent',
          unreadChannels: [
            eg.unreadChannelMsgs(
              streamId: channel.streamId,
              topic: 'OldTopic',
              unreadMessageIds: [mUnsentMoved.id],
            ),
            eg.unreadChannelMsgs(
              streamId: channel.streamId,
              topic: 'SentTopic',
              unreadMessageIds: [mSentMoved.id],
            ),
          ],
        )),
      );
      final backend = globalStore.backend;
      final writer = backend.messageDbWriterForAccount(eg.selfAccount.id);

      // Complete `SentTopic` online (creating a sent-overlay narrow row), then
      // go offline and queue `OldTopic` (creating an unsent narrow row).
      connection.clearPreparedResponses();
      connection.prepare(json: UpdateMessageFlagsForNarrowResult(
        processedCount: 1,
        updatedCount: 1,
        firstProcessedId: mSentMoved.id,
        lastProcessedId: mSentMoved.id,
        foundOldest: true,
        foundNewest: true,
      ).toJson());
      store.markNarrowAsReadAndQueue(TopicNarrow(channel.streamId, eg.t('SentTopic')));
      async.elapse(Duration.zero);
      await writer.drainForTesting();

      globalStore.connectivityMonitor;
      async.flushMicrotasks();
      testBinding.connectivityResult = const [ConnectivityResult.none];
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.none]);
      addTearDown(testBinding.reset);
      async.flushMicrotasks();

      store.markNarrowAsReadAndQueue(TopicNarrow(channel.streamId, eg.t('OldTopic')));
      await writer.drainForTesting();
      globalStore.dispose();

      // Expire the queue and start a fresh `/register` where BOTH 971 (from the
      // unsent narrow) and 972 (from the sent narrow) moved to `otherChannel`.
      await backend.doClearServerData(eg.selfAccount.id);
      UpdateMachine.debugEnablePrefetchUnreadNotifications = false;
      addTearDown(() => UpdateMachine.debugEnablePrefetchUnreadNotifications = true);

      // Gate writes right after `initMessageDbFromRegister` loads pending rows so
      // we can verify the sent-narrow row is NOT deleted before promoted IDs insert.
      final postRestoreGate = Completer<void>();
      FakeApiConnection? freshConn;
      final freshGlobal = UpdateMachineTestGlobalStore(
        backend: backend,
        accounts: [eg.selfAccount],
      )
        ..expectedLoad = ExpectedLoad.network
        ..prepareRegisterQueueResponse = (conn) {
          freshConn = conn;
          conn.prepare(json: buildSnap(
            queueId: 'q-r9-fresh',
            unreadChannels: [
              eg.unreadChannelMsgs(
                streamId: otherChannel.streamId,
                topic: 'NewTopic',
                unreadMessageIds: [mUnsentMoved.id, mSentMoved.id],
              ),
            ],
          ));
          // `UpdateMachine.load` issues `/messages/flags/narrow` for the restored
          // unsent narrow synchronously before `UpdateMachineTestGlobalStore`
          // appends `poll` + `emoji`, so prepare the narrow response here and
          // append the explicit `/messages/flags` response right after `load`
          // queues `poll` + `emoji`.
          conn.prepare(json: UpdateMessageFlagsForNarrowResult(
            processedCount: 0,
            updatedCount: 0,
            firstProcessedId: null,
            lastProcessedId: null,
            foundOldest: true,
            foundNewest: true,
          ).toJson());
        };
      await freshGlobal.settings.setBool(BoolGlobalSetting.messageDatabase, true);
      testBinding.connectivityResult = const [ConnectivityResult.wifi];
      freshGlobal.connectivityMonitor;
      async.flushMicrotasks();

      var writeCalls = 0;
      writer.debugBeforeWrite = () async {
        writeCalls++;
        if (writeCalls == 2) {
          await postRestoreGate.future;
        }
      };

      final loadFreshFuture = freshGlobal.perAccount(eg.selfAccount.id);
      async.flushMicrotasks();
      freshConn!.prepare(json: UpdateMessageFlagsResult(
        messages: [mUnsentMoved.id, mSentMoved.id],
      ).toJson());
      final freshStore = await loadFreshFuture;
      // Before the post-restore promotion write executes, the sent narrow row
      // is still durable in SQLite (no window where neither record exists).
      final db = backend.debugMessageDatabase!;
      final beforePromoTxn = await db.loadPendingMarkReadInTxn(
        eg.selfAccount.id,
        realmUrl: eg.selfAccount.realmUrl,
        userId: eg.selfUser.userId,
      );
      check(beforePromoTxn.narrows.any((r) => r.isSentOverlayOnly)).isTrue();

      writer.debugBeforeWrite = null;
      postRestoreGate.complete();
      async.elapse(const Duration(milliseconds: 600));
      await writer.drainForTesting();

      check(freshStore.unreads.countInTopicNarrow(otherChannel.streamId, eg.t('NewTopic'))).equals(0);
      final reqs = freshConn!.takeRequests();
      final explicitReq = reqs
        .where((http.BaseRequest r) => r.url.path == '/api/v1/messages/flags')
        .single as http.Request;
      final sentIds = (jsonDecode(explicitReq.bodyFields['messages']!) as List<dynamic>).cast<int>().toSet();
      check(sentIds).unorderedEquals([mUnsentMoved.id, mSentMoved.id]);

      freshGlobal.dispose();
      await backend.closeMessageDb();
      async.elapse(const Duration(seconds: 15));
    }));

    test('content edit and message fetch while read is queued offline preserve local read state', () => awaitFakeAsync((async) async {
      final channel = eg.stream(streamId: 86, name: 'QueuedOverlay');
      final mEdited = eg.streamMessage(id: 981, stream: channel, topic: 'T', flags: []);
      final mFetched = eg.streamMessage(id: 982, stream: channel, topic: 'T', flags: []);

      final snap = jsonDecode(jsonEncode(eg.initialSnapshot(
        queueId: 'q-r9-overlay',
        lastEventId: 1,
        maxMessageId: 982,
        streams: [channel],
        subscriptions: [eg.subscription(channel)],
        unreadMsgs: eg.unreadMsgs(
          channels: [
            eg.unreadChannelMsgs(
              streamId: channel.streamId,
              topic: 'T',
              unreadMessageIds: [mEdited.id, mFetched.id],
            ),
          ],
        ),
      ))) as Map<String, dynamic>;
      for (final sub in (snap['subscriptions'] as List<dynamic>)) {
        if (sub is Map<String, dynamic> && sub['color'] is int) {
          final color = sub['color'] as int;
          sub['color'] = '#${(color & 0xffffff).toRadixString(16).padLeft(6, '0')}';
        }
      }

      await prepare(
        async,
        messageDatabase: true,
        prepareRegisterQueueResponse: (conn) => conn.prepare(json: snap),
      );
      final backend = globalStore.backend;
      final writer = backend.messageDbWriterForAccount(eg.selfAccount.id);

      // Put `mEdited` in RAM while keeping `mFetched` absent from RAM.
      final t1 = store.openFetchTicket(channelId: channel.streamId);
      store.reconcileMessages([mEdited], ticket: t1);
      store.closeFetchTicket(t1);
      await writer.drainForTesting();
      check(store.messages[mFetched.id]).isNull();

      // Go offline and mark topic `T` read (queuing explicit IDs 981, 982).
      globalStore.connectivityMonitor;
      async.flushMicrotasks();
      testBinding.connectivityResult = const [ConnectivityResult.none];
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.none]);
      addTearDown(testBinding.reset);
      async.flushMicrotasks();

      store.markNarrowAsReadAndQueue(TopicNarrow(channel.streamId, eg.t('T')));
      await writer.drainForTesting();
      check(store.messages[mEdited.id]!.flags).contains(MessageFlag.read);

      // 1. Deliver a catch-up content edit on `mEdited` whose server `flags` lack
      // `read` and include `mentioned`: `mEdited` stays read in RAM and is not
      // re-added to `unreads.mentions`.
      await store.handleEvent(eg.updateMessageEditEvent(
        mEdited,
        flags: [MessageFlag.mentioned],
        renderedContent: '<p>edited @self</p>',
      ));
      await writer.drainForTesting();
      check(store.messages[mEdited.id]!.flags).contains(MessageFlag.read);
      check(store.unreads.countInMentionsNarrow()).equals(0);
      check(store.unreads.countInTopicNarrow(channel.streamId, eg.t('T'))).equals(0);

      // 2. Open a fetch ticket AFTER the local read was recorded and reconcile a
      // server copy of `mFetched` whose server `flags` are still unread (`[]`):
      // `_hasActiveLocalReadOverlay` preserves `MessageFlag.read` in RAM and SQLite.
      final fetchTicket = store.openFetchTicket(channelId: channel.streamId);
      store.reconcileMessages(
        [mFetched],
        ticket: fetchTicket,
        rawMessages: [mFetched.toJson()],
        coverageRequest: FetchCoverageRequest(
          narrow: TopicNarrow(channel.streamId, eg.t('T')),
          numBefore: 20,
          numAfter: 20,
          includeAnchor: true,
          foundOldest: true,
          foundNewest: true,
          historyLimited: false,
          resolvedAnchor: mFetched.id,
        ),
      );
      store.closeFetchTicket(fetchTicket);
      await writer.drainForTesting();
      check(store.messages[mFetched.id]!.flags).contains(MessageFlag.read);

      store.messages.remove(mFetched.id);
      final cachedWin = await store.localWindowAsync(
        TopicNarrow(channel.streamId, eg.t('T')),
        AnchorCode.newest,
        20,
        20,
        afterFailure: true,
      );
      check(cachedWin).isNotNull();
      check(cachedWin!.messages.singleWhere((m) => m.id == mFetched.id).flags)
        .contains(MessageFlag.read);

      globalStore.dispose();
      await backend.closeMessageDb();
      async.elapse(const Duration(seconds: 15));
    }));

    test('epoch start failure during sent-narrow promotion neither deadlocks polling nor prunes failed promotion', () => awaitFakeAsync((async) async {
      final channel = eg.stream(streamId: 87, name: 'EpochFailOrig');
      final otherChannel = eg.stream(streamId: 88, name: 'EpochFailDest');
      final mSentMoved = eg.streamMessage(id: 985, stream: channel, topic: 'SentTopic', flags: []);

      Map<String, dynamic> buildSnap({
        required String queueId,
        required List<UnreadChannelSnapshot> unreadChannels,
      }) {
        final snap = jsonDecode(jsonEncode(eg.initialSnapshot(
          queueId: queueId,
          lastEventId: 1,
          maxMessageId: 985,
          streams: [channel, otherChannel],
          subscriptions: [eg.subscription(channel), eg.subscription(otherChannel)],
          unreadMsgs: eg.unreadMsgs(
            oldUnreadsMissing: true,
            channels: unreadChannels,
          ),
        ))) as Map<String, dynamic>;
        for (final sub in (snap['subscriptions'] as List<dynamic>)) {
          if (sub is Map<String, dynamic> && sub['color'] is int) {
            final color = sub['color'] as int;
            sub['color'] = '#${(color & 0xffffff).toRadixString(16).padLeft(6, '0')}';
          }
        }
        return snap;
      }

      await prepare(
        async,
        messageDatabase: true,
        prepareRegisterQueueResponse: (conn) => conn.prepare(json: buildSnap(
          queueId: 'q-r10-init',
          unreadChannels: [
            eg.unreadChannelMsgs(
              streamId: channel.streamId,
              topic: 'SentTopic',
              unreadMessageIds: [mSentMoved.id],
            ),
          ],
        )),
      );
      final backend = globalStore.backend;
      final writer = backend.messageDbWriterForAccount(eg.selfAccount.id);

      // Complete `SentTopic` online so a sent-overlay narrow row is persisted.
      connection.clearPreparedResponses();
      connection.prepare(json: UpdateMessageFlagsForNarrowResult(
        processedCount: 1,
        updatedCount: 1,
        firstProcessedId: mSentMoved.id,
        lastProcessedId: mSentMoved.id,
        foundOldest: true,
        foundNewest: true,
      ).toJson());
      store.markNarrowAsReadAndQueue(TopicNarrow(channel.streamId, eg.t('SentTopic')));
      async.elapse(Duration.zero);
      await writer.drainForTesting();
      globalStore.dispose();

      await backend.doClearServerData(eg.selfAccount.id);
      UpdateMachine.debugEnablePrefetchUnreadNotifications = false;
      addTearDown(() => UpdateMachine.debugEnablePrefetchUnreadNotifications = true);
      addTearDown(testBinding.reset);

      // Subcase A: `enqueueEpochStart` fails (call 1), fallback load succeeds
      // (call 2), and auxiliary promotion write fails (call 3). Snapshot storage
      // must NOT prune the sent narrow row, and event polling must NOT stall.
      var writeCallsA = 0;
      writer.debugBeforeWrite = () async {
        writeCallsA++;
        if (writeCallsA == 1 || writeCallsA == 3) {
          throw StateError('simulated SQLite failure on call $writeCallsA');
        }
      };

      FakeApiConnection? failPromoConn;
      final failPromoGlobal = UpdateMachineTestGlobalStore(
        backend: backend,
        accounts: [eg.selfAccount],
      )
        ..expectedLoad = ExpectedLoad.network
        ..prepareRegisterQueueResponse = (conn) {
          failPromoConn = conn;
          conn.prepare(json: buildSnap(
            queueId: 'q-r10-fail-promo',
            unreadChannels: [
              eg.unreadChannelMsgs(
                streamId: otherChannel.streamId,
                topic: 'MovedDest',
                unreadMessageIds: [mSentMoved.id],
              ),
            ],
          ));
        };
      await failPromoGlobal.settings.setBool(BoolGlobalSetting.messageDatabase, true);
      testBinding.connectivityResult = const [ConnectivityResult.none];
      failPromoGlobal.connectivityMonitor;
      async.flushMicrotasks();

      final failPromoStore = await failPromoGlobal.perAccount(eg.selfAccount.id);
      async.elapse(const Duration(milliseconds: 50));
      await writer.drainForTesting();
      writer.debugBeforeWrite = null;

      // Because promotion failed to commit, `storeServerSnapshot` skipped pruning
      // the sent-overlay narrow row from `q-r10-init`!
      final db = backend.debugMessageDatabase!;
      final afterFailedPromo = await db.loadPendingMarkReadInTxn(
        eg.selfAccount.id,
        realmUrl: eg.selfAccount.realmUrl,
        userId: eg.selfUser.userId,
      );
      check(afterFailedPromo.narrows.any((r) => r.isSentOverlayOnly)).isTrue();

      // And polling a live message event still succeeds (no self-deadlock on
      // `_serverSnapshotStored`!).
      final liveMsgA = eg.streamMessage(id: 986, stream: channel, topic: 'LiveA');
      failPromoConn!.clearPreparedResponses();
      failPromoConn!.prepare(json: GetEventsResult(
        events: [MessageEvent(id: 3, message: liveMsgA, localMessageId: null)],
        queueId: 'q-r10-fail-promo',
      ).toJson());
      failPromoStore.updateMachine!.debugAdvanceLoop();
      async.elapse(const Duration(milliseconds: 50));
      check(failPromoStore.messages[liveMsgA.id]).isNotNull();
      failPromoGlobal.dispose();

      // Subcase B: Now start another fresh `/register` where `enqueueEpochStart`
      // fails (call 1), but fallback load (call 2) and atomic promotion (call 3)
      // succeed: the promoted ID is inserted, the sent narrow row is deleted in
      // the same transaction, `storeServerSnapshot` succeeds, and polling works!
      await backend.doClearServerData(eg.selfAccount.id);
      var writeCallsB = 0;
      writer.debugBeforeWrite = () async {
        writeCallsB++;
        if (writeCallsB == 1) {
          throw StateError('simulated epoch start failure');
        }
      };

      FakeApiConnection? recoverConn;
      final recoverGlobal = UpdateMachineTestGlobalStore(
        backend: backend,
        accounts: [eg.selfAccount],
      )
        ..expectedLoad = ExpectedLoad.network
        ..prepareRegisterQueueResponse = (conn) {
          recoverConn = conn;
          conn.prepare(json: buildSnap(
            queueId: 'q-r10-recover',
            unreadChannels: [
              eg.unreadChannelMsgs(
                streamId: otherChannel.streamId,
                topic: 'MovedDest',
                unreadMessageIds: [mSentMoved.id],
              ),
            ],
          ));
        };
      await recoverGlobal.settings.setBool(BoolGlobalSetting.messageDatabase, true);
      testBinding.connectivityResult = const [ConnectivityResult.none];
      recoverGlobal.connectivityMonitor;
      async.flushMicrotasks();

      final recoverStore = await recoverGlobal.perAccount(eg.selfAccount.id);
      async.elapse(const Duration(milliseconds: 50));
      await writer.drainForTesting();
      writer.debugBeforeWrite = null;

      final afterRecoveredPromo = await db.loadPendingMarkReadInTxn(
        eg.selfAccount.id,
        realmUrl: eg.selfAccount.realmUrl,
        userId: eg.selfUser.userId,
      );
      check(afterRecoveredPromo.messageIds).contains(mSentMoved.id);
      check(afterRecoveredPromo.narrows).isEmpty();
      check(await backend.doLoadServerSnapshotInfo(eg.selfAccount.id)).isNotNull();

      final liveMsgB = eg.streamMessage(id: 987, stream: channel, topic: 'LiveB');
      recoverConn!.clearPreparedResponses();
      recoverConn!.prepare(json: GetEventsResult(
        events: [MessageEvent(id: 3, message: liveMsgB, localMessageId: null)],
        queueId: 'q-r10-recover',
      ).toJson());
      recoverStore.updateMachine!.debugAdvanceLoop();
      async.elapse(const Duration(milliseconds: 50));
      check(recoverStore.messages[liveMsgB.id]).isNotNull();

      recoverGlobal.dispose();
      await backend.closeMessageDb();
      async.elapse(const Duration(seconds: 15));
    }));

    test('SQLite-only message matched by CombinedFeedNarrow and post-HTTP-200 explicit-ID fetch preserve read state', () => awaitFakeAsync((async) async {
      final channel = eg.stream(streamId: 89, name: 'SqliteOverlay');
      // `mOldSqliteOnly` is older than `Unreads` (`oldUnreadsMissing: true`),
      // cached in SQLite as unread, and evicted from RAM before CombinedFeedNarrow
      // is marked read offline.
      final mOldSqliteOnly = eg.streamMessage(id: 991, stream: channel, topic: 'Old', flags: []);
      // `mExplicitSent` is marked read explicitly, its HTTP 200 completes, and an
      // already-started fetch reconciles an unread server copy BEFORE `add read`
      // arrives on the event stream.
      final mExplicitSent = eg.streamMessage(id: 992, stream: channel, topic: 'New', flags: []);

      final snap = jsonDecode(jsonEncode(eg.initialSnapshot(
        queueId: 'q-r10-sqlite-overlay',
        lastEventId: 1,
        maxMessageId: 992,
        streams: [channel],
        subscriptions: [eg.subscription(channel)],
        unreadMsgs: eg.unreadMsgs(
          oldUnreadsMissing: true,
          channels: [
            eg.unreadChannelMsgs(
              streamId: channel.streamId,
              topic: 'New',
              unreadMessageIds: [mExplicitSent.id],
            ),
          ],
        ),
      ))) as Map<String, dynamic>;
      for (final sub in (snap['subscriptions'] as List<dynamic>)) {
        if (sub is Map<String, dynamic> && sub['color'] is int) {
          final color = sub['color'] as int;
          sub['color'] = '#${(color & 0xffffff).toRadixString(16).padLeft(6, '0')}';
        }
      }

      await prepare(
        async,
        messageDatabase: true,
        prepareRegisterQueueResponse: (conn) => conn.prepare(json: snap),
      );
      final backend = globalStore.backend;
      final writer = backend.messageDbWriterForAccount(eg.selfAccount.id);

      // Persist `mOldSqliteOnly` in SQLite as unread, then evict it from RAM.
      final seedTicket = store.openFetchTicket(channelId: channel.streamId);
      store.reconcileMessages(
        [mOldSqliteOnly],
        ticket: seedTicket,
        rawMessages: [mOldSqliteOnly.toJson()],
        coverageRequest: FetchCoverageRequest(
          narrow: TopicNarrow(channel.streamId, eg.t('Old')),
          numBefore: 20,
          numAfter: 20,
          includeAnchor: true,
          foundOldest: true,
          foundNewest: true,
          historyLimited: false,
          resolvedAnchor: mOldSqliteOnly.id,
        ),
      );
      store.closeFetchTicket(seedTicket);
      await writer.drainForTesting();
      store.messages.remove(mOldSqliteOnly.id);
      check(store.messages[mOldSqliteOnly.id]).isNull();
      check(store.unreads.isUnread(mOldSqliteOnly.id)).isNull();

      // 1. Mark `mExplicitSent` read via explicit IDs (`markReadFromScroll`), open
      // a fetch ticket after the local mark, let the HTTP 200 `/messages/flags`
      // request succeed (before any `add read` event arrives), and then finish
      // reconciling the stale unread server copy of `mExplicitSent`.
      connection.clearPreparedResponses();
      connection.prepare(json: UpdateMessageFlagsResult(
        messages: [mExplicitSent.id],
      ).toJson());
      store.markReadFromScroll([mExplicitSent.id]);
      await writer.drainForTesting();

      final inFlightTicket = store.openFetchTicket(channelId: channel.streamId);
      async.elapse(const Duration(milliseconds: 600));
      await writer.drainForTesting();

      // Now HTTP 200 has completed (`_markReadOnScrollQueue` and
      // `_carriedOverUnreadIds` no longer hold 992), and `add read` has not
      // arrived yet. Reconciling the unread server copy must keep `read`!
      store.reconcileMessages(
        [mExplicitSent],
        ticket: inFlightTicket,
        rawMessages: [mExplicitSent.toJson()],
        coverageRequest: FetchCoverageRequest(
          narrow: TopicNarrow(channel.streamId, eg.t('New')),
          numBefore: 20,
          numAfter: 20,
          includeAnchor: true,
          foundOldest: true,
          foundNewest: true,
          historyLimited: false,
          resolvedAnchor: mExplicitSent.id,
        ),
      );
      store.closeFetchTicket(inFlightTicket);
      await writer.drainForTesting();
      check(store.messages[mExplicitSent.id]!.flags).contains(MessageFlag.read);

      // 2. Go offline and mark `CombinedFeedNarrow` read (with `oldUnreadsMissing: true`).
      // `mOldSqliteOnly` is absent from RAM and omitted from `Unreads`, so only
      // SQLite `dbMatchedIds` discovers it.
      globalStore.connectivityMonitor;
      async.flushMicrotasks();
      testBinding.connectivityResult = const [ConnectivityResult.none];
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.none]);
      addTearDown(testBinding.reset);
      async.flushMicrotasks();

      store.markNarrowAsReadAndQueue(const CombinedFeedNarrow());
      await writer.drainForTesting();

      // Deliver a content edit on `mOldSqliteOnly` (still absent from RAM!) whose
      // server `flags` lack `read` and add `mentioned`: it must stay `read` in
      // SQLite and must NOT be added to `Unreads.mentions`!
      await store.handleEvent(eg.updateMessageEditEvent(
        mOldSqliteOnly,
        flags: [MessageFlag.mentioned],
        renderedContent: '<p>edited old @self</p>',
      ));
      await writer.drainForTesting();
      check(store.unreads.countInMentionsNarrow()).equals(0);

      final cachedOld = await store.localWindowAsync(
        TopicNarrow(channel.streamId, eg.t('Old')),
        AnchorCode.newest,
        20,
        20,
        afterFailure: true,
      );
      check(cachedOld).isNotNull();
      final storedOldMsg = cachedOld!.messages.singleWhere((m) => m.id == mOldSqliteOnly.id);
      check(storedOldMsg.flags).contains(MessageFlag.read);
      check(storedOldMsg.flags).contains(MessageFlag.mentioned);

      globalStore.dispose();
      await backend.closeMessageDb();
      async.elapse(const Duration(seconds: 15));
    }));

    test('unsent narrow promotion keeps moved ID on narrow row until promotion commits, late HTTP 200 respects newer mark-unread, and pre-lookup SQLite edit preserves read', () => awaitFakeAsync((async) async {
      final channel = eg.stream(streamId: 91, name: 'Round11Chan');
      final otherChannel = eg.stream(streamId: 92, name: 'Round11Dest');
      final dmPeer = eg.otherUser;
      final dmNarrow = DmNarrow.withUser(dmPeer.userId, selfUserId: eg.selfUser.userId);
      final mOldCachedInQueue = eg.streamMessage(id: 999, stream: channel, topic: 'QueueTopic', flags: []);
      final mMoved = eg.streamMessage(id: 1001, stream: channel, topic: 'QueueTopic', flags: []);
      final mNewInTopic = eg.streamMessage(id: 1002, stream: channel, topic: 'QueueTopic', flags: []);
      final mLateAck = eg.streamMessage(id: 1003, stream: channel, topic: 'AckTopic', flags: []);
      final mPendingLookup = eg.dmMessage(id: 1004, from: dmPeer, to: [eg.selfUser], flags: []);

      Map<String, dynamic> buildSnap({
        required String queueId,
        required List<UnreadChannelSnapshot> unreadChannels,
      }) {
        final snap = jsonDecode(jsonEncode(eg.initialSnapshot(
          queueId: queueId,
          lastEventId: 1,
          maxMessageId: 1004,
          realmUsers: [eg.selfUser, dmPeer],
          streams: [channel, otherChannel],
          subscriptions: [eg.subscription(channel), eg.subscription(otherChannel)],
          unreadMsgs: eg.unreadMsgs(
            oldUnreadsMissing: true,
            channels: unreadChannels,
          ),
        ))) as Map<String, dynamic>;
        for (final sub in (snap['subscriptions'] as List<dynamic>)) {
          if (sub is Map<String, dynamic> && sub['color'] is int) {
            final color = sub['color'] as int;
            sub['color'] = '#${(color & 0xffffff).toRadixString(16).padLeft(6, '0')}';
          }
        }
        return snap;
      }

      await prepare(
        async,
        messageDatabase: true,
        prepareRegisterQueueResponse: (conn) => conn.prepare(json: buildSnap(
          queueId: 'q-r11-init',
          unreadChannels: [
            eg.unreadChannelMsgs(
              streamId: channel.streamId,
              topic: 'QueueTopic',
              unreadMessageIds: [mMoved.id],
            ),
            eg.unreadChannelMsgs(
              streamId: channel.streamId,
              topic: 'AckTopic',
              unreadMessageIds: [mLateAck.id],
            ),
          ],
        )),
      );
      final backend = globalStore.backend;
      final writer = backend.messageDbWriterForAccount(eg.selfAccount.id);

      // 1. Late HTTP 200 after a newer `remove read` event:
      // Delay `/messages/flags` HTTP 200 by 300ms. While it is in flight,
      // deliver `add read` + `remove read` for `mLateAck` on the event stream!
      connection.clearPreparedResponses();
      connection.prepare(
        delay: const Duration(milliseconds: 300),
        json: UpdateMessageFlagsResult(messages: [mLateAck.id]).toJson(),
      );
      store.markReadFromScroll([mLateAck.id]);
      await writer.drainForTesting();

      await store.handleEvent(UpdateMessageFlagsAddEvent(
        id: 2,
        flag: MessageFlag.read,
        messages: [mLateAck.id],
        all: false,
      ));
      await store.handleEvent(UpdateMessageFlagsRemoveEvent(
        id: 3,
        flag: MessageFlag.read,
        messages: [mLateAck.id],
        messageDetails: {
          mLateAck.id: UpdateMessageFlagsMessageDetail(
            type: MessageType.stream,
            mentioned: false,
            streamId: channel.streamId,
            topic: eg.t('AckTopic'),
            userIds: null,
          ),
        },
      ));
      await writer.drainForTesting();

      // Complete the delayed HTTP 200: it must NOT add `mLateAck` to
      // `_recentlyCompletedExplicitReadIds`! A subsequent fetch returning an
      // unread server copy of `mLateAck` must keep it UNREAD!
      async.elapse(const Duration(milliseconds: 350));
      await writer.drainForTesting();
      final ackTicket = store.openFetchTicket(channelId: channel.streamId);
      store.reconcileMessages([mLateAck], ticket: ackTicket);
      store.closeFetchTicket(ackTicket);
      check(store.messages[mLateAck.id]!.flags).not((it) => it.contains(MessageFlag.read));

      // 2. Content edit arriving BEFORE `DmNarrow` SQLite lookup runs:
      // Persist `mPendingLookup` in SQLite as unread and evict it from RAM.
      final seedLookupTicket = store.openFetchTicket();
      store.reconcileMessages(
        [mPendingLookup],
        ticket: seedLookupTicket,
        rawMessages: [mPendingLookup.toJson()],
        coverageRequest: FetchCoverageRequest(
          narrow: dmNarrow,
          numBefore: 20,
          numAfter: 20,
          includeAnchor: true,
          foundOldest: true,
          foundNewest: true,
          historyLimited: false,
          resolvedAnchor: mPendingLookup.id,
        ),
      );
      store.closeFetchTicket(seedLookupTicket);
      await writer.drainForTesting();
      store.messages.remove(mPendingLookup.id);

      // Go offline, gate the writer FIFO, queue `dmNarrow`, and BEFORE the
      // SQLite narrow lookup runs, deliver a content edit on `mPendingLookup`
      // whose server `flags` lack `read` and add `mentioned`!
      globalStore.connectivityMonitor;
      async.flushMicrotasks();
      testBinding.connectivityResult = const [ConnectivityResult.none];
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.none]);
      addTearDown(testBinding.reset);
      async.flushMicrotasks();

      final lookupGate = Completer<void>();
      writer.debugBeforeWrite = () => lookupGate.future;
      store.markNarrowAsReadAndQueue(dmNarrow);
      final editFuture = store.handleEvent(eg.updateMessageEditEvent(
        mPendingLookup,
        flags: [MessageFlag.mentioned],
        renderedContent: '<p>pre-lookup edit @self</p>',
      ));
      writer.debugBeforeWrite = null;
      lookupGate.complete();
      await editFuture;
      await writer.drainForTesting();

      check(store.unreads.countInMentionsNarrow()).equals(0);
      final cachedLookup = await store.localWindowAsync(
        dmNarrow,
        AnchorCode.newest,
        20,
        20,
        afterFailure: true,
      );
      check(cachedLookup).isNotNull();
      final storedLookupMsg = cachedLookup!.messages.singleWhere((m) => m.id == mPendingLookup.id);
      check(storedLookupMsg.flags).contains(MessageFlag.read);
      check(storedLookupMsg.flags).contains(MessageFlag.mentioned);
      final db = backend.debugMessageDatabase!;
      final rawLookupRows = await db.loadFullMessagesByIds(eg.selfAccount.id, [mPendingLookup.id]);
      check(rawLookupRows.single.row.flags & StoredMessageFlags.read).not((it) => it.equals(0));
      check(rawLookupRows.single.row.flags & StoredMessageFlags.mentioned).not((it) => it.equals(0));

      // 3. Unsent narrow promotion atomicity when a new unread enters the narrow
      // AND a SQLite-only match reconciles behind the promotion transaction:
      // Clear previous pending rows, queue `QueueTopic` (containing `mMoved`),
      // and persist `mOldCachedInQueue` (999) as unread in SQLite after queuing
      // so `freshGlobal`'s restore discovers 999 via `reconcileNewlyMarkedCachedIds`
      // (queuing an update to `locally_marked_ids_json` behind the promotion write).
      await db.clearPendingMarkReadInTxn(eg.selfAccount.id);
      store.markNarrowAsReadAndQueue(TopicNarrow(channel.streamId, eg.t('QueueTopic')));
      await writer.drainForTesting();
      final seedOldQueueTicket = store.openFetchTicket(channelId: channel.streamId);
      store.reconcileMessages(
        [mOldCachedInQueue],
        ticket: seedOldQueueTicket,
        rawMessages: [mOldCachedInQueue.toJson()],
        coverageRequest: FetchCoverageRequest(
          narrow: TopicNarrow(channel.streamId, eg.t('QueueTopic')),
          numBefore: 20,
          numAfter: 20,
          includeAnchor: true,
          foundOldest: true,
          foundNewest: true,
          historyLimited: false,
          resolvedAnchor: mOldCachedInQueue.id,
        ),
      );
      store.closeFetchTicket(seedOldQueueTicket);
      await writer.drainForTesting();
      globalStore.dispose();
      // Reset 999's read bit on disk so `freshGlobal`'s narrow restore discovers
      // 999 as a SQLite-only unread and queues a `locally_marked_ids_json` update
      // from `reconcileNewlyMarkedCachedIds` *behind* the promotion write!
      await db.customUpdate(
        'UPDATE stored_messages SET flags = 0 WHERE account_id = ${eg.selfAccount.id} AND id = ${mOldCachedInQueue.id}',
      );

      // Expire the queue and start a fresh `/register` where `mMoved` (1001)
      // moved to `otherChannel` AND `mNewInTopic` (1002) entered `QueueTopic`.
      // Pause BEFORE the promotion transaction commits (let the earlier narrow
      // `locally_marked_ids_json` update commit first!) and verify `mMoved` is
      // STILL preserved on the narrow row in SQLite until promotion commits!
      await backend.doClearServerData(eg.selfAccount.id);
      UpdateMachine.debugEnablePrefetchUnreadNotifications = false;
      addTearDown(() => UpdateMachine.debugEnablePrefetchUnreadNotifications = true);

      final promoGate = Completer<void>();
      var freshWrites = 0;
      writer.debugBeforeWrite = () async {
        freshWrites++;
        // Call 1: epoch start
        // Call 2: narrow `_applyNarrowReadLocally` (`markStoredNarrowAsReadInTxn`)
        // Call 3: auxiliary `_enqueueUpdatePendingMarkReadNarrowLocallyMarkedIdsInDb`
        // Call 4: promotion `_applyMessageIdsReadLocally` -> gate here!
        if (freshWrites == 4) {
          await promoGate.future;
        }
      };

      final freshGlobal = UpdateMachineTestGlobalStore(
        backend: backend,
        accounts: [eg.selfAccount],
      )
        ..expectedLoad = ExpectedLoad.network
        ..prepareRegisterQueueResponse = (conn) {
          conn.prepare(json: buildSnap(
            queueId: 'q-r11-fresh',
            unreadChannels: [
              eg.unreadChannelMsgs(
                streamId: otherChannel.streamId,
                topic: 'MovedAway',
                unreadMessageIds: [mMoved.id],
              ),
              eg.unreadChannelMsgs(
                streamId: channel.streamId,
                topic: 'QueueTopic',
                unreadMessageIds: [mNewInTopic.id],
              ),
            ],
          ));
        };
      await freshGlobal.settings.setBool(BoolGlobalSetting.messageDatabase, true);
      testBinding.connectivityResult = const [ConnectivityResult.none];
      freshGlobal.connectivityMonitor;
      async.flushMicrotasks();

      await freshGlobal.perAccount(eg.selfAccount.id);
      async.elapse(const Duration(milliseconds: 50));

      // Before call 4 (promotion) commits, call 3 has already updated the narrow
      // row in SQLite with `mNewInTopic`, and `mMoved` MUST still be present in
      // `locallyMarkedIds` on that narrow row!
      final midState = await db.loadPendingMarkReadInTxn(
        eg.selfAccount.id,
        realmUrl: eg.selfAccount.realmUrl,
        userId: eg.selfUser.userId,
      );
      final unsentRowMid = midState.narrows.singleWhere((r) => !r.isSentOverlayOnly);
      check(unsentRowMid.locallyMarkedIds).contains(mNewInTopic.id);
      check(unsentRowMid.locallyMarkedIds).contains(mMoved.id);

      // Now release the promotion transaction: `mMoved` is atomically inserted
      // into `pending_mark_read_ids` and trimmed from the narrow row!
      writer.debugBeforeWrite = null;
      promoGate.complete();
      await writer.drainForTesting();

      final finalState = await db.loadPendingMarkReadInTxn(
        eg.selfAccount.id,
        realmUrl: eg.selfAccount.realmUrl,
        userId: eg.selfUser.userId,
      );
      check(finalState.messageIds).contains(mMoved.id);
      final unsentRowFinal = finalState.narrows.singleWhere((r) => !r.isSentOverlayOnly);
      check(unsentRowFinal.locallyMarkedIds).contains(mNewInTopic.id);
      check(unsentRowFinal.locallyMarkedIds).contains(mOldCachedInQueue.id);
      check(unsentRowFinal.locallyMarkedIds).not((it) => it.contains(mMoved.id));

      freshGlobal.dispose();
      await backend.closeMessageDb();
      async.elapse(const Duration(seconds: 15));
    }));

    test('bulk move with newer unread above bound and RAM-loaded pre-lookup edit preserve exact read state', () => awaitFakeAsync((async) async {
      final channel = eg.stream(streamId: 93, name: 'Round12Chan');
      final otherChannel = eg.stream(streamId: 94, name: 'Round12Dest');
      final dmPeer = eg.otherUser;
      final dmNarrow = DmNarrow.withUser(dmPeer.userId, selfUserId: eg.selfUser.userId);
      final mTracked = eg.streamMessage(id: 1011, stream: channel, topic: 'BulkTopic', flags: []);
      final mAboveBound = eg.streamMessage(id: 1015, stream: channel, topic: 'BulkTopic', flags: []);
      final mDmCached = eg.dmMessage(id: 1010, from: dmPeer, to: [eg.selfUser], flags: []);

      final snap = jsonDecode(jsonEncode(eg.initialSnapshot(
        queueId: 'q-r12',
        lastEventId: 1,
        maxMessageId: 1011,
        realmUsers: [eg.selfUser, dmPeer],
        streams: [channel, otherChannel],
        subscriptions: [eg.subscription(channel), eg.subscription(otherChannel)],
        unreadMsgs: eg.unreadMsgs(
          oldUnreadsMissing: true,
          channels: [
            eg.unreadChannelMsgs(
              streamId: channel.streamId,
              topic: 'BulkTopic',
              unreadMessageIds: [mTracked.id],
            ),
          ],
        ),
      ))) as Map<String, dynamic>;
      for (final sub in (snap['subscriptions'] as List<dynamic>)) {
        if (sub is Map<String, dynamic> && sub['color'] is int) {
          final color = sub['color'] as int;
          sub['color'] = '#${(color & 0xffffff).toRadixString(16).padLeft(6, '0')}';
        }
      }

      await prepare(
        async,
        messageDatabase: true,
        prepareRegisterQueueResponse: (conn) => conn.prepare(json: snap),
      );
      final backend = globalStore.backend;
      final writer = backend.messageDbWriterForAccount(eg.selfAccount.id);
      final db = backend.debugMessageDatabase!;

      // 1. Seed `mDmCached` as unread in SQLite and evict it from RAM.
      final seedDmTicket = store.openFetchTicket();
      store.reconcileMessages(
        [mDmCached],
        ticket: seedDmTicket,
        rawMessages: [mDmCached.toJson()],
        coverageRequest: FetchCoverageRequest(
          narrow: dmNarrow,
          numBefore: 20,
          numAfter: 20,
          includeAnchor: true,
          foundOldest: true,
          foundNewest: true,
          historyLimited: false,
          resolvedAnchor: mDmCached.id,
        ),
      );
      store.closeFetchTicket(seedDmTicket);
      await writer.drainForTesting();
      store.messages.remove(mDmCached.id);

      // Gate the writer FIFO, mark `dmNarrow` read online so its HTTP 200
      // completes (`_recentlyCompletedMarkReadNarrows`) while its SQLite lookup
      // is still queued (`pendingDbMatchCount > 0`), load `mDmCached` into RAM
      // unread, and deliver a content edit before releasing the writer gate!
      final dmLookupGate = Completer<void>();
      writer.debugBeforeWrite = () => dmLookupGate.future;
      connection.clearPreparedResponses();
      connection.prepare(json: UpdateMessageFlagsForNarrowResult(
        processedCount: 1,
        updatedCount: 1,
        firstProcessedId: mDmCached.id,
        lastProcessedId: mDmCached.id,
        foundOldest: true,
        foundNewest: true,
      ).toJson());
      store.markNarrowAsReadAndQueue(dmNarrow);
      async.elapse(Duration.zero);

      // Simulate a read bringing `mDmCached` (still unread on disk) into RAM
      // before `dmLookupGate` releases.
      store.messages[mDmCached.id] = eg.dmMessage(
        id: mDmCached.id,
        from: dmPeer,
        to: [eg.selfUser],
        flags: [],
      );
      final dmEditFuture = store.handleEvent(eg.updateMessageEditEvent(
        mDmCached,
        flags: [MessageFlag.mentioned],
        renderedContent: '<p>ram-loaded pre-lookup edit @self</p>',
      ));
      writer.debugBeforeWrite = null;
      dmLookupGate.complete();
      await dmEditFuture;
      await writer.drainForTesting();
      async.elapse(Duration.zero);
      await writer.drainForTesting();

      check(store.messages[mDmCached.id]!.flags).contains(MessageFlag.read);
      final rawDmRows = await db.loadFullMessagesByIds(eg.selfAccount.id, [mDmCached.id]);
      check(rawDmRows.single.row.flags & StoredMessageFlags.read).not((it) => it.equals(0));

      // 2. Bulk move while narrow's initial SQLite insert is still gated
      // (`dbRowId == null` when the move arrives):
      await db.clearPendingMarkReadInTxn(eg.selfAccount.id);
      globalStore.connectivityMonitor;
      async.flushMicrotasks();
      testBinding.connectivityResult = const [ConnectivityResult.none];
      testBinding.notifyConnectivityChanged(const [ConnectivityResult.none]);
      addTearDown(testBinding.reset);
      async.flushMicrotasks();

      // Receive `mAboveBound` (1015 > 1011) AFTER queuing `BulkTopic` at bound 1011,
      // while the writer FIFO is gated so `task.dbRowId` is still null when the
      // bulk move `[1011, 1015]` arrives!
      final bulkGate = Completer<void>();
      writer.debugBeforeWrite = () => bulkGate.future;
      store.markNarrowAsReadAndQueue(
        TopicNarrow(channel.streamId, eg.t('BulkTopic')),
        maxMessageId: mTracked.id,
      );
      final bulkBatchFuture = store.handleEventBatch([
        MessageEvent(
          id: 2,
          message: mAboveBound,
          localMessageId: null,
        ),
        eg.updateMessageEventMoveFrom(
          origMessages: [mTracked, mAboveBound],
          newStreamId: otherChannel.streamId,
          newTopicStr: 'BulkMoved',
          propagateMode: PropagateMode.changeAll,
        ),
      ], lastEventId: 3);
      // Let `beginEventBatch`'s read finish and synchronous move handling run
      // in RAM BEFORE releasing `bulkGate`, proving `task.dbRowId == null` when
      // the bulk move executed!
      async.elapse(const Duration(milliseconds: 20));
      check(store.unreads.narrowForUnreadMessageId(mAboveBound.id))
        .equals(TopicNarrow(otherChannel.streamId, eg.t('BulkMoved')));
      final preCommitBulk = await db.loadPendingMarkReadInTxn(
        eg.selfAccount.id,
        realmUrl: eg.selfAccount.realmUrl,
        userId: eg.selfUser.userId,
      );
      check(preCommitBulk.narrows).isEmpty();

      writer.debugBeforeWrite = null;
      bulkGate.complete();
      await bulkBatchFuture;
      await writer.drainForTesting();

      // `mTracked` (1011) was promoted to `pending_mark_read_ids` and trimmed
      // from `pending_mark_read_narrows.locally_marked_ids_json`, while
      // `mAboveBound` (1015) was NEVER marked read or added to either table!
      check(store.unreads.isUnread(mAboveBound.id)).equals(true);
      final afterBulk = await db.loadPendingMarkReadInTxn(
        eg.selfAccount.id,
        realmUrl: eg.selfAccount.realmUrl,
        userId: eg.selfUser.userId,
      );
      check(afterBulk.messageIds).unorderedEquals([mTracked.id]);
      final bulkNarrowRow = afterBulk.narrows.singleWhere((r) => !r.isSentOverlayOnly);
      check(bulkNarrowRow.locallyMarkedIds).isEmpty();

      // 3. Cached unread in topic A enters RAM while topic A's mark-read DB
      // lookup is gated, then moves to topic B AND receives a content edit in
      // the same batch before the writer gate releases:
      await db.clearPendingMarkReadInTxn(eg.selfAccount.id);
      final mMoveThenEdit = eg.streamMessage(id: 1009, stream: channel, topic: 'MoveEditA', flags: []);
      final seedMeTicket = store.openFetchTicket(channelId: channel.streamId);
      store.reconcileMessages(
        [mMoveThenEdit],
        ticket: seedMeTicket,
        rawMessages: [mMoveThenEdit.toJson()],
        coverageRequest: FetchCoverageRequest(
          narrow: TopicNarrow(channel.streamId, eg.t('MoveEditA')),
          numBefore: 20,
          numAfter: 20,
          includeAnchor: true,
          foundOldest: true,
          foundNewest: true,
          historyLimited: false,
          resolvedAnchor: mMoveThenEdit.id,
        ),
      );
      store.closeFetchTicket(seedMeTicket);
      await writer.drainForTesting();
      store.messages.remove(mMoveThenEdit.id);

      final moveEditGate = Completer<void>();
      writer.debugBeforeWrite = () => moveEditGate.future;
      store.markNarrowAsReadAndQueue(
        TopicNarrow(channel.streamId, eg.t('MoveEditA')),
        maxMessageId: mTracked.id,
      );
      // Bring `mMoveThenEdit` into RAM (still unread on disk) before the lookup runs.
      store.messages[mMoveThenEdit.id] = eg.streamMessage(
        id: mMoveThenEdit.id,
        stream: channel,
        topic: 'MoveEditA',
        flags: [],
      );
      final moveTemplate = eg.updateMessageEventMoveFrom(
        origMessages: [mMoveThenEdit],
        newStreamId: channel.streamId,
        newTopicStr: 'MoveEditB',
        propagateMode: PropagateMode.changeOne,
      );
      final editTemplate = eg.updateMessageEditEvent(
        mMoveThenEdit,
        flags: [MessageFlag.mentioned],
        renderedContent: '<p>moved then edited @self</p>',
      );
      UpdateMessageEvent withEventId(UpdateMessageEvent e, int id) => UpdateMessageEvent(
        id: id,
        userId: e.userId,
        renderingOnly: e.renderingOnly,
        messageId: e.messageId,
        messageIds: e.messageIds,
        flags: e.flags,
        editTimestamp: e.editTimestamp,
        moveData: e.moveData,
        origContent: e.origContent,
        origRenderedContent: e.origRenderedContent,
        content: e.content,
        renderedContent: e.renderedContent,
        isMeMessage: e.isMeMessage,
      );
      final moveEditBatchFuture = store.handleEventBatch([
        withEventId(moveTemplate, 4),
        withEventId(editTemplate, 5),
      ], lastEventId: 5);
      async.elapse(const Duration(milliseconds: 20));
      writer.debugBeforeWrite = null;
      moveEditGate.complete();
      await moveEditBatchFuture;
      await writer.drainForTesting();
      async.elapse(Duration.zero);
      await writer.drainForTesting();

      check(store.messages[mMoveThenEdit.id]!.flags).contains(MessageFlag.read);
      final rawMoveEditRows = await db.loadFullMessagesByIds(eg.selfAccount.id, [mMoveThenEdit.id]);
      check(rawMoveEditRows.single.row.flags & StoredMessageFlags.read).not((it) => it.equals(0));
      check(rawMoveEditRows.single.row.topic).equals('MoveEditB');
      check(rawMoveEditRows.single.body.content).equals('<p>moved then edited @self</p>');
      final pendingAfterMoveEdit = await db.loadPendingMarkReadInTxn(
        eg.selfAccount.id,
        realmUrl: eg.selfAccount.realmUrl,
        userId: eg.selfUser.userId,
      );
      check(pendingAfterMoveEdit.messageIds).contains(mMoveThenEdit.id);

      // 4. Secondary message in a bulk move that was ALREADY tracked in RAM by
      // a queued narrow whose SQLite write is gated: move promotion bumps its
      // generation (causing the narrow SQLite write to skip it) and persists
      // its cached SQLite read bit directly!
      await db.clearPendingMarkReadInTxn(eg.selfAccount.id);
      final mSec1 = eg.streamMessage(id: 1007, stream: channel, topic: 'SecBulkA', flags: []);
      final mSec2 = eg.streamMessage(id: 1008, stream: channel, topic: 'SecBulkA', flags: []);
      final seedSecTicket = store.openFetchTicket(channelId: channel.streamId);
      store.reconcileMessages(
        [mSec1, mSec2],
        ticket: seedSecTicket,
        rawMessages: [mSec1.toJson(), mSec2.toJson()],
        coverageRequest: FetchCoverageRequest(
          narrow: TopicNarrow(channel.streamId, eg.t('SecBulkA')),
          numBefore: 20,
          numAfter: 20,
          includeAnchor: true,
          foundOldest: true,
          foundNewest: true,
          historyLimited: false,
          resolvedAnchor: mSec2.id,
        ),
      );
      store.closeFetchTicket(seedSecTicket);
      await writer.drainForTesting();

      final secGate = Completer<void>();
      writer.debugBeforeWrite = () => secGate.future;
      store.markNarrowAsReadAndQueue(
        TopicNarrow(channel.streamId, eg.t('SecBulkA')),
        maxMessageId: mTracked.id,
      );
      final secMoveTemplate = eg.updateMessageEventMoveFrom(
        origMessages: [mSec1, mSec2],
        newStreamId: channel.streamId,
        newTopicStr: 'SecBulkB',
        propagateMode: PropagateMode.changeAll,
      );
      final secMoveFuture = store.handleEventBatch([
        withEventId(secMoveTemplate, 6),
      ], lastEventId: 6);
      async.elapse(const Duration(milliseconds: 20));
      writer.debugBeforeWrite = null;
      secGate.complete();
      await secMoveFuture;
      await writer.drainForTesting();

      final rawSecRows = await db.loadFullMessagesByIds(eg.selfAccount.id, [mSec1.id, mSec2.id]);
      check(rawSecRows).length.equals(2);
      for (final r in rawSecRows) {
        check(r.row.flags & StoredMessageFlags.read).not((it) => it.equals(0));
        check(r.row.topic).equals('SecBulkB');
      }

      globalStore.dispose();
      await backend.closeMessageDb();
      async.elapse(const Duration(seconds: 15));
    }));

    test('reload carries failed outbox messages to replacement store', () => awaitFakeAsync((async) async {
      await prepare(async);
      final dmDest = DmDestination(userIds: [eg.selfUser.userId]);

      // A send fails on the old store before replacement.
      connection.prepare(httpException: const SocketException('offline'));
      Object? sendError;
      unawaited(store.sendMessage(
        destination: dmDest,
        content: 'draft text',
      ).then<void>((_) {}, onError: (Object e) {
        sendError = e;
      }));
      async.elapse(Duration.zero);
      check(sendError).isA<NetworkException>();
      final localId = store.outboxMessages.keys.single;
      check(store.outboxMessages[localId]!.state).equals(OutboxMessageState.failed);

      // Trigger store replacement via BAD_EVENT_QUEUE_ID.
      connection.prepare(apiException: eg.apiExceptionBadEventQueueId(
        queueId: store.queueId));
      globalStore.prepareRegisterQueueResponse = (newConn) {
        newConn.prepare(
          delay: const Duration(milliseconds: 50),
          json: eg.initialSnapshot(queueId: 'queue2', lastEventId: 1).toJson(),
        );
      };
      advancePoll(async);
      async.elapse(const Duration(milliseconds: 50));

      final newStore = globalStore.perAccountSync(eg.selfAccount.id)!;
      check(newStore).not((it) => it.identicalTo(store));
      check(newStore.outboxMessages[localId]).isNotNull()
        ..has((m) => m.state, 'state').equals(OutboxMessageState.failed)
        ..has((m) => m.contentMarkdown, 'contentMarkdown').equals('draft text');
      final restored = newStore.takeOutboxMessage(localId);
      check(restored.contentMarkdown).equals('draft text');
      check(newStore.outboxMessages).isEmpty();
    }));

    test('in-flight send failing after store replacement marks outbox failed on new store', () => awaitFakeAsync((async) async {
      await prepare(async);
      final dmDest = DmDestination(userIds: [eg.selfUser.userId]);

      // Start an in-flight send that will fail after store replacement.
      connection.prepare(
        delay: const Duration(milliseconds: 200),
        httpException: const SocketException('dropped'),
      );
      Object? caughtError;
      unawaited(store.sendMessage(
        destination: dmDest,
        content: 'in-flight fail',
      ).then<void>((_) {}, onError: (Object e) {
        caughtError = e;
      }));
      async.flushMicrotasks();
      final localId = store.outboxMessages.keys.single;

      // Replace store at 50ms while send is still in flight.
      connection.prepare(apiException: eg.apiExceptionBadEventQueueId(
        queueId: store.queueId));
      globalStore.prepareRegisterQueueResponse = (newConn) {
        newConn.prepare(
          delay: const Duration(milliseconds: 50),
          json: eg.initialSnapshot(queueId: 'queue2', lastEventId: 1).toJson(),
        );
      };
      advancePoll(async);
      async.elapse(const Duration(milliseconds: 50));

      final newStore = globalStore.perAccountSync(eg.selfAccount.id)!;
      check(newStore).not((it) => it.identicalTo(store));
      check(newStore.outboxMessages[localId]).isNotNull();

      // Now let the in-flight send fail at 200ms.
      async.elapse(const Duration(milliseconds: 200));
      check(caughtError).isA<NetworkException>();
      check(newStore.outboxMessages[localId]).isNotNull()
        .has((m) => m.state, 'state').equals(OutboxMessageState.failed);
    }));

    test('in-flight send succeeding after store replacement reconciles with new queue MessageEvent', () => awaitFakeAsync((async) async {
      await prepare(async);
      final dmDest = DmDestination(userIds: [eg.selfUser.userId]);

      // Start an in-flight send that succeeds at 200ms with server message id 777.
      connection.prepare(
        delay: const Duration(milliseconds: 200),
        json: SendMessageResult(id: 777).toJson(),
      );
      unawaited(store.sendMessage(
        destination: dmDest,
        content: 'in-flight ok',
      ));
      async.flushMicrotasks();
      final localId = store.outboxMessages.keys.single;

      // Replace store at 50ms while send is still in flight.
      connection.prepare(apiException: eg.apiExceptionBadEventQueueId(
        queueId: store.queueId));
      globalStore.prepareRegisterQueueResponse = (newConn) {
        newConn.prepare(
          delay: const Duration(milliseconds: 50),
          json: eg.initialSnapshot(queueId: 'queue2', lastEventId: 1).toJson(),
        );
      };
      advancePoll(async);
      async.elapse(const Duration(milliseconds: 50));

      final newStore = globalStore.perAccountSync(eg.selfAccount.id)!;
      check(newStore).not((it) => it.identicalTo(store));
      check(newStore.outboxMessages[localId]).isNotNull();

      // Send completes at 200ms on old connection, recording messageId=777 on newStore's outbox.
      async.elapse(const Duration(milliseconds: 200));
      check(newStore.outboxMessages[localId]).isNotNull()
        .has((m) => m.messageId, 'messageId').equals(777);

      // New queue delivers MessageEvent with localMessageId: null (since queueId changed).
      await newStore.handleEvent(MessageEvent(
        id: 2,
        localMessageId: null,
        message: eg.dmMessage(
          id: 777,
          from: eg.selfUser,
          to: const [],
          content: '<p>in-flight ok</p>',
        ),
      ));
      check(newStore.outboxMessages).isEmpty();
      check(newStore.messages[777]).isNotNull();
    }));

    test('snapshot not stored; load succeeds, nothing appended', () => awaitFakeAsync((async) async {
      await prepare(async, storeServerSnapshotError: Exception('disk full'));
      check(storedSnapshot()).isNull();

      preparePollResponse([messageEvent]);
      advancePoll(async);
      checkPollRequest(lastEventId: 2);
      check(storedSnapshot()).isNull();
      check(storedEventBatches()).isEmpty();
      checkPollingContinues(async, lastEventId: 3);
    }));

    test('append fails; data cleared, polling continues', () => awaitFakeAsync((async) async {
      await prepare(async, messageDatabase: false);
      check(storedSnapshot()).isNotNull();

      globalStore.backend.appendServerEventsError = Exception('disk full');
      preparePollResponse([messageEvent]);
      advancePoll(async);
      checkPollRequest(lastEventId: 2);
      check(storedSnapshot()).isNull();
      check(storedEventBatches()).isEmpty();
      check(updateMachine.lastEventId).equals(3);
      checkPollingContinues(async, lastEventId: 3);
    }));

    Map<String, dynamic> settingsEvent(int id) => rawEvent(
      UserSettingsUpdateEvent(id: id,
        property: UserSettingName.twentyFourHourTime, value: true));

    test('append fails with messageDatabase enabled; falls back to Stage 1, then clears if Stage 1 fails', () => awaitFakeAsync((async) async {
      await prepare(async, messageDatabase: true);
      check(storedSnapshot()).isNotNull();

      // A failure during the Stage-2 batch transaction poisons the writer
      // and falls back to Stage-1 _appendServerEvents, preserving the snapshot.
      globalStore.backend.appendServerEventsError = Exception('stage 2 failed');
      preparePollResponse([messageEvent]);
      advancePoll(async);
      checkPollRequest(lastEventId: 2);
      check(storedSnapshot()).isNotNull().lastEventId.equals(3);
      check(storedEventBatches()).length.equals(1);
      check(updateMachine.lastEventId).equals(3);

      // With the writer poisoned, a subsequent Stage-1 append failure clears
      // stored server data and continues polling.
      globalStore.backend.appendServerEventsError = Exception('disk full');
      preparePollResponse([settingsEvent(4)]);
      advancePoll(async);
      checkPollRequest(lastEventId: 3);
      check(storedSnapshot()).isNull();
      check(storedEventBatches()).isEmpty();
      check(updateMachine.lastEventId).equals(4);
      checkPollingContinues(async, lastEventId: 4);
    }));

    test('stop storing event log once too long', () => awaitFakeAsync((async) async {
      UpdateMachine.debugMaxStoredEventCount = 3;
      addTearDown(() => UpdateMachine.debugMaxStoredEventCount = null);
      await prepare(async); // snapshot at event 1; heartbeat 2
      preparePollResponse([messageEvent]); // event 3
      advancePoll(async);
      checkPollRequest(lastEventId: 2);
      preparePollResponse([settingsEvent(4)]);
      advancePoll(async);
      checkPollRequest(lastEventId: 3);
      check(storedEventBatches()).length.equals(2);
      check(storedSnapshot()!)
        ..lastEventId.equals(4)
        ..eventLogTruncated.isFalse();

      preparePollResponse([settingsEvent(5)]);
      advancePoll(async);
      checkPollRequest(lastEventId: 4);
      check(storedEventBatches()).isEmpty();
      check(storedSnapshot()!)
        ..lastEventId.equals(5)
        ..eventLogTruncated.isTrue();

      preparePollResponse([settingsEvent(6)]);
      advancePoll(async);
      checkPollRequest(lastEventId: 5);
      check(storedEventBatches()).isEmpty();
      check(storedSnapshot()!).lastEventId.equals(6);
      checkPollingContinues(async, lastEventId: 6);
    }));

    test('stop storing event log once too big, and bigger than snapshot', () => awaitFakeAsync((async) async {
      UpdateMachine.debugMaxStoredEventBatchesSize = 10;
      addTearDown(() => UpdateMachine.debugMaxStoredEventBatchesSize = null);
      final snapshotSize = utf8.encode(registerQueueBody(queueId: 'queue1')).length;
      // Each of these is a bit more than half the size of the snapshot.
      Map<String, dynamic> bigEvent(int id) =>
        rawEvent(AlertWordsEvent(id: id, alertWords: ['x' * (snapshotSize ~/ 2)]));
      await prepare(async);
      // Bigger than the limit, but not the snapshot.
      preparePollResponse([bigEvent(3)]);
      advancePoll(async);
      checkPollRequest(lastEventId: 2);
      check(storedEventBatches()).single.lastEventId.equals(3);
      check(storedSnapshot()!).eventLogTruncated.isFalse();

      preparePollResponse([bigEvent(4)]);
      advancePoll(async);
      checkPollRequest(lastEventId: 3);
      check(storedEventBatches()).isEmpty();
      check(storedSnapshot()!)
        ..lastEventId.equals(4)
        ..eventLogTruncated.isTrue();

      preparePollResponse([{...messageEvent, 'id': 5}]);
      advancePoll(async);
      check(storedEventBatches()).isEmpty();
      check(storedSnapshot()!).lastEventId.equals(5);
    }));

    test('fresh register stores event log again', () => awaitFakeAsync((async) async {
      UpdateMachine.debugMaxStoredEventCount = 2;
      addTearDown(() => UpdateMachine.debugMaxStoredEventCount = null);
      await prepare(async); // snapshot at event 1; heartbeat 2
      preparePollResponse([messageEvent]); // event 3
      advancePoll(async);
      preparePollResponse([settingsEvent(4)]);
      advancePoll(async);
      check(storedSnapshot()!).eventLogTruncated.isTrue();

      connection.prepare(apiException: eg.apiExceptionBadEventQueueId(
        queueId: store.queueId));
      globalStore.prepareRegisterQueueResponse = (connection) {
        connection.prepare(body: registerQueueBody(queueId: 'queue2'));
      };
      globalStore.clearCachedApiConnections();
      advancePoll(async);
      async.elapse(Duration.zero);
      final newStore = globalStore.perAccountSync(eg.selfAccount.id)!;
      check(newStore).queueId.equals('queue2');
      check(newStore.updateMachine!.lastEventId).equals(2);
      check(storedSnapshot()!)
        ..queueId.equals('queue2')
        ..eventLogTruncated.isFalse();

      (newStore.connection as FakeApiConnection).prepare(json: {
        'events': [messageEvent], 'queue_id': 'queue2'});
      newStore.updateMachine!.debugAdvanceLoop();
      async.elapse(Duration.zero);
      check(storedEventBatches()).single
        ..queueId.equals('queue2')
        ..lastEventId.equals(3);
    }));

    test('append rejected; stop storing, polling continues', () => awaitFakeAsync((async) async {
      await prepare(async);
      // As if another load stored a snapshot for another queue.
      await globalStore.backend.doStoreServerSnapshot(
        eg.serverSnapshot(account: eg.selfAccount, queueId: 'queue2'),
        data: utf8.encode(registerQueueBody(queueId: 'queue2')));

      preparePollResponse([messageEvent]);
      advancePoll(async);
      checkPollRequest(lastEventId: 2);
      check(updateMachine.lastEventId).equals(3);
      check(storedSnapshot()!).queueId.equals('queue2');
      check(storedEventBatches()).isEmpty();

      // Even if this queue's snapshot is somehow back,
      // nothing more gets appended for it.
      await globalStore.backend.doStoreServerSnapshot(
        eg.serverSnapshot(account: eg.selfAccount,
          queueId: 'queue1', lastEventId: 1),
        data: utf8.encode(registerQueueBody(queueId: 'queue1')));
      preparePollResponse([settingsEvent(4)]);
      advancePoll(async);
      checkPollRequest(lastEventId: 3);
      check(storedSnapshot()!).lastEventId.equals(1);
      check(storedEventBatches()).isEmpty();
      checkPollingContinues(async, lastEventId: 4);
    }));

    test('append fails, then clearing fails; polling continues', () => awaitFakeAsync((async) async {
      await prepare(async, messageDatabase: false);
      globalStore.backend.appendServerEventsError = Exception('disk full');
      globalStore.backend.clearServerDataError = Exception('disk I/O error');
      preparePollResponse([messageEvent]);
      advancePoll(async);
      checkPollRequest(lastEventId: 2);
      check(updateMachine.lastEventId).equals(3);
      check(store.messages[1003]).isNotNull();
      checkPollingContinues(async, lastEventId: 3);
      // Nothing more was appended.
      check(storedSnapshot()!).lastEventId.equals(2);
    }));

    test('logout while append pending', () => awaitFakeAsync((async) async {
      await prepare(async);
      final gate = Completer<void>();
      globalStore.backend.appendServerEventsGate = gate.future;

      preparePollResponse([messageEvent]);
      advancePoll(async);
      checkPollRequest(lastEventId: 2);
      updateMachine.debugAdvanceLoop();

      globalStore.clearCachedApiConnections();
      await logOutAccount(globalStore, eg.selfAccount.id);
      async.elapse(TestGlobalStore.removeAccountDuration);
      check(globalStore.perAccountSync(eg.selfAccount.id)).isNull();

      gate.complete();
      async.flushMicrotasks();
      check(updateMachine.lastEventId).equals(2);
      check(connection.takeRequests()).isEmpty();
      check(storedSnapshot()).isNull();
      check(storedEventBatches()).isEmpty();
    }));
  });

  group('UpdateMachine loads stored server data', () {
    late UpdateMachineTestGlobalStore globalStore;
    late FakeApiConnection connection;
    late PerAccountStore store;
    late UpdateMachine updateMachine;
    String? lastReportedError;
    String? lastReportedModalError;

    const queueId = 'stored-queue';
    final channel = eg.stream();

    Map<String, dynamic> rawJson(Object? object) =>
      jsonDecode(jsonEncode(object)) as Map<String, dynamic>;

    /// The JSON of an initial snapshot as stored, at last event ID 10.
    Map<String, dynamic> snapshotJson({
      List<ZulipStream>? streams,
      List<User>? realmUsers,
      int? zulipFeatureLevel,
      String? realmName,
      Uri? realmIconUrl,
    }) => rawJson(eg.initialSnapshot(queueId: queueId, lastEventId: 10,
      streams: streams, realmUsers: realmUsers,
      zulipFeatureLevel: zulipFeatureLevel,
      realmName: realmName, realmIconUrl: realmIconUrl));

    void prepare({required ExpectedLoad expectedLoad}) {
      addTearDown(testBinding.reset);
      lastReportedError = null;
      reportErrorToUserBriefly = (message, {details}) async {
        if (message == null) return;
        lastReportedError = message;
      };
      addTearDown(() => reportErrorToUserBriefly = defaultReportErrorToUserBriefly);
      lastReportedModalError = null;
      reportErrorToUserModally = (title, {message, learnMoreButtonUrl}) {
        lastReportedModalError = title;
      };
      addTearDown(() => reportErrorToUserModally = defaultReportErrorToUserModally);

      globalStore = UpdateMachineTestGlobalStore(accounts: [eg.selfAccount]);
      globalStore.expectedLoad = expectedLoad;
      globalStore.prepareRegisterQueueResponse = (connection) =>
        connection.prepare(json: rawJson(
          eg.initialSnapshot(queueId: 'fresh-queue', lastEventId: 1)));
      connection = globalStore.apiConnectionFromAccount(eg.selfAccount) as FakeApiConnection;
    }

    void seed({
      Map<String, dynamic>? snapshot,
      List<List<Event>> eventBatches = const [],
      int? lastEventId,
      String? appVersion,
      int? timestamp,
      bool eventLogTruncated = false,
    }) {
      globalStore.backend.seedServerData(eg.selfAccount.id,
        snapshotJson: snapshot ?? snapshotJson(),
        eventBatches: [for (final batch in eventBatches) batch.map(rawJson).toList()],
        lastEventId: lastEventId,
        appVersion: appVersion,
        timestamp: timestamp,
        eventLogTruncated: eventLogTruncated);
    }

    void seedRaw(List<List<Map<String, dynamic>>> eventBatches) {
      globalStore.backend.seedServerData(eg.selfAccount.id,
        snapshotJson: snapshotJson(), eventBatches: eventBatches);
    }

    Future<void> load() async {
      store = await globalStore.perAccount(eg.selfAccount.id);
      updateMachine = store.updateMachine!;
    }

    Condition<Object?> isResumedPollRequest({required int lastEventId}) {
      return (it) => it.isA<http.Request>()
        ..method.equals('GET')
        ..url.path.equals('/api/v1/events')
        ..url.queryParameters.deepEquals({
          'queue_id': queueId,
          'last_event_id': lastEventId.toString(),
          'dont_block': 'true',
        });
    }

    Condition<Object?> isEmojiDataRequest() {
      return (it) => it.isA<http.Request>()
        ..method.equals('GET')
        ..url.equals(eg.initialSnapshot().serverEmojiDataUrl);
    }

    Condition<Object?> isRegisterRequest() {
      return (it) => it.isA<http.Request>()
        ..method.equals('POST')
        ..url.path.equals('/api/v1/register');
    }

    UserSettingsUpdateEvent settingsEvent(int id) => UserSettingsUpdateEvent(id: id,
      property: UserSettingName.twentyFourHourTime, value: true);

    void checkNoErrorReported() {
      check(lastReportedError).isNull();
      check(lastReportedModalError).isNull();
    }

    test('load from stored data, replaying events; no register', () => awaitFakeAsync((async) async {
      prepare(expectedLoad: ExpectedLoad.persisted);
      seed(eventBatches: [
        [ChannelCreateEvent(id: 11, streams: [channel])],
        [settingsEvent(12)],
      ]);
      await load();
      check(store)
        ..queueId.equals(queueId)
        ..isRecoveringEventStream.isTrue()
        ..isEventStreamFailing.isFalse();
      check(store.streams[channel.streamId]).isNotNull();
      check(store.userSettings.twentyFourHourTime)
        .equals(TwentyFourHourTimeMode.twentyFourHour);
      check(updateMachine.lastEventId).equals(12);
      check(connection.takeRequests()).deepEquals([
        isResumedPollRequest(lastEventId: 12),
        isEmojiDataRequest(),
      ]);

      async.elapse(Duration.zero);
      check(store)
        ..isRecoveringEventStream.isFalse()
        ..isEventStreamFailing.isFalse();
      check(globalStore.perAccountSync(eg.selfAccount.id)).identicalTo(store);
      checkNoErrorReported();
    }));

    test('resume at stored ack point, past last stored event', () => awaitFakeAsync((async) async {
      prepare(expectedLoad: ExpectedLoad.persisted);
      seed(eventBatches: [[settingsEvent(11)]], lastEventId: 15);
      await load();
      check(updateMachine.lastEventId).equals(15);
      check(connection.takeRequests()).first
        .which(isResumedPollRequest(lastEventId: 15));
    }));

    test('recovering until first poll succeeds; then start push devices', () => awaitFakeAsync((async) async {
      prepare(expectedLoad: ExpectedLoad.persisted);
      globalStore.prepareResumedPollResponse = (connection) =>
        connection.prepare(httpException: const SocketException('failed'));
      seed();
      await load();
      async.elapse(Duration.zero);
      check(store)
        ..isRecoveringEventStream.isTrue()
        ..isEventStreamFailing.isTrue();
      check(globalStore.perAccountSync(eg.selfAccount.id)).identicalTo(store);
      check(store.pushKeys.latestPushKey).isNull();
      check(connection.takeRequests()).length.equals(2); // poll, emoji

      connection.prepare(json: GetEventsResult(
        events: [HeartbeatEvent(id: 11)], queueId: null).toJson());
      updateMachine.debugAdvanceLoop();
      async.flushTimers();
      check(connection.takeRequests()).single
        .which(isResumedPollRequest(lastEventId: 10));
      check(updateMachine.lastEventId).equals(11);
      check(store)
        ..isRecoveringEventStream.isFalse()
        ..isEventStreamFailing.isFalse();
      check(store.pushKeys.latestPushKey).isNotNull();
      checkNoErrorReported();
    }));

    test('handle and store events from resumed queue', () => awaitFakeAsync((async) async {
      prepare(expectedLoad: ExpectedLoad.persisted);
      globalStore.prepareResumedPollResponse = (connection) =>
        connection.prepare(json: {
          'events': [rawJson(settingsEvent(11))], 'queue_id': queueId});
      seed();
      await load();
      async.elapse(Duration.zero);
      check(store.userSettings.twentyFourHourTime)
        .equals(TwentyFourHourTimeMode.twentyFourHour);
      check(updateMachine.lastEventId).equals(11);
      check(globalStore.backend.serverSnapshotOf(eg.selfAccount.id)!)
        .lastEventId.equals(11);
      check(globalStore.backend.serverEventBatchesOf(eg.selfAccount.id))
        .single.lastEventId.equals(11);
    }));

    /// Check that when the first poll goes as prepared by [preparePoll],
    /// the store gets quietly replaced by one from a fresh register,
    /// and the stored data along with it.
    void checkReplacedAfterPoll(void Function(FakeApiConnection) preparePoll) {
      awaitFakeAsync((async) async {
        prepare(expectedLoad: ExpectedLoad.persisted);
        globalStore.prepareResumedPollResponse = preparePoll;
        seed(eventBatches: [[settingsEvent(11)]]);
        await load();
        check(connection.takeRequests()).first
          .which(isResumedPollRequest(lastEventId: 11));

        async.elapse(Duration.zero);
        final newStore = globalStore.perAccountSync(eg.selfAccount.id)!;
        check(newStore).not((it) => it.identicalTo(store));
        check(newStore).queueId.equals('fresh-queue');
        check(newStore.connection as FakeApiConnection).isOpen.isTrue();
        check(globalStore.backend.serverSnapshotOf(eg.selfAccount.id)!)
          .queueId.equals('fresh-queue');
        check(globalStore.backend.serverEventBatchesOf(eg.selfAccount.id)).isEmpty();
        checkNoErrorReported();
      });
    }

    test('expired queue: replace quietly', () {
      checkReplacedAfterPoll((connection) => connection.prepare(
        apiException: eg.apiExceptionBadEventQueueId(queueId: queueId)));
    });

    test('expired queue: reload failure marks isEventStreamFailing until replaced', () => awaitFakeAsync((async) async {
      BackoffMachine.debugDuration = const Duration(seconds: 10);
      addTearDown(() => BackoffMachine.debugDuration = null);
      prepare(expectedLoad: ExpectedLoad.persisted);
      globalStore.prepareResumedPollResponse = (connection) => connection.prepare(
        apiException: eg.apiExceptionBadEventQueueId(queueId: queueId));
      globalStore.prepareRegisterQueueResponse = (reloadConnection) {
        reloadConnection
          ..prepare(
            delay: const Duration(seconds: 1),
            httpException: const SocketException('failed'),
          )
          ..prepare(json: rawJson(
            eg.initialSnapshot(queueId: 'fresh-queue', lastEventId: 1)));
      };
      seed(eventBatches: [[settingsEvent(11)]]);
      await load();
      check(connection.takeRequests()).first
        .which(isResumedPollRequest(lastEventId: 11));

      async.elapse(Duration.zero);
      check(globalStore.perAccountSync(eg.selfAccount.id)).identicalTo(store);
      check(store)
        ..isRecoveringEventStream.isTrue()
        ..isEventStreamFailing.isFalse();

      async.elapse(const Duration(seconds: 1));
      check(store)
        ..isRecoveringEventStream.isTrue()
        ..isEventStreamFailing.isTrue();

      async.elapse(const Duration(seconds: 10));
      final newStore = globalStore.perAccountSync(eg.selfAccount.id)!;
      check(newStore).not((it) => it.identicalTo(store));
      check(newStore)
        ..isRecoveringEventStream.isFalse()
        ..isEventStreamFailing.isFalse();
    }));

    test('resume rejected with BAD_REQUEST: replace quietly', () {
      checkReplacedAfterPoll((connection) => connection.prepare(
        httpStatus: 400, json: {'result': 'error', 'code': 'BAD_REQUEST',
          'msg': 'An event newer than 11 has already been pruned!'}));
    });

    Map<String, dynamic> restartEvent(int id, {
      required String? zulipVersion,
      required int? zulipFeatureLevel,
    }) => {
      'id': id, 'type': 'restart', 'server_generation': 1234,
      'zulip_version': ?zulipVersion,
      'zulip_merge_base': ?zulipVersion,
      'zulip_feature_level': ?zulipFeatureLevel,
    };

    void prepareCatchUpEvents(FakeApiConnection connection,
        List<Map<String, dynamic>> rawEvents) {
      connection.prepare(json: {'events': rawEvents, 'queue_id': queueId});
    }

    test('realm event on resumed queue: replace quietly', () {
      checkReplacedAfterPoll((connection) => prepareCatchUpEvents(connection, [
        rawJson(settingsEvent(12)),
        {'id': 13, 'type': 'realm', 'op': 'update',
          'property': 'name', 'value': 'New name'},
      ]));
    });

    test('restart event with new server version on resumed queue: replace quietly', () {
      checkReplacedAfterPoll((connection) => prepareCatchUpEvents(connection, [
        restartEvent(12, zulipVersion: eg.recentZulipVersion,
          zulipFeatureLevel: eg.recentZulipFeatureLevel + 1),
      ]));
    });

    test('restart event without server version on resumed queue: replace quietly', () {
      checkReplacedAfterPoll((connection) => prepareCatchUpEvents(connection, [
        restartEvent(12, zulipVersion: null, zulipFeatureLevel: null),
      ]));
    });

    test('replace after storing the events that call for it', () => awaitFakeAsync((async) async {
      prepare(expectedLoad: ExpectedLoad.persisted);
      final realmEvent = {'id': 11, 'type': 'realm', 'op': 'update',
        'property': 'name', 'value': 'New name'};
      globalStore.prepareResumedPollResponse = (connection) =>
        prepareCatchUpEvents(connection, [realmEvent]);
      globalStore.prepareRegisterQueueResponse = (connection) =>
        connection.prepare(delay: const Duration(seconds: 1), json: rawJson(
          eg.initialSnapshot(queueId: 'fresh-queue', lastEventId: 1)));
      seed();
      await load();
      async.elapse(Duration.zero);
      check(updateMachine.lastEventId).equals(11);
      check(globalStore.backend.serverSnapshotOf(eg.selfAccount.id)!)
        ..queueId.equals(queueId)
        ..lastEventId.equals(11);
      check(globalStore.backend.serverEventBatchesOf(eg.selfAccount.id))
        .single.lastEventId.equals(11);
      check(store.pushKeys.latestPushKey).isNull();
      final newConnection =
        globalStore.apiConnectionFromAccount(eg.selfAccount) as FakeApiConnection;
      check(newConnection.takeRequests()).single.which(isRegisterRequest());

      async.elapse(const Duration(seconds: 1));
      check(globalStore.perAccountSync(eg.selfAccount.id)).isNotNull()
        .queueId.equals('fresh-queue');
      checkNoErrorReported();
    }));

    test('restart event with same server version on resumed queue: keep store', () => awaitFakeAsync((async) async {
      prepare(expectedLoad: ExpectedLoad.persisted);
      globalStore.prepareResumedPollResponse = (connection) =>
        prepareCatchUpEvents(connection, [
          restartEvent(11, zulipVersion: eg.recentZulipVersion,
            zulipFeatureLevel: eg.recentZulipFeatureLevel),
        ]);
      seed();
      await load();
      async.elapse(Duration.zero);
      check(updateMachine.lastEventId).equals(11);
      check(globalStore.perAccountSync(eg.selfAccount.id)).identicalTo(store);
      check(store.pushKeys.latestPushKey).isNotNull();
      check(connection.takeRequests().whereType<http.Request>()
        .where((request) => request.url.path == '/api/v1/register')).isEmpty();
      checkNoErrorReported();
    }));

    test('skip typing events from resumed queue\'s catch-up', () => awaitFakeAsync((async) async {
      prepare(expectedLoad: ExpectedLoad.persisted);
      final narrow = DmNarrow.withUser(eg.otherUser.userId,
        selfUserId: eg.selfUser.userId);
      Map<String, dynamic> typingStartEvent(int id) => {
        'id': id, 'type': 'typing', 'op': 'start', 'message_type': 'direct',
        'sender': {'user_id': eg.otherUser.userId, 'email': eg.otherUser.email},
        'recipients': [eg.selfUser, eg.otherUser].map((user) =>
          {'user_id': user.userId, 'email': user.email}).toList()};
      globalStore.prepareResumedPollResponse = (connection) =>
        prepareCatchUpEvents(connection, [
          typingStartEvent(11),
          rawJson(settingsEvent(12)),
        ]);
      seed();
      await load();
      async.elapse(Duration.zero);
      check(store.typingStatus.typistIdsInNarrow(narrow)).isEmpty();
      check(store.userSettings.twentyFourHourTime)
        .equals(TwentyFourHourTimeMode.twentyFourHour);
      check(updateMachine.lastEventId).equals(12);
      check(globalStore.backend.serverSnapshotOf(eg.selfAccount.id)!)
        .lastEventId.equals(12);

      // Later typing events are current, and get handled.
      prepareCatchUpEvents(connection, [typingStartEvent(13)]);
      updateMachine.debugAdvanceLoop();
      async.elapse(Duration.zero);
      check(store.typingStatus.typistIdsInNarrow(narrow))
        .single.equals(eg.otherUser.userId);
    }));

    test('auth failure on resumed queue: reload quietly, then log out', () => awaitFakeAsync((async) async {
      prepare(expectedLoad: ExpectedLoad.persisted);
      globalStore.prepareResumedPollResponse = (connection) =>
        connection.prepare(apiException: eg.apiExceptionUnauthorized());
      globalStore.prepareRegisterQueueResponse = (connection) =>
        connection.prepare(apiException: eg.apiExceptionUnauthorized());
      seed();
      await load();
      async.elapse(Duration.zero);
      // The reload's register request failed too, and that led to this.
      check(lastReportedModalError).equals('Could not connect');
      check(lastReportedError).isNull();
      check(globalStore.takeDoRemoveAccountCalls()).single.equals(eg.selfAccount.id);

      async.elapse(TestGlobalStore.removeAccountDuration);
      check(globalStore.perAccountSync(eg.selfAccount.id)).isNull();
      check(lastReportedError).isNull();
    }));

    test('BAD_REQUEST after a first successful poll is unexpected', () => awaitFakeAsync((async) async {
      prepare(expectedLoad: ExpectedLoad.persisted);
      seed();
      await load();
      async.elapse(Duration.zero);
      check(store)
        ..isRecoveringEventStream.isFalse()
        ..isEventStreamFailing.isFalse();

      connection.prepare(httpStatus: 400, json: {
        'result': 'error', 'code': 'BAD_REQUEST', 'msg': 'Bad request'});
      updateMachine.debugAdvanceLoop();
      async.elapse(Duration.zero);
      check(lastReportedError).isNotNull();
    }));

    /// Check that the stored data, as prepared by [seedData], gets discarded,
    /// and the store loaded from the server instead,
    /// all without bothering the user.
    void checkDiscarded(FutureOr<void> Function() seedData) {
      awaitFakeAsync((async) async {
        prepare(expectedLoad: ExpectedLoad.network);
        globalStore.prepareRegisterQueueResponse = (connection) =>
          connection.prepare(delay: const Duration(seconds: 1), json: rawJson(
            eg.initialSnapshot(queueId: 'fresh-queue', lastEventId: 1)));
        await seedData();
        final future = globalStore.perAccount(eg.selfAccount.id);
        async.elapse(Duration.zero);
        check(globalStore.backend.serverSnapshotOf(eg.selfAccount.id)).isNull();
        final networkConnection =
          globalStore.apiConnectionFromAccount(eg.selfAccount) as FakeApiConnection;
        check(networkConnection).isOpen.isTrue();
        check(networkConnection.takeRequests()).single.which(isRegisterRequest());

        async.elapse(const Duration(seconds: 1));
        store = await future;
        check(store).queueId.equals('fresh-queue');
        check(store.connection).identicalTo(networkConnection);
        checkNoErrorReported();
      });
    }

    test('discard data stored by other app version', () {
      checkDiscarded(() => seed(appVersion: '0.9.0+1'));
    });

    test('discard undecodable data', () {
      checkDiscarded(() async {
        await globalStore.backend.doStoreServerSnapshot(
          eg.serverSnapshot(account: eg.selfAccount),
          data: utf8.encode('{"queue_id":'));
      });
    });

    test('discard snapshot that fails to parse', () {
      checkDiscarded(() => seed(snapshot: snapshotJson()..['realm_emoji'] = 123));
    });

    test('discard snapshot without queue ID', () {
      checkDiscarded(() => globalStore.backend.seedServerData(eg.selfAccount.id,
        snapshotJson: snapshotJson()..['queue_id'] = null, queueId: queueId));
    });

    test('discard snapshot without self-user, without modal', () {
      checkDiscarded(() => seed(snapshot: snapshotJson(realmUsers: [eg.otherUser])));
    });

    test('discard snapshot with server version unlike account', () {
      checkDiscarded(() => seed(snapshot: snapshotJson(
        zulipFeatureLevel: eg.recentZulipFeatureLevel - 1)));
    });

    test('discard data with event that fails to parse', () {
      checkDiscarded(() => seedRaw([
        [{'id': 11, 'type': 'stream', 'op': 'create', 'streams': 123}],
      ]));
    });

    test('discard data with event that fails to replay', () {
      // The channel already exists, so handling the event throws (in debug).
      checkDiscarded(() => seed(snapshot: snapshotJson(streams: [channel]),
        eventBatches: [[ChannelCreateEvent(id: 11, streams: [channel])]]));
    });

    test('discard data on error reading it', () {
      checkDiscarded(() {
        seed();
        globalStore.backend.loadServerDataError = Exception('disk I/O error');
      });
    });

    test('discard data, failing to clear it; load from server', () => awaitFakeAsync((async) async {
      prepare(expectedLoad: ExpectedLoad.network);
      seed(appVersion: '0.9.0+1');
      globalStore.backend.clearServerDataError = Exception('disk I/O error');
      await load();
      check(store).queueId.equals('fresh-queue');
      checkNoErrorReported();
    }));

    test('tolerate realm name and icon unlike account; keep account\'s', () => awaitFakeAsync((async) async {
      prepare(expectedLoad: ExpectedLoad.persisted);
      seed(snapshot: snapshotJson(realmName: 'Old name',
        realmIconUrl: Uri.parse('/old-icon.png')));
      await load();
      check(store).queueId.equals(queueId);
      check(globalStore.getAccount(eg.selfAccount.id)).isNotNull()
        ..realmName.equals(eg.selfAccount.realmName)
        ..realmIcon.equals(eg.selfAccount.realmIcon);
    }));

    group('presence', () {
      Future<void> prepareWithPresence(WidgetTester tester, {
        required ExpectedLoad expectedLoad,
      }) async {
        Presence.debugEnable = true;
        addTearDown(() => Presence.debugEnable = false);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        prepare(expectedLoad: expectedLoad);
      }

      /// Dispose the store, and let pending timers finish.
      Future<void> finish(WidgetTester tester) async {
        globalStore.perAccountSync(eg.selfAccount.id)!.dispose();
        await tester.pump(const Duration(minutes: 5));
      }

      testWidgets('ping right away', (tester) async {
        await prepareWithPresence(tester, expectedLoad: ExpectedLoad.persisted);
        seed();
        await load();
        await tester.pump();
        check(connection.takeRequests()).any((it) => it.isA<http.Request>()
          ..url.path.equals('/api/v1/users/me/presence')
          ..bodyFields['ping_only'].equals('false'));
        await finish(tester);
      });

      testWidgets('no ping when replacing right away', (tester) async {
        await prepareWithPresence(tester,
          expectedLoad: ExpectedLoad.persistedReplaced);
        seed(timestamp: testBinding.utcNow()
          .subtract(const Duration(hours: 25)).millisecondsSinceEpoch ~/ 1000);
        await load();
        await tester.pump();
        check(connection.takeRequests()).isEmpty();
        await finish(tester);
      });
    });

    final now = DateTime.utc(2026, 11, 12, 10, 30);

    test('outbox local IDs start from current time', () => awaitFakeAsync(initialTime: now, (async) async {
      prepare(expectedLoad: ExpectedLoad.persisted);
      seed();
      await load();
      async.elapse(Duration.zero);

      connection.prepare(json: SendMessageResult(id: 1).toJson());
      await store.sendMessage(
        destination: DmDestination(userIds: [eg.selfUser.userId]),
        content: 'hello');
      check(store.outboxMessages.keys).single
        .equals(now.millisecondsSinceEpoch);
    }));

    test('reload never loads stored data', () => awaitFakeAsync((async) async {
      prepare(expectedLoad: ExpectedLoad.persisted);
      seed();
      await load();
      async.elapse(Duration.zero);
      check(globalStore.backend.serverSnapshotOf(eg.selfAccount.id)).isNotNull();

      // Make the event queue go bad some other way than expiring.
      updateMachine.debugPrepareLoopError(eg.nullCheckError());
      updateMachine.debugAdvanceLoop();
      async.flushTimers();
      final newStore = globalStore.perAccountSync(eg.selfAccount.id)!;
      check(newStore).queueId.equals('fresh-queue');
      check((newStore.connection as FakeApiConnection).takeRequests())
        .first.which(isRegisterRequest());
    }));

    test('logout while reading stored data', () => awaitFakeAsync((async) async {
      prepare(expectedLoad: ExpectedLoad.persisted);
      seed();
      final gate = Completer<void>();
      globalStore.backend.loadServerDataGate = gate.future;
      final future = globalStore.perAccount(eg.selfAccount.id);
      async.flushMicrotasks();

      globalStore.clearCachedApiConnections();
      await logOutAccount(globalStore, eg.selfAccount.id);
      async.elapse(TestGlobalStore.removeAccountDuration);
      gate.complete();
      await check(future).throws<AccountNotFoundException>();
      check(connection.takeRequests()).isEmpty();
    }));

    test('logout while opening the message database on cached startup', () => awaitFakeAsync((async) async {
      prepare(expectedLoad: ExpectedLoad.persisted);
      await globalStore.settings.setBool(BoolGlobalSetting.messageDatabase, true);
      seed();
      final gate = Completer<void>();
      globalStore.backend.messageDbOpenGate = gate.future;
      final loading = globalStore.perAccount(eg.selfAccount.id);
      async.flushMicrotasks();

      globalStore.clearCachedApiConnections();
      await logOutAccount(globalStore, eg.selfAccount.id);
      async.elapse(TestGlobalStore.removeAccountDuration);
      gate.complete();
      await check(loading).throws<AccountNotFoundException>();
      check(connection.takeRequests()).isEmpty();
      await globalStore.backend.messageDbWriterForAccount(eg.selfAccount.id).drainForTesting();
      await globalStore.backend.closeMessageDb();
    }));

    test('logout while replaying stored events', () => awaitFakeAsync((async) async {
      prepare(expectedLoad: ExpectedLoad.persisted);
      seed(eventBatches: [[ChannelCreateEvent(id: 11, streams: [channel])]]);
      // Finish reading just before the logout finishes, so that it
      // finishes while replaying.  (Timers due at the same time
      // fire in the order they were created.)
      globalStore.backend.loadServerDataGate =
        Future<void>.delayed(TestGlobalStore.removeAccountDuration);
      final future = globalStore.perAccount(eg.selfAccount.id);
      async.flushMicrotasks();

      globalStore.clearCachedApiConnections();
      unawaited(logOutAccount(globalStore, eg.selfAccount.id));
      Object? error;
      unawaited(future.then((_) {}, onError: (Object e) { error = e; }));
      async.elapse(TestGlobalStore.removeAccountDuration);
      check(error).isA<AccountNotFoundException>();
      check(connection.takeRequests()).isEmpty();
    }));

    test('stored events over size limit but not bigger than snapshot: resume', () => awaitFakeAsync((async) async {
      UpdateMachine.debugMaxStoredEventBatchesSize = 10;
      addTearDown(() => UpdateMachine.debugMaxStoredEventBatchesSize = null);
      prepare(expectedLoad: ExpectedLoad.persisted);
      seed(eventBatches: [[ChannelCreateEvent(id: 11, streams: [channel])]]);
      await load();
      check(store.streams[channel.streamId]).isNotNull();
      check(connection.takeRequests()).first
        .which(isResumedPollRequest(lastEventId: 11));
      async.elapse(Duration.zero);
      check(globalStore.perAccountSync(eg.selfAccount.id)).identicalTo(store);
      checkNoErrorReported();
    }));

    group('replace immediately', () {
      /// Check that a store gets loaded from the stored data
      /// as prepared by [seedData], and then is replaced right away
      /// by one from a fresh register,
      /// without polling the stored event queue.
      ///
      /// The [expectReplayed] says whether the store should reflect
      /// the stored events.
      void checkReplacedImmediately(void Function() seedData, {
        required bool expectReplayed,
      }) {
        awaitFakeAsync((async) async {
          prepare(expectedLoad: ExpectedLoad.persistedReplaced);
          globalStore.prepareRegisterQueueResponse = (connection) =>
            connection.prepare(delay: const Duration(seconds: 1), json: rawJson(
              eg.initialSnapshot(queueId: 'fresh-queue', lastEventId: 1)));
          seedData();
          await load();
          check(store)
            ..queueId.equals(queueId)
            ..isRecoveringEventStream.isTrue();
          expectReplayed
            ? check(store.streams[channel.streamId]).isNotNull()
            : check(store.streams[channel.streamId]).isNull();
          check(connection.takeRequests()).isEmpty();

          async.elapse(Duration.zero);
          check(connection.takeRequests()).isEmpty();
          final newConnection =
            globalStore.apiConnectionFromAccount(eg.selfAccount) as FakeApiConnection;
          check(newConnection.takeRequests()).single.which(isRegisterRequest());
          check(globalStore.perAccountSync(eg.selfAccount.id)).identicalTo(store);
          check(store.pushKeys.latestPushKey).isNull();

          async.elapse(const Duration(seconds: 1));
          check(globalStore.perAccountSync(eg.selfAccount.id)).isNotNull()
            .queueId.equals('fresh-queue');
          checkNoErrorReported();
        });
      }

      final channelCreateEvent = ChannelCreateEvent(id: 11, streams: [channel]);

      test('too many stored events', () {
        UpdateMachine.debugMaxStoredEventCount = 1;
        addTearDown(() => UpdateMachine.debugMaxStoredEventCount = null);
        checkReplacedImmediately(expectReplayed: false, () =>
          seed(eventBatches: [[channelCreateEvent], [settingsEvent(12)]]));
      });

      test('stored events too big', () {
        UpdateMachine.debugMaxStoredEventBatchesSize = 100;
        addTearDown(() => UpdateMachine.debugMaxStoredEventBatchesSize = null);
        final snapshotSize = utf8.encode(jsonEncode(snapshotJson())).length;
        checkReplacedImmediately(expectReplayed: false, () =>
          seed(eventBatches: [
            [channelCreateEvent],
            // Bigger than both the limit and the snapshot.
            [AlertWordsEvent(id: 12, alertWords: ['x' * snapshotSize])],
          ]));
      });

      test('stored event log truncated', () {
        // A truncated log has no batches; but if it did, they'd be skipped.
        checkReplacedImmediately(expectReplayed: false, () =>
          seed(eventBatches: [[channelCreateEvent]], lastEventId: 20,
            eventLogTruncated: true));
      });

      test('stored snapshot too old', () {
        checkReplacedImmediately(expectReplayed: true, () {
          final now = testBinding.utcNow();
          seed(eventBatches: [[channelCreateEvent]],
            timestamp: now.subtract(const Duration(hours: 25))
              .millisecondsSinceEpoch ~/ 1000);
        });
      });

      test('realm event in stored events', () {
        checkReplacedImmediately(expectReplayed: true, () => seedRaw([
          [rawJson(channelCreateEvent)],
          [{'id': 12, 'type': 'realm', 'op': 'update',
            'property': 'name', 'value': 'New name'}],
        ]));
      });

      test('restart event with new server version in stored events', () {
        checkReplacedImmediately(expectReplayed: true, () => seedRaw([
          [rawJson(channelCreateEvent)],
          [restartEvent(12, zulipVersion: eg.recentZulipVersion,
            zulipFeatureLevel: eg.recentZulipFeatureLevel + 1)],
        ]));
      });

      test('restart event without server version in stored events', () {
        checkReplacedImmediately(expectReplayed: true, () => seedRaw([
          [rawJson(channelCreateEvent)],
          [restartEvent(12, zulipVersion: null, zulipFeatureLevel: null)],
        ]));
      });
    });

    test('restart event with same server version in stored events: resume', () => awaitFakeAsync((async) async {
      prepare(expectedLoad: ExpectedLoad.persisted);
      seedRaw([
        [restartEvent(11, zulipVersion: eg.recentZulipVersion,
          zulipFeatureLevel: eg.recentZulipFeatureLevel)],
      ]);
      await load();
      check(connection.takeRequests()).first
        .which(isResumedPollRequest(lastEventId: 11));
      async.elapse(Duration.zero);
      check(globalStore.perAccountSync(eg.selfAccount.id)).identicalTo(store);
      checkNoErrorReported();
    }));

    group('bound stored event log, continuing from stored data', () {
      test('by length', () => awaitFakeAsync((async) async {
        UpdateMachine.debugMaxStoredEventCount = 3;
        addTearDown(() => UpdateMachine.debugMaxStoredEventCount = null);
        prepare(expectedLoad: ExpectedLoad.persisted);
        globalStore.prepareResumedPollResponse = (connection) =>
          prepareCatchUpEvents(connection, [rawJson(settingsEvent(13))]);
        seed(eventBatches: [[settingsEvent(11)], [settingsEvent(12)]]);
        await load();
        async.elapse(Duration.zero);
        final backend = globalStore.backend;
        check(backend.serverEventBatchesOf(eg.selfAccount.id)).length.equals(3);
        check(backend.serverSnapshotOf(eg.selfAccount.id)!)
          .eventLogTruncated.isFalse();

        connection.prepare(json: {
          'events': [rawJson(settingsEvent(14))], 'queue_id': queueId});
        updateMachine.debugAdvanceLoop();
        async.elapse(Duration.zero);
        check(backend.serverEventBatchesOf(eg.selfAccount.id)).isEmpty();
        check(backend.serverSnapshotOf(eg.selfAccount.id)!)
          ..lastEventId.equals(14)
          ..eventLogTruncated.isTrue();
      }));

      test('by size', () => awaitFakeAsync((async) async {
        final snapshotSize = utf8.encode(jsonEncode(snapshotJson())).length;
        UpdateMachine.debugMaxStoredEventBatchesSize = 2 * snapshotSize;
        addTearDown(() => UpdateMachine.debugMaxStoredEventBatchesSize = null);
        // Each of these is a bit bigger than the snapshot.
        AlertWordsEvent bigEvent(int id) =>
          AlertWordsEvent(id: id, alertWords: ['x' * snapshotSize]);
        prepare(expectedLoad: ExpectedLoad.persisted);
        globalStore.prepareResumedPollResponse = (connection) =>
          prepareCatchUpEvents(connection, [rawJson(bigEvent(12))]);
        seed(eventBatches: [[bigEvent(11)]]);
        await load();
        check(updateMachine.lastEventId).equals(11);
        async.elapse(Duration.zero);
        final backend = globalStore.backend;
        check(backend.serverEventBatchesOf(eg.selfAccount.id)).isEmpty();
        check(backend.serverSnapshotOf(eg.selfAccount.id)!)
          ..lastEventId.equals(12)
          ..eventLogTruncated.isTrue();
      }));

      test('by size, but not while smaller than snapshot', () => awaitFakeAsync((async) async {
        UpdateMachine.debugMaxStoredEventBatchesSize = 10;
        addTearDown(() => UpdateMachine.debugMaxStoredEventBatchesSize = null);
        prepare(expectedLoad: ExpectedLoad.persisted);
        globalStore.prepareResumedPollResponse = (connection) =>
          prepareCatchUpEvents(connection, [rawJson(settingsEvent(12))]);
        seed(eventBatches: [[settingsEvent(11)]]);
        await load();
        async.elapse(Duration.zero);
        check(globalStore.backend.serverEventBatchesOf(eg.selfAccount.id))
          .length.equals(2);
        check(globalStore.backend.serverSnapshotOf(eg.selfAccount.id)!)
          .eventLogTruncated.isFalse();
      }));
    });

    test('round trip: load from network, then from stored data', () => awaitFakeAsync((async) async {
      prepare(expectedLoad: ExpectedLoad.network);
      globalStore.prepareRegisterQueueResponse = (connection) =>
        connection.prepare(json: rawJson(eg.initialSnapshot(
          queueId: 'queue1', lastEventId: 1,
          realmUsers: [eg.selfUser, eg.otherUser])));
      await load();
      async.elapse(Duration.zero); // first poll gets a heartbeat
      final message = eg.dmMessage(id: 1001, from: eg.otherUser, to: [eg.selfUser]);
      connection.prepare(json: GetEventsResult(events: [
        ChannelCreateEvent(id: 3, streams: [channel]),
        MessageEvent(id: 4, message: message, localMessageId: null),
        settingsEvent(5),
      ], queueId: null).toJson());
      updateMachine.debugAdvanceLoop();
      async.elapse(Duration.zero);
      check(updateMachine.lastEventId).equals(5);
      final storeA = store;

      // Restart the app.
      globalStore = UpdateMachineTestGlobalStore(accounts: [eg.selfAccount],
        backend: globalStore.backend);
      globalStore.expectedLoad = ExpectedLoad.persisted;
      connection = globalStore.apiConnectionFromAccount(eg.selfAccount) as FakeApiConnection;
      await load();
      check(store).queueId.equals('queue1');
      check(updateMachine.lastEventId).equals(5);
      check(connection.takeRequests()).first.isA<http.Request>()
        .url.queryParameters.deepEquals({
          'queue_id': 'queue1', 'last_event_id': '5', 'dont_block': 'true'});
      check(store.streams.keys).deepEquals(storeA.streams.keys);
      check(store.messages.keys).deepEquals(storeA.messages.keys);
      check(store.unreads.dms).deepEquals(storeA.unreads.dms);
      check(store.recentDmConversationsView.sorted)
        .deepEquals(storeA.recentDmConversationsView.sorted);
      check(store.userSettings.twentyFourHourTime)
        .equals(storeA.userSettings.twentyFourHourTime);
    }));
  });

  group('ZulipVersionData', () {
    group('fromMalformedServerResponseException', () {
      test('replace missing feature level with 0', () async {
        final connection = testBinding.globalStore.apiConnectionFromAccount(eg.selfAccount) as FakeApiConnection;

        final json = eg.initialSnapshot().toJson()
          ..['zulip_version'] = '2.0.0'
          ..remove('zulip_feature_level') // malformed in current schema
          ..remove('zulip_merge_base');

        Object? error;
        connection.prepare(json: json);
        try {
          await registerQueue(connection);
        } catch (e) {
          error = e;
        }

        check(error).isNotNull().isA<MalformedServerResponseException>();
        final zulipVersionData = ZulipVersionData.fromMalformedServerResponseException(
          error as MalformedServerResponseException);
        check(zulipVersionData).isNotNull()
          ..zulipVersion.equals('2.0.0')
          ..zulipMergeBase.isNull()
          ..zulipFeatureLevel.equals(0);
      });
    });
  });
}

class LoadingTestGlobalStore extends TestGlobalStore {
  LoadingTestGlobalStore({required super.accounts});

  Map<int, List<Completer<PerAccountStore>>> completers = {};

  @override
  Future<PerAccountStore> doLoadPerAccount(int accountId, {
    required bool allowPersisted,
  }) {
    final completer = Completer<PerAccountStore>();
    (completers[accountId] ??= []).add(completer);
    return completer.future;
  }
}

void testAndroidIos(String description, FutureOr<void> Function() body) {
  test('$description (Android)', body);
  test('$description (iOS)', () async {
    final origTargetPlatform = debugDefaultTargetPlatformOverride;
    addTearDown(() => debugDefaultTargetPlatformOverride = origTargetPlatform);
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await body();
  });
}
