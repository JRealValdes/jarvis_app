import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../config/app_config.dart';
import '../domain/models/jarvis_mode.dart';
import '../domain/models/user_profile.dart';

/// Secure persistence for secrets and local preferences (Keystore on Android).
class SecureStore {
  SecureStore({FlutterSecureStorage? storage})
      : _storage = storage ?? const FlutterSecureStorage(),
        _memory = null;

  /// In-memory store for unit tests (no platform channel).
  SecureStore.memory()
      : _storage = null,
        _memory = <String, String>{};

  final FlutterSecureStorage? _storage;
  final Map<String, String>? _memory;

  static const _keyMode = 'jarvis_mode';
  static const _keyOpenAiApiKey = 'openai_api_key';
  static const _keyOpenAiModel = 'openai_model';
  static const _keyProfile = 'user_profile';
  static const _keyJwt = 'jwt_token';
  static const _keyUsername = 'username';
  static const _keyPassword = 'password';
  static const _keyApiBaseUrl = 'api_base_url';
  static const _keyPushDeviceToken = 'push_device_token';
  static const _keyPendingJobId = 'pending_chat_job_id';
  static const _keyPendingJobThread = 'pending_chat_job_thread';
  static const _keyPendingJobModel = 'pending_chat_job_model';

  Future<String?> _read(String key) async {
    if (_memory != null) return _memory![key];
    return _storage!.read(key: key);
  }

  Future<void> _write(String key, String value) async {
    if (_memory != null) {
      _memory![key] = value;
      return;
    }
    await _storage!.write(key: key, value: value);
  }

  Future<void> _delete(String key) async {
    if (_memory != null) {
      _memory!.remove(key);
      return;
    }
    await _storage!.delete(key: key);
  }

  Future<JarvisMode> getMode() async {
    final value = await _read(_keyMode);
    if (value == null) return JarvisMode.fromStorage(AppConfig.defaultMode);
    return JarvisMode.fromStorage(value);
  }

  Future<void> setMode(JarvisMode mode) async {
    await _write(_keyMode, mode.storageValue);
  }

  Future<String?> getOpenAiApiKey() => _read(_keyOpenAiApiKey);

  Future<void> setOpenAiApiKey(String key) async {
    await _write(_keyOpenAiApiKey, key.trim());
  }

  Future<void> clearOpenAiApiKey() async {
    await _delete(_keyOpenAiApiKey);
  }

  Future<String> getOpenAiModel() async {
    return await _read(_keyOpenAiModel) ?? AppConfig.defaultOpenAiModel;
  }

  Future<void> setOpenAiModel(String model) async {
    await _write(_keyOpenAiModel, model);
  }

  Future<UserProfile?> getUserProfile() async {
    final raw = await _read(_keyProfile);
    if (raw == null || raw.isEmpty) return null;
    try {
      return UserProfile.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      return null;
    }
  }

  Future<void> setUserProfile(UserProfile profile) async {
    await _write(_keyProfile, jsonEncode(profile.toJson()));
  }

  /// Local mode is ready when an API key and a non-empty Jarvis name are set.
  Future<bool> isLocalConfigured() async {
    final key = await getOpenAiApiKey();
    final profile = await getUserProfile();
    return key != null &&
        key.trim().isNotEmpty &&
        profile != null &&
        profile.jarvisName.trim().isNotEmpty;
  }

  Future<String?> getJwtToken() => _read(_keyJwt);

  Future<void> setJwtToken(String token) async {
    await _write(_keyJwt, token);
  }

  Future<void> deleteJwtToken() async {
    await _delete(_keyJwt);
  }

  Future<String?> getUsername() => _read(_keyUsername);

  Future<void> setUsername(String username) async {
    await _write(_keyUsername, username);
  }

  Future<void> deleteUsername() async {
    await _delete(_keyUsername);
  }

  Future<String?> getPassword() => _read(_keyPassword);

  Future<void> setPassword(String password) async {
    await _write(_keyPassword, password);
  }

  Future<void> deletePassword() async {
    await _delete(_keyPassword);
  }

  Future<void> clearRemoteCredentials() async {
    await deleteJwtToken();
    await deleteUsername();
    await deletePassword();
  }

  /// Operator-configured Jarvis FastAPI base URL (LAN or Tailscale).
  Future<String?> getApiBaseUrl() => _read(_keyApiBaseUrl);

  Future<void> setApiBaseUrl(String url) async {
    await _write(_keyApiBaseUrl, url.trim());
  }

  Future<void> clearApiBaseUrl() async {
    await _delete(_keyApiBaseUrl);
  }

  Future<String?> getPushDeviceToken() => _read(_keyPushDeviceToken);

  Future<void> setPushDeviceToken(String token) async {
    await _write(_keyPushDeviceToken, token.trim());
  }

  Future<void> clearPushDeviceToken() async {
    await _delete(_keyPushDeviceToken);
  }

  Future<String?> getPendingChatJobId() => _read(_keyPendingJobId);

  Future<String?> getPendingChatJobThread() => _read(_keyPendingJobThread);

  Future<String?> getPendingChatJobModel() => _read(_keyPendingJobModel);

  Future<void> setPendingChatJob({
    required String jobId,
    String? threadId,
    String? modelName,
  }) async {
    await _write(_keyPendingJobId, jobId);
    if (threadId != null && threadId.isNotEmpty) {
      await _write(_keyPendingJobThread, threadId);
    } else {
      await _delete(_keyPendingJobThread);
    }
    if (modelName != null && modelName.isNotEmpty) {
      await _write(_keyPendingJobModel, modelName);
    } else {
      await _delete(_keyPendingJobModel);
    }
  }

  Future<void> clearPendingChatJob() async {
    await _delete(_keyPendingJobId);
    await _delete(_keyPendingJobThread);
    await _delete(_keyPendingJobModel);
  }
}
