import 'package:paper_clay/agent_task.dart';

/// What the assistant is on: the work in words, its kind, and where in the
/// file that is. The window says it and draws it; nothing of the work
/// itself depends on it.
class AgentDoing {
  /// What it does, as you would say it across a desk: "Reading the text".
  final String title;

  /// The kind of work, which decides how it is drawn.
  final AgentTask task;

  /// The pages it is on, from 0 and in order. None when the work is about
  /// the file as a whole.
  final List<int> pages;

  /// What it searches the file for.
  final String? sought;

  const AgentDoing(this.title, this.task, {this.pages = const [], this.sought});

  /// What a call of [tool] with [args] is. [onScreen] is the page the
  /// person looks at and [pageCount] how many there are.
  ///
  /// It is asked before the call is made, so it takes nothing for granted
  /// that the call itself has still to check.
  factory AgentDoing.of(
    String tool,
    Map<String, dynamic> args, {
    required int onScreen,
    required int pageCount,
  }) {
    List<int> known(Iterable<int?> pages) => {
      for (final page in pages)
        if (page != null && page >= 0 && page < pageCount) page,
    }.toList()..sort();
    final here = args['onScreen'] == true || args['page'] is! int
        ? onScreen
        : (args['page'] as int) - 1;
    switch (tool) {
      case 'palimpsest_status':
        return const AgentDoing('Looking over the file', AgentTask.reading);
      case 'palimpsest_read':
        return args['outline'] == true
            ? const AgentDoing('Reading the contents', AgentTask.reading)
            : args['comments'] == true
            ? const AgentDoing('Reading the comments', AgentTask.reading)
            : AgentDoing(
                'Reading the text',
                AgentTask.reading,
                pages: known(
                  Iterable.generate(
                    args['count'] as int? ?? 1,
                    (i) => here + i,
                  ),
                ),
              );
      case 'palimpsest_extract':
        return AgentDoing(
          switch (args['what']) {
            'tables' => 'Taking out the tables',
            'pictures' => 'Going through the pictures',
            _ => 'Taking out the text',
          },
          args['what'] == 'text' ? AgentTask.reading : AgentTask.looking,
          pages: known(
            Iterable.generate(args['count'] as int? ?? 1, (i) => here + i),
          ),
        );
      case 'palimpsest_give':
        return AgentDoing(
          args['text'] != null
              ? 'Handing you a text'
              : args['pictures'] != null
              ? 'Handing you pictures'
              : 'Handing you a table',
          AgentTask.building,
        );
      case 'palimpsest_search':
        return AgentDoing(
          'Searching the text',
          AgentTask.checking,
          sought: args['text'] as String?,
        );
      case 'palimpsest_page':
        return AgentDoing(
          'Looking at the page',
          AgentTask.looking,
          pages: known([here]),
        );
      case 'palimpsest_edit':
        final changes = (args['changes'] as List).cast<Map<String, dynamic>>();
        final fills = changes.every((c) => c['op'] == 'fill');
        final marks = changes.every((c) => c['op'] == 'comment');
        final contents = changes.every((c) => c['op'] == 'contents');
        return AgentDoing(
          fills
              ? 'Suggesting what to fill in'
              : marks
              ? 'Marking what matters'
              : contents
              ? 'Arranging the contents'
              : changes.length == 1
              ? 'Suggesting a change'
              : 'Suggesting changes',
          contents ? AgentTask.arranging : AgentTask.writing,
          pages: known([
            for (final c in changes)
              if ((c['args'] as Map)['page'] case final int page) page - 1,
          ]),
        );
      case 'palimpsest_undo':
        return const AgentDoing(
          'Taking back a suggestion',
          AgentTask.arranging,
        );
      case 'palimpsest_show':
        return AgentDoing(
          'Showing you a page',
          AgentTask.working,
          pages: known([here]),
        );
      case 'palimpsest_open':
        return const AgentDoing('Opening a file', AgentTask.working);
      case 'palimpsest_save':
        return const AgentDoing('Saving a copy', AgentTask.building);
      default:
        return AgentDoing(AgentTask.working.label, AgentTask.working);
    }
  }

  /// Where that is, in the words the window has for pages: "Page 4",
  /// "Pages 4–7". What it searches for, when it searches.
  String? get where => sought != null
      ? '“$sought”'
      : inWords?.replaceFirstMapped(RegExp('^.'), (m) => m[0]!.toUpperCase());

  /// The pages it is on, within a sentence: "page 4", "pages 4–7".
  String? get inWords {
    if (pages.isEmpty) return null;
    final first = pages.first + 1, last = pages.last + 1;
    if (pages.length == 1) return 'page $first';
    return last - first == pages.length - 1
        ? 'pages $first–$last'
        : 'page $first and ${pages.length - 1} more';
  }

  /// Whether it is on [page].
  bool on(int page) => pages.contains(page);
}
