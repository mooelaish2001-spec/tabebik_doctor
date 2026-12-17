// ═══════════════════════════════════════════════════════════════════════════
//  الدخول بمفتاح المرور (Passkey) — تطبيق الطبيب
//  ضع هذا الملف في lib/ بجانب main.dart و tabibak_firebase.dart.
//  الخادم: Cloud Functions (passkeyRegisterStart/Finish · passkeyLoginStart/Finish) في functions/index.js.
//  النطاق (rpId) يأتي من الخادم داخل الخيارات، فلا يُكتب هنا.
//
//  pubspec.yaml:   flutter pub add passkeys cloud_functions
//  أندرويد:  minSdk 28 · MainActivity تمتد من FlutterFragmentActivity · assetlinks.json على النطاق.
// ═══════════════════════════════════════════════════════════════════════════
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:passkeys/authenticator.dart';
import 'package:passkeys/types.dart';

/// نتيجة عملية Passkey. code: cancelled · no-credential · domain · network · أو رمز خطأ الدالة
/// (already-exists · permission-denied · not-found · aborted · failed-precondition · invalid-argument) · error.
class PasskeyResult {
  const PasskeyResult.ok({this.lic = '', this.phone = ''})
      : ok = true,
        cancelled = false,
        code = '';
  const PasskeyResult.fail(this.code, {this.cancelled = false})
      : ok = false,
        lic = '',
        phone = '';
  final bool ok, cancelled;
  final String code, lic, phone;
}

class TabibakPasskey {
  TabibakPasskey._();

  static final _fn = FirebaseFunctions.instance;
  static final _authenticator = PasskeyAuthenticator();

  static dynamic _deep(dynamic v) {
    if (v is Map) return {for (final e in v.entries) e.key.toString(): _deep(e.value)};
    if (v is List) return [for (final x in v) _deep(x)];
    return v;
  }

  static Future<Map<String, dynamic>> _call(String name, Map<String, dynamic> data) async {
    final r = await _fn.httpsCallable(name).call<dynamic>(data);
    return _deep(r.data) as Map<String, dynamic>;
  }

  /// حساب جديد: رقم المجلس + هاتف التواصل ← إنشاء مفتاح مرور (بصمة/وجه) ← دخول Firebase بالتوكن.
  static Future<PasskeyResult> register(String lic, String phone) async {
    try {
      final start = await _call('passkeyRegisterStart', {'lic': lic, 'phone': phone});
      final o = start['options'] as Map<String, dynamic>;
      final rp = o['rp'] as Map<String, dynamic>;
      final u = o['user'] as Map<String, dynamic>;

      final res = await _authenticator.register(RegisterRequestType(
        challenge: o['challenge'] as String,
        relyingParty: RelyingPartyType(id: rp['id'] as String, name: rp['name'] as String),
        user: UserType(displayName: u['displayName'] as String, name: u['name'] as String, id: u['id'] as String),
        authSelectionType: AuthenticatorSelectionType(requireResidentKey: true, residentKey: 'required', userVerification: 'preferred'),
        excludeCredentials: const [],
      ));

      final fin = await _call('passkeyRegisterFinish', {
        'flowId': start['flowId'],
        'response': {
          'id': res.id,
          'rawId': res.rawId,
          'type': 'public-key',
          'response': {
            'clientDataJSON': res.clientDataJSON,
            'attestationObject': res.attestationObject,
            'transports': res.transports,
          },
          'clientExtensionResults': <String, dynamic>{},
        },
      });
      await FirebaseAuth.instance.signInWithCustomToken(fin['token'] as String);
      return PasskeyResult.ok(lic: lic, phone: phone);
    } catch (e) {
      return _fail(e);
    }
  }

  /// الدخول: زر واحد؛ يختار المستخدم المفتاح المحفوظ على جهازه ويؤكد ببصمته.
  static Future<PasskeyResult> signIn() async {
    try {
      final start = await _call('passkeyLoginStart', <String, dynamic>{});
      final o = start['options'] as Map<String, dynamic>;

      final res = await _authenticator.authenticate(AuthenticateRequestType(
        relyingPartyId: o['rpId'] as String,
        challenge: o['challenge'] as String,
        mediation: MediationType.Optional,
        preferImmediatelyAvailableCredentials: false,
        userVerification: 'preferred',
      ));

      final fin = await _call('passkeyLoginFinish', {
        'flowId': start['flowId'],
        'response': {
          'id': res.id,
          'rawId': res.rawId,
          'type': 'public-key',
          'response': {
            'clientDataJSON': res.clientDataJSON,
            'authenticatorData': res.authenticatorData,
            'signature': res.signature,
            'userHandle': res.userHandle,
          },
          'clientExtensionResults': <String, dynamic>{},
        },
      });
      await FirebaseAuth.instance.signInWithCustomToken(fin['token'] as String);
      return PasskeyResult.ok(lic: (fin['lic'] ?? '').toString(), phone: (fin['phone'] ?? '').toString());
    } catch (e) {
      return _fail(e);
    }
  }

  static PasskeyResult _fail(Object e) {
    debugPrint('Passkey failed: ${e.runtimeType}: $e');
    if (e is FirebaseFunctionsException) {
      if (e.code == 'unavailable' || e.code == 'deadline-exceeded') return const PasskeyResult.fail('network');
      return PasskeyResult.fail(e.code);
    }
    if (e is FirebaseAuthException) return const PasskeyResult.fail('error');
    final n = e.runtimeType.toString(); // أنواع استثناءات حزمة passkeys
    if (n.contains('Cancelled')) return const PasskeyResult.fail('cancelled', cancelled: true);
    if (n.contains('NoCredentials')) return const PasskeyResult.fail('no-credential');
    if (n.contains('DomainNotAssociated')) return const PasskeyResult.fail('domain');
    return const PasskeyResult.fail('error');
  }
}
