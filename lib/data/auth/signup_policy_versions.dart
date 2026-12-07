import 'dart:convert';

import 'package:crypto/crypto.dart';

/// Identifies the two bundled documents confirmed during registration.
final class SignupPolicyVersions {
  SignupPolicyVersions.fromDocuments({
    required String terms,
    required String privacy,
  }) : termsVersion = _documentVersion(terms),
       privacyVersion = _documentVersion(privacy);

  final String termsVersion;
  final String privacyVersion;

  static String _documentVersion(String body) {
    final normalized = body.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    return sha256.convert(utf8.encode(normalized)).toString();
  }
}
