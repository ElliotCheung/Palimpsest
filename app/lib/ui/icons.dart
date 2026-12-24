// Names follow the roles the app gives its icons, so a glyph is swapped here.
// ignore_for_file: constant_identifier_names
import 'package:flutter/widgets.dart' show IconData;
import 'package:paper_clay/icon_font.dart';

/// Phosphor Icons, regular weight: rounded line glyphs that sit with the warm
/// paper-and-clay look. The font comes with the paper_clay package
/// (fonts/Phosphor.ttf, MIT). A release build keeps only the glyphs named
/// here. One place maps the app's names to glyphs, so icons stay consistent;
/// the comment on each one is its Phosphor name, to look a glyph up at
/// phosphoricons.com.
abstract final class AppIcons {
  /// check
  static const accept = IconData(0xe182, fontFamily: _font);

  /// plus
  static const add = IconData(0xe3d4, fontFamily: _font);

  /// arrow-left
  static const back = IconData(0xe058, fontFamily: _font);

  /// text-b
  static const bold = IconData(0xe5be, fontFamily: _font);

  /// bookmark
  static const bookmark = IconData(0xe0ea, fontFamily: _font);

  /// x
  static const cancel = IconData(0xe4f6, fontFamily: _font);

  /// caret-down
  static const chevron_down = IconData(0xe136, fontFamily: _font);

  /// caret-left
  static const chevron_left = IconData(0xe138, fontFamily: _font);

  /// caret-right
  static const chevron_right = IconData(0xe13a, fontFamily: _font);

  /// caret-up
  static const chevron_up = IconData(0xe13c, fontFamily: _font);

  /// chat-text
  static const comment = IconData(0xe17a, fontFamily: _font);

  /// check-circle
  static const completed = IconData(0xe184, fontFamily: _font);

  /// copy
  static const copy = IconData(0xe1ca, fontFamily: _font);

  /// trash
  static const delete = IconData(0xe4a6, fontFamily: _font);

  /// file-text
  static const document = IconData(0xe23a, fontFamily: _font);

  /// arrow-down
  static const down = IconData(0xe03e, fontFamily: _font);

  /// pencil-simple
  static const edit = IconData(0xe3b4, fontFamily: _font);

  /// warning-circle
  static const error_badge = IconData(0xe4e2, fontFamily: _font);

  /// corners-out
  static const fit_page = IconData(0xe1d0, fontFamily: _font);

  /// arrows-horizontal
  static const fit_width = IconData(0xeb06, fontFamily: _font);

  /// folder-open
  static const folder_open = IconData(0xe256, fontFamily: _font);

  /// textbox
  static const form = IconData(0xeb0a, fontFamily: _font);

  /// highlighter
  static const highlight = IconData(0xec76, fontFamily: _font);

  /// clock-counter-clockwise
  static const history = IconData(0xe1a0, fontFamily: _font);

  /// image
  static const image = IconData(0xe2ca, fontFamily: _font);

  /// info
  static const info = IconData(0xe2ce, fontFamily: _font);

  /// text-italic
  static const italic = IconData(0xe5c0, fontFamily: _font);

  /// arrows-in-line-vertical
  static const join = IconData(0xe532, fontFamily: _font);

  /// key
  static const key = IconData(0xe2d6, fontFamily: _font);

  /// link
  static const link = IconData(0xe2e2, fontFamily: _font);

  /// link-break
  static const link_off = IconData(0xe2e4, fontFamily: _font);

  /// flow-arrow
  static const run_on = IconData(0xe6ec, fontFamily: _font);

  /// list-bullets
  static const list = IconData(0xe2f2, fontFamily: _font);

  /// lock
  static const lock = IconData(0xe2fa, fontFamily: _font);

  /// lock-open
  static const lock_open = IconData(0xe306, fontFamily: _font);

  /// dots-three
  static const more = IconData(0xe1fe, fontFamily: _font);

  /// arrows-out-cardinal
  static const move = IconData(0xe0a4, fontFamily: _font);

  /// moon
  static const moon = IconData(0xe330, fontFamily: _font);

  /// note
  static const note = IconData(0xe348, fontFamily: _font);

  /// tree-structure
  static const outline = IconData(0xe67c, fontFamily: _font);

  /// file
  static const page = IconData(0xe230, fontFamily: _font);

  /// files
  static const pages = IconData(0xe710, fontFamily: _font);

  /// paragraph
  static const paragraph = IconData(0xe960, fontFamily: _font);

  /// cursor-text
  static const read = IconData(0xe7d8, fontFamily: _font);

  /// arrow-u-up-right
  static const redo = IconData(0xe08c, fontFamily: _font);

  /// robot
  static const robot = IconData(0xe762, fontFamily: _font);

  /// floppy-disk
  static const save = IconData(0xe248, fontFamily: _font);

  /// floppy-disk-back
  static const save_copy = IconData(0xeaf4, fontFamily: _font);

  /// magnifying-glass
  static const search = IconData(0xe30c, fontFamily: _font);

  /// gear-six
  static const settings = IconData(0xe272, fontFamily: _font);

  /// signature
  static const signature = IconData(0xebac, fontFamily: _font);

  /// split-vertical
  static const split = IconData(0xe876, fontFamily: _font);

  /// text-strikethrough
  static const strike = IconData(0xe5c2, fontFamily: _font);

  /// sun
  static const sun = IconData(0xe472, fontFamily: _font);

  /// swap
  static const swap = IconData(0xe83c, fontFamily: _font);

  /// table
  static const table = IconData(0xe476, fontFamily: _font);

  /// text-t
  static const text = IconData(0xe48a, fontFamily: _font);

  /// text-underline
  static const underline = IconData(0xe5c4, fontFamily: _font);

  /// arrow-u-up-left
  static const undo = IconData(0xe08a, fontFamily: _font);

  /// arrow-up
  static const up = IconData(0xe08e, fontFamily: _font);

  /// eye
  static const view = IconData(0xe220, fontFamily: _font);

  /// warning
  static const warning = IconData(0xe4e0, fontFamily: _font);

  /// magnifying-glass-plus
  static const zoom_in = IconData(0xe310, fontFamily: _font);

  /// magnifying-glass-minus
  static const zoom_out = IconData(0xe30e, fontFamily: _font);
}

const _font = iconFont;
