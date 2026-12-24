// Looking at a document: page pictures, the text as it reads, search,
// selection, the outline and links.
#include "engine.h"

#include <cmath>
#include <cstdlib>
#include <cstring>

namespace palimpsest {

namespace {

// So many letters in a row without a space are no word, but a line that was
// set tight: its spaces are too narrow for MuPDF to see them.
bool tight(const fz_stext_line* line) {
  int row = 0;
  for (const fz_stext_char* ch = line->first_char; ch; ch = ch->next) {
    row = ch->c == ' ' || ch->c == '-' || ch->c == '/' || isCjk(static_cast<char32_t>(ch->c)) ? 0 : row + 1;
    if (row > 24) return true;
  }
  return false;
}

// Puts the spaces of tight lines in, where the page as it is edited has them:
// words are found, copied and read as they stand there.
void spaceOut(Doc& doc, int page, fz_stext_page* text) {
  std::shared_ptr<PageModel> model;
  for (fz_stext_block* block = text->first_block; block; block = block->next) {
    if (block->type != FZ_STEXT_BLOCK_TEXT) continue;
    for (fz_stext_line* line = block->u.t.first_line; line; line = line->next) {
      if (!tight(line)) continue;
      if (!model) model = modelOf(doc, page);
      const fz_point at = line->first_char->origin, end = line->last_char->origin;
      for (const Line& own : model->lines) {
        // The same line: it starts on this one's baseline.
        const fz_point from = fz_make_point(at.x - own.origin.x, at.y - own.origin.y);
        const fz_point to = fz_make_point(end.x - own.origin.x, end.y - own.origin.y);
        if (std::fabs(dot(from, own.up)) > 0.1f * own.em || std::fabs(dot(to, own.up)) > 0.1f * own.em) continue;
        fz_stext_char* ch = line->first_char;
        float along = 0;
        for (const LineAtom& atom : own.atoms) {
          const float mid = along + atom.w / 2;
          along += atom.w;
          if (atom.text != U" ") continue;
          auto start = [&](const fz_stext_char* one) {
            return dot(fz_make_point(one->origin.x - own.origin.x, one->origin.y - own.origin.y), own.dir);
          };
          while (ch->next && start(ch->next) < mid) ch = ch->next;
          if (!ch->next || start(ch) > mid || ch->c == ' ' || ch->next->c == ' ') continue;
          guard([&] {
            fz_context* c = ctx();
            fz_stext_char* const made = static_cast<fz_stext_char*>(fz_pool_alloc(c, text->pool, sizeof(fz_stext_char)));
            *made = *ch;
            made->c = ' ';
            made->flags |= FZ_STEXT_SYNTHETIC;
            made->origin = fz_make_point(own.origin.x + own.dir.x * (mid - atom.w / 2), own.origin.y + own.dir.y * (mid - atom.w / 2));
            made->quad = fz_make_quad(ch->quad.ur.x, ch->quad.ur.y, ch->next->quad.ul.x, ch->next->quad.ul.y,
                                      ch->quad.lr.x, ch->quad.lr.y, ch->next->quad.ll.x, ch->next->quad.ll.y);
            made->font = fz_keep_font(c, ch->font);
            made->next = ch->next;
            ch->next = made;
          });
          ch = ch->next->next;
        }
      }
    }
  }
}

}  // namespace

fz_stext_page* stextOf(Doc& doc, int page) {
  auto found = doc.stext.find(page);
  if (found != doc.stext.end()) return found->second;
  fz_context* c = ctx();
  if (doc.stext.size() > 32) {
    for (auto& entry : doc.stext) fz_drop_stext_page(c, entry.second);
    doc.stext.clear();
  }
  fz_stext_page* text = nullptr;
  guard([&] {
    fz_stext_options options;
    std::memset(&options, 0, sizeof options);
    options.flags = FZ_STEXT_PRESERVE_WHITESPACE;
    options.scale = 1;
    text = fz_new_stext_page_from_page_number(c, &doc.pdf->super, page, &options);
  });
  doc.stext[page] = text;
  try {
    spaceOut(doc, page, text);
  } catch (const Error&) {
    // The page is read as MuPDF reads it.
  }
  return text;
}

static fz_point pointOf(const json& value) {
  if (!value.is_array() || value.size() != 2) throw Error("bad-request", "A point is [x, y].");
  return fz_make_point(value[0].get<float>(), value[1].get<float>());
}

void appendUtf8(std::string& out, int ch) {
  char buffer[8];
  const int n = fz_runetochar(buffer, ch);
  out.append(buffer, n);
}

namespace {

// `item`: the same entry as the file has it, for its number; null once the two
// no longer go together (a file may be damaged).
json outlineJson(fz_context* c, fz_document* base, fz_outline* node, pdf_obj* item, int depth) {
  json list = json::array();
  for (; node; node = node->next, item = pdf_dict_get(c, item, PDF_NAME(Next))) {
    const char* const title = node->title ? node->title : "";
    if (item && std::strcmp(title, pdf_dict_get_text_string(c, item, PDF_NAME(Title))) != 0) item = nullptr;
    json entry = {{"title", title}, {"page", node->page.page}, {"entry", pdf_is_indirect(c, item) ? pdf_to_num(c, item) : 0}};
    if (node->page.page >= 0) entry["y"] = std::isfinite(node->y) ? node->y : 0.0f;
    if (node->uri && fz_is_external_link(c, node->uri)) entry["uri"] = node->uri;
    if (node->down && depth < 12)
      entry["children"] = outlineJson(c, base, node->down, pdf_dict_get(c, item, PDF_NAME(First)), depth + 1);
    list.push_back(std::move(entry));
  }
  return list;
}

}  // namespace

uint8_t* renderPage(Doc& doc, const json& request, int* width, int* height) {
  const int page = pageOf(doc, request);
  const float scale = request.value("scale", 1.0f);
  if (!(scale > 0.01f && scale < 64.0f)) throw Error("bad-request", "scale is out of range.");
  const bool dark = request.contains("dark") && request["dark"].is_object();
  fz_context* c = ctx();
  uint8_t* out = nullptr;
  fz_display_list* list = nullptr;
  const fz_matrix m = fz_scale(scale, scale);
  fz_irect area = fz_empty_irect;
  guard([&] {
    fz_page* pg = nullptr;
    fz_pixmap* pix = nullptr;
    fz_device* device = nullptr;
    fz_var(pg);
    fz_var(pix);
    fz_var(device);
    fz_var(list);
    fz_try(c) {
      pg = fz_load_page(c, &doc.pdf->super, page);
      fz_rect box = fz_bound_page(c, pg);
      if (request.contains("clip") && request["clip"].is_array() && request["clip"].size() == 4) {
        const json& clip = request["clip"];
        box = fz_intersect_rect(box, fz_make_rect(clip[0].get<float>(), clip[1].get<float>(),
                                                  clip[2].get<float>(), clip[3].get<float>()));
      }
      area = fz_round_rect(fz_transform_rect(box, m));
      const int64_t w = area.x1 - area.x0, h = area.y1 - area.y0;
      if (w <= 0 || h <= 0) fz_throw(c, FZ_ERROR_ARGUMENT, "nothing to draw");
      if (w * h > 80ll * 1000 * 1000) fz_throw(c, FZ_ERROR_ARGUMENT, "picture too large");
      pix = fz_new_pixmap_with_bbox(c, fz_device_rgb(c), area, nullptr, 1);
      fz_clear_pixmap_with_value(c, pix, 0xFF);
      device = fz_new_draw_device(c, fz_identity, pix);
      if (dark) {
        // Gone over again for its pictures.
        list = fz_new_display_list_from_page(c, pg);
        fz_run_display_list(c, list, device, m, fz_infinite_rect, nullptr);
      } else {
        fz_run_page(c, pg, device, m, nullptr);
      }
      fz_close_device(c, device);
      out = static_cast<uint8_t*>(std::malloc(static_cast<size_t>(w * h * 4)));
      if (!out) fz_throw(c, FZ_ERROR_SYSTEM, "out of memory");
      for (int64_t y = 0; y < h; y++)
        std::memcpy(out + y * w * 4, pix->samples + y * pix->stride, static_cast<size_t>(w * 4));
      *width = static_cast<int>(w);
      *height = static_cast<int>(h);
    }
    fz_always(c) {
      fz_drop_device(c, device);
      fz_drop_pixmap(c, pix);
      fz_drop_page(c, pg);
    }
    fz_catch(c) {
      std::free(out);
      out = nullptr;
      fz_drop_display_list(c, list);
      list = nullptr;
      fz_rethrow(c);
    }
  });
  if (!dark) return out;
  fz_pixmap* stay = nullptr;
  try {
    stay = picturesThatStay(doc, page, list, m, area);
    darken(out, *width, *height, stay, request["dark"]);
  } catch (...) {
    fz_drop_pixmap(c, stay);
    fz_drop_display_list(c, list);
    std::free(out);
    throw;
  }
  fz_drop_pixmap(c, stay);
  fz_drop_display_list(c, list);
  return out;
}

namespace {
std::string base64(const unsigned char* data, size_t n) {
  static const char table[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  std::string out;
  out.reserve((n + 2) / 3 * 4);
  for (size_t i = 0; i < n; i += 3) {
    const unsigned v = (data[i] << 16) | ((i + 1 < n ? data[i + 1] : 0) << 8) | (i + 2 < n ? data[i + 2] : 0);
    out.push_back(table[(v >> 18) & 63]);
    out.push_back(table[(v >> 12) & 63]);
    out.push_back(i + 1 < n ? table[(v >> 6) & 63] : '=');
    out.push_back(i + 2 < n ? table[v & 63] : '=');
  }
  return out;
}
}  // namespace

// A picture of the page as the file holds it, not as the page shows it: its
// own pixels, whatever size it is drawn at. A JPEG in grey or RGB is written
// byte for byte, as its camera or its program made it. Anything else is
// written as a PNG, which loses nothing: its pixels in grey or RGB, with the
// picture's soft mask as its transparency when the two are of one size.
// Without `path` nothing is written, and the answer says what would be.
json exportImage(Doc& doc, const json& request) {
  const int page = pageOf(doc, request);
  auto model = modelOf(doc, page);
  const int index = request.value("drawing", -1);
  if (index < 0 || index >= static_cast<int>(model->drawings.size())) throw Error("no-item", "There is no such picture.");
  const Drawing& drawing = model->drawings[static_cast<size_t>(index)];
  if (drawing.kind == 'f')
    throw Error("locked", "This is a drawing made of lines and shapes, not a picture: there is no bitmap to save.");
  const std::string path = request.value("path", "");
  fz_image* image = imageOfDraw(doc, page, drawing.op);
  if (!image) throw Error("no-item", "There is no such picture.");
  bool jpeg = false;
  int width = 0, height = 0;
  try {
    guard([&] {
      fz_context* c = ctx();
      fz_pixmap* pix = nullptr;
      fz_pixmap* plain = nullptr;
      fz_pixmap* mask = nullptr;
      fz_pixmap* both = nullptr;
      fz_var(pix);
      fz_var(plain);
      fz_var(mask);
      fz_var(both);
      fz_try(c) {
        width = image->w;
        height = image->h;
        fz_compressed_buffer* packed = fz_compressed_image_buffer(c, image);
        const enum fz_colorspace_type kind = fz_colorspace_type(c, image->colorspace);
        jpeg = packed && packed->buffer && packed->params.type == FZ_IMAGE_JPEG && !image->use_decode &&
               !image->use_colorkey && !image->imagemask &&
               (kind == FZ_COLORSPACE_GRAY || kind == FZ_COLORSPACE_RGB);
        if (jpeg) {
          if (!path.empty()) fz_save_buffer(c, packed->buffer, path.c_str());
        } else if (!path.empty()) {
          pix = fz_get_pixmap_from_image(c, image, nullptr, nullptr, nullptr, nullptr);
          fz_colorspace* space = fz_pixmap_colorspace(c, pix);
          if (!space) {
            // A stencil: ink where it is set. Black on white.
            plain = fz_new_pixmap(c, fz_device_gray(c), pix->w, pix->h, nullptr, 0);
            for (int y = 0; y < pix->h; y++) {
              const unsigned char* from = pix->samples + static_cast<ptrdiff_t>(y) * pix->stride;
              unsigned char* to = plain->samples + static_cast<ptrdiff_t>(y) * plain->stride;
              for (int x = 0; x < pix->w; x++) to[x] = static_cast<unsigned char>(255 - from[x * pix->n + pix->n - 1]);
            }
          } else if (fz_colorspace_type(c, space) != FZ_COLORSPACE_GRAY &&
                     fz_colorspace_type(c, space) != FZ_COLORSPACE_RGB) {
            plain = fz_convert_pixmap(c, pix, fz_device_rgb(c), nullptr, nullptr, fz_default_color_params, 1);
          } else {
            plain = fz_keep_pixmap(c, pix);
          }
          if (image->mask && !plain->alpha) {
            mask = fz_get_pixmap_from_image(c, image->mask, nullptr, nullptr, nullptr, nullptr);
            if (mask->w == plain->w && mask->h == plain->h && mask->n == 1)
              both = fz_new_pixmap_from_color_and_mask(c, plain, mask);
          }
          fz_save_pixmap_as_png(c, both ? both : plain, path.c_str());
        }
      }
      fz_always(c) {
        fz_drop_pixmap(c, both);
        fz_drop_pixmap(c, mask);
        fz_drop_pixmap(c, plain);
        fz_drop_pixmap(c, pix);
      }
      fz_catch(c) fz_rethrow(c);
    });
  } catch (...) {
    fz_drop_image(ctx(), image);
    throw;
  }
  fz_drop_image(ctx(), image);
  json out = {{"format", jpeg ? "jpg" : "png"}, {"width", width}, {"height", height}, {"written", !path.empty()}};
  if (!path.empty()) out["path"] = path;
  return out;
}

// The page, or a part of it, as a PNG in base64: for whoever cannot take
// raw pixels (an assistant looking at a page).
json pagePicture(Doc& doc, const json& request) {
  const int page = pageOf(doc, request);
  const float scale = request.value("scale", 1.0f);
  if (!(scale > 0.01f && scale < 16.0f)) throw Error("bad-request", "scale is out of range.");
  fz_context* c = ctx();
  json result;
  guard([&] {
    fz_page* pg = nullptr;
    fz_pixmap* pix = nullptr;
    fz_device* device = nullptr;
    fz_buffer* png = nullptr;
    fz_var(pg);
    fz_var(pix);
    fz_var(device);
    fz_var(png);
    fz_try(c) {
      pg = fz_load_page(c, &doc.pdf->super, page);
      fz_rect box = fz_bound_page(c, pg);
      if (request.contains("clip") && request["clip"].is_array() && request["clip"].size() == 4) {
        const json& clip = request["clip"];
        box = fz_intersect_rect(box, fz_make_rect(clip[0].get<float>(), clip[1].get<float>(),
                                                  clip[2].get<float>(), clip[3].get<float>()));
      }
      const fz_matrix m = fz_scale(scale, scale);
      const fz_irect area = fz_round_rect(fz_transform_rect(box, m));
      const int64_t w = area.x1 - area.x0, h = area.y1 - area.y0;
      if (w <= 0 || h <= 0) fz_throw(c, FZ_ERROR_ARGUMENT, "nothing to draw");
      if (w * h > 16ll * 1000 * 1000) fz_throw(c, FZ_ERROR_ARGUMENT, "picture too large");
      pix = fz_new_pixmap_with_bbox(c, fz_device_rgb(c), area, nullptr, 0);
      fz_clear_pixmap_with_value(c, pix, 0xFF);
      device = fz_new_draw_device(c, fz_identity, pix);
      fz_run_page(c, pg, device, m, nullptr);
      fz_close_device(c, device);
      png = fz_new_buffer_from_pixmap_as_png(c, pix, fz_default_color_params);
      unsigned char* bytes = nullptr;
      const size_t n = fz_buffer_storage(c, png, &bytes);
      result = {{"page", page}, {"width", w}, {"height", h}, {"png", base64(bytes, n)}};
    }
    fz_always(c) {
      fz_drop_buffer(c, png);
      fz_drop_device(c, device);
      fz_drop_pixmap(c, pix);
      fz_drop_page(c, pg);
    }
    fz_catch(c) fz_rethrow(c);
  });
  return result;
}

const std::set<std::u32string>& wordsOfPage(Doc& doc, int page) {
  const int revision = doc.pageRev(page);
  const auto found = doc.pageWords.find(page);
  if (found != doc.pageWords.end() && found->second.first == revision) return found->second.second;
  std::set<std::u32string> words;
  fz_context* c = ctx();
  fz_stext_page* text = nullptr;
  try {
    guard([&] {
      fz_stext_options options;
      std::memset(&options, 0, sizeof options);
      options.flags = FZ_STEXT_PRESERVE_WHITESPACE;
      options.scale = 1;
      text = fz_new_stext_page_from_page_number(c, &doc.pdf->super, page, &options);
    });
    for (fz_stext_block* block = text->first_block; block; block = block->next) {
      if (block->type != FZ_STEXT_BLOCK_TEXT) continue;
      for (fz_stext_line* line = block->u.t.first_line; line; line = line->next) {
        std::u32string read;
        for (fz_stext_char* ch = line->first_char; ch; ch = ch->next) read += static_cast<char32_t>(ch->c);
        wordsIn(read, words);
      }
    }
  } catch (const Error&) {
    // A page that cannot be read says nothing of any word.
  }
  if (text) fz_drop_stext_page(c, text);
  auto& kept = doc.pageWords[page];
  kept = {revision, std::move(words)};
  return kept.second;
}

json pageText(Doc& doc, const json& request) {
  const int page = pageOf(doc, request);
  fz_stext_page* text = stextOf(doc, page);
  json blocks = json::array();
  std::string all;
  for (fz_stext_block* block = text->first_block; block; block = block->next) {
    if (block->type != FZ_STEXT_BLOCK_TEXT) continue;
    json lines = json::array();
    for (fz_stext_line* line = block->u.t.first_line; line; line = line->next) {
      std::string s;
      for (fz_stext_char* ch = line->first_char; ch; ch = ch->next) appendUtf8(s, ch->c);
      while (!s.empty() && (s.back() == ' ' || s.back() == '\n')) s.pop_back();
      if (s.empty()) continue;
      all += s;
      all += '\n';
      lines.push_back({{"box", rectJson(line->bbox)}, {"text", s}});
    }
    if (lines.empty()) continue;
    all += '\n';
    blocks.push_back({{"box", rectJson(block->bbox)}, {"lines", std::move(lines)}});
  }
  while (!all.empty() && all.back() == '\n') all.pop_back();
  return {{"page", page}, {"revision", doc.pageRev(page)}, {"text", all}, {"blocks", std::move(blocks)}};
}

json searchText(Doc& doc, const json& request) {
  const std::string query = request.value("query", "");
  if (query.empty()) throw Error("bad-request", "query is needed.");
  fz_context* c = ctx();
  int count = 0;
  guard([&] { count = pdf_count_pages(c, doc.pdf); });
  const int from = std::max(0, request.value("from", 0));
  const int to = std::min(count, request.value("to", count));
  const int limit = std::max(1, std::min(2000, request.value("limit", 500)));
  json hits = json::array();
  int found = 0;
  bool more = false;
  for (int page = from; page < to && !more; page++) {
    fz_stext_page* text = nullptr;
    try {
      text = stextOf(doc, page);
    } catch (const Error&) {
      continue;  // a page that cannot be read has no hits
    }
    const int max = 512;
    std::vector<fz_quad> quads(max);
    std::vector<int> marks(max);
    int n = 0;
    guard([&] { n = fz_search_stext_page(c, text, query.c_str(), marks.data(), quads.data(), max); });
    json current;
    for (int i = 0; i < n; i++) {
      if (marks[i] || current.is_null()) {
        if (!current.is_null()) hits.push_back(std::move(current));
        if (found >= limit) {
          more = true;
          current = nullptr;
          break;
        }
        found++;
        current = {{"page", page}, {"quads", json::array()}};
      }
      current["quads"].push_back(quadJson(quads[i]));
    }
    if (!current.is_null()) hits.push_back(std::move(current));
  }
  return {{"hits", std::move(hits)}, {"more", more}, {"pages", {from, to}}};
}

json selectText(Doc& doc, const json& request) {
  const int page = pageOf(doc, request);
  fz_stext_page* text = stextOf(doc, page);
  fz_point a = pointOf(request.value("a", json())), b = pointOf(request.value("b", json()));
  const std::string unit = request.value("unit", "chars");
  const int mode = unit == "words" ? FZ_SELECT_WORDS : unit == "lines" ? FZ_SELECT_LINES : FZ_SELECT_CHARS;
  fz_context* c = ctx();
  json quads = json::array();
  std::string copied;
  guard([&] {
    fz_quad buffer[1024];
    fz_snap_selection(c, text, &a, &b, mode);
    const int n = fz_highlight_selection(c, text, a, b, buffer, 1024);
    for (int i = 0; i < n; i++) quads.push_back(quadJson(buffer[i]));
    if (n > 0 && request.value("text", true)) {
      char* s = fz_copy_selection(c, text, a, b, 0);
      copied = s ? s : "";
      fz_free(c, s);
    }
  });
  return {{"page", page}, {"quads", std::move(quads)}, {"text", copied}};
}

json outlineOf(Doc& doc) {
  fz_context* c = ctx();
  json items = json::array();
  guard([&] {
    fz_outline* outline = nullptr;
    fz_var(outline);
    fz_try(c) {
      outline = fz_load_outline(c, &doc.pdf->super);
      pdf_obj* const root = pdf_dict_getp(c, pdf_trailer(c, doc.pdf), "Root/Outlines");
      items = outlineJson(c, &doc.pdf->super, outline, pdf_dict_get(c, root, PDF_NAME(First)), 0);
    }
    fz_always(c) fz_drop_outline(c, outline);
    fz_catch(c) fz_rethrow(c);
  });
  return {{"outline", std::move(items)}};
}

}  // namespace palimpsest
