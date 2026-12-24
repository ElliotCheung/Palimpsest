// Text that runs through blocks the person linked. Through the same binding
// the app uses (see engine_test.dart for what it needs).
import 'dart:io';

import 'package:palimpsest_core/palimpsest_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support.dart';

void main() {
  late PalimpsestNative native;
  late Directory tmp;
  var doc = 0;

  const fox =
      'One quick brown fox jumps over the lazy dog while seven wizards quietly '
      'fix the broken lamps of an old harbour town before the winter sets in.';

  setUpAll(() {
    native = PalimpsestNative.load();
    tmp = Directory.systemTemp.createTempSync('palimpsest-blocks');
  });
  tearDownAll(() => tmp.deleteSync(recursive: true));

  Map<String, dynamic> ask(String op, Map<String, dynamic> args) =>
      native.call(op, {'doc': doc, ...args});

  void open(String path) =>
      doc = native.call('open', {'path': path})['doc'] as int;

  setUp(() {
    final file = p.join(
      tmp.path,
      '${DateTime.now().microsecondsSinceEpoch}.pdf',
    );
    File(data('book.pdf')).copySync(file);
    open(file);
  });
  tearDown(() => native.call('close', {'doc': doc}));

  int put(int page, String text, double x, double y, double width) =>
      ask('insertText', {
            'page': page,
            'text': text,
            'x': x,
            'y': y,
            'width': width,
            'size': 11,
          })['line']
          as int;

  PageModel read(int page) =>
      PageModel.fromJson(ask('model', {'page': page, 'carets': true}));

  int lineOf(int page, String words) =>
      read(page).lines.firstWhere((l) => l.text.startsWith(words)).line;

  PagePara para(int page, int line) => PagePara.fromJson(
    ask('paragraph', {'page': page, 'line': line})['para'] as Json,
  );

  /// What each of its blocks says, one text for each.
  List<String> said(PagePara para) => [
    for (var k = 0; k < para.parts.length; k++)
      (() {
        final (from, to) = para.linesOf(k);
        return para.text
            .substring(para.at[from], para.at[to - 1] + para.len[to - 1])
            .trim();
      })(),
  ];

  PagePara chain(int page, int line, Map<String, dynamic> to) =>
      PagePara.fromJson(
        ask('chain', {'page': page, 'line': line, 'to': to})['para'] as Json,
      );

  PagePara type(int page, int line, String text) {
    final r = ask('type', {'page': page, 'line': line, 'text': text});
    final now = PagePara.fromJson(r['para'] as Json);
    return para(now.pages.first, now.lines.first);
  }

  test('text that is added with a width is a block of that width', () {
    // Its first line is shorter than the next word would let it be read.
    final line = put(
      0,
      'Meanwhile the baker opens early and sells warm bread to everybody.',
      320,
      300,
      130,
    );
    final block = para(0, line);
    expect(block.lines.length, greaterThan(2));
    expect(block.parts.single.box.width, closeTo(130, 0.1));
    expect(block.text, endsWith('to everybody.'));
  });

  test('words move from one linked block to the next, and back', () {
    put(0, fox, 60, 300, 170);
    put(0, 'Meanwhile the baker opens early.', 320, 260, 130);
    final linked = chain(0, lineOf(0, 'One quick'), {
      'page': 0,
      'line': lineOf(0, 'Meanwhile'),
    });
    expect([for (final p in linked.parts) p.linked], [false, true]);
    expect(said(linked), [fox, 'Meanwhile the baker opens early.']);
    final first = linked.parts.first.box, second = linked.parts.last.box;

    // Longer: the first stays as high as it is, the second takes the rest.
    final at = linked.text.indexOf('quietly');
    final longer = type(
      linked.pages.first,
      linked.lines.first,
      linked.text.replaceRange(at, at, 'very carefully and with patience '),
    );
    expect(longer.parts.first.box.bottom, closeTo(first.bottom, 0.1));
    expect(longer.parts.last.box.top, closeTo(second.top, 0.1));
    expect(said(longer).last, contains('sets in. Meanwhile'));

    // And back again.
    final back = type(longer.pages.first, longer.lines.first, linked.text);
    expect(back.text, linked.text);
    expect(back.parts.first.box.bottom, closeTo(first.bottom, 0.1));

    // Two texts again: no word moves.
    final before = [for (final l in read(0).lines) l.text];
    ask('unchain', {'page': 0, 'line': back.lines.first, 'from': 'next'});
    expect([for (final l in read(0).lines) l.text], before);
    expect(para(0, back.lines.first).parts, hasLength(1));
  });

  test('a block goes on at an empty place, and on another page', () {
    put(0, fox, 60, 300, 170);
    var line = lineOf(0, 'One quick');
    final two = chain(0, line, {
      'page': 0,
      'x': 320.0,
      'y': 420.0,
      'width': 120.0,
      'height': 28.0,
    });
    expect(two.text, fox);
    expect(two.parts.last.box.left, closeTo(320, 0.1));
    expect(two.parts.last.box.width, closeTo(120, 0.1));
    final three = chain(0, two.lines.last, {
      'page': 2,
      'x': 80.0,
      'y': 300.0,
      'width': 200.0,
    });
    expect([for (final p in three.parts) p.page], [0, 0, 2]);
    expect(three.text, fox);

    // Typed in the first, words reach the page after the next; and the file
    // remembers all of it.
    final typed = type(0, three.lines.first, 'Look. $fox And so on it goes.');
    expect(typed.parts.last.page, 2);
    expect(said(typed).last, endsWith('And so on it goes.'));
    final file = p.join(tmp.path, 'kept.pdf');
    ask('save', {'path': file});
    native.call('close', {'doc': doc});
    open(file);
    final again = para(2, lineOf(2, said(typed).last.split(' ').first));
    expect(said(again), said(typed));
  });

  test('what cannot be linked is refused, and nothing changes', () {
    put(0, fox, 60, 300, 170);
    put(0, 'Small print of another size.', 320, 260, 130);
    ask('insertText', {
      'page': 0,
      'text': 'A title',
      'x': 320.0,
      'y': 500.0,
      'size': 24.0,
      'width': 200.0,
    });
    Matcher refused(String why) => throwsA(
      isA<EngineError>().having((e) => e.message, 'why', contains(why)),
    );
    final before = [for (final l in read(0).lines) l.text];
    final own = lineOf(0, 'One quick');
    expect(
      () => chain(0, own, {'page': 0, 'line': own + 1}),
      refused('the same text'),
    );
    expect(
      () => chain(0, own, {'page': 0, 'line': lineOf(0, 'A title')}),
      refused('different sizes'),
    );
    put(2, fox, 60, 300, 170);
    expect(
      () => chain(2, lineOf(2, 'One quick'), {'page': 0, 'line': own}),
      refused('after it'),
    );
    expect(
      () => ask('unchain', {'page': 0, 'line': own}),
      refused('not linked'),
    );
    expect([for (final l in read(0).lines) l.text], before);
  });

  test('text that gets too short leaves the last block out, and says so', () {
    put(0, fox, 60, 300, 170);
    final two = chain(0, lineOf(0, 'One quick'), {
      'page': 0,
      'x': 320.0,
      'y': 420.0,
      'width': 120.0,
    });
    final r = ask('type', {
      'page': 0,
      'line': two.lines.first,
      'text': 'One quick brown fox sleeps.',
    });
    expect(r['note'], contains('linked blocks'));
    ask('undo', {});
    expect(para(0, two.lines.first).parts, hasLength(2));
  });
}
