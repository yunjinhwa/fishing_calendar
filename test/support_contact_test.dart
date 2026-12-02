import 'package:fishing_build/data/models/user_plan.dart';
import 'package:fishing_build/data/repositories/auth_session_repository.dart';
import 'package:fishing_build/presentation/my_page/my_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _launcherChannel = MethodChannel('plugins.flutter.io/url_launcher');
const _supportEmail = 'www139455@naver.com';

void main() {
  final auth = AuthSessionRepository.instance;

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    auth.resetAuthGatewayForTesting();
    await auth.setSessionForTesting(
      plan: UserPlan.free,
      email: 'member@example.com',
      nickname: '낚시회원',
    );
  });
  tearDown(auth.resetAuthGatewayForTesting);

  testWidgets('문의하기 opens a mail draft addressed to the operator', (
    tester,
  ) async {
    final calls = <MethodCall>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_launcherChannel, (call) async {
      calls.add(call);
      return true;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(_launcherChannel, null),
    );

    await _tapSupportContact(tester);

    expect(calls.single.method, 'launch');
    expect(
      calls.single.arguments,
      containsPair('url', 'mailto:$_supportEmail'),
    );
    expect(calls.single.arguments, containsPair('useWebView', false));
    expect(find.byType(AlertDialog), findsNothing);
  });

  for (final throwsPlatformError in [false, true]) {
    testWidgets(
      '문의하기 offers address copy on ${throwsPlatformError ? 'a platform error' : 'no mail handler'}',
      (tester) async {
        final clipboardWrites = <Object?>[];
        final messenger = tester.binding.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(_launcherChannel, (call) async {
          expect(call.method, 'launch');
          if (throwsPlatformError) {
            throw PlatformException(code: 'mail-unavailable');
          }
          return false;
        });
        messenger.setMockMethodCallHandler(SystemChannels.platform, (
          call,
        ) async {
          if (call.method == 'Clipboard.setData') {
            final arguments = call.arguments as Map<Object?, Object?>;
            clipboardWrites.add(arguments['text']);
          }
          return null;
        });
        addTearDown(() {
          messenger.setMockMethodCallHandler(_launcherChannel, null);
          messenger.setMockMethodCallHandler(SystemChannels.platform, null);
        });

        await _tapSupportContact(tester);

        expect(find.widgetWithText(AlertDialog, '문의 이메일'), findsOneWidget);
        expect(
          find.widgetWithText(SelectableText, _supportEmail),
          findsOneWidget,
        );
        expect(clipboardWrites, isEmpty);
        await tester.tap(find.text('주소 복사'));
        await tester.pumpAndSettle();

        expect(clipboardWrites, [_supportEmail]);
        expect(find.text('문의 이메일을 복사했습니다.'), findsOneWidget);
        await tester.pump(const Duration(seconds: 4));
        await tester.pumpAndSettle();
      },
    );
  }
}

Future<void> _tapSupportContact(WidgetTester tester) async {
  await tester.pumpWidget(const MaterialApp(home: MyPage()));
  final tile = find.widgetWithText(ListTile, '문의하기').hitTestable();
  await tester.scrollUntilVisible(
    tile,
    250,
    scrollable: find.byType(Scrollable).first,
  );
  await tester.pumpAndSettle();
  await tester.tap(tile);
  await tester.pumpAndSettle();
}
