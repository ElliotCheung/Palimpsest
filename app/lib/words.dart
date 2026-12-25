/// "1 change", "3 changes"; [many] for irregular plurals.
String plural(int n, String one, [String? many]) =>
    '$n ${n == 1 ? one : many ?? '${one}s'}';

/// What went wrong, as an assistant is told it: the message alone, without
/// the name that Dart puts before some.
String errorWords(Object error) => switch (error) {
  FormatException(:final message) => message,
  StateError(:final message) => message,
  _ => '$error',
};
