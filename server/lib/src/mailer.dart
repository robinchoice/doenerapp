import 'dart:convert';
import 'dart:math';

import 'package:mailer/mailer.dart' as m;
import 'package:mailer/smtp_server.dart';

import 'config.dart';

typedef MailAttachment = ({String fileName, String contentType, List<int> bytes});

abstract interface class Mailer {
  Future<void> send({
    required String to,
    required String subject,
    required String text,
    bool requestedLogin = false,
    String? replyTo,
    MailAttachment? attachment,
    String? html,
    Map<String, String> headers = const {},
  });
}

class SmtpMailer implements Mailer {
  static final _random = Random.secure();
  final SmtpConfig _config;
  final String _from;
  final Future<void> Function(m.Message, SmtpServer, {Duration? timeout}) deliver;

  SmtpMailer(this._config, this._from, {this.deliver = m.send});

  @override
  Future<void> send({
    required String to,
    required String subject,
    required String text,
    bool requestedLogin = false,
    String? replyTo,
    MailAttachment? attachment,
    String? html,
    Map<String, String> headers = const {},
  }) async {
    final login = requestedLogin ? _config.login : null;
    final server = SmtpServer(
      _config.host,
      port: _config.port,
      username: login?.username ?? _config.username,
      password: login?.password ?? _config.password,
      ssl: _config.ssl,
    );
    final message = m.Message()
      ..from = login == null ? _parseAddress(_from) : m.Address(login.username, 'Lieblingsdöner')
      ..recipients.add(to)
      ..subject = subject
      ..text = text
      ..html = html;
    final id = base64Url.encode(List.generate(18, (_) => _random.nextInt(256)));
    final domain = message.fromAsAddress.encodedAddress.split('@').last;
    message.headers.addAll(headers);
    message.headers.removeWhere((name, _) => name.toLowerCase() == 'message-id');
    message.headers['Message-ID'] = '<$id@$domain>';
    if (replyTo != null) message.headers['Reply-To'] = replyTo;
    if (attachment != null) {
      message.attachments.add(
        m.StreamAttachment(Stream.value(attachment.bytes), attachment.contentType, fileName: attachment.fileName),
      );
    }
    // Each SMTP step waits 60 s by default; a hanging server would hold up the request and the shutdown.
    await deliver(message, server, timeout: const Duration(seconds: 10));
  }

  /// Accepts `Name <mail@host>` or a bare address.
  static m.Address _parseAddress(String value) {
    final match = RegExp(r'^(.*)<(.+)>$').firstMatch(value.trim());
    if (match == null) return m.Address(value.trim());
    return m.Address(match.group(2)!.trim(), match.group(1)!.trim());
  }
}

/// Development fallback when no SMTP server is configured: prints the mail.
class LogMailer implements Mailer {
  @override
  Future<void> send({
    required String to,
    required String subject,
    required String text,
    bool requestedLogin = false,
    String? replyTo,
    MailAttachment? attachment,
    String? html,
    Map<String, String> headers = const {},
  }) async {
    print('--- mail to $to${replyTo == null ? '' : ' (reply to $replyTo)'}: $subject\n$text');
    if (attachment != null) print('[attachment ${attachment.fileName}, ${attachment.contentType}, ${attachment.bytes.length} bytes]');
    print('---');
  }
}
