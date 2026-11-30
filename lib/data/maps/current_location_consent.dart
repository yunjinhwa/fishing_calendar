import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../local/data_owner_key.dart';
import '../repositories/auth_session_repository.dart';

typedef CurrentLocationSession = ({String ownerKey, int generation});

final class CurrentLocationGrant {
  const CurrentLocationGrant._(this._current);

  final bool Function() _current;

  bool get isValid => _current();
}

/// Keeps device location consent scoped to a member account or guest session.
class CurrentLocationConsent extends ChangeNotifier {
  CurrentLocationConsent._();

  static final instance = CurrentLocationConsent._();
  static String preferenceKey(String ownerKey) =>
      'current_location_consent_v2.$ownerKey';
  static String previousPreferenceKey(String ownerKey) =>
      'current_location_consent_v1.$ownerKey';

  final _auth = AuthSessionRepository.instance;
  final _failedOwnerKeys = <String>{};
  CurrentLocationSession? _guestConsentSession;
  int _revision = 0;
  bool _writing = false;

  CurrentLocationSession? get session {
    if (!_auth.hasActiveSession ||
        _auth.isDeletingAccount ||
        _auth.hasPendingAccountDeletion) {
      return null;
    }
    final owner = _auth.dataOwnerKey;
    if (_auth.isMember && owner == DataOwnerKey.anonymous) return null;
    return (ownerKey: owner, generation: _auth.sessionGeneration);
  }

  Future<CurrentLocationGrant?> activeGrant() async {
    final owner = session;
    final revision = _revision;
    if (owner == null || _writing) return null;
    bool isCurrent() => session == owner && revision == _revision;
    if (owner.ownerKey == DataOwnerKey.anonymous) {
      return _guestConsentSession == owner
          ? CurrentLocationGrant._(isCurrent)
          : null;
    }
    try {
      final preferences = await SharedPreferences.getInstance();
      if (!isCurrent() ||
          _writing ||
          _failedOwnerKeys.contains(owner.ownerKey)) {
        return null;
      }
      final granted = preferences.getInt(preferenceKey(owner.ownerKey));
      return granted != null && granted > 0
          ? CurrentLocationGrant._(isCurrent)
          : null;
    } on Object {
      return null;
    }
  }

  Future<CurrentLocationGrant?> allow(
    CurrentLocationSession owner, {
    required bool confirmedAtLeastFourteen,
  }) async {
    if (!confirmedAtLeastFourteen) return null;
    final stored = await _write(owner, allowed: true);
    return stored && session == owner ? activeGrant() : null;
  }

  Future<bool> revoke(CurrentLocationSession owner) =>
      _write(owner, allowed: false);

  Future<bool> _write(
    CurrentLocationSession owner, {
    required bool allowed,
  }) async {
    if (session != owner || _writing) return false;
    _writing = true;
    if (!allowed) {
      _revision++;
      notifyListeners();
    }
    try {
      if (owner.ownerKey == DataOwnerKey.anonymous) {
        _guestConsentSession = allowed ? owner : null;
        return true;
      }
      final preferences = await SharedPreferences.getInstance();
      if (session != owner) return false;
      final previousKey = previousPreferenceKey(owner.ownerKey);
      if (preferences.containsKey(previousKey) &&
          !await preferences.remove(previousKey)) {
        _failedOwnerKeys.add(owner.ownerKey);
        return false;
      }
      if (allowed && session != owner) return false;
      final key = preferenceKey(owner.ownerKey);
      final saved = await (allowed
          ? preferences.setInt(key, DateTime.now().millisecondsSinceEpoch)
          : preferences.remove(key));
      if (saved) {
        _failedOwnerKeys.remove(owner.ownerKey);
      } else {
        // SharedPreferences updates its cache even when a platform write fails.
        _failedOwnerKeys.add(owner.ownerKey);
      }
      return saved;
    } on Object {
      _failedOwnerKeys.add(owner.ownerKey);
      return false;
    } finally {
      _writing = false;
      notifyListeners();
    }
  }
}
