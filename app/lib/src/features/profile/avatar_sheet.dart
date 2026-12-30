import 'dart:convert';

import 'package:doener_models/doener_models.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:provider/provider.dart';

import '../../core/session.dart';
import '../../ui/avatar.dart';
import '../../ui/widgets.dart';

/// The own profile picture; a tap opens [AvatarSheet].
class OwnAvatar extends StatelessWidget {
  final double radius;
  const OwnAvatar({super.key, this.radius = 36});

  @override
  Widget build(BuildContext context) {
    final user = context.watch<Session>().user;
    if (user == null) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      label: 'Profilbild ändern',
      child: Tooltip(
        message: 'Profilbild ändern',
        excludeFromSemantics: true,
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: () => showAppSheet(context, (_) => const AvatarSheet()),
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              AvatarView(user, radius: radius),
              Positioned(
                right: -2,
                bottom: -2,
                child: Container(
                  padding: const EdgeInsets.all(5),
                  decoration: BoxDecoration(color: scheme.primary, shape: BoxShape.circle, border: Border.all(color: scheme.surface, width: 2)),
                  child: Icon(Icons.edit, size: 13, color: scheme.onPrimary),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Picks one of the app's pictures or an own photo. A tap applies right away.
class AvatarSheet extends StatefulWidget {
  const AvatarSheet({super.key});

  @override
  State<AvatarSheet> createState() => _AvatarSheetState();
}

class _AvatarSheetState extends State<AvatarSheet> {
  bool _busy = false;
  String? _error;

  Future<void> _save(UpdateMeRequest change) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await context.read<Session>().updateSettings(change);
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _pickPhoto(ImageSource source) async {
    final file = await ImagePicker().pickImage(
      source: source,
      maxWidth: 512,
      maxHeight: 512,
      imageQuality: 85,
      preferredCameraDevice: CameraDevice.front,
    );
    if (file == null) return;
    final bytes = await file.readAsBytes();
    if (!mounted) return;
    if (Validation.photoType(bytes) == null) {
      setState(() => _error = 'Das Foto muss ein JPEG, PNG oder WebP sein.');
    } else if (bytes.length > Validation.profilePhotoMaxBytes) {
      setState(() => _error = 'Das Foto ist zu groß.');
    } else {
      await _save(UpdateMeRequest(photoBase64: base64.encode(bytes)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final user = context.watch<Session>().user;
    if (user == null) return const SizedBox.shrink();
    return ListView(
      shrinkWrap: true,
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
      children: [
        Text('Dein Profilbild', style: theme.textTheme.titleLarge),
        const SizedBox(height: 4),
        Text('Alle in der App sehen es neben deinem Namen.', style: TextStyle(color: theme.colorScheme.outline)),
        const SizedBox(height: 16),
        Center(
          child: Stack(
            alignment: Alignment.center,
            children: [
              AvatarView(user, radius: 52),
              if (_busy) const SizedBox.square(dimension: 112, child: CircularProgressIndicator(strokeWidth: 3)),
            ],
          ),
        ),
        if (_error != null) ...[
          const SizedBox(height: 8),
          Text(_error!, textAlign: TextAlign.center, style: TextStyle(color: theme.colorScheme.error)),
        ],
        const SizedBox(height: 16),
        Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: GridView.count(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              crossAxisCount: 4,
              mainAxisSpacing: 10,
              crossAxisSpacing: 10,
              children: [for (final avatar in Avatar.values) _choice(avatar, selected: user.photoId == null && user.avatar == avatar)],
            ),
          ),
        ),
        const SizedBox(height: 16),
        Row(
          children: [
            if (!kIsWeb) ...[
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _busy ? null : () => _pickPhoto(ImageSource.camera),
                  icon: const Icon(Icons.photo_camera_outlined),
                  label: const Text('Foto machen'),
                ),
              ),
              const SizedBox(width: 8),
            ],
            Expanded(
              child: OutlinedButton.icon(
                onPressed: _busy ? null : () => _pickPhoto(ImageSource.gallery),
                icon: const Icon(Icons.photo_library_outlined),
                label: const Text(kIsWeb ? 'Eigenes Foto' : 'Aus Galerie'),
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _choice(Avatar avatar, {required bool selected}) => Semantics(
        button: true,
        selected: selected,
        label: avatar.label,
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: _busy || selected ? null : () => _save(UpdateMeRequest(avatar: avatar)),
          child: Container(
            padding: const EdgeInsets.all(4),
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(color: selected ? context.accent : Colors.transparent, width: 3),
            ),
            child: ClipOval(child: AvatarIcon(avatar)),
          ),
        ),
      );
}
