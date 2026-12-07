import '../models/plan_entitlement.dart';
import 'signup_policy_versions.dart';

enum AuthGatewayAvailability { available, unavailable }

enum AuthFailureCode {
  initializationFailed,
  configuration,
  invalidEmail,
  invalidCredentials,
  userNotFound,
  emailAlreadyInUse,
  weakPassword,
  userDisabled,
  tooManyRequests,
  networkUnavailable,
  operationNotAllowed,
  operationInProgress,
  requiresRecentLogin,
  noCurrentUser,
  sessionExpired,
  accountConflict,
  invalidProfile,
  nicknameAlreadyInUse,
  nicknameRequired,
  serviceUnavailable,
  unknown,
}

class AuthFailure implements Exception {
  final AuthFailureCode code;
  final String message;
  final String? providerCode;
  final Object? cause;
  final StackTrace? causeStackTrace;

  const AuthFailure({
    required this.code,
    required this.message,
    this.providerCode,
    this.cause,
    this.causeStackTrace,
  });

  @override
  String toString() => 'AuthFailure(${code.name}): $message';
}

final class ConfirmedAccountDeletion extends AuthFailure {
  const ConfirmedAccountDeletion()
    : super(
        code: AuthFailureCode.userNotFound,
        message: '탈퇴한 계정입니다.',
        providerCode: 'user-not-found',
      );
}

class AuthUser {
  final String uid;
  final String? email;
  final String? displayName;
  final String? photoUrl;
  final bool isEmailVerified;
  final bool isAnonymous;

  const AuthUser({
    required this.uid,
    required this.email,
    required this.displayName,
    required this.photoUrl,
    required this.isEmailVerified,
    required this.isAnonymous,
  });

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        other is AuthUser &&
            uid == other.uid &&
            email == other.email &&
            displayName == other.displayName &&
            photoUrl == other.photoUrl &&
            isEmailVerified == other.isEmailVerified &&
            isAnonymous == other.isAnonymous;
  }

  @override
  int get hashCode => Object.hash(
    uid,
    email,
    displayName,
    photoUrl,
    isEmailVerified,
    isAnonymous,
  );
}

abstract interface class AuthGateway {
  AuthGatewayAvailability get availability;

  AuthFailure? get availabilityFailure;

  AuthUser? get currentUser;

  Stream<AuthUser?> get authStateChanges;

  Future<AuthUser?> restoreUser();

  Future<AuthUser> signInWithEmailAndPassword({
    required String email,
    required String password,
  });

  /// Requests a reset email without signing in or changing the current user.
  /// Success does not confirm that an account exists or an email was delivered.
  Future<void> sendPasswordResetEmail({required String email});

  Future<AuthUser> registerWithEmailAndPassword({
    required String email,
    required String password,
  });

  Future<AuthUser> updateDisplayName(String? displayName);

  Future<AuthUser> updatePassword(String password);

  Future<void> reauthenticateWithPassword(String password);

  Future<String?> getRegisteredNickname(String uid);

  Future<PlanEntitlementSnapshot> getPlanEntitlement(String uid);

  Future<bool> hasPendingAccountDeletion(String uid);

  Stream<bool> watchPendingAccountDeletion(String uid);

  Future<String> claimNickname({
    required String uid,
    required String nickname,
    SignupPolicyVersions? signupPolicyVersions,
  });

  Future<void> releaseNickname({required String uid, required String nickname});

  Future<void> deleteAccountData({required String uid});

  /// Deletes only the current user whose UID matches the captured operation.
  Future<void> deleteCurrentUser({required String expectedUid});

  Future<void> signOut();

  Future<String> getIdToken({bool forceRefresh = false});
}

/// A server-backed profile change commits the new claim, profile and old claim
/// release together. The expected name protects edits started on another device.
abstract interface class NicknameProfileGateway {
  Future<String> changeNickname({
    required String uid,
    required String nickname,
    required String expectedNickname,
  });

  /// Confirmed server values only; offline caches must not undo a newer name.
  Stream<String> watchNickname(String uid);
}

/// Used when Firebase was explicitly enabled but could not be initialized.
/// This prevents a silent fallback to the legacy local password store.
class UnavailableAuthGateway implements AuthGateway {
  final AuthFailure failure;

  const UnavailableAuthGateway(this.failure);

  @override
  AuthGatewayAvailability get availability =>
      AuthGatewayAvailability.unavailable;

  @override
  AuthFailure get availabilityFailure => failure;

  @override
  AuthUser? get currentUser => null;

  @override
  Stream<AuthUser?> get authStateChanges => Stream<AuthUser?>.error(failure);

  @override
  Future<AuthUser?> restoreUser() => Future<AuthUser?>.error(failure);

  @override
  Future<String> getIdToken({bool forceRefresh = false}) =>
      Future<String>.error(failure);

  @override
  Future<AuthUser> registerWithEmailAndPassword({
    required String email,
    required String password,
  }) => Future<AuthUser>.error(failure);

  @override
  Future<AuthUser> signInWithEmailAndPassword({
    required String email,
    required String password,
  }) => Future<AuthUser>.error(failure);

  @override
  Future<void> sendPasswordResetEmail({required String email}) =>
      Future<void>.error(failure);

  @override
  Future<void> signOut() => Future<void>.error(failure);

  @override
  Future<AuthUser> updateDisplayName(String? displayName) =>
      Future<AuthUser>.error(failure);

  @override
  Future<AuthUser> updatePassword(String password) =>
      Future<AuthUser>.error(failure);

  @override
  Future<void> reauthenticateWithPassword(String password) =>
      Future<void>.error(failure);

  @override
  Future<String?> getRegisteredNickname(String uid) =>
      Future<String?>.error(failure);

  @override
  Future<PlanEntitlementSnapshot> getPlanEntitlement(String uid) =>
      Future<PlanEntitlementSnapshot>.error(failure);

  @override
  Future<bool> hasPendingAccountDeletion(String uid) =>
      Future<bool>.error(failure);

  @override
  Stream<bool> watchPendingAccountDeletion(String uid) =>
      Stream<bool>.error(failure);

  @override
  Future<String> claimNickname({
    required String uid,
    required String nickname,
    SignupPolicyVersions? signupPolicyVersions,
  }) => Future<String>.error(failure);

  @override
  Future<void> releaseNickname({
    required String uid,
    required String nickname,
  }) => Future<void>.error(failure);

  @override
  Future<void> deleteAccountData({required String uid}) =>
      Future<void>.error(failure);

  @override
  Future<void> deleteCurrentUser({required String expectedUid}) =>
      Future<void>.error(failure);
}
