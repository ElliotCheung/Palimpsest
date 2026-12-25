// Paragraphs: what reading them (content.cpp), typing into them (para.cpp),
// laying them out anew (lay.cpp) and carrying them from page to page
// (flow.cpp) share.
#pragma once

#include "engine.h"

namespace palimpsest {

struct Reading;

// Where a line starts, on a page as it is seen.
struct Place {
  int page = 0;
  fz_point origin{0, 0};
};

// ------------------------------------------------------ content.cpp ------

// How the lines of a paragraph read as one text: fills text, at, len, join.
void readThrough(const PageModel& model, Para& para);

// Whether the paragraph `a`, whose last line stands at the foot of its
// column or page, could be the one that `b` carries on at the head of the
// next: running text of one size in columns alike, the last line of the one
// full and the first of the other not set in. That the two do stand there,
// with nothing else of the text under or over them, is the caller's to see.
// `by`: how much further to the right the column of `b` starts than that of
// `a`. `reaches`: the last line ends at the column's edge.
bool goesOn(const PageModel& ma, const Para& a, const PageModel& mb, const Para& b, bool setsIn, float by, bool* reaches);

// Makes one paragraph of two in one model, `b` going on where `a` is cut.
void carryOn(PageModel& model, Para& a, const Para& b, float by, bool reaches);

bool upright(const Line& line);
bool sameSize(const Line& a, const Line& b);
bool blank(const Line& line);     // nothing on it but spaces
float startOf(const Line& line);  // where it starts, along its direction

// --------------------------------------------------------- para.cpp ------

// A letter, a kern or a space of a paragraph, on its way to the line it will
// stand in.
struct Piece {
  LineAtom::Kind kind = LineAtom::G;
  int run = -1;         // the run it is written by, or whose font it is in
  int atom = -1;        // that run's atom, when it is still written by it
  int home = -1;        // the line a piece of the page stands in; -1 when typed; for brk: its place in the paragraph
  int nth = -1;         // which of that line's atoms it is
  int overHome = -1, overNth = -1;  // typed over others: the same of the first of those
  bool fresh = false;   // no longer written by its own show operator
  bool between = false; // room between two runs, set by position alone
  bool brk = false;     // where a line ended; nothing is drawn
  uint8_t join = 0;     // for brk: how the two lines read together
  bool soft = false;    // the hyphen of a broken word
  bool guess = false;   // soft, and only taken for the break's own (Para::guess)
  bool tied = false;    // room that is no place for a line to end: a thin space, the white under a rule
  bool stretch = false; // a kern next to a space: what a justified line added to that space

  float at = 0;         // where it stood along its line, for a piece of the page
  float w = 0;          // page points
  float extra = 0;      // more room after it
  std::string fontRes;  // a font resource other than its run's
  std::string bytes;    // the character code, when fresh
  bool blank = false;   // a space glyph
  std::u32string text;
  // How a glyph is set, wherever it is moved to: the font resource it is in,
  // its size on the page, how far it stands above its line's baseline (an
  // exponent does, an index stands below), and its advance in ems.
  int src = -1;         // the run it was read from, or whose font state it shares
  std::string face;
  float em = 0;
  float lift = 0;
  float unit = 0;
  bool spaceCode = false;  // the one-byte code 32, which takes word spacing
  // In the run that writes it now: a size, a rise and a colour other than
  // that run's.
  float size = 0;
  bool lifted = false;
  float rise = 0;
  std::shared_ptr<const Paint> fill;
};

// A word, the room between two, or another place where a line may end.
struct Token {
  enum Kind : uint8_t { Word, Glue, Hyph, Zero } kind = Word;
  std::vector<Piece> pieces;
  float w = 0;
  int chars = 0;      // characters of the paragraph's text it stands for
  int oldBreak = -1;  // the line (its place in the paragraph) that ended here
  int last = -1;      // place of its last piece in the changed sequence
};

// The text of a paragraph in pieces, line after line, with a mark where each
// line ends.
struct Pieces {
  std::vector<Piece> all;
  std::vector<int> charPiece;  // a character of the text -> its piece
  bool spaceGlyphs = false;    // its spaces are written as glyphs
  float natural = 0;           // how wide a space between two of its words is; 0: its lines do not say
};
Pieces piecesOf(const PageModel& m, const Para& para);

// The words of the pieces from `from` on, and the places a line may end.
std::vector<Token> tokensOf(const std::vector<Piece>& pieces, int from, float natural);

float widthOf(const std::vector<Token>& tokens, size_t t0, size_t e);
int spacesOf(const std::vector<Token>& tokens, size_t t0, size_t e);
// The token a line ends at that starts with `t` and takes as many words as
// its measure allows.
size_t fillRow(const std::vector<Token>& tokens, size_t t, float measure, bool justified, float natural);
// The pieces of a line from token `t0` up to the one it ends at. Spaces it
// ended with before stay on it when it is still the paragraph's line `slot`,
// which is `line` in the model.
std::vector<Piece> rowOf(const std::vector<Token>& tokens, size_t t0, size_t e, float natural, int slot, int line);
// Sets the spaces of a line at their natural width (`reset`), and shares out
// among them what a line set to its full measure lacks, or what any line has
// too much.
void spaceRow(std::vector<Piece>& row, float measure, float natural, bool reset, bool full);

// What to tell the person when rows set anew bring together the halves of a
// word whose hyphen was only guessed to be the line break's: the rows are
// tokens from, up to (where each ends); empty when there is no such word.
std::string joinedNote(const std::vector<Token>& tokens, const std::vector<std::pair<size_t, size_t>>& rows);

// What changed from one text to another: the characters `from` up to `to` of
// the first gave way to `typed`.
struct Edited {
  size_t from = 0, to = 0;
  std::u32string typed;
};
Edited editedOf(const std::u32string& now, const std::u32string& want);
// The same stretch in the pieces (or atoms) of a line, where `at` says which
// one a character is of and `count` how many there are: the first, and the one
// after the last. One that stands for several characters (fi) goes whole, and
// `typed` takes on those of them that were to stay.
std::pair<int, int> spanOf(const std::vector<int>& at, int count, const std::u32string& now, size_t from, size_t to,
                           std::u32string& typed);

bool isRoom(const Piece& piece);  // room between two words, where a line may end
std::string codeBytes(uint32_t code, int nbytes);
std::u32string tidy(const std::string& text);
int units16(const std::u32string& text, size_t upTo);
size_t placeOf16(const std::u32string& text, size_t units);  // the character that starts there
float liftOf(const Run& run, const Line& line);  // how far a run's baseline stands above its line's
float median(std::vector<float> values);
// The advance of a glyph of a run on the page, from its width in thousandths;
// `blank`: it is the code that takes word spacing.
float advanceOf(const Run& run, float thousandths, bool blank);
// The glyph that a font file has for a character, and its advance in ems.
std::pair<int, float> glyphIn(fz_font* font, char32_t ch);
// Adds one more thing to tell the person, if there is any.
void also(std::string& note, const std::string& more);

// The space a run would write between two words: a glyph where the
// paragraph's spaces are glyphs, else room alone.
Piece spacePiece(Doc& doc, const PageModel& m, int run, bool glyph, float natural);

// What each run of a changed line now holds and where it starts.
struct Layout {
  std::vector<float> newStart, newWidth;
  std::vector<char> hasStart, changed;
  std::set<int> lines;
  explicit Layout(size_t runs) : newStart(runs, 0), newWidth(runs, 0), hasStart(runs, 0), changed(runs, 0) {}
};
// Writes pieces as the operators of a run (its own state in force) would.
// `apart`: each space is a number of its own, so that two of them read back
// as two.
void segmentsOf(const Run& run, const PageModel& m, const std::vector<const Piece*>& mine, std::vector<Segment>& segments,
                bool apart = true);
// Writes what line `li` now holds into the show operators of its own runs.
void setLine(const PageModel& m, int li, const std::vector<Piece>& pieces, Layout& layout, Changes& changes, bool apart = true);
// Moves runs to where their line now has them; to be called last.
void setPens(const PageModel& m, const Layout& layout, Changes& changes);

ShowMod& showOf(const PageModel& m, int run, Changes& changes);
// A move on a page as it is seen, as the page's own space has it.
fz_point inPage(const PageModel& m, int sheet, float dx, float dy);

// Whether another of the linked blocks that a paragraph runs through stands
// where the text after line number `slot` runs, under that line or in a
// column after it: what follows then moves as whole blocks, not row by row.
bool besideOwn(const Reading& reading, int slot);

// Makes room under a paragraph that grew (`by` > 0, in points), or closes
// the room left by one that got shorter, on a page whose text does not run
// on: what stands below it in its column moves, down to the first stretch of
// white that can take up the difference. Past that, the page stays as it was.
// `column`: the edges of that column; both 0 when it is not known, and what
// stands under the paragraph itself is meant. `apart`: the other blocks that
// its text runs through (Mark::linked) make room like anything else there.
void shiftBelow(const PageModel& m, const Para& para, float by, std::pair<float, float> column, Changes& changes, bool apart = false);

// --------------------------------------------------------- flow.cpp ------

// The names that fonts and colours of one page go by on another. What the
// other page does not have yet is put among its resources.
class Names {
 public:
  explicit Names(Doc& doc) : doc_(doc) {}
  std::string font(int page, int from, const std::string& name);
  std::shared_ptr<const Paint> paint(int page, int from, const std::shared_ptr<const Paint>& paint);

 private:
  std::string on(int page, int from, char kind, const std::string& name);
  Doc& doc_;
  std::map<std::string, std::string> known_;
};

// A line of text by itself, to be written elsewhere just as it stands.
struct Loose {
  struct Stretch {
    fz_matrix m = fz_identity;      // text space to a page as it is seen, the line starting at `origin`
    int run = -1;                   // the run it was read from
    int page = 0;                   // the page of that run, whose names its segments use
    std::vector<Segment> segments;  // every setting spelled out
  };
  std::vector<Stretch> stretches;
  fz_point origin{0, 0};
  Mark mark;
};
// A line of a page as it stands, and pieces set in a line of their own: each
// is written the way the run it names would write it.
Loose looseLine(const PageModel& m, int line);
Loose looseRow(const PageModel& m, const std::vector<Piece>& row, fz_point origin, const Mark& mark);
// Writes it with a run of a page (before the run's own text, or behind it),
// its start at `to`.
void writeLoose(const PageModel& m, int host, const Loose& loose, fz_point to, bool first, Changes& changes, Names& names);
void writeStretch(const PageModel& m, int host, const Loose& loose, const Loose::Stretch& stretch, fz_point to, bool first,
                  Changes& changes, Names& names);

// The paragraph a line of a page is of, with its parts on the pages before
// and after, in a model of all of them.
struct Reading {
  std::shared_ptr<PageModel> model;
  int para = -1;
  const Para& get() const { return model->paras[static_cast<size_t>(para)]; }
  bool many() const { return model->sheets.size() > 1; }
  const Sheet& sheet(int line) const {
    return model->sheets[static_cast<size_t>(model->lines[static_cast<size_t>(line)].sheet)];
  }
  // A line of the model by the page it is on and its number there.
  int page(int line) const { return sheet(line).page; }
  int number(int line) const { return line - sheet(line).firstLine; }
};
Reading readingOf(Doc& doc, int page, int line);
// The paragraphs of two lines read as one, the second going on where the
// first ends; `slot` is the first line of the second. How wide it is and how
// far apart its lines are, the first says, or the second where the first is
// a single line.
Reading readingOfTwo(Doc& doc, int page, int line, int otherPage, int otherLine, int* slot);
// The paragraph that stands after (or before) the one a line is of: in its
// column, else at the head of the next column or page. Its first (or last)
// line, by page and number. False when there is none, or when a picture
// stands between; it throws when either is of a row with other things in it.
bool neighbourOf(Doc& doc, int page, int line, bool after, int* otherPage, int* otherLine);

// A paragraph that is set anew, letter by letter: where each of its letters
// comes to stand. What is no letter but goes with some (a rule, a link) finds
// its way by it. All lines of the paragraph are in it, also those that stay.
struct Anew {
  struct Row {
    int page = 0;
    fz_point origin{0, 0}, dir{1, 0}, up{0, -1};  // on that page as it is seen
    bool whole = false;  // a line as it was: where it stands now, if elsewhere, is not said here
  };
  // One letter as it was read, by its line's number on its page and its place
  // among the atoms of that line.
  struct Name {
    int page = -1, line = -1, atom = -1;
    bool operator==(const Name& o) const { return page == o.page && line == o.line && atom == o.atom; }
  };
  struct Letter {
    Name name;             // none: it was typed, or is the space where a line ended
    Name over;             // typed over others: the first of those
    int row = 0;
    float x0 = 0, x1 = 0;  // along the row
    float em = 0;
    bool ink = false;      // no white and no kern
    bool kern = false;     // no letter, and no space either
    bool word = false;     // a letter or a figure
  };
  const Reading& reading;
  std::vector<Row> rows;
  std::vector<Letter> letters;  // in the order they are read now

  explicit Anew(const Reading& r) : reading(r) {}
  // Its lines as they come to stand, in the order they are read: one that is
  // set anew, and one that stays as it was.
  void row(const std::vector<Piece>& pieces, const Place& at, fz_point dir = {1, 0}, fz_point up = {0, -1});
  void line(int line);
  // The letters that stand for `from` to `to` of a line now, with those typed
  // among them or over them: the first and the last, -1 when there is none.
  // `grows`: letters typed onto the word at either end belong to it.
  struct Span {
    int line = 0;  // in the model
    int from = 0, to = 0;
  };
  std::pair<int, int> stretch(const std::vector<Span>& spans, bool grows) const;
};
// The letters among some pieces that the page had, by name.
std::vector<Anew::Name> namesOf(const Reading& reading, const std::vector<Piece>& pieces);

// What the change of a paragraph does to the text after it. Text that runs
// from column to column and from page to page keeps doing so: the rows below
// move, those that find no room any more go on at the head of the next
// column or page, and where a paragraph is cut by the foot of one, rows come
// back when there is room for them. A page's running head and its number stay
// where they are; a note at its foot goes with the row that has its mark.
class Flow {
 public:
  // The column that a line of a page stands in.
  Flow(Doc& doc, int page, int line);
  ~Flow();
  Flow(const Flow&) = delete;
  Flow& operator=(const Flow&) = delete;
  // Whether it is one of running text that comes from another column or
  // page, or goes on in one.
  bool runs() const;

  // What the person said, before `settle`: that text of column number `on`
  // (0 is this one) goes down to `y` and no lower, as far as nothing else
  // stands there, and that this column goes on in the one where that line
  // stands, whatever they look like.
  void limit(int on, float y);
  void lead(int page, int line);
  // Also before `settle`: this column takes back what has room in it, though
  // the change makes it no shorter.
  void fill();

  // Letters of the paragraph by where they stand now, for the marks of notes
  // among them: in its new rows, and in lines that stay but have other words.
  struct Signs {
    std::vector<std::vector<Anew::Name>> rows;
    std::map<std::pair<int, int>, std::vector<Anew::Name>> lines;  // by page and number
  };
  // Whether a letter is the mark of a note at the foot of its column, or may
  // be one of a note there that is not clear.
  enum class Call : uint8_t { No, Known, Unclear };
  Call calls(const Anew::Name& letter) const;
  // Whether one that is not clear went to another column in a new row, away
  // from what may be its note.
  bool strayed() const;
  // The page that lines went over to though nothing near shows that the text
  // runs on from page to page; -1 when there is none (see onLooksNote).
  int onLooks() const;

  // The paragraph changed. `y`: where the last of its lines that stay in
  // this column stands (when none does: a row above its first new one).
  // `pitch`: how far under the row before it each of its new rows goes.
  // `last`: its line that was the last in this column, by its number on the
  // page; what follows keeps its distance from it. `gone`: its lines that
  // are no more or are written anew, by page and number. Works out where all
  // goes, and throws "no-room" when there is no way; nothing is written yet.
  void settle(float y, const std::vector<float>& pitch, int last, const std::set<std::pair<int, int>>& gone,
              const Reading& paragraph, Signs signs);

  // Where each of the new rows comes to stand.
  struct Row {
    int page = 0;
    float y = 0;
    float dx = 0;  // how much further to the right its column is
    int on = 0;    // how many columns further on than this one
  };
  const std::vector<Row>& rows() const;
  // Which column a line that stays comes to stand in, counted like Row::on;
  // -1 for one the change does not reach.
  int columnOf(int page, int line) const;
  // Where such a line starts there; false for one the change does not reach.
  bool placeOf(int page, int line, Place* place) const;
  // Gives a line that stays another mark, exactly as it is said here.
  void name(int page, int line, const Mark& mark);
  // Writes new row number `i`, which came to stand in another column. `x`:
  // where it would start in this one.
  // `named`: its mark says all, and is written as it is.
  void writeRow(size_t i, Loose loose, float x, Changes& changes, Names& names, bool named = false);
  // Writes the rest: to be called when the new rows are written.
  void write(Changes& changes, Names& names);

  struct State;

 private:
  std::unique_ptr<State> state_;
};

// Writes all that a change does, page by page.
void writeChanges(Doc& doc, const Changes& changes);

// A paragraph as it is to be read after a change, by where its lines stand
// then.
struct Kept {
  struct Line {
    Place at;
    float width = 0;  // of its part
    int ends = 0;     // see Mark
    float in = 0, column = 0;
    std::u32string text;  // what it shows of the paragraph's
  };
  std::vector<Line> lines;
  std::u32string text;
  Mark mark;  // what else its lines would say of it
};
// The paragraphs near a change to `own` (null: to none, lines only move),
// before it is written: it leaves them what they are. `flow`: what it does to
// the text after it; null when that does not run on.
std::vector<Kept> keptAround(Doc& doc, const Changes& changes, const Reading* own, const Flow* flow);
// When it is written: a paragraph that the look of the page no longer shows
// to be one, or shows to be one with another, is marked. Of two that are read
// as one, the one that comes first in `paragraphs` is, and that parts them.
void keep(Doc& doc, const std::vector<Kept>& paragraphs);
// Takes lines back to the foot of a column that has room for them again, now
// that the mark of a note no longer holds the first of them back. `line`: its
// last. Written at once, as part of the change under way; `places` are those
// of lines that somebody holds on to.
void refill(Doc& doc, int page, int line, const std::vector<Place*>& places);

// A number for a new mark, and a paragraph's mark for the lines of one of
// its parts.
int newMark();
Mark markOf(const PageModel& m, const Para& para, int part, int id);
int endsOf(const Para& para, size_t slot);  // Mark::ends, for one of its lines as it reads now
// Mark::in and Mark::column for each part of a paragraph as it stands now.
std::vector<std::pair<float, float>> columnsOf(Doc& doc, const Reading& reading);

// A paragraph over all its pages, for the window: each line with its page.
json wholeJson(const Reading& reading);

// -------------------------------------------------------- along.cpp ------

// A rule drawn with a line: an underline, a line through words, the bar of a
// root or of a fraction. It goes where the letters it was drawn for go
// (along.cpp).
struct Rule {
  int path = -1, line = -1;   // in the model
  int from = 0, to = 0;       // the first and the last of the line's atoms that it stands under or over
  float x0 = 0, x1 = 0;       // along the line
  float start = 0, end = 0;   // those atoms, along the line
  float over = 0;             // above the baseline
  // Drawn along words, however many and wherever their line ends, and not
  // over what has to stay together.
  bool plain = false;
};
// Tells which line of a page each of its thin rules is drawn with.
void tieRules(PageModel& m);
// The rules drawn with a line, from left to right.
std::vector<Rule> rulesOf(const PageModel& m, int line);
// Takes the rules of the lines that are set anew along: each is drawn along
// its words where they stand now, as often as they are in different lines.
// False when one would have to be drawn once more, or on another page, and
// cannot be.
bool setRules(Doc& doc, const Anew& anew, Changes& changes, Names& names);
// Removes the rules of a line whose text goes.
void dropRules(const PageModel& m, int line, Changes& changes);
// Whether a rule can be drawn on another page as it is on its own, and that
// done: `dx` and `dy` further to the right and down.
bool carries(const PathInfo& path);
void carryRule(Doc& doc, int from, const PathInfo& path, int to, float dx, float dy, Changes& changes, Names& names);
// The same, and it stays on its own page as well.
void copyRule(Doc& doc, int from, const PathInfo& path, int to, float dx, float dy, Changes& changes, Names& names);

// --------------------------------------------------------- links.cpp ------

// Before a change is written: takes the links of its pages along with the
// words and the pictures they lie over, and the places that links, names and
// the contents lead to with the line that stands there. `anew`: the paragraph
// that is set anew, if one is; `flow`: what becomes of the text after it.
void carryLinks(Doc& doc, const Changes& changes, const Anew* anew = nullptr, const Flow* flow = nullptr);

// Why text finds no place under its paragraph, or in another column.
inline constexpr const char* kNoRoom = "There is no room left on the page under this paragraph for another line.";
inline constexpr const char* kTooFarOut =
    "This block reaches so far out of its column that its text would leave the page in the next one.";
// Said when a sign that may call for a note went to another page than that.
inline constexpr const char* kStrayed =
    "A small raised figure went to another page. If it is the mark of a note, the note stayed where it was.";

// Said when the text of linked blocks got so short that the last holds none.
inline constexpr const char* kRoomForAll =
    "All the text has room in the blocks before now, so the last of the linked blocks is gone. Undo brings it back.";

// Said when lines went to another page by the look of the pages alone.
std::string onLooksNote(int page);

// ---------------------------------------------------------- lay.cpp ------

// Typing that takes the mark of a note to another column or page: the lines
// `from` to `to` of a paragraph, by their place in it, give way to `rows`,
// which go where there is room for them and for the notes. `ends`: how each
// reads on in the next one (see Mark). Where each line of the paragraph
// stands then: those before, the rows, and those after.
std::vector<Place> layAnew(Doc& doc, const Reading& reading, int from, int to, std::vector<std::vector<Piece>> rows,
                           const std::vector<int>& ends, bool* strayed, int* onLooks);

// Whether the lines of a paragraph, by page and number in the order they are
// read, stand on something else now, or in one column on those of another.
bool standsOnOthers(Doc& doc, const std::vector<std::pair<int, int>>& lines);

// fonts.cpp
bool looksBold(const FontInfo& font);

}  // namespace palimpsest
