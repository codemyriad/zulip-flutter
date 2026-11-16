import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:path_provider_foundation/path_provider_foundation.dart';

import '../api/core.dart';
import '../api/exception.dart';
import '../api/model/events.dart';
import '../api/model/initial_snapshot.dart';
import '../api/model/model.dart';
import '../api/route/channels.dart';
import '../api/route/events.dart';
import '../api/backoff.dart';
import '../api/route/realm.dart';
import '../host/ios_native.g.dart';
import '../log.dart';
import '../notifications/android_display.dart';
import '../notifications/ios_service.dart';
import 'actions.dart';
import 'autocomplete.dart';
import 'avatar_url.dart';
import 'binding.dart';
import 'connectivity.dart';
import 'database.dart';
import 'emoji.dart';
import 'localizations.dart';
import 'message_coverage.dart';
import 'message_database.dart';
import 'message_db_writer.dart';
import 'race_buffer.dart';
import '../api/route/messages.dart';
import 'message.dart';
import 'message_list.dart';
import 'narrow.dart';
import 'presence.dart';
import 'push_device.dart';
import 'push_key.dart';
import 'realm.dart';
import 'recent_dm_conversations.dart';
import 'recent_senders.dart';
import 'server_support.dart';
import 'channel.dart';
import 'saved_snippet.dart';
import 'settings.dart';
import 'stored_message_codec.dart';
import 'topics.dart';
import 'typing_status.dart';
import 'unreads.dart';
import 'user.dart';
import 'user_group.dart';

export 'package:drift/drift.dart' show Value;
export 'database.dart' show Account, AccountsCompanion, AccountAlreadyExistsException, PushKey;

/// An underlying data store that can support a [GlobalStore],
/// possibly storing the data to persist between runs of the app.
///
/// In the real app, the implementation used is [LiveGlobalStoreBackend],
/// which stores data persistently in a database on the user's device.
/// This interface enables tests to use a different implementation.
abstract class GlobalStoreBackend {
  /// Update the global settings in the underlying data store.
  ///
  /// This should only be called from [GlobalSettingsStore].
  Future<void> doUpdateGlobalSettings(GlobalSettingsCompanion data);

  /// Set or unset the given bool-valued setting in the underlying data store.
  ///
  /// This should only be called from [GlobalSettingsStore].
  Future<void> doSetBoolGlobalSetting(BoolGlobalSetting setting, bool? value);

  /// Set or unset the given int-valued setting in the underlying data store.
  ///
  /// This should only be called from [GlobalSettingsStore].
  Future<void> doSetIntGlobalSetting(IntGlobalSetting setting, int? value);

  // TODO move here the similar methods for accounts;
  //   perhaps the rest of the GlobalStore abstract methods, too.

  /// Add a push key to the underlying data store.
  ///
  /// This should only be called from [GlobalPushKeyStore].
  Future<PushKey> doInsertPushKey(PushKeysCompanion data);

  /// Update a push key in the underlying data store.
  ///
  /// This should only be called from [GlobalPushKeyStore].
  Future<void> doUpdatePushKey(int pushKeyId, PushKeysCompanion data);

  /// Remove a push key from the underlying data store.
  ///
  /// This should only be called from [GlobalPushKeyStore].
  Future<void> doRemovePushKey(int pushKeyId);

  /// Store a fresh initial snapshot as the account's [ServerSnapshot],
  /// with [data], replacing any previous server data for the account.
  ///
  /// Returns false, storing nothing, if the account doesn't exist.
  ///
  /// See [AppDatabase.storeServerSnapshot].
  Future<bool> doStoreServerSnapshot(ServerSnapshot snapshot, {
    required Uint8List data,
  });

  /// Record a batch of events received on the account's stored event queue.
  ///
  /// Returns false, storing nothing, if the account has no [ServerSnapshot]
  /// with the given [queueId].
  ///
  /// See [AppDatabase.appendServerEvents].
  Future<bool> doAppendServerEvents(int accountId, {
    required String queueId,
    required int lastEventId,
    required Uint8List? data,
  });

  /// Record that events received on the account's stored event queue
  /// are being left out of the stored event log,
  /// deleting the stored events.
  ///
  /// Returns false, storing nothing, if the account has no [ServerSnapshot]
  /// with the given [queueId].
  ///
  /// See [AppDatabase.truncateServerEventLog].
  Future<bool> doTruncateServerEventLog(int accountId, {
    required String queueId,
    required int lastEventId,
  });

  /// Get the metadata of the account's stored server data,
  /// without reading the data itself,
  /// or null if there is none.
  ///
  /// See [MessageDatabase.loadServerSnapshotInfo].
  Future<ServerSnapshotInfo?> doLoadServerSnapshotInfo(int accountId);

  /// Get the account's stored server data, or null if there is none.
  ///
  /// See [MessageDatabase.loadServerData].
  Future<ServerData?> doLoadServerData(int accountId, {
    bool includeEventBatches = true,
  });

  /// Delete the account's stored server data, if any.
  ///
  /// See [MessageDatabase.clearServerData].
  Future<void> doClearServerData(int accountId);

  /// Delete all cached message data across all accounts, leaving server
  /// snapshots intact.
  Future<void> doWipeAllMessageCache();

  /// Whether an underlying [MessageDatabase] already exists and may contain
  /// persisted pending outbound actions even when message caching is disabled.
  Future<bool> hasExistingMessageDatabase();

  /// The per-account serialized writer for [MessageDatabase].
  MessageDbWriter messageDbWriterForAccount(int accountId);

  /// Commit server event-log changes (`truncate` or `append`) inside an
  /// already-open [MessageDatabase] write transaction.
  ///
  /// Returns false if no matching [ServerSnapshot] exists for [queueId] on
  /// [accountId].
  Future<bool> commitServerEventsInMessageDbTxn(
    MessageDatabase db,
    int accountId, {
    required String queueId,
    required int lastEventId,
    required Uint8List? data,
    required bool truncate,
  });
}

/// Store for all the user's data.
///
/// From UI code, use [GlobalStoreWidget.of] to get hold of an appropriate
/// instance of this class.
///
/// This object carries data that is independent of the account, like some
/// settings. It also includes a small amount of data for each account: enough
/// to authenticate as the active account, if there is one.
///
/// Besides data, this object owns machinery that serves the stores
/// app-wide, like [connectivityMonitor] --
/// much as a [PerAccountStore] owns [PerAccountStore.connection]
/// and [PerAccountStore.updateMachine].
///
/// For other data associated with a particular account, a [GlobalStore]
/// provides a [PerAccountStore] for each account, which can be reached with
/// [GlobalStore.perAccount] or [GlobalStore.perAccountSync].
///
/// See also:
///  * [LiveGlobalStore], the implementation of this class that
///    we use outside of tests.
abstract class GlobalStore extends ChangeNotifier {
  GlobalStore({
    required GlobalStoreBackend backend,
    required GlobalSettingsData globalSettings,
    required Map<BoolGlobalSetting, bool> boolGlobalSettings,
    required Map<IntGlobalSetting, int> intGlobalSettings,
    required Iterable<Account> accounts,
    required Iterable<PushKey> pushKeys,
  })
    : _backend = backend,
      settings = GlobalSettingsStore(backend: backend,
        data: globalSettings, boolData: boolGlobalSettings, intData: intGlobalSettings),
      pushKeys = GlobalPushKeyStore(backend: backend,
        data: pushKeys),
      _accounts = Map.fromEntries(accounts.map((a) => MapEntry(a.id, a))) {
    _lastMessageDatabaseEnabled = settings.getBool(BoolGlobalSetting.messageDatabase);
    settings.addListener(_handleSettingsChanged);
  }

  final GlobalStoreBackend _backend;

  late bool _lastMessageDatabaseEnabled;

  void _handleSettingsChanged() {
    if (_disposed) return;
    final enabled = settings.getBool(BoolGlobalSetting.messageDatabase);
    if (enabled == _lastMessageDatabaseEnabled) return;
    _lastMessageDatabaseEnabled = enabled;
    if (!enabled) {
      for (final store in _perAccountStores.values) {
        store._messages.disableMessageDatabase();
      }
      unawaited(_backend.doWipeAllMessageCache().catchError((_) {}));
    } else {
      for (final store in _perAccountStores.values) {
        if (store.disposed) continue;
        final um = store.updateMachine;
        if (um != null) {
          unawaited(store.initMessageDbFromRegister(
            lastEventId: um.lastEventId,
            fromFreshSnapshot: false,
            applySentOverlays: false,
          ).then((_) => um.maybePrefetchUnreadNotifications()));
        } else {
          store.debugSetCoverageEnabled(true);
        }
      }
    }
  }

  /// The store for the user's account-independent settings.
  ///
  /// When the settings data changes, the [GlobalSettingsStore] will notify
  /// its listeners, but the [GlobalStore] will not notify its own listeners.
  /// Consider using [GlobalStoreWidget.settingsOf], which automatically
  /// subscribes to changes in the [GlobalSettingsStore].
  final GlobalSettingsStore settings;

  final GlobalPushKeyStore pushKeys;

  /// A monitor of the device's network connectivity, shared app-wide.
  ///
  /// Lazy, so that constructing a [GlobalStore] doesn't require
  /// [ZulipBinding] to be initialized.
  /// The first access creates the monitor, which starts it watching.
  ConnectivityMonitor get connectivityMonitor =>
    _connectivityMonitor ??= ConnectivityMonitor();
  ConnectivityMonitor? _connectivityMonitor;

  bool _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    for (final store in _perAccountStores.values.toList()) {
      if (!store.disposed) {
        store.dispose();
      }
    }
    _perAccountStores.clear();
    _reloadingPerAccountStores.clear();
    _pendingNotifPrefetchesByAccount.clear();
    settings.removeListener(_handleSettingsChanged);
    _connectivityMonitor?.dispose();
    super.dispose();
  }

  /// Construct a new [ApiConnection], real or fake as appropriate.
  ///
  /// Where a per-account store is available, use [PerAccountStore.connection].
  /// This method is for use before a per-account store exists, such as in
  /// the login flow.
  ApiConnection apiConnection({
    required Uri realmUrl,
    required int? zulipFeatureLevel, // required even though nullable; see [ApiConnection.zulipFeatureLevel]
    String? email,
    String? apiKey,
  });

  ApiConnection apiConnectionFromAccount(Account account) {
    return apiConnection(
      realmUrl: account.realmUrl, zulipFeatureLevel: account.zulipFeatureLevel,
      email: account.email, apiKey: account.apiKey);
  }

  //|//////////////////////////////////////////////////////////////
  // The per-account stores.
  //

  final Map<int, PerAccountStore> _perAccountStores = {};

  int get debugNumPerAccountStoresLoading => _perAccountStoresLoading.length;
  final Map<int, Future<PerAccountStore>> _perAccountStoresLoading = {};
  final Map<int, Future<PerAccountStore>> _reloadingPerAccountStores = {};

  /// The store's per-account data for the given account, if already loaded.
  ///
  /// When not null, this is the same [PerAccountStore] that would be returned
  /// by the asynchronous [perAccount].
  PerAccountStore? perAccountSync(int accountId) => _perAccountStores[accountId];

  final Map<(int, String), Future<void>> _inFlightUnloadedNotifPrefetches = {};
  final Map<(int, String), int> _pendingUnloadedNotifPrefetchMaxId = {};
  final Map<int, Map<String, ({SendableNarrow narrow, int minMessageId, int maxMessageId})>>
    _pendingNotifPrefetchesByAccount = {};

  void _recordPendingNotificationPrefetch(
    int accountId,
    String key,
    SendableNarrow narrow,
    int messageId,
  ) {
    final byKey = _pendingNotifPrefetchesByAccount[accountId] ??= {};
    final existing = byKey[key];
    if (existing == null) {
      if (byKey.length >= 50) {
        byKey.remove(byKey.keys.first);
      }
      byKey[key] = (narrow: narrow, minMessageId: messageId, maxMessageId: messageId);
    } else {
      byKey[key] = (
        narrow: narrow,
        minMessageId: math.min(existing.minMessageId, messageId),
        maxMessageId: math.max(existing.maxMessageId, messageId),
      );
    }
  }

  void _clearPendingNotificationPrefetch(int accountId, String key, int completedMessageId) {
    final byKey = _pendingNotifPrefetchesByAccount[accountId];
    if (byKey == null) return;
    final existing = byKey[key];
    if (existing == null) return;
    final minCovered = completedMessageId >= existing.minMessageId
      && (completedMessageId - existing.minMessageId) < kNotificationPrefetchBefore;
    final maxCovered = completedMessageId >= existing.maxMessageId;
    if (minCovered && maxCovered) {
      byKey.remove(key);
      if (byKey.isEmpty) {
        _pendingNotifPrefetchesByAccount.remove(accountId);
      }
    } else if (maxCovered) {
      byKey[key] = (
        narrow: existing.narrow,
        minMessageId: existing.minMessageId,
        maxMessageId: existing.minMessageId,
      );
    } else if (minCovered) {
      byKey[key] = (
        narrow: existing.narrow,
        minMessageId: existing.maxMessageId,
        maxMessageId: existing.maxMessageId,
      );
    }
  }

  List<({SendableNarrow narrow, int messageId})> _pendingNotificationPrefetchesForAccount(
    int accountId,
  ) {
    final byKey = _pendingNotifPrefetchesByAccount[accountId];
    if (byKey == null || byKey.isEmpty) return const [];
    final result = <({SendableNarrow narrow, int messageId})>[];
    for (final entry in byKey.values) {
      result.add((narrow: entry.narrow, messageId: entry.maxMessageId));
      if (entry.minMessageId != entry.maxMessageId
          && (entry.maxMessageId - entry.minMessageId) >= kNotificationPrefetchBefore) {
        result.add((narrow: entry.narrow, messageId: entry.minMessageId));
      }
    }
    return result;
  }

  /// Prefetch messages around [messageId] in [narrow] for [account] when a
  /// notification arrives, so the conversation is available offline.
  ///
  /// Does nothing unless [BoolGlobalSetting.messageDatabase] is enabled.
  /// Routes through the loaded [PerAccountStore] when one is in memory (or
  /// currently loading/reloading), and otherwise writes directly to
  /// [MessageDatabase]. Never throws.
  Future<void> prefetchNotificationMessages(
    Account account, {
    required SendableNarrow narrow,
    required int messageId,
    Future<void>? abortTrigger,
    bool Function()? externalCanProceedUnloaded,
  }) async {
    if (_disposed || !settings.getBool(BoolGlobalSetting.messageDatabase)) return;
    if (getAccount(account.id) == null) return;

    final key = coverageKey(narrow);
    if (key == null) return;
    _recordPendingNotificationPrefetch(account.id, key, narrow, messageId);

    var aborted = false;
    if (abortTrigger != null) {
      unawaited(abortTrigger.then((_) {
        aborted = true;
      }));
    }

    Future<PerAccountStore?> awaitInFlightStore(Future<PerAccountStore> storeFuture) async {
      try {
        if (abortTrigger == null) return await storeFuture;
        return await Future.any<PerAccountStore?>([
          storeFuture,
          abortTrigger.then((_) => null),
        ]);
      } catch (e) {
        assert(debugLog('Notification prefetch while loading/reloading store failed: $e'));
        return null;
      }
    }

    for (int attempt = 0; attempt < 3; attempt++) {
      if (_disposed || aborted || !settings.getBool(BoolGlobalSetting.messageDatabase)) return;
      if (getAccount(account.id) == null) return;

      if (_reloadingPerAccountStores[account.id] case final reloadingFuture?) {
        final reloadedStore = await awaitInFlightStore(reloadingFuture);
        if (reloadedStore == null) return;
        continue;
      }
      if (perAccountSync(account.id) case final loadedStore?) {
        final outcome = await loadedStore._prefetchNotificationMessagesInternal(
          narrow: narrow,
          messageId: messageId,
          abortTrigger: abortTrigger,
        );
        if (outcome.completed) {
          _clearPendingNotificationPrefetch(account.id, key, messageId);
          return;
        }
        if (loadedStore.disposed
            || !identical(perAccountSync(account.id), loadedStore)
            || _reloadingPerAccountStores.containsKey(account.id)) {
          continue;
        }
        return;
      }
      if (_perAccountStoresLoading.containsKey(account.id)) {
        final loadedStore = await awaitInFlightStore(perAccount(account.id));
        if (loadedStore == null) return;
        continue;
      }
      break;
    }

    final coalesceKey = (account.id, key);
    final existingInFlight = _inFlightUnloadedNotifPrefetches[coalesceKey];
    if (existingInFlight != null) {
      final prevPending = _pendingUnloadedNotifPrefetchMaxId[coalesceKey];
      if (prevPending == null || messageId > prevPending) {
        _pendingUnloadedNotifPrefetchMaxId[coalesceKey] = messageId;
      }
      await existingInFlight;
      return;
    }

    final completer = Completer<void>();
    _inFlightUnloadedNotifPrefetches[coalesceKey] = completer.future;
    try {
      var targetId = messageId;
      while (!_disposed
          && !aborted
          && settings.getBool(BoolGlobalSetting.messageDatabase)
          && getAccount(account.id) != null) {
        if (_reloadingPerAccountStores[account.id] case final reloadingFuture?) {
          final reloadedStore = await awaitInFlightStore(reloadingFuture);
          if (reloadedStore == null) break;
          continue;
        }
        if (perAccountSync(account.id) case final loadedStore?) {
          final outcome = await loadedStore._prefetchNotificationMessagesInternal(
            narrow: narrow,
            messageId: targetId,
            abortTrigger: abortTrigger,
          );
          if (outcome.completed) {
            _clearPendingNotificationPrefetch(account.id, key, targetId);
          } else if (loadedStore.disposed
              || !identical(perAccountSync(account.id), loadedStore)
              || _reloadingPerAccountStores.containsKey(account.id)) {
            continue;
          }
          final nextId = _pendingUnloadedNotifPrefetchMaxId.remove(coalesceKey);
          if (nextId == null) break;
          targetId = nextId;
          continue;
        }
        if (_perAccountStoresLoading.containsKey(account.id)) {
          final loadedStore = await awaitInFlightStore(perAccount(account.id));
          if (loadedStore != null) {
            final outcome = await loadedStore._prefetchNotificationMessagesInternal(
              narrow: narrow,
              messageId: targetId,
              abortTrigger: abortTrigger,
            );
            if (outcome.completed) {
              _clearPendingNotificationPrefetch(account.id, key, targetId);
            }
          }
          final nextId = _pendingUnloadedNotifPrefetchMaxId.remove(coalesceKey);
          if (nextId == null) break;
          targetId = nextId;
          continue;
        }

        if (externalCanProceedUnloaded != null && !externalCanProceedUnloaded()) {
          break;
        }

        final currentAccount = getAccount(account.id)!;
        final unloadedOutcome = await prefetchUnloadedNotificationMessages(
          account: currentAccount,
          writer: _backend.messageDbWriterForAccount(account.id),
          openConnection: () => apiConnectionFromAccount(currentAccount),
          canProceedUnloaded: () => !_disposed
            && settings.getBool(BoolGlobalSetting.messageDatabase)
            && getAccount(account.id) != null
            && perAccountSync(account.id) == null
            && !_perAccountStoresLoading.containsKey(account.id)
            && !_reloadingPerAccountStores.containsKey(account.id)
            && (externalCanProceedUnloaded == null || externalCanProceedUnloaded()),
          narrow: narrow,
          targetMessageId: targetId,
          abortTrigger: abortTrigger,
        );
        switch (unloadedOutcome) {
          case UnloadedPrefetchOutcome.completed:
            _clearPendingNotificationPrefetch(account.id, key, targetId);
          case UnloadedPrefetchOutcome.yieldToLoadedStore:
            if (externalCanProceedUnloaded != null && !externalCanProceedUnloaded()) {
              return;
            }
            // A PerAccountStore started loading concurrently in this isolate;
            // loop around to delegate targetId to it instead.
            continue;
          case UnloadedPrefetchOutcome.failed:
            break;
        }
        final nextId = _pendingUnloadedNotifPrefetchMaxId.remove(coalesceKey);
        if (nextId == null) break;
        targetId = nextId;
      }
    } catch (e) {
      assert(debugLog('Unloaded notification prefetch failed: $e'));
    } finally {
      _pendingUnloadedNotifPrefetchMaxId.remove(coalesceKey);
      unawaited(_inFlightUnloadedNotifPrefetches.remove(coalesceKey));
      completer.complete();
    }
  }

  /// The store's per-account data for the given account.
  ///
  /// If the data for this account is not already loaded, this will ensure a
  /// request is made to load it, and the returned future will complete when
  /// the data is ready.
  ///
  /// The [GlobalStore] will avoid making redundant requests for the same data,
  /// even if this method is called many times.  The futures returned from each
  /// call for the same account will all complete once the data is ready.
  ///
  /// Consider checking [perAccountSync] before calling this function, so that if
  /// the data is already available it can be used immediately (e.g., in the
  /// current frame.)
  ///
  /// See also:
  ///  * [PerAccountStoreWidget.of], for getting the relevant [PerAccountStore]
  ///    from UI code.
  Future<PerAccountStore> perAccount(int accountId) async {
    // First, see if we have the store already.
    PerAccountStore? store = _perAccountStores[accountId];
    if (store != null) {
      return store;
    }

    // Next, see if another call has already started loading one.
    Future<PerAccountStore>? future = _perAccountStoresLoading[accountId];
    if (future != null) {
      return future;
    }

    // It's up to us.  Start loading.
    future = loadPerAccount(accountId, allowPersisted: true);
    _perAccountStoresLoading[accountId] = future;
    try {
      store = await future;
      _setPerAccount(accountId, store);
      return store;
    } finally {
      unawaited(_perAccountStoresLoading.remove(accountId));
      _maybeStartPendingMarkReadReconcileReload(accountId);
    }
  }

  Future<void> _reloadPerAccount(int accountId) async {
    assert(_accounts.containsKey(accountId));
    assert(_perAccountStores.containsKey(accountId));
    assert(!_perAccountStoresLoading.containsKey(accountId));
    Future<PerAccountStore>? reloadFuture;
    reloadFuture = (() async {
      final store = await loadPerAccount(accountId, allowPersisted: false);
      _setPerAccount(accountId, store);
      return store;
    })();
    _reloadingPerAccountStores[accountId] = reloadFuture;
    try {
      await reloadFuture;
    } finally {
      if (identical(_reloadingPerAccountStores[accountId], reloadFuture)) {
        unawaited(_reloadingPerAccountStores.remove(accountId));
      }
      _maybeStartPendingMarkReadReconcileReload(accountId);
    }
  }

  /// Accounts where a background mark-as-read request received a permanent 4xx
  /// rejection while the account's store was mid-load or mid-reload, so a fresh
  /// reload is scheduled as soon as installation completes.
  final Set<int> _pendingMarkReadReconcileReloadAccounts = {};

  void _requestMarkReadReconcileReload(int accountId) {
    if (_disposed || !_accounts.containsKey(accountId)) return;
    if (_perAccountStoresLoading.containsKey(accountId)
        || _reloadingPerAccountStores.containsKey(accountId)
        || !_perAccountStores.containsKey(accountId)) {
      _pendingMarkReadReconcileReloadAccounts.add(accountId);
      return;
    }
    _pendingMarkReadReconcileReloadAccounts.remove(accountId);
    unawaited(_reloadPerAccount(accountId).catchError((_) {}));
  }

  void _maybeStartPendingMarkReadReconcileReload(int accountId) {
    if (_disposed
        || !_pendingMarkReadReconcileReloadAccounts.contains(accountId)
        || !_accounts.containsKey(accountId)
        || !_perAccountStores.containsKey(accountId)
        || _perAccountStoresLoading.containsKey(accountId)
        || _reloadingPerAccountStores.containsKey(accountId)) {
      return;
    }
    Future<void>.microtask(() {
      if (_disposed
          || !_pendingMarkReadReconcileReloadAccounts.contains(accountId)
          || !_accounts.containsKey(accountId)) {
        return;
      }
      if (!_perAccountStores.containsKey(accountId)
          || _perAccountStoresLoading.containsKey(accountId)
          || _reloadingPerAccountStores.containsKey(accountId)) {
        // Another load or reload started before this microtask ran; keep the
        // flag in `_pendingMarkReadReconcileReloadAccounts` so that load's
        // `finally` block triggers the follow-up reconcile reload.
        return;
      }
      _pendingMarkReadReconcileReloadAccounts.remove(accountId);
      unawaited(_reloadPerAccount(accountId).catchError((_) {}));
    });
  }

  void _setPerAccount(int accountId, PerAccountStore store) {
    final oldStore = _perAccountStores[accountId];
    oldStore?._messages.handOffOutboxMessagesTo(store._messages);
    final restorePendingMarkRead =
      oldStore?._messages.preparePendingMarkReadHandoffTo(store._messages);
    _perAccountStores[accountId] = store;
    notifyListeners();
    oldStore?.dispose();
    restorePendingMarkRead?.call();
  }

  /// Load per-account data for the given account, unconditionally.
  ///
  /// The account for `accountId` must exist.
  ///
  /// Throws [AccountNotFoundException] if after any async gap
  /// the account has been removed.
  ///
  /// If [allowPersisted] is true, the data may come from server data
  /// stored on the device by an earlier load, if usable;
  /// see [UpdateMachine.load].
  /// When reloading, this is false,
  /// because the stored data is then no newer than the existing store's.
  ///
  /// This method should be called only by the implementation of [perAccount].
  /// Other callers interested in per-account data should use [perAccount]
  /// and/or [perAccountSync].
  Future<PerAccountStore> loadPerAccount(int accountId, {
    required bool allowPersisted,
  }) async {
    assert(_accounts.containsKey(accountId));
    final PerAccountStore store;
    try {
      store = await doLoadPerAccount(accountId, allowPersisted: allowPersisted);
    } on AccountNotFoundException {
      rethrow;
    } catch (e) {
      final account = getAccount(accountId);
      assert(account != null); // doLoadPerAccount would have thrown AccountNotFoundException
      final zulipLocalizations = GlobalLocalizations.zulipLocalizations;
      switch (e) {
        case ServerVersionNotAllowedException():
          reportErrorToUserModally(
            zulipLocalizations.errorCouldNotConnectTitle,
            message: zulipLocalizations.errorServerVersionNotAllowedMessage(
              account!.realmUrl.toString(),
              e.data.zulipVersion,
              kMinAllowedZulipVersion),
            learnMoreButtonUrl: kServerSupportDocUrl);
          // The important thing is to tear down per-account UI,
          // and logOutAccount conveniently handles that already.
          // It's not ideal to force the user to reauthenticate when they retry,
          // and we can revisit that later if needed.
          await logOutAccount(this, accountId);
          throw AccountNotFoundException();
        case HttpException(httpStatus: 401):
          // The API key is invalid and the store can never be loaded
          // unless the user retries manually.
          reportErrorToUserModally(
            zulipLocalizations.errorCouldNotConnectTitle,
            message: zulipLocalizations.errorInvalidApiKeyMessage(
              account!.realmUrl.toString()));
          await logOutAccount(this, accountId);
          throw AccountNotFoundException();
        default:
          rethrow;
      }
    }
    // doLoadPerAccount would have thrown AccountNotFoundException
    assert(_accounts.containsKey(accountId));
    return store;
  }

  /// Load per-account data for the given account, unconditionally.
  ///
  /// The account for `accountId` must exist.
  ///
  /// Throws [AccountNotFoundException] if after any async gap
  /// the account has been removed.
  ///
  /// For [allowPersisted], see [loadPerAccount].
  ///
  /// This method should be called only by [loadPerAccount].
  Future<PerAccountStore> doLoadPerAccount(int accountId, {
    required bool allowPersisted,
  });

  //|//////////////////////////////////////////////////////////////
  // The accounts.  TODO(store) move this to its own substore; cf GlobalSettingsStore
  //

  /// A cache of the [Accounts] table in the underlying data store.
  final Map<int, Account> _accounts;

  // Just the Iterables, not the actual Map, to avoid clients mutating the map.
  // Mutations should go through the setters/mutators below.
  Iterable<Account> get accounts => _accounts.values;
  Iterable<int> get accountIds => _accounts.keys;
  Iterable<({ int accountId, Account account })> get accountEntries {
    return _accounts.entries.map((entry) {
      return (accountId: entry.key, account: entry.value);
    });
  }

  Account? getAccount(int id) => _accounts[id];

  Account? get lastVisitedAccount {
    final id = settings.getInt(IntGlobalSetting.lastVisitedAccountId);
    if (id == null) return null; // No account has been visited yet.

    // (Will be null if `id` refers to an account that has been logged out.)
    return getAccount(id);
  }

  Future<void> setLastVisitedAccount(int accountId) {
    return settings.setInt(IntGlobalSetting.lastVisitedAccountId, accountId);
  }

  /// Add an account to the store, returning its assigned account ID.
  Future<int> insertAccount(AccountsCompanion data) async {
    final account = await doInsertAccount(data);
    assert(!_accounts.containsKey(account.id));
    _accounts[account.id] = account;
    notifyListeners();
    return account.id;
  }

  /// Add an account to the underlying data store.
  Future<Account> doInsertAccount(AccountsCompanion data);

  /// Update an account in the store, returning the new version.
  ///
  /// The account with the given account ID will be updated.
  /// It must already exist in the store.
  ///
  /// Fields that are present in `data` will be updated,
  /// and fields not present will be left unmodified.
  ///
  /// Some fields should never change on an account,
  /// and must not be present in `data`: namely `id`, `realmUrl`, `userId`.
  Future<Account> updateAccount(int accountId, AccountsCompanion data) async {
    assert(!data.id.present && !data.realmUrl.present && !data.userId.present);
    assert(_accounts.containsKey(accountId));
    await doUpdateAccount(accountId, data);
    final result = _accounts.update(accountId, (value) => value.copyWithCompanion(data));
    if (!_disposed) {
      notifyListeners();
    }
    return result;
  }

  /// Update an account with [ZulipVersionData], returning the new version.
  ///
  /// The account must already exist in the store.
  Future<Account> updateZulipVersionData(int accountId, ZulipVersionData data) async {
    assert(_accounts.containsKey(accountId));
    return updateAccount(accountId, AccountsCompanion(
      zulipVersion: Value(data.zulipVersion),
      zulipMergeBase: Value(data.zulipMergeBase),
      zulipFeatureLevel: Value(data.zulipFeatureLevel)));
  }

  /// Update an account with [realmName] and [realmIcon], returning the new version.
  ///
  /// The account must already exist in the store.
  Future<Account> updateRealmData(int accountId, {
    required String realmName,
    required Uri realmIcon,
  }) async {
    final account = getAccount(accountId)!;
    if (account.realmName == realmName && account.realmIcon == realmIcon) {
      return account;
    }

    return updateAccount(accountId,  AccountsCompanion(
      realmName: account.realmName != realmName
        ? Value(realmName)
        : const Value.absent(),
      realmIcon: account.realmIcon != realmIcon
        ? Value(realmIcon)
        : const Value.absent(),
    ));
  }

  /// Fetches the server settings for the given [realmUrl].
  ///
  /// The caller is responsible for checking if the returned
  /// [GetServerSettingsResult] represents an allowed version, by
  /// parsing it via [ZulipVersionData.fromServerSettings] and checking
  /// [ZulipVersionData.isNotAllowed].
  Future<GetServerSettingsResult> fetchServerSettings(Uri realmUrl) async {
    final connection = apiConnection(
      realmUrl: realmUrl,
      zulipFeatureLevel: null);
    try {
      return await getServerSettings(connection);
    } on MalformedServerResponseException catch (e) {
      final zulipVersionData = ZulipVersionData.fromMalformedServerResponseException(e);
      if (zulipVersionData != null && zulipVersionData.isNotAllowed) {
        throw ServerVersionNotAllowedException(zulipVersionData);
      }
      rethrow;
    } finally {
      connection.close();
    }
  }

  /// Attempt to refresh the realm metadata for each account.
  ///
  /// Fetches server settings for each account and then calls [updateRealmData]
  /// to update the realm metadata (name and icon).
  ///
  /// The update for some accounts may be skipped if:
  ///  - The [PerAccountStore] for the account is already loaded or is loading.
  ///  - The Zulip Server version of the realm's server is unsupported.
  ///
  /// Returns immediately; the fetches and updates are done asynchronously.
  void refreshRealmMetadata() {
    for (final account in accounts) {
      final accountId = account.id;

      // Avoid updating realm metadata if per account store has already
      // loaded or is being loaded. It will be updated with data from
      // the initial snapshot or realm update events.
      if (_perAccountStoresLoading.containsKey(accountId)) continue;
      if (_perAccountStores.containsKey(accountId)) continue;

      // Fetch the server settings and update the realm data without awaiting.
      // This allows fetching server settings of all the accounts in parallel.
      unawaited(() async {
        final serverSettings = await fetchServerSettings(account.realmUrl);
        // Skip the server version check here.  The server settings response
        // got parsed successfully and we only care about realm name and
        // realm icon URL from it.

        // Account got logged out while fetching server settings.
        if (getAccount(accountId) == null) return;

        if (_perAccountStoresLoading.containsKey(accountId)) return;
        if (_perAccountStores.containsKey(accountId)) return;

        await updateRealmData(
          accountId,
          realmName: serverSettings.realmName,
          realmIcon: serverSettings.realmIcon);
      }());
    }
  }

  /// Update an account in the underlying data store.
  Future<void> doUpdateAccount(int accountId, AccountsCompanion data);

  /// Remove an account from the store.
  ///
  /// The account for `accountId` must exist.
  Future<void> removeAccount(int accountId) async {
    assert(_accounts.containsKey(accountId));
    await doRemoveAccount(accountId);
    if (!_accounts.containsKey(accountId)) return; // Already removed.
    _accounts.remove(accountId);
    _perAccountStores.remove(accountId)?.dispose();
    unawaited(_perAccountStoresLoading.remove(accountId));
    unawaited(_reloadingPerAccountStores.remove(accountId));
    _pendingNotifPrefetchesByAccount.remove(accountId);
    _pendingMarkReadReconcileReloadAccounts.remove(accountId);
    pushKeys.removeAccount(accountId);
    ZulipBinding.instance.clearMemoryImageCache();
    unawaited(ZulipBinding.instance.imageDiskCache.removeAccount(accountId)
      .catchError((_) {})); // TODO(log)
    notifyListeners();
  }

  /// Remove an account from the underlying data store.
  Future<void> doRemoveAccount(int accountId);

  //|//////////////////////////////////////////////////////////////
  // Session data that lasts through the lifetime of this [GlobalStore].
  //

  /// The account IDs for which the server-compat banner has been dismissed.
  final Set<int> _serverCompatBannerDismissedForAccounts = {};

  /// Whether the server-compat banner has been dismissed for `accountId`.
  ///
  /// This dismissal only lasts through the current app session.
  bool getServerCompatBannerDismissed(int accountId) {
    return _serverCompatBannerDismissedForAccounts.contains(accountId);
  }

  /// Mark the server-compat banner as dismissed for `accountId`.
  ///
  /// This dismissal only lasts through the current app session.
  void setServerCompatBannerDismissed(int accountId) {
    _serverCompatBannerDismissedForAccounts.add(accountId);
    notifyListeners();
  }

  //
  // End of data.
  //|//////////////////////////////////////////////////////////////

  @override
  String toString() => '${objectRuntimeType(this, 'GlobalStore')}#${shortHash(this)}';
}

class AccountNotFoundException implements Exception {}

/// A bundle of items that are useful to [PerAccountStore] and its substores.
///
/// Each instance of this class is constructed as part of constructing a
/// [PerAccountStore] instance,
/// and is shared by that [PerAccountStore] and its substores.
/// Calling [PerAccountStore.dispose] also disposes the [CorePerAccountStore]
/// (for example, it calls [ApiConnection.dispose] on [connection]).
class CorePerAccountStore {
  CorePerAccountStore._({
    required this._globalStore,
    required this.connection,
    required this.queueId,
    required this.accountId,
    required this.selfUserId,
  }) : assert(connection.realmUrl == _globalStore.getAccount(accountId)!.realmUrl);

  final GlobalStore _globalStore;
  final ApiConnection connection; // TODO(#135): update zulipFeatureLevel with events
  final String queueId;
  final int accountId;

  // This isn't strictly needed as a field; it could be a getter
  // that uses `_globalStore.getAccount(accountId)`.
  // But we denormalize it here to save a hash-table lookup every time
  // the self-user ID is needed, which can be often.
  // It never changes on the account; see [GlobalStore.updateAccount].
  final int selfUserId;
}

/// A base class for [PerAccountStore] and its substores,
/// with getters providing the items in [CorePerAccountStore].
abstract class PerAccountStoreBase {
  PerAccountStoreBase({required this.core});

  @protected
  final CorePerAccountStore core;

  //|//////////////////////////////
  // Where data comes from in the first place.

  GlobalStore get _globalStore => core._globalStore;

  /// The app-wide [GlobalStore.connectivityMonitor].
  ConnectivityMonitor get connectivityMonitor => _globalStore.connectivityMonitor;

  ApiConnection get connection => core.connection;

  String get queueId => core.queueId;

  //|//////////////////////////////
  // Data attached to the realm or the server.

  /// Always equal to `account.realmUrl` and `connection.realmUrl`.
  Uri get realmUrl => connection.realmUrl;

  /// Always equal to `account.realmName`.
  String get realmName => account.realmName!;

  /// The full, resolved URL for the Zulip realm icon.
  ///
  /// Returned URL is derived by resolving [account.realmIcon] (relative) URL
  /// against the base [realmUrl].
  Uri get resolvedRealmIcon => realmUrl.resolveUri(account.realmIcon!);

  /// Whether the server bumps the `version` query parameter
  /// in [resolvedRealmIcon] whenever the icon changes.
  ///
  /// That holds for an uploaded icon, wherever the server keeps it,
  /// but not for the default icon generated by Gravatar
  /// (see [GravatarUrl.versionTracksContent]).
  bool get realmIconVersionTracksContent =>
    !GravatarUrl.isGravatarUrl(resolvedRealmIcon);

  /// Resolve [reference] as a URL relative to [realmUrl].
  ///
  /// This returns null if [reference] fails to parse as a URL.
  Uri? tryResolveUrl(String reference) => _tryResolveUrl(realmUrl, reference);

  /// Always equal to `connection.zulipFeatureLevel`
  /// and `account.zulipFeatureLevel`.
  int get zulipFeatureLevel => connection.zulipFeatureLevel!;

  String get zulipVersion => account.zulipVersion;

  //|//////////////////////////////
  // Data attached to the self-account on the realm.

  int get accountId => core.accountId;

  /// The [Account] this store belongs to.
  ///
  /// Will throw if the account has been removed from the global store,
  /// which is possible only if [PerAccountStore.dispose] has been called
  /// on this store.
  Account get account => _globalStore.getAccount(accountId)!;

  /// The user ID of the "self-user",
  /// i.e. the account the person using this app is logged into.
  ///
  /// This always equals the [Account.userId] on [account].
  ///
  /// For the corresponding [User] object, see [UserStore.selfUser].
  int get selfUserId => core.selfUserId;

  Future<void> updateAccount(AccountsCompanion data) async {
    await _globalStore.updateAccount(accountId, data);
  }

  PushKeyStore get pushKeys => _globalStore.pushKeys.perAccount(accountId);
}

const _tryResolveUrl = tryResolveUrl;

/// Like [Uri.resolve], but on failure return null instead of throwing.
Uri? tryResolveUrl(Uri baseUrl, String reference) {
  try {
    return baseUrl.resolve(reference);
  } on FormatException {
    return null;
  }
}

/// Store for the user's data for a given Zulip account.
///
/// This should always have a consistent snapshot of the state on the server,
/// as provided by the Zulip event system.
///
/// This class does not attempt to poll an event queue
/// to keep the data up to date.  For that behavior, see
/// [UpdateMachine].
class PerAccountStore extends PerAccountStoreBase with
    ChangeNotifier,
    UserGroupStore, ProxyUserGroupStore,
    RealmStore, ProxyRealmStore,
    EmojiStore, ProxyEmojiStore,
    SavedSnippetStore,
    UserStore, ProxyUserStore,
    ChannelStore, ProxyChannelStore,
    MessageStore, ProxyMessageStore {
  /// Construct a store for the user's data, starting from the given snapshot.
  ///
  /// The global store must already have been updated with
  /// [GlobalStore.updateAccount], if applicable, so that its data for
  /// the given account agrees with the snapshot.
  ///
  /// If the [connection] parameter is omitted, it defaults
  /// to `globalStore.apiConnectionFromAccount(account)`.
  /// When present, it should be a connection that came from that method call,
  /// but it may have already been used for other requests.
  ///
  /// If [startPushDevices] is false, the caller is responsible for
  /// calling [PushDeviceManager.start] on [pushDevices] when appropriate.
  ///
  /// Pass [persisted] true when the snapshot was stored on the device
  /// by an earlier run of the app, rather than freshly received
  /// (see [UpdateMachine.load]).
  /// Then the account's realm name and icon may be newer than the snapshot's,
  /// and the event queue may have been used by that earlier run.
  /// Also, a malformed snapshot isn't reported to the user,
  /// because the caller can fall back to fetching a fresh one.
  factory PerAccountStore.fromInitialSnapshot({
    required GlobalStore globalStore,
    required int accountId,
    ApiConnection? connection,
    required InitialSnapshot initialSnapshot,
    bool startPushDevices = true,
    bool persisted = false,
  }) {
    final account = globalStore.getAccount(accountId)!;
    assert(account.zulipVersion == initialSnapshot.zulipVersion
      && account.zulipMergeBase == initialSnapshot.zulipMergeBase
      && account.zulipFeatureLevel == initialSnapshot.zulipFeatureLevel);
    assert(persisted
      || (account.realmName == initialSnapshot.realmName
          && account.realmIcon == initialSnapshot.realmIconUrl));

    connection ??= globalStore.apiConnectionFromAccount(account);
    assert(connection.zulipFeatureLevel == account.zulipFeatureLevel);

    final queueId = initialSnapshot.queueId;
    if (queueId == null) {
      // The queueId is optional in the type, but should only be missing in the
      // case of unauthenticated access to a web-public realm.  We authenticated.
      throw Exception("bad initial snapshot: missing queueId");
    }

    final core = CorePerAccountStore._(
      globalStore: globalStore,
      connection: connection,
      queueId: queueId,
      accountId: accountId,
      selfUserId: account.userId,
    );

    final userMap = UserStoreImpl.userMapFromInitialSnapshot(initialSnapshot);
    final selfUser = userMap[core.selfUserId];
    if (selfUser == null) {
      if (!persisted) {
        final zulipLocalizations = GlobalLocalizations.zulipLocalizations;
        reportErrorToUserModally(
          zulipLocalizations.errorCouldNotConnectTitle,
          message: zulipLocalizations.errorMalformedResponseWithCause(200,
            // skip-i18n: This would be an unlikely bug (in the server?).  We're
            //   showing the user these details at all only because it would be a
            //   very nasty bug (so, important to resolve ASAP) if it ever did happen.
            'self-user missing from user list'));
      }
      throw Exception("bad initial snapshot: self-user missing from user list");
    }

    final groups = UserGroupStoreImpl(core: core,
      groups: initialSnapshot.realmUserGroups);
    final realm = RealmStoreImpl(groups: groups, initialSnapshot: initialSnapshot,
      selfUser: selfUser);
    final users = UserStoreImpl(realm: realm, initialSnapshot: initialSnapshot,
      userMap: userMap);
    final channels = ChannelStoreImpl(users: users,
      initialSnapshot: initialSnapshot);
    final unreads = Unreads(core: core, channelStore: channels,
      initial: initialSnapshot.unreadMsgs);
    final messages = MessageStoreImpl(channels: channels,
      unreads: unreads,
      initialStarredMessages: initialSnapshot.starredMessages,
      // On an event queue used by an earlier run of the app,
      // local message IDs counting up from 1 might collide with ones
      // that run used for messages whose events we have yet to receive.
      // That run's IDs were less than the time it started, in milliseconds,
      // unless it sent messages faster than one per millisecond.
      firstLocalMessageId: persisted
        ? ZulipBinding.instance.utcNow().millisecondsSinceEpoch : 1,
      initialMaxMessageId: initialSnapshot.maxMessageId,
      coverageEnabled: !persisted
        && globalStore.settings.getBool(BoolGlobalSetting.messageDatabase),
      pendingMarkReadWriter: globalStore._backend.messageDbWriterForAccount(accountId),
      pendingMarkReadAccountId: accountId);
    final store = PerAccountStore._(
      core: core,
      groups: groups,
      realm: realm,
      emoji: EmojiStoreImpl(core: core,
        allRealmEmoji: initialSnapshot.realmEmoji),
      userSettings: initialSnapshot.userSettings,
      pushDevices: PushDeviceManager(core: core,
        devices: initialSnapshot.devices ?? {},
        start: startPushDevices),
      savedSnippets: SavedSnippetStoreImpl(core: core,
        savedSnippets: initialSnapshot.savedSnippets ?? []),
      typingNotifier: TypingNotifier(realm: realm),
      users: users,
      typingStatus: TypingStatus(realm: realm),
      presence: Presence(realm: realm,
        initial: initialSnapshot.presences),
      channels: channels,
      topics: Topics(core: core, onTopicsFetched: messages.saveChannelTopics),
      messages: messages,
      unreads: unreads,
      recentDmConversationsView: RecentDmConversationsView(core: core,
        initial: initialSnapshot.recentPrivateConversations),
      recentSenders: RecentSenders(),
      listedDmNarrows: {
        for (final conv in initialSnapshot.recentPrivateConversations)
          DmNarrow.withUsers(conv.userIds, selfUserId: core.selfUserId),
      },
    );
    messages.currentEventCursorInfo = () {
      final um = store.updateMachine;
      final baseId = um?.lastEventId ?? initialSnapshot.lastEventId;
      return (
        queueId: core.queueId,
        lastEventId: math.max(baseId, messages.dispatchedEventCursorId),
      );
    };
    messages.onPermanentMarkReadRejection = () {
      if (store.disposed || globalStore._disposed) return;
      globalStore._requestMarkReadReconcileReload(accountId);
    };
    return store;
  }

  PerAccountStore._({
    required super.core,
    required this._groups,
    required this._realm,
    required this._emoji,
    required this.userSettings,
    required this.pushDevices,
    required this._savedSnippets,
    required this.typingNotifier,
    required this._users,
    required this.typingStatus,
    required this.presence,
    required this._channels,
    required this.topics,
    required this._messages,
    required this.unreads,
    required this.recentDmConversationsView,
    required this.recentSenders,
    required this._listedDmNarrows,
  });

  //|//////////////////////////////////////////////////////////////
  // Data.

  //|//////////////////////////////
  // Where data comes from in the first place.

  UpdateMachine? get updateMachine => _updateMachine;
  UpdateMachine? _updateMachine;
  set updateMachine(UpdateMachine? value) {
    assert(_updateMachine == null);
    assert(value != null);
    _updateMachine = value;
  }

  bool get isRecoveringEventStream => _isRecoveringEventStream;
  bool _isRecoveringEventStream = false;
  @visibleForTesting
  set isRecoveringEventStream(bool value) {
    if (_isRecoveringEventStream == value) return;
    _isRecoveringEventStream = value;
    _messages.setIsRecoveringEventStream(value);
    if (!value) {
      _isEventStreamFailing = false;
      // The network is probably working again;
      // let message lists and topic lists retry their failed fetches now.
      _messages.handleEventStreamRecovered();
      topics.handleEventStreamRecovered();
    }
    notifyListeners();
  }

  /// Whether recovering the event stream has failed at least once,
  /// so retries are backing off or failing rather than on a first reload.
  bool get isEventStreamFailing => _isEventStreamFailing;
  bool _isEventStreamFailing = false;

  void _setEventStreamFailing(bool value) {
    if (_isEventStreamFailing == value) return;
    _isEventStreamFailing = value;
    notifyListeners();
  }

  @visibleForTesting
  set isEventStreamFailing(bool value) => _setEventStreamFailing(value);

  //|//////////////////////////////
  // Data attached to the realm or the server.

  // (User groups come before even realm settings,
  // because they'll be used for interpreting many realm settings.)
  @protected
  @override
  UserGroupStore get userGroupStore => _groups;
  final UserGroupStoreImpl _groups;

  @protected
  @override
  RealmStore get realmStore => _realm;
  final RealmStoreImpl _realm;

  void setServerEmojiData(ServerEmojiData data) {
    _emoji.setServerEmojiData(data);
    notifyListeners();
  }

  @protected
  @override
  EmojiStore get emojiStore => _emoji;
  final EmojiStoreImpl _emoji;

  //|//////////////////////////////
  // Data attached to the self-account on the realm.

  final UserSettings userSettings;

  final PushDeviceManager pushDevices;

  @override
  Map<int, SavedSnippet> get savedSnippets => _savedSnippets.savedSnippets;
  final SavedSnippetStoreImpl _savedSnippets;

  final TypingNotifier typingNotifier;

  //|//////////////////////////////
  // Users and data about them.

  @protected
  @override
  UserStore get userStore => _users;
  final UserStoreImpl _users;

  final TypingStatus typingStatus;

  final Presence presence;

  //|//////////////////////////////
  // Streams, topics, and stuff about them.

  @protected
  @override
  ChannelStore get channelStore => _channels;
  final ChannelStoreImpl _channels;

  final Topics topics;

  //|//////////////////////////////
  // Messages, and summaries of messages.

  /// Whether this store's event queue has been confirmed live
  /// (built from a fresh `/register`, or a resumed queue after its first poll).
  bool get confirmed => _messages.confirmed;

  bool isLocationReliable(int messageId) => _messages.isLocationReliable(messageId);

  @visibleForTesting
  void debugSetConfirmed(bool value) => _messages.setConfirmed(value);

  void _setConfirmed(bool value) => _messages.setConfirmed(value);

  @visibleForTesting
  RaceBuffer get debugRaceBuffer => _messages.debugRaceBuffer;

  @visibleForTesting
  Set<int> get debugMaybeStaleMessages => _messages.debugMaybeStaleMessages;

  @visibleForTesting
  Set<int> get debugLocationUnknown => _messages.debugLocationUnknown;

  bool isLocationUnknown(int messageId) => _messages.isLocationUnknown(messageId);

  @visibleForTesting
  MessageCoverage get debugCoverage => _messages.debugCoverage;
  bool get debugCoverageEnabled => _messages.coverageEnabled;
  bool get coverageEnabled => _messages.coverageEnabled;

  bool get dbActive => _messages.dbActive;

  Future<List<GetChannelTopicsEntry>?> loadSavedTopics(int channelId) =>
    _messages.loadSavedTopics(channelId, unreads: unreads);

  Future<SavedMessageSearchResult?> searchSavedMessages({
    required String query,
    int? beforeMessageId,
    required int limit,
  }) => _messages.searchSavedMessages(
    query: query,
    beforeMessageId: beforeMessageId,
    limit: limit,
    isUnreadFromStore: unreads.isUnread,
  );

  Future<SavedMessageSearchResult?> savedMessagesForNarrow(
    Narrow narrow, {
    int? beforeMessageId,
    required int limit,
  }) => _messages.savedMessagesForNarrow(
    narrow,
    beforeMessageId: beforeMessageId,
    limit: limit,
    isUnreadFromStore: unreads.isUnread,
  );

  @visibleForTesting
  int? get debugCoverageThroughEventId => _messages.coverageThroughEventId;

  Future<void> initMessageDbFromRegister({
    required int lastEventId,
    bool fromFreshSnapshot = true,
    bool applySentOverlays = true,
  }) async {
    final account = _globalStore.getAccount(accountId);
    if (account == null) return;
    final listedDmLatestIds = <String, int>{
      for (final narrow in _listedDmNarrows)
        StoredMessageCodec.dmKeyFromRecipientIds(narrow.allRecipientIds):
          ?recentDmConversationsView.map[narrow],
    };
    await _messages.initMessageDbFromRegister(
      writer: _globalStore._backend.messageDbWriterForAccount(accountId),
      accountId: accountId,
      realmUrl: account.realmUrl,
      userId: selfUserId,
      queueId: queueId,
      lastEventId: lastEventId,
      listedDmLatestIds: listedDmLatestIds,
      fromFreshSnapshot: fromFreshSnapshot,
      applySentOverlays: applySentOverlays,
    );
  }

  Future<void> initMessageDbFromPersisted({
    required int ackEventId,
    bool eventLogSkipped = false,
    Map<int, int> replayedRemoveReadMaxEventIds = const {},
    Map<int, int> replayedStarredAddMaxEventIds = const {},
    Map<int, int> replayedMentionAddMaxEventIds = const {},
    List<({int origStreamId, int streamId, String topicKey, int eventId, List<int> messageIds})> replayedMovesIntoScope = const [],
  }) async {
    final account = _globalStore.getAccount(accountId);
    if (account == null) return;
    await _messages.initMessageDbFromPersisted(
      writer: _globalStore._backend.messageDbWriterForAccount(accountId),
      accountId: accountId,
      realmUrl: account.realmUrl,
      userId: selfUserId,
      queueId: queueId,
      ackEventId: ackEventId,
      eventLogSkipped: eventLogSkipped,
      replayedRemoveReadMaxEventIds: replayedRemoveReadMaxEventIds,
      replayedStarredAddMaxEventIds: replayedStarredAddMaxEventIds,
      replayedMentionAddMaxEventIds: replayedMentionAddMaxEventIds,
      replayedMovesIntoScope: replayedMovesIntoScope,
    );
  }

  Future<void> initPendingMarkReadOnly({
    required bool fromFreshSnapshot,
    bool applySentOverlays = true,
    Map<int, int> replayedRemoveReadMaxEventIds = const {},
    Map<int, int> replayedStarredAddMaxEventIds = const {},
    Map<int, int> replayedMentionAddMaxEventIds = const {},
    List<({int origStreamId, int streamId, String topicKey, int eventId, List<int> messageIds})> replayedMovesIntoScope = const [],
  }) async {
    final account = _globalStore.getAccount(accountId);
    if (account == null) return;
    await _messages.initPendingMarkReadOnly(
      writer: _globalStore._backend.messageDbWriterForAccount(accountId),
      accountId: accountId,
      fromFreshSnapshot: fromFreshSnapshot,
      applySentOverlays: applySentOverlays,
      persistedQueueId: fromFreshSnapshot ? null : queueId,
      hasExistingDatabase: _globalStore._backend.hasExistingMessageDatabase,
      replayedRemoveReadMaxEventIds: replayedRemoveReadMaxEventIds,
      replayedStarredAddMaxEventIds: replayedStarredAddMaxEventIds,
      replayedMentionAddMaxEventIds: replayedMentionAddMaxEventIds,
      replayedMovesIntoScope: replayedMovesIntoScope,
    );
  }

  @visibleForTesting
  void debugSetCoverageEnabled(bool value) => _messages.debugSetCoverageEnabled(value);

  FetchTicket openFetchTicket({int? channelId}) =>
    _messages.openFetchTicket(channelId: channelId);

  void closeFetchTicket(FetchTicket ticket) => _messages.closeFetchTicket(ticket);

  ({int? dmLatestKnownId, int? firstUnreadId}) _localWindowHints(Narrow narrow, Anchor anchor) {
    final dmLatestKnownId =
      narrow is DmNarrow && _listedDmNarrows.contains(narrow)
        ? recentDmConversationsView.map[narrow]
        : null;
    int? firstUnreadId;
    if (anchor == AnchorCode.firstUnread && !unreads.oldUnreadsMissing) {
      firstUnreadId = switch (narrow) {
        TopicNarrow(:final channelId, :final topic) =>
          unreads.streams[channelId]?[topic]?.firstOrNull,
        ChannelNarrow(:final channelId) => () {
          int? minId;
          final byTopic = unreads.streams[channelId];
          if (byTopic != null) {
            for (final entry in byTopic.entries) {
              if (!isTopicVisibleInChannel(channelId, entry.key)) continue;
              final id = entry.value.firstOrNull;
              if (id != null && (minId == null || id < minId)) minId = id;
            }
          }
          return minId;
        }(),
        DmNarrow() => unreads.dms[narrow]?.firstOrNull,
        _ => null,
      };
    }
    return (dmLatestKnownId: dmLatestKnownId, firstUnreadId: firstUnreadId);
  }

  LocalWindow? localWindow(
    Narrow narrow,
    Anchor anchor,
    int before,
    int after, {
    required bool afterFailure,
  }) {
    final hints = _localWindowHints(narrow, anchor);
    return _messages.localWindow(
      narrow,
      anchor,
      before,
      after,
      afterFailure: afterFailure,
      firstUnreadId: hints.firstUnreadId,
      oldUnreadsMissing: unreads.oldUnreadsMissing,
      dmLatestKnownId: hints.dmLatestKnownId,
    );
  }

  bool hasLiveLocalPaginationCoverage(
    Narrow narrow, {
    required int anchorId,
    required bool older,
  }) {
    final hints = _localWindowHints(narrow, AnchorCode.newest);
    return _messages.hasLiveLocalPaginationCoverage(
      narrow,
      anchorId: anchorId,
      older: older,
      dmLatestKnownId: hints.dmLatestKnownId,
    );
  }

  Future<LocalWindow?> localWindowAsync(
    Narrow narrow,
    Anchor anchor,
    int before,
    int after, {
    required bool afterFailure,
  }) {
    final hints = _localWindowHints(narrow, anchor);
    return _messages.localWindowAsync(
      narrow,
      anchor,
      before,
      after,
      afterFailure: afterFailure,
      firstUnreadId: hints.firstUnreadId,
      oldUnreadsMissing: unreads.oldUnreadsMissing,
      isUnreadFromStore: unreads.isUnread,
      dmLatestKnownId: hints.dmLatestKnownId,
    );
  }

  /// Reconcile a batch of just-fetched messages with the store,
  /// mutating the list.
  ///
  /// This is called after a [getMessages] request to report the result
  /// to the store.
  ///
  /// The list entries may be replaced by a different [Message] object
  /// with the same [Message.id], or omitted if deleted or purged since
  /// [ticket] was opened, and the store will also be updated.
  ///
  /// The list entries may be mutated to remove
  /// [Message.matchContent] and [Message.matchTopic]
  /// (since these are appropriate for search views but not the central store).
  /// The values of those fields should therefore be captured,
  /// as needed for search, before this is called.
  void reconcileMessages(
    List<Message> messages, {
    FetchTicket? ticket,
    FetchCoverageRequest? coverageRequest,
    MessageListView? requester,
    List<Map<String, dynamic>>? rawMessages,
  }) {
    _messages.reconcileMessages(
      messages,
      ticket: ticket,
      coverageRequest: coverageRequest,
      requester: requester,
      rawMessages: rawMessages,
    );
    // TODO(#649) notify [unreads] of the just-fetched messages
    // TODO(#650) notify [recentDmConversationsView] of the just-fetched messages
  }

  /// Prefetch messages around [messageId] in [narrow] so the notified
  /// conversation is available offline. Never throws.
  Future<void> prefetchNotificationMessages({
    required SendableNarrow narrow,
    required int messageId,
    Future<void>? abortTrigger,
  }) async {
    await _prefetchNotificationMessagesInternal(
      narrow: narrow,
      messageId: messageId,
      abortTrigger: abortTrigger,
    );
  }

  Future<({bool completed, bool networkFailed})> _prefetchNotificationMessagesInternal({
    required SendableNarrow narrow,
    required int messageId,
    Future<void>? abortTrigger,
  }) async {
    if (_disposed) return (completed: false, networkFailed: true);
    final outcome = await _messages.prefetchNotificationMessages(
      narrow: narrow,
      messageId: messageId,
      abortTrigger: abortTrigger,
    );
    if (!_disposed && outcome.messages.isNotEmpty) {
      recentSenders.handleMessages(outcome.messages); // TODO(#824)
    }
    if (_disposed) return (completed: false, networkFailed: true);
    return (completed: outcome.completed, networkFailed: outcome.networkFailed);
  }

  bool _isStreamTopicNotifiable(int streamId, TopicName topic) {
    if (!isTopicVisible(streamId, topic)) return false;
    if (topicVisibilityPolicy(streamId, topic) == UserTopicVisibilityPolicy.followed) {
      return true;
    }
    final sub = subscriptions[streamId];
    return sub != null
      && (sub.pushNotifications ?? userSettings.enableStreamPushNotifications);
  }

  /// Prefetch conversation context around newly received unread notifiable
  /// [MessageEvent]s so live events never leave a 1-message island without
  /// surrounding context offline.
  Future<void> prefetchNotifiableEventMessages(
    Iterable<Message> eventMessages, {
    bool Function()? shouldContinue,
  }) async {
    if (_disposed || !dbActive || !connectivityMonitor.hasConnectivity) return;
    if (shouldContinue != null && !shouldContinue()) return;

    final byKey = <String, ({SendableNarrow narrow, int messageId})>{};
    for (final message in eventMessages) {
      if (message.flags.contains(MessageFlag.read)) continue;
      SendableNarrow? narrow;
      switch (message) {
        case DmMessage():
          final dmNarrow = DmNarrow.ofMessage(message, selfUserId: selfUserId);
          if (!shouldMuteDmConversation(dmNarrow)) {
            narrow = dmNarrow;
          }
        case StreamMessage():
          final channel = streams[message.streamId];
          if (channel == null || !selfHasContentAccess(channel)) continue;
          final isMentionOrAlert = message.flags.any(
            (flag) => flag.isMentionFlag || flag == MessageFlag.hasAlertWord);
          if (isMentionOrAlert || _isStreamTopicNotifiable(message.streamId, message.topic)) {
            narrow = TopicNarrow.ofMessage(message);
          }
      }
      if (narrow == null) continue;
      final key = coverageKey(narrow);
      if (key == null) continue;
      final prev = byKey[key];
      if (prev == null || message.id > prev.messageId) {
        byKey[key] = (narrow: narrow, messageId: message.id);
      }
    }
    if (byKey.isEmpty) return;

    for (final entry in byKey.values) {
      if (_disposed || !dbActive || !connectivityMonitor.hasConnectivity) return;
      if (shouldContinue != null && !shouldContinue()) return;
      if (await _messages.isNotificationAlreadyCovered(entry.narrow, entry.messageId)) {
        continue;
      }
      if (_disposed || !dbActive || !connectivityMonitor.hasConnectivity) return;
      if (shouldContinue != null && !shouldContinue()) return;
      final outcome = await _prefetchNotificationMessagesInternal(
        narrow: entry.narrow,
        messageId: entry.messageId,
      );
      if (outcome.networkFailed) return;
    }
  }

  /// Maximum number of uncovered unread notifiable conversations prefetched on
  /// connect or event-stream recovery.
  static const int kMaxUnreadNotificationPrefetches = 20;

  static const int _maxUnreadNotificationCandidatesToCheck = 100;

  bool _prefetchingUnreadNotifications = false;

  /// Prefetch up to [kMaxUnreadNotificationPrefetches] recent uncovered
  /// pending/active notifications and unread DMs, @-mentions, and
  /// followed/push-enabled topics so notifications missed while poorly
  /// connected (or received on iOS) are readable with context offline.
  Future<void> maybePrefetchUnreadNotifications({
    bool Function()? shouldContinue,
    Future<void>? abortTrigger,
  }) async {
    if (_disposed || !dbActive || _prefetchingUnreadNotifications) return;
    if (shouldContinue != null && !shouldContinue()) return;
    if (!connectivityMonitor.hasConnectivity) return;

    _prefetchingUnreadNotifications = true;
    try {
      final rawCandidates = <({
        SendableNarrow narrow,
        int targetMessageId,
        int sortMessageId,
        int priority,
      })>[];

      for (final pending in _globalStore._pendingNotificationPrefetchesForAccount(accountId)) {
        rawCandidates.add((
          narrow: pending.narrow,
          targetMessageId: pending.messageId,
          sortMessageId: pending.messageId,
          priority: 2,
        ));
      }

      if (defaultTargetPlatform == TargetPlatform.android) {
        final activeTargets =
          await AndroidNotificationDisplayManager.activeNotificationTargetsForAccount(account);
        if (_disposed || !dbActive || !connectivityMonitor.hasConnectivity) return;
        if (shouldContinue != null && !shouldContinue()) return;
        for (final active in activeTargets) {
          rawCandidates.add((
            narrow: active.narrow,
            targetMessageId: active.messageId,
            sortMessageId: active.messageId,
            priority: 1,
          ));
        }
      }

      for (final MapEntry(key: dmNarrow, value: messageIds) in unreads.dms.entries) {
        if (messageIds.isEmpty || shouldMuteDmConversation(dmNarrow)) continue;
        final latestId = messageIds.last;
        rawCandidates.add((
          narrow: dmNarrow,
          targetMessageId: latestId,
          sortMessageId: latestId,
          priority: 0,
        ));
      }

      for (final MapEntry(key: streamId, value: topics) in unreads.streams.entries) {
        final channel = streams[streamId];
        if (channel == null || !selfHasContentAccess(channel)) continue;
        for (final MapEntry(key: topic, value: messageIds) in topics.entries) {
          if (messageIds.isEmpty) continue;
          int latestMentionIndex = -1;
          if (unreads.mentions.isNotEmpty) {
            for (int i = messageIds.length - 1; i >= 0; i--) {
              if (unreads.mentions.contains(messageIds[i])) {
                latestMentionIndex = i;
                break;
              }
            }
          }
          final isFollowedOrPush = _isStreamTopicNotifiable(streamId, topic);
          if (latestMentionIndex != -1) {
            final mentionId = messageIds[latestMentionIndex];
            final latestId = messageIds.last;
            final targetId = (messageIds.length - 1 - latestMentionIndex) < kNotificationPrefetchBefore
              ? latestId
              : mentionId;
            final sortId = isFollowedOrPush ? latestId : mentionId;
            rawCandidates.add((
              narrow: TopicNarrow(streamId, topic),
              targetMessageId: targetId,
              sortMessageId: sortId,
              priority: 0,
            ));
          } else if (isFollowedOrPush) {
            final latestId = messageIds.last;
            rawCandidates.add((
              narrow: TopicNarrow(streamId, topic),
              targetMessageId: latestId,
              sortMessageId: latestId,
              priority: 0,
            ));
          }
        }
      }

      if (rawCandidates.isEmpty) return;
      rawCandidates.sort((a, b) {
        final byPriority = b.priority.compareTo(a.priority);
        if (byPriority != 0) return byPriority;
        return b.sortMessageId.compareTo(a.sortMessageId);
      });

      final candidates = <({
        String key,
        SendableNarrow narrow,
        int targetMessageId,
      })>[];
      final acceptedTargetsByKey = <String, List<int>>{};
      for (final c in rawCandidates) {
        final key = coverageKey(c.narrow);
        if (key == null) continue;
        final existingTargets = acceptedTargetsByKey[key];
        if (existingTargets != null && existingTargets.any((t) =>
              t >= c.targetMessageId
              && (t - c.targetMessageId) < kNotificationPrefetchBefore)) {
          continue;
        }
        (acceptedTargetsByKey[key] ??= []).add(c.targetMessageId);
        candidates.add((
          key: key,
          narrow: c.narrow,
          targetMessageId: c.targetMessageId,
        ));
      }

      int checkedCandidates = 0;
      int attemptedFetches = 0;
      for (final candidate in candidates) {
        if (checkedCandidates >= _maxUnreadNotificationCandidatesToCheck) return;
        if (_disposed || !dbActive || !connectivityMonitor.hasConnectivity) return;
        if (shouldContinue != null && !shouldContinue()) return;
        checkedCandidates++;
        if (await _messages.isNotificationAlreadyCovered(
              candidate.narrow, candidate.targetMessageId)) {
          _globalStore._clearPendingNotificationPrefetch(
            accountId, candidate.key, candidate.targetMessageId);
          continue;
        }
        if (_disposed || !dbActive || !connectivityMonitor.hasConnectivity) return;
        if (shouldContinue != null && !shouldContinue()) return;
        attemptedFetches++;
        final outcome = await _prefetchNotificationMessagesInternal(
          narrow: candidate.narrow,
          messageId: candidate.targetMessageId,
          abortTrigger: abortTrigger,
        );
        if (_disposed || !dbActive) return;
        if (shouldContinue != null && !shouldContinue()) return;
        if (outcome.completed) {
          _globalStore._clearPendingNotificationPrefetch(
            accountId, candidate.key, candidate.targetMessageId);
        } else if (outcome.networkFailed) {
          // Stop early if the network prefetch failed (e.g. connection dropped).
          return;
        }
        if (attemptedFetches >= kMaxUnreadNotificationPrefetches) return;
      }
    } finally {
      _prefetchingUnreadNotifications = false;
    }
  }

  @protected
  @override
  MessageStore get messageStore => _messages;
  final MessageStoreImpl _messages;

  final Unreads unreads;

  final RecentDmConversationsView recentDmConversationsView;

  final Set<DmNarrow> _listedDmNarrows;

  final RecentSenders recentSenders;

  //|//////////////////////////////
  // Other digests of data.

  final AutocompleteViewManager autocompleteViewManager = AutocompleteViewManager();

  // End of data.
  //|//////////////////////////////////////////////////////////////

  /// Called when the app is reassembled during debugging, e.g. for hot reload.
  ///
  /// This will redo from scratch any computations we can, such as parsing
  /// message contents.  It won't repeat network requests.
  void reassemble() {
    _messages.reassemble();
    autocompleteViewManager.reassemble();
  }

  /// Whether [dispose] has been called.
  ///
  /// A store gets disposed when it's replaced by a new one for the same account
  /// (for example on reloading the account's data from the server),
  /// or when the account is logged out.
  /// Code that awaits something and then uses the store,
  /// such as a retry loop, can check this to stop instead.
  bool get disposed => _disposed;
  bool _disposed = false;

  @override
  void dispose() {
    assert(!_disposed);
    final sendsSettled = _messages.inFlightSendsSettled;
    recentDmConversationsView.dispose();
    unreads.dispose();
    _messages.dispose();
    presence.dispose();
    typingStatus.dispose();
    typingNotifier.dispose();
    pushDevices.dispose();
    if (updateMachine case final um? when !um._disposed) {
      um.dispose();
    }
    if (sendsSettled == null) {
      connection.close();
    } else {
      // Let in-flight sends finish so a replaced store doesn't abort
      // an outgoing message HTTP request mid-flight.
      unawaited(sendsSettled
          .timeout(const Duration(seconds: 10), onTimeout: () {})
          .whenComplete(connection.close));
    }
    _disposed = true;
    super.dispose();
  }

  /// Whether the events being handled are stored ones, being replayed
  /// to rebuild this store from stored server data.
  ///
  /// There may be thousands of those, so [handleEvent] skips its debug logging.
  bool _replayingEvents = false;
  void _setReplayingEvents(bool value) {
    _replayingEvents = value;
    _messages.setReplayingEvents(value);
  }

  Future<void> handleEvent(Event event) {
    return handleEventBatch([event], lastEventId: null);
  }

  /// Apply a batch of events from the event queue (or a single event from
  /// [handleEvent]), optionally recording [lastEventId] and [rawEvents].
  Future<void> handleEventBatch(
    List<Event> events, {
    required int? lastEventId,
    List<Map<String, Object?>>? rawEvents,
    bool skipTypingEvents = false,
  }) {
    return _handleEventBatch(
      events,
      lastEventId: lastEventId,
      rawEvents: rawEvents,
      skipTypingEvents: skipTypingEvents,
    );
  }

  Future<void> _handleEventBatch(
    List<Event> events, {
    required int? lastEventId,
    List<Map<String, Object?>>? rawEvents,
    bool skipTypingEvents = false,
    Future<bool> Function(MessageDatabase db)? commitEventLogInTxn,
    void Function(EventLogCommitOutcome eventLogOutcome)? onEventLogCommitResult,
  }) async {
    assert(!_disposed);
    final moveMessageIds = <int>[
      if (!_replayingEvents && _messages.dbActive)
        for (final event in events)
          if (event is UpdateMessageEvent && event.moveData != null)
            ...event.messageIds,
    ];
    final beginFuture = _messages.beginEventBatch(
      lastEventId: lastEventId,
      moveMessageIds: moveMessageIds,
    );
    if (beginFuture != null) {
      await beginFuture;
      if (_disposed) {
        _messages.abortEventBatch();
        return;
      }
    }
    for (var i = 0; i < events.length; i++) {
      final event = events[i];
      if (skipTypingEvents && event is TypingEvent) {
        // This may be from long ago, while the app wasn't running;
        // showing it as current would be misleading.
        continue;
      }
      Map<String, Object?>? rawMessageMap;
      List<String>? rawFlags;
      if (event is MessageEvent) {
        final rawEvent = (rawEvents != null && i < rawEvents.length)
          ? rawEvents[i]
          : null;
        final rawMsg = rawEvent?['message'];
        if (rawMsg is Map) {
          rawMessageMap = rawMsg.cast<String, Object?>();
        }
        final rawFlagList = rawEvent?['flags'];
        if (rawFlagList is List) {
          rawFlags = [for (final f in rawFlagList) f.toString()];
        }
      }
      _messages.beginBatchEvent(
        eventId: event.id,
        fromQueuePoll: lastEventId != null,
      );
      try {
        await _dispatchEvent(
          event,
          rawMessageMap: rawMessageMap,
          rawFlags: rawFlags,
        );
        if (_disposed) {
          _messages.abortEventBatch();
          return;
        }
      } catch (e, stackTrace) {
        _messages.abortEventBatch();
        if (_disposed) return;
        Error.throwWithStackTrace(
          _EventHandlingException(cause: e, event: event), stackTrace);
      }
    }
    final finishFuture = _messages.finishEventBatch(commitEventLogInTxn: commitEventLogInTxn);
    if (finishFuture != null) {
      final outcome = await finishFuture;
      onEventLogCommitResult?.call(outcome.eventLogOutcome);
    }
  }

  Future<void> _dispatchEvent(
    Event event, {
    Map<String, Object?>? rawMessageMap,
    List<String>? rawFlags,
  }) async {
    assert(!_disposed);

    switch (event) {
      case HeartbeatEvent():
        assert(_replayingEvents || debugLog("server event: heartbeat"));

      case RealmEmojiEvent():
        assert(_replayingEvents || debugLog("server event: realm_emoji/${event.op}"));
        _emoji.handleRealmEmojiEvent(event);
        notifyListeners();

      case AlertWordsEvent():
        assert(_replayingEvents || debugLog("server event: alert_words"));
        // We don't yet store this data, so there's nothing to update.

      case UserSettingsUpdateEvent():
        assert(_replayingEvents || debugLog("server event: user_settings/update ${event.property?.name ?? '[unrecognized]'}"));
        if (event.property == null) {
          // unrecognized setting; do nothing
          return;
        }
        switch (event.property!) {
          case UserSettingName.twentyFourHourTime:
            userSettings.twentyFourHourTime         = event.value as TwentyFourHourTimeMode;
          case UserSettingName.starredMessageCounts:
            userSettings.starredMessageCounts       = event.value as bool;
          case UserSettingName.displayEmojiReactionUsers:
            userSettings.displayEmojiReactionUsers  = event.value as bool;
          case UserSettingName.emojiset:
            userSettings.emojiset                   = event.value as Emojiset;
          case UserSettingName.webInboxShowChannelFolders:
            userSettings.webInboxShowChannelFolders = event.value as bool;
          case UserSettingName.presenceEnabled:
            userSettings.presenceEnabled            = event.value as bool;
          case UserSettingName.enableStreamPushNotifications:
            userSettings.enableStreamPushNotifications = event.value as bool;
          case UserSettingName.enableFollowedTopicPushNotifications:
            userSettings.enableFollowedTopicPushNotifications = event.value as bool;
        }
        notifyListeners();

      case DeviceEvent():
        assert(_replayingEvents || debugLog("server event: device"));
        pushDevices.handleDeviceEvent(event);
        notifyListeners();

      case CustomProfileFieldsEvent():
        assert(_replayingEvents || debugLog("server event: custom_profile_fields"));
        _realm.handleCustomProfileFieldsEvent(event);
        notifyListeners();

      case UserGroupEvent():
        assert(_replayingEvents || debugLog("server event: user_group/${event.op}"));
        _groups.handleUserGroupEvent(event);
        if (event is UserGroupRemoveEvent) {
          autocompleteViewManager.handleUserGroupRemoveEvent(event);
        } else if (event is UserGroupUpdateEvent) {
          autocompleteViewManager.handleUserGroupUpdateEvent(event);
        }
        _messages.handleChannelAccessMaybeChanged(null);
        notifyListeners();

      case RealmUserAddEvent():
        assert(_replayingEvents || debugLog("server event: realm_user/add"));
        _users.handleRealmUserEvent(event);
        notifyListeners();

      case RealmUserRemoveEvent():
        assert(_replayingEvents || debugLog("server event: realm_user/remove"));
        _users.handleRealmUserEvent(event);
        autocompleteViewManager.handleRealmUserRemoveEvent(event);
        notifyListeners();

      case RealmUserUpdateEvent():
        assert(_replayingEvents || debugLog("server event: realm_user/update"));
        _groups.handleRealmUserUpdateEvent(event);
        _realm.handleRealmUserUpdateEvent(event);
        _users.handleRealmUserEvent(event);
        autocompleteViewManager.handleRealmUserUpdateEvent(event);
        if (event.userId == selfUserId) {
          _messages.handleChannelAccessMaybeChanged(null);
        }
        notifyListeners();

      case SavedSnippetsEvent():
        assert(_replayingEvents || debugLog('server event: saved_snippets/${event.op}'));
        _savedSnippets.handleSavedSnippetsEvent(event);
        notifyListeners();

      case ChannelEvent():
        assert(_replayingEvents || debugLog("server event: stream/${event.op}"));
        if (event is ChannelDeleteEvent) {
          _messages.handleChannelDeleteEvent(event);
        }
        _channels.handleChannelEvent(event);
        if (event is ChannelCreateEvent) {
          _messages.handleChannelCreateEvent(event);
        } else if (event is ChannelDeleteEvent) {
          autocompleteViewManager.handleChannelDeleteEvent(event);
        } else if (event is ChannelUpdateEvent) {
          _messages.handleChannelAccessMaybeChanged([event.streamId]);
          if (event.property == ChannelPropertyName.messageRetentionDays) {
            _messages.handleChannelRetentionChanged(event.streamId);
          }
          autocompleteViewManager.handleChannelUpdateEvent(event);
        }
        notifyListeners();

      case SubscriptionEvent():
        assert(_replayingEvents || debugLog("server event: subscription/${event.op}"));
        if (event is SubscriptionRemoveEvent) {
          _messages.handleSubscriptionRemoveEvent(event);
        }
        if (event is SubscriptionUpdateEvent) {
          _messages.handleSubscriptionUpdateEvent(event);
        }
        // Update _channels last, so other handlers can compare to the old value.
        _channels.handleSubscriptionEvent(event);
        // After _channels, so message lists see the new subscriptions.
        _messages.handleSubscriptionEvent(event);
        if (event is SubscriptionRemoveEvent) {
          _messages.handleChannelAccessMaybeChanged(event.channelIds);
        }
        notifyListeners();

      case ChannelFolderEvent():
        assert(_replayingEvents || debugLog("server event: channel_folder/${event.op}"));
        _channels.handleChannelFolderEvent(event);
        break;

      case UserStatusEvent():
        assert(_replayingEvents || debugLog("server event: user_status"));
        _users.handleUserStatusEvent(event);
        notifyListeners();

      case UserTopicEvent():
        assert(_replayingEvents || debugLog("server event: user_topic"));
        _messages.handleUserTopicEvent(event);
        // Update _channels last, so other handlers can compare to the old value.
        _channels.handleUserTopicEvent(event);
        notifyListeners();

      case MessageEvent():
        assert(_replayingEvents || debugLog("server event: message ${jsonEncode(event.message.toJson())}"));
        // Assert against malformed events that might be created in test code.
        assert(event.message.matchContent == null);
        assert(event.message.matchTopic == null);

        _messages.handleMessageEvent(
          event,
          rawMessageMap: rawMessageMap,
          rawFlags: rawFlags,
        );
        unreads.handleMessageEvent(event);
        recentDmConversationsView.handleMessageEvent(event);
        recentSenders.handleMessage(event.message); // TODO(#824)
        topics.handleMessageEvent(event);
        // When adding anything here (to handle [MessageEvent]),
        // it probably belongs in [reconcileMessages] too.

      case UpdateMessageEvent():
        assert(_replayingEvents || debugLog("server event: update_message ${event.messageId}"));
        _messages.handleUpdateMessageEvent(event);
        unreads.handleUpdateMessageEvent(event);
        topics.handleUpdateMessageEvent(event);

      case DeleteMessageEvent():
        assert(_replayingEvents || debugLog("server event: delete_message ${event.messageIds}"));
        bool shouldNotify = false;
        // This should be called before [_messages.handleDeleteMessageEvent(event)],
        // as we need to know about each message for [event.messageIds],
        // specifically, their `senderId`s. By calling this after the
        // aforementioned line, we'll lose reference to those messages.
        recentSenders.handleDeleteMessageEvent(event, messages);
        shouldNotify |= _messages.handleDeleteMessageEvent(event);
        unreads.handleDeleteMessageEvent(event);
        if (shouldNotify) notifyListeners();

      case UpdateMessageFlagsEvent():
        assert(_replayingEvents || debugLog("server event: update_message_flags/${event.op} ${event.flag.toJson()}"));
        bool shouldNotify = false;
        shouldNotify |= _messages.handleUpdateMessageFlagsEvent(event);
        unreads.handleUpdateMessageFlagsEvent(event);
        if (shouldNotify) notifyListeners();

      case SubmessageEvent():
        assert(_replayingEvents || debugLog("server event: submessage ${event.content}"));
        _messages.handleSubmessageEvent(event);

      case TypingEvent():
        assert(_replayingEvents || debugLog("server event: typing/${event.op} ${event.messageType}"));
        typingStatus.handleTypingEvent(event);

      case PresenceEvent():
        assert(_replayingEvents || debugLog("server event: presence ${event.userId}"));
        // TODO(#1618) handle
        break;

      case ReactionEvent():
        assert(_replayingEvents || debugLog("server event: reaction/${event.op}"));
        _messages.handleReactionEvent(event);

      case MutedUsersEvent():
        assert(_replayingEvents || debugLog("server event: muted_users"));
        _messages.handleMutedUsersEvent(event);
        // Update _users last, so other handlers can compare to the old value.
        _users.handleMutedUsersEvent(event);
        notifyListeners();

      case UnexpectedEvent():
        assert(_replayingEvents || debugLog("server event: ${jsonEncode(event.toJson())}")); // TODO log better
    }
  }

  @override
  String toString() => '${objectRuntimeType(this, 'PerAccountStore')}#${shortHash(this)}';
}

/// A [GlobalStoreBackend] that uses a live, persistent local database.
///
/// Used as part of a [LiveGlobalStore].
/// The underlying data store is an [AppDatabase] corresponding to a
/// SQLite database file in the app's persistent storage on the device.
class LiveGlobalStoreBackend implements GlobalStoreBackend {
  LiveGlobalStoreBackend._({
    required this._db,
    Future<MessageDatabase> Function()? openMessageDb,
  }) : _openMessageDb = openMessageDb ?? _defaultOpenMessageDb;

  @visibleForTesting
  factory LiveGlobalStoreBackend.forTesting({
    required AppDatabase db,
    required Future<MessageDatabase> Function() openMessageDb,
  }) => LiveGlobalStoreBackend._(db: db, openMessageDb: openMessageDb);

  final AppDatabase _db;
  final Future<MessageDatabase> Function() _openMessageDb;

  MessageDatabase? _messageDb;
  Future<MessageDatabase>? _openingMessageDb;
  bool _closed = false;
  final Map<int, MessageDbWriter> _messageDbWriters = {};

  @override
  MessageDbWriter messageDbWriterForAccount(int accountId) {
    return _messageDbWriters[accountId] ??= MessageDbWriter(
      accountId: accountId,
      openDb: _getMessageDb,
    );
  }

  static Future<MessageDatabase> _defaultOpenMessageDb() async {
    final file = await messageDatabaseFile();
    // Exclude the directory before SQLite can create any files in it. The WAL
    // can contain message bodies not yet checkpointed into the database.
    await LiveGlobalStore._maybeDisableOsBackup(file.parent);
    final db = MessageDatabase.openFile(file);
    try {
      await db.customSelect('SELECT 1').get();
    } catch (_) {
      await db.close().catchError((_) {});
      rethrow;
    }
    return db;
  }

  Future<MessageDatabase> _getMessageDb() async {
    if (_messageDb case final db?) return db;
    final pending = _openingMessageDb ??= _openMessageDb().then((db) {
      if (_closed) {
        unawaited(db.close().catchError((_) {}));
        throw StateError('LiveGlobalStoreBackend is closed');
      }
      _messageDb = db;
      return db;
    }, onError: (Object error, StackTrace stackTrace) {
      _openingMessageDb = null;
      throw error;
    });
    return pending;
  }

  Future<void> _closeMessageDb() async {
    _closed = true;
    final db = _messageDb;
    _messageDb = null;
    if (db != null) {
      await db.close().catchError((_) {});
    }
  }

  @override
  Future<void> doUpdateGlobalSettings(GlobalSettingsCompanion data) async {
    final rowsAffected = await _db.update(_db.globalSettings).write(data);
    assert(rowsAffected == 1);
  }

  @override
  Future<void> doSetBoolGlobalSetting(BoolGlobalSetting setting, bool? value) async {
    if (value == null) {
      final query = _db.delete(_db.boolGlobalSettings)
        ..where((r) => r.name.equals(setting.name));
      await query.go();
    } else {
      await _db.into(_db.boolGlobalSettings).insertOnConflictUpdate(
        BoolGlobalSettingRow(name: setting.name, value: value));
    }
  }

  @override
  Future<void> doSetIntGlobalSetting(IntGlobalSetting setting, int? value) async {
    if (value == null) {
      await (_db.delete(_db.intGlobalSettings)
        ..where((r) => r.name.equals(setting.name))
      ).go();
    } else {
      await _db.into(_db.intGlobalSettings).insertOnConflictUpdate(
        IntGlobalSettingRow(name: setting.name, value: value));
    }
  }

  @override
  Future<PushKey> doInsertPushKey(PushKeysCompanion data) async {
    await _db.createPushKey(data); // TODO(log): db errors
    return await (_db.select(_db.pushKeys) // TODO perhaps put this logic in AppDatabase
      ..where((a) => a.pushKeyId.equals(data.pushKeyId.value))
    ).getSingle();
  }

  @override
  Future<void> doUpdatePushKey(int pushKeyId, PushKeysCompanion data) async {
    final rowsAffected = await (_db.update(_db.pushKeys)
      ..where((a) => a.pushKeyId.equals(pushKeyId))
    ).write(data);
    assert(rowsAffected == 1);
  }

  @override
  Future<void> doRemovePushKey(int pushKeyId) async {
    final rowsAffected = await (_db.delete(_db.pushKeys)
      ..where((a) => a.pushKeyId.equals(pushKeyId))
    ).go();
    assert(rowsAffected == 1);
  }

  @override
  Future<bool> doStoreServerSnapshot(ServerSnapshot snapshot, {
    required Uint8List data,
  }) async {
    final msgDb = await _getMessageDb();
    final accountRow = await (_db.selectOnly(_db.accounts)
      ..addColumns([_db.accounts.id])
      ..where(_db.accounts.id.equals(snapshot.accountId))
    ).getSingleOrNull();
    if (accountRow == null) return false;
    return msgDb.storeServerSnapshot(snapshot, data: data);
  }

  @override
  Future<bool> commitServerEventsInMessageDbTxn(
    MessageDatabase db,
    int accountId, {
    required String queueId,
    required int lastEventId,
    required Uint8List? data,
    required bool truncate,
  }) {
    if (truncate) {
      return db.truncateServerEventLogInTxn(
        accountId,
        queueId: queueId,
        lastEventId: lastEventId,
      );
    }
    return db.appendServerEventsInTxn(
      accountId,
      queueId: queueId,
      lastEventId: lastEventId,
      data: data,
    );
  }

  @override
  Future<bool> hasExistingMessageDatabase() async {
    if (_messageDb != null) return true;
    final dbFile = await messageDatabaseFile(createDir: false);
    return dbFile.exists();
  }

  @override
  Future<void> doWipeAllMessageCache() async {
    final dbFile = await messageDatabaseFile(createDir: false);
    if (_messageDb == null && !await dbFile.exists()) return;
    final msgDb = await _getMessageDb();
    await msgDb.wipeAllMessageCache();
  }

  @override
  Future<bool> doAppendServerEvents(int accountId, {
    required String queueId,
    required int lastEventId,
    required Uint8List? data,
  }) async {
    final msgDb = await _getMessageDb();
    return msgDb.appendServerEvents(accountId,
      queueId: queueId, lastEventId: lastEventId, data: data);
  }

  @override
  Future<bool> doTruncateServerEventLog(int accountId, {
    required String queueId,
    required int lastEventId,
  }) async {
    final msgDb = await _getMessageDb();
    return msgDb.truncateServerEventLog(accountId,
      queueId: queueId, lastEventId: lastEventId);
  }

  @override
  Future<ServerSnapshotInfo?> doLoadServerSnapshotInfo(int accountId) async {
    final msgDb = await _getMessageDb();
    return msgDb.loadServerSnapshotInfo(accountId);
  }

  @override
  Future<ServerData?> doLoadServerData(int accountId, {
    bool includeEventBatches = true,
  }) async {
    final msgDb = await _getMessageDb();
    return msgDb.loadServerData(accountId,
      includeEventBatches: includeEventBatches);
  }

  @override
  Future<void> doClearServerData(int accountId) async {
    final msgDb = await _getMessageDb();
    await msgDb.clearServerData(accountId);
  }
}

/// A [GlobalStore] that uses a live server and live, persistent local database.
///
/// The underlying data store is an [AppDatabase] corresponding to a SQLite
/// database file in the app's persistent storage on the device.
///
/// The per-account stores will use a live [ApiConnection],
/// and will have an associated [UpdateMachine].
class LiveGlobalStore extends GlobalStore {
  LiveGlobalStore._({
    required LiveGlobalStoreBackend super.backend,
    required super.globalSettings,
    required super.boolGlobalSettings,
    required super.intGlobalSettings,
    required super.accounts,
    required super.pushKeys,
  });

  @override
  ApiConnection apiConnection({
      required Uri realmUrl, required int? zulipFeatureLevel,
      String? email, String? apiKey}) {
    return ApiConnection.live(
      realmUrl: realmUrl, zulipFeatureLevel: zulipFeatureLevel,
      email: email, apiKey: apiKey);
  }

  // We keep the API simple and synchronous for the bulk of the app's code
  // by doing this loading up front before constructing a [GlobalStore].
  static Future<GlobalStore> load() async {
    // Loading this data takes roughly 80-100ms (measured on a Pixel 8).
    // That's only a small increment on the time spent loading server data,
    // so we don't worry about optimizing it further.
    // The server data we keep locally between runs (#477) is much more data,
    // so it isn't loaded here; [UpdateMachine.load] reads it for each account
    // when needed.  If this part gets slow, we could try doing these queries
    // in parallel, or deferring some to be concurrent with loading server data.
    final stopwatch = Stopwatch()..start();
    final file = await _dbFile();
    final db = AppDatabase(NativeDatabase.createInBackground(file,
      setup: setupDatabaseConnection));
    try {
      final t1 = stopwatch.elapsed;
      final globalSettings = await db.getGlobalSettings();
      final t2 = stopwatch.elapsed;
      final boolGlobalSettings = await db.getBoolGlobalSettings();
      final t3 = stopwatch.elapsed;
      final intGlobalSettings = await db.getIntGlobalSettings();
      final t4 = stopwatch.elapsed;
      final accounts = await db.select(db.accounts).get();
      final t5 = stopwatch.elapsed;
      final pushKeys = await db.select(db.pushKeys).get();
      final t6 = stopwatch.elapsed;
      if (kProfileMode) {
        String format(Duration d) =>
          "${(d.inMicroseconds / 1000.0).toStringAsFixed(1)}ms";
        profilePrint("db load time ${format(t5)} total: ${format(t1)} init, "
          "${format(t2 - t1)} settings, ${format(t3 - t2)} bool-settings, "
          "${format(t4 - t3)} int-settings, "
          "${format(t5 - t4)} accounts, ${format(t6 - t5)} push keys");
      }

      // Disable OS backups for the database file, see:
      //   https://github.com/zulip/zulip-flutter/issues/2158
      // This comes after the queries above, because it must come after
      // the database file has been created on disk.
      unawaited(_maybeDisableOsBackup(file)); // TODO(log) on error

      final store = LiveGlobalStore._(
        backend: LiveGlobalStoreBackend._(db: db),
        globalSettings: globalSettings,
        boolGlobalSettings: boolGlobalSettings,
        intGlobalSettings: intGlobalSettings,
        accounts: accounts,
        pushKeys: pushKeys,
      );
      return store;
    } catch (_) {
      // A later load may follow, so don't leak this connection and its isolate.
      // Ignore any error from closing, so that the original error propagates.
      await db.close().catchError((_) {}); // TODO(log) on error
      rethrow;
    }
  }

  /// The file path to use for the app database.
  static Future<File> _dbFile() async {
    switch (defaultTargetPlatform) {
      case TargetPlatform.iOS:
        // On iOS, we store the database file in an iOS App Group container.
        return _iosDbFile();

      default:
        // What directory should we use on other platforms?
        //   path_provider's getApplicationSupportDirectory:
        //     on Android, -> Flutter's PathUtils.getFilesDir -> https://developer.android.com/reference/android/content/Context#getFilesDir()
        //       -> empirically /data/data/com.zulipmobile/files/
        //     on Linux, -> "${XDG_DATA_HOME:-~/.local/share}/com.zulip.flutter/"
        //     Both seem reasonable.
        //   path_provider's getApplicationDocumentsDirectory:
        //     on Android, -> Flutter's PathUtils.getDataDirectory -> https://developer.android.com/reference/android/content/Context#getDir(java.lang.String,%20int)
        //       with https://developer.android.com/reference/android/content/Context#MODE_PRIVATE
        //     on Linux, -> `xdg-user-dir DOCUMENTS` -> e.g. ~/Documents
        //     That Linux answer is definitely not a fit.  Harder to tell about Android.
        final dir = await getApplicationSupportDirectory();
        return File(p.join(dir.path, 'zulip.db'));
    }
  }

  /// The file path to use for the app database on iOS.
  ///
  /// When executing on the main Runner Xcode target, it may move the database
  /// file from a directory that's only accessible to Runner target to a
  /// directory in the shared iOS App Group container, if not already copied.
  ///
  /// This move is required for other Xcode targets (e.g.
  /// NotificationService, and in future ShareExtension, etc) to be able to
  /// access the same app database, as they do not have access to the main
  /// Runner target's files because each of them run in a separate
  /// sandbox.
  ///
  /// If the database file is not already in the iOS App Group container when
  /// executing on the NotificationService target, it will throw an exception.
  /// Because it will not have access to the database file in the Runner
  /// target's files and thus it can't move the file.
  ///
  /// Returns a file path in the iOS app group container to use for the app
  /// database.
  static Future<File> _iosDbFile() async {
    assert(defaultTargetPlatform == TargetPlatform.iOS);

    final containerPath = await _getIosAppGroupContainerPath();
    final containerDbFile = File(p.join(containerPath, 'zulip.db'));
    if (await containerDbFile.exists()) {
      assert(debugLog('Database file in iOS app group container '
                      'already exists: $containerDbFile'));
      return containerDbFile;
    }

    if (IosNotificationService.isExecutingInExtension) {
      // The database file hasn't been copied to iOS App Group container yet.
      throw Exception('Database file not found in the iOS App Group '
        'container.');
    }

    // Older versions of the app stored the database file at a different path.
    // Move it from there, if present.
    final nonContainerDbDir = await getApplicationSupportDirectory();
    final nonContainerDbFile = File(p.join(nonContainerDbDir.path, 'zulip.db'));
    if (await nonContainerDbFile.exists()) {
      assert(debugLog('Moving $nonContainerDbFile '
                      'to iOS app group container path: $containerDbFile'));
      // Dart doc for this function says that this function may have problems
      // with moving/renaming files between different filesystems. But I have
      // confirmed that this function is working fine for moving the file
      // to the app group container path on iOS device running iOS 26.3.1 and
      // also on iOS Simulator running iOS 15.5 .
      await nonContainerDbFile.rename(containerDbFile.path);
    }

    return containerDbFile;
  }

  static Future<String> _getIosAppGroupContainerPath() async {
    assert(defaultTargetPlatform == TargetPlatform.iOS);

    // The iOS App Group identifier specified in the Xcode config
    // for both the Runner target and the NotificationService target.
    //
    // This group identifier is used to access the shared directory,
    // across the different targets which are sandboxed from each other.
    // See: https://developer.apple.com/documentation/xcode/configuring-app-groups
    //
    // Generally this identifier should never be changed, because doing so
    // will mean starting from new empty directory, causing the creation of new
    // database from scratch.
    //
    // This should match ZULIP_APP_GROUP_IDENTIFIER in
    // ios/Flutter/Zulip.xcconfig.
    const iosAppGroupIdentifier = 'group.io.codemyriad.chat';

    final containerDbDir = await PathProviderFoundation().getContainerPath(
      appGroupIdentifier: iosAppGroupIdentifier);

    // From the Apple docs for `containerURL(forSecurityApplicationGroupIdentifier:)`
    // which is what `pathProviderFoundation.getContainerPath` calls,
    // this return value will only be null if the group identifier is invalid.
    //   https://developer.apple.com/documentation/foundation/filemanager/containerurl(forsecurityapplicationgroupidentifier:)
    return containerDbDir!;
  }

  /// Excludes an existing file or directory from OS backups.
  ///
  /// It is no-op on platforms other than iOS.
  static Future<void> _maybeDisableOsBackup(FileSystemEntity entity) async {
    switch (defaultTargetPlatform) {
      case TargetPlatform.iOS:
        await IosNativeHostApi().setExcludedFromBackup(entity.path, isDirectory: entity is Directory);

      case TargetPlatform.android:
        // On Android, backups are disabled for all files.
        // See: https://github.com/zulip/zulip-flutter/pull/2160.
        break;

      case TargetPlatform.fuchsia:
      case TargetPlatform.linux:
      case TargetPlatform.macOS:
      case TargetPlatform.windows:
        // Does nothing on these platforms.
        break;
    }
  }

  // The methods that use this should probably all move to [GlobalStoreBackend]
  // and [LiveGlobalStoreBackend] anyway (see comment on the former);
  // so let the latter be the canonical home of the [AppDatabase].
  // This getter just simplifies the transition.
  AppDatabase get _db => (_backend as LiveGlobalStoreBackend)._db;

  @override
  Future<PerAccountStore> doLoadPerAccount(int accountId, {
    required bool allowPersisted,
  }) async {
    final updateMachine = await UpdateMachine.load(this, accountId,
      allowPersisted: allowPersisted);
    return updateMachine.store;
  }

  @override
  Future<Account> doInsertAccount(AccountsCompanion data) async {
    final accountId = await _db.createAccount(data); // TODO(log): db errors
    // We can *basically* predict what the Account will contain
    // based on the AccountsCompanion and the account ID.  But
    // if we did that and then there was some subtle case where we
    // didn't match the database's behavior, that'd be a nasty bug.
    // This isn't a hot path, so just make the extra query.
    return await (_db.select(_db.accounts) // TODO perhaps put this logic in AppDatabase
      ..where((a) => a.id.equals(accountId))
    ).getSingle();
  }

  @override
  Future<void> doUpdateAccount(int accountId, AccountsCompanion data) async {
    final rowsAffected = await (_db.update(_db.accounts)
      ..where((a) => a.id.equals(accountId))
    ).write(data);
    assert(rowsAffected == 1);
  }

  @override
  Future<void> doRemoveAccount(int accountId) async {
    final rowsAffected = await (_db.delete(_db.accounts)
      ..where((a) => a.id.equals(accountId))
    ).go();
    assert(rowsAffected == 1);
    try {
      await (_backend as LiveGlobalStoreBackend)
        .messageDbWriterForAccount(accountId).enqueuePurge();
    } catch (e) {
      assert(debugLog('Error purging message DB for account $accountId: $e'));
    }
  }

  bool _startupOrphansSwept = false;

  /// Sweep orphaned per-account data at interactive app startup.
  ///
  /// Not called from [load] so background isolates (such as FCM push handlers)
  /// never open [MessageDatabase] when no database file exists yet.
  Future<void> sweepStartupOrphans() async {
    if (_startupOrphansSwept) return;
    _startupOrphansSwept = true;
    try {
      await ZulipBinding.instance.imageDiskCache.retainAccounts(accountIds.toSet());
    } catch (e) {
      assert(debugLog('Error sweeping image disk cache orphans: $e'));
    }
    try {
      final dbFile = await messageDatabaseFile(createDir: false);
      if (await dbFile.exists()) {
        await _sweepMessageDbOrphans();
      }
    } catch (e) {
      assert(debugLog('Error checking message DB for orphan sweep: $e'));
    }
  }

  Future<void> _sweepMessageDbOrphans() async {
    try {
      final msgDb = await (_backend as LiveGlobalStoreBackend)._getMessageDb();
      await msgDb.sweepOrphanAccounts(accountIds.toSet());
    } catch (e) {
      assert(debugLog('Error sweeping message DB orphans: $e'));
    }
  }

  @override
  void dispose() {
    unawaited((_backend as LiveGlobalStoreBackend)._closeMessageDb());
    unawaited(_db.close().catchError((_) {}));
    super.dispose();
  }

  @override
  String toString() => '${objectRuntimeType(this, 'LiveGlobalStore')}#${shortHash(this)}';
}

/// A [PerAccountStore] plus an event-polling loop to stay up to date.
class UpdateMachine {
  UpdateMachine.fromInitialSnapshot({
    required PerAccountStore store,
    required InitialSnapshot initialSnapshot,
  }) : this._(store: store, lastEventId: initialSnapshot.lastEventId);

  UpdateMachine._({required this.store, required this.lastEventId}) {
    store.updateMachine = this;
    store._messages.persistedEventBridgeInfo = () => _serverSnapshotStored != null
      ? (queueId: store.queueId, lastEventId: lastEventId)
      : null;
    store._messages.onPermanentMarkReadRejection = () {
      if (_disposed || store.disposed) return;
      store._globalStore._requestMarkReadReconcileReload(store.accountId);
    };
  }

  /// Load data for the given account from the server,
  /// and start an event queue going.
  ///
  /// The account for `accountId` must exist.
  ///
  /// Throws [AccountNotFoundException] if after any async gap
  /// the account has been removed.
  ///
  /// If [allowPersisted] is true, and the account has usable server data
  /// stored on the device (see [ServerSnapshot]),
  /// this instead loads the data from there, and resumes that data's event queue,
  /// without waiting for the server.
  /// Then if the event queue turns out to be gone, or the stored data is
  /// too old or otherwise not worth catching up on through the event queue,
  /// or the events it catches up on call for a fresh snapshot
  /// (see [_requiresFreshSnapshot]),
  /// the store gets replaced through the usual reload path,
  /// as when an event queue expires.
  /// Stored data that's unusable is deleted.
  static Future<UpdateMachine> load(GlobalStore globalStore, int accountId, {
    required bool allowPersisted,
  }) async {
    if (allowPersisted) {
      final updateMachine = await _loadPersisted(globalStore, accountId);
      if (updateMachine != null) return updateMachine;
    }

    final connection = globalStore.apiConnectionFromAccount(
      globalStore.getAccount(accountId)!);

    void stopAndThrowIfNoAccount() {
      final account = globalStore.getAccount(accountId);
      if (globalStore._disposed || account == null) {
        assert(debugLog('Account logged out or GlobalStore disposed during UpdateMachine.load'));
        connection.close();
        throw AccountNotFoundException();
      }
    }

    final stopwatch = Stopwatch()..start();
    final rawInitialSnapshot = BytesBuilder();
    InitialSnapshot? initialSnapshot;
    try {
      initialSnapshot = await _registerQueueWithRetry(connection,
        rawBody: rawInitialSnapshot,
        stopAndThrowIfNoAccount: stopAndThrowIfNoAccount,
        onAttemptFailed: () {
          globalStore.perAccountSync(accountId)?._setEventStreamFailing(true);
        });
    } on ServerVersionNotAllowedException catch (e) {
      // `!` is OK because _registerQueueWithRetry would have thrown a
      // not-ServerVersionNotAllowedException if no account
      final account = globalStore.getAccount(accountId)!;
      if (!e.data.matchesAccount(account)) {
        await globalStore.updateZulipVersionData(accountId, e.data);
      }
      connection.close();
      rethrow;
    }
    if (kProfileMode) {
      profilePrint("initial fetch time: ${stopwatch.elapsed.inMilliseconds}ms");
    }

    final zulipVersionData = ZulipVersionData.fromInitialSnapshot(initialSnapshot);
    // `!` is OK because _registerQueueWithRetry would have thrown if no account
    if (!zulipVersionData.matchesAccount(globalStore.getAccount(accountId)!)) {
      await globalStore.updateZulipVersionData(accountId, zulipVersionData);
      connection.zulipFeatureLevel = zulipVersionData.zulipFeatureLevel;
    }

    // TODO(#668) update realmName and realmIcon on realm update events
    await globalStore.updateRealmData(accountId,
      realmName: initialSnapshot.realmName,
      realmIcon: initialSnapshot.realmIconUrl);

    final store = PerAccountStore.fromInitialSnapshot(
      globalStore: globalStore,
      accountId: accountId,
      connection: connection,
      initialSnapshot: initialSnapshot,
    );
    if (globalStore.settings.getBool(BoolGlobalSetting.messageDatabase)) {
      await store.initMessageDbFromRegister(
        lastEventId: initialSnapshot.lastEventId,
      );
    } else {
      await store.initPendingMarkReadOnly(fromFreshSnapshot: true)
        .timeout(const Duration(seconds: 3), onTimeout: () {});
    }
    if (globalStore.getAccount(accountId) == null) {
      assert(debugLog('Account logged out during UpdateMachine.load'));
      store.dispose();
      throw AccountNotFoundException();
    }
    final updateMachine = UpdateMachine.fromInitialSnapshot(
      store: store, initialSnapshot: initialSnapshot);
    updateMachine._startStoringServerSnapshot(rawInitialSnapshot.takeBytes(),
      lastEventId: initialSnapshot.lastEventId);
    updateMachine.poll();
    unawaited(updateMachine.fetchEmojiData(initialSnapshot.serverEmojiDataUrl));
    unawaited(updateMachine.maybePrefetchUnreadNotifications());
    store.presence.start();
    return updateMachine;
  }

  /// Try loading data for the given account from the server data
  /// stored on the device, and resuming its event queue.
  ///
  /// Returns null if there's no usable stored data;
  /// unusable stored data is deleted.
  ///
  /// Throws [AccountNotFoundException] if after any async gap
  /// the account has been removed.
  static Future<UpdateMachine?> _loadPersisted(GlobalStore globalStore, int accountId) async {
    void throwIfNoAccount() {
      if (globalStore.getAccount(accountId) == null) {
        assert(debugLog('Account logged out during UpdateMachine.load'));
        throw AccountNotFoundException();
      }
    }

    final packageInfo = await ZulipBinding.instance.packageInfo;
    throwIfNoAccount();
    if (packageInfo == null) return null;

    final backend = globalStore._backend;
    ApiConnection? connection;
    PerAccountStore? store;
    try {
      final info = await backend.doLoadServerSnapshotInfo(accountId);
      throwIfNoAccount();
      if (info == null) return null;
      final account = globalStore.getAccount(accountId)!;
      if (info.realmUrl != account.realmUrl.toString()
          || info.userId != account.userId) {
        throw _UnusableServerDataException('account identity mismatch');
      }
      if (info.appVersion != _appVersion(packageInfo)) {
        throw _UnusableServerDataException(
          'stored by app version ${info.appVersion}');
      }

      // If the event log is big, it'd take a while to read and replay,
      // so leave it out, and get a fresh snapshot as soon as possible.
      // Same if it was cut off for being big; see [_appendServerEvents].
      bool skipEventLog = info.eventLogTruncated
        || _isEventLogTooBig(info.eventBatchesSize, snapshotSize: info.snapshotSize);
      // If the data is old, it'd likely take a lot of events to catch up,
      // or the event queue is gone already; so get a fresh snapshot.
      final now = ZulipBinding.instance.utcNow().millisecondsSinceEpoch ~/ 1000;
      bool replaceImmediately = skipEventLog
        || now - info.timestamp > _maxStoredSnapshotAge.inSeconds;

      final data = await backend.doLoadServerData(accountId,
        includeEventBatches: !skipEventLog);
      throwIfNoAccount();
      if (data == null) return null;

      final initialSnapshot = InitialSnapshot.fromJson(
        jsonUtf8Decoder.convert(data.snapshotData) as Map<String, dynamic>);
      if (initialSnapshot.queueId != data.snapshot.queueId) {
        throw _UnusableServerDataException('queue ID mismatch');
      }
      final zulipVersionData = ZulipVersionData.fromInitialSnapshot(initialSnapshot);
      if (!zulipVersionData.matchesAccount(globalStore.getAccount(accountId)!)
          || zulipVersionData.isNotAllowed) {
        throw _UnusableServerDataException('server version mismatch');
      }

      if (_isEventLogTooLong(data.snapshot.lastEventId - initialSnapshot.lastEventId)) {
        skipEventLog = true;
        replaceImmediately = true;
      }
      final eventBatches = <List<Event>>[];
      final replayedRemoveReadMaxEventIds = <int, int>{};
      final replayedStarredAddMaxEventIds = <int, int>{};
      final replayedMentionAddMaxEventIds = <int, int>{};
      final replayedMovesIntoScope = <({int origStreamId, int streamId, String topicKey, int eventId, List<int> messageIds})>[];
      if (!skipEventLog) {
        for (final batch in data.eventBatches) {
          final rawEvents = (jsonUtf8Decoder.convert(batch.data) as List<dynamic>)
            .cast<Map<String, dynamic>>();
          replaceImmediately |= _requiresFreshSnapshot(rawEvents,
            zulipVersion: initialSnapshot.zulipVersion,
            zulipFeatureLevel: initialSnapshot.zulipFeatureLevel);
          final parsedBatch = rawEvents.map(Event.fromJson).toList();
          for (final ev in parsedBatch) {
            if (ev is UpdateMessageFlagsRemoveEvent && ev.flag == MessageFlag.read) {
              for (final id in ev.messages) {
                final prev = replayedRemoveReadMaxEventIds[id];
                if (prev == null || ev.id > prev) {
                  replayedRemoveReadMaxEventIds[id] = ev.id;
                }
              }
            } else if (ev is UpdateMessageFlagsAddEvent && ev.flag == MessageFlag.starred) {
              for (final id in ev.messages) {
                final prev = replayedStarredAddMaxEventIds[id];
                if (prev == null || ev.id > prev) {
                  replayedStarredAddMaxEventIds[id] = ev.id;
                }
              }
            } else if (ev is UpdateMessageFlagsAddEvent && ev.flag.isMentionFlag) {
              for (final id in ev.messages) {
                final prev = replayedMentionAddMaxEventIds[id];
                if (prev == null || ev.id > prev) {
                  replayedMentionAddMaxEventIds[id] = ev.id;
                }
              }
            } else if (ev is UpdateMessageEvent) {
              if (!ev.flags.contains(MessageFlag.read)
                  && ev.flags.any((flag) => flag.isMentionFlag)) {
                final prev = replayedMentionAddMaxEventIds[ev.messageId];
                if (prev == null || ev.id > prev) {
                  replayedMentionAddMaxEventIds[ev.messageId] = ev.id;
                }
              }
              if (ev.moveData != null && ev.messageIds.isNotEmpty) {
                final md = ev.moveData!;
                replayedMovesIntoScope.add((
                  origStreamId: md.origStreamId,
                  streamId: md.newStreamId,
                  topicKey: serverTopicFold(md.newTopic.apiName),
                  eventId: ev.id,
                  messageIds: ev.messageIds,
                ));
              }
            }
          }
          eventBatches.add(parsedBatch);
        }
      }

      connection = globalStore.apiConnectionFromAccount(
        globalStore.getAccount(accountId)!);
      store = PerAccountStore.fromInitialSnapshot(
        globalStore: globalStore,
        accountId: accountId,
        connection: connection,
        initialSnapshot: initialSnapshot,
        startPushDevices: false,
        persisted: true,
      );
      store._setConfirmed(false);
      // Show that the data may be stale, and make the first poll quick.
      // Set this before restoring persisted pending mark-read work so the flush
      // loop stays paused until the first poll catches up (or replaces the store).
      store.isRecoveringEventStream = true;
      // Track the live event cursor during stored event-batch replay so any
      // code inspecting `currentEventCursorInfo` sees the replayed position,
      // and update it to the final persisted cursor when replay finishes.
      int replayEventCursor = initialSnapshot.lastEventId;
      store._messages.currentEventCursorInfo = () {
        final um = store!.updateMachine;
        final baseId = um?.lastEventId ?? replayEventCursor;
        return (
          queueId: store.queueId,
          lastEventId: math.max(baseId, store._messages.dispatchedEventCursorId),
        );
      };
      store._setReplayingEvents(true);
      for (final batch in eventBatches) {
        if (batch.isNotEmpty) {
          replayEventCursor = batch.last.id;
        }
        await store.handleEventBatch(batch, lastEventId: null);
        // Let the UI stay responsive.
        await Future<void>.delayed(Duration.zero);
        throwIfNoAccount();
      }
      store._setReplayingEvents(false);
      replayEventCursor = skipEventLog
        ? initialSnapshot.lastEventId
        : data.snapshot.lastEventId;
      if (globalStore.settings.getBool(BoolGlobalSetting.messageDatabase)) {
        await store.initMessageDbFromPersisted(
          ackEventId: data.snapshot.lastEventId,
          eventLogSkipped: skipEventLog,
          replayedRemoveReadMaxEventIds: replayedRemoveReadMaxEventIds,
          replayedStarredAddMaxEventIds: replayedStarredAddMaxEventIds,
          replayedMentionAddMaxEventIds: replayedMentionAddMaxEventIds,
          replayedMovesIntoScope: replayedMovesIntoScope,
        );
        throwIfNoAccount();
      } else {
        await store.initPendingMarkReadOnly(
          fromFreshSnapshot: false,
          replayedRemoveReadMaxEventIds: replayedRemoveReadMaxEventIds,
          replayedStarredAddMaxEventIds: replayedStarredAddMaxEventIds,
          replayedMentionAddMaxEventIds: replayedMentionAddMaxEventIds,
          replayedMovesIntoScope: replayedMovesIntoScope,
        ).timeout(const Duration(seconds: 3), onTimeout: () {});
        throwIfNoAccount();
      }

      final updateMachine = UpdateMachine._(store: store,
        lastEventId: skipEventLog
          ? initialSnapshot.lastEventId : data.snapshot.lastEventId);
      updateMachine
        .._serverSnapshotStored = Future.value(true)
        .._storedSnapshotLastEventId = initialSnapshot.lastEventId
        .._storedSnapshotSize = info.snapshotSize
        .._storedEventBatchesSize = info.eventBatchesSize
        .._storedEventLogTruncated = info.eventLogTruncated;
      if (replaceImmediately) {
        updateMachine._replaceStoreImmediately = true;
      } else {
        updateMachine._eventQueueUnconfirmed = true;
      }
      updateMachine.poll();
      if (!replaceImmediately) {
        // (If replacing, the replacement store will do these.)
        unawaited(updateMachine.fetchEmojiData(initialSnapshot.serverEmojiDataUrl));
        store.presence.start(pingImmediately: true);
      } else {
        // Still load cached emoji data so Unicode emoji UIs work offline while
        // waiting for the replacement store.
        unawaited(updateMachine._tryLoadCachedEmojiData(initialSnapshot.serverEmojiDataUrl));
      }
      return updateMachine;
    } catch (e) {
      if (store != null) {
        store.dispose();
      } else {
        connection?.close();
      }
      if (e is AccountNotFoundException) rethrow;
      assert(debugLog('Discarding stored server data: $e')); // TODO(log)
      try {
        await backend.doClearServerData(accountId);
      } catch (e) {
        assert(debugLog('Error clearing server data: $e')); // TODO(log)
      }
      throwIfNoAccount();
      return null;
    }
  }

  /// Whether any of [rawEvents], received on the event queue
  /// of a snapshot from a server with [zulipVersion] and [zulipFeatureLevel],
  /// carries data we only get from a fresh snapshot.
  ///
  /// We don't handle these events (see #668),
  /// but a fresh snapshot will have the updated data they're about.
  /// So when one turns up in the events received while the app wasn't running,
  /// a store loaded from stored data should be replaced
  /// as a cold start would have done before we stored data (#477).
  static bool _requiresFreshSnapshot(Iterable<Map<String, dynamic>> rawEvents, {
    required String zulipVersion,
    required int zulipFeatureLevel,
  }) {
    return rawEvents.any((rawEvent) => switch (rawEvent['type']) {
      'realm' => true,
      // The server sends this on every restart, which on some servers
      // (like Zulip Cloud) is often; only a change of version matters.
      // See: https://zulip.com/api/get-events#restart
      'restart' =>
        rawEvent['zulip_version'] != zulipVersion
          || rawEvent['zulip_feature_level'] != zulipFeatureLevel,
      _ => false,
    });
  }

  /// Whether a stored event log with this many events
  /// is too long to be worth replaying.
  ///
  /// The count is by event ID: the last event ID logged,
  /// minus the snapshot's own last event ID.
  ///
  /// [_appendServerEvents] stops storing the log before it gets this long,
  /// and [_loadPersisted] skips it if it is.
  static bool _isEventLogTooLong(int eventCount) {
    return eventCount > (debugMaxStoredEventCount ?? _maxStoredEventCount);
  }

  /// Whether a stored event log of this many bytes,
  /// following a snapshot of [snapshotSize] bytes,
  /// is too big to be worth replaying.
  ///
  /// [_appendServerEvents] stops storing the log before it gets this big,
  /// and [_loadPersisted] skips it if it is.
  static bool _isEventLogTooBig(int size, {required int snapshotSize}) {
    return size > snapshotSize
      && size > (debugMaxStoredEventBatchesSize ?? _maxStoredEventBatchesSize);
  }

  /// The limit on the length of the stored event log;
  /// see [_isEventLogTooLong].
  static const _maxStoredEventCount = 10000;

  /// In debug mode, overrides the limit on the length of the stored event log;
  /// see [_isEventLogTooLong].
  ///
  /// Outside of debug mode, this is always `null` and the setter has no effect.
  static int? get debugMaxStoredEventCount {
    int? result;
    assert(() {
      result = _debugMaxStoredEventCount;
      return true;
    }());
    return result;
  }
  static int? _debugMaxStoredEventCount;
  static set debugMaxStoredEventCount(int? value) {
    assert(() {
      _debugMaxStoredEventCount = value;
      return true;
    }());
  }

  /// The limit on the size of the stored event log,
  /// unless the snapshot is bigger; see [_isEventLogTooBig].
  static const _maxStoredEventBatchesSize = 1 << 20;

  /// In debug mode, overrides the limit on the size of the stored event log;
  /// see [_isEventLogTooBig].
  ///
  /// Outside of debug mode, this is always `null` and the setter has no effect.
  static int? get debugMaxStoredEventBatchesSize {
    int? result;
    assert(() {
      result = _debugMaxStoredEventBatchesSize;
      return true;
    }());
    return result;
  }
  static int? _debugMaxStoredEventBatchesSize;
  static set debugMaxStoredEventBatchesSize(int? value) {
    assert(() {
      _debugMaxStoredEventBatchesSize = value;
      return true;
    }());
  }

  /// If the stored snapshot is older than this,
  /// [load] replaces the store loaded from it right away.
  static const _maxStoredSnapshotAge = Duration(hours: 24);

  final PerAccountStore store;
  int lastEventId;

  bool _disposed = false;

  /// True for a store loaded from stored server data
  /// (see [_loadPersisted]) that should be replaced with one from
  /// a fresh snapshot right away, before polling its event queue.
  bool _replaceStoreImmediately = false;

  /// True for a store loaded from stored server data
  /// (see [_loadPersisted]), until we've received and handled
  /// a first batch of events from its event queue.
  ///
  /// Until then, we don't know whether the server still has the event queue,
  /// at the stored [lastEventId], or whether our API key still works;
  /// so [_handlePollError] treats those failures as expected.
  ///
  /// That first batch has the events from while the app wasn't running.
  /// Its typing events are stale, so [poll] skips them;
  /// and if it calls for a fresh snapshot (see [_requiresFreshSnapshot]),
  /// [poll] replaces the store after recording the batch.
  bool _eventQueueUnconfirmed = false;

  /// Make the register-queue request, with retries.
  ///
  /// On success, [rawBody] holds the body of the successful response.
  ///
  /// After each async gap, calls [stopAndThrowIfNoAccount].
  static Future<InitialSnapshot> _registerQueueWithRetry(
    ApiConnection connection, {
    required BytesBuilder rawBody,
    required void Function() stopAndThrowIfNoAccount,
    void Function()? onAttemptFailed,
  }) async {
    BackoffMachine? backoffMachine;
    while (true) {
      InitialSnapshot? result;
      rawBody.clear();
      try {
        result = await registerQueue(connection, idleQueueTimeout: .mobile,
          rawBody: rawBody);
      } catch (e, stackTrace) {
        stopAndThrowIfNoAccount();
        // TODO(#890): tell user if initial-fetch errors persist, or look non-transient
        final ZulipVersionData? zulipVersionData;
        switch (e) {
          case MalformedServerResponseException()
            when (zulipVersionData = ZulipVersionData.fromMalformedServerResponseException(e))
              ?.isNotAllowed == true:
            throw ServerVersionNotAllowedException(zulipVersionData!);
          case HttpException(httpStatus: 401):
            // We cannot recover from this error through retrying.
            // Leave it to [GlobalStore.loadPerAccount].
            rethrow;
          default:
            assert(debugLog('Error fetching initial snapshot: $e'));
            // Print stack trace in its own log entry; log entries are truncated
            // at 1 kiB (at least on Android), and stack can be longer than that.
            assert(debugLog('Stack:\n$stackTrace'));
            if (e case NetworkException(kind: .connectionFailed)) {
              // A failed connection is common when the device is asleep.
            } else {
              // TODO: When the error seems transient, do keep retrying but
              //   don't spam this feedback.
              // TODO(#1948) Break the retry loop on non-transient errors.
              _reportConnectionErrorToUserAndPromiseRetry(e,
                realmUrl: connection.realmUrl,
                // The stack trace is mostly useful for
                // `MalformedServerResponseException`s, and will be noise for
                // routine exceptions like from network problems.
                stackTrace: e is ApiRequestException ? null : stackTrace);
            }
        }
        assert(debugLog('Backing off, then will retry…'));
        onAttemptFailed?.call();
        await (backoffMachine ??= BackoffMachine()).wait();
        stopAndThrowIfNoAccount();
        assert(debugLog('… Backoff wait complete, retrying initial fetch.'));
      }
      if (result != null) {
        stopAndThrowIfNoAccount();
        final zulipVersionData = ZulipVersionData.fromInitialSnapshot(result);
        if (zulipVersionData.isNotAllowed) {
          throw ServerVersionNotAllowedException(zulipVersionData);
        }
        return result;
      }
    }
  }

  Future<void> _tryLoadCachedEmojiData(Uri serverEmojiDataUrl) async {
    if (!debugEnableFetchEmojiData) return;
    try {
      final bytes = await ZulipBinding.instance.imageDiskCache.get(
        store.accountId, serverEmojiDataUrl);
      if (_disposed || bytes == null || bytes.isEmpty) return;
      if (store.debugServerEmojiData != null) return;
      final json = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      final cached = ServerEmojiData.fromJson(json);
      if (_disposed || store.debugServerEmojiData != null) return;
      store.setServerEmojiData(cached);
    } catch (_) {
      // Ignore corrupt or unreadable cache entries; network fetch will refresh.
    }
  }

  Future<void> _tryStoreCachedEmojiData(Uri serverEmojiDataUrl, ServerEmojiData data) async {
    try {
      final bytes = Uint8List.fromList(utf8.encode(jsonEncode(data.toJson())));
      await ZulipBinding.instance.imageDiskCache.put(
        store.accountId, serverEmojiDataUrl, bytes);
    } catch (_) {
      // Ignore disk cache errors.
    }
  }

  /// Fetch emoji data from the server, and update the store with the result.
  ///
  /// This functions a lot like [registerQueue] and the surrounding logic
  /// in [load] above, but it's unusual in that we've separated it out.
  /// Effectively it's data that *would have* been in the [registerQueue]
  /// response, except that we pulled it out to its own endpoint as part of
  /// a caching strategy, because the data changes infrequently.
  ///
  /// Conveniently (a) this deferred fetch doesn't cause any fetch/event race,
  /// because this data doesn't get updated by events anyway (it can change
  /// only on a server restart); and (b) we don't need this data for displaying
  /// messages or anything else, only for certain UIs like the emoji picker,
  /// so it's fine that we go without it for a while.
  Future<void> fetchEmojiData(Uri serverEmojiDataUrl) async {
    if (!debugEnableFetchEmojiData) return;
    unawaited(_tryLoadCachedEmojiData(serverEmojiDataUrl));
    BackoffMachine? backoffMachine;
    ServerEmojiData data;
    while (true) {
      try {
        data = await fetchServerEmojiData(store.connection,
          emojiDataUrl: serverEmojiDataUrl);
        if (_disposed) return;
        assert(debugLog('Got emoji data: ${data.codeToNames.length} emoji'));
        break;
      } catch (e) {
        if (_disposed) return;
        assert(debugLog('Error fetching emoji data: $e\n' // TODO(log)
          'Backing off, then will retry…'));
        // The emoji data is a lot less urgent than the initial fetch,
        // or even the event-queue poll request.  So wait longer.
        backoffMachine ??= BackoffMachine(firstBound: const Duration(seconds: 2),
                                          maxBound: const Duration(minutes: 2));
        await backoffMachine.wait();
        if (_disposed) return;
      }
    }

    store.setServerEmojiData(data);
    unawaited(_tryStoreCachedEmojiData(serverEmojiDataUrl, data));
  }

  Completer<void>? _debugLoopSignal;
  Object? _debugLoopError;

  /// In debug mode, causes the polling loop to pause before the next
  /// request and wait for [debugAdvanceLoop] to be called.
  void debugPauseLoop() {
    assert((){
      assert(_debugLoopSignal == null);
      _debugLoopSignal = Completer();
      return true;
    }());
  }

  /// In debug mode, causes the next [debugAdvanceLoop] call to induce
  /// the given error to be thrown from the polling loop.
  void debugPrepareLoopError(Object error) {
    assert(() {
      assert(_debugLoopError == null);
      _debugLoopError = error;
      return true;
    }());
  }

  /// In debug mode, after a call to [debugPauseLoop], causes the
  /// polling loop to make one more request and then pause again.
  ///
  /// If [debugPrepareLoopError] was called since the last [debugAdvanceLoop]
  /// or [debugPauseLoop], the polling loop will throw the prepared error
  /// instead of making a request.
  void debugAdvanceLoop() {
    assert((){
      if (_debugLoopError != null) {
        _debugLoopSignal!.completeError(_debugLoopError!);
      } else {
        _debugLoopSignal!.complete();
      }
      return true;
    }());
  }

  Future<void> _debugLoopWait() async {
    await _debugLoopSignal!.future;
    if (_disposed) return;
    assert(() {
      _debugLoopSignal = Completer();
      return true;
    }());
  }

  void poll() async {
    assert(!_disposed);
    assert(_retrySignalSubscription == null);
    _retrySignalSubscription = _connectivityMonitor.retrySignals
      .listen(_handleConnectivityRetrySignal);
    assert(_appLifecycleSubscription == null);
    _appLifecycleSubscription = ZulipBinding.instance.appLifecycleStateChanges
      .listen(_handleAppLifecycleStateChange);
    try {
      if (_replaceStoreImmediately) {
        // Replacing the store requires it to be installed in the global store,
        // which [GlobalStore.perAccount] does once [load] returns.
        await Future<void>.delayed(Duration.zero);
        if (_disposed) return;
        throw _ReplaceImmediatelyException();
      }

      while (true) {
        if (_debugLoopSignal != null) {
          await _debugLoopWait();
          if (_disposed) return;
        }

        final GetEventsResult result;
        assert(_pollAbortTrigger == null);
        final abortTrigger = Completer<void>();
        _pollAbortTrigger = abortTrigger;
        // Record the monitor's count as of this request;
        // see [_handleConnectivityRetrySignal].
        _pollConnectivityCount = _connectivityMonitor.updateCount;
        try {
          result = await getEvents(store.connection,
            queueId: store.queueId,
            lastEventId: lastEventId,
            // If the UI shows we're busy getting event-polling to work again,
            // ask the server to tell us immediately that it's working again,
            // rather than waiting for an event, which could take up to a minute
            // in the case of a heartbeat event. See #979.
            dontBlock: store.isRecoveringEventStream ? true : null,
            // If the request outlives this, assume the connection is dead
            // even if it still looks open; give up on it and retry.  See #514.
            // When recovering (`dontBlock: true`), the server responds promptly,
            // so use a shorter timeout to detect dead networks quickly.
            timeout: store.isRecoveringEventStream
                && store.eventQueueLongpollTimeout > const Duration(seconds: 10)
              ? const Duration(seconds: 10)
              : store.eventQueueLongpollTimeout,
            // On a network-connectivity change, we abort the request;
            // see [_handleConnectivityRetrySignal].  (#2415)
            abortTrigger: abortTrigger.future);
          _pollAbortTrigger = null;
          if (_disposed) return;
        } catch (e, stackTrace) {
          _pollAbortTrigger = null;
          if (_disposed) return;
          await _handlePollRequestError(e, stackTrace); // may rethrow
          if (_disposed) return;
          continue;
        }
        final wasRecoveringOrUnconfirmed =
          store.isRecoveringEventStream || _eventQueueUnconfirmed;
        if (wasRecoveringOrUnconfirmed) {
          store._messages.setMarkReadFlushPausedForPollCatchUp(true);
        }
        try {
          _clearPollErrors();

          final events = result.events;
          Uint8List? eventLogData;
          var truncateEventLog = false;
          Future<bool> Function(MessageDatabase db)? commitEventLogInTxn;
          if (events.isNotEmpty && _serverSnapshotStored != null && store.dbActive) {
            if (await _serverSnapshotStored!) {
              if (_disposed) return;
              final batchLastEventId = events.last.id;
              if (!_storedEventLogTruncated) {
                final rawEvents = (result.rawEvents
                      ?? [for (final e in events) e.toJson()])
                  .where((event) => !_ephemeralEventTypes.contains(event['type']))
                  .toList();
                if (rawEvents.isNotEmpty) {
                  eventLogData = utf8.encode(jsonEncode(rawEvents));
                }
              }
              truncateEventLog = !_storedEventLogTruncated
                && (_isEventLogTooLong(batchLastEventId - _storedSnapshotLastEventId)
                    || _isEventLogTooBig(_storedEventBatchesSize + (eventLogData?.length ?? 0),
                         snapshotSize: _storedSnapshotSize));
              commitEventLogInTxn = (MessageDatabase db) {
                return store._globalStore._backend.commitServerEventsInMessageDbTxn(
                  db,
                  store.accountId,
                  queueId: store.queueId,
                  lastEventId: batchLastEventId,
                  data: eventLogData,
                  truncate: truncateEventLog,
                );
              };
            } else {
              if (_disposed) return;
              _serverSnapshotStored = null;
            }
          }
          var eventLogOutcome = EventLogCommitOutcome.notAttempted;
          await store._handleEventBatch(
            events,
            lastEventId: events.isNotEmpty ? events.last.id : null,
            rawEvents: result.rawEvents,
            skipTypingEvents: _eventQueueUnconfirmed,
            commitEventLogInTxn: commitEventLogInTxn,
            onEventLogCommitResult: (v) {
              eventLogOutcome = v;
            },
          );
          if (_disposed) return;
          if (events.isNotEmpty) {
            switch (eventLogOutcome) {
              case EventLogCommitOutcome.committed:
                if (truncateEventLog) {
                  _storedEventLogTruncated = true;
                  _storedEventBatchesSize = 0;
                } else {
                  _storedEventBatchesSize += eventLogData?.length ?? 0;
                }
              case EventLogCommitOutcome.rejected:
                _serverSnapshotStored = null;
              case EventLogCommitOutcome.failed:
                _serverSnapshotStored = null;
                // The stored data lacks these events, which the server will now forget.
                try {
                  await store._globalStore._backend.doClearServerData(store.accountId);
                } catch (e) {
                  assert(debugLog('Error clearing server data: $e')); // TODO(log)
                }
                if (_disposed) return;
              case EventLogCommitOutcome.notAttempted:
                if (_serverSnapshotStored != null) {
                  await _appendServerEvents(result);
                  if (_disposed) return;
                }
            }
            lastEventId = events.last.id;
          }
          if (_eventQueueUnconfirmed) {
            _eventQueueUnconfirmed = false;
            store._setConfirmed(true);
            // These are the events from while the app wasn't running.
            // Check them as [_loadPersisted] checked the stored ones.
            // (If the app quits before the replacement is done,
            // the next start finds these events stored, and replaces then.)
            if (_requiresFreshSnapshot(result.rawEvents ?? const [],
                  zulipVersion: store.zulipVersion,
                  zulipFeatureLevel: store.zulipFeatureLevel)) {
              throw _ReplaceImmediatelyException();
            }
            // Now the store's data about this device is up to date.
            store.pushDevices.start();
          }
          if (wasRecoveringOrUnconfirmed) {
            store._messages.setMarkReadFlushPausedForPollCatchUp(false);
          }
          if (wasRecoveringOrUnconfirmed) {
            unawaited(maybePrefetchUnreadNotifications());
          } else if (debugEnablePrefetchUnreadNotifications && events.isNotEmpty) {
            final eventMessages = [
              for (final event in events)
                if (event is MessageEvent) event.message,
            ];
            if (eventMessages.isNotEmpty) {
              unawaited(store.prefetchNotifiableEventMessages(
                eventMessages,
                shouldContinue: () => !_disposed,
              ));
            }
          }
        } finally {
          if (!_disposed && !store.isRecoveringEventStream) {
            store._messages.setMarkReadFlushPausedForPollCatchUp(false);
          }
        }
      }
    } catch (e, stackTrace) {
      if (_disposed) return;
      await _handlePollError(e, stackTrace);
      assert(_disposed);
      return;
    }
  }

  /// Completes with whether the [ServerSnapshot] for this event queue
  /// was stored, so that the events received on the queue should be too;
  /// or null if they shouldn't be.
  ///
  /// Storing this data is best-effort:
  /// a failure stops it for this [UpdateMachine],
  /// but doesn't affect polling.
  ///
  /// See [_startStoringServerSnapshot] and [_appendServerEvents].
  Future<bool>? _serverSnapshotStored;

  static String _appVersion(PackageInfo packageInfo) =>
    '${packageInfo.version}+${packageInfo.buildNumber}';

  /// The stored snapshot's own last event ID,
  /// as opposed to [ServerSnapshot.lastEventId],
  /// for bounding the stored event log; see [_appendServerEvents].
  int _storedSnapshotLastEventId = 0;

  /// The size of the stored snapshot's data, in bytes;
  /// see [_appendServerEvents].
  int _storedSnapshotSize = 0;

  /// The total size of the stored [ServerEventBatch]es' data, in bytes;
  /// see [_appendServerEvents].
  int _storedEventBatchesSize = 0;

  /// Whether the stored event log was cut off for getting too big,
  /// so that events are no longer stored; see [_appendServerEvents].
  bool _storedEventLogTruncated = false;

  /// Start storing the given `/register` response body
  /// as the account's [ServerSnapshot].
  ///
  /// Nothing is stored if the app version is unknown.
  void _startStoringServerSnapshot(Uint8List data, {required int lastEventId}) {
    assert(_serverSnapshotStored == null);
    _storedSnapshotLastEventId = lastEventId;
    _storedSnapshotSize = data.length;
    _storedEventBatchesSize = 0;
    _storedEventLogTruncated = false;
    final timestamp = ZulipBinding.instance.utcNow().millisecondsSinceEpoch ~/ 1000;
    _serverSnapshotStored = () async {
      try {
        final restoreOk = await store._messages.awaitPendingMarkReadRestoreCommitted();
        if (!restoreOk) return false;
        final packageInfo = await ZulipBinding.instance.packageInfo;
        if (packageInfo == null || _disposed || store.disposed) return false;
        final snapshot = ServerSnapshot(
          accountId: store.accountId,
          realmUrl: store.realmUrl.toString(),
          userId: store.selfUserId,
          queueId: store.queueId,
          lastEventId: lastEventId,
          appVersion: _appVersion(packageInfo),
          timestamp: timestamp,
          eventLogTruncated: false);
        return await store._globalStore._backend.doStoreServerSnapshot(snapshot,
          data: data);
      } catch (e) {
        assert(debugLog('Error storing server snapshot: $e')); // TODO(log)
        return false;
      }
    }();
  }

  /// Event types not worth storing, because the data they carry
  /// will be stale anyway by the time stored events are used.
  static const _ephemeralEventTypes = {'heartbeat', 'typing', 'presence'};

  /// Record the events in [result], received on this event queue,
  /// following the stored [ServerSnapshot].
  ///
  /// If the stored event log would get too long or too big to be worth
  /// replaying (see [_isEventLogTooLong] and [_isEventLogTooBig]),
  /// this instead deletes it, and from then on stores just the ack point
  /// (see [ServerSnapshot.eventLogTruncated]).
  ///
  /// This must complete before the next poll request acks these events.
  /// It doesn't throw.
  Future<void> _appendServerEvents(GetEventsResult result) async {
    if (!await _serverSnapshotStored!) {
      _serverSnapshotStored = null;
      return;
    }
    final backend = store._globalStore._backend;
    final lastEventId = result.events.last.id;
    Uint8List? data;
    if (!_storedEventLogTruncated) {
      final rawEvents = result.rawEvents!
        .where((event) => !_ephemeralEventTypes.contains(event['type']))
        .toList();
      if (rawEvents.isNotEmpty) data = utf8.encode(jsonEncode(rawEvents));
    }
    final truncate = !_storedEventLogTruncated
      && (_isEventLogTooLong(lastEventId - _storedSnapshotLastEventId)
          || _isEventLogTooBig(_storedEventBatchesSize + (data?.length ?? 0),
               snapshotSize: _storedSnapshotSize));
    try {
      final bool stored;
      if (truncate) {
        stored = await backend.doTruncateServerEventLog(store.accountId,
          queueId: store.queueId, lastEventId: lastEventId);
        if (stored) {
          _storedEventLogTruncated = true;
          _storedEventBatchesSize = 0;
        }
      } else {
        stored = await backend.doAppendServerEvents(store.accountId,
          queueId: store.queueId, lastEventId: lastEventId, data: data);
        if (stored) _storedEventBatchesSize += data?.length ?? 0;
      }
      if (!stored) _serverSnapshotStored = null;
    } catch (e) {
      assert(debugLog('Error storing server events: $e')); // TODO(log)
      _serverSnapshotStored = null;
      // The stored data lacks these events, which the server will now forget.
      try {
        await backend.doClearServerData(store.accountId);
      } catch (e) {
        assert(debugLog('Error clearing server data: $e')); // TODO(log)
      }
    }
  }

  // This is static so that it persists through new UpdateMachine instances
  // as we attempt to fix things by reloading data from scratch.  In principle
  // it could also be per-account (or per-realm or per-server); but currently
  // we skip that complication, as well as attempting to reset backoff on
  // later success.  After all, these unexpected errors should be uncommon;
  // ideally they'd never happen.
  static BackoffMachine get _unexpectedErrorBackoffMachine {
    return __unexpectedErrorBackoffMachine
      ??= BackoffMachine(maxBound: const Duration(seconds: 60));
  }
  static BackoffMachine? __unexpectedErrorBackoffMachine;

  BackoffMachine? _pollBackoffMachine;

  @visibleForTesting
  BackoffMachine? get debugPollBackoffMachine => _pollBackoffMachine;

  StreamSubscription<AppLifecycleState>? _appLifecycleSubscription;

  ConnectivityMonitor get _connectivityMonitor =>
    store._globalStore.connectivityMonitor;

  StreamSubscription<void>? _retrySignalSubscription;

  /// The value of [ConnectivityMonitor.updateCount] as of the start
  /// of the poll request now (or most recently) in flight.
  ///
  /// If the count has moved on, the network may have changed under
  /// the request; see [_handleConnectivityRetrySignal].
  int _pollConnectivityCount = 0;

  /// Non-null while a poll request is in flight, until used to abort it.
  ///
  /// Completing it aborts the request, which then fails and is retried
  /// just as if it had hit the request timeout.
  /// Little is lost in the abort, even mid-response:
  /// these responses aren't large, and the server retains events
  /// until we ack them via `last_event_id`,
  /// so the retry just fetches the same events again.
  ///
  /// See [_handleConnectivityRetrySignal].
  Completer<void>? _pollAbortTrigger;

  /// Non-null just when the most recent poll failure was a failed connection
  /// ([NetworkExceptionKind.connectionFailed]).
  ///
  /// That's the failure we get when the network is unavailable,
  /// as when the OS cuts off a sleeping or backgrounded app's network
  /// (see #1884).
  /// After it, the app resuming or a network-connectivity change
  /// may mean there's a working network again,
  /// so either one should discard the accumulated backoff state;
  /// see [_handleAppLifecycleStateChange]
  /// and [_handleConnectivityRetrySignal].
  /// (The app resumes when its lifecycle state becomes
  /// [AppLifecycleState.resumed],
  /// as when the user returns to it or unlocks the device.)
  ///
  /// After other failures, like a TLS failure or a 5xx response,
  /// the backoff wait runs its course.
  ///
  /// Completing it aborts the backoff wait in progress, if any.
  Completer<void>? _pollBackoffAbortTrigger;

  /// Discard the accumulated backoff state,
  /// so that after any further failure, backoff starts over small.
  ///
  /// Also cut short the backoff wait in progress, if any;
  /// see [_pollBackoffAbortTrigger].
  void _resetPollBackoff() {
    final trigger = _pollBackoffAbortTrigger;
    _pollBackoffMachine = null;
    _pollBackoffAbortTrigger = null;
    trigger?.complete();
  }

  /// Handle a [ConnectivityMonitor.retrySignals] event:
  /// the network changed.
  ///
  /// A poll request from before the change
  /// may be stuck on a dead connection,
  /// and a backoff wait after such a request failed
  /// only delays a retry on the new network.
  /// Abort the request (see [_pollAbortTrigger])
  /// or the backoff wait (see [_pollBackoffAbortTrigger]),
  /// so that polling retries promptly.
  void _handleConnectivityRetrySignal(void _) {
    assert(!_disposed); // The subscription is canceled in [dispose].
    if (_connectivityMonitor.hasConnectivity
        && !_eventQueueUnconfirmed
        && !store.isRecoveringEventStream) {
      unawaited(maybePrefetchUnreadNotifications());
    }
    if (_pollConnectivityCount == _connectivityMonitor.updateCount) {
      // The current request started after the network change;
      // the change is no evidence against it.
      return;
    }
    if (_pollAbortTrigger case final trigger?) {
      // A poll request is in progress; abort it.
      // No backoff wait is in progress, so [_resetPollBackoff] just
      // discards the stale backoff state, making the retry prompt.
      assert(debugLog('Network connectivity changed; aborting stalled poll.'));
      _pollAbortTrigger = null;
      _resetPollBackoff();
      trigger.complete();
    } else if (_pollBackoffAbortTrigger != null) {
      // A poll backoff is in progress, after a failed connection;
      // abort that, and retry immediately on the new network.
      assert(debugLog('Network connectivity changed; aborting poll backoff.'));
      _resetPollBackoff();
    }
    // Otherwise there's nothing to cut short: there's no request or
    // backoff at all (as while handling events, or reloading), or the
    // backoff is after some other failure; see [_pollBackoffAbortTrigger].
  }

  void _handleAppLifecycleStateChange(AppLifecycleState state) {
    assert(!_disposed); // The subscription is canceled in [dispose].
    if (state != .resumed) return;
    if (_pollBackoffAbortTrigger != null) {
      // Retry immediately, and if the network still isn't back
      // (it can take a moment after waking), let backoff start over small.
      //
      // Known harmless race: the monitor's resume recheck may record a
      // background network change only after this retry has started,
      // and so make this retry look suspect. Then it's aborted, after
      // it has already connected (see #2476), and retried once more.
      assert(debugLog('App returned to foreground; aborting poll backoff.'));
      _resetPollBackoff();
    }
  }

  /// This controls when we start to report transient errors to the user when
  /// polling.
  ///
  /// At the 6th failure, the expected time elapsed since the first failure
  /// will be 1.55 seocnds.
  static const transientFailureCountNotifyThreshold = 5;

  int _accumulatedTransientFailureCount = 0;

  void _clearPollErrors() {
    // After one successful request, we reset backoff to its initial state.
    // That way if the user is off the network and comes back on, the app
    // doesn't wind up in a state where it's slow to recover the next time
    // one request fails.
    //
    // This does mean that if the server is having trouble and handling some
    // but not all of its requests, we'll end up doing a lot more retries than
    // if we stayed at the max backoff interval; partway toward what would
    // happen if we weren't backing off at all.
    //
    // Successful retries won't actually space out the requests, because retries
    // are done with the `dont_block` param, asking the server to respond
    // immediately instead of waiting through the long-poll period.
    // (See comments on that code for why this behavior is helpful.)
    // If server logs show pressure from too many requests, we can investigate.
    _resetPollBackoff();

    store.isRecoveringEventStream = false;
    _accumulatedTransientFailureCount = 0;
    reportErrorToUserBriefly(null);
  }

  /// Sort out an error from the network request in [poll]:
  /// either wait for a backoff duration (and possibly report the error),
  /// or rethrow.
  ///
  /// If the request should be retried, this method uses [_pollBackoffMachine]
  /// to wait an appropriate backoff duration for that retry,
  /// after reporting the error if appropriate to the user and/or developer.
  ///
  /// Otherwise this method rethrows the error, with no other side effects.
  ///
  /// See also:
  ///  * [_handlePollError], which handles errors from the rest of [poll]
  ///    and errors this method rethrows.
  Future<void> _handlePollRequestError(Object error, StackTrace stackTrace) async {
    store.isRecoveringEventStream = true;
    // First, so that even a failure we don't retry
    // clears any trigger left over from an earlier failure.
    _pollBackoffAbortTrigger = null;

    if (error is! ApiRequestException) {
      // Some unexpected error, outside even making the HTTP request.
      // Definitely a bug in our code.
      Error.throwWithStackTrace(error, stackTrace);
    }

    bool shouldReportToUser;
    bool backoffAbortable = false;
    switch (error) {
      case NetworkException(kind: .connectionFailed):
        // A failed connection is common when the app returns from sleep.
        shouldReportToUser = false;
        // Probably the OS cut off network access while the app was in
        // the background; see #1884.
        backoffAbortable = true;

      case NetworkException():
      case Server5xxException():
        shouldReportToUser = true;

      case HttpException(httpStatus: 429):
      case ZulipApiException(code: 'RATE_LIMIT_HIT'):
        // TODO(#946) handle rate-limit errors more generally, in ApiConnection
        shouldReportToUser = true;

      case ZulipApiException(code: 'BAD_EVENT_QUEUE_ID'):
        Error.throwWithStackTrace(error, stackTrace);

      case ZulipApiException():
      case MalformedServerResponseException():
        // Either a 4xx we didn't expect, or a malformed response;
        // in either case, a mismatch of the client's expectations to the
        // server's behavior, and therefore a bug in one or the other.
        // TODO(#1054) handle auth failures specifically
        Error.throwWithStackTrace(error, stackTrace);
    }

    store._setEventStreamFailing(true);
    assert(debugLog('Transient error polling event queue for $store: $error\n'
        'Backing off, then will retry…'));
    if (shouldReportToUser) {
      _maybeReportToUserTransientError(error);
    }
    _pollBackoffAbortTrigger = backoffAbortable ? Completer() : null;
    await (_pollBackoffMachine ??= BackoffMachine())
      .wait(abortTrigger: _pollBackoffAbortTrigger?.future);
    if (_disposed) return;
    assert(debugLog('… Backoff wait complete, retrying poll.'));
  }

  /// Deal with an error in [poll]: reload server data to replace the store,
  /// after reporting the error as appropriate to the user and/or developer.
  ///
  /// See also:
  ///  * [_handlePollRequestError], which handles certain errors
  ///    and causes them not to reach this method.
  Future<void> _handlePollError(Object error, StackTrace stackTrace) async {
    // An error occurred, other than the transient request errors we retry on.
    // This means either a lost/expired event queue on the server (which is
    // normal after the app is offline for a period like 10 minutes),
    // or an unexpected exception representing a bug in our code or the server.
    // Either way, the show must go on.  So reload server data from scratch.

    store.isRecoveringEventStream = true;

    bool isUnexpected;
    // TODO(#1054): handle auth failure
    switch (error) {
      case ZulipApiException(code: 'BAD_EVENT_QUEUE_ID'):
        assert(debugLog('Lost event queue for $store.  Replacing…'));
        // The old event queue is gone, so we need a new one.  This is normal.
        isUnexpected = false;

      case ZulipApiException(httpStatus: 400, code: 'BAD_REQUEST')
          when _eventQueueUnconfirmed:
        assert(debugLog('Stored event queue for $store rejected: $error\n'
          'Replacing…'));
        // We resumed the event queue from stored data, and the server
        // rejected the stored last event ID: it doesn't match what the
        // server has pruned (it prunes events once acked).
        // We store events before acking them, so this shouldn't happen;
        // but if it does, the stored data is out of sync with the queue,
        // so treat it like a lost event queue.
        isUnexpected = false;

      case ZulipApiException(httpStatus: 401) when _eventQueueUnconfirmed:
        assert(debugLog('Auth failure resuming stored event queue for $store: $error\n'
          'Replacing…'));
        // E.g., the API key was revoked while the app wasn't running.
        // Reloading registers a new queue, which fails the same way;
        // then [GlobalStore.loadPerAccount] tells the user, and logs out.
        // TODO(#1054) handle auth failure directly, here and elsewhere
        store._setEventStreamFailing(true);
        isUnexpected = false;

      case _ReplaceImmediatelyException():
        assert(debugLog('Replacing $store, loaded from stored data…'));
        isUnexpected = false;

      case _EventHandlingException(:final cause, :final event):
        assert(debugLog('BUG: Error handling an event: $cause\n' // TODO(log)
          '  event: $event\n'
          'Replacing event queue…'));
        reportErrorToUserBriefly(
          GlobalLocalizations.zulipLocalizations.errorHandlingEventTitle,
          details: GlobalLocalizations.zulipLocalizations.errorHandlingEventDetails(
            store.realmUrl.toString(), cause.toString(), event.toString()));
        // We can't just continue with the next event, because our state
        // may be garbled due to failing to apply this one (and worse,
        // any invariants that were left in a broken state from where
        // the exception was thrown).  So reload from scratch.
        // Hopefully (probably?) the bug only affects our implementation of
        // the *change* in state represented by the event, and when we get the
        // new state in a fresh InitialSnapshot we'll handle that just fine.
        store._setEventStreamFailing(true);
        isUnexpected = true;

      default:
        assert(debugLog('BUG: Unexpected error in event polling: $error')); // TODO(log)
        // Print stack trace in its own log entry; log entries are truncated
        // at 1 kiB (at least on Android), and stack can be longer than that.
        assert(debugLog('Stack trace:\n$stackTrace'));
        assert(debugLog('Replacing event queue…'));
        _reportConnectionErrorToUserAndPromiseRetry(error,
          realmUrl: store.realmUrl,
          stackTrace: stackTrace);
        // Similar story to the _EventHandlingException case;
        // separate only so that that other case can print more context.
        // The bug here could be in the server if it's an ApiRequestException,
        // but our remedy is the same either way.
        store._setEventStreamFailing(true);
        isUnexpected = true;
    }

    if (isUnexpected) {
      // We don't know the cause of the failure; it might well keep happening.
      // Avoid creating a retry storm.
      await _unexpectedErrorBackoffMachine.wait();
      if (_disposed) return;
    }

    try {
      await store._globalStore._reloadPerAccount(store.accountId);
    } on AccountNotFoundException {
      assert(debugLog('… Event queue not replaced; account was logged out.'));
      return;
    } finally {
      assert(_disposed);
    }
    assert(debugLog('… Event queue replaced.'));
  }

  /// This only reports transient errors after reaching
  /// a pre-defined threshold of retries.
  void _maybeReportToUserTransientError(Object error) {
    _accumulatedTransientFailureCount++;
    if (_accumulatedTransientFailureCount > transientFailureCountNotifyThreshold) {
      _reportConnectionErrorToUserAndPromiseRetry(error, realmUrl: store.realmUrl);
    }
  }

  /// Give brief UI feedback that we failed to connect to the server
  /// and that we'll try again.
  static void _reportConnectionErrorToUserAndPromiseRetry(
    Object error, {
    StackTrace? stackTrace,
    required Uri realmUrl,
  }) {
    final zulipLocalizations = GlobalLocalizations.zulipLocalizations;

    final details = StringBuffer()..write(error.toString());
    if (stackTrace != null) {
      details.write('\nStack:\n$stackTrace');
    }

    reportErrorToUserBriefly(
      zulipLocalizations.errorConnectingToServerShort,
      details: zulipLocalizations.errorConnectingToServerDetails(
        realmUrl.toString(), details.toString()));
  }

  /// Cleans up resources and tells the instance not to make new API requests.
  ///
  /// After this is called, the instance is not in a usable state
  /// and should be abandoned.
  ///
  /// To abort polling mid-request, [store]'s [PerAccountStore.connection]
  /// needs to be closed using [ApiConnection.close], which causes in-progress
  /// requests to error. [PerAccountStore.dispose] does that.
  void dispose() {
    assert(!_disposed);
    _appLifecycleSubscription?.cancel();
    _retrySignalSubscription?.cancel();
    if (_pollAbortTrigger case final trigger?) {
      _pollAbortTrigger = null;
      trigger.complete();
    }
    _disposed = true;
  }

  /// In debug mode, controls whether [fetchEmojiData] should
  /// have its normal effect.
  ///
  /// Outside of debug mode, this is always true and the setter has no effect.
  static bool get debugEnableFetchEmojiData {
    bool result = true;
    assert(() {
      result = _debugEnableFetchEmojiData;
      return true;
    }());
    return result;
  }
  static bool _debugEnableFetchEmojiData = true;
  static set debugEnableFetchEmojiData(bool value) {
    assert(() {
      _debugEnableFetchEmojiData = value;
      return true;
    }());
  }

  /// Prefetch recent uncovered unread notifications when connected, if enabled.
  Future<void> maybePrefetchUnreadNotifications() async {
    if (!debugEnablePrefetchUnreadNotifications || _disposed) return;
    await store.maybePrefetchUnreadNotifications(
      shouldContinue: () => !_disposed,
    );
  }

  /// In debug mode, controls whether [maybePrefetchUnreadNotifications] should
  /// have its normal effect.
  ///
  /// Outside of debug mode, this is always true and the setter has no effect.
  static bool get debugEnablePrefetchUnreadNotifications {
    bool result = true;
    assert(() {
      result = _debugEnablePrefetchUnreadNotifications;
      return true;
    }());
    return result;
  }
  static bool _debugEnablePrefetchUnreadNotifications = true;
  static set debugEnablePrefetchUnreadNotifications(bool value) {
    assert(() {
      _debugEnablePrefetchUnreadNotifications = value;
      return true;
    }());
  }

  @override
  String toString() => '${objectRuntimeType(this, 'UpdateMachine')}#${shortHash(this)}';
}

/// Stored server data can't be used; see [UpdateMachine._loadPersisted].
class _UnusableServerDataException implements Exception {
  final String reason;

  _UnusableServerDataException(this.reason);

  @override
  String toString() => 'Unusable server data: $reason';
}

/// A store loaded from stored server data should be replaced right away;
/// see [UpdateMachine._replaceStoreImmediately]
/// and [UpdateMachine._eventQueueUnconfirmed].
class _ReplaceImmediatelyException implements Exception {}

class _EventHandlingException implements Exception {
  final Object cause;
  final Event event;

  _EventHandlingException({required this.cause, required this.event});
}
