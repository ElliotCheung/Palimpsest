// Text that runs from column to column and from page to page.
//
// A PDF places lines on pages and says nothing of what flows where. So a
// page's running text is told apart from what belongs to the page itself (the
// running head, the number, the notes) by its look and by the pages near it:
// what stands at the same height there and says the same is not text. Where
// a column is full and the next one is like it, a change to a paragraph
// carries on: rows that find no room go to the head of the next column, and
// they come back when there is room. Rows move whole; no line is broken anew
// but those of the paragraph that changed.
#include "para.h"

#include <algorithm>
#include <cstring>
#include <deque>
#include <functional>
#include <random>

namespace palimpsest {

// The rows of a page's running text, read from the page alone.
struct Sketch {
  struct Row {
    std::vector<int> lines;  // on one baseline, or the parts of one formula
    int main = -1;           // the widest of them
    float y = 0, em = 0;     // its baseline and its size
    float top = 0, bottom = 0;
    bool prose = false;      // of a paragraph of several lines in the text's size: text beyond doubt
    bool heading = false;    // larger than the text, or bold: it goes with the line under it
    std::u32string sign;     // its letters alone, to know a running head again
  };
  struct Column {
    float left = 0, right = 0;
    bool flush = false;      // set to its right edge
    std::vector<Row> rows;
  };
  bool sure = false;         // the page itself says what its columns are
  bool plain = false;        // it has paragraphs of several lines that no one gave another shape
  float em = 0, leading = 0;
  float apart = -1;          // more than the leading, between two paragraphs; below 0: it does not show
  bool bold = false;
  std::vector<Column> columns;
};

// How a page was laid out when a change first came near it. How low the text
// of a page may go is told by how low that of the pages near it goes; but
// pages that were filled anew end where their last line happened to fit, and
// after a few changes they would say a line less, and then another.
struct Made {
  float em = 0, leading = 0, height = 0;
  std::vector<float> heads, feet;  // of each column: its first and its last row that is text beyond doubt
  struct Column {
    float last = 0;        // the baseline of its last row
    float under = 1e9f;    // the top of what stands under that
    bool notes = false;    // notes do
    float gap = 0;         // from that row to the first note; 0: it does not show
    float bottom = 0, apart = 0, pitch = 0;  // as those of Feet
  };
  std::vector<Column> columns;
  bool runs = false;       // a paragraph is cut by the foot of a column, or was since
};

namespace {

constexpr int kNear = 2;      // how many pages either way say how the text is laid out
constexpr size_t kMost = 80;  // how many columns a change may run through
constexpr float kShort = 2.5f;  // so many lines short may a column between two paragraphs end

bool like(float a, float b) { return std::fabs(a - b) <= 0.03f * std::max(std::fabs(a), std::fabs(b)); }

[[noreturn]] void noRoom() {
  throw Error("no-room", "There is no room left on the page under this paragraph for another line.");
}
// Why text that ran on to another page found no way on from there.
constexpr const char* kFull = ", and that page is full.";
constexpr const char* kBarred = ", where something stands in its way.";
constexpr const char* kFar = ", and every page up to there is full.";

bool isLetter(char32_t ch) {
  return (ch >= U'a' && ch <= U'z') || (ch >= U'A' && ch <= U'Z') || (ch >= 0xC0 && ch < 0x2000 && ch != 0xD7 && ch != 0xF7) ||
         isCjk(ch);
}

// A page's number standing alone: figures or Roman numerals, with a dash or
// a bracket either side at most.
bool folio(const std::u32string& text) {
  int figures = 0, roman = 0, other = 0;
  for (char32_t ch : text) {
    if (ch >= U'0' && ch <= U'9') figures++;
    else if (ch == U'i' || ch == U'v' || ch == U'x' || ch == U'l' || ch == U'c' || ch == U'I' || ch == U'V' ||
             ch == U'X' || ch == U'L' || ch == U'C')
      roman++;
    else if (ch != U' ' && ch != U'-' && ch != 0x2013 && ch != 0x2014 && ch != U'.' && ch != U'[' && ch != U']' &&
             ch != U'(' && ch != U')' && ch != U'/' && ch != U'|')
      other++;
  }
  return other == 0 && figures + roman > 0 && figures + roman <= 7 && (figures == 0 || roman == 0);
}

const Run* widestRun(const PageModel& m, const Line& line) {
  const Run* best = nullptr;
  for (int ri : line.runs) {
    const Run& run = m.runs[static_cast<size_t>(ri)];
    if (!best || run.width * run.sx > best->width * best->sx) best = &run;
  }
  return best;
}

bool boldLine(const PageModel& m, const Line& line) {
  const Run* run = widestRun(m, line);
  return run && run->font && looksBold(*run->font);
}

// The size, the leading and the columns of the text of a page. A paragraph
// that the person gave another shape says which column it was made in; its
// own width and leading say nothing of the page's, unless there is no other.
struct Frame {
  struct Span {
    float left, right;
    int weight;  // lines
    bool flush;
  };
  bool sure = false, plain = false;
  float em = 0, leading = 0;
  bool bold = false;
  std::vector<Span> columns;
};

Frame frameOf(const PageModel& m) {
  Frame out;
  std::map<long, float> several, any;
  for (const Para& para : m.paras) {
    if (!para.wraps) continue;
    for (int li : para.lines) {
      const Line& line = m.lines[static_cast<size_t>(li)];
      if (!upright(line)) continue;
      const long key = std::lround(line.em * 20);
      any[key] += static_cast<float>(line.text.size());
      if (para.lines.size() >= 2) several[key] += static_cast<float>(line.text.size());
    }
  }
  const std::map<long, float>& votes = several.empty() ? any : several;
  float best = 0, own = 0;
  for (const auto& entry : votes) {
    float sum = 0;
    for (const auto& other : votes)
      if (like(static_cast<float>(other.first), static_cast<float>(entry.first))) sum += other.second;
    if (sum > best + 0.5f || (sum > best - 0.5f && entry.second > own)) {
      best = sum;
      own = entry.second;
      out.em = static_cast<float>(entry.first) / 20.0f;
    }
  }
  if (out.em <= 0) return out;
  for (const Para& para : m.paras) {
    if (!para.wraps || !like(m.lines[static_cast<size_t>(para.lines.front())].em, out.em)) continue;
    out.plain = out.plain || (para.mark.id == 0 && para.lines.size() >= 2);
    out.sure = out.sure || out.plain || para.mark.column > 0;
  }

  std::vector<float> pitches;
  std::vector<Frame::Span> spans;
  float bold = 0, letters = 0;
  for (const Para& para : m.paras) {
    if (!para.wraps || !like(m.lines[static_cast<size_t>(para.lines.front())].em, out.em)) continue;
    const bool plain = para.mark.id == 0 && para.lines.size() >= 2, said = para.mark.column > 0;
    if (out.sure && !plain && !said) continue;
    for (size_t p = 0; p < para.parts.size(); p++) {
      const size_t from = static_cast<size_t>(para.parts[p].from);
      const size_t to = p + 1 < para.parts.size() ? static_cast<size_t>(para.parts[p + 1].from) : para.lines.size();
      Frame::Span span{1e9f, -1e9f, static_cast<int>(to - from), para.justified};
      bool good = true;
      for (size_t k = from; k < to; k++) {
        const Line& line = m.lines[static_cast<size_t>(para.lines[k])];
        good = good && upright(line);
        span.left = std::min(span.left, line.origin.x);
        span.right = std::max(span.right, line.origin.x + line.x1);
        const float n = static_cast<float>(line.text.size());
        letters += n;
        if (boldLine(m, line)) bold += n;
        if (k > from && (plain || !out.plain))
          pitches.push_back(line.origin.y - m.lines[static_cast<size_t>(para.lines[k - 1])].origin.y);
      }
      if (!good) continue;
      const Mark& mark = m.lines[static_cast<size_t>(para.lines[from])].mark;
      if (mark.column > 0) {
        span.left = para.parts[p].left - mark.in;
        span.right = span.left + mark.column;
      } else {
        span.right = std::max(span.right, para.lone ? span.right : para.parts[p].right);
      }
      bool joined = false;
      for (Frame::Span& have : spans) {
        const float reach = have.flush && span.flush ? 1.0f : 3.0f;
        if (std::fabs(have.left - span.left) < out.em && std::fabs(have.right - span.right) < reach * out.em) {
          have.left = std::min(have.left, span.left);
          have.right = std::max(have.right, span.right);
          have.weight += span.weight;
          have.flush = have.flush || span.flush;
          joined = true;
          break;
        }
      }
      if (!joined) spans.push_back(span);
    }
  }
  out.bold = bold * 2 > letters;
  out.leading = median(pitches);
  if (out.leading <= 0) out.leading = 1.2f * out.em;

  // A title or an abstract over two columns is none itself.
  auto over = [&](const Frame::Span& s) {
    for (const Frame::Span& a : spans)
      for (const Frame::Span& b : spans)
        if (a.right < b.left && a.left > s.left - out.em && b.right < s.right + out.em && a.weight >= 2 && b.weight >= 2 &&
            static_cast<float>(a.weight + b.weight) >= 0.8f * static_cast<float>(s.weight))
          return true;
    return false;
  };
  std::vector<Frame::Span> plain;
  for (const Frame::Span& s : spans)
    if (!over(s)) plain.push_back(s);
  std::stable_sort(plain.begin(), plain.end(), [](const Frame::Span& a, const Frame::Span& b) { return a.weight > b.weight; });
  for (const Frame::Span& s : plain) {
    std::vector<size_t> on;
    for (size_t i = 0; i < out.columns.size(); i++)
      if (std::min(s.right, out.columns[i].right) - std::max(s.left, out.columns[i].left) > 0.5f * out.em) on.push_back(i);
    if (on.empty()) {
      if (s.right - s.left >= 8.0f * out.em) out.columns.push_back(s);
      continue;
    }
    if (on.size() > 1) continue;
    // A list, a quotation, or lines a little longer: the column is as wide as both.
    Frame::Span both = out.columns[on.front()];
    both.left = std::min(both.left, s.left);
    both.right = std::max(both.right, s.right);
    both.flush = both.flush || s.flush;
    both.weight += s.weight;
    bool clear = true;
    for (size_t i = 0; i < out.columns.size(); i++)
      clear = clear && (i == on.front() || std::min(both.right, out.columns[i].right) - std::max(both.left, out.columns[i].left) <= 0);
    if (clear) out.columns[on.front()] = both;
  }
  std::sort(out.columns.begin(), out.columns.end(), [](const Frame::Span& a, const Frame::Span& b) { return a.left < b.left; });
  return out;
}

std::shared_ptr<Sketch> sketchIn(const PageModel& m, const Frame& frame) {
  auto out = std::make_shared<Sketch>();
  out->sure = frame.sure;
  out->plain = frame.plain;
  out->em = frame.em;
  out->leading = frame.leading;
  out->bold = frame.bold;
  const float em = frame.em;
  std::vector<float> aparts;
  // Each line is of the column it lies in; first those that lie in one.
  std::vector<char> placed(m.lines.size(), 0);
  std::vector<std::vector<int>> within(frame.columns.size());
  for (size_t li = 0; li < m.lines.size(); li++) {
    const Line& line = m.lines[li];
    if (!upright(line) || blank(line)) continue;
    float from = line.origin.x, to = from + line.x1;
    if (line.para >= 0) {
      // A short line lies where its paragraph does.
      const Para& para = m.paras[static_cast<size_t>(line.para)];
      if (para.wraps && (para.lines.size() >= 2 || para.mark.id != 0)) {
        const auto slot = std::find(para.lines.begin(), para.lines.end(), static_cast<int>(li)) - para.lines.begin();
        const Para::Part& part = para.parts[static_cast<size_t>(para.partOf(static_cast<int>(slot)))];
        from = std::min(from, part.left);
        to = std::max(to, part.right);
        // A block of another shape lies in the column it was made in.
        if (line.mark.column > 0) from = part.left - line.mark.in, to = from + line.mark.column;
      }
    }
    for (size_t c = 0; c < frame.columns.size(); c++) {
      const Frame::Span& span = frame.columns[c];
      const float inside = std::min(to, span.right + 0.6f * em) - std::max(from, span.left - 0.6f * em);
      if (inside < 0.6f * std::max(to - from, 1.0f) || to - from > 1.15f * (span.right - span.left) + 2.0f * em) continue;
      placed[li] = 1;
      within[c].push_back(static_cast<int>(li));
      break;
    }
  }
  for (size_t c = 0; c < frame.columns.size(); c++) {
    const Frame::Span& span = frame.columns[c];
    Sketch::Column column;
    column.left = span.left;
    column.right = span.right;
    column.flush = span.flush;
    std::vector<int>& lines = within[c];
    std::stable_sort(lines.begin(), lines.end(),
                     [&](int a, int b) { return m.lines[static_cast<size_t>(a)].origin.y < m.lines[static_cast<size_t>(b)].origin.y; });
    auto prose = [&](const Line& line) {
      if (line.para < 0 || !like(line.em, em)) return false;
      const Para& para = m.paras[static_cast<size_t>(line.para)];
      // (A line by itself may be a running head that the person made wider.)
      return para.wraps && (para.lines.size() >= 2 || para.mark.part > 0);
    };
    for (int li : lines) {
      const Line& line = m.lines[static_cast<size_t>(li)];
      const fz_rect box = fz_rect_from_quad(line.quad);
      bool joined = false;
      if (!column.rows.empty()) {
        Sketch::Row& row = column.rows.back();
        const float both = std::min(row.bottom, box.y1) - std::max(row.top, box.y0);
        const float least = std::min(row.bottom - row.top, box.y1 - box.y0);
        // Side by side, or the parts of a formula one over the other.
        joined = std::fabs(line.origin.y - row.y) < 0.35f * std::min(line.em, row.em) ||
                 (!(row.prose && prose(line)) && both > 0.35f * least);
        if (joined) {
          row.lines.push_back(li);
          row.top = std::min(row.top, box.y0);
          row.bottom = std::max(row.bottom, box.y1);
          if (line.x1 > m.lines[static_cast<size_t>(row.main)].x1) row.main = li, row.y = line.origin.y, row.em = line.em;
          row.prose = row.prose || prose(line);
        }
      }
      if (joined) continue;
      Sketch::Row row;
      row.lines = {li};
      row.main = li;
      row.y = line.origin.y;
      row.em = line.em;
      row.top = box.y0;
      row.bottom = box.y1;
      row.prose = prose(line);
      column.rows.push_back(std::move(row));
    }
    // What stands beside a row, just outside the column (the number of an
    // item set out into the margin), goes with it.
    for (size_t li = 0; li < m.lines.size(); li++) {
      const Line& line = m.lines[li];
      if (placed[li] || !upright(line) || blank(line) || line.text.size() > 6) continue;
      const float start = line.origin.x, end = start + line.x1;
      if (end < span.left - 2.5f * em || start > span.right + 2.5f * em) continue;
      for (Sketch::Row& row : column.rows)
        if (std::fabs(row.y - line.origin.y) < 0.3f * em) {
          placed[li] = 1;
          row.lines.push_back(static_cast<int>(li));
          break;
        }
    }
    for (size_t r = 0; r < column.rows.size(); r++) {
      Sketch::Row& row = column.rows[r];
      const Line& line = m.lines[static_cast<size_t>(row.main)];
      // A running head may count its pages; "Chapter 2" set large is not
      // "Chapter 1" again.
      const bool large = row.em > 1.15f * em;
      size_t said = 0;
      for (int li : row.lines)
        for (char32_t ch : m.lines[static_cast<size_t>(li)].text) {
          if (isLetter(ch)) said++;
          if (isLetter(ch) || (large && ch >= U'0' && ch <= U'9')) row.sign += ch;
        }
      const size_t tall = line.para >= 0 ? m.paras[static_cast<size_t>(line.para)].lines.size() : 1;
      row.heading = !row.prose && said >= 2 && tall <= 3 && line.editable &&
                    (row.em > 1.06f * em || (!frame.bold && row.em > 0.92f * em && boldLine(m, line)));
      if (r == 0) continue;
      const Sketch::Row& before = column.rows[r - 1];
      const Line& last = m.lines[static_cast<size_t>(before.main)];
      if (!row.prose || !before.prose || last.para == line.para || last.para < 0 || line.para < 0) continue;
      if (m.paras[static_cast<size_t>(last.para)].lines.back() != before.main ||
          m.paras[static_cast<size_t>(line.para)].lines.front() != row.main)
        continue;
      const float more = row.y - before.y - frame.leading;
      if (more > -0.3f * frame.leading && more < 2.5f * frame.leading) aparts.push_back(std::max(0.0f, more));
    }
    out->columns.push_back(std::move(column));
  }
  if (!aparts.empty()) out->apart = median(aparts);
  return out;
}

// A note at the foot of a column.
struct Note {
  std::u32string sign;  // what its mark in the text says; empty: it has none, or goes on from the page before
  std::vector<Sketch::Row> rows;
  // Where that mark is: its line on the page, in a row of the same column, and
  // which of the line's atoms it starts with. -1: in no line of a column, such
  // as a title, so the note stays where it is.
  int line = -1, atom = -1;
};
// What stands under the text of a column, when it is understood: nothing, or
// notes that each have their mark.
struct Feet {
  bool known = false;
  std::vector<Note> notes;  // from the top down
  float bottom = 0;         // the baseline of the last line
  float pitch = 0;          // from line to line of a note, and to the next note's first; 0: it does not show
  float apart = 0;
  float over = 0;           // how far over the first line's baseline the rule starts, or else the letters
  float beyond = 1e9f;      // the top of what stands under them
  int rule = -1;            // the rule over them, among the page's paths
};

// A sign that calls for a note: a figure or a star, set small and raised.
struct Raised {
  int line = 0, atom = 0;
  std::u32string sign;
  bool power = false;  // it may as well be an exponent: it stands right after a figure or a letter by itself
};

bool isFigure(char32_t ch) { return ch >= U'0' && ch <= U'9'; }
bool isStar(char32_t ch) {
  return ch == U'*' || ch == 0x2217 || ch == 0x2020 || ch == 0x2021 || ch == 0xA7 || ch == 0xB6 || ch == 0x2016;
}
bool isRound(char32_t ch) { return ch >= 0x2460 && ch <= 0x2473; }  // a figure in a circle
// The figure that a raised one of its own is (as in "m\u00B2"); else 0.
char32_t lowered(char32_t ch) {
  if (ch == 0xB9) return U'1';
  if (ch == 0xB2 || ch == 0xB3) return ch - 0xB2 + U'2';
  return ch == 0x2070 || (ch >= 0x2074 && ch <= 0x2079) ? ch - 0x2070 + U'0' : 0;
}

bool isSign(const std::u32string& text) {
  if (text.empty() || text.size() > 4) return false;
  return std::all_of(text.begin(), text.end(), isFigure) || std::all_of(text.begin(), text.end(), isStar) ||
         (text.size() == 1 && isRound(text[0]));
}
// The number that a sign counts with; -1 for a star.
int numberOf(const std::u32string& sign) {
  int n = 0;
  for (char32_t ch : sign) {
    if (isRound(ch)) return static_cast<int>(ch - 0x245F);
    if (!isFigure(ch)) return -1;
    n = 10 * n + static_cast<int>(ch - U'0');
  }
  return n;
}

std::vector<Raised> raisedIn(const PageModel& m, int li) {
  const Line& line = m.lines[static_cast<size_t>(li)];
  std::vector<Raised> out;
  Raised now;
  char32_t before = 0, earlier = 0;  // the two letters on the baseline before it
  auto end = [&] {
    if (isSign(now.sign)) {
      now.line = li;
      now.power = isFigure(before) || (isLetter(before) && !isLetter(earlier));
      out.push_back(now);
    }
    now.sign.clear();
  };
  for (size_t i = 0; i < line.atoms.size(); i++) {
    const LineAtom& atom = line.atoms[i];
    if (atom.kind == LineAtom::K) continue;
    if (atom.kind != LineAtom::G || atom.atom < 0) {
      end();
      earlier = before, before = U' ';
      continue;
    }
    const Run& run = m.runs[static_cast<size_t>(atom.run)];
    std::u32string text = atom.text;
    bool up = run.em < 0.85f * line.em && liftOf(run, line) > 0.15f * line.em;
    if (!up && !text.empty() && std::all_of(text.begin(), text.end(), [](char32_t ch) { return lowered(ch) != 0; })) {
      for (char32_t& ch : text) ch = lowered(ch);
      up = true;
    }
    if (!up) {
      end();
      if (!text.empty()) earlier = before, before = text.back();
      continue;
    }
    for (char32_t ch : text) {
      if (ch == U',' || ch == U';' || ch == U' ') {
        end();
        continue;
      }
      if (ch == U'[' || ch == U']' || ch == U'(' || ch == U')') continue;
      if (now.sign.empty()) now.atom = static_cast<int>(i);
      now.sign += ch;
    }
  }
  end();
  return out;
}

// The sign that a row of small print starts with, without what stands around it.
std::u32string signOf(const PageModel& m, const Sketch::Row& row) {
  int first = row.lines.front();
  for (int li : row.lines)
    if (m.lines[static_cast<size_t>(li)].origin.x < m.lines[static_cast<size_t>(first)].origin.x) first = li;
  const Line& line = m.lines[static_cast<size_t>(first)];
  int ink = 0;
  while (ink < static_cast<int>(line.atoms.size()) &&
         (line.atoms[static_cast<size_t>(ink)].kind != LineAtom::G || line.atoms[static_cast<size_t>(ink)].text == U" "))
    ink++;
  const std::vector<Raised> up = raisedIn(m, first);
  if (!up.empty() && up.front().atom == ink) return up.front().sign;
  const std::u32string& text = line.text;
  size_t i = text.find_first_not_of(U' ');
  if (i == std::u32string::npos) return {};
  if (text[i] == U'[' || text[i] == U'(' || text[i] == 0x3014 || text[i] == 0x3010) i++;
  const size_t from = i;
  while (i < text.size() && isFigure(text[i])) i++;
  if (i == from) {
    while (i < text.size() && (isStar(text[i]) || isRound(text[i]))) i++;
    const std::u32string sign = text.substr(from, i - from);
    return isSign(sign) ? sign : std::u32string();
  }
  // "1. ", "1) ", "1 " or right before its first word; not "1.5" or "1,000".
  const char32_t next = i < text.size() ? text[i] : U' ', after = i + 1 < text.size() ? text[i + 1] : U' ';
  const bool ends = next == U' ' || next == U')' || next == U']' || next == 0x3015 || next == 0x3011 || next == U':' || isLetter(next) ||
                    (next == U'.' && !isFigure(after));
  const std::u32string sign = text.substr(from, i - from);
  return ends && isSign(sign) ? sign : std::u32string();
}

// A picture or a shape of a page.
struct Thing {
  char kind;  // d a drawing, p a path
  int index;
  fz_rect box;
};

// A page's running text, without what is the page's own.
struct Body {
  std::shared_ptr<PageModel> m;
  int page = 0;
  float em = 0, leading = 0, apart = 0;
  struct Column : Sketch::Column {
    bool notes = false;    // notes stand at its foot
    bool doubt = false;    // its head may be the page's or the text's
    bool picture = false;  // a picture stands right over its first row
    float under = 1e9f;    // the top of what stands under its last row
    std::vector<Sketch::Row> small;  // the small print at its foot
    Feet feet;
  };
  std::vector<Column> columns;
  std::vector<Thing> things;
  std::vector<std::pair<int, int>> where;  // of each line: its column and its row there, or -1
};

bool across(float a0, float a1, float b0, float b1) { return std::min(a1, b1) - std::max(a0, b0) > 1.0f; }

// A thin rule that stands with a row: an underline, the bar of a fraction.
bool ofRow(const fz_rect& box, const Sketch::Row& row) {
  return box.y1 - box.y0 < std::max(1.5f, 0.15f * row.em) && box.y0 > row.top - 1.0f && box.y1 < std::max(row.bottom, row.y + 0.35f * row.em) + 0.5f;
}

// What stands over a column's text or starts there: behind it, around it, or
// the rule under a running head.
bool overText(const fz_rect& box, const Sketch::Row& first) {
  return box.y0 < first.top - 2.0f || (!ofRow(box, first) && box.y1 < first.y - 0.6f * first.em);
}

// A line that stands alone is measured by the column it is in. `dx`: how far
// to the right its page lies in the model.
void measured(Para& para, const Sketch::Column& column, float dx) {
  if (!para.lone) return;
  para.edge = column.right + dx;
  para.inner = column.left + dx;
  para.flushColumn = column.flush;
  para.lone = false;
  if (para.parts.size() > 1 || para.lines.size() > 1) return;
  para.left = para.parts.front().left = std::min(para.parts.front().left, para.inner);
  para.right = para.parts.front().right = std::max(para.parts.front().right, para.edge);
}

class Bodies {
 public:
  explicit Bodies(Doc& doc) : doc_(doc) {
    guard([&] { count_ = pdf_count_pages(ctx(), doc.pdf); });
  }
  int count() const { return count_; }

  const Body& at(int page) {
    auto found = bodies_.find(page);
    if (found != bodies_.end()) return found->second;
    Body& body = bodies_[page];
    build(body, page);
    return body;
  }

  const Sketch& sketch(int page) {
    auto found = sketches_.find(page);
    if (found != sketches_.end()) return *found->second;
    auto m = modelOf(doc_, page);
    if (!m->sketch) {
      const Frame frame = frameOf(*m);
      auto made = sketchIn(*m, frame);
      if (frame.sure || frame.em <= 0) {
        m->sketch = made;
      } else {
        // A page with a line or two of text: the pages near it say how wide
        // the column is that they stand in.
        for (int by : {-1, 1, -2, 2}) {
          const int other = page + by;
          if (other < 0 || other >= count_) continue;
          auto near = modelOf(doc_, other);
          Frame theirs = frameOf(*near);
          if (!theirs.sure || theirs.columns.empty()) continue;
          bool fits = false;
          for (const Para& para : m->paras) {
            const Line& line = m->lines[static_cast<size_t>(para.lines.front())];
            if (!para.wraps || !like(line.em, theirs.em)) continue;
            for (const Frame::Span& c : theirs.columns)
              fits = fits || (line.origin.x > c.left - 0.5f * theirs.em && line.origin.x < c.left + 4.0f * theirs.em &&
                              line.origin.x + line.x1 < c.right + 1.0f * theirs.em);
          }
          if (!fits) continue;
          theirs.sure = false;
          made = sketchIn(*m, theirs);
          break;
        }
        sketches_[page] = made;
        return *made;
      }
    }
    sketches_[page] = m->sketch;
    return *m->sketch;
  }

  // Whether a paragraph cut by the foot of one column goes on at the head of
  // another, both read without what stands around them.
  bool links(const Body& ba, const Body::Column& a, const Body& bb, const Body::Column& b, bool* reaches = nullptr) {
    if (a.rows.empty() || b.rows.empty()) return false;
    const int la = a.rows.back().main, lb = b.rows.front().main;
    const Line& foot = ba.m->lines[static_cast<size_t>(la)];
    const Line& head = bb.m->lines[static_cast<size_t>(lb)];
    if (foot.para < 0 || head.para < 0) return false;
    if (foot.mark.id == head.mark.id && otherBlock(foot.mark, head.mark)) return false;  // that is no matter of columns
    if (ba.page == bb.page) return foot.para == head.para;
    if (foot.mark.id != 0 || head.mark.id != 0) return foot.mark.id == head.mark.id;
    Para from = ba.m->paras[static_cast<size_t>(foot.para)];
    Para to = bb.m->paras[static_cast<size_t>(head.para)];
    if (from.lines.back() != la || to.lines.front() != lb) return false;
    measured(from, a, 0);
    measured(to, b, 0);
    return goesOn(*ba.m, from, *bb.m, to, ba.m->setsIn || bb.m->setsIn, b.left - a.left, reaches);
  }

  // Columns that rows can go from one to the other of as they are.
  static bool alike(const Body& ba, const Body::Column& a, const Body& bb, const Body::Column& b) {
    if (!like(ba.em, bb.em)) return false;
    const float wa = a.right - a.left, wb = b.right - b.left;
    const float allow = a.flush && b.flush ? std::max(1.0f, 0.012f * wa) : std::max(3.0f * ba.em, 0.1f * wa);
    return std::fabs(wa - wb) <= allow;
  }

  // The paragraph at the foot of one column goes on at the head of the other
  // by its own mark, whatever the two look like.
  static bool marked(const Body& ba, const Body::Column& a, const Body& bb, const Body::Column& b) {
    if (a.rows.empty() || b.rows.empty()) return false;
    const Mark& foot = ba.m->lines[static_cast<size_t>(a.rows.back().main)].mark;
    const Mark& head = bb.m->lines[static_cast<size_t>(b.rows.front().main)].mark;
    return foot.id != 0 && foot.id == head.id && !otherBlock(foot, head);
  }

  // The column after one: on the same page, or the first of the next.
  bool next(int page, int column, int* nextPage, int* nextColumn) {
    const Body& body = at(page);
    const Body::Column& from = body.columns[static_cast<size_t>(column)];
    for (int on = page; on <= page + 1 && on < count_; on++) {
      const Body& other = at(on);
      for (size_t c = on == page ? static_cast<size_t>(column) + 1 : 0; c < other.columns.size(); c++)
        if (marked(body, from, other, other.columns[c])) {
          *nextPage = on;
          *nextColumn = static_cast<int>(c);
          return true;
        }
    }
    for (size_t c = static_cast<size_t>(column) + 1; c < body.columns.size(); c++)
      if (!body.columns[c].rows.empty() && alike(body, from, body, body.columns[c])) {
        *nextPage = page;
        *nextColumn = static_cast<int>(c);
        return true;
      }
    if (page + 1 >= count_) return false;
    const Body& other = at(page + 1);
    for (size_t c = 0; c < other.columns.size(); c++)
      if (!other.columns[c].rows.empty() && alike(body, from, other, other.columns[c])) {
        *nextPage = page + 1;
        *nextColumn = static_cast<int>(c);
        return true;
      }
    return false;
  }
  bool previous(int page, int column, int* beforePage, int* beforeColumn) {
    const Body& body = at(page);
    const Body::Column& to = body.columns[static_cast<size_t>(column)];
    for (int on = page; on >= page - 1 && on >= 0; on--) {
      const Body& other = at(on);
      for (int c = on == page ? column - 1 : static_cast<int>(other.columns.size()) - 1; c >= 0; c--)
        if (marked(other, other.columns[static_cast<size_t>(c)], body, to)) {
          *beforePage = on;
          *beforeColumn = c;
          return true;
        }
    }
    for (int c = column - 1; c >= 0; c--)
      if (!body.columns[static_cast<size_t>(c)].rows.empty() && alike(body, to, body, body.columns[static_cast<size_t>(c)])) {
        *beforePage = page;
        *beforeColumn = c;
        return true;
      }
    if (page == 0) return false;
    const Body& other = at(page - 1);
    for (int c = static_cast<int>(other.columns.size()) - 1; c >= 0; c--)
      if (!other.columns[static_cast<size_t>(c)].rows.empty() && alike(body, to, other, other.columns[static_cast<size_t>(c)])) {
        *beforePage = page - 1;
        *beforeColumn = c;
        return true;
      }
    return false;
  }

  // How a page was laid out before anything was changed: read when a change
  // comes near it for the first time, and kept with the document.
  Made& made(int page) {
    const auto known = doc_.made.find(page);
    if (known != doc_.made.end()) return *known->second;
    auto out = std::make_shared<Made>();
    const Body& body = at(page);
    out->em = body.em;
    out->leading = body.leading;
    out->height = body.m->bounds.y1 - body.m->bounds.y0;
    for (const Sketch::Column& c : sketch(page).columns) {
      const auto prose = [](const Sketch::Row& row) { return row.prose; };
      const auto first = std::find_if(c.rows.begin(), c.rows.end(), prose);
      if (first == c.rows.end()) continue;
      out->heads.push_back(first->y);
      out->feet.push_back(std::find_if(c.rows.rbegin(), c.rows.rend(), prose)->y);
    }
    for (const Body::Column& c : body.columns) {
      Made::Column one;
      if (!c.rows.empty()) {
        one.last = c.rows.back().y;
        one.under = c.under;
        one.notes = c.notes;
        if (c.feet.known && !c.feet.notes.empty()) {
          one.gap = c.feet.notes.front().rows.front().y - one.last;
          if (one.gap <= 0.9f * body.leading) one.gap = 0;
          one.bottom = c.feet.bottom;
          one.apart = c.feet.apart;
          one.pitch = c.feet.pitch;
        }
      }
      out->columns.push_back(one);
    }
    return *(doc_.made[page] = out);
  }

  // The pages near one whose text is of the same size.
  std::vector<const Sketch*> near(int page, float em, bool self) {
    std::vector<const Sketch*> out;
    for (int by = -kNear; by <= kNear; by++) {
      const int other = page + by;
      if ((by == 0 && !self) || other < 0 || other >= count_) continue;
      const Sketch& s = sketch(other);
      if (!s.columns.empty() && like(s.em, em)) out.push_back(&s);
    }
    return out;
  }

 private:
  // A page of list items alone looks narrower than the text it is part of: a
  // column that ends where one of a page near it does starts there too.
  std::shared_ptr<const Sketch> widened(int page) {
    const Sketch& s = sketch(page);
    if (!s.sure) return sketches_[page];
    std::vector<float> left;
    for (const Sketch::Column& c : s.columns) left.push_back(c.left);
    bool wider = false;
    for (const Sketch* o : near(page, s.em, false)) {
      if (!o->sure) continue;
      for (const Sketch::Column& there : o->columns)
        for (size_t c = 0; c < left.size(); c++) {
          const Sketch::Column& own = s.columns[c];
          const float in = own.left - there.left, off = std::fabs(own.right - there.right);
          if (in < 0.5f * s.em || in > 6.0f * s.em || off > std::max(1.0f, 0.012f * (own.right - own.left))) continue;
          if (c > 0 && there.left < s.columns[c - 1].right) continue;
          left[c] = std::min(left[c], there.left);
          wider = true;
        }
    }
    if (!wider) return sketches_[page];
    auto m = modelOf(doc_, page);
    Frame frame = frameOf(*m);
    for (size_t c = 0; c < left.size(); c++) frame.columns[c].left = left[c];
    return sketchIn(*m, frame);
  }

  void build(Body& body, int page) {
    const std::shared_ptr<const Sketch> whole = widened(page);
    const Sketch& s = *whole;
    body.m = modelOf(doc_, page);
    body.page = page;
    body.em = s.em;
    body.leading = s.leading;
    body.where.assign(body.m->lines.size(), {-1, -1});
    const PageModel& m = *body.m;
    for (size_t i = 0; i < m.drawings.size(); i++)
      body.things.push_back({'d', static_cast<int>(i), fz_rect_from_quad(m.drawings[i].quad)});
    for (size_t i = 0; i < m.paths.size(); i++) body.things.push_back({'p', static_cast<int>(i), m.paths[i].box});
    if (s.columns.empty()) return;
    const std::vector<const Sketch*> others = near(page, s.em, false);
    if (!s.plain)
      for (const Sketch* o : others)
        if (o->plain) {
          body.leading = o->leading;
          break;
        }
    body.apart = s.apart;
    if (body.apart < 0) {
      std::vector<float> theirs;
      for (const Sketch* o : others)
        if (o->apart >= 0) theirs.push_back(o->apart);
      body.apart = theirs.empty() ? 0 : median(theirs);
    }
    for (const Sketch::Column& from : s.columns) {
      Body::Column column;
      static_cast<Sketch::Column&>(column) = from;
      trim(body, column, page, others);
      surround(body, column);
      body.columns.push_back(std::move(column));
    }
    for (size_t c = 0; c < body.columns.size(); c++)
      for (size_t r = 0; r < body.columns[c].rows.size(); r++)
        for (int li : body.columns[c].rows[r].lines)
          body.where[static_cast<size_t>(li)] = {static_cast<int>(c), static_cast<int>(r)};
    readFeet(body);
  }

  // Tells the notes at the foot of each column from one another, and finds
  // the mark of each. What is not clear beyond doubt is left unknown: then
  // the text over it stays with it.
  void readFeet(Body& body) {
    const PageModel& m = *body.m;
    std::set<int> small;
    float lowest = -1e9f;  // the last line of the text
    for (const Body::Column& column : body.columns) {
      for (const Sketch::Row& row : column.small) small.insert(row.lines.begin(), row.lines.end());
      if (!column.rows.empty()) lowest = std::max(lowest, column.rows.back().y);
    }
    std::vector<int> loose;  // small print under the text that is of no column: notes may stand under two at once
    for (size_t li = 0; li < m.lines.size(); li++) {
      const Line& line = m.lines[li];
      if (body.where[li].first < 0 && !small.count(static_cast<int>(li)) && upright(line) && !blank(line) &&
          line.em < 0.92f * body.em && line.origin.y > lowest && !folio(line.text))
        loose.push_back(static_cast<int>(li));
    }
    for (Body::Column& column : body.columns) column.feet.known = !column.notes;
    if (small.empty() && loose.empty()) return;

    std::vector<Raised> raised;
    for (size_t li = 0; li < m.lines.size(); li++) {
      if (small.count(static_cast<int>(li)) || !upright(m.lines[li]) || blank(m.lines[li])) continue;
      const std::vector<Raised> its = raisedIn(m, static_cast<int>(li));
      raised.insert(raised.end(), its.begin(), its.end());
    }
    auto calledFor = [&](const std::u32string& sign) {
      return std::any_of(raised.begin(), raised.end(), [&](const Raised& one) { return one.sign == sign; });
    };
    // The one mark that a sign can be of; null when there is none, or more.
    auto callOf = [&](const std::u32string& sign) {
      const Raised* found = nullptr;
      int sure = 0, all = 0;
      for (const Raised& one : raised) {
        if (one.sign != sign) continue;
        all++;
        if (!one.power) sure++;
        if (!found || (found->power && !one.power)) found = &one;
      }
      return sure == 1 || (sure == 0 && all == 1) ? found : nullptr;
    };

    std::set<std::u32string> known;
    bool clear = true;
    for (size_t c = 0; c < body.columns.size(); c++) {
      Body::Column& column = body.columns[c];
      Feet& feet = column.feet;
      if (column.small.empty()) continue;
      if (column.rows.empty()) {
        clear = false;
        continue;
      }
      std::vector<float> pitches, aparts;
      std::pair<int, int> last{-1, -1};  // the mark before, by its place in the column
      int number = -1;
      bool any = false;
      for (const Sketch::Row& row : column.small) {
        const std::u32string sign = signOf(m, row);
        const bool starts = !sign.empty() && calledFor(sign) && !known.count(sign);
        if (!feet.notes.empty()) (starts ? aparts : pitches).push_back(row.y - feet.notes.back().rows.back().y);
        if (starts || feet.notes.empty()) feet.notes.emplace_back();
        Note& note = feet.notes.back();
        note.rows.push_back(row);
        if (!starts) continue;
        any = true;
        known.insert(sign);
        note.sign = sign;
        if (numberOf(sign) >= 0) {
          clear = clear && numberOf(sign) > number;
          number = numberOf(sign);
        }
        const Raised* call = callOf(sign);
        if (!call) {
          clear = false;
          continue;
        }
        const std::pair<int, int> at = body.where[static_cast<size_t>(call->line)];
        if (at.first < 0) continue;
        const std::pair<int, int> place{at.second, call->atom};
        clear = clear && at.first == static_cast<int>(c) && place > last;
        last = place;
        note.line = call->line;
        note.atom = call->atom;
      }
      clear = clear && any;
      feet.bottom = column.small.back().y;
      if (!pitches.empty()) feet.pitch = median(pitches);
      if (!aparts.empty()) feet.apart = median(aparts);
      const Sketch::Row& over = column.rows.back();
      const Sketch::Row& first = column.small.front();
      const float foot = feet.bottom + 0.35f * column.small.back().em;
      float top = first.top;
      for (const Thing& thing : body.things) {
        const float mid = (thing.box.y0 + thing.box.y1) / 2;
        if (!across(thing.box.x0, thing.box.x1, column.left, column.right) || mid < over.y || rowOwn(body, thing)) continue;
        if (thing.box.y0 > foot) {
          feet.beyond = std::min(feet.beyond, thing.box.y0);
          continue;
        }
        // The rule over them, and nothing else.
        if (thing.kind != 'p' || thing.box.y1 - thing.box.y0 > 1.5f || mid > first.y - 0.5f * first.em || feet.rule >= 0) {
          clear = false;
          continue;
        }
        feet.rule = thing.index;
        top = std::min(top, thing.box.y0);
      }
      feet.over = first.y - top;
      for (size_t li = 0; li < m.lines.size(); li++) {
        const Line& line = m.lines[li];
        if (small.count(static_cast<int>(li)) || blank(line)) continue;
        const fz_rect box = fz_rect_from_quad(line.quad);
        if (!across(box.x0, box.x1, column.left, column.right) || line.origin.y < over.y + 0.3f * over.em) continue;
        if (line.origin.y > foot) feet.beyond = std::min(feet.beyond, box.y0);
        else clear = false;
      }
    }
    // Signs that are left over may be of notes that were not told apart.
    int least = 1 << 20, most = -1;
    bool stars = false;
    for (const std::u32string& sign : known) {
      const int n = numberOf(sign);
      if (n < 0) stars = true;
      else least = std::min(least, n), most = std::max(most, n);
    }
    for (const Raised& one : raised) {
      if (one.power || known.count(one.sign)) continue;
      const int n = numberOf(one.sign);
      if (n < 0 ? stars : (n >= least - 1 && n <= most + 1)) clear = false;
    }
    for (int li : loose) {
      Sketch::Row row;
      row.lines = {li};
      const std::u32string sign = signOf(m, row);
      if (sign.empty() || !calledFor(sign)) continue;
      // Their marks may be in any of the columns.
      clear = false;
      for (Body::Column& column : body.columns) column.notes = true;
    }
    if (clear) {
      for (Body::Column& column : body.columns) column.feet.known = true;
      return;
    }
    for (Body::Column& column : body.columns) column.feet.known = !column.notes;
  }
  // Whether a thin rule is drawn with a line of text.
  static bool rowOwn(const Body& body, const Thing& thing) {
    return thing.kind == 'p' && body.m->paths[static_cast<size_t>(thing.index)].line >= 0;
  }

  // Takes a page's running head and what stands at its foot off a column.
  void trim(const Body& body, Body::Column& column, int page, const std::vector<const Sketch*>& others) {
    const PageModel& m = *body.m;
    std::vector<Sketch::Row>& rows = column.rows;
    const float leading = body.leading, em = body.em;
    auto textOf = [&](const Sketch::Row& row) {
      std::u32string out;
      for (int li : row.lines) out += m.lines[static_cast<size_t>(li)].text;
      return out;
    };
    // The same words at the same height on a page near it. (Two pages of text
    // may start with the same words.)
    auto again = [&](const Sketch::Row& row, bool head) {
      if (row.sign.size() < 3) return false;
      for (const Sketch* o : others)
        for (const Sketch::Column& c : o->columns)
          for (const Sketch::Row& r : c.rows)
            if (std::fabs(r.y - row.y) < 2.5f && r.sign == row.sign && !(head && r.prose)) return true;
      return false;
    };
    size_t a = 0, z = rows.size();
    // Where a paragraph goes on from another column by its own mark, or goes
    // on in another one, the text starts or ends with it, whatever stands
    // over or under it.
    auto markOn = [&](size_t r) -> const Mark& { return m.lines[static_cast<size_t>(rows[r].main)].mark; };
    bool starts = false, ends = false;
    for (size_t r = 0; r < z && !starts; r++) {
      if (markOn(r).part > 0) starts = true, a = r;
      else if (rows[r].prose) break;
    }
    for (size_t r = z; r-- > a && !ends;) {
      if (markOn(r).id != 0 && goesFurther(page, markOn(r))) ends = true, z = r + 1;
      else if (rows[r].prose) break;
    }
    for (size_t r = z; r < rows.size() && rows[r].em < 0.92f * em && !folio(textOf(rows[r])); r++) {
      column.notes = true;
      column.small.push_back(rows[r]);
    }
    for (int n = 0; n < 3 && a + 1 < z && !starts; n++) {
      const Sketch::Row& row = rows[a];
      if (rows[a + 1].y - row.y < 1.25f * leading || row.prose) break;
      if (again(row, true) || folio(textOf(row))) {
        a++;
        continue;
      }
      int text = 0, head = 0;
      float usual = 1e9f;  // where the first text of the pages near it stands, or stood
      for (int on = page - kNear; on <= page + kNear; on++) {
        const auto then = doc_.made.find(on);
        if (then == doc_.made.end() || !like(then->second->em, em)) continue;
        for (float y : then->second->heads) {
          if (std::fabs(y - row.y) <= 2.5f) text++;
          if (on != page) usual = std::min(usual, y);
        }
      }
      for (const Sketch* o : others)
        for (const Sketch::Column& c : o->columns) {
          for (const Sketch::Row& r : c.rows)
            if (r.prose) {
              usual = std::min(usual, r.y);
              break;
            }
          if (c.rows.size() < 2) continue;
          for (size_t i = 0; i < c.rows.size(); i++) {
            const Sketch::Row& r = c.rows[i];
            if (std::fabs(r.y - row.y) > 2.5f) continue;
            if (r.prose) text++;
            else if (i == 0 && !r.heading && c.rows[1].y - r.y > 1.25f * leading) head++;
          }
        }
      if (text > 0) break;
      // A row where the pages near have their heads, or over where their
      // text starts, is a head, whatever it says: one that changes from page
      // to page stands there too. Only a row at the height of the text may
      // be the last line of what the page before did not finish.
      const bool over = head > 0 || row.em < 0.92f * em || (usual < 1e8f && row.y < usual - 0.5f * leading);
      if (!over && page > 0 && carriesOn(page - 1, m, row, column.left)) break;
      if (row.heading) {
        // A bold running head, or the heading of a part that starts here?
        if (usual < 1e8f && row.y < usual - 1.2f * leading) {
          a++;
          column.doubt = true;
          continue;
        }
        break;
      }
      if (over) {
        a++;
        continue;
      }
      break;
    }
    for (int n = 0; n < 8 && z > a + 1 && !ends; n++) {
      const Sketch::Row& row = rows[z - 1];
      // Up to four rows that stand by themselves and are there on another page too.
      size_t k = z - 1;
      while (k > a && z - k < 4 && rows[k].y - rows[k - 1].y <= 1.3f * leading) k--;
      if (k > a && rows[k].y - rows[k - 1].y > 1.3f * leading) {
        bool all = true;
        for (size_t i = k; i < z; i++) all = all && again(rows[i], false);
        if (all) {
          z = k;
          continue;
        }
      }
      if (!row.prose && folio(textOf(row))) {
        z--;
        continue;
      }
      if (row.em >= 0.92f * em) break;
      // Small print at the foot: notes, or a caption under a picture. A
      // quotation in smaller type is text like the rest.
      k = z - 1;
      while (k > a && rows[k - 1].em < 0.92f * em) k--;
      if (k == a || !apartFromText(body, column, k)) break;
      column.notes = true;
      column.small.insert(column.small.begin(), rows.begin() + static_cast<std::ptrdiff_t>(k), rows.begin() + static_cast<std::ptrdiff_t>(z));
      z = k;
    }
    rows = std::vector<Sketch::Row>(rows.begin() + static_cast<std::ptrdiff_t>(a), rows.begin() + static_cast<std::ptrdiff_t>(z));
  }

  // Whether a later part of a marked paragraph stands on its page or on the
  // next one.
  bool goesFurther(int page, const Mark& mark) {
    for (int on = page; on <= page + 1 && on < count_; on++)
      for (const Line& line : modelOf(doc_, on)->lines)
        if (line.mark.id == mark.id && line.mark.part > mark.part && !otherBlock(mark, line.mark)) return true;
    return false;
  }

  // Whether the text of the page before could go on with a row at the head
  // of this one, in the column that starts at `left`.
  bool carriesOn(int before, const PageModel& m, const Sketch::Row& row, float left) {
    const Sketch& s = sketch(before);
    auto other = modelOf(doc_, before);
    const Line& head = m.lines[static_cast<size_t>(row.main)];
    if (head.para < 0) return false;
    for (const Sketch::Column& c : s.columns)
      for (size_t i = c.rows.size(); i-- > 0;) {
        if (!c.rows[i].prose) continue;
        const Line& foot = other->lines[static_cast<size_t>(c.rows[i].main)];
        if (foot.mark.id != 0 && foot.mark.id == head.mark.id) return !otherBlock(foot.mark, head.mark);
        const Para& from = other->paras[static_cast<size_t>(foot.para)];
        Para to = m.paras[static_cast<size_t>(head.para)];
        if (to.lone) to.edge = c.right - c.left + to.inner;
        if (from.lines.back() == c.rows[i].main && goesOn(*other, from, m, to, other->setsIn || m.setsIn, left - c.left, nullptr))
          return true;
        break;
      }
    return false;
  }

  bool apartFromText(const Body& body, const Body::Column& column, size_t k) {
    const Sketch::Row& row = column.rows[k];
    const Sketch::Row& before = column.rows[k - 1];
    const PageModel& m = *body.m;
    const Line& line = m.lines[static_cast<size_t>(row.main)];
    const size_t at = line.text.find_first_not_of(U' ');
    const char32_t first = at == std::u32string::npos ? U' ' : line.text[at];
    if ((first >= U'0' && first <= U'9') || first == U'*' || first == 0x2020 || first == 0x2021 || first == 0xA7 ||
        (first >= 0x2460 && first <= 0x2473))
      return true;
    for (const char32_t* word : {U"Note", U"Fig", U"Table", U"Source", U"\u6CE8", U"\u56FE", U"\u5716", U"\u8868"})
      if (line.text.compare(at == std::u32string::npos ? 0 : at, std::char_traits<char32_t>::length(word), word) == 0) return true;
    for (const Thing& thing : body.things) {
      if (!across(thing.box.x0, thing.box.x1, column.left, column.right)) continue;
      const bool between = thing.box.y0 > before.y && thing.box.y1 < row.top + 3.0f;
      if (between && (thing.kind == 'd' || !ofRow(thing.box, before))) return true;  // a rule over it, or a picture
    }
    return line.origin.x < column.left + 0.5f * body.em && row.y - before.y > 1.6f * body.leading;
  }

  void surround(const Body& body, Body::Column& column) {
    if (column.rows.empty()) return;
    const PageModel& m = *body.m;
    const Sketch::Row& first = column.rows.front();
    const Sketch::Row& last = column.rows.back();
    std::set<int> own;
    for (const Sketch::Row& row : column.rows) own.insert(row.lines.begin(), row.lines.end());
    for (size_t li = 0; li < m.lines.size(); li++) {
      const Line& line = m.lines[li];
      if (own.count(static_cast<int>(li)) || blank(line)) continue;
      const fz_rect box = fz_rect_from_quad(line.quad);
      if (across(box.x0, box.x1, column.left, column.right) && box.y0 > last.y - 0.2f * last.em)
        column.under = std::min(column.under, std::max(box.y0, last.y));
    }
    for (const Thing& thing : body.things) {
      if (!across(thing.box.x0, thing.box.x1, column.left, column.right)) continue;
      if (thing.box.y0 > last.y && !ofRow(thing.box, last)) column.under = std::min(column.under, thing.box.y0);
      if (thing.kind == 'd' && thing.box.y1 < first.y && thing.box.y1 > first.y - 5.0f * body.leading) column.picture = true;
    }
  }

  Doc& doc_;
  int count_ = 0;
  std::map<int, Body> bodies_;
  std::map<int, std::shared_ptr<const Sketch>> sketches_;
};

// All a run's settings, for text that is written somewhere else.
Segment plain(const Run& run) {
  Segment out;
  out.fontRes = run.fontRes;
  out.size = run.size;
  out.lifted = true;
  out.rise = run.rise;
  out.fill = run.fill;
  out.own = true;
  out.charSpace = run.charSpace;
  out.wordSpace = run.wordSpace;
  out.scale = run.scale;
  out.render = run.render;
  return out;
}

}  // namespace

// ------------------------------------------------------------- names ------

std::string Names::on(int page, int from, char kind, const std::string& name) {
  if (page == from || name.empty()) return name;
  const std::string key = std::string(1, kind) + std::to_string(page) + "/" + std::to_string(from) + "/" + name;
  const auto have = known_.find(key);
  if (have != known_.end()) return have->second;
  char found[256];
  found[0] = 0;
  guard([&] {
    fz_context* c = ctx();
    pdf_page* there = nullptr;
    pdf_page* here = nullptr;
    pdf_obj* copy = nullptr;
    fz_var(there);
    fz_var(here);
    fz_var(copy);
    fz_try(c) {
      here = pdf_load_page(c, doc_.pdf, from);
      pdf_obj* group = kind == 'f' ? PDF_NAME(Font) : kind == 'c' ? PDF_NAME(ColorSpace) : PDF_NAME(Pattern);
      pdf_obj* thing = pdf_dict_gets(c, pdf_dict_get(c, pdf_page_resources(c, here), group), name.c_str());
      if (thing) {
        there = pdf_load_page(c, doc_.pdf, page);
        ensureOwnResources(doc_, there);
        pdf_obj* resources = pdf_dict_get(c, there->obj, PDF_NAME(Resources));
        pdf_obj* dict = pdf_dict_get(c, resources, group);
        const int n = pdf_dict_len(c, dict);
        for (int i = 0; i < n && !found[0]; i++)
          if (pdf_objcmp(c, pdf_dict_get_val(c, dict, i), thing) == 0)
            fz_strlcpy(found, pdf_to_name(c, pdf_dict_get_key(c, dict, i)), sizeof found);
        if (!found[0]) {
          if (!dict) dict = pdf_dict_put_dict(c, resources, group, 4);
          if (!pdf_dict_gets(c, dict, name.c_str())) {
            fz_strlcpy(found, name.c_str(), sizeof found);
          } else {
            for (int i = 1;; i++) {
              fz_snprintf(found, sizeof found, "GaN%d", i);
              if (!pdf_dict_gets(c, dict, found)) break;
            }
          }
          if (pdf_is_indirect(c, thing)) {
            pdf_dict_puts(c, dict, found, thing);
          } else {
            copy = pdf_deep_copy_obj(c, thing);
            pdf_dict_puts(c, dict, found, copy);
          }
        }
      }
    }
    fz_always(c) {
      pdf_drop_obj(c, copy);
      if (there) fz_drop_page(c, &there->super);
      if (here) fz_drop_page(c, &here->super);
    }
    fz_catch(c) fz_rethrow(c);
  });
  // A name that is in no list is one every page knows (DeviceRGB).
  const std::string out = found[0] ? std::string(found) : name;
  known_[key] = out;
  return out;
}

std::string Names::font(int page, int from, const std::string& name) { return on(page, from, 'f', name); }

std::shared_ptr<const Paint> Names::paint(int page, int from, const std::shared_ptr<const Paint>& paint) {
  if (!paint || page == from || (paint->kind != 's' && paint->kind != 'p')) return paint;
  Paint there = *paint;
  there.space = on(page, from, 'c', paint->space);
  there.pattern = on(page, from, 'p', paint->pattern);
  if (there == *paint) return paint;
  return std::make_shared<Paint>(std::move(there));
}

// ------------------------------------------------------- loose lines ------

Loose looseLine(const PageModel& m, int li) {
  const Line& line = m.lines[static_cast<size_t>(li)];
  Loose out;
  out.origin = line.origin;
  out.mark = line.mark;
  for (int ri : line.runs) {
    const Run& run = m.runs[static_cast<size_t>(ri)];
    Loose::Stretch stretch;
    stretch.m = fz_concat(fz_concat(run.tm, run.ctm), m.sheets[static_cast<size_t>(run.sheet)].ctm);
    stretch.run = ri;
    stretch.page = m.pageOfRun(ri);
    Segment segment = plain(run);
    const float unit = run.size * run.scale;
    for (const Atom& atom : run.atoms) {
      const bool kern = atom.kind == Atom::Kern;
      if (kern && std::fabs(unit) < 1e-6f) continue;
      if (kern || segment.items.empty() || segment.items.back().kern) segment.items.emplace_back();
      Segment::Item& item = segment.items.back();
      item.kern = kern;
      if (kern)
        item.number = -atom.adv * 1000.0f / unit;
      else
        item.bytes += codeBytes(atom.code, atom.nbytes);
    }
    stretch.segments.push_back(std::move(segment));
    out.stretches.push_back(std::move(stretch));
  }
  return out;
}

Loose looseRow(const PageModel& m, const std::vector<Piece>& row, fz_point origin, const Mark& mark) {
  Loose out;
  out.origin = origin;
  out.mark = mark;
  float x = 0;
  for (size_t i = 0; i < row.size();) {
    if (row[i].between || row[i].run < 0) {
      x += row[i].w + row[i].extra;
      i++;
      continue;
    }
    const int ri = row[i].run;
    const Run& run = m.runs[static_cast<size_t>(ri)];
    const float start = x;
    // Pieces that are still the run's own keep its height over the line;
    // those set in it anew brought theirs along.
    float lift = 0;
    std::vector<const Piece*> mine;
    for (; i < row.size() && !row[i].between && row[i].run == ri; i++) {
      mine.push_back(&row[i]);
      if (!row[i].fresh && row[i].kind == LineAtom::G) lift = row[i].lift;
      x += row[i].w + row[i].extra;
    }
    Loose::Stretch stretch;
    stretch.run = ri;
    stretch.page = m.pageOfRun(ri);
    segmentsOf(run, m, mine, stretch.segments);
    const Segment own = plain(run);
    for (Segment& segment : stretch.segments) {
      if (segment.fontRes.empty()) segment.fontRes = own.fontRes;
      if (segment.size == 0) segment.size = own.size;
      if (!segment.lifted) segment.rise = own.rise;
      if (!segment.fill) segment.fill = own.fill;
      segment.lifted = segment.own = true;
      segment.charSpace = own.charSpace;
      segment.wordSpace = own.wordSpace;
      segment.scale = own.scale;
      segment.render = own.render;
    }
    fz_matrix to = fz_concat(fz_concat(run.tm, run.ctm), m.sheets[static_cast<size_t>(run.sheet)].ctm);
    to.e = to.f = 0;
    const fz_point base = fz_transform_point(fz_make_point(0, run.rise), to);
    const fz_point at = fz_make_point(origin.x + run.dir.x * start + run.up.x * lift, origin.y + run.dir.y * start + run.up.y * lift);
    to.e = at.x - base.x;
    to.f = at.y - base.y;
    stretch.m = to;
    out.stretches.push_back(std::move(stretch));
  }
  return out;
}

void writeStretch(const PageModel& m, int host, const Loose& loose, const Loose::Stretch& stretch, fz_point to, bool first,
                  Changes& changes, Names& names) {
  const Run& run = m.runs[static_cast<size_t>(host)];
  const int page = m.pageOfRun(host);
  const fz_matrix back = fz_invert_matrix(fz_concat(run.ctm, m.sheets[static_cast<size_t>(run.sheet)].ctm));
  ShowMod::Tail tail;
  fz_matrix there = stretch.m;
  there.e += to.x - loose.origin.x;
  there.f += to.y - loose.origin.y;
  tail.tm = fz_concat(there, back);
  tail.first = first;
  tail.marked = true;
  tail.mark = loose.mark;
  for (Segment segment : stretch.segments) {
    segment.fontRes = names.font(page, stretch.page, segment.fontRes);
    segment.fill = names.paint(page, stretch.page, segment.fill);
    // What the run has already need not be said again.
    if (segment.fontRes == run.fontRes && segment.size == run.size) segment.fontRes.clear(), segment.size = 0;
    if (segment.rise == run.rise) segment.lifted = false, segment.rise = 0;
    if (segment.fill && run.fill && *segment.fill == *run.fill) segment.fill = nullptr;
    tail.segments.push_back(std::move(segment));
  }
  showOf(m, host, changes).tails.push_back(std::move(tail));
}

void writeLoose(const PageModel& m, int host, const Loose& loose, fz_point to, bool first, Changes& changes, Names& names) {
  for (const Loose::Stretch& stretch : loose.stretches) writeStretch(m, host, loose, stretch, to, first, changes, names);
}

// ----------------------------------------------------------- reading ------

namespace {

// What stands of a paragraph on one page.
struct PagePart {
  std::shared_ptr<PageModel> m;
  int page = 0, para = -1;
  bool reaches = false;  // its last line ends at the column's edge, where the next part goes on
  float by = 0;          // how much further to the right the column of the next part starts
  const Sketch::Column* column = nullptr;  // at whose foot it is cut, or at whose head it goes on
};

// The parts of the paragraph a line is of, on the pages it runs over.
std::deque<PagePart> partsOf(Doc& doc, Bodies& bodies, int page, int line) {
  auto own = modelOf(doc, page);
  const int index = own->lines.at(static_cast<size_t>(line)).para;
  std::deque<PagePart> parts{{own, page, index}};
  if (!own->paras[static_cast<size_t>(index)].wraps) return parts;
  if (own->paras[static_cast<size_t>(index)].mark.linked) {
    // Its marks say where it goes on, and nothing else does: each page holds
    // the parts that come next.
    auto markOf = [](const PagePart& one, bool foot) {
      const Para& para = one.m->paras[static_cast<size_t>(one.para)];
      return one.m->lines[static_cast<size_t>(foot ? para.lines.back() : para.lines.front())].mark;
    };
    auto beside = [&](const PagePart& one, int by, PagePart* other) {
      const Mark mark = markOf(one, by > 0);
      if (by < 0 && mark.part == 0) return false;
      for (int on = one.page + by; on >= 0 && on < bodies.count() && std::abs(on - one.page) <= kBlocksNear; on += by) {
        const auto m = modelOf(doc, on);
        for (size_t p = 0; p < m->paras.size(); p++) {
          const PagePart found{m, on, static_cast<int>(p)};
          const Mark there = markOf(found, by < 0);
          // (A line of it that was since taken elsewhere is one like any other.)
          if (there.id != mark.id || !there.linked || m->paras[p].mark.id != mark.id) continue;
          const int from = std::min(there.part, mark.part), to = std::max(there.part, mark.part);
          if ((there.part - mark.part) * by <= 0 || (to != from + 1 && to != (from / kBlockParts + 1) * kBlockParts)) continue;
          *other = found;
          return true;
        }
      }
      return false;
    };
    PagePart other;
    while (parts.size() < kMost && beside(parts.front(), -1, &other)) parts.push_front(other);
    while (parts.size() < kMost && beside(parts.back(), 1, &other)) parts.push_back(other);
    return parts;
  }
  // Nothing of the text after it, or before it, on its page: else there is
  // no need to look at others.
  auto last = [&](int page, int para, bool foot) {
    const PageModel& m = *modelOf(doc, page);
    const Para& p = m.paras[static_cast<size_t>(para)];
    const Line& line = m.lines[static_cast<size_t>(foot ? p.lines.back() : p.lines.front())];
    if (!upright(line)) return false;
    for (const Sketch::Column& c : bodies.sketch(page).columns) {
      const bool mine = line.origin.x > c.left - 2.0f * line.em && line.origin.x < c.right;
      if (!mine) continue;
      for (const Sketch::Row& row : c.rows)
        if (row.prose && m.lines[static_cast<size_t>(row.main)].para != para &&
            (foot ? row.y > line.origin.y + 0.5f * line.em : row.y < line.origin.y - 0.5f * line.em))
          return false;
    }
    return true;
  };
  // The link between the text of two pages: the paragraph at the foot of the
  // first and the one at the head of the second.
  auto cut = [&](int first, PagePart* from, PagePart* to) {
    const Body& a = bodies.at(first);
    int nextPage = 0, nextColumn = 0;
    for (size_t c = a.columns.size(); c-- > 0;) {
      if (a.columns[c].rows.empty() || !bodies.next(first, static_cast<int>(c), &nextPage, &nextColumn)) continue;
      if (nextPage == first) continue;
      const Body& b = bodies.at(nextPage);
      const Body::Column& there = b.columns[static_cast<size_t>(nextColumn)];
      bool reaches = false;
      if (!bodies.links(a, a.columns[c], b, there, &reaches)) return false;
      *from = {a.m, first, a.m->lines[static_cast<size_t>(a.columns[c].rows.back().main)].para, reaches, there.left - a.columns[c].left,
               &a.columns[c]};
      *to = {b.m, nextPage, b.m->lines[static_cast<size_t>(there.rows.front().main)].para, false, 0, &there};
      return true;
    }
    return false;
  };
  PagePart from, to;
  while (parts.front().page > 0 && parts.size() < kMost && last(parts.front().page, parts.front().para, false)) {
    if (!cut(parts.front().page - 1, &from, &to) || to.para != parts.front().para) break;
    if (!parts.front().column) parts.front().column = to.column;
    parts.push_front(from);
  }
  while (parts.back().page + 1 < bodies.count() && parts.size() < kMost && last(parts.back().page, parts.back().para, true)) {
    if (!cut(parts.back().page, &from, &to) || from.para != parts.back().para) break;
    parts.back().reaches = from.reaches;
    parts.back().by = from.by;
    if (!parts.back().column) parts.back().column = from.column;
    parts.push_back(to);
  }
  return parts;
}

// One model of several pages, side by side as columns are. `first`: the
// number its first paragraph has there, for each page.
std::shared_ptr<PageModel> sideBySide(const std::vector<std::shared_ptr<PageModel>>& pages, std::vector<int>* first) {
  auto all = std::make_shared<PageModel>();
  all->page = pages.front()->page;
  all->revision = pages.front()->revision;
  all->pageCtm = pages.front()->pageCtm;
  float dx = 0;
  for (const std::shared_ptr<PageModel>& one : pages) {
    const PageModel& m = *one;
    const int sheet = static_cast<int>(all->sheets.size());
    const int runs = static_cast<int>(all->runs.size()), lines = static_cast<int>(all->lines.size());
    const int paras = static_cast<int>(all->paras.size());
    auto shift = [&](fz_quad q) {
      q.ul.x += dx, q.ur.x += dx, q.ll.x += dx, q.lr.x += dx;
      return q;
    };
    fz_rect bounds = m.bounds;
    bounds.x0 += dx;
    bounds.x1 += dx;
    all->sheets.push_back(Sheet{m.page, dx, bounds, lines, fz_concat(m.pageCtm, fz_translate(dx, 0))});
    all->bounds = sheet == 0 ? bounds : fz_union_rect(all->bounds, bounds);
    for (Run run : m.runs) {
      run.origin.x += dx;
      run.quad = shift(run.quad);
      if (run.line >= 0) run.line += lines;
      run.sheet = sheet;
      all->runs.push_back(std::move(run));
    }
    for (Drawing d : m.drawings) {
      d.quad = shift(d.quad);
      d.sheet = sheet;
      all->drawings.push_back(std::move(d));
    }
    for (PathInfo path : m.paths) {
      path.box.x0 += dx;
      path.box.x1 += dx;
      path.sheet = sheet;
      if (path.line >= 0) path.line += lines;
      all->paths.push_back(std::move(path));
    }
    for (Line line : m.lines) {
      line.origin.x += dx;
      line.quad = shift(line.quad);
      for (int& ri : line.runs) ri += runs;
      for (LineAtom& atom : line.atoms)
        if (atom.run >= 0) atom.run += runs;
      if (line.para >= 0) line.para += paras;
      line.sheet = sheet;
      all->lines.push_back(std::move(line));
    }
    for (Para para : m.paras) {
      for (int& li : para.lines) li += lines;
      para.left += dx, para.right += dx, para.edge += dx, para.inner += dx;
      for (Para::Part& p : para.parts) p.left += dx, p.right += dx;
      all->paras.push_back(std::move(para));
    }
    all->words.insert(m.words.begin(), m.words.end());
    all->setsIn = all->setsIn || m.setsIn;
    first->push_back(paras);
    dx += m.bounds.x1 - m.bounds.x0 + 72.0f;
  }
  return all;
}

// Makes a paragraph of a model one with what goes on after it.
void takeOver(PageModel& all, int index, Para&& whole) {
  readThrough(all, whole);
  for (int li : whole.lines) all.lines[static_cast<size_t>(li)].para = index;
  all.paras[static_cast<size_t>(index)] = std::move(whole);
}

// The parts of a paragraph in a model of all its pages, as one.
Para carriedOn(PageModel& all, const std::deque<PagePart>& parts, const std::vector<int>& first, size_t at) {
  auto part = [&](size_t i) {
    Para one = all.paras[static_cast<size_t>(first[at + i] + parts[i].para)];
    if (parts[i].column) measured(one, *parts[i].column, all.sheets[at + i].dx);
    return one;
  };
  Para whole = part(0);
  for (size_t i = 1; i < parts.size(); i++)
    carryOn(all, whole, part(i), parts[i - 1].by + all.sheets[at + i].dx - all.sheets[at + i - 1].dx, parts[i - 1].reaches);
  return whole;
}

Reading asOne(const std::deque<PagePart>& parts) {
  if (parts.size() < 2) return Reading{parts.front().m, parts.front().para};
  std::vector<std::shared_ptr<PageModel>> pages;
  for (const PagePart& part : parts) pages.push_back(part.m);
  std::vector<int> first;
  Reading out;
  out.model = sideBySide(pages, &first);
  out.para = first.front() + parts.front().para;
  takeOver(*out.model, out.para, carriedOn(*out.model, parts, first, 0));
  return out;
}

}  // namespace

Reading readingOf(Doc& doc, int page, int line) {
  Bodies bodies(doc);
  return asOne(partsOf(doc, bodies, page, line));
}

Reading readingOfTwo(Doc& doc, int page, int line, int otherPage, int otherLine, int* slot) {
  Bodies bodies(doc);
  const std::deque<PagePart> a = partsOf(doc, bodies, page, line);
  const std::deque<PagePart> b = partsOf(doc, bodies, otherPage, otherLine);
  // The one may end on the page where the other starts.
  const bool shared = a.back().page == b.front().page;
  std::vector<std::shared_ptr<PageModel>> pages;
  for (const PagePart& part : a) pages.push_back(part.m);
  for (size_t i = shared ? 1 : 0; i < b.size(); i++) pages.push_back(b[i].m);
  std::vector<int> first;
  Reading out;
  out.model = sideBySide(pages, &first);
  PageModel& m = *out.model;
  out.para = first.front() + a.front().para;
  Para whole = carriedOn(m, a, first, 0);
  Para rest = carriedOn(m, b, first, a.size() - (shared ? 1 : 0));
  *slot = static_cast<int>(whole.lines.size());
  const Line& foot = m.lines[static_cast<size_t>(whole.lines.back())];
  const Line& head = m.lines[static_cast<size_t>(rest.lines.front())];
  const bool single = whole.lines.size() < 2 && whole.mark.id == 0;
  const bool several = rest.lines.size() >= 2 || rest.mark.id != 0;
  Para::Part& last = whole.parts.back();
  Para::Part next = rest.parts.front();
  // How much further to the right the column of a line starts than the one
  // the first ends in.
  auto columnOf = [&](int li, float* left) {
    const Body& body = bodies.at(out.page(li));
    const int c = body.where.empty() ? -1 : body.where[static_cast<size_t>(out.number(li))].first;
    if (c < 0) return false;
    *left = body.columns[static_cast<size_t>(c)].left + out.sheet(li).dx;
    return true;
  };
  auto across = [&](int li) {
    float here = 0, there = 0;
    if (columnOf(whole.lines.back(), &here) && columnOf(li, &there)) return there - here;
    return out.sheet(li).dx - out.sheet(whole.lines.back()).dx;
  };
  const float by = across(rest.lines.front());
  next.left -= by;
  next.right -= by;
  if (single) {
    // A single line does not say where the lines after it start and end.
    const float end = startOf(foot) + foot.x1, other = startOf(head) + head.x1 - by;
    if (several) whole.leading = rest.leading;
    if (several && next.left < startOf(foot) + 0.5f * foot.em) last.left = next.left;
    if (several && next.right > end - 0.5f * foot.em)
      last.right = next.right;
    else if (whole.lone)
      last.right = std::max(end, other);
  }
  const bool under = foot.sheet == head.sheet && head.origin.y > foot.origin.y && std::fabs(by) < 0.5f * foot.em &&
                     std::min(last.right, next.right) - std::max(last.left, next.left) > 0;
  if (single && under && !several) {
    const float pitch = head.origin.y - foot.origin.y;
    if (pitch < 1.8f * foot.em) whole.leading = pitch;
  }
  // The one has a single shape: where the second stood in another, further in
  // or less wide, its lines take the first's.
  const bool alike = std::fabs(last.left - next.left) < 0.5f * foot.em &&
                     std::fabs(last.right - last.left - next.right + next.left) < 0.5f * foot.em;
  for (size_t p = under ? 1 : 0; p < rest.parts.size(); p++) {
    Para::Part part = rest.parts[p];
    if (!alike && !part.linked && !(p > 0 && rest.linkedAfter(0, static_cast<int>(p)))) {
      part.left = last.left + across(rest.lines[static_cast<size_t>(part.from)]);
      part.right = part.left + last.right - last.left;
    }
    part.from += *slot;
    whole.parts.push_back(part);
  }
  whole.lines.insert(whole.lines.end(), rest.lines.begin(), rest.lines.end());
  whole.left = whole.parts.back().left;
  whole.right = whole.parts.back().right;
  whole.justified = whole.justified || rest.justified;
  whole.wraps = true;
  whole.lone = false;
  whole.mark = Mark{};
  takeOver(m, out.para, std::move(whole));
  return out;
}

bool neighbourOf(Doc& doc, int page, int line, bool after, int* otherPage, int* otherLine) {
  Bodies bodies(doc);
  const std::deque<PagePart> parts = partsOf(doc, bodies, page, line);
  const PagePart& part = after ? parts.back() : parts.front();
  const PageModel& m = *part.m;
  const Para& para = m.paras[static_cast<size_t>(part.para)];
  const int li = after ? para.lines.back() : para.lines.front();
  auto of = [&](const PageModel& there, int on, int index) {
    const int number = there.lines[static_cast<size_t>(index)].para;
    if (number < 0) return false;
    // Another of the blocks it runs through itself.
    if (std::any_of(parts.begin(), parts.end(), [&](const PagePart& own) { return own.page == on && own.para == number; })) return false;
    const Para& other = there.paras[static_cast<size_t>(number)];
    *otherPage = on;
    *otherLine = after ? other.lines.front() : other.lines.back();
    return true;
  };
  // The parts of a formula, the cells of a table, an item and its number.
  auto plain = [](const PageModel& there, const Sketch::Row& row) {
    for (int one : row.lines)
      if (there.lines[static_cast<size_t>(one)].para != there.lines[static_cast<size_t>(row.main)].para)
        throw Error("locked", "Something stands beside this text, as in a table, a formula or a list, so the two stay apart.");
  };
  const Body& body = bodies.at(part.page);
  const std::pair<int, int> at = body.where.empty() ? std::pair<int, int>{-1, -1} : body.where[static_cast<size_t>(li)];
  if (at.first >= 0) {
    const Body::Column& column = body.columns[static_cast<size_t>(at.first)];
    plain(m, column.rows[static_cast<size_t>(at.second)]);
    for (int r = at.second + (after ? 1 : -1); r >= 0 && r < static_cast<int>(column.rows.size()); r += after ? 1 : -1) {
      const Sketch::Row& row = column.rows[static_cast<size_t>(r)];
      if (m.lines[static_cast<size_t>(row.main)].para == part.para) continue;
      const float y0 = after ? m.lines[static_cast<size_t>(li)].origin.y : row.y;
      const float y1 = after ? row.y - row.em : m.lines[static_cast<size_t>(li)].origin.y - row.em;
      for (const Thing& thing : body.things)
        if (thing.kind == 'd' && across(thing.box.x0, thing.box.x1, column.left, column.right) &&
            (thing.box.y0 + thing.box.y1) / 2 > y0 && (thing.box.y0 + thing.box.y1) / 2 < y1)
          return false;
      plain(m, row);
      return of(m, part.page, row.main);
    }
    int nextPage = 0, nextColumn = 0;
    if (after ? bodies.next(part.page, at.first, &nextPage, &nextColumn)
              : bodies.previous(part.page, at.first, &nextPage, &nextColumn)) {
      const Body& there = bodies.at(nextPage);
      const std::vector<Sketch::Row>& rows = there.columns[static_cast<size_t>(nextColumn)].rows;
      plain(*there.m, after ? rows.front() : rows.back());
      return of(*there.m, nextPage, (after ? rows.front() : rows.back()).main);
    }
    return false;
  }
  // No running text: the nearest line under it (or over it) on the page.
  const Line& own = m.lines[static_cast<size_t>(li)];
  if (!upright(own)) return false;
  int best = -1;
  for (size_t i = 0; i < m.lines.size(); i++) {
    const Line& other = m.lines[i];
    if (other.para == part.para || !upright(other) || blank(other)) continue;
    const float down = after ? other.origin.y - own.origin.y : own.origin.y - other.origin.y;
    if (down < 0.5f * own.em || !across(own.origin.x, own.origin.x + own.x1, other.origin.x, other.origin.x + other.x1)) continue;
    if (best < 0 || down < std::fabs(m.lines[static_cast<size_t>(best)].origin.y - own.origin.y)) best = static_cast<int>(i);
  }
  return best >= 0 && of(m, part.page, best);
}

json wholeJson(const Reading& reading) {
  const Para& para = reading.get();
  json out = paraJson(*reading.model, para);
  json lines = json::array(), pages = json::array();
  for (int li : para.lines) {
    lines.push_back(reading.number(li));
    pages.push_back(reading.page(li));
  }
  out["lines"] = std::move(lines);
  out["pages"] = std::move(pages);
  return out;
}

int newMark() {
  static std::mt19937 dice{std::random_device{}()};
  return static_cast<int>(std::uniform_int_distribution<int>(1, 0x3FFFFFFF)(dice));
}

Mark markOf(const PageModel& m, const Para& para, int part, int id) {
  const Para::Part& p = para.parts[static_cast<size_t>(part)];
  Mark mark;
  mark.id = id;
  mark.part = para.numberOf(part);
  mark.linked = para.linkedAfter(0);
  mark.width = p.right - p.left;
  mark.indent = startOf(m.lines[static_cast<size_t>(para.lines.front())]) - para.parts.front().left;
  mark.leading = para.leading;
  mark.justified = para.justified;
  return mark;
}

int endsOf(const Para& para, size_t slot) { return para.join[slot] == 2 ? 1 : para.join[slot] == 3 ? 2 : 0; }

namespace {

std::vector<std::pair<float, float>> columnsIn(Bodies& bodies, const Reading& reading) {
  const Para& para = reading.get();
  std::vector<std::pair<float, float>> out;
  for (const Para::Part& part : para.parts) {
    if (static_cast<size_t>(part.from) >= para.lines.size()) {  // nothing stands there yet
      out.push_back({0.0f, 0.0f});
      continue;
    }
    const int li = para.lines[static_cast<size_t>(part.from)];
    const Body& body = bodies.at(reading.page(li));
    const int c = body.where.empty() ? -1 : body.where[static_cast<size_t>(reading.number(li))].first;
    if (c < 0) {
      out.push_back({0.0f, 0.0f});
      continue;
    }
    const Body::Column& column = body.columns[static_cast<size_t>(c)];
    out.push_back({part.left - reading.sheet(li).dx - column.left, column.right - column.left});
  }
  return out;
}

}  // namespace

std::vector<std::pair<float, float>> columnsOf(Doc& doc, const Reading& reading) {
  Bodies bodies(doc);
  return columnsIn(bodies, reading);
}

void writeChanges(Doc& doc, const Changes& changes) {
  for (const auto& entry : changes)
    if (!entry.second.empty()) rewritePage(doc, entry.first, entry.second);
}

// ------------------------------------------- the paragraphs around it ------

std::vector<Kept> keptAround(Doc& doc, const Changes& changes, const Reading* own, const Flow* flow) {
  Bodies bodies(doc);
  std::vector<Kept> out;
  std::set<std::pair<int, int>> seen;  // paragraphs, by their page and number there
  for (int li : own ? own->get().lines : std::vector<int>()) {
    const auto m = modelOf(doc, own->page(li));
    seen.insert({m->page, m->lines[static_cast<size_t>(own->number(li))].para});
  }
  auto take = [&](int page, int index) {
    const auto on = modelOf(doc, page);
    // One that is marked already says itself what it is.
    if (index < 0 || !seen.insert({page, index}).second) return;
    const Para& there = on->paras[static_cast<size_t>(index)];
    if (there.mark.id != 0 || !there.wraps) return;
    const std::deque<PagePart> parts = partsOf(doc, bodies, page, there.lines.front());
    for (const PagePart& part : parts) seen.insert({part.page, part.para});
    const Reading reading = asOne(parts);
    const PageModel& m = *reading.model;
    const Para& para = reading.get();
    Kept one;
    one.text = para.text;
    one.mark = markOf(m, para, 0, 0);
    const std::vector<std::pair<float, float>> columns = columnsIn(bodies, reading);
    for (size_t k = 0; k < para.lines.size(); k++) {
      const int li = para.lines[k], number = reading.number(li);
      const Line& line = m.lines[static_cast<size_t>(li)];
      const size_t p = static_cast<size_t>(para.partOf(static_cast<int>(k)));
      const Para::Part& part = para.parts[p];
      Place at{reading.page(li), fz_make_point(line.origin.x - reading.sheet(li).dx, line.origin.y)};
      if (!flow || !flow->placeOf(at.page, number, &at)) {
        const auto mods = changes.find(at.page);
        if (mods != changes.end()) {
          const auto mod = mods->second.shows.find(m.runs[static_cast<size_t>(line.runs.front())].op);
          if (mod != mods->second.shows.end() && mod->second.move) {
            const fz_point by = fz_transform_vector(mod->second.delta, modelOf(doc, at.page)->pageCtm);
            at.origin = fz_make_point(at.origin.x + by.x, at.origin.y + by.y);
          }
        }
      }
      one.lines.push_back({at, part.right - part.left, endsOf(para, k), columns[p].first, columns[p].second,
                           para.text.substr(static_cast<size_t>(para.at[k]), static_cast<size_t>(para.len[k]))});
    }
    out.push_back(std::move(one));
  };
  for (const auto& entry : changes) {
    const size_t count = modelOf(doc, entry.first)->paras.size();
    for (size_t i = 0; i < count; i++) take(entry.first, static_cast<int>(i));
    // Text that ends at the foot of the page before, or starts at the head
    // of the next, may seem to go on from it, or no longer.
    for (int by : {-1, 1}) {
      const int page = entry.first + by;
      if (page < 0 || page >= bodies.count() || changes.count(page)) continue;
      const Body& body = bodies.at(page);
      for (const Body::Column& c : body.columns)
        if (!c.rows.empty()) take(page, body.m->lines[static_cast<size_t>((by < 0 ? c.rows.back() : c.rows.front()).main)].para);
    }
  }
  return out;
}

namespace {

std::u32string lettersOf(const std::u32string& text) {
  std::u32string out;
  for (char32_t ch : text)
    if (ch != U' ') out += ch;
  return out;
}

// The line that the text of a paragraph's line is in now: the one that starts
// where it does, or a longer one, when it ends right beside something else.
int lineWith(const PageModel& m, const Kept::Line& line) {
  const int at = lineAt(m, line.at.origin);
  if (at >= 0) return at;
  const int run = runAt(m, line.at.origin);
  return run < 0 ? -1 : m.runs[static_cast<size_t>(run)].line;
}

// The runs that show it there, by what they say; none when they do not say it.
std::vector<int> runsOf(const PageModel& m, const Kept::Line& line) {
  const int li = lineWith(m, line);
  if (li < 0) return {};
  const Line& there = m.lines[static_cast<size_t>(li)];
  const bool starts = lineAt(m, line.at.origin) == li;
  std::u32string rest = lettersOf(line.text), all = lettersOf(there.text);
  const bool broken = line.ends == 1 && !all.empty() && isHyphen(all.back());
  if (starts && (all == rest || (broken && all.substr(0, all.size() - 1) == rest))) return there.runs;
  std::vector<int> out;
  auto at = starts ? there.runs.begin() : std::find(there.runs.begin(), there.runs.end(), runAt(m, line.at.origin));
  for (; at != there.runs.end(); ++at) {
    std::u32string has;
    for (const Atom& atom : m.runs[static_cast<size_t>(*at)].atoms)
      if (atom.kind == Atom::Glyph) has += atom.text.empty() ? std::u32string(1, 0xFFFD) : atom.text == U"\u00A0" ? U"" : lettersOf(atom.text);
    if (rest.empty() && !has.empty() && !(line.ends == 1 && has.size() == 1 && isHyphen(has[0]))) break;
    if (!rest.empty() && rest.compare(0, has.size(), has) != 0) {
      // Its last word with the hyphen that breaks it, or what stands between.
      if (!(line.ends == 1 && has.size() == rest.size() + 1 && isHyphen(has.back()) && has.compare(0, rest.size(), rest) == 0))
        continue;
      has.pop_back();
    }
    rest.erase(0, has.size());
    out.push_back(*at);
  }
  if (rest.empty()) return out;
  return starts ? there.runs : std::vector<int>();
}

}  // namespace

void keep(Doc& doc, const std::vector<Kept>& paragraphs) {
  const int turns = 4;
  // Marked lines say nothing of the ones around them any more, so those are
  // looked at again.
  for (int turn = 0; turn < turns; turn++) {
    Bodies bodies(doc);
    std::vector<const Kept*> several, single;
    for (const Kept& one : paragraphs) {
      const Place& head = one.lines.front().at;
      const int line = lineWith(*modelOf(doc, head.page), one.lines.front());
      if (line < 0) continue;
      const Reading now = asOne(partsOf(doc, bodies, head.page, line));
      if (lettersOf(now.get().text) != lettersOf(one.text)) (one.lines.size() > 1 ? several : single).push_back(&one);
    }
    // A line that was taken into a paragraph is by itself again when that is marked.
    Changes marks;
    std::set<std::pair<int, int>> looked;  // the lines, by page and number, of those marked in this turn
    for (const Kept* one : several.empty() ? single : several) {
      const int id = newMark();
      int part = 0;
      std::vector<std::pair<std::shared_ptr<PageModel>, std::vector<int>>> lines;
      std::set<std::pair<int, int>> own;
      for (const Kept::Line& line : one->lines) {
        auto m = modelOf(doc, line.at.page);
        lines.push_back({m, runsOf(*m, line)});
        if (!lines.back().second.empty()) own.insert({m->page, m->runs[static_cast<size_t>(lines.back().second.front())].line});
      }
      if (std::any_of(lines.begin(), lines.end(), [](const auto& line) { return line.second.empty(); })) continue;
      // In one line with another that is marked now, it may be by itself then.
      if (turn + 1 < turns && std::any_of(own.begin(), own.end(), [&](const auto& line) { return looked.count(line) > 0; })) continue;
      looked.insert(own.begin(), own.end());
      for (size_t k = 0; k < lines.size(); k++) {
        const Kept::Line& line = one->lines[k];
        if (k > 0 && (line.at.page != one->lines[k - 1].at.page || line.at.origin.y < one->lines[k - 1].at.origin.y)) part++;
        Mark mark = one->mark;
        mark.id = id;
        mark.part = part;
        mark.width = line.width;
        mark.ends = line.ends;
        mark.in = line.in;
        mark.column = line.column;
        const PageModel& m = *lines[k].first;
        for (int ri : lines[k].second) {
          ShowMod& mod = showOf(m, ri, marks);
          mod.marked = true;
          mod.mark = mark;
        }
      }
    }
    if (marks.empty()) return;
    writeChanges(doc, marks);
  }
}

// -------------------------------------------------------------- flow ------

struct Flow::State {
  // A row as it comes to stand: one of a column's, or (`from` below 0) a new one.
  struct Cell {
    int from = -1;   // the column it was in, by its place among `stands`
    int row = 0;     // its number there, or among the new ones
    float y = 0;
    float pitch = 0;  // under the row before it
  };
  // A note, by the page and the column it stood in and its number there.
  struct Cited {
    int page = 0, column = 0, index = 0;
    bool operator==(const Cited& o) const { return page == o.page && column == o.column && index == o.index; }
  };
  // A column the text runs through.
  struct Stand {
    int page = 0, column = 0;
    const Body* body = nullptr;
    const Body::Column* text = nullptr;
    float head = 0;    // where its first row stands
    float foot = 0;    // where its last row stood
    float floor = 0;   // how low its rows may stand
    float low = 0;     // the same when the text cannot go on: under the usual foot, above what is there
    float bare = 0;    // the same when none of its notes is left
    bool closed = false;  // notes or a picture stand under it, higher than the usual foot
    bool said = false;    // the person said how low its text goes
    bool looked = false, on = false;
    bool linked = false;  // its last paragraph reads on in the next one
    int nextPage = 0, nextColumn = 0;
    // After the change.
    std::vector<Cell> cells;
    std::vector<char> gone;  // its rows that are no more there
    float tail = 0;          // where the last row stands now
    std::vector<Cited> notes;   // at its foot, when they are not those that stood there
    std::vector<float> noteAt;  // where the first line of each stands
    bool noted = false;
  };

  Doc& doc;
  mutable Bodies bodies;  // read as they are asked for
  std::deque<Stand> stands;
  std::vector<Flow::Row> fresh;
  Reading paragraph;
  int firstRow = 0;  // the first row under the paragraph, in the first column
  std::map<std::pair<int, int>, Mark> named;  // marks the caller gave to lines that stay
  std::map<std::pair<int, int>, int> counted;  // of a mark's number and a column: which part stands there
  std::map<int, float> limits;  // how low the person lets a column's text go
  std::set<int> looked;         // the pages of which it is known whether a paragraph is cut at the foot of a column
  bool filling = false;         // the first column takes rows back though it became no shorter
  std::set<size_t> pulls;       // the columns that rows came back to
  std::set<size_t> halts;       // and those that none come back to, since something stands in the way after them
  mutable size_t stuckAt = 0;   // the column at which there was no way on
  mutable std::map<std::pair<int, int>, Place> places;  // where each line stands then, when that was asked
  mutable bool placed = false;
  Flow::Signs signs;            // the raised signs of the paragraph, by where they are now
  std::set<std::pair<int, int>> without;  // its lines that are no more, or are written anew

  explicit State(Doc& d) : doc(d), bodies(d) {}

  Stand stand(int page, int column) {
    Stand out;
    out.page = page;
    out.column = column;
    out.body = &bodies.at(page);
    out.text = &out.body->columns[static_cast<size_t>(column)];
    const std::vector<Sketch::Row>& rows = out.text->rows;
    const float em = out.body->em, leading = out.body->leading;
    out.gone.assign(rows.size(), 0);
    out.foot = out.tail = rows.back().y;
    // The lowest line of the pages near it; one that is alone so low is odd.
    std::vector<float> feet;
    for (int on = std::max(0, page - kNear); on <= page + kNear && on < bodies.count(); on++) {
      std::vector<float> now, then;
      if (like(bodies.sketch(on).em, em))
        for (const Sketch::Column& c : bodies.sketch(on).columns)
          for (size_t i = c.rows.size(); i-- > 0;)
            if (c.rows[i].prose) {
              now.push_back(c.rows[i].y);
              break;
            }
      if (like(bodies.made(on).em, em)) then = bodies.made(on).feet;
      std::sort(now.begin(), now.end(), std::greater<float>());
      std::sort(then.begin(), then.end(), std::greater<float>());
      for (size_t i = 0; i < std::max(now.size(), then.size()); i++)
        feet.push_back(std::max(i < now.size() ? now[i] : 0, i < then.size() ? then[i] : 0));
    }
    std::sort(feet.begin(), feet.end(), std::greater<float>());
    float usual = feet.empty() ? out.foot : feet.front();
    if (feet.size() >= 3 && feet[0] - feet[1] > 0.6f * leading) usual = feet[1];
    usual = std::max(usual, endOfNotes(page));
    out.floor = std::max(out.foot, std::min(usual, out.text->under - 0.6f * leading - 0.25f * em));
    out.closed = out.text->under - 0.6f * leading - 0.25f * em < usual;
    // What stands at the foot of the page, under all its columns, such as its
    // number between two of them.
    float lowest = 0, footer = 1e9f;
    for (const Body::Column& c : out.body->columns)
      if (!c.rows.empty()) lowest = std::max(lowest, c.rows.back().y);
    for (size_t li = 0; li < out.body->m->lines.size(); li++) {
      const Line& line = out.body->m->lines[li];
      if (out.body->where[li].first < 0 && !blank(line) && line.origin.y > lowest + 0.3f * em)
        footer = std::min(footer, fz_rect_from_quad(line.quad).y0);
    }
    out.low = std::max(out.floor, std::min(std::min(out.text->under, footer) - 0.6f * leading, out.body->m->bounds.y1 - 30.0f) - 0.25f * em);
    const Feet& own = out.text->feet;
    if (!own.notes.empty()) out.bare = std::max(own.bottom, std::min(usual, own.beyond - 0.6f * leading - 0.25f * em));
    const Sketch::Row& first = rows.front();
    out.head = first.y;
    if (!like(first.em, em)) {
      // Something else stands there: a line of text goes where the text of
      // the other pages starts.
      const float top = usualHead(page, em);
      out.head = top > 0 && top < first.y + 0.3f * leading && top > first.y - 2.0f * leading
                     ? top
                     : first.y - 0.8f * std::max(0.0f, first.em - em);
    }
    return out;
  }

  // Where the notes of the pages near one end: so low may its text go as well,
  // when it has none. 0 when that does not show, or when two columns without
  // notes end at another height.
  float endOfNotes(int page) {
    const Body& own = bodies.at(page);
    std::vector<float> notes, text;
    for (int on = std::max(0, page - kNear); on <= page + kNear && on < bodies.count(); on++) {
      const Made& other = bodies.made(on);
      if (!like(other.em, own.em) || std::fabs(other.height - (own.m->bounds.y1 - own.m->bounds.y0)) > 2.0f) continue;
      for (const Made::Column& c : other.columns) {
        if (c.last <= 0) continue;
        if (!c.notes) text.push_back(c.last);
        else if (c.bottom > 0) notes.push_back(c.bottom);
      }
    }
    std::sort(notes.begin(), notes.end(), std::greater<float>());
    std::sort(text.begin(), text.end(), std::greater<float>());
    if (notes.empty() || (text.size() >= 2 && text[0] - text[1] < 0.1f * own.leading)) return 0;
    return notes.size() >= 2 && notes[0] - notes[1] > 0.6f * own.leading ? notes[1] : notes[0];
  }

  // Where the text of the pages near one starts, on most of them; 0 when
  // there is none.
  float usualHead(int page, float em) {
    std::vector<float> heads;
    for (int on = std::max(0, page - kNear); on <= page + kNear && on < bodies.count(); on++)
      if (like(bodies.made(on).em, em)) heads.insert(heads.end(), bodies.made(on).heads.begin(), bodies.made(on).heads.end());
    float best = 0;
    int most = 0;
    for (float y : heads) {
      int n = 0;
      for (float other : heads) n += std::fabs(other - y) < 1.5f ? 1 : 0;
      if (n > most || (n == most && y < best)) most = n, best = y;
    }
    return best;
  }

  // Whether the text goes on after a column, and where. A column that it does
  // go on from, with something under it, is as full as it was meant to be:
  // how much white is left there, its last line says, or over notes the pages
  // near it.
  void look(Stand& s) {
    if (s.looked) return;
    s.looked = true;
    follow(s);
    if (s.linked) bodies.made(s.page).runs = true;
    if (!s.on || !s.closed || s.said) return;
    float full = s.foot;
    const Made& made = bodies.made(s.page);
    if (static_cast<size_t>(s.column) < made.columns.size()) {
      const Made::Column& then = made.columns[static_cast<size_t>(s.column)];
      if (std::fabs(then.under - s.text->under) < 1.0f) full = std::max(full, then.last);
    }
    // Right over notes, also where it is not clear which is whose.
    if (!s.text->small.empty() && customOf(s.page).gap > 0) {
      const float first = s.text->small.front().y;
      if (s.text->under > first - s.text->feet.over - 1.0f) full = std::max(full, first - gapOver(s.page, s.text->feet));
    }
    s.floor = std::min(s.floor, full);
  }

  // The person's word on how low a column's text goes counts for more than
  // what the pages near it show, down to what stands under it.
  void obey(size_t i) {
    const auto limit = limits.find(static_cast<int>(i));
    if (limit == limits.end()) return;
    stands[i].floor = std::min(stands[i].low, limit->second);
    stands[i].said = true;
  }

  void follow(Stand& s) {
    if (!bodies.next(s.page, s.column, &s.nextPage, &s.nextColumn)) return;
    const Body& other = bodies.at(s.nextPage);
    const Body::Column& there = other.columns[static_cast<size_t>(s.nextColumn)];
    s.linked = bodies.links(*s.body, *s.text, other, there);
    if (s.linked) {
      s.on = true;
      return;
    }
    if (doc.stays && s.nextPage != s.page) return;
    if (s.text->doubt || there.doubt || there.picture) return;
    const Sketch::Row& head = there.rows.front();
    if (s.nextPage == s.page && head.y > s.foot - s.body->leading) return;  // not beside it
    // How many lines it could still have taken: a page left half empty ends
    // there on purpose, also where all the pages near it do.
    const fz_rect& sheet = s.body->m->bounds;
    const float full = std::max(s.floor, std::min(sheet.y0 + 0.68f * (sheet.y1 - sheet.y0), s.text->under - s.body->leading));
    const float left = (full - s.foot) / s.body->leading;
    if (head.em > 1.5f * s.body->em || left > (head.heading ? 5.0f : 8.0f)) return;
    // Text that starts lower than on the other pages is an opening.
    const float top = usualHead(s.nextPage, s.body->em);
    if (top > 0 && head.y > top + 1.6f * s.body->leading) return;
    // Full pages that each end with a whole paragraph, one after another: by
    // chance that is rare, and by design it is a page for each letter or
    // entry. With fewer of them to go by the text goes on, and that is said
    // (onLooks).
    if (standAlone(s.page)) return;
    s.on = true;
  }

  // Where that is another page than the change is on, the person is told
  // which one: room can be made there.
  [[noreturn]] void stuck(size_t i, const char* why) const {
    stuckAt = i;
    if (stands[i].page == stands.front().page) noRoom();
    throw Error("no-room", "There is no room left for another line. The text after this paragraph runs on to page " +
                               std::to_string(stands[i].page + 1) + why);
  }

  Stand& after(size_t i) {
    look(stands[i]);
    if (!stands[i].on) stuck(i, kFull);
    if (i + 1 >= kMost) stuck(i, kFar);
    if (i + 1 == stands.size()) {
      stands.push_back(stand(stands[i].nextPage, stands[i].nextColumn));
      obey(i + 1);
    }
    return stands[i + 1];
  }

  const Sketch::Row& rowOf(const Cell& cell) const {
    return stands[static_cast<size_t>(cell.from)].text->rows[static_cast<size_t>(cell.row)];
  }

  bool mine(int page, int line) const {
    for (int li : paragraph.get().lines)
      if (paragraph.page(li) == page && paragraph.number(li) == line) return true;
    return false;
  }

  // Which paragraph a row is of: its page and number there, the first part
  // standing for all; the changed one is (-1, 0).
  std::pair<int, int> keyOf(int from, int row) const {
    if (from < 0) return {-1, 0};
    const Stand* s = &stands[static_cast<size_t>(from)];
    int line = s->text->rows[static_cast<size_t>(row)].main;
    if (mine(s->page, line)) return {-1, 0};
    int para = s->body->m->lines[static_cast<size_t>(line)].para;
    while (from > 0 && stands[static_cast<size_t>(from) - 1].linked &&
           s->body->m->lines[static_cast<size_t>(s->text->rows.front().main)].para == para) {
      s = &stands[static_cast<size_t>(--from)];
      line = s->text->rows.back().main;
      if (mine(s->page, line)) return {-1, 0};
      para = s->body->m->lines[static_cast<size_t>(line)].para;
    }
    return {s->page, para};
  }

  // How far under a row the first of the rows that follow it goes, when the
  // two did not stand one under the other before.
  float junction(std::pair<int, int> before, int from, int row) {
    const Stand& s = stands[static_cast<size_t>(from)];
    const Sketch::Row& next = s.text->rows[static_cast<size_t>(row)];
    const PageModel& m = *s.body->m;
    const int para = m.lines[static_cast<size_t>(next.main)].para;
    if (before == keyOf(from, row)) {
      const Para& p = m.paras[static_cast<size_t>(para)];
      const float own = p.lines.size() >= 2 || p.mark.id != 0 ? p.leading : s.body->leading;
      return own > 0.5f * next.em ? own : s.body->leading;
    }
    if (next.heading) {
      // As far as other headings of its size stand under their text.
      std::vector<float> gaps;
      for (int by = -kNear; by <= kNear; by++) {
        const int page = s.page + by;
        if (page < 0 || page >= bodies.count()) continue;
        for (const Body::Column& c : bodies.at(page).columns)
          for (size_t r = 1; r < c.rows.size(); r++)
            if (c.rows[r].heading && !c.rows[r - 1].heading && like(c.rows[r].em, next.em))
              gaps.push_back(c.rows[r].y - c.rows[r - 1].y);
      }
      return gaps.empty() ? 1.8f * s.body->leading + (next.em - s.body->em) : median(gaps);
    }
    return s.body->leading + s.body->apart;
  }

  // ------------------------------------------------------------ notes ----

  // A note goes with its mark: it stands at the foot of the column that has
  // the row with the mark. The last line of a column's notes stays where it
  // is, so each note more leaves the text over them less room.

  const Feet& feetOf(const Cited& c) const { return bodies.at(c.page).columns[static_cast<size_t>(c.column)].feet; }
  const Note& noteOf(const Cited& c) const { return feetOf(c).notes[static_cast<size_t>(c.index)]; }

  // The note that a sign is the mark of, when that is known.
  bool noteBy(const Anew::Name& sign, Cited* out) const {
    const Body& body = bodies.at(sign.page);
    const int c = body.where.empty() ? -1 : body.where[static_cast<size_t>(sign.line)].first;
    if (c < 0 || !body.columns[static_cast<size_t>(c)].feet.known) return false;
    const std::vector<Note>& notes = body.columns[static_cast<size_t>(c)].feet.notes;
    for (size_t n = 0; n < notes.size(); n++)
      if (notes[n].line == sign.line && notes[n].atom == sign.atom) {
        *out = {sign.page, c, static_cast<int>(n)};
        return true;
      }
    return false;
  }
  // Whether a letter may be the mark of a note, on a page where it is not
  // clear which note is whose.
  bool doubtful(const Anew::Name& sign) const {
    const Body& body = bodies.at(sign.page);
    const int c = body.where.empty() ? -1 : body.where[static_cast<size_t>(sign.line)].first;
    if (c < 0 || !body.columns[static_cast<size_t>(c)].notes || body.columns[static_cast<size_t>(c)].feet.known) return false;
    for (const Raised& one : raisedIn(*body.m, sign.line))
      if (one.atom == sign.atom) return !one.power;
    return false;
  }

  std::vector<Cited> marksOf(const std::vector<Anew::Name>& names) const {
    std::vector<Cited> out;
    Cited one;
    for (const Anew::Name& name : names)
      if (noteBy(name, &one)) out.push_back(one);
    return out;
  }
  // The notes whose marks a row has now.
  std::vector<Cited> citedIn(const Stand& s, int row) const {
    std::vector<Cited> out;
    const Feet& feet = s.text->feet;
    for (int li : s.text->rows[static_cast<size_t>(row)].lines) {
      const auto anew = signs.lines.find({s.page, li});
      if (anew != signs.lines.end()) {
        for (const Cited& one : marksOf(anew->second)) out.push_back(one);
        continue;
      }
      for (size_t n = 0; n < feet.notes.size() && feet.known; n++)
        if (feet.notes[n].line == li) out.push_back({s.page, s.column, static_cast<int>(n)});
    }
    return out;
  }
  std::vector<Cited> citedBy(const Cell& cell) const {
    if (cell.from >= 0) return citedIn(stands[static_cast<size_t>(cell.from)], cell.row);
    return static_cast<size_t>(cell.row) < signs.rows.size() ? marksOf(signs.rows[static_cast<size_t>(cell.row)]) : std::vector<Cited>();
  }
  // All that the rows of a column have, down to its cell number `cells`.
  std::vector<Cited> citedOver(size_t i, size_t cells) const {
    const Stand& s = stands[i];
    std::vector<Cited> out;
    auto take = [&](const std::vector<Cited>& some) { out.insert(out.end(), some.begin(), some.end()); };
    for (int r = 0; i == 0 && r < firstRow; r++)
      if (!s.gone[static_cast<size_t>(r)]) take(citedIn(s, r));
    for (size_t k = 0; k < cells; k++) take(citedBy(s.cells[k]));
    return out;
  }

  // Whether a note stays where it is, whatever the text does: its mark is in
  // no column, or was taken out, or the notes there are not clear.
  bool rests(const Cited& c) const {
    const Note& note = noteOf(c);
    if (note.line < 0 || !feetOf(c).known) return true;
    const std::pair<int, int> line{c.page, note.line};
    if (!signs.lines.count(line) && !without.count(line)) return false;
    const Anew::Name name{c.page, note.line, note.atom};
    for (const auto& row : signs.rows)
      if (std::find(row.begin(), row.end(), name) != row.end()) return false;
    for (const auto& entry : signs.lines)
      if (std::find(entry.second.begin(), entry.second.end(), name) != entry.second.end()) return false;
    return true;
  }
  // The notes at a column's foot in their order, when its rows have the
  // marks of those in `cited`.
  std::vector<Cited> footOf(const Stand& s, const std::vector<Cited>& cited) const {
    std::vector<Cited> own, out;
    for (size_t n = 0; n < s.text->feet.notes.size(); n++) {
      const Cited one{s.page, s.column, static_cast<int>(n)};
      if (rests(one)) own.push_back(one);
    }
    size_t next = 0;
    auto upTo = [&](int index) {
      while (next < own.size() && own[next].index < index) out.push_back(own[next++]);
    };
    // What goes on from the page before comes first.
    while (next < own.size() && noteOf(own[next]).sign.empty()) out.push_back(own[next++]);
    for (const Cited& c : cited) {
      const std::pair<int, int> there{c.page, c.column}, here{s.page, s.column};
      upTo(there == here ? c.index : there > here ? 1 << 20 : 0);
      out.push_back(c);
    }
    upTo(1 << 20);
    return out;
  }
  bool asRead(const Stand& s, const std::vector<Cited>& foot) const {
    if (foot.size() != s.text->feet.notes.size()) return false;
    for (size_t n = 0; n < foot.size(); n++)
      if (!(foot[n] == Cited{s.page, s.column, static_cast<int>(n)})) return false;
    return true;
  }

  // How notes are set on the pages near one: how close the text comes to
  // them, and how far each stands under the one before it.
  struct Custom {
    float gap = 0, apart = 0;  // 0: it does not show
  };
  Custom customOf(int page) const {
    Custom out;
    std::vector<float> aparts, pitches;
    for (int on = std::max(0, page - kNear); on <= page + kNear && on < bodies.count(); on++)
      for (const Made::Column& c : bodies.made(on).columns) {
        if (c.gap > 0) out.gap = out.gap > 0 ? std::min(out.gap, c.gap) : c.gap;
        if (c.apart > 0) aparts.push_back(c.apart);
        if (c.pitch > 0) pitches.push_back(c.pitch);
      }
    out.apart = !aparts.empty() ? median(aparts) : median(pitches);
    return out;
  }
  // How close the text of a page comes to notes like these.
  float gapOver(int page, const Feet& like) const {
    const Body& body = bodies.at(page);
    const float seen = customOf(page).gap;
    return seen > 0 ? std::max(seen, like.over + 0.5f * body.leading) : like.over + 0.6f * body.leading + 0.1f * body.em;
  }

  // Where the first line of each note at a column's foot comes to stand.
  std::vector<float> placesOf(const Stand& s, const std::vector<Cited>& foot) const {
    std::vector<float> out(foot.size(), 0);
    if (foot.empty()) return out;
    float y = s.text->feet.notes.empty() ? feetOf(foot.front()).bottom : s.text->feet.bottom;
    float apart = 0;
    for (size_t n = foot.size(); n-- > 0;) {
      const std::vector<Sketch::Row>& rows = noteOf(foot[n]).rows;
      y -= rows.back().y - rows.front().y;
      out[n] = y;
      if (n == 0) break;
      const Cited &before = foot[n - 1], &own = foot[n];
      if (before.page == own.page && before.column == own.column && before.index + 1 == own.index) {
        y -= rows.front().y - noteOf(before).rows.back().y;
        continue;
      }
      if (apart <= 0) apart = customOf(s.page).apart;
      if (apart <= 0) apart = 1.2f * rows.front().em;
      y -= apart;
    }
    return out;
  }

  // How low the last row of a column may stand over such notes, give or take
  // `allow` of the leading where they are the ones that stood there. `low`:
  // with nothing usual about it.
  float floorOver(size_t i, const std::vector<Cited>& foot, float allow, bool low = false) const {
    const Stand& s = stands[i];
    const float usual = low ? s.low : s.floor, leading = s.body->leading;
    if (asRead(s, foot)) return usual + allow * leading;
    const Feet& own = s.text->feet;
    float out = own.notes.empty() ? usual : s.bare;
    if (!foot.empty()) {
      const Feet& like = own.notes.empty() ? feetOf(foot.front()) : own;
      const float top = placesOf(s, foot).front(), gap = gapOver(s.page, like);
      out = own.notes.empty() ? std::min(usual, top - gap) : std::max(usual + top - own.notes.front().rows.front().y, top - gap);
    }
    const auto limit = limits.find(static_cast<int>(i));
    return (limit == limits.end() ? out : std::min(out, limit->second)) + std::min(allow, 0.02f) * leading;
  }

  // Whether its last lines stand at the foot of the next column.
  bool torn(const Cited& c) const {
    if (c.index + 1 < static_cast<int>(feetOf(c).notes.size())) return false;
    for (int page = c.page; page <= c.page + 1 && page < bodies.count(); page++) {
      const std::vector<Body::Column>& columns = bodies.at(page).columns;
      for (size_t k = page == c.page ? static_cast<size_t>(c.column) + 1 : 0; k < columns.size(); k++)
        if (!columns[k].small.empty()) return !columns[k].feet.notes.empty() && columns[k].feet.notes.front().sign.empty();
    }
    return false;
  }

  // Whether notes can go to the foot of a column that they do not stand in.
  bool canFollow(const std::vector<Cited>& notes, int page, int column) const {
    const Body& body = bodies.at(page);
    const Body::Column& to = body.columns[static_cast<size_t>(column)];
    for (const Cited& c : notes) {
      if (c.page == page && c.column == column) continue;
      const Body& from = bodies.at(c.page);
      const Feet& feet = feetOf(c);
      if (!to.feet.known || !feet.known || torn(c)) return false;
      if (to.feet.notes.empty()) {
        // A page like its own, with nothing where the notes are to stand.
        const fz_rect &a = from.m->bounds, &b = body.m->bounds;
        if (std::fabs((a.y1 - a.y0) - (b.y1 - b.y0)) > 2.0f || to.under < feet.bottom + 0.2f * noteOf(c).rows.back().em) return false;
        if (feet.rule >= 0 && !carries(from.m->paths[static_cast<size_t>(feet.rule)])) return false;
      }
      if (c.page == page) continue;
      for (const Sketch::Row& row : noteOf(c).rows)
        for (int li : row.lines)
          if (!portable(*from.m, li)) return false;
    }
    return true;
  }
  // Whether they can stand one after the other: their numbers rise.
  bool inOrder(const std::vector<Cited>& notes) const {
    std::set<std::u32string> seen;
    int last = -1;
    for (const Cited& c : notes) {
      const std::u32string& sign = noteOf(c).sign;
      if (sign.empty()) continue;
      const int n = numberOf(sign);
      if (!seen.insert(sign).second || (n >= 0 && n <= last)) return false;
      if (n >= 0) last = n;
    }
    return true;
  }

  // Settles which notes stand where, when all rows have their places.
  void settleNotes() {
    std::set<int> pages;
    for (size_t i = 0; i < stands.size(); i++) {
      Stand& s = stands[i];
      const std::vector<Cited> cited = citedOver(i, s.cells.size());
      const std::vector<Cited> foot = footOf(s, cited);
      if (asRead(s, foot)) continue;
      if (!canFollow(cited, s.page, s.column)) stuck(i, kBarred);
      s.noted = true;
      s.notes = foot;
      s.noteAt = placesOf(s, foot);
      pages.insert(s.page);
    }
    // All of a page's notes, with those of columns that the change does not
    // reach.
    for (int page : pages) {
      std::vector<Cited> all;
      size_t on = 0;
      const std::vector<Body::Column>& columns = bodies.at(page).columns;
      for (size_t c = 0; c < columns.size(); c++) {
        const auto s = std::find_if(stands.begin(), stands.end(), [&](const Stand& one) {
          return one.page == page && one.column == static_cast<int>(c) && one.noted;
        });
        if (s != stands.end()) {
          on = static_cast<size_t>(s - stands.begin());
          all.insert(all.end(), s->notes.begin(), s->notes.end());
          continue;
        }
        for (size_t n = 0; n < columns[c].feet.notes.size(); n++) all.push_back({page, static_cast<int>(c), static_cast<int>(n)});
      }
      if (!inOrder(all)) stuck(on, kBarred);
    }
  }

  // Whether a sign that may be the mark of a note, where the notes are not
  // clear, went to another column in a new row.
  // The first page that lines went over to by the look of the pages alone:
  // no paragraph near is cut by a page's foot. -1: there is none.
  int onLooks() const {
    for (size_t i = 0; i + 1 < stands.size(); i++) {
      if (stands[i].linked || stands[i].page == stands[i + 1].page) continue;
      bool over = false;
      for (const Cell& cell : stands[i + 1].cells) over = over || cell.from <= static_cast<int>(i);
      if (over && !const_cast<State*>(this)->runsNear(stands[i].page)) return stands[i + 1].page;
    }
    return -1;
  }

  bool strayed() const {
    for (const Stand& s : stands)
      for (const Cell& cell : s.cells) {
        if (cell.from >= 0 || static_cast<size_t>(cell.row) >= signs.rows.size()) continue;
        for (const Anew::Name& name : signs.rows[static_cast<size_t>(cell.row)]) {
          const Body& body = bodies.at(name.page);
          if (body.where.empty() || (name.page == s.page && body.where[static_cast<size_t>(name.line)].first == s.column)) continue;
          if (doubtful(name)) return true;
        }
      }
    return false;
  }

  // Whether a line can be written on another page just as it is.
  static bool portable(const PageModel& m, int li) {
    const Line& line = m.lines[static_cast<size_t>(li)];
    if (!line.editable) return false;
    for (int ri : line.runs) {
      const Run& run = m.runs[static_cast<size_t>(ri)];
      if (run.render != 0 || !run.font || run.font->vertical) return false;
    }
    for (const PathInfo& path : m.paths)
      if (path.line == li && !carries(path)) return false;
    return true;
  }

  // The row of a column that a thin rule is drawn with; -1 when it is with none.
  int rowWith(const Stand& s, const Thing& thing) const {
    const int line = lineWith(s, thing);
    if (line >= 0) return s.body->where[static_cast<size_t>(line)].second;
    for (size_t r = 0; r < s.text->rows.size(); r++)
      if (ofRow(thing.box, s.text->rows[r])) return static_cast<int>(r);
    return -1;
  }
  // The line of the column whose words it is drawn for, when that is known.
  int lineWith(const Stand& s, const Thing& thing) const {
    if (thing.kind != 'p') return -1;
    const int line = s.body->m->paths[static_cast<size_t>(thing.index)].line;
    return line >= 0 && s.body->where[static_cast<size_t>(line)].first == s.column ? line : -1;
  }

  // Whether a row can be written on another page: all its text is known and
  // drawn plainly, what is drawn with it can be drawn there too, and no
  // picture belongs to it, nor a note that is not clear beyond doubt.
  bool crosses(int from, int row) const {
    const Stand& s = stands[static_cast<size_t>(from)];
    const PageModel& m = *s.body->m;
    const Sketch::Row& r = s.text->rows[static_cast<size_t>(row)];
    for (int li : r.lines) {
      const Line& line = m.lines[static_cast<size_t>(li)];
      if (!portable(m, li)) return false;
      if (!s.text->notes || s.text->feet.known) continue;
      for (int ri : line.runs) {
        const Run& run = m.runs[static_cast<size_t>(ri)];
        // A raised figure or sign: the mark of a note.
        if (run.em < 0.85f * line.em && liftOf(run, line) > 0.15f * line.em) {
          bool sign = run.glyphs > 0 && run.glyphs <= 4;
          for (const Atom& atom : run.atoms)
            for (char32_t ch : atom.text) sign = sign && !isLetter(ch);
          if (sign) return false;
        }
      }
    }
    for (const Thing& thing : s.body->things) {
      if (!across(thing.box.x0, thing.box.x1, s.text->left, s.text->right) || thing.box.y1 - thing.box.y0 >= 6.0f * s.body->leading)
        continue;
      if (thing.kind == 'd' && thing.box.y0 < r.y && thing.box.y1 > r.top + 0.2f * r.em) return false;
      if (rowWith(s, thing) == row && (lineWith(s, thing) < 0 || !carries(m.paths[static_cast<size_t>(thing.index)]))) return false;
    }
    return true;
  }

  // The rows a picture or a shape stands by: the first whose baseline is
  // under its top, and the last whose baseline is over its bottom.
  void rowsBy(const Stand& s, const Thing& thing, int* first, int* last) const {
    const std::vector<Sketch::Row>& rows = s.text->rows;
    *first = *last = rowWith(s, thing);
    if (*first >= 0) return;
    *first = static_cast<int>(rows.size());
    for (size_t r = 0; r < rows.size(); r++) {
      if (rows[r].y > thing.box.y0) *first = std::min(*first, static_cast<int>(r));
      if (rows[r].y < thing.box.y1) *last = static_cast<int>(r);
    }
  }

  // Where a row stands that comes to the head of a column: one of larger
  // letters, such as a heading, a little lower than a line of text.
  static float headFor(const Stand& s, float em) {
    return like(em, s.body->em) ? s.head : s.head + 0.8f * std::max(0.0f, em - s.body->em);
  }

  // Puts the rows a column has now one under the other: first those carried
  // to its head, then what is left of its own.
  void seat(size_t i, const std::vector<Cell>& carried) {
    Stand& s = stands[i];
    const std::vector<Sketch::Row>& rows = s.text->rows;
    s.cells.clear();
    float at = s.head;
    for (size_t k = 0; k < carried.size(); k++) {
      Cell cell = carried[k];
      if (k > 0) at += cell.pitch;
      else if (cell.from >= 0) at = headFor(s, rowOf(cell).em);
      cell.y = at;
      s.cells.push_back(cell);
    }
    int before = -1;
    for (size_t r = 0; r < rows.size(); r++) {
      if (s.gone[r]) continue;
      Cell cell;
      cell.from = static_cast<int>(i);
      cell.row = static_cast<int>(r);
      if (before >= 0) {
        cell.pitch = rows[r].y - rows[static_cast<size_t>(before)].y;
        at += cell.pitch;
      } else if (!s.cells.empty()) {
        cell.pitch = junction(keyOf(s.cells.back().from, s.cells.back().row), cell.from, cell.row);
        at += cell.pitch;
      } else if (r == 0) {
        at = rows[0].y;
      } else {
        at = headFor(s, rows[r].em);
      }
      cell.y = at;
      s.cells.push_back(cell);
      before = static_cast<int>(r);
    }
    if (!s.cells.empty()) s.tail = s.cells.back().y;
  }

  // Whether the pages near one look like each other but stand each for
  // itself: at least three of them are full to the foot, and none hands on a
  // paragraph.
  bool standAlone(int page) {
    if (runsNear(page)) return false;
    int whole = 0;
    for (int on = std::max(0, page - kNear); on <= page + kNear && on < bodies.count(); on++) {
      const Body& body = bodies.at(on);
      for (size_t c = 0; c < body.columns.size(); c++) {
        const Body::Column& column = body.columns[c];
        int next = 0, there = 0;
        if (column.rows.size() < 6 || !bodies.next(on, static_cast<int>(c), &next, &there)) continue;
        const fz_rect& sheet = body.m->bounds;
        if (column.rows.back().y >= sheet.y0 + 0.68f * (sheet.y1 - sheet.y0)) whole++;
      }
    }
    return whole >= 3;
  }

  // Whether text is known to run on from column to column near a page: a
  // paragraph is cut there. Slides, or a page for each entry, show none.
  bool runsNear(int page) {
    for (int on = std::max(0, page - kNear); on <= page + kNear && on < bodies.count(); on++) {
      bool& runs = bodies.made(on).runs;
      if (!runs && looked.insert(on).second) {
        const Body& body = bodies.at(on);
        for (size_t c = 0; c < body.columns.size() && !runs; c++) {
          int next = 0, column = 0;
          if (body.columns[c].rows.empty() || !bodies.next(on, static_cast<int>(c), &next, &column)) continue;
          const Body& other = bodies.at(next);
          runs = bodies.links(body, body.columns[c], other, other.columns[static_cast<size_t>(column)]);
        }
      }
      if (runs) return true;
    }
    return false;
  }

  // The rows at the head of the next column that have room in this one under
  // a row that stands at `at`, of the paragraph `key`; `cited`: the notes
  // that this column has the marks of, down to there.
  std::vector<Cell> roomFor(size_t i, float at, std::pair<int, int> key, std::vector<Cited> cited) {
    const Stand &s = stands[i], &n = stands[i + 1];
    const std::vector<Sketch::Row>& rows = n.text->rows;
    std::vector<Cell> out;
    int left = 0;
    for (char gone : n.gone) left += gone ? 0 : 1;
    // What stands between the rows of a column stays with them; what is drawn
    // for the words of one goes along.
    int block = static_cast<int>(rows.size());
    for (const Thing& thing : n.body->things) {
      if (!across(thing.box.x0, thing.box.x1, n.text->left, n.text->right) || rowWith(n, thing) >= 0) continue;
      int first, last;
      rowsBy(n, thing, &first, &last);
      if (first < block && !overText(thing.box, rows.front())) block = first;
    }
    int before = -1;
    float floor = floorOver(i, footOf(s, cited), 0.1f);
    for (size_t r = 0; r < rows.size() && left > 1; r++) {
      if (n.gone[r]) continue;
      const float pitch = before < 0 ? junction(key, static_cast<int>(i) + 1, static_cast<int>(r))
                                     : rows[r].y - rows[static_cast<size_t>(before)].y;
      const std::vector<Cited> its = citedIn(n, static_cast<int>(r));
      if (!its.empty()) {
        // It brings its notes back, and they take room from it.
        cited.insert(cited.end(), its.begin(), its.end());
        const std::vector<Cited> foot = footOf(s, cited);
        if (!canFollow(its, s.page, s.column) || !inOrder(foot)) break;
        floor = floorOver(i, foot, 0.1f);
      }
      if (at + pitch > floor || static_cast<int>(r) >= block) break;
      if (n.page != s.page && !crosses(static_cast<int>(i) + 1, static_cast<int>(r))) break;
      at += pitch;
      Cell cell;
      cell.from = static_cast<int>(i) + 1;
      cell.row = static_cast<int>(r);
      cell.y = at;
      cell.pitch = pitch;
      out.push_back(cell);
      before = static_cast<int>(r);
      left--;
    }
    // No heading is left at the foot without its text, and no line comes back
    // alone of a paragraph that starts over there.
    auto alone = [&](const Sketch::Row& row) {
      const int para = n.body->m->lines[static_cast<size_t>(row.main)].para;
      if (row.heading || s.linked || para < 0) return row.heading;
      const std::vector<int>& lines = n.body->m->paras[static_cast<size_t>(para)].lines;
      return lines.size() > 1 && lines.front() == row.main;
    };
    while (!out.empty() && alone(rowOf(out.back()))) out.pop_back();
    return out;
  }

  // Whether a column ends too short under a row that stands at `at`, over the
  // notes in `cited`: other rows would have found room there.
  bool wanting(size_t i, float at, const std::vector<Cited>& cited) const {
    return floorOver(i, footOf(stands[i], cited), 0.1f) - at > kShort * stands[i].body->leading;
  }
  // The notes whose marks its rows had before the change.
  std::vector<Cited> citedBefore(size_t i) const {
    const Stand& s = stands[i];
    std::vector<Cited> out;
    for (size_t n = 0; n < s.text->feet.notes.size(); n++) {
      const Cited one{s.page, s.column, static_cast<int>(n)};
      if (!rests(one)) out.push_back(one);
    }
    return out;
  }

  // Takes rows back from the head of the next column when there is room.
  bool pull(size_t i) {
    look(stands[i]);
    if (!stands[i].on || limits.count(static_cast<int>(i)) || halts.count(i) || i + 1 >= kMost) return false;
    if (stands[i].tail > stands[i].foot - 0.3f * stands[i].body->leading && !(filling && i == 0)) return false;
    Stand& n = after(i);
    Stand& s = stands[i];
    const std::vector<Cited> cited = citedOver(i, s.cells.size());
    // Between two paragraphs a column may end a little short.
    if (!s.linked && (!wanting(i, s.tail, cited) || !runsNear(s.page))) return false;
    const std::pair<int, int> last = s.cells.empty() ? std::pair<int, int>{-1, 0} : keyOf(s.cells.back().from, s.cells.back().row);
    const std::vector<Cell> back = roomFor(i, s.tail, last, cited);
    if (back.empty()) return false;
    if (!s.linked) {
      // Where it had been shorter than that, the next one starts there on purpose.
      const std::vector<Cited> had = citedBefore(i);
      const int end = static_cast<int>(s.text->rows.size()) - 1;
      if (wanting(i, s.foot, had) && !roomFor(i, s.foot, keyOf(static_cast<int>(i), end), had).empty()) return false;
    }
    for (const Cell& cell : back) {
      n.gone[static_cast<size_t>(cell.row)] = 1;
      s.cells.push_back(cell);
    }
    s.tail = s.cells.back().y;
    pulls.insert(i);
    return true;
  }

  // Cuts off the rows of a column that stand under its floor.
  std::vector<Cell> overflow(size_t i) {
    Stand& s = stands[i];
    if (s.closed) look(s);
    size_t keep = 0;
    std::vector<Cited> cited = citedOver(i, 0);
    float floor = floorOver(i, footOf(s, cited), 0.3f);
    for (; keep < s.cells.size(); keep++) {
      const std::vector<Cited> its = citedBy(s.cells[keep]);
      if (!its.empty()) {
        cited.insert(cited.end(), its.begin(), its.end());
        floor = floorOver(i, footOf(s, cited), 0.3f);
      }
      if (s.cells[keep].y > floor) break;
    }
    if (keep == s.cells.size()) return {};
    look(s);
    while (keep > 0 && s.cells[keep - 1].from >= 0 && rowOf(s.cells[keep - 1]).heading) keep--;
    bool can = s.on && (keep > 0 || i == 0);
    for (size_t k = keep; k < s.cells.size() && can; k++)
      can = (s.cells[k].from < 0 || s.nextPage == s.page || crosses(s.cells[k].from, s.cells[k].row)) &&
            canFollow(citedBy(s.cells[k]), s.nextPage, s.nextColumn);
    if (!can) {
      // A line or two lower than usual, when nothing is there.
      if (s.cells.back().y <= floorOver(i, footOf(s, citedOver(i, s.cells.size())), 0, true)) return {};
      stuck(i, s.on ? kBarred : kFull);
    }
    std::vector<Cell> out(s.cells.begin() + static_cast<std::ptrdiff_t>(keep), s.cells.end());
    s.cells.resize(keep);
    return out;
  }

  // How far a column's own rows moved: all that stay do by the same.
  float shiftOf(size_t i) const {
    for (const Cell& cell : stands[i].cells)
      if (cell.from == static_cast<int>(i)) return cell.y - rowOf(cell).y;
    return 0;
  }

  // The pictures and shapes that move with a column's rows. They stand
  // between rows that stay, or the change cannot be made cleanly.
  template <class F>
  void eachThing(size_t i, F&& visit) const {
    const Stand& s = stands[i];
    const std::vector<Sketch::Row>& rows = s.text->rows;
    std::vector<char> stays(rows.size(), 0);
    for (const Cell& cell : s.cells)
      if (cell.from == static_cast<int>(i)) stays[static_cast<size_t>(cell.row)] = 1;
    const int start = i == 0 ? firstRow : 0;
    for (const Thing& thing : s.body->things) {
      if (!across(thing.box.x0, thing.box.x1, s.text->left, s.text->right)) continue;
      if (overText(thing.box, rows.front())) continue;
      int first, last;
      rowsBy(s, thing, &first, &last);
      if (first < start || first >= static_cast<int>(rows.size())) continue;
      const bool within = rowWith(s, thing) >= 0;
      bool wide = false;  // of another column as well
      for (const Body::Column& c : s.body->columns)
        wide = wide || (&c != s.text && across(thing.box.x0, thing.box.x1, c.left, c.right));
      visit(thing, first, std::max(first, last), within, wide, stays);
    }
  }

  void check() const {
    for (size_t i = 0; i < stands.size(); i++) {
      const float shift = shiftOf(i);
      const Stand& s = stands[i];
      const std::vector<Sketch::Row>& rows = s.text->rows;
      eachThing(i, [&](const Thing&, int first, int last, bool within, bool wide, const std::vector<char>& stays) {
        bool all = true;
        for (int r = first; r <= last; r++) all = all && stays[static_cast<size_t>(r)];
        // The rule of a row that is no more there went with its words.
        if (within && !all) return;
        if (!all || (std::fabs(shift) >= 0.01f && wide)) stuck(i, kBarred);
      });
      if (std::fabs(shift) < 0.01f) continue;
      // Lines that are of no column, such as a title over two, are in the way.
      const PageModel& m = *s.body->m;
      const float top = i == 0 && firstRow > 0 ? rows[static_cast<size_t>(firstRow) - 1].y : rows.front().y - s.body->leading;
      for (size_t li = 0; li < m.lines.size(); li++) {
        const Line& line = m.lines[li];
        if (s.body->where[li].first >= 0 || !upright(line) || blank(line)) continue;
        if (across(line.origin.x, line.origin.x + line.x1, s.text->left, s.text->right) && line.origin.y > top + 0.3f * line.em &&
            line.origin.y < s.foot - 0.3f * line.em)
          stuck(i, kBarred);
      }
    }
  }

  // Settles where every row stands. Where a column cannot give rows back, the
  // one before it ends short, and nothing after it changes.
  void settle(float y, const std::vector<float>& pitch, int last, const std::set<std::pair<int, int>>& gone, const Reading& reading) {
    const std::deque<Stand> start = stands;
    halts.clear();
    while (true) {
      pulls.clear();
      stuckAt = 0;
      try {
        settleOnce(y, pitch, last, gone, reading);
        return;
      } catch (const Error& e) {
        const size_t halt = stuckAt > 0 && pulls.count(stuckAt - 1) ? stuckAt - 1 : stuckAt;
        if (e.code != "no-room" || !pulls.count(halt) || halts.size() >= 8) throw;
        halts.insert(halt);
      }
      stands = start;
      counted.clear();
    }
  }

  void settleOnce(float y, const std::vector<float>& pitch, int last, std::set<std::pair<int, int>> gone, const Reading& reading) {
    paragraph = reading;
    without = gone;
    Stand& s = stands.front();
    const std::vector<Sketch::Row>& rows = s.text->rows;
    const std::pair<int, int> at = s.body->where.at(static_cast<size_t>(last));
    if (at.first != s.column) noRoom();
    firstRow = at.second + 1;
    auto drop = [&](Stand& in) {
      for (size_t r = 0; r < in.text->rows.size(); r++)
        for (int li : in.text->rows[r].lines)
          if (gone.erase({in.page, li})) in.gone[r] = 1;
    };
    drop(s);
    float now = y, was = rows[static_cast<size_t>(at.second)].y;
    s.tail = y;
    for (size_t i = 0; i < pitch.size(); i++) {
      now += pitch[i];
      s.cells.push_back({-1, static_cast<int>(i), now, pitch[i]});
    }
    for (size_t r = static_cast<size_t>(firstRow); r < rows.size(); r++) {
      if (s.gone[r]) continue;
      now += rows[r].y - was;
      s.cells.push_back({0, static_cast<int>(r), now, rows[r].y - was});
      was = rows[r].y;
    }
    if (!s.cells.empty()) s.tail = s.cells.back().y;

    for (size_t i = 0;; i++) {
      const std::vector<Cell> carried = overflow(i);
      if (!carried.empty()) {
        if (!stands[i].cells.empty()) stands[i].tail = stands[i].cells.back().y;
      } else {
        const bool more = !gone.empty();  // lines of the paragraph further on
        if (more) {
          look(stands[i]);
          if (!stands[i].on) break;
          drop(after(i));
        }
        if (!pull(i) && !more) {
          stands.resize(i + 1);  // the next one was only looked at
          break;
        }
      }
      Stand& n = after(i);
      drop(n);
      seat(i + 1, carried);
    }

    fresh.assign(pitch.size(), Flow::Row{});
    for (size_t i = 0; i < stands.size(); i++)
      for (const Cell& cell : stands[i].cells)
        if (cell.from < 0)
          fresh[static_cast<size_t>(cell.row)] = {stands[i].page, cell.y, stands[i].text->left - stands.front().text->left,
                                                  static_cast<int>(i)};
    check();
    settleNotes();
    // A line that reaches out of its column may leave the page in another.
    for (size_t i = 0; i < stands.size(); i++)
      for (const Cell& cell : stands[i].cells) {
        if (cell.from < 0 || cell.from == static_cast<int>(i)) continue;
        const Stand& from = stands[static_cast<size_t>(cell.from)];
        for (int li : rowOf(cell).lines) {
          const Line& line = from.body->m->lines[static_cast<size_t>(li)];
          const float end = line.origin.x + line.x1;
          if (end <= from.body->m->bounds.x1 && end + stands[i].text->left - from.text->left > stands[i].body->m->bounds.x1 + 0.5f)
            stuck(i, kBarred);
        }
      }
    count();
  }

  // The run that lines are written with at the head or at the foot of a column.
  int hostOf(const Stand& s, bool head) const {
    const PageModel& m = *s.body->m;
    const Sketch::Row& row = head ? s.text->rows.front() : s.text->rows.back();
    int best = -1;
    for (int li : row.lines)
      for (int ri : m.lines[static_cast<size_t>(li)].runs) {
        if (best < 0) best = ri;
        const int op = m.runs[static_cast<size_t>(ri)].op, have = m.runs[static_cast<size_t>(best)].op;
        if (head ? op < have : op > have) best = ri;
      }
    return best;
  }

  // Counts the parts of the marked paragraphs along the columns that they
  // stand in now.
  void count() {
    std::map<int, int> least;         // by the mark's number: the first of its parts here
    std::map<int, std::set<int>> on;  // and the columns it stands in
    for (size_t i = 0; i < stands.size(); i++) {
      const Stand& s = stands[i];
      for (size_t r = 0; r < s.text->rows.size(); r++)
        for (int li : s.text->rows[r].lines) {
          const Mark& mark = s.body->m->lines[static_cast<size_t>(li)].mark;
          const auto known = least.insert({mark.id, mark.part}).first;
          known->second = std::min(known->second, mark.part);
          if (i == 0 && static_cast<int>(r) < firstRow && !s.gone[r]) on[mark.id].insert(0);
        }
      for (const Cell& cell : s.cells) {
        if (cell.from < 0) {
          on[paragraph.get().mark.id].insert(static_cast<int>(i));
          continue;
        }
        for (int li : rowOf(cell).lines)
          on[stands[static_cast<size_t>(cell.from)].body->m->lines[static_cast<size_t>(li)].mark.id].insert(static_cast<int>(i));
      }
    }
    for (const auto& entry : on) {
      int part = least[entry.first];
      for (int i : entry.second) counted[{entry.first, i}] = part++;
    }
  }

  int partIn(const Mark& mark, int column) const {
    const auto found = counted.find({mark.id, column});
    return mark.id == 0 || found == counted.end() ? mark.part : found->second;
  }

  // The mark a line carries where it goes.
  Mark markFor(const Cell& cell, int line, int to) const {
    const Stand& s = stands[static_cast<size_t>(cell.from)];
    const auto given = named.find({s.page, line});
    if (given != named.end()) return given->second;
    Mark mark = s.body->m->lines[static_cast<size_t>(line)].mark;
    mark.part = mark.linked ? mark.part + to - cell.from : partIn(mark, to);
    return mark;
  }

  // Writes the notes at the foot of a column where they stand now, and the
  // rule over them.
  void writeNotes(const Stand& s, Changes& changes, Names& names) const {
    const Feet& own = s.text->feet;
    // Those that come from elsewhere are written with a note that was there,
    // or behind the text.
    int before = -1, behind = -1;
    const PageModel& here = *s.body->m;
    for (const Note& note : own.notes)
      for (const Sketch::Row& row : note.rows)
        for (int li : row.lines)
          for (int ri : here.lines[static_cast<size_t>(li)].runs) {
            const int op = here.runs[static_cast<size_t>(ri)].op;
            if (before < 0 || op < here.runs[static_cast<size_t>(before)].op) before = ri;
            if (behind < 0 || op > here.runs[static_cast<size_t>(behind)].op) behind = ri;
          }
    bool ahead = before >= 0;
    if (before < 0) before = behind = hostOf(s, false);
    for (size_t n = 0; n < s.notes.size(); n++) {
      const Cited& c = s.notes[n];
      const Note& note = noteOf(c);
      const Body& body = bodies.at(c.page);
      const PageModel& m = *body.m;
      const float dx = s.text->left - body.columns[static_cast<size_t>(c.column)].left, dy = s.noteAt[n] - note.rows.front().y;
      if (c.page == s.page && c.column == s.column) ahead = false;
      if (c.page == s.page && std::fabs(dx) < 0.01f && std::fabs(dy) < 0.01f) continue;
      for (const Sketch::Row& row : note.rows)
        for (int li : row.lines) {
          const Line& line = m.lines[static_cast<size_t>(li)];
          if (c.page == s.page) {
            for (int ri : line.runs) {
              ShowMod& mod = showOf(m, ri, changes);
              mod.move = true;
              mod.delta = inPage(m, 0, dx, dy);
            }
          } else {
            for (int ri : line.runs) showOf(m, ri, changes).remove = true;
            writeLoose(here, ahead ? before : behind, looseLine(m, li), fz_make_point(line.origin.x + dx, line.origin.y + dy), ahead,
                       changes, names);
          }
          for (const PathInfo& path : m.paths) {
            if (path.line != li) continue;
            if (c.page == s.page)
              changes[s.page].paths[path.op].delta = inPage(m, 0, dx, dy);
            else
              carryRule(doc, c.page, path, s.page, dx, dy, changes, names);
          }
        }
    }
    if (s.notes.empty()) return;
    // The rule stands as far over the first as it did.
    if (!own.notes.empty()) {
      if (own.rule < 0) return;
      const float up = s.noteAt.front() - own.notes.front().rows.front().y;
      if (std::fabs(up) >= 0.01f) changes[s.page].paths[here.paths[static_cast<size_t>(own.rule)].op].delta = inPage(here, 0, 0, up);
      return;
    }
    const Cited& first = s.notes.front();
    const Feet& like = feetOf(first);
    if (like.rule < 0) return;
    const Body& body = bodies.at(first.page);
    copyRule(doc, first.page, body.m->paths[static_cast<size_t>(like.rule)], s.page,
             s.text->left - body.columns[static_cast<size_t>(first.column)].left,
             s.noteAt.front() - like.notes.front().rows.front().y, changes, names);
  }
  // Where no note is left, the rule that stood over them goes too.
  void dropLeftRules(Changes& changes) const {
    for (const Stand& s : stands)
      if (s.noted && s.notes.empty() && s.text->feet.rule >= 0)
        changes[s.page].paths[s.body->m->paths[static_cast<size_t>(s.text->feet.rule)].op].remove = true;
  }

  void write(Changes& changes, Names& names) {
    std::set<std::pair<int, int>> done;  // lines whose mark is written with them
    for (size_t i = 0; i < stands.size(); i++) {
      const Stand& s = stands[i];
      for (const Cell& cell : s.cells) {
        if (cell.from < 0) continue;
        const Stand& from = stands[static_cast<size_t>(cell.from)];
        const Sketch::Row& row = rowOf(cell);
        const PageModel& m = *from.body->m;
        const float dx = s.text->left - from.text->left, dy = cell.y - row.y;
        const bool stays = cell.from == static_cast<int>(i);
        for (int li : row.lines) {
          const Line& line = m.lines[static_cast<size_t>(li)];
          const Mark mark = markFor(cell, li, static_cast<int>(i));
          if (stays && std::fabs(dy) < 0.01f) {
            // It may be of another part now that lines before it went.
            if (mark.part != line.mark.part && !named.count({from.page, li}))
              for (int ri : line.runs) {
                ShowMod& mod = showOf(m, ri, changes);
                mod.marked = true;
                mod.mark = mark;
              }
            continue;
          }
          if (from.page == s.page) {
            const fz_point delta = inPage(m, 0, stays ? 0 : dx, dy);
            for (int ri : line.runs) {
              ShowMod& mod = showOf(m, ri, changes);
              mod.move = true;
              mod.delta = delta;
              if (mark.id != 0) mod.marked = true, mod.mark = mark;
            }
          } else {
            Loose loose = looseLine(m, li);
            loose.mark = mark;
            for (int ri : line.runs) showOf(m, ri, changes).remove = true;
            writeLoose(*s.body->m, hostOf(s, cell.from < static_cast<int>(i)), loose,
                       fz_make_point(line.origin.x + dx, line.origin.y + dy), cell.from < static_cast<int>(i), changes, names);
          }
          done.insert({from.page, li});
        }
        if (!stays)
          for (const Thing& thing : from.body->things) {
            if (thing.kind != 'p' || !across(thing.box.x0, thing.box.x1, from.text->left, from.text->right) ||
                rowWith(from, thing) != cell.row)
              continue;
            const PathInfo& path = m.paths[static_cast<size_t>(thing.index)];
            if (from.page == s.page)
              changes[s.page].paths[path.op].delta = inPage(m, 0, dx, dy);
            else
              carryRule(doc, from.page, path, s.page, dx, dy, changes, names);
          }
      }
      if (s.noted) writeNotes(s, changes, names);
      const float shift = shiftOf(i);
      if (std::fabs(shift) < 0.01f) continue;
      const PageModel& m = *s.body->m;
      const fz_point delta = inPage(m, 0, 0, shift);
      eachThing(i, [&](const Thing& thing, int first, int last, bool, bool, const std::vector<char>& stays) {
        for (int r = first; r <= last; r++)
          if (!stays[static_cast<size_t>(r)]) return;
        if (thing.kind == 'd') {
          DrawMod& mod = changes[s.page].draws[m.drawings[static_cast<size_t>(thing.index)].op];
          mod.move = true;
          mod.delta = delta;
        } else {
          changes[s.page].paths[m.paths[static_cast<size_t>(thing.index)].op].delta = delta;
        }
      });
    }
    dropLeftRules(changes);
    for (const auto& entry : named) {
      if (done.count(entry.first)) continue;
      auto m = modelOf(doc, entry.first.first);
      for (int ri : m->lines[static_cast<size_t>(entry.first.second)].runs) {
        ShowMod& mod = showOf(*m, ri, changes);
        mod.marked = true;
        mod.mark = entry.second;
      }
    }
  }
};

Flow::Flow(Doc& doc, int page, int line) : state_(std::make_unique<State>(doc)) {
  const Body& body = state_->bodies.at(page);
  if (body.columns.empty()) return;
  const std::pair<int, int> at = body.where.at(static_cast<size_t>(line));
  if (at.first >= 0) state_->stands.push_back(state_->stand(page, at.first));
}

Flow::~Flow() = default;

bool Flow::runs() const {
  State& state = *state_;
  if (state.stands.empty()) return false;
  State::Stand& s = state.stands.front();
  state.look(s);
  if (s.on) return true;
  int page = 0, column = 0;
  if (!state.bodies.previous(s.page, s.column, &page, &column)) return false;
  State::Stand before = state.stand(page, column);
  state.look(before);
  return before.on && before.nextPage == s.page && before.nextColumn == s.column;
}


void Flow::limit(int on, float y) {
  state_->limits[on] = y;
  if (on == 0 && !state_->stands.empty()) state_->obey(0);
}

void Flow::fill() { state_->filling = true; }

void Flow::lead(int page, int line) {
  State& state = *state_;
  if (state.stands.empty()) return;
  const Body& other = state.bodies.at(page);
  if (other.where.empty()) return;
  const std::pair<int, int> at = other.where[static_cast<size_t>(line)];
  State::Stand& s = state.stands.front();
  if (at.first < 0 || (page == s.page && at.first == s.column)) return;
  s.looked = s.on = s.linked = true;
  s.nextPage = page;
  s.nextColumn = at.first;
  s.foot = s.floor;  // it is filled down to where text may stand
}

int Flow::columnOf(int page, int line) const {
  const State& state = *state_;
  for (size_t i = 0; i < state.stands.size(); i++)
    for (const State::Cell& cell : state.stands[i].cells) {
      if (cell.from < 0 || state.stands[static_cast<size_t>(cell.from)].page != page) continue;
      const std::vector<int>& lines = state.rowOf(cell).lines;
      if (std::find(lines.begin(), lines.end(), line) != lines.end()) return static_cast<int>(i);
    }
  return -1;
}

bool Flow::placeOf(int page, int line, Place* place) const {
  const State& state = *state_;
  if (!state.placed) {
    state.placed = true;
    for (const State::Stand& s : state.stands) {
      for (size_t n = 0; n < s.notes.size(); n++) {
        const State::Cited& c = s.notes[n];
        const Note& note = state.noteOf(c);
        const Body& from = state.bodies.at(c.page);
        const float dx = s.text->left - from.columns[static_cast<size_t>(c.column)].left;
        for (const Sketch::Row& row : note.rows)
          for (int li : row.lines) {
            const fz_point was = from.m->lines[static_cast<size_t>(li)].origin;
            state.places[{c.page, li}] = {s.page, fz_make_point(was.x + dx, was.y + s.noteAt[n] - note.rows.front().y)};
          }
      }
      for (const State::Cell& cell : s.cells) {
        if (cell.from < 0) continue;
        const State::Stand& from = state.stands[static_cast<size_t>(cell.from)];
        const Sketch::Row& row = state.rowOf(cell);
        for (int li : row.lines) {
          const fz_point was = from.body->m->lines[static_cast<size_t>(li)].origin;
          state.places[{from.page, li}] = {s.page, fz_make_point(was.x + s.text->left - from.text->left, was.y + cell.y - row.y)};
        }
      }
    }
  }
  const auto found = state.places.find({page, line});
  if (found == state.places.end()) return false;
  *place = found->second;
  return true;
}

void Flow::name(int page, int line, const Mark& mark) { state_->named[{page, line}] = mark; }

void Flow::settle(float y, const std::vector<float>& pitch, int last, const std::set<std::pair<int, int>>& gone,
                  const Reading& paragraph, Signs signs) {
  state_->signs = std::move(signs);
  state_->placed = false;
  state_->places.clear();
  state_->settle(y, pitch, last, gone, paragraph);
}

Flow::Call Flow::calls(const Anew::Name& letter) const {
  State::Cited note;
  if (letter.page < 0) return Call::No;
  return state_->noteBy(letter, &note) ? Call::Known : state_->doubtful(letter) ? Call::Unclear : Call::No;
}

bool Flow::strayed() const { return state_->strayed(); }
int Flow::onLooks() const { return state_->onLooks(); }

const std::vector<Flow::Row>& Flow::rows() const { return state_->fresh; }

void Flow::writeRow(size_t i, Loose loose, float x, Changes& changes, Names& names, bool named) {
  State& state = *state_;
  const Row& row = state.fresh.at(i);
  const State::Stand& s = state.stands.at(static_cast<size_t>(row.on));
  if (!named) loose.mark.part = loose.mark.linked ? loose.mark.part + row.on : state.partIn(loose.mark, row.on), loose.mark.ends = 0;
  writeLoose(*s.body->m, state.hostOf(s, true), loose, fz_make_point(x + row.dx, row.y), true, changes, names);
}

void Flow::write(Changes& changes, Names& names) { state_->write(changes, names); }

void refill(Doc& doc, int page, int line, const std::vector<Place*>& places) {
  const Reading reading = readingOf(doc, page, line);
  Flow flow(doc, page, line);
  if (!flow.runs()) return;
  flow.fill();
  try {
    flow.settle(modelOf(doc, page)->lines[static_cast<size_t>(line)].origin.y, {}, line, {}, reading, {});
  } catch (const Error& e) {
    if (e.code != "no-room") throw;
    return;
  }
  Changes changes;
  Names names(doc);
  flow.write(changes, names);
  if (std::all_of(changes.begin(), changes.end(), [](const auto& entry) { return entry.second.empty(); })) return;
  for (Place* place : places) {
    const int at = lineAt(*modelOf(doc, place->page), place->origin);
    if (at >= 0) flow.placeOf(place->page, at, place);
  }
  const std::vector<Kept> paragraphs = keptAround(doc, changes, nullptr, &flow);
  carryLinks(doc, changes, nullptr, &flow);
  writeChanges(doc, changes);
  keep(doc, paragraphs);
}

}  // namespace palimpsest
