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

// What text is painted with, as the page's stream said it: kept, so that a
// word that moves to another line takes its colour along.
struct Paint {
  char kind = 'g';       // g grey, r RGB, k CMYK, s a colour space of its own, p a pattern or a shading
  std::string space;     // s and p: the name of the colour space
  std::string pattern;   // p: the name of the pattern
  std::vector<float> v;  // the numbers; none right after a space was named
  bool operator==(const Paint& o) const {
    return kind == o.kind && space == o.space && pattern == o.pattern && v == o.v;
  }
};

// A paragraph as the person made it: how wide it is, how far apart its lines
// stand, where it starts and ends. A PDF holds no paragraphs, and the next
// reading would go by the look of the lines alone; so this is written into
// the page's stream around each piece of the paragraph's text
// (/Palimpsest <<...>> BDC ... EMC), where any other reader passes over it.
struct Mark {
  int id = 0;           // one number for all its lines; 0: none
  int part = 0;         // which of the columns or pages it runs over, from 0 on
  float width = 0;      // from the left edge of its lines to the right one, points on the page
  float indent = 0;     // how far in its first line starts (below 0: out)
  float leading = 0;    // baseline to baseline
  bool justified = false;
  // How its line reads on in the next one: 1 the hyphen it ends with is the
  // break's alone, 2 there is no space between the two; 0 it is not said.
  int ends = 0;
  // The column of the page it was made in: how far to the right of that
  // one's left edge its own stands, and how wide the column is (0: it is not
  // said). The page's text stays as wide as it was, whatever shape its
  // paragraphs take.
  float in = 0, column = 0;
  // Its text runs through blocks that the person linked, wherever they stand.
  // `part` counts on by kBlockParts from one block to the next, so that a
  // block may still go on in the next column by itself.
  bool linked = false;
};
inline constexpr int kBlockParts = 64;
// Whether two lines of one paragraph stand in different ones of its linked blocks.
inline bool otherBlock(const Mark& a, const Mark& b) {
  return a.linked && b.linked && a.part / kBlockParts != b.part / kBlockParts;
}
// How many pages further on the next of its blocks may stand.
inline constexpr int kBlocksNear = 6;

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
  std::shared_ptr<const Paint> fill;
  Mark mark;                     // the paragraph of the person's it is written as part of
  int sheet = 0;                 // which page, in a model of several
  std::vector<int> clips;        // the clips it is drawn inside of (PageModel::clips), on its own page
};

// An image, form XObject or inline image drawn by the page.
struct Drawing {
  int op = -1;
  char kind = 'i';  // i image, f form, b inline image
  std::string name;
  fz_matrix ctm = fz_identity;
  fz_quad quad{};
  int width = 0, height = 0;
  int sheet = 0;
  std::vector<int> clips;  // see Run
};

// How a thin rule is drawn: all it takes to draw it again, as long as its
// words are now, on this page or on another.
struct Shape {
  struct Step {
    char kind;  // m l c v y h, as the operators are called, and r for a box
    float v[6];
  };
  std::vector<Step> steps;
  char paint = 'f';             // S s f F B b, with 1 2 3 for f* B* b*
  fz_matrix ctm = fz_identity;  // its numbers to PDF user space at the page's top level
  std::shared_ptr<const Paint> fill, stroke;
  float width = 1, miter = 10, phase = 0;
  int cap = 0, join = 0;
  std::vector<float> dash;
  bool loose = true;            // nothing else is in force that a copy would lack, such as transparency
};

// A line, box or other shape drawn by the page itself.
struct PathInfo {
  int op = -1;
  fz_rect box{};  // on the page
  int sheet = 0;
  std::shared_ptr<const Shape> shape;  // of a thin one that is only drawn, and clips nothing
  // The line of text it is drawn with, where it is an underline, a line
  // through words, the bar of a root or of a fraction (along.cpp).
  int line = -1;
  std::vector<int> clips;  // see Run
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
  Mark mark;                // the person's paragraph most of it is written as part of
  int sheet = 0;            // which page, in a model of several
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
  // For a line that joins with 2: nothing near says whether the word is
  // written with that hyphen or without. It is taken for one word, and a
  // change that sets its halves side by side tells the person (kJoined).
  std::vector<uint8_t> guess;
  float right = 0;            // the right edge, along the lines' direction
  float left = 0;             // where a line that carries on starts
  float leading = 0;          // baseline to baseline
  bool justified = false;
  bool wraps = true;          // false: each change stays in its line
  // The columns it stands in, in reading order: one, or more when it is cut
  // by the foot of a column or of a page and goes on at the head of the
  // next. Which of its lines starts each, and that column's edges; `left`,
  // `right` and the room under the paragraph are those of the last.
  struct Part {
    int from = 0;
    float left = 0, right = 0;
    bool linked = false;  // a block of its own, which the person linked to the part before it
  };
  std::vector<Part> parts;
  // Whether one of the parts after `part`, up to `last`, is such a block.
  bool linkedAfter(int part, int last = 1 << 20) const {
    for (int p = part + 1; p < static_cast<int>(parts.size()) && p <= last; p++)
      if (parts[static_cast<size_t>(p)].linked) return true;
    return false;
  }
  // The number that a part has in the marks of its lines, counted from `base`.
  int numberOf(int part, int base = 0) const {
    int number = 0;
    for (int p = base + 1; p <= part; p++)
      number = p < static_cast<int>(parts.size()) && parts[static_cast<size_t>(p)].linked ? (number / kBlockParts + 1) * kBlockParts : number + 1;
    return number;
  }
  int partOf(int slot) const {
    size_t p = 0;
    while (p + 1 < parts.size() && parts[p + 1].from <= slot) p++;
    return static_cast<int>(p);
  }
  int lastPart() const { return parts.empty() ? 0 : parts.back().from; }  // its first line there
  Mark mark;                  // as the person made it, when they did
  // What the lines around it say, to tell whether it goes on in the next
  // column or overleaf: the edges of its column where it ends, whether that
  // column is set to its right edge, whether no line of its size is by it.
  float edge = 0, inner = 0;
  bool flushColumn = false, lone = false;
};

struct Block {
  std::vector<int> lines;
  fz_rect box{};
};

// How many pages either way are asked how they write a word that a line's
// end breaks on this one.
inline constexpr int kWordsNear = 6;

// A page in a model. A paragraph that runs over several pages is read and set
// in a model of all of them, laid side by side as columns are (flow.cpp).
struct Sheet {
  int page = 0;
  float dx = 0;          // what was added to the page's own x
  fz_rect bounds{};      // where the page lies in the model
  int firstLine = 0;     // the first of its lines
  fz_matrix ctm = fz_identity;  // from the page's user space to the model
};

struct PageModel {
  int page = 0;
  int revision = 0;
  fz_matrix pageCtm = fz_identity;
  fz_rect bounds{};
  std::vector<Sheet> sheets;
  std::vector<Run> runs;
  std::vector<Drawing> drawings;
  std::vector<PathInfo> paths;
  std::vector<fz_rect> clips;  // the box on the page of each clip its content sets, in order; of one page's own model
  std::vector<Line> lines;
  std::vector<Block> blocks;
  std::vector<Para> paras;
  std::set<std::u32string> words;  // its words, to tell a word's own hyphen from a line break's
  bool setsIn = false;             // a new paragraph starts further in than its other lines
  mutable std::shared_ptr<const struct Sketch> sketch;  // its running text, when flow.cpp asked (kept there)
  int pageOfRun(int run) const { return sheets[static_cast<size_t>(runs[static_cast<size_t>(run)].sheet)].page; }
};

// ---------------------------------------------------------------- edits ---

struct Segment {
  std::string fontRes;                 // empty: the run's own font
  float size = 0;                      // text-space font size; 0: the run's own
  bool lifted = false;                 // set at `rise` and not at the run's own
  float rise = 0;
  std::shared_ptr<const Paint> fill;   // null: the run's own colour
  // Text set again elsewhere just as it stood brings its spacing, its
  // stretch and the way it is drawn along; other text takes the run's.
  bool own = false;
  float charSpace = 0, wordSpace = 0, scale = 1;
  int render = 0;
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
    bool first = false;   // written before the run's own text, for a line that is read before it
    bool marked = false;  // part of the paragraph `mark` names, and not of the run's
    Mark mark;
  };
  std::vector<Tail> tails;
  bool marked = false;    // its text belongs to the paragraph `mark` names from now on
  Mark mark;
  // Whether it is drawn at a place given outright, and not where the pen is.
  bool placed() const {
    for (const Tail& tail : tails)
      if (tail.first) return true;
    return move;
  }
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

struct PathMod {
  bool remove = false;
  fz_point delta{0, 0};  // drawn elsewhere, in PDF user space at the page's top level
  bool fitted = false;   // its numbers are changed instead, by `place` in that space: its thickness stays
  fz_matrix place = fz_identity;
};

// A clip that what is drawn inside of it would be cut off by after a change.
struct ClipMod {
  bool moved = false;     // all of it moves by `delta`, and so does the clip
  fz_point delta{0, 0};   // PDF user space at the page's top level
  fz_quad quad{};         // else it is this instead, in the same space
};

struct Mods {
  std::map<int, ShowMod> shows;
  std::map<int, DrawMod> draws;
  std::map<int, PathMod> paths;
  std::map<int, ClipMod> clips;  // set by rewritePage itself
  // Content to draw after everything the page has, written in PDF user
  // space at the page's top level (a new text block, a new picture, a rule).
  std::string append;
  bool empty() const { return shows.empty() && draws.empty() && paths.empty() && append.empty(); }
};

// What a change does to each page it reaches, by the page's number.
using Changes = std::map<int, Mods>;

// ---------------------------------------------------------------- doc -----

// A PDF object that is held on to.
class Held {
 public:
  explicit Held(pdf_obj* obj) : obj_(obj) {}
  Held(Held&& o) noexcept : obj_(o.obj_) { o.obj_ = nullptr; }
  Held& operator=(Held&& o) noexcept {
    std::swap(obj_, o.obj_);
    return *this;
  }
  ~Held() { pdf_drop_obj(ctx(), obj_); }
  pdf_obj* get() const { return obj_; }

 private:
  pdf_obj* obj_ = nullptr;
};

struct Doc {
  int id = 0;
  std::string path;
  pdf_document* pdf = nullptr;
  bool locked = false;        // waits for a password
  int authenticated = 0;      // MuPDF's bits: 2 user password, 4 owner password
  std::string password;
  // What a save of this session made of the file's protection, when it
  // changed it: "none", or "password" with these two. A later save that is
  // to keep the protection keeps that, not what the file was opened with:
  // the open document itself is never written, only copies of it.
  std::string protectAs, protectUser, protectOwner;
  int revision = 1;           // grows with every change
  int savedStep = 0;
  std::map<int, int> pageRevision;  // page -> revision it last changed at
  std::map<int, std::shared_ptr<PageModel>> models;
  std::map<int, fz_stext_page*> stext;
  // What of each picture of a page stays as it is when the page is drawn dark
  // (dark.cpp), by the revision after the one they were looked at.
  std::map<int, std::pair<int, std::vector<fz_rect>>> photos;
  // The words of a page as it reads now, by the revision they were read at
  // (wordsOfPage): what the pages near one say of a word broken at a line's end.
  std::map<int, std::pair<int, std::set<std::u32string>>> pageWords;
  std::map<pdf_font_desc*, std::weak_ptr<FontInfo>> fonts;
  // What each step of the undo history did, in the same order: undoing one
  // changes only the pages it reached, and they are then as they were read
  // before it.
  struct Step {
    bool known = false;           // false: it may have changed any page
    bool added = false;           // it put a font, a width or a picture in the file
    bool leads = false;           // some links, names or entries of the contents lead elsewhere since
    std::map<int, int> pages;     // the pages it changed, and their revisions before it
    std::map<int, std::shared_ptr<PageModel>> read;  // what was read of them on the other side of it
  };
  std::vector<Step> steps;
  Step running;                // the change under way
  int position = 0;            // how many steps there were when it began
  int depth = 0;               // a change made of changes is one step
  std::set<int> reached;       // the pages the last call changed
  bool reachedAll = false;     // it may have changed any page
  bool led = false;            // it changed where some links or the contents lead
  bool stays = false;          // the person's word: text goes on to the next page only where it does already
  std::map<std::string, Donor> donors;  // font file path#index -> its copy here
  int donorSeq = 0;
  bool donorNamesRead = false;  // donorSeq starts past the names earlier sessions left in the file
  bool fontsAdded = false;     // a stand-in font was put in the file this session
  bool widthsAdded = false;    // a font's list of widths grew: what MuPDF keeps of it is stale
  std::shared_ptr<struct Leads> leads;  // what leads where, when links.cpp asked (kept there)
  std::map<int, std::shared_ptr<struct Made>> made;  // how pages were laid out before any change (flow.cpp)

  ~Doc();
  void touched(int page);   // a page changed
  void marked(int page);    // only what lies over it did: its words and pictures are as they were read
  void touchedAll();
  int pageRev(int page) const;
};

Doc& docOf(const json& request);
int pageOf(Doc& doc, const json& request);
void checkRevision(Doc& doc, int page, const json& request);  // refuses (`stale`) what was asked of a page as it no longer is
// The page that a request, or a part of one, is about, as it was read.
int pageAsked(Doc& doc, const json& item);
// The line, or the picture, that a request names by its number on the page.
int lineIn(const PageModel& model, const json& request);
int drawingIn(const PageModel& model, const json& request);
void requireEditable(const Line& line);

// content.cpp
std::shared_ptr<PageModel> modelOf(Doc& doc, int page);
void rewritePage(Doc& doc, int page, const Mods& mods);
// A rule as text for Mods::append, its numbers changed by `place` as those of
// PathMod are, in colours that go by their names on that page.
std::string drawnAgain(const Shape& shape, const fz_matrix& place, const Paint& fill, const Paint& stroke);
std::string numbers(std::initializer_list<float> values);  // as a content stream has them
json describeModel(const PageModel& model, bool detail, bool carets = false);
bool isLetter(char32_t ch);  // of an alphabet; a Chinese or a Japanese sign is none
bool isCjk(char32_t ch);
bool isHyphen(char32_t ch);
// The words of a line of text, in small letters, into `words`: a word
// written with a hyphen inside is one word ("time-dependent").
void wordsIn(const std::u32string& text, std::set<std::u32string>& words);
void ensureOwnResources(Doc& doc, pdf_page* page);
// The picture the page's draw number `op` shows, kept for the caller to
// drop; null when that draw shows none.
fz_image* imageOfDraw(Doc& doc, int page, int op);
json paraJson(const Para& para);

// edit.cpp
json editLine(Doc& doc, const json& request);
json replaceText(Doc& doc, const json& request);
json removeItems(Doc& doc, const json& request);
json moveItems(Doc& doc, const json& request);
json replaceImage(Doc& doc, const json& request);
json insertText(Doc& doc, const json& request);
json insertImage(Doc& doc, const json& request);
json placeDrawing(Doc& doc, const json& request);
// The line, and the run of text, that starts at a place; -1 when none does.
int lineAt(const PageModel& model, fz_point origin);
int runAt(const PageModel& model, fz_point origin);

// para.cpp
json typeText(Doc& doc, const json& request);
json styleText(Doc& doc, const json& request);

// lay.cpp
json paragraphAt(Doc& doc, const json& request);
json shapeParagraph(Doc& doc, const json& request);
json splitParagraph(Doc& doc, const json& request);
json joinParagraphs(Doc& doc, const json& request);
json chainBlocks(Doc& doc, const json& request);
json unchainBlocks(Doc& doc, const json& request);

// fonts.cpp
void setFontFolders(const std::vector<std::string>& folders);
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
json pageText(Doc& doc, const json& request);
fz_stext_page* stextOf(Doc& doc, int page);
void appendUtf8(std::string& out, int ch);
// The words of a page (wordsIn), read from the page as it stands now.
const std::set<std::u32string>& wordsOfPage(Doc& doc, int page);
json searchText(Doc& doc, const json& request);
json selectText(Doc& doc, const json& request);
json outlineOf(Doc& doc);
uint8_t* renderPage(Doc& doc, const json& request, int* width, int* height);

// tables.cpp
json tablesOf(Doc& doc, const json& request);

// dark.cpp
// Where a drawn page shows its photographs, which stay as they are on a dark
// one: a grey picture of `area`, for the caller to drop; null when there are
// none.
fz_pixmap* picturesThatStay(Doc& doc, int page, fz_display_list* list, fz_matrix m,
                            fz_irect area);
// Turns the colours of a drawn page round, but for those pictures: its white
// becomes how.paper and its black how.ink, each [r, g, b].
void darken(uint8_t* pixels, int width, int height, const fz_pixmap* stay, const json& how);

// links.cpp
json linksOf(Doc& doc, const json& request);
json editLinks(Doc& doc, const json& request);
// The marks and links of a page, as its own list has them.
pdf_obj* annotsOf(fz_context* c, Doc& doc, int page);
// The boxes that one lies over, in the page's own space, added to `out`.
void quadsOf(fz_context* c, pdf_obj* annot, std::vector<fz_quad>& out);
// How high on a page, in its own space, the place {y} is that something is to
// lead to; and that said in a link or in an entry of the contents.
float heightLed(Doc& doc, int page, const json& to);
void leadTo(fz_context* c, pdf_obj* from, pdf_obj* page, float height);
// The links of a page changed, or of all (-1): what is known of them is let
// go of.
void forgetLeads(Doc& doc, int page);
// The pages by number, as something in the file refers to them.
std::map<int, Held> refsOf(Doc& doc, const std::set<int>& pages);
// What belongs to a mark on its page, the window its comment opens in and the
// answers to that, with theirs, goes with it to another one, or with it from
// the file. `group`: the numbers of all these, kept by the caller, as MuPDF
// may leave this by longjmp.
void takeAlong(fz_context* c, pdf_obj* mark, pdf_obj* from, pdf_obj* to, std::vector<int>& group);

// contents.cpp
json editContents(Doc& doc, const json& request);

// comments.cpp
json commentsOf(Doc& doc, const json& request);
json addComment(Doc& doc, const json& request);
json changeComment(Doc& doc, const json& request);
json removeComment(Doc& doc, const json& request);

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
