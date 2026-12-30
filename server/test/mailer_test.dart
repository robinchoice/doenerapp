import 'package:doener_server/doener_server.dart';
import 'package:mailer/mailer.dart';
import 'package:mailer/smtp_server.dart';
import 'package:test/test.dart';

void main() {
  const env = {
    'SMTP_HOST': 'smtp.example.org',
    'SMTP_PORT': '465',
    'SMTP_SSL': 'true',
    'SMTP_USER': 'default@example.org',
    'SMTP_PASSWORD': 'default-test',
    'MAIL_FROM': 'Team <news@sender.test>',
  };
  final sent = <(Message, SmtpServer)>[];
  SmtpMailer mailer(Map<String, String> settings) {
    final config = Config.fromEnvironment(settings);
    return SmtpMailer(config.smtp!, config.mailFrom, deliver: (message, server, {timeout}) async {
      sent.add((message, server));
    });
  }

  setUp(sent.clear);

  const login = {'LOGIN_SMTP_USER': 'login@auth.test', 'LOGIN_SMTP_PASSWORD': 'login-test'};

  test('only requested logins use the optional account and sender', () async {
    final smtp = mailer({...env, ...login});
    for (final (sender, requested) in [(smtp, true), (smtp, false), (mailer(env), true)]) {
      await sender.send(to: 'recipient@example.org', subject: 'Test', text: 'Test', requestedLogin: requested);
    }
    for (final (_, server) in sent) {
      expect((server.host, server.port, server.ssl, server.allowInsecure), ('smtp.example.org', 465, true, false));
    }
    final (message, server) = sent.first;
    expect((server.username, server.password), ('login@auth.test', 'login-test'));
    expect(message.fromAsAddress.toString(), 'Lieblingsdöner <login@auth.test>');
    expect(message.headers['Message-ID'], endsWith('@auth.test>'));
    for (final (message, server) in sent.skip(1)) {
      expect((server.username, server.password), ('default@example.org', 'default-test'));
      expect(message.fromAsAddress.toString(), env['MAIL_FROM']);
      expect(message.headers['Message-ID'], endsWith('@sender.test>'));
    }
  });

  test('login SMTP needs a host, a bare sender address and its matching password', () {
    for (final settings in [
      {...env, 'LOGIN_SMTP_USER': 'login@auth.test'},
      {...env, ...login, 'LOGIN_SMTP_USER': '  '},
      {...env, ...login, 'LOGIN_SMTP_USER': 'Team <login@auth.test>'},
      login,
    ]) {
      expect(() => Config.fromEnvironment(settings), throwsStateError);
    }
  });

  test('regression: SMTP mail lacks a unique Message-ID from the sender domain', () async {
    final smtp = mailer(env);
    for (final extra in [<String, String>{}, {'message-ID': '<old@example.org>', 'Message-ID': 'duplicate'}]) {
      await smtp.send(
        to: 'recipient@example.org',
        subject: 'Test',
        text: 'Test',
        replyTo: 'reply@example.org',
        headers: {...extra, 'List-Unsubscribe': '<https://example.org/unsubscribe>'},
      );
    }
    final ids = <String>{};
    for (final (message, _) in sent) {
      final headers = message.headers;
      final id = headers.entries.singleWhere((e) => e.key.toLowerCase() == 'message-id').value as String;
      expect(id, matches(RegExp(r'^<[A-Za-z0-9_-]{24}@sender\.test>$')));
      ids.add(id);
      expect(headers['Reply-To'], 'reply@example.org');
      expect(headers['List-Unsubscribe'], '<https://example.org/unsubscribe>');
    }
    expect(ids, hasLength(2));
  });
}
