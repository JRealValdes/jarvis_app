import 'dart:async';
import 'dart:typed_data';

import '../config/app_config.dart';
import '../data/secure_store.dart';
import '../domain/chat_image.dart';
import '../domain/models/chat_job.dart';
import '../domain/models/chat_turn.dart';
import '../domain/models/jarvis_mode.dart';
import 'backend_factory.dart';
import 'failover_jarvis_backend.dart';
import 'jarvis_backend.dart';
import 'openai/openai_errors.dart';
import 'remote/async_ask_client.dart';
import 'remote/auth_service.dart';
import 'remote/remote_failure.dart';
import 'remote/remote_jarvis_api.dart';

/// Thumbnail or audio chip shown on a user bubble for the turn just sent.
class ChatBubbleMedia {
  const ChatBubbleMedia.image({
    required this.bytes,
    required this.label,
  }) : isImage = true;

  const ChatBubbleMedia.audio({required this.label})
      : isImage = false,
        bytes = null;

  final bool isImage;
  final Uint8List? bytes;
  final String label;
}

/// One bubble shown in the chat list (UI-facing).
class ChatBubble {
  const ChatBubble({
    required this.text,
    required this.isUser,
    this.media = const [],
  });

  final String text;
  final bool isUser;

  /// Live attachments. History reloads have none; image turns use a text marker.
  final List<ChatBubbleMedia> media;
}

/// Owns chat orchestration so [ChatScreen] stays mostly presentation.
class ChatController {
  ChatController({
    BackendFactory? factory,
    SecureStore? secureStore,
    AuthService? auth,
    Duration? askSoftWait,
    this.threadId,
    this.isTaskChat = false,
    this.resetBanner,
  })  : _secureStore = secureStore ?? SecureStore(),
        _auth = auth ?? AuthService(),
        _askSoftWait = askSoftWait ?? AppConfig.remoteAskSoftWait {
    _factory = factory ??
        BackendFactory(
          secureStore: _secureStore,
          onEnteredOffline: () {
            offlineActive = true;
          },
        );
  }

  /// Non-main thread (e.g. `task:{id}`). Null uses the backend default.
  final String? threadId;

  /// Ephemeral periodic-task chat: no manual reset / welcome seed.
  final bool isTaskChat;

  /// Banner copy shown above a task chat (next reset time).
  final String? resetBanner;

  late final BackendFactory _factory;
  final SecureStore _secureStore;
  final AuthService _auth;
  final Duration _askSoftWait;

  final List<ChatBubble> messages = [];

  JarvisBackend? _backend;
  JarvisMode mode = JarvisMode.auto;
  String modelName = AppConfig.defaultOpenAiModel;
  bool isAdmin = false;
  bool loading = false;
  bool sending = false;

  /// True after the first bootstrap/history pass finishes.
  bool ready = false;

  /// Auto-mode: remote transport failed; offline agent is answering.
  bool offlineActive = false;

  /// Last send blocked because offline was needed and no API key is set.
  bool needsOfflineKey = false;

  /// Soft-wait banner: server is slow on `/ask`.
  bool slowRemoteOfferVisible = false;

  /// Background job still running after leave / poll timeout.
  bool waitingOnBackgroundJob = false;

  /// Auto: show Go offline; Remote only: Keep waiting only.
  bool get slowRemoteCanGoOffline =>
      mode == JarvisMode.auto && !offlineActive;

  int _askGeneration = 0;
  String? _pendingAskPayload;
  List<ChatImage> _pendingImages = const [];
  String? _pendingJobId;
  String? _pendingAskModel;
  Timer? _softWaitTimer;
  void Function()? _onUpdate;

  FailoverJarvisBackend? get _failover =>
      _backend is FailoverJarvisBackend ? _backend as FailoverJarvisBackend : null;

  RemoteJarvisApi? get _remoteApi {
    final backend = _backend;
    if (backend is RemoteJarvisApi) return backend;
    if (backend is FailoverJarvisBackend && !backend.offlineActive) {
      return backend.remote;
    }
    return null;
  }

  Future<void> bootstrap({void Function()? onUpdate}) async {
    ready = false;
    mode = await _secureStore.getMode();
    offlineActive = false;
    needsOfflineKey = false;
    waitingOnBackgroundJob = false;
    _clearSlowOffer();
    modelName = mode == JarvisMode.local
        ? await _secureStore.getOpenAiModel()
        : AppConfig.defaultRemoteModelEnum;
    if (mode == JarvisMode.auto) {
      modelName = AppConfig.defaultRemoteModelEnum;
    }
    _backend = await _factory.create();
    isAdmin = (mode == JarvisMode.remote || mode == JarvisMode.auto) &&
        await _auth.isAdmin();
    onUpdate?.call();
    await refresh(onUpdate: onUpdate);
    _syncOfflineFlag();
    if (offlineActive && mode == JarvisMode.auto) {
      modelName = await _secureStore.getOpenAiModel();
    }
    await _resumePendingJob(onUpdate: onUpdate);
    ready = true;
    onUpdate?.call();
  }

  void _syncOfflineFlag() {
    final f = _failover;
    if (f != null && f.offlineActive) {
      offlineActive = true;
    }
  }

  void _clearSlowOffer() {
    _softWaitTimer?.cancel();
    _softWaitTimer = null;
    slowRemoteOfferVisible = false;
  }

  void keepWaitingOnRemote({void Function()? onUpdate}) {
    slowRemoteOfferVisible = false;
    _softWaitTimer?.cancel();
    _softWaitTimer = null;
    (onUpdate ?? _onUpdate)?.call();
  }

  /// Auto: abandon in-flight remote ask and answer offline.
  Future<void> switchToOfflineNow({void Function()? onUpdate}) async {
    final notify = onUpdate ?? _onUpdate;
    final failover = _failover;
    final payload = _pendingAskPayload;
    if (failover == null || payload == null || offlineActive) {
      keepWaitingOnRemote(onUpdate: notify);
      return;
    }

    _askGeneration++;
    _clearSlowOffer();
    waitingOnBackgroundJob = false;
    await _clearPendingJob();
    try {
      await failover.forceEnterOffline();
    } on OfflineKeyRequiredException catch (e) {
      needsOfflineKey = true;
      messages.add(ChatBubble(text: e.message, isUser: false));
      sending = false;
      notify?.call();
      return;
    }

    offlineActive = true;
    modelName = await _secureStore.getOpenAiModel();
    notify?.call();

    try {
      final responses = await failover.ask(
        payload,
        modelName: modelName,
        images: _pendingImages,
        threadId: threadId,
      );
      for (final msg in responses) {
        messages.add(ChatBubble(text: msg, isUser: false));
      }
    } on OfflineKeyRequiredException catch (e) {
      needsOfflineKey = true;
      messages.add(ChatBubble(text: e.message, isUser: false));
    } catch (e) {
      messages.add(ChatBubble(text: describeOpenAiError(e), isUser: false));
    } finally {
      sending = false;
      _pendingAskPayload = null;
      _pendingImages = const [];
      notify?.call();
    }
  }

  Future<void> refresh({void Function()? onUpdate}) async {
    final backend = _backend;
    if (backend == null) return;

    loading = true;
    messages.clear();
    onUpdate?.call();

    final historyModel = _remoteHistoryModel;

    try {
      final history = await backend.getMessageHistory(
        threadId: threadId,
        modelName: historyModel,
      );
      _syncOfflineFlag();

      if (isTaskChat) {
        for (final msg in history) {
          if (msg.isSystem) continue;
          messages.add(ChatBubble(text: msg.content, isUser: msg.isUser));
        }
        if (messages.isEmpty) {
          messages.add(
            const ChatBubble(
              text: 'This task has not produced a report yet. '
                  'Wait for the next scheduled run or trigger Run now.',
              isUser: false,
            ),
          );
        }
        loading = false;
        onUpdate?.call();
        return;
      }

      if (history.isEmpty) {
        final remote = _remoteApi;
        if (remote != null) {
          final running = await remote.listJobs(
            threadId: threadId,
            status: 'running',
            limit: 5,
          );
          if (running.isNotEmpty) {
            final job = running.first;
            _pendingJobId = job.jobId;
            _pendingAskModel = job.modelName ?? historyModel;
            waitingOnBackgroundJob = true;
            sending = true;
            await _secureStore.setPendingChatJob(
              jobId: job.jobId,
              threadId: threadId ?? job.threadId,
              modelName: _pendingAskModel,
            );
            messages.add(
              const ChatBubble(
                text: 'Jarvis is still working on your last request…',
                isUser: false,
              ),
            );
            loading = false;
            onUpdate?.call();
            return;
          }
        }
        final cacheExists = await backend.individualCacheExists(
          modelName: historyModel,
        );
        if (cacheExists) {
          await backend.resetSession(
            threadId: threadId,
            modelName: historyModel,
          );
        }
        loading = false;
        onUpdate?.call();
        await send(initial: true, onUpdate: onUpdate);
        return;
      }

      for (final msg in history) {
        if (msg.isSystem) continue;
        messages.add(ChatBubble(text: msg.content, isUser: msg.isUser));
      }
      loading = false;
      onUpdate?.call();
    } on OfflineKeyRequiredException catch (e) {
      loading = false;
      needsOfflineKey = true;
      messages.add(ChatBubble(text: e.message, isUser: false));
      onUpdate?.call();
    } catch (e) {
      if (classifyRemoteFailure(e) == RemoteFailureKind.auth) {
        final session = await _auth.ensureRemoteSession();
        if (session == TokenValidationResult.valid) {
          loading = false;
          onUpdate?.call();
          await refresh(onUpdate: onUpdate);
          return;
        }
        loading = false;
        messages.add(
          ChatBubble(
            text: 'Remote authentication failed. Please log in again. ($e)',
            isUser: false,
          ),
        );
        onUpdate?.call();
        return;
      }
      loading = false;
      onUpdate?.call();
      if (isTaskChat) {
        messages.add(
          ChatBubble(text: 'Failed to load task chat: $e', isUser: false),
        );
        onUpdate?.call();
        return;
      }
      await send(initial: true, onUpdate: onUpdate);
    }
  }

  String? get _remoteHistoryModel {
    if (mode == JarvisMode.local || offlineActive) return null;
    return modelName;
  }

  /// Sends [text], or the seed turn when [initial] is true (not shown as user).
  Future<void> send({
    String? text,
    String? visibleText,
    bool initial = false,
    List<ChatImage> images = const [],
    List<ChatBubbleMedia> media = const [],
    void Function()? onUpdate,
  }) async {
    final backend = _backend;
    if (backend == null || sending) return;

    late final String payload;
    if (initial) {
      if (isTaskChat) return;
      payload = AppConfig.seedUserMessage;
      try {
        await backend.resetSession(
          threadId: threadId,
          modelName: _remoteHistoryModel,
        );
      } on OfflineKeyRequiredException catch (e) {
        needsOfflineKey = true;
        messages.add(ChatBubble(text: e.message, isUser: false));
        onUpdate?.call();
        return;
      } catch (e) {
        if (classifyRemoteFailure(e) == RemoteFailureKind.auth) {
          messages.add(
            ChatBubble(
              text: 'Remote authentication failed. Please log in again. ($e)',
              isUser: false,
            ),
          );
          onUpdate?.call();
          return;
        }
        _syncOfflineFlag();
        if (!offlineActive && isFailoverCandidate(e)) {
          messages.add(ChatBubble(text: 'Reset failed: $e', isUser: false));
          onUpdate?.call();
          return;
        }
        if (!offlineActive) {
          messages.add(ChatBubble(text: 'Reset failed: $e', isUser: false));
          onUpdate?.call();
          return;
        }
      }
    } else {
      payload = (text ?? '').trim();
      if (payload.isEmpty && images.isEmpty) return;
      final shown = (visibleText ?? payload).trim();
      messages.add(
        ChatBubble(text: shown, isUser: true, media: List.of(media)),
      );
    }

    sending = true;
    needsOfflineKey = false;
    waitingOnBackgroundJob = false;
    _pendingAskPayload = payload;
    _pendingImages = List<ChatImage>.of(images);
    _onUpdate = onUpdate;
    _clearSlowOffer();
    final gen = ++_askGeneration;
    onUpdate?.call();

    final useSoftWait = !offlineActive &&
        (mode == JarvisMode.auto || mode == JarvisMode.remote) &&
        !initial;

    if (useSoftWait) {
      _softWaitTimer = Timer(_askSoftWait, () {
        if (gen != _askGeneration || !sending || offlineActive) return;
        slowRemoteOfferVisible = true;
        onUpdate?.call();
      });
    }

    try {
      if (offlineActive && mode == JarvisMode.auto) {
        modelName = await _secureStore.getOpenAiModel();
      }
      final askModel = _modelForAsk(images);
      _pendingAskModel = askModel;
      final remote = _remoteApi;
      final useAsync = remote != null && !initial && !offlineActive;

      late final List<String> responses;
      if (useAsync) {
        responses = await _askViaAsyncJob(
          remote,
          payload: payload,
          askModel: askModel,
          images: images,
          gen: gen,
        );
      } else {
        responses = await backend.ask(
          payload,
          modelName: askModel,
          images: images,
          threadId: threadId,
        );
      }
      if (gen != _askGeneration) return;
      _syncOfflineFlag();
      if (offlineActive && mode == JarvisMode.auto) {
        modelName = await _secureStore.getOpenAiModel();
      }
      for (final msg in responses) {
        messages.add(ChatBubble(text: msg, isUser: false));
      }
    } on OfflineKeyRequiredException catch (e) {
      if (gen != _askGeneration) return;
      needsOfflineKey = true;
      messages.add(ChatBubble(text: e.message, isUser: false));
    } on TimeoutException {
      if (gen != _askGeneration) return;
      waitingOnBackgroundJob = _pendingJobId != null;
      if (waitingOnBackgroundJob) {
        messages.add(
          const ChatBubble(
            text:
                'Still working in the background. You can leave the app; the reply will appear when you return.',
            isUser: false,
          ),
        );
      } else {
        final recovered = await _reconcileLostAsk(onUpdate: onUpdate);
        if (!recovered) {
          messages.add(
            const ChatBubble(
              text: 'The request timed out. Pull to refresh or try again.',
              isUser: false,
            ),
          );
        }
      }
    } catch (e) {
      if (gen != _askGeneration) return;
      if (classifyRemoteFailure(e) == RemoteFailureKind.auth) {
        final session = await _auth.ensureRemoteSession();
        if (session == TokenValidationResult.valid && gen == _askGeneration) {
          // One retry after silent refresh.
          try {
            final askModel = _pendingAskModel ?? _modelForAsk(images);
            final remote = _remoteApi;
            final List<String> responses;
            if (remote != null && !initial && !offlineActive) {
              responses = await _askViaAsyncJob(
                remote,
                payload: payload,
                askModel: askModel,
                images: images,
                gen: gen,
              );
            } else {
              responses = await backend.ask(
                payload,
                modelName: askModel,
                images: images,
                threadId: threadId,
              );
            }
            if (gen != _askGeneration) return;
            for (final msg in responses) {
              messages.add(ChatBubble(text: msg, isUser: false));
            }
            return;
          } catch (_) {
            // Fall through to auth error bubble.
          }
        }
        messages.add(
          ChatBubble(
            text: 'Remote authentication failed. Please log in again. ($e)',
            isUser: false,
          ),
        );
      } else if (isFailoverCandidate(e) || e is JarvisRemoteException) {
        final recovered = await _reconcileLostAsk(onUpdate: onUpdate);
        if (recovered) return;
        if (e is JarvisRemoteException && e.message.trim().isNotEmpty) {
          messages.add(ChatBubble(text: e.message, isUser: false));
        } else {
          messages.add(ChatBubble(text: describeOpenAiError(e), isUser: false));
        }
      } else {
        messages.add(ChatBubble(text: describeOpenAiError(e), isUser: false));
      }
    } finally {
      if (gen == _askGeneration) {
        _clearSlowOffer();
        if (!waitingOnBackgroundJob) {
          sending = false;
          _pendingAskPayload = null;
          _pendingImages = const [];
        }
        onUpdate?.call();
      }
    }
  }

  Future<List<String>> _askViaAsyncJob(
    RemoteJarvisApi remote, {
    required String payload,
    required String askModel,
    required List<ChatImage> images,
    required int gen,
  }) async {
    final client = AsyncAskClient(remote);
    final job = await client.askAndWait(
      payload,
      modelName: askModel,
      images: images,
      threadId: threadId,
      onAccepted: (accepted) {
        _pendingJobId = accepted.jobId;
        unawaited(
          _secureStore.setPendingChatJob(
            jobId: accepted.jobId,
            threadId: threadId ?? accepted.threadId,
            modelName: askModel,
          ),
        );
      },
    );
    if (gen != _askGeneration) return const [];
    await _clearPendingJob();
    if (job.isFailed) {
      throw JarvisRemoteException(
        job.error?.trim().isNotEmpty == true
            ? job.error!
            : 'Async ask failed.',
        kind: RemoteFailureKind.other,
      );
    }
    return List<String>.from(job.response ?? const []);
  }

  /// Reconcile history/jobs after transport failure or app resume.
  Future<bool> reconcileOnResume({void Function()? onUpdate}) async {
    if (_backend == null || offlineActive) return false;
    final notify = onUpdate ?? _onUpdate;
    final recovered = await _reconcileLostAsk(onUpdate: notify);
    if (recovered) {
      waitingOnBackgroundJob = false;
      sending = false;
      _pendingAskPayload = null;
      _pendingImages = const [];
      notify?.call();
      return true;
    }
    await _resumePendingJob(onUpdate: notify);
    return waitingOnBackgroundJob;
  }

  Future<void> _resumePendingJob({void Function()? onUpdate}) async {
    final remote = _remoteApi;
    if (remote == null) return;

    var jobId = _pendingJobId ?? await _secureStore.getPendingChatJobId();
    final storedThread = await _secureStore.getPendingChatJobThread();
    if (storedThread != null &&
        threadId != null &&
        storedThread != threadId) {
      return;
    }
    if (jobId == null || jobId.isEmpty) {
      try {
        final running = await remote.listJobs(
          threadId: threadId,
          status: 'running',
          limit: 3,
        );
        if (running.isEmpty) return;
        jobId = running.first.jobId;
        _pendingAskModel =
            running.first.modelName ?? await _secureStore.getPendingChatJobModel();
      } catch (_) {
        return;
      }
    }

    _pendingJobId = jobId;
    waitingOnBackgroundJob = true;
    sending = true;
    onUpdate?.call();

    try {
      final job = await AsyncAskClient(remote).waitUntilDone(
        jobId,
        timeout: const Duration(minutes: 5),
      );
      await _applyCompletedJob(job, onUpdate: onUpdate);
    } on TimeoutException {
      waitingOnBackgroundJob = true;
      onUpdate?.call();
    } catch (_) {
      final recovered = await _reconcileLostAsk(onUpdate: onUpdate);
      if (!recovered) {
        waitingOnBackgroundJob = false;
        sending = false;
        onUpdate?.call();
      }
    }
  }

  Future<void> _applyCompletedJob(
    ChatJob job, {
    void Function()? onUpdate,
  }) async {
    await _clearPendingJob();
    waitingOnBackgroundJob = false;
    sending = false;
    if (job.isFailed) {
      messages.add(
        ChatBubble(
          text: job.error?.trim().isNotEmpty == true
              ? job.error!
              : 'The background request failed.',
          isUser: false,
        ),
      );
      onUpdate?.call();
      return;
    }
    final replies = job.response ?? const <String>[];
    if (replies.isNotEmpty) {
      _dropTransientStatusBubbles();
      for (final msg in replies) {
        messages.add(ChatBubble(text: msg, isUser: false));
      }
      onUpdate?.call();
      return;
    }
    await _reloadHistoryIntoMessages(onUpdate: onUpdate);
  }

  Future<bool> _reconcileLostAsk({void Function()? onUpdate}) async {
    final remote = _remoteApi;
    final backend = _backend;
    if (remote == null || backend == null) return false;

    final historyModel = _pendingAskModel ?? _remoteHistoryModel;

    try {
      if (_pendingJobId != null) {
        final job = await remote.getJob(_pendingJobId!);
        if (job.isDone || job.isFailed) {
          await _applyCompletedJob(job, onUpdate: onUpdate);
          return true;
        }
        if (job.isRunning) {
          waitingOnBackgroundJob = true;
          sending = true;
          onUpdate?.call();
          return true;
        }
      }

      final recent = await remote.listJobs(threadId: threadId, limit: 5);
      for (final job in recent) {
        if (job.isDone && (job.response?.isNotEmpty ?? false)) {
          final already = messages.any(
            (m) => !m.isUser && job.response!.contains(m.text),
          );
          if (!already) {
            await _applyCompletedJob(job, onUpdate: onUpdate);
            return true;
          }
        }
        if (job.isRunning) {
          _pendingJobId = job.jobId;
          waitingOnBackgroundJob = true;
          sending = true;
          await _secureStore.setPendingChatJob(
            jobId: job.jobId,
            threadId: threadId ?? job.threadId,
            modelName: job.modelName ?? historyModel,
          );
          onUpdate?.call();
          return true;
        }
      }

      final history = await backend.getMessageHistory(
        threadId: threadId,
        modelName: historyModel,
      );
      final assistant = history.where((m) => m.isAssistant).toList();
      if (assistant.isEmpty) return false;

      final lastAssistant = assistant.last.content;
      final alreadyShown = messages.any(
        (m) => !m.isUser && m.text == lastAssistant,
      );
      if (alreadyShown) return true;

      _dropTransientStatusBubbles();
      _replaceWithHistory(history);
      await _clearPendingJob();
      waitingOnBackgroundJob = false;
      sending = false;
      onUpdate?.call();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _reloadHistoryIntoMessages({void Function()? onUpdate}) async {
    final backend = _backend;
    if (backend == null) return;
    try {
      final history = await backend.getMessageHistory(
        threadId: threadId,
        modelName: _pendingAskModel ?? _remoteHistoryModel,
      );
      if (history.isEmpty) return;
      _replaceWithHistory(history);
      onUpdate?.call();
    } catch (_) {}
  }

  void _replaceWithHistory(List<ChatTurn> history) {
    messages
      ..clear()
      ..addAll([
        for (final msg in history)
          if (!msg.isSystem) ChatBubble(text: msg.content, isUser: msg.isUser),
      ]);
  }

  void _dropTransientStatusBubbles() {
    messages.removeWhere(
      (m) =>
          !m.isUser &&
          (m.text.contains('still working') ||
              m.text.contains('Still working') ||
              m.text.contains('background')),
    );
  }

  Future<void> _clearPendingJob() async {
    _pendingJobId = null;
    await _secureStore.clearPendingChatJob();
  }

  /// Remote vision is `GPT_4O_MINI` only. On-device turns keep Settings.
  String _modelForAsk(List<ChatImage> images) {
    if (images.isEmpty) return modelName;
    final onDevice = mode == JarvisMode.local || offlineActive;
    if (!onDevice) return AppConfig.defaultRemoteModelEnum;
    return modelName;
  }

  Future<void> resetChat({void Function()? onUpdate}) async {
    if (isTaskChat) return;
    final backend = _backend;
    if (backend == null) return;
    _askGeneration++;
    _clearSlowOffer();
    waitingOnBackgroundJob = false;
    sending = false;
    await _clearPendingJob();
    await backend.resetSession(
      threadId: threadId,
      modelName: _remoteHistoryModel,
    );
    messages.clear();
    onUpdate?.call();
    await send(initial: true, onUpdate: onUpdate);
  }

  Future<void> logoutRemote() => _auth.logout();
}
