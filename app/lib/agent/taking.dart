part of 'tools.dart';

/// Taking things out of the open file, and handing them to the person.
extension _Taking on DocTools {
  /// The pages asked for, from 0.
  List<int> _pagesOf(Json args) {
    final first = _pageOf(args);
    final last = math.min(
      first + (args['count'] as int? ?? 1),
      session.pageCount,
    );
    return [for (var i = first; i < last; i++) i];
  }

  Future<Json> extract(Json args) async {
    _mayRead();
    final pages = _pagesOf(args);
    var size = 0;
    int? stopped;
    // Whether [part] of [page] still fits in one answer. The first always does.
    bool fits(int page, Object part) {
      final more = jsonEncode(part).length;
      if (size > 0 && size + more > agentResultLimit) {
        stopped = page;
        return false;
      }
      size += more;
      return true;
    }

    Json answer(Json result) => {
      'document': session.name,
      ...result,
      if (stopped case final page?)
        'notice':
            'Not all of it fits in one answer. Go on from page ${page + 1}.',
    };

    switch (args['what']) {
      case 'tables':
        final found = <Json>[];
        for (final page in pages) {
          final tables = [
            for (final (n, t) in (await session.tables(page)).indexed)
              {
                'page': page + 1,
                'table': n,
                'box': t.box.toJson(),
                'rows': t.rows,
              },
          ];
          if (tables.isNotEmpty && !fits(page, tables)) break;
          found.addAll(tables);
        }
        return answer({
          'found': found.length,
          'tables': found,
          if (found.isEmpty)
            'hint':
                'No table was made out there. palimpsest_read gives the lines, and palimpsest_page shows the page if pictures are shared.',
        });
      case 'pictures':
        final found = <Json>[];
        for (final page in pages) {
          final list = [
            for (final p in await _picturesOn(page))
              {
                'page': page + 1,
                'drawing': p.drawing.drawing,
                'box': p.drawing.quad.bounds.toJson(),
                'format': p.format,
                'pixels': [p.width, p.height],
              },
          ];
          if (list.isNotEmpty && !fits(page, list)) break;
          found.addAll(list);
        }
        return answer({
          'found': found.length,
          'pictures': found,
          if (found.isNotEmpty)
            'hint':
                'palimpsest_page with a region shows one, if the person shares pictures. palimpsest_give hands them over.',
        });
      default:
        final read = <(PageModel, List<PageTable>)>[];
        for (final page in pages) {
          final model = await session.model(page);
          if (!fits(page, [for (final l in model.lines) l.text])) break;
          read.add((model, await session.tables(page)));
        }
        return answer({
          'found': read.length,
          'pages': [pages.first + 1, pages.first + read.length],
          'text': markdownOf(read),
        });
    }
  }

  Future<List<FoundPicture>> _picturesOn(int page) async {
    final out = <FoundPicture>[];
    for (final d in (await session.model(page)).drawings) {
      if (!d.isImage) continue;
      try {
        final facts = await session.exportPicture(page, d.drawing);
        out.add((
          page: page,
          drawing: d,
          format: facts.format,
          width: facts.width,
          height: facts.height,
        ));
      } on EngineError {
        // One that cannot be read out is not offered.
      }
    }
    return out;
  }

  Future<Json> give(Json args) async {
    _mayRead();
    final kinds = [
      for (final key in ['rows', 'from', 'text', 'pictures'])
        if (args.containsKey(key)) key,
    ];
    if (kinds.length != 1) {
      throw const FormatException(
        'Give one of rows, from, text or pictures at a time.',
      );
    }
    var columns = (args['columns'] as List?)?.cast<String>() ?? const [];
    var rows = <List<String>>[];
    var sources = <Source?>[];
    var pictures = <FoundPicture>[];
    switch (kinds.single) {
      case 'rows':
        final given = (args['rows'] as List).cast<Json>();
        final wide = given
            .map((r) => (r['cells'] as List).length)
            .reduce(math.max);
        if (columns.isNotEmpty && wide > columns.length) {
          throw FormatException(
            'A row has $wide cells and there are ${columns.length} columns.',
          );
        }
        final looked = <(int, String), List<Quad>>{};
        for (final r in given) {
          final cells = (r['cells'] as List).cast<String>();
          rows.add([...cells, for (var i = cells.length; i < wide; i++) '']);
          final quote = r['quote'] as String?;
          if (r['page'] is! int) {
            if (quote != null) {
              throw const FormatException('A quote goes with its page.');
            }
            sources.add(null);
            continue;
          }
          final page = _pageOf(r);
          sources.add(
            Source(
              page,
              quote: quote,
              quads: quote == null
                  ? const []
                  : looked[(page, quote)] ??=
                        (await session.wordsOn(
                          page,
                          quote.trim(),
                        )).firstOrNull?.quads ??
                        const [],
            ),
          );
        }
      case 'from':
        final from = args['from'] as Json;
        final page = _pageOf(from), n = from['table'] as int;
        final tables = await session.tables(page);
        if (n >= tables.length) {
          throw StateError(
            'Page ${page + 1} has ${tables.isEmpty ? 'no table' : 'only ${tables.length} ${tables.length == 1 ? 'table' : 'tables'}, counted from 0'}. palimpsest_extract lists them.',
          );
        }
        final all = tables[n].rows;
        // Its own first row is its head, unless the assistant names one.
        if (columns.isEmpty && all.length > 1) {
          columns = all.first;
          rows = all.sublist(1);
        } else {
          rows = all;
        }
        final model = await session.model(page);
        for (final row in rows) {
          final quads = [
            for (final line in model.lines)
              if (row.any((c) => c.isNotEmpty) &&
                  tables[n].box.contains(
                    line.quad.bounds.left + 1,
                    (line.quad.bounds.top + line.quad.bounds.bottom) / 2,
                  ) &&
                  row.first.isNotEmpty &&
                  DocTools._plain(line.text) == DocTools._plain(row.first))
                line.quad,
          ];
          sources.add(Source(page, quads: quads.take(1).toList()));
        }
      case 'pictures':
        final onPage = <int, List<FoundPicture>>{};
        for (final want in (args['pictures'] as List).cast<Json>()) {
          final page = _pageOf(want);
          final there = onPage[page] ??= await _picturesOn(page);
          final one = there
              .where((p) => p.drawing.drawing == want['drawing'])
              .firstOrNull;
          if (one == null) {
            throw StateError(
              'Page ${page + 1} has no picture with the number ${want['drawing']}. palimpsest_extract lists them.',
            );
          }
          pictures.add(one);
        }
    }
    final finding = Finding(
      id: session.nextFindingId(),
      by: author,
      title: DocTools._plain(args['title'] as String),
      note: args['note'] as String?,
      columns: columns,
      rows: rows,
      sources: sources,
      text: (args['text'] as String? ?? '').trim(),
      pictures: pictures,
    );
    if (finding.title.isEmpty) throw const FormatException('title is empty.');
    if (!finding.isTable && !finding.isText && pictures.isEmpty) {
      throw const FormatException('There is nothing in it.');
    }
    session.addFinding(finding);
    final missing = finding.doubtful.toList()..sort();
    return {
      'finding': finding.id,
      'given': finding.isTable
          ? _count(rows.length, 'row')
          : finding.isText
          ? 'a text'
          : _count(pictures.length, 'picture'),
      if (missing.isNotEmpty) ...{
        'notFound': missing,
        'notice':
            'The quotes of these rows (counted from 0) are not on the pages they name, and the person sees that. Read those pages again, give a corrected one, and take this one back with palimpsest_undo.',
      },
      'note':
          'The person has it in the window under Extracted. Nothing in the file has changed.',
    };
  }

  static String _count(int n, String one) => '$n ${n == 1 ? one : '${one}s'}';

  /// Every comment of the file.
  Future<Json> commentsOf() async {
    await session.comments();
    final all = session.allCommentsNow ?? const <PageComment>[];
    final out = <Json>[];
    var size = 0;
    for (final c in all) {
      final one = {'page': c.page + 1, ..._commentJson(c)};
      size += jsonEncode(one).length;
      if (out.isNotEmpty && size > agentResultLimit) break;
      out.add(one);
    }
    return {
      'comments': out,
      if (out.length < all.length)
        'notice':
            'There are ${all.length} comments; these are the first ${out.length}. palimpsest_read gives those of a page.',
      if (out.isEmpty) 'notice': 'This file has no comments.',
    };
  }

  static Json _commentJson(PageComment c) => {
    'comment': c.comment,
    'kind': c.kind,
    if (c.words.isNotEmpty) 'words': DocTools._cut(c.words, 400),
    if (c.text.isNotEmpty) 'says': DocTools._cut(c.text, 2000),
    if (c.says.author.isNotEmpty) 'by': c.says.author,
    if (c.answers.isNotEmpty)
      'answers': [
        for (final a in c.answers)
          {
            if (a.author.isNotEmpty) 'by': a.author,
            'says': DocTools._cut(a.text, 2000),
          },
      ],
  };

  static Json _linkJson(PageLink l) => {
    'link': l.link,
    'box': l.box.toJson(),
    if (l.uri != null) 'url': l.uri else if (l.page != null) 'to': l.page! + 1,
  };

  // -------------------------------------------------------------------
  // Suggestions about what lies over the words.

  /// The words an assistant means with find, on [page]: where they stand.
  Future<List<Quad>> _wordsOf(
    int page,
    Json args, {
    String key = 'find',
  }) async {
    final find = _need<String>(args, key, 'words on that page').trim();
    if (find.isEmpty) throw FormatException('$key is empty.');
    final hits = await session.wordsOn(page, find);
    if (hits.isEmpty) {
      throw StateError('${DocTools._q(find)} is not on page ${page + 1}.');
    }
    final which = args['occurrence'];
    if (hits.length > 1 && which is! int) {
      throw StateError(
        '${DocTools._q(find)} is on page ${page + 1} ${hits.length} times. Give a longer $key, or occurrence from 0.',
      );
    }
    final at = which is int ? which : 0;
    if (at < 0 || at >= hits.length) {
      throw StateError(
        '${DocTools._q(find)} is on page ${page + 1} only ${hits.length} ${hits.length == 1 ? 'time' : 'times'}.',
      );
    }
    return hits[at].quads;
  }

  static Box _around(List<Quad> quads) {
    var b = quads.first.bounds;
    for (final q in quads.skip(1)) {
      final o = q.bounds;
      b = Box(
        math.min(b.left, o.left),
        math.min(b.top, o.top),
        math.max(b.right, o.right),
        math.max(b.bottom, o.bottom),
      );
    }
    return b;
  }

  /// A comment, a link, an entry of the contents: what [_suggest] leaves to
  /// this. Null when [op] is none of them.
  Future<Suggestion?> _suggestOver(String op, Json args, String? reason) async {
    if (!const {
      'comment',
      'uncomment',
      'link',
      'unlink',
      'contents',
    }.contains(op)) {
      return null;
    }
    final info = session.info;
    if ((op == 'comment' || op == 'uncomment') && !info.mayComment) {
      throw StateError(
        'The owner of this file does not allow comments. The person can enter the owner password in the window to lift that. Do not look for a way round it.',
      );
    }
    if (op == 'contents' && !info.mayArrange) {
      throw StateError(
        'The owner of this file does not allow its contents to be changed. The person can enter the owner password in the window to lift that. Do not look for a way round it.',
      );
    }
    if (op == 'contents') return _suggestContents(args, reason);

    final page = _pageOf({
      'page': _need<int>(args, 'page', 'the page number, from 1'),
    });
    Suggestion make(
      String summary,
      Json change, {
      String? before,
      String? after,
      List<Quad> quads = const [],
      Box? where,
    }) => Suggestion(
      id: session.nextSuggestionId(),
      by: author,
      page: page,
      kind: op.endsWith('comment') ? 'comment' : 'link',
      summary: summary,
      change: change,
      before: before,
      after: after,
      where: where ?? (quads.isEmpty ? null : _around(quads.take(1).toList())),
      boxes: [for (final q in quads) q.bounds],
      reason: reason,
    );
    const q = DocTools._q;
    final text = (args['text'] as String?)?.trim();
    if (text != null && text.length > 4000) {
      throw const FormatException('That is too much text for a comment.');
    }

    if (op == 'unlink') {
      await session.extras(page);
      final link = session
          .linksNow(page)
          .where((l) => l.link >= 0 && l.link == args['link'])
          .firstOrNull;
      if (link == null) {
        throw StateError(
          'Page ${page + 1} has no such link. palimpsest_read lists them.',
        );
      }
      return make('Take a link off', {'was': link}, where: link.box);
    }
    if (args['comment'] case final int number) {
      await session.extras(page);
      final was = session
          .commentsNow(page)
          .where((c) => c.comment == number)
          .firstOrNull;
      if (was == null) {
        throw StateError(
          'Page ${page + 1} has no comment $number. palimpsest_read lists them.',
        );
      }
      final name = was.text.isNotEmpty
          ? q(was.text)
          : was.words.isNotEmpty
          ? 'on ${q(was.words)}'
          : 'on page ${page + 1}';
      if (op == 'uncomment') {
        if (!was.mayChange) {
          throw StateError('That comment is locked in the file.');
        }
        return make('Remove the comment $name', {
          'was': was,
          'remove': true,
        }, where: was.box);
      }
      if (!was.mayWrite) {
        throw StateError('What that comment says cannot be changed.');
      }
      if (text == null || text.isEmpty || text == was.text) {
        throw const FormatException(
          'text is needed: what the comment says from now on.',
        );
      }
      return make(
        'Change the comment $name',
        {'was': was},
        before: was.text,
        after: text,
        where: was.box,
      );
    }
    if (op == 'uncomment') {
      throw const FormatException(
        'comment is needed: its number from palimpsest_read.',
      );
    }
    if (op == 'comment' && args['find'] == null) {
      final (w, h) = info.sizes[page];
      final x = _number(args, 'x'), y = _number(args, 'y');
      if (x < 0 || y < 0 || x > w || y > h) {
        throw const FormatException('x and y are not on the page.');
      }
      if (text == null || text.isEmpty) {
        throw const FormatException('text is needed: what the note says.');
      }
      return make(
        'Put a note here',
        {'x': x, 'y': y},
        after: text,
        where: Box(x, y, x + 18, y + 18),
      );
    }

    final quads = await _wordsOf(page, args);
    final find = (args['find'] as String).trim();
    if (op == 'comment') {
      final kind = args['kind'] ?? 'highlight';
      final words = switch (kind) {
        'highlight' => 'Highlight',
        'underline' => 'Underline',
        'strike' => 'Strike out',
        _ => throw const FormatException(
          'kind is highlight, underline or strike.',
        ),
      };
      return make(
        '$words ${q(find)}',
        {'kind': kind, 'find': find},
        after: text,
        quads: quads,
      );
    }
    // A link.
    final url = (args['url'] as String?)?.trim();
    final to = args['to'];
    if ((url == null) == (to is! int)) {
      throw const FormatException('Say url or to: where the words lead.');
    }
    if (url != null) {
      final uri = Uri.tryParse(url);
      final sound =
          uri != null &&
          (((uri.isScheme('https') || uri.isScheme('http')) &&
                  uri.host.isNotEmpty) ||
              (uri.isScheme('mailto') && uri.path.isNotEmpty));
      if (!sound || url.length > 2000) {
        throw const FormatException(
          'url is a whole address that starts with https://, http:// or mailto:.',
        );
      }
      return make('Link ${q(find)} to $url', {
        'find': find,
        'uri': url,
      }, quads: quads);
    }
    final target = _pageOf(args, key: 'to');
    final y = args['toFind'] == null
        ? 0.0
        : (await _wordsOf(target, {
            'toFind': args['toFind'],
          }, key: 'toFind')).first.bounds.top;
    return make('Link ${q(find)} to page ${target + 1}', {
      'find': find,
      'to': target,
      'y': y,
    }, quads: quads);
  }

  Future<Suggestion> _suggestContents(Json args, String? reason) async {
    Suggestion make(
      int page,
      String summary,
      Json change, {
      String? before,
      String? after,
      Box? where,
    }) => Suggestion(
      id: session.nextSuggestionId(),
      by: author,
      page: page,
      kind: 'contents',
      summary: summary,
      change: change,
      before: before,
      after: after,
      where: where,
      reason: reason,
    );
    final now = await session.outline();
    if (args['entry'] case final int entry) {
      OutlineItem? found;
      void look(List<OutlineItem> items) {
        for (final o in items) {
          if (o.entry == entry && entry > 0) found = o;
          look(o.children);
        }
      }

      look(now);
      final item = found;
      if (item == null) {
        throw StateError(
          'The contents have no entry $entry. palimpsest_read with outline true lists them.',
        );
      }
      final page = math.max(0, item.page);
      if (args['remove'] == true) {
        return make(
          page,
          item.children.isEmpty
              ? 'Take ${DocTools._q(item.title)} out of the contents'
              : 'Take ${DocTools._q(item.title)} and what is under it out of the contents',
          {'entry': entry, 'remove': true},
          before: item.title,
        );
      }
      final title = DocTools._plain(
        _need<String>(args, 'title', 'the name of the entry'),
      );
      if (title.isEmpty || title == item.title) {
        throw const FormatException('That would change nothing.');
      }
      return make(
        page,
        'Rename ${DocTools._q(item.title)} in the contents to ${DocTools._q(title)}',
        {'entry': entry},
        before: item.title,
        after: title,
      );
    }
    final given = args['entries'];
    if (given is! List || given.isEmpty || given.length > 500) {
      throw const FormatException(
        'entries is needed: up to 500 of {title, page, find?, level?}.',
      );
    }
    final list = <Json>[];
    for (final (i, one) in given.indexed) {
      if (one is! Json) {
        throw FormatException('Entry $i is {title, page, find?, level?}.');
      }
      try {
        final title = DocTools._plain(
          _need<String>(one, 'title', 'the name of the entry'),
        );
        if (title.isEmpty) throw const FormatException('title is empty.');
        final page = _pageOf({
          'page': _need<int>(one, 'page', 'the page it leads to, from 1'),
        });
        final level = one['level'] ?? 1;
        if (level is! int || level < 1 || level > 6) {
          throw const FormatException('level is from 1 to 6.');
        }
        var y = 0.0;
        if (one['find'] case final String find when find.trim().isNotEmpty) {
          final hits = await session.wordsOn(page, find.trim());
          if (hits.isEmpty) {
            throw StateError(
              '${DocTools._q(find)} is not on page ${page + 1}.',
            );
          }
          y = hits.first.quads.first.bounds.top;
        }
        list.add({
          'title': title,
          'level': level,
          'to': {'page': page, 'y': y},
        });
      } on FormatException catch (e) {
        throw FormatException('Entry $i: ${e.message}');
      } on StateError catch (e) {
        throw StateError('Entry $i: ${e.message}');
      }
    }
    final anew = args['replace'] == true && now.isNotEmpty;
    final n = _count(list.length, 'entry').replaceFirst('entrys', 'entries');
    return make(
      (list.first['to'] as Json)['page'] as int,
      now.isEmpty
          ? 'Make the contents: $n'
          : anew
          ? 'Replace the contents with $n'
          : 'Add $n to the contents',
      {'list': list, 'anew': anew},
      after: [
        for (final e in list)
          '${'   ' * ((e['level'] as int) - 1)}${e['title']}',
      ].join('\n'),
    );
  }
}
