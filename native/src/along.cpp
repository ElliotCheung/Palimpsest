// What goes along with letters when their lines are set anew, are cut in two
// or go to another page: the rules drawn with them (an underline, a line
// through words, the bar of a root). A PDF knows of none of this: a rule is a
// shape at a place. Which letters it was drawn for, the page as it was read
// says; where those letters stand now, the change does (Anew). What lies over
// a page and is no part of its drawing goes by the same letters: links.cpp.
#include "para.h"

#include <algorithm>
#include <cstring>

namespace palimpsest {

namespace {

bool wordly(char32_t ch) {
  return (ch >= U'a' && ch <= U'z') || (ch >= U'A' && ch <= U'Z') || (ch >= U'0' && ch <= U'9') || ch == U'\'' || ch == 0x2019 ||
         (ch >= 0xC0 && ch < 0x2000 && ch != 0xD7 && ch != 0xF7);
}

}  // namespace

// ------------------------------------------------------------- letters ----

void Anew::row(const std::vector<Piece>& pieces, const Place& at, fz_point dir, fz_point up) {
  const int index = static_cast<int>(rows.size());
  rows.push_back({at.page, at.origin, dir, up, false});
  auto named = [&](int home, int nth) {
    return home < 0 || nth < 0 ? Name{} : Name{reading.page(home), reading.number(home), nth};
  };
  float x = 0;
  for (const Piece& p : pieces) {
    Letter letter;
    letter.name = named(p.home, p.nth);
    letter.over = named(p.overHome, p.overNth);
    letter.row = index;
    letter.x0 = x;
    x += p.w + p.extra;
    letter.ink = p.kind == LineAtom::G && !p.blank && p.text != U" ";
    letter.kern = p.kind == LineAtom::K;
    letter.x1 = letter.ink ? letter.x0 + p.w : x;
    letter.em = p.em;
    letter.word = letter.ink && !p.text.empty() && wordly(p.text.front()) && wordly(p.text.back());
    letters.push_back(letter);
  }
}

void Anew::line(int li) {
  const PageModel& m = *reading.model;
  const Line& line = m.lines[static_cast<size_t>(li)];
  const Sheet& sheet = reading.sheet(li);
  const int index = static_cast<int>(rows.size());
  rows.push_back({sheet.page, fz_make_point(line.origin.x - sheet.dx, line.origin.y), line.dir, line.up, true});
  float x = 0;
  for (size_t i = 0; i < line.atoms.size(); i++) {
    const LineAtom& atom = line.atoms[i];
    Letter letter;
    letter.name = {sheet.page, reading.number(li), static_cast<int>(i)};
    letter.row = index;
    letter.x0 = x;
    x += atom.w;
    letter.x1 = x;
    letter.ink = atom.kind == LineAtom::G && atom.text != U" ";
    letter.kern = atom.kind == LineAtom::K;
    if (atom.run >= 0) letter.em = m.runs[static_cast<size_t>(atom.run)].em;
    letter.word = letter.ink && !atom.text.empty() && wordly(atom.text.front()) && wordly(atom.text.back());
    letters.push_back(letter);
  }
}

std::vector<Anew::Name> namesOf(const Reading& reading, const std::vector<Piece>& pieces) {
  std::vector<Anew::Name> out;
  for (const Piece& p : pieces)
    if (!p.brk && p.kind == LineAtom::G && p.home >= 0 && p.nth >= 0) out.push_back({reading.page(p.home), reading.number(p.home), p.nth});
  return out;
}

std::pair<int, int> Anew::stretch(const std::vector<Span>& spans, bool grows) const {
  auto in = [&](const Name& name) {
    for (const Span& span : spans)
      if (name.atom >= span.from && name.atom <= span.to && name.page == reading.page(span.line) && name.line == reading.number(span.line))
        return true;
    return false;
  };
  int first = -1, last = -1;
  for (size_t i = 0; i < letters.size(); i++) {
    if (!in(letters[i].name) && !in(letters[i].over)) continue;
    if (first < 0) first = static_cast<int>(i);
    last = static_cast<int>(i);
  }
  if (first < 0 || !grows) return {first, last};
  // Typed onto a word, and over nothing: what stands there says what it is. A
  // word ends with its line, where the space after it is not written.
  auto onto = [&](int at, int step) {
    const int count = static_cast<int>(letters.size());
    while (letters[static_cast<size_t>(at)].word) {
      int next = at + step;
      while (next >= 0 && next < count && letters[static_cast<size_t>(next)].kern) next += step;
      if (next < 0 || next >= count) break;
      const Letter& letter = letters[static_cast<size_t>(next)];
      if (letter.row != letters[static_cast<size_t>(at)].row) break;
      if (!letter.word || letter.name.page >= 0 || letter.over.page >= 0) break;
      at = next;
    }
    return at;
  };
  return {onto(first, -1), onto(last, 1)};
}

// --------------------------------------------------------------- rules ----

namespace {

// Whether what is drawn over or under two stretches of text could be one rule
// that was drawn in parts: the same strokes in the same colour.
bool sameLook(const PathInfo& a, const PathInfo& b) {
  if (!a.shape || !b.shape) return false;
  const Shape &s = *a.shape, &t = *b.shape;
  if (s.paint != t.paint || s.loose != t.loose || std::fabs((a.box.y1 - a.box.y0) - (b.box.y1 - b.box.y0)) > 0.1f) return false;
  const bool strokes = std::strchr("SsBb23", s.paint) != nullptr, fills = std::strchr("Ss", s.paint) == nullptr;
  if (fills && !(*s.fill == *t.fill)) return false;
  return !strokes || (*s.stroke == *t.stroke && std::fabs(s.width - t.width) < 0.01f && s.cap == t.cap && s.dash == t.dash);
}

// Whether one of them goes on where the other ends.
bool carryOn(const PathInfo& a, const PathInfo& b, float em) {
  return std::fabs(a.box.y0 + a.box.y1 - b.box.y0 - b.box.y1) < 0.2f &&
         std::max(a.box.x0, b.box.x0) - std::min(a.box.x1, b.box.x1) < 0.06f * em && sameLook(a, b);
}

// A line right under a rule and no wider than it: what a fraction is over.
bool overOther(const PageModel& m, int li, const fz_rect& box) {
  const Line& own = m.lines[static_cast<size_t>(li)];
  for (size_t i = 0; i < m.lines.size(); i++) {
    const Line& line = m.lines[i];
    if (static_cast<int>(i) == li || line.sheet != own.sheet || !upright(line) || blank(line)) continue;
    if (line.para >= 0 && line.para == own.para && m.paras[static_cast<size_t>(line.para)].wraps) continue;
    const float down = line.origin.y - box.y1;
    if (down > 0.3f * line.em && down < 1.02f * line.em && line.origin.x > box.x0 - 0.15f * line.em &&
        line.origin.x + line.x1 < box.x1 + 0.15f * line.em)
      return true;
  }
  return false;
}

// The atoms of a line that stand over or under a rule: those whose middle
// does. A kern is no end of them: one that pulls a space together reaches
// into the letter behind it.
struct Under {
  int from = -1, to = -1;
  float start = 0, end = 0;  // along the line
  int on = 0, off = 0;       // letters on the baseline, and those raised, lowered or small
  bool root = false;         // the sign of a root ends where it starts
};
Under underOf(const PageModel& m, const Line& line, float x0, float x1) {
  Under out;
  float x = 0;
  for (size_t i = 0; i < line.atoms.size(); i++) {
    const LineAtom& atom = line.atoms[i];
    const float mid = x + atom.w / 2;
    const bool letter = atom.kind == LineAtom::G && atom.atom >= 0 && atom.text != U" ";
    if (mid >= x0 && mid <= x1 && atom.kind != LineAtom::K) {
      if (out.from < 0) out.from = static_cast<int>(i), out.start = x;
      out.to = static_cast<int>(i);
      out.end = x + atom.w;
      if (letter) {
        const Run& run = m.runs[static_cast<size_t>(atom.run)];
        (std::fabs(liftOf(run, line)) < 0.06f * line.em && run.em > 0.75f * line.em ? out.on : out.off)++;
      }
    }
    x += atom.w;
    if (letter && std::fabs(x - x0) < 0.2f * line.em && (atom.text == U"\u221A" || atom.text.find(char32_t(0xFFFD)) != std::u32string::npos))
      out.root = true;
  }
  return out;
}

}  // namespace

void tieRules(PageModel& m) {
  std::vector<std::pair<float, int>> lines;  // by their baselines; upright text only
  float most = 0;
  for (size_t i = 0; i < m.lines.size(); i++) {
    const Line& line = m.lines[i];
    if (std::fabs(line.dir.y) > 0.02f || line.dir.x <= 0 || blank(line)) continue;
    lines.push_back({line.origin.y, static_cast<int>(i)});
    most = std::max(most, line.em);
  }
  std::sort(lines.begin(), lines.end());
  std::map<int, std::vector<size_t>> tied;
  for (size_t pi = 0; pi < m.paths.size(); pi++) {
    PathInfo& path = m.paths[pi];
    const fz_rect& box = path.box;
    path.line = -1;
    if (box.y1 - box.y0 > std::max(1.2f, 0.12f * most)) continue;
    const float mid = (box.y0 + box.y1) / 2;
    float best = 1e9f;
    for (auto at = std::lower_bound(lines.begin(), lines.end(), std::pair<float, int>{mid - 0.35f * most, -1});
         at != lines.end() && at->first <= mid + 1.3f * most; ++at) {
      const Line& line = m.lines[static_cast<size_t>(at->second)];
      const float over = line.origin.y - mid, x0 = box.x0 - line.origin.x, x1 = box.x1 - line.origin.x;
      if (box.y1 - box.y0 > std::max(1.2f, 0.12f * line.em) || x1 - x0 < 0.02f * line.em) continue;
      if (over < -0.35f * line.em || over > 1.3f * line.em || x0 < -0.15f * line.em || x1 > line.x1 + 0.15f * line.em) continue;
      const Under under = underOf(m, line, x0, x1);
      if (under.from < 0) continue;
      // Over letters, and not the bar of a root: it is as wide as they are.
      // The rule over the notes at a page's foot is not.
      if (over > 0.45f * line.em && !under.root &&
          (over > 1.1f * line.em || std::fabs(under.start - x0) > 0.15f * line.em || std::fabs(under.end - x1) > 0.15f * line.em))
        continue;
      // What is drawn right over one line may be under the one before it.
      const bool ink = under.on + under.off > 0;
      const float rank = over > 0.45f * line.em ? (under.root ? 0.5f : 3.0f) : over > 0.02f * line.em ? (ink ? 0.0f : 2.0f) : 1.0f;
      if (rank + 0.1f * std::fabs(over) / line.em >= best) continue;
      best = rank + 0.1f * std::fabs(over) / line.em;
      path.line = at->second;
    }
    if (path.line >= 0) tied[path.line].push_back(pi);
  }
  // A short piece is a rule only where it carries another one on.
  for (const auto& entry : tied) {
    const float em = m.lines[static_cast<size_t>(entry.first)].em;
    auto wide = [&](const PathInfo& path) { return path.box.x1 - path.box.x0 >= 0.25f * em; };
    std::set<size_t> good;
    for (size_t pi : entry.second)
      if (wide(m.paths[pi])) good.insert(pi);
    for (bool more = true; more;) {
      more = false;
      for (size_t pi : entry.second)
        for (size_t other : entry.second) {
          if (good.count(pi) || !good.count(other) || !carryOn(m.paths[pi], m.paths[other], em)) continue;
          good.insert(pi);
          more = true;
        }
    }
    for (size_t pi : entry.second)
      if (!good.count(pi)) m.paths[pi].line = -1;
  }
}

std::vector<Rule> rulesOf(const PageModel& m, int li) {
  std::vector<Rule> out;
  const Line& line = m.lines[static_cast<size_t>(li)];
  const float em = line.em;
  std::vector<char> bare;  // it stands with nothing but white
  for (size_t pi = 0; pi < m.paths.size(); pi++) {
    const PathInfo& path = m.paths[pi];
    if (path.line != li) continue;
    Rule rule;
    rule.path = static_cast<int>(pi);
    rule.line = li;
    rule.over = line.origin.y - (path.box.y0 + path.box.y1) / 2;
    rule.x0 = path.box.x0 - line.origin.x;
    rule.x1 = path.box.x1 - line.origin.x;
    const Under under = underOf(m, line, rule.x0, rule.x1);
    if (under.from < 0) continue;
    rule.from = under.from;
    rule.to = under.to;
    rule.start = under.start;
    rule.end = under.end;
    const bool below = rule.over < 0.02f * em;  // else it goes through the words
    rule.plain = path.shape && rule.over < 0.45f * em && (below ? under.on >= under.off : under.on > 0 && under.off == 0) &&
                 !overOther(m, li, path.box);
    out.push_back(rule);
    bare.push_back(under.on + under.off == 0);
  }
  // Some programs draw a rule word by word, and by itself under the white
  // between two: that one is of the rule it carries on.
  for (bool more = true; more;) {
    more = false;
    for (size_t i = 0; i < out.size(); i++)
      for (size_t k = 0; k < out.size() && bare[i] && !out[i].plain; k++)
        if (out[k].plain && carryOn(m.paths[static_cast<size_t>(out[i].path)], m.paths[static_cast<size_t>(out[k].path)], em))
          out[i].plain = more = true;
  }
  std::stable_sort(out.begin(), out.end(), [](const Rule& a, const Rule& b) { return a.x0 < b.x0; });
  return out;
}
bool carries(const PathInfo& path) { return path.shape && path.shape->loose; }

namespace {

// Draws a rule of a page once more, on another or on its own: `seen` says
// where, on the pages as they are seen.
void drawAgain(Doc& doc, int from, const PathInfo& path, int to, const fz_matrix& seen, Changes& changes, Names& names) {
  const fz_matrix place = fz_concat(fz_concat(modelOf(doc, from)->pageCtm, seen), fz_invert_matrix(modelOf(doc, to)->pageCtm));
  changes[to].append += drawnAgain(*path.shape, place, *names.paint(to, from, path.shape->fill), *names.paint(to, from, path.shape->stroke));
}

}  // namespace

void copyRule(Doc& doc, int from, const PathInfo& path, int to, float dx, float dy, Changes& changes, Names& names) {
  drawAgain(doc, from, path, to, fz_translate(dx, dy), changes, names);
}

void carryRule(Doc& doc, int from, const PathInfo& path, int to, float dx, float dy, Changes& changes, Names& names) {
  changes[from].paths[path.op].remove = true;
  copyRule(doc, from, path, to, dx, dy, changes, names);
}

void dropRules(const PageModel& m, int li, Changes& changes) {
  for (const Rule& rule : rulesOf(m, li)) {
    const PathInfo& path = m.paths[static_cast<size_t>(rule.path)];
    changes[m.sheets[static_cast<size_t>(path.sheet)].page].paths[path.op].remove = true;
  }
}

bool setRules(Doc& doc, const Anew& anew, Changes& changes, Names& names) {
  const Reading& reading = anew.reading;
  const PageModel& m = *reading.model;
  const std::vector<int>& lines = reading.get().lines;
  std::set<std::pair<int, int>> whole;  // lines that stay as they are, by page and number
  for (const Anew::Letter& letter : anew.letters)
    if (anew.rows[static_cast<size_t>(letter.row)].whole) whole.insert({letter.name.page, letter.name.line});
  auto stays = [&](int li) { return whole.count({reading.page(li), reading.number(li)}) > 0; };

  // Rules that carry each other on, along a line and from one to the next,
  // are one.
  std::vector<std::vector<Rule>> stretches;
  for (size_t k = 0; k < lines.size(); k++) {
    const Line& line = m.lines[static_cast<size_t>(lines[k])];
    for (const Rule& rule : rulesOf(m, lines[k])) {
      const PathInfo& path = m.paths[static_cast<size_t>(rule.path)];
      const int page = reading.page(lines[k]);
      if (!rule.plain) {
        // The bar of a root or of a fraction goes with the first of its letters.
        if (stays(lines[k])) continue;
        const std::pair<int, int> at = anew.stretch({{lines[k], rule.from, rule.to}}, false);
        PathMod& mod = changes[page].paths[path.op];
        if (at.first < 0) {
          mod.remove = true;
          continue;
        }
        const Anew::Letter& letter = anew.letters[static_cast<size_t>(at.first)];
        const Anew::Row& row = anew.rows[static_cast<size_t>(letter.row)];
        // One that was typed over it stands where the first of those did.
        const Anew::Name& stood = letter.name.page >= 0 ? letter.name : letter.over;
        float was = 0;
        for (int i = 0; i < stood.atom; i++) was += line.atoms[static_cast<size_t>(i)].w;
        const float dx = row.origin.x + letter.x0 - (line.origin.x - reading.sheet(lines[k]).dx + was);
        const float dy = row.origin.y - line.origin.y;
        if (row.page == page) {
          mod.delta = inPage(m, line.sheet, dx, dy);
          if (std::fabs(dx) < 0.02f && std::fabs(dy) < 0.02f) changes[page].paths.erase(path.op);
          continue;
        }
        if (!carries(path)) return false;
        carryRule(doc, page, path, row.page, dx, dy, changes, names);
        continue;
      }
      auto carriesOn = [&](const Rule& last) {
        if (std::fabs(last.over - rule.over) > 0.3f || !sameLook(m.paths[static_cast<size_t>(last.path)], path)) return false;
        if (last.line == lines[k]) return rule.from <= last.to + 1 && rule.x0 - last.x1 < 0.1f * line.em;
        if (k == 0 || last.line != lines[k - 1]) return false;
        const Line& before = m.lines[static_cast<size_t>(last.line)];
        return last.x1 > before.x1 - 0.2f * before.em && rule.x0 < 0.2f * line.em;
      };
      auto found = std::find_if(stretches.rbegin(), stretches.rend(), [&](const std::vector<Rule>& one) { return carriesOn(one.back()); });
      if (found == stretches.rend())
        stretches.push_back({rule});
      else
        found->push_back(rule);
    }
  }

  for (const std::vector<Rule>& stretch : stretches) {
    std::vector<const Rule*> free;  // of lines that are set anew
    std::vector<Anew::Span> spans;
    for (const Rule& rule : stretch) {
      spans.push_back({rule.line, rule.from, rule.to});
      if (!stays(rule.line)) free.push_back(&rule);
    }
    if (free.empty()) continue;
    // The part of it in each line there is now.
    struct Part {
      int first, last;
      const Rule* rule = nullptr;
    };
    std::vector<Part> parts;
    auto nameOf = [&](const Rule& rule, int atom) { return Anew::Name{reading.page(rule.line), reading.number(rule.line), atom}; };
    const Anew::Name begins = nameOf(stretch.front(), stretch.front().from), ends = nameOf(stretch.back(), stretch.back().to);
    const std::pair<int, int> span = anew.stretch(spans, true);
    for (int i = span.first; i >= 0 && i <= span.second;) {
      const int row = anew.letters[static_cast<size_t>(i)].row;
      Part part{i, i};
      while (i <= span.second && anew.letters[static_cast<size_t>(i)].row == row) part.last = i++;
      if (anew.rows[static_cast<size_t>(row)].whole) continue;
      // Not under the white a line ends or starts with, nor under white at
      // either end that was typed, or that a word stood behind.
      auto idle = [&](int at, int step) {
        const Anew::Letter& letter = anew.letters[static_cast<size_t>(at)];
        if (letter.ink) return false;
        if (!(letter.name == (step > 0 ? ends : begins))) return true;
        for (int k = at + step; k >= 0 && k < static_cast<int>(anew.letters.size()) && anew.letters[static_cast<size_t>(k)].row == row; k += step)
          if (anew.letters[static_cast<size_t>(k)].ink) return false;
        return true;
      };
      while (part.first <= part.last && idle(part.first, -1)) part.first++;
      while (part.first <= part.last && idle(part.last, 1)) part.last--;
      if (part.first <= part.last) parts.push_back(part);
    }
    // Each is drawn by the rule that was drawn for some of its letters, or by
    // another of them that is on its page, or anew.
    auto pageOf = [&](const Part& part) {
      return anew.rows[static_cast<size_t>(anew.letters[static_cast<size_t>(part.first)].row)].page;
    };
    std::set<const Rule*> used;
    for (const bool own : {true, false})
      for (Part& part : parts)
        for (const Rule* rule : free) {
          if (part.rule || used.count(rule) || reading.page(rule->line) != pageOf(part)) continue;
          bool of = !own;
          for (int i = part.first; i <= part.last && !of; i++) {
            const Anew::Name& name = anew.letters[static_cast<size_t>(i)].name;
            of = name.line == reading.number(rule->line) && name.page == reading.page(rule->line) && name.atom >= rule->from &&
                 name.atom <= rule->to;
          }
          if (of) part.rule = rule, used.insert(rule);
        }
    for (const Part& part : parts) {
      const Anew::Letter &a = anew.letters[static_cast<size_t>(part.first)], &z = anew.letters[static_cast<size_t>(part.last)];
      const Anew::Row& row = anew.rows[static_cast<size_t>(a.row)];
      const Rule& like = part.rule ? *part.rule : *free.front();
      const PathInfo& path = m.paths[static_cast<size_t>(like.path)];
      const Line& line = m.lines[static_cast<size_t>(like.line)];
      const Sheet& sheet = reading.sheet(like.line);
      // It reaches past the letters as far as it did.
      float before = 0, after = 0, grown = 1;
      for (const Rule& rule : stretch) {
        if ((a.name.page >= 0 ? a.name : a.over) == nameOf(rule, rule.from)) before = rule.start - rule.x0;
        if ((z.name.page >= 0 ? z.name : z.over) == nameOf(rule, rule.to)) after = rule.x1 - rule.end;
      }
      for (int i = part.first; i <= part.last; i++) {
        const Anew::Letter& letter = anew.letters[static_cast<size_t>(i)];
        if (!letter.ink || letter.name.page < 0) continue;
        for (int li : lines)
          if (reading.page(li) == letter.name.page && reading.number(li) == letter.name.line) {
            const LineAtom& atom = m.lines[static_cast<size_t>(li)].atoms[static_cast<size_t>(letter.name.atom)];
            const float was = m.runs[static_cast<size_t>(atom.run)].em;
            if (was > 0 && letter.em > 0) grown = letter.em / was;
          }
        break;
      }
      const float x0 = row.origin.x + a.x0 - before, x1 = row.origin.x + z.x1 + after;
      const float y = row.origin.y - like.over * (std::fabs(grown - 1) > 0.01f ? grown : 1);
      const float from = path.box.x0 - sheet.dx, to = path.box.x1 - sheet.dx, mid = (path.box.y0 + path.box.y1) / 2;
      if (x1 - x0 < 0.02f * line.em) continue;
      const float wider = (x1 - x0) / (to - from);
      const fz_matrix seen = fz_make_matrix(wider, 0, 0, 1, x0 - wider * from, y - mid);
      if (!part.rule) {
        if (!carries(path)) return false;
        drawAgain(doc, sheet.page, path, row.page, seen, changes, names);
        continue;
      }
      if (std::fabs(x0 - from) < 0.02f && std::fabs(x1 - to) < 0.02f && std::fabs(y - mid) < 0.02f) continue;
      const fz_matrix ctm = modelOf(doc, sheet.page)->pageCtm;
      PathMod& mod = changes[sheet.page].paths[path.op];
      mod.fitted = true;
      mod.place = fz_concat(fz_concat(ctm, seen), fz_invert_matrix(ctm));
    }
    for (const Rule* rule : free)
      if (!used.count(rule)) changes[reading.page(rule->line)].paths[m.paths[static_cast<size_t>(rule->path)].op].remove = true;
  }
  return true;
}

}  // namespace palimpsest
