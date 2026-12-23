import 'dart:convert';

/// Rejects ambiguous (duplicate) keys, deep nesting and excessive input before
/// the standard JSON decoder. From Imprint's agent boundary.
dynamic decodeStrictJson(String source, {int maxBytes = 8 * 1024 * 1024}) {
  if (source.length > maxBytes || utf8.encode(source).length > maxBytes) {
    throw const FormatException('JSON exceeds the input size limit.');
  }
  var position = 0;
  void space() {
    while (position < source.length && ' \r\n\t'.contains(source[position])) {
      position++;
    }
  }

  String quoted() {
    final start = position++;
    var escaped = false;
    while (position < source.length) {
      final c = source[position++];
      if (!escaped && c == '"') {
        return jsonDecode(source.substring(start, position)) as String;
      }
      if (!escaped && c == '\\') {
        escaped = true;
      } else {
        escaped = false;
      }
    }
    throw const FormatException('Unterminated JSON string.');
  }

  void value(int depth) {
    if (depth > 64) throw const FormatException('JSON is nested too deeply.');
    space();
    if (position >= source.length) {
      throw const FormatException('Incomplete JSON.');
    }
    final c = source[position];
    if (c == '"') {
      quoted();
      return;
    }
    if (c == '{' || c == '[') {
      position++;
      space();
      final end = c == '{' ? '}' : ']';
      final keys = <String>{};
      if (position < source.length && source[position] == end) {
        position++;
        return;
      }
      while (position < source.length) {
        space();
        if (c == '{') {
          if (position >= source.length || source[position] != '"') {
            throw const FormatException('Invalid JSON key.');
          }
          if (!keys.add(quoted())) {
            throw const FormatException('Duplicate JSON key.');
          }
          space();
          if (position >= source.length || source[position++] != ':') {
            throw const FormatException('Invalid JSON object.');
          }
        }
        value(depth + 1);
        space();
        if (position >= source.length) break;
        final delimiter = source[position++];
        if (delimiter == end) return;
        if (delimiter != ',') {
          throw const FormatException('Invalid JSON separator.');
        }
      }
      throw const FormatException('Incomplete JSON container.');
    }
    final start = position;
    while (position < source.length &&
        !',]} \r\n\t'.contains(source[position])) {
      position++;
    }
    if (start == position) throw const FormatException('Invalid JSON value.');
  }

  value(0);
  space();
  if (position != source.length) {
    throw const FormatException('Extra JSON content.');
  }
  return jsonDecode(source);
}
