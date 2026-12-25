import 'dart:async';

import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';

import 'theme.dart';

/// An edge or a corner of a frame, by which it is made wider or higher.
enum FrameEdge {
  left,
  right,
  bottom,
  topLeft,
  topRight,
  bottomLeft,
  bottomRight,
}

/// The mouse pointer over each kind of thing, as the system the app runs on
/// shows it. A widget says what a thing is and asks here; it names no pointer.
///
/// | Over | Windows and Linux | macOS |
/// |---|---|---|
/// | what a drag moves | arrows to four sides | open hand, closed while it goes |
/// | an edge or a corner | arrows its way | the frame's own arrows |
/// | words | the bar for text | the same |
/// | a link | hand | the same |
/// | anything else, a button too | arrow | the same |
///
/// The hand is for links only: Windows and macOS both keep it for them.
/// docs/keys-and-pointers.md says where that is written.
abstract final class Pointers {
  static const MouseCursor arrow = SystemMouseCursors.basic,
      words = SystemMouseCursors.text,
      link = SystemMouseCursors.click,
          /// The next click, or a drag, says where something goes.
          place =
          SystemMouseCursors.precise,
          /// What is held or waits cannot go here.
          no =
          SystemMouseCursors.forbidden;

  /// What a drag takes elsewhere. Flutter has no four arrows on a Mac, and
  /// would show the plain arrow for them.
  static MouseCursor get movable =>
      AppKeys.mac ? SystemMouseCursors.grab : SystemMouseCursors.move;

  /// While it goes.
  static MouseCursor get moving =>
      AppKeys.mac ? SystemMouseCursors.grabbing : SystemMouseCursors.move;

  static MouseCursor resize(FrameEdge edge) {
    final arrows = switch (edge) {
      FrameEdge.left || FrameEdge.right => SystemMouseCursors.resizeLeftRight,
      FrameEdge.bottom => SystemMouseCursors.resizeUpDown,
      FrameEdge.topLeft ||
      FrameEdge.bottomRight => SystemMouseCursors.resizeUpLeftDownRight,
      FrameEdge.topRight ||
      FrameEdge.bottomLeft => SystemMouseCursors.resizeUpRightDownLeft,
    };
    return AppKeys.mac ? MacFramePointer(edge) : arrows;
  }
}

/// A Mac's pointer for the edge or the corner of a frame. Flutter has none for
/// a corner there. `macos/Runner/MainFlutterWindow.swift` shows the system's
/// own, which macOS has from version 15 on; before that it is the nearest one
/// Flutter knows.
class MacFramePointer extends MouseCursor {
  final FrameEdge edge;
  const MacFramePointer(this.edge);

  static const channel = MethodChannel('palimpsest/pointer');

  /// What Flutter shows meanwhile, and where macOS has no other.
  SystemMouseCursor get nearest => edge == FrameEdge.bottom
      ? SystemMouseCursors.resizeUpDown
      : SystemMouseCursors.resizeLeftRight;

  @override
  MouseCursorSession createSession(int device) =>
      _MacFrameSession(this, device);

  @override
  String get debugDescription => 'MacFramePointer(${edge.name})';

  @override
  bool operator ==(Object other) =>
      other is MacFramePointer && other.edge == edge;

  @override
  int get hashCode => edge.hashCode;
}

class _MacFrameSession extends MouseCursorSession {
  _MacFrameSession(MacFramePointer super.cursor, super.device);

  @override
  Future<void> activate() async {
    final pointer = cursor as MacFramePointer;
    // Flutter's own first: it puts that back by itself after a menu was open.
    // Both go the same way, so they arrive in this order.
    unawaited(
      SystemChannels.mouseCursor.invokeMethod<void>('activateSystemCursor', {
        'device': device,
        'kind': pointer.nearest.kind,
      }),
    );
    try {
      await MacFramePointer.channel.invokeMethod<bool>(
        'frame',
        pointer.edge.name,
      );
    } on MissingPluginException {
      // Not in this window: the nearest one stays.
    }
  }

  @override
  void dispose() {}
}

/// Keeps the pointer what it was while the button of the mouse is down,
/// wherever it goes: a hand that pulls an edge farther than it can go still
/// holds that edge. What is dragged may say which pointer that is ([take]).
class PointerHold extends StatefulWidget {
  final Widget child;
  const PointerHold({super.key, required this.child});

  static PointerHoldState? of(BuildContext context) =>
      context.findAncestorStateOfType<PointerHoldState>();

  @override
  State<PointerHold> createState() => PointerHoldState();
}

class PointerHoldState extends State<PointerHold> {
  MouseCursor? _held;
  int? _down;

  /// Shows [pointer] until the button is let go. Nothing where it is not a
  /// mouse that drags.
  void take(MouseCursor pointer) {
    if (_down == null || pointer == _held) return;
    setState(() => _held = pointer);
  }

  /// The pointer once the button is down on something: a hand closes.
  static MouseCursor _pressed(MouseCursor pointer) =>
      pointer == Pointers.movable ? Pointers.moving : pointer;

  void _press(PointerDownEvent event) {
    if (event.kind != PointerDeviceKind.mouse ||
        event.buttons & kPrimaryMouseButton == 0) {
      return;
    }
    _down = event.pointer;
    final under = HitTestResult();
    WidgetsBinding.instance.hitTestInView(under, event.position, event.viewId);
    for (final entry in under.path) {
      if (entry.target case MouseTrackerAnnotation(
        :final cursor,
      ) when cursor != MouseCursor.defer) {
        take(_pressed(cursor));
        return;
      }
    }
    take(Pointers.arrow);
  }

  void _letGo(PointerEvent event) {
    if (event.pointer != _down) return;
    setState(() => _down = _held = null);
  }

  @override
  Widget build(BuildContext context) => Listener(
    onPointerDown: _press,
    onPointerUp: _letGo,
    onPointerCancel: _letGo,
    child: Stack(
      fit: StackFit.expand,
      children: [
        widget.child,
        if (_held case final held?)
          // Over everything, and in the way of nothing.
          MouseRegion(
            cursor: held,
            opaque: false,
            hitTestBehavior: HitTestBehavior.translucent,
          ),
      ],
    ),
  );
}
