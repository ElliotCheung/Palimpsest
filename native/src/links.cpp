// The links of the pages, the marks somebody put over words with a reader (an
// underline, a highlight), and the places that links, names and the contents
// lead to, when words go elsewhere. A link or a mark is a box over a page, and
// what is led to is a height on one: a PDF does not say which words either is
// meant for. What stands under the box says it, and what stands next under
// that height; and where those go, the change says (Anew, Flow, Changes).
#include "para.h"

#include <algorithm>
#include <cstring>

namespace palimpsest {

// Where in the file the places stand that something leads to: arrays such as
// [page /XYZ 72 640 null], found once and asked again at each change.
struct Leads {
  // The way to one from an object with a number of its own: a change is
  // undone by putting other objects in the place of those, so none is kept.
  struct Spot {
    struct Step {
      std::string key;  // of a dictionary, or
      int index = -1;   // the place in an array
    };
    int num = 0;
    std::vector<Step> path;
  };
  bool read = false;
  std::vector<Spot> fixed;                 // those with a name, and of the contents
  std::map<int, std::vector<Spot>> links;  // given outright by the links of each page
};

void forgetLeads(Doc& doc, int page) {
  if (!doc.leads) return;
  if (page < 0)
    doc.leads.reset();
  else
    doc.leads->links.erase(page);
}

std::map<int, Held> refsOf(Doc& doc, const std::set<int>& pages) {
  fz_context* c = ctx();
  std::map<int, Held> out;
  for (int page : pages) {
    pdf_obj* ref = nullptr;
    guard([&] {
      pdf_obj* obj = pdf_lookup_page_obj(c, doc.pdf, page);
      const int num = pdf_is_indirect(c, obj) ? pdf_to_num(c, obj) : pdf_obj_parent_num(c, obj);
      ref = pdf_new_indirect(c, doc.pdf, num, 0);
    });
    out.emplace(page, Held(ref));
  }
  return out;
}

void takeAlong(fz_context* c, pdf_obj* mark, pdf_obj* from, pdf_obj* to, std::vector<int>& group) {
  if (!pdf_is_indirect(c, mark)) return;
  pdf_obj* const annots = pdf_resolve_indirect_chain(c, pdf_dict_get(c, from, PDF_NAME(Annots)));
  pdf_obj* const there = to ? pdf_resolve_indirect_chain(c, pdf_dict_get(c, to, PDF_NAME(Annots))) : nullptr;
  if (annots == there) return;  // two pages of a damaged file have one list
  auto known = [&](pdf_obj* obj) { return pdf_is_indirect(c, obj) && std::find(group.begin(), group.end(), pdf_to_num(c, obj)) != group.end(); };
  group.assign(1, pdf_to_num(c, mark));
  for (int i = 0; i < pdf_array_len(c, annots); i++) {
    pdf_obj* one = pdf_array_get(c, annots, i);
    if (!pdf_is_indirect(c, one) || known(one)) continue;
    if (!known(pdf_dict_get(c, one, PDF_NAME(Parent))) && !known(pdf_dict_get(c, one, PDF_NAME(IRT)))) continue;
    group.push_back(pdf_to_num(c, one));
    pdf_obj* const kept = pdf_keep_obj(c, one);
    fz_try(c) {
      pdf_array_delete(c, annots, i);
      if (there) {
        pdf_array_push(c, there, kept);
        if (pdf_dict_get(c, kept, PDF_NAME(P))) pdf_dict_put(c, kept, PDF_NAME(P), to);
      }
    }
    fz_always(c) pdf_drop_obj(c, kept);
    fz_catch(c) fz_rethrow(c);
    i = -1;  // what stands before it in the list may belong to it
  }
}

namespace {

// ----------------------------------------------------- where things go ----

class Moves {
 public:
  // A line of text as it comes to stand.
  struct Row {
    int page = -1;  // -1: it is no more
    fz_point at{0, 0}, dir{1, 0}, up{0, -1};
    fz_point of(float along, float above) const {
      return fz_make_point(at.x + dir.x * along + up.x * above, at.y + dir.y * along + up.y * above);
    }
  };

  Moves(Doc& doc, const Changes& changes, const Anew* anew, const Flow* flow) : doc_(doc), changes_(changes), anew_(anew), flow_(flow) {
    if (!anew) return;
    const Reading& reading = anew->reading;
    const std::vector<int>& lines = reading.get().lines;
    for (size_t k = 0; k < lines.size(); k++) {
      Own& own = own_[{reading.page(lines[k]), reading.number(lines[k])}];
      own.slot = static_cast<int>(k);
      own.line = lines[k];
      own.now.assign(reading.model->lines[static_cast<size_t>(lines[k])].atoms.size(), -1);
    }
    std::vector<char> placed;
    for (const Anew::Row& row : anew->rows) {
      rows_.push_back({row.page, row.origin, row.dir, row.up});
      placed.push_back(!row.whole);
    }
    auto name = [&](const Anew::Name& is, int letter) {
      if (is.page < 0) return;
      const auto own = own_.find({is.page, is.line});
      if (own == own_.end() || is.atom < 0 || is.atom >= static_cast<int>(own->second.now.size())) return;
      int& now = own->second.now[static_cast<size_t>(is.atom)];
      if (now < 0) now = letter;
    };
    for (size_t i = 0; i < anew->letters.size(); i++) {
      const Anew::Letter& letter = anew->letters[i];
      name(letter.name, static_cast<int>(i));
      const size_t row = static_cast<size_t>(letter.row);
      if (placed[row] || letter.name.page < 0) continue;
      rows_[row] = line(letter.name.page, letter.name.line);
      placed[row] = 1;
    }
    for (size_t i = 0; i < anew->letters.size(); i++) name(anew->letters[i].over, static_cast<int>(i));
  }

  const Anew* anew() const { return anew_; }

  // A line of the paragraph that is set anew.
  struct Own {
    int slot = 0;          // which of its lines
    int line = 0;          // in the model it is read in
    std::vector<int> now;  // for each of its atoms the letter that stands for it now, -1 when none does
  };
  const Own* own(int page, int line) const {
    const auto found = own_.find({page, line});
    return found == own_.end() ? nullptr : &found->second;
  }
  const Row& row(int index) const { return rows_[static_cast<size_t>(index)]; }
  const Anew::Letter& letter(int index) const { return anew_->letters[static_cast<size_t>(index)]; }

  // A line that goes whole, or stays.
  Row line(int page, int number) const {
    const auto m = modelOf(doc_, page);
    const Line& line = m->lines[static_cast<size_t>(number)];
    Row out{page, line.origin, line.dir, line.up};
    Place to;
    if (flow_ && flow_->placeOf(page, number, &to)) {
      out.page = to.page;
      out.at = to.origin;
      return out;
    }
    const auto mods = changes_.find(page);
    if (mods == changes_.end()) return out;
    size_t gone = 0;
    for (int ri : line.runs) {
      const auto mod = mods->second.shows.find(m->runs[static_cast<size_t>(ri)].op);
      if (mod == mods->second.shows.end()) continue;
      if (mod->second.remove) {
        gone++;
      } else if (mod->second.move) {
        const fz_point by = fz_transform_vector(mod->second.delta, m->pageCtm);
        out.at = fz_make_point(line.origin.x + by.x, line.origin.y + by.y);
      }
    }
    if (gone == line.runs.size()) out.page = -1;
    return out;
  }

  // What is done to a picture, on the page as it is seen. False when it goes.
  bool drawing(int page, int index, fz_matrix* seen) const {
    *seen = fz_identity;
    const auto m = modelOf(doc_, page);
    const auto mods = changes_.find(page);
    if (mods == changes_.end()) return true;
    const auto mod = mods->second.draws.find(m->drawings[static_cast<size_t>(index)].op);
    if (mod == mods->second.draws.end()) return true;
    if (mod->second.remove) return false;
    if (mod->second.move) {
      const fz_point by = fz_transform_vector(mod->second.delta, m->pageCtm);
      *seen = fz_translate(by.x, by.y);
    } else if (mod->second.placed) {
      *seen = fz_concat(fz_concat(fz_invert_matrix(m->pageCtm), mod->second.place), m->pageCtm);
    }
    return true;
  }

 private:
  Doc& doc_;
  const Changes& changes_;
  const Anew* anew_;
  const Flow* flow_;
  std::map<std::pair<int, int>, Own> own_;  // by page and number
  std::vector<Row> rows_;
};

// -------------------------------------------------------------- links ----

// Letters of a line that a link lies over, and how far it reaches past them.
struct Span {
  int line = 0, from = 0, to = 0;           // the first and the last of them, among the line's atoms
  float x0 = 0, x1 = 0;                     // along the line
  float left = 0, right = 0;                // further than those
  float top = 0, bottom = 0;                // above the line's baseline
  float em = 0;
  bool starts = false, ends = false;        // nothing but white before them, and after
};

struct Link {
  int page = 0;
  Held obj{nullptr};               // as the page's list has it
  bool mark = false;               // no link, but a line or a colour over words
  fz_rect rect{};                  // in the page's own space
  std::vector<fz_quad> quads;      // its QuadPoints there, as four points in the order they are given
  std::vector<Span> spans;
  int slot = -1;                   // the line of the paragraph it starts in, when that is set anew
  // One that is broken over lines is several in the file, or one with as many
  // boxes. A mark is always one, on a page.
  bool many() const { return mark || quads.size() > 1; }
};

fz_rect boundsOf(const fz_quad& q) {
  fz_rect box = fz_make_rect(q.ul.x, q.ul.y, q.ul.x, q.ul.y);
  for (const fz_point& p : {q.ur, q.ll, q.lr}) box = fz_include_point_in_rect(box, p);
  return box;
}

std::vector<Link> linksOn(Doc& doc, int page) {
  fz_context* c = ctx();
  std::vector<Link> out;
  guard([&] {
    pdf_obj* annots = pdf_dict_get(c, pdf_lookup_page_obj(c, doc.pdf, page), PDF_NAME(Annots));
    for (int i = 0, n = pdf_array_len(c, annots); i < n; i++) {
      pdf_obj* obj = pdf_array_get(c, annots, i);
      pdf_obj* kind = pdf_dict_get(c, obj, PDF_NAME(Subtype));
      pdf_obj* points = pdf_dict_get(c, obj, PDF_NAME(QuadPoints));
      bool mark = false;
      for (pdf_obj* one : {PDF_NAME(Underline), PDF_NAME(StrikeOut), PDF_NAME(Squiggly), PDF_NAME(Highlight)})
        mark = mark || pdf_name_eq(c, kind, one);
      if (mark ? pdf_array_len(c, points) < 8 : !pdf_name_eq(c, kind, PDF_NAME(Link))) continue;
      out.emplace_back();
      out.back().page = page;
      out.back().obj = Held(pdf_keep_obj(c, obj));
      out.back().mark = mark;
      out.back().rect = pdf_dict_get_rect(c, obj, PDF_NAME(Rect));
      for (int k = 0, count = pdf_array_len(c, points); k + 7 < count; k += 8) {
        float v[8];
        for (int j = 0; j < 8; j++) v[j] = pdf_array_get_real(c, points, k + j);
        out.back().quads.push_back(
            fz_make_quad(v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7]));
      }
    }
  });
  return out;
}

// Finds the letters a link lies over: those whose middle is under it.
void findSpans(const PageModel& m, Link& link) {
  std::vector<fz_rect> boxes;
  for (const fz_quad& q : link.quads) boxes.push_back(fz_transform_rect(boundsOf(q), m.pageCtm));
  if (boxes.empty()) boxes.push_back(fz_transform_rect(link.rect, m.pageCtm));
  for (const fz_rect& box : boxes) {
    const size_t before = link.spans.size();
    for (size_t li = 0; li < m.lines.size(); li++) {
      const Line& line = m.lines[li];
      const fz_rect near = fz_expand_rect(fz_rect_from_quad(line.quad), 0.5f * line.em);
      if (fz_is_empty_rect(fz_intersect_rect(near, box))) continue;
      Span span;
      span.line = static_cast<int>(li);
      span.from = -1;
      span.em = line.em;
      float x = 0;
      bool inkBefore = false, inkAfter = false;
      for (size_t i = 0; i < line.atoms.size(); i++) {
        const LineAtom& atom = line.atoms[i];
        const float at = x;
        x += atom.w;
        if (atom.kind != LineAtom::G || atom.atom < 0 || atom.text == U" ") continue;
        const Run& run = m.runs[static_cast<size_t>(atom.run)];
        const float along = at + atom.w / 2, above = liftOf(run, line) + 0.25f * run.em;
        const fz_point mid = fz_make_point(line.origin.x + line.dir.x * along + line.up.x * above,
                                           line.origin.y + line.dir.y * along + line.up.y * above);
        if (!fz_is_point_inside_rect(mid, box)) {
          (span.from < 0 ? inkBefore : inkAfter) = true;
          continue;
        }
        if (span.from < 0) span.from = static_cast<int>(i), span.x0 = at;
        span.to = static_cast<int>(i);
        span.x1 = x;
        inkAfter = false;
      }
      if (span.from < 0) continue;
      span.starts = !inkBefore;
      span.ends = !inkAfter;
      link.spans.push_back(span);
    }
    // How it lies around them, when it is over one line alone.
    for (size_t i = before; i < link.spans.size(); i++) {
      Span& span = link.spans[i];
      const Line& line = m.lines[static_cast<size_t>(span.line)];
      span.left = span.right = 0.1f * line.em;
      span.top = 0.8f * line.em;
      span.bottom = -0.2f * line.em;
      if (link.spans.size() - before != 1) continue;
      const fz_point a = fz_make_point(box.x0 - line.origin.x, box.y0 - line.origin.y);
      const fz_point b = fz_make_point(box.x1 - line.origin.x, box.y1 - line.origin.y);
      span.left = span.x0 - std::min(dot(a, line.dir), dot(b, line.dir));
      span.right = std::max(dot(a, line.dir), dot(b, line.dir)) - span.x1;
      span.top = std::max(dot(a, line.up), dot(b, line.up));
      span.bottom = std::min(dot(a, line.up), dot(b, line.up));
    }
  }
}

// What becomes of a link.
struct Act {
  const Link* link = nullptr;
  bool copy = false;           // one more like it
  int page = -1;               // where it is then; -1: nowhere
  bool whole = false;          // it goes as it is, by
  fz_matrix seen = fz_identity;
  std::vector<fz_rect> boxes;  // else it lies over these, on the page as it is seen
};

// A piece of a link's words in one row, as the change leaves them.
struct Part {
  Moves::Row row;
  float x0 = 0, x1 = 0;         // along it
  float grown = 1;              // the size of its letters against what it was
  const Span* first = nullptr;  // what its first letters were of the link, and its last
  const Span* last = nullptr;
  std::vector<const Link*> of;  // the links that lay over some of them
  const Link* by = nullptr;     // the one that lies over them now
  int place = 0;                // where those first letters were among all of the link
};

class Links {
 public:
  Links(Doc& doc, const Moves& moves) : doc_(doc), moves_(moves) {}

  // What becomes of all links of the pages a change reaches.
  std::vector<Act> settle(std::vector<Link>& links) {
    acts_.clear();
    std::vector<const Link*> own;
    for (Link& link : links) {
      const auto m = modelOf(doc_, link.page);
      findSpans(*m, link);
      if (link.spans.empty()) {
        overPicture(*m, link);
        continue;
      }
      for (const Span& span : link.spans)
        if (const Moves::Own* line = moves_.own(link.page, span.line); line && link.slot < 0) link.slot = line->slot;
      if (link.slot >= 0)
        own.push_back(&link);
      else
        lay({&link});
    }
    // One that is broken over the end of a line is two in the file, or more.
    std::stable_sort(own.begin(), own.end(), [](const Link* a, const Link* b) {
      return a->slot != b->slot ? a->slot < b->slot : a->spans.front().from < b->spans.front().from;
    });
    std::vector<char> done(own.size(), 0);
    for (size_t i = 0; i < own.size(); i++) {
      if (done[i]) continue;
      std::vector<const Link*> one{own[i]};
      for (size_t k = i + 1; k < own.size(); k++)
        if (!done[k] && goesOn(*one.back(), *own[k])) one.push_back(own[k]), done[k] = 1;
      lay(one);
    }
    return acts_;
  }

 private:
  // Whether `b` is the rest of `a`, in the next line of the paragraph.
  bool goesOn(const Link& a, const Link& b) const {
    if (a.mark != b.mark) return false;
    const Span &last = a.spans.back(), &first = b.spans.front();
    const Moves::Own *from = moves_.own(a.page, last.line), *to = moves_.own(b.page, first.line);
    if (!from || !to || !last.ends || !first.starts || to->slot <= from->slot) return false;
    const Reading& reading = moves_.anew()->reading;
    for (int k = from->slot + 1; k < to->slot; k++)
      if (!blank(reading.model->lines[static_cast<size_t>(reading.get().lines[static_cast<size_t>(k)])])) return false;
    fz_context* c = ctx();
    bool same = false;
    guard([&] {
      auto alike = [&](pdf_obj* key) {
        return pdf_objcmp_resolve(c, pdf_dict_get(c, a.obj.get(), key), pdf_dict_get(c, b.obj.get(), key)) == 0;
      };
      if (!a.mark) {
        same = alike(PDF_NAME(A)) && alike(PDF_NAME(Dest));
        return;
      }
      // The rest of one that is broken by the end of a page says nothing of
      // its own (see `write`).
      same = alike(PDF_NAME(Subtype)) && alike(PDF_NAME(C)) && alike(PDF_NAME(CA)) && alike(PDF_NAME(T)) &&
             !pdf_dict_get(c, b.obj.get(), PDF_NAME(Popup)) && *pdf_dict_get_text_string(c, b.obj.get(), PDF_NAME(Contents)) == 0;
    });
    return same;
  }

  // Whether all letters under a link go the same way: which, and the rows of
  // the paragraph the first and the last of them stand in then.
  bool together(const Link& link, int* page, fz_point* by, int* firstRow, int* lastRow) const {
    const auto m = modelOf(doc_, link.page);
    bool any = false;
    for (const Span& span : link.spans) {
      const Line& line = m->lines[static_cast<size_t>(span.line)];
      Moves::Row row;
      float x0 = span.x0, x1 = span.x1;
      if (const Moves::Own* own = moves_.own(link.page, span.line)) {
        const int a = own->now[static_cast<size_t>(span.from)], z = own->now[static_cast<size_t>(span.to)];
        if (a < 0 || z < 0 || moves_.letter(a).row != moves_.letter(z).row) return false;
        row = moves_.row(moves_.letter(a).row);
        x0 = moves_.letter(a).x0;
        x1 = moves_.letter(z).x1;
        if (!any) *firstRow = moves_.letter(a).row;
        *lastRow = moves_.letter(z).row;
      } else {
        row = moves_.line(link.page, span.line);
      }
      if (row.page < 0 || std::fabs((x1 - x0) - (span.x1 - span.x0)) > 0.02f) return false;
      const fz_point from = fz_make_point(line.origin.x + line.dir.x * span.x0, line.origin.y + line.dir.y * span.x0);
      const fz_point to = row.of(x0, 0);
      const fz_point way = fz_make_point(to.x - from.x, to.y - from.y);
      if (any && (row.page != *page || std::fabs(way.x - by->x) > 0.05f || std::fabs(way.y - by->y) > 0.05f)) return false;
      any = true;
      *page = row.page;
      *by = way;
    }
    return any;
  }

  // Lays a link over its words again: it is several in the file when its
  // words were in several rows.
  void lay(const std::vector<const Link*>& one) {
    // Each goes as it is, when none of its words went to another row and no
    // two pieces came to stand in the same.
    std::vector<Act> asTheyAre;
    int before = -1;
    for (const Link* link : one) {
      Act act;
      act.link = link;
      act.whole = true;
      fz_point by{0, 0};
      int first = -1, last = -1;
      if (!together(*link, &act.page, &by, &first, &last) || (first >= 0 && first == before)) break;
      // Two marks that the end of a page kept apart are one again on the same.
      if (link->mark && !asTheyAre.empty() && asTheyAre.back().page == act.page && asTheyAre.back().link->page != link->page) break;
      before = last;
      act.seen = fz_translate(by.x, by.y);
      asTheyAre.push_back(act);
    }
    if (asTheyAre.size() == one.size()) {
      for (const Act& act : asTheyAre)
        if (act.page != act.link->page || std::fabs(act.seen.e) > 0.01f || std::fabs(act.seen.f) > 0.01f) acts_.push_back(act);
      return;
    }

    std::vector<Part> parts = partsOf(one);
    std::set<const Link*> used;
    // Marks take the pages in their order, so that what was said with the
    // first of them stays with the first words.
    if (one.front()->mark)
      for (size_t i = 0; i < parts.size(); i++) {
        if (i > 0 && parts[i].row.page == parts[i - 1].row.page)
          parts[i].by = parts[i - 1].by;
        else if (used.size() < one.size())
          parts[i].by = one[used.size()], used.insert(parts[i].by);
      }
    // Each piece is taken by the link that lay over its words, or by another
    // of them on its page, or by one more like it.
    for (const bool own : {true, false})
      for (Part& part : parts)
        for (const Link* link : one) {
          if (part.by || used.count(link) || link->page != part.row.page) continue;
          if (own && std::find(part.of.begin(), part.of.end(), link) == part.of.end()) continue;
          part.by = link;
          used.insert(link);
          // One with many boxes lies over all the pieces on its page.
          if (link->many())
            for (Part& other : parts)
              if (!other.by && other.row.page == link->page) other.by = link;
        }
    for (const Link* link : one) {
      if (used.count(link)) continue;
      const auto free = std::find_if(parts.begin(), parts.end(), [](const Part& part) { return !part.by; });
      if (free == parts.end()) break;
      free->by = link;
      used.insert(link);
      if (link->many())
        for (Part& other : parts)
          if (!other.by && other.row.page == free->row.page) other.by = link;
    }
    std::vector<const Link*> written;
    for (size_t i = 0; i < parts.size(); i++) {
      Part& part = parts[i];
      const bool copy = part.by == nullptr;
      if (copy) part.by = i > 0 ? parts[i - 1].by : one.front();
      const fz_rect box = boxOf(part, i == 0, i + 1 == parts.size());
      if (copy && part.by->many() && !acts_.empty() && acts_.back().link == part.by && acts_.back().copy &&
          acts_.back().page == part.row.page) {
        acts_.back().boxes.push_back(box);
        continue;
      }
      if (!copy && std::find(written.begin(), written.end(), part.by) != written.end()) {
        for (Act& act : acts_)
          if (act.link == part.by && !act.copy) act.boxes.push_back(box);
        continue;
      }
      if (!copy) written.push_back(part.by);
      if (!copy && !part.by->many() && part.by->page == part.row.page && same(*part.by, box)) continue;
      Act act;
      act.link = part.by;
      act.copy = copy;
      act.page = part.row.page;
      act.boxes = {box};
      acts_.push_back(std::move(act));
    }
    for (const Link* link : one)
      if (!used.count(link)) {
        Act gone;
        gone.link = link;
        acts_.push_back(gone);
      }
  }

  static bool in(const Anew::Name& name, const Link& link, const Span& span) {
    return name.page == link.page && name.line == span.line && name.atom >= span.from && name.atom <= span.to;
  }

  // The letters that are under them now, from the first of each stretch to
  // its last: with what was typed among them, and without words that stood
  // between two boxes of one link and were under neither.
  std::vector<std::pair<int, int>> stretchesOf(const std::vector<const Link*>& one, const std::vector<Anew::Span>& spans) const {
    std::vector<std::pair<int, int>> out;
    const std::pair<int, int> at = moves_.anew()->stretch(spans, false);
    bool open = false;
    for (int i = at.first; i >= 0 && i <= at.second; i++) {
      const Anew::Letter& letter = moves_.letter(i);
      bool under = false;
      for (const Link* link : one)
        for (const Span& span : link->spans) under = under || in(letter.name, *link, span) || in(letter.over, *link, span);
      if (under) {
        if (!open) out.push_back({i, i});
        open = true;
        out.back().second = i;
      } else if (letter.ink && (letter.name.page >= 0 || letter.over.page >= 0)) {
        open = false;
      }
    }
    return out;
  }

  std::vector<Part> partsOf(const std::vector<const Link*>& one) const {
    std::vector<Part> parts;
    std::vector<Anew::Span> spans;
    std::map<const Span*, int> places;
    for (const Link* link : one)
      for (const Span& span : link->spans) {
        const int place = static_cast<int>(places.size());
        places[&span] = place;
        if (const Moves::Own* own = moves_.own(link->page, span.line)) spans.push_back({own->line, span.from, span.to});
      }
    const std::vector<std::pair<int, int>> stretches = spans.empty() ? std::vector<std::pair<int, int>>{} : stretchesOf(one, spans);
    for (const std::pair<int, int>& at : stretches) {
      for (int i = at.first; i <= at.second;) {
        const int row = moves_.letter(i).row;
        int a = i, z = i;
        while (i <= at.second && moves_.letter(i).row == row) z = i++;
        while (a <= z && !moves_.letter(a).ink) a++;
        while (a <= z && !moves_.letter(z).ink) z--;
        if (a > z || moves_.row(row).page < 0) continue;
        Part part;
        part.row = moves_.row(row);
        part.x0 = moves_.letter(a).x0;
        part.x1 = moves_.letter(z).x1;
        for (int k = a; k <= z; k++) {
          const Anew::Letter& letter = moves_.letter(k);
          for (const Link* link : one)
            for (const Span& span : link->spans) {
              const bool own = in(letter.name, *link, span);
              if (!own && !in(letter.over, *link, span)) continue;
              if (!part.first) {
                part.first = &span;
                part.grown = grownFrom(link->page, own ? letter.name : letter.over, letter.em);
              }
              part.last = &span;
              if (part.of.empty() || part.of.back() != link) part.of.push_back(link);
            }
        }
        // One of typed words alone stands behind the one before it.
        part.place = part.first ? places[part.first] : parts.empty() ? 0 : parts.back().place;
        parts.push_back(std::move(part));
      }
    }
    for (const Link* link : one)
      for (const Span& span : link->spans) {
        if (moves_.own(link->page, span.line)) continue;
        Part part;
        part.row = moves_.line(link->page, span.line);
        if (part.row.page < 0) continue;
        part.x0 = span.x0;
        part.x1 = span.x1;
        part.first = part.last = &span;
        part.of = {link};
        part.place = places[&span];
        parts.push_back(std::move(part));
      }
    // In the order they are read, also where some are of another paragraph.
    std::stable_sort(parts.begin(), parts.end(), [](const Part& a, const Part& b) { return a.place < b.place; });
    return parts;
  }

  float grownFrom(int page, const Anew::Name& was, float em) const {
    const auto m = modelOf(doc_, page);
    const LineAtom& atom = m->lines[static_cast<size_t>(was.line)].atoms[static_cast<size_t>(was.atom)];
    const float then = atom.run >= 0 ? m->runs[static_cast<size_t>(atom.run)].em : 0;
    return then > 0 && em > 0 && std::fabs(em / then - 1) > 0.01f ? em / then : 1;
  }

  // As far around its words as the link was; where it is broken now, no
  // further than it takes.
  static fz_rect boxOf(const Part& part, bool starts, bool ends) {
    const Span& first = part.first ? *part.first : part.by->spans.front();
    const Span& last = part.last ? *part.last : first;
    const float left = starts ? first.left : std::min(first.left, 0.25f * first.em);
    const float right = ends ? last.right : std::min(last.right, 0.25f * last.em);
    const fz_point a = part.row.of(part.x0 - left, first.top * part.grown);
    const fz_point b = part.row.of(part.x1 + right, first.bottom * part.grown);
    return fz_make_rect(std::min(a.x, b.x), std::min(a.y, b.y), std::max(a.x, b.x), std::max(a.y, b.y));
  }

  bool same(const Link& link, const fz_rect& box) const {
    const fz_rect was = fz_transform_rect(link.rect, modelOf(doc_, link.page)->pageCtm);
    return std::fabs(was.x0 - box.x0) < 0.02f && std::fabs(was.x1 - box.x1) < 0.02f && std::fabs(was.y0 - box.y0) < 0.02f &&
           std::fabs(was.y1 - box.y1) < 0.02f;
  }

  // A link over a picture goes where that goes.
  void overPicture(const PageModel& m, const Link& link) {
    const fz_rect box = fz_transform_rect(link.rect, m.pageCtm);
    const fz_point mid = fz_make_point((box.x0 + box.x1) / 2, (box.y0 + box.y1) / 2);
    int found = -1;
    float least = 0;
    for (size_t i = 0; i < m.drawings.size(); i++) {
      const fz_rect own = fz_rect_from_quad(m.drawings[i].quad);
      const float area = (own.x1 - own.x0) * (own.y1 - own.y0);
      if (!fz_is_point_inside_rect(mid, own) || (found >= 0 && area >= least)) continue;
      found = static_cast<int>(i);
      least = area;
    }
    if (found < 0) return;
    Act act;
    act.link = &link;
    act.whole = true;
    if (moves_.drawing(link.page, found, &act.seen)) act.page = link.page;
    if (act.page < 0 || !fz_is_identity(act.seen)) acts_.push_back(act);
  }

  Doc& doc_;
  const Moves& moves_;
  std::vector<Act> acts_;
};

void putPoints(fz_context* c, pdf_obj* obj, const std::vector<fz_quad>& quads) {
  pdf_obj* points = pdf_dict_put_array(c, obj, PDF_NAME(QuadPoints), static_cast<int>(quads.size()) * 8);
  for (const fz_quad& q : quads)
    for (const fz_point* p : {&q.ul, &q.ur, &q.ll, &q.lr}) {
      pdf_array_push_real(c, points, p->x);
      pdf_array_push_real(c, points, p->y);
    }
}

fz_quad quadBy(const fz_quad& q, const fz_matrix& m) {
  return {fz_transform_point(q.ul, m), fz_transform_point(q.ur, m), fz_transform_point(q.ll, m), fz_transform_point(q.lr, m)};
}

// Draws marks of a page again, as long as their words are now.
void drawAgain(Doc& doc, int page, const std::vector<pdf_obj*>& marks) {
  fz_context* c = ctx();
  guard([&] {
    pdf_page* pg = nullptr;
    fz_var(pg);
    fz_try(c) {
      pg = pdf_load_page(c, doc.pdf, page);
      for (pdf_annot* annot = pdf_first_annot(c, pg); annot; annot = pdf_next_annot(c, annot)) {
        bool its = false;
        for (pdf_obj* mark : marks) its = its || pdf_resolve_indirect_chain(c, pdf_annot_obj(c, annot)) == pdf_resolve_indirect_chain(c, mark);
        if (!its) continue;
        pdf_annot_request_resynthesis(c, annot);
        pdf_update_annot(c, annot);
      }
    }
    fz_always(c) fz_drop_page(c, &pg->super);
    fz_catch(c) fz_rethrow(c);
  });
}

void write(Doc& doc, const std::vector<Act>& acts) {
  if (acts.empty()) return;
  fz_context* c = ctx();
  std::map<int, std::vector<pdf_obj*>> drawn;  // marks to draw again, by page
  std::vector<Held> held;                      // so that they last until then
  std::vector<int> group;
  std::set<int> pages;
  for (const Act& act : acts) {
    pages.insert(act.link->page);
    if (act.page >= 0) pages.insert(act.page);
  }
  const std::map<int, Held> refs = refsOf(doc, pages);
  std::map<int, int> ahead;  // how many came to a page from those before it
  for (const Act& act : acts) {
    const Link& link = *act.link;
    pdf_obj* const from = refs.at(link.page).get();
    if (act.page < 0) {
      guard([&] {
        pdf_obj* annots = pdf_dict_get(c, from, PDF_NAME(Annots));
        const int at = pdf_array_find(c, annots, link.obj.get());
        if (at >= 0) pdf_array_delete(c, annots, at);
        if (link.mark) takeAlong(c, link.obj.get(), from, nullptr, group);
      });
      continue;
    }
    // Where it lies then, in the page's own space.
    const fz_matrix there = fz_invert_matrix(modelOf(doc, act.page)->pageCtm);
    fz_rect rect = fz_empty_rect;
    std::vector<fz_quad> quads;
    if (act.whole) {
      const fz_matrix by = fz_concat(fz_concat(modelOf(doc, link.page)->pageCtm, act.seen), there);
      rect = fz_transform_rect(link.rect, by);
      for (const fz_quad& q : link.quads) quads.push_back(quadBy(q, by));
    } else {
      for (size_t i = 0; i < act.boxes.size(); i++) {
        const fz_rect box = fz_transform_rect(act.boxes[i], there);
        rect = i == 0 ? box : fz_union_rect(rect, box);
        if (link.quads.empty()) continue;
        if (link.mark) {
          // Its corners as readers expect them: over the words from left to
          // right, then under them.
          const fz_rect& own = act.boxes[i];
          quads.push_back(quadBy({{own.x0, own.y0}, {own.x1, own.y0}, {own.x0, own.y1}, {own.x1, own.y1}}, there));
          continue;
        }
        // Its corners in the order they were in.
        const fz_quad& like = link.quads.front();
        const fz_rect was = boundsOf(like);
        const float w = std::max(was.x1 - was.x0, 0.01f), h = std::max(was.y1 - was.y0, 0.01f);
        quads.push_back(quadBy(like, fz_concat(fz_translate(-was.x0, -was.y0),
                                               fz_pre_scale(fz_translate(box.x0, box.y0), (box.x1 - box.x0) / w, (box.y1 - box.y0) / h))));
      }
    }
    pdf_obj* const to = refs.at(act.page).get();
    const bool sooner = link.page < act.page, again = link.mark && !act.whole;
    int& came = ahead[act.page];
    pdf_obj* now = nullptr;
    guard([&] {
      pdf_obj *twin = nullptr, *made = nullptr;
      fz_var(twin);
      fz_var(made);
      fz_try(c) {
        pdf_obj* obj = link.obj.get();
        const bool moves = act.page != link.page;
        if (act.copy || (moves && !pdf_is_indirect(c, obj))) {
          twin = pdf_deep_copy_obj(c, pdf_resolve_indirect_chain(c, obj));
          // What a comment says is said once.
          if (act.copy)
            for (pdf_obj* key : {PDF_NAME(NM), PDF_NAME(StructParent), PDF_NAME(Popup), PDF_NAME(Contents), PDF_NAME(RC), PDF_NAME(IRT), PDF_NAME(RT)})
              pdf_dict_del(c, twin, key);
          obj = made = pdf_add_object(c, doc.pdf, twin);
        }
        pdf_dict_put_rect(c, obj, PDF_NAME(Rect), rect);
        if (!quads.empty()) putPoints(c, obj, quads);
        if (again) {
          pdf_dict_del(c, obj, PDF_NAME(AP));
          now = pdf_keep_obj(c, obj);
        }
        // One that is copied may have gone to another page before.
        if ((moves || act.copy) && pdf_dict_get(c, obj, PDF_NAME(P))) pdf_dict_put(c, obj, PDF_NAME(P), to);
        pdf_obj* annots = pdf_dict_get(c, from, PDF_NAME(Annots));
        const int at = pdf_array_find(c, annots, link.obj.get());
        if (moves && !act.copy && at >= 0) pdf_array_delete(c, annots, at);
        if (moves) {
          annots = pdf_dict_get(c, to, PDF_NAME(Annots));
          if (!pdf_is_array(c, annots)) annots = pdf_dict_put_array(c, to, PDF_NAME(Annots), 4);
          if (sooner)
            pdf_array_insert(c, annots, obj, came++);
          else
            pdf_array_push(c, annots, obj);
        } else if (act.copy) {
          pdf_array_insert(c, annots, obj, at + 1);
        }
        if (link.mark && moves && !act.copy) takeAlong(c, link.obj.get(), from, to, group);
      }
      fz_always(c) {
        pdf_drop_obj(c, made);
        pdf_drop_obj(c, twin);
      }
      fz_catch(c) fz_rethrow(c);
    });
    if (!now) continue;
    held.emplace_back(now);
    drawn[act.page].push_back(now);
  }
  for (const auto& page : drawn) drawAgain(doc, page.first, page.second);
}

// ----------------------------------------------- the places led to ----

// The way to an object while it is looked for. Plain data: MuPDF may leave
// the code that has it by longjmp.
struct Way {
  int num = 0, steps = 0;
  const char* key[6];
  int index[6];
  pdf_obj* obj = nullptr;
};

Way into(fz_context* c, Way way, const char* key, int index, pdf_obj* obj) {
  if (pdf_is_indirect(c, obj)) {
    way.num = pdf_to_num(c, obj);
    way.steps = 0;
  } else if (way.steps < 6) {
    way.key[way.steps] = key;
    way.index[way.steps++] = index;
  } else {
    obj = nullptr;
  }
  way.obj = obj;
  return way;
}
Way into(fz_context* c, const Way& way, const char* key) { return into(c, way, key, -1, pdf_dict_gets(c, way.obj, key)); }
Way into(fz_context* c, const Way& way, int index) { return into(c, way, nullptr, index, pdf_array_get(c, way.obj, index)); }

// Which number of such an array is the height it leads to; 0: none is given.
int heightIn(fz_context* c, pdf_obj* place) {
  pdf_obj* kind = pdf_array_get(c, place, 1);
  const int at = pdf_name_eq(c, kind, PDF_NAME(XYZ))                                                 ? 3
                 : pdf_name_eq(c, kind, PDF_NAME(FitH)) || pdf_name_eq(c, kind, PDF_NAME(FitBH)) ? 2
                 : pdf_name_eq(c, kind, PDF_NAME(FitR))                                              ? 5
                                                                                                     : 0;
  return at > 0 && pdf_is_number(c, pdf_array_get(c, place, at)) ? at : 0;
}

void addSpot(fz_context* c, Way way, std::vector<Leads::Spot>& out) {
  if (pdf_is_dict(c, way.obj)) way = into(c, way, "D");
  if (way.num <= 0 || !pdf_is_array(c, way.obj) || heightIn(c, way.obj) == 0) return;
  Leads::Spot spot;
  spot.num = way.num;
  for (int i = 0; i < way.steps; i++) spot.path.push_back({way.key[i] ? way.key[i] : "", way.index[i]});
  out.push_back(std::move(spot));
}

// What an entry of the contents or a link leads to, when it says so itself.
void addOwn(fz_context* c, const Way& item, std::vector<Leads::Spot>& out) {
  addSpot(c, into(c, item, "Dest"), out);
  const Way action = into(c, item, "A");
  if (pdf_name_eq(c, pdf_dict_get(c, action.obj, PDF_NAME(S)), PDF_NAME(GoTo))) addSpot(c, into(c, action, "D"), out);
}

void addNames(fz_context* c, const Way& node, int depth, int* left, std::vector<Leads::Spot>& out) {
  if (depth > 32 || --*left < 0) return;
  const Way kids = into(c, node, "Kids"), names = into(c, node, "Names");
  for (int i = 0, n = pdf_array_len(c, kids.obj); i < n; i++) addNames(c, into(c, kids, i), depth + 1, left, out);
  for (int i = 0, n = pdf_array_len(c, names.obj); i + 1 < n; i += 2) {
    // LaTeX names each page so: that one is the page's, whatever is on it.
    if (std::strncmp(pdf_to_str_buf(c, pdf_array_get(c, names.obj, i)), "page.", 5) == 0) continue;
    addSpot(c, into(c, names, i + 1), out);
  }
}

void addContents(fz_context* c, Way item, int depth, int* left, std::vector<Leads::Spot>& out) {
  for (; pdf_is_dict(c, item.obj) && --*left >= 0; item = into(c, item, "Next")) {
    addOwn(c, item, out);
    if (depth < 32) addContents(c, into(c, item, "First"), depth + 1, left, out);
  }
}

void addLinks(fz_context* c, pdf_document* pdf, int page, std::vector<Leads::Spot>& out) {
  Way at;
  at.obj = pdf_lookup_page_obj(c, pdf, page);
  at.num = pdf_is_indirect(c, at.obj) ? pdf_to_num(c, at.obj) : 0;
  const Way annots = into(c, at, "Annots");
  for (int i = 0, n = pdf_array_len(c, annots.obj); i < n; i++) {
    const Way annot = into(c, annots, i);
    if (pdf_name_eq(c, pdf_dict_get(c, annot.obj, PDF_NAME(Subtype)), PDF_NAME(Link))) addOwn(c, annot, out);
  }
}

const Leads& leadsOf(Doc& doc) {
  fz_context* c = ctx();
  if (!doc.leads) doc.leads = std::make_shared<Leads>();
  Leads& leads = *doc.leads;
  int count = 0;
  guard([&] { count = pdf_count_pages(c, doc.pdf); });
  if (!leads.read) {
    leads.read = true;
    // A file may be damaged: what can be read of it is.
    auto part = [&](auto&& add) {
      try {
        guard(add);
      } catch (const Error&) {
      }
    };
    int left = 200000;
    part([&] {
      const Way root = into(c, Way{}, "Root", -1, pdf_dict_get(c, pdf_trailer(c, doc.pdf), PDF_NAME(Root)));
      addNames(c, into(c, into(c, root, "Names"), "Dests"), 0, &left, leads.fixed);
    });
    part([&] {
      const Way root = into(c, Way{}, "Root", -1, pdf_dict_get(c, pdf_trailer(c, doc.pdf), PDF_NAME(Root)));
      const Way old = into(c, root, "Dests");
      for (int i = 0, n = pdf_dict_len(c, old.obj); i < n; i++) {
        const char* name = pdf_to_name(c, pdf_dict_get_key(c, old.obj, i));
        if (std::strncmp(name, "page.", 5) != 0) addSpot(c, into(c, old, name), leads.fixed);
      }
    });
    part([&] {
      const Way root = into(c, Way{}, "Root", -1, pdf_dict_get(c, pdf_trailer(c, doc.pdf), PDF_NAME(Root)));
      addContents(c, into(c, into(c, root, "Outlines"), "First"), 0, &left, leads.fixed);
    });
  }
  for (int page = 0; page < count; page++) {
    if (leads.links.count(page)) continue;
    std::vector<Leads::Spot>& own = leads.links[page];
    try {
      guard([&] { addLinks(c, doc.pdf, page, own); });
    } catch (const Error&) {
    }
  }
  return leads;
}

// A place that something leads to, on a page the change reaches.
struct Target {
  Held array{nullptr};
  int page = 0;
  int top = 0;  // which of its numbers is the height
  float x = 0, y = 0;
  bool wide = false;  // no place along the line is given
};

// What a place may lead to: a line of words, or a picture.
struct Thing {
  int line = -1, drawing = -1;  // in the model of its page
  float x0 = 0, x1 = 0;
  float y = 0;                  // its baseline, or its top edge
  float em = 0;                 // of a line
};

Thing thingOf(const Line& line, int number, fz_point at) { return {number, -1, at.x, at.x + line.x1, at.y, line.em}; }
Thing thingOf(const fz_rect& box, int number) { return {-1, number, box.x0, box.x1, box.y0, 0}; }

std::vector<Thing> thingsOn(const PageModel& m) {
  std::vector<Thing> out;
  for (size_t i = 0; i < m.lines.size(); i++)
    if (!blank(m.lines[i]) && upright(m.lines[i])) out.push_back(thingOf(m.lines[i], static_cast<int>(i), m.lines[i].origin));
  for (size_t i = 0; i < m.drawings.size(); i++)
    out.push_back(thingOf(fz_rect_from_quad(m.drawings[i].quad), static_cast<int>(i)));
  return out;
}

// What stands next under a place: a line whose middle is not over it, or a
// picture. Null when there is nothing near: then it leads to a place on the
// page and to no words.
const Thing* underOf(const std::vector<Thing>& things, fz_point at, bool wide) {
  const Thing* out = nullptr;
  float best = 1e9f;
  for (const Thing& thing : things) {
    const bool words = thing.drawing < 0;
    const float down = thing.y - 0.3f * thing.em - at.y;
    if (down < (words ? 0.0f : -3.0f) || down > (words ? std::max(20.0f, 3.1f * thing.em) : 36.0f)) continue;
    const float aside = wide ? 0.0f : at.x < thing.x0 ? 0.1f * (thing.x0 - at.x) : std::max(0.0f, at.x - thing.x1);
    const float rank = std::max(0.0f, down) + aside;
    if (rank < best) best = rank, out = &thing;
  }
  return out;
}

bool inked(const LineAtom& atom) { return atom.kind == LineAtom::G && atom.text != U" "; }

float firstInk(const Line& line) {
  float x = 0;
  for (const LineAtom& atom : line.atoms) {
    if (inked(atom)) break;
    x += atom.w;
  }
  return x;
}

// Which way the words go that stand under a place, by the one next to it.
bool wordsGo(const Moves& moves, const PageModel& m, int number, float x, int* page, fz_point* by) {
  const Line& line = m.lines[static_cast<size_t>(number)];
  const Moves::Own* own = moves.own(m.page, number);
  if (!own) {
    const Moves::Row row = moves.line(m.page, number);
    if (row.page < 0) return false;
    *page = row.page;
    *by = fz_make_point(row.at.x - line.origin.x, row.at.y - line.origin.y);
    return true;
  }
  auto to = [&](int index, float from) {
    const Anew::Letter& letter = moves.letter(index);
    const Moves::Row& row = moves.row(letter.row);
    const fz_point now = row.of(letter.x0, 0);
    *page = row.page;
    *by = fz_make_point(now.x - from, now.y - line.origin.y);
    return row.page >= 0;
  };
  // What leads to the start of a paragraph leads there, whatever words it
  // starts with now.
  const float starts = line.origin.x + firstInk(line);
  if (own->slot == 0 && x < starts + 0.1f * line.em) {
    const std::vector<Anew::Letter>& letters = moves.anew()->letters;
    const auto first = std::find_if(letters.begin(), letters.end(), [](const Anew::Letter& letter) { return letter.ink; });
    return first != letters.end() && to(static_cast<int>(first - letters.begin()), starts);
  }
  const Reading& reading = moves.anew()->reading;
  const std::vector<int>& lines = reading.get().lines;
  for (size_t k = static_cast<size_t>(own->slot); k < lines.size(); k++) {
    const Line& next = reading.model->lines[static_cast<size_t>(lines[k])];
    const Moves::Own* there = moves.own(reading.page(lines[k]), reading.number(lines[k]));
    float along = 0;
    for (size_t i = 0; i < next.atoms.size(); i++) {
      const float from = along;
      along += next.atoms[i].w;
      if (!inked(next.atoms[i]) || there->now[i] < 0) continue;
      if (there != own) return to(there->now[i], starts);
      if (line.origin.x + along > x + 0.1f * line.em) return to(there->now[i], line.origin.x + from);
    }
  }
  return false;
}

// The lines and the pictures as the change leaves them, by page.
std::map<int, std::vector<Thing>> thingsAfter(Doc& doc, const Changes& changes, const Moves& moves) {
  std::map<int, std::vector<Thing>> out;
  for (const auto& entry : changes) {
    const auto m = modelOf(doc, entry.first);
    for (size_t i = 0; i < m->lines.size(); i++) {
      const Line& line = m->lines[i];
      const int number = static_cast<int>(i);
      if (blank(line) || !upright(line) || moves.own(entry.first, number)) continue;
      const Moves::Row row = moves.line(entry.first, number);
      if (row.page >= 0) out[row.page].push_back(thingOf(line, number, row.at));
    }
    for (size_t i = 0; i < m->drawings.size(); i++) {
      fz_matrix by;
      const int number = static_cast<int>(i);
      if (moves.drawing(entry.first, number, &by))
        out[entry.first].push_back(thingOf(fz_transform_rect(fz_rect_from_quad(m->drawings[i].quad), by), number));
    }
  }
  if (!moves.anew()) return out;
  const std::vector<Anew::Letter>& letters = moves.anew()->letters;
  for (size_t i = 0; i < letters.size();) {
    const int row = letters[i].row;
    Thing words;
    bool any = false;
    for (; i < letters.size() && letters[i].row == row; i++) {
      if (!letters[i].ink) continue;
      if (!any) words.x0 = letters[i].x0;
      any = true;
      words.x1 = letters[i].x1;
      words.em = std::max(words.em, letters[i].em);
    }
    const Moves::Row& at = moves.row(row);
    if (!any || at.page < 0) continue;
    words.x0 += at.at.x;
    words.x1 += at.at.x;
    words.y = at.at.y;
    words.line = 0;
    out[at.page].push_back(words);
  }
  return out;
}

// What a place leads to may come to stand closer under other words than the
// place was over it: then it would lead to those. How much lower it has to be.
float lower(const std::vector<Thing>& things, fz_point at, bool wide, const Thing& own) {
  const float top = own.y - 0.8f * own.em;
  float y = at.y;
  for (int round = 0; round < 3 && y < top; round++) {
    const Thing* first = underOf(things, fz_make_point(at.x, y), wide);
    if (!first || first->y > own.y - 0.5f) break;
    const float next = std::min(top, std::max(first->y, top - 0.35f * own.em));
    if (next <= y) break;
    y = next;
  }
  return y - at.y;
}

bool carryLeads(Doc& doc, const Changes& changes, const Moves& moves) {
  fz_context* c = ctx();
  const Leads& leads = leadsOf(doc);
  std::map<int, int> pages;  // of the change, by the number of their object
  for (const auto& entry : changes)
    guard([&] { pages[pdf_to_num(c, pdf_lookup_page_obj(c, doc.pdf, entry.first))] = entry.first; });

  std::vector<Target> targets;
  std::set<pdf_obj*> seen;
  auto read = [&](const Leads::Spot& spot) {
    pdf_obj *top = nullptr, *at = nullptr;
    guard([&] { top = pdf_load_object(c, doc.pdf, spot.num); });
    const Held whole(top);
    Target target;
    fz_point own{0, 0};
    guard([&] {
      at = top;
      for (const Leads::Spot::Step& step : spot.path) at = step.index < 0 ? pdf_dict_gets(c, at, step.key.c_str()) : pdf_array_get(c, at, step.index);
      at = pdf_resolve_indirect_chain(c, at);
      pdf_obj* first = pdf_array_get(c, at, 0);
      target.page = -1;
      if (pdf_is_indirect(c, first)) {
        const auto found = pages.find(pdf_to_num(c, first));
        if (found != pages.end()) target.page = found->second;
      } else if (pdf_is_int(c, first) && changes.count(pdf_to_int(c, first))) {
        target.page = pdf_to_int(c, first);
      }
      if (target.page < 0) return;
      target.top = heightIn(c, at);
      target.wide = target.top == 2 || !pdf_is_number(c, pdf_array_get(c, at, 2));
      own = fz_make_point(target.wide ? 0 : pdf_array_get_real(c, at, 2), pdf_array_get_real(c, at, target.top));
      target.array = Held(pdf_keep_obj(c, at));
    });
    if (target.page < 0 || target.top == 0 || !seen.insert(at).second) return;
    own = fz_transform_point(own, modelOf(doc, target.page)->pageCtm);
    target.x = own.x;
    target.y = own.y;
    targets.push_back(std::move(target));
  };
  // One that cannot be read leads nowhere.
  auto look = [&](const Leads::Spot& spot) {
    try {
      read(spot);
    } catch (const Error&) {
    }
  };
  for (const Leads::Spot& spot : leads.fixed) look(spot);
  for (const auto& page : leads.links)
    for (const Leads::Spot& spot : page.second) look(spot);

  struct Shift {
    const Target* target;
    int page;
    fz_point by;
  };
  std::vector<Shift> shifts;
  std::set<int> to;
  std::map<int, std::vector<Thing>> before, after;
  for (const Target& target : targets) {
    const auto m = modelOf(doc, target.page);
    // A page that lies on its side has its heights along the lines.
    if (std::fabs(m->pageCtm.b) > 0.01f && target.top != 3) continue;
    const auto things = before.find(target.page);
    const fz_point at = fz_make_point(target.x, target.y);
    const Thing* under = underOf(things != before.end() ? things->second : before[target.page] = thingsOn(*m), at, target.wide);
    if (!under) continue;
    Shift shift{&target, target.page, {0, 0}};
    if (under->line >= 0) {
      if (!wordsGo(moves, *m, under->line, target.wide ? -1e9f : target.x, &shift.page, &shift.by)) continue;
    } else {
      fz_matrix by;
      if (!moves.drawing(target.page, under->drawing, &by)) continue;
      const fz_rect box = fz_rect_from_quad(m->drawings[static_cast<size_t>(under->drawing)].quad);
      const fz_point corner = fz_make_point(box.x0, box.y0), now = fz_transform_point(corner, by);
      shift.by = fz_make_point(now.x - corner.x, now.y - corner.y);
    }
    if (after.empty()) after = thingsAfter(doc, changes, moves);
    Thing own = *under;
    own.y += shift.by.y;
    shift.by.y += lower(after[shift.page], fz_make_point(at.x + shift.by.x, at.y + shift.by.y), target.wide, own);
    if (shift.page == target.page && std::fabs(shift.by.x) < 0.01f && std::fabs(shift.by.y) < 0.01f) continue;
    to.insert(shift.page);
    shifts.push_back(shift);
  }
  if (shifts.empty()) return false;
  const std::map<int, Held> refs = refsOf(doc, to);
  for (const Shift& shift : shifts) {
    const fz_matrix here = modelOf(doc, shift.target->page)->pageCtm;
    const fz_matrix by = fz_concat(fz_concat(here, fz_translate(shift.by.x, shift.by.y)), fz_invert_matrix(modelOf(doc, shift.page)->pageCtm));
    pdf_obj* const at = shift.target->array.get();
    pdf_obj* const page = refs.at(shift.page).get();
    const int top = shift.target->top;
    const bool goes = shift.page != shift.target->page, side = !shift.target->wide;
    guard([&] {
      if (goes) pdf_array_put(c, at, 0, page);
      const fz_point was = fz_make_point(side ? pdf_array_get_real(c, at, 2) : 0, pdf_array_get_real(c, at, top));
      const fz_point now = fz_transform_point(was, by);
      if (side && std::fabs(now.x - was.x) > 0.005f) pdf_array_put_real(c, at, 2, now.x);
      pdf_array_put_real(c, at, top, now.y);
      if (top != 5) return;
      const fz_point low = fz_transform_point(fz_make_point(pdf_array_get_real(c, at, 4), pdf_array_get_real(c, at, 3)), by);
      pdf_array_put_real(c, at, 3, low.y);
      pdf_array_put_real(c, at, 4, low.x);
    });
  }
  return true;
}

// The notes of a page.
std::vector<Link> notesOn(Doc& doc, int page) {
  fz_context* c = ctx();
  std::vector<Link> out;
  guard([&] {
    pdf_obj* const annots = pdf_dict_get(c, pdf_lookup_page_obj(c, doc.pdf, page), PDF_NAME(Annots));
    for (int i = 0, n = pdf_array_len(c, annots); i < n; i++) {
      pdf_obj* const obj = pdf_array_get(c, annots, i);
      if (!pdf_name_eq(c, pdf_dict_get(c, obj, PDF_NAME(Subtype)), PDF_NAME(Text))) continue;
      if (pdf_is_dict(c, pdf_dict_get(c, obj, PDF_NAME(IRT)))) continue;  // it goes with what it answers
      out.emplace_back();
      out.back().page = page;
      out.back().obj = Held(pdf_keep_obj(c, obj));
      out.back().mark = true;
      out.back().rect = pdf_dict_get_rect(c, obj, PDF_NAME(Rect));
    }
  });
  return out;
}

// Where a note at `box` goes: with the nearest line whose height it is at, or
// with the picture it is on. False when it stays, also where those go from the
// file: what was noted is kept.
bool besideOf(const Moves& moves, const PageModel& m, const fz_rect& box, int* page, fz_matrix* seen) {
  const fz_point mid = fz_make_point((box.x0 + box.x1) / 2, (box.y0 + box.y1) / 2);
  int near = -1;
  float away = 1e9f;
  for (size_t i = 0; i < m.lines.size(); i++) {
    const Line& line = m.lines[i];
    if (blank(line) || !upright(line)) continue;
    const fz_rect own = fz_rect_from_quad(line.quad);
    const float down = std::max(0.0f, std::max(own.y0 - mid.y, mid.y - own.y1));
    if (down > line.em) continue;
    const float far = std::max(0.0f, std::max(own.x0 - mid.x, mid.x - own.x1)) + 20 * down;
    if (far < away) away = far, near = static_cast<int>(i);
  }
  fz_point by{0, 0};
  if (near >= 0) {
    if (!wordsGo(moves, m, near, -1e9f, page, &by)) return false;
    *seen = fz_translate(by.x, by.y);
  } else {
    int on = -1;
    for (size_t i = 0; i < m.drawings.size() && on < 0; i++)
      if (fz_is_point_inside_rect(mid, fz_rect_from_quad(m.drawings[i].quad))) on = static_cast<int>(i);
    fz_matrix to;
    if (on < 0 || !moves.drawing(m.page, on, &to)) return false;
    // The icon keeps its size.
    const fz_rect was = fz_rect_from_quad(m.drawings[static_cast<size_t>(on)].quad);
    const fz_point corner = fz_transform_point_xy(was.x0, was.y0, to);
    *page = m.page;
    *seen = fz_translate(corner.x - was.x0, corner.y - was.y0);
  }
  return *page != m.page || std::fabs(seen->e) > 0.01f || std::fabs(seen->f) > 0.01f;
}

}  // namespace

void carryLinks(Doc& doc, const Changes& changes, const Anew* anew, const Flow* flow) {
  const Moves moves(doc, changes, anew, flow);
  if (carryLeads(doc, changes, moves)) doc.running.leads = doc.led = true;
  std::vector<Link> links, notes;
  for (const auto& entry : changes) {
    for (Link& link : linksOn(doc, entry.first)) links.push_back(std::move(link));
    for (Link& note : notesOn(doc, entry.first)) notes.push_back(std::move(note));
  }
  if (links.empty() && notes.empty()) return;
  std::vector<Act> acts = Links(doc, moves).settle(links);
  // A note is beside a line, or on a picture, and goes where that goes.
  for (const Link& note : notes) {
    const auto m = modelOf(doc, note.page);
    Act act;
    act.link = &note;
    act.whole = true;
    if (besideOf(moves, *m, fz_transform_rect(note.rect, m->pageCtm), &act.page, &act.seen)) acts.push_back(act);
  }
  write(doc, acts);
}

// ----------------------------------------- links the person puts there ----

namespace {

// An address as a PDF keeps it: letters every reader has. The others, and
// what an address cannot hold, are written as %XX.
std::string addressOf(const std::string& text) {
  size_t from = 0, to = text.size();
  auto blank = [](char ch) { return static_cast<unsigned char>(ch) <= 32; };
  while (from < to && blank(text[from])) from++;
  while (to > from && blank(text[to - 1])) to--;
  std::string out;
  for (size_t i = from; i < to; i++) {
    const unsigned char ch = static_cast<unsigned char>(text[i]);
    if (ch > 32 && ch < 127 && ch != '"' && ch != '<' && ch != '>') {
      out += text[i];
      continue;
    }
    char code[4];
    std::snprintf(code, sizeof code, "%%%02X", ch);
    out += code;
  }
  if (out.empty()) throw Error("bad-request", "A link needs an address.");
  if (out.size() > 2000) throw Error("bad-request", "That address is too long for a link.");
  return out;
}

// The link of a page that is number `index` in its list of annotations.
pdf_obj* linkAt(fz_context* c, Doc& doc, int page, int index) {
  pdf_obj* const annots = pdf_dict_get(c, pdf_lookup_page_obj(c, doc.pdf, page), PDF_NAME(Annots));
  pdf_obj* const obj = index >= 0 ? pdf_array_get(c, annots, index) : nullptr;
  return pdf_name_eq(c, pdf_dict_get(c, obj, PDF_NAME(Subtype)), PDF_NAME(Link)) ? obj : nullptr;
}

struct LinkPart {
  int page = 0;
  std::vector<fz_rect> boxes;  // as the page is seen
};

int pageIn(Doc& doc, const json& item) {
  json asked = {{"page", item.value("page", -1)}};
  const int page = pageOf(doc, asked);
  if (item.contains("revision")) asked["revision"] = item["revision"];
  checkRevision(doc, page, asked);
  return page;
}

}  // namespace

// Puts links on pages, changes where some lead, or takes some off, as one
// step: {parts: [{page, boxes}], change: [{page, link}], drop: [{page, link}],
// uri | to: {page, y}}. A link over several lines is one with a box for each.
// `link` is the number linksOf tells.
json editLinks(Doc& doc, const json& request) {
  fz_context* c = ctx();
  std::vector<LinkPart> parts;
  std::vector<std::pair<int, int>> change, drop;
  const json none = json::array();
  for (const json& item : request.value("parts", none)) {
    LinkPart part;
    part.page = pageIn(doc, item);
    const fz_rect& paper = modelOf(doc, part.page)->bounds;
    for (const json& b : item.value("boxes", none)) {
      if (!b.is_array() || b.size() != 4) throw Error("bad-request", "A box is left, top, right, bottom.");
      const fz_rect box = fz_intersect_rect(
          fz_make_rect(b[0].get<float>(), b[1].get<float>(), b[2].get<float>(), b[3].get<float>()), paper);
      if (box.x1 - box.x0 >= 0.5f && box.y1 - box.y0 >= 0.5f) part.boxes.push_back(box);
    }
    if (!part.boxes.empty()) parts.push_back(std::move(part));
  }
  for (const json& item : request.value("change", none)) change.emplace_back(pageIn(doc, item), item.value("link", -1));
  for (const json& item : request.value("drop", none)) drop.emplace_back(pageIn(doc, item), item.value("link", -1));
  if (parts.empty() && change.empty() && drop.empty()) throw Error("no-item", "There is nothing there to link.");
  for (const auto* list : {&change, &drop})
    for (const auto& one : *list) {
      bool there = false;
      guard([&] { there = linkAt(c, doc, one.first, one.second) != nullptr; });
      if (!there) throw Error("no-item", "There is no such link on the page.");
    }

  std::string uri;
  int to = -1;
  fz_point spot{0, 0};
  if (!parts.empty() || !change.empty()) {
    if (request.contains("to") && request["to"].is_object()) {
      to = pageOf(doc, request["to"]);
      const auto model = modelOf(doc, to);
      const float y = std::clamp(request["to"].value("y", model->bounds.y0), model->bounds.y0, model->bounds.y1);
      spot = fz_transform_point_xy(model->bounds.x0, y, fz_invert_matrix(model->pageCtm));
    } else {
      uri = addressOf(request.value("uri", ""));
    }
  }

  std::set<int> pages;
  for (const LinkPart& part : parts) pages.insert(part.page);
  for (const auto& one : change) pages.insert(one.first);
  for (const auto& one : drop) pages.insert(one.first);
  std::set<int> named = pages;
  if (to >= 0) named.insert(to);
  const char* const title = parts.empty() ? (change.empty() ? "Remove link" : "Change link") : "Add link";
  operation(doc, title, [&] {
    const std::map<int, Held> refs = refsOf(doc, named);
    // Where one leads: both ways a PDF has to say it, only one of them there.
    auto aim = [&](pdf_obj* obj) {
      for (const char* key : {"A", "Dest", "PA"}) pdf_dict_dels(c, obj, key);
      if (to < 0) {
        pdf_obj* const action = pdf_dict_put_dict(c, obj, PDF_NAME(A), 3);
        pdf_dict_put(c, action, PDF_NAME(S), PDF_NAME(URI));
        pdf_dict_put_string(c, action, PDF_NAME(URI), uri.c_str(), uri.size());
        return;
      }
      pdf_obj* const place = pdf_dict_put_array(c, obj, PDF_NAME(Dest), 5);
      pdf_array_push(c, place, refs.at(to).get());
      pdf_array_push(c, place, PDF_NAME(XYZ));
      pdf_array_push(c, place, PDF_NULL);
      pdf_array_push_real(c, place, spot.y);
      pdf_array_push(c, place, PDF_NULL);
    };
    for (const auto& one : change)
      guard([&] { aim(linkAt(c, doc, one.first, one.second)); });
    // From the last on, so that the numbers of those before stay.
    std::sort(drop.rbegin(), drop.rend());
    drop.erase(std::unique(drop.begin(), drop.end()), drop.end());
    for (const auto& one : drop)
      guard([&] { pdf_array_delete(c, pdf_dict_get(c, refs.at(one.first).get(), PDF_NAME(Annots)), one.second); });
    for (const LinkPart& part : parts) {
      const fz_matrix back = fz_invert_matrix(modelOf(doc, part.page)->pageCtm);
      fz_rect rect = fz_transform_rect(part.boxes.front(), back);
      std::vector<fz_quad> quads;
      for (const fz_rect& b : part.boxes) {
        rect = fz_union_rect(rect, fz_transform_rect(b, back));
        quads.push_back(quadBy({{b.x0, b.y0}, {b.x1, b.y0}, {b.x0, b.y1}, {b.x1, b.y1}}, back));
      }
      guard([&] {
        pdf_obj *made = nullptr, *ref = nullptr;
        fz_var(made);
        fz_var(ref);
        fz_try(c) {
          pdf_obj* const page = refs.at(part.page).get();
          made = pdf_new_dict(c, doc.pdf, 8);
          pdf_dict_put(c, made, PDF_NAME(Type), PDF_NAME(Annot));
          pdf_dict_put(c, made, PDF_NAME(Subtype), PDF_NAME(Link));
          pdf_dict_put_rect(c, made, PDF_NAME(Rect), rect);
          if (quads.size() > 1) putPoints(c, made, quads);
          pdf_obj* const border = pdf_dict_put_array(c, made, PDF_NAME(Border), 3);
          for (int i = 0; i < 3; i++) pdf_array_push_int(c, border, 0);
          pdf_dict_put_int(c, made, PDF_NAME(F), 4);
          pdf_dict_put(c, made, PDF_NAME(P), page);
          aim(made);
          ref = pdf_add_object(c, doc.pdf, made);
          pdf_obj* annots = pdf_dict_get(c, page, PDF_NAME(Annots));
          if (!pdf_is_array(c, annots)) annots = pdf_dict_put_array(c, page, PDF_NAME(Annots), 4);
          pdf_array_push(c, annots, ref);
        }
        fz_always(c) {
          pdf_drop_obj(c, ref);
          pdf_drop_obj(c, made);
        }
        fz_catch(c) fz_rethrow(c);
      });
    }
    for (const int page : pages) doc.touched(page);
  });
  json revisions = json::object();
  for (const int page : pages) revisions[std::to_string(page)] = doc.pageRev(page);
  return {{"changed", true}, {"revisions", std::move(revisions)}};
}

// The links of a page: over which lines each lies, and where it leads.
json linksOf(Doc& doc, const json& request) {
  const int page = pageOf(doc, request);
  const fz_matrix seen = modelOf(doc, page)->pageCtm;
  fz_context* c = ctx();
  json links = json::array();
  guard([&] {
    fz_page* pg = nullptr;
    fz_link* first = nullptr;
    fz_var(pg);
    fz_var(first);
    fz_try(c) {
      pg = fz_load_page(c, &doc.pdf->super, page);
      first = fz_load_links(c, pg);
      pdf_obj* const annots = pdf_dict_get(c, pdf_lookup_page_obj(c, doc.pdf, page), PDF_NAME(Annots));
      int at = 0;
      const int count = pdf_array_len(c, annots);
      for (fz_link* link = first; link; link = link->next) {
        // Which of the file's own it is: they come in the same order, and one
        // that leads nowhere is left out.
        int own = -1;
        for (int i = at; i < count && own < 0; i++) {
          pdf_obj* const obj = pdf_array_get(c, annots, i);
          if (!pdf_name_eq(c, pdf_dict_get(c, obj, PDF_NAME(Subtype)), PDF_NAME(Link))) continue;
          const fz_rect rect = fz_transform_rect(pdf_dict_get_rect(c, obj, PDF_NAME(Rect)), seen);
          if (std::fabs(rect.x0 - link->rect.x0) + std::fabs(rect.y0 - link->rect.y0) +
                  std::fabs(rect.x1 - link->rect.x1) + std::fabs(rect.y1 - link->rect.y1) < 0.5f)
            own = i;
        }
        if (own >= 0) at = own + 1;
        if (!link->uri) continue;
        json item = {{"box", rectJson(link->rect)}, {"link", own}};
        if (own >= 0) {
          pdf_obj* const points = pdf_dict_get(c, pdf_array_get(c, annots, own), PDF_NAME(QuadPoints));
          json boxes = json::array();
          for (int k = 0, n = pdf_array_len(c, points); k + 7 < n; k += 8) {
            float v[8];
            for (int j = 0; j < 8; j++) v[j] = pdf_array_get_real(c, points, k + j);
            boxes.push_back(rectJson(fz_transform_rect(
                boundsOf(fz_make_quad(v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7])), seen)));
          }
          if (boxes.size() > 1) item["boxes"] = std::move(boxes);
        }
        if (fz_is_external_link(c, link->uri)) {
          item["uri"] = link->uri;
        } else {
          float x = 0, y = 0;
          const fz_location where = fz_resolve_link(c, &doc.pdf->super, link->uri, &x, &y);
          if (where.page < 0) continue;
          item["page"] = where.page;
          item["y"] = y;
        }
        links.push_back(std::move(item));
      }
    }
    fz_always(c) {
      fz_drop_link(c, first);
      fz_drop_page(c, pg);
    }
    fz_catch(c) fz_rethrow(c);
  });
  return {{"page", page}, {"links", std::move(links)}};
}

}  // namespace palimpsest
