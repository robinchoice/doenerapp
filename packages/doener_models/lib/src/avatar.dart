/// The app's own profile pictures. Every account starts with a random one
/// (default of `users.avatar`); the pictures are `app/assets/avatars/<name>.svg`.
enum Avatar {
  doener('Döner'),
  duerum('Dürüm'),
  spiess('Dönerspieß'),
  meister('Dönermann'),
  ayran('Ayran'),
  zwiebel('Zwiebel'),
  tomate('Tomate'),
  chili('Chili'),
  falafel('Falafel'),
  knoblauch('Knoblauch'),
  pommes('Pommes'),
  zeichen('Lieblingsdöner-Zeichen');

  final String label;
  const Avatar(this.label);

  /// Unknown pictures from a newer server show as [doener], so they can't break this build.
  static Avatar parse(Object? name) => values.asNameMap()[name] ?? doener;
}
