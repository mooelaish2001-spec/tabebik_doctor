import 'package:firebase_auth/firebase_auth.dart';

// ═════════════════════════════════════════════════════════════════════════
//  طبيبك للأطباء — طبقة الدخول الحقيقية (Firebase Auth)
//
//  • الحساب بالبريد الإلكتروني أو Google، والـPIN (6 أرقام) هو كلمة مرور Firebase
//    (الحد الأدنى لكلمة المرور في Firebase هو 6 خانات، فيكفي).
//  • Google يُستخدم عند التسجيل لإثبات ملكية البريد، ثم يُربط به الـPIN
//    (linkWithCredential). عند الدخول يُكتب الـPIN دائماً: signInWithEmailAndPassword.
//  • رقم الهاتف لا علاقة له بالدخول إطلاقاً: لا OTP ولا PhoneAuth.
//  • يُفعَّل من main.dart بـ --dart-define=AUTH_LIVE=true (مع Fb.on).
//
//  المتطلبات:
//   1) pubspec.yaml:  firebase_auth  ·  google_sign_in: ^6.2.1  (هذا الملف مكتوب لواجهة الإصدار 6)
//   2) Firebase Console ← Authentication ← Sign-in method: فعّل Email/Password وGoogle.
//   3) Android: أضف بصمة SHA-1 للتطبيق ثم نزّل google-services.json من جديد.
//      iOS: أضف REVERSED_CLIENT_ID إلى URL Schemes في Info.plist.
//   4) قواعد Firestore: إن كانت تعتمد على request.auth.token.phone_number فعدّلها لتعتمد على uid.
// ═════════════════════════════════════════════════════════════════════════

/// نتيجة عملية دخول: نجاح (قد يحمل البريد) أو رسالة خطأ جاهزة للعرض.
class AuthRes {
  const AuthRes.ok({this.email}) : error = null;
  const AuthRes.fail(this.error) : email = null;
  final String? email;
  final String? error;
  bool get ok => error == null;
}

class TabibakAuth {
  TabibakAuth._();

  static FirebaseAuth get _auth => FirebaseAuth.instance;
  // نتيجة Google المؤكدة عبر Firebase، نحتفظ بها مؤقتاً حتى يربط الطبيب رمز PIN.
  static UserCredential? _googleCredential;

  static const _badLogin = 'البريد الإلكتروني أو رمز PIN غير صحيح.';
  static const _taken = 'هذا البريد مسجّل مسبقاً. اختر «لدي حساب» للدخول.';

  /// يسجّل عبر Google باستخدام FirebaseAuth مباشرة، مثل تطبيق المستخدم.
  /// يحتفظ بالجلسة مؤقتاً حتى يربط التسجيل رمز PIN بحساب Google.
  static Future<AuthRes> pickGoogle() async {
    try {
      await _auth.setLanguageCode('ar');
      final result = await _auth.signInWithProvider(GoogleAuthProvider());
      final email = result.user?.email?.trim().toLowerCase();
      if (email == null || email.isEmpty) {
        await _auth.signOut();
        return const AuthRes.fail('لم نتمكن من قراءة البريد الإلكتروني لحساب Google.');
      }
      _googleCredential = result;
      return AuthRes.ok(email: email);
    } on FirebaseAuthException catch (e) {
      return AuthRes.fail(_msg(e));
    } catch (_) {
      return const AuthRes.fail('تعذّر الدخول عبر Google. تحقق من الاتصال وحاول مجدداً.');
    }
  }

  /// إلغاء اختيار Google إذا عاد الطبيب للبريد أو غيّر طريقة التسجيل.
  static Future<void> clearGoogleSelection() async {
    if (_googleCredential == null) return;
    _googleCredential = null;
    try {
      await _auth.signOut();
    } catch (_) {}
  }

  /// حساب جديد. [google] = true ← البريد موثّق عبر pickGoogle ويُربط به الـPIN.
  /// إن كان البريد مسجّلاً ولم يكمل صاحبه ملفه، وكان الـPIN صحيحاً، نكمل من حيث توقّف.
  static Future<AuthRes> signUp(String email, String pin, {required bool google}) async {
    try {
      if (google) return await _signUpGoogle(email, pin);
      await _auth.createUserWithEmailAndPassword(email: email, password: pin);
      return AuthRes.ok(email: email);
    } on FirebaseAuthException catch (e) {
      if (e.code == 'email-already-in-use') {
        final r = await signIn(email, pin);
        return r.ok ? r : const AuthRes.fail(_taken);
      }
      return AuthRes.fail(_msg(e));
    } catch (_) {
      return const AuthRes.fail('تعذّر إنشاء الحساب. تحقق من الاتصال وحاول مجدداً.');
    }
  }

  static Future<AuthRes> _signUpGoogle(String email, String pin) async {
    final user = _googleCredential?.user ?? _auth.currentUser;
    if (user == null) {
      return const AuthRes.fail('أعد اختيار حساب Google ثم حاول مجدداً.');
    }
    final googleEmail = user.email?.trim().toLowerCase();
    if (googleEmail == null || googleEmail != email.trim().toLowerCase()) {
      await clearGoogleSelection();
      return const AuthRes.fail('حساب Google المختار لا يطابق البريد الإلكتروني.');
    }

    // إذا كان الحساب يملك PIN سابقاً، لا نغيّره؛ نتحقق من الـPIN الموجود.
    if (user.providerData.any((p) => p.providerId == 'password')) {
      _googleCredential = null;
      await _auth.signOut();
      final r = await signIn(email, pin);
      return r.ok ? r : const AuthRes.fail(_taken);
    }

    try {
      await user.linkWithCredential(
        EmailAuthProvider.credential(email: user.email ?? email, password: pin),
      );
      _googleCredential = null;
      return AuthRes.ok(email: email);
    } on FirebaseAuthException catch (e) {
      return AuthRes.fail(_msg(e));
    } catch (_) {
      return const AuthRes.fail('تعذّر ربط رمز PIN بحساب Google. حاول مجدداً.');
    }
  }

  /// الدخول: بريد + PIN (وهو نفسه لمن سجّل عبر Google).
  static Future<AuthRes> signIn(String email, String pin) async {
    try {
      await _auth.signInWithEmailAndPassword(email: email, password: pin);
      return AuthRes.ok(email: email);
    } on FirebaseAuthException catch (e) {
      return AuthRes.fail(_msg(e));
    } catch (_) {
      return const AuthRes.fail('تعذّر الدخول. تحقق من الاتصال وحاول مجدداً.');
    }
  }

  static Future<void> signOut() async {
    _googleCredential = null;
    try {
      await _auth.signOut();
    } catch (_) {}
  }

  /// رسائل عربية لأكواد Firebase. بريد خاطئ وPIN خاطئ يعطيان رسالة واحدة حتى لا يُكشف وجود الحساب.
  static String _msg(FirebaseAuthException e) {
    switch (e.code) {
      case 'web-context-canceled':
      case 'web-context-cancelled':
      case 'popup-closed-by-user':
      case 'cancelled-popup-request':
      case 'canceled':
      case 'cancelled':
        return 'تم إلغاء اختيار حساب Google.';
      case 'user-not-found':
      case 'wrong-password':
      case 'invalid-credential':
      case 'invalid-login-credentials':
        return _badLogin;
      case 'invalid-email':
        return 'البريد الإلكتروني غير صحيح.';
      case 'weak-password':
        return 'رمز PIN ضعيف. اختر رمزاً آخر من 6 أرقام.';
      case 'email-already-in-use':
      case 'credential-already-in-use':
        return _taken;
      case 'too-many-requests':
        return 'محاولات كثيرة. انتظر قليلاً ثم حاول مجدداً.';
      case 'network-request-failed':
        return 'لا يوجد اتصال بالإنترنت.';
      case 'user-disabled':
        return 'هذا الحساب موقوف. تواصل مع الدعم.';
      case 'operation-not-allowed':
        return 'طريقة الدخول هذه غير مفعّلة في Firebase بعد.';
      default:
        return 'تعذّر إكمال العملية (${e.code}).';
    }
  }
}
