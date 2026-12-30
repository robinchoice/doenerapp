import 'package:doener_models/doener_models.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/api.dart';
import '../../core/app_data.dart';
import '../../core/session.dart';
import '../../ui/widgets.dart';
import '../profile/avatar_sheet.dart';
import '../social/invite.dart';

/// Logs in with a magic-link token (web: `/login?token=…`).
Future<void> completeLinkLogin(BuildContext context, String token, {String? inviteCode}) async {
  final session = context.read<Session>();
  final data = context.read<AppData>();
  try {
    final response = await session.verify(VerifyRequest(token: token, inviteCode: inviteCode));
    await data.onSignedIn(response.user.id);
    if (context.mounted) showMessage(context, 'Angemeldet als ${response.user.displayName}');
  } catch (e) {
    if (context.mounted) showMessage(context, e.toString());
  }
}

/// Without an account there is nothing to do in the app — this screen stands
/// in front of everything until the user is logged in.
class LoginScreen extends StatefulWidget {
  /// Code of the invite link that brought the user here, if any.
  final String? inviteCode;
  const LoginScreen({super.key, this.inviteCode});

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final _emailFocus = FocusNode();
  final _codeFocus = FocusNode();
  final _email = TextEditingController();
  final _code = TextEditingController();
  bool _codeSent = false;
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _emailFocus.dispose();
    _codeFocus.dispose();
    _email.dispose();
    _code.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } on OfflineException catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        if (_error != null) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) (_codeSent ? _codeFocus : _emailFocus).requestFocus();
          });
        }
      }
    }
  }

  Future<void> _sendCode() => _run(() async {
        if (!Validation.isValidEmail(_email.text)) throw const ApiException(400, 'Bitte gib eine gültige E-Mail ein.');
        await context.read<Session>().requestCode(Validation.normalizeEmail(_email.text), inviteCode: widget.inviteCode);
        setState(() => _codeSent = true);
      });

  // Once the session is set, the app moves on by itself — this screen disappears.
  Future<void> _verify() => _run(() async {
        final session = context.read<Session>();
        final data = context.read<AppData>();
        final response = await session.verify(VerifyRequest(
          email: Validation.normalizeEmail(_email.text),
          code: _code.text.trim(),
          inviteCode: widget.inviteCode,
        ));
        await data.onSignedIn(response.user.id);
      });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final expired = context.watch<Session>().expired;
    return Scaffold(
      bottomNavigationBar: const SafeArea(top: false, child: PleasanceFooter()),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: ListView(
              padding: const EdgeInsets.all(24),
              shrinkWrap: true,
              children: [
                const Center(child: BrandTile(size: 72)),
                const SizedBox(height: 20),
                if (widget.inviteCode != null) ...[
                  InviterBanner(code: widget.inviteCode!),
                  const SizedBox(height: 16),
                ],
                Text('Anmelden', style: theme.textTheme.headlineSmall, textAlign: TextAlign.center),
                const SizedBox(height: 8),
                Text(
                  _codeSent
                      ? 'Wir haben dir einen 6-stelligen Code geschickt. Du kannst auch einfach auf den Link in der Mail tippen.'
                      : expired
                          ? 'Deine Sitzung ist abgelaufen. Ungesendete Einträge bleiben gespeichert, bis du dich wieder anmeldest.'
                          : 'Mit dem Code per E-Mail meldest du dich an. Wenn du neu bist, erstellst du damit dein Konto.',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.outline),
                ),
                const SizedBox(height: 24),
                TextField(
                  controller: _email,
                  focusNode: _emailFocus,
                  enabled: !_codeSent && !_busy,
                  keyboardType: TextInputType.emailAddress,
                  autofillHints: const [AutofillHints.email],
                  autocorrect: false,
                  decoration: const InputDecoration(labelText: 'E-Mail', prefixIcon: Icon(Icons.mail_outline)),
                  onEditingComplete: _sendCode,
                ),
                if (_codeSent) ...[
                  const SizedBox(height: 12),
                  TextField(
                    controller: _code,
                    focusNode: _codeFocus,
                    enabled: !_busy,
                    autofocus: true,
                    keyboardType: TextInputType.number,
                    autofillHints: const [AutofillHints.oneTimeCode],
                    maxLength: 6,
                    decoration: const InputDecoration(labelText: 'Code', prefixIcon: Icon(Icons.pin_outlined)),
                    onEditingComplete: _verify,
                  ),
                ],
                if (_error != null) ...[
                  const SizedBox(height: 8),
                  Semantics(
                    liveRegion: true,
                    child: Text(_error!, style: TextStyle(color: theme.colorScheme.error), textAlign: TextAlign.center),
                  ),
                ],
                const SizedBox(height: 16),
                FilledButton(
                  onPressed: _busy ? null : (_codeSent ? _verify : _sendCode),
                  child: _busy
                      ? const SizedBox.square(dimension: 20, child: CircularProgressIndicator(strokeWidth: 2))
                      : Text(_codeSent ? 'Anmelden' : 'Code schicken'),
                ),
                if (_codeSent)
                  TextButton(
                    onPressed: _busy ? null : () => setState(() => _codeSent = false),
                    child: const Text('Andere E-Mail / neuen Code'),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Stands in front of the app while the account still has its generated name —
/// friends should see who checked in, not "Döner-Fan-4821".
class ChooseNameScreen extends StatefulWidget {
  const ChooseNameScreen({super.key});

  @override
  State<ChooseNameScreen> createState() => _ChooseNameScreenState();
}

class _ChooseNameScreenState extends State<ChooseNameScreen> {
  final _name = TextEditingController();
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final error = Validation.displayNameError(_name.text);
    if (error != null) return setState(() => _error = error);
    setState(() => _busy = true);
    try {
      await context.read<Session>().updateDisplayName(_name.text.trim());
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Wie heißt du?')),
        body: ListView(
          padding: const EdgeInsets.all(24),
          children: [
            const Center(child: OwnAvatar(radius: 48)),
            const SizedBox(height: 16),
            const Text('Unter diesem Namen sehen dich deine Kontakte, wenn du eincheckst.'),
            const SizedBox(height: 16),
            TextField(
              controller: _name,
              autofocus: true,
              maxLength: Validation.displayNameMax,
              decoration: InputDecoration(labelText: 'Anzeigename', errorText: _error),
              onSubmitted: (_) => _save(),
            ),
            FilledButton(onPressed: _busy ? null : _save, child: const Text('Weiter')),
          ],
        ),
      );
}
