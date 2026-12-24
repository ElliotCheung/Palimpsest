// Reads a page's content stream into runs of text and drawings with their
// places on the page, and writes the stream back with some of them changed.
//
// MuPDF's interpreter parses the stream and calls the walker below, operator
// by operator. The walker follows the graphics and text state itself, so every
// show-text operator gets an ordinal, a position and its glyphs. To change a
// page, the same walk runs again with a buffer processor behind it: every
// operator is written back as it was, except the ones a Mods entry names.
#include "engine.h"
#include "para.h"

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

std::shared_ptr<const Paint> black() {
  static const std::shared_ptr<const Paint> paint = std::make_shared<Paint>(Paint{'g', "", "", {0}});
  return paint;
}

struct GState {
  fz_matrix ctm = fz_identity;
  TextState text;
  std::shared_ptr<const Paint> fill = black(), stroke = black();
  float width = 1, miter = 10, phase = 0;
  int cap = 0, join = 0;
  std::vector<float> dash;
  // Transparency, a blend with what is under it, or a mask.
  float fillAlpha = 1, strokeAlpha = 1;
  bool blended = false, masked = false;
  std::vector<int> clips;  // by their numbers on the page
};

struct Walk {
  Doc* doc = nullptr;
  PageModel* model = nullptr;
  const Mods* mods = nullptr;
  std::vector<GState> stack{GState{}};
  fz_matrix tm = fz_identity, tlm = fz_identity;
  bool explicitPos = true;
  int shows = 0, draws = 0, paints = 0, clips = 0;
  // The path being built: held back until it is painted, so that it can be
  // moved as a whole.
  std::vector<Shape::Step> path;
  char clip = 0;  // 'W' or '*' when the path also clips
  // The marked content the walk is inside of. Palimpsest's own marks are
  // taken out as the stream is written back, and put around each piece of
  // text anew.
  struct Marked {
    bool ours = false;
    Mark mark;
  };
  std::vector<Marked> marked;
  std::exception_ptr thrown;
  // The picture one of the page's draws shows, asked for by its number.
  int grab = -1;
  fz_image* grabbed = nullptr;

  GState& gs() { return stack.back(); }
  Mark mark() const {
    for (auto it = marked.rbegin(); it != marked.rend(); ++it)
      if (it->ours) return it->mark;
    return Mark{};
  }
};

const char* const kMarkTag = "Palimpsest";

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

void emitPaint(fz_context* c, pdf_processor* p, const Paint& paint) {
  const std::vector<float>& v = paint.v;
  float* numbers = const_cast<float*>(v.data());
  switch (paint.kind) {
    case 'g': PASS(p, op_g, v[0]); break;
    case 'r': PASS(p, op_rg, v[0], v[1], v[2]); break;
    case 'k': PASS(p, op_k, v[0], v[1], v[2], v[3]); break;
    case 's':
      PASS(p, op_cs, paint.space.c_str(), nullptr);
      if (!v.empty()) PASS(p, op_sc_color, static_cast<int>(v.size()), numbers);
      break;
    default:
      PASS(p, op_cs, paint.space.c_str(), nullptr);
      PASS(p, op_sc_pattern, paint.pattern.c_str(), nullptr, static_cast<int>(v.size()), numbers);
      break;
  }
}

// The mark of one of the person's paragraphs, around a piece of its text.
void openMark(fz_context* c, pdf_processor* p, Doc* doc, const Mark& mark) {
  if (mark.id == 0) return;
  pdf_obj* dict = pdf_new_dict(c, doc->pdf, 6);
  fz_try(c) {
    pdf_dict_puts_drop(c, dict, "P", pdf_new_int(c, mark.id));
    pdf_dict_puts_drop(c, dict, "C", pdf_new_int(c, mark.part));
    pdf_dict_puts_drop(c, dict, "W", pdf_new_real(c, mark.width));
    pdf_dict_puts_drop(c, dict, "I", pdf_new_real(c, mark.indent));
    pdf_dict_puts_drop(c, dict, "L", pdf_new_real(c, mark.leading));
    pdf_dict_puts(c, dict, "J", mark.justified ? PDF_TRUE : PDF_FALSE);
    if (mark.ends != 0) pdf_dict_puts_drop(c, dict, "H", pdf_new_int(c, mark.ends));
    if (mark.linked) pdf_dict_puts(c, dict, "T", PDF_TRUE);
    if (mark.column > 0) {
      pdf_obj* column = pdf_new_array(c, doc->pdf, 2);
      pdf_dict_puts_drop(c, dict, "F", column);
      pdf_array_push_real(c, column, mark.in);
      pdf_array_push_real(c, column, mark.column);
    }
    PASS(p, op_BDC, kMarkTag, dict, dict);
  }
  fz_always(c) pdf_drop_obj(c, dict);
  fz_catch(c) fz_rethrow(c);
}
void closeMark(fz_context* c, pdf_processor* p, const Mark& mark) {
  if (mark.id != 0) PASS(p, op_EMC);
}

// Writes pieces of text with the run's own state in force, and leaves it in
// force. (A run whose letter spacing was folded into its kerns has none.)
void emitSegments(fz_context* c, pdf_processor* p, Doc* doc, const Run& run,
                  const std::vector<Segment>& segments) {
  // What is in force: empty and 0 are the run's own font and size.
  std::string font;
  float size = 0;
  bool lifted = false;
  float rise = 0;
  const Paint own = run.fill ? *run.fill : *black();
  Paint fill = own;
  float charSpace = run.charSpace, wordSpace = run.wordSpace, scale = run.scale;
  int render = run.render;
  auto spacing = [&](float tc, float tw, float tz, int tr) {
    if (tc != charSpace) PASS(p, op_Tc, tc);
    if (tw != wordSpace) PASS(p, op_Tw, tw);
    if (tz != scale) PASS(p, op_Tz, tz * 100.0f);
    if (tr != render) PASS(p, op_Tr, tr);
    charSpace = tc;
    wordSpace = tw;
    scale = tz;
    render = tr;
  };
  auto paint = [&](const Paint& want) {
    if (want == fill) return;
    emitPaint(c, p, want);
    fill = want;
  };
  for (const Segment& seg : segments) {
    if (seg.items.empty()) continue;
    paint(seg.fill ? *seg.fill : own);
    if (seg.own)
      spacing(seg.charSpace, seg.wordSpace, seg.scale, seg.render);
    else
      spacing(run.charSpace, run.wordSpace, run.scale, run.render);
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
  spacing(run.charSpace, run.wordSpace, run.scale, run.render);
  paint(own);
}

bool inked(const std::vector<Segment>& segments) {
  for (const Segment& seg : segments)
    if (!seg.items.empty()) return true;
  return false;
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
  run.fill = w->gs().fill;
  run.mark = w->mark();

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
    Mark mark = mod && mod->marked ? mod->mark : run.mark;
    if (mod && mod->replace && !mod->marked) mark.ends = 0;  // its line may end another way now
    if (!mod) {
      openMark(c, p, w->doc, mark);
      switch (kind) {
        case 'J': PASS(p, op_TJ, array); break;
        case 'j': PASS(p, op_Tj, const_cast<char*>(str), len); break;
        case '\'': PASS(p, op_squote, const_cast<char*>(str), len); break;
        default: PASS(p, op_dquote, aw, ac, const_cast<char*>(str), len); break;
      }
      closeMark(c, p, mark);
    } else {
      // The line move of ' and " is written out, so the text can be anything.
      if (kind == '"') {
        PASS(p, op_Tw, aw);
        PASS(p, op_Tc, ac);
      }
      if (kind == '\'' || kind == '"') PASS(p, op_Tstar);
      // Letter spacing that was folded into the kerns is off while text is
      // written anew, and on for the text the file wrote.
      bool unfolded = false;
      auto fold = [&](bool off) {
        if (run.folded == 0 || off == unfolded) return;
        PASS(p, op_Tc, off ? 0.0f : run.folded);
        unfolded = off;
      };
      auto writeTails = [&](bool first) {
        for (const ShowMod::Tail& tail : mod->tails) {
          if (tail.first != first || !inked(tail.segments)) continue;
          Mark part = tail.marked ? tail.mark : mark;
          if (!tail.marked) part.ends = 0;
          fold(true);
          PASS(p, op_Tm, tail.tm.a, tail.tm.b, tail.tm.c, tail.tm.d, tail.tm.e, tail.tm.f);
          openMark(c, p, w->doc, part);
          emitSegments(c, p, w->doc, run, tail.segments);
          closeMark(c, p, part);
        }
      };
      writeTails(true);
      if (mod->placed()) {
        const fz_matrix m = mod->move ? fz_concat(run.tm, shiftedBy(run.ctm, mod->delta)) : run.tm;
        PASS(p, op_Tm, m.a, m.b, m.c, m.d, m.e, m.f);
      }
      if (mod->before != 0) emitKern(c, p, w->doc, kernNumber(mod->before, run.size, run.scale));
      if (mod->remove) {
        emitKern(c, p, w->doc, kernNumber(run.width + run.tail, run.size, run.scale));
      } else if (mod->replace) {
        if (inked(mod->segments)) {
          fold(true);
          openMark(c, p, w->doc, mark);
          emitSegments(c, p, w->doc, run, mod->segments);
          closeMark(c, p, mark);
        }
        if (run.tail != 0) emitKern(c, p, w->doc, kernNumber(run.tail, run.size, run.scale));
      } else {
        fold(false);
        openMark(c, p, w->doc, mark);
        if (array)
          PASS(p, op_TJ, array);
        else
          PASS(p, op_Tj, const_cast<char*>(str), len);
        closeMark(c, p, mark);
      }
      writeTails(false);
      fold(false);
      if (mod->placed() || !mod->tails.empty()) {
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
  if (w->model) {
    run.clips = w->gs().clips;
    w->model->runs.push_back(std::move(run));
  }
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
    d.clips = w->gs().clips;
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
// ---- the colour text is painted with ----

void fillWith(pdf_processor* p, Paint paint) {
  walkOf(p)->gs().fill = std::make_shared<Paint>(std::move(paint));
}
void w_g(fz_context* c, pdf_processor* p, float g) {
  SAFELY(p, fillWith(p, Paint{'g', "", "", {g}}));
  PASS(p, op_g, g);
}
void w_rg(fz_context* c, pdf_processor* p, float r, float g, float b) {
  SAFELY(p, fillWith(p, Paint{'r', "", "", {r, g, b}}));
  PASS(p, op_rg, r, g, b);
}
void w_k(fz_context* c, pdf_processor* p, float cc, float m, float y, float k) {
  SAFELY(p, fillWith(p, Paint{'k', "", "", {cc, m, y, k}}));
  PASS(p, op_k, cc, m, y, k);
}
void w_cs(fz_context* c, pdf_processor* p, const char* name, fz_colorspace* cs) {
  SAFELY(p, fillWith(p, Paint{'s', name ? name : "", "", {}}));
  PASS(p, op_cs, name, cs);
}
// The space a colour is given in: the one named last, or that of g, rg or k.
std::string spaceOf(const Paint& paint) {
  switch (paint.kind) {
    case 'g': return "DeviceGray";
    case 'r': return "DeviceRGB";
    case 'k': return "DeviceCMYK";
    default: return paint.space;
  }
}
void w_sc_color(fz_context* c, pdf_processor* p, int n, float* v) {
  SAFELY(p, fillWith(p, Paint{'s', spaceOf(*walkOf(p)->gs().fill), "", std::vector<float>(v, v + n)}));
  PASS(p, op_sc_color, n, v);
}
void w_sc_pattern(fz_context* c, pdf_processor* p, const char* name, pdf_pattern* pattern, int n, float* v) {
  SAFELY(p, fillWith(p, Paint{'p', spaceOf(*walkOf(p)->gs().fill), name ? name : "", std::vector<float>(v, v + n)}));
  PASS(p, op_sc_pattern, name, pattern, n, v);
}
void w_sc_shade(fz_context* c, pdf_processor* p, const char* name, fz_shade* shade) {
  SAFELY(p, fillWith(p, Paint{'p', spaceOf(*walkOf(p)->gs().fill), name ? name : "", {}}));
  PASS(p, op_sc_shade, name, shade);
}

// ---- how lines are drawn ----

void strokeWith(pdf_processor* p, Paint paint) {
  walkOf(p)->gs().stroke = std::make_shared<Paint>(std::move(paint));
}
void w_G(fz_context* c, pdf_processor* p, float g) {
  SAFELY(p, strokeWith(p, Paint{'g', "", "", {g}}));
  PASS(p, op_G, g);
}
void w_RG(fz_context* c, pdf_processor* p, float r, float g, float b) {
  SAFELY(p, strokeWith(p, Paint{'r', "", "", {r, g, b}}));
  PASS(p, op_RG, r, g, b);
}
void w_K(fz_context* c, pdf_processor* p, float cc, float m, float y, float k) {
  SAFELY(p, strokeWith(p, Paint{'k', "", "", {cc, m, y, k}}));
  PASS(p, op_K, cc, m, y, k);
}
void w_CS(fz_context* c, pdf_processor* p, const char* name, fz_colorspace* cs) {
  SAFELY(p, strokeWith(p, Paint{'s', name ? name : "", "", {}}));
  PASS(p, op_CS, name, cs);
}
void w_SC_color(fz_context* c, pdf_processor* p, int n, float* v) {
  SAFELY(p, strokeWith(p, Paint{'s', spaceOf(*walkOf(p)->gs().stroke), "", std::vector<float>(v, v + n)}));
  PASS(p, op_SC_color, n, v);
}
void w_SC_pattern(fz_context* c, pdf_processor* p, const char* name, pdf_pattern* pattern, int n, float* v) {
  SAFELY(p, strokeWith(p, Paint{'p', spaceOf(*walkOf(p)->gs().stroke), name ? name : "", std::vector<float>(v, v + n)}));
  PASS(p, op_SC_pattern, name, pattern, n, v);
}
void w_SC_shade(fz_context* c, pdf_processor* p, const char* name, fz_shade* shade) {
  SAFELY(p, strokeWith(p, Paint{'p', spaceOf(*walkOf(p)->gs().stroke), name ? name : "", {}}));
  PASS(p, op_SC_shade, name, shade);
}
void w_w(fz_context* c, pdf_processor* p, float v) {
  walkOf(p)->gs().width = v;
  PASS(p, op_w, v);
}
void w_J(fz_context* c, pdf_processor* p, int v) {
  walkOf(p)->gs().cap = v;
  PASS(p, op_J, v);
}
void w_j(fz_context* c, pdf_processor* p, int v) {
  walkOf(p)->gs().join = v;
  PASS(p, op_j, v);
}
void w_M(fz_context* c, pdf_processor* p, float v) {
  walkOf(p)->gs().miter = v;
  PASS(p, op_M, v);
}
void w_d(fz_context* c, pdf_processor* p, pdf_obj* array, float phase) {
  SAFELY(p, {
    GState& gs = walkOf(p)->gs();
    gs.dash.clear();
    for (int i = 0; i < pdf_array_len(c, array); i++) gs.dash.push_back(pdf_array_get_real(c, array, i));
    gs.phase = phase;
  });
  PASS(p, op_d, array, phase);
}
void w_gs_ca(fz_context* c, pdf_processor* p, float alpha) {
  walkOf(p)->gs().fillAlpha = alpha;
  PASS(p, op_gs_ca, alpha);
}
void w_gs_CA(fz_context* c, pdf_processor* p, float alpha) {
  walkOf(p)->gs().strokeAlpha = alpha;
  PASS(p, op_gs_CA, alpha);
}
void w_gs_BM(fz_context* c, pdf_processor* p, const char* mode) {
  walkOf(p)->gs().blended = mode && std::strcmp(mode, "Normal") != 0 && std::strcmp(mode, "Compatible") != 0;
  PASS(p, op_gs_BM, mode);
}
void w_gs_SMask(fz_context* c, pdf_processor* p, pdf_obj* mask, fz_colorspace* cs, float* bc, int luminosity, pdf_obj* tr) {
  walkOf(p)->gs().masked = mask != nullptr;
  PASS(p, op_gs_SMask, mask, cs, bc, luminosity, tr);
}

// ---- marked content ----

void w_BMC(fz_context* c, pdf_processor* p, const char* tag) {
  SAFELY(p, walkOf(p)->marked.push_back({}));
  PASS(p, op_BMC, tag);
}
void w_BDC(fz_context* c, pdf_processor* p, const char* tag, pdf_obj* raw, pdf_obj* cooked) {
  Walk::Marked now;
  now.ours = tag && std::strcmp(tag, kMarkTag) == 0 && pdf_is_dict(c, raw);
  if (now.ours) {
    Mark& mark = now.mark;
    mark.id = pdf_to_int(c, pdf_dict_gets(c, raw, "P"));
    mark.part = pdf_to_int(c, pdf_dict_gets(c, raw, "C"));
    mark.width = pdf_to_real(c, pdf_dict_gets(c, raw, "W"));
    mark.indent = pdf_to_real(c, pdf_dict_gets(c, raw, "I"));
    mark.leading = pdf_to_real(c, pdf_dict_gets(c, raw, "L"));
    mark.justified = pdf_to_bool(c, pdf_dict_gets(c, raw, "J")) != 0;
    mark.ends = pdf_to_int(c, pdf_dict_gets(c, raw, "H"));
    mark.linked = pdf_to_bool(c, pdf_dict_gets(c, raw, "T")) != 0;
    pdf_obj* column = pdf_dict_gets(c, raw, "F");
    mark.in = pdf_array_get_real(c, column, 0);
    mark.column = pdf_array_get_real(c, column, 1);
    if (!(mark.column > 1 && mark.column < 20000) || !(std::fabs(mark.in) < 20000)) mark.in = mark.column = 0;
    // Whatever another program made of it is no paragraph of ours.
    if (mark.id <= 0 || mark.part < 0 || !(mark.width > 1 && mark.width < 20000) ||
        !(mark.leading > 0.5f && mark.leading < 5000) || !(std::fabs(mark.indent) < 20000))
      mark = Mark{};
  }
  SAFELY(p, walkOf(p)->marked.push_back(now));
  if (!now.ours) PASS(p, op_BDC, tag, raw, cooked);
}
void w_EMC(fz_context* c, pdf_processor* p) {
  Walk* w = walkOf(p);
  bool ours = false;
  if (!w->marked.empty()) {
    ours = w->marked.back().ours;
    w->marked.pop_back();
  }
  if (!ours) PASS(p, op_EMC);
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
  walkOf(p)->path.push_back(Shape::Step{kind, {a, b, cc, d, e, f}});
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

// How many numbers a step of a path has.
int numbersOf(char kind) {
  switch (kind) {
    case 'm':
    case 'l': return 2;
    case 'v':
    case 'y':
    case 'r': return 4;
    case 'c': return 6;
    default: return 0;
  }
}

// The steps of a path with their numbers changed by `m`.
std::vector<Shape::Step> changedBy(const std::vector<Shape::Step>& steps, const fz_matrix& m) {
  std::vector<Shape::Step> out;
  for (Shape::Step s : steps) {
    if (s.kind != 'r') {
      for (int i = 0; i + 1 < numbersOf(s.kind); i += 2) {
        const fz_point at = fz_transform_point(fz_make_point(s.v[i], s.v[i + 1]), m);
        s.v[i] = at.x;
        s.v[i + 1] = at.y;
      }
      out.push_back(s);
      continue;
    }
    const fz_point at = fz_transform_point(fz_make_point(s.v[0], s.v[1]), m);
    const fz_point along = fz_transform_vector(fz_make_point(s.v[2], 0), m), up = fz_transform_vector(fz_make_point(0, s.v[3]), m);
    if (std::fabs(along.y) < 1e-4f && std::fabs(up.x) < 1e-4f) {
      out.push_back({'r', {at.x, at.y, along.x, up.y, 0, 0}});
      continue;
    }
    // It is no upright box in the numbers it is written in.
    out.push_back({'m', {at.x, at.y, 0, 0, 0, 0}});
    out.push_back({'l', {at.x + along.x, at.y + along.y, 0, 0, 0, 0}});
    out.push_back({'l', {at.x + along.x + up.x, at.y + along.y + up.y, 0, 0, 0, 0}});
    out.push_back({'l', {at.x + up.x, at.y + up.y, 0, 0, 0, 0}});
    out.push_back({'h', {0, 0, 0, 0, 0, 0}});
  }
  return out;
}

// Writes the held path and the operator that ends it. `paint` is S s f F * B
// b n, with '1' '2' '3' for f* B* b*.
void paintPath(fz_context* c, pdf_processor* p, char paint) {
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
}

void endPath(fz_context* c, pdf_processor* p, char paint) {
  Walk* w = walkOf(p);
  const bool painted = paint != 'n';
  const int index = painted ? w->paints++ : -1;
  const int clipIndex = w->clip ? w->clips++ : -1;
  if ((painted || w->clip) && w->model && (!w->path.empty() || w->clip)) {
    const GState& gs = w->gs();
    const fz_matrix toPage = fz_concat(gs.ctm, w->model->pageCtm);
    fz_rect box = fz_make_rect(0, 0, 0, 0);
    bool begun = false;
    auto add = [&](float x, float y) {
      const fz_point at = fz_transform_point(fz_make_point(x, y), toPage);
      if (!begun) box = fz_make_rect(at.x, at.y, at.x, at.y);
      begun = true;
      box = fz_make_rect(std::min(box.x0, at.x), std::min(box.y0, at.y), std::max(box.x1, at.x), std::max(box.y1, at.y));
    };
    for (const Shape::Step& s : w->path) {
      if (s.kind == 'r') {
        add(s.v[0], s.v[1]);
        add(s.v[0] + s.v[2], s.v[1] + s.v[3]);
        continue;
      }
      for (int i = 0; i + 1 < numbersOf(s.kind); i += 2) add(s.v[i], s.v[i + 1]);
    }
    if (w->clip) w->model->clips.push_back(box);
    PathInfo info;
    info.clips = gs.clips;
    info.op = index;
    info.box = box;
    if (!w->clip && box.y1 - box.y0 < 6.0f && w->path.size() <= 12) {
      auto shape = std::make_shared<Shape>();
      shape->steps = w->path;
      shape->paint = paint;
      shape->ctm = gs.ctm;
      shape->fill = gs.fill;
      shape->stroke = gs.stroke;
      shape->width = gs.width;
      shape->miter = gs.miter;
      shape->phase = gs.phase;
      shape->cap = gs.cap;
      shape->join = gs.join;
      shape->dash = gs.dash;
      shape->loose = gs.fillAlpha > 0.999f && gs.strokeAlpha > 0.999f && !gs.blended && !gs.masked;
      info.shape = std::move(shape);
    }
    if (painted && !w->path.empty()) w->model->paths.push_back(std::move(info));
  }
  if (clipIndex >= 0) w->gs().clips.push_back(clipIndex);
  const PathMod* mod = nullptr;
  if (painted && w->mods && !w->clip) {
    const auto found = w->mods->paths.find(index);
    if (found != w->mods->paths.end()) mod = &found->second;
  }
  if (mod && mod->remove) {
    w->path.clear();
    return;
  }
  if (mod && mod->fitted) {
    const fz_matrix& ctm = w->gs().ctm;
    w->path = changedBy(w->path, fz_concat(fz_concat(ctm, mod->place), fz_invert_matrix(ctm)));
  }
  const bool moved = mod && !mod->fitted;
  if (moved) {
    PASS(p, op_q);
    const fz_matrix m = shiftedBy(w->gs().ctm, mod->delta);
    PASS(p, op_cm, m.a, m.b, m.c, m.d, m.e, m.f);
  }
  auto writePath = [&](const std::vector<Shape::Step>& steps) {
    for (const Shape::Step& s : steps) {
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
  };
  const ClipMod* cut = nullptr;
  if (clipIndex >= 0 && w->mods) {
    const auto found = w->mods->clips.find(clipIndex);
    if (found != w->mods->clips.end()) cut = &found->second;
  }
  if (cut) {
    // What is drawn inside goes elsewhere, and the clip with it. A path that
    // is painted as well stays where it is.
    const std::vector<Shape::Step> was = w->path;
    const char how = w->clip;
    const fz_matrix& ctm = w->gs().ctm;
    std::vector<Shape::Step> steps;
    if (cut->moved) {
      const fz_matrix by = fz_concat(fz_concat(ctm, fz_translate(cut->delta.x, cut->delta.y)), fz_invert_matrix(ctm));
      steps = changedBy(was, by);
    } else {
      const fz_quad q = fz_transform_quad(cut->quad, fz_invert_matrix(ctm));
      steps = {{'m', {q.ul.x, q.ul.y, 0, 0, 0, 0}}, {'l', {q.ur.x, q.ur.y, 0, 0, 0, 0}}, {'l', {q.lr.x, q.lr.y, 0, 0, 0, 0}},
               {'l', {q.ll.x, q.ll.y, 0, 0, 0, 0}}, {'h', {0, 0, 0, 0, 0, 0}}};
    }
    w->clip = 0;
    if (painted) {
      writePath(was);
      paintPath(c, p, paint);
    }
    writePath(steps);
    if (how == '*' && cut->moved)
      PASS(p, op_Wstar);
    else
      PASS(p, op_W);
    PASS(p, op_n);
    w->path.clear();
    return;
  }
  writePath(w->path);
  if (w->clip == 'W') PASS(p, op_W);
  if (w->clip == '*') PASS(p, op_Wstar);
  paintPath(c, p, paint);
  if (moved) PASS(p, op_Q);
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
  p->op_g = w_g;
  p->op_rg = w_rg;
  p->op_k = w_k;
  p->op_cs = w_cs;
  p->op_sc_color = w_sc_color;
  p->op_sc_pattern = w_sc_pattern;
  p->op_sc_shade = w_sc_shade;
  p->op_G = w_G;
  p->op_RG = w_RG;
  p->op_K = w_K;
  p->op_CS = w_CS;
  p->op_SC_color = w_SC_color;
  p->op_SC_pattern = w_SC_pattern;
  p->op_SC_shade = w_SC_shade;
  p->op_w = w_w;
  p->op_J = w_J;
  p->op_j = w_j;
  p->op_M = w_M;
  p->op_d = w_d;
  p->op_gs_ca = w_gs_ca;
  p->op_gs_CA = w_gs_CA;
  p->op_gs_BM = w_gs_BM;
  p->op_gs_SMask = w_gs_SMask;
  p->op_BMC = w_BMC;
  p->op_BDC = w_BDC;
  p->op_EMC = w_EMC;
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
  if (run.sx > 1e-6f) {
    // Letters slanted by their matrix (an italic that the font does not have)
    // lean along their line, and stand on it like any other: how high they are
    // and which way is up is measured square to the line.
    const float lean = dot(across, along) / (run.sx * run.sx);
    across = fz_make_point(across.x - lean * along.x, across.y - lean * along.y);
  }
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
    // Nor does a block that the person gave another shape than its column's.
    const Mark& mark = run.mark;
    if (mark.column > 0 && (std::fabs(mark.in) > 0.5f * em || std::fabs(mark.width - mark.column) > 0.5f * em)) continue;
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

// Whether larger letters stand between two places of a baseline, a little
// over it or under it: then what is set on either side of them there (the
// exponents of two letters) is theirs, and no line by itself.
bool parted(const PageModel& model, fz_point origin, fz_point dir, fz_point up, float em, float from, float to) {
  if (to - from < 0.2f * em) return false;
  for (const Run& run : model.runs) {
    if (run.glyphs == 0 || run.em < 1.1f * em || run.em > 2.5f * em || dot(run.dir, dir) < 0.9995f) continue;
    const fz_point d = fz_make_point(run.origin.x - origin.x, run.origin.y - origin.y);
    const float off = std::fabs(dot(d, up)), start = dot(d, dir);
    if (off < 0.05f * run.em || off > 0.75f * run.em) continue;
    if (std::min(start + run.width * run.sx, to) - std::max(start, from) > 0.5f * (to - from)) return true;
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
  auto markIn = [&](const Line& line) {
    const Mark& mark = model.runs[line.runs.front()].mark;
    return std::make_pair(mark.id, mark.id != 0 ? mark.part : 0);
  };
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
      float bestOff = 1e9f, bestAway = 1e9f;
      // A line that now ends just before this one, on its baseline, goes on in it.
      for (size_t hi = 0; hi < model.lines.size(); hi++) {
        if (hi == si || into[hi] >= 0) continue;
        const Line& host = model.lines[hi];
        if (host.runs.empty() || dot(host.dir, small.dir) < 0.9995f) continue;
        if (lockedOf(host) != lockedOf(small) || markIn(host) != markIn(small)) continue;
        const float em = std::max(host.em, small.em);
        const fz_point d = fz_make_point(small.origin.x - host.origin.x, small.origin.y - host.origin.y);
        const float gap = dot(d, host.dir) - host.x1;
        if (std::fabs(dot(d, host.up)) >= 0.12f * em + 0.05f || gap <= -0.35f * em) continue;
        if (parted(model, host.origin, host.dir, host.up, em, host.x1, host.x1 + gap)) continue;
        // Wider white than between two words: a loosely set line, when the
        // lines around it have text there.
        if (markIn(host).first == 0 && gap > 0.5f * em &&
            gutter(model, host.origin, host.dir, host.up, em, host.x1, host.x1 + gap))
          continue;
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
        if (lockedOf(host) != lockedOf(small) || markIn(host) != markIn(small)) continue;
        const fz_point d = fz_make_point(small.origin.x - host.origin.x, small.origin.y - host.origin.y);
        const float off = std::fabs(dot(d, host.up));
        // A tall sign (a root, a bracket) hangs from a baseline far above the text's.
        const float reach = unread ? 1.15f : smaller ? 0.75f : 0.6f;
        const float em = host.em;
        if (off > reach * em || off >= bestOff + 0.01f * em) continue;
        // It has to stand in a gap of the host's text, next to a letter of it.
        const float s0 = dot(d, host.dir), s1 = s0 + small.x1;
        bool overlaps = false, touches = false;
        float away = 1e9f;
        for (int ri : host.runs) {
          const Run& run = model.runs[ri];
          const Span span = spanOf(host, run);
          const float both = std::min(s1, span.to) - std::max(s0, span.from);
          // Another raised or lowered run may share its place (an index under an exponent).
          const float runOff = std::fabs(dot(fz_make_point(run.origin.x - host.origin.x, run.origin.y - host.origin.y), host.up));
          if (both > 0.2f * em && runOff < 0.05f * em) overlaps = true;
          const float after = s0 - span.to, before = span.from - s1;
          if ((after > -0.35f * em && after < 0.6f * em) || (before > -0.35f * em && before < 0.6f * em)) touches = true;
          away = std::min(away, std::max({0.0f, after, before}));
        }
        if (overlaps || !touches) continue;
        // Of two pieces of one line, it is of the one it stands closest to.
        if (off > bestOff - 0.01f * em && away >= bestAway) continue;
        // Not to another index, on the far side of the letter that both are beside.
        if (off < 0.12f * em + 0.05f &&
            parted(model, host.origin, host.dir, host.up, em, s0 > 0 ? host.x1 : s1, s0 > 0 ? s0 : 0))
          continue;
        bestHost = static_cast<int>(hi);
        bestOff = off;
        bestAway = away;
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

  // One part of a paragraph that the person set stands in one column, how
  // wide a space of it may be: the pieces of a line, each with its indices
  // now, come together.
  std::vector<size_t> pieces;
  for (size_t i = 0; i < model.lines.size(); i++)
    if (!model.lines[i].runs.empty() && markIn(model.lines[i]).first != 0) pieces.push_back(i);
  auto along = [&](size_t i) { return dot(model.lines[i].origin, model.lines[i].dir); };
  std::sort(pieces.begin(), pieces.end(), [&](size_t a, size_t b) {
    const auto ma = markIn(model.lines[a]), mb = markIn(model.lines[b]);
    return ma != mb ? ma < mb : along(a) != along(b) ? along(a) < along(b) : a < b;
  });
  for (size_t k = 0; k < pieces.size(); k++) {
    Line& host = model.lines[pieces[k]];
    if (host.runs.empty()) continue;
    for (size_t j = k + 1; j < pieces.size(); j++) {
      Line& next = model.lines[pieces[j]];
      if (next.runs.empty()) continue;
      if (markIn(next) != markIn(host)) break;
      const float em = std::max(host.em, next.em);
      const fz_point d = fz_make_point(next.origin.x - host.origin.x, next.origin.y - host.origin.y);
      const float start = dot(d, host.dir);
      if (dot(host.dir, next.dir) < 0.9995f || std::fabs(dot(d, host.up)) >= 0.12f * em + 0.05f ||
          start - host.x1 <= -0.35f * em || lockedOf(host) != lockedOf(next) ||
          parted(model, host.origin, host.dir, host.up, em, host.x1, start))
        continue;
      host.x1 = std::max(host.x1, start + next.x1);
      host.em = em;
      host.runs.insert(host.runs.end(), next.runs.begin(), next.runs.end());
      next.runs.clear();
      into[pieces[j]] = static_cast<int>(pieces[k]);
    }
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
  // The largest letters near a baseline and not on it: over an index, under
  // an exponent.
  std::vector<float> beside(keys.empty() ? 0 : static_cast<size_t>(baseline.back()) + 1, 0);
  {
    struct Base {
      long angle = 0;
      float across = 0, em = 0;
    };
    std::vector<Base> bases(beside.size());
    float largest = 0;
    for (size_t i = 0; i < keys.size(); i++) {
      Base& base = bases[static_cast<size_t>(baseline[i])];
      base = {std::lround(keys[i].angle * 100), keys[i].across, std::max(base.em, model.runs[static_cast<size_t>(keys[i].index)].em)};
      largest = std::max(largest, base.em);
    }
    for (size_t a = 0; a < bases.size(); a++)
      for (int step : {-1, 1})
        for (size_t b = a + static_cast<size_t>(step); b < bases.size() && bases[b].angle == bases[a].angle; b += static_cast<size_t>(step)) {
          const float off = std::fabs(bases[b].across - bases[a].across);
          if (off > 0.75f * largest) break;
          if (off <= 0.75f * bases[b].em) beside[a] = std::max(beside[a], bases[b].em);
        }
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

  std::vector<int> on;  // the baseline of each line
  for (size_t ki = 0; ki < keys.size(); ki++) {
    const Key& k = keys[ki];
    Run& run = model.runs[k.index];
    Line* line = model.lines.empty() ? nullptr : &model.lines.back();
    // The text of a paragraph the person set is no line with other text, nor
    // with its own in the next column, not even where the two touch or stand
    // one over the other.
    auto same = [&](const Line& one) {
      const Mark& mark = model.runs[one.runs.back()].mark;
      return mark.id == run.mark.id && (mark.id == 0 || mark.part == run.mark.part);
    };
    if (line && !same(*line)) {
      line = nullptr;
      for (size_t i = model.lines.size(); i-- > 0 && on[i] == baseline[order[ki]] && !line;)
        if (same(model.lines[i])) line = &model.lines[i];
    }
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
      if (joins && run.mark.id == 0 && gap > 0.5f * em && gutter(model, line->origin, line->dir, line->up, em, line->x1, start))
        joins = false;
      if (joins && beside[static_cast<size_t>(baseline[order[ki]])] > 1.1f * em &&
          parted(model, line->origin, line->dir, line->up, em, line->x1, start))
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
      on.push_back(baseline[order[ki]]);
    }
    const fz_point d = fz_make_point(run.origin.x - line->origin.x, run.origin.y - line->origin.y);
    const float start = dot(d, line->dir);
    line->x1 = std::max(line->x1, start + run.width * run.sx);
    line->em = std::max(line->em, run.em);
    line->runs.push_back(k.index);
    run.line = static_cast<int>(line - model.lines.data());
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

  // The person's paragraph it belongs to is the one most of its letters name.
  for (Line& line : model.lines) {
    std::map<int, int> letters;
    int all = 0;
    for (int ri : line.runs) {
      letters[model.runs[ri].mark.id] += model.runs[ri].glyphs;
      all += model.runs[ri].glyphs;
    }
    for (int ri : line.runs) {
      const Mark& mark = model.runs[ri].mark;
      if (mark.id != 0 && letters[mark.id] * 2 > all) {
        line.mark = mark;
        break;
      }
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

// The width of the first word of a line, to tell whether the line before it
// could have taken it.
float firstWord(const Line& line) {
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
}

char32_t lower(char32_t ch) { return (ch >= U'A' && ch <= U'Z') ? ch + 32 : ch; }
bool letter(char32_t ch) {
  return (ch >= U'a' && ch <= U'z') || (ch >= U'A' && ch <= U'Z') || (ch >= 0xC0 && ch < 0x2000 && ch != 0xD7 && ch != 0xF7);
}
bool hyphen(char32_t ch) { return isHyphen(ch); }

// A hyphen a word is written with: the plain one, and the two Unicode has
// for it (many journal fonts say U+2010).
bool dash(char32_t ch) { return ch == U'-' || ch == 0x2010 || ch == 0x2011; }

// Words of the page, to tell a hyphen that belongs to its word from one a
// line break put there.
void collectWords(PageModel& model) {
  for (const Line& line : model.lines) wordsIn(line.text, model.words);
}

float pitchOf(const Line& a, const Line& b) {
  return -dot(fz_make_point(b.origin.x - a.origin.x, b.origin.y - a.origin.y), a.up);
}

// Paragraphs whose lines name them (see Mark): the person said which lines
// they are and how wide, so nothing is read off the page but where they
// stand. A line that was since taken elsewhere is a line like any other.
std::vector<Para> markedParas(PageModel& model) {
  std::map<std::pair<int, int>, std::vector<int>> named;
  std::map<int, std::set<int>> blocks;  // of a paragraph that runs through linked ones: those that are here
  auto ours = [](const Line& line) {
    return line.mark.id != 0 && line.editable && !line.text.empty() && std::fabs(line.dir.y) < 0.02f && line.dir.x > 0;
  };
  for (const Line& line : model.lines)
    if (ours(line) && line.mark.linked) blocks[line.mark.id].insert(line.mark.part / kBlockParts);
  for (size_t i = 0; i < model.lines.size(); i++) {
    const Line& line = model.lines[i];
    if (!ours(line)) continue;
    // Where one between two others is not here, the text is in two.
    int first = 0;
    if (line.mark.linked)
      for (first = line.mark.part / kBlockParts; blocks[line.mark.id].count(first - 1) > 0;) first--;
    named[{line.mark.id, first}].push_back(static_cast<int>(i));
  }
  std::vector<Para> out;
  for (auto& entry : named) {
    std::vector<int>& lines = entry.second;
    std::stable_sort(lines.begin(), lines.end(), [&](int a, int b) {
      const Line& la = model.lines[a];
      const Line& lb = model.lines[b];
      if (la.mark.part != lb.mark.part) return la.mark.part < lb.mark.part;
      return la.origin.y < lb.origin.y;
    });
    Para para;
    for (size_t i = 0; i < lines.size(); i++) {
      const Line& line = model.lines[lines[i]];
      const float indent = line.mark.part == 0 && para.lines.empty() ? line.mark.indent : 0;
      if (para.lines.empty()) {
        para.parts.push_back({0, startOf(line) - indent, startOf(line) - indent + line.mark.width});
        para.mark = line.mark;
        para.lines.push_back(lines[i]);
        continue;
      }
      const Line& before = model.lines[para.lines.back()];
      const float pitch = pitchOf(before, line);
      Para::Part& part = para.parts.back();
      const bool second = static_cast<int>(para.lines.size()) == part.from + 1;
      // Right under the line before it, in the same column: it goes on there.
      // Tall signs (a fraction, a root) keep two lines further apart.
      const auto tall = [](const Line& one) {
        const fz_rect box = fz_rect_from_quad(one.quad);
        return std::max(0.0f, box.y1 - box.y0 - 1.3f * one.em);
      };
      if (otherBlock(before.mark, line.mark)) {
        // The next block it runs on in stands wherever the person put it.
        para.parts.push_back({static_cast<int>(para.lines.size()), startOf(line), startOf(line) + line.mark.width, true});
        para.lines.push_back(lines[i]);
        continue;
      }
      const bool under = pitch > 0.5f * before.mark.leading - 0.5f &&
                         pitch < 1.6f * before.mark.leading + 0.5f + tall(before) + tall(line) &&
                         (std::fabs(startOf(line) - part.left) < 1.2f * line.em ||
                          (second && std::fabs(startOf(line) - startOf(before)) < 1.2f * line.em));
      if (under) {
        // Its lines say best where they start: the first may not be there any more.
        if (second) part.left = startOf(line), part.right = part.left + line.mark.width;
        para.lines.push_back(lines[i]);
      } else if (line.mark.part > before.mark.part && pitch < 0.3f * line.em &&
                 startOf(line) > part.left + 0.5f * before.mark.width) {
        // At the head of the column to the right (which it may reach into).
        para.parts.push_back({static_cast<int>(para.lines.size()), startOf(line), startOf(line) + line.mark.width});
        para.lines.push_back(lines[i]);
      } else {
        break;
      }
    }
    const Line& last = model.lines[para.lines.back()];
    para.left = para.parts.back().left;
    para.right = para.parts.back().right;
    para.leading = last.mark.leading;
    para.justified = last.mark.justified;
    para.edge = para.right;
    para.inner = para.left;
    para.flushColumn = para.justified;
    for (size_t k = 0; k < para.lines.size(); k++) {
      Line& line = model.lines[para.lines[k]];
      const float right = para.parts[static_cast<size_t>(para.partOf(static_cast<int>(k)))].right;
      line.flushRight = para.justified && k + 1 < para.lines.size() &&
                        std::fabs(startOf(line) + line.x1 - right) <= 0.02f * line.em + 0.5f;
    }
    out.push_back(std::move(para));
  }
  return out;
}

// The number or the sign of an item of a list: "1." "(a)" "iv)" "•". Where
// the text after it starts, and 0 when a line starts with none.
struct Label {
  size_t end = 0;
  char32_t sign = 0;   // of a list without numbers
  char32_t close = 0;
  std::u32string count;
};

Label labelOf(const std::u32string& t) {
  Label out;
  size_t i = t.find_first_not_of(U' ');
  if (i == std::u32string::npos) return out;
  const char32_t ch = t[i];
  auto ends = [&](size_t at) { return at >= t.size() || t[at] == U' '; };
  if (ch == 0x2022 || ch == 0x2013 || ch == 0x2014 || ch == U'-' || ch == U'*' || ch == 0x25E6 || ch == 0x25AA ||
      ch == 0x25CF || ch == 0x25CB || ch == 0x25A0 || ch == 0xB7 || (ch >= 0xF000 && ch <= 0xF0FF)) {
    if (ends(i + 1)) out.end = i + 1, out.sign = ch;
    return out;
  }
  if (ch == U'(' || ch == U'[') i++;
  const size_t from = i;
  while (i < t.size() && i - from < 4 &&
         ((t[i] >= U'0' && t[i] <= U'9') || (t[i] >= U'a' && t[i] <= U'z') || (t[i] >= U'A' && t[i] <= U'Z')))
    i++;
  if (i == from || i >= t.size() || (t[i] != U'.' && t[i] != U')' && t[i] != U']') || !ends(i + 1)) return out;
  out.count = t.substr(from, i - from);
  out.close = t[i];
  out.end = i + 1;
  return out;
}

// Whether the one is the label after the other in a list.
bool follows(const Label& a, const Label& b) {
  if (a.end == 0 || b.end == 0) return false;
  if (a.sign != 0 || b.sign != 0) return a.sign == b.sign;
  if (a.close != b.close) return false;
  auto figures = [](const std::u32string& s) {
    int n = 0;
    for (char32_t ch : s) {
      if (ch < U'0' || ch > U'9') return -1;
      n = n * 10 + static_cast<int>(ch - U'0');
    }
    return n;
  };
  auto roman = [](const std::u32string& s) {
    int n = 0, before = 0;
    for (size_t i = s.size(); i-- > 0;) {
      const char32_t ch = s[i] >= U'a' ? s[i] - 32 : s[i];
      const int v = ch == U'I' ? 1 : ch == U'V' ? 5 : ch == U'X' ? 10 : ch == U'L' ? 50 : ch == U'C' ? 100 : 0;
      if (v == 0) return -1;
      n += v < before ? -v : v;
      before = std::max(before, v);
    }
    return n;
  };
  if (figures(a.count) >= 0) return figures(b.count) == figures(a.count) + 1;
  if (a.count.size() == 1 && b.count.size() == 1 && b.count[0] == a.count[0] + 1) return true;
  return roman(a.count) > 0 && roman(b.count) == roman(a.count) + 1;
}

// Whether a line is the label of an item and nothing else, and whether it
// stands right before another line.
bool onlyLabel(const Line& line) {
  if (line.text.size() > 8) return false;
  const Label label = labelOf(line.text);
  return label.end > 0 && line.text.find_first_not_of(U' ', label.end) == std::u32string::npos;
}
bool rightBefore(const Line& label, const Line& line) {
  if (&label == &line || label.sheet != line.sheet || dot(label.dir, line.dir) < 0.9995f) return false;
  const float gap = startOf(line) - startOf(label) - label.x1;
  return gap >= 0 && gap <= 5.0f * line.em && std::fabs(pitchOf(label, line)) <= 0.3f * line.em;
}

// Whether the label of an item stands before a line, as a piece by itself.
bool labelBefore(const PageModel& model, const Line& line) {
  return std::any_of(model.lines.begin(), model.lines.end(),
                     [&](const Line& one) { return rightBefore(one, line) && onlyLabel(one); });
}
// Whether a line is such a label: it reads on to the text beside it, and not
// from the line over it or to the one under it.
bool labelAlone(const PageModel& model, const Line& line) {
  return onlyLabel(line) && std::any_of(model.lines.begin(), model.lines.end(), [&](const Line& one) {
           return rightBefore(line, one) && !blank(one);
         });
}

// Which lines read on from one to the next.
// Whether two lines, one over the other, are cells of two rows of a table and
// not running text: a rule as wide as more than the upper one is drawn between
// them, or each has figures of its own beside it, on its baseline.
bool rowsOfTable(const PageModel& model, const Line& a, const Line& b, bool flush) {
  if (!upright(a) || !upright(b)) return false;
  const float start = startOf(a), end = start + a.x1;
  for (const PathInfo& path : model.paths) {
    if (path.box.y1 - path.box.y0 > 2.0f || path.box.x0 > start + 0.5f * a.em || path.box.x1 < end + a.em) continue;
    const float y = 0.5f * (path.box.y0 + path.box.y1);
    if (y > a.origin.y + 0.27f * a.em && y < b.origin.y - 0.6f * b.em) return true;
  }
  if (flush) return false;  // set to its margin, beside a column of something else
  auto figures = [&](const Line& line) {
    const float right = startOf(line) + line.x1;
    const Line* beside = nullptr;
    for (const Line& other : model.lines) {
      if (&other == &line || !upright(other) || other.text.empty()) continue;
      if (std::fabs(other.origin.y - line.origin.y) > 0.1f * line.em || startOf(other) < right + 0.5f * line.em) continue;
      if (!beside || startOf(other) < startOf(*beside)) beside = &other;
    }
    if (!beside) return false;
    // A figure, an amount, a dash: digits, and hardly any letters.
    int digits = 0, letters = 0;
    for (char32_t ch : beside->text) {
      digits += ch >= U'0' && ch <= U'9' ? 1 : 0;
      letters += letter(ch) || isCjk(ch) ? 1 : 0;
    }
    return letters <= 2 && (digits > 0 || beside->text.size() <= 2);
  };
  return figures(a) && figures(b);
}

void buildParas(PageModel& model) {
  collectWords(model);
  std::vector<Para> marked = markedParas(model);
  std::vector<int> taken(model.lines.size(), -1);  // the marked paragraph a line is of
  for (size_t i = 0; i < marked.size(); i++)
    for (int li : marked[i].lines) taken[static_cast<size_t>(li)] = static_cast<int>(i);

  // The right edge of the page's text, for a line that stands alone.
  std::map<long, float> pageRight;
  for (const Line& line : model.lines) {
    const long way = std::lround(std::atan2(line.dir.y, line.dir.x) * 100);
    const float end = startOf(line) + line.x1;
    auto found = pageRight.find(way);
    if (found == pageRight.end() || end > found->second) pageRight[way] = end;
  }
  struct Made {
    Para para;
    bool gone = false;
  };
  std::vector<Made> made;
  std::vector<int> order(model.lines.size(), 0);  // block after block, as the paragraphs are listed
  int counted = 0;
  for (const Block& whole : model.blocks) {
    // The lines of the person's own paragraphs are read already, and say
    // nothing of the edges of the text around them.
    Block block;
    std::vector<char> cut;  // whether one of theirs stands before this line
    bool between = false;
    for (int li : whole.lines) {
      order[static_cast<size_t>(li)] = counted++;
      if (taken[static_cast<size_t>(li)] >= 0) {
        between = true;
        continue;
      }
      block.lines.push_back(li);
      cut.push_back(between);
      between = false;
    }
    // The edges are those of the lines of one size that follow each other: a
    // running head over a column, a size smaller and as wide as the page, is
    // in the column's block and says nothing of how wide the column is.
    std::vector<float> rights(block.lines.size(), 0), lefts(block.lines.size(), 0);
    std::vector<char> lone(block.lines.size(), 0);
    // A list set with its first lines out and the rest in (references, a
    // glossary): most lines start at the inner place, several at the outer.
    // 2: those have numbers or marks.
    std::vector<char> hanging(block.lines.size(), 0);
    std::vector<float> places(block.lines.size(), 0);  // that inner place
    auto labelled = [](const Line& line) {
      const size_t end = labelOf(line.text).end;
      return end > 0 && end < line.text.size();
    };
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
      // There each line set out starts an item, and the line over it ends
      // one. Where most of them follow a full line they go on from it: they
      // are text, over or under a list that is set in.
      int on = 0, signs = 0, bare = 0;
      for (size_t i = from; i < to; i++) {
        const Line& b = model.lines[block.lines[i]];
        if (startOf(b) - l >= 0.375f * b.em) continue;
        const Line& a = model.lines[block.lines[i > from ? i - 1 : i]];
        if (labelled(b)) signs++;
        else if (i > from && (a.flushRight || startOf(a) + a.x1 + 0.25f * a.em + firstWord(b) > r)) on++;
        else bare++;
      }
      const bool hang = outer >= 2 && inner > outer && innerAt > l + 0.5f * model.lines[block.lines[from]].em && 2 * on <= outer;
      // A line with nothing but the labels of items around it (the end of a
      // text, right over its list) stands alone as well.
      size_t labels = 0;
      for (size_t i = from; i < to; i++) labels += labelAlone(model, model.lines[block.lines[i]]) ? 1 : 0;
      for (size_t i = from; i < to; i++) {
        rights[i] = r, lefts[i] = l, places[i] = innerAt;
        hanging[i] = !hang ? 0 : signs > 0 && 2 * bare <= signs ? 2 : 1;
        lone[i] = to - from == 1 || (to - from == labels + 1 && !labelAlone(model, model.lines[block.lines[i]]));
      }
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
    auto pageEdge = [&](const Line& line) { return pageRight[std::lround(std::atan2(line.dir.y, line.dir.x) * 100)]; };
    const size_t firstMade = made.size();
    size_t k = 0;
    while (k < block.lines.size()) {
      Para para;
      right = rights[k];
      left = lefts[k];
      para.right = right;
      if (lone[k]) para.right = std::max(right, pageEdge(model.lines[block.lines[k]]));
      para.lines.push_back(block.lines[k]);
      size_t j = k;
      while (j + 1 < block.lines.size()) {
        const Line& a = model.lines[block.lines[j]];
        const Line& b = model.lines[block.lines[j + 1]];
        if (cut[j + 1] || !wrappable(a) || !wrappable(b)) break;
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
          if (j + 2 < block.lines.size() && !cut[j + 2])
            kept = std::fabs(pitchOf(b, model.lines[block.lines[j + 2]]) - pitch) < 0.08f * pitch;
          if (!kept && j > 0 && !cut[j])
            kept = std::fabs(pitchOf(model.lines[block.lines[j - 1]], a) - pitch) < 0.08f * pitch;
          if (!kept) break;
        }
        const bool cjkJoin = isCjk(a.text.back()) && isCjk(b.text.front());
        const float space = cjkJoin ? 0 : 0.25f * a.em;
        if (std::fabs(a.em - b.em) > 0.03f * a.em) break;
        // In such a list a line set out starts the next item (but the second
        // line of a text that is set in may stand there too), and no item's
        // text goes on further out than it stands.
        const Line& top = model.lines[para.lines.front()];
        const bool later = hanging[j] && startOf(a) > places[j] - 0.4f * a.em && (hanging[j] == 1 || j > k || labelled(b));
        if (startOf(b) < startOf(a) - 0.5f * a.em && (later || (j > k && (labelled(top) || labelBefore(model, top))))) break;
        // The numbered lines of a listing: "7: ..." under "6: ...".
        if (numbered(a) && numbered(b)) break;
        // The next item of a list.
        if (labelled(b) && follows(labelOf(top.text), labelOf(b.text))) break;
        if (labelBefore(model, b) || labelAlone(model, a) || labelAlone(model, b)) break;
        // A line set to the margin carries on. So does a ragged one that is
        // plainly prose and could not have taken the next word.
        // A first line may be set out with a number or a mark before it,
        // the lines after it starting further in.
        // Two lines set to the middle are no such pair, unless the second
        // stands where the second lines of a list's items do.
        const bool second = hanging[j] && j == k && std::fabs(startOf(b) - places[j]) < 0.4f * b.em;
        const bool centred = !second && std::fabs(startOf(b) - startOf(a)) > 0.5f * a.em &&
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
        if (rowsOfTable(model, a, b, flush)) break;
        // Prose has words. The pieces of a formula, set one over the other
        // and by chance as wide as each other, have letters and signs.
        if (!wordy(a)) break;
        // A first line set in from the lines around it starts a paragraph,
        // unless the line before begins with an item's number or mark and
        // this one hangs under its text, or it is the second line of an item
        // whose first is set out.
        if (j + 2 < block.lines.size() && !cut[j + 2] && !(hangs && labelled(a)) && !second && hanging[j] != 1) {
          // So does one that is set in from the line after it, where the
          // lines before it stand further in than both (the end of an item).
          const Line& c = model.lines[block.lines[j + 2]];
          const bool deep = j > k && std::fabs(startOf(model.lines[block.lines[j - 1]]) - startOf(a)) < 0.5f * a.em &&
                            startOf(b) < startOf(a) - 0.5f * b.em;
          if ((deep || startOf(b) > startOf(a) + 0.5f * b.em) && startOf(b) > startOf(c) + 0.5f * b.em) break;
        }
        para.lines.push_back(block.lines[j + 1]);
        j++;
      }
      const Line& head = model.lines[para.lines.front()];
      para.wraps = wrappable(head);
      if (para.wraps && para.lines.size() == 1) {
        // The cell of a table grows at its end, not into the row under it.
        const auto row = [&](size_t up, size_t down) {
          const Line &a = model.lines[block.lines[up]], &b = model.lines[block.lines[down]];
          return pitchOf(a, b) > 0.6f * a.em && rowsOfTable(model, a, b, false) && !a.flushRight;
        };
        if ((k > 0 && row(k - 1, k)) || (k + 1 < block.lines.size() && row(k, k + 1))) para.wraps = false;
      }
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
      para.edge = right;
      para.inner = left;
      para.flushColumn = blockJustified;
      para.lone = lone[k] != 0;
      para.parts = {{0, para.left, para.right}};
      Made one;
      one.para = std::move(para);
      made.push_back(std::move(one));
      k = j + 1;
    }
    // The items of a list that are a line each do not say how wide their text
    // may get.
    bool several = false;
    for (size_t i = firstMade; i < made.size(); i++) several = several || made[i].para.lines.size() > 1;
    for (size_t i = firstMade; i < made.size() && !several; i++) {
      Para& para = made[i].para;
      const Line& only = model.lines[para.lines.front()];
      if (para.lone || !(labelled(only) || labelBefore(model, only))) continue;
      para.lone = true;
      para.right = para.parts.front().right = std::max(para.right, pageEdge(only));
    }
  }
  for (const Made& one : made)
    if (one.para.lines.size() >= 2) {
      const Line& head = model.lines[one.para.lines[0]];
      const Line& second = model.lines[one.para.lines[1]];
      model.setsIn = model.setsIn || (startOf(head) > startOf(second) + 0.5f * head.em &&
                                      startOf(head) < startOf(second) + 4.0f * head.em);
    }
  for (Para& para : marked) {
    Made one;
    one.para = std::move(para);
    made.push_back(std::move(one));
  }
  std::stable_sort(made.begin(), made.end(), [&](const Made& a, const Made& b) {
    return order[static_cast<size_t>(a.para.lines.front())] < order[static_cast<size_t>(b.para.lines.front())];
  });

  // A paragraph cut by the foot of its column goes on at the head of the
  // next one: its last line is full, nothing of the running text stands
  // under it, and the column to its right starts with a line that is not
  // set in. The two are one paragraph, so a change flows from one column
  // into the other.
  for (size_t ai = 0; ai < made.size(); ai++) {
    Made& A = made[ai];
    while (!A.gone && A.para.wraps && A.para.mark.id == 0) {
      const Line& foot = model.lines[A.para.lines.back()];
      int best = -1;
      for (size_t bi = 0; bi < made.size(); bi++) {
        const Made& B = made[bi];
        if (bi == ai || B.gone || !B.para.wraps || B.para.mark.id != 0) continue;
        const Line& head = model.lines[B.para.lines.front()];
        if (!upright(foot) || !upright(head) || !sameSize(foot, head)) continue;
        const float aWidth = A.para.edge - A.para.inner, bWidth = B.para.edge - B.para.inner;
        if (B.para.parts.size() == 1 && (bWidth < 0.6f * aWidth || bWidth > 1.6f * aWidth)) continue;  // a column like it
        if (startOf(head) < A.para.edge + 0.3f * foot.em) continue;           // to the right of it
        if (head.origin.y > foot.origin.y - 0.5f * A.para.leading) continue;  // and higher on the page
        if (best >= 0 && startOf(model.lines[made[static_cast<size_t>(best)].para.lines.front()]) <= startOf(head)) continue;
        best = static_cast<int>(bi);
      }
      if (best < 0) break;
      Made& B = made[static_cast<size_t>(best)];
      const Line& head = model.lines[B.para.lines.front()];
      const float aLeft = std::min(A.para.inner, startOf(foot)), aRight = A.para.edge;
      const float bLeft = B.para.parts.front().left;
      const bool longer = B.para.parts.size() > 1;
      const float bRight = longer ? B.para.parts.front().right : B.para.edge;
      const float by = A.para.flushColumn && B.para.flushColumn ? bRight - aRight : (longer ? bLeft : B.para.inner) - A.para.inner;
      bool reaches = false;
      if (!goesOn(model, A.para, model, B.para, model.setsIn, by, &reaches)) break;
      // Nothing of the running text under the one, or over the other, in its
      // own column: a line as wide as both columns is of neither.
      bool alone = true;
      std::set<int> mine(A.para.lines.begin(), A.para.lines.end());
      mine.insert(B.para.lines.begin(), B.para.lines.end());
      for (size_t li = 0; li < model.lines.size() && alone; li++) {
        const Line& line = model.lines[li];
        if (mine.count(static_cast<int>(li)) || !upright(line) || !sameSize(foot, line) || line.text.empty()) continue;
        const float from = startOf(line), to = from + line.x1;
        const bool inA = std::min(to, aRight) - std::max(from, aLeft) > 1.0f;
        const bool inB = std::min(to, bRight) - std::max(from, bLeft) > 1.0f;
        if (inA && inB) continue;
        if (inA && line.origin.y > foot.origin.y + 0.3f * foot.em) alone = false;
        if (inB && line.origin.y < head.origin.y - 0.3f * head.em) alone = false;
      }
      if (!alone) break;
      carryOn(model, A.para, B.para, by, reaches);
      B.gone = true;
    }
  }

  for (Made& one : made) {
    if (one.gone) continue;
    readThrough(model, one.para);
    const int index = static_cast<int>(model.paras.size());
    for (int li : one.para.lines) model.lines[li].para = index;
    model.paras.push_back(std::move(one.para));
  }

  // A line by itself does not say how far under it a second one would stand;
  // the paragraphs set in its size do.
  std::map<long, float> usual;
  for (Para& para : model.paras) {
    if (para.lines.size() != 1 || para.mark.id != 0) continue;
    const Line& line = model.lines[para.lines.front()];
    const auto known = usual.find(std::lround(line.em * 100));
    if (known == usual.end()) {
      std::vector<float> theirs;
      for (const Para& other : model.paras)
        if (other.lines.size() >= 2 && other.wraps && other.mark.id == 0 && sameSize(line, model.lines[other.lines.front()]))
          theirs.push_back(other.leading);
      usual[std::lround(line.em * 100)] = median(theirs);
    }
    const float leading = usual[std::lround(line.em * 100)];
    if (leading > 0) para.leading = leading;
  }
}

}  // namespace

void wordsIn(const std::u32string& text, std::set<std::u32string>& words) {
  std::u32string word;
  for (size_t i = 0; i <= text.size(); i++) {
    const char32_t ch = i < text.size() ? text[i] : U' ';
    const bool inner = dash(ch) && !word.empty() && i + 1 < text.size() && letter(text[i + 1]);
    if (letter(ch)) {
      word += lower(ch);
    } else if (inner) {
      word += U'-';
    } else {
      if (word.size() > 2) words.insert(word);
      word.clear();
    }
  }
}

bool isCjk(char32_t ch) {
  return (ch >= 0x2E80 && ch <= 0x9FFF) || (ch >= 0xAC00 && ch <= 0xD7AF) || (ch >= 0xF900 && ch <= 0xFAFF) ||
         (ch >= 0xFF00 && ch <= 0xFFEF) || (ch >= 0x20000 && ch <= 0x3FFFF);
}

bool isHyphen(char32_t ch) { return ch == U'-' || ch == 0xAD || ch == 0x2010; }

bool isGlue(const LineAtom& atom) {
  return atom.kind == LineAtom::Gap || atom.kind == LineAtom::XGap ||
         (atom.kind == LineAtom::G && atom.text == U" ");
}

float startOf(const Line& line) { return dot(line.origin, line.dir); }
bool upright(const Line& line) { return line.dir.x > 0.999f && line.up.y < -0.999f; }
bool sameSize(const Line& a, const Line& b) { return std::fabs(a.em - b.em) <= 0.03f * a.em; }
bool blank(const Line& line) { return line.text.find_first_not_of(U' ') == std::u32string::npos; }

void readThrough(const PageModel& model, Para& para) {
  para.text.clear();
  para.at.clear();
  para.len.clear();
  para.join.clear();
  para.guess.clear();
  for (size_t i = 0; i < para.lines.size(); i++) {
    const Line& line = model.lines[para.lines[i]];
    uint8_t join = 0, guess = 0;
    size_t shown = line.text.size();
    if (i + 1 < para.lines.size()) {
      const Line& next = model.lines[para.lines[i + 1]];
      const char32_t last = line.text.back(), first = next.text.front();
      const LineAtom& end = line.atoms.back();
      const int said = end.run >= 0 ? model.runs[static_cast<size_t>(end.run)].mark.ends : 0;
      const char32_t before = line.text.size() > 1 ? line.text[line.text.size() - 2] : U' ';
      join = 1;
      if (last == U' ' || first == U' ' || (isCjk(last) && isCjk(first)) || said == 2) {
        join = 3;
      } else if (said == 1 && hyphen(last) && end.kind == LineAtom::G && end.text.size() == 1) {
        join = 2;
        shown--;
      } else if (hyphen(last) && line.text.size() > 2 && letter(line.text[line.text.size() - 2]) &&
                 !(first >= U'a' && first <= U'z') && letter(first)) {
        // "no-" / "U-turn": the hyphen is the word's own.
        join = 3;
      } else if (hyphen(last) && line.text.size() > 2 && letter(line.text[line.text.size() - 2]) &&
                 first >= U'a' && first <= U'z' && line.atoms.back().kind == LineAtom::G &&
                 line.atoms.back().text.size() == 1) {
        // "for-" / "mation": one word, unless the page, or one near it,
        // writes it with the hyphen somewhere else.
        std::u32string tail, headWord;
        for (size_t c = line.text.size() - 1; c-- > 0 && (letter(line.text[c]) || dash(line.text[c]));)
          tail.insert(tail.begin(), dash(line.text[c]) ? U'-' : lower(line.text[c]));
        for (size_t c = 0; c < next.text.size() && (letter(next.text[c]) || dash(next.text[c])); c++)
          headWord += dash(next.text[c]) ? U'-' : lower(next.text[c]);
        // A word that has a hyphen already is made of several, and so is
        // its last one: "signal-to-" / "noise".
        const bool own = model.words.count(tail + U"-" + headWord) || tail.find(U'-') != std::u32string::npos;
        join = own && last != 0xAD ? 3 : 2;
        if (join == 2) {
          shown--;
          // Written as one word nowhere near, and with its hyphen nowhere
          // near: that it is one word is a guess ("time-" / "dependent" is
          // not), and a change that brings the two together says so.
          guess = last != 0xAD && !model.words.count(tail + headWord) ? 1 : 0;
        }
      } else if ((hyphen(last) || last == 0x2011 || last == 0x2013 || last == 0x2014 || last == U'/') &&
                 last != 0xAD && before != U' ' && !isCjk(before)) {
        // "1990-" / "1995", "COVID-" / "19", "12–" / "15", "and/" / "or":
        // a line ended there because nothing has to stand between.
        join = 3;
      }
    }
    para.at.push_back(static_cast<int>(para.text.size()));
    para.len.push_back(static_cast<int>(shown));
    para.join.push_back(join);
    para.guess.push_back(guess);
    para.text += line.text.substr(0, shown);
    if (join == 1) para.text += U' ';
  }
}

bool goesOn(const PageModel& ma, const Para& a, const PageModel& mb, const Para& b, bool setsIn, float by, bool* reaches) {
  if (!a.wraps || !b.wraps || a.lone) return false;
  const Line& foot = ma.lines[a.lines.back()];
  const Line& head = mb.lines[b.lines.front()];
  if (!upright(foot) || !upright(head) || foot.text.empty() || head.text.empty() || !sameSize(foot, head)) return false;
  // Running text: a column of some width, its last line of several words
  // and most of that width. The pieces of a formula are neither.
  float left = a.inner;
  for (size_t i = static_cast<size_t>(a.lastPart()); i < a.lines.size(); i++)
    left = std::min(left, startOf(ma.lines[a.lines[i]]));
  const float width = a.edge - left;
  int words = 0, signs = 0;
  for (const LineAtom& atom : foot.atoms) words += isGlue(atom) ? 1 : 0;
  for (char32_t ch : foot.text) signs += isCjk(ch) ? 1 : 0;
  words += signs / 2;  // Chinese and Japanese have no spaces to count
  if (words < 3 || width < 8.0f * foot.em || foot.x1 < 0.6f * width) return false;
  // The other column is one like it.
  const float other = b.parts.size() > 1 ? b.parts.front().right - b.parts.front().left : b.edge - b.inner;
  if (other < 0.6f * width || other > 1.6f * width) return false;
  // No item of a list, and not set in. A single line is measured from the
  // edge of its column: it is in its place where the lines before it stand
  // as far in (an item, a quotation).
  if (labelBefore(mb, head)) return false;
  const bool in = startOf(head) > b.parts.front().left + 0.5f * head.em;
  if (in && (b.lines.size() > 1 || (a.lines.size() < 2 && !labelBefore(ma, foot)) ||
             std::fabs(startOf(head) - by - startOf(foot)) > 0.5f * head.em))
    return false;
  // Full: it reaches the column's edge, or could not have taken the word the
  // next column starts with.
  const float end = startOf(foot) + foot.x1;
  const bool edge = std::fabs(end - a.edge) <= 0.02f * foot.em + 0.5f;
  const bool cjkJoin = isCjk(foot.text.back()) && isCjk(head.text.front());
  const float space = cjkJoin ? 0 : 0.25f * foot.em;
  if (!edge && !(words >= 4 && end + space + firstWord(head) > a.edge + 0.02f * foot.em)) return false;
  // A sentence that ends there may end the paragraph too, where paragraphs
  // are not set in or where the next line could be a paragraph set in.
  const char32_t lastCh = foot.text.back(), firstCh = head.text.front();
  const bool ended = lastCh == U'.' || lastCh == U'?' || lastCh == U'!' || lastCh == U':' || lastCh == 0x3002;
  if (ended && (in || !setsIn) && !(firstCh >= U'a' && firstCh <= U'z')) return false;
  if (reaches) *reaches = edge;
  return true;
}

void carryOn(PageModel& model, Para& a, const Para& next, float by, bool reaches) {
  const int from = static_cast<int>(a.lines.size());
  Para b = next;
  if (a.mark.id == 0 && b.mark.id == 0) {
    // A single line has the shape of the lines before it, or after it.
    const Line& head = model.lines[static_cast<size_t>(b.lines.front())];
    if (b.lines.size() == 1) {
      if (startOf(head) > b.left + 0.5f * head.em) b.left = b.parts.front().left = startOf(head);
      if (from > 1 && a.flushColumn && a.edge + by < b.edge - 0.5f * head.em) b.edge = a.edge + by;
    }
    if (from == 1) a.left = a.parts.front().left = b.parts.front().left - by;
  }
  if (reaches && (a.justified || b.justified || a.flushColumn)) {
    model.lines[static_cast<size_t>(a.lines.back())].flushRight = true;
    a.justified = true;
  }
  if (from < 2 || b.mark.id != 0) a.leading = b.leading;
  a.parts.back().right = a.edge;
  b.parts.front().linked = otherBlock(model.lines[static_cast<size_t>(a.lines.back())].mark, model.lines[static_cast<size_t>(b.lines.front())].mark);
  for (Para::Part part : b.parts) {
    part.from += from;
    a.parts.push_back(part);
  }
  a.parts.back().right = b.edge;
  a.lines.insert(a.lines.end(), b.lines.begin(), b.lines.end());
  a.right = b.edge;
  a.left = b.left;
  a.justified = a.justified || b.justified;
  a.edge = b.edge;
  a.inner = b.inner;
  a.flushColumn = b.flushColumn;
  a.lone = b.lone;
}

std::string numbers(std::initializer_list<float> values) {
  std::string out;
  char buffer[64];
  for (const float v : values) {
    // Seven figures are what a float holds; no exponents, which PDF does not know.
    const float size = std::fabs(v);
    const int before = size < 1.0f ? 0 : static_cast<int>(std::floor(std::log10(size))) + 1;
    std::snprintf(buffer, sizeof buffer, "%.*f", std::max(0, std::min(9, 7 - before)), static_cast<double>(v));
    std::string text = buffer;
    if (text.find('.') != std::string::npos) {
      while (text.back() == '0') text.pop_back();
      if (text.back() == '.') text.pop_back();
    }
    if (text == "-0") text = "0";
    out += text;
    out += ' ';
  }
  return out;
}

namespace {

// A name as a content stream writes it.
std::string nameText(const std::string& name) {
  std::string out = "/";
  char buffer[8];
  for (const unsigned char ch : name) {
    if (ch > ' ' && ch < 0x7F && !std::strchr("()<>[]{}/%#", ch)) {
      out += static_cast<char>(ch);
      continue;
    }
    std::snprintf(buffer, sizeof buffer, "#%02X", ch);
    out += buffer;
  }
  return out + " ";
}

std::string paintText(const Paint& paint, bool stroke) {
  std::string out;
  if (paint.kind == 's' || paint.kind == 'p') out = nameText(paint.space) + (stroke ? "CS " : "cs ");
  for (const float v : paint.v) out += numbers({v});
  switch (paint.kind) {
    case 'g': return out + (stroke ? "G\n" : "g\n");
    case 'r': return out + (stroke ? "RG\n" : "rg\n");
    case 'k': return out + (stroke ? "K\n" : "k\n");
    case 's': return paint.v.empty() ? out : out + (stroke ? "SCN\n" : "scn\n");
    default: return out + nameText(paint.pattern) + (stroke ? "SCN\n" : "scn\n");
  }
}

}  // namespace

std::string drawnAgain(const Shape& shape, const fz_matrix& place, const Paint& fill, const Paint& stroke) {
  const fz_matrix& m = shape.ctm;
  std::string out = "q " + numbers({m.a, m.b, m.c, m.d, m.e, m.f}) + "cm\n";
  const bool strokes = std::strchr("SsBb23", shape.paint) != nullptr;
  if (strokes) {
    out += paintText(stroke, true) + numbers({shape.width}) + "w " + std::to_string(shape.cap) + " J " +
           std::to_string(shape.join) + " j " + numbers({shape.miter}) + "M [ ";
    for (const float v : shape.dash) out += numbers({v});
    out += "] " + numbers({shape.phase}) + "d\n";
  }
  if (!std::strchr("Ss", shape.paint)) out += paintText(fill, false);
  for (const Shape::Step& s : changedBy(shape.steps, fz_concat(fz_concat(m, place), fz_invert_matrix(m)))) {
    for (int i = 0; i < numbersOf(s.kind); i++) out += numbers({s.v[i]});
    out += s.kind == 'r' ? "re\n" : std::string(1, s.kind) + "\n";
  }
  switch (shape.paint) {
    case '1': out += "f*"; break;
    case '2': out += "B*"; break;
    case '3': out += "b*"; break;
    default: out += shape.paint; break;
  }
  return out + " Q\n";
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
  model->sheets = {Sheet{page, 0, model->bounds, 0, model->pageCtm}};
  for (Run& run : model->runs) placeRun(run, model->pageCtm);
  buildLines(*model);
  buildBlocks(*model);
  // A word broken at a line's end: whether its hyphen is its own is told by
  // how the pages around write it, where this page does not.
  bool broken = false;
  for (const Line& line : model->lines) {
    const size_t n = line.text.size();
    broken = broken || (n > 2 && isHyphen(line.text[n - 1]) && line.text[n - 2] != U' ');
  }
  if (broken) {
    int pages = 0;
    guard([&] { pages = pdf_count_pages(ctx(), doc.pdf); });
    for (int near = std::max(0, page - kWordsNear); near <= std::min(pages - 1, page + kWordsNear); near++) {
      if (near == page) continue;
      const std::set<std::u32string>& words = wordsOfPage(doc, near);
      model->words.insert(words.begin(), words.end());
    }
  }
  buildParas(*model);
  tieRules(*model);
  // Text that runs from page to page is read many pages at a time; the ones
  // furthest from here go when there are too many.
  while (doc.models.size() >= 64) {
    auto far = doc.models.begin();
    const auto last = std::prev(doc.models.end());
    if (std::abs(last->first - page) > std::abs(far->first - page)) far = last;
    doc.models.erase(far);
  }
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

// The clips that would cut off what the change moves or makes longer, and
// what they have to be instead. A clip goes along when all that is drawn in it
// moves by the same; else it is drawn as wide and high as it takes.
static void fitClips(Doc& doc, int page, Mods& mods) {
  const std::shared_ptr<PageModel> model = modelOf(doc, page);
  if (model->clips.empty()) return;
  const fz_matrix toPage = model->pageCtm, toUser = fz_invert_matrix(toPage);
  struct Need {
    bool any = false, stays = false, mixed = false, outside = false, seen = false;
    fz_point delta{0, 0};
    fz_rect box{};  // on the page
  };
  std::vector<Need> needs(model->clips.size());
  auto inside = [](const fz_rect& a, const fz_rect& b) {
    return a.x0 >= b.x0 - 0.05f && a.y0 >= b.y0 - 0.05f && a.x1 <= b.x1 + 0.05f && a.y1 <= b.y1 + 0.05f;
  };
  // `box`: where a thing drawn in these clips is to be seen, of which it
  // showed what lay inside them. `by`: how it moved; null when it is written
  // anew. `stays`: it did not.
  auto take = [&](const std::vector<int>& clips, fz_rect box, const fz_point* by, bool stays) {
    for (int k : clips) {
      if (k < 0 || static_cast<size_t>(k) >= needs.size()) continue;
      Need& need = needs[static_cast<size_t>(k)];
      const fz_rect& clip = model->clips[static_cast<size_t>(k)];
      if (stays) {
        need.stays = true;
        continue;
      }
      if (!by) {
        need.mixed = true;
      } else {
        const bool same = std::fabs(by->x - need.delta.x) < 0.02f && std::fabs(by->y - need.delta.y) < 0.02f;
        if (need.any && !same) need.mixed = true;
        need.delta = *by;
        // No more of it shows than did.
        const fz_point d = fz_transform_vector(*by, toPage);
        box = fz_translate_rect(fz_intersect_rect(fz_translate_rect(box, -d.x, -d.y), clip), d.x, d.y);
      }
      need.any = true;
      if (fz_is_empty_rect(box)) continue;
      if (!inside(box, clip)) need.outside = true;
      need.box = need.seen ? fz_union_rect(need.box, box) : box;
      need.seen = true;
    }
  };
  // About as long as a stretch of new text can get.
  auto written = [&](const std::vector<Segment>& segments, const Run& run, fz_point at) {
    size_t codes = 0;
    for (const Segment& s : segments)
      for (const Segment::Item& item : s.items) codes += item.bytes.size();
    float em = run.em;
    for (const Segment& s : segments)
      if (s.size > 0 && std::fabs(run.size) > 1e-6f) em = std::max(em, run.em * s.size / std::fabs(run.size));
    const float wide = 1.1f * em * static_cast<float>(codes);
    const float x = at.x + run.dir.x * wide, y = at.y + run.dir.y * wide;
    const fz_rect box = fz_make_rect(std::min(at.x, x), std::min(at.y, y), std::max(at.x, x), std::max(at.y, y));
    return fz_intersect_rect(fz_expand_rect(box, 1.1f * em), model->bounds);
  };
  for (const Run& run : model->runs) {
    if (run.clips.empty()) continue;
    const auto found = mods.shows.find(run.op);
    const fz_rect box = fz_rect_from_quad(run.quad);
    if (found == mods.shows.end()) {
      if (run.glyphs > 0) take(run.clips, box, nullptr, true);
      continue;
    }
    const ShowMod& mod = found->second;
    const fz_point d = fz_transform_vector(mod.delta, toPage);
    if (!mod.remove && !mod.replace && run.glyphs > 0) {
      if (mod.move)
        take(run.clips, fz_translate_rect(box, d.x, d.y), &mod.delta, false);
      else
        take(run.clips, box, nullptr, true);
    } else if (mod.replace && !mod.segments.empty()) {
      fz_point at = run.origin;
      if (mod.move) at = fz_make_point(at.x + d.x, at.y + d.y);
      take(run.clips, written(mod.segments, run, at), nullptr, false);
    }
    for (const ShowMod::Tail& tail : mod.tails)
      take(run.clips, written(tail.segments, run, fz_transform_point(fz_make_point(0, 0), fz_concat(fz_concat(tail.tm, run.ctm), toPage))),
           nullptr, false);
  }
  for (const Drawing& drawing : model->drawings) {
    if (drawing.clips.empty()) continue;
    const auto found = mods.draws.find(drawing.op);
    const fz_rect box = fz_rect_from_quad(drawing.quad);
    if (found == mods.draws.end() || (!found->second.remove && !found->second.move && !found->second.placed)) {
      take(drawing.clips, box, nullptr, true);
    } else if (found->second.placed) {
      // Another size: what the clip hid of it shows then, rather than less.
      const fz_matrix by = fz_concat(fz_concat(toUser, found->second.place), toPage);
      take(drawing.clips, fz_rect_from_quad(fz_transform_quad(drawing.quad, by)), nullptr, false);
    } else if (found->second.move) {
      const fz_point d = fz_transform_vector(found->second.delta, toPage);
      take(drawing.clips, fz_translate_rect(box, d.x, d.y), &found->second.delta, false);
    }
  }
  for (const PathInfo& path : model->paths) {
    if (path.clips.empty()) continue;
    const auto found = mods.paths.find(path.op);
    if (found == mods.paths.end()) {
      take(path.clips, path.box, nullptr, true);
    } else if (found->second.fitted) {
      const fz_matrix by = fz_concat(fz_concat(toUser, found->second.place), toPage);
      take(path.clips, fz_expand_rect(fz_transform_rect(path.box, by), 1), nullptr, false);
    } else if (!found->second.remove) {
      const fz_point d = fz_transform_vector(found->second.delta, toPage);
      take(path.clips, fz_translate_rect(fz_expand_rect(path.box, 1), d.x, d.y), &found->second.delta, false);
    }
  }
  for (size_t k = 0; k < needs.size(); k++) {
    const Need& need = needs[k];
    if (!need.outside) continue;
    ClipMod mod;
    if (!need.stays && !need.mixed) {
      mod.moved = true;
      mod.delta = need.delta;
    } else {
      mod.quad = fz_transform_quad(fz_quad_from_rect(fz_union_rect(model->clips[k], need.box)), toUser);
    }
    mods.clips[static_cast<int>(k)] = mod;
  }
}

void rewritePage(Doc& doc, int page, const Mods& asked) {
  Mods mods = asked;
  fitClips(doc, page, mods);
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

// What each stretch of a line is set in, for a line set in more than one way:
// where it starts (counted as in caretsOf), its font, size, weight and slant.
static json fontsOf(const PageModel& model, const Line& line) {
  json out = json::array();
  const FontInfo* font = nullptr;
  float em = 0;
  int at = 0;
  for (size_t ci = 0; ci < line.text.size(); ci++) {
    const LineAtom& atom = line.atoms[static_cast<size_t>(line.charAtom[ci])];
    // A space made of a gap belongs to the words before it.
    if (atom.run >= 0 && atom.kind == LineAtom::G) {
      const Run& run = model.runs[static_cast<size_t>(atom.run)];
      if (run.font && (out.empty() || run.font.get() != font || std::fabs(run.em - em) > 0.05f)) {
        font = run.font.get();
        em = run.em;
        bool bold = false, italic = false;
        faceOf(*font, nullptr, &bold, &italic);
        out.push_back({{"from", out.empty() ? 0 : at},
                       {"font", font->baseName},
                       {"size", std::round(static_cast<double>(em) * 100.0) / 100.0},
                       {"bold", bold},
                       {"italic", italic}});
      }
    }
    at += line.text[ci] > 0xFFFF ? 2 : 1;
  }
  return out;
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
  if (para.parts.size() > 1) out["split"] = para.parts[1].from;
  // And where each of the others starts, when there are more.
  if (para.parts.size() > 2) {
    json starts = json::array();
    for (size_t p = 1; p < para.parts.size(); p++) starts.push_back(para.parts[p].from);
    out["starts"] = std::move(starts);
  }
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
      j["fonts"] = fontsOf(model, line);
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
