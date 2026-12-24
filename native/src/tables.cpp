// The tables of a page, as rows of cells.
#include "engine.h"

#include <algorithm>
#include <cctype>
#include <cstring>

namespace palimpsest {
namespace {

// A line of words within a cell.
struct Words {
  float foot, size;
  fz_rect box;
  std::string text;
};

struct Cell {
  std::vector<Words> lines;

  std::string text() const {
    std::string all;
    for (const Words& w : lines) {
      if (!all.empty()) all += ' ';
      all += w.text;
    }
    return all;
  }
};

using Row = std::vector<Cell>;

void wordsOf(const fz_stext_block* block, Cell* cell) {
  for (; block; block = block->next) {
    if (block->type == FZ_STEXT_BLOCK_STRUCT && block->u.s.down)
      wordsOf(block->u.s.down->first_block, cell);
    if (block->type != FZ_STEXT_BLOCK_TEXT) continue;
    for (const fz_stext_line* line = block->u.t.first_line; line; line = line->next) {
      std::string s;
      for (const fz_stext_char* ch = line->first_char; ch; ch = ch->next) appendUtf8(s, ch->c);
      while (!s.empty() && s.back() == ' ') s.pop_back();
      const size_t from = s.find_first_not_of(' ');
      if (from == std::string::npos) continue;
      cell->lines.push_back({line->first_char->origin.y, line->first_char->size, line->bbox, s.substr(from)});
    }
  }
}

struct Found {
  fz_rect box = fz_empty_rect;
  std::vector<Row> rows;
  int across = 0, down = 0;  // rules drawn along it, and between its columns
};

void rowsOf(const fz_stext_block* block, Found* table) {
  for (; block; block = block->next) {
    if (block->type != FZ_STEXT_BLOCK_STRUCT || !block->u.s.down) continue;
    const fz_stext_struct* what = block->u.s.down;
    if (what->standard == FZ_STRUCTURE_TR) {
      table->rows.emplace_back();
      rowsOf(what->first_block, table);
    } else if (what->standard == FZ_STRUCTURE_TD || what->standard == FZ_STRUCTURE_TH) {
      if (table->rows.empty()) table->rows.emplace_back();
      Cell cell;
      wordsOf(what->first_block, &cell);
      table->rows.back().push_back(std::move(cell));
    } else {
      rowsOf(what->first_block, table);
    }
  }
}

void tablesIn(const fz_stext_block* block, std::vector<Found>* all) {
  for (; block; block = block->next) {
    if (block->type != FZ_STEXT_BLOCK_STRUCT || !block->u.s.down) continue;
    if (block->u.s.down->standard == FZ_STRUCTURE_TABLE) {
      Found table;
      table.box = block->bbox;
      rowsOf(block->u.s.down->first_block, &table);
      all->push_back(std::move(table));
    } else {
      tablesIn(block->u.s.down->first_block, all);
    }
  }
}

// The rules of the page: thin and long, drawn as lines or as narrow boxes.
void rulesIn(const fz_stext_block* block, std::vector<Found>* all) {
  for (; block; block = block->next) {
    if (block->type == FZ_STEXT_BLOCK_STRUCT && block->u.s.down)
      rulesIn(block->u.s.down->first_block, all);
    if (block->type != FZ_STEXT_BLOCK_VECTOR) continue;
    const fz_rect r = block->bbox;
    const float w = r.x1 - r.x0, h = r.y1 - r.y0;
    for (Found& t : *all) {
      if (!fz_is_valid_rect(fz_intersect_rect(fz_expand_rect(t.box, 4), r))) continue;
      if (h < 3 && w > 0.6f * (t.box.x1 - t.box.x0)) t.across++;
      if (w < 3 && h > 6) t.down++;
    }
  }
}

// Rows with nothing drawn between them can come as one: each of its cells
// holds as many lines as the others, side by side.
void partRows(Found* table) {
  std::vector<Row> rows;
  for (Row& row : table->rows) {
    std::vector<float> feet;
    int filled = 0;
    float size = 0;
    bool even = true;
    for (const Cell& cell : row) {
      if (cell.lines.empty()) continue;
      filled++;
      if (feet.empty()) {
        for (const Words& w : cell.lines) feet.push_back(w.foot);
        size = cell.lines[0].size;
        continue;
      }
      even = even && cell.lines.size() == feet.size();
      for (size_t i = 0; even && i < feet.size(); i++)
        even = std::abs(cell.lines[i].foot - feet[i]) < 0.35f * size;
    }
    if (filled < 2 || !even || feet.size() < 2) {
      rows.push_back(std::move(row));
      continue;
    }
    for (size_t i = 0; i < feet.size(); i++) {
      Row one(row.size());
      for (size_t k = 0; k < row.size(); k++)
        if (!row[k].lines.empty()) one[k].lines.push_back(std::move(row[k].lines[i]));
      rows.push_back(std::move(one));
    }
  }
  table->rows = std::move(rows);
}

// Text over or under a table that was taken in with it.
void trim(Found* table) {
  const auto prose = [](const Row& row) {
    int filled = 0;
    size_t longest = 0;
    for (const Cell& cell : row) {
      const size_t n = cell.text().size();
      filled += n > 0;
      longest = std::max(longest, n);
    }
    return filled == 0 || (filled == 1 && longest > 60);
  };
  auto& rows = table->rows;
  const size_t were = rows.size();
  while (!rows.empty() && prose(rows.back())) rows.pop_back();
  size_t from = 0;
  while (from < rows.size() && prose(rows[from])) from++;
  rows.erase(rows.begin(), rows.begin() + static_cast<long>(from));
  if (rows.empty()) return;
  if (rows.size() < were) {
    // It reaches as far as what is left of it.
    fz_rect box = fz_empty_rect;
    for (const Row& row : rows)
      for (const Cell& cell : row)
        for (const Words& w : cell.lines) box = fz_union_rect(box, w.box);
    table->box = fz_expand_rect(box, 2);
  }
  // Columns that hold nothing go, and every row gets as many cells.
  size_t across = 0;
  for (const Row& row : rows) across = std::max(across, row.size());
  for (Row& row : rows) row.resize(across);
  for (size_t k = across; k-- > 0;) {
    bool any = false;
    for (const Row& row : rows) any = any || !row[k].lines.empty();
    if (any) continue;
    for (Row& row : rows) row.erase(row.begin() + static_cast<long>(k));
  }
}

// `1.`, `[3]`, `a)`, a dot: what stands before an entry of a list.
bool marker(const std::string& s) {
  if (s == "\u2022" || s == "-" || s == "\u2013") return true;
  if (s.empty() || s.size() > 5) return false;
  const char last = s.back();
  if (last != '.' && last != ')' && last != ']') return false;
  for (char ch : s)
    if (!std::isalnum(static_cast<unsigned char>(ch)) && !std::strchr(".()[]", ch)) return false;
  return true;
}

// Whether these rows are a table, and not two columns of prose, a list or a
// formula that stand like one.
bool tabular(const Found& t) {
  const size_t across = t.rows.empty() ? 0 : t.rows[0].size();
  if (across < 2 || t.rows.size() < 2) return false;
  size_t cells = 0, letters = 0, longest = 0, marked = 0, first = 0, full = 0;
  for (const Row& row : t.rows) {
    size_t filled = 0;
    for (size_t k = 0; k < across; k++) {
      const std::string text = row[k].text();
      if (text.empty()) continue;
      filled++, cells++;
      letters += text.size();
      longest = std::max(longest, text.size());
      if (k == 0) first++, marked += marker(text);
    }
    full += filled > 1;
  }
  if (across == 2 && marked * 2 > first) return false;
  if (!cells || full * 2 < t.rows.size()) return false;
  const double mean = static_cast<double>(letters) / static_cast<double>(cells);
  if (t.down >= 2) return longest < 1500;           // a grid is drawn
  if (t.across >= 2) return mean < 60 && longest < 400;  // three rules, as papers have
  return t.rows.size() >= 3 && mean < 24 && longest < 90;
}

}  // namespace

json tablesOf(Doc& doc, const json& request) {
  const int page = pageOf(doc, request);
  fz_context* c = ctx();
  fz_stext_page* text = nullptr;
  guard([&] {
    fz_stext_options options;
    fz_init_stext_options(c, &options);
    options.flags = FZ_STEXT_PRESERVE_WHITESPACE | FZ_STEXT_COLLECT_VECTORS | FZ_STEXT_SEGMENT | FZ_STEXT_TABLE_HUNT;
    options.table_hunt_options.vertically_collapse_bordered_cells = FZ_TABLE_HUNT_VERTICAL_COLLAPSE_NO;
    text = fz_new_stext_page_from_page_number(c, &doc.pdf->super, page, &options);
  });
  std::vector<Found> found;
  tablesIn(text->first_block, &found);
  rulesIn(text->first_block, &found);
  json tables = json::array();
  for (Found& t : found) {
    partRows(&t);
    trim(&t);
    if (!tabular(t)) continue;
    json rows = json::array();
    for (const auto& r : t.rows) {
      json cells = json::array();
      for (const Cell& cell : r) cells.push_back(cell.text());
      rows.push_back(std::move(cells));
    }
    tables.push_back({{"box", rectJson(t.box)}, {"rows", std::move(rows)}});
  }
  fz_drop_stext_page(c, text);
  return {{"page", page}, {"revision", doc.pageRev(page)}, {"tables", std::move(tables)}};
}

}  // namespace palimpsest
