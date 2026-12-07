import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart' show DatabaseException;

import '../../core/validation/auth_input_validator.dart';
import '../auth/auth_gateway.dart';
import '../auth/nickname_policy.dart';
import '../auth/signup_policy_versions.dart';
import '../local/data_owner_key.dart';
import '../local/local_identity_migration_service.dart';
import '../models/plan_entitlement.dart';
import '../models/user_plan.dart';
import '../models/user_plan_policy.dart';

enum AuthSignInResult {
  success,
  accountNotFound,
  invalidCredentials,
  credentialSetupRequired,
}

typedef RemoteAccountDeletionCleanup =
    Future<void> Function({
      required String ownerKey,
      required String email,
      required String firebaseUid,
    });

enum _LocalAccountDeletionOrigin { none, initiatedHere, observedRemotely }

class AuthSessionRepository extends ChangeNotifier {
  AuthSessionRepository._();

  static final AuthSessionRepository instance = AuthSessionRepository._();

  static const String _hasActiveSessionKey = 'auth_has_active_session';
  static const String _planKey = 'auth_plan';
  static const String _emailKey = 'auth_email';
  static const String _nicknameKey = 'auth_nickname';
  static const String _memberIdKey = 'auth_member_id';
  static const String _signOutOnRestartKey = 'auth_sign_out_on_restart';
  static const String _accountPlansKey = 'auth_account_plans';
  static const String _accountMigrationStatusesKey =
      'auth_account_migration_statuses';
  static const String _accountPolicyStatesKey = 'auth_account_policy_states_v1';
  static const String _accountNicknamesKey = 'auth_account_nicknames';
  static const String _accountPasswordHashesKey =
      'auth_account_password_hashes';
  static const String _firebasePolicyStatesKey =
      'auth_firebase_policy_states_v1';
  static const String _serverEntitlementStatesKey =
      'auth_server_entitlement_states_v1';
  static const String _firebaseNicknamesKey = 'auth_firebase_nicknames_v1';
  static const String _accountDeletionOriginsKey =
      'auth_account_deletion_origins_v1';

  AuthGateway? _authGateway;
  bool _hasActiveSession = false;
  bool _persistsAcrossRestarts = false;
  UserPlan _plan = UserPlan.guest;
  PlanMigrationStatus _migrationStatus = PlanMigrationStatus.none;
  String? _memberId;
  String? _email;
  String? _nickname;
  bool _requiresPasswordSetup = false;
  bool _isDeletingAccount = false;
  bool _hasPendingAccountDeletion = false;
  bool _accountDeletionInitiatedLocally = false;
  AuthFailure? _lastAuthFailure;
  PlanEntitlementSource _planEntitlementSource =
      PlanEntitlementSource.localDevelopment;
  DateTime? _planEntitlementCheckedAt;
  DateTime? _planEntitlementExpiresAt;
  String? _planEntitlementProvider;
  AuthFailure? _lastPlanEntitlementFailure;
  Timer? _planEntitlementExpiryTimer;
  StreamSubscription<bool>? _accountDeletionSubscription;
  int _accountDeletionWatchGeneration = 0;
  StreamSubscription<String>? _nicknameSubscription;
  String? _nicknameWatchUid;
  int _nicknameWatchGeneration = 0;
  int _nicknameRevision = 0;
  Future<void> _nicknamePersistence = Future<void>.value();
  int _pendingNicknamePersists = 0;
  bool _nicknameCacheDirty = false;
  Future<void>? _firebaseNicknameWrites;
  int _sessionGeneration = 0;
  Object? _activeAuthOperation;
  RemoteAccountDeletionCleanup? _remoteAccountDeletionCleanup;

  bool get hasActiveSession => _hasActiveSession;
  bool get isAuthOperationInProgress => _activeAuthOperation != null;
  int get sessionGeneration => _sessionGeneration;
  bool get persistsAcrossRestarts => _persistsAcrossRestarts;
  UserPlan get plan => _hasExpiredServerEntitlement ? UserPlan.free : _plan;
  PlanMigrationStatus get migrationStatus => _migrationStatus;
  String? get email => _email;
  String? get nickname => _nickname;
  bool get requiresPasswordSetup => _requiresPasswordSetup;
  bool get isDeletingAccount => _isDeletingAccount;
  bool get hasPendingAccountDeletion => _hasPendingAccountDeletion;
  bool get canResumeAccountDeletion =>
      _hasPendingAccountDeletion && _accountDeletionInitiatedLocally;
  bool get isAccountDeletedRemotely =>
      _hasPendingAccountDeletion && !_accountDeletionInitiatedLocally;
  bool get usesFirebaseAuth => _authGateway != null;
  bool get canSendPasswordResetEmail =>
      _authGateway?.availability == AuthGatewayAvailability.available;
  AuthFailure? get lastAuthFailure => _lastAuthFailure;
  bool get usesServerPlan => _authGateway != null;
  bool get canRefreshServerPlan =>
      !_isAccountDeletionLocked &&
      _authGateway != null &&
      (_memberId?.trim().isNotEmpty ?? false);
  PlanEntitlementSource get planEntitlementSource => _planEntitlementSource;
  DateTime? get planEntitlementCheckedAt => _planEntitlementCheckedAt;
  DateTime? get planEntitlementExpiresAt => _planEntitlementExpiresAt;
  String? get planEntitlementProvider => _planEntitlementProvider;
  AuthFailure? get lastPlanEntitlementFailure => _lastPlanEntitlementFailure;

  String get dataOwnerKey {
    if (!isMember) {
      return DataOwnerKey.anonymous;
    }

    final uid = _memberId?.trim();
    if (_authGateway != null && uid != null && uid.isNotEmpty) {
      return DataOwnerKey.firebaseUid(uid);
    }

    final normalizedEmail = _email == null
        ? ''
        : DataOwnerKey.normalizeEmail(_email!);
    return normalizedEmail.isEmpty
        ? DataOwnerKey.anonymous
        : DataOwnerKey.legacyEmail(normalizedEmail);
  }

  String? get memberId {
    if (!isMember) {
      return null;
    }

    final id = _memberId?.trim();
    if (id != null && id.isNotEmpty) {
      return id;
    }

    final normalizedEmail = _email == null
        ? ''
        : DataOwnerKey.normalizeEmail(_email!);
    return normalizedEmail.isEmpty ? null : normalizedEmail;
  }

  bool get _hasExpiredServerEntitlement {
    final expiresAt = _planEntitlementExpiresAt;
    return _authGateway != null &&
        _plan == UserPlan.paid &&
        expiresAt != null &&
        !expiresAt.isAfter(DateTime.now());
  }

  bool get isGuest => !_hasActiveSession || plan == UserPlan.guest;
  bool get isMember => _hasActiveSession && plan != UserPlan.guest;
  bool get isFree => isMember && plan == UserPlan.free;
  bool get isPaid => isMember && plan == UserPlan.paid;
  bool get isPlanMigrationPending =>
      isPaid && _migrationStatus == PlanMigrationStatus.localToCloudPending;

  UserPlanPolicy get policy =>
      UserPlanPolicy.forPlan(isGuest ? UserPlan.guest : plan);

  bool get _isAccountDeletionLocked =>
      _isDeletingAccount || _hasPendingAccountDeletion;

  bool get canManageRecords =>
      !_isAccountDeletionLocked && policy.canManageRecords;
  bool get canEditProfile => isMember && !_isAccountDeletionLocked;
  bool get canUseOfflineRecords =>
      !_isAccountDeletionLocked && policy.canUseOfflineRecords;
  bool get canUseCloudSync =>
      !_isAccountDeletionLocked &&
      policy.canUseCloudSync &&
      !isPlanMigrationPending &&
      (_authGateway == null || _memberId != null);
  bool get canUseOutbox => !_isAccountDeletionLocked && policy.usesOutbox;

  bool allows(UserCapability capability) {
    switch (capability) {
      case UserCapability.manageRecords:
        return canManageRecords;
      case UserCapability.cloudSync:
        return canUseCloudSync;
      case UserCapability.outbox:
        return canUseOutbox;
    }
  }

  String get planLabel {
    if (!_hasActiveSession) {
      return '방문 전';
    }
    return plan.label;
  }

  String get displayName {
    if (!_hasActiveSession) {
      return '사용자';
    }
    if (plan == UserPlan.guest) {
      return '비회원';
    }

    final savedNickname = _nickname?.trim();
    if (savedNickname != null && savedNickname.isNotEmpty) {
      return savedNickname;
    }

    final savedEmail = _email?.trim();
    if (savedEmail != null && savedEmail.isNotEmpty) {
      return savedEmail;
    }
    return plan.label;
  }

  /// Passing a gateway opts this repository into Firebase-backed member auth.
  /// A null gateway keeps the existing local-only development behavior.
  void configureAuthGateway(AuthGateway? gateway) {
    _requireNoAuthOperation();
    if (!identical(_authGateway, gateway)) {
      _sessionGeneration += 1;
    }
    _stopAccountDeletionWatch();
    _stopNicknameWatch();
    _authGateway = gateway;
    _lastAuthFailure = gateway?.availabilityFailure;
    if (gateway == null) {
      _resetPlanEntitlementState();
    }
  }

  void configureRemoteAccountDeletionCleanup(
    RemoteAccountDeletionCleanup? cleanup,
  ) {
    _remoteAccountDeletionCleanup = cleanup;
  }

  Future<void> loadSession() => _runAuthOperation(_loadSession);

  Future<void> _loadSession() async {
    final gateway = _authGateway;
    if (gateway != null) {
      await _loadFirebaseSession(gateway);
      return;
    }
    await _loadLegacySession();
  }

  Future<void> _loadLegacySession() async {
    final prefs = await SharedPreferences.getInstance();
    final hasSession = prefs.getBool(_hasActiveSessionKey) ?? false;

    if (!hasSession) {
      _applySignedOut(notify: false);
      return;
    }

    final email = prefs.getString(_emailKey);
    final persistedPlan = UserPlan.fromStorageValue(prefs.getString(_planKey));
    final hasPersistedMemberIdentity =
        email != null &&
        AuthInputValidator.isValidEmail(email) &&
        persistedPlan != UserPlan.guest;
    var accountPlan = hasPersistedMemberIdentity
        ? await _readAccountPlan(email)
        : null;

    if (accountPlan == null && hasPersistedMemberIdentity) {
      await _writeAccountState(
        email,
        plan: persistedPlan,
        migrationStatus: PlanMigrationStatus.none,
      );
      await _writeAccountNickname(email, prefs.getString(_nicknameKey));
      accountPlan = persistedPlan;
    }

    final plan = hasPersistedMemberIdentity
        ? accountPlan ?? persistedPlan
        : UserPlan.guest;
    final migrationStatus = plan == UserPlan.paid && email != null
        ? await _readAccountMigrationStatus(email)
        : PlanMigrationStatus.none;
    final passwordHash = email == null
        ? null
        : await _readAccountPasswordHash(email);
    final requiresPasswordSetup =
        plan != UserPlan.guest &&
        email != null &&
        AuthInputValidator.isValidEmail(email) &&
        passwordHash == null;

    _applySession(
      hasActiveSession: true,
      persistsAcrossRestarts: true,
      plan: plan,
      migrationStatus: migrationStatus,
      memberId: null,
      email: email,
      nickname: prefs.getString(_nicknameKey),
      requiresPasswordSetup: requiresPasswordSetup,
      notify: false,
    );
  }

  Future<void> _loadFirebaseSession(AuthGateway gateway) async {
    final prefs = await SharedPreferences.getInstance();
    _lastAuthFailure = gateway.availabilityFailure;
    if (gateway.availability == AuthGatewayAvailability.unavailable) {
      _applySignedOut(notify: false);
      return;
    }

    if (prefs.getBool(_signOutOnRestartKey) ?? false) {
      final preserveGuestSession =
          (prefs.getBool(_hasActiveSessionKey) ?? false) &&
          UserPlan.fromStorageValue(prefs.getString(_planKey)) ==
              UserPlan.guest;
      try {
        await gateway.signOut();
        await _removePreference(
          prefs,
          _signOutOnRestartKey,
          'clear restart sign-out',
        );
        if (!preserveGuestSession) {
          await _clearPersistedSession(prefs);
        }
      } on AuthFailure catch (failure) {
        _lastAuthFailure = failure;
        _applySignedOut(notify: false);
        return;
      }
    }

    AuthUser? user;
    try {
      user = await gateway.restoreUser();
    } on AuthFailure catch (failure) {
      _lastAuthFailure = failure;
      _applySignedOut(notify: false);
      return;
    }

    if (user == null) {
      if (prefs.getString(_memberIdKey)?.trim().isNotEmpty ?? false) {
        await _clearPersistedSession(prefs);
      }
      if (await _restoreLegacyPasswordSetupSession(prefs)) {
        return;
      }
      final hasGuestSession =
          (prefs.getBool(_hasActiveSessionKey) ?? false) &&
          UserPlan.fromStorageValue(prefs.getString(_planKey)) ==
              UserPlan.guest;
      if (hasGuestSession) {
        _applySession(
          hasActiveSession: true,
          persistsAcrossRestarts: true,
          plan: UserPlan.guest,
          migrationStatus: PlanMigrationStatus.none,
          memberId: null,
          email: null,
          nickname: null,
          requiresPasswordSetup: false,
          notify: false,
        );
      } else {
        _applySignedOut(notify: false);
      }
      return;
    }

    try {
      await _establishFirebaseSession(
        gateway: gateway,
        user: user,
        rememberSession: true,
        migrateLegacyAccount: false,
        allowCachedNickname: true,
        allowOfflineAccountDeletionCheck: true,
        updateAuthDisplayName: false,
        notify: false,
      );
      _lastAuthFailure = null;
    } on DatabaseException {
      // A local storage failure is recoverable by the startup screen. Preserve
      // the native account and persisted session so retry can restore it.
      rethrow;
    } on Object catch (error, stackTrace) {
      _lastAuthFailure = _asAuthFailure(error, stackTrace);
      await _bestEffortSignOut(gateway, expectedUid: user.uid);
      _applySignedOut(notify: false);
    }
  }

  Future<bool> _restoreLegacyPasswordSetupSession(
    SharedPreferences prefs,
  ) async {
    final hasSession = prefs.getBool(_hasActiveSessionKey) ?? false;
    final email = prefs.getString(_emailKey);
    final plan = UserPlan.fromStorageValue(prefs.getString(_planKey));
    final hasFirebaseMemberId =
        (prefs.getString(_memberIdKey)?.trim().isNotEmpty ?? false);
    final isValidLegacyMember =
        hasSession &&
        !hasFirebaseMemberId &&
        plan != UserPlan.guest &&
        email != null &&
        AuthInputValidator.isValidEmail(email);
    if (!isValidLegacyMember || await _readAccountPasswordHash(email) != null) {
      return false;
    }

    await _loadLegacySession();
    return _requiresPasswordSetup;
  }

  Future<void> continueAsGuest() => _runAuthOperation(_continueAsGuest);

  Future<void> _continueAsGuest() async {
    final gateway = _authGateway;
    var needsSignOutRetry = false;
    if (gateway != null) {
      if (gateway.availability == AuthGatewayAvailability.available) {
        try {
          await gateway.signOut();
        } on AuthFailure catch (failure) {
          _lastAuthFailure = failure;
          needsSignOutRetry = true;
        }
      } else {
        _lastAuthFailure = gateway.availabilityFailure;
        needsSignOutRetry = true;
      }
    }

    await _saveSession(
      plan: UserPlan.guest,
      migrationStatus: PlanMigrationStatus.none,
      memberId: null,
      email: null,
      nickname: null,
      persistSession: true,
      requiresPasswordSetup: false,
    );
    final prefs = await SharedPreferences.getInstance();
    if (needsSignOutRetry) {
      _requirePreferenceSuccess(
        await prefs.setBool(_signOutOnRestartKey, true),
        'schedule guest sign-out retry',
      );
    } else {
      await _removePreference(
        prefs,
        _signOutOnRestartKey,
        'clear restart sign-out',
      );
    }
  }

  /// Requests recovery without reading or changing local account/session data.
  /// A successful request does not disclose whether the address is registered.
  Future<void> sendPasswordResetEmail({required String email}) async {
    final normalizedEmail = DataOwnerKey.normalizeEmail(email);
    if (!AuthInputValidator.isValidEmail(normalizedEmail)) {
      throw const AuthFailure(
        code: AuthFailureCode.invalidEmail,
        message: '올바른 이메일 주소를 입력해 주세요.',
      );
    }

    final gateway = _authGateway;
    if (gateway == null) {
      throw const AuthFailure(
        code: AuthFailureCode.configuration,
        message: '비밀번호 재설정을 위한 인증 서비스가 설정되지 않았습니다.',
      );
    }
    _requireAvailableGateway(gateway);

    try {
      await gateway.sendPasswordResetEmail(email: normalizedEmail);
    } on AuthFailure catch (failure) {
      if (failure.code == AuthFailureCode.userNotFound ||
          failure.code == AuthFailureCode.userDisabled) {
        return;
      }
      rethrow;
    }
  }

  Future<AuthSignInResult> signIn({
    required String email,
    required String password,
    String? nickname,
    bool rememberSession = true,
  }) => _runAuthOperation(
    () => _signIn(
      email: email,
      password: password,
      nickname: nickname,
      rememberSession: rememberSession,
    ),
  );

  Future<AuthSignInResult> _signIn({
    required String email,
    required String password,
    required String? nickname,
    required bool rememberSession,
  }) async {
    final normalizedEmail = DataOwnerKey.normalizeEmail(email);
    if (!AuthInputValidator.isValidEmail(normalizedEmail) || password.isEmpty) {
      return AuthSignInResult.invalidCredentials;
    }

    final gateway = _authGateway;
    if (gateway != null) {
      return _signInWithFirebase(
        gateway: gateway,
        email: normalizedEmail,
        password: password,
        nickname: nickname,
        rememberSession: rememberSession,
      );
    }
    return _signInLocally(
      email: normalizedEmail,
      password: password,
      nickname: nickname,
      rememberSession: rememberSession,
    );
  }

  Future<AuthSignInResult> _signInLocally({
    required String email,
    required String password,
    required String? nickname,
    required bool rememberSession,
  }) async {
    final savedPlan = await _readAccountPlan(email);
    if (savedPlan == null) {
      return AuthSignInResult.accountNotFound;
    }

    final savedPasswordHash = await _readAccountPasswordHash(email);
    if (savedPasswordHash == null) {
      return AuthSignInResult.credentialSetupRequired;
    }
    if (savedPasswordHash != _hashPassword(password)) {
      return AuthSignInResult.invalidCredentials;
    }

    final migrationStatus = savedPlan == UserPlan.paid
        ? await _readAccountMigrationStatus(email)
        : PlanMigrationStatus.none;
    final accountNickname = nickname ?? await _readAccountNickname(email);
    await _writeAccountState(
      email,
      plan: savedPlan,
      migrationStatus: migrationStatus,
    );
    await _saveSession(
      plan: savedPlan,
      migrationStatus: migrationStatus,
      memberId: null,
      email: email,
      nickname: accountNickname,
      persistSession: rememberSession,
      requiresPasswordSetup: false,
    );
    return AuthSignInResult.success;
  }

  Future<AuthSignInResult> _signInWithFirebase({
    required AuthGateway gateway,
    required String email,
    required String password,
    required String? nickname,
    required bool rememberSession,
  }) async {
    _requireAvailableGateway(gateway);
    if (!rememberSession) {
      await _scheduleRestartSignOut();
    }
    AuthUser user;
    String? resolvedNickname = nickname;
    var migrateLegacyAccount = false;

    try {
      user = await gateway.signInWithEmailAndPassword(
        email: email,
        password: password,
      );
      final localPasswordHash = await _readAccountPasswordHash(email);
      migrateLegacyAccount =
          localPasswordHash != null &&
          localPasswordHash == _hashPassword(password);
    } on AuthFailure catch (failure) {
      final canTryLegacyMigration =
          failure.code == AuthFailureCode.userNotFound ||
          failure.code == AuthFailureCode.invalidCredentials;
      if (!canTryLegacyMigration) {
        rethrow;
      }

      final legacyPlan = await _readAccountPlan(email);
      if (legacyPlan == null) {
        return failure.code == AuthFailureCode.userNotFound
            ? AuthSignInResult.accountNotFound
            : AuthSignInResult.invalidCredentials;
      }
      final legacyPasswordHash = await _readAccountPasswordHash(email);
      if (legacyPasswordHash == null) {
        return AuthSignInResult.credentialSetupRequired;
      }
      if (legacyPasswordHash != _hashPassword(password)) {
        return AuthSignInResult.invalidCredentials;
      }

      resolvedNickname ??= await _readAccountNickname(email);
      try {
        user = await gateway.registerWithEmailAndPassword(
          email: email,
          password: password,
        );
      } on AuthFailure catch (registrationFailure) {
        if (registrationFailure.code == AuthFailureCode.emailAlreadyInUse) {
          return AuthSignInResult.invalidCredentials;
        }
        rethrow;
      }
      migrateLegacyAccount = true;
    }

    try {
      await _establishFirebaseSession(
        gateway: gateway,
        user: user,
        rememberSession: rememberSession,
        nicknameOverride: resolvedNickname,
        migrateLegacyAccount: migrateLegacyAccount,
      );
      _lastAuthFailure = null;
      return AuthSignInResult.success;
    } on Object catch (error, stackTrace) {
      await _bestEffortSignOut(gateway, expectedUid: user.uid);
      throw _asAuthFailure(error, stackTrace);
    }
  }

  Future<bool> registerAsFree({
    required String email,
    required String password,
    required String nickname,
    bool rememberSession = true,
    SignupPolicyVersions? signupPolicyVersions,
  }) => _runAuthOperation(
    () => _registerAsFree(
      email: email,
      password: password,
      nickname: nickname,
      rememberSession: rememberSession,
      signupPolicyVersions: signupPolicyVersions,
    ),
  );

  Future<bool> _registerAsFree({
    required String email,
    required String password,
    required String nickname,
    required bool rememberSession,
    required SignupPolicyVersions? signupPolicyVersions,
  }) async {
    final normalizedEmail = DataOwnerKey.normalizeEmail(email);
    final normalizedNickname = NicknamePolicy.displayValue(nickname);
    if (!AuthInputValidator.isValidEmail(normalizedEmail)) {
      throw ArgumentError.value(email, 'email', '올바른 이메일 형식이어야 합니다.');
    }
    if (!AuthInputValidator.isValidPassword(password)) {
      throw ArgumentError('비밀번호는 8자 이상이며 영문과 숫자를 포함해야 합니다.');
    }
    if (!AuthInputValidator.isValidNickname(normalizedNickname)) {
      throw ArgumentError('닉네임은 2~20자의 한글, 영문, 숫자, 공백, 밑줄, 하이픈만 사용할 수 있습니다.');
    }

    final gateway = _authGateway;
    if (gateway != null) {
      return _registerWithFirebase(
        gateway: gateway,
        email: normalizedEmail,
        password: password,
        nickname: normalizedNickname,
        rememberSession: rememberSession,
        signupPolicyVersions: signupPolicyVersions,
      );
    }
    return _registerLocally(
      email: normalizedEmail,
      password: password,
      nickname: normalizedNickname,
      rememberSession: rememberSession,
    );
  }

  Future<bool> _registerLocally({
    required String email,
    required String password,
    required String nickname,
    required bool rememberSession,
  }) async {
    if (await _readAccountPlan(email) != null) {
      return false;
    }
    if (await _isLocalNicknameTaken(nickname)) {
      throw const AuthFailure(
        code: AuthFailureCode.nicknameAlreadyInUse,
        message: '이미 사용 중인 닉네임입니다.',
      );
    }

    await _writeAccountPasswordHash(email, _hashPassword(password));
    await _writeAccountNickname(email, nickname);
    await _writeAccountState(
      email,
      plan: UserPlan.free,
      migrationStatus: PlanMigrationStatus.none,
    );
    await _saveSession(
      plan: UserPlan.free,
      migrationStatus: PlanMigrationStatus.none,
      memberId: null,
      email: email,
      nickname: nickname,
      persistSession: rememberSession,
      requiresPasswordSetup: false,
    );
    return true;
  }

  Future<bool> _registerWithFirebase({
    required AuthGateway gateway,
    required String email,
    required String password,
    required String nickname,
    required bool rememberSession,
    required SignupPolicyVersions? signupPolicyVersions,
  }) async {
    _requireAvailableGateway(gateway);

    // Existing local accounts must prove ownership through sign-in so their
    // plan and records can be claimed safely.
    if (await _readAccountPlan(email) != null) {
      return false;
    }
    if (!rememberSession) {
      await _scheduleRestartSignOut();
    }

    AuthUser user;
    try {
      user = await gateway.registerWithEmailAndPassword(
        email: email,
        password: password,
      );
    } on AuthFailure catch (failure) {
      if (failure.code == AuthFailureCode.emailAlreadyInUse) {
        return false;
      }
      rethrow;
    }

    try {
      await _establishFirebaseSession(
        gateway: gateway,
        user: user,
        rememberSession: rememberSession,
        nicknameOverride: nickname,
        migrateLegacyAccount: false,
        signupPolicyVersions: signupPolicyVersions,
      );
      _lastAuthFailure = null;
      return true;
    } on Object catch (error, stackTrace) {
      final failure = _asAuthFailure(error, stackTrace);
      await _rollbackNewFirebaseRegistration(
        gateway,
        user: user,
        nickname: nickname,
        failure: failure,
      );
      throw failure;
    }
  }

  Future<String?> _readSessionNickname(
    AuthGateway gateway,
    String uid, {
    required bool allowCachedNickname,
  }) async {
    try {
      return await gateway.getRegisteredNickname(uid);
    } on AuthFailure catch (failure) {
      if (!allowCachedNickname ||
          failure.code != AuthFailureCode.networkUnavailable) {
        rethrow;
      }
      final cached = await _readFirebaseNickname(uid);
      if (cached == null || !AuthInputValidator.isValidNickname(cached)) {
        rethrow;
      }
      return cached;
    }
  }

  Future<void> _establishFirebaseSession({
    required AuthGateway gateway,
    required AuthUser user,
    required bool rememberSession,
    required bool migrateLegacyAccount,
    String? nicknameOverride,
    SignupPolicyVersions? signupPolicyVersions,
    bool allowCachedNickname = false,
    bool allowOfflineAccountDeletionCheck = false,
    bool updateAuthDisplayName = true,
    bool notify = true,
  }) async {
    _requireCurrentFirebaseUser(gateway, user);
    if (user.isAnonymous || user.uid.trim().isEmpty) {
      throw const AuthFailure(
        code: AuthFailureCode.accountConflict,
        message: '이메일 회원 계정만 사용할 수 있습니다.',
      );
    }
    final normalizedEmail = DataOwnerKey.normalizeEmail(user.email ?? '');
    if (!AuthInputValidator.isValidEmail(normalizedEmail)) {
      throw const AuthFailure(
        code: AuthFailureCode.accountConflict,
        message: '인증 계정의 이메일 정보를 확인할 수 없습니다.',
      );
    }

    var localDeletionOrigin = await _readAccountDeletionOrigin(user.uid);
    var hasPendingAccountDeletion = false;
    var accountDeletionStatusKnown = true;
    try {
      hasPendingAccountDeletion = await gateway.hasPendingAccountDeletion(
        user.uid,
      );
    } on ConfirmedAccountDeletion {
      final currentUser = gateway.currentUser;
      if (identical(_authGateway, gateway) &&
          (currentUser == null || currentUser.uid == user.uid)) {
        await _persistRemoteAccountDeletionAndCleanup(
          uid: user.uid,
          ownerKey: DataOwnerKey.firebaseUid(user.uid),
          email: normalizedEmail,
        );
      }
      rethrow;
    } on AuthFailure catch (failure) {
      final canContinueOffline =
          allowOfflineAccountDeletionCheck &&
          failure.code == AuthFailureCode.networkUnavailable;
      if (!canContinueOffline) {
        rethrow;
      }
      accountDeletionStatusKnown = false;
    }
    _requireCurrentFirebaseUser(gateway, user);

    if (hasPendingAccountDeletion ||
        (!accountDeletionStatusKnown &&
            localDeletionOrigin != _LocalAccountDeletionOrigin.none)) {
      if (hasPendingAccountDeletion &&
          localDeletionOrigin == _LocalAccountDeletionOrigin.none) {
        localDeletionOrigin = _LocalAccountDeletionOrigin.observedRemotely;
        await _setAccountDeletionOrigin(user.uid, localDeletionOrigin);
      }
      final cachedNickname = await _readFirebaseNickname(user.uid);
      _hasPendingAccountDeletion = true;
      _accountDeletionInitiatedLocally =
          localDeletionOrigin == _LocalAccountDeletionOrigin.initiatedHere;
      await _saveSession(
        plan: UserPlan.free,
        migrationStatus: PlanMigrationStatus.none,
        memberId: user.uid,
        email: normalizedEmail,
        nickname: cachedNickname ?? user.displayName,
        persistSession: rememberSession,
        requiresPasswordSetup: false,
        notify: false,
      );
      _resetPlanEntitlementState();
      _startAccountDeletionWatch(gateway, user.uid);
      if (notify) {
        notifyListeners();
      }
      await _runRemoteAccountDeletionCleanup(
        ownerKey: DataOwnerKey.firebaseUid(user.uid),
        email: normalizedEmail,
        firebaseUid: user.uid,
      );
      return;
    }
    if (localDeletionOrigin != _LocalAccountDeletionOrigin.none &&
        accountDeletionStatusKnown) {
      await _setAccountDeletionOrigin(
        user.uid,
        _LocalAccountDeletionOrigin.none,
      );
    }
    _hasPendingAccountDeletion = false;
    _accountDeletionInitiatedLocally = false;

    await LocalIdentityMigrationService.instance.claimLegacyMemberData(
      firebaseUid: user.uid,
      authenticatedEmail: normalizedEmail,
      allowInitialClaim: migrateLegacyAccount,
    );
    _requireCurrentFirebaseUser(gateway, user);

    var localState = await _readFirebaseAccountState(user.uid);
    if (localState == null && migrateLegacyAccount) {
      final legacyPlan = await _readAccountPlan(normalizedEmail);
      if (legacyPlan != null) {
        localState = _FirebaseAccountState(
          plan: legacyPlan,
          migrationStatus: legacyPlan == UserPlan.paid
              ? await _readAccountMigrationStatus(normalizedEmail)
              : PlanMigrationStatus.none,
        );
      }
    }
    late _ResolvedServerAccountState resolution;
    String? fetchedNickname;
    // Both reads depend on the deletion barrier above, but not on each other.
    // Join both before propagating errors so another auth operation cannot
    // start while a previous read is still updating its local plan cache.
    await Future.wait<void>([
      _resolveServerAccountState(
        gateway: gateway,
        uid: user.uid,
        localState: localState,
      ).then((value) {
        resolution = value;
      }),
      _readSessionNickname(
        gateway,
        user.uid,
        allowCachedNickname: allowCachedNickname,
      ).then((value) {
        fetchedNickname = value;
      }),
    ]);
    _requireCurrentFirebaseUser(gateway, user);
    final state = resolution.accountState;
    var nickname = fetchedNickname;
    if (nickname == null || signupPolicyVersions != null) {
      var nicknameCandidate = nickname ?? nicknameOverride?.trim();
      nicknameCandidate = nicknameCandidate == null || nicknameCandidate.isEmpty
          ? user.displayName?.trim()
          : nicknameCandidate;
      nicknameCandidate =
          migrateLegacyAccount &&
              (nicknameCandidate == null || nicknameCandidate.isEmpty)
          ? await _readAccountNickname(normalizedEmail)
          : nicknameCandidate;
      if (nicknameCandidate == null ||
          !AuthInputValidator.isValidNickname(nicknameCandidate)) {
        throw const AuthFailure(
          code: AuthFailureCode.nicknameRequired,
          message: '계정을 계속 사용하려면 닉네임을 설정해야 합니다.',
        );
      }
      nickname = await gateway.claimNickname(
        uid: user.uid,
        nickname: nicknameCandidate,
        signupPolicyVersions: signupPolicyVersions,
      );
    }
    _requireCurrentFirebaseUser(gateway, user);

    // The verified Firestore nickname already drives the UI. Repairing the
    // optional Auth mirror can wait until an interactive sign-in.
    if (updateAuthDisplayName && user.displayName != nickname) {
      try {
        final updatedUser = await gateway.updateDisplayName(nickname);
        _requireCurrentFirebaseUser(gateway, user);
        if (updatedUser.uid != user.uid) {
          throw const AuthFailure(
            code: AuthFailureCode.sessionExpired,
            message: '인증 처리 중 로그인 계정이 변경되었습니다.',
          );
        }
        user = updatedUser;
      } on AuthFailure catch (failure) {
        if (failure.code == AuthFailureCode.sessionExpired) rethrow;
        // Firestore owns nickname uniqueness. The Firebase Auth display name
        // can be repaired on a later successful sign-in.
      }
    }
    await _writeFirebaseNickname(user.uid, nickname);

    if (migrateLegacyAccount) {
      await _removeAccountPasswordHash(normalizedEmail);
    }
    _requireCurrentFirebaseUser(gateway, user);
    await _saveSession(
      plan: state.plan,
      migrationStatus: state.migrationStatus,
      memberId: user.uid,
      email: normalizedEmail,
      nickname: nickname,
      persistSession: rememberSession,
      requiresPasswordSetup: false,
      notify: false,
    );
    _applyResolvedPlanEntitlement(resolution);
    _startAccountDeletionWatch(gateway, user.uid);
    _startNicknameWatch(gateway, user.uid);
    if (notify) {
      notifyListeners();
    }

    final prefs = await SharedPreferences.getInstance();
    if (rememberSession) {
      await _removePreference(
        prefs,
        _signOutOnRestartKey,
        'clear restart sign-out',
      );
    } else {
      _requirePreferenceSuccess(
        await prefs.setBool(_signOutOnRestartKey, true),
        'schedule restart sign-out',
      );
    }
  }

  /// Renames only the captured member. Firestore remains the verified source
  /// when optional local cache persistence or the Auth display-name mirror fails.
  Future<bool> updateNickname(
    String nickname, {
    required String expectedNickname,
  }) => _runAuthOperation(() async {
    _requireProfileAccess();
    final displayNickname = NicknamePolicy.displayValue(nickname);
    if (!NicknamePolicy.isValid(displayNickname)) {
      throw const AuthFailure(
        code: AuthFailureCode.invalidProfile,
        message: '닉네임은 2~20자의 한글, 영문, 숫자, 공백, 밑줄, 하이픈만 사용할 수 있습니다.',
      );
    }
    final previousNickname = _nickname ?? '';
    if (NicknamePolicy.displayValue(expectedNickname) != previousNickname) {
      throw const AuthFailure(
        code: AuthFailureCode.accountConflict,
        message: '다른 기기에서 닉네임이 변경되었습니다. 최신 정보를 확인해 주세요.',
      );
    }
    if (displayNickname == previousNickname) return false;

    final gateway = _authGateway;
    final owner = dataOwnerKey;
    final generation = _sessionGeneration;
    final currentEmail = _email!;
    bool current() =>
        canEditProfile &&
        generation == _sessionGeneration &&
        owner == dataOwnerKey &&
        identical(gateway, _authGateway);
    if (gateway == null) {
      final prefs = await SharedPreferences.getInstance();
      if (!current()) throw _profileSessionChanged();
      final nicknames = _decodeStringMap(prefs.getString(_accountNicknamesKey));
      final emailKey = DataOwnerKey.normalizeEmail(currentEmail);
      final canonical = NicknamePolicy.canonicalKey(displayNickname);
      if (nicknames.entries.any(
        (entry) =>
            entry.key != emailKey &&
            NicknamePolicy.canonicalKey(entry.value) == canonical,
      )) {
        throw const AuthFailure(
          code: AuthFailureCode.nicknameAlreadyInUse,
          message: '이미 사용 중인 닉네임입니다.',
        );
      }
      final oldAccountNickname = nicknames[emailKey];
      nicknames[emailKey] = displayNickname;
      try {
        _requirePreferenceSuccess(
          await prefs.setString(_accountNicknamesKey, jsonEncode(nicknames)),
          'save account nickname',
        );
        if (!current()) throw _profileSessionChanged();
        if (_persistsAcrossRestarts) {
          _requirePreferenceSuccess(
            await prefs.setString(_nicknameKey, displayNickname),
            'save session nickname',
          );
        }
        if (!current()) throw _profileSessionChanged();
      } on Object {
        // Preserve other accounts added during an external identity change.
        final latest = _decodeStringMap(prefs.getString(_accountNicknamesKey));
        if (oldAccountNickname == null) {
          latest.remove(emailKey);
        } else {
          latest[emailKey] = oldAccountNickname;
        }
        try {
          await prefs.setString(_accountNicknamesKey, jsonEncode(latest));
          if (current() && _persistsAcrossRestarts) {
            await _writeOptionalString(
              prefs,
              _nicknameKey,
              previousNickname,
              'restore session nickname',
            );
          }
        } on Object {
          // Keep the original storage/session error visible to the caller.
        }
        rethrow;
      }
      _nicknameRevision++;
      _nickname = displayNickname;
      notifyListeners();
      return true;
    }

    _requireAvailableGateway(gateway);
    final uid = _memberId;
    if (uid == null || gateway.currentUser?.uid != uid) {
      throw _profileSessionChanged();
    }
    if (gateway is! NicknameProfileGateway) {
      throw const AuthFailure(
        code: AuthFailureCode.serviceUnavailable,
        message: '닉네임 변경 서비스를 사용할 수 없습니다.',
      );
    }
    final revision = _nicknameRevision;
    final resolved = await (gateway as NicknameProfileGateway).changeNickname(
      uid: uid,
      nickname: displayNickname,
      expectedNickname: previousNickname,
    );
    if (!current() || gateway.currentUser?.uid != uid) {
      throw _profileSessionChanged();
    }
    if (!NicknamePolicy.isValid(resolved)) {
      throw const AuthFailure(
        code: AuthFailureCode.invalidProfile,
        message: '서버의 닉네임 응답을 확인할 수 없습니다.',
      );
    }
    // A newer server snapshot can arrive before this transaction's response.
    // Do not replace it with the older committed name.
    if (_nicknameRevision == revision ||
        _nickname == previousNickname ||
        _nickname == resolved) {
      _publishVerifiedNickname(gateway, uid, generation, resolved);
      await _nicknamePersistence;
    }
    return true;
  });

  Future<void> refreshNickname() => _runAuthOperation(() async {
    _requireProfileAccess();
    final gateway = _authGateway;
    if (gateway == null) return;
    _requireAvailableGateway(gateway);
    final uid = _memberId;
    final generation = _sessionGeneration;
    final revision = _nicknameRevision;
    if (uid == null || gateway.currentUser?.uid != uid) {
      throw _profileSessionChanged();
    }
    final nickname = await gateway.getRegisteredNickname(uid);
    if (!canEditProfile ||
        generation != _sessionGeneration ||
        !identical(gateway, _authGateway) ||
        gateway.currentUser?.uid != uid) {
      throw _profileSessionChanged();
    }
    if (nickname == null || !NicknamePolicy.isValid(nickname)) {
      throw const AuthFailure(
        code: AuthFailureCode.invalidProfile,
        message: '저장된 닉네임 정보를 확인할 수 없습니다.',
      );
    }
    if (_nicknameRevision == revision) {
      _publishVerifiedNickname(gateway, uid, generation, nickname);
      await _nicknamePersistence;
    }
    _startNicknameWatch(gateway, uid);
  });

  void _requireProfileAccess() {
    if (!canEditProfile || _email == null) {
      throw const AuthFailure(
        code: AuthFailureCode.noCurrentUser,
        message: '프로필을 변경할 로그인 계정을 확인해 주세요.',
      );
    }
  }

  AuthFailure _profileSessionChanged() => const AuthFailure(
    code: AuthFailureCode.sessionExpired,
    message: '로그인 계정이 변경되어 프로필 처리를 중단했습니다.',
  );

  void _publishVerifiedNickname(
    AuthGateway gateway,
    String uid,
    int generation,
    String nickname,
  ) {
    final value = NicknamePolicy.displayValue(nickname);
    final changed = _nickname != value;
    if (changed) {
      _nickname = value;
      _nicknameRevision++;
      _nicknameCacheDirty = true;
    }
    if (!changed && (!_nicknameCacheDirty || _pendingNicknamePersists != 0)) {
      return;
    }
    final revision = _nicknameRevision;
    _pendingNicknamePersists++;
    _nicknamePersistence = _nicknamePersistence
        .then((_) async {
          if (!canEditProfile ||
              !identical(gateway, _authGateway) ||
              generation != _sessionGeneration ||
              _memberId != uid ||
              revision != _nicknameRevision ||
              _nickname != value) {
            return;
          }
          try {
            // The UID cache is used by Firebase restoration. Do not rewrite the
            // global legacy identity/preferences from an asynchronous watch event.
            await _writeFirebaseNickname(uid, value);
            if (generation == _sessionGeneration &&
                revision == _nicknameRevision &&
                _nickname == value) {
              _nicknameCacheDirty = false;
            }
          } on Object catch (error, stackTrace) {
            developer.log(
              'Deferred verified nickname cache persistence.',
              name: 'AuthSessionRepository',
              error: error,
              stackTrace: stackTrace,
            );
          }
        })
        .whenComplete(() {
          _pendingNicknamePersists--;
        });
    if (changed) notifyListeners();
  }

  void _startNicknameWatch(AuthGateway gateway, String uid) {
    if (gateway is! NicknameProfileGateway ||
        !canEditProfile ||
        gateway.currentUser?.uid != uid) {
      return;
    }
    if (_nicknameWatchUid == uid && _nicknameSubscription != null) return;
    _stopNicknameWatch();
    _nicknameWatchUid = uid;
    final watchGeneration = _nicknameWatchGeneration;
    final generation = _sessionGeneration;
    bool current() =>
        watchGeneration == _nicknameWatchGeneration &&
        generation == _sessionGeneration &&
        identical(_authGateway, gateway) &&
        _memberId == uid &&
        gateway.currentUser?.uid == uid &&
        canEditProfile;
    try {
      final subscription = (gateway as NicknameProfileGateway)
          .watchNickname(uid)
          .listen(
            (nickname) {
              if (!current() || !NicknamePolicy.isValid(nickname)) return;
              _publishVerifiedNickname(gateway, uid, generation, nickname);
            },
            onError: (Object error, StackTrace stackTrace) {
              if (!current()) return;
              _stopNicknameWatch();
              // Offline and unavailable watches preserve the last verified nickname.
              developer.log(
                'Nickname watch could not refresh the profile.',
                name: 'AuthSessionRepository',
                error: error,
                stackTrace: stackTrace,
              );
            },
            onDone: () {
              if (watchGeneration == _nicknameWatchGeneration) {
                _stopNicknameWatch();
              }
            },
          );
      if (watchGeneration != _nicknameWatchGeneration) {
        _cancelNicknameSubscription(subscription);
      } else {
        _nicknameSubscription = subscription;
      }
    } on Object catch (error, stackTrace) {
      _stopNicknameWatch();
      developer.log(
        'Nickname watch could not start.',
        name: 'AuthSessionRepository',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  void _stopNicknameWatch() {
    _nicknameWatchGeneration++;
    _nicknameWatchUid = null;
    final subscription = _nicknameSubscription;
    _nicknameSubscription = null;
    if (subscription != null) _cancelNicknameSubscription(subscription);
  }

  void _cancelNicknameSubscription(StreamSubscription<String> subscription) {
    try {
      unawaited(
        subscription.cancel().catchError((Object error, StackTrace stackTrace) {
          developer.log(
            'Nickname watch cancellation failed.',
            name: 'AuthSessionRepository',
            error: error,
            stackTrace: stackTrace,
          );
        }),
      );
    } on Object catch (error, stackTrace) {
      developer.log(
        'Nickname watch cancellation failed.',
        name: 'AuthSessionRepository',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> setPasswordForCurrentMember(String password) =>
      _runAuthOperation(() => _setPasswordForCurrentMember(password));

  Future<void> _setPasswordForCurrentMember(String password) async {
    final currentEmail = _email;
    if (!isMember ||
        currentEmail == null ||
        !AuthInputValidator.isValidEmail(currentEmail)) {
      throw StateError('로그인한 회원만 비밀번호를 설정할 수 있습니다.');
    }
    if (!AuthInputValidator.isValidPassword(password)) {
      throw ArgumentError('비밀번호는 8자 이상이며 영문과 숫자를 포함해야 합니다.');
    }

    final gateway = _authGateway;
    if (gateway != null && _memberId != null) {
      _requireAvailableGateway(gateway);
      await gateway.updatePassword(password);
    } else {
      await _writeAccountPasswordHash(currentEmail, _hashPassword(password));
    }

    if (_requiresPasswordSetup) {
      _requiresPasswordSetup = false;
      notifyListeners();
    }
  }

  Future<PlanEntitlementRefreshResult> refreshServerPlan() async {
    if (!isMember) {
      throw StateError('로그인한 회원만 플랜 정보를 새로고침할 수 있습니다.');
    }

    final gateway = _authGateway;
    if (gateway == null) {
      return PlanEntitlementRefreshResult(
        previousPlan: _plan,
        currentPlan: _plan,
        source: PlanEntitlementSource.localDevelopment,
      );
    }
    _requireAvailableGateway(gateway);

    final uid = _memberId?.trim();
    if (uid == null || uid.isEmpty) {
      throw StateError('플랜 정보를 조회할 Firebase 계정을 확인할 수 없습니다.');
    }

    final generation = _sessionGeneration;
    final previousPlan = plan;
    final resolution = await _resolveServerAccountState(
      gateway: gateway,
      uid: uid,
      localState: await _readFirebaseAccountState(uid),
    );
    if (generation != _sessionGeneration ||
        !identical(_authGateway, gateway) ||
        !_hasActiveSession ||
        _memberId?.trim() != uid) {
      return PlanEntitlementRefreshResult(
        previousPlan: previousPlan,
        currentPlan: plan,
        source: _planEntitlementSource,
      );
    }

    final state = resolution.accountState;
    _applySession(
      hasActiveSession: true,
      persistsAcrossRestarts: _persistsAcrossRestarts,
      plan: state.plan,
      migrationStatus: state.migrationStatus,
      memberId: uid,
      email: _email,
      nickname: _nickname,
      requiresPasswordSetup: _requiresPasswordSetup,
      notify: false,
    );
    _applyResolvedPlanEntitlement(resolution);
    notifyListeners();

    return PlanEntitlementRefreshResult(
      previousPlan: previousPlan,
      currentPlan: state.plan,
      source: _planEntitlementSource,
      errorMessage: _lastPlanEntitlementFailure?.message,
    );
  }

  Future<void> changeMemberPlan(
    UserPlan nextPlan, {
    PlanMigrationStatus migrationStatus = PlanMigrationStatus.none,
    int? expectedSessionGeneration,
  }) async {
    final generation = expectedSessionGeneration ?? _sessionGeneration;
    if (generation != _sessionGeneration) {
      return;
    }
    if (!isMember) {
      throw StateError('로그인한 회원만 플랜을 변경할 수 있습니다.');
    }
    if (nextPlan == UserPlan.guest) {
      throw ArgumentError.value(nextPlan, 'nextPlan', '회원 플랜만 선택할 수 있습니다.');
    }
    if (_authGateway != null && nextPlan != _plan) {
      throw StateError('Firebase 회원의 플랜은 서버에서 관리됩니다.');
    }
    if (_plan == nextPlan && _migrationStatus == migrationStatus) {
      return;
    }

    final uid = _authGateway == null ? null : _memberId;
    final accountKey = uid ?? DataOwnerKey.normalizeEmail(_email!);
    final storageKey = uid == null
        ? _accountPolicyStatesKey
        : _firebasePolicyStatesKey;
    final prefs = await SharedPreferences.getInstance();
    if (generation != _sessionGeneration || !isMember) {
      return;
    }
    final states = _decodeObjectMap(prefs.getString(storageKey));
    states[accountKey] = <String, dynamic>{
      'plan': nextPlan.storageValue,
      'migrationStatus': migrationStatus.storageValue,
    };
    _requirePreferenceSuccess(
      await prefs.setString(storageKey, jsonEncode(states)),
      'save account policy',
    );

    if (generation != _sessionGeneration || !isMember) {
      return;
    }
    // Per-account policy above is authoritative on restoration. Updating a
    // plan must not rewrite global identity preferences after an account switch.
    _plan = nextPlan;
    _migrationStatus = migrationStatus;
    notifyListeners();
  }

  Future<void> logout() => _runAuthOperation(_logout);

  Future<void> _logout() async {
    if (isMember && _requiresPasswordSetup) {
      throw StateError('로그아웃하기 전에 계정 비밀번호를 설정해야 합니다.');
    }

    AuthFailure? signOutFailure;
    final gateway = _authGateway;
    if (gateway != null) {
      if (gateway.availability == AuthGatewayAvailability.available) {
        try {
          await gateway.signOut();
        } on AuthFailure catch (failure) {
          signOutFailure = failure;
        }
      } else {
        signOutFailure =
            gateway.availabilityFailure ??
            const AuthFailure(
              code: AuthFailureCode.serviceUnavailable,
              message: 'Firebase 로그아웃을 완료할 수 없습니다.',
            );
      }
    }

    final prefs = await SharedPreferences.getInstance();
    await _clearPersistedSession(prefs);
    if (signOutFailure == null) {
      await _removePreference(
        prefs,
        _signOutOnRestartKey,
        'clear restart sign-out',
      );
    } else {
      _requirePreferenceSuccess(
        await prefs.setBool(_signOutOnRestartKey, true),
        'schedule failed sign-out retry',
      );
    }
    _applySignedOut();

    if (signOutFailure != null) {
      _lastAuthFailure = signOutFailure;
      throw signOutFailure;
    }
  }

  Future<void> deleteCurrentAccount({
    required String password,
    required Future<void> Function(
      String ownerKey,
      String email,
      String? firebaseUid,
    )
    prepareLocalDataDeletion,
    required Future<void> Function(
      String ownerKey,
      String email,
      String? firebaseUid,
    )
    purgeLocalData,
  }) => _runAuthOperation(() async {
    final currentEmail = _email;
    if (!isMember ||
        currentEmail == null ||
        !AuthInputValidator.isValidEmail(currentEmail)) {
      throw const AuthFailure(
        code: AuthFailureCode.noCurrentUser,
        message: '탈퇴할 로그인 계정을 확인할 수 없습니다.',
      );
    }
    if (password.isEmpty) {
      throw const AuthFailure(
        code: AuthFailureCode.invalidCredentials,
        message: '계정 비밀번호를 입력해 주세요.',
      );
    }
    if (_isDeletingAccount) {
      throw const AuthFailure(
        code: AuthFailureCode.serviceUnavailable,
        message: '회원 탈퇴가 이미 진행 중입니다.',
      );
    }
    if (isAccountDeletedRemotely) {
      throw const AuthFailure(
        code: AuthFailureCode.noCurrentUser,
        message: '다른 기기에서 탈퇴 처리된 계정입니다. 로그아웃해 주세요.',
      );
    }

    final ownerKey = dataOwnerKey;
    final currentUid = _memberId?.trim();
    final currentNickname = _nickname?.trim() ?? '';
    final gateway = _authGateway;
    final hasFirebaseIdentity =
        gateway != null && currentUid != null && currentUid.isNotEmpty;
    var accountIdentityRemoved = false;

    _isDeletingAccount = true;
    _stopNicknameWatch();
    notifyListeners();
    try {
      if (!hasFirebaseIdentity) {
        final savedPasswordHash = await _readAccountPasswordHash(currentEmail);
        if (savedPasswordHash == null ||
            savedPasswordHash != _hashPassword(password)) {
          throw const AuthFailure(
            code: AuthFailureCode.invalidCredentials,
            message: '비밀번호가 올바르지 않습니다.',
          );
        }
      } else {
        final firebaseGateway = gateway;
        _requireAvailableGateway(firebaseGateway);
        await firebaseGateway.reauthenticateWithPassword(password);
        if (isAccountDeletedRemotely) {
          throw const AuthFailure(
            code: AuthFailureCode.noCurrentUser,
            message: '다른 기기에서 탈퇴 처리된 계정입니다. 로그아웃해 주세요.',
          );
        }
        _hasPendingAccountDeletion = true;
        _accountDeletionInitiatedLocally = true;
        await _setAccountDeletionOrigin(
          currentUid,
          _LocalAccountDeletionOrigin.initiatedHere,
        );
        await firebaseGateway.deleteAccountData(uid: currentUid);
        notifyListeners();
      }

      await prepareLocalDataDeletion(ownerKey, currentEmail, currentUid);
      await clearDeletedAccountLocalState(
        email: currentEmail,
        firebaseUid: currentUid,
      );
      if (!hasFirebaseIdentity) {
        accountIdentityRemoved = true;
      }

      await purgeLocalData(ownerKey, currentEmail, currentUid);

      if (hasFirebaseIdentity) {
        final firebaseGateway = gateway;
        await firebaseGateway.releaseNickname(
          uid: currentUid,
          nickname: currentNickname,
        );
        await firebaseGateway.deleteCurrentUser(expectedUid: currentUid);
        accountIdentityRemoved = true;
        await _setAccountDeletionOriginBestEffort(
          currentUid,
          _LocalAccountDeletionOrigin.none,
        );
      } else if (gateway != null) {
        await gateway.signOut();
      }

      _isDeletingAccount = false;
      _lastAuthFailure = null;
      _applySignedOut();
    } on Object {
      if (accountIdentityRemoved) {
        _isDeletingAccount = false;
        _lastAuthFailure = null;
        _applySignedOut();
      } else if (hasFirebaseIdentity) {
        try {
          _hasPendingAccountDeletion = await gateway.hasPendingAccountDeletion(
            currentUid,
          );
          if (_hasPendingAccountDeletion && !_accountDeletionInitiatedLocally) {
            await _setAccountDeletionOriginBestEffort(
              currentUid,
              _LocalAccountDeletionOrigin.observedRemotely,
            );
            await _runRemoteAccountDeletionCleanup(
              ownerKey: ownerKey,
              email: currentEmail,
              firebaseUid: currentUid,
            );
          } else if (!_hasPendingAccountDeletion) {
            _accountDeletionInitiatedLocally = false;
            await _setAccountDeletionOriginBestEffort(
              currentUid,
              _LocalAccountDeletionOrigin.none,
            );
          }
        } on Object {
          // Keep the last known state when the deletion marker cannot be read.
        }
      }
      if (!accountIdentityRemoved) {
        _isDeletingAccount = false;
        if (gateway != null && currentUid != null && canEditProfile) {
          _startNicknameWatch(gateway, currentUid);
        }
        notifyListeners();
      }
      rethrow;
    }
  });

  Future<void> clearDeletedAccountLocalState({
    required String email,
    required String? firebaseUid,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await _removeDeletedAccountPreferences(
      prefs,
      email: email,
      firebaseUid: firebaseUid,
    );

    final persistedUid = prefs.getString(_memberIdKey)?.trim();
    final persistedEmail = prefs.getString(_emailKey);
    final normalizedEmail = DataOwnerKey.normalizeEmail(email);
    final matchesPersistedSession = firebaseUid != null
        ? persistedUid == firebaseUid ||
              ((persistedUid == null || persistedUid.isEmpty) &&
                  persistedEmail != null &&
                  DataOwnerKey.normalizeEmail(persistedEmail) ==
                      normalizedEmail)
        : (persistedUid == null || persistedUid.isEmpty) &&
              persistedEmail != null &&
              DataOwnerKey.normalizeEmail(persistedEmail) == normalizedEmail;
    if (!matchesPersistedSession) {
      return;
    }

    await _clearPersistedSession(prefs);
    await _removePreference(
      prefs,
      _signOutOnRestartKey,
      'clear deleted account restart state',
    );
  }

  Future<void> _removeDeletedAccountPreferences(
    SharedPreferences prefs, {
    required String email,
    required String? firebaseUid,
  }) async {
    final normalizedEmail = DataOwnerKey.normalizeEmail(email);
    for (final key in <String>[
      _accountPlansKey,
      _accountMigrationStatusesKey,
      _accountPolicyStatesKey,
      _accountNicknamesKey,
      _accountPasswordHashesKey,
    ]) {
      await _removeMapEntry(prefs, key: key, entryKey: normalizedEmail);
    }

    if (firebaseUid != null && firebaseUid.isNotEmpty) {
      for (final key in <String>[
        _firebasePolicyStatesKey,
        _serverEntitlementStatesKey,
        _firebaseNicknamesKey,
      ]) {
        await _removeMapEntry(prefs, key: key, entryKey: firebaseUid);
      }
    }
  }

  Future<void> _removeMapEntry(
    SharedPreferences prefs, {
    required String key,
    required String entryKey,
  }) async {
    final raw = prefs.getString(key);
    if (raw == null) {
      return;
    }
    final values = _decodeObjectMap(raw);
    if (!values.containsKey(entryKey)) {
      return;
    }
    values.remove(entryKey);
    if (values.isEmpty) {
      await _removePreference(prefs, key, 'remove deleted account cache');
      return;
    }
    _requirePreferenceSuccess(
      await prefs.setString(key, jsonEncode(values)),
      'remove deleted account cache',
    );
  }

  Future<String?> getIdToken({bool forceRefresh = false}) async {
    final gateway = _authGateway;
    if (gateway == null || !isMember || _memberId == null) {
      return null;
    }
    _requireAvailableGateway(gateway);
    return gateway.getIdToken(forceRefresh: forceRefresh);
  }

  Future<void> _saveSession({
    required UserPlan plan,
    required PlanMigrationStatus migrationStatus,
    required String? memberId,
    required String? email,
    required String? nickname,
    required bool persistSession,
    required bool requiresPasswordSetup,
    bool notify = true,
  }) async {
    final prefs = await SharedPreferences.getInstance();

    if (persistSession) {
      _requirePreferenceSuccess(
        await prefs.setString(_planKey, plan.storageValue),
        'save session plan',
      );
      await _writeOptionalString(prefs, _memberIdKey, memberId, 'member ID');
      await _writeOptionalString(prefs, _emailKey, email, 'session email');
      await _writeOptionalString(
        prefs,
        _nicknameKey,
        nickname,
        'session nickname',
      );
      _requirePreferenceSuccess(
        await prefs.setBool(_hasActiveSessionKey, true),
        'activate session',
      );
    } else {
      await _clearPersistedSession(prefs);
    }

    _applySession(
      hasActiveSession: true,
      persistsAcrossRestarts: persistSession,
      plan: plan,
      migrationStatus: migrationStatus,
      memberId: memberId,
      email: email,
      nickname: nickname,
      requiresPasswordSetup: requiresPasswordSetup,
      notify: notify,
    );
  }

  Future<void> _writeOptionalString(
    SharedPreferences prefs,
    String key,
    String? value,
    String label,
  ) async {
    final normalized = value?.trim();
    if (normalized == null || normalized.isEmpty) {
      await _removePreference(prefs, key, 'clear $label');
    } else {
      _requirePreferenceSuccess(
        await prefs.setString(key, normalized),
        'save $label',
      );
    }
  }

  Future<void> _clearPersistedSession(SharedPreferences prefs) async {
    for (final entry in <(String, String)>[
      (_hasActiveSessionKey, 'active session'),
      (_planKey, 'session plan'),
      (_memberIdKey, 'member ID'),
      (_emailKey, 'session email'),
      (_nicknameKey, 'session nickname'),
    ]) {
      await _removePreference(prefs, entry.$1, 'clear ${entry.$2}');
    }
  }

  Future<UserPlan?> _readAccountPlan(String email) async {
    final prefs = await SharedPreferences.getInstance();
    final policyState = _readPolicyStateFromPreferences(prefs, email);
    final policyPlan = policyState?['plan'] as String?;
    switch (policyPlan) {
      case 'free':
        return UserPlan.free;
      case 'paid':
        return UserPlan.paid;
    }

    final plans = _decodeStringMap(prefs.getString(_accountPlansKey));
    final value = plans[DataOwnerKey.normalizeEmail(email)];
    switch (value) {
      case 'free':
        return UserPlan.free;
      case 'paid':
        return UserPlan.paid;
      default:
        return null;
    }
  }

  Future<PlanMigrationStatus> _readAccountMigrationStatus(String email) async {
    final prefs = await SharedPreferences.getInstance();
    final policyState = _readPolicyStateFromPreferences(prefs, email);
    final policyMigrationStatus = policyState?['migrationStatus'] as String?;
    if (policyMigrationStatus != null) {
      return PlanMigrationStatus.fromStorageValue(policyMigrationStatus);
    }

    final statuses = _decodeStringMap(
      prefs.getString(_accountMigrationStatusesKey),
    );
    return PlanMigrationStatus.fromStorageValue(
      statuses[DataOwnerKey.normalizeEmail(email)],
    );
  }

  Future<void> _writeAccountState(
    String email, {
    required UserPlan plan,
    required PlanMigrationStatus migrationStatus,
  }) async {
    if (plan == UserPlan.guest) {
      return;
    }

    final prefs = await SharedPreferences.getInstance();
    final states = _decodeObjectMap(prefs.getString(_accountPolicyStatesKey));
    states[DataOwnerKey.normalizeEmail(email)] = <String, dynamic>{
      'plan': plan.storageValue,
      'migrationStatus': migrationStatus.storageValue,
    };
    _requirePreferenceSuccess(
      await prefs.setString(_accountPolicyStatesKey, jsonEncode(states)),
      'save account policy',
    );
  }

  Map<String, dynamic>? _readPolicyStateFromPreferences(
    SharedPreferences prefs,
    String email,
  ) {
    final states = _decodeObjectMap(prefs.getString(_accountPolicyStatesKey));
    final state = states[DataOwnerKey.normalizeEmail(email)];
    return state is Map ? Map<String, dynamic>.from(state) : null;
  }

  Future<_ResolvedServerAccountState> _resolveServerAccountState({
    required AuthGateway gateway,
    required String uid,
    required _FirebaseAccountState? localState,
  }) async {
    final now = DateTime.now().toUtc();
    var effectiveLocalState = localState;
    final previousEntitlement = await _readServerEntitlementState(uid);
    if (localState?.plan == UserPlan.paid &&
        previousEntitlement != null &&
        (previousEntitlement.entitlement?.effectivePlanAt(now) ??
                UserPlan.free) !=
            UserPlan.paid) {
      effectiveLocalState = const _FirebaseAccountState(
        plan: UserPlan.free,
        migrationStatus: PlanMigrationStatus.none,
      );
    }
    try {
      final snapshot = await gateway.getPlanEntitlement(uid);
      final entitlement = snapshot.entitlement;
      final plan = entitlement?.effectivePlanAt(now) ?? UserPlan.free;
      final state = _FirebaseAccountState(
        plan: plan,
        migrationStatus: _migrationStatusForServerPlan(
          plan,
          effectiveLocalState,
        ),
      );
      await _writeServerEntitlementState(
        uid,
        entitlement: entitlement,
        checkedAt: now,
      );
      await _writeFirebaseAccountState(
        uid,
        plan: state.plan,
        migrationStatus: state.migrationStatus,
      );
      return _ResolvedServerAccountState(
        accountState: state,
        source: snapshot.isFromCache
            ? PlanEntitlementSource.firestoreCache
            : PlanEntitlementSource.server,
        checkedAt: now,
        entitlement: entitlement,
      );
    } on AuthFailure catch (failure) {
      final canUseVerifiedCache =
          failure.code == AuthFailureCode.networkUnavailable ||
          failure.code == AuthFailureCode.serviceUnavailable;
      final cached = canUseVerifiedCache
          ? await _readServerEntitlementState(uid)
          : null;
      final entitlement = cached?.entitlement;
      final plan = cached == null
          ? UserPlan.free
          : entitlement?.effectivePlanAt(now) ?? UserPlan.free;
      final state = _FirebaseAccountState(
        plan: plan,
        migrationStatus: _migrationStatusForServerPlan(
          plan,
          effectiveLocalState,
        ),
      );
      await _writeFirebaseAccountState(
        uid,
        plan: state.plan,
        migrationStatus: state.migrationStatus,
      );
      return _ResolvedServerAccountState(
        accountState: state,
        source: cached == null
            ? PlanEntitlementSource.defaultFree
            : PlanEntitlementSource.deviceCache,
        checkedAt: cached?.checkedAt,
        entitlement: entitlement,
        failure: failure,
      );
    }
  }

  void _applyResolvedPlanEntitlement(_ResolvedServerAccountState resolution) {
    _setPlanEntitlementState(
      source: resolution.source,
      checkedAt: resolution.checkedAt,
      entitlement: resolution.entitlement,
      failure: resolution.failure,
    );
  }

  PlanMigrationStatus _migrationStatusForServerPlan(
    UserPlan plan,
    _FirebaseAccountState? localState,
  ) {
    if (plan != UserPlan.paid) {
      return PlanMigrationStatus.none;
    }
    if (localState?.plan == UserPlan.paid) {
      return localState!.migrationStatus;
    }
    return PlanMigrationStatus.localToCloudPending;
  }

  Future<_CachedServerEntitlementState?> _readServerEntitlementState(
    String uid,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    final states = _decodeObjectMap(
      prefs.getString(_serverEntitlementStatesKey),
    );
    final rawState = states[uid];
    if (rawState is! Map) {
      return null;
    }
    final state = Map<String, dynamic>.from(rawState);
    final rawCheckedAt = state['checkedAt'];
    final checkedAt = rawCheckedAt is String
        ? DateTime.tryParse(rawCheckedAt)
        : null;
    final hasDocument = state['hasDocument'];
    if (checkedAt == null || hasDocument is! bool) {
      return null;
    }
    if (!hasDocument) {
      return _CachedServerEntitlementState(
        entitlement: null,
        checkedAt: checkedAt,
      );
    }

    final rawPlan = state['plan'];
    final plan = UserPlan.fromStorageValue(rawPlan is String ? rawPlan : null);
    final rawStatus = state['status'];
    final status = PlanEntitlementStatus.fromWireValue(
      rawStatus is String ? rawStatus : null,
    );
    if (plan == UserPlan.guest || status == null) {
      return null;
    }
    final rawExpiresAt = state['expiresAt'];
    final expiresAt = rawExpiresAt is String
        ? DateTime.tryParse(rawExpiresAt)
        : null;
    if (rawExpiresAt != null && expiresAt == null) {
      return null;
    }
    final rawUpdatedAt = state['updatedAt'];
    final updatedAt = rawUpdatedAt is String
        ? DateTime.tryParse(rawUpdatedAt)
        : null;
    final rawSource = state['source'];
    return _CachedServerEntitlementState(
      entitlement: PlanEntitlement(
        plan: plan,
        status: status,
        expiresAt: expiresAt,
        updatedAt: updatedAt,
        source: rawSource is String ? rawSource : null,
      ),
      checkedAt: checkedAt,
    );
  }

  Future<void> _writeServerEntitlementState(
    String uid, {
    required PlanEntitlement? entitlement,
    required DateTime checkedAt,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final states = _decodeObjectMap(
      prefs.getString(_serverEntitlementStatesKey),
    );
    states[uid] = <String, dynamic>{
      'hasDocument': entitlement != null,
      'checkedAt': checkedAt.toUtc().toIso8601String(),
      if (entitlement != null) ...<String, dynamic>{
        'plan': entitlement.plan.storageValue,
        'status': entitlement.status.wireValue,
        if (entitlement.expiresAt != null)
          'expiresAt': entitlement.expiresAt!.toUtc().toIso8601String(),
        if (entitlement.updatedAt != null)
          'updatedAt': entitlement.updatedAt!.toUtc().toIso8601String(),
        if (entitlement.source != null) 'source': entitlement.source,
      },
    };
    _requirePreferenceSuccess(
      await prefs.setString(_serverEntitlementStatesKey, jsonEncode(states)),
      'cache server entitlement',
    );
  }

  void _setPlanEntitlementState({
    required PlanEntitlementSource source,
    required DateTime? checkedAt,
    required PlanEntitlement? entitlement,
    AuthFailure? failure,
  }) {
    _planEntitlementExpiryTimer?.cancel();
    _planEntitlementSource = source;
    _planEntitlementCheckedAt = checkedAt;
    _planEntitlementExpiresAt = entitlement?.expiresAt;
    _planEntitlementProvider = entitlement?.source;
    _lastPlanEntitlementFailure = failure;

    final expiresAt = entitlement?.expiresAt;
    if (expiresAt != null) {
      final remaining = expiresAt.difference(DateTime.now());
      if (remaining > Duration.zero) {
        _planEntitlementExpiryTimer = Timer(remaining, () {
          if (_planEntitlementExpiresAt == expiresAt && _hasActiveSession) {
            notifyListeners();
          }
        });
      }
    }
  }

  void _resetPlanEntitlementState() {
    _planEntitlementExpiryTimer?.cancel();
    _planEntitlementExpiryTimer = null;
    _planEntitlementSource = PlanEntitlementSource.localDevelopment;
    _planEntitlementCheckedAt = null;
    _planEntitlementExpiresAt = null;
    _planEntitlementProvider = null;
    _lastPlanEntitlementFailure = null;
  }

  Future<_FirebaseAccountState?> _readFirebaseAccountState(String uid) async {
    final prefs = await SharedPreferences.getInstance();
    final states = _decodeObjectMap(prefs.getString(_firebasePolicyStatesKey));
    final rawState = states[uid];
    if (rawState is! Map) {
      return null;
    }
    final state = Map<String, dynamic>.from(rawState);
    final plan = UserPlan.fromStorageValue(state['plan'] as String?);
    if (plan == UserPlan.guest) {
      return null;
    }
    return _FirebaseAccountState(
      plan: plan,
      migrationStatus: plan == UserPlan.paid
          ? PlanMigrationStatus.fromStorageValue(
              state['migrationStatus'] as String?,
            )
          : PlanMigrationStatus.none,
    );
  }

  Future<void> _writeFirebaseAccountState(
    String uid, {
    required UserPlan plan,
    required PlanMigrationStatus migrationStatus,
  }) async {
    if (plan == UserPlan.guest || uid.trim().isEmpty) {
      throw ArgumentError('Firebase 회원 정책에는 유효한 UID와 회원 플랜이 필요합니다.');
    }
    final prefs = await SharedPreferences.getInstance();
    final states = _decodeObjectMap(prefs.getString(_firebasePolicyStatesKey));
    states[uid] = <String, dynamic>{
      'plan': plan.storageValue,
      'migrationStatus': migrationStatus.storageValue,
    };
    _requirePreferenceSuccess(
      await prefs.setString(_firebasePolicyStatesKey, jsonEncode(states)),
      'save Firebase account policy',
    );
  }

  Future<String?> _readAccountNickname(String email) async {
    final prefs = await SharedPreferences.getInstance();
    final nicknames = _decodeStringMap(prefs.getString(_accountNicknamesKey));
    return nicknames[DataOwnerKey.normalizeEmail(email)];
  }

  Future<bool> _isLocalNicknameTaken(String nickname) async {
    final nicknameKey = NicknamePolicy.canonicalKey(nickname);
    final prefs = await SharedPreferences.getInstance();
    final nicknames = _decodeStringMap(prefs.getString(_accountNicknamesKey));
    return nicknames.values.any(
      (storedNickname) =>
          AuthInputValidator.isValidNickname(storedNickname) &&
          NicknamePolicy.canonicalKey(storedNickname) == nicknameKey,
    );
  }

  Future<void> _writeAccountNickname(String email, String? nickname) async {
    final normalizedNickname = nickname == null
        ? null
        : NicknamePolicy.displayValue(nickname);
    if (normalizedNickname == null || normalizedNickname.isEmpty) {
      return;
    }

    final prefs = await SharedPreferences.getInstance();
    final nicknames = _decodeStringMap(prefs.getString(_accountNicknamesKey));
    nicknames[DataOwnerKey.normalizeEmail(email)] = normalizedNickname;
    _requirePreferenceSuccess(
      await prefs.setString(_accountNicknamesKey, jsonEncode(nicknames)),
      'save account nickname',
    );
  }

  Future<String?> _readFirebaseNickname(String uid) async {
    final prefs = await SharedPreferences.getInstance();
    return _decodeStringMap(prefs.getString(_firebaseNicknamesKey))[uid];
  }

  Future<void> _writeFirebaseNickname(String uid, String nickname) {
    final pending = _firebaseNicknameWrites;
    final write = pending == null
        ? _persistFirebaseNickname(uid, nickname)
        : pending.then(
            (_) => _persistFirebaseNickname(uid, nickname),
            onError: (Object _) => _persistFirebaseNickname(uid, nickname),
          );
    late final Future<void> current;
    current = write.whenComplete(() {
      if (identical(_firebaseNicknameWrites, current)) {
        _firebaseNicknameWrites = null;
      }
    });
    _firebaseNicknameWrites = current;
    return current;
  }

  Future<void> _persistFirebaseNickname(String uid, String nickname) async {
    final normalizedNickname = NicknamePolicy.displayValue(nickname);
    if (normalizedNickname.isEmpty) {
      return;
    }
    final prefs = await SharedPreferences.getInstance();
    final nicknames = _decodeStringMap(prefs.getString(_firebaseNicknamesKey));
    nicknames[uid] = normalizedNickname;
    _requirePreferenceSuccess(
      await prefs.setString(_firebaseNicknamesKey, jsonEncode(nicknames)),
      'save Firebase account nickname',
    );
  }

  Future<_LocalAccountDeletionOrigin> _readAccountDeletionOrigin(
    String uid,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    final origins = _decodeStringMap(
      prefs.getString(_accountDeletionOriginsKey),
    );
    return switch (origins[uid]) {
      'initiatedHere' => _LocalAccountDeletionOrigin.initiatedHere,
      'observedRemotely' => _LocalAccountDeletionOrigin.observedRemotely,
      _ => _LocalAccountDeletionOrigin.none,
    };
  }

  Future<void> _setAccountDeletionOrigin(
    String uid,
    _LocalAccountDeletionOrigin origin,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    final origins = _decodeStringMap(
      prefs.getString(_accountDeletionOriginsKey),
    );
    if (origin == _LocalAccountDeletionOrigin.none) {
      if (origins.remove(uid) == null) {
        return;
      }
    } else if (origins[uid] == origin.name) {
      return;
    } else {
      origins[uid] = origin.name;
    }
    if (origins.isEmpty) {
      await _removePreference(
        prefs,
        _accountDeletionOriginsKey,
        'clear account-deletion origin',
      );
      return;
    }
    _requirePreferenceSuccess(
      await prefs.setString(_accountDeletionOriginsKey, jsonEncode(origins)),
      'save account-deletion origin',
    );
  }

  Future<void> _setAccountDeletionOriginBestEffort(
    String uid,
    _LocalAccountDeletionOrigin origin,
  ) async {
    try {
      await _setAccountDeletionOrigin(uid, origin);
    } on Object catch (error, stackTrace) {
      developer.log(
        'Failed to update the local account-deletion origin marker.',
        name: 'AuthSessionRepository',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<String?> _readAccountPasswordHash(String email) async {
    final prefs = await SharedPreferences.getInstance();
    final hashes = _decodeStringMap(prefs.getString(_accountPasswordHashesKey));
    return hashes[DataOwnerKey.normalizeEmail(email)];
  }

  Future<void> _writeAccountPasswordHash(
    String email,
    String passwordHash,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    final hashes = _decodeStringMap(prefs.getString(_accountPasswordHashesKey));
    hashes[DataOwnerKey.normalizeEmail(email)] = passwordHash;
    _requirePreferenceSuccess(
      await prefs.setString(_accountPasswordHashesKey, jsonEncode(hashes)),
      'save account password',
    );
  }

  Future<void> _removeAccountPasswordHash(String email) async {
    final prefs = await SharedPreferences.getInstance();
    final rawHashes = prefs.getString(_accountPasswordHashesKey);
    if (rawHashes == null) {
      return;
    }
    final hashes = _decodeStringMap(rawHashes);
    if (hashes.remove(DataOwnerKey.normalizeEmail(email)) == null) {
      return;
    }
    _requirePreferenceSuccess(
      await prefs.setString(_accountPasswordHashesKey, jsonEncode(hashes)),
      'remove migrated local password',
    );
  }

  void _requireAvailableGateway(AuthGateway gateway) {
    final failure = gateway.availabilityFailure;
    if (gateway.availability == AuthGatewayAvailability.unavailable) {
      throw failure ??
          const AuthFailure(
            code: AuthFailureCode.serviceUnavailable,
            message: 'Firebase 인증을 사용할 수 없습니다.',
          );
    }
  }

  void _requireCurrentFirebaseUser(AuthGateway gateway, AuthUser user) {
    if (!identical(_authGateway, gateway) ||
        gateway.currentUser?.uid != user.uid) {
      throw const AuthFailure(
        code: AuthFailureCode.sessionExpired,
        message: '인증 처리 중 로그인 계정이 변경되었습니다.',
      );
    }
  }

  // Firebase's native auth calls cannot be cancelled. Keep the whole transition
  // exclusive through preference writes and failure cleanup, rather than allowing
  // a later login to be undone by an earlier operation's completion.
  Future<T> _runAuthOperation<T>(Future<T> Function() action) async {
    _requireNoAuthOperation();
    final operation = Object();
    _activeAuthOperation = operation;
    notifyListeners();
    try {
      // Finish any old watch cache write before changing the active identity.
      if (_pendingNicknamePersists != 0) await _nicknamePersistence;
      return await action();
    } finally {
      if (identical(_activeAuthOperation, operation)) {
        _activeAuthOperation = null;
        notifyListeners();
      }
    }
  }

  void _requireNoAuthOperation() {
    if (isAuthOperationInProgress) {
      throw const AuthFailure(
        code: AuthFailureCode.operationInProgress,
        message: '다른 인증 요청이 진행 중입니다.',
      );
    }
  }

  Future<void> _bestEffortSignOut(
    AuthGateway gateway, {
    required String expectedUid,
  }) async {
    if (gateway.currentUser?.uid != expectedUid) return;
    try {
      await gateway.signOut();
    } on Object {
      // The original operation error is more useful to the caller.
    }
  }

  Future<void> _rollbackNewFirebaseRegistration(
    AuthGateway gateway, {
    required AuthUser user,
    required String nickname,
    required AuthFailure failure,
  }) async {
    if (gateway.currentUser?.uid != user.uid) return;
    var canDeleteAccount = failure.code == AuthFailureCode.nicknameAlreadyInUse;
    if (!canDeleteAccount) {
      try {
        await gateway.releaseNickname(uid: user.uid, nickname: nickname);
        canDeleteAccount = true;
      } on Object {
        // Keep the account recoverable when the nickname store is unavailable.
      }
    }

    if (canDeleteAccount) {
      try {
        await gateway.deleteCurrentUser(expectedUid: user.uid);
      } on Object {
        // The original registration failure is more useful to the caller.
      }
    }
    await _bestEffortSignOut(gateway, expectedUid: user.uid);
  }

  Future<void> _scheduleRestartSignOut() async {
    final prefs = await SharedPreferences.getInstance();
    _requirePreferenceSuccess(
      await prefs.setBool(_signOutOnRestartKey, true),
      'schedule restart sign-out',
    );
  }

  AuthFailure _asAuthFailure(Object error, StackTrace stackTrace) {
    if (error is AuthFailure) {
      return error;
    }
    if (error is LocalIdentityMigrationConflict) {
      return AuthFailure(
        code: AuthFailureCode.accountConflict,
        message: '기존 로컬 기록을 이 Firebase 계정으로 안전하게 이전할 수 없습니다.',
        cause: error,
        causeStackTrace: stackTrace,
      );
    }
    return AuthFailure(
      code: AuthFailureCode.unknown,
      message: '회원 인증 정보를 적용하지 못했습니다.',
      cause: error,
      causeStackTrace: stackTrace,
    );
  }

  Future<void> _removePreference(
    SharedPreferences prefs,
    String key,
    String operation,
  ) async {
    _requirePreferenceSuccess(await prefs.remove(key), operation);
  }

  void _requirePreferenceSuccess(bool success, String operation) {
    if (!success) {
      throw StateError('SharedPreferences failed to $operation.');
    }
  }

  Map<String, String> _decodeStringMap(String? value) {
    if (value == null || value.isEmpty) {
      return <String, String>{};
    }
    try {
      final decoded = jsonDecode(value);
      if (decoded is! Map<String, dynamic>) {
        return <String, String>{};
      }
      return decoded.map((key, item) => MapEntry(key, item.toString()));
    } on FormatException {
      return <String, String>{};
    }
  }

  Map<String, dynamic> _decodeObjectMap(String? value) {
    if (value == null || value.isEmpty) {
      return <String, dynamic>{};
    }
    try {
      final decoded = jsonDecode(value);
      return decoded is Map
          ? Map<String, dynamic>.from(decoded)
          : <String, dynamic>{};
    } on FormatException {
      return <String, dynamic>{};
    } on TypeError {
      return <String, dynamic>{};
    }
  }

  String _hashPassword(String password) {
    return sha256.convert(utf8.encode(password)).toString();
  }

  void _applySignedOut({bool notify = true}) {
    _stopAccountDeletionWatch();
    _stopNicknameWatch();
    _isDeletingAccount = false;
    _hasPendingAccountDeletion = false;
    _accountDeletionInitiatedLocally = false;
    _resetPlanEntitlementState();
    _applySession(
      hasActiveSession: false,
      persistsAcrossRestarts: false,
      plan: UserPlan.guest,
      migrationStatus: PlanMigrationStatus.none,
      memberId: null,
      email: null,
      nickname: null,
      requiresPasswordSetup: false,
      notify: notify,
    );
  }

  void _startAccountDeletionWatch(AuthGateway gateway, String uid) {
    _stopAccountDeletionWatch();
    final generation = _accountDeletionWatchGeneration;
    _accountDeletionSubscription = gateway
        .watchPendingAccountDeletion(uid)
        .listen(
          (isPending) {
            if (!isPending ||
                generation != _accountDeletionWatchGeneration ||
                _authGateway != gateway ||
                _memberId != uid ||
                !isMember ||
                _hasPendingAccountDeletion) {
              return;
            }
            final ownerKey = dataOwnerKey;
            final currentEmail = _email;
            final observedRemotely = !_accountDeletionInitiatedLocally;
            _hasPendingAccountDeletion = true;
            _stopNicknameWatch();
            _resetPlanEntitlementState();
            notifyListeners();
            if (observedRemotely) {
              unawaited(
                _persistRemoteAccountDeletionAndCleanup(
                  uid: uid,
                  ownerKey: ownerKey,
                  email: currentEmail,
                ),
              );
            }
          },
          onError: (Object error, StackTrace stackTrace) {
            if (generation != _accountDeletionWatchGeneration ||
                _authGateway != gateway ||
                _memberId != uid) {
              return;
            }
            _lastAuthFailure = _asAuthFailure(error, stackTrace);
            notifyListeners();
          },
        );
  }

  void _stopAccountDeletionWatch() {
    _accountDeletionWatchGeneration += 1;
    final subscription = _accountDeletionSubscription;
    _accountDeletionSubscription = null;
    if (subscription != null) {
      unawaited(subscription.cancel());
    }
  }

  Future<void> _persistRemoteAccountDeletionAndCleanup({
    required String uid,
    required String ownerKey,
    required String? email,
  }) async {
    await _setAccountDeletionOriginBestEffort(
      uid,
      _LocalAccountDeletionOrigin.observedRemotely,
    );
    if (email == null || !AuthInputValidator.isValidEmail(email)) {
      return;
    }
    await _runRemoteAccountDeletionCleanup(
      ownerKey: ownerKey,
      email: email,
      firebaseUid: uid,
    );
  }

  Future<void> _runRemoteAccountDeletionCleanup({
    required String ownerKey,
    required String email,
    required String firebaseUid,
  }) async {
    final cleanup = _remoteAccountDeletionCleanup;
    if (cleanup == null) {
      return;
    }
    try {
      await cleanup(ownerKey: ownerKey, email: email, firebaseUid: firebaseUid);
    } on Object catch (error, stackTrace) {
      // Local cleanup persists its own retry marker. A failed attempt must
      // not restore a deleted session or prevent application startup.
      developer.log(
        'Deferred remote account-deletion cleanup until the next launch.',
        name: 'AuthSessionRepository',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  void _applySession({
    required bool hasActiveSession,
    required bool persistsAcrossRestarts,
    required UserPlan plan,
    required PlanMigrationStatus migrationStatus,
    required String? memberId,
    required String? email,
    required String? nickname,
    required bool requiresPasswordSetup,
    bool notify = true,
  }) {
    if (_hasActiveSession != hasActiveSession ||
        (_plan == UserPlan.guest) != (plan == UserPlan.guest) ||
        _memberId != memberId ||
        _email != email) {
      _sessionGeneration += 1;
      _nicknameRevision++;
      _nicknameCacheDirty = false;
      _stopNicknameWatch();
    }
    final changed =
        _hasActiveSession != hasActiveSession ||
        _persistsAcrossRestarts != persistsAcrossRestarts ||
        _plan != plan ||
        _migrationStatus != migrationStatus ||
        _memberId != memberId ||
        _email != email ||
        _nickname != nickname ||
        _requiresPasswordSetup != requiresPasswordSetup;

    _hasActiveSession = hasActiveSession;
    _persistsAcrossRestarts = persistsAcrossRestarts;
    _plan = plan;
    _migrationStatus = migrationStatus;
    _memberId = memberId;
    _email = email;
    _nickname = nickname;
    _requiresPasswordSetup = requiresPasswordSetup;

    if (changed && notify) {
      notifyListeners();
    }
  }

  @visibleForTesting
  Future<void> setSessionForTesting({
    required UserPlan plan,
    String? email,
    String? nickname,
    String? password,
    bool rememberSession = true,
    PlanMigrationStatus migrationStatus = PlanMigrationStatus.none,
  }) async {
    if (plan != UserPlan.guest && email != null && email.trim().isNotEmpty) {
      await _writeAccountPasswordHash(
        email,
        _hashPassword(password ?? 'Password1'),
      );
      await _writeAccountNickname(email, nickname);
      await _writeAccountState(
        email,
        plan: plan,
        migrationStatus: migrationStatus,
      );
    }

    await _saveSession(
      plan: plan,
      migrationStatus: migrationStatus,
      memberId: null,
      email: email,
      nickname: nickname,
      persistSession: rememberSession,
      requiresPasswordSetup: false,
    );
  }

  @visibleForTesting
  void clearMemoryOnlyForTesting() {
    _lastAuthFailure = null;
    _applySignedOut();
  }

  @visibleForTesting
  void setAccountDeletionStateForTesting({
    required bool isPending,
    required bool initiatedLocally,
  }) {
    _hasPendingAccountDeletion = isPending;
    _accountDeletionInitiatedLocally = isPending && initiatedLocally;
    if (isPending) {
      _stopNicknameWatch();
    }
    notifyListeners();
  }

  @visibleForTesting
  void resetAuthGatewayForTesting() {
    _remoteAccountDeletionCleanup = null;
    _authGateway = null;
    _lastAuthFailure = null;
    _applySignedOut();
  }
}

class _FirebaseAccountState {
  final UserPlan plan;
  final PlanMigrationStatus migrationStatus;

  const _FirebaseAccountState({
    required this.plan,
    required this.migrationStatus,
  });
}

class _CachedServerEntitlementState {
  final PlanEntitlement? entitlement;
  final DateTime checkedAt;

  const _CachedServerEntitlementState({
    required this.entitlement,
    required this.checkedAt,
  });
}

class _ResolvedServerAccountState {
  final _FirebaseAccountState accountState;
  final PlanEntitlementSource source;
  final DateTime? checkedAt;
  final PlanEntitlement? entitlement;
  final AuthFailure? failure;

  const _ResolvedServerAccountState({
    required this.accountState,
    required this.source,
    required this.checkedAt,
    required this.entitlement,
    this.failure,
  });
}
