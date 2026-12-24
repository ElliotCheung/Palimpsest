// palimpsest_native: the PDF engine behind Palimpsest, as one small C interface.
//
//   char* palimpsest_call(const char* request)       JSON in, JSON out
//   uint8_t* palimpsest_render(const char* request, int32_t* width, int32_t* height)
//   void palimpsest_free(char*), void palimpsest_free_pixels(uint8_t*)
//
// Every request names an "op". A reply is {"ok":true,...} or
// {"ok":false,"code":"...","error":"..."}; the codes are stable, the messages
// are written for people. Places on a page are in points from the page's top
// left corner, as it is seen (after its rotation and crop).
//
//   open {path, password?}        -> the document's facts, or {doc, locked:true}
//   unlock {doc, password}        -> its facts            (code wrong-password)
//   info {doc}                    close {doc}
//   model {doc, page, detail?}    -> lines of text, drawings and blocks to edit
//   text {doc, page}              -> the page as it reads, in blocks and lines
//   tables {doc, page}            -> tables: box, rows of cells
//   picture {doc, page, scale?, clip?}        -> {png (base64), width, height}
//   search {doc, query, from?, to?, limit?}   -> hits, each with its quads
//   select {doc, page, a, b, unit?}           -> quads and the text between two points
//   outline {doc}                 -> the contents: title, page, y, entry (its
//        number) and children of each
//   links {doc, page}
//   comments {doc, page?}         -> what readers put over the pages: kind
//        (highlight, underline, strike, squiggly, note, box, drawing, stamp,
//        insertion, attachment), box, boxes, text, author, at, color, words
//        (those it marks), answers
//   widgets {doc, page}           field {doc, page, widget, value? | on?}
//   editLine {doc, page, line, text, fit?, revision?}
//   replace {doc, page, find, replace, occurrence?, fit?, revision?}
//   remove {doc, page, lines?, blocks?, drawings?, revision?}
//   move {doc, page, lines?, blocks?, drawings?, dx, dy, revision?}
//   replaceImage {doc, page, drawing, path, revision?}
//   paragraph {doc, page, line}   -> the paragraph a line is of, over all the
//        pages it stands on: para {lines, pages, text, at, len, wraps, and
//        boxes (of each of its parts) or fixed (why it takes no other shape)}
//   type {doc, page, line, text, within?: page, revision?}
//        the line's paragraph now reads text
//   style {doc, page, line, from?, to?, font?, size?, bold?, italic?,
//          within?: page, revision?}
//        a stretch of the line's paragraph (all of it without from and to)
//        in a font of this computer, at a size, bold or italic
//        With within, these two are about the part on that page alone.
//   shape {doc, page, line, left?, right?, bottom?, revision?}
//        the paragraph's block on that page reaches from left to right and
//        down to bottom; its text is set anew to fit
//   split {doc, page, line, at, revision?}    from character `at` on, the
//        line's paragraph is one of its own
//   join {doc, page, line, with: next | previous, revision?}    two
//        paragraphs become one
//   chain {doc, page, line, revision?, to: {page, line, revision?} |
//        {page, revision?, x, y, width?, height?}}    the text of the line's
//        block runs on in another block from now on, or in a new one that
//        takes its last lines to an empty place
//   unchain {doc, page, line, from: next | previous, revision?}    the block
//        and the one it is linked to are two texts again
//   insertText {doc, page, x, y, text, font?, bold?, italic?, size?, color?, width?}
//   insertImage {doc, page, path, x?, y?, width?, height?, as?: signature}
//   place {doc, page, drawing, box: [left, top, right, bottom]}   move and size
//   exportImage {doc, page, drawing, path?}   a picture as the file holds it,
//        written as a JPEG (byte for byte) or a PNG; without path, only
//        which of the two and its size in pixels
//   editContents {doc, add: {title, to: {page, y}, under?, after?} |
//        entry, title?, to? | entry, move: {under?, after?} | entry,
//        remove: true}            -> entry
//        {list: [{title, to, level?}], anew?}   -> made: several at once
//        An entry is named by its number; under 0 is the list itself, after 0
//        the first place there. What stands under an entry goes with it.
//   addComment {doc, kind, parts: [{page, boxes | quads, revision?}] |
//        page, x, y (kind note), text?, color?: [r, g, b], author?}
//        -> made: [{page, comment}]
//   changeComment {doc, page, comment, text?, color?, x?, y?, revision?}
//   removeComment {doc, page, comment, revision?}
//   fontList {}                   the font families of this computer
//   undo {doc}   redo {doc}   history {doc}
//   What changes a document answers with touched: [pages], the pages to read
//   and draw again; when it is missing, any page may have changed. With
//   leads: true, some links of any page, or entries of the contents, lead
//   elsewhere since: links go with their words, and what they lead to with
//   the line that stands there.
//   save {doc, path?, protect?: keep|none|password, userPassword?, ownerPassword?}
//        copy?: true writes a copy and leaves the document on its own file
//   fonts {doc, page}             config {fontFolders: [...]}
//
// A protected file that was not opened with its owner password keeps to what
// its owner allowed: a change, a filled field or a change of protection is
// refused with the code "restricted". unlock with the owner password lifts
// that; info says so in restricted, mayChange, mayComment, mayArrange (the
// contents), mayCopy and mayPrint.
//   version {}
//
// palimpsest_render takes {doc, page, scale, clip?, dark?} and returns RGBA
// pixels, four bytes each, rows top to bottom; null on failure. dark
// {paper [r, g, b], ink [r, g, b]} turns the page's white and black into those
// two, other colours with their hue, and leaves photographs as they are.
#include "engine.h"

#include <cstdlib>
#include <cstring>
#include <map>
#include <mutex>

#ifdef _WIN32
#define PALIMPSEST_API extern "C" __declspec(dllexport)
#else
#define PALIMPSEST_API extern "C" __attribute__((visibility("default")))
#endif

namespace palimpsest {
void setFontFolders(const std::vector<std::string>& folders);

namespace {

std::recursive_mutex g_lock;

char* reply(const json& value) {
  const std::string text = value.dump(-1, ' ', false, json::error_handler_t::replace);
  char* out = static_cast<char*>(std::malloc(text.size() + 1));
  if (out) std::memcpy(out, text.c_str(), text.size() + 1);
  return out;
}

json dispatch(const json& request) {
  const std::string op = request.value("op", "");
  if (op == "version") return {{"engine", "palimpsest"}, {"mupdf", FZ_VERSION}};
  if (op == "config") {
    std::vector<std::string> folders;
    if (request.contains("fontFolders") && request["fontFolders"].is_array())
      for (const json& f : request["fontFolders"])
        if (f.is_string()) folders.push_back(f.get<std::string>());
    setFontFolders(folders);
    return json::object();
  }
  if (op == "fontList") return fontFamilies();
  if (op == "open") return openDocument(request);
  if (op == "close") {
    closeDocument(request.value("doc", 0));
    return json::object();
  }
  Doc& doc = docOf(request);
  doc.reached.clear();
  doc.reachedAll = doc.led = false;
  auto changed = [&doc](json answer) {
    if (!doc.reachedAll) answer["touched"] = doc.reached;
    if (doc.led) answer["leads"] = true;
    return answer;
  };
  if (op == "unlock") return unlockDocument(doc, request);
  if (op == "info") return documentInfo(doc);
  // Whether words that find no room go on to a page that only looks like the
  // next one of the text.
  if (op == "runOn") {
    doc.stays = !request.value("on", true);
    return json::object();
  }
  if (doc.locked) throw Error("locked", "This file needs its password first.");
  if (op == "model") return describeModel(doc, *modelOf(doc, pageOf(doc, request)), request.value("detail", false),
                         request.value("carets", false));
  if (op == "paragraph") return paragraphAt(doc, request);
  if (op == "text") return pageText(doc, request);
  if (op == "tables") return tablesOf(doc, request);
  if (op == "picture") return pagePicture(doc, request);
  if (op == "exportImage") {
    requirePermission(doc, PDF_PERM_COPY,
                      "This file's owner does not allow copying from it. With the owner password its "
                      "pictures can be saved.");
    return exportImage(doc, request);
  }
  if (op == "search") return searchText(doc, request);
  if (op == "select") return selectText(doc, request);
  if (op == "outline") return outlineOf(doc);
  if (op == "links") return linksOf(doc, request);
  if (op == "comments") return commentsOf(doc, request);
  if (op == "widgets") return widgetsOf(doc, request);
  if (op == "field") {
    requirePermission(doc, PDF_PERM_FORM | PDF_PERM_ANNOTATE | PDF_PERM_MODIFY,
                      "This file's owner does not allow its form to be filled in. With the owner "
                      "password it can be.");
    return changed(setField(doc, request));
  }
  using Change = json (*)(Doc&, const json&);
  static const std::map<std::string, Change> changes = {
      {"editLine", editLine},         {"type", typeText},         {"style", styleText},
      {"shape", shapeParagraph},      {"split", splitParagraph},  {"join", joinParagraphs},
      {"chain", chainBlocks},         {"unchain", unchainBlocks},
      {"replace", replaceText},       {"remove", removeItems},    {"move", moveItems},
      {"replaceImage", replaceImage}, {"insertText", insertText}, {"insertImage", insertImage},
      {"place", placeDrawing},        {"editLinks", editLinks}};
  if (const auto change = changes.find(op); change != changes.end()) {
    requirePermission(doc, PDF_PERM_MODIFY,
                      "This file's owner does not allow changes. With the owner password they can "
                      "be made.");
    return changed(change->second(doc, request));
  }
  static const std::map<std::string, Change> comments = {
      {"addComment", addComment}, {"changeComment", changeComment}, {"removeComment", removeComment}};
  if (const auto change = comments.find(op); change != comments.end()) {
    requirePermission(doc, PDF_PERM_ANNOTATE,
                      "This file's owner does not allow comments. With the owner password they can be "
                      "made.");
    return changed(change->second(doc, request));
  }
  if (op == "editContents") {
    requirePermission(doc, PDF_PERM_MODIFY | PDF_PERM_ASSEMBLE,
                      "This file's owner does not allow its contents to be changed. With the owner "
                      "password they can be.");
    return changed(editContents(doc, request));
  }
  if (op == "undo") return changed(undoRedo(doc, false));
  if (op == "redo") return changed(undoRedo(doc, true));
  if (op == "history") return historyOf(doc);
  if (op == "save") {
    // Taking the protection off, or setting another, is the owner's to do.
    if (request.value("protect", "keep") != "keep")
      requirePermission(doc, 0,
                        "Only the owner password lets this file's protection be changed or "
                        "taken off.");
    return saveDocument(doc, request);
  }
  if (op == "fonts") return fontReport(doc, request);
  throw Error("bad-request", "Unknown op.");
}

}  // namespace
}  // namespace palimpsest

PALIMPSEST_API char* palimpsest_call(const char* request) {
  using namespace palimpsest;
  std::lock_guard<std::recursive_mutex> hold(g_lock);
  json answer;
  try {
    const json parsed = json::parse(request ? request : "");
    if (!parsed.is_object()) throw Error("bad-request", "The request is not an object.");
    answer = dispatch(parsed);
    answer["ok"] = true;
  } catch (const Error& e) {
    answer = {{"ok", false}, {"code", e.code}, {"error", e.what()}};
  } catch (const json::exception& e) {
    answer = {{"ok", false}, {"code", "bad-request"}, {"error", e.what()}};
  } catch (const std::exception& e) {
    answer = {{"ok", false}, {"code", "failed"}, {"error", e.what()}};
  } catch (...) {
    answer = {{"ok", false}, {"code", "failed"}, {"error", "The PDF engine failed."}};
  }
  return reply(answer);
}

PALIMPSEST_API uint8_t* palimpsest_render(const char* request, int32_t* width, int32_t* height) {
  using namespace palimpsest;
  std::lock_guard<std::recursive_mutex> hold(g_lock);
  if (width) *width = 0;
  if (height) *height = 0;
  try {
    const json parsed = json::parse(request ? request : "");
    Doc& doc = docOf(parsed);
    if (doc.locked) return nullptr;
    int w = 0, h = 0;
    uint8_t* pixels = renderPage(doc, parsed, &w, &h);
    if (width) *width = w;
    if (height) *height = h;
    return pixels;
  } catch (...) {
    return nullptr;
  }
}

PALIMPSEST_API void palimpsest_free(char* text) { std::free(text); }
PALIMPSEST_API void palimpsest_free_pixels(uint8_t* pixels) { std::free(pixels); }
