import 'package:doener_models/doener_models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:provider/provider.dart';

import '../core/session.dart';

/// The profile picture of [user]: their photo, without one their icon. It
/// always stands next to the name, so screen readers skip it.
class AvatarView extends StatelessWidget {
  final UserDto user;
  final double radius;
  const AvatarView(this.user, {super.key, this.radius = 20});

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
        child: ClipOval(
          child: SizedBox.square(
            dimension: radius * 2,
            child: user.photoId == null
                ? AvatarIcon(user.avatar)
                : ColoredBox(
                    color: Theme.of(context).colorScheme.surfaceContainerHighest,
                    child: Image.network(
                      '${context.read<Session>().apiBase}/photos/${user.photoId}',
                      fit: BoxFit.cover,
                      errorBuilder: (_, _, _) => AvatarIcon(user.avatar),
                    ),
                  ),
          ),
        ),
      );
}

/// One picture of the app's collection, square.
class AvatarIcon extends StatelessWidget {
  final Avatar avatar;
  const AvatarIcon(this.avatar, {super.key});

  @override
  Widget build(BuildContext context) => SvgPicture.asset('assets/avatars/${avatar.name}.svg', excludeFromSemantics: true);
}
