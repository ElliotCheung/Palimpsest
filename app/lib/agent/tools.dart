import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:palimpsest_core/palimpsest_core.dart';
import 'package:path/path.dart' as p;

import '../findings.dart';
import '../session.dart';
import 'contract.dart';

part 'taking.dart';

/// What an assistant may do with the open file. It reads through the same
/// session the window uses, and every change it sends becomes a
/// [Suggestion]: nothing in the file changes until the person accepts it.
class DocTools {
  final DocSession session;

  /// The assistant's name, as the person sees it.
  final String author;

  /// Whether the person shares pictures of the pages.
  final bool pictures;

  DocTools(this.session, {required this.author, required this.pictures});

  Future<Json> call(String tool, Json args) => switch (tool) {
    'palimpsest_status' => Future.value(status()),
    'palimpsest_read' => read(args),
    'palimpsest_search' => search(args),
    'palimpsest_page' => page(args),
    'palimpsest_extract' => extract(args),
    'palimpsest_give' => give(args),
    'palimpsest_edit' => edit(args),
    'palimpsest_undo' => Future.value(undo(args)),
    'palimpsest_show' => Future.value(show(args)),
    'palimpsest_save' => save(args),
    _ => throw FormatException('Unknown tool $tool.'),
  };

  void _unlocked() {
    if (session.locked) {
      throw StateError(
        'This file is locked. The person types its password in the Palimpsest window; do not ask them to tell it to you. palimpsest_wait reports kind document when it is open.',
      );
    }
  }

  /// The page an assistant named (from 1), or the one on screen, from 0.
  int _pageOf(Json args, {String key = 'page'}) {
    if (args['onScreen'] == true) return session.page;
    final page = args[key];
    if (page is! int) return session.page;
    if (page < 1 || page > session.pageCount) {
      throw StateError(
        'There is no page $page: the file has ${session.pageCount} ${session.pageCount == 1 ? 'page' : 'pages'}.',
      );
    }
    return page - 1;
  }

  Json _suggestionJson(Suggestion s) => {
    'suggestion': s.id,
    'page': s.page + 1,
    'kind': s.kind,
    'summary': s.summary,
    'status': s.state.name,
    'note': ?s.note,
  };

  Json status() {
    final info = session.info;
    final picked = session.picked;
    return {
      'document': {
        'name': session.name,
        'path': session.path,
        'title': ?(info.title.isEmpty ? null : info.title),
        'locked': info.locked,
        if (!info.locked) ...{
          'pages': info.pages,
          'producer': ?(info.producer.isEmpty ? null : info.producer),
          'protected': info.encrypted,
          if (info.encrypted) ...{
            'encryption': info.encryption,
            'ownerAllows': {
              'changes': info.mayChange,
              'comments': info.mayComment,
              'contents': info.mayArrange,
              'copyingText': info.mayCopy,
              'fillingForm': info.mayFill,
            },
          },
          'formFields': info.fields,
          'unsavedChanges': session.changed,
        },
      },
      if (info.locked)
        'notice':
            'The file is locked. The person types its password in the window; palimpsest_wait reports kind document when it is open.',
      if (!info.locked) ...{
        'onScreen': session.page + 1,
        'tool': session.tool.name,
        'picked': switch (picked) {
          PickedLine(:final page, :final line) => {
            'page': page + 1,
            'line': line.line,
            if (info.mayCopy) 'text': line.text,
          },
          PickedBlock(:final page, :final lines) => {
            'page': page + 1,
            'lines': [for (final l in lines) l.line],
          },
          PickedDrawing(:final page, :final drawing) => {
            'page': page + 1,
            'drawing': drawing.drawing,
          },
          PickedSeveral(:final page, :final lines, :final drawings) => {
            'page': page + 1,
            'lines': [for (final l in lines) l.line],
            'drawings': [for (final d in drawings) d.drawing],
          },
          PickedText(:final page, :final text) => {
            'page': page + 1,
            'selectedText': info.mayCopy ? _cut(text, 2000) : null,
          },
          PickedField(:final page, :final field) => {
            'page': page + 1,
            'field': field.name,
          },
          PickedComment(:final page, :final comment) => {
            'page': page + 1,
            'comment': comment.kind,
            'says': _cut(comment.text, 2000),
          },
          null => null,
        },
        'suggestions': [
          for (final s in session.suggestions)
            if (s.by == author && s.waiting) _suggestionJson(s),
        ],
        if (session.findings.any((f) => f.by == author))
          'given': [
            for (final f in session.findings)
              if (f.by == author) {'finding': f.id, 'title': f.title},
          ],
        'pictures': pictures ? 'shared' : 'not shared',
      },
    };
  }

  static String _cut(String text, int most) =>
      text.length <= most ? text : '${text.substring(0, most)}…';

  void _mayRead() {
    _unlocked();
    if (!session.info.mayCopy) {
      throw StateError(
        'The owner of this file does not allow its text to be copied out, so Palimpsest does not hand it to an assistant. The person can enter the owner password in the window (File facts) to lift that. Do not look for another way to read it.',
      );
    }
  }

  Future<Json> read(Json args) async {
    _mayRead();
    if (args['outline'] == true) {
      Json item(OutlineItem o) => {
        'title': o.title,
        if (o.entry > 0) 'entry': o.entry,
        if (o.page >= 0) 'page': o.page + 1,
        if (o.children.isNotEmpty)
          'children': [for (final c in o.children) item(c)],
      };
      final outline = await session.outline();
      return {
        'outline': [for (final o in outline) item(o)],
        if (outline.isEmpty) 'notice': 'This file has no table of contents.',
      };
    }
    if (args['comments'] == true) return commentsOf();
    final first = _pageOf(args);
    final count = args['count'] as int? ?? 1;
    final pages = <Json>[];
    var size = 0;
    var truncated = false;
    for (var i = first; i < math.min(first + count, session.pageCount); i++) {
      final text = await session.pageText(i);
      final model = await session.model(i);
      await session.extras(i);
      final (w, h) = session.info.sizes[i];
      final page = <String, dynamic>{
        'page': i + 1,
        'revision': model.revision,
        'size': [w, h],
        'text': text['text'],
        'lines': [
          for (final l in model.lines)
            {
              'line': l.line,
              'text': l.text,
              if (!l.editable) 'editable': false,
              if (l.why != null) 'why': l.why,
            },
        ],
        // Lines that read on from one to the next: a change to one of them
        // can be made to the paragraph as a whole.
        if (model.paras.any((p) => p.lines.length > 1))
          'paragraphs': [
            for (final p in model.paras)
              if (p.lines.length > 1)
                {'lines': p.lines, if (!p.wraps) 'wraps': false},
          ],
        if (model.drawings.isNotEmpty)
          'drawings': [
            for (final d in model.drawings)
              {
                'drawing': d.drawing,
                'kind': d.kind,
                'box': d.quad.bounds.toJson(),
              },
          ],
        if (session.fieldsNow(i).isNotEmpty)
          'fields': [
            for (final f in session.fieldsNow(i))
              {..._fieldJson(f), ..._nthOf(session.fieldsNow(i), f)},
          ],
        if (session.commentsNow(i).isNotEmpty)
          'comments': [
            for (final c in session.commentsNow(i)) _Taking._commentJson(c),
          ],
        if (session.linksNow(i).isNotEmpty)
          'links': [for (final l in session.linksNow(i)) _Taking._linkJson(l)],
        if (session.waiting.any((s) => s.page == i))
          'suggestions': [
            for (final s in session.waiting)
              if (s.page == i) _suggestionJson(s),
          ],
      };
      final length = jsonEncode(page).length;
      if (pages.isNotEmpty && size + length > agentResultLimit) {
        truncated = true;
        break;
      }
      size += length;
      pages.add(page);
    }
    return {
      'document': session.name,
      'pages': pages,
      if (truncated)
        'notice':
            'Only ${pages.length} of the pages asked for fit in one answer. Read on from page ${first + pages.length + 1}.',
      if (pages.isNotEmpty &&
          pages.every((page) => (page['lines'] as List).isEmpty))
        'hint':
            'No text was found on ${pages.length == 1 ? 'this page' : 'these pages'}: it may be a scan. palimpsest_page shows it as a picture.',
    };
  }

  /// Which of several fields of one name [f] is: the buttons of a group share
  /// theirs.
  static Json _nthOf(List<PdfField> all, PdfField f) {
    final same = [
      for (final o in all)
        if (o.name == f.name) o,
    ];
    return same.length < 2 ? const {} : {'nth': same.indexOf(f)};
  }

  Json _fieldJson(PdfField f) => {
    'field': f.name,
    'kind': f.type,
    if (f.label.isNotEmpty && f.label != f.name) 'label': f.label,
    if (f.type == 'checkbox' || f.type == 'radio')
      'on': f.on
    else
      'value': f.secret ? '(hidden)' : f.value,
    if (f.options.isNotEmpty) 'options': f.options,
    if (f.readOnly) 'readOnly': true,
    if (f.max > 0) 'maxLength': f.max,
  };

  Future<Json> search(Json args) async {
    _mayRead();
    final text = args['text'] as String;
    final from = args['from'] is int ? _pageOf(args, key: 'from') : 0;
    final limit = args['limit'] as int? ?? 50;
    final hits = await session.find(text, from: from, limit: limit + 1);
    final results = <Json>[];
    for (final hit in hits.take(limit)) {
      final model = await session.model(hit.page);
      final box = hit.quads.first.bounds;
      final line = model.lineAt(
        (box.left + box.right) / 2,
        (box.top + box.bottom) / 2,
      );
      results.add({
        'page': hit.page + 1,
        if (line != null) ...{'line': line.line, 'text': line.text},
      });
    }
    return {
      'found': results.length,
      'hits': results,
      if (hits.length > limit)
        'notice': 'There are more. Search again with from set to a later page.',
    };
  }

  Future<Json> page(Json args) async {
    // A picture of the text is a copy of it, too.
    _mayRead();
    if (!pictures) {
      throw StateError(
        'The person does not share pictures of pages with assistants (Settings > Assistants in Palimpsest). palimpsest_read gives the text.',
      );
    }
    final index = _pageOf(args);
    final (w, h) = session.info.sizes[index];
    final region = (args['region'] as List?)?.cast<num>();
    List<double>? clip;
    var cw = w, ch = h;
    if (region != null) {
      final l = region[0] * w, t = region[1] * h;
      final r = region[2] * w, b = region[3] * h;
      if (r - l < 4 || b - t < 4) {
        throw const FormatException(
          'region is [left, top, right, bottom], each from 0 to 1, with some room between them.',
        );
      }
      clip = [l.toDouble(), t.toDouble(), r.toDouble(), b.toDouble()];
      cw = r - l;
      ch = b - t;
    }
    // About 1500 pixels along the longer edge, and no more than 3 to a
    // point, so a small region comes out sharp and a page stays small.
    final scale = math.min(3.0, 1500 / math.max(cw, ch));
    final picture = await session.picture(index, scale: scale, clip: clip);
    return {
      'imageBase64': picture['png'],
      'imageMime': 'image/png',
      'caption':
          'Page ${index + 1} of ${session.name}${region == null ? '' : ', a part of it'} (${picture['width']} × ${picture['height']} px).',
    };
  }

  // -------------------------------------------------------------------
  // Suggestions.

  void _mayChange({required bool fill}) {
    _unlocked();
    final info = session.info;
    if (fill ? !info.mayFill : !info.mayChange) {
      throw StateError(
        fill
            ? 'The owner of this file does not allow its form to be filled in. The person can enter the owner password in the window to lift that. Do not look for a way round it.'
            : 'The owner of this file does not allow changes. The person can enter the owner password in the window to lift that. Do not look for a way round it.',
      );
    }
  }

  static String _q(String text) => '“${_cut(text.trim(), 60)}”';

  Future<Json> edit(Json args) async {
    final changes = (args['changes'] as List).cast<Json>();
    final results = <Json>[];
    for (final change in changes) {
      try {
        final s = await _suggest(
          change['op'] as String,
          change['args'] as Json,
          change['reason'] as String?,
        );
        session.addSuggestion(s);
        results.add({
          'suggestion': s.id,
          'status': 'suggested',
          'page': s.page + 1,
          'summary': s.summary,
        });
      } catch (e) {
        results.add({
          'op': change['op'],
          'error': switch (e) {
            FormatException(:final message) => message,
            StateError(:final message) => message,
            EngineError(:final message) => message,
            _ => '$e',
          },
        });
        break;
      }
    }
    final skipped = changes.length - results.length;
    return {
      'results': results,
      if (skipped > 0)
        'notice':
            'Stopped at the first change that did not fit; $skipped after it ${skipped == 1 ? 'was' : 'were'} not looked at.',
      'waiting': session.waiting.where((s) => s.by == author).length,
      'note':
          'Nothing in the file has changed. The person accepts or dismisses each suggestion in the window; palimpsest_wait reports which.',
    };
  }

  T _need<T>(Json args, String key, String what) {
    final value = args[key];
    if (value is T) return value;
    throw FormatException('$key is needed: $what.');
  }

  double _number(Json args, String key) {
    final value = args[key];
    if (value is num && value.isFinite && value.abs() <= 5000) {
      return value.toDouble();
    }
    throw FormatException('$key is needed: a number of points.');
  }

  Future<Suggestion> _suggest(String op, Json args, String? reason) async {
    _mayChange(fill: op == 'fill');
    final over = await _suggestOver(op, args, reason);
    if (over != null) return over;
    final page = _pageOf({
      'page': _need<int>(args, 'page', 'the page number, from 1'),
    });
    Suggestion make(
      String kind,
      String summary,
      Json change, {
      String? before,
      String? after,
      Box? where,
    }) => Suggestion(
      id: session.nextSuggestionId(),
      by: author,
      page: page,
      kind: kind,
      summary: summary,
      change: change,
      before: before,
      after: after,
      where: where,
      reason: reason,
    );

    if (op == 'fill') {
      await session.extras(page);
      final name = _need<String>(args, 'field', 'the field\'s name');
      final same = [
        for (final f in session.fieldsNow(page))
          if (f.name == name) f,
      ];
      final which = args['nth'];
      if (same.length > 1 && which is! int) {
        throw StateError(
          'Page ${page + 1} has ${same.length} fields called "$name", as the buttons of a group have. Say which with nth, from 0, as palimpsest_read lists them.',
        );
      }
      final nth = which is int ? which : 0;
      final field = nth < 0 ? null : same.elementAtOrNull(nth);
      if (field == null) {
        throw StateError(
          'Page ${page + 1} has no field called "$name". palimpsest_read lists the fields.',
        );
      }
      if (!field.fillable) {
        throw StateError('The field "$name" cannot be filled in.');
      }
      if (field.type == 'checkbox' || field.type == 'radio') {
        final on = _need<bool>(args, 'on', 'true or false for a box to tick');
        return make(
          'field',
          same.length > 1
              ? '${on ? 'Tick' : 'Clear'} number ${nth + 1} of ${_q(name)}'
              : '${on ? 'Tick' : 'Clear'} ${_q(name)}',
          {'name': name, 'nth': nth, 'on': on},
          where: field.box,
          before: field.on ? 'ticked' : 'not ticked',
          after: on ? 'ticked' : 'not ticked',
        );
      }
      final value = _need<String>(args, 'value', 'the text to put in');
      if (field.options.isNotEmpty &&
          !field.typed &&
          !field.options.contains(value)) {
        throw StateError('"$name" takes one of: ${field.options.join(', ')}.');
      }
      if (field.max > 0 && value.length > field.max) {
        throw StateError('"$name" takes at most ${field.max} characters.');
      }
      return make(
        'field',
        'Fill in ${_q(name)} with ${_q(value)}',
        {'name': name, 'nth': nth, 'value': value},
        where: field.box,
        before: field.value,
        after: value,
      );
    }

    final model = await session.model(page);
    if (args['revision'] case final int read when read != model.revision) {
      throw StateError(
        'Page ${page + 1} changed since you read it (revision $read, now ${model.revision}), so its lines may have other numbers. Read the page again.',
      );
    }
    PageLine lineOf() {
      final index = _need<int>(
        args,
        'line',
        'the line number from palimpsest_read',
      );
      if (index < 0 || index >= model.lines.length) {
        throw StateError(
          'Page ${page + 1} has no line $index. Read the page again.',
        );
      }
      final line = model.lines[index];
      if (args['before'] case final String before
          when _plain(before) != _plain(line.text)) {
        throw StateError(
          'Line $index of page ${page + 1} now reads ${_q(line.text)}. Read the page again.',
        );
      }
      return line;
    }

    PageLine editable(PageLine line) {
      if (!line.editable) {
        throw StateError(
          'That line cannot be changed${line.why == null ? '' : ': ${line.why}'}.',
        );
      }
      return line;
    }

    // The paragraph a line is in: its lines and how it reads.
    (List<PageLine>, String) paraOf(PageLine line) {
      final para = model.paraOf(line);
      final lines = [
        if (para != null)
          for (final i in para.lines)
            if (i < model.lines.length) model.lines[i],
      ];
      if (para == null || lines.isEmpty) return ([line], line.text);
      return (lines, para.text);
    }

    Box boxOf(List<PageLine> lines) {
      var b = lines.first.quad.bounds;
      for (final l in lines.skip(1)) {
        final o = l.quad.bounds;
        b = Box(
          math.min(b.left, o.left),
          math.min(b.top, o.top),
          math.max(b.right, o.right),
          math.max(b.bottom, o.bottom),
        );
      }
      return b;
    }

    // A place on the page, in points from its top left corner.
    (double, double) placeOf() {
      final (w, h) = session.info.sizes[page];
      final x = _number(args, 'x'), y = _number(args, 'y');
      if (x < 0 || y < 0 || x > w || y > h) {
        throw FormatException(
          'x and y are points from the top left corner of the page, which is ${w.toStringAsFixed(0)} by ${h.toStringAsFixed(0)}.',
        );
      }
      return (x, y);
    }

    String pictureOf() {
      final file = _need<String>(args, 'path', 'the full path of the picture');
      final lower = file.toLowerCase();
      if (!p.isAbsolute(file) ||
          !(lower.endsWith('.png') ||
              lower.endsWith('.jpg') ||
              lower.endsWith('.jpeg')) ||
          !File(file).existsSync()) {
        throw StateError(
          'path has to be the full path of a PNG or JPEG file on this computer.',
        );
      }
      return file;
    }

    // What a font change asks for, checked: at least one of a family of
    // this computer, a size, bold or italic.
    Future<Json> fontOf() async {
      final font = args['font'], size = args['size'];
      final bold = args['bold'], italic = args['italic'];
      if (font is! String && size is! num && bold is! bool && italic is! bool) {
        throw const FormatException(
          'Give at least one of font (a family of this computer), size (points), bold or italic.',
        );
      }
      if (size is num && (size < 2 || size > 400)) {
        throw const FormatException('size is from 2 to 400 points.');
      }
      if (font is String) {
        final families = await session.fontFamilies();
        if (!families.any((f) => f.toLowerCase() == font.toLowerCase())) {
          throw StateError(
            'This computer has no font family called "$font". Some it has: ${families.take(12).join(', ')}.',
          );
        }
      }
      return {
        if (font is String) 'font': font,
        if (size is num) 'size': size.toDouble(),
        if (bold is bool) 'bold': bold,
        if (italic is bool) 'italic': italic,
      };
    }

    String fontWords(Json f) => [
      if (f['font'] != null) '${f['font']}',
      if (f['size'] != null) '${f['size']} pt',
      if (f['bold'] == true) 'bold',
      if (f['bold'] == false) 'not bold',
      if (f['italic'] == true) 'italic',
      if (f['italic'] == false) 'upright',
    ].join(', ');

    PageDrawing drawingOf() {
      final index = _need<int>(
        args,
        'drawing',
        'the drawing number from palimpsest_read',
      );
      if (index < 0 || index >= model.drawings.length) {
        throw StateError('Page ${page + 1} has no drawing $index.');
      }
      return model.drawings[index];
    }

    switch (op) {
      case 'replace':
        final find = _plain(_need<String>(args, 'find', 'the text to change'));
        final put = _need<String>(args, 'replace', 'the text to put there');
        if (find.isEmpty) throw const FormatException('find is empty.');
        final places = <(PageLine, int)>[
          for (final line in model.lines)
            for (final m in find.allMatches(_plain(line.text))) (line, m.start),
        ];
        if (places.isEmpty) {
          throw StateError(
            '${_q(find)} is not on page ${page + 1} within one line. Text that runs over a line end is changed line by line.',
          );
        }
        final occurrence = args['occurrence'];
        if (places.length > 1 && occurrence is! int) {
          throw StateError(
            '${_q(find)} is on page ${page + 1} ${places.length} times. Give a longer find, or occurrence from 0.',
          );
        }
        final at = occurrence is int ? occurrence : 0;
        if (at < 0 || at >= places.length) {
          throw StateError(
            '${_q(find)} is on page ${page + 1} only ${places.length} ${places.length == 1 ? 'time' : 'times'}.',
          );
        }
        final (line, start) = places[at];
        editable(line);
        final text = _plain(line.text);
        final after = text.replaceRange(start, start + find.length, put);
        if (after == text) {
          throw const FormatException('That would change nothing.');
        }
        return make(
          'text',
          put.isEmpty
              ? 'Take out ${_q(find)}'
              : 'Change ${_q(find)} to ${_q(put)}',
          {'target': 'line', 'fit': 'auto'},
          before: line.text,
          after: after,
          where: line.quad.bounds,
        );
      case 'text':
        final line = editable(lineOf());
        final after = _need<String>(
          args,
          'after',
          'the line as it should read',
        );
        if (_plain(after) == _plain(line.text)) {
          throw const FormatException('That would change nothing.');
        }
        return make(
          'text',
          'Rewrite the line ${_q(line.text)}',
          {'target': 'line', 'fit': 'auto'},
          before: line.text,
          after: after,
          where: line.quad.bounds,
        );
      case 'remove' || 'move':
        final dx = op == 'move' ? _number(args, 'dx') : 0.0;
        final dy = op == 'move' ? _number(args, 'dy') : 0.0;
        final by =
            '${dx.abs().toStringAsFixed(0)} pt ${dx < 0 ? 'left' : 'right'}, ${dy.abs().toStringAsFixed(0)} pt ${dy < 0 ? 'up' : 'down'}';
        if (args.containsKey('drawing')) {
          final drawing = drawingOf();
          return make(
            op,
            op == 'remove'
                ? 'Remove a ${drawing.isImage ? 'picture' : 'drawing'}'
                : 'Move a ${drawing.isImage ? 'picture' : 'drawing'} $by',
            {'target': 'drawing', 'dx': dx, 'dy': dy},
            where: drawing.quad.bounds,
          );
        }
        final line = editable(lineOf());
        if (op == 'move' && args['paragraph'] == true) {
          final (lines, text) = paraOf(line);
          return make(
            'move',
            'Move the paragraph ${_q(text)} $by',
            {'target': 'paragraph', 'dx': dx, 'dy': dy},
            before: text,
            where: boxOf(lines),
          );
        }
        return make(
          op,
          op == 'remove'
              ? 'Remove the line ${_q(line.text)}'
              : 'Move the line ${_q(line.text)} $by',
          {'target': 'line', 'dx': dx, 'dy': dy},
          before: line.text,
          where: line.quad.bounds,
        );
      case 'paragraph':
        final (lines, text) = paraOf(editable(lineOf()));
        final after = _need<String>(
          args,
          'after',
          'the paragraph as it should read',
        );
        if (_plain(after).isEmpty) {
          throw const FormatException(
            'after is empty. To take text off the page, remove its lines.',
          );
        }
        if (_plain(after) == _plain(text)) {
          throw const FormatException('That would change nothing.');
        }
        return make(
          'paragraph',
          'Rewrite the paragraph ${_q(text)}',
          {'target': 'paragraph'},
          before: text,
          after: _plain(after),
          where: boxOf(lines),
        );
      case 'block':
        final (lines, text) = paraOf(editable(lineOf()));
        final left = args['left'] is num ? _number(args, 'left') : null;
        final right = args['right'] is num ? _number(args, 'right') : null;
        final was = boxOf(lines);
        if (left == null && right == null) {
          throw const FormatException(
            'Say left, right or both: how far the block reaches, in points.',
          );
        }
        if ((right ?? was.right) - (left ?? was.left) < 20) {
          throw const FormatException('A block is at least 20 points wide.');
        }
        final wide = (right ?? was.right) - (left ?? was.left);
        return make(
          'block',
          'Set the paragraph ${_q(text)} ${wide.toStringAsFixed(0)} pt wide',
          {'target': 'paragraph', 'left': ?left, 'right': ?right},
          before: text,
          where: was,
        );
      case 'font':
        final (lines, text) = paraOf(editable(lineOf()));
        final font = await fontOf();
        final find = args['find'];
        if (find is String) {
          final places = find.isEmpty
              ? const <Match>[]
              : find.allMatches(text).toList();
          if (places.length != 1) {
            throw StateError(
              '${_q(find)} is in that paragraph ${places.length} times. Give words that are in it once, or leave find out for the whole paragraph.',
            );
          }
        }
        return make(
          'font',
          'Set ${find is String ? _q(find) : 'the paragraph ${_q(text)}'} in ${fontWords(font)}',
          {'target': 'paragraph', ...font, if (find is String) 'find': find},
          before: text,
          where: boxOf(lines),
        );
      case 'add':
        final (x, y) = placeOf();
        final text = _need<String>(args, 'text', 'the text to put there');
        if (text.trim().isEmpty) throw const FormatException('text is empty.');
        if (text.length > 4000) {
          throw const FormatException('That is too much text for one block.');
        }
        final font =
            args.keys.any(const {'font', 'size', 'bold', 'italic'}.contains)
            ? await fontOf()
            : const <String, dynamic>{};
        final width = args['width'] is num ? _number(args, 'width') : null;
        if (width != null && width < 20) {
          throw const FormatException('width is at least 20 points.');
        }
        final size = (font['size'] as double?) ?? 11;
        final rows = '\n'.allMatches(text).length + 1;
        return make(
          'add',
          'Add the text ${_q(text)}',
          {'x': x, 'y': y, 'text': text, 'width': ?width, ...font},
          after: text,
          where: Box(
            x,
            y,
            x + (width ?? math.min(text.length * size * 0.5, 400)),
            y + rows * size * 1.2,
          ),
        );
      case 'place':
        final (x, y) = placeOf();
        final file = pictureOf();
        final width = args['width'] is num ? _number(args, 'width') : null;
        if (width != null && width < 4) {
          throw const FormatException('width is at least 4 points.');
        }
        return make(
          'place',
          'Put the picture ${p.basename(file)} on the page',
          {'x': x, 'y': y, 'path': file, 'width': ?width},
          where: Box(x, y, x + (width ?? 120), y + (width ?? 120) * 0.6),
        );
      case 'resize':
        final drawing = drawingOf();
        final box = (args['box'] as List?)?.whereType<num>().toList();
        if (box == null ||
            box.length != 4 ||
            box[2] - box[0] < 4 ||
            box[3] - box[1] < 4) {
          throw const FormatException(
            'box is needed: [left, top, right, bottom] in points, at least 4 apart.',
          );
        }
        return make(
          'resize',
          'Give a ${drawing.isImage ? 'picture' : 'drawing'} the size ${(box[2] - box[0]).toStringAsFixed(0)} by ${(box[3] - box[1]).toStringAsFixed(0)} pt',
          {
            'target': 'drawing',
            'box': [for (final n in box) n.toDouble()],
          },
          where: drawing.quad.bounds,
        );
      case 'picture':
        final drawing = drawingOf();
        if (!drawing.isImage) {
          throw StateError(
            'Only a picture can be replaced, not a drawing made of lines.',
          );
        }
        final file = pictureOf();
        return make('picture', 'Replace a picture with ${p.basename(file)}', {
          'target': 'drawing',
          'path': file,
        }, where: drawing.quad.bounds);
      default:
        throw FormatException('Unknown change $op.');
    }
  }

  /// Text as it is compared: runs of white space are one space.
  static String _plain(String text) =>
      text.replaceAll(RegExp(r'\s+'), ' ').trim();

  Json undo(Json args) {
    final ids = (args['suggestions'] as List?)?.cast<String>() ?? const [];
    final given = (args['findings'] as List?)?.cast<String>() ?? const [];
    if (ids.isEmpty && given.isEmpty) {
      throw const FormatException('Say which suggestions or findings.');
    }
    return {
      'results': [
        for (final id in ids)
          if (session.withdraw(id, author))
            {'suggestion': id, 'status': 'withdrawn'}
          else
            {
              'suggestion': id,
              'error': switch (session.suggestion(id)) {
                null => 'There is no suggestion $id.',
                Suggestion(:final by) when by != author =>
                  'That suggestion is not yours.',
                Suggestion(:final state) =>
                  'It is ${state.name} already; what the person accepted is theirs to undo.',
              },
            },
        for (final id in given) _takeBack(id),
      ],
    };
  }

  Json _takeBack(String id) {
    final f = session.findings.where((f) => f.id == id).firstOrNull;
    if (f == null || f.by != author) {
      return {
        'finding': id,
        'error': f == null
            ? 'There is no $id; the person may have removed it.'
            : 'That one is not yours.',
      };
    }
    session.removeFinding(f);
    return {'finding': id, 'status': 'withdrawn'};
  }

  Json show(Json args) {
    _unlocked();
    if (args['suggestion'] case final String id) {
      final s = session.suggestion(id);
      if (s == null) throw StateError('There is no suggestion $id.');
      session.goTo(s.page, y: s.where?.top);
      return {'shown': 'page ${s.page + 1}', 'suggestion': id};
    }
    final page = _pageOf(args);
    session.goTo(page);
    return {'shown': 'page ${page + 1}'};
  }

  Future<Json> save(Json args) async {
    _unlocked();
    final folder = p.dirname(session.path);
    final base = p.basenameWithoutExtension(session.path);
    String target;
    if (args['name'] case final String given) {
      var name = given.trim();
      if (name != p.basename(name) ||
          name.contains(RegExp(r'[<>:"/\\|?*\x00-\x1f]')) ||
          name.startsWith('.')) {
        throw const FormatException(
          'name is a plain file name, without a folder. The copy goes beside the original.',
        );
      }
      if (!name.toLowerCase().endsWith('.pdf')) name = '$name.pdf';
      target = p.join(folder, name);
      if (p.equals(target, session.path)) {
        throw StateError(
          'That is the original. Only the person saves over it, in the window; give the copy another name.',
        );
      }
      if (File(target).existsSync()) {
        throw StateError(
          'There is already a file called $name there. Give another name; nothing was written.',
        );
      }
    } else {
      target = p.join(folder, '$base (edited).pdf');
      for (var n = 2; File(target).existsSync(); n++) {
        target = p.join(folder, '$base (edited $n).pdf');
      }
    }
    final written = await session.saveCopy(target);
    return {
      'saved': written,
      'note':
          'A copy, with what the person accepted so far. The original and the open window are as they were.',
      if (session.waiting.isNotEmpty)
        'notice':
            '${session.waiting.length} ${session.waiting.length == 1 ? 'suggestion still waits' : 'suggestions still wait'} and ${session.waiting.length == 1 ? 'is' : 'are'} not in the copy.',
    };
  }
}
