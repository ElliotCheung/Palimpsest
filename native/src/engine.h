// Palimpsest's PDF engine, on MuPDF. Everything here runs under one lock (see
// api.cpp): MuPDF contexts are not shared between threads, and the app calls
// in from a worker isolate.
#pragma once

#include <mupdf/fitz.h>
#include <mupdf/pdf.h>

#include <cmath>
#include <cstdint>
#include <exception>
#include <filesystem>
#include <map>
#include <memory>
#include <set>
#include <stdexcept>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

#include <nlohmann/json.hpp>

namespace palimpsest {

using json = nlohmann::json;

// An error the caller can act on: `code` is stable, the message is for people.
struct Error : std::runtime_error {
  std::string code;
  Error(std::string c, const std::string& message)
      : std::runtime_error(message), code(std::move(c)) {}
};

fz_context* ctx();

// Runs MuPDF calls and turns a MuPDF error into an Error. MuPDF reports errors
// with longjmp, so `f` holds only plain MuPDF calls and plain data; C++
// exceptions thrown inside are carried out past the fz_try safely.
template <class F>
void guard(F&& f) {
  fz_context* c = ctx();
  char message[512];
  message[0] = 0;
  int failed = 0;
  std::exception_ptr thrown;
  fz_var(failed);
  fz_try(c) {
    try {
      f();
    } catch (...) {
      thrown = std::current_exception();
    }
  }
  fz_catch(c) {
    failed = 1;
    int code = 0;
    const char* text = fz_convert_error(c, &code);
    std::snprintf(message, sizeof message, "%s", text ? text : "PDF error");
  }
  if (thrown) std::rethrow_exception(thrown);
  if (failed) throw Error("pdf", message);
}

// ---------------------------------------------------------------- text ----

std::string utf8(const std::u32string& text);
std::u32string utf32(const std::string& text);

// ---------------------------------------------------------------- fonts ---

// One font of the document, as a page uses it.
struct FontInfo {
  pdf_font_desc* desc = nullptr;  // kept
  pdf_obj* obj = nullptr;         // the font dictionary, kept; null if unknown
  std::string rawName;            // BaseFont as written (ABCDEF+Name)
  std::string baseName;           // without the subset tag
  bool type3 = false;
  bool vertical = false;
  bool embedded = false;
  bool composite = false;  // Type0

  // Unicode -> character code, for glyphs the font file really has.
  bool mapped = false;
  std::unordered_map<char32_t, uint32_t> charToCode;
  std::unordered_map<uint32_t, uint8_t> codeBytes;
  std::unordered_set<uint32_t> usedCodes;  // seen in the document's text

  ~FontInfo();
  void buildMap();
  bool encode(char32_t ch, uint32_t* code, int* nbytes);
  // Advance of a code in thousandths of the font size, and its CID.
  float width(uint32_t code, int* cid = nullptr) const;
  // Whether the file's own list of widths has this code's, and the width
  // the font program gives it (0 when it has none).
  bool listed(uint32_t code, float* fromFile = nullptr, float* fromFont = nullptr) const;
  // Before a code the document's text never used is written: puts its
  // width into the file's list, so that every reader sets the letter as
  // wide as the font draws it. Call inside an operation.
  void claim(struct Doc& doc, uint32_t code);
  std::u32string unicode(int cid) const;
};

// A font file found on this computer (see fonts.cpp).
struct FontFile {
  std::string path;
  int index = 0;
  std::string psName, family, style, full;
};

struct Donor {
  fz_font* font = nullptr;   // kept
  pdf_obj* ref = nullptr;    // the Type0 font added to the document, kept
  std::string resName;       // name it has in a page's resources
  std::string label;         // what to tell the person: the font's name
  bool exact = false;        // the same design as the font it stands in for
};

// ---------------------------------------------------------------- model ---

struct Atom {
  enum Kind : uint8_t { Glyph, Kern } kind = Glyph;
  uint32_t code = 0;
  uint8_t nbytes = 0;
  int cid = 0;
  std::u32string text;  // empty when the font does not say
  float adv = 0;        // text space: a glyph with its spacing, or a kern's move
  bool space = false;   // the one-byte code 32, which takes word spacing
};

// One show-text operator of the page (Tj, TJ, ', "), in stream order.
struct Run {
  int op = -1;
  char kind = 'j';
  std::shared_ptr<FontInfo> font;
  std::string fontRes;
  float size = 0, charSpace = 0, wordSpace = 0, scale = 1, rise = 0;
  int render = 0;
  fz_matrix tm = fz_identity, tlm = fz_identity, ctm = fz_identity;
  bool explicitPos = true;
  std::vector<Atom> atoms;
  float width = 0;  // text space
  int glyphs = 0;
  // Letter spacing the file took back with a kern after nearly every letter
  // (word spaces made of what is left). The atoms carry it as kerns, and
  // charSpace is 0; a rewrite of the run sets Tc to 0 and back to this.
  float folded = 0;
  float tail = 0;   // what the pen moves on by after the last letter; `width` is without it

  // On the page, in MuPDF's page space (points, y down).
  fz_point origin{0, 0}, dir{1, 0}, up{0, -1};
  float sx = 1;     // page points per text-space unit along the baseline
  float em = 0;     // font size on the page
  fz_quad quad{};
  int line = -1;
  const char* locked = nullptr;  // why its text cannot be edited, if so
};

// An image, form XObject or inline image drawn by the page.
struct Drawing {
  int op = -1;
  char kind = 'i';  // i image, f form, b inline image
  std::string name;
  fz_matrix ctm = fz_identity;
  fz_quad quad{};
  int width = 0, height = 0;
};

// A line, box or other shape drawn by the page itself.
struct PathInfo {
  int op = -1;
  fz_rect box{};  // on the page
};

struct LineAtom {
  enum Kind : uint8_t { G, K, Gap, XGap } kind = G;
  int run = -1;
  int atom = -1;     // index in the run, or -1 for a new atom / a gap between runs
  float w = 0;       // page points along the baseline
  std::u32string text;
};

struct Line {
  std::vector<int> runs;  // visual order
  fz_point origin{0, 0}, dir{1, 0}, up{0, -1};
  float em = 0;
  float x0 = 0, x1 = 0;   // along the baseline from origin
  fz_quad quad{};
  std::vector<LineAtom> atoms;
  std::u32string text;
  std::vector<int> charAtom;  // character -> atom
  int block = -1;
  bool editable = true;
  const char* locked = nullptr;
  bool flushRight = false;  // reaches the right edge of its block, and is not its last line
  int para = -1;
};

// Lines that read on from one to the next: text typed into one of them can
// move its words to the lines after it.
struct Para {
  std::vector<int> lines;
  std::u32string text;        // as it reads, a line break being a space or nothing
  std::vector<int> at;        // where each line's text starts in `text`
  std::vector<int> len;       // how many characters of `text` each line shows
  // How a line joins the next: 0 it is the last, 1 with a space, 2 the word
  // goes on and the hyphen at the line's end is only the break's, 3 with nothing.
  std::vector<uint8_t> join;
  float right = 0;            // the right edge, along the lines' direction
  float left = 0;             // where a line that carries on starts
  float leading = 0;          // baseline to baseline
  bool justified = false;
  bool wraps = true;          // false: each change stays in its line
  // A paragraph that goes on in the next column: its first `split` lines
  // stand in the one it starts in, whose right edge is `right0`; `right`,
  // `left` and the room under it are those of the column it ends in.
  int split = 0;
  float right0 = 0;
};

struct Block {
  std::vector<int> lines;
  fz_rect box{};
};

struct PageModel {
  int page = 0;
  int revision = 0;
  fz_matrix pageCtm = fz_identity;
  fz_rect bounds{};
  std::vector<Run> runs;
  std::vector<Drawing> drawings;
  std::vector<PathInfo> paths;
  std::vector<Line> lines;
  std::vector<Block> blocks;
  std::vector<Para> paras;
};

// ---------------------------------------------------------------- edits ---

struct Segment {
  std::string fontRes;                 // empty: the run's own font
  float size = 0;                      // text-space font size; 0: the run's own
  bool lifted = false;                 // set at `rise` and not at the run's own
  float rise = 0;
  struct Item {
    bool kern = false;
    float number = 0;   // TJ number
    std::string bytes;  // character codes
  };
  std::vector<Item> items;
};

struct ShowMod {
  bool remove = false;    // no text; the pen ends where it would have
  bool replace = false;
  std::vector<Segment> segments;
  float before = 0;       // text-space move before the text (and what follows it)
  bool move = false;      // drawn elsewhere; what follows stays
  fz_point delta{0, 0};   // PDF user space at the page's top level
  // Lines of text set after it, each at a text matrix of its own, in the
  // run's font and size; the pen then goes back to where it would have been.
  struct Tail {
    fz_matrix tm = fz_identity;
    std::vector<Segment> segments;
  };
  std::vector<Tail> tails;
};

struct DrawMod {
  bool remove = false;
  bool move = false;
  fz_point delta{0, 0};
  std::string newName;        // another XObject in its place
  bool fit = false;
  fz_matrix fitMatrix = fz_identity;  // in the image's unit square
  bool placed = false;        // moved and sized: `place` in PDF user space at the page's top level
  fz_matrix place = fz_identity;
};

struct Mods {
  std::map<int, ShowMod> shows;
  std::map<int, DrawMod> draws;
  std::map<int, fz_point> paths;  // shapes moved, in PDF user space at the page's top level
  // Content to draw after everything the page has, written in PDF user
  // space at the page's top level (a new text block, a new picture).
  std::string append;
  bool empty() const { return shows.empty() && draws.empty() && paths.empty() && append.empty(); }
};

// ---------------------------------------------------------------- doc -----

struct Doc {
  int id = 0;
  std::string path;
  pdf_document* pdf = nullptr;
  bool locked = false;        // waits for a password
  int authenticated = 0;      // MuPDF's bits: 2 user password, 4 owner password
  std::string password;
  int revision = 1;           // grows with every change
  int savedRevision = 1;
  int savedStep = 0;
  std::map<int, int> pageRevision;  // page -> revision it last changed at
  std::map<int, std::shared_ptr<PageModel>> models;
  std::map<int, fz_stext_page*> stext;
  std::map<pdf_font_desc*, std::weak_ptr<FontInfo>> fonts;
  std::map<std::string, Donor> donors;  // font file path#index -> its copy here
  int donorSeq = 0;
  bool fontsAdded = false;     // a stand-in font was put in the file this session
  bool widthsAdded = false;    // a font's list of widths grew: what MuPDF keeps of it is stale
  std::vector<std::string> fontFolders;

  ~Doc();
  void touched(int page);   // a page changed
  void touchedAll();
  int pageRev(int page) const;
};

Doc& docOf(const json& request);
int pageOf(Doc& doc, const json& request);

// content.cpp
std::shared_ptr<PageModel> modelOf(Doc& doc, int page);
void rewritePage(Doc& doc, int page, const Mods& mods);
json describeModel(Doc& doc, const PageModel& model, bool detail, bool carets = false);
bool isCjk(char32_t ch);
bool isGlue(const LineAtom& atom);
void ensureOwnResources(Doc& doc, pdf_page* page);

// edit.cpp
json editLine(Doc& doc, const json& request);
json replaceText(Doc& doc, const json& request);
json removeItems(Doc& doc, const json& request);
json moveItems(Doc& doc, const json& request);
json replaceImage(Doc& doc, const json& request);
json insertText(Doc& doc, const json& request);
json insertImage(Doc& doc, const json& request);
json placeDrawing(Doc& doc, const json& request);
int lineAt(const PageModel& model, fz_point origin);

// para.cpp
json typeText(Doc& doc, const json& request);
json styleText(Doc& doc, const json& request);
json paraJson(const PageModel& model, const Para& para);

// fonts.cpp
std::shared_ptr<FontInfo> fontInfo(Doc& doc, pdf_font_desc* desc, pdf_obj* obj);
Donor* donorFor(Doc& doc, pdf_page* page, const FontInfo& font,
                const std::u32string& needed, std::string* missing);
// A font for text that stands in for none of the file's: one named like
// `like` (a font's or a family's name), else one of its kind, that has
// `needed`.
Donor* donorLike(Doc& doc, pdf_page* page, const std::string& like, const std::u32string& needed,
                 std::string* missing);
json fontReport(Doc& doc, const json& request);
// A font of this computer by its family's name, bold or italic as asked,
// that has every character of `needed`; put in the file for `page` to use.
// Throws "no-font" or "no-glyph", in words for the person.
Donor* donorNamed(Doc& doc, pdf_page* page, const std::string& family, bool bold, bool italic,
                  const std::u32string& needed);
// What a document's font is called on this computer: its family, and
// whether it is a bold or an italic face. False when no such font is here.
bool faceOf(const FontInfo& font, std::string* family, bool* bold, bool* italic);
json fontFamilies();

// view.cpp
json pagePicture(Doc& doc, const json& request);
// A picture of a page as the file holds it, written to a file.
json exportImage(Doc& doc, const json& request);
// The picture the page's draw number `op` shows, kept for the caller to
// drop; null when that draw shows none.
fz_image* imageOfDraw(Doc& doc, int page, int op);
json pageText(Doc& doc, const json& request);
json searchText(Doc& doc, const json& request);
json selectText(Doc& doc, const json& request);
json outlineOf(Doc& doc);
json linksOf(Doc& doc, const json& request);
uint8_t* renderPage(Doc& doc, const json& request, int* width, int* height);

// forms.cpp
json widgetsOf(Doc& doc, const json& request);
json setField(Doc& doc, const json& request);

// document.cpp
json openDocument(const json& request);
json unlockDocument(Doc& doc, const json& request);
json documentInfo(Doc& doc);
// Throws "restricted" when the file is protected, was not opened with its
// owner password, and its owner did not allow `permission` (PDF_PERM_...).
void requirePermission(Doc& doc, int permission, const char* refusal);
json saveDocument(Doc& doc, const json& request);
json undoRedo(Doc& doc, bool redo);
json historyOf(Doc& doc);
void closeDocument(int id);

// Runs one change as a step the person can undo. `change` throws to give up.
template <class F>
void operation(Doc& doc, const char* title, F&& change);

// Small helpers.
// Paths cross the C interface as UTF-8, whatever the platform's own encoding.
inline std::filesystem::path pathOf(const std::string& text) {
  return std::filesystem::path(std::u8string(text.begin(), text.end()));
}
inline std::string textOf(const std::filesystem::path& path) {
  const std::u8string s = path.u8string();
  return std::string(s.begin(), s.end());
}
json quadJson(const fz_quad& q);
json rectJson(const fz_rect& r);
inline float len(fz_point p) { return std::sqrt(p.x * p.x + p.y * p.y); }
inline float dot(fz_point a, fz_point b) { return a.x * b.x + a.y * b.y; }

void beginOperation(Doc& doc, const char* title);
void endOperation(Doc& doc, bool keep);

template <class F>
void operation(Doc& doc, const char* title, F&& change) {
  beginOperation(doc, title);
  try {
    change();
  } catch (...) {
    endOperation(doc, false);
    throw;
  }
  endOperation(doc, true);
}

}  // namespace palimpsest
