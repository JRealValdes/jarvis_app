import 'package:flutter/material.dart';

import 'agent/remote/auth_service.dart';
import 'data/local_credentials.dart';
import 'data/secure_store.dart';
import 'domain/models/jarvis_mode.dart';
import 'navigation/app_navigator.dart';
import 'screens/chat_screen.dart';
import 'screens/login_screen.dart';
import 'screens/setup_screen.dart';

class JarvisApp extends StatelessWidget {
  const JarvisApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Jarvis App',
      navigatorKey: appNavigatorKey,
      home: const JarvisBootGate(),
    );
  }
}

/// Mode-aware boot: local setup vs chat, or remote login vs chat / offline.
class JarvisBootGate extends StatefulWidget {
  const JarvisBootGate({super.key});

  @override
  State<JarvisBootGate> createState() => _JarvisBootGateState();
}

class _JarvisBootGateState extends State<JarvisBootGate> {
  Widget _home = const Scaffold(
    body: Center(child: CircularProgressIndicator()),
  );

  @override
  void initState() {
    super.initState();
    _route();
  }

  Future<void> _route() async {
    final store = SecureStore();
    final mode = await store.getMode();

    if (mode == JarvisMode.local) {
      final ready = await store.isLocalConfigured();
      if (!mounted) return;
      setState(() {
        _home = ready ? const ChatScreen() : const SetupScreen();
      });
      return;
    }

    if (mode == JarvisMode.remote) {
      await _routeRemoteOnly(store);
      return;
    }

    // Auto: remote preferred, offline if unreachable + key/profile ready.
    await _routeAuto(store);
  }

  Future<void> _routeRemoteOnly(SecureStore store) async {
    final auth = AuthService(secureStore: store);
    final base = await store.getApiBaseUrl();
    if (base == null || base.trim().isEmpty) {
      if (!mounted) return;
      setState(() => _home = const LoginScreen());
      return;
    }

    final result = await auth.ensureRemoteSession();
    if (!mounted) return;

    switch (result) {
      case TokenValidationResult.valid:
        setState(() => _home = const ChatScreen());
        return;
      case TokenValidationResult.invalidAuth:
      case TokenValidationResult.noToken:
        if (result == TokenValidationResult.invalidAuth) {
          await auth.logout();
        }
        if (!mounted) return;
        setState(() => _home = const LoginScreen());
        return;
      case TokenValidationResult.unreachable:
        // Keep the stored JWT; chat can retry when the network returns.
        setState(() => _home = const ChatScreen());
        return;
    }
  }

  Future<void> _routeAuto(SecureStore store) async {
    final local = LocalCredentials(store: store);
    final auth = AuthService(secureStore: store);
    final result = await auth.ensureRemoteSession();

    if (!mounted) return;

    switch (result) {
      case TokenValidationResult.valid:
        setState(() => _home = const ChatScreen());
        return;
      case TokenValidationResult.invalidAuth:
        await auth.logout();
        if (!mounted) return;
        setState(() => _home = const LoginScreen());
        return;
      case TokenValidationResult.noToken:
      case TokenValidationResult.unreachable:
        final ready = await local.isConfigured();
        if (!mounted) return;
        if (ready) {
          // Offline-capable (or will failover after login attempt in chat).
          setState(() => _home = const ChatScreen());
        } else if (result == TokenValidationResult.noToken) {
          // Prefer login when we simply have no JWT; Setup if user wants offline.
          setState(() => _home = const LoginScreen());
        } else {
          // Unreachable and no offline key — Setup with CTA for offline key.
          setState(() => _home = const SetupScreen());
        }
        return;
    }
  }

  @override
  Widget build(BuildContext context) => _home;
}
