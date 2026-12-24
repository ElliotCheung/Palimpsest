// Giving a paragraph another shape: another width or height, two where there
// was one, one where there were two. The lines this reaches are written anew,
// every word in the look it had; the others stay as they are, and what stands
// after the paragraph follows as it does when typing (flow.cpp).
//
// A PDF knows no paragraphs, and by the look of its lines alone the next
// reading might see others than the person made. So the lines of a paragraph
// that was shaped, split or joined say which one they are of (Mark).
#include "para.h"

#include <algorithm>
#include <optional>

namespace palimpsest {

namespace {

// A row that takes the place of lines that go.
struct Row {
  std::vector<Piece> pieces;
  float x = 0;          // where it starts, as if it stood in the first of the columns
  float pitch = 0;      // how far under the row before it
  bool second = false;  // of the second paragraph, where one becomes two
  int ends = 0;         // how it reads on in the next one (see Mark)
  // How far under each other tall signs want it and the row after it.
  float over = 0, under = 0;
};

[[noreturn]] void refuse(const char* why) { throw Error("locked", why); }

int slotOf(const Reading& reading, int page, int line) {
  const Para& para = reading.get();
  for (size_t k = 0; k < para.lines.size(); k++)
    if (reading.page(para.lines[k]) == page && reading.number(para.lines[k]) == line) return static_cast<int>(k);
  throw Error("no-item", "There is no such line.");
}

// The paragraph that a request is about, when it may be set anew as a whole.
Reading asked(Doc& doc, const json& request, int* page, int* line) {
  *page = pageOf(doc, request);
  if (request.contains("revision") && request["revision"].is_number_integer() &&
      request["revision"].get<int>() != doc.pageRev(*page))
    throw Error("stale", "The page changed since it was read. Read it again.");
  *line = request.value("line", -1);
  const auto own = modelOf(doc, *page);
  if (*line < 0 || *line >= static_cast<int>(own->lines.size())) throw Error("no-item", "There is no such line.");
  return readingOf(doc, *page, *line);
}

// Why the lines of a paragraph cannot be set anew; null when they can.
const char* fixed(const PageModel& m, const Para& para) {
  if (!para.wraps) return "These lines stand each by themselves, as in a table, so they are no block to set again.";
  for (int li : para.lines) {
    const Line& line = m.lines[static_cast<size_t>(li)];
    if (!line.editable) return "This text cannot be edited, so it cannot be set again.";
    if (!upright(line)) return "Only text that stands upright on the page can be set again.";
    if (line.text.empty()) return "This text cannot be read, so it cannot be set again.";
    for (int ri : line.runs)
      if (m.runs[static_cast<size_t>(ri)].render != 0)
        return "This text is drawn as an outline, so it cannot be set again.";
  }
  // A picture among the words, such as a sign set as one, would stay behind.
  for (const Drawing& d : m.drawings) {
    const fz_rect box = fz_rect_from_quad(d.quad);
    const fz_point mid = fz_make_point((box.x0 + box.x1) / 2, (box.y0 + box.y1) / 2);
    for (size_t k = 0; k < para.lines.size(); k++) {
      const Line& line = m.lines[static_cast<size_t>(para.lines[k])];
      if (d.sheet != line.sheet) continue;
      const fz_rect own = fz_rect_from_quad(line.quad);
      if (mid.x > own.x0 && mid.x < own.x1 && mid.y > own.y0 && mid.y < own.y1 && box.y1 - box.y0 < 3.0f * line.em)
        return "A picture stands among these words, so they cannot be set again.";
    }
  }
  return nullptr;
}

// A line by itself does not say how wide its block is, nor where the lines
// under it would start: its block is what is seen of it.
bool alone(const Para& para) { return para.lines.size() < 2 && para.mark.id == 0; }

Para::Part partOf(const PageModel& m, const Para& para, int part) {
  Para::Part out = para.parts[static_cast<size_t>(part)];
  if (alone(para)) {
    const Line& line = m.lines[static_cast<size_t>(para.lines.front())];
    out.left = startOf(line);
    out.right = out.left + line.x1;
  }
  return out;
}

// The block of one part of a paragraph, as it is shown with handles.
fz_rect boxOf(const PageModel& m, const Para& para, int part) {
  const Para::Part p = partOf(m, para, part);
  const size_t from = static_cast<size_t>(p.from);
  const size_t to = static_cast<size_t>(part) + 1 < para.parts.size() ? static_cast<size_t>(para.parts[static_cast<size_t>(part) + 1].from)
                                                                      : para.lines.size();
  fz_rect out = fz_make_rect(p.left, 1e9f, p.right, -1e9f);
  for (size_t k = from; k < to; k++) {
    const Line& line = m.lines[static_cast<size_t>(para.lines[k])];
    const fz_rect box = fz_rect_from_quad(line.quad);
    out.x0 = std::min(out.x0, startOf(line));
    out.y0 = std::min(out.y0, box.y0);
    out.y1 = std::max(out.y1, box.y1);
  }
  return out;
}

float indentOf(const PageModel& m, const Para& para) {
  return startOf(m.lines[static_cast<size_t>(para.lines.front())]) - para.parts.front().left;
}

float naturalOf(const PageModel& m, const Para& para, const Pieces& read) {
  if (read.natural > 0) return read.natural;
  const Run& run = m.runs[static_cast<size_t>(m.lines[static_cast<size_t>(para.lines.front())].runs.front())];
  uint32_t code = 0;
  int nbytes = 0;
  if (run.font && run.font->encode(U' ', &code, &nbytes)) {
    const float w = (run.font->width(code) * 0.001f * run.size + run.charSpace) * run.scale * run.sx;
    if (w > 0) return w;
  }
  return 0.28f * run.em;
}

// How far apart the tall signs of its lines (a fraction, a root) keep them,
// beyond the paragraph's own leading: for each piece, over its row and under.
struct Tall {
  std::vector<float> over, under;  // by line of the paragraph
  float top = 0, bottom = 0;       // what stands higher or lower than this is tall
};

Tall tallOf(const PageModel& m, const Para& para, const Pieces& read) {
  Tall out;
  out.over.assign(para.lines.size(), 0);
  out.under.assign(para.lines.size(), 0);
  const float em = m.lines[static_cast<size_t>(para.lines.front())].em;
  out.top = 0.82f * em;
  out.bottom = -0.32f * em;
  std::vector<char> high(para.lines.size(), 0), low(para.lines.size(), 0);
  std::map<int, size_t> slots;
  for (size_t k = 0; k < para.lines.size(); k++) slots[para.lines[k]] = k;
  for (const Piece& p : read.all) {
    if (p.brk || p.kind != LineAtom::G || p.blank) continue;
    const size_t k = slots[p.home];
    if (p.lift + 0.72f * p.em > out.top) high[k] = 1;
    if (p.lift - 0.22f * p.em < out.bottom) low[k] = 1;
  }
  for (size_t k = 1; k < para.lines.size(); k++) {
    if (para.partOf(static_cast<int>(k)) != para.partOf(static_cast<int>(k) - 1)) continue;
    const float more = m.lines[static_cast<size_t>(para.lines[k])].origin.y -
                       m.lines[static_cast<size_t>(para.lines[k - 1])].origin.y - para.leading;
    if (more < 0.08f * para.leading) continue;
    if (high[k]) out.over[k] = more;
    if (low[k - 1]) out.under[k - 1] = more;
  }
  return out;
}

// Words in rows, each as full as the measure of its row allows.
template <class Measure>
std::vector<std::pair<size_t, size_t>> broken(const std::vector<Token>& tokens, size_t from, Measure&& measure, bool justified,
                                              float natural) {
  std::vector<std::pair<size_t, size_t>> out;
  for (size_t t = from; t < tokens.size();) {
    const size_t e = fillRow(tokens, t, measure(out.size()), justified, natural);
    out.push_back({t, e});
    t = e + 1;
  }
  return out;
}

// What is done to a paragraph: lines that go, and the rows in their place.
struct Work {
  Doc& doc;
  const Reading& reading;
  const PageModel& m;
  const Para& para;
  Pieces read;
  float natural = 0;
  Tall tall;
  std::map<int, size_t> slots;  // line -> its place in the paragraph

  std::vector<int> gone;                // lines written anew, in reading order
  std::vector<Row> rows;
  float y = 0;                          // the baseline the first row is measured from, in the first line's column
  int first = 0, second = 0;            // the marks of the paragraph, and of a second one
  Mark look, other;                     // the rest of what the marks say
  std::vector<float> widths;            // of its parts, and the columns they stand in (see Mark)
  std::vector<std::pair<float, float>> columns;
  float moved = 0;                      // how far its left edge goes to the right
  int secondFrom = -1;                  // the first of the lines that stay that are of the second
  std::map<int, float> limits;          // how low text may go in a column, by its number from the first line's on
  int leadsTo = -1;                     // the line it goes on with in another column, whatever that looks like
  // Of linked blocks: how many rows each may hold (none said: as many as lines
  // go from it), how far each goes to the right, and where one starts that
  // nothing stands in yet.
  std::vector<size_t> rooms;
  std::vector<float> shifts;
  std::optional<Place> opens;
  std::optional<Error> stuck;           // why the text after it could not move on, which says more than that its page is full
  int onLooks = -1;                     // a page that lines went to by its look alone (Flow::onLooks)
  bool strayed = false;                 // a sign that may call for a note went to another page (see kStrayed)

  // What came of it.
  struct Spot {
    int page = 0;
    float y = 0, dx = 0;
    int on = 0;
  };
  std::vector<Spot> spots;

  Work(Doc& d, const Reading& r) : doc(d), reading(r), m(*r.model), para(r.get()), read(piecesOf(m, para)) {
    if (read.charPiece.size() != para.text.size()) refuse("This paragraph cannot be set again.");
    natural = naturalOf(m, para, read);
    tall = tallOf(m, para, read);
    for (size_t k = 0; k < para.lines.size(); k++) slots[para.lines[k]] = k;
    for (const Para::Part& part : para.parts) widths.push_back(part.right - part.left);
    columns = columnsOf(doc, reading);
  }

  // The pieces of a row, each written by the run it comes from. `slot`: it
  // is that line of the paragraph just as it was, spaces and all.
  Row row(const std::vector<Token>& tokens, size_t t, size_t e, float measure, bool full, int slot = -1) const {
    Row out;
    out.pieces = rowOf(tokens, t, e, natural, slot, slot < 0 ? -1 : para.lines[static_cast<size_t>(slot)]);
    if (e < tokens.size()) out.ends = tokens[e].kind == Token::Hyph ? 1 : tokens[e].kind == Token::Zero ? 2 : 0;
    heights(out);
    for (size_t i = 0; i < out.pieces.size(); i++) {
      Piece& p = out.pieces[i];
      if (p.run >= 0 || p.between || !isRoom(p)) continue;
      // Where two lines joined there was no space; the word before writes it.
      int run = -1;
      for (size_t j = i; j-- > 0 && run < 0;) run = out.pieces[j].run;
      for (size_t j = i + 1; j < out.pieces.size() && run < 0; j++) run = out.pieces[j].run;
      p = spacePiece(doc, m, run, read.spaceGlyphs, natural);
    }
    if (slot < 0) spaceRow(out.pieces, measure, natural, true, full);
    return out;
  }

  // What the tall signs in a row ask for.
  void heights(Row& row) const {
    for (const Piece& p : row.pieces) {
      if (p.kind != LineAtom::G || p.blank || p.home < 0) continue;
      const size_t k = slots.at(p.home);
      if (p.lift + 0.72f * p.em > tall.top) row.over = std::max(row.over, tall.over[k]);
      if (p.lift - 0.22f * p.em < tall.bottom) row.under = std::max(row.under, tall.under[k]);
    }
  }

  static float widthOfRow(const Row& row) {
    float w = 0;
    for (const Piece& p : row.pieces) w += p.w + p.extra;
    return w;
  }

  int columnOf(int line) const { return para.partOf(static_cast<int>(slots.at(line))); }

  // Finds a place for every row; `flow` is null when the page's text does not
  // run on, and what stands under the paragraph just makes room.
  std::unique_ptr<Flow> settle() {
    std::unique_ptr<Flow> flow = place();
    // A block that was pulled out of its column stands out of the next one too.
    const float home = reading.sheet(gone.front()).dx;
    if (para.linkedAfter(columnOf(gone.front()))) return flow;  // each linked block has its own place and width
    for (size_t r = 0; r < rows.size(); r++)
      if (spots[r].on > 0 &&
          rows[r].x - home + spots[r].dx + widthOfRow(rows[r]) > modelOf(doc, spots[r].page)->bounds.x1 + 0.5f)
        throw Error("no-room", kTooFarOut);
    return flow;
  }

  std::unique_ptr<Flow> place() {
    spots.clear();
    stuck.reset();
    std::vector<float> pitch;
    for (const Row& row : rows) pitch.push_back(row.pitch);
    const int start = columnOf(gone.front());
    int last = gone.front();  // the last line that goes from the first column
    std::set<std::pair<int, int>> without;
    for (int li : gone) {
      without.insert({reading.page(li), reading.number(li)});
      if (columnOf(li) == start) last = li;
    }
    if (para.linkedAfter(start) || besideOwn(reading, static_cast<int>(slots.at(gone.back())))) return inBlocks(start), nullptr;
    auto flow = std::make_unique<Flow>(doc, reading.page(gone.front()), reading.number(gone.front()));
    for (const auto& limit : limits) flow->limit(limit.first, limit.second);
    if (leadsTo >= 0) flow->lead(reading.page(leadsTo), reading.number(leadsTo));
    strayed = false;
    onLooks = -1;
    if (flow->runs()) {
      try {
        Flow::Signs signs;
        for (const Row& row : rows) signs.rows.push_back(namesOf(reading, row.pieces));
        flow->settle(y, pitch, reading.number(last), without, reading, std::move(signs));
        for (const Flow::Row& row : flow->rows()) spots.push_back({row.page, row.y, row.dx, row.on});
        strayed = flow->strayed();
        onLooks = flow->onLooks();
        return flow;
      } catch (const Error& e) {
        if (e.code != "no-room") throw;
        stuck = e;
      }
    }
    // As many rows in each column as lines went from it, down to where the
    // last of them stood; the last column takes what is left.
    std::vector<std::vector<int>> went;
    for (int li : gone) {
      const size_t on = static_cast<size_t>(columnOf(li) - start);
      if (went.size() <= on) went.resize(on + 1);
      went[on].push_back(li);
    }
    const float left = para.parts[static_cast<size_t>(start)].left - reading.sheet(gone.front()).dx;
    size_t on = 0, in = 0;
    float at = y;
    for (const Row& row : rows) {
      if (on + 1 < went.size() && in >= went[on].size()) {
        on++;
        in = 0;
        at = m.lines[static_cast<size_t>(went[on].front())].origin.y;
      } else {
        at += row.pitch;
      }
      in++;
      if (on + 1 < went.size() && at > m.lines[static_cast<size_t>(went[on].back())].origin.y + 0.3f * para.leading)
        throw stuck ? *stuck : Error("no-room", "There is no room left on the page under this paragraph for another line.");
      const int li = went[on].front();
      const Para::Part& part = para.parts[static_cast<size_t>(columnOf(li))];
      spots.push_back({reading.page(li), at, part.left - reading.sheet(li).dx - left, static_cast<int>(on)});
      // A note stays where it is here, and so does its mark.
      for (const Piece& p : row.pieces) {
        if (p.home < 0 || p.nth < 0 || p.kind != LineAtom::G || columnOf(p.home) == start + static_cast<int>(on)) continue;
        const Flow::Call call = flow->calls({reading.page(p.home), reading.number(p.home), p.nth});
        if (call == Flow::Call::Known)
          throw stuck ? *stuck : Error("no-room", "There is no room left on the page under this paragraph for another line.");
        strayed = strayed || call == Flow::Call::Unclear;
      }
    }
    return nullptr;
  }

  // Text that runs through linked blocks: each but the last holds as many
  // rows as it did, wherever it stands, and the last takes the rest.
  void inBlocks(int start) {
    std::vector<std::vector<int>> went(para.parts.size() - static_cast<size_t>(start));
    for (int li : gone) went[static_cast<size_t>(columnOf(li) - start)].push_back(li);
    if (!opens)
      while (went.back().empty()) went.pop_back();
    const float home = para.parts[static_cast<size_t>(start)].left - reading.sheet(gone.front()).dx;
    size_t on = 0, in = 0;
    float at = y;
    for (const Row& row : rows) {
      const size_t room = rooms.empty() ? went[on].size() : rooms[static_cast<size_t>(start) + on];
      const bool next = on + 1 < went.size() && in >= room;
      if (next) on++, in = 0;
      in++;
      const Para::Part& part = para.parts[static_cast<size_t>(start) + on];
      const bool fresh = went[on].empty();
      const int page = fresh ? opens->page : reading.page(went[on].front());
      const float left = fresh ? opens->origin.x : part.left - reading.sheet(went[on].front()).dx;
      if (next) at = fresh ? opens->origin.y : m.lines[static_cast<size_t>(went[on].front())].origin.y;
      else at += row.pitch;
      spots.push_back({page, at, left - home + (shifts.empty() ? 0 : shifts[static_cast<size_t>(start) + on]), static_cast<int>(on)});
      for (const Piece& p : row.pieces) {
        if (p.home < 0 || p.nth < 0 || p.kind != LineAtom::G || reading.page(p.home) == page) continue;
        const Flow::Call call = Flow(doc, reading.page(p.home), reading.number(p.home)).calls({reading.page(p.home), reading.number(p.home), p.nth});
        if (call == Flow::Call::Known) refuse("The mark of a note would go to a block on another page, away from its note.");
        strayed = strayed || call == Flow::Call::Unclear;
      }
    }
  }

  // `column`: which of the paragraph's columns, for how wide it is there;
  // `base` and `end`: the first and the last of those that this one runs over.
  Mark markFor(int id, const Mark& like, int base, int column, int ends, int end = 1 << 20) const {
    Mark out = like;
    out.id = id;
    out.part = para.numberOf(column, base);
    out.linked = para.linkedAfter(base, end);
    const size_t on = std::min(static_cast<size_t>(std::max(0, column)), widths.size() - 1);
    out.width = widths[on];
    out.in = columns[on].first;
    out.column = columns[on].second;
    out.ends = ends;
    return out;
  }

  // Writes it all, as one step.
  void write(const char* title, std::unique_ptr<Flow> flow) {
    operation(doc, title, [&] {
      Changes changes;
      Names names(doc);
      const int start = columnOf(gone.front());
      int secondOn = 0;  // the column the second paragraph starts in
      for (size_t i = 0; i < rows.size(); i++)
        if (rows[i].second) {
          secondOn = spots[i].on;
          break;
        }
      const int upTo = second != 0 ? start + secondOn : 1 << 20;  // the last column of the first
      for (int li : gone)
        for (int ri : m.lines[static_cast<size_t>(li)].runs) showOf(m, ri, changes).remove = true;

      // The rows, each stretch with the run it was written by; one that
      // comes to another page goes with a run there.
      Anew anew(reading);
      const size_t begin = slots.at(gone.front()), end = slots.at(gone.back()) + 1;
      for (size_t k = 0; k < begin; k++) anew.line(para.lines[k]);
      const float home = reading.sheet(gone.front()).dx;
      for (size_t i = 0; i < rows.size(); i++) {
        const Row& row = rows[i];
        const Spot& spot = spots[i];
        int sheet = -1;
        for (size_t s = 0; s < m.sheets.size(); s++)
          if (m.sheets[s].page == spot.page) sheet = static_cast<int>(s);
        const float x = row.x - home + spot.dx;
        const int column = start + spot.on;
        const Mark mark = row.second ? markFor(second, other, start + secondOn, column, row.ends)
                                     : markFor(first, look, 0, column, row.ends, upTo);
        const fz_point to = fz_make_point(x + (sheet >= 0 ? m.sheets[static_cast<size_t>(sheet)].dx : 0), spot.y);
        anew.row(row.pieces, {spot.page, fz_make_point(x, spot.y)});
        const Loose loose = looseRow(m, row.pieces, to, mark);
        if (atHome(loose, to, spot.page, changes, names)) continue;
        // A column or a page the paragraph did not reach before.
        if (opens && spot.page == opens->page) {
          const auto there = modelOf(doc, spot.page);
          int host = -1;
          for (size_t r = 0; r < there->runs.size(); r++)
            if (there->runs[r].glyphs > 0 && !there->runs[r].locked) host = static_cast<int>(r);
          if (host < 0) refuse("There is no text on that page that this could be written with. Add some there first.");
          writeLoose(*there, host, looseRow(m, row.pieces, to, mark), to, false, changes, names);
          continue;
        }
        if (!flow) refuse("This paragraph cannot be set again.");
        flow->writeRow(i, looseRow(m, row.pieces, fz_make_point(row.x - home, spot.y), mark), row.x - home, changes, names, true);
      }

      for (size_t k = end; k < para.lines.size(); k++) anew.line(para.lines[k]);
      if (!setRules(doc, anew, changes, names)) refuse("A line drawn with this text cannot be taken along to where it goes.");

      // The lines that stay.
      for (size_t k = 0; k < para.lines.size(); k++) {
        const int li = para.lines[k];
        if (std::find(gone.begin(), gone.end(), li) != gone.end()) continue;
        const bool after = secondFrom >= 0 && static_cast<int>(k) >= secondFrom;
        const int page = reading.page(li), number = reading.number(li);
        const int now = flow ? flow->columnOf(page, number) : -1;
        const int part = para.partOf(static_cast<int>(k));
        const bool before = part < start && para.linkedAfter(part, start);  // in a block of its own
        const int column = before ? part : now >= 0 ? start + now : part;
        Mark mark = after ? markFor(second, other, start + secondOn, column, endsOf(para, k))
                                : markFor(first, look, 0, column, endsOf(para, k), upTo);
        if (before) mark.part += std::max(0, now);
        if (flow) {
          Place place;
          if (before && flow->placeOf(page, number, &place)) pushed[li] = place;
          flow->name(page, number, mark);
          continue;
        }
        for (int ri : m.lines[static_cast<size_t>(li)].runs) {
          ShowMod& mod = showOf(m, ri, changes);
          mod.marked = true;
          mod.mark = mark;
        }
      }
      if (flow)
        flow->write(changes, names);
      else if (!opens)
        makeRoom(changes);
      const std::vector<Kept> others = keptAround(doc, changes, &reading, flow.get());
      carryLinks(doc, changes, &anew, flow.get());
      writeChanges(doc, changes);
      keep(doc, others);
    });
  }

  // Writes a row with the text of its page that it is made of, or that it
  // stands beside. False when there is none of the paragraph's there.
  bool atHome(const Loose& loose, fz_point to, int page, Changes& changes, Names& names) const {
    // Lines of the paragraph that went from the page say where in its stream
    // a row of another page's words belongs.
    int before = -1, behind = -1;
    for (int li : gone)
      if (reading.page(li) == page)
        for (int ri : m.lines[static_cast<size_t>(li)].runs) {
          if (before < 0 || m.runs[static_cast<size_t>(ri)].op < m.runs[static_cast<size_t>(before)].op) before = ri;
          if (behind < 0 || m.runs[static_cast<size_t>(ri)].op > m.runs[static_cast<size_t>(behind)].op) behind = ri;
        }
    bool any = false;
    for (const Loose::Stretch& stretch : loose.stretches) any = any || stretch.page == page;
    if (!any && before < 0) return false;
    for (size_t s = 0; s < loose.stretches.size(); s++) {
      const Loose::Stretch& stretch = loose.stretches[s];
      if (stretch.page == page) {
        writeStretch(m, stretch.run, loose, stretch, to, false, changes, names);
        continue;
      }
      int host = -1;
      bool ahead = false;
      for (size_t t = s; t-- > 0 && host < 0;)
        if (loose.stretches[t].page == page) host = loose.stretches[t].run;
      for (size_t t = s + 1; t < loose.stretches.size() && host < 0; t++)
        if (loose.stretches[t].page == page) host = loose.stretches[t].run, ahead = true;
      if (host < 0) {
        ahead = stretch.page < page;
        host = ahead ? before : behind;
      }
      writeStretch(m, host, loose, stretch, to, ahead, changes, names);
    }
    return true;
  }

  // Under the paragraph's last column, where the text does not run on.
  void makeRoom(Changes& changes) const {
    const int last = gone.back(), column = columnOf(last), start = columnOf(gone.front());
    int from = -1;
    for (int li : gone)
      if (columnOf(li) == column && from < 0) from = li;
    float now = column == start ? y : m.lines[static_cast<size_t>(from)].origin.y - para.leading;
    for (const Spot& spot : spots)
      if (spot.on == column - start) now = spot.y;
    if (para.linkedAfter(start) && spots.back().on < column - start) return;  // it holds none now, and what is around it stays
    const float by = now - m.lines[static_cast<size_t>(last)].origin.y;
    if (std::fabs(by) < 0.01f) return;
    const Para::Part& part = para.parts[static_cast<size_t>(column)];
    std::pair<float, float> edges{0.0f, 0.0f};
    if (columns[static_cast<size_t>(column)].second > 0) {
      edges.first = part.left + moved - columns[static_cast<size_t>(column)].first;
      edges.second = edges.first + columns[static_cast<size_t>(column)].second;
    }
    Para upTo = para;
    upTo.lines.erase(std::find(upTo.lines.begin(), upTo.lines.end(), last) + 1, upTo.lines.end());
    upTo.parts.resize(static_cast<size_t>(column) + 1);
    upTo.left = upTo.parts.back().left;
    upTo.right = upTo.parts.back().right;
    try {
      shiftBelow(m, upTo, by, edges, changes);
    } catch (const Error& e) {
      if (stuck && e.code == "no-room") throw *stuck;
      throw;
    }
  }

  Place placeOf(size_t row) const {
    const float home = reading.sheet(gone.front()).dx;
    return {spots[row].page, fz_make_point(rows[row].x - home + spots[row].dx, spots[row].y)};
  }
  // Where a line stands that no change reaches: one before all that go. (A
  // block before a linked one may have made room for that.)
  std::map<int, Place> pushed;
  Place placeOfLine(int li) const {
    if (const auto at = pushed.find(li); at != pushed.end()) return at->second;
    return {reading.page(li), fz_make_point(m.lines[static_cast<size_t>(li)].origin.x - reading.sheet(li).dx,
                                            m.lines[static_cast<size_t>(li)].origin.y)};
  }
};

std::u32string bare(const std::u32string& text) {
  std::u32string out;
  for (char32_t ch : text)
    if (ch != U' ') out += ch;
  return out;
}

// The paragraph that starts at a place, which has to read as it should: a
// change that does not come out as it was meant is taken back.
Reading made(Doc& doc, const Place& at, const std::u32string& text) {
  const int line = lineAt(*modelOf(doc, at.page), at.origin);
  if (line >= 0) {
    Reading reading = readingOf(doc, at.page, line);
    if (bare(reading.get().text) == bare(text)) return reading;
  }
  refuse("This cannot be done cleanly here, so the page stays as it was.");
}

bool reaches(Doc& doc, const Reading& reading) {
  std::vector<std::pair<int, int>> lines;
  for (int li : reading.get().lines) lines.push_back({reading.page(li), reading.number(li)});
  return standsOnOthers(doc, lines);
}

json described(const Reading& reading) {
  json out = wholeJson(reading);
  const PageModel& m = *reading.model;
  const Para& para = reading.get();
  if (const char* why = fixed(m, para)) {
    out["fixed"] = why;
    return out;
  }
  json boxes = json::array();
  for (size_t p = 0; p < para.parts.size(); p++) {
    const Sheet& sheet = reading.sheet(para.lines[static_cast<size_t>(para.parts[p].from)]);
    fz_rect box = boxOf(m, para, static_cast<int>(p));
    box.x0 -= sheet.dx;
    box.x1 -= sheet.dx;
    json one = {{"page", sheet.page}, {"from", para.parts[p].from}, {"box", rectJson(box)}};
    if (para.parts[p].linked) one["linked"] = true;
    boxes.push_back(std::move(one));
  }
  out["boxes"] = std::move(boxes);
  return out;
}

}  // namespace

bool standsOnOthers(Doc& doc, const std::vector<std::pair<int, int>>& lines) {
  std::map<std::pair<int, int>, int> parts;  // which of its columns a line is in
  int part = 0;
  for (size_t k = 0; k < lines.size(); k++) {
    auto y = [&](size_t i) { return modelOf(doc, lines[i].first)->lines[static_cast<size_t>(lines[i].second)].origin.y; };
    if (k > 0 && (lines[k].first != lines[k - 1].first || y(k) < y(k - 1))) part++;
    parts[lines[k]] = part;
  }
  for (const auto& line : parts) {
    const auto m = modelOf(doc, line.first.first);
    const fz_rect box = fz_rect_from_quad(m->lines[static_cast<size_t>(line.first.second)].quad);
    auto on = [&](const fz_quad& quad) {
      const fz_rect both = fz_intersect_rect(box, fz_rect_from_quad(quad));
      return !fz_is_empty_rect(both) && both.x1 - both.x0 > 1.0f && (both.y1 - both.y0) > 0.3f * (box.y1 - box.y0);
    };
    for (size_t i = 0; i < m->lines.size(); i++) {
      const auto own = parts.find({line.first.first, static_cast<int>(i)});
      if (own != parts.end() && own->second == line.second) continue;
      if (!blank(m->lines[i]) && on(m->lines[i].quad)) return true;
    }
    for (const Drawing& d : m->drawings) {
      const fz_rect picture = fz_rect_from_quad(d.quad);
      // Not a picture the page is drawn on.
      if (picture.x1 - picture.x0 < 0.9f * (m->bounds.x1 - m->bounds.x0) && on(d.quad)) return true;
    }
  }
  return false;
}

std::vector<Place> layAnew(Doc& doc, const Reading& reading, int from, int to, std::vector<std::vector<Piece>> rows,
                           const std::vector<int>& ends, bool* strayed, int* onLooks) {
  const PageModel& m = *reading.model;
  const Para& para = reading.get();
  if (const char* why = fixed(m, para)) refuse(why);
  const char* const apart = "The mark of a note would go to another column here, which cannot be done cleanly.";
  Work work(doc, reading);
  const int slots = static_cast<int>(para.lines.size()), start = para.partOf(from);
  const Para::Part& own = para.parts[static_cast<size_t>(start)];
  for (size_t i = 0; i < rows.size(); i++) {
    Row row;
    row.pieces = std::move(rows[i]);
    row.ends = ends[i];
    row.x = own.left + (from == 0 && i == 0 ? indentOf(m, para) : 0);
    work.heights(row);
    row.pitch = para.leading + (i > 0 ? std::max(row.over, work.rows.back().under) : 0);
    work.rows.push_back(std::move(row));
  }
  for (int k = from; k <= to; k++) work.gone.push_back(para.lines[static_cast<size_t>(k)]);
  work.y = m.lines[static_cast<size_t>(para.lines[static_cast<size_t>(from)])].origin.y - work.rows.front().pitch;
  work.first = para.mark.id;
  work.look = markOf(m, para, 0, para.mark.id);
  std::unique_ptr<Flow> flow = work.settle();
  if (!flow) {
    if (work.stuck) throw *work.stuck;
    refuse(apart);
  }
  // Its rows were filled for the columns they would have stood in.
  for (size_t i = 0; i < work.spots.size(); i++) {
    const size_t now = std::min(static_cast<size_t>(start + work.spots[i].on), work.widths.size() - 1);
    const size_t then = static_cast<size_t>(para.partOf(std::min(from + static_cast<int>(i), slots - 1)));
    if (std::fabs(work.widths[now] - work.widths[then]) > 0.5f) refuse(apart);
  }
  std::vector<Place> out;
  for (int k = 0; k < from; k++) {
    const int li = para.lines[static_cast<size_t>(k)];
    out.push_back(work.placeOfLine(li));
    if (flow) flow->placeOf(reading.page(li), reading.number(li), &out.back());
  }
  for (size_t i = 0; i < work.rows.size(); i++) out.push_back(work.placeOf(i));
  for (int k = to + 1; k < slots; k++) {
    const int li = para.lines[static_cast<size_t>(k)];
    Place place = work.placeOfLine(li);
    flow->placeOf(reading.page(li), reading.number(li), &place);
    out.push_back(place);
  }
  *strayed = work.strayed;
  *onLooks = work.onLooks;
  work.write("Edit text", std::move(flow));
  return out;
}

json paragraphAt(Doc& doc, const json& request) {
  int page = 0, line = 0;
  const Reading reading = asked(doc, request, &page, &line);
  return {{"revision", doc.pageRev(page)}, {"para", described(reading)}};
}

// ------------------------------------------------------------- shape ------

json shapeParagraph(Doc& doc, const json& request) {
  int page = 0, line = 0;
  const Reading reading = asked(doc, request, &page, &line);
  const PageModel& m = *reading.model;
  const Para& para = reading.get();
  if (const char* why = fixed(m, para)) refuse(why);
  auto given = [&](const char* key) { return request.contains(key) && request[key].is_number(); };
  if (!given("left") && !given("right") && !given("bottom")) throw Error("bad-request", "left, right or bottom is needed.");

  Work work(doc, reading);
  const int part = para.partOf(slotOf(reading, page, line));
  const int parts = static_cast<int>(para.parts.size());
  const Para::Part own = partOf(m, para, part);
  const bool linked = para.linkedAfter(0);  // each of its blocks has a shape of its own
  const Sheet& sheet = reading.sheet(para.lines[static_cast<size_t>(own.from)]);
  const fz_rect box = boxOf(m, para, part);
  const float em = m.lines[static_cast<size_t>(para.lines.front())].em;
  const float indent = alone(para) ? 0 : indentOf(m, para);

  // The edges of the part that was taken hold of; the others go along.
  float left = own.left, right = own.right;
  const float least = std::max(4.0f * em, indent + 2.0f * em);
  if (given("left")) left += request["left"].get<float>() + sheet.dx - box.x0;
  if (given("right")) right = request["right"].get<float>() + sheet.dx;
  // No part leaves its page; one that reaches out already goes no further.
  // Nor does one grow into the part beside it.
  float dl = left - own.left, dr = right - own.right, narrowest = 1e9f, most = 1e9f;
  for (int p = 0; p < parts; p++) {
    if (linked && p != part) continue;
    const Para::Part one = partOf(m, para, p);
    const fz_rect& bounds = reading.sheet(para.lines[static_cast<size_t>(one.from)]).bounds;
    dl = std::max(dl, std::min(0.0f, bounds.x0 + std::max(0.0f, -indent) - one.left));
    dr = std::min(dr, std::max(0.0f, bounds.x1 - one.right));
    narrowest = std::min(narrowest, one.right - one.left);
    if (p + 1 >= parts || linked) continue;
    const Para::Part other = partOf(m, para, p + 1);
    if (reading.page(para.lines[static_cast<size_t>(one.from)]) != reading.page(para.lines[static_cast<size_t>(other.from)])) continue;
    const float between = other.left - one.right;
    most = std::min(most, between - std::min(between, em));
  }
  const bool widest = dr - dl > std::max(0.0f, most) + 0.05f;
  if (widest) {
    if (given("left") && !given("right"))
      dl = dr - std::max(0.0f, most);
    else
      dr = dl + std::max(0.0f, most);
  }
  if (narrowest + dr - dl < least) {
    if (given("left") && !given("right"))
      dl = narrowest + dr - least;
    else
      dr = least - narrowest + dl;
  }
  auto wide = [&](int p) {
    const Para::Part one = partOf(m, para, std::min(p, parts - 1));
    return linked && std::min(p, parts - 1) != part ? one.right - one.left : one.right + dr - one.left - dl;
  };
  const bool wider = std::fabs(dr - dl) > 0.05f;  // or narrower: its words are shared out anew

  // How many rows each part has; the last has the rest.
  std::vector<size_t> room;
  for (int p = 0; p < parts; p++)
    room.push_back(static_cast<size_t>((p + 1 < parts ? para.parts[static_cast<size_t>(p) + 1].from : static_cast<int>(para.lines.size())) -
                                       para.parts[static_cast<size_t>(p)].from));
  float leading = para.leading;
  const float firstY = m.lines[static_cast<size_t>(para.lines[static_cast<size_t>(own.from)])].origin.y;
  const size_t lastOfPart = static_cast<size_t>(own.from) + room[static_cast<size_t>(part)] - 1;
  const float hang = box.y1 - m.lines[static_cast<size_t>(para.lines[lastOfPart])].origin.y;  // the box under the last baseline
  json notes = json::array();
  bool tight = false;
  // The last of linked blocks is as tall as the text that is left for it.
  const bool asTall = linked && part + 1 == parts && given("bottom") && !given("left") && !given("right");
  const bool tallAsked = given("bottom") && !(linked && part + 1 == parts);
  const float foot = tallAsked ? request["bottom"].get<float>() - hang : 0;
  bool changed = std::fabs(dl) > 0.05f || std::fabs(dr) > 0.05f;
  if (tallAsked && part + 1 < parts) {
    // It goes on elsewhere: the height says how many lines stand here.
    const float rows = std::max(1.0f, std::floor((foot - firstY) / leading + 0.5f) + 1.0f);
    work.limits[part] = firstY + (rows - 1.0f) * leading + 0.2f * leading;
    changed = changed || static_cast<size_t>(rows) != room[static_cast<size_t>(part)];
    room[static_cast<size_t>(part)] = static_cast<size_t>(rows);
  }

  const std::vector<Token> tokens = tokensOf(work.read.all, 0, work.natural);
  std::vector<std::pair<size_t, size_t>> rows;
  std::vector<int> column;  // of each row
  auto partOfRow = [&](size_t row) {
    if (row < column.size()) return column[row];
    size_t n = 0;
    for (int p = 0; p + 1 < parts; p++) {
      n += room[static_cast<size_t>(p)];
      if (row < n) return p;
    }
    return parts - 1;
  };
  auto measure = [&](size_t row) { return wide(partOfRow(row)) - (row == 0 ? indent : 0); };
  work.gone = para.lines;
  if (linked) {
    work.rooms = room;
    work.shifts.assign(static_cast<size_t>(parts), 0);
    work.shifts[static_cast<size_t>(part)] = dl;
    for (int p = 0; p < parts; p++) work.widths[static_cast<size_t>(p)] = wide(p);
    work.columns[static_cast<size_t>(part)].first += dl;
  }
  for (int p = 0; p < parts && !linked; p++) {
    work.widths[static_cast<size_t>(p)] = wide(p);
    work.moved = dl + partOf(m, para, p).left - para.parts[static_cast<size_t>(p)].left;
    work.columns[static_cast<size_t>(p)].first += work.moved;
  }
  std::unique_ptr<Flow> flow;
  for (int turn = 0;; turn++) {
    rows.clear();
    if (!wider) {
      // As wide as it was: every line keeps its words.
      size_t t = 0;
      for (size_t i = 0; i < tokens.size(); i++)
        if (tokens[i].kind != Token::Word && tokens[i].oldBreak >= 0) rows.push_back({t, i}), t = i + 1;
      rows.push_back({t, tokens.size()});
    }
    const bool same = rows.size() == para.lines.size();
    if (!same) rows = broken(tokens, 0, measure, para.justified, work.natural);
    work.rows.clear();
    for (size_t r = 0; r < rows.size(); r++) {
      Row row = work.row(tokens, rows[r].first, rows[r].second, measure(r), para.justified && r + 1 < rows.size(),
                         same ? static_cast<int>(r) : -1);
      row.x = partOf(m, para, 0).left + (linked ? 0 : dl) + (r == 0 ? indent : 0);
      if (r > 0) row.pitch = std::max(row.over, work.rows.back().under);
      work.rows.push_back(std::move(row));
    }
    if (tallAsked && part + 1 == parts) {
      // Its height is its lines and the room between them; the letters keep
      // their size.
      int between = -1;
      float more = 0;
      for (size_t r = 0; r < rows.size(); r++)
        if (partOfRow(r) == part && ++between > 0) more += work.rows[r].pitch;
      if (between >= 1) {
        const float closest = std::min(para.leading, em);
        leading = (foot - firstY - more) / static_cast<float>(between);
        tight = leading < closest - 0.01f;
        leading = std::max(leading, closest);
        changed = changed || std::fabs(leading - para.leading) > 0.02f;
      }
    }
    for (Row& row : work.rows) row.pitch += leading;
    work.y = m.lines[static_cast<size_t>(para.lines.front())].origin.y - work.rows.front().pitch;
    flow = work.settle();
    // Columns of other widths: the rows are broken for the ones they are in.
    std::vector<int> now;
    for (const Work::Spot& spot : work.spots) now.push_back(std::min(spot.on, parts - 1));
    bool fits = true;
    for (size_t r = 0; r < now.size(); r++) fits = fits && std::fabs(wide(now[r]) - wide(partOfRow(r))) < 0.5f;
    if (fits || turn >= 3) break;
    column = std::move(now);
  }
  const char* const beside = "It goes on in the column beside it, so it cannot get wider than this.";
  if (!changed) {
    json result = {{"changed", false}, {"revision", doc.pageRev(page)}, {"para", described(reading)}};
    if (widest) result["note"] = beside;
    if (asTall) result["note"] = "The last of the linked blocks is as tall as the text that is left for it.";
    return result;
  }
  work.first = newMark();
  work.look = markOf(m, para, 0, work.first);
  work.look.indent = indent;
  work.look.leading = leading;
  bool sticksOut = false;
  for (size_t r = 0; r < work.rows.size(); r++)
    sticksOut = sticksOut || Work::widthOfRow(work.rows[r]) > measure(r) + 0.25f * em;

  json result = {{"changed", true}};
  operation(doc, "Resize paragraph", [&] {
    work.write("Resize paragraph", std::move(flow));
    const Reading after = made(doc, work.placeOf(0), para.text);
    result["para"] = described(after);
    if (reaches(doc, after)) result["touches"] = true;
  });
  if (widest) notes.push_back(beside);
  if (static_cast<int>(work.rows.size()) > 0 && linked && work.spots.back().on + 1 < parts) notes.push_back(kRoomForAll);
  if (tight) notes.push_back("The lines are as close together as the letters allow.");
  if (sticksOut) notes.push_back("A word is wider than the block and reaches out of it.");
  if (work.strayed) notes.push_back(kStrayed);
  if (work.onLooks >= 0) notes.push_back(onLooksNote(work.onLooks));
  if (const std::string joined = joinedNote(tokens, rows); !joined.empty()) notes.push_back(joined);
  if (!notes.empty()) {
    std::string note;
    for (const json& one : notes) note += (note.empty() ? "" : " ") + one.get<std::string>();
    result["note"] = note;
  }
  result["revision"] = doc.pageRev(page);
  return result;
}

// ------------------------------------------------------------- split ------

namespace {

// How paragraphs start on a page: set in, or with white over them.
void customOf(const PageModel& m, const Para& para, float* indent, float* apart) {
  std::vector<float> in, white;
  for (const Para& other : m.paras) {
    if (other.lines.size() < 2 || !other.wraps || !sameSize(m.lines[static_cast<size_t>(other.lines.front())],
                                                            m.lines[static_cast<size_t>(para.lines.front())]))
      continue;
    in.push_back(startOf(m.lines[static_cast<size_t>(other.lines.front())]) - other.parts.front().left);
    for (const Para& next : m.paras) {
      if (&next == &other || !next.wraps || next.lines.size() < 2) continue;
      const Line& foot = m.lines[static_cast<size_t>(other.lines.back())];
      const Line& head = m.lines[static_cast<size_t>(next.lines.front())];
      if (!sameSize(foot, head) || foot.sheet != head.sheet) continue;
      const float down = head.origin.y - foot.origin.y;
      if (down > 0.8f * para.leading && down < 2.5f * para.leading &&
          std::fabs(next.parts.front().left - other.parts.back().left) < foot.em)
        white.push_back(std::max(0.0f, down - para.leading));
    }
  }
  const float em = m.lines[static_cast<size_t>(para.lines.front())].em;
  // Most of them, not one that is like no other.
  float set = 0;
  std::vector<float> some;
  for (float v : in)
    if (v > 0.5f * em && v < 5.0f * em) some.push_back(v);
  if (some.size() * 2 > in.size()) set = median(some);
  *indent = set;
  *apart = median(white);
  if (*apart < 0.12f * para.leading) *apart = 0;
}

}  // namespace

json splitParagraph(Doc& doc, const json& request) {
  int page = 0, line = 0;
  const Reading reading = asked(doc, request, &page, &line);
  const PageModel& m = *reading.model;
  const Para& para = reading.get();
  if (const char* why = fixed(m, para)) refuse(why);
  if (!request.contains("at") || !request["at"].is_number_integer()) throw Error("bad-request", "at is needed.");
  const size_t at = placeOf16(para.text, static_cast<size_t>(std::max(0, request["at"].get<int>())));
  const size_t begin = para.text.find_first_not_of(U' '), end = para.text.find_last_not_of(U' ');
  size_t from = para.text.find_first_not_of(U' ', at);  // the second starts with a word
  if (begin == std::u32string::npos || at <= begin || at > end || from == std::u32string::npos)
    throw Error("bad-request", "A paragraph is split between two of its words, not at its start or its end.");

  Work work(doc, reading);
  const std::vector<Piece>& all = work.read.all;
  const int slots = static_cast<int>(para.lines.size());
  const int cut = work.read.charPiece[from];
  size_t upTo = static_cast<size_t>(cut);  // the pieces of the first, up to its last letter
  while (upTo > 0 && (all[upTo - 1].kind != LineAtom::G || all[upTo - 1].brk || all[upTo - 1].soft || isRoom(all[upTo - 1]))) upTo--;
  const int slotA = static_cast<int>(work.slots.at(all[upTo - 1].home));  // the line the first ends in
  const int slotB = static_cast<int>(work.slots.at(all[static_cast<size_t>(cut)].home));

  // The second starts as this one does, or else as paragraphs here do.
  const float em = m.lines[static_cast<size_t>(para.lines.front())].em;
  float usualIn = 0, usualWhite = 0;
  customOf(m, para, &usualIn, &usualWhite);
  float indent = indentOf(m, para);
  if (indent < 0.5f * em) indent = indent < -0.5f * em ? 0 : usualIn;
  float white = usualWhite;
  if (indent < 0.5f * em && white < 0.12f * para.leading) white = 0.5f * para.leading;

  // The first keeps its lines; the one it now ends in only when the cut is
  // at that line's end.
  const int part = para.partOf(slotA);
  const Para::Part& own = para.parts[static_cast<size_t>(part)];
  const Line& lineA = m.lines[static_cast<size_t>(para.lines[static_cast<size_t>(slotA)])];
  const bool whole = slotB > slotA && para.join[static_cast<size_t>(slotA)] != 2;
  auto wide = [&](int slot) {
    const Para::Part& p = para.parts[static_cast<size_t>(para.partOf(std::min(slot, slots - 1)))];
    return p.right - p.left;
  };
  // Linked blocks hold as many rows as they did, so the line that a row takes
  // counts, and lines stay only where they are.
  const bool linked = para.linkedAfter(part);
  const int firstSlot = linked && !whole ? slotA + 1 : slotB;
  if (!whole) {
    size_t start = 0;
    for (size_t i = 0; i < upTo; i++)
      if (all[i].brk) start = i + 1;
    const std::vector<Piece> head(all.begin(), all.begin() + static_cast<std::ptrdiff_t>(upTo));
    const std::vector<Token> tokens = tokensOf(head, static_cast<int>(start), work.natural);
    Row row = work.row(tokens, 0, tokens.size(), 1e9f, false);
    row.x = startOf(lineA);
    row.pitch = para.leading;
    work.rows.push_back(std::move(row));
    work.gone.push_back(para.lines[static_cast<size_t>(slotA)]);
    work.y = lineA.origin.y - para.leading;
  }

  // The second, until one of its rows starts where a line did.
  const std::vector<Token> tokens = tokensOf(all, cut, work.natural);
  size_t t = 0;
  int slot = slotB;
  const bool atStart = whole;  // its first line starts as an old one did
  for (size_t r = 0; t < tokens.size(); r++) {
    int old = -1;
    if (t > 0 && tokens[t - 1].oldBreak >= 0) old = tokens[t - 1].oldBreak + 1;
    if (r > 0 && old > slotB - (atStart ? 1 : 0) && old < slots && (!linked || old == firstSlot + static_cast<int>(r))) {
      slot = old;
      break;
    }
    const float measure = wide(firstSlot + static_cast<int>(r)) - (r == 0 ? indent : 0);
    const size_t e = fillRow(tokens, t, measure, para.justified, work.natural);
    Row row = work.row(tokens, t, e, measure, para.justified && e < tokens.size());
    row.x = own.left + (r == 0 ? indent : 0);
    row.pitch = para.leading + (r == 0 ? white : 0);
    row.second = true;
    if (!work.rows.empty() && r > 0) row.pitch += std::max(row.over, work.rows.back().under);
    work.rows.push_back(std::move(row));
    t = e + 1;
    slot = slots;
  }
  const int kept = slot;  // the first line that stays
  for (int k = whole ? slotB : slotA + 1; k < kept; k++) work.gone.push_back(para.lines[static_cast<size_t>(k)]);
  if (whole) {
    const Line& next = m.lines[static_cast<size_t>(para.lines[static_cast<size_t>(slotB)])];
    // The first may end the column before.
    work.y = para.partOf(slotB) == part ? lineA.origin.y : next.origin.y - para.leading - white;
    if (para.partOf(slotB) != part) {
      const float shift = para.parts[static_cast<size_t>(para.partOf(slotB))].left - own.left;
      for (Row& row : work.rows) row.x += shift;
      work.rows.front().pitch = para.leading + white;
    }
  }
  if (kept < slots) work.secondFrom = kept;
  work.first = newMark();
  do work.second = newMark();
  while (work.second == work.first);
  work.look = markOf(m, para, 0, work.first);
  work.other = work.look;
  work.other.indent = indent;

  json result = {{"changed", true}};
  operation(doc, "Split paragraph", [&] {
    work.write("Split paragraph", work.settle());
    // The first line of the first stays, unless it is the one that was cut.
    const Place top = whole || slotA > 0 ? work.placeOfLine(para.lines.front()) : work.placeOf(0);
    const Reading a = made(doc, top, para.text.substr(0, at));
    const Reading b = made(doc, work.placeOf(whole ? 0 : 1), para.text.substr(from));
    result["first"] = described(a);
    result["para"] = described(b);
    if (reaches(doc, b)) result["touches"] = true;
  });
  result["at"] = 0;
  if (work.strayed) result["note"] = kStrayed;
  else if (work.onLooks >= 0) result["note"] = onLooksNote(work.onLooks);
  result["revision"] = doc.pageRev(page);
  return result;
}

// -------------------------------------------------------------- join ------

json joinParagraphs(Doc& doc, const json& request) {
  int page = 0, line = 0;
  const Reading one = asked(doc, request, &page, &line);
  if (const char* why = fixed(*one.model, one.get())) refuse(why);
  const std::string with = request.value("with", "next");
  if (with != "next" && with != "previous") throw Error("bad-request", "with is next or previous.");
  int otherPage = 0, otherLine = 0;
  if (!neighbourOf(doc, page, line, with == "next", &otherPage, &otherLine))
    throw Error("no-item", with == "next" ? "No paragraph follows this one here." : "No paragraph stands before this one here.");
  const Reading other = readingOf(doc, otherPage, otherLine);
  if (const char* why = fixed(*other.model, other.get())) refuse(why);
  int slot = 0;  // where the second starts
  const Reading reading = with == "next" ? readingOfTwo(doc, page, line, otherPage, otherLine, &slot)
                                         : readingOfTwo(doc, otherPage, otherLine, page, line, &slot);
  const PageModel& m = *reading.model;
  const Para& para = reading.get();
  const Line& foot = m.lines[static_cast<size_t>(para.lines[static_cast<size_t>(slot) - 1])];
  const Line& head = m.lines[static_cast<size_t>(para.lines[static_cast<size_t>(slot)])];
  if (std::fabs(foot.em - head.em) > 0.12f * std::max(foot.em, head.em))
    refuse("These two are set in different sizes, so they stay two.");

  Work work(doc, reading);
  // The white between the two is no room that a tall sign needs.
  work.tall.over[static_cast<size_t>(slot)] = work.tall.under[static_cast<size_t>(slot) - 1] = 0;
  const int slots = static_cast<int>(para.lines.size());
  // Words come up from the second until a row of it starts where one did.
  const int from = slot - 1;
  size_t start = 0;
  for (size_t i = 0; i < work.read.all.size(); i++)
    if (work.read.all[i].brk && work.read.all[i].home < from) start = i + 1;
  const std::vector<Token> tokens = tokensOf(work.read.all, static_cast<int>(start), work.natural);
  const float indent = indentOf(m, para);
  const int part = para.partOf(from);
  const Para::Part& own = para.parts[static_cast<size_t>(part)];
  auto partAt = [&](int k) { return para.parts[static_cast<size_t>(para.partOf(std::min(k, slots - 1)))]; };
  // Whether a line of the second stands as the paragraph's own lines do.
  auto stands = [&](int k) {
    const Line& one = m.lines[static_cast<size_t>(para.lines[static_cast<size_t>(k)])];
    const Para::Part p = partAt(k);
    if (std::fabs(startOf(one) - p.left) > 0.5f) return false;
    if (k + 1 >= slots) return true;
    const Line& next = m.lines[static_cast<size_t>(para.lines[static_cast<size_t>(k) + 1])];
    if (para.partOf(k) == para.partOf(k + 1) && std::fabs(next.origin.y - one.origin.y - para.leading) > 0.06f * para.leading) return false;
    const float over = startOf(one) + one.x1 - p.right;
    return para.justified ? one.flushRight && std::fabs(over) < 1.0f : over < 1.0f;
  };
  const bool linked = para.linkedAfter(part);
  size_t t = 0;
  int kept = slots;
  for (size_t r = 0; t < tokens.size(); r++) {
    if (r > 0 && tokens[t - 1].oldBreak >= slot) {
      const int old = tokens[t - 1].oldBreak + 1;
      bool all = old < slots && (!linked || old == from + static_cast<int>(r));
      for (int k = old; k < slots && all; k++) all = stands(k);
      if (all) {
        kept = old;
        break;
      }
    }
    const int k = std::min(from + static_cast<int>(r), slots - 1);
    const Para::Part p = partAt(k);
    const float measure = p.right - p.left - (from == 0 && r == 0 ? indent : 0);
    const size_t e = fillRow(tokens, t, measure, para.justified, work.natural);
    Row row = work.row(tokens, t, e, measure, para.justified && e < tokens.size());
    row.x = own.left + (from == 0 && r == 0 ? indent : 0);
    row.pitch = para.leading;
    if (r > 0) row.pitch += std::max(row.over, work.rows.back().under);
    work.rows.push_back(std::move(row));
    t = e + 1;
  }
  for (int k = from; k < kept; k++) work.gone.push_back(para.lines[static_cast<size_t>(k)]);
  work.y = foot.origin.y - work.rows.front().pitch;
  if (para.partOf(slot) != part) work.leadsTo = para.lines[static_cast<size_t>(slot)];
  work.first = newMark();
  work.look = markOf(m, para, 0, work.first);

  const int joint = units16(para.text, static_cast<size_t>(para.at[static_cast<size_t>(slot)]));
  json result = {{"changed", true}};
  operation(doc, "Join paragraphs", [&] {
    work.write("Join paragraphs", work.settle());
    const Place top = from > 0 ? work.placeOfLine(para.lines.front()) : work.placeOf(0);
    const Reading after = made(doc, top, para.text);
    result["para"] = described(after);
    if (reaches(doc, after)) result["touches"] = true;
    // Where the second starts in the text as it reads now.
    size_t letters = 0;
    for (size_t i = 0; i < placeOf16(para.text, static_cast<size_t>(joint)); i++) letters += para.text[i] != U' ' ? 1 : 0;
    size_t i = 0;
    const std::u32string& now = after.get().text;
    for (; i < now.size() && letters > 0; i++) letters -= now[i] != U' ' ? 1 : 0;
    while (i < now.size() && now[i] == U' ') i++;
    result["at"] = units16(now, i);
  });
  if (work.strayed) result["note"] = kStrayed;
  else if (work.onLooks >= 0) result["note"] = onLooksNote(work.onLooks);
  result["revision"] = doc.pageRev(page);
  return result;
}

// ------------------------------------------------------- linked blocks ------

namespace {

constexpr const char* kTooFarOn = "The next block has to stand on this page or on one of the six after it.";

// Gives the lines of a paragraph the marks of one that runs through linked
// blocks; `before`: how many numbers its first part starts after.
void nameLines(const Reading& reading, const std::vector<std::pair<float, float>>& columns, const std::vector<float>& widths, Mark look,
               int from, int to, int before, Changes& changes) {
  const PageModel& m = *reading.model;
  const Para& para = reading.get();
  const int base = para.partOf(from);
  for (int k = from; k < to; k++) {
    const int part = para.partOf(k);
    Mark mark = look;
    mark.part = before + para.numberOf(part, base);
    mark.width = widths[static_cast<size_t>(part)];
    mark.in = columns[static_cast<size_t>(part)].first;
    mark.column = columns[static_cast<size_t>(part)].second;
    mark.ends = k + 1 < to ? endsOf(para, static_cast<size_t>(k)) : 0;
    for (int ri : m.lines[static_cast<size_t>(para.lines[static_cast<size_t>(k)])].runs) {
      ShowMod& mod = showOf(m, ri, changes);
      mod.marked = true;
      mod.mark = mark;
    }
  }
}

std::vector<float> widthsOf(const Reading& reading) {
  std::vector<float> out;
  for (int p = 0; p < static_cast<int>(reading.get().parts.size()); p++) {
    const Para::Part part = partOf(*reading.model, reading.get(), p);
    out.push_back(part.right - part.left);
  }
  return out;
}

Place placeOf(const Reading& reading, size_t slot) {
  const int li = reading.get().lines[slot];
  const fz_point at = reading.model->lines[static_cast<size_t>(li)].origin;
  return {reading.page(li), fz_make_point(at.x - reading.sheet(li).dx, at.y)};
}

// Links a block to one that stands somewhere already. No word moves yet: the
// next change to the text shares it out.
json linkToBlock(Doc& doc, const Reading& a, int page, const json& to) {
  int otherPage = 0, otherLine = 0;
  const Reading b = asked(doc, to, &otherPage, &otherLine);
  const Para &one = a.get(), &two = b.get();
  if (const char* why = fixed(*b.model, two)) refuse(why);
  const Place end = placeOf(a, one.lines.size() - 1), start = placeOf(b, 0);
  for (int li : one.lines)
    if (a.page(li) == otherPage && a.number(li) == otherLine) refuse("That is the same text already.");
  if (two.linkedAfter(0, two.partOf(slotOf(b, otherPage, otherLine)))) refuse("Another block runs on in that one already.");
  if (start.page < end.page || start.page - end.page > kBlocksNear) refuse(kTooFarOn);
  const Line& foot = a.model->lines[static_cast<size_t>(one.lines.back())];
  const Line& head = b.model->lines[static_cast<size_t>(two.lines.front())];
  if (std::fabs(foot.em - head.em) > 0.12f * std::max(foot.em, head.em))
    refuse("These two are set in different sizes, so the text of one cannot run on in the other.");

  // A line by itself does not say how wide its block is, nor how far apart
  // its lines would be; the other block does.
  std::vector<float> wa = widthsOf(a), wb = widthsOf(b);
  const auto wide = [](const Reading& r, float own, float other) {
    const int li = r.get().lines.front();
    return std::max(own, std::min(other, r.sheet(li).bounds.x1 - startOf(r.model->lines[static_cast<size_t>(li)])));
  };
  const float last = wa.back(), first = wb.front();
  if (alone(one)) wa.back() = wide(a, last, first);
  if (alone(two)) wb.front() = wide(b, first, last);
  const int id = newMark();
  Mark look = markOf(*a.model, one, 0, id);
  look.linked = true;
  if (alone(one)) look.justified = two.justified && !alone(two);
  if (alone(one) && !alone(two)) look.leading = two.leading;
  if (!(look.leading > 0.5f)) look.leading = 1.2f * foot.em;
  if (alone(one)) look.indent = 0;

  json result = {{"changed", true}};
  operation(doc, "Link blocks", [&] {
    Changes changes;
    nameLines(a, columnsOf(doc, a), wa, look, 0, static_cast<int>(one.lines.size()), 0, changes);
    const int number = one.numberOf(static_cast<int>(one.parts.size()) - 1);
    nameLines(b, columnsOf(doc, b), wb, look, 0, static_cast<int>(two.lines.size()), (number / kBlockParts + 1) * kBlockParts, changes);
    std::vector<Kept> others = keptAround(doc, changes, &a, nullptr);
    others.erase(std::remove_if(others.begin(), others.end(),
                                [&](const Kept& kept) {
                                  const Place& at = kept.lines.front().at;
                                  return at.page == start.page && std::fabs(at.origin.x - start.origin.x) < 0.01f &&
                                         std::fabs(at.origin.y - start.origin.y) < 0.01f;
                                }),
                 others.end());
    const Place top = placeOf(a, 0);
    writeChanges(doc, changes);
    keep(doc, others);
    result["para"] = described(made(doc, top, one.text + two.text));
  });
  result["revision"] = doc.pageRev(page);
  return result;
}

// Opens a new block at a place that is still empty: the last lines of the
// block go there, as many as the person drew it high.
json linkToPlace(Doc& doc, const Reading& a, int page, const json& to) {
  const int on = pageOf(doc, to);
  checkRevision(doc, on, to);
  Reading reading = a;
  reading.model = std::make_shared<PageModel>(*a.model);
  const PageModel& m = *reading.model;
  const int slots = static_cast<int>(a.get().lines.size());
  const Para::Part own = partOf(m, a.get(), static_cast<int>(a.get().parts.size()) - 1);
  const Place end = placeOf(a, static_cast<size_t>(slots) - 1);
  if (on < end.page || on - end.page > kBlocksNear) refuse(kTooFarOn);
  const int here = slots - own.from;
  if (here < 2) refuse("This block has a single line, so none is left for another one. Make it narrower first, or link it to a block with text.");
  const fz_rect bounds = modelOf(doc, on)->bounds;
  const float em = m.lines[static_cast<size_t>(a.get().lines.back())].em, leading = a.get().leading;
  const float x = to.value("x", 0.0f), y = to.value("y", 0.0f), high = to.value("height", 0.0f);
  float width = to.value("width", 0.0f);
  if (width < 1) width = own.right - own.left;
  width = std::max(4.0f * em, std::min(width, bounds.x1 - x));
  if (x < bounds.x0 || x + width > bounds.x1 + 0.5f) throw Error("no-room", "There is no room for a block there.");
  const int n = std::max(1, std::min(here - 1, high > 0 ? static_cast<int>(std::lround(high / leading)) : here / 2));

  Para& para = reading.model->paras[static_cast<size_t>(reading.para)];
  Para::Part part;
  part.from = slots;
  part.left = own.left;
  part.right = own.left + width;
  part.linked = true;
  para.parts.push_back(part);
  Work work(doc, reading);
  const int from = slots - n;
  size_t start = 0;
  for (size_t i = 0; i < work.read.all.size(); i++)
    if (work.read.all[i].brk && work.read.all[i].home < from) start = i + 1;
  const std::vector<Token> tokens = tokensOf(work.read.all, static_cast<int>(start), work.natural);
  const auto rows = broken(tokens, 0, [&](size_t) { return width; }, para.justified, work.natural);
  for (size_t r = 0; r < rows.size(); r++) {
    Row row = work.row(tokens, rows[r].first, rows[r].second, width, para.justified && r + 1 < rows.size());
    row.x = para.parts[para.parts.size() - 2].left;
    row.pitch = leading + (r > 0 ? std::max(row.over, work.rows.back().under) : 0);
    work.rows.push_back(std::move(row));
  }
  for (int k = from; k < slots; k++) work.gone.push_back(para.lines[static_cast<size_t>(k)]);
  const Line& top = m.lines[static_cast<size_t>(work.gone.front())];
  work.opens = Place{on, fz_make_point(x, y + top.origin.y - fz_rect_from_quad(top.quad).y0)};
  work.rooms.assign(para.parts.size(), 0);
  work.first = newMark();
  work.look = markOf(m, para, 0, work.first);
  json result = {{"changed", true}};
  operation(doc, "Open a linked block", [&] {
    auto flow = work.settle();
    if (work.spots.back().y + 0.3f * em > bounds.y1) throw Error("no-room", "The text would run off the page there.");
    work.write("Open a linked block", std::move(flow));
    const Reading after = made(doc, from > 0 ? work.placeOfLine(para.lines.front()) : work.placeOf(0), para.text);
    if (!after.get().linkedAfter(0)) refuse("This cannot be done cleanly here, so the page stays as it was.");
    result["para"] = described(after);
    if (reaches(doc, after)) result["touches"] = true;
  });
  std::string note = work.strayed ? kStrayed : "";
  if (const std::string joined = joinedNote(tokens, rows); !joined.empty()) note += (note.empty() ? "" : " ") + joined;
  if (!note.empty()) result["note"] = note;
  result["revision"] = doc.pageRev(page);
  return result;
}

}  // namespace

// {page, line, revision, to: {page, line, revision} | {page, revision, x, y,
// width?, height?}}: the text of the block runs on in another one from now
// on, or in a new one at an empty place.
json chainBlocks(Doc& doc, const json& request) {
  int page = 0, line = 0;
  const Reading reading = asked(doc, request, &page, &line);
  const Para& para = reading.get();
  if (const char* why = fixed(*reading.model, para)) refuse(why);
  if (!request.contains("to") || !request["to"].is_object()) throw Error("bad-request", "to is needed.");
  if (para.linkedAfter(para.partOf(slotOf(reading, page, line))))
    refuse("This block runs on in another one already. Part the two first.");
  const json& to = request["to"];
  return to.contains("line") ? linkToBlock(doc, reading, page, to) : linkToPlace(doc, reading, page, to);
}

// {page, line, revision, from: "next" | "previous"}: the block a line is in
// and the one after it (or before it) are two texts again. No word moves.
json unchainBlocks(Doc& doc, const json& request) {
  int page = 0, line = 0;
  const Reading reading = asked(doc, request, &page, &line);
  const Para& para = reading.get();
  const int parts = static_cast<int>(para.parts.size());
  const bool next = request.value("from", "next") != "previous";
  int cut = para.partOf(slotOf(reading, page, line));
  if (next) cut++;
  while (cut > 0 && cut < parts && !para.parts[static_cast<size_t>(cut)].linked) cut += next ? 1 : -1;
  if (cut <= 0 || cut >= parts) throw Error("no-item", "This block is not linked to another one there.");
  const int slot = para.parts[static_cast<size_t>(cut)].from, slots = static_cast<int>(para.lines.size());
  const std::vector<float> widths = widthsOf(reading);
  Mark one = markOf(*reading.model, para, 0, newMark()), two = one;
  do two.id = newMark();
  while (two.id == one.id);
  one.linked = para.linkedAfter(0, cut - 1);
  two.linked = para.linkedAfter(cut);
  two.indent = 0;
  json result = {{"changed", true}};
  operation(doc, "Part linked blocks", [&] {
    Changes changes;
    const auto columns = columnsOf(doc, reading);
    nameLines(reading, columns, widths, one, 0, slot, 0, changes);
    nameLines(reading, columns, widths, two, slot, slots, 0, changes);
    const std::vector<Kept> others = keptAround(doc, changes, &reading, nullptr);
    const Place first = placeOf(reading, 0), second = placeOf(reading, static_cast<size_t>(slot));
    writeChanges(doc, changes);
    keep(doc, others);
    auto at = [&](const Place& place) {
      const int li = lineAt(*modelOf(doc, place.page), place.origin);
      if (li < 0) refuse("This cannot be done cleanly here, so the page stays as it was.");
      return described(readingOf(doc, place.page, li));
    };
    result["para"] = at(next ? first : second);
    result["other"] = at(next ? second : first);
  });
  result["revision"] = doc.pageRev(page);
  return result;
}

}  // namespace palimpsest
