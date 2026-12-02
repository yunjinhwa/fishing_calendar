import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../common/top_card_notification.dart';

class SupportContactTile extends StatefulWidget {
  const SupportContactTile({super.key});

  @override
  State<SupportContactTile> createState() => _SupportContactTileState();
}

class _SupportContactTileState extends State<SupportContactTile> {
  static const _email = 'www139455@naver.com';
  bool _isOpening = false;

  Future<bool> _openMailApp() async {
    try {
      return await launchUrl(
        Uri(scheme: 'mailto', path: _email),
        mode: LaunchMode.externalApplication,
      );
    } on Exception {
      return false;
    }
  }

  Future<void> _contactSupport() async {
    if (_isOpening) return;
    setState(() => _isOpening = true);
    try {
      final opened = await _openMailApp();
      if (opened || !mounted || ModalRoute.of(context)?.isCurrent == false) {
        return;
      }
      final scope = context
          .getInheritedWidgetOfExactType<TopCardNotificationScope>();
      if (scope?.canShow == false) return;

      final copyAddress = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          scrollable: true,
          title: const Text('문의 이메일'),
          content: const Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('메일 앱을 열 수 없습니다. 주소를 복사해 문의해 주세요.'),
              SizedBox(height: 12),
              SelectableText(_email),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('닫기'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('주소 복사'),
            ),
          ],
        ),
      );
      if (copyAddress != true || !mounted) return;

      await _copyEmail();
    } finally {
      if (mounted) setState(() => _isOpening = false);
    }
  }

  Future<void> _copyEmail() async {
    try {
      await Clipboard.setData(const ClipboardData(text: _email));
    } on Exception {
      if (mounted) {
        TopCardNotification.show(
          context,
          '문의 이메일을 복사하지 못했습니다.',
          type: TopCardNotificationType.error,
        );
      }
      return;
    }
    if (mounted) {
      TopCardNotification.show(
        context,
        '문의 이메일을 복사했습니다.',
        type: TopCardNotificationType.success,
      );
    }
  }

  @override
  Widget build(BuildContext context) => ListTile(
    leading: const Icon(Icons.mail_outline),
    title: const Text('문의하기'),
    trailing: const Icon(Icons.open_in_new),
    onTap: _isOpening ? null : _contactSupport,
  );
}
