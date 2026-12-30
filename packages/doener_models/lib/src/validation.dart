/// Input rules enforced by the server and mirrored in the app's forms.
abstract final class Validation {
  static const displayNameMin = 2;
  static const displayNameMax = 60;
  static const reviewTextMax = 2000;
  static const reviewPhotoMaxBytes = 3 * 1024 * 1024;
  static const profilePhotoMaxBytes = 1024 * 1024;
  static const feedbackMin = 5;
  static const feedbackMax = 5000;
  static const shopNameMin = 2;
  static const reportNoteMax = 1000;

  /// What a Döner may cost, in cents.
  static const priceMin = 100;
  static const priceMax = 3000;

  /// New accounts get a placeholder name with this prefix until the user picks one.
  static const generatedNamePrefix = 'Döner-Fan-';

  static final _email = RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$');
  static final _generatedName = RegExp('^$generatedNamePrefix\\d+\$');

  static String normalizeEmail(String email) => email.trim().toLowerCase();

  static bool isValidEmail(String email) {
    final e = normalizeEmail(email);
    return e.length <= 254 && _email.hasMatch(e);
  }

  /// Returns a German error message, or null if the name is valid.
  static String? displayNameError(String name) {
    final trimmed = name.trim();
    if (trimmed.length < displayNameMin || trimmed.length > displayNameMax) {
      return '$displayNameMin bis $displayNameMax Zeichen.';
    }
    if (isGeneratedName(trimmed)) return 'Bitte wähle einen eigenen Namen.';
    return null;
  }

  /// True for the placeholder name a new account starts with.
  static bool isGeneratedName(String name) => _generatedName.hasMatch(name.trim());

  static bool isValidRating(double? value) => value == null || (value >= 1 && value <= 5 && value.halfStep == value);

  /// MIME type of a photo by its first bytes; null for anything but JPEG, PNG and WebP.
  static String? photoType(List<int> bytes) {
    bool at(int offset, List<int> magic) =>
        bytes.length >= offset + magic.length && [for (var i = 0; i < magic.length; i++) bytes[offset + i] == magic[i]].every((b) => b);
    if (at(0, const [0xff, 0xd8, 0xff])) return 'image/jpeg';
    if (at(0, const [0x89, 0x50, 0x4e, 0x47])) return 'image/png';
    if (at(0, 'RIFF'.codeUnits) && at(8, 'WEBP'.codeUnits)) return 'image/webp';
    return null;
  }

  /// Trims and turns empty strings into null.
  static String? clean(String? value) {
    final trimmed = value?.trim();
    return (trimmed == null || trimmed.isEmpty) ? null : trimmed;
  }
}

extension HalfStep on double {
  /// Ratings and the scores stored from them go in half steps.
  double get halfStep => (this * 2).round() / 2;
}
