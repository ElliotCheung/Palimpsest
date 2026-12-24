// Comments: what a reader puts over a page without changing it. Words marked in
// a colour, underlined or struck out, and notes; each may say something. They
// are the PDF's own annotations, so other readers show them, and those made
// elsewhere are read here with their answers.
#include "engine.h"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <ctime>

namespace palimpsest {

namespace {

// What the window calls each kind, and what the file does.
struct Kind {
  const char* name;
  const char* type;
  enum pdf_annot_type annot;
  bool words;  // it lies over words
  bool ours;   // one the person can put on a page here
};
constexpr Kind kinds[] = {
    {"highlight", "Highlight", PDF_ANNOT_HIGHLIGHT, true, true},
    {"underline", "Underline", PDF_ANNOT_UNDERLINE, true, true},
    {"strike", "StrikeOut", PDF_ANNOT_STRIKE_OUT, true, true},
    {"squiggly", "Squiggly", PDF_ANNOT_SQUIGGLY, true, false},
    {"note", "Text", PDF_ANNOT_TEXT, false, true},
    {"box", "FreeText", PDF_ANNOT_FREE_TEXT, false, false},
    {"drawing", "Line", PDF_ANNOT_LINE, false, false},
    {"drawing", "Square", PDF_ANNOT_SQUARE, false, false},
    {"drawing", "Circle", PDF_ANNOT_CIRCLE, false, false},
    {"drawing", "Polygon", PDF_ANNOT_POLYGON, false, false},
    {"drawing", "PolyLine", PDF_ANNOT_POLY_LINE, false, false},
    {"drawing", "Ink", PDF_ANNOT_INK, false, false},
    {"stamp", "Stamp", PDF_ANNOT_STAMP, false, false},
    {"insertion", "Caret", PDF_ANNOT_CARET, false, false},
    {"attachment", "FileAttachment", PDF_ANNOT_FILE_ATTACHMENT, false, false},
};

constexpr int kHidden = 2, kReadOnly = 64, kLocked = 128, kLockedContents = 512;

const Kind* kindOf(fz_context* c, pdf_obj* annot) {
  const char* const type = pdf_dict_get_name(c, annot, PDF_NAME(Subtype));
  for (const Kind& kind : kinds)
    if (std::strcmp(kind.type, type) == 0) return &kind;
  return nullptr;
}

// An answer to another comment, or a part of a group that one stands for.
bool belongs(fz_context* c, pdf_obj* annot) { return pdf_is_dict(c, pdf_dict_get(c, annot, PDF_NAME(IRT))); }

// The comment of a page that is number `index` in its list of annotations.
pdf_obj* commentAt(fz_context* c, Doc& doc, int page, int index) {
  pdf_obj* const annots = pdf_dict_get(c, pdf_lookup_page_obj(c, doc.pdf, page), PDF_NAME(Annots));
  pdf_obj* const obj = index >= 0 ? pdf_array_get(c, annots, index) : nullptr;
  return obj && kindOf(c, obj) ? obj : nullptr;
}

fz_matrix seenBy(fz_context* c, Doc& doc, int page) {
  fz_rect box;
  fz_matrix seen;
  pdf_page_obj_transform(c, pdf_lookup_page_obj(c, doc.pdf, page), &box, &seen);
  return seen;
}

// Its colour, as red, green and blue; null when it has none.
json colourOf(fz_context* c, pdf_obj* annot) {
  pdf_obj* const list = pdf_dict_get(c, annot, PDF_NAME(C));
  float v[4] = {0, 0, 0, 0};
  const int n = pdf_array_len(c, list);
  if (n != 1 && n != 3 && n != 4) return nullptr;
  for (int i = 0; i < n; i++) v[i] = std::clamp(pdf_array_get_real(c, list, i), 0.0f, 1.0f);
  if (n == 1) return {v[0], v[0], v[0]};
  if (n == 3) return {v[0], v[1], v[2]};
  return {(1 - v[0]) * (1 - v[3]), (1 - v[1]) * (1 - v[3]), (1 - v[2]) * (1 - v[3])};
}

// What it says, who says it and when.
json saysOf(fz_context* c, pdf_obj* annot) {
  json out = {{"text", pdf_dict_get_text_string(c, annot, PDF_NAME(Contents))},
              {"author", pdf_dict_get_text_string(c, annot, PDF_NAME(T))}};
  const int64_t at = std::max(pdf_dict_get_date(c, annot, PDF_NAME(M)), pdf_dict_get_date(c, annot, PDF_NAME(CreationDate)));
  if (at > 0) out["at"] = at;
  return out;
}

fz_rect around(const fz_quad& q) { return fz_rect_from_quad(q); }

// The words under the boxes of a mark, line by line, no more than it takes to
// know them by.
std::string wordsUnder(Doc& doc, int page, const std::vector<fz_rect>& boxes) {
  std::string out;
  fz_stext_page* text = nullptr;
  try {
    text = stextOf(doc, page);
  } catch (const Error&) {
    return out;
  }
  for (fz_stext_block* block = text->first_block; block; block = block->next) {
    if (block->type != FZ_STEXT_BLOCK_TEXT) continue;
    for (fz_stext_line* line = block->u.t.first_line; line; line = line->next) {
      bool any = false;
      for (fz_stext_char* ch = line->first_char; ch; ch = ch->next) {
        const fz_rect own = fz_rect_from_quad(ch->quad);
        const fz_point mid = fz_make_point((own.x0 + own.x1) / 2, (own.y0 + own.y1) / 2);
        if (std::none_of(boxes.begin(), boxes.end(), [&](const fz_rect& box) { return fz_is_point_inside_rect(mid, box); })) continue;
        if (!any && !out.empty() && out.back() != ' ') out += ' ';
        any = true;
        appendUtf8(out, ch->c);
      }
      if (out.size() > 240) return out;
    }
  }
  while (!out.empty() && out.back() == ' ') out.pop_back();
  return out;
}

void listComments(Doc& doc, int page, json& list) {
  struct Found {
    json item;
    int num = 0;
    std::vector<fz_rect> boxes;
  };
  struct Answer {
    json says;
    int num = 0, to = 0;
    bool counts = false;
  };
  fz_context* c = ctx();
  std::vector<Found> found;
  std::vector<Answer> answers;
  guard([&] {
    pdf_obj* const annots = pdf_dict_get(c, pdf_lookup_page_obj(c, doc.pdf, page), PDF_NAME(Annots));
    const int count = pdf_array_len(c, annots);
    if (count == 0) return;
    const fz_matrix seen = seenBy(c, doc, page);
    for (int i = 0; i < count; i++) {
      pdf_obj* const obj = pdf_array_get(c, annots, i);
      const Kind* const kind = kindOf(c, obj);
      const int flags = pdf_dict_get_int(c, obj, PDF_NAME(F));
      if (!kind || (flags & kHidden) != 0) continue;
      const int num = pdf_is_indirect(c, obj) ? pdf_to_num(c, obj) : 0;
      if (belongs(c, obj)) {
        pdf_obj* const to = pdf_dict_get(c, obj, PDF_NAME(IRT));
        // A reader also keeps there that somebody ticked a comment off, and
        // the parts of a group.
        const bool counts = !pdf_dict_gets(c, obj, "StateModel") &&
                            std::strcmp(pdf_dict_gets(c, obj, "RT") ? pdf_to_name(c, pdf_dict_gets(c, obj, "RT")) : "R", "Group") != 0;
        answers.push_back({saysOf(c, obj), num, pdf_is_indirect(c, to) ? pdf_to_num(c, to) : 0, counts});
        continue;
      }
      Found one;
      one.num = num;
      one.item = saysOf(c, obj);
      const fz_rect box = fz_transform_rect(pdf_dict_get_rect(c, obj, PDF_NAME(Rect)), seen);
      one.item["page"] = page;
      one.item["comment"] = i;
      one.item["kind"] = kind->name;
      one.item["box"] = rectJson(box);
      one.item["mayChange"] = (flags & (kReadOnly | kLocked)) == 0;
      one.item["mayWrite"] = kind->annot != PDF_ANNOT_FREE_TEXT && (flags & (kReadOnly | kLockedContents)) == 0;
      const json colour = colourOf(c, obj);
      if (!colour.is_null()) one.item["color"] = colour;
      pdf_obj* const points = pdf_dict_get(c, obj, PDF_NAME(QuadPoints));
      if (kind->words) {
        json boxes = json::array();
        for (int k = 0, n = pdf_array_len(c, points); k + 7 < n; k += 8) {
          float v[8];
          for (int j = 0; j < 8; j++) v[j] = pdf_array_get_real(c, points, k + j);
          one.boxes.push_back(fz_transform_rect(around(fz_make_quad(v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7])), seen));
          boxes.push_back(rectJson(one.boxes.back()));
        }
        if (one.boxes.empty()) one.boxes.push_back(box);
        if (!boxes.empty()) one.item["boxes"] = std::move(boxes);
      }
      found.push_back(std::move(one));
    }
  });
  // An answer to an answer stands with what both are about.
  for (Answer& answer : answers) {
    if (!answer.counts) continue;
    int to = answer.to;
    for (int i = 0; i < 32; i++) {
      const auto up = std::find_if(answers.begin(), answers.end(), [&](const Answer& a) { return a.num != 0 && a.num == to; });
      if (up == answers.end()) break;
      to = up->to;
    }
    for (Found& one : found)
      if (to != 0 && one.num == to) one.item["answers"].push_back(answer.says);
  }
  for (Found& one : found)
    if (!one.boxes.empty()) one.item["words"] = wordsUnder(doc, page, one.boxes);
  std::stable_sort(found.begin(), found.end(), [](const Found& a, const Found& b) {
    const float ay = a.item["box"][1].get<float>(), by = b.item["box"][1].get<float>();
    return std::fabs(ay - by) > 2 ? ay < by : a.item["box"][0].get<float>() < b.item["box"][0].get<float>();
  });
  for (Found& one : found) list.push_back(std::move(one.item));
}

// Three numbers from 0 to 1.
bool colourIn(const json& request, float out[3]) {
  if (!request.contains("color")) return false;
  const json& list = request["color"];
  if (!list.is_array() || list.size() != 3) throw Error("bad-request", "A colour is red, green, blue.");
  for (size_t i = 0; i < 3; i++) out[i] = std::clamp(list[i].get<float>(), 0.0f, 1.0f);
  return true;
}

// What it says is put there as it is, so that nothing of how it is drawn is
// made anew.
void say(fz_context* c, pdf_obj* annot, const std::string& text) {
  pdf_dict_put_text_string(c, annot, PDF_NAME(Contents), text.c_str());
  pdf_dict_del(c, annot, PDF_NAME(RC));
}

void stampNow(fz_context* c, pdf_obj* annot) { pdf_dict_put_date(c, annot, PDF_NAME(M), static_cast<int64_t>(std::time(nullptr))); }

// The comment a request names, or a word why not.
void refuseUnless(Doc& doc, int page, int index, int flags, const char* refusal) {
  fz_context* c = ctx();
  bool there = false, held = false;
  guard([&] {
    pdf_obj* const obj = commentAt(c, doc, page, index);
    there = obj != nullptr;
    held = obj && (pdf_dict_get_int(c, obj, PDF_NAME(F)) & flags) != 0;
  });
  if (!there) throw Error("no-item", "There is no such comment on the page.");
  if (held) throw Error("locked", refusal);
}

int pageAsked(Doc& doc, const json& item) {
  json asked = {{"page", item.value("page", -1)}};
  const int page = pageOf(doc, asked);
  if (item.contains("revision")) asked["revision"] = item["revision"];
  checkRevision(doc, page, asked);
  return page;
}

}  // namespace

// The comments of a page, or of all: what each is, where it lies, what it says
// and what was answered.
json commentsOf(Doc& doc, const json& request) {
  json list = json::array();
  if (request.contains("page")) {
    const int page = pageOf(doc, request);
    listComments(doc, page, list);
    return {{"page", page}, {"comments", std::move(list)}};
  }
  fz_context* c = ctx();
  int count = 0;
  guard([&] { count = pdf_count_pages(c, doc.pdf); });
  for (int page = 0; page < count; page++) {
    try {
      listComments(doc, page, list);
    } catch (const Error&) {
      // One damaged page does not hide the comments of the others.
    }
  }
  return {{"comments", std::move(list)}};
}

// {kind, parts: [{page, boxes | quads}], text?, color?, author?} marks words, on
// each page by itself; {kind: note, page, x, y, ...} puts a note there. What is
// said is said once, with the first of them.
json addComment(Doc& doc, const json& request) {
  fz_context* c = ctx();
  const std::string name = request.value("kind", "note");
  const Kind* kind = nullptr;
  for (const Kind& one : kinds)
    if (one.ours && name == one.name) kind = &one;
  if (!kind) throw Error("bad-request", "There is no such kind of comment.");
  struct Part {
    int page = 0;
    std::vector<fz_quad> quads;
    fz_rect rect{};
  };
  std::vector<Part> parts;
  if (kind->words) {
    for (const json& item : request.value("parts", json::array())) {
      Part part;
      part.page = pageAsked(doc, item);
      for (const json& q : item.value("quads", json::array())) {
        if (!q.is_array() || q.size() != 8) throw Error("bad-request", "A quad is four points.");
        float v[8];
        for (size_t i = 0; i < 8; i++) v[i] = q[i].get<float>();
        // Told as quadJson does, round it from the upper left corner.
        part.quads.push_back(fz_make_quad(v[0], v[1], v[2], v[3], v[6], v[7], v[4], v[5]));
      }
      for (const json& b : item.value("boxes", json::array())) {
        if (!b.is_array() || b.size() != 4) throw Error("bad-request", "A box is left, top, right, bottom.");
        const float x0 = b[0].get<float>(), y0 = b[1].get<float>(), x1 = b[2].get<float>(), y1 = b[3].get<float>();
        part.quads.push_back(fz_make_quad(x0, y0, x1, y0, x0, y1, x1, y1));
      }
      if (!part.quads.empty()) parts.push_back(std::move(part));
    }
    if (parts.empty()) throw Error("no-item", "There are no words there to mark.");
  } else {
    Part part;
    part.page = pageAsked(doc, request);
    fz_rect paper = fz_empty_rect;
    guard([&] {
      fz_matrix seen;
      pdf_page_obj_transform(c, pdf_lookup_page_obj(c, doc.pdf, part.page), &paper, &seen);
      paper = fz_transform_rect(paper, seen);
    });
    // Its icon stays on the paper.
    constexpr float side = 20;
    const float x = std::clamp(request.value("x", 0.0f), paper.x0, std::max(paper.x0, paper.x1 - side));
    const float y = std::clamp(request.value("y", 0.0f), paper.y0, std::max(paper.y0, paper.y1 - side));
    part.rect = fz_make_rect(x, y, x + side, y + side);
    parts.push_back(part);
  }
  float colour[3] = {1, 0.82f, 0.28f};
  colourIn(request, colour);
  const std::string text = request.value("text", ""), author = request.value("author", "");
  json made = json::array();
  const char* const title = kind->annot == PDF_ANNOT_TEXT        ? "Add note"
                            : kind->annot == PDF_ANNOT_HIGHLIGHT ? "Highlight"
                            : kind->annot == PDF_ANNOT_UNDERLINE ? "Underline"
                                                                 : "Strike out";
  operation(doc, title, [&] {
    bool first = true;
    for (const Part& part : parts) {
      int index = -1;
      guard([&] {
        pdf_page* pg = nullptr;
        pdf_annot* annot = nullptr;
        fz_var(pg);
        fz_var(annot);
        fz_try(c) {
          pg = pdf_load_page(c, doc.pdf, part.page);
          annot = pdf_create_annot(c, pg, kind->annot);
          pdf_set_annot_color(c, annot, 3, colour);
          if (kind->words)
            pdf_set_annot_quad_points(c, annot, static_cast<int>(part.quads.size()), part.quads.data());
          else
            pdf_set_annot_rect(c, annot, part.rect);
          pdf_obj* const obj = pdf_annot_obj(c, annot);
          if (first && !text.empty()) say(c, obj, text);
          if (!author.empty()) pdf_dict_put_text_string(c, obj, PDF_NAME(T), author.c_str());
          stampNow(c, obj);
          pdf_dict_put_date(c, obj, PDF_NAME(CreationDate), static_cast<int64_t>(std::time(nullptr)));
          pdf_update_annot(c, annot);
          index = pdf_array_find(c, pdf_dict_get(c, pg->obj, PDF_NAME(Annots)), obj);
        }
        fz_always(c) {
          pdf_drop_annot(c, annot);
          if (pg) fz_drop_page(c, &pg->super);
        }
        fz_catch(c) fz_rethrow(c);
      });
      first = false;
      made.push_back({{"page", part.page}, {"comment", index}});
    }
    for (const Part& part : parts) doc.marked(part.page);
  });
  return {{"changed", true}, {"made", std::move(made)}, {"revision", doc.revision}};
}

// {page, comment, text?, color?, x?, y?}: what it says, its colour, or where a
// note is.
json changeComment(Doc& doc, const json& request) {
  const int page = pageAsked(doc, request), index = request.value("comment", -1);
  const bool says = request.contains("text"), moves = request.contains("x") && request.contains("y");
  float colour[3];
  const bool colours = colourIn(request, colour);
  if (says) refuseUnless(doc, page, index, kReadOnly | kLockedContents, "Whoever made this comment does not let it be changed.");
  refuseUnless(doc, page, index, colours || moves ? kReadOnly | kLocked : 0, "Whoever made this comment does not let it be changed.");
  if (!says && !colours && !moves) throw Error("bad-request", "What is to change is not said.");
  const std::string text = request.value("text", "");
  const float x = request.value("x", 0.0f), y = request.value("y", 0.0f);
  fz_context* c = ctx();
  operation(doc, moves ? "Move comment" : "Change comment", [&] {
    bool whole = true;
    guard([&] {
      pdf_obj* const obj = commentAt(c, doc, page, index);
      const Kind* const kind = kindOf(c, obj);
      if ((says && kind->annot == PDF_ANNOT_FREE_TEXT) || (colours && !kind->words && kind->annot != PDF_ANNOT_TEXT) ||
          (moves && kind->annot != PDF_ANNOT_TEXT)) {
        whole = false;
        return;
      }
      if (says) say(c, obj, text);
      if (moves) {
        fz_rect paper;
        fz_matrix seen;
        pdf_page_obj_transform(c, pdf_lookup_page_obj(c, doc.pdf, page), &paper, &seen);
        paper = fz_transform_rect(paper, seen);
        fz_rect box = fz_transform_rect(pdf_dict_get_rect(c, obj, PDF_NAME(Rect)), seen);
        const float w = box.x1 - box.x0, h = box.y1 - box.y0;
        box.x0 = std::clamp(x, paper.x0, std::max(paper.x0, paper.x1 - w));
        box.y0 = std::clamp(y, paper.y0, std::max(paper.y0, paper.y1 - h));
        box.x1 = box.x0 + w;
        box.y1 = box.y0 + h;
        pdf_dict_put_rect(c, obj, PDF_NAME(Rect), fz_transform_rect(box, fz_invert_matrix(seen)));
      }
      stampNow(c, obj);
      if (!colours) return;
      pdf_page* pg = nullptr;
      fz_var(pg);
      fz_try(c) {
        pg = pdf_load_page(c, doc.pdf, page);
        for (pdf_annot* annot = pdf_first_annot(c, pg); annot; annot = pdf_next_annot(c, annot)) {
          if (pdf_objcmp_resolve(c, pdf_annot_obj(c, annot), obj) != 0) continue;
          pdf_set_annot_color(c, annot, 3, colour);
          pdf_annot_request_resynthesis(c, annot);
          pdf_update_annot(c, annot);
          break;
        }
      }
      fz_always(c) {
        if (pg) fz_drop_page(c, &pg->super);
      }
      fz_catch(c) fz_rethrow(c);
    });
    if (!whole) throw Error("locked", "Another program drew this comment, and only that program can change it.");
    doc.marked(page);
  });
  return {{"changed", true}, {"revision", doc.revision}};
}

// {page, comment}: it goes, with the window it opens in and what was answered.
json removeComment(Doc& doc, const json& request) {
  const int page = pageAsked(doc, request), index = request.value("comment", -1);
  refuseUnless(doc, page, index, kReadOnly | kLocked, "Whoever made this comment does not let it be removed.");
  fz_context* c = ctx();
  std::vector<int> group;
  operation(doc, "Remove comment", [&] {
    guard([&] {
      pdf_obj* const from = pdf_lookup_page_obj(c, doc.pdf, page);
      pdf_obj* const obj = pdf_keep_obj(c, commentAt(c, doc, page, index));
      fz_try(c) {
        pdf_array_delete(c, pdf_dict_get(c, from, PDF_NAME(Annots)), index);
        takeAlong(c, obj, from, nullptr, group);
      }
      fz_always(c) pdf_drop_obj(c, obj);
      fz_catch(c) fz_rethrow(c);
    });
    doc.marked(page);
  });
  return {{"changed", true}, {"revision", doc.revision}};
}

}  // namespace palimpsest
