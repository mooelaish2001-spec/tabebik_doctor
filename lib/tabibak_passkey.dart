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
import 'package:flutter/foundation.dart' show debugPrint, debugPrintStack;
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
  static final _authenticator = PasskeyAuthenticator(debugMode: true);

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
    } catch (e, st) {
      return _fail(e, st);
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
    } catch (e, st) {
      return _fail(e, st);
    }
  }

  static PasskeyResult _fail(Object e, StackTrace st) {
    // نحتفظ بالاستثناء الأصلي والـ stack trace لتحديد سبب فشل Android Credential Manager.
    debugPrint('Passkey failed [${e.runtimeType}]: $e');
    debugPrintStack(stackTrace: st);

    if (e is FirebaseFunctionsException) {
      debugPrint('Passkey callable error: code=${e.code}, message=${e.message}, details=${e.details}');
      if (e.code == 'unavailable' || e.code == 'deadline-exceeded') {
        return const PasskeyResult.fail('network');
      }
      return PasskeyResult.fail(e.code);
    }
    if (e is FirebaseAuthException) {
      debugPrint('Passkey Firebase Auth error: code=${e.code}, message=${e.message}');
      return const PasskeyResult.fail('auth-error');
    }

    // أسماء الاستثناءات الرسمية في passkeys 2.22.x.
    final n = e.runtimeType.toString();
    if (n.contains('PasskeyAuthCancelled') || n.contains('CredentialNotAuthenticated')) {
      return const PasskeyResult.fail('cancelled', cancelled: true);
    }
    if (n.contains('NoCredentialsAvailable')) return const PasskeyResult.fail('no-credential');
    if (n.contains('DomainNotAssociated')) return const PasskeyResult.fail('domain');
    if (n.contains('MissingGoogleSignIn')) return const PasskeyResult.fail('google-account');
    if (n.contains('SyncAccountNotAvailable')) return const PasskeyResult.fail('sync-account');
    if (n.contains('NoCreateOption')) return const PasskeyResult.fail('no-create-option');
    if (n.contains('MalformedBase64Url')) return const PasskeyResult.fail('invalid-options');
    if (n.contains('PasskeyUnsupported') || n.contains('DeviceNotSupported')) {
      return const PasskeyResult.fail('unsupported');
    }
    if (n.contains('Timeout')) return const PasskeyResult.fail('timeout');
    return const PasskeyResult.fail('error');
  }
}