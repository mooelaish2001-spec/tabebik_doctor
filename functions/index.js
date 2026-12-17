/**
 * طبيبك — Cloud Functions
 *
 *  Passkey (WebAuthn) للأطباء:
 *    passkeyRegisterStart / passkeyRegisterFinish  → إنشاء حساب بمفتاح مرور
 *    passkeyLoginStart    / passkeyLoginFinish     → الدخول بمفتاح المرور
 *  تُرجع الدوال توكن مخصصاً (custom token) فيه claims التي تقرؤها قواعد Firestore:
 *    role = 'doctor' · professionalId = رقم المجلس · accountPhone = هاتف الطبيب (+249XXXXXXXXX)
 *  هوية الطبيب في Firebase Auth ثابتة: uid = doctor_<رقم المجلس>.
 *
 *  claimDoctor (قديمة): للدخول ببريد+PIN فقط (PASSKEY=false في التطبيق). تُحذف إن اعتمدتم Passkey وحده.
 *
 *  الإعداد (functions/.env — انسخ env.example):
 *    RP_ID                = النطاق الذي يستضيف /.well-known/assetlinks.json (مثل: my-project.web.app)
 *    ANDROID_CERT_SHA256  = بصمة SHA-256 لشهادة توقيع التطبيق (أكثر من واحدة مفصولة بفاصلة: debug,release,Play)
 *
 *  ملاحظة أمان: الهاتف غير مُتحقَّق منه برمز SMS؛ الحماية «من يسبق يربط رقم المجلس» + مطابقة هاتف المركز إن كان
 *  المركز قد سجّل الطبيب قبله. ظهور الطبيب للمرضى يبقى مشروطاً بـ verified من فريق طبيبك.
 */
const crypto = require('crypto');
const { onCall, HttpsError } = require('firebase-functions/v2/https');
const { setGlobalOptions } = require('firebase-functions/v2');
const { logger } = require('firebase-functions');
const { initializeApp } = require('firebase-admin/app');
const { getAuth } = require('firebase-admin/auth');
const { getFirestore, FieldValue, Timestamp } = require('firebase-admin/firestore');
const {
  generateRegistrationOptions,
  verifyRegistrationResponse,
  generateAuthenticationOptions,
  verifyAuthenticationResponse,
} = require('@simplewebauthn/server');

initializeApp();
setGlobalOptions({ region: 'us-central1', maxInstances: 10 });

const LIC_RE = /^[1-9]\d{2,7}$/; // 3 إلى 8 أرقام بلا أصفار بادئة (مثل normLic في التطبيق)
const PHONE_RE = /^\+249[19]\d{8}$/; // هاتف سوداني +249XXXXXXXXX (مثل normPhone في التطبيق)
const RP_NAME = 'طبيبك';
const CHALLENGE_TTL_MS = 5 * 60 * 1000;

const uidOf = (lic) => `doctor_${lic}`;
const claimsOf = (lic, phone) => ({ role: 'doctor', professionalId: lic, accountPhone: phone });

function validate(data) {
  const lic = String(data?.lic ?? '').trim();
  const phone = String(data?.phone ?? '').trim();
  if (!LIC_RE.test(lic)) throw new HttpsError('invalid-argument', 'رقم المجلس غير صالح.');
  if (!PHONE_RE.test(phone)) throw new HttpsError('invalid-argument', 'رقم الهاتف غير صالح.');
  return { lic, phone };
}

/** RP_ID + الأصول المسموحة. أصل أندرويد = android:apk-key-hash:<SHA-256 للشهادة بصيغة base64url>. */
function passkeyConfig() {
  const rpID = (process.env.RP_ID || '').trim();
  const origins = [];
  for (const raw of (process.env.ANDROID_CERT_SHA256 || '').split(',')) {
    const hex = raw.trim().replace(/:/g, '');
    if (/^[0-9a-fA-F]{64}$/.test(hex)) {
      origins.push('android:apk-key-hash:' + Buffer.from(hex, 'hex').toString('base64url'));
    }
  }
  if (!rpID || origins.length === 0) {
    logger.error('Passkey config missing: set RP_ID and ANDROID_CERT_SHA256 in functions/.env');
    throw new HttpsError('failed-precondition', 'إعدادات Passkey ناقصة على الخادم.');
  }
  origins.push(`https://${rpID}`);
  return { rpID, origins };
}

/** يمنع تسجيل رقم مجلس له حساب، ويطابق هاتف المركز إن كان المركز قد سجّل الطبيب قبله. */
function assertRegistrable(docSnap, keySnap, phone) {
  if (docSnap.exists && (docSnap.data() || {}).uid) {
    throw new HttpsError('already-exists', 'رقم المجلس هذا مسجّل مسبقاً.');
  }
  if (keySnap.exists) {
    const k = keySnap.data() || {};
    if (k.uid) throw new HttpsError('already-exists', 'رقم المجلس هذا مسجّل مسبقاً.');
    if (k.phone && k.phone !== phone) {
      throw new HttpsError('permission-denied', 'رقم المجلس هذا مسجَّل بهاتف مختلف.');
    }
  }
}

async function saveChallenge(db, data) {
  const flowId = crypto.randomUUID();
  await db.collection('passkeyChallenges').doc(flowId).set({
    ...data,
    expiresAt: Timestamp.fromMillis(Date.now() + CHALLENGE_TTL_MS),
  });
  return flowId;
}

/** تُستهلك مرة واحدة دائماً (تُحذف قبل التحقق) لمنع إعادة الاستخدام. */
async function takeChallenge(db, flowId, type) {
  if (!flowId) throw new HttpsError('invalid-argument', 'طلب غير صالح.');
  const ref = db.collection('passkeyChallenges').doc(flowId);
  const snap = await ref.get();
  if (!snap.exists) throw new HttpsError('aborted', 'انتهت صلاحية الطلب. حاول مجدداً.');
  await ref.delete();
  const ch = snap.data() || {};
  if (ch.type !== type || ch.expiresAt.toMillis() < Date.now()) {
    throw new HttpsError('aborted', 'انتهت صلاحية الطلب. حاول مجدداً.');
  }
  return ch;
}

async function ensureAuthUser(auth, uid, lic) {
  try {
    await auth.getUser(uid);
  } catch (e) {
    if (e.code !== 'auth/user-not-found') throw e;
    await auth.createUser({ uid, displayName: `طبيب ${lic}` });
  }
}

// ───────────────────────── التسجيل ─────────────────────────
exports.passkeyRegisterStart = onCall(async (request) => {
  const { rpID } = passkeyConfig();
  const { lic, phone } = validate(request.data);
  const db = getFirestore();

  const [docSnap, keySnap] = await Promise.all([
    db.collection('doctors').doc(lic).get(),
    db.collection('doctorKeys').doc(lic).get(),
  ]);
  assertRegistrable(docSnap, keySnap, phone);

  const options = await generateRegistrationOptions({
    rpName: RP_NAME,
    rpID,
    userName: lic,
    userID: new TextEncoder().encode(uidOf(lic)),
    userDisplayName: `طبيب ${lic}`,
    attestationType: 'none',
    authenticatorSelection: { residentKey: 'required', userVerification: 'preferred' },
    timeout: 120000,
  });
  const flowId = await saveChallenge(db, { type: 'register', challenge: options.challenge, lic, phone });
  return { flowId, options };
});

exports.passkeyRegisterFinish = onCall(async (request) => {
  const { rpID, origins } = passkeyConfig();
  const response = request.data?.response;
  if (!response || typeof response !== 'object') {
    throw new HttpsError('invalid-argument', 'طلب غير صالح.');
  }
  const db = getFirestore();
  const auth = getAuth();
  const ch = await takeChallenge(db, String(request.data?.flowId ?? ''), 'register');
  const { lic, phone } = ch;
  const uid = uidOf(lic);

  let verification;
  try {
    verification = await verifyRegistrationResponse({
      response,
      expectedChallenge: ch.challenge,
      expectedOrigin: origins,
      expectedRPID: rpID,
      requireUserVerification: false,
    });
  } catch (e) {
    logger.warn('verifyRegistrationResponse failed', { message: e.message });
    throw new HttpsError('invalid-argument', 'تعذّر التحقق من مفتاح المرور.');
  }
  if (!verification.verified || !verification.registrationInfo) {
    throw new HttpsError('invalid-argument', 'تعذّر التحقق من مفتاح المرور.');
  }
  const { credential, credentialDeviceType, credentialBackedUp } = verification.registrationInfo;

  const docRef = db.collection('doctors').doc(lic);
  const keyRef = db.collection('doctorKeys').doc(lic);
  const credRef = db.collection('passkeyCredentials').doc(credential.id);

  await db.runTransaction(async (tx) => {
    const [docSnap, keySnap, oldCreds] = await Promise.all([
      tx.get(docRef),
      tx.get(keyRef),
      tx.get(db.collection('passkeyCredentials').where('uid', '==', uid)),
    ]);
    assertRegistrable(docSnap, keySnap, phone); // سباق تسجيل متزامن

    const oldKey = keySnap.exists ? keySnap.data() || {} : {};
    tx.set(keyRef, {
      phone,
      createdBy: oldKey.createdBy || '', // يبقى مفتاح المركز كما هو إن وُجد
      uid,
      createdAt: oldKey.createdAt || FieldValue.serverTimestamp(),
    });
    oldCreds.forEach((d) => tx.delete(d.ref)); // مفاتيح قديمة لحساب حُذف سابقاً
    tx.set(credRef, {
      uid,
      lic,
      phone,
      publicKey: Buffer.from(credential.publicKey).toString('base64url'),
      counter: credential.counter ?? 0,
      transports: credential.transports ?? [],
      deviceType: credentialDeviceType || '',
      backedUp: !!credentialBackedUp,
      createdAt: FieldValue.serverTimestamp(),
    });
  });

  await ensureAuthUser(auth, uid, lic);
  const claims = claimsOf(lic, phone);
  await auth.setCustomUserClaims(uid, claims);
  const token = await auth.createCustomToken(uid, claims);
  return { token, lic, phone };
});

// ───────────────────────── الدخول ─────────────────────────
exports.passkeyLoginStart = onCall(async () => {
  const { rpID } = passkeyConfig();
  const db = getFirestore();
  // بلا allowCredentials: يختار المستخدم المفتاح المحفوظ على جهازه (discoverable credential)
  const options = await generateAuthenticationOptions({ rpID, userVerification: 'preferred', timeout: 120000 });
  const flowId = await saveChallenge(db, { type: 'login', challenge: options.challenge });
  return { flowId, options };
});

exports.passkeyLoginFinish = onCall(async (request) => {
  const { rpID, origins } = passkeyConfig();
  const response = request.data?.response;
  if (!response || typeof response !== 'object' || typeof response.id !== 'string') {
    throw new HttpsError('invalid-argument', 'طلب غير صالح.');
  }
  const db = getFirestore();
  const auth = getAuth();
  const ch = await takeChallenge(db, String(request.data?.flowId ?? ''), 'login');

  const credRef = db.collection('passkeyCredentials').doc(response.id);
  const credSnap = await credRef.get();
  if (!credSnap.exists) throw new HttpsError('not-found', 'مفتاح المرور هذا غير مسجّل.');
  const c = credSnap.data();

  let verification;
  try {
    verification = await verifyAuthenticationResponse({
      response,
      expectedChallenge: ch.challenge,
      expectedOrigin: origins,
      expectedRPID: rpID,
      credential: {
        id: response.id,
        publicKey: Buffer.from(c.publicKey, 'base64url'),
        counter: c.counter || 0,
        transports: c.transports || [],
      },
      requireUserVerification: false,
    });
  } catch (e) {
    logger.warn('verifyAuthenticationResponse failed', { message: e.message });
    throw new HttpsError('permission-denied', 'تعذّر التحقق من مفتاح المرور.');
  }
  if (!verification.verified) throw new HttpsError('permission-denied', 'تعذّر التحقق من مفتاح المرور.');

  // حساب حُذف من Auth: المفتاح قديم، نحذفه ويُنشأ حساب جديد من «حساب جديد»
  try {
    await auth.getUser(c.uid);
  } catch (e) {
    if (e.code === 'auth/user-not-found') {
      await credRef.delete();
      throw new HttpsError('not-found', 'مفتاح المرور هذا غير مسجّل.');
    }
    throw e;
  }

  await credRef.update({
    counter: verification.authenticationInfo.newCounter,
    lastUsedAt: FieldValue.serverTimestamp(),
  });

  // إن حُذف doctorKeys سابقاً (حذف حساب لم يكتمل) نعيده، فالقواعد تشترطه عند إنشاء ملف الطبيب
  const keyRef = db.collection('doctorKeys').doc(c.lic);
  if (!(await keyRef.get()).exists) {
    await keyRef.set({ phone: c.phone, createdBy: '', uid: c.uid, createdAt: FieldValue.serverTimestamp() });
  }

  const claims = claimsOf(c.lic, c.phone);
  await auth.setCustomUserClaims(c.uid, claims);
  const token = await auth.createCustomToken(c.uid, claims);
  return { token, lic: c.lic, phone: c.phone };
});

// ───────────────────────── قديمة: بريد + PIN ─────────────────────────
exports.claimDoctor = onCall(async (request) => {
  if (!request.auth) throw new HttpsError('unauthenticated', 'سجّل الدخول أولاً.');
  const uid = request.auth.uid;
  const { lic, phone } = validate(request.data);
  const auth = getAuth();
  const db = getFirestore();

  const user = await auth.getUser(uid);
  const claims = user.customClaims || {};
  if (claims.professionalId && claims.professionalId !== lic) {
    throw new HttpsError('failed-precondition', 'هذا الحساب مرتبط برقم مجلس آخر.');
  }

  const docRef = db.collection('doctors').doc(lic);
  const keyRef = db.collection('doctorKeys').doc(lic);
  await db.runTransaction(async (tx) => {
    const [docSnap, keySnap] = await Promise.all([tx.get(docRef), tx.get(keyRef)]);
    if (docSnap.exists && (docSnap.data() || {}).uid && docSnap.data().uid !== uid) {
      throw new HttpsError('already-exists', 'رقم المجلس هذا مرتبط بحساب آخر.');
    }
    if (keySnap.exists) {
      const k = keySnap.data() || {};
      if (k.uid && k.uid !== uid) throw new HttpsError('already-exists', 'رقم المجلس هذا مرتبط بحساب آخر.');
      if (k.phone && k.phone !== phone) throw new HttpsError('permission-denied', 'رقم المجلس هذا مسجَّل بهاتف مختلف.');
    } else {
      tx.set(keyRef, { phone, createdBy: '', uid, createdAt: FieldValue.serverTimestamp() });
    }
  });

  await auth.setCustomUserClaims(uid, { ...claims, ...claimsOf(lic, phone) });
  return { ok: true };
});
