import 'dart:io';
import 'dart:ui' as ui;

import 'package:fluent_ui/fluent_ui.dart';
import 'package:paper_clay/tokens.dart';
import 'package:path/path.dart' as p;

import 'dialogs.dart';
import 'theme.dart';
import 'widgets/common.dart';

/// A signature to put on a page: the file it is in, and whether that file
/// was written only for this (one just drawn).
typedef Signature = ({String file, bool drawn});

/// Asks the person for their signature: drawn here with the mouse or a pen,
/// or a picture of it from a file ([choose] asks for that file). Answers
/// null when they leave it.
///
/// A signature goes on the page as a picture. It is not a digital
/// certificate, and nothing of it is kept once it is on the page.
Future<Signature?> askSignature(
  BuildContext context, {
  required Future<String?> Function() choose,
}) => paperDialog<Signature>(context, (context) => _SignatureDialog(choose));

class _SignatureDialog extends StatefulWidget {
  final Future<String?> Function() choose;
  const _SignatureDialog(this.choose);

  @override
  State<_SignatureDialog> createState() => _SignatureDialogState();
}

class _SignatureDialogState extends State<_SignatureDialog> {
  static const _pad = Size(480, 180);

  /// The strokes drawn, each the points the pen went through.
  final _strokes = <List<Offset>>[];
  bool _working = false;

  void _down(Offset at) => setState(() => _strokes.add([at]));

  void _moveTo(Offset at) {
    if (_strokes.isEmpty) return;
    final inside = Offset(
      at.dx.clamp(0, _pad.width),
      at.dy.clamp(0, _pad.height),
    );
    setState(() => _strokes.last.add(inside));
  }

  Future<void> _use() async {
    if (_strokes.isEmpty || _working) return;
    setState(() => _working = true);
    try {
      final file = await writeSignature(_strokes);
      if (mounted) Navigator.pop(context, (file: file, drawn: true));
    } catch (e) {
      if (!mounted) return;
      setState(() => _working = false);
      refused(context, e);
    }
  }

  Future<void> _choose() async {
    final file = await widget.choose();
    if (file != null && mounted) {
      Navigator.pop(context, (file: file, drawn: false));
    }
  }

  @override
  Widget build(BuildContext context) => PaperDialog(
    constraints: const BoxConstraints(maxWidth: 560),
    title: const Text('Your signature'),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Draw it here with the mouse or a pen, or use a picture of it. It '
          'goes on the page as a picture, and you say where.',
          style: context.body,
        ),
        const SizedBox(height: 12),
        Container(
          key: const ValueKey('signature-pad'),
          width: _pad.width,
          height: _pad.height,
          decoration: BoxDecoration(
            color: context.sheet,
            border: Border.all(color: context.stroke),
          ),
          child: MouseRegion(
            cursor: SystemMouseCursors.precise,
            child: Listener(
              behavior: HitTestBehavior.opaque,
              onPointerDown: (e) => _down(e.localPosition),
              onPointerMove: (e) => _moveTo(e.localPosition),
              child: CustomPaint(
                size: _pad,
                painter: _Strokes(_strokes, sheetInk),
              ),
            ),
          ),
        ),
        const SizedBox(height: 10),
        Hint(
          'This is a picture of your signature, not a digital certificate: it '
          'does not prove who signed or that the file is unchanged.',
        ),
      ],
    ),
    actions: [
      HyperlinkButton(
        key: const ValueKey('signature-choose'),
        onPressed: _working ? null : _choose,
        child: const Text('Use a picture…'),
      ),
      Button(
        key: const ValueKey('signature-clear'),
        onPressed: _strokes.isEmpty || _working
            ? null
            : () => setState(_strokes.clear),
        child: const Text('Start again'),
      ),
      Button(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(
        key: const ValueKey('signature-use'),
        onPressed: _strokes.isEmpty || _working ? null : _use,
        child: const Text('Put it on a page'),
      ),
    ],
  );
}

/// One stroke as a smooth line through its points.
Path _strokePath(List<Offset> points) {
  final path = Path()..moveTo(points.first.dx, points.first.dy);
  if (points.length == 1) {
    // A dot: a line too short to see would not be drawn at all.
    return path..lineTo(points.first.dx + 0.01, points.first.dy);
  }
  for (var i = 1; i < points.length - 1; i++) {
    final mid = (points[i] + points[i + 1]) / 2;
    path.quadraticBezierTo(points[i].dx, points[i].dy, mid.dx, mid.dy);
  }
  return path..lineTo(points.last.dx, points.last.dy);
}

Paint _pen(Color ink) => Paint()
  ..color = ink
  ..style = PaintingStyle.stroke
  ..strokeWidth = 2.2
  ..strokeCap = StrokeCap.round
  ..strokeJoin = StrokeJoin.round
  ..isAntiAlias = true;

class _Strokes extends CustomPainter {
  final List<List<Offset>> strokes;
  final Color ink;
  _Strokes(this.strokes, this.ink);

  @override
  void paint(Canvas canvas, Size size) {
    final pen = _pen(ink);
    for (final stroke in strokes) {
      canvas.drawPath(_strokePath(stroke), pen);
    }
  }

  @override
  bool shouldRepaint(_Strokes old) => true;
}

/// Writes [strokes] as a PNG with nothing behind the ink, cut to what was
/// drawn, into a folder of its own among the temporary files. Answers the
/// file's path.
Future<String> writeSignature(List<List<Offset>> strokes) async {
  var bounds = Rect.fromPoints(strokes.first.first, strokes.first.first);
  for (final stroke in strokes) {
    for (final point in stroke) {
      bounds = bounds.expandToInclude(Rect.fromPoints(point, point));
    }
  }
  bounds = bounds.inflate(4);
  // Three pixels to each one drawn, so it stays sharp when printed.
  const scale = 3.0;
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder)
    ..scale(scale)
    ..translate(-bounds.left, -bounds.top);
  final pen = _pen(sheetInk);
  for (final stroke in strokes) {
    canvas.drawPath(_strokePath(stroke), pen);
  }
  final picture = recorder.endRecording();
  final image = await picture.toImage(
    (bounds.width * scale).ceil(),
    (bounds.height * scale).ceil(),
  );
  try {
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    if (data == null) throw const FileSystemException('No picture was made.');
    final folder = await Directory.systemTemp.createTemp('palimpsest-sign-');
    final file = File(p.join(folder.path, 'signature.png'));
    await file.writeAsBytes(data.buffer.asUint8List(), flush: true);
    return file.path;
  } finally {
    image.dispose();
    picture.dispose();
  }
}
