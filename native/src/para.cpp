// Typing into a paragraph. The words of the line that was typed in stay
// where they fit; the ones that no longer fit move to the next line, and
// words come up from it when there is room, line after line until one ends
// where it did. Lines the change does not reach are not written again.
//
// The paragraph may stand on several pages: it is read and set in a model of
// all of them (readingOf), and what comes after it follows (Flow).
#include "para.h"

#include <algorithm>
#include <optional>

namespace palimpsest {

namespace {

// Thrown when the words cannot be moved between lines; the change is then
// made inside its line, as editLine makes it.
struct NoWrap {};

// Whether two colours are one; null is the run's own.
bool samePaint(const std::shared_ptr<const Paint>& a, const std::shared_ptr<const Paint>& b) {
  return a == b || (a && b && *a == *b);
}

// The advance of a glyph of a run on the page, from its width in thousandths.
float advanceOf(const Run& run, float thousandths, bool blank) {
  float adv = (thousandths * 0.001f * run.size + run.charSpace) * run.scale;
  if (blank) adv += run.wordSpace * run.scale;
  return adv * run.sx;
}

}  // namespace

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

bool isRoom(const Piece& p) {
  return !p.brk && !p.tied && (p.kind == LineAtom::Gap || p.kind == LineAtom::XGap || p.blank ||
                    (p.kind == LineAtom::G && p.text == U" "));
}

int units16(const std::u32string& text, size_t upTo) {
  int n = 0;
  for (size_t i = 0; i < upTo && i < text.size(); i++) n += text[i] > 0xFFFF ? 2 : 1;
  return n;
}

size_t placeOf16(const std::u32string& text, size_t units) {
  size_t i = 0, n = 0;
  while (i < text.size() && n < units) n += text[i++] > 0xFFFF ? 2 : 1;
  return i;
}

Edited editedOf(const std::u32string& now, const std::u32string& want) {
  // The text between a common start and a common end.
  size_t prefix = 0;
  while (prefix < now.size() && prefix < want.size() && now[prefix] == want[prefix]) prefix++;
  size_t suffix = 0;
  while (suffix < now.size() - prefix && suffix < want.size() - prefix &&
         now[now.size() - 1 - suffix] == want[want.size() - 1 - suffix])
    suffix++;
  Edited out{prefix, now.size() - suffix, want.substr(prefix, want.size() - suffix - prefix)};
  // Words that came or went in front of one that begins with the same letters
  // (a second "[3], " before a "[2]") are those words, and not the end of the
  // one and the beginning of the other: these may look different.
  const bool came = out.from == out.to, went = out.typed.empty();
  if (came == went) return out;
  const std::u32string& all = came ? want : now;
  size_t from = prefix, to = came ? prefix + out.typed.size() : out.to;
  auto whole = [&] {
    return (from == 0 || all[from - 1] == U' ' || all[from] == U' ') && (to == all.size() || all[to] == U' ' || all[to - 1] == U' ');
  };
  while (!whole() && from > 0 && all[from - 1] == all[to - 1]) from--, to--;
  if (from == prefix || !whole()) return out;
  out.from = from;
  out.to = came ? from : to;
  if (came) out.typed = all.substr(from, to - from);
  return out;
}

float liftOf(const Run& run, const Line& line) {
  return dot(fz_make_point(run.origin.x - line.origin.x, run.origin.y - line.origin.y), line.up);
}

ShowMod& showOf(const PageModel& m, int run, Changes& changes) {
  return changes[m.pageOfRun(run)].shows[m.runs[static_cast<size_t>(run)].op];
}

fz_point inPage(const PageModel& m, int sheet, float dx, float dy) {
  return fz_transform_vector(fz_make_point(dx, dy), fz_invert_matrix(m.sheets[static_cast<size_t>(sheet)].ctm));
}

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
    const std::shared_ptr<const Paint> fill = follow ? segments.back().fill : (inked ? piece.fill : nullptr);
    if (segments.empty() || segments.back().fontRes != res || segments.back().size != size ||
        segments.back().lifted != lifted || (lifted && segments.back().rise != rise) ||
        !samePaint(segments.back().fill, fill)) {
      segments.emplace_back();
      segments.back().fontRes = res;
      segments.back().size = size;
      segments.back().lifted = lifted;
      segments.back().rise = rise;
      segments.back().fill = fill;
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

void setLine(const PageModel& m, int li, const std::vector<Piece>& pieces, Layout& L, Changes& changes) {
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
    ShowMod& mod = showOf(m, ri, changes);
    mod.replace = true;
    segmentsOf(run, m, mine, mod.segments);
  }
}

// Runs set at a place of their own are moved to where their line now has
// them; runs that follow on from the one before move with it.
void setPens(const PageModel& m, const Layout& L, Changes& changes) {
  float carried = 0;  // how far the pen is from where it was, after the last run
  for (size_t j = 0; j < m.runs.size(); j++) {
    const Run& run = m.runs[j];
    const bool mine = run.line >= 0 && L.lines.count(run.line) > 0;
    // A run set at a place given outright does not start where the pen is,
    // and after it, as after lines written behind a run, the pen goes back
    // to where the file had it.
    const ShowMod* found = nullptr;
    const auto page = changes.find(m.pageOfRun(static_cast<int>(j)));
    if (page != changes.end()) {
      const auto show = page->second.shows.find(run.op);
      if (show != page->second.shows.end()) found = &show->second;
    }
    const bool placed = found && found->placed();
    const bool returns = placed || (found && !found->tails.empty());
    const float base = run.explicitPos || placed ? 0 : carried;
    const float oldWidth = run.width * run.sx;
    if (mine && run.glyphs > 0 && !L.hasStart[j]) {
      // Nothing of it is left.
      ShowMod& mod = showOf(m, static_cast<int>(j), changes);
      mod.replace = true;
      mod.segments.clear();
      carried = returns ? 0 : base - oldWidth;
      continue;
    }
    float wanted = 0;
    if (mine) {
      const Line& line = m.lines[run.line];
      const float old = dot(fz_make_point(run.origin.x - line.origin.x, run.origin.y - line.origin.y), line.dir);
      wanted = L.newStart[j] - old;
    }
    const float correction = wanted - base;
    if (std::fabs(correction) > 0.004f && run.sx > 0)
      showOf(m, static_cast<int>(j), changes).before = correction / run.sx;
    const float width = (mine && L.changed[j]) ? L.newWidth[j] : oldWidth;
    carried = returns ? 0 : wanted + (width - oldWidth);
  }
}

bool besideOwn(const Reading& reading, int slot) {
  const Para& para = reading.get();
  const PageModel& m = *reading.model;
  const int own = para.partOf(slot);
  const Line& line = m.lines[static_cast<size_t>(para.lines[static_cast<size_t>(slot)])];
  for (int p = 0; p < own; p++) {
    if (!para.linkedAfter(p, own)) continue;
    const Line& first = m.lines[static_cast<size_t>(para.lines[static_cast<size_t>(para.parts[static_cast<size_t>(p)].from)])];
    const Line& last = m.lines[static_cast<size_t>(para.lines[static_cast<size_t>(para.parts[static_cast<size_t>(p) + 1].from) - 1])];
    if (first.sheet != line.sheet) continue;
    const Para::Part& there = para.parts[static_cast<size_t>(p)];
    const Para::Part& here = para.parts[static_cast<size_t>(own)];
    if (there.right > here.left && (there.left >= here.right || last.origin.y > line.origin.y - line.em)) return true;
  }
  return false;
}

void shiftBelow(const PageModel& m, const Para& para, float by, std::pair<float, float> column, Changes& changes, bool apart) {
  const Line& last = m.lines[para.lines.back()];
  if (std::fabs(last.dir.y) > 0.02f || last.dir.x <= 0 || last.up.y >= 0) return;  // upright pages only
  const int sheet = last.sheet;
  const fz_rect& bounds = m.sheets[static_cast<size_t>(sheet)].bounds;
  const fz_rect lastBox = fz_rect_from_quad(last.quad);
  const float baseline = last.origin.y;
  const std::set<int> own(para.lines.begin() + (apart ? para.lastPart() : 0), para.lines.end());
  // A page's number, alone on the lowest line of the page, stays where it
  // is, whatever its size: it is no part of the text above it.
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
      if (i != index && m.lines[i].sheet == sheet && !blank(m.lines[i]) &&
          m.lines[i].origin.y > line.origin.y - 0.3f * line.em)
        return false;
    return true;
  };

  // What moves as one or not at all: the lines of a paragraph in one column,
  // the parts of a formula or the cells of a table's row, a picture, a shape.
  struct Group {
    fz_rect box{};
    char kind = 't';         // t lines, d a drawing, p a path
    std::vector<int> items;
    bool single = false;     // a line by itself
    bool same = false;       // lines of the paragraph itself, after the ones that changed
    bool stays = false;      // it starts higher than the change does
    float move = 0;
  };
  // The paragraph's last line, over all that follows it in its column: a
  // title in the middle, or a block that was made narrower, stands over the
  // text beside its left edge too.
  Group root;
  root.box = lastBox;
  root.box.x1 = para.right;
  for (size_t i = static_cast<size_t>(para.lastPart()); i < para.lines.size(); i++)
    root.box.x0 = std::min(root.box.x0, m.lines[para.lines[i]].origin.x);
  if (std::min(root.box.x1, column.second) - std::max(root.box.x0, column.first) > 0.25f * (root.box.x1 - root.box.x0))
    root.box.x0 = column.first, root.box.x1 = column.second;
  root.move = by;
  std::vector<Group> groups;
  std::map<std::pair<int, int>, size_t> known;  // a paragraph and its part there -> its group
  for (size_t i = 0; i < m.lines.size(); i++) {
    const Line& line = m.lines[i];
    if (line.sheet != sheet || own.count(static_cast<int>(i)) || folio(i)) continue;
    fz_rect box = fz_rect_from_quad(line.quad);
    size_t at = groups.size();
    bool same = false, single = true;
    if (line.para >= 0 && m.paras[static_cast<size_t>(line.para)].wraps) {
      const Para& its = m.paras[static_cast<size_t>(line.para)];
      const auto slot = std::find(its.lines.begin(), its.lines.end(), static_cast<int>(i));
      const int part = slot == its.lines.end() ? 0 : its.partOf(static_cast<int>(slot - its.lines.begin()));
      same = line.para == last.para && part + 1 == static_cast<int>(para.parts.size());
      at = known.insert({{line.para, part}, at}).first->second;
      // Its short lines are of its whole width too.
      if (its.lines.size() >= 2 || its.mark.id != 0) {
        single = false;
        box.x0 = std::min(box.x0, its.parts[static_cast<size_t>(part)].left);
        box.x1 = std::max(box.x1, its.parts[static_cast<size_t>(part)].right);
      }
    }
    if (at == groups.size()) {
      groups.emplace_back();
      groups.back().box = box;
    }
    Group& group = groups[at];
    group.box = fz_union_rect(group.box, box);
    group.items.push_back(static_cast<int>(i));
    group.single = single;
    group.same = same;
    // A line of text is below when its baseline is: the box of a formula's
    // tall signs says little about where it stands.
    group.stays = group.stays || line.origin.y <= baseline + 0.3f * last.em;
  }
  for (Group& group : groups)
    if (!group.stays) group.box.y0 = std::max(group.box.y0, baseline + 0.15f * last.em);
  auto byTop = [](const Group& a, const Group& b) { return a.box.y0 < b.box.y0; };
  std::stable_sort(groups.begin(), groups.end(), byTop);
  for (size_t i = 0; i < groups.size(); i++) {
    // A row in the paragraph's own column.
    auto here = [&](const Group& group) {
      return group.single && !group.stays && group.box.x0 > root.box.x0 - last.em && group.box.x1 < root.box.x1 + last.em;
    };
    if (!here(groups[i])) continue;
    for (size_t k = i + 1; k < groups.size();) {
      Group& a = groups[i];
      const Group& b = groups[k];
      const float both = std::min(a.box.y1, b.box.y1) - std::max(a.box.y0, b.box.y0);
      if (!here(b) || both <= 0.35f * std::min(a.box.y1 - a.box.y0, b.box.y1 - b.box.y0)) {
        k++;
        continue;
      }
      a.box = fz_union_rect(a.box, b.box);
      a.items.insert(a.items.end(), b.items.begin(), b.items.end());
      groups.erase(groups.begin() + static_cast<std::ptrdiff_t>(k));
      k = i + 1;  // the row is taller now
    }
  }
  auto thing = [&](char kind, size_t index, int on, fz_rect box) {
    if (on != sheet || box.y0 <= baseline + 0.15f * last.em) return;
    if (box.x1 - box.x0 < 1.0f) box.x0 -= 0.5f, box.x1 += 0.5f;  // an upright rule
    Group group;
    group.box = box;
    group.kind = kind;
    group.items.push_back(static_cast<int>(index));
    groups.push_back(std::move(group));
  };
  for (size_t i = 0; i < m.drawings.size(); i++) thing('d', i, m.drawings[i].sheet, fz_rect_from_quad(m.drawings[i].quad));
  // A rule that is drawn with a line goes where that goes.
  for (size_t i = 0; i < m.paths.size(); i++)
    if (m.paths[i].line < 0) thing('p', i, m.paths[i].sheet, m.paths[i].box);
  std::stable_sort(groups.begin(), groups.end(), byTop);

  // A block that reaches a little into the next column is not over it.
  auto over = [](const Group& a, const Group& b) {
    const float narrow = std::min(a.box.x1 - a.box.x0, b.box.x1 - b.box.x0);
    return std::min(a.box.x1, b.box.x1) - std::max(a.box.x0, b.box.x0) > std::max(1.0f, 0.25f * narrow) - (narrow < 2.0f ? 0.5f : 0.0f);
  };
  // All that is in the column stands one under the other, however wide it is.
  for (Group& group : groups)
    if (!group.stays && over(root, group)) {
      group.box.x0 = std::min(group.box.x0, root.box.x0);
      group.box.x1 = std::max(group.box.x1, root.box.x1);
    }

  const float usual = std::max(0.0f, para.leading - (lastBox.y1 - lastBox.y0));  // white between two of its lines
  // Those over the next one that may still have to do with it, by the order
  // of where they start.
  std::vector<const Group*> above{&root};
  if (by > 0) {
    // Each stretch of white clearly wider than the white between two lines
    // gives what it has to spare; what stands after it moves by what is
    // still needed. So the things far below stay.
    auto asks = [&](const Group& over, const Group& group) {
      const float gap = group.box.y0 - over.box.y1;
      return over.move - (gap > usual + 4.0f ? gap - (usual + 3.0f) : 0.0f);
    };
    float lowest = lastBox.y1 + by;
    bool room = bounds.y1 - lastBox.y1 >= by + 30.0f;
    std::vector<char> moved(m.lines.size(), 0);
    for (Group& group : groups) {
      if (group.stays) continue;
      above.erase(std::remove_if(above.begin(), above.end(), [&](const Group* one) { return asks(*one, group) < 0.01f; }), above.end());
      for (const Group* one : above)
        if (one == &root || one->box.y0 < group.box.y0 - 0.5f)
          if (over(*one, group)) group.move = std::max(group.move, asks(*one, group));
      if (group.same) group.move = by;
      if (group.move < 0.01f) {
        group.move = 0;
        continue;
      }
      above.push_back(&group);
      room = room && bounds.y1 - group.box.y1 >= group.move + 30.0f;
      lowest = std::max(lowest, group.box.y1 + group.move);
      if (group.kind == 't')
        for (int li : group.items) moved[static_cast<size_t>(li)] = 1;
    }
    if (!room) throw Error("no-room", "There is no room left under this paragraph for another line.");
    // The page's running text ends somewhere, and under it may stand a page
    // number or a footer. What moves may go lower than the text did, but
    // not into that.
    float textEnd = lastBox.y1;
    // (Small print at the foot of a page can run to several lines too; the
    // running text is of this paragraph's size, or near it, or under a title
    // of the size most of the page is set in.)
    auto running = [&](const Line& line) {
      return line.sheet == sheet && line.para >= 0 && m.paras[static_cast<size_t>(line.para)].lines.size() >= 2;
    };
    std::map<long, size_t> letters;
    for (const Line& line : m.lines)
      if (running(line)) letters[std::lround(line.em * 10)] += line.text.size();
    float size = last.em;
    size_t most = 0;
    for (const auto& entry : letters)
      if (entry.second > most) most = entry.second, size = static_cast<float>(entry.first) / 10.0f;
    for (const Line& line : m.lines)
      if (running(line) && line.em >= 0.9f * std::min(last.em, size)) textEnd = std::max(textEnd, fz_rect_from_quad(line.quad).y1);
    if (lowest > textEnd + 0.5f) {
      float under = 1e9f;  // the top of what stands under the text
      for (size_t i = 0; i < m.lines.size(); i++) {
        if (m.lines[i].sheet != sheet || moved[i] || own.count(static_cast<int>(i)) || blank(m.lines[i])) continue;
        const fz_rect box = fz_rect_from_quad(m.lines[i].quad);
        if (box.y0 >= textEnd - 1.0f) under = std::min(under, box.y0);
      }
      if (lowest + 0.6f * para.leading > under)
        throw Error("no-room", "There is no room left on the page under this paragraph for another line.");
    }
  } else {
    // What follows closely comes up with it, as far as the first stretch of
    // white that sets things apart, or the first thing that stays.
    const float close = std::max(1.0f, 0.75f * usual) + 0.5f * para.leading;
    for (Group& group : groups) {
      above.erase(std::remove_if(above.begin(), above.end(),
                                 [&](const Group* one) { return group.box.y0 - one->box.y1 >= close - std::min(0.0f, one->move == 0 ? by : 0); }),
                  above.end());
      bool goes = false;
      float nearest = -1e9f;
      for (const Group* one : above) {
        if ((one != &root && one->box.y0 >= group.box.y0 - 0.5f) || !over(*one, group)) continue;
        // One that stays, and that it would come up into.
        if (one->move == 0 && one->box.y1 > group.box.y0 + by - 1.0f) nearest = 1e9f, goes = false;
        if (one->box.y1 > nearest) nearest = one->box.y1, goes = one->move != 0 && group.box.y0 - nearest < close;
      }
      if (!group.stays && (goes || group.same)) group.move = by;
      above.push_back(&group);
    }
  }
  std::multimap<int, int> with;  // a line and the rules drawn with it
  for (size_t i = 0; i < m.paths.size(); i++)
    if (m.paths[i].line >= 0) with.insert({m.paths[i].line, m.paths[i].op});
  for (const Group& group : groups) {
    if (std::fabs(group.move) < 0.01f) continue;
    const fz_point delta = inPage(m, sheet, 0, group.move);
    Mods& mods = changes[m.sheets[static_cast<size_t>(sheet)].page];
    for (int index : group.items) {
      if (group.kind == 't') {
        for (int ri : m.lines[index].runs) {
          ShowMod& mod = showOf(m, ri, changes);
          mod.move = true;
          mod.delta = delta;
        }
        const auto rules = with.equal_range(index);
        for (auto rule = rules.first; rule != rules.second; ++rule) mods.paths[rule->second].delta = delta;
      } else if (group.kind == 'd') {
        DrawMod& mod = mods.draws[m.drawings[index].op];
        mod.move = true;
        mod.delta = delta;
      } else {
        mods.paths[m.paths[index].op].delta = delta;
      }
    }
  }
}

Pieces piecesOf(const PageModel& m, const Para& para) {
  Pieces out;
  std::vector<Piece>& pieces = out.all;
  std::vector<int>& charPiece = out.charPiece;
  bool& spaceGlyphs = out.spaceGlyphs;
  const int slots = static_cast<int>(para.lines.size());
  std::vector<float> lastGaps, allGaps;
  std::vector<std::pair<size_t, size_t>> bars;  // the pieces from and up to which one keeps them together
  for (int k = 0; k < slots; k++) {
    const int li = para.lines[k];
    const Line& line = m.lines[li];
    const int softAt = para.join[k] == 2 ? static_cast<int>(line.atoms.size()) - 1 : -1;
    float along = 0;
    for (const Rule& rule : rulesOf(m, li))
      if (!rule.plain) bars.push_back({pieces.size() + static_cast<size_t>(rule.from), pieces.size() + static_cast<size_t>(rule.to)});
    for (size_t i = 0; i < line.atoms.size(); i++) {
      const LineAtom& atom = line.atoms[i];
      Piece piece;
      piece.at = along;
      along += atom.w;
      piece.kind = atom.kind;
      piece.run = atom.run;
      piece.atom = atom.atom;
      piece.home = li;
      piece.nth = static_cast<int>(i);
      piece.between = atom.atom < 0;
      piece.w = atom.w;
      piece.text = atom.text;
      piece.blank = atom.kind == LineAtom::G && atom.text == U" ";
      piece.soft = static_cast<int>(i) == softAt;
      piece.guess = piece.soft && static_cast<size_t>(k) < para.guess.size() && para.guess[static_cast<size_t>(k)] != 0;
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

  // Room much narrower than a space between words is spacing inside
  // something (the dots of an ellipsis): no line ends there and it does not
  // stretch. Neither does the room under a short bar.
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
      if ((piece.kind == LineAtom::Gap || piece.kind == LineAtom::XGap) && thin(piece.w) && !narrowSpace(piece))
        piece.tied = true;
    }
    for (const auto& bar : bars) {
      auto room = [](const Piece& piece) {
        return piece.kind == LineAtom::Gap || piece.kind == LineAtom::XGap || piece.blank;
      };
      const auto first = pieces.begin() + static_cast<std::ptrdiff_t>(bar.first);
      const auto last = pieces.begin() + static_cast<std::ptrdiff_t>(bar.second) + 1;
      if (std::count_if(first, last, room) > 3) continue;
      for (auto piece = first; piece != last; ++piece) piece->tied = piece->tied || room(*piece);
    }
    // The room between an item's number or mark and its text is wider than a
    // space between words and is none: it keeps its width.
    size_t said = 0;
    for (Piece& piece : pieces) {
      if (piece.brk || said > 4) break;
      const bool room = piece.kind == LineAtom::Gap || piece.kind == LineAtom::XGap;
      if (room && said > 0 && piece.w > 0.9f * lineEm) {
        piece.tied = true;
        break;
      }
      if (piece.kind == LineAtom::G && !piece.blank) said += piece.text.size();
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
  // A space between words: as wide as the spaces of the paragraph's last
  // line, which is set at their natural width.
  out.natural = median(lastGaps.size() >= 2 ? lastGaps : allGaps);
  return out;
}

// Marks that no line of Chinese or Japanese starts with: they close what
// stands before them.
bool startsNoLine(char32_t ch) {
  static const std::u32string marks =
      U"\u3001\u3002\uFF0C\uFF0E\uFF1A\uFF1B\uFF01\uFF1F\uFF09\uFF3D\uFF5D\u3009\u300B\u300D\u300F\u3011\u3015\u3017\u3019"
      U"\u301E\u301F\u2019\u201D\u2026\u2014\u00B7\u30FB\u30FC\uFF05\u2030\uFF5E\u301C\u3005\u309D\u309E\u30FD\u30FE"
      U"\u3041\u3043\u3045\u3047\u3049\u3063\u3083\u3085\u3087\u308E\u30A1\u30A3\u30A5\u30A7\u30A9\u30C3\u30E3\u30E5\u30E7\u30EE\u30F5\u30F6"
      U",.:;!?)]}%";
  return marks.find(ch) != std::u32string::npos;
}

// And those that no line ends with, since they open what follows.
bool endsNoLine(char32_t ch) {
  static const std::u32string marks =
      U"\uFF08\uFF3B\uFF5B\u3008\u300A\u300C\u300E\u3010\u3014\u3016\u3018\u301D\u2018\u201C\uFFE5\uFF04\u00A5([{";
  return marks.find(ch) != std::u32string::npos;
}

std::vector<Token> tokensOf(const std::vector<Piece>& seq, int from, float natural) {
  std::vector<Token> tokens;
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
    const Piece& p = seq[static_cast<size_t>(i)];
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
    if (isRoom(p)) {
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
      const bool between = before && (ideograph || wasIdeograph) && !p.text.empty() && !before->text.empty() &&
                           !startsNoLine(p.text[0]) && !endsNoLine(before->text.back());
      if (before && (afterHyphen || between)) {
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
  return tokens;
}

float widthOf(const std::vector<Token>& tokens, size_t t0, size_t e) {
  float w = 0;
  for (size_t i = t0; i < e; i++)
    if (tokens[i].kind == Token::Word || tokens[i].kind == Token::Glue) w += tokens[i].w;
  if (e < tokens.size() && tokens[e].kind == Token::Hyph) w += tokens[e].w;
  return w;
}

int spacesOf(const std::vector<Token>& tokens, size_t t0, size_t e) {
  int n = 0;
  for (size_t i = t0; i < e; i++)
    if (tokens[i].kind == Token::Glue) n++;
  return n;
}

size_t fillRow(const std::vector<Token>& tokens, size_t t, float measure, bool justified, float natural) {
  size_t best = tokens.size() + 1;
  for (size_t i = t + 1; i <= tokens.size(); i++) {
    if (i < tokens.size() && tokens[i].kind == Token::Word) continue;
    const float nat = widthOf(tokens, t, i);
    const float allow = justified ? 0.2f * natural * static_cast<float>(spacesOf(tokens, t, i)) : 0.01f;
    if (nat <= measure + allow) {
      best = i;
    } else {
      if (best > tokens.size()) best = i;  // one word too long for the line stands alone
      break;
    }
  }
  return best > tokens.size() ? tokens.size() : best;
}

std::string onLooksNote(int page) {
  return "Lines went on to page " + std::to_string(page + 1) +
         ", which looks like the next page of this text. If that page stands for itself, undo this and make room here.";
}

std::string joinedNote(const std::vector<Token>& tokens, const std::vector<std::pair<size_t, size_t>>& rows) {
  if (rows.empty()) return "";
  auto wordAt = [&](size_t i) {
    std::u32string word;
    if (i < tokens.size() && tokens[i].kind == Token::Word)
      for (const Piece& p : tokens[i].pieces)
        if (p.kind == LineAtom::G) word += p.text;
    return word;
  };
  std::vector<std::string> words;
  for (size_t i = rows.front().first; i < rows.back().second && i < tokens.size(); i++) {
    const Token& token = tokens[i];
    if (token.kind != Token::Hyph || token.pieces.empty() || !token.pieces.front().guess || i == 0) continue;
    bool ends = false;
    for (const auto& row : rows) ends = ends || row.second == i;
    if (ends) continue;
    // The end of the word before it and the start of the one after: the
    // letters and hyphens around the place, not what else stands by them.
    std::u32string before = wordAt(i - 1), after = wordAt(i + 1), word;
    size_t from = before.size(), to = 0;
    while (from > 0 && before[from - 1] != U' ' && !isCjk(before[from - 1])) from--;
    while (to < after.size() && after[to] != U' ' && !isCjk(after[to])) to++;
    word = before.substr(from) + after.substr(0, to);
    if (!word.empty() && words.size() < 3) words.push_back("\"" + utf8(word) + "\"");
  }
  if (words.empty()) return "";
  std::string list;
  for (size_t i = 0; i < words.size(); i++) list += (i == 0 ? "" : i + 1 == words.size() ? " and " : ", ") + words[i];
  return std::string(words.size() == 1 ? "A word that the end of a line had broken is" : "Words that the end of a line had broken are") +
         " now written as one: " + list + ". Nothing near says whether " + (words.size() == 1 ? "it has" : "they have") +
         " a hyphen there, so put it in if " + (words.size() == 1 ? "it does." : "they do.");
}

std::vector<Piece> rowOf(const std::vector<Token>& tokens, size_t t0, size_t e, float natural, int slot, int line) {
  std::vector<Piece> out;
  for (size_t i = t0; i < e; i++) {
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
  if (e < tokens.size()) {
    const Token& end = tokens[e];
    if (end.kind == Token::Hyph)
      out.push_back(end.pieces.front());
    else if (end.kind == Token::Glue && line >= 0 && end.oldBreak == slot)
      for (const Piece& p : end.pieces)
        if (p.blank && !p.fresh && p.home == line) out.push_back(p);
  }
  return out;
}

// The places between two ideographs of a row, where a line that has too few
// spaces takes its white: the letter before each. Those set by a kern that an
// earlier line had for that are counted, and the kern is given back (`reset`).
std::vector<size_t> seamsOf(std::vector<Piece>& row, size_t inked, bool reset) {
  std::vector<size_t> seams;
  size_t last = row.size();  // the letter before
  for (size_t i = 0; i < inked; i++) {
    const Piece& p = row[i];
    if (isRoom(p)) last = row.size();
    if (p.kind != LineAtom::G || p.text.empty() || isRoom(p)) continue;
    if (last < row.size() && isCjk(p.text[0]) && isCjk(row[last].text.back())) {
      // The white in a full-width mark is the mark's own.
      const bool plain = !startsNoLine(p.text[0]) && !startsNoLine(row[last].text.back()) &&
                         !endsNoLine(p.text[0]) && !endsNoLine(row[last].text.back());
      for (size_t k = last + 1; k < i && reset && plain; k++)
        if (row[k].kind == LineAtom::K && std::fabs(row[k].w) < 0.25f * p.em) row[k].w = row[k].extra = 0;
      seams.push_back(last);
    }
    last = i;
  }
  return seams;
}

void spaceRow(std::vector<Piece>& out, float measure, float natural, bool reset, bool full) {
  if (reset) {
    // Its spaces at their natural width first.
    for (Piece& p : out) {
      if (p.stretch) p.w = 0, p.extra = 0;
      if (!isRoom(p)) continue;
      if (p.kind == LineAtom::G)
        p.extra = natural - p.w;
      else
        p.w = natural, p.extra = 0;
    }
  }
  // Spaces at the line's end are past its edge and take no share.
  size_t inked = out.size();
  while (inked > 0 && isRoom(out[inked - 1])) inked--;
  const std::vector<size_t> seams = full ? seamsOf(out, inked, reset) : std::vector<size_t>();
  if (!reset && full) {
    // One that was typed is as wide as the others of its line are.
    float white = 0;
    int others = 0;
    for (size_t i = 0; i < inked; i++) {
      const Piece& p = out[i];
      if (p.stretch || (isRoom(p) && !p.fresh)) white += p.w + p.extra;
      if (isRoom(p) && !p.fresh) others++;
    }
    for (size_t i = 0; i < inked && others > 0; i++) {
      Piece& p = out[i];
      if (!isRoom(p) || !p.fresh) continue;
      const float w = white / static_cast<float>(others);
      if (p.kind == LineAtom::G)
        p.extra = w - p.w;
      else
        p.w = w, p.extra = 0;
    }
  }
  float have = 0;
  int n = 0;
  for (size_t i = 0; i < inked; i++) {
    have += out[i].w + out[i].extra;
    if (isRoom(out[i])) n++;
  }
  // A line that keeps its spaces and would now run past its edge: those that
  // are wider than others give way first.
  if (!reset && !full && have > measure + 0.01f) {
    float spare = 0;
    for (size_t i = 0; i < inked; i++)
      if (isRoom(out[i])) spare += std::max(0.0f, out[i].w + out[i].extra - natural);
    if (spare <= 0) return;
    const float share = std::min(1.0f, (have - measure) / spare);
    for (size_t i = 0; i < inked; i++) {
      Piece& p = out[i];
      if (!isRoom(p)) continue;
      const float less = share * std::max(0.0f, p.w + p.extra - natural);
      if (p.kind == LineAtom::G)
        p.extra -= less;
      else
        p.w -= less;
    }
    return;
  }
  // The last line of a paragraph took a word its spaces were to make room for.
  const bool over = reset && have > measure + 0.01f;
  if (full && seams.size() >= 6) {
    // Chinese and Japanese are set to the margin by a little white between
    // all their letters.
    const float share = (measure - have) / static_cast<float>(seams.size() + static_cast<size_t>(n));
    if (share > 0.2f * out[seams.front()].em || share < -0.1f * out[seams.front()].em) return;  // left as it falls
    for (size_t i : seams) out[i].extra += share;
    for (size_t i = 0; i < inked; i++) {
      if (!isRoom(out[i])) continue;
      (out[i].kind == LineAtom::G ? out[i].extra : out[i].w) += share;
    }
    return;
  }
  if (n == 0 || (!full && !over)) return;
  const float each = (measure - have) / static_cast<float>(n);
  if (each > 2.2f * natural || each < -0.5f * natural) return;  // left as it falls
  for (size_t i = 0; i < inked; i++) {
    Piece& p = out[i];
    if (!isRoom(p)) continue;
    if (p.kind == LineAtom::G)
      p.extra += each;
    else
      p.w += each;
  }
}

Piece spacePiece(Doc& doc, const PageModel& m, int ri, bool glyph, float natural) {
  const Run& run = m.runs[static_cast<size_t>(ri)];
  Piece piece;
  piece.run = ri;
  piece.fresh = true;
  piece.text = U" ";
  uint32_t code = 0;
  int nbytes = 0;
  if (glyph && run.font && run.font->encode(U' ', &code, &nbytes)) {
    run.font->claim(doc, code);
    piece.kind = LineAtom::G;
    piece.blank = true;
    piece.bytes = codeBytes(code, nbytes);
    piece.w = advanceOf(run, run.font->width(code), nbytes == 1 && code == 32);
    piece.extra = natural - piece.w;
  } else {
    piece.kind = LineAtom::Gap;
    piece.w = natural;
  }
  return piece;
}


namespace {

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
  const int index = request.value("line", -1);
  {
    auto own = modelOf(doc, page);
    if (index < 0 || index >= static_cast<int>(own->lines.size())) throw Error("no-item", "There is no such line.");
    if (!own->lines[index].editable)
      throw Error("locked",
                  std::string("This text cannot be edited: ") + (own->lines[index].locked ? own->lines[index].locked : ""));
  }
  if (!restyle && (!request.contains("text") || !request["text"].is_string()))
    throw Error("bad-request", "text is needed.");
  // The model and the paragraph in it stay as they were read while the pages
  // change under them.
  const Reading reading = readingOf(doc, page, index);
  const PageModel& m = *reading.model;
  const Para& para = reading.get();
  const std::u32string& now = para.text;
  const int slots = static_cast<int>(para.lines.size());
  std::u32string want = restyle ? now : tidy(request["text"].get<std::string>());
  // The part of the text that the request is about: all of it, or what stands
  // on this page.
  size_t inFrom = 0, inTo = now.size();
  if (reading.many() && request.value("within", "") == "page") {
    int first = slots, last = -1;
    for (int k = 0; k < slots; k++)
      if (reading.page(para.lines[k]) == page) first = std::min(first, k), last = std::max(last, k);
    if (last >= 0) {
      inFrom = static_cast<size_t>(para.at[first]);
      inTo = static_cast<size_t>(para.at[last] + para.len[last]);
      if (!restyle) {
        // Read by itself, the page's last line shows the hyphen of the word it breaks.
        const char32_t broken = para.join[last] == 2 ? m.lines[para.lines[last]].text.back() : 0;
        if (broken != 0 && !want.empty() && want.back() == broken) want.pop_back();
        want = now.substr(0, inFrom) + want + now.substr(inTo);
      }
    }
  }
  const Place head{reading.page(para.lines.front()),
                   fz_make_point(m.lines[para.lines.front()].origin.x - reading.sheet(para.lines.front()).dx,
                                 m.lines[para.lines.front()].origin.y)};

  auto described = [&](json result) {
    // The paragraph as its pages now have it, found again by where it starts:
    // by itself, or at the head of a longer line that it is read as now.
    result["revision"] = doc.pageRev(page);
    if (!result.contains("para")) {
      const auto fresh = modelOf(doc, head.page);
      int at = lineAt(*fresh, head.origin);
      const int run = at < 0 ? runAt(*fresh, head.origin) : -1;
      if (run >= 0 && fresh->lines[static_cast<size_t>(fresh->runs[static_cast<size_t>(run)].line)].runs.front() == run)
        at = fresh->runs[static_cast<size_t>(run)].line;
      if (at >= 0) {
        const Reading there = readingOf(doc, head.page, at);
        const int start = there.get().lines.front();
        if (there.page(start) == head.page && there.number(start) == at) result["para"] = wholeJson(there);
      }
    }
    return result;
  };

  if (want == now && !restyle) return described({{"changed", false}});
  if (want.find_first_not_of(U' ') == std::u32string::npos) {
    Changes changes;
    size_t removed = 0;
    for (int li : para.lines) {
      for (int ri : m.lines[li].runs) showOf(m, ri, changes).remove = true, removed++;
      dropRules(m, li, changes);
    }
    operation(doc, "Delete", [&] {
      carryLinks(doc, changes);
      writeChanges(doc, changes);
    });
    json result = {{"changed", true}, {"removed", removed}};
    result["para"] = {{"lines", json::array()}, {"pages", json::array()}, {"text", ""}, {"at", json::array()}, {"len", json::array()}, {"wraps", true}};
    result["revision"] = doc.pageRev(page);
    return result;
  }

  Edited edited = editedOf(now, want);
  size_t a = edited.from, b = edited.to;
  std::u32string typed = std::move(edited.typed);
  if (restyle) {
    // The stretch to set anew, counted as the window counts characters.
    const std::u32string part = now.substr(inFrom, inTo - inFrom);
    a = inFrom + placeOf16(part, restyle->from);
    b = restyle->to == static_cast<size_t>(-1) ? inTo : inFrom + placeOf16(part, restyle->to);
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
    json edit = {{"doc", doc.id},
                 {"page", reading.page(para.lines[slot])},
                 {"line", reading.number(para.lines[slot])},
                 {"text", utf8(text)}};
    json result = editLine(doc, edit);
    result.erase("line");
    result.erase("text");
    return described(std::move(result));
  };
  if (!para.wraps && !restyle) return inLine();
  const char* const cannot = "This text cannot be set in another font here.";

  // The paragraph as pieces, line after line, with a mark where each ends.
  Pieces read = piecesOf(m, para);
  std::vector<Piece>& pieces = read.all;
  const std::vector<int>& charPiece = read.charPiece;
  if (charPiece.size() != now.size()) {
    if (restyle) throw Error("locked", cannot);
    return inLine();
  }

  // The same span in pieces. A glyph that stands for several characters (fi)
  // is replaced whole.
  const int count = static_cast<int>(pieces.size());
  int first, last;  // pieces [first, last) go, or are set anew
  // A kern that makes a space wider or narrower is that space's own: the one
  // before it, else the one after it.
  auto ofSpaceBefore = [&](int i) { return pieces[i].stretch && i > 0 && pieces[i - 1].blank; };
  auto ofSpaceAfter = [&](int i) { return pieces[i].stretch && !ofSpaceBefore(i); };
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
             (pieces[first - 1].brk || pieces[first - 1].soft || pieces[first - 1].kind == LineAtom::K) && !ofSpaceBefore(first - 1))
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
    while (first > 0 && pairKern(first - 1) && !ofSpaceBefore(first - 1)) first--;
    while (last < count && pairKern(last) && !ofSpaceAfter(last)) last++;
  }

  // The run the new text joins: the one it replaces text in, else the one
  // before it, else the one after. An ideograph is a word by itself, set like
  // the ones around it and not like a formula's letter beside it.
  int host = -1;
  const bool ideographs = !typed.empty() && isCjk(typed.front());
  auto letter = [&](int i) { return !pieces[i].brk && pieces[i].kind == LineAtom::G && pieces[i].atom >= 0; };
  // A letter of the line's own text: on its baseline, at its size, with a reading.
  auto plain = [&](int i) {
    if (!letter(i) || pieces[i].home < 0 || pieces[i].text.find(char32_t(0xFFFD)) != std::u32string::npos) return false;
    const Line& line = m.lines[pieces[i].home];
    return std::fabs(pieces[i].lift) < 0.05f * line.em && pieces[i].em > 0.9f * line.em;
  };
  for (const bool alike : {true, false}) {
    if (alike && !ideographs) continue;
    auto fits = [&](int i) { return !alike || (!pieces[i].text.empty() && isCjk(pieces[i].text.back())); };
    for (int i = first; i < last && host < 0; i++)
      if (letter(i) && fits(i)) host = pieces[i].run;
    if (host < 0 && first > 0 && letter(first - 1) && !pieces[first - 1].blank && fits(first - 1) && alike == ideographs &&
        (typed.empty() || typed.front() != U' ')) {
      // Typed onto the end of a word: in that word's own setting, be it an index.
      host = pieces[first - 1].run;
    }
    // A new word: set as the text around it, not as the exponent or the root's sign next to it.
    for (int i = first - 1; i >= 0 && host < 0; i--)
      if (plain(i) && fits(i)) host = pieces[i].run;
    for (int i = last; i < count && host < 0; i++)
      if (plain(i) && fits(i)) host = pieces[i].run;
  }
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
  float natural = read.natural;
  if (natural <= 0 && hasSpace) natural = advanceOf(hostRun, font.width(spaceCode), spaceBytes == 1 && spaceCode == 32);
  if (natural <= 0) natural = 0.28f * hostRun.em;

  json result = {{"changed", true}};
  // The lines as they come to stand, each with its page, its place there and
  // what it shows of the text.
  struct Out {
    Place place;
    int at = 0, len = 0;
    float width = 0;  // of its column
    int ends = 0;     // see Mark
  };
  std::vector<Out> out;
  int grew = 0;
  bool wrapped = true, flowed = false;
  std::optional<Error> stuck;  // why the text after it could not move on, which says more than that its page is full
  bool strayed = false;        // a sign that may call for a note went to another page (see kStrayed)
  int onLooks = -1;            // a page that lines went to by its look alone (Flow::onLooks)
  bool vacated = false;        // the last of its linked blocks holds no text any more
  std::string joined;          // a word lost a hyphen that was only guessed to be a line break's (joinedNote)
  // The paragraph as it is to be read, whatever the page looks like now.
  // `columns`: of its parts, as they were (columnsOf).
  auto ownNow = [&](const std::vector<std::pair<float, float>>& columns) {
    Kept own;
    own.text = want;
    own.mark = markOf(m, para, 0, 0);
    for (const Out& line : out) {
      size_t part = columns.size() - 1;
      for (size_t p = columns.size(); p-- > 0;)
        if (reading.page(para.lines[static_cast<size_t>(para.parts[p].from)]) == line.place.page) part = p;
      own.lines.push_back({line.place, line.width, line.ends, columns[part].first, columns[part].second,
                           want.substr(static_cast<size_t>(line.at), static_cast<size_t>(line.len))});
    }
    return own;
  };
  auto placeOf = [&](int li, fz_point origin) {
    return Place{reading.page(li), fz_make_point(origin.x - reading.sheet(li).dx, origin.y)};
  };
  // Where a line is found again: with nothing on it but an exponent, say, it
  // is read as standing that much higher.
  auto raised = [&](const std::vector<Piece>& row, fz_point origin) {
    float lift = 0;
    bool any = false;
    for (const Piece& p : row) {
      if (p.kind != LineAtom::G || p.blank) continue;
      if (any && std::fabs(p.lift - lift) > 0.01f * hostRun.em) return origin;
      lift = p.lift;
      any = true;
    }
    return fz_make_point(origin.x, origin.y - lift);
  };
  auto widthAt = [&](int slot) {
    const Para::Part& part = para.parts[static_cast<size_t>(para.partOf(std::min(slot, slots - 1)))];
    return part.right - part.left;
  };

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
        guard([&] { pg = pdf_load_page(c, doc.pdf, m.pageOfRun(host)); });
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
      const Piece* over = nullptr;  // the first letter that goes
      for (int i = first; i < last && !over; i++)
        if (pieces[i].kind == LineAtom::G && !pieces[i].brk && !pieces[i].blank) over = &pieces[i];
      for (size_t ti = 0; ti < typed.size(); ti++) {
        const char32_t ch = typed[ti];
        Donor* donor = standIn[ti];
        Piece piece;
        piece.run = host;
        piece.fresh = true;
        if (over) piece.overHome = over->home, piece.overNth = over->nth;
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
        // The font goes among the resources of each page the stretch is on.
        std::map<int, pdf_page*> pages;
        auto dropPages = [&] {
          for (auto& entry : pages) fz_drop_page(c, &entry.second->super);
        };
        try {
          std::map<std::pair<const FontInfo*, int>, Donor*> faces;
          auto faceFor = [&](const Run& from) {
            const FontInfo* key = from.font.get();
            const int on = m.sheets[static_cast<size_t>(from.sheet)].page;
            auto have = faces.find({key, on});
            if (have != faces.end()) return have->second;
            pdf_page*& pg = pages[on];
            if (!pg) guard([&] { pg = pdf_load_page(c, doc.pdf, on); });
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
            faces[{key, on}] = donor;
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
              q.nth = p.nth;
              q.at = p.at;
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
          dropPages();
          throw;
        }
        dropPages();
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

      const std::vector<Token> tokens = tokensOf(seq, from, natural);
      auto measure = [&](int slot) {
        if (!para.wraps) return 1e9f;  // it stands alone, and grows at its end
        if (slot < slots) {
          const Line& line = m.lines[para.lines[slot]];
          return line.flushRight ? line.x1 : para.parts[static_cast<size_t>(para.partOf(slot))].right - startOf(line);
        }
        return para.right - para.left;
      };

      struct Plan {
        int slot = 0;
        size_t t0 = 0, e = 0;
        bool empty = false;
        bool reset = false;   // its words are not the ones it had: set its spaces anew
        int at = 0, len = 0;
        int ends = 0;         // see Mark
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
          const float nat = widthOf(tokens, t, end);
          const int sp = spacesOf(tokens, t, end);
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
              // And by how much they are off their natural width then.
              const float each = -change / static_cast<float>(sp) / natural;
              const float total = line.flushRight ? (M - nat) / static_cast<float>(sp) / natural : each;
              if (each >= -0.35f && each <= 0.6f && total >= -0.4f && total <= 1.1f) e = end;
            }
          } else {
            // Ragged: the line holds as long as it fits and the next word would not.
            if (nat <= M + 0.01f) {
              size_t next = old + 1;
              while (next < tokens.size() && tokens[next].kind == Token::Word) next++;
              if (widthOf(tokens, t, next) > M + 0.01f) e = end;
            }
          }
        }
        // Kept, its spaces stay as they are but for the change. Filled anew
        // it may end at the same word, and then they are set anew as well:
        // loose spaces and a longer word would run past the edge.
        const bool kept = e <= tokens.size();
        if (e > tokens.size()) e = fillRow(tokens, t, M, para.justified, natural);
        Plan plan;
        plan.slot = slot;
        plan.t0 = t;
        plan.e = e;
        plan.reset = !(kept && sameStart && slot < slots && e == was);
        plan.at = pos;
        if (e < tokens.size()) plan.ends = tokens[e].kind == Token::Hyph ? 1 : tokens[e].kind == Token::Zero ? 2 : 0;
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

      {
        std::vector<std::pair<size_t, size_t>> set;
        for (const Plan& plan : plans)
          if (!plan.empty) set.push_back({plan.t0, plan.e});
        joined = joinedNote(tokens, set);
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
      // Sets a piece that is not written by a run of the line in run `ri`,
      // whose baseline stands `runLift` above the line's.
      Names names(doc);
      auto adopt = [&](Piece& piece, int ri, float runLift) {
        const Run& run = m.runs[ri];
        if (isRoom(piece)) {
          const Piece was = std::move(piece);
          piece = spacePiece(doc, m, ri, read.spaceGlyphs, natural);
          piece.home = was.home, piece.nth = was.nth;
          piece.overHome = was.overHome, piece.overNth = was.overNth;
          return;
        }
        if (piece.kind != LineAtom::G) {
          piece.fresh = true;
          piece.atom = -1;
          piece.between = false;
          piece.run = ri;
          return;
        }
        const int si = piece.src >= 0 ? piece.src : piece.run;
        const Run& own = m.runs[si];
        if (!compatible(own, run)) throw NoWrap{};
        if (!piece.fresh) {
          const Atom& atom = own.atoms[piece.atom];
          piece.bytes = codeBytes(atom.code, atom.nbytes);
          piece.unit = own.font->width(atom.code) * 0.001f;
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
        // Its font and its colour, by the names they go by on that run's page.
        const int there = m.pageOfRun(ri), here = m.pageOfRun(si);
        const std::string face = names.font(there, here, piece.face.empty() ? own.fontRes : piece.face);
        piece.fontRes = face == run.fontRes ? std::string() : face;
        const std::shared_ptr<const Paint> fill = names.paint(there, here, own.fill);
        piece.fill = samePaint(fill, run.fill) ? nullptr : fill;
        piece.run = ri;
      };
      auto space = [&](std::vector<Piece>& row, const Plan& plan, bool wasFlush) {
        const bool full = para.justified && plan.e < tokens.size();
        spaceRow(row, measure(plan.slot), natural, plan.reset || (wasFlush && !full), full);
      };

      // The mark of a note takes that along when it comes to stand in another
      // column or on another page, and with it goes the room there is for
      // lines. So they are all laid anew then, as for another shape.
      bool carried = false;
      std::vector<int> held;  // the lines that one kept from the column before: they may have room there now
      if (para.parts.size() > 1) {
        const Flow foot(doc, page, index);
        auto callOf = [&](const Piece& p) {
          if (p.home < 0 || p.nth < 0 || p.kind != LineAtom::G) return Flow::Call::No;
          return foot.calls({reading.page(p.home), reading.number(p.home), p.nth});
        };
        for (const Plan& plan : plans) {
          if (plan.empty) continue;
          const int part = para.partOf(std::min(plan.slot, slots - 1));
          for (size_t i = plan.t0; i < plan.e; i++)
            for (const Piece& p : tokens[i].pieces) {
              if (p.home < 0) continue;
              const auto home = std::find(para.lines.begin(), para.lines.end(), p.home) - para.lines.begin();
              if (para.partOf(static_cast<int>(home)) == part) continue;
              // On its page it may go to another of its linked blocks.
              if (home < slots && para.linkedAfter(std::min(part, para.partOf(static_cast<int>(home))), std::max(part, para.partOf(static_cast<int>(home)))) &&
                  reading.page(para.lines[std::min(plan.slot, slots - 1)]) == reading.page(p.home))
                continue;
              const Flow::Call call = callOf(p);
              carried = carried || call == Flow::Call::Known;
              strayed = strayed || call == Flow::Call::Unclear;
            }
        }
        for (size_t p = 1; p < para.parts.size(); p++) {
          const int k = para.parts[p].from;
          if (k < k0 || plans.empty() || k > plans.back().slot) continue;  // it is as it was
          if (std::any_of(pieces.begin(), pieces.end(), [&](const Piece& piece) {
                return piece.home == para.lines[k] && callOf(piece) == Flow::Call::Known;
              }))
            held.push_back(k);
        }
      }
      auto takeBack = [&] {
        std::vector<Place*> places;
        for (Out& line : out) places.push_back(&line.place);
        for (int k : held) {
          if (k >= static_cast<int>(out.size())) break;
          const Place before = out[static_cast<size_t>(k) - 1].place;
          const int li = lineAt(*modelOf(doc, before.page), before.origin);
          if (li >= 0) refill(doc, before.page, li, places);
        }
      };
      if (carried) {
        std::vector<std::vector<Piece>> rows;
        std::vector<int> ends;
        for (const Plan& plan : plans) {
          if (plan.empty) continue;
          const int li = plan.slot < slots ? para.lines[plan.slot] : -1;
          std::vector<Piece> row = rowOf(tokens, plan.t0, plan.e, natural, plan.slot, li);
          // Each letter is written by the run it was in, and what was typed by
          // the one it joins.
          for (size_t i = 0; i < row.size(); i++) {
            for (size_t j = i; j-- > 0 && row[i].run < 0;) row[i].run = row[j].run;
            for (size_t j = i + 1; j < row.size() && row[i].run < 0; j++) row[i].run = row[j].run;
          }
          for (size_t i = 0, end = 0; i < row.size(); i = end) {
            float lift = 0;
            for (end = i; end < row.size() && row[end].run == row[i].run && row[end].between == row[i].between; end++)
              if (!row[end].fresh && row[end].kind == LineAtom::G) lift = row[end].lift;
            for (size_t j = i; j < end; j++)
              if (row[j].fresh) adopt(row[j], row[j].run, lift);
          }
          space(row, plan, li >= 0 && m.lines[li].flushRight);
          rows.push_back(std::move(row));
          ends.push_back(plan.ends);
        }
        const std::vector<std::vector<Piece>> set = rows;
        const std::vector<std::pair<float, float>> columns = columnsOf(doc, reading);
        const int upTo = rest ? plans.back().slot : slots - 1;
        const std::vector<Place> places = layAnew(doc, reading, k0, upTo, std::move(rows), ends, &strayed, &onLooks);
        size_t n = 0;
        auto stays = [&](int k, int by) {
          out.push_back({places[n++], para.at[k] + by, para.len[k], widthAt(k), endsOf(para, static_cast<size_t>(k))});
        };
        for (int k = 0; k < k0; k++) stays(k, 0);
        for (const Plan& plan : plans) {
          if (plan.empty) continue;
          Place place = places[n++];
          place.origin = raised(set[n - 1 - static_cast<size_t>(k0)], place.origin);
          out.push_back({place, plan.at, plan.len, widthAt(plan.slot), plan.ends});
        }
        for (int k = upTo + 1; k < slots; k++) stays(k, static_cast<int>(want.size()) - static_cast<int>(now.size()));
        flowed = true;
        if (para.wraps && para.mark.id == 0) keep(doc, {ownNow(columns)});
        takeBack();
        return;
      }

      Changes changes;
      Layout layout(m.runs.size());
      Anew anew(reading);
      for (int k = 0; k < k0; k++) anew.line(para.lines[k]);
      // New lines under the paragraph's last are written after that line's
      // last run, as it would write them.
      const Line& tailLine = m.lines[para.lines.back()];
      const int tailRun = tailLine.runs.back();
      struct Fresh {
        std::vector<Piece> row;
        int at, len, ends;
      };
      std::vector<Fresh> fresh;
      struct Set {
        int line = 0, row = -1;  // set anew: which row that is; -1: it stays as it was
        size_t out = 0;
      };
      std::vector<Set> sets;
      Flow::Signs signs;
      int used = k0 - 1;  // the last of its lines that still holds text
      for (const Plan& plan : plans) {
        if (plan.slot >= slots) {
          if (plan.empty) continue;
          Fresh one{rowOf(tokens, plan.t0, plan.e, natural, plan.slot, -1), plan.at, plan.len, plan.ends};
          // Its baseline is the new line's own.
          for (Piece& p : one.row) adopt(p, tailRun, 0);
          space(one.row, plan, false);
          signs.rows.push_back(namesOf(reading, one.row));
          fresh.push_back(std::move(one));
          continue;
        }
        const int li = para.lines[plan.slot];
        const Line& line = m.lines[li];
        if (plan.empty) {
          setLine(m, li, {}, layout, changes);
          continue;
        }
        used = plan.slot;
        std::vector<Piece> row = rowOf(tokens, plan.t0, plan.e, natural, plan.slot, li);
        const fz_point starts = raised(row, line.origin);
        // Untouched: the line's own atoms, each where it was.
        bool same = row.size() == line.atoms.size();
        for (size_t i = 0; same && i < row.size(); i++)
          same = !row[i].fresh && row[i].home == li && row[i].run == line.atoms[i].run &&
                 row[i].atom == line.atoms[i].atom;
        if (!same) {
          // A piece from elsewhere is set in the run of the piece before it.
          auto native = [&](const Piece& p) { return !p.fresh && p.home == li && p.atom >= 0; };
          int hostOf = -1;
          for (const Piece& p : row)
            if (native(p)) {
              hostOf = p.run;
              break;
            }
          if (hostOf < 0) hostOf = line.runs.front();
          for (Piece& p : row) {
            if (native(p)) {
              hostOf = p.run;
              continue;
            }
            adopt(p, hostOf, liftOf(m.runs[hostOf], line));
          }
          space(row, plan, line.flushRight);
          anew.row(row, placeOf(li, line.origin), line.dir, line.up);
          sets.push_back({li, static_cast<int>(anew.rows.size()) - 1, out.size()});
          signs.lines[{reading.page(li), reading.number(li)}] = namesOf(reading, row);
          setLine(m, li, row, layout, changes);
        } else {
          anew.line(li);
          sets.push_back({li, -1, out.size()});
        }
        out.push_back({placeOf(li, starts), plan.at, plan.len, widthAt(plan.slot), plan.ends});
      }
      if (rest) {
        used = slots - 1;
        for (int k = plans.back().slot + 1; k < slots; k++) anew.line(para.lines[k]);
      }
      grew = static_cast<int>(fresh.size());

      // What stands after the paragraph follows: from page to page where the
      // text runs on, else on this page alone.
      const std::vector<std::pair<float, float>> columns = columnsOf(doc, reading);
      std::unique_ptr<Flow> flow;
      // A linked block that is empty now is gone, and the text around it stays.
      const bool emptied = used >= 0 && para.linkedAfter(para.partOf(used));
      if ((grew > 0 || used + 1 < slots) && used >= 0 && !emptied && !besideOwn(reading, used)) {
        const int li = para.lines[used];
        const size_t part = static_cast<size_t>(para.partOf(used));
        const int lastThere = part + 1 < para.parts.size() ? para.parts[part + 1].from - 1 : slots - 1;
        flow = std::make_unique<Flow>(doc, reading.page(li), reading.number(li));
        if (flow->runs()) {
          std::set<std::pair<int, int>> without;
          for (int k = used + 1; k < slots; k++)
            without.insert({reading.page(para.lines[k]), reading.number(para.lines[k])});
          try {
            flow->settle(m.lines[li].origin.y, std::vector<float>(fresh.size(), para.leading),
                         reading.number(para.lines[lastThere]), without, reading, std::move(signs));
            strayed = strayed || flow->strayed();
            onLooks = flow->onLooks();
          } catch (const Error& e) {
            if (e.code != "no-room") throw;
            flow.reset();
            stuck = e;
          }
        } else {
          flow.reset();
        }
      }
      const float shift = para.left - startOf(tailLine);
      for (size_t i = 0; i < fresh.size(); i++) {
        const Fresh& one = fresh[i];
        const bool on = flow && flow->rows()[i].on > 0;  // in another column
        const float down = flow && !on ? flow->rows()[i].y - tailLine.origin.y : para.leading * static_cast<float>(i + 1);
        fz_point origin = fz_make_point(tailLine.origin.x + tailLine.dir.x * shift - tailLine.up.x * down,
                                        tailLine.origin.y + tailLine.dir.y * shift - tailLine.up.y * down);
        const Sheet& sheet = m.sheets[static_cast<size_t>(tailLine.sheet)];
        if (on) {
          const Flow::Row& row = flow->rows()[i];
          const float x = origin.x - sheet.dx;
          float w = 0;
          for (const Piece& p : one.row) w += p.w + p.extra;
          if (x + row.dx + w > modelOf(doc, row.page)->bounds.x1 + 0.5f) throw Error("no-room", kTooFarOut);
          Loose loose = looseRow(m, one.row, origin, m.runs[tailRun].mark);
          flow->writeRow(i, std::move(loose), x, changes, names);
          origin = fz_make_point(x + row.dx, row.y);
          anew.row(one.row, Place{row.page, origin}, tailLine.dir, tailLine.up);
          out.push_back({Place{row.page, raised(one.row, origin)}, one.at, one.len, widthAt(slots), one.ends});
          continue;
        }
        if (!fz_is_point_inside_rect(origin, sheet.bounds))
          throw Error("no-room", "There is no room left on the page for another line.");
        // The same move in the run's text space.
        const Run& run = m.runs[tailRun];
        fz_matrix full = fz_concat(fz_concat(run.tm, run.ctm), sheet.ctm);
        full.e = full.f = 0;
        const fz_point move = fz_transform_vector(fz_make_point(origin.x - run.origin.x, origin.y - run.origin.y),
                                                  fz_invert_matrix(full));
        anew.row(one.row, placeOf(para.lines.back(), origin), tailLine.dir, tailLine.up);
        ShowMod::Tail tail;
        tail.tm = fz_pre_translate(run.tm, move.x, move.y);
        std::vector<const Piece*> all;
        for (const Piece& p : one.row) all.push_back(&p);
        segmentsOf(run, m, all, tail.segments);
        showOf(m, tailRun, changes).tails.push_back(std::move(tail));
        out.push_back({placeOf(para.lines.back(), raised(one.row, origin)), one.at, one.len, widthAt(slots), one.ends});
      }
      if (flow) {
        flow->write(changes, names);
      } else {
        const int gone = std::max(0, slots - std::max(used + 1, para.lastPart()));
        if (emptied) vacated = true;
        if (grew != gone && !emptied) {
          const float left = para.parts.back().left - columns.back().first;
          shiftBelow(m, para, static_cast<float>(grew - gone) * para.leading, {left, left + columns.back().second}, changes, para.linkedAfter(0));
        }
      }
      // What stands before its last block may have made room for that one.
      auto pushed = [&](int li, Place* place) {
        const fz_point was = placeOf(li, m.lines[static_cast<size_t>(li)].origin).origin;
        Place now{reading.page(li), was};
        if (!flow || !flow->placeOf(reading.page(li), reading.number(li), &now)) {
          const auto mods = changes.find(now.page);
          if (mods == changes.end()) return;
          const auto mod = mods->second.shows.find(m.runs[static_cast<size_t>(m.lines[static_cast<size_t>(li)].runs.front())].op);
          if (mod == mods->second.shows.end() || !mod->second.move) return;
          const fz_point by = fz_transform_vector(mod->second.delta, modelOf(doc, now.page)->pageCtm);
          now.origin = fz_make_point(was.x + by.x, was.y + by.y);
        }
        place->page = now.page;
        place->origin.x += now.origin.x - was.x;
        place->origin.y += now.origin.y - was.y;
      };
      if (para.linkedAfter(0))
        for (const Set& one : sets) {
          pushed(one.line, &out[one.out].place);
          if (one.row < 0) continue;
          Anew::Row& row = anew.rows[static_cast<size_t>(one.row)];
          Place place{row.page, row.origin};
          pushed(one.line, &place);
          row.page = place.page, row.origin = place.origin;
        }
      flowed = flow != nullptr;
      if (!setRules(doc, anew, changes, names)) throw NoWrap{};
      // Also clears the runs of a line nothing is left of.
      setPens(m, layout, changes);
      std::vector<Kept> paragraphs = keptAround(doc, changes, &reading, flow.get());
      carryLinks(doc, changes, &anew, flow.get());
      writeChanges(doc, changes);

      // Lines before the change and after it stand as they did.
      std::vector<Out> all;
      auto stays = [&](int k, int by) {
        const int li = para.lines[k];
        Place place = placeOf(li, m.lines[li].origin);
        if (para.linkedAfter(0)) pushed(li, &place);
        all.push_back({place, para.at[k] + by, para.len[k], widthAt(k), endsOf(para, static_cast<size_t>(k))});
      };
      for (int k = 0; k < k0; k++) stays(k, 0);
      for (const Out& line : out) all.push_back(line);
      if (rest)
        for (int k = plans.back().slot + 1; k < slots; k++) stays(k, static_cast<int>(want.size()) - static_cast<int>(now.size()));
      out = std::move(all);

      // Whatever the page looks like now, it is one paragraph, and those
      // around it are the ones they were.
      if (para.wraps && para.mark.id == 0 && !out.empty()) paragraphs.insert(paragraphs.begin(), ownNow(columns));
      keep(doc, paragraphs);
      takeBack();
    });
  } catch (const NoWrap&) {
    wrapped = false;
  } catch (const Error& e) {
    if (stuck && e.code == "no-room") throw *stuck;
    throw;
  }
  if (!wrapped) {
    if (restyle) throw Error("locked", cannot);
    return inLine();
  }

  // The lines, as their pages now number them.
  json lines = json::array(), pages = json::array(), at = json::array(), length = json::array();
  bool all = !out.empty();
  for (const Out& line : out) {
    const int li = lineAt(*modelOf(doc, line.place.page), line.place.origin);
    all = all && li >= 0;
    lines.push_back(li);
    pages.push_back(line.place.page);
    const int from = units16(want, static_cast<size_t>(line.at));
    at.push_back(from);
    length.push_back(units16(want, static_cast<size_t>(line.at + line.len)) - from);
  }
  if (all)
    result["para"] = {{"lines", lines}, {"pages", pages}, {"text", utf8(want)}, {"at", at}, {"len", length}, {"wraps", para.wraps}};
  {
    std::string note = strayed ? kStrayed : "";
    if (vacated) note += (note.empty() ? "" : " ") + std::string(kRoomForAll);
    if (onLooks >= 0) note += (note.empty() ? "" : " ") + onLooksNote(onLooks);
    if (!joined.empty()) note += (note.empty() ? "" : " ") + joined;
    if (!note.empty()) result["note"] = note;
  }
  if (grew > 0) result["grew"] = grew;
  if (grew > 0 || para.mark.id != 0) {
    // Whether the new lines reach what stands below the paragraph, or a block
    // that the person pulled out of its column stands on what is beside it.
    bool touches = false;
    if (all && para.mark.id != 0) {
      std::vector<std::pair<int, int>> own;
      for (size_t i = 0; i < out.size(); i++) own.push_back({out[i].place.page, lines[i].get<int>()});
      touches = standsOnOthers(doc, own);
    }
    if (all && !flowed && !touches && grew > 0) {
      auto fresh = modelOf(doc, out.back().place.page);
      std::set<int> mine;
      for (size_t i = 0; i < out.size(); i++)
        if (out[i].place.page == fresh->page) mine.insert(lines[i].get<int>());
      for (size_t i = out.size() - static_cast<size_t>(grew); i < out.size(); i++) {
        const fz_rect box = fz_rect_from_quad(fresh->lines[lines[i].get<size_t>()].quad);
        auto reaches = [&](const fz_quad& quad) {
          const fz_rect both = fz_intersect_rect(box, fz_rect_from_quad(quad));
          return !fz_is_empty_rect(both) && (both.y1 - both.y0) > 0.25f * (box.y1 - box.y0);
        };
        for (size_t li = 0; li < fresh->lines.size() && !touches; li++)
          touches = !mine.count(static_cast<int>(li)) && reaches(fresh->lines[li].quad);
        for (const Drawing& d : fresh->drawings) touches = touches || reaches(d.quad);
      }
    }
    if (touches) result["touches"] = true;
  }
  return described(std::move(result));
}

}  // namespace

}  // namespace palimpsest
