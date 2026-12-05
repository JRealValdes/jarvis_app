import 'package:flutter/material.dart';

import 'dart:math';

import '../agent/backend_factory.dart';
import '../agent/remote/auth_service.dart';
import '../agent/remote/endpoint.dart';
import '../app.dart';
import '../data/secure_store.dart';
import '../domain/models/jarvis_mode.dart';
import '../push/push_service.dart';
import '../widgets/local_setup_form.dart';
import 'login_screen.dart';
import 'tasks_screen.dart';

/// Control plane: execution mode, local credentials, remote session.
class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  final _store = SecureStore();
  final _auth = AuthService();
  final _push = PushService();
  final _baseUrlCtrl = TextEditingController();
  JarvisMode _mode = JarvisMode.auto;
  String? _username;
  String? _pushToken;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _baseUrlCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final mode = await _store.getMode();
    final user = await _store.getUsername();
    final baseUrl = await _store.getApiBaseUrl();
    final pushToken = await _store.getPushDeviceToken();
    if (!mounted) return;
    setState(() {
      _mode = mode;
      _username = user;
      _pushToken = pushToken;
      if (baseUrl != null) _baseUrlCtrl.text = baseUrl;
      _loading = false;
    });
  }

  Future<void> _registerTestPushToken() async {
    final token =
        'test-${DateTime.now().millisecondsSinceEpoch}-${Random().nextInt(1 << 20)}';
    try {
      await _push.registerToken(token);
      if (!mounted) return;
      setState(() => _pushToken = token);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Device token registered with Jarvis.')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Push registration failed: $e')),
      );
    }
  }

  Future<void> _unregisterPushToken() async {
    try {
      await _push.unregisterSavedToken();
      if (!mounted) return;
      setState(() => _pushToken = null);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Device token removed.')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Unregister failed: $e')),
      );
    }
  }

  Future<void> _saveBaseUrl() async {
    final normalized = RemoteEndpoint.normalize(_baseUrlCtrl.text);
    if (normalized == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Enter a valid http(s) URL with a host'),
        ),
      );
      return;
    }
    await _store.setApiBaseUrl(normalized);
    _baseUrlCtrl.text = normalized;
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('API base URL saved.')),
    );
  }

  Future<void> _setMode(JarvisMode mode) async {
    final previous = _mode;
    await _store.setMode(mode);
    setState(() => _mode = mode);

    final leavingLocal = previous == JarvisMode.local;
    final enteringRemoteish =
        mode == JarvisMode.remote || mode == JarvisMode.auto;
    final enteringLocal = mode == JarvisMode.local;
    final leavingRemoteish =
        previous == JarvisMode.remote || previous == JarvisMode.auto;

    if (enteringRemoteish && leavingLocal) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            mode == JarvisMode.auto
                ? 'Auto prefers the server; offline OpenAI is ephemeral and not saved.'
                : 'Remote mode uses a separate server history. Local chats stay on device.',
          ),
        ),
      );
      if (mode == JarvisMode.remote) {
        final session = await _auth.ensureRemoteSession();
        if (!mounted) return;
        if (session == TokenValidationResult.invalidAuth ||
            session == TokenValidationResult.noToken) {
          if (session == TokenValidationResult.invalidAuth) {
            await _auth.logout();
          }
          if (!mounted) return;
          Navigator.of(context).pushAndRemoveUntil(
            MaterialPageRoute(builder: (_) => const LoginScreen()),
            (_) => false,
          );
          return;
        }
      }
    }

    if (enteringLocal && leavingRemoteish) {
      final ready = await _store.isLocalConfigured();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Local-only mode uses on-device history. Remote chats stay on the server.',
          ),
        ),
      );
      if (!ready) {
        Navigator.of(context).pushAndRemoveUntil(
          MaterialPageRoute(builder: (_) => const JarvisBootGate()),
          (_) => false,
        );
        return;
      }
    }

    if (!mounted) return;
    Navigator.of(context).pushAndRemoveUntil(
      MaterialPageRoute(builder: (_) => const JarvisBootGate()),
      (_) => false,
    );
  }

  Future<void> _logoutRemote() async {
    await _auth.logout();
    if (!mounted) return;
    setState(() => _username = null);
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Remote session cleared.')),
    );
  }

  Future<void> _clearLocalChat() async {
    final backend = await BackendFactory(secureStore: _store).create();
    await backend.resetSession();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Local conversation cleared.')),
    );
  }

  Future<void> _clearApiKey() async {
    await _store.clearOpenAiApiKey();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('OpenAI API key removed from this device.')),
    );
  }

  bool get _showLocalConfig =>
      _mode == JarvisMode.local || _mode == JarvisMode.auto;

  bool get _showRemoteSession =>
      _mode == JarvisMode.remote || _mode == JarvisMode.auto;

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Scaffold(
        body: Center(child: CircularProgressIndicator()),
      );
    }

    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        children: [
          const ListTile(
            title: Text('Execution mode'),
            subtitle: Text(
              'Auto prefers Jarvis Server, then on-device OpenAI if unreachable. '
              'Local-only and Remote-only disable failover.',
            ),
          ),
          RadioGroup<JarvisMode>(
            groupValue: _mode,
            onChanged: (mode) {
              if (mode != null) _setMode(mode);
            },
            child: const Column(
              children: [
                RadioListTile<JarvisMode>(
                  title: Text('Auto (remote preferred)'),
                  subtitle: Text(
                    'Default — offline failover when the server is down',
                  ),
                  value: JarvisMode.auto,
                ),
                RadioListTile<JarvisMode>(
                  title: Text('Local only'),
                  subtitle: Text('On-device OpenAI with disk history'),
                  value: JarvisMode.local,
                ),
                RadioListTile<JarvisMode>(
                  title: Text('Remote only'),
                  subtitle: Text('Requires reachable Jarvis FastAPI'),
                  value: JarvisMode.remote,
                ),
              ],
            ),
          ),
          const Divider(),
          if (_showLocalConfig) ...[
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Text(
                'OpenAI (local / offline)',
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
            ),
            Padding(
              padding: const EdgeInsets.all(16),
              child: LocalSetupForm(
                showTitle: false,
                submitLabel: 'Save local settings',
                onSaved: () async {
                  if (!mounted) return;
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('Local settings saved.')),
                  );
                },
              ),
            ),
            if (_mode == JarvisMode.local)
              ListTile(
                leading: const Icon(Icons.delete_outline),
                title: const Text('Clear local conversation'),
                onTap: _clearLocalChat,
              ),
            ListTile(
              leading: const Icon(Icons.key_off),
              title: const Text('Remove stored OpenAI API key'),
              onTap: _clearApiKey,
            ),
          ],
          if (_showRemoteSession) ...[
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Text(
                'Remote session',
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: TextField(
                controller: _baseUrlCtrl,
                decoration: const InputDecoration(
                  labelText: 'API base URL',
                  hintText: RemoteEndpoint.urlFieldHint,
                  helperText: RemoteEndpoint.urlFieldHelper,
                  helperMaxLines: 3,
                ),
                keyboardType: TextInputType.url,
                autocorrect: false,
              ),
            ),
            ListTile(
              leading: const Icon(Icons.save_outlined),
              title: const Text('Save API base URL'),
              onTap: _saveBaseUrl,
            ),
            ListTile(
              title: Text(
                _username != null
                    ? 'Logged in as $_username'
                    : 'Not logged in',
              ),
              subtitle: const Text(
                'Jarvis API must be reachable at the base URL above '
                '(home LAN or Tailscale). Auth is still Jarvis JWT.',
              ),
            ),
            ListTile(
              leading: const Icon(Icons.login),
              title: const Text('Remote login'),
              onTap: () {
                Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) => const LoginScreen()),
                );
              },
            ),
            ListTile(
              leading: const Icon(Icons.logout),
              title: const Text('Log out remote'),
              onTap: _logoutRemote,
            ),
            ListTile(
              leading: const Icon(Icons.event_repeat),
              title: const Text('Periodic tasks'),
              subtitle: const Text(
                'Scheduled searches and ephemeral task chats',
              ),
              onTap: () {
                Navigator.of(context).push(
                  MaterialPageRoute(builder: (_) => const TasksScreen()),
                );
              },
            ),
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Text(
                'Notifications',
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
            ),
            ListTile(
              title: Text(
                _pushToken == null
                    ? 'No device token registered'
                    : 'Token registered',
              ),
              subtitle: Text(
                _pushToken == null
                    ? 'Register a token so Jarvis can notify you when a '
                        'task or background reply finishes. FCM project '
                        'wiring can replace this test token later.'
                    : _pushToken!,
              ),
            ),
            ListTile(
              leading: const Icon(Icons.notifications_active_outlined),
              title: const Text('Register test device token'),
              onTap: _registerTestPushToken,
            ),
            ListTile(
              leading: const Icon(Icons.notifications_off_outlined),
              title: const Text('Unregister device token'),
              onTap: _pushToken == null ? null : _unregisterPushToken,
            ),
          ],
          const Divider(),
          const Padding(
            padding: EdgeInsets.all(16),
            child: Text(
              'Histories are separate: switching modes does not merge chats. '
              'Offline (Auto failover) turns are ephemeral and cleared on restart. '
              'Do not redistribute APKs that contain someone else’s API key.',
              style: TextStyle(fontSize: 12),
            ),
          ),
        ],
      ),
    );
  }
}
