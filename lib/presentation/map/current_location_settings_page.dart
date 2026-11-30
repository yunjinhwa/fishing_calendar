import 'package:flutter/material.dart';

import '../../data/maps/current_location_consent.dart';
import '../../data/repositories/auth_session_repository.dart';
import '../common/top_card_notification.dart';
import 'current_location_consent_dialog.dart';

class CurrentLocationSettingsPage extends StatefulWidget {
  const CurrentLocationSettingsPage({super.key});

  @override
  State<CurrentLocationSettingsPage> createState() =>
      _CurrentLocationSettingsPageState();
}

class _CurrentLocationSettingsPageState
    extends State<CurrentLocationSettingsPage> {
  final _auth = AuthSessionRepository.instance;
  final _consent = CurrentLocationConsent.instance;
  CurrentLocationSession? _session;
  late Future<CurrentLocationGrant?> _grant;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _session = _consent.session;
    _grant = _consent.activeGrant();
    _auth.addListener(_onSessionChanged);
  }

  void _onSessionChanged() {
    final session = _consent.session;
    if (_session == session) return;
    setState(() {
      _session = session;
      _grant = _consent.activeGrant();
      _saving = false;
    });
  }

  @override
  void dispose() {
    _auth.removeListener(_onSessionChanged);
    super.dispose();
  }

  Future<void> _setEnabled(bool enabled) async {
    final session = _session;
    if (_saving || session == null || session != _consent.session) return;
    setState(() => _saving = true);
    try {
      if (enabled) {
        await requestCurrentLocationConsent(context);
      } else if (!await _consent.revoke(session) &&
          mounted &&
          session == _session) {
        _showSaveError();
      }
    } on Object {
      if (mounted && session == _session) _showSaveError();
    } finally {
      if (mounted && session == _session) {
        setState(() {
          _grant = _consent.activeGrant();
          _saving = false;
        });
      }
    }
  }

  void _showSaveError() {
    TopCardNotification.show(
      context,
      '현재 위치 설정을 변경하지 못했어요. 다시 시도해 주세요.',
      type: TopCardNotificationType.error,
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('현재 위치 설정')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            if (_session == null)
              const Card(
                child: ListTile(
                  leading: Icon(Icons.my_location),
                  title: Text('현재 위치 사용'),
                  subtitle: Text('현재 위치를 사용하려면 로그인하거나 비회원으로 시작해 주세요.'),
                ),
              )
            else
              FutureBuilder<CurrentLocationGrant?>(
                key: ValueKey(_session),
                future: _grant,
                builder: (context, snapshot) {
                  final loading =
                      snapshot.connectionState != ConnectionState.done;
                  return Card(
                    child: SwitchListTile(
                      title: const Text('현재 위치 사용'),
                      subtitle: const Text(
                        '만 14세 이상 확인과 위치 이용 동의 후 내 위치를 표시해요. '
                        '기기 위치 권한은 휴대폰 설정에서 관리할 수 있어요.',
                      ),
                      value: snapshot.data?.isValid ?? false,
                      onChanged: loading || _saving ? null : _setEnabled,
                    ),
                  );
                },
              ),
            const SizedBox(height: 16),
            Text(
              '이미 저장한 출조 지점을 없애려면 해당 기록을 수정하거나 삭제하세요.',
              style: Theme.of(
                context,
              ).textTheme.bodyMedium?.copyWith(color: colors.onSurfaceVariant),
            ),
          ],
        ),
      ),
    );
  }
}
