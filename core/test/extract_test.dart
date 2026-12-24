// What can be taken out of a page: its tables. And the contents made in one
// go. Through the same binding the app uses (see engine_test.dart for what it
// needs), on made-up files.
import 'package:palimpsest_core/palimpsest_core.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  late PalimpsestNative native;
  final opened = <int>[];
  setUpAll(() => native = PalimpsestNative.load());
  tearDown(() {
    for (final doc in opened) {
      native.call('close', {'doc': doc});
    }
    opened.clear();
  });

  int open(String name) {
    final doc = native.call('open', {'path': data(name)})['doc'] as int;
    opened.add(doc);
    return doc;
  }

  List<PageTable> tables(int doc, int page) => [
    for (final t
        in native.call('tables', {'doc': doc, 'page': page})['tables'] as List)
      PageTable.fromJson(t as Map<String, dynamic>),
  ];

  group('tables', () {
    test('one with a grid keeps its empty cells and its long ones', () {
      final found = tables(open('tables.pdf'), 0);
      expect(found, hasLength(3));
      expect(found[0].rows, [
        ['Day', 'Buyer', 'Sacks', 'Price'],
        ['Monday', 'The baker at the bridge', '12', '48.00'],
        ['Tuesday', 'Widow Farrow', '3', '12.00'],
        ['Wednesday', '', '0', '0.00'],
        ['Thursday', 'The inn, for the feast of the harvest', '20', '76.50'],
      ]);
      expect(found[0].box.contains(200, 150), isTrue);
    });

    test('one with three rules, and one with none, come row by row', () {
      final found = tables(open('tables.pdf'), 0);
      expect(found[1].rows.first, [
        'Station',
        'Depth (m)',
        'Level (m)',
        'Error (%)',
      ]);
      expect(found[1].rows, hasLength(5));
      expect(found[2].rows, [
        ['Grain', '1901', '1902'],
        ['Wheat', '410', '395'],
        ['Rye', '120', '144'],
        ['Barley', '88', '91'],
        ['Oats', '64', '70'],
      ]);
    });

    test('columns of prose, lists and formulas are none', () {
      expect(tables(open('tables.pdf'), 1), isEmpty);
      for (final name in [
        'journal.pdf',
        'two-columns.pdf',
        'list.pdf',
        'links.pdf',
        'latex.pdf',
        'xelatex-cjk.pdf',
        'book.pdf',
      ]) {
        final doc = open(name);
        final pages = native.call('info', {'doc': doc})['pages'] as int;
        for (var i = 0; i < pages; i++) {
          expect(tables(doc, i), isEmpty, reason: '$name, page ${i + 1}');
        }
      }
    });
  });

  group('the contents made in one go', () {
    List<(int, String)> listed(int doc) {
      final out = <(int, String)>[];
      void look(List<dynamic> items, int level) {
        for (final o in items.cast<Map<String, dynamic>>()) {
          out.add((level, o['title'] as String));
          look(o['children'] as List? ?? const [], level + 1);
        }
      }

      look(native.call('outline', {'doc': doc})['outline'] as List, 1);
      return out;
    }

    Map<String, dynamic> entry(String title, int level) => {
      'title': title,
      'level': level,
      'to': {'page': 0, 'y': 100},
    };

    test('each stands under the last one above it, as one step', () {
      final doc = open('journal.pdf');
      native.call('editContents', {
        'doc': doc,
        'list': [
          entry('One', 1),
          entry('One a', 2),
          entry('Deep', 3),
          entry('One b', 2),
          entry('Two', 1),
          entry('Too deep', 4),
        ],
      });
      expect(listed(doc), [
        (1, 'One'),
        (2, 'One a'),
        (3, 'Deep'),
        (2, 'One b'),
        (1, 'Two'),
        (2, 'Too deep'),
      ]);
      expect(native.call('history', {'doc': doc})['steps'], hasLength(1));
      native.call('undo', {'doc': doc});
      expect(listed(doc), isEmpty);
    });

    test('they follow what is there, or take its place', () {
      final doc = open('latex.pdf');
      final was = listed(doc);
      native.call('editContents', {
        'doc': doc,
        'list': [entry('More', 1)],
      });
      expect(listed(doc), [...was, (1, 'More')]);
      native.call('editContents', {
        'doc': doc,
        'anew': true,
        'list': [entry('Only', 1)],
      });
      expect(listed(doc), [(1, 'Only')]);
    });

    test('one that cannot be made leaves all as it was', () {
      final doc = open('latex.pdf');
      final was = listed(doc);
      expect(
        () => native.call('editContents', {
          'doc': doc,
          'anew': true,
          'list': [entry('Good', 1), entry('  ', 1)],
        }),
        throwsA(isA<EngineError>()),
      );
      expect(listed(doc), was);
      expect(native.call('info', {'doc': doc})['changed'], isFalse);
    });
  });
}
