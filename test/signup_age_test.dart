import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:fishing_build/data/repositories/auth_session_repository.dart';
import 'package:fishing_build/presentation/auth/signup_page.dart';
import 'package:fishing_build/presentation/legal/policy_document_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'firebase_auth_test.dart' show FakeAuthGateway;
import 'support/test_database.dart';

void main() {
  final auth = AuthSessionRepository.instance;

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    auth.resetAuthGatewayForTesting();
  });
  tearDown(auth.resetAuthGatewayForTesting);

  testWidgets('the unchecked age confirmation cannot start registration', (
    tester,
  ) async {
    final registrationStarted = Completer<void>();
    final gateway = FakeAuthGateway()
      ..registrationStarted = registrationStarted;
    auth.configureAuthGateway(gateway);

    await _openSignup(tester);
    final ageCheck = find.widgetWithText(CheckboxListTile, '만 14세 이상입니다 (필수)');
    final terms = find.widgetWithText(CheckboxListTile, '이용약관 동의 (필수)');
    final submitButton = find.widgetWithText(FilledButton, '가입하기');
    expect(find.byType(TextField), findsNWidgets(4));
    expect(find.widgetWithText(FilledButton, '계속'), findsNothing);
    expect(
      tester.getBottomLeft(ageCheck).dy,
      lessThanOrEqualTo(tester.getTopLeft(terms).dy),
    );
    expect(tester.widget<CheckboxListTile>(ageCheck).value, isFalse);
    expect(tester.widget<FilledButton>(submitButton).onPressed, isNull);
    expect(registrationStarted.isCompleted, isFalse);
    expect(gateway.currentUser, isNull);
    expect(auth.hasActiveSession, isFalse);

    await tester.ensureVisible(ageCheck);
    await tester.tap(ageCheck);
    await tester.pumpAndSettle();
    expect(tester.widget<CheckboxListTile>(ageCheck).value, isTrue);
    expect(tester.widget<FilledButton>(submitButton).onPressed, isNotNull);
    expect(find.byType(TextField), findsNWidgets(4));
    expect(registrationStarted.isCompleted, isFalse);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(const MaterialApp(home: SignupPage()));
    expect(tester.widget<CheckboxListTile>(ageCheck).value, isFalse);
    expect(tester.widget<FilledButton>(submitButton).onPressed, isNull);
    expect(registrationStarted.isCompleted, isFalse);
  });

  testWidgets('unchecking age blocks signup and preserves the form draft', (
    tester,
  ) async {
    final registrationStarted = Completer<void>();
    final gateway = FakeAuthGateway()
      ..registrationStarted = registrationStarted;
    auth.configureAuthGateway(gateway);

    await _openSignup(tester);
    final ageCheck = find.widgetWithText(CheckboxListTile, '만 14세 이상입니다 (필수)');
    final email = find.widgetWithText(TextField, '이메일');
    final password = find.widgetWithText(TextField, '비밀번호');
    final terms = find.widgetWithText(CheckboxListTile, '이용약관 동의 (필수)');
    final privacy = find.widgetWithText(CheckboxListTile, '개인정보 처리방침 동의 (필수)');
    final submitButton = find.widgetWithText(FilledButton, '가입하기');
    await tester.enterText(email, 'age-check@example.com');
    await tester.enterText(password, 'Password1');
    await tester.enterText(
      find.widgetWithText(TextField, '비밀번호 확인'),
      'Password1',
    );
    await tester.enterText(find.widgetWithText(TextField, '닉네임'), '낚시꾼');
    tester.testTextInput.hide();
    for (final checkbox in [ageCheck, terms, privacy]) {
      await tester.ensureVisible(checkbox);
      await tester.tap(checkbox);
      await tester.pump();
    }
    final previousSubmit = tester.widget<FilledButton>(submitButton).onPressed!;

    await tester.ensureVisible(ageCheck);
    await tester.tap(ageCheck);
    await tester.pumpAndSettle();
    previousSubmit();
    await tester.pumpAndSettle();
    expect(tester.widget<CheckboxListTile>(ageCheck).value, isFalse);
    expect(tester.widget<FilledButton>(submitButton).onPressed, isNull);
    expect(
      tester.widget<TextField>(email).controller!.text,
      'age-check@example.com',
    );
    expect(tester.widget<TextField>(password).controller!.text, 'Password1');
    expect(tester.widget<CheckboxListTile>(terms).value, isTrue);
    expect(tester.widget<CheckboxListTile>(privacy).value, isTrue);
    expect(registrationStarted.isCompleted, isFalse);
  });

  testWidgets('signup records versions of both bundled policy texts', (
    tester,
  ) async {
    final gateway = FakeAuthGateway();
    auth.configureAuthGateway(gateway);
    final expected = (await tester.runAsync(() async {
      await resetTestDatabase();
      return {
        for (final document in PolicyDocument.values)
          document: sha256
              .convert(
                utf8.encode(
                  (await rootBundle.loadString(
                    document.assetPath,
                  )).replaceAll(RegExp(r'\r\n?'), '\n'),
                ),
              )
              .toString(),
      };
    }))!;

    await _openSignup(tester);
    await _submitCompleteSignup(tester);

    expect(auth.hasActiveSession, isTrue);
    expect(
      gateway.claimedSignupPolicyVersions?.termsVersion,
      expected[PolicyDocument.terms],
    );
    expect(
      gateway.claimedSignupPolicyVersions?.privacyVersion,
      expected[PolicyDocument.privacy],
    );
  });

  testWidgets('an empty policy document blocks Firebase registration', (
    tester,
  ) async {
    final registrationStarted = Completer<void>();
    final gateway = FakeAuthGateway()
      ..registrationStarted = registrationStarted;
    auth.configureAuthGateway(gateway);
    await _openSignup(tester, bundle: _EmptyPrivacyBundle());
    await _submitCompleteSignup(tester);

    expect(find.text('가입에 필요한 문서를 불러오지 못했습니다. 다시 시도해 주세요.'), findsOneWidget);
    expect(registrationStarted.isCompleted, isFalse);
    expect(gateway.claimedSignupPolicyVersions, isNull);
    expect(auth.hasActiveSession, isFalse);
    expect(
      tester
          .widget<FilledButton>(find.widgetWithText(FilledButton, '가입하기'))
          .onPressed,
      isNotNull,
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });
}

Future<void> _submitCompleteSignup(WidgetTester tester) async {
  await tester.enterText(
    find.widgetWithText(TextField, '이메일'),
    'policy-signup@example.com',
  );
  for (final label in ['비밀번호', '비밀번호 확인']) {
    await tester.enterText(find.widgetWithText(TextField, label), 'Password1');
  }
  await tester.enterText(find.widgetWithText(TextField, '닉네임'), '낚시꾼');
  tester.testTextInput.hide();
  for (final label in [
    '만 14세 이상입니다 (필수)',
    '이용약관 동의 (필수)',
    '개인정보 처리방침 동의 (필수)',
  ]) {
    final checkbox = find.widgetWithText(CheckboxListTile, label);
    await tester.ensureVisible(checkbox);
    await tester.tap(checkbox);
    await tester.pump();
  }
  final submit = find.widgetWithText(FilledButton, '가입하기');
  await tester.ensureVisible(submit);
  await tester.tap(submit);
  await tester.pumpAndSettle();
}

Future<void> _openSignup(WidgetTester tester, {AssetBundle? bundle}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(800, 900);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
  final app = MaterialApp(
    home: const SizedBox.shrink(),
    initialRoute: '/signup',
    routes: {'/signup': (_) => const SignupPage(returnToPrevious: true)},
  );
  await tester.pumpWidget(
    bundle == null ? app : DefaultAssetBundle(bundle: bundle, child: app),
  );
}

class _EmptyPrivacyBundle extends CachingAssetBundle {
  @override
  Future<ByteData> load(String key) => rootBundle.load(key);

  @override
  Future<String> loadString(String key, {bool cache = true}) async {
    if (key == PolicyDocument.privacy.assetPath) return ' \n';
    if (key == PolicyDocument.terms.assetPath) return '이용약관';
    return rootBundle.loadString(key, cache: cache);
  }
}
