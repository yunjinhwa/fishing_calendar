import 'package:flutter/material.dart';

import '../../data/maps/current_location_consent.dart';
import '../common/top_card_notification.dart';

Future<CurrentLocationGrant?> requestCurrentLocationConsent(
  BuildContext context,
) async {
  final consent = CurrentLocationConsent.instance;
  final owner = consent.session;
  if (owner == null) {
    TopCardNotification.show(
      context,
      '현재 이용 상태에서는 내 위치를 사용할 수 없어요. 장소를 검색하거나 지도에서 지점을 골라 주세요.',
      type: TopCardNotificationType.warning,
    );
    return null;
  }
  final current = await consent.activeGrant();
  if (!context.mounted || consent.session != owner) return null;
  if (current?.isValid == true) return current;
  if (ModalRoute.of(context)?.isCurrent == false) return null;

  var confirmedAtLeastFourteen = false;
  final agreed = await showDialog<bool>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setState) => AlertDialog(
        title: const Text('내 위치 사용'),
        scrollable: true,
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              '내 위치를 지도에 표시하고 주변 정보를 찾는 기능은 만 14세 이상부터 사용할 수 있어요.\n\n'
              '주소 조회에는 좌표가, 날씨와 수역 조회에는 위치를 바탕으로 계산한 격자나 지도 타일 정보가 외부 서비스에 전달돼요. '
              '회원이 출조 지점으로 선택해 저장하면 좌표가 기록에 포함되고, 동기화되는 기록은 서버에도 저장돼요.\n\n'
              '내정보의 현재 위치 설정에서 언제든 끌 수 있어요. 장소 검색이나 지도 지점 선택도 이용할 수 있어요.',
            ),
            const SizedBox(height: 12),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              title: const Text('만 14세 이상입니다'),
              value: confirmedAtLeastFourteen,
              onChanged: (value) =>
                  setState(() => confirmedAtLeastFourteen = value == true),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('사용 안 함'),
          ),
          FilledButton(
            onPressed: confirmedAtLeastFourteen
                ? () => Navigator.of(context).pop(true)
                : null,
            child: const Text('동의하고 사용'),
          ),
        ],
      ),
    ),
  );
  if (agreed != true || !context.mounted || consent.session != owner) {
    return null;
  }
  final granted = await consent.allow(
    owner,
    confirmedAtLeastFourteen: confirmedAtLeastFourteen,
  );
  if (!context.mounted || consent.session != owner) return null;
  if (granted?.isValid != true) {
    TopCardNotification.show(
      context,
      '내 위치 사용 설정을 저장하지 못했습니다. 다시 시도해 주세요.',
      type: TopCardNotificationType.error,
    );
  }
  return granted;
}
