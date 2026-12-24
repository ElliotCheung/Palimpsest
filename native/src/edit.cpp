// Changing what a page says and where things sit, without setting the page
// again: only the show-text operators a change touches are rewritten.
#include "para.h"

#include <algorithm>
#include <cstdio>

namespace palimpsest {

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

int runAt(const PageModel& model, fz_point origin) {
  int best = -1;
  float bestDistance = 2.0f;
  for (size_t i = 0; i < model.runs.size(); i++) {
    const Run& run = model.runs[i];
    if (run.glyphs == 0 || run.line < 0) continue;
    const float distance = len(fz_make_point(run.origin.x - origin.x, run.origin.y - origin.y));
    if (distance < bestDistance) {
      bestDistance = distance;
      best = static_cast<int>(i);
    }
  }
  return best;
}

namespace {

int lineNear(const PageModel& model, fz_point origin) { return lineAt(model, origin); }

json applyLineEdit(Doc& doc, std::shared_ptr<PageModel> model, int lineIndex, const std::u32string& want,
                   const std::string& fit) {
  const PageModel& m = *model;
  const Line& line = m.lines[lineIndex];
  const std::u32string& now = line.text;
  const int page = m.page;

  const Edited edited = editedOf(now, want);
  const size_t a = edited.from, b = edited.to;
  std::u32string typed = edited.typed;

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
  Changes changes;
  Mods& mods = changes[page];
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

    int over = -1;  // the first letter that goes
    for (int i = first; i < last && over < 0; i++)
      if (line.atoms[i].kind == LineAtom::G && line.atoms[i].text != U" ") over = i;
    std::vector<Piece> fresh;
    for (char32_t ch : typed) {
      Piece piece;
      piece.run = host;
      piece.fresh = true;
      piece.text = std::u32string(1, ch);
      piece.em = hostRun.em;
      if (over >= 0) piece.overHome = lineIndex, piece.overNth = over;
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
      piece.home = lineIndex;
      piece.nth = i;
      piece.w = atom.w;
      piece.text = atom.text;
      piece.blank = atom.kind == LineAtom::G && atom.text == U" ";
      if (atom.run >= 0) piece.em = m.runs[atom.run].em;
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
    // What is drawn with its words goes with them, and so do its links.
    if (line.para >= 0) {
      const Reading reading{model, line.para};
      Anew anew(reading);
      for (int li : reading.get().lines) {
        if (li == lineIndex)
          anew.row(pieces, {page, line.origin}, line.dir, line.up);
        else
          anew.line(li);
      }
      Names names(doc);
      setRules(doc, anew, changes, names);
      carryLinks(doc, changes, &anew);
    }
    writeChanges(doc, changes);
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

}  // namespace

void checkRevision(Doc& doc, int page, const json& request) {
  if (request.contains("revision") && request["revision"].is_number_integer() &&
      request["revision"].get<int>() != doc.pageRev(page))
    throw Error("stale", "The page changed since it was read. Read it again.");
}

namespace {

std::vector<int> ints(const json& request, const char* key) {
  std::vector<int> out;
  if (request.contains(key) && request[key].is_array())
    for (const json& v : request[key])
      if (v.is_number_integer()) out.push_back(v.get<int>());
  return out;
}

// Lines that go or move whole: all their runs do.
std::vector<int> wholeLines(const PageModel& m, const std::set<int>& runs) {
  std::vector<int> out;
  for (size_t li = 0; li < m.lines.size(); li++) {
    const std::vector<int>& own = m.lines[li].runs;
    if (!own.empty() && std::all_of(own.begin(), own.end(), [&](int ri) { return runs.count(ri) > 0; })) out.push_back(static_cast<int>(li));
  }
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
  Changes changes;
  Mods& mods = changes[page];
  for (int ri : runs) mods.shows[model->runs[ri].op].remove = true;
  for (int d : drawings) mods.draws[model->drawings[d].op].remove = true;
  for (int li : wholeLines(*model, runs)) dropRules(*model, li, changes);
  operation(doc, "Delete", [&] {
    carryLinks(doc, changes);
    writeChanges(doc, changes);
  });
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
  Changes changes;
  Mods& mods = changes[page];
  for (int ri : runs) {
    const Run& run = model->runs[ri];
    if (run.font && run.font->vertical) throw Error("locked", "Vertical text cannot be moved yet.");
    ShowMod& mod = mods.shows[run.op];
    mod.move = true;
    mod.delta = delta;
    if (run.mark.column > 0 && std::fabs(dx) > 0.01f) {
      // Its column stays where it is; far to the side it is of another.
      mod.marked = true;
      mod.mark = run.mark;
      mod.mark.in += dx;
      if (std::fabs(dx) > 0.3f * run.mark.column) mod.mark.in = mod.mark.column = 0;
    }
  }
  for (int d : drawings) {
    DrawMod& mod = mods.draws[model->drawings[d].op];
    mod.move = true;
    mod.delta = delta;
  }
  // A rule drawn with a line that moves whole goes with it.
  const std::vector<int> whole = wholeLines(*model, runs);
  for (const PathInfo& path : model->paths)
    if (std::binary_search(whole.begin(), whole.end(), path.line)) mods.paths[path.op].delta = delta;
  operation(doc, "Move", [&] {
    carryLinks(doc, changes);
    writeChanges(doc, changes);
  });
  return {{"changed", true}, {"revision", doc.pageRev(page)}, {"moved", runs.size() + drawings.size()}};
}

namespace {

// Puts the picture in `path` into the file and gives `page` a name for it.
std::string addPicture(Doc& doc, int page, const std::string& path, int* w, int* h, float* xres, float* yres) {
  fz_context* c = ctx();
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
      *w = image->w;
      *h = image->h;
      int rx = 0, ry = 0;
      fz_image_resolution(image, &rx, &ry);
      if (xres) *xres = static_cast<float>(rx);
      if (yres) *yres = static_cast<float>(ry);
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
  doc.running.added = true;
  return name;
}


float number(const json& request, const char* key, float otherwise) {
  return request.contains(key) && request[key].is_number() ? request[key].get<float>() : otherwise;
}

}  // namespace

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
  Mods mods;
  operation(doc, "Replace picture", [&] {
    int w = 0, h = 0;
    const std::string name = addPicture(doc, page, path, &w, &h, nullptr, nullptr);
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

// A picture put on the page where there was none: {path, x?, y?, width?,
// height?}, the place being its top left corner as the page is seen. Left
// out, it is set in the middle of the page at its own size, no wider than
// half the page. `as: "signature"` only names the step.
json insertImage(Doc& doc, const json& request) {
  const int page = pageOf(doc, request);
  checkRevision(doc, page, request);
  auto model = modelOf(doc, page);
  const std::string path = request.value("path", "");
  if (path.empty()) throw Error("bad-request", "path is needed.");
  const bool signature = request.value("as", "") == "signature";
  const fz_rect bounds = model->bounds;
  fz_rect placed = fz_empty_rect;
  operation(doc, signature ? "Add signature" : "Insert picture", [&] {
    int w = 0, h = 0;
    float xres = 0, yres = 0;
    const std::string name = addPicture(doc, page, path, &w, &h, &xres, &yres);
    if (w <= 0 || h <= 0) throw Error("bad-request", "That picture has no size.");
    if (xres < 36) xres = 96;
    if (yres < 36) yres = 96;
    float width = number(request, "width", 0), height = number(request, "height", 0);
    const float ownW = static_cast<float>(w) * 72.0f / xres, ownH = static_cast<float>(h) * 72.0f / yres;
    if (width <= 0 && height <= 0) {
      width = std::min(ownW, 0.5f * (bounds.x1 - bounds.x0));
      height = width * ownH / ownW;
    } else if (width <= 0) {
      width = height * ownW / ownH;
    } else if (height <= 0) {
      height = width * ownH / ownW;
    }
    if (width < 1 || height < 1 || width > 20000 || height > 20000) throw Error("bad-request", "That size cannot be.");
    const float x = number(request, "x", (bounds.x0 + bounds.x1 - width) / 2);
    const float y = number(request, "y", (bounds.y0 + bounds.y1 - height) / 2);
    // The unit square, y up, onto its place on the page as it is seen, y down.
    const fz_matrix seen = fz_make_matrix(width, 0, 0, -height, x, y + height);
    const fz_matrix m = fz_concat(seen, fz_invert_matrix(model->pageCtm));
    Mods mods;
    mods.append = numbers({m.a, m.b, m.c, m.d, m.e, m.f}) + "cm /" + name + " Do";
    rewritePage(doc, page, mods);
    placed = fz_make_rect(x, y, x + width, y + height);
  });
  auto fresh = modelOf(doc, page);
  return {{"changed", true},
          {"revision", fresh->revision},
          {"drawing", static_cast<int>(fresh->drawings.size()) - 1},
          {"box", rectJson(placed)}};
}

// Moves and sizes a picture or figure into `box` (left, top, right, bottom,
// as the page is seen).
json placeDrawing(Doc& doc, const json& request) {
  const int page = pageOf(doc, request);
  checkRevision(doc, page, request);
  auto model = modelOf(doc, page);
  const int index = request.value("drawing", -1);
  if (index < 0 || index >= static_cast<int>(model->drawings.size())) throw Error("no-item", "There is no such picture.");
  if (!request.contains("box") || !request["box"].is_array() || request["box"].size() != 4)
    throw Error("bad-request", "box is needed: left, top, right, bottom.");
  const float l = request["box"][0].get<float>(), t = request["box"][1].get<float>();
  const float r = request["box"][2].get<float>(), b = request["box"][3].get<float>();
  if (r - l < 2 || b - t < 2) throw Error("bad-request", "That is too small to see.");
  const Drawing& drawing = model->drawings[index];
  const fz_rect old = fz_rect_from_quad(drawing.quad);
  if (old.x1 - old.x0 < 0.01f || old.y1 - old.y0 < 0.01f) throw Error("locked", "This drawing has no size to change.");
  fz_matrix seen = fz_translate(-old.x0, -old.y0);
  seen = fz_concat(seen, fz_scale((r - l) / (old.x1 - old.x0), (b - t) / (old.y1 - old.y0)));
  seen = fz_concat(seen, fz_translate(l, t));
  Changes changes;
  DrawMod& mod = changes[page].draws[drawing.op];
  mod.placed = true;
  mod.place = fz_concat(fz_concat(model->pageCtm, seen), fz_invert_matrix(model->pageCtm));
  operation(doc, "Resize", [&] {
    carryLinks(doc, changes);
    writeChanges(doc, changes);
  });
  return {{"changed", true}, {"revision", doc.pageRev(page)}};
}

// New text on the page, where there was none: {x, y, text, font?, bold?,
// italic?, size?, color?: [r, g, b], width?}. The place is the block's top
// left corner as the page is seen; a line break in the text starts a line,
// and with a width the words are set to it. Without a font it is set like
// the page's own text, in a font of this computer.
json insertText(Doc& doc, const json& request) {
  const int page = pageOf(doc, request);
  checkRevision(doc, page, request);
  auto model = modelOf(doc, page);
  const PageModel& m = *model;
  if (!request.contains("text") || !request["text"].is_string()) throw Error("bad-request", "text is needed.");
  std::u32string text = utf32(request["text"].get<std::string>());
  {
    std::u32string clean;
    for (char32_t ch : text) {
      if (ch == U'\r') continue;
      clean += (ch == U'\t' || ch == 0xA0) ? U' ' : ch;
    }
    while (!clean.empty() && (clean.back() == U'\n' || clean.back() == U' ')) clean.pop_back();
    text = clean;
  }
  if (text.find_first_not_of(U" \n") == std::u32string::npos) throw Error("bad-request", "There is nothing to put there.");
  if (!request.contains("x") || !request.contains("y")) throw Error("bad-request", "x and y are needed.");
  const float x = number(request, "x", 0), y = number(request, "y", 0);
  const float wrapAt = number(request, "width", 0);

  // Like the page's own text: its commonest font and size.
  std::map<std::string, float> byFont;
  std::map<long, float> bySize;
  for (const Line& line : m.lines) {
    if (!line.editable || line.runs.empty()) continue;
    const Run& first = m.runs[line.runs.front()];
    if (first.font) byFont[first.font->baseName] += static_cast<float>(line.text.size());
    bySize[std::lround(line.em * 2)] += static_cast<float>(line.text.size());
  }
  std::string like = "Times New Roman";
  float most = 0;
  for (const auto& entry : byFont)
    if (entry.second > most) like = entry.first, most = entry.second;
  float size = 11;
  most = 0;
  for (const auto& entry : bySize)
    if (entry.second > most) size = static_cast<float>(entry.first) / 2, most = entry.second;
  size = number(request, "size", size);
  if (size < 2 || size > 400) throw Error("bad-request", "size is from 2 to 400 points.");
  float rgb[3] = {0, 0, 0};
  if (request.contains("color") && request["color"].is_array() && request["color"].size() == 3)
    for (int i = 0; i < 3; i++) rgb[i] = std::min(1.0f, std::max(0.0f, request["color"][i].get<float>()));
  const std::string family = request.value("font", "");
  const bool bold = request.value("bold", false), italic = request.value("italic", false);

  json result = {{"changed", true}};
  std::vector<fz_point> origins;
  operation(doc, "Insert text", [&] {
    fz_context* c = ctx();
    pdf_page* pg = nullptr;
    guard([&] { pg = pdf_load_page(c, doc.pdf, page); });
    std::string content;
    try {
      std::u32string needed;
      for (char32_t ch : text)
        if (ch != U' ' && ch != U'\n' && needed.find(ch) == std::u32string::npos) needed += ch;
      // One font for all of it when one has every character; else each
      // character it lacks comes from a font that has it.
      std::string missing;
      Donor* main = nullptr;
      if (!family.empty()) {
        main = donorNamed(doc, pg, family, bold, italic, U"");
      } else {
        // Its Latin letters in a font like the page's; what that font lacks
        // (Chinese beside English, say) is found below, letter by letter.
        std::u32string plain;
        for (char32_t ch : needed)
          if (ch < 0x250) plain += ch;
        main = donorLike(doc, pg, like, plain.empty() ? needed : plain, &missing);
        if (!main) main = donorLike(doc, pg, like, U"", &missing);
      }
      if (!main) throw Error("no-glyph", "No font on this computer can set this text.");
      std::map<char32_t, Donor*> others;
      struct Glyph {
        Donor* font;
        int gid;
        float adv;  // points
        char32_t ch;
      };
      auto glyphOf = [&](char32_t ch) {
        Glyph g{main, 0, 0, ch};
        guard([&] { g.gid = fz_encode_character(c, main->font, static_cast<int>(ch)); });
        if (g.gid <= 0 && ch != U' ') {
          auto have = others.find(ch);
          if (have == others.end()) {
            std::string lacks;
            Donor* other = donorLike(doc, pg, like, std::u32string(1, ch), &lacks);
            if (!other) throw Error("no-glyph", "No font on this computer has " + utf8(std::u32string(1, ch)) + ".");
            have = others.emplace(ch, other).first;
          }
          g.font = have->second;
          guard([&] { g.gid = fz_encode_character(c, g.font->font, static_cast<int>(ch)); });
        }
        guard([&] { g.adv = fz_advance_glyph(c, g.font->font, g.gid, 0) * size; });
        if (ch == U' ' && g.adv <= 0) g.adv = 0.28f * size;
        return g;
      };
      // Lines: as the text breaks them, and to the width when one is given.
      std::vector<std::vector<Glyph>> lines(1);
      // Of each line: how it reads on in the next one, as marks say it; -1
      // where a paragraph ends.
      std::vector<int> ends(1, -1);
      float used = 0;
      size_t lastBreak = std::string::npos;  // a place in the line a word starts at
      for (char32_t ch : text) {
        if (ch == U'\n') {
          lines.emplace_back();
          ends.push_back(-1);
          used = 0;
          lastBreak = std::string::npos;
          continue;
        }
        Glyph g = glyphOf(ch);
        std::vector<Glyph>& line = lines.back();
        if (wrapAt > 0 && ch != U' ' && used + g.adv > wrapAt && !line.empty()) {
          // The word goes to a new line; an ideograph may start one anywhere.
          std::vector<Glyph> carried;
          if (!isCjk(ch) && lastBreak != std::string::npos && lastBreak > 0) {
            carried.assign(line.begin() + static_cast<long>(lastBreak), line.end());
            line.resize(lastBreak);
          }
          ends.back() = !line.empty() && line.back().ch == U' ' ? 0 : 2;
          while (!line.empty() && line.back().ch == U' ') line.pop_back();
          lines.push_back(std::move(carried));
          ends.push_back(-1);
          used = 0;
          for (const Glyph& k : lines.back()) used += k.adv;
          lastBreak = std::string::npos;
        }
        std::vector<Glyph>& now = lines.back();
        if (ch == U' ' && now.empty() && wrapAt > 0 && lines.size() > 1) continue;  // no space starts a wrapped line
        now.push_back(g);
        used += g.adv;
        if (ch == U' ' || isCjk(ch)) lastBreak = now.size();
      }
      float ascent = 0.8f;
      guard([&] { ascent = fz_font_ascender(c, main->font); });
      if (ascent < 0.5f || ascent > 1.3f) ascent = 0.8f;
      const float leading = 1.2f * size;
      const fz_matrix back = fz_invert_matrix(m.pageCtm);
      content = "BT\n0 Tc 0 Tw 100 Tz 0 Tr 0 Ts\n" + numbers({rgb[0], rgb[1], rgb[2]}) + "rg\n";
      float widest = 0;
      int block = newMark();
      for (size_t k = 0; k < lines.size(); k++) {
        if (k > 0 && ends[k - 1] < 0) block = newMark();
        if (lines[k].empty()) continue;
        const fz_point origin = fz_make_point(x, y + ascent * size + static_cast<float>(k) * leading);
        if (!fz_is_point_inside_rect(origin, m.bounds)) throw Error("no-room", "That is off the page.");
        origins.push_back(origin);
        // Text space upright on the page as it is seen, whatever way the page is turned.
        const fz_matrix tm = fz_concat(fz_make_matrix(1, 0, 0, -1, origin.x, origin.y), back);
        // Set to a width, each paragraph of it is a block of that width from
        // now on, whatever stands around it.
        if (wrapAt > 0) {
          content += "/Palimpsest <</P " + std::to_string(block) + " /C 0 /W " + numbers({wrapAt}) + "/I 0 /L " + numbers({leading}) + "/J false";
          if (ends[k] > 0) content += " /H " + std::to_string(ends[k]);
          content += ">> BDC\n";
        }
        content += numbers({tm.a, tm.b, tm.c, tm.d, tm.e, tm.f}) + "Tm\n";
        Donor* current = nullptr;
        std::string hex, shown;
        float width = 0;
        auto word = [&] {
          if (hex.empty()) return;
          shown += "<" + hex + ">";
          hex.clear();
        };
        auto flush = [&] {
          word();
          if (shown.empty()) return;
          content += "[" + shown + "] TJ\n";
          shown.clear();
        };
        for (const Glyph& g : lines[k]) {
          if (g.font != current) {
            flush();
            content += "/" + g.font->resName + " " + numbers({size}) + "Tf\n";
            current = g.font;
          }
          if (g.ch == U' ') {
            // A space is room between two words, not a glyph: many fonts draw
            // the space and the no-break space with one glyph, and a reader
            // of the file would be told the wrong one of the two.
            word();
            shown += numbers({-g.adv / size * 1000.0f});
            width += g.adv;
            continue;
          }
          char buffer[8];
          std::snprintf(buffer, sizeof buffer, "%04X", g.gid & 0xFFFF);
          hex += buffer;
          width += g.adv;
        }
        flush();
        if (wrapAt > 0) content += "EMC\n";
        widest = std::max(widest, width);
      }
      content += "ET";
      if (origins.empty()) throw Error("bad-request", "There is nothing to put there.");
      result["font"] = {{"name", main->label}, {"same", true}};
      result["box"] = rectJson(fz_make_rect(x, y, x + widest, y + static_cast<float>(lines.size()) * leading));
    } catch (...) {
      fz_drop_page(c, &pg->super);
      throw;
    }
    fz_drop_page(c, &pg->super);
    Mods mods;
    mods.append = content;
    rewritePage(doc, page, mods);
  });
  auto fresh = modelOf(doc, page);
  result["revision"] = fresh->revision;
  json found = json::array();
  for (const fz_point& origin : origins) {
    const int at = lineAt(*fresh, origin);
    if (at >= 0) found.push_back(at);
  }
  result["lines"] = found;
  if (!found.empty()) result["line"] = found.front();
  return result;
}

}  // namespace palimpsest
