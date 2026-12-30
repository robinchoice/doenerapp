import 'dart:convert';
import 'dart:io';

import 'package:doener_models/doener_models.dart';

import '../client.dart';
import '../command.dart';
import 'auth.dart';

/// The own profile picture: one of the app's pictures or an own photo.
final avatar = Command(
  help: [
    ('avatar', 'Zeigt das eigene Profilbild'),
    ('avatar --icon <name>', 'Nimmt ein Bild der App: ${Avatar.values.map((a) => a.name).join(', ')}'),
    ('avatar --photo <datei>', 'Nimmt ein eigenes Foto (JPEG, PNG oder WebP bis 1 MB)'),
  ],
  options: (parser) => parser
    ..addOption('icon', allowed: Avatar.values.map((a) => a.name))
    ..addOption('photo'),
  run: (ctx) async {
    var user = await currentUser(ctx);
    final icon = ctx.args.option('icon');
    final photo = ctx.args.option('photo');
    if (icon != null && photo != null) throw const Failure('Entweder --icon oder --photo.', Exit.usage);
    if (icon != null || photo != null) {
      final String? photoBase64;
      try {
        photoBase64 = photo == null ? null : base64.encode(await File(photo).readAsBytes());
      } on FileSystemException {
        throw Failure('$photo lässt sich nicht lesen.', Exit.usage);
      }
      final change = UpdateMeRequest(avatar: icon == null ? null : Avatar.values.byName(icon), photoBase64: photoBase64);
      user = parse(await ctx.api.patch('/users/me', change.toJson()), AccountDto.fromJson);
    }
    return (
      data: {'avatar': user.avatar.name, 'photoId': user.photoId},
      text: 'Profilbild: ${user.photoId == null ? user.avatar.label : 'eigenes Foto'}',
    );
  },
);
