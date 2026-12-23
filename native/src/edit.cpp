// Changing what a page says and where things sit, without setting the page
// again: only the show-text operators a change touches are rewritten.
#include "engine.h"

#include <algorithm>

namespace palimpsest {

namespace {

struct Piece {
  LineAtom::Kind kind = LineAtom::G;
  int run = -1;
  int atom = -1;        // the run's atom this is, or -1
  bool fresh = false;   // typed in by this change
  bool between = false; // the space between two runs, set by position alone
  float w = 0;          // page points
  float extra = 0;      // more room after it, when the line is fitted
  std::string fontRes;  // a stand-in font's resource name, for a fresh glyph
  std::string bytes;    // a fresh glyph's character code
  bool blank = false;   // a space glyph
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

}  // namespace

int lineAt(const PageModel& model, fz_point origin) {
  int best = -1;
  float bestDistance = 1e9f;
  for (size_t i = 0; i < model.lines.size(); i++) {
    const fz_point d = fz_make_point(model.lines[i].origin.x - origin.x, model.lines[i].origin.y - origin.y);
    const float distance = len(d);
    if (distance < bestDistance) {
      bestDistance = distance;
      best = static_cast<int>(i);
    }
  }
  return bestDistance < 2.0f ? best : -1;
}

namespace {

int lineNear(const PageModel& model, fz_point origin) { return lineAt(model, origin); }

json applyLineEdit(Doc& doc, std::shared_ptr<PageModel> model, int lineIndex, const std::u32string& want,
                   const std::string& fit) {
  const PageModel& m = *model;
  const Line& line = m.lines[lineIndex];
  const std::u32string& now = line.text;
  const int page = m.page;

  // What changed: the text between a common start and a common end.
  size_t prefix = 0;
  while (prefix < now.size() && prefix < want.size() && now[prefix] == want[prefix]) prefix++;
  size_t suffix = 0;
  while (suffix < now.size() - prefix && suffix < want.size() - prefix &&
         now[now.size() - 1 - suffix] == want[want.size() - 1 - suffix])
    suffix++;
  size_t a = prefix, b = now.size() - suffix;
  std::u32string typed = want.substr(prefix, want.size() - suffix - prefix);

  // The same span in atoms. A glyph that stands for several characters (fi)
  // is replaced whole.
  const int count = static_cast<int>(line.atoms.size());
  int first, last;  // atoms [first, last) go
  auto charsBefore = [&](int atom) {
    size_t i = 0;
    while (i < line.charAtom.size() && line.charAtom[i] < atom) i++;
    return i;
  };
  if (a < b) {
    first = line.charAtom[a];
    last = line.charAtom[b - 1] + 1;
    const size_t startsAt = charsBefore(first);
    if (startsAt < a) typed = now.substr(startsAt, a - startsAt) + typed;
    const size_t endsAt = charsBefore(last);
    if (endsAt > b) typed += now.substr(b, endsAt - b);
  } else if (a < now.size()) {
    const int at = line.charAtom[a];
    const size_t startsAt = charsBefore(at);
    if (startsAt < a) {
      const size_t endsAt = charsBefore(at + 1);
      typed = now.substr(startsAt, a - startsAt) + typed + now.substr(a, endsAt - a);
      first = at;
      last = at + 1;
    } else {
      first = last = at;
    }
  } else {
    first = last = count;
  }
  bool removesGlyph = false;
  for (int i = first; i < last; i++) removesGlyph = removesGlyph || line.atoms[i].kind == LineAtom::G;
  if (removesGlyph) {
    // Pair kerns next to a removed letter belonged to it.
    while (first > 0 && line.atoms[first - 1].kind == LineAtom::K && line.atoms[first - 1].atom >= 0) first--;
    while (last < count && line.atoms[last].kind == LineAtom::K && line.atoms[last].atom >= 0) last++;
  }

  // The run the new text joins: the one it replaces text in, else the one
  // before it, else the one after.
  int host = -1;
  for (int i = first; i < last && host < 0; i++)
    if (line.atoms[i].atom >= 0) host = line.atoms[i].run;
  if (host < 0 && first > 0) host = line.atoms[first - 1].run;
  if (host < 0 && last < count) host = line.atoms[last].run;
  if (host < 0) host = line.runs.front();
  const Run& hostRun = m.runs[host];
  FontInfo& font = *hostRun.font;

  // A space between words: as wide as the line's other spaces.
  std::vector<float> gaps;
  bool spaceGlyphs = false;
  for (const LineAtom& atom : line.atoms) {
    if ((atom.kind == LineAtom::Gap || atom.kind == LineAtom::XGap) && atom.w < 1.2f * line.em) gaps.push_back(atom.w);
    if (atom.kind == LineAtom::G && atom.text == U" ") spaceGlyphs = true;
  }
  uint32_t spaceCode = 0;
  int spaceBytes = 0;
  const bool hasSpace = font.encode(U' ', &spaceCode, &spaceBytes);
  auto glyphWidth = [&](float thousandths, bool blank) {
    float adv = (thousandths * 0.001f * hostRun.size + hostRun.charSpace) * hostRun.scale;
    if (blank) adv += hostRun.wordSpace * hostRun.scale;
    return adv * hostRun.sx;
  };
  float natural = median(gaps);
  if (natural <= 0)
    natural = hasSpace ? glyphWidth(font.width(spaceCode), spaceBytes == 1 && spaceCode == 32) : 0.28f * hostRun.em;
  if (natural <= 0) natural = 0.28f * hostRun.em;

  json result = {{"changed", true}};
  Mods mods;
  const fz_point keptOrigin = line.origin;

  operation(doc, "Edit text", [&] {
    fz_context* c = ctx();
    // Letters the document's own font cannot set come from a font file on
    // this computer, added to the file.
    std::u32string letters, lacking;
    for (char32_t ch : typed) {
      if (ch == U' ') continue;
      if (letters.find(ch) == std::u32string::npos) letters += ch;
      uint32_t code;
      int nbytes;
      if (!font.encode(ch, &code, &nbytes) && lacking.find(ch) == std::u32string::npos) lacking += ch;
    }
    Donor* donor = nullptr;
    bool allFromDonor = false;
    if (!lacking.empty()) {
      pdf_page* pg = nullptr;
      guard([&] { pg = pdf_load_page(c, doc.pdf, page); });
      std::string missing;
      try {
        donor = donorFor(doc, pg, font, letters, &missing);
        if (donor && !donor->exact) {
          // Another design: set the whole word in it, not single letters.
          std::u32string word = typed;
          int from = first, to = last;
          auto letter = [&](int i) {
            const LineAtom& atom = line.atoms[i];
            return atom.run == host && atom.atom >= 0 &&
                   (atom.kind == LineAtom::K || (atom.kind == LineAtom::G && atom.text != U" "));
          };
          while (from > 0 && letter(from - 1)) word = line.atoms[--from].text + word;
          while (to < count && letter(to)) word += line.atoms[to++].text;
          std::u32string wordLetters;
          for (char32_t ch : word)
            if (ch != U' ' && wordLetters.find(ch) == std::u32string::npos) wordLetters += ch;
          std::string unused;
          Donor* whole = donorFor(doc, pg, font, wordLetters, &unused);
          if (whole && !whole->exact) {
            donor = whole;
            typed = word;
            first = from;
            last = to;
          }
          allFromDonor = true;
        } else if (!donor) {
          donor = donorFor(doc, pg, font, lacking, &missing);
        }
      } catch (...) {
        fz_drop_page(c, &pg->super);
        throw;
      }
      fz_drop_page(c, &pg->super);
      if (!donor) {
        throw Error("no-glyph", "No font on this computer has these characters: " +
                                    (missing.empty() ? utf8(lacking) : missing));
      }
      result["font"] = {{"name", donor->label}, {"same", donor->exact}};
    }

    std::vector<Piece> fresh;
    for (char32_t ch : typed) {
      Piece piece;
      piece.run = host;
      piece.fresh = true;
      if (ch == U' ') {
        if (hasSpace && (spaceGlyphs || gaps.empty())) {
          font.claim(doc, spaceCode);
          piece.kind = LineAtom::G;
          piece.blank = true;
          piece.bytes = codeBytes(spaceCode, spaceBytes);
          piece.w = glyphWidth(font.width(spaceCode), spaceBytes == 1 && spaceCode == 32);
        } else {
          piece.kind = LineAtom::Gap;
          piece.w = natural;
        }
        fresh.push_back(std::move(piece));
        continue;
      }
      uint32_t code = 0;
      int nbytes = 0;
      piece.kind = LineAtom::G;
      if (!allFromDonor && font.encode(ch, &code, &nbytes)) {
        font.claim(doc, code);
        piece.bytes = codeBytes(code, nbytes);
        piece.w = glyphWidth(font.width(code), false);
      } else {
        int gid = 0;
        float advance = 0;
        guard([&] {
          gid = fz_encode_character(c, donor->font, static_cast<int>(ch));
          advance = fz_advance_glyph(c, donor->font, gid, 0);
        });
        piece.fontRes = donor->resName;
        piece.bytes = codeBytes(static_cast<uint32_t>(gid), 2);
        piece.w = (advance * hostRun.size + hostRun.charSpace) * hostRun.scale * hostRun.sx;
      }
      fresh.push_back(std::move(piece));
    }

    // The line as it will be.
    std::vector<Piece> pieces;
    auto keep = [&](int i) {
      const LineAtom& atom = line.atoms[i];
      Piece piece;
      piece.kind = atom.kind;
      piece.run = atom.run;
      piece.atom = atom.atom;
      piece.between = atom.atom < 0;
      piece.w = atom.w;
      piece.blank = atom.kind == LineAtom::G && atom.text == U" ";
      pieces.push_back(std::move(piece));
    };
    float before = 0, after = 0;
    for (int i = 0; i < count; i++) before += line.atoms[i].w;
    for (int i = 0; i < first; i++) keep(i);
    for (Piece& piece : fresh) pieces.push_back(piece);
    for (int i = last; i < count; i++) keep(i);
    for (const Piece& piece : pieces) after += piece.w;
    const float change = after - before;

    // A line set to the full measure keeps its right edge: the change is
    // shared out among the spaces between its words.
    int spaces = 0;
    for (const Piece& piece : pieces)
      if (piece.kind == LineAtom::Gap || piece.kind == LineAtom::XGap || piece.blank) spaces++;
    bool fitted = false;
    const bool wantFit = fit == "keep" || (fit == "auto" && line.flushRight);
    if (wantFit && spaces > 0 && std::fabs(change) > 0.001f) {
      const float each = -change / spaces;
      // Spaces give a little, as a typesetter's do; past that the line moves.
      const bool asked = fit == "keep";
      const float tighter = (asked ? 0.6f : 0.35f) * natural, looser = (asked ? 1.5f : 0.6f) * natural;
      if (each >= -tighter && each <= looser) {
        for (Piece& piece : pieces) {
          if (piece.kind == LineAtom::Gap || piece.kind == LineAtom::XGap)
            piece.w += each;
          else if (piece.blank)
            piece.extra += each;
        }
        fitted = true;
        result["spaces"] = {{"count", spaces}, {"each", std::round(each * 1000) / 1000}, {"of", std::round(natural * 1000) / 1000}};
      }
    }
    result["width"] = std::round(change * 100) / 100;
    result["edge"] = std::fabs(change) <= 0.001f ? "same" : fitted ? "kept" : "moved";

    // Where every run now starts, and what each now holds.
    const size_t runCount = m.runs.size();
    std::vector<float> newStart(runCount, 0), newWidth(runCount, 0);
    std::vector<char> hasStart(runCount, 0), changed(runCount, 0);
    std::vector<std::vector<const Piece*>> held(runCount);
    float x = 0;
    for (const Piece& piece : pieces) {
      if (piece.between) {
        x += piece.w;
        continue;
      }
      if (!hasStart[piece.run]) {
        hasStart[piece.run] = 1;
        newStart[piece.run] = x;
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
      newWidth[ri] = width;
      if (same) continue;
      changed[ri] = 1;
      ShowMod& mod = mods.shows[run.op];
      mod.replace = true;
      const float unit = run.size * run.scale * run.sx;  // page points per em of kern
      auto kern = [&](Segment& seg, float w) {
        if (std::fabs(unit) < 1e-6f || std::fabs(w) < 1e-5f) return;
        const float number = -w * 1000.0f / unit;
        if (!seg.items.empty() && seg.items.back().kern)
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
        const std::string res = piece.kind == LineAtom::G
                                    ? piece.fontRes
                                    : (mod.segments.empty() ? piece.fontRes : mod.segments.back().fontRes);
        if (mod.segments.empty() || mod.segments.back().fontRes != res) {
          mod.segments.emplace_back();
          mod.segments.back().fontRes = res;
        }
        Segment& seg = mod.segments.back();
        if (piece.kind == LineAtom::G) {
          if (piece.fresh) {
            glyph(seg, piece.bytes);
          } else {
            const Atom& atom = run.atoms[piece.atom];
            glyph(seg, codeBytes(atom.code, atom.nbytes));
          }
          kern(seg, piece.extra);
        } else {
          kern(seg, piece.w);
        }
      }
    }

    // Runs set at a place of their own are moved to where the line now has
    // them; runs that follow on from the one before move with it.
    float carried = 0;  // how far the pen is from where it was, after the last run
    for (size_t j = 0; j < runCount; j++) {
      const Run& run = m.runs[j];
      const float base = run.explicitPos ? 0 : carried;
      const float oldWidth = run.width * run.sx;
      if (run.line == lineIndex && run.glyphs > 0 && !hasStart[j]) {
        // Nothing of it is left.
        ShowMod& mod = mods.shows[run.op];
        mod.replace = true;
        mod.segments.clear();
        carried = base - oldWidth;
        continue;
      }
      float wanted = 0;
      if (run.line == lineIndex) {
        const float old = dot(fz_make_point(run.origin.x - line.origin.x, run.origin.y - line.origin.y), line.dir);
        wanted = newStart[j] - old;
      }
      const float correction = wanted - base;
      if (std::fabs(correction) > 0.004f && run.sx > 0) mods.shows[run.op].before = correction / run.sx;
      const float width = (run.line == lineIndex && changed[j]) ? newWidth[j] : oldWidth;
      carried = wanted + (width - oldWidth);
    }
    rewritePage(doc, page, mods);
  });

  auto fresh = modelOf(doc, page);
  result["revision"] = fresh->revision;
  const int at = lineNear(*fresh, keptOrigin);
  if (at >= 0) {
    result["line"] = at;
    result["text"] = utf8(fresh->lines[at].text);
  }
  return result;
}

void checkRevision(Doc& doc, int page, const json& request) {
  if (request.contains("revision") && request["revision"].is_number_integer() &&
      request["revision"].get<int>() != doc.pageRev(page))
    throw Error("stale", "The page changed since it was read. Read it again.");
}

std::vector<int> ints(const json& request, const char* key) {
  std::vector<int> out;
  if (request.contains(key) && request[key].is_array())
    for (const json& v : request[key])
      if (v.is_number_integer()) out.push_back(v.get<int>());
  return out;
}

// The runs and drawings a request names, by lines, blocks and drawings.
void collect(const PageModel& m, const json& request, std::set<int>& runs, std::set<int>& drawings) {
  std::vector<int> lines = ints(request, "lines");
  for (int block : ints(request, "blocks")) {
    if (block < 0 || block >= static_cast<int>(m.blocks.size())) throw Error("no-item", "There is no such block.");
    for (int li : m.blocks[block].lines) lines.push_back(li);
  }
  for (int li : lines) {
    if (li < 0 || li >= static_cast<int>(m.lines.size())) throw Error("no-item", "There is no such line.");
    for (int ri : m.lines[li].runs) runs.insert(ri);
  }
  for (int d : ints(request, "drawings")) {
    if (d < 0 || d >= static_cast<int>(m.drawings.size())) throw Error("no-item", "There is no such picture.");
    drawings.insert(d);
  }
  if (runs.empty() && drawings.empty()) throw Error("bad-request", "Name lines, blocks or drawings.");
}

}  // namespace

json editLine(Doc& doc, const json& request) {
  const int page = pageOf(doc, request);
  checkRevision(doc, page, request);
  auto model = modelOf(doc, page);
  const int index = request.value("line", -1);
  if (index < 0 || index >= static_cast<int>(model->lines.size())) throw Error("no-item", "There is no such line.");
  const Line& line = model->lines[index];
  if (!line.editable) throw Error("locked", std::string("This text cannot be edited: ") + (line.locked ? line.locked : ""));
  if (!request.contains("text") || !request["text"].is_string()) throw Error("bad-request", "text is needed.");
  const std::u32string want = tidy(request["text"].get<std::string>());
  if (want == line.text) return {{"changed", false}, {"revision", model->revision}, {"line", index}};
  if (want.empty()) {
    json remove = {{"doc", doc.id}, {"page", page}, {"lines", json::array({index})}};
    return removeItems(doc, remove);
  }
  return applyLineEdit(doc, model, index, want, request.value("fit", "auto"));
}

json replaceText(Doc& doc, const json& request) {
  const int page = pageOf(doc, request);
  checkRevision(doc, page, request);
  auto model = modelOf(doc, page);
  const std::u32string find = tidy(request.value("find", ""));
  const std::u32string put = tidy(request.value("replace", ""));
  if (find.empty()) throw Error("bad-request", "find is needed.");
  struct Hit {
    int line;
    size_t at;
  };
  std::vector<Hit> hits;
  for (size_t i = 0; i < model->lines.size(); i++) {
    const Line& line = model->lines[i];
    size_t from = 0;
    while (true) {
      const size_t at = line.text.find(find, from);
      if (at == std::u32string::npos) break;
      hits.push_back({static_cast<int>(i), at});
      from = at + find.size();
    }
  }
  if (hits.empty())
    throw Error("not-found", "That text is not on the page within one line. Text that runs over a line end is changed line by line.");
  const int occurrence = request.value("occurrence", 0);
  if (occurrence == 0 && hits.size() > 1)
    throw Error("ambiguous", "That text is on the page " + std::to_string(hits.size()) +
                                 " times. Say which with occurrence (1 is the first).");
  const size_t pick = occurrence > 0 ? static_cast<size_t>(occurrence - 1) : 0;
  if (pick >= hits.size()) throw Error("not-found", "There are only " + std::to_string(hits.size()) + " of that text on the page.");
  const Line& line = model->lines[hits[pick].line];
  if (!line.editable) throw Error("locked", std::string("This text cannot be edited: ") + (line.locked ? line.locked : ""));
  std::u32string want = line.text;
  want.replace(hits[pick].at, find.size(), put);
  if (want == line.text) return {{"changed", false}, {"revision", model->revision}, {"line", hits[pick].line}};
  json result = applyLineEdit(doc, model, hits[pick].line, want, request.value("fit", "auto"));
  result["found"] = hits.size();
  return result;
}

json removeItems(Doc& doc, const json& request) {
  const int page = pageOf(doc, request);
  checkRevision(doc, page, request);
  auto model = modelOf(doc, page);
  std::set<int> runs, drawings;
  collect(*model, request, runs, drawings);
  Mods mods;
  for (int ri : runs) mods.shows[model->runs[ri].op].remove = true;
  for (int d : drawings) mods.draws[model->drawings[d].op].remove = true;
  operation(doc, "Delete", [&] { rewritePage(doc, page, mods); });
  return {{"changed", true}, {"revision", doc.pageRev(page)}, {"removed", runs.size() + drawings.size()}};
}

json moveItems(Doc& doc, const json& request) {
  const int page = pageOf(doc, request);
  checkRevision(doc, page, request);
  auto model = modelOf(doc, page);
  std::set<int> runs, drawings;
  collect(*model, request, runs, drawings);
  const float dx = request.value("dx", 0.0f), dy = request.value("dy", 0.0f);
  if (dx == 0 && dy == 0) return {{"changed", false}, {"revision", model->revision}};
  // The move is given on the page as it is seen; the stream works in the
  // page's own space.
  const fz_point delta = fz_transform_vector(fz_make_point(dx, dy), fz_invert_matrix(model->pageCtm));
  Mods mods;
  for (int ri : runs) {
    const Run& run = model->runs[ri];
    if (run.font && run.font->vertical) throw Error("locked", "Vertical text cannot be moved yet.");
    ShowMod& mod = mods.shows[run.op];
    mod.move = true;
    mod.delta = delta;
  }
  for (int d : drawings) {
    DrawMod& mod = mods.draws[model->drawings[d].op];
    mod.move = true;
    mod.delta = delta;
  }
  operation(doc, "Move", [&] { rewritePage(doc, page, mods); });
  return {{"changed", true}, {"revision", doc.pageRev(page)}, {"moved", runs.size() + drawings.size()}};
}

json replaceImage(Doc& doc, const json& request) {
  const int page = pageOf(doc, request);
  checkRevision(doc, page, request);
  auto model = modelOf(doc, page);
  const int index = request.value("drawing", -1);
  if (index < 0 || index >= static_cast<int>(model->drawings.size())) throw Error("no-item", "There is no such picture.");
  const Drawing& drawing = model->drawings[index];
  if (drawing.kind != 'i') throw Error("locked", "Only a picture can be replaced, not a drawing made of lines.");
  const std::string path = request.value("path", "");
  if (path.empty()) throw Error("bad-request", "path is needed.");
  fz_context* c = ctx();
  Mods mods;
  operation(doc, "Replace picture", [&] {
    int w = 0, h = 0;
    std::string name;
    guard([&] {
      fz_image* image = nullptr;
      pdf_obj* ref = nullptr;
      pdf_page* pg = nullptr;
      fz_var(image);
      fz_var(ref);
      fz_var(pg);
      fz_try(c) {
        image = fz_new_image_from_file(c, path.c_str());
        w = image->w;
        h = image->h;
        ref = pdf_add_image(c, doc.pdf, image);
        pg = pdf_load_page(c, doc.pdf, page);
        ensureOwnResources(doc, pg);
        pdf_obj* resources = pdf_dict_get(c, pg->obj, PDF_NAME(Resources));
        pdf_obj* xobjects = pdf_dict_get(c, resources, PDF_NAME(XObject));
        if (!xobjects) xobjects = pdf_dict_put_dict(c, resources, PDF_NAME(XObject), 4);
        char buffer[32];
        for (int n = 1;; n++) {
          std::snprintf(buffer, sizeof buffer, "GaI%d", n);
          if (!pdf_dict_gets(c, xobjects, buffer)) break;
        }
        pdf_dict_puts(c, xobjects, buffer, ref);
        name = buffer;
      }
      fz_always(c) {
        fz_drop_image(c, image);
        pdf_drop_obj(c, ref);
        if (pg) fz_drop_page(c, &pg->super);
      }
      fz_catch(c) fz_rethrow(c);
    });
    DrawMod& mod = mods.draws[drawing.op];
    mod.newName = name;
    // Inside the old picture's frame, whole and centred.
    const fz_matrix toPage = fz_concat(drawing.ctm, model->pageCtm);
    const float boxW = len(fz_transform_vector(fz_make_point(1, 0), toPage));
    const float boxH = len(fz_transform_vector(fz_make_point(0, 1), toPage));
    if (w > 0 && h > 0 && boxW > 0 && boxH > 0) {
      const float box = boxW / boxH, pic = static_cast<float>(w) / static_cast<float>(h);
      float sx = 1, sy = 1;
      if (pic > box)
        sy = box / pic;
      else
        sx = pic / box;
      if (std::fabs(sx - 1) > 1e-3f || std::fabs(sy - 1) > 1e-3f) {
        mod.fit = true;
        mod.fitMatrix = fz_make_matrix(sx, 0, 0, sy, (1 - sx) / 2, (1 - sy) / 2);
      }
    }
    rewritePage(doc, page, mods);
  });
  return {{"changed", true}, {"revision", doc.pageRev(page)}};
}

}  // namespace palimpsest
