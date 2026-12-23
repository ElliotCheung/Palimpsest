// Typing into a paragraph. The words of the line that was typed in stay
// where they fit; the ones that no longer fit move to the next line, and
// words come up from it when there is room, line after line until one ends
// where it did. Lines the change does not reach are not written again.
#include "engine.h"

#include <algorithm>

namespace palimpsest {

namespace {

// Thrown when the words cannot be moved between lines; the change is then
// made inside its line, as editLine makes it.
struct NoWrap {};

struct Piece {
  LineAtom::Kind kind = LineAtom::G;
  int run = -1;         // the run it is written by, or whose font it is in
  int atom = -1;        // that run's atom, when it is still written by it
  int home = -1;        // the line a piece of the page stands in; -1 when typed
  bool fresh = false;   // no longer written by its own show operator
  bool between = false; // room between two runs, set by position alone
  bool brk = false;     // where a line ended; nothing is drawn
  uint8_t join = 0;     // for brk: how the two lines read together
  bool soft = false;    // the hyphen of a broken word
  bool tied = false;    // room that is no place for a line to end: a thin space, the white under a rule
  bool stretch = false; // a kern next to a space: what a justified line added to that space
  int rule = -1;        // the rule drawn over or under it (a root's bar, an underline), if one is
  float at = 0;         // where it stood along its line, for a piece of the page
  float w = 0;          // page points
  float extra = 0;      // more room after it
  std::string fontRes;  // a font resource other than its run's
  std::string bytes;    // the character code, when fresh
  bool blank = false;   // a space glyph
  std::u32string text;
  // How a glyph is set, wherever it is moved to: the font resource it is in,
  // its size on the page, how far it stands above its line's baseline (an
  // exponent does, an index stands below), and its advance in ems.
  int src = -1;         // the run it was read from, or whose font state it shares
  std::string face;
  float em = 0;
  float lift = 0;
  float unit = 0;
  bool spaceCode = false;  // the one-byte code 32, which takes word spacing
  // In the run that writes it now: a size and a rise other than that run's.
  float size = 0;
  bool lifted = false;
  float rise = 0;
};

struct Token {
  enum Kind : uint8_t { Word, Glue, Hyph, Zero } kind = Word;
  std::vector<Piece> pieces;
  float w = 0;
  int chars = 0;      // characters of the paragraph's text it stands for
  int oldBreak = -1;  // the line (its place in the paragraph) that ended here
  int last = -1;      // place of its last piece in the changed sequence
};

std::string codeBytes(uint32_t code, int nbytes) {
  std::string out;
  for (int i = nbytes - 1; i >= 0; i--) out += static_cast<char>((code >> (8 * i)) & 0xFF);
  return out;
}

float median(std::vector<float> values) {
  if (values.empty()) return 0;
  std::sort(values.begin(), values.end());
  return values[values.size() / 2];
}

std::u32string tidy(const std::string& text) {
  std::u32string out = utf32(text);
  for (char32_t& ch : out)
    if (ch == U'\n' || ch == U'\r' || ch == U'\t' || ch == 0xA0) ch = U' ';
  return out;
}

bool glue(const Piece& p) {
  return !p.brk && !p.tied && (p.kind == LineAtom::Gap || p.kind == LineAtom::XGap || p.blank ||
                    (p.kind == LineAtom::G && p.text == U" "));
}

int units16(const std::u32string& text, size_t upTo) {
  int n = 0;
  for (size_t i = 0; i < upTo && i < text.size(); i++) n += text[i] > 0xFFFF ? 2 : 1;
  return n;
}

float startOf(const Line& line) { return dot(line.origin, line.dir); }

// How far a run's baseline stands above its line's.
float liftOf(const Run& run, const Line& line) {
  return dot(fz_make_point(run.origin.x - line.origin.x, run.origin.y - line.origin.y), line.up);
}

// What each run of a changed line now holds and where it starts.
struct Layout {
  std::vector<float> newStart, newWidth;
  std::vector<char> hasStart, changed;
  std::set<int> lines;
  explicit Layout(size_t runs) : newStart(runs, 0), newWidth(runs, 0), hasStart(runs, 0), changed(runs, 0) {}
};

void segmentsOf(const Run& run, const PageModel& m, const std::vector<const Piece*>& mine,
                std::vector<Segment>& segments) {
  // A space is a number of its own, so that two spaces read back as two.
  bool spaceBefore = false;
  auto kern = [&](Segment& seg, float w, bool space = false) {
    // Page points per em of kern: a kern counts in the size in force.
    const float unit = (seg.size != 0 ? seg.size : run.size) * run.scale * run.sx;
    if (std::fabs(unit) < 1e-6f || std::fabs(w) < 1e-5f) return;
    const float number = -w * 1000.0f / unit;
    const bool apart = space && spaceBefore;
    spaceBefore = space;
    if (!seg.items.empty() && seg.items.back().kern && !apart)
      seg.items.back().number += number;
    else {
      Segment::Item item;
      item.kern = true;
      item.number = number;
      seg.items.push_back(std::move(item));
    }
  };
  auto glyph = [&](Segment& seg, const std::string& bytes) {
    if (!seg.items.empty() && !seg.items.back().kern)
      seg.items.back().bytes += bytes;
    else {
      Segment::Item item;
      item.bytes = bytes;
      seg.items.push_back(std::move(item));
    }
  };
  for (const Piece* p : mine) {
    const Piece& piece = *p;
    const bool inked = piece.kind == LineAtom::G;
    // Room between letters is set in whatever is in force.
    const bool follow = !inked && !segments.empty();
    const std::string res = follow ? segments.back().fontRes : piece.fontRes;
    const float size = follow ? segments.back().size : (inked ? piece.size : 0);
    const bool lifted = follow ? segments.back().lifted : (inked && piece.lifted);
    const float rise = follow ? segments.back().rise : (inked ? piece.rise : 0);
    if (segments.empty() || segments.back().fontRes != res || segments.back().size != size ||
        segments.back().lifted != lifted || (lifted && segments.back().rise != rise)) {
      segments.emplace_back();
      segments.back().fontRes = res;
      segments.back().size = size;
      segments.back().lifted = lifted;
      segments.back().rise = rise;
    }
    Segment& seg = segments.back();
    if (inked) {
      if (piece.fresh) {
        glyph(seg, piece.bytes);
      } else {
        const Atom& atom = m.runs[piece.run].atoms[piece.atom];
        glyph(seg, codeBytes(atom.code, atom.nbytes));
      }
      kern(seg, piece.extra);
      spaceBefore = false;
    } else {
      kern(seg, piece.w + piece.extra, piece.kind != LineAtom::K);
    }
  }
}

// Writes what line `li` now holds into the show operators of its own runs.
void setLine(const PageModel& m, int li, const std::vector<Piece>& pieces, Layout& L, Mods& mods) {
  const Line& line = m.lines[li];
  L.lines.insert(li);
  std::map<int, std::vector<const Piece*>> held;
  float x = 0;
  for (const Piece& piece : pieces) {
    if (piece.between) {
      x += piece.w + piece.extra;
      continue;
    }
    if (!L.hasStart[piece.run]) {
      L.hasStart[piece.run] = 1;
      L.newStart[piece.run] = x;
    }
    held[piece.run].push_back(&piece);
    x += piece.w + piece.extra;
  }
  for (int ri : line.runs) {
    const Run& run = m.runs[ri];
    const std::vector<const Piece*>& mine = held[ri];
    bool same = mine.size() == run.atoms.size();
    for (size_t k = 0; same && k < mine.size(); k++) {
      const Piece& piece = *mine[k];
      same = !piece.fresh && piece.atom == static_cast<int>(k) && piece.extra == 0 &&
             std::fabs(piece.w - run.atoms[k].adv * run.sx) < 1e-4f;
    }
    float width = 0;
    for (const Piece* piece : mine) width += piece->w + piece->extra;
    L.newWidth[ri] = width;
    if (same || mine.empty()) continue;  // an emptied run is cleared when the pens are set
    L.changed[ri] = 1;
    ShowMod& mod = mods.shows[run.op];
    mod.replace = true;
    segmentsOf(run, m, mine, mod.segments);
  }
}

// Runs set at a place of their own are moved to where their line now has
// them; runs that follow on from the one before move with it.
void setPens(const PageModel& m, const Layout& L, Mods& mods) {
  float carried = 0;  // how far the pen is from where it was, after the last run
  for (size_t j = 0; j < m.runs.size(); j++) {
    const Run& run = m.runs[j];
    const bool mine = run.line >= 0 && L.lines.count(run.line) > 0;
    const float base = run.explicitPos ? 0 : carried;
    const float oldWidth = run.width * run.sx;
    if (mine && run.glyphs > 0 && !L.hasStart[j]) {
      // Nothing of it is left.
      ShowMod& mod = mods.shows[run.op];
      mod.replace = true;
      mod.segments.clear();
      carried = base - oldWidth;
      continue;
    }
    float wanted = 0;
    if (mine) {
      const Line& line = m.lines[run.line];
      const float old = dot(fz_make_point(run.origin.x - line.origin.x, run.origin.y - line.origin.y), line.dir);
      wanted = L.newStart[j] - old;
    }
    const float correction = wanted - base;
    if (std::fabs(correction) > 0.004f && run.sx > 0) mods.shows[run.op].before = correction / run.sx;
    const float width = (mine && L.changed[j]) ? L.newWidth[j] : oldWidth;
    carried = wanted + (width - oldWidth);
  }
}

// Makes room under a paragraph that grew (`by` > 0, in points), or closes
// the room left by one that got shorter: what stands below it in its column
// moves, down to the first stretch of white that can take up the difference.
// Past that, the page stays as it was.
void shiftBelow(const PageModel& m, const Para& para, float by, Mods& mods) {
  const Line& last = m.lines[para.lines.back()];
  if (std::fabs(last.dir.y) > 0.02f || last.dir.x <= 0 || last.up.y >= 0) return;  // upright pages only
  float xl = 1e9f;
  // Of the column it ends in.
  for (size_t i = static_cast<size_t>(para.split); i < para.lines.size(); i++)
    xl = std::min(xl, m.lines[para.lines[i]].origin.x);
  const float xr = para.right;
  const fz_rect lastBox = fz_rect_from_quad(last.quad);
  const float baseline = last.origin.y;
  struct Item {
    float top, bottom;
    char kind;
    int index;
  };
  std::vector<Item> items;
  auto below = [&](const fz_rect& box) {
    return box.y0 > baseline + 0.15f * last.em && std::min(xr, box.x1) - std::max(xl, box.x0) > 1.0f;
  };
  std::set<int> own(para.lines.begin(), para.lines.end());
  // A page's number, alone on the lowest line of the page, stays where it
  // is, whatever its size: it is no part of the text above it.
  auto blank = [](const Line& line) { return line.text.find_first_not_of(U' ') == std::u32string::npos; };
  auto folio = [&](size_t index) {
    const Line& line = m.lines[index];
    const size_t from = line.text.find_first_not_of(U' '), to = line.text.find_last_not_of(U' ');
    if (from == std::u32string::npos || to - from + 1 > 6) return false;
    for (size_t i = from; i <= to; i++) {
      const char32_t ch = line.text[i];
      const bool roman = ch == U'i' || ch == U'v' || ch == U'x' || ch == U'l' || ch == U'c' || ch == U'I' ||
                         ch == U'V' || ch == U'X' || ch == U'L' || ch == U'C';
      if (!(ch >= U'0' && ch <= U'9') && !roman) return false;
    }
    for (size_t i = 0; i < m.lines.size(); i++)
      if (i != index && !blank(m.lines[i]) && m.lines[i].origin.y > line.origin.y - 0.3f * line.em) return false;
    return true;
  };
  for (size_t i = 0; i < m.lines.size(); i++) {
    if (own.count(static_cast<int>(i)) || folio(i)) continue;
    // A line of text is below when its baseline is: the box of a formula's
    // tall signs says little about where it stands.
    const Line& line = m.lines[i];
    const fz_rect box = fz_rect_from_quad(line.quad);
    if (line.origin.y > baseline + 0.3f * last.em && std::min(xr, box.x1) - std::max(xl, box.x0) > 1.0f)
      items.push_back({std::max(box.y0, baseline + 0.15f * last.em), box.y1, 't', static_cast<int>(i)});
  }
  for (size_t i = 0; i < m.drawings.size(); i++) {
    const fz_rect box = fz_rect_from_quad(m.drawings[i].quad);
    if (below(box)) items.push_back({box.y0, box.y1, 'd', static_cast<int>(i)});
  }
  for (size_t i = 0; i < m.paths.size(); i++)
    if (below(m.paths[i].box)) items.push_back({m.paths[i].box.y0, m.paths[i].box.y1, 'p', static_cast<int>(i)});
  std::sort(items.begin(), items.end(), [](const Item& a, const Item& b) { return a.top < b.top; });

  const float usual = std::max(0.0f, para.leading - (lastBox.y1 - lastBox.y0));  // white between two of its lines
  std::vector<float> moves(items.size(), 0);
  float cursor = lastBox.y1;
  if (by > 0) {
    // Each stretch of white clearly wider than the white between two lines
    // gives what it has to spare, the nearest first; what stands after it
    // moves by what is still needed. So the things far below stay.
    float needed = by;
    for (size_t i = 0; i < items.size() && needed > 0.01f; i++) {
      const float gap = items[i].top - cursor;
      const float spare = gap > usual + 4.0f ? gap - (usual + 3.0f) : 0.0f;
      needed -= std::min(spare, needed);
      if (needed <= 0.01f) break;
      moves[i] = needed;
      cursor = std::max(cursor, items[i].bottom);
    }
    if (needed > 0.01f && m.bounds.y1 - cursor < needed + 30.0f)
      throw Error("no-room", "There is no room left under this paragraph for another line.");
    // The page's running text ends somewhere, and under it may stand a page
    // number or a footer. What moves may go lower than the text did, but
    // not into that.
    float textEnd = lastBox.y1, lowest = lastBox.y1 + by;
    std::vector<char> moved(m.lines.size(), 0);
    for (size_t i = 0; i < items.size(); i++) {
      if (moves[i] < 0.01f) continue;
      lowest = std::max(lowest, items[i].bottom + moves[i]);
      if (items[i].kind == 't') moved[static_cast<size_t>(items[i].index)] = 1;
    }
    // (Small print at the foot of a page can run to several lines too; the
    // running text is of this paragraph's size, or near it.)
    for (const Line& line : m.lines)
      if (line.para >= 0 && m.paras[static_cast<size_t>(line.para)].lines.size() >= 2 && line.em >= 0.9f * last.em)
        textEnd = std::max(textEnd, fz_rect_from_quad(line.quad).y1);
    if (lowest > textEnd + 0.5f) {
      float under = 1e9f;  // the top of what stands under the text
      for (size_t i = 0; i < m.lines.size(); i++) {
        if (moved[i] || own.count(static_cast<int>(i)) || blank(m.lines[i])) continue;
        const fz_rect box = fz_rect_from_quad(m.lines[i].quad);
        if (box.y0 >= textEnd - 1.0f) under = std::min(under, box.y0);
      }
      if (lowest + 0.6f * para.leading > under)
        throw Error("no-room", "There is no room left on the page under this paragraph for another line.");
    }
  } else {
    // What follows closely comes up with it, as far as the first stretch of
    // white that sets things apart.
    const float keep = std::max(1.0f, 0.75f * usual);
    for (size_t i = 0; i < items.size(); i++) {
      if (items[i].top - cursor >= keep + 0.5f * para.leading) break;
      moves[i] = by;
      cursor = std::max(cursor, items[i].bottom);
    }
  }
  for (size_t i = 0; i < items.size(); i++) {
    if (std::fabs(moves[i]) < 0.01f) continue;
    const Item& item = items[i];
    const fz_point delta = fz_transform_vector(fz_make_point(0, moves[i]), fz_invert_matrix(m.pageCtm));
    if (item.kind == 't') {
      for (int ri : m.lines[item.index].runs) {
        ShowMod& mod = mods.shows[m.runs[ri].op];
        mod.move = true;
        mod.delta = delta;
      }
    } else if (item.kind == 'd') {
      DrawMod& mod = mods.draws[m.drawings[item.index].op];
      mod.move = true;
      mod.delta = delta;
    } else {
      mods.paths[m.paths[item.index].op] = delta;
    }
  }
}

json paraByLines(const PageModel& model, const std::vector<int>& lines, const std::vector<int>& at,
                 const std::vector<int>& len, const std::u32string& text) {
  json jat = json::array(), jlen = json::array();
  for (size_t i = 0; i < lines.size(); i++) {
    const int from = units16(text, static_cast<size_t>(at[i]));
    jat.push_back(from);
    jlen.push_back(units16(text, static_cast<size_t>(at[i] + len[i])) - from);
  }
  (void)model;
  return {{"lines", lines}, {"text", utf8(text)}, {"at", std::move(jat)}, {"len", std::move(jlen)}, {"wraps", true}};
}

// Another font, size or face for a stretch of a paragraph.
struct Restyle {
  size_t from = 0, to = 0;  // characters of the paragraph's text
  std::string family;       // empty: the family it is in
  int bold = -1, italic = -1;  // -1: as it is
  float size = 0;           // points on the page; 0: as it is
};

json setParagraph(Doc& doc, const json& request, const Restyle* restyle);

}  // namespace

json typeText(Doc& doc, const json& request) { return setParagraph(doc, request, nullptr); }

json styleText(Doc& doc, const json& request) {
  Restyle style;
  style.family = request.value("font", "");
  if (request.contains("bold") && request["bold"].is_boolean()) style.bold = request["bold"].get<bool>() ? 1 : 0;
  if (request.contains("italic") && request["italic"].is_boolean()) style.italic = request["italic"].get<bool>() ? 1 : 0;
  if (request.contains("size") && request["size"].is_number()) style.size = request["size"].get<float>();
  if (style.size != 0 && (style.size < 2 || style.size > 400)) throw Error("bad-request", "size is from 2 to 400 points.");
  if (style.family.empty() && style.bold < 0 && style.italic < 0 && style.size == 0)
    throw Error("bad-request", "Say what to change: font, size, bold or italic.");
  // from and to count as Dart counts characters; the paragraph is found first.
  style.from = static_cast<size_t>(std::max(0, request.value("from", 0)));
  style.to = request.contains("to") && request["to"].is_number_integer()
                 ? static_cast<size_t>(std::max(0, request["to"].get<int>()))
                 : static_cast<size_t>(-1);
  return setParagraph(doc, request, &style);
}

namespace {

json setParagraph(Doc& doc, const json& request, const Restyle* restyle) {
  const int page = pageOf(doc, request);
  if (request.contains("revision") && request["revision"].is_number_integer() &&
      request["revision"].get<int>() != doc.pageRev(page))
    throw Error("stale", "The page changed since it was read. Read it again.");
  auto model = modelOf(doc, page);
  const PageModel& m = *model;
  const int index = request.value("line", -1);
  if (index < 0 || index >= static_cast<int>(m.lines.size())) throw Error("no-item", "There is no such line.");
  if (!m.lines[index].editable)
    throw Error("locked", std::string("This text cannot be edited: ") + (m.lines[index].locked ? m.lines[index].locked : ""));
  if (!restyle && (!request.contains("text") || !request["text"].is_string()))
    throw Error("bad-request", "text is needed.");
  const Para para = m.paras.at(static_cast<size_t>(m.lines[index].para));  // a copy: the model goes when the page changes
  const std::u32string& now = para.text;
  const std::u32string want = restyle ? now : tidy(request["text"].get<std::string>());
  const int slots = static_cast<int>(para.lines.size());
  const fz_point headOrigin = m.lines[para.lines.front()].origin;

  auto described = [&](json result) {
    // The paragraph as the page now has it, found again by its first line.
    auto fresh = modelOf(doc, page);
    result["revision"] = fresh->revision;
    if (!result.contains("para")) {
      const int at = lineAt(*fresh, headOrigin);
      if (at >= 0 && fresh->lines[at].para >= 0)
        result["para"] = paraJson(*fresh, fresh->paras[static_cast<size_t>(fresh->lines[at].para)]);
    }
    return result;
  };

  if (want == now && !restyle) return described({{"changed", false}});
  if (want.find_first_not_of(U' ') == std::u32string::npos) {
    json remove = {{"doc", doc.id}, {"page", page}, {"lines", para.lines}};
    json result = removeItems(doc, remove);
    result["para"] = {{"lines", json::array()}, {"text", ""}, {"at", json::array()}, {"len", json::array()}, {"wraps", true}};
    result["revision"] = doc.pageRev(page);
    return result;
  }

  // What changed: the text between a common start and a common end.
  size_t prefix = 0;
  while (prefix < now.size() && prefix < want.size() && now[prefix] == want[prefix]) prefix++;
  size_t suffix = 0;
  while (suffix < now.size() - prefix && suffix < want.size() - prefix &&
         now[now.size() - 1 - suffix] == want[want.size() - 1 - suffix])
    suffix++;
  size_t a = prefix, b = now.size() - suffix;
  std::u32string typed = want.substr(prefix, want.size() - suffix - prefix);
  if (restyle) {
    // The stretch to set anew, counted as the window counts characters.
    auto place = [&](size_t units) {
      size_t i = 0, n = 0;
      while (i < now.size() && n < units) n += now[i++] > 0xFFFF ? 2 : 1;
      return i;
    };
    a = place(restyle->from);
    b = restyle->to == static_cast<size_t>(-1) ? now.size() : place(restyle->to);
    typed.clear();
    if (a >= b) return described({{"changed", false}});
  }

  // Inside one line, as editLine changes it: for a paragraph that does not
  // wrap, and when the words cannot be moved.
  auto inLine = [&]() -> json {
    int slot = -1;
    for (int k = 0; k < slots; k++) {
      const size_t from = static_cast<size_t>(para.at[k]), to = from + static_cast<size_t>(para.len[k]);
      if (a >= from && b <= to && (a < to || k + 1 == slots || a == b)) {
        slot = k;
        break;
      }
    }
    if (slot < 0) throw Error("locked", "This paragraph cannot be set again; change one line of it at a time.");
    const Line& line = m.lines[para.lines[slot]];
    const size_t from = static_cast<size_t>(para.at[slot]);
    std::u32string text = now.substr(from, a - from) + typed + now.substr(b, from + static_cast<size_t>(para.len[slot]) - b);
    if (para.join[slot] == 2) text += line.text.back();
    json edit = {{"doc", doc.id}, {"page", page}, {"line", para.lines[slot]}, {"text", utf8(text)}};
    json result = editLine(doc, edit);
    result.erase("line");
    result.erase("text");
    return described(std::move(result));
  };
  if (!para.wraps && !restyle) return inLine();
  const char* const cannot = "This text cannot be set in another font here.";

  // The paragraph as pieces, line after line, with a mark where each ends.
  std::vector<Piece> pieces;
  std::vector<int> charPiece;
  bool spaceGlyphs = false;
  std::vector<float> lastGaps, allGaps;
  // Rules drawn with a line of the paragraph: the bar of a root or of a
  // fraction, an underline. Each goes where the text it was drawn for goes.
  struct Rule {
    int path;
    int slot;
    float from, to;       // along its line
    int first = -1;       // the first piece under it
    int glues = 0;
  };
  std::vector<Rule> rules;
  for (int k = 0; k < slots; k++) {
    const Line& line = m.lines[para.lines[k]];
    if (std::fabs(line.dir.y) > 0.02f || line.dir.x <= 0) continue;  // upright text only
    for (size_t pi = 0; pi < m.paths.size(); pi++) {
      const fz_rect& box = m.paths[pi].box;
      if (box.y1 - box.y0 > std::max(1.2f, 0.12f * line.em) || box.x1 - box.x0 < 0.25f * line.em) continue;
      const float height = line.origin.y - (box.y0 + box.y1) / 2;  // above the baseline
      const float from = box.x0 - line.origin.x, to = box.x1 - line.origin.x;
      if (height < -0.35f * line.em || height > 1.3f * line.em) continue;
      if (from < -0.15f * line.em || to > line.x1 + 0.15f * line.em) continue;
      rules.push_back({static_cast<int>(pi), k, from, to});
    }
  }
  for (int k = 0; k < slots; k++) {
    const int li = para.lines[k];
    const Line& line = m.lines[li];
    const int softAt = para.join[k] == 2 ? static_cast<int>(line.atoms.size()) - 1 : -1;
    float along = 0;
    for (size_t i = 0; i < line.atoms.size(); i++) {
      const LineAtom& atom = line.atoms[i];
      Piece piece;
      piece.at = along;
      for (size_t r = 0; r < rules.size(); r++) {
        const float mid = along + atom.w / 2;
        if (rules[r].slot == k && mid >= rules[r].from && mid <= rules[r].to) piece.rule = static_cast<int>(r);
      }
      along += atom.w;
      piece.kind = atom.kind;
      piece.run = atom.run;
      piece.atom = atom.atom;
      piece.home = li;
      piece.between = atom.atom < 0;
      piece.w = atom.w;
      piece.text = atom.text;
      piece.blank = atom.kind == LineAtom::G && atom.text == U" ";
      piece.soft = static_cast<int>(i) == softAt;
      if (atom.kind == LineAtom::G && atom.atom >= 0) {
        const Run& from = m.runs[atom.run];
        piece.src = atom.run;
        piece.face = from.fontRes;
        piece.em = from.em;
        piece.lift = liftOf(from, line);
      }
      spaceGlyphs = spaceGlyphs || piece.blank;
      if ((atom.kind == LineAtom::Gap || atom.kind == LineAtom::XGap) && atom.w < 1.2f * line.em) {
        allGaps.push_back(atom.w);
        if (k + 1 == slots) lastGaps.push_back(atom.w);
      }
      if (!piece.soft)
        for (size_t c = 0; c < atom.text.size(); c++) charPiece.push_back(static_cast<int>(pieces.size()));
      pieces.push_back(std::move(piece));
    }
    if (k + 1 < slots) {
      Piece mark;
      mark.brk = true;
      mark.join = para.join[k];
      mark.home = k;
      mark.kind = LineAtom::K;
      if (mark.join == 1) charPiece.push_back(static_cast<int>(pieces.size()));
      pieces.push_back(std::move(mark));
    }
  }
  if (charPiece.size() != now.size()) {
    if (restyle) throw Error("locked", cannot);
    return inLine();
  }
  // Room much narrower than a space between words is spacing inside
  // something (the dots of an ellipsis): no line ends there and it does not
  // stretch. Neither does the room under a short rule.
  {
    // A space between words is a quarter to a third of an em, and a fifth
    // at its tightest; a thin space is a sixth.
    const float lineEm = m.lines[para.lines.front()].em;
    auto thin = [&](float w) { return w < 0.195f * lineEm; };
    lastGaps.erase(std::remove_if(lastGaps.begin(), lastGaps.end(), thin), lastGaps.end());
    allGaps.erase(std::remove_if(allGaps.begin(), allGaps.end(), thin), allGaps.end());
    // A line squeezed to take one more word has all its spaces that narrow:
    // four or more, none clearly wider than the others. Those are spaces.
    std::map<int, std::pair<int, float>> squeezed;  // line: its gaps, and the widest
    for (const Piece& piece : pieces)
      if (!piece.brk && (piece.kind == LineAtom::Gap || piece.kind == LineAtom::XGap)) {
        auto& entry = squeezed[piece.home];
        entry.first++;
        entry.second = std::max(entry.second, piece.w);
      }
    auto narrowSpace = [&](const Piece& piece) {
      const auto found = squeezed.find(piece.home);
      return found != squeezed.end() && found->second.first >= 4 && piece.w >= 0.8f * found->second.second &&
             piece.w >= 0.12f * lineEm;
    };
    for (size_t i = 0; i < pieces.size(); i++) {
      Piece& piece = pieces[i];
      if (piece.brk) continue;
      const bool room = piece.kind == LineAtom::Gap || piece.kind == LineAtom::XGap || piece.blank;
      if (piece.rule >= 0) {
        Rule& rule = rules[static_cast<size_t>(piece.rule)];
        if (rule.first < 0) rule.first = static_cast<int>(i);
        if (room) rule.glues++;
      }
      if ((piece.kind == LineAtom::Gap || piece.kind == LineAtom::XGap) && thin(piece.w) && !narrowSpace(piece))
        piece.tied = true;
    }
    for (Piece& piece : pieces) {
      const bool room = piece.kind == LineAtom::Gap || piece.kind == LineAtom::XGap || piece.blank;
      if (!piece.brk && room && piece.rule >= 0 && rules[static_cast<size_t>(piece.rule)].glues <= 3) piece.tied = true;
    }
    // Some programs widen a space with a kern after its glyph.
    for (size_t i = 0; i < pieces.size(); i++) {
      Piece& piece = pieces[i];
      if (piece.brk || piece.kind != LineAtom::K || piece.atom < 0) continue;
      const bool after = i > 0 && !pieces[i - 1].brk && pieces[i - 1].blank && !pieces[i - 1].tied;
      const bool before = i + 1 < pieces.size() && !pieces[i + 1].brk && pieces[i + 1].blank && !pieces[i + 1].tied;
      piece.stretch = after || before;
    }
  }

  // The same span in pieces. A glyph that stands for several characters (fi)
  // is replaced whole.
  const int count = static_cast<int>(pieces.size());
  int first, last;  // pieces [first, last) go, or are set anew
  auto charsBefore = [&](int piece) {
    size_t i = 0;
    while (i < charPiece.size() && charPiece[i] < piece) i++;
    return i;
  };
  if (restyle) {
    first = charPiece[a];
    last = charPiece[b - 1] + 1;
  } else if (a < b) {
    first = charPiece[a];
    last = charPiece[b - 1] + 1;
    const size_t startsAt = charsBefore(first);
    if (startsAt < a) typed = now.substr(startsAt, a - startsAt) + typed;
    const size_t endsAt = charsBefore(last);
    if (endsAt > b) typed += now.substr(b, endsAt - b);
  } else if (a < now.size()) {
    const int at = charPiece[a];
    const size_t startsAt = charsBefore(at);
    if (startsAt < a) {
      const size_t endsAt = charsBefore(at + 1);
      typed = now.substr(startsAt, a - startsAt) + typed + now.substr(a, endsAt - a);
      first = at;
      last = at + 1;
    } else {
      first = last = at;
      // Typed where a line ends: before the break and its hyphen, so the
      // words join the line the caret was on.
      while (first > 0 && a > 0 && charPiece[a - 1] < first - 1 &&
             (pieces[first - 1].brk || pieces[first - 1].soft || pieces[first - 1].kind == LineAtom::K))
        first--;
      last = first;
    }
  } else {
    first = last = count;
  }
  bool removesGlyph = false;
  for (int i = first; i < last && !restyle; i++) removesGlyph = removesGlyph || (pieces[i].kind == LineAtom::G && !pieces[i].brk);
  if (removesGlyph) {
    // Pair kerns next to a removed letter belonged to it.
    auto pairKern = [&](int i) { return !pieces[i].brk && pieces[i].kind == LineAtom::K && pieces[i].atom >= 0; };
    while (first > 0 && pairKern(first - 1)) first--;
    while (last < count && pairKern(last)) last++;
  }

  // The run the new text joins: the one it replaces text in, else the one
  // before it, else the one after.
  int host = -1;
  auto letter = [&](int i) { return !pieces[i].brk && pieces[i].kind == LineAtom::G && pieces[i].atom >= 0; };
  // A letter of the line's own text: on its baseline, at its size, with a reading.
  auto plain = [&](int i) {
    if (!letter(i) || pieces[i].home < 0 || pieces[i].text.find(char32_t(0xFFFD)) != std::u32string::npos) return false;
    const Line& line = m.lines[pieces[i].home];
    return std::fabs(pieces[i].lift) < 0.05f * line.em && pieces[i].em > 0.9f * line.em;
  };
  for (int i = first; i < last && host < 0; i++)
    if (letter(i)) host = pieces[i].run;
  if (host < 0 && first > 0 && letter(first - 1) && !pieces[first - 1].blank) {
    // Typed onto the end of a word: in that word's own setting, be it an index.
    host = pieces[first - 1].run;
  }
  // A new word: set as the text around it, not as the exponent or the root's sign next to it.
  for (int i = first - 1; i >= 0 && host < 0; i--)
    if (plain(i)) host = pieces[i].run;
  for (int i = last; i < count && host < 0; i++)
    if (plain(i)) host = pieces[i].run;
  for (int i = first - 1; i >= 0 && host < 0; i--)
    if (letter(i)) host = pieces[i].run;
  for (int i = last; i < count && host < 0; i++)
    if (letter(i)) host = pieces[i].run;
  if (host < 0) {
    if (restyle) throw Error("locked", cannot);
    return inLine();
  }
  const Run& hostRun = m.runs[host];
  FontInfo& font = *hostRun.font;
  const float hostLift = hostRun.line >= 0 ? liftOf(hostRun, m.lines[hostRun.line]) : 0;

  uint32_t spaceCode = 0;
  int spaceBytes = 0;
  const bool hasSpace = font.encode(U' ', &spaceCode, &spaceBytes);
  auto advance = [](const Run& run, float thousandths, bool blank) {
    float adv = (thousandths * 0.001f * run.size + run.charSpace) * run.scale;
    if (blank) adv += run.wordSpace * run.scale;
    return adv * run.sx;
  };
  // A space between words: as wide as the spaces of the paragraph's last
  // line, which is set at their natural width.
  float natural = median(lastGaps.size() >= 2 ? lastGaps : allGaps);
  if (natural <= 0 && hasSpace) natural = advance(hostRun, font.width(spaceCode), spaceBytes == 1 && spaceCode == 32);
  if (natural <= 0) natural = 0.28f * hostRun.em;
  const float em = hostRun.em;

  json result = {{"changed", true}};
  Mods mods;
  std::vector<int> outLines, outAt, outLen;
  std::vector<fz_point> outOrigins;
  int grew = 0;
  bool wrapped = true;

  try {
    operation(doc, restyle ? "Change font" : "Edit text", [&] {
      fz_context* c = ctx();
      // Letters the document's own font cannot set come from a font file on
      // this computer, added to the file. Only the words that need one are
      // set in it; in another design, the whole word and not single letters.
      auto encodes = [&](char32_t ch) {
        uint32_t code;
        int nbytes;
        return ch == U' ' || font.encode(ch, &code, &nbytes);
      };
      std::vector<Donor*> standIn(typed.size(), nullptr);
      bool lacks = false;
      for (char32_t ch : typed) lacks = lacks || !encodes(ch);
      if (lacks) {
        pdf_page* pg = nullptr;
        guard([&] { pg = pdf_load_page(c, doc.pdf, page); });
        try {
          auto unique = [](const std::u32string& text) {
            std::u32string out;
            for (char32_t ch : text)
              if (ch != U' ' && out.find(ch) == std::u32string::npos) out += ch;
            return out;
          };
          auto letter = [&](int i) {
            const Piece& p = pieces[i];
            return !p.brk && !p.soft && p.run == host && p.atom >= 0 &&
                   (p.kind == LineAtom::K ||
                    (p.kind == LineAtom::G && p.text != U" " && !(p.text.size() == 1 && isCjk(p.text[0]))));
          };
          // A word ends at a space; an ideograph is a word by itself.
          auto wordEnd = [&](size_t at) {
            if (isCjk(typed[at])) return at + 1;
            size_t e = at;
            while (e < typed.size() && typed[e] != U' ' && !isCjk(typed[e])) e++;
            return e;
          };
          size_t at = 0;
          while (at < typed.size()) {
            if (typed[at] == U' ') {
              at++;
              continue;
            }
            size_t end = wordEnd(at);
            std::u32string missing;
            for (size_t k = at; k < end; k++)
              if (!encodes(typed[k]) && missing.find(typed[k]) == std::u32string::npos) missing += typed[k];
            if (missing.empty()) {
              at = end;
              continue;
            }
            std::string unused, names;
            Donor* donor = donorFor(doc, pg, font, unique(typed.substr(at, end - at)), &unused);
            if (donor && !donor->exact) {
              // With the letters of the page it joins, when one font has them all.
              std::u32string before, after;
              int f = first, l = last;
              const bool ideograph = isCjk(typed[at]);
              if (at == 0 && !ideograph)
                while (f > 0 && letter(f - 1)) before = pieces[--f].text + before;
              if (end == typed.size() && !ideograph)
                while (l < count && letter(l)) after += pieces[l++].text;
              if (!before.empty() || !after.empty()) {
                Donor* whole = donorFor(doc, pg, font, unique(before + typed.substr(at, end - at) + after), &unused);
                if (whole && !whole->exact) {
                  donor = whole;
                  typed = before + typed + after;
                  standIn.insert(standIn.begin(), before.size(), nullptr);
                  standIn.insert(standIn.end(), after.size(), nullptr);
                  first = f;
                  last = l;
                  end += before.size() + after.size();
                }
              }
              for (size_t k = at; k < end; k++) standIn[k] = donor;
            } else {
              if (!donor) donor = donorFor(doc, pg, font, missing, &names);
              if (!donor)
                throw Error("no-glyph", "No font on this computer has these characters: " +
                                            (names.empty() ? utf8(missing) : names));
              for (size_t k = at; k < end; k++)
                if (!encodes(typed[k])) standIn[k] = donor;
            }
            result["font"] = {{"name", donor->label}, {"same", donor->exact}};
            at = end;
          }
        } catch (...) {
          fz_drop_page(c, &pg->super);
          throw;
        }
        fz_drop_page(c, &pg->super);
      }

      // The changed sequence: what stays, with what was typed in its place.
      std::vector<Piece> seq;
      seq.reserve(pieces.size() + typed.size());
      for (int i = 0; i < first; i++) seq.push_back(pieces[i]);
      for (size_t ti = 0; ti < typed.size(); ti++) {
        const char32_t ch = typed[ti];
        Donor* donor = standIn[ti];
        Piece piece;
        piece.run = host;
        piece.fresh = true;
        piece.text = std::u32string(1, ch);
        if (ch == U' ') {
          piece.kind = LineAtom::Gap;  // a space; how it is written is settled with its line
          piece.w = natural;
          seq.push_back(std::move(piece));
          continue;
        }
        uint32_t code = 0;
        int nbytes = 0;
        piece.kind = LineAtom::G;
        piece.src = host;
        piece.em = hostRun.em;
        piece.lift = hostLift;
        if (!donor && font.encode(ch, &code, &nbytes)) {
          font.claim(doc, code);
          piece.bytes = codeBytes(code, nbytes);
          piece.unit = font.width(code) * 0.001f;
          piece.spaceCode = nbytes == 1 && code == 32;
          piece.face = hostRun.fontRes;
        } else {
          int gid = 0;
          float adv = 0;
          guard([&] {
            gid = fz_encode_character(c, donor->font, static_cast<int>(ch));
            adv = fz_advance_glyph(c, donor->font, gid, 0);
          });
          piece.face = donor->resName;
          piece.bytes = codeBytes(static_cast<uint32_t>(gid), 2);
          piece.unit = adv;
        }
        piece.w = (piece.unit * hostRun.size + hostRun.charSpace) * hostRun.scale * hostRun.sx;
        seq.push_back(std::move(piece));
      }
      if (restyle) {
        // The stretch again, letter by letter, in the font and at the size asked for.
        const bool reface = !restyle->family.empty() || restyle->bold >= 0 || restyle->italic >= 0;
        auto readable = [](const Piece& p) { return p.text.find(char32_t(0xFFFD)) == std::u32string::npos; };
        std::map<const FontInfo*, std::u32string> needed;
        for (int i = first; i < last && reface; i++) {
          const Piece& p = pieces[i];
          if (p.brk || p.kind != LineAtom::G || p.blank || p.atom < 0 || !readable(p)) continue;
          std::u32string& chars = needed[m.runs[p.run].font.get()];
          for (char32_t ch : p.text)
            if (ch != U' ' && chars.find(ch) == std::u32string::npos) chars += ch;
        }
        pdf_page* pg = nullptr;
        guard([&] { pg = pdf_load_page(c, doc.pdf, page); });
        try {
          std::map<const FontInfo*, Donor*> faces;
          auto faceFor = [&](const Run& from) {
            const FontInfo* key = from.font.get();
            auto have = faces.find(key);
            if (have != faces.end()) return have->second;
            std::string family = restyle->family, own;
            bool bold = false, italic = false;
            const bool here = faceOf(*from.font, &own, &bold, &italic);
            if (family.empty()) {
              if (!here)
                throw Error("no-font", from.font->baseName +
                                           " is not on this computer, so it has no other face here. Choose a font first.");
              family = own;
            }
            if (restyle->bold >= 0) bold = restyle->bold == 1;
            if (restyle->italic >= 0) italic = restyle->italic == 1;
            Donor* donor = donorNamed(doc, pg, family, bold, italic, needed[key]);
            faces[key] = donor;
            result["font"] = {{"name", donor->label}, {"same", true}};
            return donor;
          };
          for (int i = first; i < last; i++) {
            const Piece& p = pieces[i];
            if (p.brk) {
              seq.push_back(p);
              continue;
            }
            const float lineEm = p.home >= 0 ? m.lines[p.home].em : hostRun.em;
            const float ratio = restyle->size > 0 && lineEm > 0 ? restyle->size / lineEm : 1.0f;
            if (p.kind != LineAtom::G || p.blank || p.atom < 0) {
              // Room: a space is set anew with its line; a kern between two
              // letters belonged to the old font's pair.
              if (reface && p.kind == LineAtom::K && p.atom >= 0 && !p.stretch) continue;
              Piece q = p;
              if (q.kind == LineAtom::K && !q.stretch) q.w *= ratio;
              seq.push_back(std::move(q));
              continue;
            }
            const Run& from = m.runs[p.run];
            const Atom& atom = from.atoms[p.atom];
            if (!reface || !readable(p)) {
              Piece q = p;
              q.fresh = true;
              q.atom = -1;
              q.bytes = codeBytes(atom.code, atom.nbytes);
              q.unit = from.font->width(atom.code) * 0.001f;
              q.spaceCode = atom.space;
              q.em = p.em * ratio;
              q.lift = p.lift * ratio;
              q.w = (q.unit * from.size * ratio + from.charSpace) * from.scale * from.sx;
              seq.push_back(std::move(q));
              continue;
            }
            Donor* donor = faceFor(from);
            for (char32_t ch : p.text) {
              Piece q;
              q.kind = LineAtom::G;
              q.run = p.run;
              q.src = p.run;
              q.home = p.home;
              q.at = p.at;
              q.rule = p.rule;
              q.soft = p.soft;
              q.fresh = true;
              q.text = std::u32string(1, ch);
              int gid = 0;
              float adv = 0;
              guard([&] {
                gid = fz_encode_character(c, donor->font, static_cast<int>(ch));
                adv = fz_advance_glyph(c, donor->font, gid, 0);
              });
              q.face = donor->resName;
              q.bytes = codeBytes(static_cast<uint32_t>(gid), 2);
              q.unit = adv;
              q.em = p.em * ratio;
              q.lift = p.lift * ratio;
              q.w = (q.unit * from.size * ratio + from.charSpace) * from.scale * from.sx;
              seq.push_back(std::move(q));
            }
          }
        } catch (...) {
          fz_drop_page(c, &pg->super);
          throw;
        }
        fz_drop_page(c, &pg->super);
      }
      const int editEnd = static_cast<int>(seq.size());  // what follows is as it was
      for (int i = last; i < count; i++) seq.push_back(pieces[i]);

      // The first line the change is in; the ones before it stay.
      int k0 = 0;
      int from = 0;
      for (int i = 0; i < first; i++)
        if (pieces[i].brk) {
          k0 = pieces[i].home + 1;
          from = i + 1;
        }

      // Words, the room between them, and the places a line may end.
      std::vector<Token> tokens;
      {
        bool open = false;       // a word is being read
        bool pendingSoft = false;
        Piece softPiece;
        std::vector<Piece> kerns;  // kerns read before a word started
        auto word = [&]() -> Token& {
          if (!open) {
            tokens.emplace_back();
            tokens.back().kind = Token::Word;
            for (Piece& k : kerns) {
              tokens.back().w += k.w;
              tokens.back().chars += static_cast<int>(k.text.size());
              tokens.back().pieces.push_back(std::move(k));
            }
            kerns.clear();
            open = true;
          }
          return tokens.back();
        };
        for (int i = from; i < static_cast<int>(seq.size()); i++) {
          Piece& p = seq[i];
          if (p.soft) {
            const bool breaks = i + 1 < static_cast<int>(seq.size()) && seq[i + 1].brk && seq[i + 1].join == 2;
            if (breaks) {
              pendingSoft = true;
              softPiece = p;
            }
            // Else its break is gone and the hyphen with it.
            continue;
          }
          if (p.brk) {
            open = false;
            kerns.clear();
            Token t;
            t.oldBreak = p.home;
            t.last = i;
            if (p.join == 1) {
              if (!tokens.empty() && tokens.back().kind == Token::Glue) {
                tokens.back().chars++;
                tokens.back().w += natural;
                tokens.back().oldBreak = p.home;
                tokens.back().last = i;
                continue;
              }
              t.kind = Token::Glue;
              t.chars = 1;
              t.w = natural;
            } else if (p.join == 2 && pendingSoft) {
              t.kind = Token::Hyph;
              t.w = softPiece.w;
              t.pieces.push_back(softPiece);
            } else if (p.join == 2) {
              pendingSoft = false;
              continue;  // the word simply goes on
            } else {
              if (!tokens.empty() && tokens.back().kind == Token::Glue) {
                tokens.back().oldBreak = p.home;
                tokens.back().last = i;
                continue;
              }
              t.kind = Token::Zero;
            }
            pendingSoft = false;
            tokens.push_back(std::move(t));
            continue;
          }
          if (glue(p)) {
            open = false;
            kerns.clear();
            if (tokens.empty() || tokens.back().kind != Token::Glue || tokens.back().oldBreak >= 0) {
              tokens.emplace_back();
              tokens.back().kind = Token::Glue;
            }
            Token& t = tokens.back();
            t.chars += static_cast<int>(p.text.size());
            t.w += natural;
            t.last = i;
            t.pieces.push_back(p);
            continue;
          }
          if (p.kind != LineAtom::G) {  // a kern, or room no line ends in
            if (p.stretch && !tokens.empty() && tokens.back().kind == Token::Glue && tokens.back().oldBreak < 0) {
              // It is part of the space before it, and goes where that goes.
              tokens.back().last = i;
              tokens.back().pieces.push_back(p);
              continue;
            }
            if (open || !p.text.empty()) {
              word();
              tokens.back().w += p.w;
              tokens.back().chars += static_cast<int>(p.text.size());
              tokens.back().last = i;
              tokens.back().pieces.push_back(p);
            } else {
              kerns.push_back(p);
            }
            continue;
          }
          const bool ideograph = !p.text.empty() && isCjk(p.text[0]);
          if (open && !tokens.back().pieces.empty()) {
            // Between two ideographs, or one and a word, a line may end.
            const Piece* before = nullptr;
            for (auto it = tokens.back().pieces.rbegin(); it != tokens.back().pieces.rend() && !before; ++it)
              if (it->kind == LineAtom::G) before = &*it;
            const bool wasIdeograph = before && !before->text.empty() && isCjk(before->text[0]);
            // So it may after the hyphen of a word made of several
            // ("tens-of-kilometers-long"), between two letters.
            auto isLetter = [](const std::u32string& t) {
              return t.size() == 1 && ((t[0] >= U'a' && t[0] <= U'z') || (t[0] >= U'A' && t[0] <= U'Z') ||
                                       (t[0] >= 0xC0 && t[0] < 0x2000 && t[0] != 0xD7 && t[0] != 0xF7));
            };
            bool afterHyphen = false;
            if (before && before->text == U"-" && isLetter(p.text)) {
              const Piece* earlier = nullptr;
              bool seen = false;
              for (auto it = tokens.back().pieces.rbegin(); it != tokens.back().pieces.rend() && !earlier; ++it) {
                if (it->kind != LineAtom::G) continue;
                if (!seen) seen = true;
                else earlier = &*it;
              }
              afterHyphen = earlier && isLetter(earlier->text);
              // Read again, a hyphen at a line's end is taken for the
              // break's own unless the word before it has one already. So
              // only there: "tens-of-" / "kilometers-long".
              int hyphens = 0;
              for (const Piece& q : tokens.back().pieces) hyphens += (q.kind == LineAtom::G && q.text == U"-") ? 1 : 0;
              afterHyphen = afterHyphen && hyphens >= 2;
            }
            if (before && (afterHyphen || ((ideograph || wasIdeograph) && (ideograph != wasIdeograph || ideograph)))) {
              open = false;
              Token z;
              z.kind = Token::Zero;
              z.last = i - 1;
              tokens.push_back(std::move(z));
            }
          }
          Token& t = word();
          t.w += p.w;
          t.chars += static_cast<int>(p.text.size());
          t.last = i;
          t.pieces.push_back(p);
        }
      }

      auto width = [&](size_t t0, size_t e) {
        float w = 0;
        for (size_t i = t0; i < e; i++)
          if (tokens[i].kind == Token::Word || tokens[i].kind == Token::Glue) w += tokens[i].w;
        if (e < tokens.size() && tokens[e].kind == Token::Hyph) w += tokens[e].w;
        return w;
      };
      auto spaces = [&](size_t t0, size_t e) {
        int n = 0;
        for (size_t i = t0; i < e; i++)
          if (tokens[i].kind == Token::Glue) n++;
        return n;
      };
      auto measure = [&](int slot) {
        if (!para.wraps) return 1e9f;  // it stands alone, and grows at its end
        if (slot < slots) {
          const Line& line = m.lines[para.lines[slot]];
          return line.flushRight ? line.x1 : (slot < para.split ? para.right0 : para.right) - startOf(line);
        }
        return para.right - para.left;
      };
      // How far the spaces of a line of the page are from their natural width.
      auto looseness = [&](int slot) {
        if (slot >= slots) return 0.0f;
        const Line& line = m.lines[para.lines[slot]];
        if (!line.flushRight) return 0.0f;
        float gaps = 0;
        int n = 0;
        for (const LineAtom& atom : line.atoms)
          if (isGlue(atom)) {
            gaps += atom.w;
            n++;
          }
        return n > 0 ? (gaps / static_cast<float>(n) - natural) / natural : 0.0f;
      };

      struct Plan {
        int slot = 0;
        size_t t0 = 0, e = 0;
        bool empty = false;
        bool reset = false;   // its words are not the ones it had: set its spaces anew
        int at = 0, len = 0;
      };
      std::vector<Plan> plans;
      size_t t = 0;
      int slot = k0;
      int pos = k0 < slots ? para.at[k0] : static_cast<int>(now.size());
      bool rest = false;  // the lines after the last plan stay as they are
      // Where the line in `s` started and ended before, in tokens.
      auto oldEnd = [&](int s) {
        for (size_t i = 0; i < tokens.size(); i++)
          if (tokens[i].oldBreak == s) return i;
        return tokens.size();
      };
      for (int guardCount = 0; guardCount < 400; guardCount++) {
        // A line does not start with the room between words.
        while (t < tokens.size() && tokens[t].kind != Token::Word) {
          pos += tokens[t].chars;
          t++;
        }
        if (t >= tokens.size()) {
          for (; slot < slots; slot++) {
            Plan gone;
            gone.slot = slot;
            gone.empty = true;
            plans.push_back(gone);
          }
          break;
        }
        const float M = measure(slot);
        const size_t was = slot < slots ? oldEnd(slot) : tokens.size();
        const bool sameStart = slot == k0 ? true : (slot <= slots && t == oldEnd(slot - 1) + 1);
        size_t old = tokens.size();
        for (size_t i = t; i < tokens.size(); i++)
          if (tokens[i].oldBreak >= 0) {
            old = i;
            break;
          }
        const bool lastOfPara = slot + 1 >= slots;
        size_t e = tokens.size() + 1;
        // Keep the line's own end while its spaces can take up the change.
        if (sameStart && slot < slots && (old == was) && (old < tokens.size() || lastOfPara)) {
          const size_t end = lastOfPara ? tokens.size() : old;
          const float nat = width(t, end);
          const int sp = spaces(t, end);
          if (lastOfPara) {
            if (nat <= M + 0.01f) e = end;
          } else if (para.justified) {
            // By how much each space changes from what the line has now.
            float have = 0;
            const Line& line = m.lines[para.lines[slot]];
            for (const LineAtom& atom : line.atoms) have += atom.w;
            float mine = 0;
            for (size_t i = t; i < end; i++)
              for (const Piece& p : tokens[i].pieces) mine += p.w;
            for (size_t i = t; i < end; i++)
              if (tokens[i].kind == Token::Glue && tokens[i].pieces.empty()) mine += natural;
            if (tokens[end].kind == Token::Hyph) mine += tokens[end].w;
            const float change = mine - have;
            if (std::fabs(change) < 0.001f) {
              e = end;
            } else if (sp > 0) {
              const float each = -change / static_cast<float>(sp) / natural;
              const float total = looseness(slot) + each;
              if (each >= -0.35f && each <= 0.6f && total >= -0.4f && total <= 1.1f) e = end;
            }
          } else {
            // Ragged: the line holds as long as it fits and the next word would not.
            if (nat <= M + 0.01f) {
              size_t next = old + 1;
              while (next < tokens.size() && tokens[next].kind == Token::Word) next++;
              if (width(t, next) > M + 0.01f) e = end;
            }
          }
        }
        // Kept, its spaces stay as they are but for the change. Filled anew
        // it may end at the same word, and then they are set anew as well:
        // loose spaces and a longer word would run past the edge.
        const bool kept = e <= tokens.size();
        if (e > tokens.size()) {
          // Fill the line: as many words as its measure takes.
          size_t best = tokens.size() + 1;
          for (size_t i = t + 1; i <= tokens.size(); i++) {
            if (i < tokens.size() && tokens[i].kind == Token::Word) continue;
            const float nat = width(t, i);
            const float allow = para.justified ? 0.2f * natural * static_cast<float>(spaces(t, i)) : 0.01f;
            if (nat <= M + allow) {
              best = i;
            } else {
              if (best > tokens.size()) best = i;  // one word too long for the line stands alone
              break;
            }
          }
          e = best > tokens.size() ? tokens.size() : best;
        }
        Plan plan;
        plan.slot = slot;
        plan.t0 = t;
        plan.e = e;
        plan.reset = !(kept && sameStart && slot < slots && e == was);
        plan.at = pos;
        for (size_t i = t; i < e; i++) plan.len += tokens[i].chars;
        pos += plan.len;
        if (e < tokens.size()) {
          // Space glyphs a line ends with stay on it while it ends where it did.
          if (tokens[e].kind == Token::Glue && slot < slots && tokens[e].oldBreak == slot)
            for (const Piece& p : tokens[e].pieces)
              if (p.blank && !p.fresh && p.home == para.lines[slot]) plan.len++;
          pos += tokens[e].chars;
        }
        plans.push_back(plan);
        if (e >= tokens.size()) {
          for (slot++; slot < slots; slot++) {
            Plan gone;
            gone.slot = slot;
            gone.empty = true;
            plans.push_back(gone);
          }
          break;
        }
        // From a line that ends where it did, after the change, all is as it was.
        if (!plan.reset && tokens[e].last >= editEnd - 1 && slot + 1 < slots) {
          rest = true;
          break;
        }
        t = e + 1;
        slot++;
      }

      // The pieces of each planned line, and their runs. A piece keeps its
      // own font, size and height wherever it goes; the run that writes it
      // gives its place, and the spacing and stretch every run sets for
      // itself.
      auto stretch = [](const Run& run) {
        const float sy = std::fabs(run.size) > 1e-6f ? run.em / std::fabs(run.size) : 0;
        return sy > 1e-6f ? run.scale * run.sx / sy : 0.0f;
      };
      auto compatible = [&](const Run& from, const Run& to) {
        const float a0 = stretch(from), b0 = stretch(to);
        return b0 > 0 && std::fabs(a0 - b0) <= 0.01f * b0 && from.render == to.render && from.font && to.font &&
               !from.font->vertical && !to.font->vertical && to.size > 0;
      };
      auto spacePiece = [&](const Run& run, int ri) {
        Piece piece;
        piece.run = ri;
        piece.fresh = true;
        piece.text = U" ";
        uint32_t code = 0;
        int nbytes = 0;
        if (spaceGlyphs && run.font && run.font->encode(U' ', &code, &nbytes)) {
          run.font->claim(doc, code);
          piece.kind = LineAtom::G;
          piece.blank = true;
          piece.bytes = codeBytes(code, nbytes);
          piece.w = advance(run, run.font->width(code), nbytes == 1 && code == 32);
          piece.extra = natural - piece.w;
        } else {
          piece.kind = LineAtom::Gap;
          piece.w = natural;
        }
        return piece;
      };
      // Sets a piece that is not written by a run of the line in run `ri`,
      // whose baseline stands `runLift` above the line's.
      auto adopt = [&](Piece& piece, const Run& run, int ri, float runLift) {
        if (glue(piece)) {
          piece = spacePiece(run, ri);
          return;
        }
        if (piece.kind != LineAtom::G) {
          piece.fresh = true;
          piece.atom = -1;
          piece.between = false;
          piece.run = ri;
          return;
        }
        const Run& from = m.runs[piece.src >= 0 ? piece.src : piece.run];
        if (!compatible(from, run)) throw NoWrap{};
        if (!piece.fresh) {
          const Atom& atom = from.atoms[piece.atom];
          piece.bytes = codeBytes(atom.code, atom.nbytes);
          piece.unit = from.font->width(atom.code) * 0.001f;
          piece.spaceCode = atom.space;
          piece.fresh = true;
          piece.atom = -1;
        }
        // The size and the rise that put it, in this run, where it was.
        const float sy = run.em / std::fabs(run.size);
        const float size = piece.em > 0 ? piece.em / sy : run.size;
        piece.size = std::fabs(size - run.size) > 0.002f * std::fabs(run.size) ? size : 0;
        const float rise = run.rise + (piece.lift - runLift) / sy;
        piece.lifted = std::fabs(rise - run.rise) * sy > 0.01f;
        piece.rise = piece.lifted ? rise : 0;
        piece.w = (piece.unit * (piece.size != 0 ? piece.size : run.size) + run.charSpace +
                   (piece.spaceCode ? run.wordSpace : 0)) *
                  run.scale * run.sx;
        piece.fontRes = piece.face.empty() || piece.face == run.fontRes ? std::string() : piece.face;
        piece.run = ri;
      };
      auto assemble = [&](const Plan& plan, int li) {
        std::vector<Piece> out;
        for (size_t i = plan.t0; i < plan.e; i++) {
          const Token& tok = tokens[i];
          if (tok.kind == Token::Word) {
            for (const Piece& p : tok.pieces) out.push_back(p);
          } else if (tok.kind == Token::Glue) {
            if (tok.pieces.empty()) {
              Piece space;
              space.kind = LineAtom::Gap;
              space.fresh = true;
              space.w = natural;
              space.text = U" ";
              space.run = -1;
              out.push_back(std::move(space));
            } else {
              for (const Piece& p : tok.pieces) out.push_back(p);
            }
          }
        }
        if (plan.e < tokens.size()) {
          const Token& end = tokens[plan.e];
          if (end.kind == Token::Hyph)
            out.push_back(end.pieces.front());
          else if (end.kind == Token::Glue && li >= 0 && end.oldBreak == plan.slot)
            for (const Piece& p : end.pieces)
              if (p.blank && !p.fresh && p.home == li) out.push_back(p);
        }
        return out;
      };
      auto justify = [&](std::vector<Piece>& out, const Plan& plan, float M, bool wasFlush) {
        const bool lastLine = plan.e >= tokens.size();
        const bool full = para.justified && !lastLine;
        if (plan.reset || (wasFlush && !full)) {
          // Its spaces at their natural width first.
          for (Piece& p : out) {
            if (p.stretch) p.w = 0, p.extra = 0;
            if (!glue(p)) continue;
            if (p.kind == LineAtom::G)
              p.extra = natural - p.w;
            else
              p.w = natural, p.extra = 0;
          }
        }
        if (!full) return;
        // Spaces at the line's end are past its edge and take no share.
        size_t inked = out.size();
        while (inked > 0 && glue(out[inked - 1])) inked--;
        float have = 0;
        int n = 0;
        for (size_t i = 0; i < inked; i++) {
          have += out[i].w + out[i].extra;
          if (glue(out[i])) n++;
        }
        if (n == 0) return;
        const float each = (M - have) / static_cast<float>(n);
        if (each > 2.2f * natural || each < -0.5f * natural) return;  // left as it falls
        for (size_t i = 0; i < inked; i++) {
          Piece& p = out[i];
          if (!glue(p)) continue;
          if (p.kind == LineAtom::G)
            p.extra += each;
          else
            p.w += each;
        }
      };

      // A rule goes with the first piece it was drawn for.
      std::vector<char> ruleSet(rules.size(), 0);
      auto placeRules = [&](const std::vector<Piece>& out, fz_point origin, fz_point dir) {
        float x = 0;
        for (const Piece& p : out) {
          if (p.rule >= 0 && p.home >= 0 && !ruleSet[static_cast<size_t>(p.rule)]) {
            ruleSet[static_cast<size_t>(p.rule)] = 1;
            const Line& was = m.lines[p.home];
            const fz_point old = fz_make_point(was.origin.x + was.dir.x * p.at, was.origin.y + was.dir.y * p.at);
            const fz_point now = fz_make_point(origin.x + dir.x * x, origin.y + dir.y * x);
            const fz_point by = fz_make_point(now.x - old.x, now.y - old.y);
            if (len(by) > 0.02f)
              mods.paths[m.paths[static_cast<size_t>(rules[static_cast<size_t>(p.rule)].path)].op] =
                  fz_transform_vector(by, fz_invert_matrix(m.pageCtm));
          }
          x += p.w + p.extra;
        }
      };

      Layout layout(m.runs.size());
      const Line& tailLine = m.lines[para.lines.back()];
      for (Plan& plan : plans) {
        if (plan.slot < slots) {
          const int li = para.lines[plan.slot];
          const Line& line = m.lines[li];
          if (plan.empty) {
            setLine(m, li, {}, layout, mods);
            continue;
          }
          std::vector<Piece> out = assemble(plan, li);
          // Untouched: the line's own atoms, each where it was.
          bool same = out.size() == line.atoms.size();
          for (size_t i = 0; same && i < out.size(); i++)
            same = !out[i].fresh && out[i].home == li && out[i].run == line.atoms[i].run &&
                   out[i].atom == line.atoms[i].atom;
          if (!same) {
            // A piece from elsewhere is set in the run of the piece before it.
            auto native = [&](const Piece& p) { return !p.fresh && p.home == li && p.atom >= 0; };
            int hostOf = -1;
            for (const Piece& p : out)
              if (native(p)) {
                hostOf = p.run;
                break;
              }
            if (hostOf < 0) hostOf = line.runs.front();
            for (Piece& p : out) {
              if (native(p)) {
                hostOf = p.run;
                continue;
              }
              adopt(p, m.runs[hostOf], hostOf, liftOf(m.runs[hostOf], line));
            }
            justify(out, plan, measure(plan.slot), line.flushRight);
            placeRules(out, line.origin, line.dir);
            setLine(m, li, out, layout, mods);
          }
          outLines.push_back(li);
          outOrigins.push_back(line.origin);
        } else {
          // A new line under the paragraph's last, written after that line's
          // last run.
          if (plan.empty) continue;
          grew++;
          const int ri = tailLine.runs.back();
          const Run& run = m.runs[ri];
          std::vector<Piece> out = assemble(plan, -1);
          // Its baseline is the new line's own.
          for (Piece& p : out) adopt(p, run, ri, 0);
          justify(out, plan, measure(plan.slot), false);
          const float along = para.left - startOf(tailLine);
          const float down = para.leading * static_cast<float>(grew);
          const fz_point origin =
              fz_make_point(tailLine.origin.x + tailLine.dir.x * along - tailLine.up.x * down,
                            tailLine.origin.y + tailLine.dir.y * along - tailLine.up.y * down);
          if (!fz_is_point_inside_rect(origin, m.bounds))
            throw Error("no-room", "There is no room left on the page for another line.");
          // The same move in the run's text space.
          fz_matrix full = fz_concat(fz_concat(run.tm, run.ctm), m.pageCtm);
          full.e = full.f = 0;
          const fz_point move = fz_transform_vector(
              fz_make_point(origin.x - run.origin.x, origin.y - run.origin.y), fz_invert_matrix(full));
          placeRules(out, origin, tailLine.dir);
          ShowMod::Tail tail;
          tail.tm = fz_pre_translate(run.tm, move.x, move.y);
          std::vector<const Piece*> all;
          for (const Piece& p : out) all.push_back(&p);
          segmentsOf(run, m, all, tail.segments);
          mods.shows[run.op].tails.push_back(std::move(tail));
          outLines.push_back(-1);
          outOrigins.push_back(origin);
        }
        outAt.push_back(plan.at);
        outLen.push_back(plan.len);
      }
      int gone = 0;
      for (const Plan& plan : plans)
        if (plan.empty && plan.slot < slots && plan.slot >= para.split) gone++;
      // Also clears the runs of a line nothing is left of.
      setPens(m, layout, mods);
      if (mods.empty()) return;
      if (grew != gone) shiftBelow(m, para, static_cast<float>(grew - gone) * para.leading, mods);
      rewritePage(doc, page, mods);

      // Lines before the change and after it stand as they did.
      std::vector<int> lines, at, len;
      std::vector<fz_point> origins;
      const int delta = static_cast<int>(want.size()) - static_cast<int>(now.size());
      for (int k = 0; k < k0; k++) {
        lines.push_back(para.lines[k]);
        origins.push_back(m.lines[para.lines[k]].origin);
        at.push_back(para.at[k]);
        len.push_back(para.len[k]);
      }
      for (size_t i = 0; i < outLines.size(); i++) {
        lines.push_back(outLines[i]);
        origins.push_back(outOrigins[i]);
        at.push_back(outAt[i]);
        len.push_back(outLen[i]);
      }
      if (rest) {
        for (int k = plans.back().slot + 1; k < slots; k++) {
          lines.push_back(para.lines[k]);
          origins.push_back(m.lines[para.lines[k]].origin);
          at.push_back(para.at[k] + delta);
          len.push_back(para.len[k]);
        }
      }
      outLines = std::move(lines);
      outAt = std::move(at);
      outLen = std::move(len);
      outOrigins = std::move(origins);
    });
  } catch (const NoWrap&) {
    wrapped = false;
  }
  if (!wrapped) {
    if (restyle) throw Error("locked", cannot);
    return inLine();
  }

  // The lines, as the page now numbers them.
  auto fresh = modelOf(doc, page);
  std::vector<int> found;
  bool all = !outLines.empty();
  for (const fz_point& origin : outOrigins) {
    const int at = lineAt(*fresh, origin);
    all = all && at >= 0;
    found.push_back(at);
  }
  if (all) {
    result["para"] = paraByLines(*fresh, found, outAt, outLen, want);
    result["para"]["wraps"] = para.wraps;
  }
  if (grew > 0) {
    result["grew"] = grew;
    // Whether the new lines reach what stands below the paragraph.
    bool touches = false;
    std::set<int> mine(found.begin(), found.end());
    for (size_t i = found.size() - static_cast<size_t>(grew); i < found.size() && all; i++) {
      const fz_rect box = fz_rect_from_quad(fresh->lines[found[i]].quad);
      for (size_t li = 0; li < fresh->lines.size() && !touches; li++) {
        if (mine.count(static_cast<int>(li))) continue;
        const fz_rect other = fz_rect_from_quad(fresh->lines[li].quad);
        const fz_rect both = fz_intersect_rect(box, other);
        touches = !fz_is_empty_rect(both) && (both.y1 - both.y0) > 0.25f * (box.y1 - box.y0);
      }
      for (const Drawing& d : fresh->drawings) {
        const fz_rect both = fz_intersect_rect(box, fz_rect_from_quad(d.quad));
        touches = touches || (!fz_is_empty_rect(both) && (both.y1 - both.y0) > 0.25f * (box.y1 - box.y0));
      }
    }
    if (touches) result["touches"] = true;
  }
  (void)em;
  return described(std::move(result));
}

}  // namespace

}  // namespace palimpsest
