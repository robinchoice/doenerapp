import 'dart:convert';

import 'package:doener_models/discover.dart' show OprfServer;
import 'package:mailer/mailer.dart' show Address, PracticalAddressValidator;
import 'package:postgres/postgres.dart';

class SmtpConfig {
  final String host;
  final int port;
  final String? username;
  final String? password;
  final bool ssl;
  final ({String username, String password})? login;
  const SmtpConfig({required this.host, required this.port, this.username, this.password, required this.ssl, this.login});
}

class Config {
  final Endpoint database;
  final bool databaseTls;
  final int port;

  /// Public base URL of this server, used for magic links (`$publicUrl/login?token=…`).
  /// Without it, login mails contain only the code.
  final String? publicUrl;
  final String? googlePlacesApiKey;
  final SmtpConfig? smtp;
  final String mailFrom;

  /// Directory with the Flutter web build; served at `/` when it exists.
  final String webDir;

  /// Drafts of news written as files (`updates/*.md` in the repo), imported on start.
  final String updatesDir;

  /// Allowed CORS origin for local web development (e.g. `http://localhost:5000`).
  final String? corsOrigin;

  /// The app link in the mail of an admin's invite (e.g. a public TestFlight link).
  final String? appDownloadUrl;

  /// Where tester feedback is mailed. Without it, feedback is only stored.
  final String? feedbackEmail;

  /// Sign-up stays closed until Robin opens it (`SIGNUP_OPEN=true`): existing
  /// accounts log in, new ones only for [signupAllowlist], the admins
  /// themselves or an admin's invite. A friend's invite link only makes friends.
  final bool signupOpen;
  final Set<String> signupAllowlist;

  /// May invite testers (`ADMIN_EMAILS`). admin@pleasance.org, the agents'
  /// account, never goes in here.
  final Set<String> adminEmails;

  /// App Store Connect key (`ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_P8` as base64)
  /// for the TestFlight group `TESTFLIGHT_GROUP`. Without it, nothing goes to TestFlight.
  final AscConfig? asc;

  /// Key file of the service account that sends pushes through FCM
  /// (`FCM_SERVICE_ACCOUNT` as base64). Without it, pushes only go to the log.
  final String? fcmServiceAccount;

  /// Commit of the build (`APP_VERSION`); `/health` reports it so the deploy can wait for it.
  final String revision;

  /// App builds below these build numbers only see the update screen
  /// (`MIN_BUILD_IOS`, `MIN_BUILD_ANDROID`, README „Update-Pflicht“). 0 = no minimum.
  final int minBuildIos;
  final int minBuildAndroid;

  /// Login for the App Store and Play reviewers (`REVIEW_EMAIL`, `REVIEW_CODE`
  /// with 6 digits): that address gets no mail, the fixed code logs it in and
  /// may create its account while sign-up is closed. Both or neither.
  final String? reviewEmail;
  final String? reviewCode;

  /// Server key of the contact search by phone number (`OPRF_KEY`, 64 hex).
  /// Every stored phone key depends on it: never change it once numbers are
  /// confirmed. Without it there is no contact search.
  final OprfServer? oprf;

  /// seven.io for the SMS that confirm phone numbers (`SEVEN_API_KEY`).
  final String? sevenApiKey;

  /// `APP_ENV=production`, set by the image.
  final bool production;

  const Config({
    required this.database,
    this.databaseTls = false,
    this.port = 8080,
    this.publicUrl,
    this.googlePlacesApiKey,
    this.smtp,
    this.mailFrom = 'Lieblingsdöner <noreply@localhost>',
    this.webDir = 'web',
    this.updatesDir = '../updates',
    this.corsOrigin,
    this.appDownloadUrl,
    this.feedbackEmail,
    this.signupOpen = false,
    this.signupAllowlist = const {},
    this.adminEmails = const {},
    this.asc,
    this.fcmServiceAccount,
    this.revision = 'dev',
    this.minBuildIos = 0,
    this.minBuildAndroid = 0,
    this.reviewEmail,
    this.reviewCode,
    this.oprf,
    this.sevenApiKey,
    this.production = false,
  });

  String publicBase(Uri requestedUri) => publicUrl ?? requestedUri.origin;

  factory Config.fromEnvironment(Map<String, String> env) {
    String? get(String key) {
      final value = env[key]?.trim();
      return (value == null || value.isEmpty) ? null : value;
    }

    Set<String> list(String key) =>
        {for (final entry in (get(key) ?? '').split(',')) if (entry.trim().isNotEmpty) entry.trim().toLowerCase()};

    final smtpHost = get('SMTP_HOST');
    final loginUser = get('LOGIN_SMTP_USER');
    final loginPassword = get('LOGIN_SMTP_PASSWORD');
    if ((loginUser == null) != (loginPassword == null)) {
      throw StateError('Set LOGIN_SMTP_USER and LOGIN_SMTP_PASSWORD together or leave both unset');
    }
    if (loginUser != null) {
      if (smtpHost == null) throw StateError('LOGIN_SMTP_USER requires SMTP_HOST');
      if (!const PracticalAddressValidator().validate(Address(loginUser))) {
        throw StateError('LOGIN_SMTP_USER must be a sender email address');
      }
    }
    // The image sets APP_ENV=production. Without SMTP the log would hand out login codes and links.
    if (smtpHost == null && get('APP_ENV') == 'production') {
      throw StateError('SMTP_HOST is required in production, otherwise login codes would end up in the log');
    }
    final reviewEmail = get('REVIEW_EMAIL')?.toLowerCase();
    final reviewCode = get('REVIEW_CODE');
    // Never an admin: the code sits in the store review notes.
    final review = reviewEmail != null &&
        reviewCode != null &&
        RegExp(r'^\d{6}$').hasMatch(reviewCode) &&
        !list('ADMIN_EMAILS').contains(reviewEmail);
    if (!review && (reviewEmail != null || reviewCode != null)) {
      print('WARNING: REVIEW_EMAIL and REVIEW_CODE (6 digits) belong together, never for an admin — the review login stays off.');
    }
    return Config(
      database: Endpoint(
        host: get('DB_HOST') ?? 'localhost',
        port: int.parse(get('DB_PORT') ?? '5432'),
        database: get('DB_NAME') ?? 'doener',
        username: get('DB_USER') ?? 'doener',
        password: get('DB_PASSWORD') ?? 'doener',
      ),
      databaseTls: get('DB_TLS') == 'require',
      port: int.parse(get('PORT') ?? '8080'),
      publicUrl: get('PUBLIC_URL')?.replaceAll(RegExp(r'/+$'), ''),
      googlePlacesApiKey: get('GOOGLE_PLACES_API_KEY'),
      smtp: smtpHost == null
          ? null
          : SmtpConfig(
              host: smtpHost,
              port: int.parse(get('SMTP_PORT') ?? '587'),
              username: get('SMTP_USER'),
              password: get('SMTP_PASSWORD'),
              ssl: get('SMTP_SSL') == 'true',
              login: loginUser == null ? null : (username: loginUser, password: loginPassword!),
            ),
      mailFrom: get('MAIL_FROM') ?? 'Lieblingsdöner <noreply@localhost>',
      webDir: get('WEB_DIR') ?? 'web',
      updatesDir: get('UPDATES_DIR') ?? '../updates',
      corsOrigin: get('CORS_ORIGIN'),
      appDownloadUrl: get('APP_DOWNLOAD_URL'),
      feedbackEmail: get('FEEDBACK_EMAIL'),
      signupOpen: get('SIGNUP_OPEN') == 'true',
      signupAllowlist: list('SIGNUP_ALLOWLIST'),
      adminEmails: list('ADMIN_EMAILS'),
      asc: switch ((get('ASC_KEY_ID'), get('ASC_ISSUER_ID'), _pem(get('ASC_KEY_P8')))) {
        (final keyId?, final issuerId?, final key?) =>
          AscConfig(keyId: keyId, issuerId: issuerId, privateKey: key, group: get('TESTFLIGHT_GROUP') ?? 'Erste Tester'),
        _ => null,
      },
      fcmServiceAccount: switch (get('FCM_SERVICE_ACCOUNT')) {
        final base64Json? => utf8.decode(base64.decode(base64Json)),
        null => null,
      },
      revision: get('APP_VERSION') ?? 'dev',
      minBuildIos: int.parse(get('MIN_BUILD_IOS') ?? '0'),
      minBuildAndroid: int.parse(get('MIN_BUILD_ANDROID') ?? '0'),
      reviewEmail: review ? reviewEmail : null,
      reviewCode: review ? reviewCode : null,
      oprf: switch (get('OPRF_KEY')) {
        final key? => OprfServer.fromHex(key),
        null => null,
      },
      sevenApiKey: get('SEVEN_API_KEY'),
      production: get('APP_ENV') == 'production',
    );
  }
}

class AscConfig {
  final String keyId;
  final String issuerId;

  /// The .p8 key as PEM.
  final String privateKey;

  /// External TestFlight group that gets the testers and every new build.
  final String group;

  const AscConfig({required this.keyId, required this.issuerId, required this.privateKey, this.group = 'Erste Tester'});
}

/// The .p8 key comes base64 encoded; a PEM pasted as is works too. Anything
/// else turns TestFlight off instead of stopping the server.
String? _pem(String? value) {
  if (value == null || value.contains('BEGIN PRIVATE KEY')) return value;
  try {
    return utf8.decode(base64.decode(value.replaceAll(RegExp(r'\s'), '')));
  } on FormatException {
    print('WARNING: ASC_KEY_P8 is neither base64 nor PEM — TestFlight stays off.');
    return null;
  }
}
