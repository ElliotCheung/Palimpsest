import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:paper_clay/agent_work.dart';
import 'package:paper_clay/tokens.dart';

import '../findings.dart';
import '../session.dart';
import '../view_state.dart';
import 'doc_page.dart' show DocActions;
import 'theme.dart';
import 'widgets/common.dart';
import 'widgets/kit.dart';

/// How much of it there is, and from where: "12 rows, pages 3–5".
String findingFacts(Finding f) {
  final pages = f.pages;
  return [
    if (f.isTable)
      plural(f.rows.length, 'row')
    else if (f.isText)
      plural(f.text.split(RegExp(r'\s+')).length, 'word')
    else
      plural(f.pictures.length, 'picture'),
    if (pages.length == 1)
      'page ${pages.single + 1}'
    else if (pages.isNotEmpty)
      pages.last - pages.first == pages.length - 1
          ? 'pages ${pages.first + 1}–${pages.last + 1}'
          : '${pages.length} pages',
  ].join(', ');
}

String? _caution(Finding f) {
  final n = f.doubtful.length;
  return n == 0
      ? null
      : '${plural(n, 'row')} ${n == 1 ? 'rests' : 'rest'} on words that are not on the page ${n == 1 ? 'it names' : 'they name'}.';
}

/// What an assistant took out of the file for the person, the newest first.
class FindingsPane extends StatelessWidget {
  final DocSession session;
  final ViewState view;
  final DocActions actions;
  const FindingsPane({
    super.key,
    required this.session,
    required this.view,
    required this.actions,
  });

  @override
  Widget build(BuildContext context) {
    final all = session.findings.reversed.toList();
    if (all.isEmpty) {
      return Padding(
        padding: const EdgeInsets.all(16),
        child: Text(
          'What an assistant takes out of this file for you is listed here: '
          'tables, texts and pictures, to check, copy or save.',
          style: context.caption,
        ),
      );
    }
    return ListView(
      key: const PageStorageKey('side-extracted'),
      padding: const EdgeInsets.fromLTRB(8, 4, 8, 12),
      children: [
        for (final f in all)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: AgentFinding(
              key: ValueKey('finding-${f.id}'),
              title: f.title,
              detail: findingFacts(f),
              caution: _caution(f),
              onOpen: () {
                session.sawFinding(f);
                view.finding = f.id;
              },
              actions: [
                if (!f.pictures.isNotEmpty)
                  Button(
                    key: ValueKey('copy-${f.id}'),
                    onPressed: () => actions.copyFinding(f),
                    child: const Text('Copy'),
                  ),
                Button(
                  key: ValueKey('save-${f.id}'),
                  onPressed: () => actions.saveFinding(f),
                  child: const Text('Save…'),
                ),
                Tooltip(
                  message: 'Take it off this list',
                  child: IconButton(
                    key: ValueKey('drop-${f.id}'),
                    icon: const Icon(AppIcons.delete, size: 14),
                    onPressed: () => session.removeFinding(f),
                  ),
                ),
              ],
              child: f.isTable
                  ? FindingTable(columns: f.columns, rows: f.rows, most: 3)
                  : f.isText
                  ? Text(
                      f.text,
                      maxLines: 4,
                      overflow: TextOverflow.ellipsis,
                      style: context.small,
                    )
                  : null,
            ),
          ),
      ],
    );
  }
}

/// One of them beside the pages, all of it: a press on where a row was read
/// shows the place, with the table still in view.
class FindingPanel extends StatelessWidget {
  final DocSession session;
  final ViewState view;
  final Finding finding;
  final DocActions actions;
  const FindingPanel({
    super.key,
    required this.session,
    required this.view,
    required this.finding,
    required this.actions,
  });

  void _show(Source source) {
    if (source.quads.isEmpty) {
      session
        ..pick(null)
        ..goTo(source.page);
      return;
    }
    session
      ..pick(PickedText(source.page, source.quads, source.quote ?? ''))
      ..goTo(source.page, y: source.quads.first.bounds.top);
  }

  @override
  Widget build(BuildContext context) {
    final f = finding;
    final caution = _caution(f);
    return SafeArea(
      left: false,
      child: EvidencePanel(
        title: f.title,
        subtitle: findingFacts(f),
        closeTooltip: 'Close',
        onClose: () => view.finding = null,
        actions: [
          if (f.pictures.isEmpty)
            Tooltip(
              message: f.isTable ? 'Copy, to paste into a spreadsheet' : 'Copy',
              child: IconButton(
                key: const ValueKey('panel-copy'),
                icon: const Icon(AppIcons.copy, size: 16),
                onPressed: () => actions.copyFinding(f),
              ),
            ),
          Tooltip(
            message: f.isTable
                ? 'Save as a file for a spreadsheet'
                : f.isText
                ? 'Save as a text file'
                : 'Save the pictures',
            child: IconButton(
              key: const ValueKey('panel-save'),
              icon: const Icon(AppIcons.save, size: 16),
              onPressed: () => actions.saveFinding(f),
            ),
          ),
        ],
        child: ColoredBox(
          color: context.card,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (f.note != null || caution != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 2),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 6,
                    children: [
                      if (f.note != null) Text(f.note!, style: context.caption),
                      if (caution != null)
                        Hint(
                          caution,
                          icon: AppIcons.warning,
                          tone: ChipTone.warn,
                        ),
                    ],
                  ),
                ),
              Expanded(
                child: f.isTable
                    ? Padding(
                        padding: const EdgeInsets.fromLTRB(8, 6, 8, 8),
                        child: FindingTable(
                          columns: f.columns,
                          rows: f.rows,
                          sources: [
                            for (final s in f.sources)
                              s == null ? null : 'Page ${s.page + 1}',
                          ],
                          doubtful: f.doubtful,
                          onSource: (i) => _show(f.sources[i]!),
                        ),
                      )
                    : f.isText
                    ? SingleChildScrollView(
                        padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                        child: SelectableText(f.text, style: context.body),
                      )
                    : _Pictures(session: session, finding: f, actions: actions),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Pictures extends StatelessWidget {
  final DocSession session;
  final Finding finding;
  final DocActions actions;
  const _Pictures({
    required this.session,
    required this.finding,
    required this.actions,
  });

  @override
  Widget build(BuildContext context) => ListView(
    padding: const EdgeInsets.all(12),
    children: [
      for (final (i, one) in finding.pictures.indexed)
        Padding(
          key: ValueKey('found-picture-$i'),
          padding: const EdgeInsets.only(bottom: 12),
          child: Row(
            children: [
              _Look(session: session, picture: one),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    HyperlinkButton(
                      onPressed: () => session.goTo(
                        one.page,
                        y: one.drawing.quad.bounds.top,
                      ),
                      child: Text('Page ${one.page + 1}'),
                    ),
                    Padding(
                      padding: const EdgeInsets.only(left: 12),
                      child: Text(
                        '${one.width} × ${one.height} pixels, ${one.format == 'jpg' ? 'JPEG' : 'PNG'}',
                        style: context.caption,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
    ],
  );
}

/// A picture as it stands on its page, small.
class _Look extends StatefulWidget {
  final DocSession session;
  final FoundPicture picture;
  const _Look({required this.session, required this.picture});

  @override
  State<_Look> createState() => _LookState();
}

class _LookState extends State<_Look> {
  Uint8List? _png;

  @override
  void initState() {
    super.initState();
    unawaited(_draw().catchError((_) {}));
  }

  Future<void> _draw() async {
    final box = widget.picture.drawing.quad.bounds;
    final size = math.max(box.width, box.height);
    final r = await widget.session.picture(
      widget.picture.page,
      scale: math.min(3, 240 / math.max(1, size)),
      clip: [box.left, box.top, box.right, box.bottom],
    );
    final png = base64Decode(r['png'] as String);
    if (mounted) setState(() => _png = png);
  }

  @override
  Widget build(BuildContext context) => Container(
    width: 120,
    height: 90,
    decoration: BoxDecoration(
      color: context.sheet,
      border: Border.all(color: context.stroke),
      borderRadius: Metrics.controlRadius,
    ),
    clipBehavior: Clip.antiAlias,
    child: _png == null
        ? null
        : Image.memory(_png!, fit: BoxFit.contain, gaplessPlayback: true),
  );
}
