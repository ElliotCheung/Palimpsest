// Reads a page's content stream into runs of text and drawings with their
// places on the page, and writes the stream back with some of them changed.
//
// MuPDF's interpreter parses the stream and calls the walker below, operator
// by operator. The walker follows the graphics and text state itself, so every
// show-text operator gets an ordinal, a position and its glyphs. To change a
// page, the same walk runs again with a buffer processor behind it: every
// operator is written back as it was, except the ones a Mods entry names.
#include "engine.h"

#include <algorithm>
#include <cstdio>
#include <cstring>

namespace palimpsest {

namespace {

struct TextState {
  float charSpace = 0, wordSpace = 0, scale = 1, leading = 0, size = 0, rise = 0;
  int render = 0;
  std::shared_ptr<FontInfo> font;
  std::string fontRes;
};

struct GState {
  fz_matrix ctm = fz_identity;
  TextState text;
};

struct Walk {
  Doc* doc = nullptr;
  PageModel* model = nullptr;
  const Mods* mods = nullptr;
  std::vector<GState> stack{GState{}};
  fz_matrix tm = fz_identity, tlm = fz_identity;
  bool explicitPos = true;
  int shows = 0, draws = 0, paints = 0;
  // The path being built: held back until it is painted, so that it can be
  // moved as a whole.
  struct Step {
    char kind;
    float v[6];
  };
  std::vector<Step> path;
  char clip = 0;  // 'W' or '*' when the path also clips
  std::exception_ptr thrown;
  // The picture one of the page's draws shows, asked for by its number.
  int grab = -1;
  fz_image* grabbed = nullptr;

  GState& gs() { return stack.back(); }
};

struct WalkProc {
  pdf_processor super;
  Walk* walk;
};

Walk* walkOf(pdf_processor* p) { return reinterpret_cast<WalkProc*>(p)->walk; }

// A C++ exception must not travel through MuPDF's frames: keep it, and leave
// MuPDF's way.
#define SAFELY(p, body)                                     \
  do {                                                      \
    bool failed_ = false;                                   \
    try {                                                   \
      body;                                                 \
    } catch (...) {                                         \
      walkOf(p)->thrown = std::current_exception();         \
      failed_ = true;                                       \
    }                                                       \
    if (failed_) fz_throw(c, FZ_ERROR_GENERIC, "palimpsest");   \
  } while (0)

#define PASS(p, op, ...)                                                        \
  do {                                                                          \
    if ((p)->chain && (p)->chain->op) (p)->chain->op(c, (p)->chain __VA_OPT__(, ) __VA_ARGS__); \
  } while (0)

float kernNumber(float textMove, float size, float scale) {
  const float unit = size * scale;
  if (std::fabs(unit) < 1e-6f) return 0;
  return -textMove * 1000.0f / unit;
}

// The glyphs and kerns of one show-text operand with the current text state.
void decodeString(const TextState& ts, const unsigned char* s, size_t n, Run& run) {
  FontInfo* font = ts.font.get();
  if (!font || !font->desc) return;
  pdf_font_desc* desc = font->desc;
  const unsigned char* end = s + n;
  while (s < end) {
    unsigned int cpt = 0;
    int used = pdf_decode_cmap(desc->encoding, const_cast<unsigned char*>(s),
                               const_cast<unsigned char*>(end), &cpt);
    if (used <= 0) used = 1;
    s += used;
    Atom atom;
    atom.kind = Atom::Glyph;
    atom.code = cpt;
    atom.nbytes = static_cast<uint8_t>(used);
    atom.cid = pdf_lookup_cmap(desc->encoding, cpt);
    if (atom.cid < 0) continue;  // MuPDF draws nothing for it either
    float w = font->width(cpt);
    atom.text = font->unicode(atom.cid);
    atom.space = (cpt == 32 && used == 1);
    if (font->vertical) {
      atom.adv = w * 0.001f * ts.size + ts.charSpace;
      if (atom.space) atom.adv += ts.wordSpace;
    } else {
      atom.adv = (w * 0.001f * ts.size + ts.charSpace) * ts.scale;
      if (atom.space) atom.adv += ts.wordSpace * ts.scale;
    }
    font->usedCodes.insert(cpt);
    run.width += atom.adv;
    run.glyphs++;
    run.atoms.push_back(std::move(atom));
  }
}

void decodeKern(const TextState& ts, float number, Run& run) {
  Atom atom;
  atom.kind = Atom::Kern;
  const bool vertical = ts.font && ts.font->vertical;
  atom.adv = -number * 0.001f * ts.size * (vertical ? 1.0f : ts.scale);
  run.width += atom.adv;
  run.atoms.push_back(std::move(atom));
}

// Some typesetters make a tight line with a large letter spacing and take it
// back with a kern after each letter; the letters where they take nothing back
// end a word. Read as written, such a line has no spaces and every letter is
// a fifth of an em wider than it is. So the spacing is moved into the kerns:
// the same positions, with the white where it really is.
void foldSpacing(const TextState& ts, Run& run) {
  if (!ts.font || ts.font->vertical || ts.size <= 0) return;
  const float tc = ts.charSpace * ts.scale;
  if (tc < 0.08f * ts.size * ts.scale) return;
  int glyphs = 0, undone = 0, exact = 0;
  for (size_t i = 0; i < run.atoms.size(); i++) {
    if (run.atoms[i].kind != Atom::Glyph) continue;
    glyphs++;
    if (i + 1 < run.atoms.size() && run.atoms[i + 1].kind == Atom::Kern) {
      if (run.atoms[i + 1].adv < -0.5f * tc) undone++;
      if (std::fabs(run.atoms[i + 1].adv + tc) < 0.15f * tc) exact++;
    }
  }
  // Else the letters are set apart on purpose. (A short piece of such a line
  // may have one kern only, and that one takes the spacing back to a hair.)
  if (glyphs < 2 || (undone * 2 < glyphs && exact == 0)) return;
  std::vector<Atom> atoms;
  atoms.reserve(run.atoms.size() + glyphs);
  for (size_t i = 0; i < run.atoms.size(); i++) {
    Atom atom = std::move(run.atoms[i]);
    if (atom.kind != Atom::Glyph) {
      atoms.push_back(std::move(atom));
      continue;
    }
    atom.adv -= tc;
    atoms.push_back(std::move(atom));
    if (i + 1 == run.atoms.size()) {
      // After the last letter it is no part of the text: the pen moves on by
      // it, and that is all.
      run.tail = tc;
      run.width -= tc;
      break;
    }
    Atom white;
    white.kind = Atom::Kern;
    white.adv = tc;
    if (run.atoms[i + 1].kind == Atom::Kern) white.adv += run.atoms[++i].adv;
    atoms.push_back(std::move(white));
  }
  run.atoms = std::move(atoms);
  run.folded = ts.charSpace;
  run.charSpace = 0;
}

void emitKern(fz_context* c, pdf_processor* p, Doc* doc, float number) {
  if (std::fabs(number) < 1e-4f || !p->chain || !p->chain->op_TJ) return;
  pdf_obj* array = pdf_new_array(c, doc->pdf, 1);
  fz_try(c) {
    pdf_array_push_real(c, array, number);
    p->chain->op_TJ(c, p->chain, array);
  }
  fz_always(c) pdf_drop_obj(c, array);
  fz_catch(c) fz_rethrow(c);
}

void emitSegments(fz_context* c, pdf_processor* p, Doc* doc, const Run& run,
                  const std::vector<Segment>& segments) {
  // What is in force: empty and 0 are the run's own font and size.
  std::string font;
  float size = 0;
  bool lifted = false;
  float rise = 0;
  for (const Segment& seg : segments) {
    if (seg.items.empty()) continue;
    if (seg.fontRes != font || seg.size != size) {
      const std::string& name = seg.fontRes.empty() ? run.fontRes : seg.fontRes;
      PASS(p, op_Tf, name.c_str(), run.font ? run.font->desc : nullptr, seg.size != 0 ? seg.size : run.size);
      font = seg.fontRes;
      size = seg.size;
    }
    if (seg.lifted != lifted || (seg.lifted && seg.rise != rise)) {
      PASS(p, op_Ts, seg.lifted ? seg.rise : run.rise);
      lifted = seg.lifted;
      rise = seg.rise;
    }
    pdf_obj* array = pdf_new_array(c, doc->pdf, static_cast<int>(seg.items.size()));
    fz_try(c) {
      for (const Segment::Item& item : seg.items) {
        if (item.kern)
          pdf_array_push_real(c, array, item.number);
        else
          pdf_array_push_string(c, array, item.bytes.data(), item.bytes.size());
      }
      PASS(p, op_TJ, array);
    }
    fz_always(c) pdf_drop_obj(c, array);
    fz_catch(c) fz_rethrow(c);
  }
  if (!font.empty() || size != 0)
    PASS(p, op_Tf, run.fontRes.c_str(), run.font ? run.font->desc : nullptr, run.size);
  if (lifted) PASS(p, op_Ts, run.rise);
}

// A translation of the page (PDF user space at its top level) as a matrix to
// put in front of the current one.
fz_matrix shiftedBy(fz_matrix ctm, fz_point delta) {
  fz_matrix moved = fz_concat(ctm, fz_translate(delta.x, delta.y));
  return fz_concat(moved, fz_invert_matrix(ctm));
}

void showText(fz_context* c, pdf_processor* p, char kind, pdf_obj* array, const char* str,
              size_t len, float aw, float ac) {
  Walk* w = walkOf(p);
  TextState& ts = w->gs().text;
  if (kind == '"') {
    ts.wordSpace = aw;
    ts.charSpace = ac;
  }
  if (kind == '\'' || kind == '"') {
    w->tlm = fz_pre_translate(w->tlm, 0, -ts.leading);
    w->tm = w->tlm;
    w->explicitPos = true;
  }

  Run run;
  run.op = w->shows++;
  run.kind = kind;
  run.font = ts.font;
  run.fontRes = ts.fontRes;
  run.size = ts.size;
  run.charSpace = ts.charSpace;
  run.wordSpace = ts.wordSpace;
  run.scale = ts.scale;
  run.rise = ts.rise;
  run.render = ts.render;
  run.tm = w->tm;
  run.tlm = w->tlm;
  run.ctm = w->gs().ctm;
  run.explicitPos = w->explicitPos;

  if (array) {
    const int n = pdf_array_len(c, array);
    for (int i = 0; i < n; i++) {
      pdf_obj* item = pdf_array_get(c, array, i);
      if (pdf_is_string(c, item)) {
        decodeString(ts, reinterpret_cast<const unsigned char*>(pdf_to_str_buf(c, item)),
                     pdf_to_str_len(c, item), run);
      } else {
        decodeKern(ts, pdf_to_real(c, item), run);
      }
    }
  } else {
    decodeString(ts, reinterpret_cast<const unsigned char*>(str), len, run);
  }

  foldSpacing(ts, run);

  const bool vertical = ts.font && ts.font->vertical;
  const fz_matrix after =
      vertical ? fz_pre_translate(w->tm, 0, run.width) : fz_pre_translate(w->tm, run.width + run.tail, 0);

  if (w->mods) {
    const auto found = w->mods->shows.find(run.op);
    const ShowMod* mod = found == w->mods->shows.end() ? nullptr : &found->second;
    if (!mod) {
      switch (kind) {
        case 'J': PASS(p, op_TJ, array); break;
        case 'j': PASS(p, op_Tj, const_cast<char*>(str), len); break;
        case '\'': PASS(p, op_squote, const_cast<char*>(str), len); break;
        default: PASS(p, op_dquote, aw, ac, const_cast<char*>(str), len); break;
      }
    } else {
      // The line move of ' and " is written out, so the text can be anything.
      if (kind == '"') {
        PASS(p, op_Tw, aw);
        PASS(p, op_Tc, ac);
      }
      if (kind == '\'' || kind == '"') PASS(p, op_Tstar);
      if (mod->move) {
        const fz_matrix m = fz_concat(run.tm, shiftedBy(run.ctm, mod->delta));
        PASS(p, op_Tm, m.a, m.b, m.c, m.d, m.e, m.f);
      }
      if (mod->before != 0) emitKern(c, p, w->doc, kernNumber(mod->before, run.size, run.scale));
      const bool unfold = run.folded != 0 && (mod->replace || !mod->tails.empty());
      if (unfold) PASS(p, op_Tc, 0.0f);
      if (mod->remove) {
        emitKern(c, p, w->doc, kernNumber(run.width + run.tail, run.size, run.scale));
      } else if (mod->replace) {
        emitSegments(c, p, w->doc, run, mod->segments);
        if (run.tail != 0) emitKern(c, p, w->doc, kernNumber(run.tail, run.size, run.scale));
      } else if (array) {
        PASS(p, op_TJ, array);
      } else {
        PASS(p, op_Tj, const_cast<char*>(str), len);
      }
      for (const ShowMod::Tail& tail : mod->tails) {
        PASS(p, op_Tm, tail.tm.a, tail.tm.b, tail.tm.c, tail.tm.d, tail.tm.e, tail.tm.f);
        emitSegments(c, p, w->doc, run, tail.segments);
      }
      if (unfold) PASS(p, op_Tc, run.folded);
      if (mod->move || !mod->tails.empty()) {
        // Back to where the pen would have been, for what follows.
        const fz_matrix& l = run.tlm;
        PASS(p, op_Tm, l.a, l.b, l.c, l.d, l.e, l.f);
        const fz_point pen = fz_transform_point(fz_make_point(after.e, after.f),
                                                fz_invert_matrix(l));
        emitKern(c, p, w->doc, kernNumber(pen.x, run.size, run.scale));
      }
    }
  }

  w->tm = after;
  w->explicitPos = false;
  if (w->model) w->model->runs.push_back(std::move(run));
}

fz_quad unitQuad(fz_matrix m) {
  fz_quad q;
  q.ul = fz_transform_point(fz_make_point(0, 1), m);
  q.ur = fz_transform_point(fz_make_point(1, 1), m);
  q.ll = fz_transform_point(fz_make_point(0, 0), m);
  q.lr = fz_transform_point(fz_make_point(1, 0), m);
  return q;
}

// Returns true when the operator itself should be written.
void drawThing(fz_context* c, pdf_processor* p, char kind, const char* name, fz_image* image,
               pdf_obj* form, const char* colorspace) {
  Walk* w = walkOf(p);
  const int index = w->draws++;
  const fz_matrix ctm = w->gs().ctm;
  if (index == w->grab && !w->grabbed && kind != 'f') {
    // A picture drawn by name comes without its pixels: they are read here.
    if (image) {
      w->grabbed = fz_keep_image(c, image);
    } else if (name) {
      pdf_obj* x = pdf_lookup_resource(c, p->rstack, PDF_NAME(XObject), name);
      if (x) w->grabbed = pdf_load_image(c, w->doc->pdf, x);
    }
  }

  if (w->model) {
    Drawing d;
    d.op = index;
    d.kind = kind;
    d.name = name ? name : "";
    d.ctm = ctm;
    fz_matrix toPage = fz_concat(ctm, w->model->pageCtm);
    if (kind == 'f') {
      fz_rect box = pdf_dict_get_rect(c, form, PDF_NAME(BBox));
      fz_matrix fm = pdf_dict_get_matrix(c, form, PDF_NAME(Matrix));
      d.quad = fz_transform_quad(fz_quad_from_rect(box), fz_concat(fm, toPage));
      d.width = static_cast<int>(box.x1 - box.x0);
      d.height = static_cast<int>(box.y1 - box.y0);
    } else {
      d.quad = unitQuad(toPage);
      if (image) {
        d.width = image->w;
        d.height = image->h;
      } else if (name) {
        pdf_obj* x = pdf_lookup_resource(c, p->rstack, PDF_NAME(XObject), name);
        d.width = pdf_dict_get_int(c, x, PDF_NAME(Width));
        d.height = pdf_dict_get_int(c, x, PDF_NAME(Height));
      }
    }
    w->model->drawings.push_back(std::move(d));
  }

  if (!w->mods) return;
  const auto found = w->mods->draws.find(index);
  const DrawMod* mod = found == w->mods->draws.end() ? nullptr : &found->second;
  if (mod && mod->remove) return;
  const bool wrap = mod && (mod->move || mod->fit || mod->placed);
  if (wrap) {
    PASS(p, op_q);
    if (mod->placed) {
      const fz_matrix m = fz_concat(fz_concat(ctm, mod->place), fz_invert_matrix(ctm));
      PASS(p, op_cm, m.a, m.b, m.c, m.d, m.e, m.f);
    }
    if (mod->move) {
      const fz_matrix m = shiftedBy(ctm, mod->delta);
      PASS(p, op_cm, m.a, m.b, m.c, m.d, m.e, m.f);
    }
    if (mod->fit) {
      const fz_matrix& m = mod->fitMatrix;
      PASS(p, op_cm, m.a, m.b, m.c, m.d, m.e, m.f);
    }
  }
  const char* drawn = (mod && !mod->newName.empty()) ? mod->newName.c_str() : name;
  switch (kind) {
    case 'i': PASS(p, op_Do_image, drawn, image); break;
    case 'f': PASS(p, op_Do_form, drawn, form); break;
    default: PASS(p, op_BI, image, colorspace); break;
  }
  if (wrap) PASS(p, op_Q);
}

// ---- the operators the walker follows ------------------------------------

void w_q(fz_context* c, pdf_processor* p) {
  SAFELY(p, walkOf(p)->stack.push_back(walkOf(p)->gs()));
  PASS(p, op_q);
}
void w_Q(fz_context* c, pdf_processor* p) {
  Walk* w = walkOf(p);
  if (w->stack.size() > 1) w->stack.pop_back();
  PASS(p, op_Q);
}
void w_cm(fz_context* c, pdf_processor* p, float a, float b, float cc, float d, float e, float f) {
  Walk* w = walkOf(p);
  w->gs().ctm = fz_concat(fz_make_matrix(a, b, cc, d, e, f), w->gs().ctm);
  PASS(p, op_cm, a, b, cc, d, e, f);
}
void w_BT(fz_context* c, pdf_processor* p) {
  Walk* w = walkOf(p);
  w->tm = w->tlm = fz_identity;
  w->explicitPos = true;
  PASS(p, op_BT);
}
void w_Tc(fz_context* c, pdf_processor* p, float v) {
  walkOf(p)->gs().text.charSpace = v;
  PASS(p, op_Tc, v);
}
void w_Tw(fz_context* c, pdf_processor* p, float v) {
  walkOf(p)->gs().text.wordSpace = v;
  PASS(p, op_Tw, v);
}
void w_Tz(fz_context* c, pdf_processor* p, float v) {
  walkOf(p)->gs().text.scale = v / 100.0f;
  PASS(p, op_Tz, v);
}
void w_TL(fz_context* c, pdf_processor* p, float v) {
  walkOf(p)->gs().text.leading = v;
  PASS(p, op_TL, v);
}
void w_Tf(fz_context* c, pdf_processor* p, const char* name, pdf_font_desc* font, float size) {
  Walk* w = walkOf(p);
  pdf_obj* obj = (name && *name) ? pdf_lookup_resource(c, p->rstack, PDF_NAME(Font), name) : nullptr;
  SAFELY(p, {
    TextState& ts = w->gs().text;
    ts.font = font ? fontInfo(*w->doc, font, obj) : nullptr;
    ts.fontRes = name ? name : "";
    ts.size = size;
  });
  PASS(p, op_Tf, name, font, size);
}
void w_Tr(fz_context* c, pdf_processor* p, int v) {
  walkOf(p)->gs().text.render = v;
  PASS(p, op_Tr, v);
}
void w_Ts(fz_context* c, pdf_processor* p, float v) {
  walkOf(p)->gs().text.rise = v;
  PASS(p, op_Ts, v);
}
void w_Td(fz_context* c, pdf_processor* p, float x, float y) {
  Walk* w = walkOf(p);
  w->tlm = fz_pre_translate(w->tlm, x, y);
  w->tm = w->tlm;
  w->explicitPos = true;
  PASS(p, op_Td, x, y);
}
void w_TD(fz_context* c, pdf_processor* p, float x, float y) {
  Walk* w = walkOf(p);
  w->gs().text.leading = -y;
  w->tlm = fz_pre_translate(w->tlm, x, y);
  w->tm = w->tlm;
  w->explicitPos = true;
  PASS(p, op_TD, x, y);
}
void w_Tm(fz_context* c, pdf_processor* p, float a, float b, float cc, float d, float e, float f) {
  Walk* w = walkOf(p);
  w->tm = w->tlm = fz_make_matrix(a, b, cc, d, e, f);
  w->explicitPos = true;
  PASS(p, op_Tm, a, b, cc, d, e, f);
}
void w_Tstar(fz_context* c, pdf_processor* p) {
  Walk* w = walkOf(p);
  w->tlm = fz_pre_translate(w->tlm, 0, -w->gs().text.leading);
  w->tm = w->tlm;
  w->explicitPos = true;
  PASS(p, op_Tstar);
}
void w_TJ(fz_context* c, pdf_processor* p, pdf_obj* array) {
  SAFELY(p, showText(c, p, 'J', array, nullptr, 0, 0, 0));
}
void w_Tj(fz_context* c, pdf_processor* p, char* s, size_t n) {
  SAFELY(p, showText(c, p, 'j', nullptr, s, n, 0, 0));
}
void w_squote(fz_context* c, pdf_processor* p, char* s, size_t n) {
  SAFELY(p, showText(c, p, '\'', nullptr, s, n, 0, 0));
}
void w_dquote(fz_context* c, pdf_processor* p, float aw, float ac, char* s, size_t n) {
  SAFELY(p, showText(c, p, '"', nullptr, s, n, aw, ac));
}
void w_Do_image(fz_context* c, pdf_processor* p, const char* name, fz_image* image) {
  SAFELY(p, drawThing(c, p, 'i', name, image, nullptr, nullptr));
}
void w_Do_form(fz_context* c, pdf_processor* p, const char* name, pdf_obj* form) {
  SAFELY(p, drawThing(c, p, 'f', name, nullptr, form, nullptr));
}
void w_BI(fz_context* c, pdf_processor* p, fz_image* image, const char* colorspace) {
  SAFELY(p, drawThing(c, p, 'b', nullptr, image, nullptr, colorspace));
}
// ---- shapes ---------------------------------------------------------------

void pathStep(pdf_processor* p, char kind, float a = 0, float b = 0, float cc = 0, float d = 0, float e = 0,
              float f = 0) {
  walkOf(p)->path.push_back(Walk::Step{kind, {a, b, cc, d, e, f}});
}
void w_m(fz_context* c, pdf_processor* p, float x, float y) { SAFELY(p, pathStep(p, 'm', x, y)); }
void w_l(fz_context* c, pdf_processor* p, float x, float y) { SAFELY(p, pathStep(p, 'l', x, y)); }
void w_c(fz_context* c, pdf_processor* p, float a, float b, float cc, float d, float e, float f) {
  SAFELY(p, pathStep(p, 'c', a, b, cc, d, e, f));
}
void w_v(fz_context* c, pdf_processor* p, float a, float b, float cc, float d) {
  SAFELY(p, pathStep(p, 'v', a, b, cc, d));
}
void w_y(fz_context* c, pdf_processor* p, float a, float b, float cc, float d) {
  SAFELY(p, pathStep(p, 'y', a, b, cc, d));
}
void w_h(fz_context* c, pdf_processor* p) { SAFELY(p, pathStep(p, 'h')); }
void w_re(fz_context* c, pdf_processor* p, float x, float y, float w, float h) {
  SAFELY(p, pathStep(p, 'r', x, y, w, h));
}
void w_W(fz_context* c, pdf_processor* p) {
  (void)c;
  walkOf(p)->clip = 'W';
}
void w_Wstar(fz_context* c, pdf_processor* p) {
  (void)c;
  walkOf(p)->clip = '*';
}

// Writes the held path and the operator that ends it. `paint` is S s f F * B
// b n, with '1' '2' '3' for f* B* b*.
void endPath(fz_context* c, pdf_processor* p, char paint) {
  Walk* w = walkOf(p);
  const bool painted = paint != 'n';
  const int index = painted ? w->paints++ : -1;
  if (painted && w->model && !w->path.empty()) {
    const fz_matrix toPage = fz_concat(w->gs().ctm, w->model->pageCtm);
    fz_rect box = fz_empty_rect;
    auto add = [&](float x, float y) {
      box = fz_include_point_in_rect(box, fz_transform_point(fz_make_point(x, y), toPage));
    };
    for (const Walk::Step& s : w->path) {
      switch (s.kind) {
        case 'm':
        case 'l': add(s.v[0], s.v[1]); break;
        case 'c': add(s.v[0], s.v[1]); add(s.v[2], s.v[3]); add(s.v[4], s.v[5]); break;
        case 'v':
        case 'y': add(s.v[0], s.v[1]); add(s.v[2], s.v[3]); break;
        case 'r':
          add(s.v[0], s.v[1]);
          add(s.v[0] + s.v[2], s.v[1] + s.v[3]);
          break;
        default: break;
      }
    }
    PathInfo info;
    info.op = index;
    info.box = box;
    w->model->paths.push_back(info);
  }
  const fz_point* delta = nullptr;
  if (painted && w->mods && !w->clip) {
    const auto found = w->mods->paths.find(index);
    if (found != w->mods->paths.end()) delta = &found->second;
  }
  if (delta) {
    PASS(p, op_q);
    const fz_matrix m = shiftedBy(w->gs().ctm, *delta);
    PASS(p, op_cm, m.a, m.b, m.c, m.d, m.e, m.f);
  }
  for (const Walk::Step& s : w->path) {
    switch (s.kind) {
      case 'm': PASS(p, op_m, s.v[0], s.v[1]); break;
      case 'l': PASS(p, op_l, s.v[0], s.v[1]); break;
      case 'c': PASS(p, op_c, s.v[0], s.v[1], s.v[2], s.v[3], s.v[4], s.v[5]); break;
      case 'v': PASS(p, op_v, s.v[0], s.v[1], s.v[2], s.v[3]); break;
      case 'y': PASS(p, op_y, s.v[0], s.v[1], s.v[2], s.v[3]); break;
      case 'h': PASS(p, op_h); break;
      default: PASS(p, op_re, s.v[0], s.v[1], s.v[2], s.v[3]); break;
    }
  }
  if (w->clip == 'W') PASS(p, op_W);
  if (w->clip == '*') PASS(p, op_Wstar);
  switch (paint) {
    case 'S': PASS(p, op_S); break;
    case 's': PASS(p, op_s); break;
    case 'f': PASS(p, op_f); break;
    case 'F': PASS(p, op_F); break;
    case '1': PASS(p, op_fstar); break;
    case 'B': PASS(p, op_B); break;
    case '2': PASS(p, op_Bstar); break;
    case 'b': PASS(p, op_b); break;
    case '3': PASS(p, op_bstar); break;
    default: PASS(p, op_n); break;
  }
  if (delta) PASS(p, op_Q);
  w->path.clear();
  w->clip = 0;
}
void w_S(fz_context* c, pdf_processor* p) { SAFELY(p, endPath(c, p, 'S')); }
void w_s(fz_context* c, pdf_processor* p) { SAFELY(p, endPath(c, p, 's')); }
void w_f(fz_context* c, pdf_processor* p) { SAFELY(p, endPath(c, p, 'f')); }
void w_F(fz_context* c, pdf_processor* p) { SAFELY(p, endPath(c, p, 'F')); }
void w_fstar(fz_context* c, pdf_processor* p) { SAFELY(p, endPath(c, p, '1')); }
void w_B(fz_context* c, pdf_processor* p) { SAFELY(p, endPath(c, p, 'B')); }
void w_Bstar(fz_context* c, pdf_processor* p) { SAFELY(p, endPath(c, p, '2')); }
void w_b(fz_context* c, pdf_processor* p) { SAFELY(p, endPath(c, p, 'b')); }
void w_bstar(fz_context* c, pdf_processor* p) { SAFELY(p, endPath(c, p, '3')); }
void w_n(fz_context* c, pdf_processor* p) { SAFELY(p, endPath(c, p, 'n')); }

void w_drop(fz_context*, pdf_processor*) {}

pdf_processor* newWalker(fz_context* c, Walk* walk, pdf_processor* chain) {
  WalkProc* proc = static_cast<WalkProc*>(pdf_new_processor(c, sizeof(WalkProc)));
  proc->walk = walk;
  pdf_processor* p = &proc->super;
  p->chain = chain;
  p->drop_processor = w_drop;  // the chain is dropped by whoever made it
  p->op_q = w_q;
  p->op_Q = w_Q;
  p->op_cm = w_cm;
  p->op_BT = w_BT;
  p->op_Tc = w_Tc;
  p->op_Tw = w_Tw;
  p->op_Tz = w_Tz;
  p->op_TL = w_TL;
  p->op_Tf = w_Tf;
  p->op_Tr = w_Tr;
  p->op_Ts = w_Ts;
  p->op_Td = w_Td;
  p->op_TD = w_TD;
  p->op_Tm = w_Tm;
  p->op_Tstar = w_Tstar;
  p->op_TJ = w_TJ;
  p->op_Tj = w_Tj;
  p->op_squote = w_squote;
  p->op_dquote = w_dquote;
  p->op_Do_image = w_Do_image;
  p->op_Do_form = w_Do_form;
  p->op_BI = w_BI;
  p->op_m = w_m;
  p->op_l = w_l;
  p->op_c = w_c;
  p->op_v = w_v;
  p->op_y = w_y;
  p->op_h = w_h;
  p->op_re = w_re;
  p->op_W = w_W;
  p->op_Wstar = w_Wstar;
  p->op_S = w_S;
  p->op_s = w_s;
  p->op_f = w_f;
  p->op_F = w_F;
  p->op_fstar = w_fstar;
  p->op_B = w_B;
  p->op_Bstar = w_Bstar;
  p->op_b = w_b;
  p->op_bstar = w_bstar;
  p->op_n = w_n;
  return p;
}

// ---- from runs to lines and blocks ---------------------------------------

void placeRun(Run& run, const fz_matrix& pageCtm) {
  const fz_matrix m = fz_concat(fz_concat(run.tm, run.ctm), pageCtm);
  const bool vertical = run.font && run.font->vertical;
  run.origin = fz_transform_point(fz_make_point(0, run.rise), m);
  fz_point along = fz_transform_vector(vertical ? fz_make_point(0, 1) : fz_make_point(1, 0), m);
  fz_point across = fz_transform_vector(vertical ? fz_make_point(-1, 0) : fz_make_point(0, 1), m);
  run.sx = len(along);
  const float sy = len(across);
  if (run.sx < 1e-6f || sy < 1e-6f) {
    run.sx = 0;
    run.em = 0;
    return;
  }
  run.dir = fz_make_point(along.x / run.sx, along.y / run.sx);
  run.up = fz_make_point(across.x / sy, across.y / sy);
  run.em = std::fabs(run.size) * sy;
  float ascent = 0.8f, descent = -0.2f;
  if (run.font && run.font->desc) {
    const float a = run.font->desc->ascent, d = run.font->desc->descent;
    if (a > 100 && a < 2000) ascent = a / 1000.0f;
    if (d < -50 && d > -1500) descent = d / 1000.0f;
  }
  const fz_point end = fz_make_point(run.origin.x + run.dir.x * run.width * run.sx,
                                     run.origin.y + run.dir.y * run.width * run.sx);
  const fz_point top = fz_make_point(run.up.x * ascent * run.em, run.up.y * ascent * run.em);
  const fz_point bottom = fz_make_point(run.up.x * descent * run.em, run.up.y * descent * run.em);
  run.quad.ul = fz_make_point(run.origin.x + top.x, run.origin.y + top.y);
  run.quad.ur = fz_make_point(end.x + top.x, end.y + top.y);
  run.quad.ll = fz_make_point(run.origin.x + bottom.x, run.origin.y + bottom.y);
  run.quad.lr = fz_make_point(end.x + bottom.x, end.y + bottom.y);

  if (!run.font || !run.font->desc)
    run.locked = "no font";
  else if (run.font->type3)
    run.locked = "a drawn (Type 3) font";
  else if (run.font->vertical)
    run.locked = "vertical writing";
  else if (run.render == 3 || run.render == 7)
    run.locked = "hidden text, as a scan's text layer has";
  else if (std::fabs(run.size * run.scale) < 1e-4f)
    run.locked = "no size";
}

bool isSpace(const std::u32string& text) {
  return text.size() == 1 && (text[0] == U' ' || text[0] == 0xA0);
}

// Kerns this wide (in ems) read as a space between words.
const float kGapEm = 0.12f;

// Whether the white from `from` to `to`, along a baseline that starts at
// `origin`, is the white between two columns, of a page or of a table: the
// nearest line above or below that comes near it ends or starts at it too,
// leaving a strip of it clear. (The white after a heading's number has no
// such neighbour; a wide space in a loosely set line has text over and under
// it; a title over two columns runs through, but the column's own next line
// does not.)
bool gutter(const PageModel& model, fz_point origin, fz_point dir, fz_point up, float em, float from, float to) {
  struct Span {
    float start, end;
  };
  std::map<long, std::vector<Span>> rows;  // by height over the baseline, in quarter points
  for (const Run& run : model.runs) {
    if (run.glyphs == 0 || run.sx == 0 || run.em == 0 || dot(run.dir, dir) < 0.9995f) continue;
    const fz_point d = fz_make_point(run.origin.x - origin.x, run.origin.y - origin.y);
    const float off = dot(d, up);
    if (std::fabs(off) < 0.3f * em || std::fabs(off) > 6.0f * em) continue;
    if (run.em < 0.7f * em) continue;  // an index or an exponent says nothing of columns
    const float start = dot(d, dir);
    rows[std::lround(off * 4)].push_back({start, start + run.width * run.sx});
  }
  // 0: it does not come near, 1: it ends or starts at a clear strip, 2: it stands in the white.
  auto verdict = [&](std::vector<Span>& spans) {
    std::sort(spans.begin(), spans.end(), [](const Span& a, const Span& b) { return a.start < b.start; });
    float clearFrom = from, bestFrom = from, bestTo = from;
    for (const Span& span : spans) {
      if (span.end <= from || span.start >= to) continue;
      if (span.start - clearFrom > bestTo - bestFrom) bestFrom = clearFrom, bestTo = span.start;
      clearFrom = std::max(clearFrom, span.end);
    }
    if (to - clearFrom > bestTo - bestFrom) bestFrom = clearFrom, bestTo = to;
    if (bestTo - bestFrom < std::min(0.45f * em, 0.8f * (to - from))) return 2;
    for (const Span& span : spans)
      if (std::fabs(span.end - bestFrom) < 0.35f * em || std::fabs(span.start - bestTo) < 0.35f * em) return 1;
    return 0;
  };
  int edges = 0, through = 0;
  // The nearest row that has something to say, on each side.
  for (auto it = rows.lower_bound(0); it != rows.end(); ++it) {
    const int v = verdict(it->second);
    if (v == 0) continue;
    (v == 1 ? edges : through)++;
    break;
  }
  for (auto it = std::make_reverse_iterator(rows.lower_bound(0)); it != rows.rend(); ++it) {
    const int v = verdict(it->second);
    if (v == 0) continue;
    (v == 1 ? edges : through)++;
    break;
  }
  return edges >= 1 && edges >= through;
}

// Whether the white from `from` to `to` along line `li` (from its start) has
// text over or under it in a line close by. The wide spaces of a loosely set
// line of prose have; the white between two columns, of a page or of a
// table, has not.
bool covered(const PageModel& model, size_t li, float from, float to) {
  const Line& line = model.lines[li];
  const float mid = (from + to) / 2;
  int over = 0;
  for (size_t oi = 0; oi < model.lines.size(); oi++) {
    if (oi == li) continue;
    const Line& other = model.lines[oi];
    if (other.runs.empty() || dot(other.dir, line.dir) < 0.9995f) continue;
    const fz_point d = fz_make_point(other.origin.x - line.origin.x, other.origin.y - line.origin.y);
    const float off = std::fabs(dot(d, line.up));
    if (off < 0.3f * line.em || off > 2.7f * std::max(line.em, other.em)) continue;
    if (other.em < 0.8f * line.em || other.em > 1.25f * line.em) continue;
    bool inked = false;
    for (int ri : other.runs) {
      const Run& run = model.runs[ri];
      const float start = dot(fz_make_point(run.origin.x - line.origin.x, run.origin.y - line.origin.y), line.dir);
      // Ink, not the run's own white: a glyph of it has to stand there.
      float pen = start;
      for (const Atom& atom : run.atoms) {
        const float w = atom.adv * run.sx;
        // Somewhere in its middle half.
        const float reach = std::max(0.15f * line.em, 0.25f * (to - from));
        if (atom.kind == Atom::Glyph && !atom.space && pen - reach <= mid && pen + w + reach >= mid) inked = true;
        pen += w;
      }
    }
    // Two lines of it: one alone may be a caption over a table's first row.
    if (inked && ++over >= 2) return true;
  }
  return false;
}

// Raised and lowered text (an index, an exponent, a footnote's number, a
// tall sign of a formula) is written on a baseline of its own, so the pass
// above made a line of it. It belongs to the line it stands in: put its runs
// there, in reading order, so that it is read, moved and set with its word.
void attachScripts(PageModel& model) {
  struct Span {
    float from, to;
  };
  auto spanOf = [&](const Line& host, const Run& run) {
    const fz_point d = fz_make_point(run.origin.x - host.origin.x, run.origin.y - host.origin.y);
    const float start = dot(d, host.dir);
    return Span{start, start + run.width * run.sx};
  };
  auto widthOf = [&](const Line& line) {
    float w = 0;
    for (int ri : line.runs) w += std::fabs(model.runs[ri].width * model.runs[ri].sx);
    return w;
  };
  auto lockedOf = [&](const Line& line) { return model.runs[line.runs.front()].locked != nullptr; };
  std::vector<int> into(model.lines.size(), -1);
  for (int pass = 0; pass < 4; pass++) {
    bool any = false;
    for (size_t si = 0; si < model.lines.size(); si++) {
      if (into[si] >= 0) continue;
      const Line& small = model.lines[si];
      if (small.runs.empty()) continue;
      int glyphs = 0;
      bool unread = true;  // only signs the font gives no reading for
      for (int ri : small.runs) {
        glyphs += model.runs[ri].glyphs;
        for (const Atom& atom : model.runs[ri].atoms)
          if (atom.kind == Atom::Glyph && !atom.text.empty()) unread = false;
      }
      const float smallWidth = widthOf(small);
      int best = -1, bestHost = -1;
      float bestOff = 1e9f;
      // A line that now ends just before this one, on its baseline, goes on in it.
      for (size_t hi = 0; hi < model.lines.size(); hi++) {
        if (hi == si || into[hi] >= 0) continue;
        const Line& host = model.lines[hi];
        if (host.runs.empty() || dot(host.dir, small.dir) < 0.9995f) continue;
        if (lockedOf(host) != lockedOf(small)) continue;
        const float em = std::max(host.em, small.em);
        const fz_point d = fz_make_point(small.origin.x - host.origin.x, small.origin.y - host.origin.y);
        const float gap = dot(d, host.dir) - host.x1;
        if (std::fabs(dot(d, host.up)) >= 0.12f * em + 0.05f || gap <= -0.35f * em) continue;
        // Wider white than between two words: a loosely set line, when the
        // lines around it have text there.
        if (gap > 0.5f * em && gutter(model, host.origin, host.dir, host.up, em, host.x1, host.x1 + gap)) continue;
        if (gap < 1.1f * em || (gap < 4.0f * em && covered(model, hi, host.x1, host.x1 + gap))) {
          best = static_cast<int>(hi);
          break;
        }
      }
      for (size_t hi = 0; hi < model.lines.size() && best < 0 && glyphs <= 40; hi++) {
        if (hi == si || into[hi] >= 0) continue;
        const Line& host = model.lines[hi];
        if (host.runs.empty() || dot(host.dir, small.dir) < 0.9995f) continue;
        if (small.em > 1.05f * host.em) continue;
        const bool smaller = small.em < 0.9f * host.em;
        if (!smaller && smallWidth >= 0.6f * widthOf(host)) continue;
        if (lockedOf(host) != lockedOf(small)) continue;
        const fz_point d = fz_make_point(small.origin.x - host.origin.x, small.origin.y - host.origin.y);
        const float off = std::fabs(dot(d, host.up));
        // A tall sign (a root, a bracket) hangs from a baseline far above the text's.
        const float reach = unread ? 1.15f : smaller ? 0.75f : 0.6f;
        if (off > reach * host.em || off >= bestOff) continue;
        // It has to stand in a gap of the host's text, next to a letter of it.
        const float s0 = dot(d, host.dir), s1 = s0 + small.x1;
        bool overlaps = false, touches = false;
        const float em = host.em;
        for (int ri : host.runs) {
          const Run& run = model.runs[ri];
          const Span span = spanOf(host, run);
          const float both = std::min(s1, span.to) - std::max(s0, span.from);
          // Another raised or lowered run may share its place (an index under an exponent).
          const float runOff = std::fabs(dot(fz_make_point(run.origin.x - host.origin.x, run.origin.y - host.origin.y), host.up));
          if (both > 0.2f * em && runOff < 0.05f * em) overlaps = true;
          const float after = s0 - span.to, before = span.from - s1;
          if ((after > -0.35f * em && after < 0.6f * em) || (before > -0.35f * em && before < 0.6f * em)) touches = true;
        }
        if (overlaps || !touches) continue;
        bestHost = static_cast<int>(hi);
        bestOff = off;
      }
      if (best < 0) best = bestHost;
      if (best < 0) continue;
      Line& host = model.lines[best];
      float first = 0;
      for (int ri : small.runs) {
        host.runs.push_back(ri);
        const Run& run = model.runs[ri];
        const Span span = spanOf(host, run);
        host.x1 = std::max(host.x1, span.to);
        first = std::min(first, span.from);
      }
      if (first < 0) {
        // It starts the line: the line's own start moves there, along its baseline.
        host.origin = fz_make_point(host.origin.x + host.dir.x * first, host.origin.y + host.dir.y * first);
        host.x1 -= first;
      }
      model.lines[si].runs.clear();
      into[si] = best;
      any = true;
    }
    if (!any) break;
  }
  bool merged = false;
  for (int v : into) merged = merged || v >= 0;
  if (!merged) return;
  std::vector<Line> kept;
  kept.reserve(model.lines.size());
  for (Line& line : model.lines) {
    if (line.runs.empty()) continue;
    // Reading order: along the line; of two at one place, the lower first.
    std::stable_sort(line.runs.begin(), line.runs.end(), [&](int a, int b) {
      const Run& ra = model.runs[a];
      const Run& rb = model.runs[b];
      const float sa = dot(fz_make_point(ra.origin.x - line.origin.x, ra.origin.y - line.origin.y), line.dir);
      const float sb = dot(fz_make_point(rb.origin.x - line.origin.x, rb.origin.y - line.origin.y), line.dir);
      if (std::fabs(sa - sb) > 0.01f) return sa < sb;
      const float ua = dot(fz_make_point(ra.origin.x - line.origin.x, ra.origin.y - line.origin.y), line.up);
      const float ub = dot(fz_make_point(rb.origin.x - line.origin.x, rb.origin.y - line.origin.y), line.up);
      return ua < ub;
    });
    kept.push_back(std::move(line));
  }
  model.lines.swap(kept);
  for (size_t i = 0; i < model.lines.size(); i++)
    for (int ri : model.lines[i].runs) model.runs[ri].line = static_cast<int>(i);
}

void buildLines(PageModel& model) {
  struct Key {
    int index;
    float angle, across, along;
  };
  std::vector<Key> keys;
  for (size_t i = 0; i < model.runs.size(); i++) {
    Run& run = model.runs[i];
    if (run.glyphs == 0 || run.sx == 0 || run.em == 0) continue;
    Key k;
    k.index = static_cast<int>(i);
    k.angle = std::atan2(run.dir.y, run.dir.x);
    // Distance of the baseline from the page origin, and place along it.
    k.across = run.origin.x * run.up.x + run.origin.y * run.up.y;
    k.along = dot(run.origin, run.dir);
    keys.push_back(k);
  }
  // Runs on one baseline differ by rounding only: number the baselines first,
  // so the order within one is by place along it.
  std::stable_sort(keys.begin(), keys.end(), [](const Key& a, const Key& b) {
    const long ka = std::lround(a.angle * 100), kb = std::lround(b.angle * 100);
    if (ka != kb) return ka < kb;
    return a.across > b.across;
  });
  std::vector<int> baseline(keys.size(), 0);
  for (size_t i = 1; i < keys.size(); i++) {
    const bool same = std::lround(keys[i].angle * 100) == std::lround(keys[i - 1].angle * 100) &&
                      keys[i - 1].across - keys[i].across < 0.4f;
    baseline[i] = baseline[i - 1] + (same ? 0 : 1);
  }
  std::vector<size_t> order(keys.size());
  for (size_t i = 0; i < order.size(); i++) order[i] = i;
  std::stable_sort(order.begin(), order.end(), [&](size_t a, size_t b) {
    if (baseline[a] != baseline[b]) return baseline[a] < baseline[b];
    return keys[a].along < keys[b].along;
  });
  {
    std::vector<Key> sorted;
    sorted.reserve(keys.size());
    for (size_t i : order) sorted.push_back(keys[i]);
    keys.swap(sorted);
  }

  for (const Key& k : keys) {
    Run& run = model.runs[k.index];
    Line* line = model.lines.empty() ? nullptr : &model.lines.back();
    bool joins = false;
    if (line) {
      const Run& last = model.runs[line->runs.back()];
      const float em = std::max(last.em, run.em);
      const bool sameWay = dot(line->dir, run.dir) > 0.9995f;
      const fz_point d = fz_make_point(run.origin.x - line->origin.x, run.origin.y - line->origin.y);
      const float off = std::fabs(dot(d, line->up));
      const float start = dot(d, line->dir);
      const float gap = start - line->x1;
      joins = sameWay && off < 0.12f * em + 0.05f && gap > -0.35f * em && gap < 1.1f * em &&
              (last.locked == nullptr) == (run.locked == nullptr);
      // The white between two columns can be as narrow as a wide space.
      if (joins && gap > 0.5f * em && gutter(model, line->origin, line->dir, line->up, em, line->x1, start))
        joins = false;
    }
    if (!joins) {
      model.lines.emplace_back();
      line = &model.lines.back();
      line->origin = run.origin;
      line->dir = run.dir;
      line->up = run.up;
      line->x0 = 0;
      line->x1 = 0;
    }
    const fz_point d = fz_make_point(run.origin.x - line->origin.x, run.origin.y - line->origin.y);
    const float start = dot(d, line->dir);
    line->x1 = std::max(line->x1, start + run.width * run.sx);
    line->em = std::max(line->em, run.em);
    line->runs.push_back(k.index);
    run.line = static_cast<int>(model.lines.size()) - 1;
    if (run.locked) {
      line->editable = false;
      line->locked = run.locked;
    }
  }

  attachScripts(model);

  // A line is as large as most of it: a few words set larger (or a larger
  // sign in it) leave it a line of its paragraph.
  for (Line& line : model.lines) {
    std::map<long, float> share;
    float all = 0;
    for (int ri : line.runs) {
      const Run& run = model.runs[ri];
      const float w = std::fabs(run.width * run.sx);
      share[std::lround(run.em * 20)] += w;
      all += w;
    }
    float most = 0, em = line.em;
    for (const auto& entry : share)
      if (entry.second > most) most = entry.second, em = static_cast<float>(entry.first) / 20;
    if (all > 0 && most > 0.6f * all && em > 0 && em < line.em) {
      // The exact size of one of the runs that make that share.
      for (int ri : line.runs)
        if (std::lround(model.runs[ri].em * 20) == std::lround(em * 20)) {
          em = model.runs[ri].em;
          break;
        }
      line.em = em;
    }
  }

  for (Line& line : model.lines) {
    float ascent = 0, descent = 0;
    float pen = 0;
    bool first = true;
    for (int ri : line.runs) {
      const Run& run = model.runs[ri];
      const fz_point d = fz_make_point(run.origin.x - line.origin.x, run.origin.y - line.origin.y);
      const float start = dot(d, line.dir);
      if (!first) {
        LineAtom gap;
        gap.run = ri;
        gap.w = start - pen;
        bool wide = gap.w > kGapEm * line.em;
        const bool spaced = !line.atoms.empty() && line.atoms.back().kind == LineAtom::G &&
                            isSpace(line.atoms.back().text);
        // An exponent or an index stands off its letter a little; that is no space.
        const float lift = std::fabs(dot(d, line.up));
        if (run.em < 0.85f * line.em && lift > 0.08f * line.em && gap.w < 0.4f * line.em) wide = false;
        gap.kind = (wide && !spaced) ? LineAtom::XGap : LineAtom::K;
        if (gap.kind == LineAtom::XGap) gap.text = U" ";
        line.atoms.push_back(std::move(gap));
      }
      first = false;
      for (size_t ai = 0; ai < run.atoms.size(); ai++) {
        const Atom& atom = run.atoms[ai];
        LineAtom la;
        la.run = ri;
        la.atom = static_cast<int>(ai);
        la.w = atom.adv * run.sx;
        if (atom.kind == Atom::Glyph) {
          la.kind = LineAtom::G;
          la.text = atom.text.empty() ? std::u32string(1, 0xFFFD) : atom.text;
          if (la.text.size() == 1 && la.text[0] == 0xA0) la.text = U" ";
        } else if (la.w > kGapEm * run.em) {
          la.kind = LineAtom::Gap;
          la.text = U" ";
        } else {
          la.kind = LineAtom::K;
        }
        line.atoms.push_back(std::move(la));
      }
      pen = start + run.width * run.sx;
      // Tallest and deepest of the runs, from the line's own baseline: a
      // raised or lowered run counts from where it stands.
      const float a = dot(fz_make_point(run.quad.ul.x - line.origin.x, run.quad.ul.y - line.origin.y), line.up);
      const float b = dot(fz_make_point(run.quad.ll.x - line.origin.x, run.quad.ll.y - line.origin.y), line.up);
      ascent = std::max(ascent, a);
      descent = std::min(descent, b);
    }
    // A kern that reads as a space right after a space glyph is only spacing.
    for (size_t i = 1; i < line.atoms.size(); i++) {
      LineAtom& a = line.atoms[i];
      if (a.kind == LineAtom::Gap && line.atoms[i - 1].kind == LineAtom::G &&
          isSpace(line.atoms[i - 1].text)) {
        a.kind = LineAtom::K;
        a.text.clear();
      }
    }
    // An exponent or an index stands off its letter a little; that is no space.
    for (size_t i = 0; i + 1 < line.atoms.size(); i++) {
      LineAtom& a = line.atoms[i];
      const LineAtom& next = line.atoms[i + 1];
      if ((a.kind != LineAtom::Gap && a.kind != LineAtom::XGap) || next.kind != LineAtom::G || next.run < 0) continue;
      const Run& run = model.runs[next.run];
      const float lift = std::fabs(dot(fz_make_point(run.origin.x - line.origin.x, run.origin.y - line.origin.y), line.up));
      if (run.em < 0.85f * line.em && lift > 0.08f * line.em && a.w < 0.4f * line.em) {
        a.kind = LineAtom::K;
        a.text.clear();
      }
    }
    for (size_t i = 0; i < line.atoms.size(); i++) {
      for (size_t k = 0; k < line.atoms[i].text.size(); k++) line.charAtom.push_back(static_cast<int>(i));
      line.text += line.atoms[i].text;
    }
    const fz_point a = line.origin;
    const fz_point b = fz_make_point(a.x + line.dir.x * line.x1, a.y + line.dir.y * line.x1);
    line.quad.ul = fz_make_point(a.x + line.up.x * ascent, a.y + line.up.y * ascent);
    line.quad.ur = fz_make_point(b.x + line.up.x * ascent, b.y + line.up.y * ascent);
    line.quad.ll = fz_make_point(a.x + line.up.x * descent, a.y + line.up.y * descent);
    line.quad.lr = fz_make_point(b.x + line.up.x * descent, b.y + line.up.y * descent);
  }
}

void buildBlocks(PageModel& model) {
  // Lines are already ordered by baseline (down the page for upright text),
  // then along it. A block is a run of lines of one direction that follow each
  // other closely and overlap sideways.
  for (size_t i = 0; i < model.lines.size(); i++) {
    Line& line = model.lines[i];
    const fz_rect box = fz_rect_from_quad(line.quad);
    int joined = -1;
    for (int b = static_cast<int>(model.blocks.size()) - 1; b >= 0 && joined < 0; b--) {
      Block& block = model.blocks[b];
      const Line& last = model.lines[block.lines.back()];
      if (dot(last.dir, line.dir) < 0.9995f) continue;
      const fz_point d = fz_make_point(line.origin.x - last.origin.x, line.origin.y - last.origin.y);
      const float down = -dot(d, last.up);  // baseline to baseline
      const float em = std::max(last.em, line.em);
      const float ratio = last.em > 0 ? line.em / last.em : 1;
      if (down < 0.3f * em) continue;
      if (down > 1.75f * em) {
        // Lines set far apart (double spacing) are still one block when the
        // lines before keep the same distance; a first pair is taken on trust,
        // and the paragraphs ask for a second pair before they believe it.
        if (down > 3.0f * em) continue;
        if (block.lines.size() >= 2) {
          const Line& before = model.lines[block.lines[block.lines.size() - 2]];
          const float pitch = -dot(fz_make_point(last.origin.x - before.origin.x, last.origin.y - before.origin.y), before.up);
          if (std::fabs(pitch - down) > 0.08f * down) continue;
        } else if (down > 2.6f * em) {
          continue;
        }
      }
      if (ratio < 0.8f || ratio > 1.25f) continue;
      const float a0 = dot(fz_make_point(line.origin.x - last.origin.x, line.origin.y - last.origin.y), last.dir);
      const float a1 = a0 + line.x1;
      const float overlap = std::min(a1, last.x1) - std::max(a0, 0.0f);
      if (overlap < 0.3f * std::min(line.x1, last.x1)) continue;
      joined = b;
    }
    if (joined < 0) {
      model.blocks.emplace_back();
      joined = static_cast<int>(model.blocks.size()) - 1;
      model.blocks[joined].box = box;
    } else {
      model.blocks[joined].box = fz_union_rect(model.blocks[joined].box, box);
    }
    model.blocks[joined].lines.push_back(static_cast<int>(i));
    line.block = joined;
  }
  // Where three or more lines of the page end is a right margin. A line that
  // reaches one, and is not the last of its block, was set to the full
  // measure: keep that edge when its text changes.
  std::map<std::pair<long, long>, int> ends;
  auto endOf = [&](const Line& line) {
    const fz_point end = fz_make_point(line.origin.x + line.dir.x * line.x1, line.origin.y + line.dir.y * line.x1);
    return std::make_pair(std::lround(std::atan2(line.dir.y, line.dir.x) * 100), std::lround(dot(end, line.dir) * 2));
  };
  for (const Line& line : model.lines) ends[endOf(line)]++;
  auto margin = [&](const Line& line) {
    const auto key = endOf(line);
    int n = 0;
    for (long d = -1; d <= 1; d++) {
      auto found = ends.find({key.first, key.second + d});
      if (found != ends.end()) n += found->second;
    }
    return n >= 3;
  };
  for (Block& block : model.blocks) {
    for (size_t k = 0; k + 1 < block.lines.size(); k++) {
      Line& line = model.lines[block.lines[k]];
      line.flushRight = margin(line);
    }
  }
}

// Which lines read on from one to the next.
void buildParas(PageModel& model) {
  auto startOf = [](const Line& line) { return dot(line.origin, line.dir); };
  auto firstWord = [](const Line& line) {
    float w = 0;
    bool started = false;
    for (const LineAtom& atom : line.atoms) {
      if (isGlue(atom)) {
        if (started) break;
        continue;
      }
      if (atom.kind == LineAtom::G && !atom.text.empty() && isCjk(atom.text[0])) return started ? w : atom.w;
      started = true;
      w += atom.w;
    }
    return w;
  };
  // Words of the page, to tell a hyphen that belongs to its word from one a
  // line break put there.
  std::set<std::u32string> words;
  auto lower = [](char32_t ch) { return (ch >= U'A' && ch <= U'Z') ? ch + 32 : ch; };
  auto letter = [](char32_t ch) {
    return (ch >= U'a' && ch <= U'z') || (ch >= U'A' && ch <= U'Z') || (ch >= 0xC0 && ch < 0x2000 && ch != 0xD7 && ch != 0xF7);
  };
  for (const Line& line : model.lines) {
    std::u32string word;
    for (size_t i = 0; i <= line.text.size(); i++) {
      const char32_t ch = i < line.text.size() ? line.text[i] : U' ';
      const bool inner = ch == U'-' && !word.empty() && i + 1 < line.text.size() && letter(line.text[i + 1]);
      if (letter(ch) || inner) {
        word += lower(ch);
      } else {
        if (word.size() > 2) words.insert(word);
        word.clear();
      }
    }
  }
  auto hyphen = [](char32_t ch) { return ch == U'-' || ch == 0xAD || ch == 0x2010; };

  // The right edge of the page's text, for a line that stands alone.
  std::map<long, float> pageRight;
  for (const Line& line : model.lines) {
    const long way = std::lround(std::atan2(line.dir.y, line.dir.x) * 100);
    const float end = startOf(line) + line.x1;
    auto found = pageRight.find(way);
    if (found == pageRight.end() || end > found->second) pageRight[way] = end;
  }
  // How the lines of a paragraph read as one text.
  auto readThrough = [&](Para& para) {
    para.text.clear();
    para.at.clear();
    para.len.clear();
    para.join.clear();
  for (size_t i = 0; i < para.lines.size(); i++) {
    const Line& line = model.lines[para.lines[i]];
    uint8_t join = 0;
    size_t shown = line.text.size();
    if (i + 1 < para.lines.size()) {
      const Line& next = model.lines[para.lines[i + 1]];
      const char32_t last = line.text.back(), first = next.text.front();
      join = 1;
      if (last == U' ' || first == U' ' || (isCjk(last) && isCjk(first))) {
        join = 3;
      } else if (hyphen(last) && line.text.size() > 2 && letter(line.text[line.text.size() - 2]) &&
                 !(first >= U'a' && first <= U'z') && letter(first)) {
        // "no-" / "U-turn": the hyphen is the word's own.
        join = 3;
      } else if (hyphen(last) && line.text.size() > 2 && letter(line.text[line.text.size() - 2]) &&
                 first >= U'a' && first <= U'z' && line.atoms.back().kind == LineAtom::G &&
                 line.atoms.back().text.size() == 1) {
        // "for-" / "mation": one word, unless the page writes it with the
        // hyphen somewhere else.
        std::u32string tail, headWord;
        for (size_t c = line.text.size() - 1; c-- > 0 && (letter(line.text[c]) || line.text[c] == U'-');)
          tail.insert(tail.begin(), lower(line.text[c]));
        for (size_t c = 0; c < next.text.size() && (letter(next.text[c]) || next.text[c] == U'-'); c++)
          headWord += lower(next.text[c]);
        // A word that has a hyphen already is made of several, and so is
        // its last one: "signal-to-" / "noise".
        join = (words.count(tail + U"-" + headWord) || tail.find(U'-') != std::u32string::npos) ? 3 : 2;
        if (join == 2) shown--;
      }
    }
    para.at.push_back(static_cast<int>(para.text.size()));
    para.len.push_back(static_cast<int>(shown));
    para.join.push_back(join);
    para.text += line.text.substr(0, shown);
    if (join == 1) para.text += U' ';
  }
  };
  struct Made {
    Para para;
    float edge = 0, left = 0;  // of the lines around it, of its size
    bool blockJustified = false;
    bool gone = false;
    bool lone = false;  // no line of its size next to it
  };
  auto pitchOf = [](const Line& a, const Line& b) {
    return -dot(fz_make_point(b.origin.x - a.origin.x, b.origin.y - a.origin.y), a.up);
  };
  std::vector<Made> made;
  for (const Block& block : model.blocks) {
    // The edges are those of the lines of one size that follow each other: a
    // running head over a column, a size smaller and as wide as the page, is
    // in the column's block and says nothing of how wide the column is.
    std::vector<float> rights(block.lines.size(), 0), lefts(block.lines.size(), 0);
    std::vector<char> lone(block.lines.size(), 0);
    // A list set with its first lines out and the rest in (references, a
    // glossary): most lines start at the inner place, several at the outer.
    std::vector<char> hanging(block.lines.size(), 0);
    for (size_t from = 0; from < block.lines.size();) {
      size_t to = from + 1;
      while (to < block.lines.size() &&
             std::fabs(model.lines[block.lines[to]].em - model.lines[block.lines[to - 1]].em) <=
                 0.03f * model.lines[block.lines[to - 1]].em)
        to++;
      float r = -1e9f, l = 1e9f;
      for (size_t i = from; i < to; i++) {
        const Line& line = model.lines[block.lines[i]];
        r = std::max(r, startOf(line) + line.x1);
        l = std::min(l, startOf(line));
      }
      int outer = 0, inner = 0;
      float innerAt = 0;
      {
        const float em = model.lines[block.lines[from]].em;
        std::map<long, int> starts;
        for (size_t i = from; i < to; i++) starts[std::lround((startOf(model.lines[block.lines[i]]) - l) / (0.25f * em))]++;
        for (const auto& entry : starts) {
          if (entry.first <= 1) outer += entry.second;
          else if (entry.second > inner) inner = entry.second, innerAt = l + static_cast<float>(entry.first) * 0.25f * em;
        }
        // The lines one step either way of the inner place are of it too.
        inner = 0;
        for (size_t i = from; i < to; i++)
          if (std::fabs(startOf(model.lines[block.lines[i]]) - innerAt) < 0.4f * em) inner++;
      }
      const bool hang = outer >= 2 && inner > outer && innerAt > l + 0.5f * model.lines[block.lines[from]].em;
      for (size_t i = from; i < to; i++)
        rights[i] = r, lefts[i] = l, lone[i] = to - from == 1, hanging[i] = hang;
      from = to;
    }
    float right = 0, left = 0;
    bool blockJustified = false;
    for (int li : block.lines) blockJustified = blockJustified || model.lines[li].flushRight;
    auto wrappable = [&](const Line& line) {
      if (!line.editable || line.text.empty()) return false;
      // An empty line some programs write as a single space.
      if (line.text.find_first_not_of(U' ') == std::u32string::npos) return false;
      // Signs with no reading (a root, a tall bracket) move with their words;
      // a line of little else is a formula, and stands as it is.
      size_t unread = 0;
      for (char32_t ch : line.text) unread += ch == char32_t(0xFFFD) ? 1 : 0;
      if (unread * 4 > line.text.size()) return false;
      // White wider than a space, with none of the lines around it having
      // text there: the columns of a table.
      float at = 0;
      for (const LineAtom& atom : line.atoms) {
        if (isGlue(atom) && atom.w > 1.0f * line.em &&
            !covered(model, static_cast<size_t>(&line - model.lines.data()), at, at + atom.w))
          return false;
        at += atom.w;
      }
      return true;
    };
    auto glues = [](const Line& line) {
      int n = 0;
      for (const LineAtom& atom : line.atoms)
        if (isGlue(atom)) n++;
      return n;
    };
    // "1." "(a)" "•" and the like, before the text of an item of a list.
    auto labelled = [](const Line& line) {
      const std::u32string& t = line.text;
      size_t i = 0;
      if (t.empty()) return false;
      if (t[0] == 0x2022 || t[0] == 0x2013 || t[0] == 0x2014 || t[0] == U'-' || t[0] == U'*' || t[0] == 0x25E6 ||
          t[0] == 0x25AA || t[0] == 0xB7)
        return t.size() > 1 && t[1] == U' ';
      if (t[0] == U'(' || t[0] == U'[') i = 1;
      size_t n = 0;
      while (i + n < t.size() && n < 4 &&
             ((t[i + n] >= U'0' && t[i + n] <= U'9') || (t[i + n] >= U'a' && t[i + n] <= U'z') ||
              (t[i + n] >= U'A' && t[i + n] <= U'Z')))
        n++;
      if (n == 0 || i + n + 1 >= t.size()) return false;
      const char32_t close = t[i + n];
      return (close == U'.' || close == U')' || close == U']') && t[i + n + 1] == U' ';
    };
    auto wordy = [&](const Line& line) {
      int words = 0, run = 0;
      for (char32_t ch : line.text) {
        if (isCjk(ch)) return true;
        const bool l = (ch >= U'a' && ch <= U'z') || (ch >= U'A' && ch <= U'Z') || (ch >= 0xC0 && ch <= 0x52F && ch != 0xD7 && ch != 0xF7);
        if (l) {
          if (++run == 3) words++;
        } else {
          run = 0;
        }
      }
      return words >= 2;
    };
    auto numbered = [](const Line& line) {
      const std::u32string& t = line.text;
      size_t n = 0;
      while (n < t.size() && n < 4 && t[n] >= U'0' && t[n] <= U'9') n++;
      return n > 0 && n + 1 < t.size() && t[n] == U':' && t[n + 1] == U' ';
    };
    size_t k = 0;
    while (k < block.lines.size()) {
      Para para;
      right = rights[k];
      left = lefts[k];
      para.right = right;
      if (lone[k]) {
        const Line& only = model.lines[block.lines[k]];
        para.right = std::max(right, pageRight[std::lround(std::atan2(only.dir.y, only.dir.x) * 100)]);
      }
      para.lines.push_back(block.lines[k]);
      size_t j = k;
      while (j + 1 < block.lines.size()) {
        const Line& a = model.lines[block.lines[j]];
        const Line& b = model.lines[block.lines[j + 1]];
        if (!wrappable(a) || !wrappable(b)) break;
        const fz_point d = fz_make_point(b.origin.x - a.origin.x, b.origin.y - a.origin.y);
        const float pitch = -dot(d, a.up);
        if (pitch < 0.3f * a.em) break;  // side by side
        // Far apart, they are one paragraph only if the lines around keep
        // the same distance: a heading over its text does not.
        const float first = para.lines.size() >= 2
                                ? pitchOf(model.lines[para.lines[0]], model.lines[para.lines[1]])
                                : pitch;
        if ((pitch > 1.75f * a.em || first > 1.75f * a.em) && std::fabs(pitch - first) > 0.1f * first) break;
        if (pitch > 1.75f * a.em && para.lines.size() < 2) {
          bool kept = false;
          if (j + 2 < block.lines.size())
            kept = std::fabs(pitchOf(b, model.lines[block.lines[j + 2]]) - pitch) < 0.08f * pitch;
          if (!kept && j > 0) kept = std::fabs(pitchOf(model.lines[block.lines[j - 1]], a) - pitch) < 0.08f * pitch;
          if (!kept) break;
        }
        const bool cjkJoin = isCjk(a.text.back()) && isCjk(b.text.front());
        const float space = cjkJoin ? 0 : 0.25f * a.em;
        if (std::fabs(a.em - b.em) > 0.03f * a.em) break;
        // In such a list a line set out starts the next item.
        if (hanging[j] && startOf(b) < startOf(a) - 0.5f * a.em) break;
        // The numbered lines of a listing: "7: ..." under "6: ...".
        if (numbered(a) && numbered(b)) break;
        // A line set to the margin carries on. So does a ragged one that is
        // plainly prose and could not have taken the next word.
        // A first line may be set out with a number or a mark before it,
        // the lines after it starting further in.
        // Two lines set to the middle are no such pair.
        const bool centred = std::fabs(startOf(b) - startOf(a)) > 0.5f * a.em &&
                             std::fabs((startOf(a) + 0.5f * a.x1) - (startOf(b) + 0.5f * b.x1)) < 0.3f * a.em;
        const bool hangs = j == k && glues(a) >= 4 && startOf(b) <= startOf(a) + 4.0f * a.em && !centred;
        const bool prose = (glues(a) >= 4 || cjkJoin) && a.x1 >= 0.5f * (right - left) &&
                           (startOf(b) <= startOf(a) + 0.5f * a.em || hangs);
        // A line set to the margin has words, starts where the next does (or
        // is a first line of several words, set out or in), and fills its
        // block: the cells of a column of figures, set to their right edge,
        // do not.
        const bool aligned = startOf(b) <= startOf(a) + 0.5f * a.em ||
                             (j == k && glues(a) >= 3 && startOf(b) <= startOf(a) + 4.0f * a.em);
        const bool flush = a.flushRight && (glues(a) >= 1 || isCjk(a.text.back())) && aligned &&
                           a.x1 >= 0.5f * (right - left);
        const bool full = flush ||
                          (prose && startOf(a) + a.x1 + space + firstWord(b) > right + 0.02f * a.em);
        if (!full) break;
        // Prose has words. The pieces of a formula, set one over the other
        // and by chance as wide as each other, have letters and signs.
        if (!wordy(a)) break;
        // A first line set in from the lines around it starts a paragraph,
        // unless the line before begins with an item's number or mark and
        // this one hangs under its text.
        if (j + 2 < block.lines.size() && !(hangs && labelled(a)) && !hanging[j]) {
          const Line& c = model.lines[block.lines[j + 2]];
          if (startOf(b) > startOf(a) + 0.5f * b.em && startOf(b) > startOf(c) + 0.5f * b.em) break;
        }
        para.lines.push_back(block.lines[j + 1]);
        j++;
      }
      const Line& head = model.lines[para.lines.front()];
      para.wraps = wrappable(head);
      para.justified = false;
      for (size_t i = 0; i + 1 < para.lines.size(); i++)
        para.justified = para.justified || model.lines[para.lines[i]].flushRight;
      if (para.lines.size() == 1) para.justified = blockJustified && block.lines.size() > 1;
      if (para.lines.size() > 1) {
        const Line& second = model.lines[para.lines[1]];
        para.left = startOf(second);
        const fz_point d = fz_make_point(second.origin.x - head.origin.x, second.origin.y - head.origin.y);
        para.leading = -dot(d, head.up);
      } else {
        para.left = std::min(left, startOf(head));
        para.leading = 1.2f * head.em;
        if (block.lines.size() > 1) {
          const size_t other = k > 0 ? k - 1 : k + 1;
          const Line& o = model.lines[block.lines[other]];
          const fz_point d = fz_make_point(o.origin.x - head.origin.x, o.origin.y - head.origin.y);
          const float pitch = std::fabs(dot(d, head.up));
          if (pitch > 0.6f * head.em && pitch < 3.0f * head.em) para.leading = pitch;
        }
      }
      Made one;
      one.edge = right;
      one.left = left;
      one.blockJustified = blockJustified;
      one.lone = lone[k] != 0;
      one.para = std::move(para);
      made.push_back(std::move(one));
      k = j + 1;
    }
  }

  // A paragraph cut by the foot of its column goes on at the head of the
  // next one: its last line is full, nothing of the running text stands
  // under it, and the column to its right starts with a line that is not
  // set in. The two are one paragraph, so a change flows from one column
  // into the other.
  auto upright = [](const Line& line) { return line.dir.x > 0.999f && line.up.y < -0.999f; };
  auto sameSize = [](const Line& a, const Line& b) { return std::fabs(a.em - b.em) <= 0.03f * a.em; };
  bool setsIn = false;  // the page marks a new paragraph by setting its first line in
  for (const Made& one : made)
    if (one.para.lines.size() >= 2) {
      const Line& head = model.lines[one.para.lines[0]];
      const Line& second = model.lines[one.para.lines[1]];
      setsIn = setsIn || (startOf(head) > startOf(second) + 0.5f * head.em && startOf(head) < startOf(second) + 4.0f * head.em);
    }
  for (size_t ai = 0; ai < made.size(); ai++) {
    Made& A = made[ai];
    if (A.gone || A.para.split > 0 || !A.para.wraps) continue;
    const int lastIndex = A.para.lines.back();
    const Line& foot = model.lines[lastIndex];
    if (!upright(foot) || foot.text.empty()) continue;
    const float footEnd = startOf(foot) + foot.x1;
    const bool reaches = std::fabs(footEnd - A.edge) <= 0.02f * foot.em + 0.5f;
    int words = 0;
    for (const LineAtom& atom : foot.atoms) words += isGlue(atom) ? 1 : 0;
    float aLeft = 1e9f;
    for (int li : A.para.lines) aLeft = std::min(aLeft, startOf(model.lines[li]));
    aLeft = std::min(aLeft, A.left);
    // Running text: a column of some width, its last line of several words
    // and most of that width. The pieces of a formula are neither.
    const float aWidth = A.edge - aLeft;
    if (A.lone || words < 3 || aWidth < 8.0f * foot.em || foot.x1 < 0.6f * aWidth) continue;
    int best = -1;
    for (size_t bi = 0; bi < made.size(); bi++) {
      Made& B = made[bi];
      if (bi == ai || B.gone || B.para.split > 0 || !B.para.wraps) continue;
      const Line& head = model.lines[B.para.lines.front()];
      if (!upright(head) || head.text.empty() || !sameSize(foot, head)) continue;
      if (B.edge - B.left < 0.6f * aWidth || B.edge - B.left > 1.6f * aWidth) continue;  // a column like it
      if (startOf(head) < A.edge + 0.3f * foot.em) continue;           // to the right of it
      if (head.origin.y > foot.origin.y - 0.5f * A.para.leading) continue;  // and higher on the page
      if (best >= 0 && startOf(model.lines[made[static_cast<size_t>(best)].para.lines.front()]) <= startOf(head)) continue;
      best = static_cast<int>(bi);
    }
    if (best < 0) continue;
    Made& B = made[static_cast<size_t>(best)];
    const Line& head = model.lines[B.para.lines.front()];
    // Not set in, and no item of a list.
    const float bLeft = B.para.lines.size() >= 2 ? startOf(model.lines[B.para.lines[1]]) : B.left;
    if (startOf(head) > bLeft + 0.5f * head.em) continue;
    // Full: it reaches the column's edge, or could not have taken the word
    // the next column starts with.
    const bool cjkJoin = isCjk(foot.text.back()) && isCjk(head.text.front());
    const float space = cjkJoin ? 0 : 0.25f * foot.em;
    const bool full = reaches || (words >= 4 && footEnd + space + firstWord(head) > A.edge + 0.02f * foot.em);
    if (!full) continue;
    // A sentence that ends there may end the paragraph too, on a page that
    // does not set its paragraphs in.
    const char32_t lastCh = foot.text.back(), firstCh = head.text.front();
    const bool ended = lastCh == U'.' || lastCh == U'?' || lastCh == U'!' || lastCh == U':' || lastCh == 0x3002;
    if (ended && !setsIn && !(firstCh >= U'a' && firstCh <= U'z')) continue;
    // Nothing of the running text under the one, or over the other, in its
    // own column: a line as wide as both columns is of neither.
    const float bRight = B.edge;
    bool alone = true;
    std::set<int> mine(A.para.lines.begin(), A.para.lines.end());
    mine.insert(B.para.lines.begin(), B.para.lines.end());
    for (size_t li = 0; li < model.lines.size() && alone; li++) {
      const Line& line = model.lines[li];
      if (mine.count(static_cast<int>(li)) || !upright(line) || !sameSize(foot, line) || line.text.empty()) continue;
      const float from = startOf(line), to = from + line.x1;
      const bool inA = std::min(to, A.edge) - std::max(from, aLeft) > 1.0f;
      const bool inB = std::min(to, bRight) - std::max(from, bLeft) > 1.0f;
      if (inA && inB) continue;
      if (inA && line.origin.y > foot.origin.y + 0.3f * foot.em) alone = false;
      if (inB && line.origin.y < head.origin.y - 0.3f * head.em) alone = false;
    }
    if (!alone) continue;
    Para& para = A.para;
    para.split = static_cast<int>(para.lines.size());
    para.right0 = A.edge;
    if (para.lines.size() < 2) para.leading = B.para.leading;
    para.lines.insert(para.lines.end(), B.para.lines.begin(), B.para.lines.end());
    para.right = B.edge;
    para.left = bLeft;
    if (reaches && (para.justified || B.para.justified || A.blockJustified)) {
      model.lines[static_cast<size_t>(lastIndex)].flushRight = true;
      para.justified = true;
    }
    para.justified = para.justified || B.para.justified;
    B.gone = true;
  }

  for (Made& one : made) {
    if (one.gone) continue;
    readThrough(one.para);
    const int index = static_cast<int>(model.paras.size());
    for (int li : one.para.lines) model.lines[li].para = index;
    model.paras.push_back(std::move(one.para));
  }
}

}  // namespace

bool isCjk(char32_t ch) {
  return (ch >= 0x2E80 && ch <= 0x9FFF) || (ch >= 0xAC00 && ch <= 0xD7AF) || (ch >= 0xF900 && ch <= 0xFAFF) ||
         (ch >= 0xFF00 && ch <= 0xFFEF) || (ch >= 0x20000 && ch <= 0x3FFFF);
}

bool isGlue(const LineAtom& atom) {
  return atom.kind == LineAtom::Gap || atom.kind == LineAtom::XGap ||
         (atom.kind == LineAtom::G && atom.text == U" ");
}

json quadJson(const fz_quad& q) {
  auto r = [](float v) { return std::round(static_cast<double>(v) * 100.0) / 100.0; };
  return json::array({r(q.ul.x), r(q.ul.y), r(q.ur.x), r(q.ur.y), r(q.lr.x), r(q.lr.y), r(q.ll.x), r(q.ll.y)});
}

json rectJson(const fz_rect& b) {
  auto r = [](float v) { return std::round(static_cast<double>(v) * 100.0) / 100.0; };
  return json::array({r(b.x0), r(b.y0), r(b.x1), r(b.y1)});
}

// `depth` and `top` answer how the stream leaves the graphics state: how
// many q it never closed, and the matrix in force under them.
static void walkPage(Doc& doc, int page, PageModel* model, const Mods* mods, fz_buffer* out, int* depth = nullptr,
                     fz_matrix* top = nullptr, int grab = -1, fz_image** grabbed = nullptr) {
  Walk walk;
  walk.doc = &doc;
  walk.model = model;
  walk.mods = mods;
  walk.grab = grab;
  bool failed = false;
  std::string message;
  try {
    guard([&] {
      fz_context* c = ctx();
      pdf_page* pg = nullptr;
      pdf_processor* buffer = nullptr;
      pdf_processor* walker = nullptr;
      fz_var(pg);
      fz_var(buffer);
      fz_var(walker);
      fz_try(c) {
        pg = pdf_load_page(c, doc.pdf, page);
        if (model) {
          fz_rect media;
          pdf_page_transform(c, pg, &media, &model->pageCtm);
          model->bounds = fz_transform_rect(media, model->pageCtm);
        }
        if (out) buffer = pdf_new_buffer_processor(c, out, 0, 0);
        walker = newWalker(c, &walk, buffer);
        pdf_process_contents(c, walker, doc.pdf, pdf_page_resources(c, pg), pdf_page_contents(c, pg),
                             nullptr, nullptr);
        pdf_close_processor(c, walker);
      }
      fz_always(c) {
        pdf_drop_processor(c, walker);
        pdf_drop_processor(c, buffer);
        fz_drop_page(c, &pg->super);
      }
      fz_catch(c) fz_rethrow(c);
    });
  } catch (const Error& e) {
    failed = true;
    message = e.what();
  }
  if (grabbed && !walk.thrown && !failed) {
    *grabbed = walk.grabbed;
  } else if (walk.grabbed) {
    fz_drop_image(ctx(), walk.grabbed);
  }
  if (walk.thrown) std::rethrow_exception(walk.thrown);
  if (failed) throw Error("pdf", message);
  if (depth) *depth = static_cast<int>(walk.stack.size()) - 1;
  if (top) *top = walk.stack.front().ctm;
}

fz_image* imageOfDraw(Doc& doc, int page, int op) {
  fz_image* image = nullptr;
  walkPage(doc, page, nullptr, nullptr, nullptr, nullptr, nullptr, op, &image);
  return image;
}

std::shared_ptr<PageModel> modelOf(Doc& doc, int page) {
  const int rev = doc.pageRev(page);
  auto found = doc.models.find(page);
  if (found != doc.models.end() && found->second->revision == rev) return found->second;
  auto model = std::make_shared<PageModel>();
  model->page = page;
  model->revision = rev;
  walkPage(doc, page, model.get(), nullptr, nullptr);
  for (Run& run : model->runs) placeRun(run, model->pageCtm);
  for (Drawing& d : model->drawings) (void)d;
  buildLines(*model);
  buildBlocks(*model);
  buildParas(*model);
  if (doc.models.size() > 24) doc.models.clear();
  doc.models[page] = model;
  return model;
}

void ensureOwnResources(Doc& doc, pdf_page* pg) {
  fz_context* c = ctx();
  pdf_obj* own = pdf_dict_get(c, pg->obj, PDF_NAME(Resources));
  if (!own) {
    pdf_obj* inherited = pdf_page_resources(c, pg);
    pdf_obj* copy = inherited ? pdf_copy_dict(c, inherited) : pdf_new_dict(c, doc.pdf, 4);
    pdf_dict_put_drop(c, pg->obj, PDF_NAME(Resources), copy);
  }
}

void rewritePage(Doc& doc, int page, const Mods& mods) {
  fz_buffer* out = nullptr;
  guard([&] { out = fz_new_buffer(ctx(), 4096); });
  try {
    int depth = 0;
    fz_matrix top = fz_identity;
    walkPage(doc, page, nullptr, &mods, out, &depth, &top);
    if (!mods.append.empty()) {
      // After all the page draws, in a state of its own: close what the
      // stream left open and take back a matrix it left in force.
      std::string tail = "\n";
      for (int i = 0; i < depth; i++) tail += "Q\n";
      tail += "q\n";
      if (std::fabs(top.a - 1) > 1e-6f || std::fabs(top.b) > 1e-6f || std::fabs(top.c) > 1e-6f ||
          std::fabs(top.d - 1) > 1e-6f || std::fabs(top.e) > 1e-6f || std::fabs(top.f) > 1e-6f) {
        const fz_matrix back = fz_invert_matrix(top);
        char buffer[160];
        std::snprintf(buffer, sizeof buffer, "%g %g %g %g %g %g cm\n", back.a, back.b, back.c, back.d, back.e, back.f);
        tail += buffer;
      }
      tail += mods.append;
      tail += "\nQ\n";
      guard([&] { fz_append_data(ctx(), out, tail.data(), tail.size()); });
    }
    guard([&] {
      fz_context* c = ctx();
      pdf_page* pg = nullptr;
      pdf_obj* stream = nullptr;
      fz_var(pg);
      fz_var(stream);
      fz_try(c) {
        pg = pdf_load_page(c, doc.pdf, page);
        stream = pdf_add_new_dict(c, doc.pdf, 2);
        pdf_update_stream(c, doc.pdf, stream, out, 0);
        pdf_dict_put(c, pg->obj, PDF_NAME(Contents), stream);
      }
      fz_always(c) {
        pdf_drop_obj(c, stream);
        fz_drop_page(c, &pg->super);
      }
      fz_catch(c) fz_rethrow(c);
    });
  } catch (...) {
    fz_drop_buffer(ctx(), out);
    throw;
  }
  fz_drop_buffer(ctx(), out);
  doc.touched(page);
}

// Where the caret stands before each character of a line and after its
// last, along the baseline from the line's start, counted as Dart counts
// characters (UTF-16).
static json caretsOf(const Line& line) {
  std::vector<float> start(line.atoms.size() + 1, 0);
  for (size_t i = 0; i < line.atoms.size(); i++) start[i + 1] = start[i] + line.atoms[i].w;
  json out = json::array();
  auto r = [](float v) { return std::round(static_cast<double>(v) * 100.0) / 100.0; };
  for (size_t ci = 0; ci < line.text.size(); ci++) {
    const int ai = line.charAtom[ci];
    size_t first = ci;
    while (first > 0 && line.charAtom[first - 1] == ai) first--;
    const float x = start[ai] + line.atoms[ai].w * static_cast<float>(ci - first) /
                                    static_cast<float>(line.atoms[ai].text.size());
    out.push_back(r(x));
    if (line.text[ci] > 0xFFFF) out.push_back(r(x));
  }
  out.push_back(r(start.back()));
  return out;
}

static int units16(const std::u32string& text, size_t upTo) {
  int n = 0;
  for (size_t i = 0; i < upTo && i < text.size(); i++) n += text[i] > 0xFFFF ? 2 : 1;
  return n;
}

json paraJson(const PageModel& model, const Para& para) {
  (void)model;
  json at = json::array(), len = json::array();
  for (size_t i = 0; i < para.lines.size(); i++) {
    const int from = units16(para.text, para.at[i]);
    at.push_back(from);
    len.push_back(units16(para.text, para.at[i] + para.len[i]) - from);
  }
  json out = {{"lines", para.lines}, {"text", utf8(para.text)}, {"at", std::move(at)}, {"len", std::move(len)},
              {"wraps", para.wraps}};
  // How many of its lines stand in the column it starts in, when it goes on
  // in the next.
  if (para.split > 0) out["split"] = para.split;
  return out;
}

json describeModel(Doc& doc, const PageModel& model, bool detail, bool carets) {
  (void)doc;
  json lines = json::array();
  for (size_t i = 0; i < model.lines.size(); i++) {
    const Line& line = model.lines[i];
    const Run& first = model.runs[line.runs.front()];
    json j = {
        {"line", i},
        {"quad", quadJson(line.quad)},
        {"text", utf8(line.text)},
        {"size", std::round(static_cast<double>(line.em) * 100.0) / 100.0},
        {"font", first.font ? first.font->baseName : ""},
        {"block", line.block},
        {"editable", line.editable},
        {"full", line.flushRight},
    };
    if (line.locked) j["why"] = line.locked;
    if (carets) {
      j["carets"] = caretsOf(line);
      j["para"] = line.para;
    }
    if (detail) {
      json runs = json::array();
      for (int ri : line.runs) {
        const Run& run = model.runs[ri];
        std::u32string text;
        for (const Atom& a : run.atoms)
          if (a.kind == Atom::Glyph) text += a.text.empty() ? std::u32string(1, 0xFFFD) : a.text;
        runs.push_back({{"op", run.op},
                        {"font", run.font ? run.font->rawName : ""},
                        {"res", run.fontRes},
                        {"size", run.size},
                        {"text", utf8(text)},
                        {"quad", quadJson(run.quad)},
                        {"explicit", run.explicitPos}});
      }
      j["runs"] = std::move(runs);
    }
    lines.push_back(std::move(j));
  }
  json drawings = json::array();
  for (size_t i = 0; i < model.drawings.size(); i++) {
    const Drawing& d = model.drawings[i];
    drawings.push_back({{"drawing", i},
                        {"kind", d.kind == 'f' ? "figure" : "image"},
                        {"quad", quadJson(d.quad)},
                        {"width", d.width},
                        {"height", d.height}});
  }
  json blocks = json::array();
  for (size_t i = 0; i < model.blocks.size(); i++) {
    const Block& b = model.blocks[i];
    blocks.push_back({{"block", i}, {"box", rectJson(b.box)}, {"lines", b.lines}});
  }
  json out = {{"page", model.page},
              {"revision", model.revision},
              {"box", rectJson(model.bounds)},
              {"lines", std::move(lines)},
              {"drawings", std::move(drawings)},
              {"blocks", std::move(blocks)}};
  if (carets) {
    json paras = json::array();
    for (const Para& para : model.paras) paras.push_back(paraJson(model, para));
    out["paras"] = std::move(paras);
  }
  return out;
}

}  // namespace palimpsest
