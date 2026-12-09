import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:tayra/core/analytics/analytics.dart';
import 'package:tayra/core/auth/auth_provider.dart';
import 'package:tayra/core/router/app_router.dart';
import 'package:tayra/features/auth/presentation/oidc_callback_screen.dart';

class _FakeAuthNotifier extends AuthNotifier {
  final Future<bool> Function({
    required String serverUrl,
    required String code,
    String? txBinding,
    String? clientState,
  })?
  onCompleteOidc;

  final Future<bool> Function({required String totpCode})? onCompleteTotp;
  bool cancelledTotp = false;

  _FakeAuthNotifier({this.onCompleteOidc, this.onCompleteTotp});

  @override
  AuthState build() => const AuthState();

  @override
  Future<bool> completeOidcLogin({
    required String serverUrl,
    required String code,
    String? txBinding,
    String? clientState,
  }) async {
    if (onCompleteOidc != null) {
      return onCompleteOidc!(
        serverUrl: serverUrl,
        code: code,
        txBinding: txBinding,
        clientState: clientState,
      );
    }
    return false;
  }

  @override
  Future<bool> completeTotpLogin({required String totpCode}) async {
    if (onCompleteTotp != null) {
      return onCompleteTotp!(totpCode: totpCode);
    }
    return false;
  }

  @override
  void cancelTotpChallenge() {
    cancelledTotp = true;
    super.cancelTotpChallenge();
  }
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Analytics.setEnabled(false);
  });

  GoRouter buildTestRouter(String initialLocation) {
    return GoRouter(
      initialLocation: initialLocation,
      routes: [
        GoRoute(
          path: '/auth/sso/callback',
          builder: (_, _) => const OidcCallbackScreen(),
        ),
        GoRoute(path: '/login', builder: (_, _) => const Text('login-page')),
        GoRoute(path: '/', builder: (_, _) => const Text('home-page')),
        GoRoute(
          path: '/browse/album/42',
          builder: (_, _) => const Text('album-42'),
        ),
      ],
    );
  }

  testWidgets('prompts for TOTP when SSO returns totp_required and completes', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      'server_url': 'https://funkwhale.example',
      kPostLoginRedirectKey: '/browse/album/42',
    });

    late _FakeAuthNotifier notifier;
    String? submittedTotp;
    notifier = _FakeAuthNotifier(
      onCompleteOidc: ({
        required serverUrl,
        required code,
        txBinding,
        clientState,
      }) async {
        notifier.state = notifier.state.copyWith(
          isLoading: false,
          serverUrl: serverUrl,
          pendingMfaToken: 'mfa-123',
          error: null,
        );
        return false;
      },
      onCompleteTotp: ({required totpCode}) async {
        submittedTotp = totpCode;
        notifier.state = notifier.state.copyWith(
          accessToken: 'tok-abc',
          clearPendingMfaToken: true,
          isLoading: false,
          error: null,
        );
        return true;
      },
    );

    final router = buildTestRouter('/auth/sso/callback?code=c1&state=s1');
    await tester.pumpWidget(
      ProviderScope(
        overrides: [authStateProvider.overrideWith(() => notifier)],
        child: MaterialApp.router(routerConfig: router),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Two-factor authentication'), findsOneWidget);
    expect(find.text('SSO sign-in failed'), findsNothing);

    await tester.enterText(find.byType(TextField), '654321');
    await tester.tap(find.text('Verify'));
    await tester.pumpAndSettle();

    expect(submittedTotp, '654321');
    expect(find.text('album-42'), findsOneWidget);
  });

  testWidgets('allows retrying after an invalid TOTP code during SSO', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      'server_url': 'https://funkwhale.example',
    });

    late _FakeAuthNotifier notifier;
    notifier = _FakeAuthNotifier(
      onCompleteOidc: ({
        required serverUrl,
        required code,
        txBinding,
        clientState,
      }) async {
        notifier.state = notifier.state.copyWith(
          isLoading: false,
          serverUrl: serverUrl,
          pendingMfaToken: 'mfa-123',
          error: null,
        );
        return false;
      },
      onCompleteTotp: ({required totpCode}) async {
        notifier.state = notifier.state.copyWith(
          isLoading: false,
          error: 'Invalid authentication or recovery code.',
        );
        return false;
      },
    );

    final router = buildTestRouter('/auth/sso/callback?code=c1&state=s1');
    await tester.pumpWidget(
      ProviderScope(
        overrides: [authStateProvider.overrideWith(() => notifier)],
        child: MaterialApp.router(routerConfig: router),
      ),
    );
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), '000000');
    await tester.tap(find.text('Verify'));
    await tester.pumpAndSettle();

    expect(
      find.text('Invalid authentication or recovery code.'),
      findsOneWidget,
    );
    expect(find.text('Two-factor authentication'), findsOneWidget);

    await tester.tap(find.text('Back to sign in'));
    await tester.pumpAndSettle();

    expect(notifier.cancelledTotp, isTrue);
    expect(find.text('login-page'), findsOneWidget);
  });

  testWidgets('shows failure message when SSO fails without TOTP challenge', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      'server_url': 'https://funkwhale.example',
    });

    late _FakeAuthNotifier notifier;
    notifier = _FakeAuthNotifier(
      onCompleteOidc: ({
        required serverUrl,
        required code,
        txBinding,
        clientState,
      }) async {
        notifier.state = notifier.state.copyWith(
          isLoading: false,
          error: 'Invalid or expired sign-in code. Start SSO again.',
        );
        return false;
      },
    );

    final router = buildTestRouter('/auth/sso/callback?code=c1&state=s1');
    await tester.pumpWidget(
      ProviderScope(
        overrides: [authStateProvider.overrideWith(() => notifier)],
        child: MaterialApp.router(routerConfig: router),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('SSO sign-in failed'), findsOneWidget);
    expect(
      find.text('Invalid or expired sign-in code. Start SSO again.'),
      findsOneWidget,
    );
  });
}
