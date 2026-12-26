import 'dart:convert';
import 'dart:io';

import 'package:palimpsest_core/palimpsest_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// The engine, through the same binding the app uses.
final native = PalimpsestNative.load();

/// The files a test opened, for [closeOpened] to close after it.
final opened = <int>[];

void closeOpened() => tearDown(() {
  for (final doc in opened) {
    native.call('close', {'doc': doc});
  }
  opened.clear();
});

/// A folder for what the tests of one file write; see [removeFolder].
final tmp = Directory.systemTemp.createTempSync('palimpsest-test');

void removeFolder() => tearDownAll(() => tmp.deleteSync(recursive: true));

/// Where the made-up file [name] is.
String data(String name) {
  var dir = Directory.current.path;
  for (var i = 0; i < 4; i++) {
    final file = p.join(dir, 'testdata', name);
    if (File(file).existsSync()) return file;
    dir = p.dirname(dir);
  }
  throw StateError('testdata/$name not found');
}

/// Writes a file of one page at [path] with nothing but [lines] on it, each
/// so far from the page's left and lower edge, in letters every reader has.
/// No brackets that are round. A letter after `_` is an index, one after `^`
/// an exponent. [picture]: a grey one, by its left and lower edge, how wide
/// it is and how high. [links]: by their left, lower, right and upper edges.
/// [font]: one of the fourteen that every reader has.
void writePage(
  String path,
  List<(int, int, String)> lines, {
  (int, int, int, int)? picture,
  List<(int, int, int, int)> links = const [],
  String font = 'Helvetica',
}) {
  String shown(String text) => [
    for (final part in RegExp(r'([_^]?)([^_^]+)').allMatches(text))
      if (part[1] == '')
        '(${part[2]}) Tj'
      else ...[
        '/F1 7 Tf ${part[1] == '_' ? -1.5 : 3.6} Ts (${part[2]![0]}) Tj',
        '/F1 10 Tf 0 Ts (${part[2]!.substring(1)}) Tj',
      ],
  ].join(' ');
  final content = [
    for (final (x, y, text) in lines)
      'BT /F1 10 Tf 1 0 0 1 $x $y Tm ${shown(text)} ET',
    if (picture case (final x, final y, final wide, final high))
      'q $wide 0 0 $high $x $y cm /Im1 Do Q',
  ].join('\n');
  final annots = [
    for (final (x0, y0, x1, y1) in links)
      '<< /Type /Annot /Subtype /Link /Rect [$x0 $y0 $x1 $y1] '
          '/A << /S /URI /URI (http://example.com) >> >>',
  ].join(' ');
  _writeObjects(path, [
    '<< /Type /Catalog /Pages 2 0 R >>',
    '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 400 400] '
        '/Resources << /Font << /F1 5 0 R >> /XObject << /Im1 6 0 R >> >> '
        '/Contents 4 0 R /Annots [$annots] >>',
    '<< /Length ${content.length} >>\nstream\n$content\nendstream',
    '<< /Type /Font /Subtype /Type1 /BaseFont /$font >>',
    '<< /Type /XObject /Subtype /Image /Width 1 /Height 1 '
        '/ColorSpace /DeviceGray /BitsPerComponent 8 /Length 1 >>\n'
        'stream\n@\nendstream',
  ]);
}

/// Writes a file at [path] with one page of 400 by 400 points for each list
/// of [pages], with nothing but those lines on it (see [writePage] for how a
/// line is given; these have no indices or exponents).
void writePages(String path, List<List<(int, int, String)>> pages) =>
    writeContents(path, [
      for (final lines in pages)
        [
          for (final (x, y, text) in lines)
            'BT /F1 10 Tf 1 0 0 1 $x $y Tm ($text) Tj ET',
        ].join('\n'),
    ]);

/// Writes a file at [path] with a page of 400 by 400 points for each of
/// [contents], the content stream of a page. /F1 is Helvetica.
void writeContents(String path, List<String> contents) {
  final kids = [
    for (var i = 0; i < contents.length; i++) '${4 + 2 * i} 0 R',
  ].join(' ');
  _writeObjects(path, [
    '<< /Type /Catalog /Pages 2 0 R >>',
    '<< /Type /Pages /Kids [$kids] /Count ${contents.length} >>',
    '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
    for (final (i, content) in contents.indexed) ...[
      '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 400 400] '
          '/Resources << /Font << /F1 3 0 R >> >> /Contents ${5 + 2 * i} 0 R >>',
      '<< /Length ${content.length} >>\nstream\n$content\nendstream',
    ],
  ]);
}

/// Writes a PDF of [objects] at [path], numbered from 1; the first is the
/// catalog.
void _writeObjects(String path, List<String> objects) {
  final out = StringBuffer('%PDF-1.4\n');
  final at = <int>[];
  for (final (i, object) in objects.indexed) {
    at.add(out.length);
    out.write('${i + 1} 0 obj\n$object\nendobj\n');
  }
  final table = out.length;
  out.write('xref\n0 ${at.length + 1}\n0000000000 65535 f \n');
  for (final place in at) {
    out.write('${'$place'.padLeft(10, '0')} 00000 n \n');
  }
  out.write(
    'trailer\n<< /Size ${at.length + 1} /Root 1 0 R >>\n'
    'startxref\n$table\n%%EOF\n',
  );
  File(path).writeAsStringSync('$out', encoding: ascii);
}
