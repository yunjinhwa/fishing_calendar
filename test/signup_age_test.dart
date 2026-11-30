import 'dart:async';

import 'package:fishing_build/data/repositories/auth_session_repository.dart';
import 'package:fishing_build/presentation/auth/signup_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'firebase_auth_test.dart' show FakeAuthGateway;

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
}

Future<void> _openSignup(WidgetTester tester) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(800, 900);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
  await tester.pumpWidget(const MaterialApp(home: SignupPage()));
}
