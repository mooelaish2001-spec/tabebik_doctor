import 'package:firebase_auth/firebase_auth.dart';
import 'package:google_sign_in/google_sign_in.dart';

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
  static final GoogleSignIn _gsi = GoogleSignIn(scopes: const ['email']);
  static GoogleSignInAccount? _g; // الحساب الذي اختاره الطبيب (يُستخدم عند التسجيل)

  static const _badLogin = 'البريد الإلكتروني أو رمز PIN غير صحيح.';
  static const _taken = 'هذا البريد مسجّل مسبقاً. اختر «لدي حساب» للدخول.';

  /// يعرض نافذة اختيار حساب Google. ok بلا بريد = ألغى الطبيب. لا يُسجّل الدخول في Firebase بعد.
  static Future<AuthRes> pickGoogle() async {
    try {
      await _gsi.signOut(); // ليظهر اختيار الحساب في كل مرة
      final a = await _gsi.signIn();
      if (a == null) return const AuthRes.ok();
      _g = a;
      return AuthRes.ok(email: a.email.trim().toLowerCase());
    } catch (_) {
      return const AuthRes.fail('تعذّر الدخول عبر Google. تحقق من الاتصال وحاول مجدداً.');
    }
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
    final g = _g;
    if (g == null) return const AuthRes.fail('أعد اختيار حساب Google ثم حاول مجدداً.');
    final tok = await g.authentication;
    final cred = GoogleAuthProvider.credential(idToken: tok.idToken, accessToken: tok.accessToken);
    final uc = await _auth.signInWithCredential(cred);
    final user = uc.user;
    if (user == null) return const AuthRes.fail('تعذّر الدخول عبر Google.');
    final isNew = uc.additionalUserInfo?.isNewUser ?? false;

    // للحساب PIN سابق: لا نستبدله. يجب أن يكتب الـPIN الصحيح.
    if (user.providerData.any((p) => p.providerId == 'password')) {
      await _auth.signOut();
      final r = await signIn(email, pin);
      return r.ok ? r : const AuthRes.fail(_taken);
    }

    try {
      await user.linkWithCredential(EmailAuthProvider.credential(email: user.email ?? email, password: pin));
    } catch (e) {
      // لا نترك حساب Google بلا PIN: نحذف ما أنشأناه الآن ونخرج.
      if (isNew) await user.delete().catchError((_) {});
      await signOut();
      return AuthRes.fail(e is FirebaseAuthException ? _msg(e) : 'تعذّر حفظ رمز PIN. حاول مجدداً.');
    }
    return AuthRes.ok(email: email);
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
    _g = null;
    try {
      await _gsi.signOut();
    } catch (_) {}
    try {
      await _auth.signOut();
    } catch (_) {}
  }

  /// رسائل عربية لأكواد Firebase. بريد خاطئ وPIN خاطئ يعطيان رسالة واحدة حتى لا يُكشف وجود الحساب.
  static String _msg(FirebaseAuthException e) {
    switch (e.code) {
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
