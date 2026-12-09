import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:tayra/core/analytics/analytics.dart';
import 'package:tayra/core/auth/auth_provider.dart';
import 'package:tayra/core/platform/app_platform.dart';
import 'package:tayra/core/router/app_router.dart';
import 'package:tayra/core/theme/app_theme.dart';

/// Completes OIDC SSO after the API redirects back with `?code=` or `?error=`.
///
/// Web path: `/auth/sso/callback?code=…`
class OidcCallbackScreen extends ConsumerStatefulWidget {
  const OidcCallbackScreen({super.key});

  @override
  ConsumerState<OidcCallbackScreen> createState() => _OidcCallbackScreenState();
}

class _OidcCallbackScreenState extends ConsumerState<OidcCallbackScreen> {
  final _totpController = TextEditingController();
  String? _error;
  bool _started = false;
  bool _needsTotp = false;

  @override
  void dispose() {
    _totpController.dispose();
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    _complete();
  }

  Future<void> _navigatePostLogin() async {
    // Restore deep link saved before the IdP full-page redirect, if any.
    var dest = '/';
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(kPostLoginRedirectKey);
      await prefs.remove(kPostLoginRedirectKey);
      final safe = safeInternalPath(saved);
      if (safe != null) dest = safe;
    } catch (_) {}
    if (!mounted) return;
    context.go(dest);
  }

  Future<void> _complete() async {
    final uri = GoRouterState.of(context).uri;
    final error = uri.queryParameters['error'];
    final code = uri.queryParameters['code'];
    final clientState = uri.queryParameters['state'];

    if (error != null && error.isNotEmpty) {
      setState(() => _error = _humanizeError(error));
      return;
    }
    if (code == null || code.isEmpty) {
      setState(() => _error = 'Missing sign-in code. Try SSO again.');
      return;
    }

    final server = await _resolveServerUrl();
    if (server == null || server.isEmpty) {
      setState(
        () =>
            _error =
                'Could not determine server URL for SSO. Sign in from the login page.',
      );
      return;
    }

    // M3: reject callbacks without a matching state (login CSRF).
    final ok = await ref
        .read(authStateProvider.notifier)
        .completeOidcLogin(
          serverUrl: server,
          code: code,
          clientState: clientState,
        );
    if (!mounted) return;
    if (ok) {
      await _navigatePostLogin();
      return;
    }

    final authState = ref.read(authStateProvider);
    // SSO verified, but local TOTP second factor is enabled on this account.
    if (authState.needsTotp) {
      setState(() {
        _needsTotp = true;
        _error = null;
        _totpController.clear();
      });
      return;
    }

    setState(() => _error = authState.error ?? 'SSO login failed.');
  }

  Future<void> _submitTotp() async {
    final code = _totpController.text.trim();
    if (code.isEmpty) return;
    final ok = await ref
        .read(authStateProvider.notifier)
        .completeTotpLogin(totpCode: code);
    if (!mounted) return;
    if (ok) {
      Analytics.track('login_sso_success');
      await _navigatePostLogin();
    }
  }

  void _cancelTotp() {
    ref.read(authStateProvider.notifier).cancelTotpChallenge();
    context.go('/login');
  }

  Future<String?> _resolveServerUrl() async {
    if (AppPlatform.hasHardcodedPodUrl) {
      return AppPlatform.hardcodedPodUrl;
    }
    if (kIsWeb) {
      // Same-origin SPA: origin is the pod.
      final base = Uri.base;
      return '${base.scheme}://${base.host}${base.hasPort ? ':${base.port}' : ''}';
    }
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString('server_url');
    if (saved != null && saved.isNotEmpty) return saved;
    final pending = ref.read(authStateProvider).pendingServerUrl;
    return pending;
  }

  /// Native deep-link entry (`tayra://sso/callback`) is handled by
  /// [DeepLinkService], which restores the binding persisted at SSO start.

  static String _humanizeError(String code) {
    switch (code) {
      case 'user_not_found':
        return 'No local account matches this SSO user.';
      case 'inactive':
        return 'This account was disabled.';
      case 'access_denied':
        return 'SSO sign-in was cancelled or denied.';
      case 'invalid_id_token':
      case 'token_exchange_failed':
        return 'Identity provider authentication failed.';
      default:
        return 'SSO login failed ($code).';
    }
  }

  @override
  Widget build(BuildContext context) {
    final authState = ref.watch(authStateProvider);
    final textTheme = Theme.of(context).textTheme;
    return Scaffold(
      backgroundColor: AppTheme.background,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(32),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 440),
              child:
                  _needsTotp
                      ? Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: double.infinity,
                            padding: const EdgeInsets.all(16),
                            decoration: BoxDecoration(
                              color: AppTheme.surfaceContainerHigh,
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Column(
                              children: [
                                const Icon(
                                  Icons.security_outlined,
                                  color: AppTheme.primary,
                                  size: 32,
                                ),
                                const SizedBox(height: 12),
                                Text(
                                  'Two-factor authentication',
                                  style: textTheme.titleMedium,
                                ),
                                const SizedBox(height: 8),
                                Text(
                                  'Enter the 6-digit code from your '
                                  'authenticator app, or a recovery code.',
                                  style: textTheme.bodySmall,
                                  textAlign: TextAlign.center,
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 24),
                          TextField(
                            controller: _totpController,
                            autofocus: true,
                            keyboardType: TextInputType.text,
                            textInputAction: TextInputAction.go,
                            autocorrect: false,
                            enableSuggestions: false,
                            style: const TextStyle(
                              color: AppTheme.onBackground,
                              letterSpacing: 2,
                              fontSize: 18,
                            ),
                            decoration: const InputDecoration(
                              hintText: '123456 or recovery code',
                              prefixIcon: Icon(
                                Icons.pin_outlined,
                                color: AppTheme.onBackgroundSubtle,
                              ),
                            ),
                            autofillHints: const [AutofillHints.oneTimeCode],
                            onSubmitted: (_) => _submitTotp(),
                          ),
                          const SizedBox(height: 16),
                          if (authState.error != null) ...[
                            Text(
                              authState.error!,
                              style: const TextStyle(
                                color: AppTheme.error,
                                fontSize: 13,
                              ),
                              textAlign: TextAlign.center,
                            ),
                            const SizedBox(height: 16),
                          ],
                          SizedBox(
                            width: double.infinity,
                            child: ElevatedButton(
                              onPressed:
                                  authState.isLoading ? null : _submitTotp,
                              child:
                                  authState.isLoading
                                      ? const SizedBox(
                                        width: 20,
                                        height: 20,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                          color: Colors.white,
                                        ),
                                      )
                                      : const Text('Verify'),
                            ),
                          ),
                          const SizedBox(height: 12),
                          TextButton(
                            onPressed: authState.isLoading ? null : _cancelTotp,
                            child: const Text(
                              'Back to sign in',
                              style: TextStyle(
                                color: AppTheme.onBackgroundMuted,
                              ),
                            ),
                          ),
                        ],
                      )
                      : _error == null
                      ? Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const CircularProgressIndicator(),
                          const SizedBox(height: 24),
                          Text(
                            'Completing sign-in…',
                            style: textTheme.titleMedium,
                          ),
                        ],
                      )
                      : Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(
                            Icons.error_outline,
                            color: AppTheme.error,
                            size: 40,
                          ),
                          const SizedBox(height: 16),
                          Text(
                            'SSO sign-in failed',
                            style: textTheme.titleLarge,
                            textAlign: TextAlign.center,
                          ),
                          const SizedBox(height: 12),
                          Text(
                            _error!,
                            style: textTheme.bodyMedium?.copyWith(
                              color: AppTheme.onBackgroundMuted,
                            ),
                            textAlign: TextAlign.center,
                          ),
                          const SizedBox(height: 24),
                          FilledButton(
                            onPressed: () => context.go('/login'),
                            child: const Text('Back to sign in'),
                          ),
                        ],
                      ),
            ),
          ),
        ),
      ),
    );
  }
}
