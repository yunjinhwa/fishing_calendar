import 'package:fishing_build/data/maps/current_location_consent.dart';
import 'package:fishing_build/data/models/user_plan.dart';
import 'package:fishing_build/data/repositories/auth_session_repository.dart';
import 'package:fishing_build/presentation/map/current_location_settings_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  final auth = AuthSessionRepository.instance;
  final consent = CurrentLocationConsent.instance;

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    auth.resetAuthGatewayForTesting();
    auth.clearMemoryOnlyForTesting();
  });

  test('a different account cannot use an earlier grant', () async {
    await auth.setSessionForTesting(
      plan: UserPlan.free,
      email: 'a@example.com',
    );
    final session = consent.session!;
    expect(await consent.activeGrant(), isNull);
    final grant = await consent.allow(session, confirmedAtLeastFourteen: true);
    expect(grant?.isValid, isTrue);

    await auth.setSessionForTesting(
      plan: UserPlan.free,
      email: 'b@example.com',
    );
    expect(grant?.isValid, isFalse);
    expect(await consent.activeGrant(), isNull);
    expect(await consent.revoke(session), isFalse);

    await auth.setSessionForTesting(
      plan: UserPlan.free,
      email: 'a@example.com',
    );
    expect((await consent.activeGrant())?.isValid, isTrue);
    final preferences = await SharedPreferences.getInstance();
    expect(
      preferences.getInt(
        CurrentLocationConsent.preferenceKey(session.ownerKey),
      ),
      isPositive,
    );
  });

  test('an earlier grant without age confirmation cannot enable GPS', () async {
    await auth.setSessionForTesting(
      plan: UserPlan.free,
      email: 'v1@example.com',
    );
    final session = consent.session!;
    final preferences = await SharedPreferences.getInstance();
    await preferences.setInt(
      'current_location_consent_v1.${session.ownerKey}',
      1,
    );

    expect(await consent.activeGrant(), isNull);
    expect(
      await consent.allow(session, confirmedAtLeastFourteen: false),
      isNull,
    );
    expect(await consent.activeGrant(), isNull);
    expect(
      preferences.containsKey(
        CurrentLocationConsent.preferenceKey(session.ownerKey),
      ),
      isFalse,
    );
  });

  test('guest consent is kept only for the active guest session', () async {
    await auth.continueAsGuest();
    final session = consent.session!;
    expect(await consent.activeGrant(), isNull);

    final grant = await consent.allow(session, confirmedAtLeastFourteen: true);
    expect(grant?.isValid, isTrue);
    expect((await consent.activeGrant())?.isValid, isTrue);
    final preferences = await SharedPreferences.getInstance();
    expect(
      preferences.containsKey(
        CurrentLocationConsent.preferenceKey(session.ownerKey),
      ),
      isFalse,
    );

    await auth.logout();
    expect(grant?.isValid, isFalse);
    expect(await consent.activeGrant(), isNull);
    await auth.continueAsGuest();
    expect(consent.session, isNot(session));
    expect(await consent.activeGrant(), isNull);
  });

  testWidgets('member enables and turns off current location in settings', (
    tester,
  ) async {
    await auth.setSessionForTesting(
      plan: UserPlan.free,
      email: 'settings@example.com',
    );
    final session = consent.session!;
    await tester.pumpWidget(
      const MaterialApp(home: CurrentLocationSettingsPage()),
    );
    await tester.pumpAndSettle();
    final toggle = find.byType(SwitchListTile);
    expect(tester.widget<SwitchListTile>(toggle).value, isFalse);

    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.text('내 위치 사용'), findsOneWidget);
    final approve = find.widgetWithText(FilledButton, '동의하고 사용');
    expect(tester.widget<FilledButton>(approve).onPressed, isNull);
    await tester.tap(find.widgetWithText(CheckboxListTile, '만 14세 이상입니다'));
    await tester.pumpAndSettle();
    expect(await consent.activeGrant(), isNull);
    await tester.tap(approve);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
    final grant = await consent.activeGrant();
    expect(grant?.isValid, isTrue);

    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
    expect(grant?.isValid, isFalse);
    expect(await consent.activeGrant(), isNull);
    final preferences = await SharedPreferences.getInstance();
    expect(
      preferences.containsKey(
        CurrentLocationConsent.preferenceKey(session.ownerKey),
      ),
      isFalse,
    );
  });
}
