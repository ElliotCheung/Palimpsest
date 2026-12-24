// Opening, unlocking, describing and saving documents, and the undo history.
#include "engine.h"

#include <cstdio>
#include <cstring>
#include <filesystem>
#include <mutex>

namespace palimpsest {

namespace fs = std::filesystem;

namespace {

fz_context* g_ctx = nullptr;
std::map<int, std::unique_ptr<Doc>> g_docs;
int g_nextDoc = 1;

std::string meta(Doc& doc, const char* key) {
  char buffer[512];
  buffer[0] = 0;
  fz_context* c = ctx();
  fz_try(c) {
    if (pdf_lookup_metadata(c, doc.pdf, key, buffer, sizeof buffer) < 0) buffer[0] = 0;
  }
  fz_catch(c) {
    fz_ignore_error(c);
    buffer[0] = 0;
  }
  return buffer;
}

void afterUnlock(Doc& doc) {
  fz_context* c = ctx();
  guard([&] { pdf_enable_journal(c, doc.pdf); });
  // Form scripts (formats, sums) run when MuPDF was built with them.
  fz_try(c) pdf_enable_js(c, doc.pdf);
  fz_catch(c) fz_ignore_error(c);
}

}  // namespace

fz_context* ctx() {
  if (!g_ctx) {
    g_ctx = fz_new_context(nullptr, nullptr, 256 << 20);
    if (!g_ctx) throw Error("memory", "The PDF engine could not start.");
    fz_register_document_handlers(g_ctx);
    // MuPDF's warnings would go to a console the app does not have.
    fz_set_warning_callback(g_ctx, [](void*, const char*) {}, nullptr);
    fz_set_error_callback(g_ctx, [](void*, const char*) {}, nullptr);
  }
  return g_ctx;
}

Doc::~Doc() {
  fz_context* c = ctx();
  models.clear();
  fonts.clear();
  for (auto& entry : stext) fz_drop_stext_page(c, entry.second);
  for (auto& entry : donors) {
    fz_drop_font(c, entry.second.font);
    pdf_drop_obj(c, entry.second.ref);
  }
  if (pdf) pdf_drop_document(c, pdf);
}

void Doc::touched(int page) {
  if (depth > 0 && !running.pages.count(page)) {
    running.pages[page] = pageRev(page);
    const auto have = models.find(page);
    if (have != models.end() && have->second->revision == pageRev(page)) running.read[page] = have->second;
  }
  reached.insert(page);
  forgetLeads(*this, page);
  revision++;
  pageRevision[page] = revision;
  auto found = stext.find(page);
  if (found != stext.end()) {
    fz_drop_stext_page(ctx(), found->second);
    stext.erase(found);
  }
}

void Doc::marked(int page) {
  const auto have = models.find(page);
  const bool holds = have != models.end() && have->second->revision == pageRev(page);
  touched(page);
  if (holds) models[page]->revision = pageRev(page);
}

void Doc::touchedAll() {
  reachedAll = true;
  forgetLeads(*this, -1);
  running.known = false;
  revision++;
  pageRevision.clear();
  pageRevision[-1] = revision;
  for (auto& entry : stext) fz_drop_stext_page(ctx(), entry.second);
  stext.clear();
  models.clear();
}

int Doc::pageRev(int page) const {
  int rev = 1;
  auto all = pageRevision.find(-1);
  if (all != pageRevision.end()) rev = all->second;
  auto own = pageRevision.find(page);
  if (own != pageRevision.end() && own->second > rev) rev = own->second;
  return rev;
}

Doc& docOf(const json& request) {
  const int id = request.value("doc", 0);
  auto found = g_docs.find(id);
  if (found == g_docs.end()) throw Error("no-document", "That document is not open.");
  return *found->second;
}

int pageOf(Doc& doc, const json& request) {
  if (!request.contains("page") || !request["page"].is_number_integer())
    throw Error("bad-request", "page is needed.");
  const int page = request["page"].get<int>();
  int count = 0;
  guard([&] { count = pdf_count_pages(ctx(), doc.pdf); });
  if (page < 0 || page >= count) throw Error("no-page", "There is no such page.");
  return page;
}

void closeDocument(int id) { g_docs.erase(id); }

json openDocument(const json& request) {
  const std::string path = request.value("path", "");
  if (path.empty()) throw Error("bad-request", "path is needed.");
  fz_context* c = ctx();
  auto doc = std::make_unique<Doc>();
  doc->path = path;
  bool isPdf = true;
  guard([&] {
    fz_buffer* data = nullptr;
    fz_stream* stream = nullptr;
    fz_var(data);
    fz_var(stream);
    fz_try(c) {
      // The whole file is read, so the file on disk stays free to replace.
      data = fz_read_file(c, path.c_str());
      unsigned char* bytes = nullptr;
      const size_t n = fz_buffer_storage(c, data, &bytes);
      isPdf = false;
      for (size_t i = 0; i + 5 <= n && i < 1024; i++) {
        if (std::memcmp(bytes + i, "%PDF-", 5) == 0) {
          isPdf = true;
          break;
        }
      }
      if (isPdf) {
        stream = fz_open_buffer(c, data);
        doc->pdf = pdf_open_document_with_stream(c, stream);
      }
    }
    fz_always(c) {
      fz_drop_stream(c, stream);
      fz_drop_buffer(c, data);
    }
    fz_catch(c) fz_rethrow(c);
  });
  if (!isPdf) throw Error("not-pdf", "This file is not a PDF.");

  guard([&] { doc->locked = pdf_needs_password(c, doc->pdf) != 0; });
  doc->id = g_nextDoc++;
  Doc& d = *doc;
  g_docs[d.id] = std::move(doc);
  if (d.locked) {
    const std::string password = request.value("password", "");
    if (!password.empty()) {
      try {
        return unlockDocument(d, request);
      } catch (const Error& e) {
        if (e.code != "wrong-password") throw;
      }
    }
    return {{"doc", d.id}, {"locked", true}, {"path", d.path}};
  }
  // An owner-only password leaves the file readable: note that it is set.
  guard([&] { d.authenticated = pdf_authenticate_password(c, d.pdf, ""); });
  afterUnlock(d);
  return documentInfo(d);
}

json unlockDocument(Doc& doc, const json& request) {
  const std::string password = request.value("password", "");
  fz_context* c = ctx();
  int result = 0;
  guard([&] { result = pdf_authenticate_password(c, doc.pdf, password.c_str()); });
  if (!result) throw Error("wrong-password", "That password does not open this file.");
  doc.authenticated = result;
  doc.password = password;
  if (doc.locked) {
    doc.locked = false;
    afterUnlock(doc);
  }
  return documentInfo(doc);
}

json documentInfo(Doc& doc) {
  if (doc.locked) return {{"doc", doc.id}, {"locked", true}, {"path", doc.path}};
  fz_context* c = ctx();
  json sizes = json::array();
  int count = 0;
  guard([&] { count = pdf_count_pages(c, doc.pdf); });
  for (int i = 0; i < count; i++) {
    fz_rect box = fz_empty_rect;
    try {
      guard([&] {
        pdf_page* pg = pdf_load_page(c, doc.pdf, i);
        fz_try(c) box = pdf_bound_page(c, pg, FZ_CROP_BOX);
        fz_always(c) fz_drop_page(c, &pg->super);
        fz_catch(c) fz_rethrow(c);
      });
    } catch (const Error&) {
      box = fz_make_rect(0, 0, 595, 842);  // a broken page still gets a place
    }
    sizes.push_back({std::round((box.x1 - box.x0) * 100) / 100, std::round((box.y1 - box.y0) * 100) / 100});
  }
  int permissions = -1, repaired = 0, fields = 0, xfa = 0, steps = 0, position = 0, canUndo = 0, canRedo = 0;
  guard([&] {
    permissions = pdf_document_permissions(c, doc.pdf);
    repaired = pdf_was_repaired(c, doc.pdf);
    pdf_obj* form = pdf_dict_getp(c, pdf_trailer(c, doc.pdf), "Root/AcroForm");
    fields = pdf_array_len(c, pdf_dict_get(c, form, PDF_NAME(Fields)));
    xfa = pdf_dict_get(c, form, PDF_NAME(XFA)) != nullptr;
    position = pdf_undoredo_state(c, doc.pdf, &steps);
    canUndo = pdf_can_undo(c, doc.pdf);
    canRedo = pdf_can_redo(c, doc.pdf);
  });
  // The name a PDF gives itself: it stays the same when the file is moved,
  // and when it is saved again.
  std::string id;
  guard([&] {
    pdf_obj* const own = pdf_array_get(c, pdf_dict_get(c, pdf_trailer(c, doc.pdf), PDF_NAME(ID)), 0);
    const unsigned char* const bytes = reinterpret_cast<const unsigned char*>(pdf_to_str_buf(c, own));
    for (size_t i = 0, n = std::min<size_t>(pdf_to_str_len(c, own), 32); i < n; i++) {
      id += "0123456789abcdef"[bytes[i] >> 4];
      id += "0123456789abcdef"[bytes[i] & 15];
    }
  });
  // The file as the last save left it, where that save set or took off a
  // password: whoever did that has every right over it.
  const bool left = !doc.protectAs.empty();
  const std::string encryption = doc.protectAs == "password" ? "Standard V5 R6 256-bit AES"
                                 : doc.protectAs == "none"   ? "None"
                                                             : meta(doc, FZ_META_ENCRYPTION);
  const bool encrypted = !encryption.empty() && encryption != "None";
  const bool free = left || !encrypted || (doc.authenticated & 4) != 0;
  return {
      {"doc", doc.id},
      {"locked", false},
      {"path", doc.path},
      {"pages", count},
      {"sizes", std::move(sizes)},
      {"title", meta(doc, FZ_META_INFO_TITLE)},
      {"author", meta(doc, FZ_META_INFO_AUTHOR)},
      {"producer", meta(doc, FZ_META_INFO_PRODUCER)},
      {"creator", meta(doc, FZ_META_INFO_CREATOR)},
      {"format", meta(doc, FZ_META_FORMAT)},
      {"encrypted", encrypted},
      {"encryption", encryption},
      // 2: opened with the user password, 4: with the owner password.
      {"password", doc.authenticated},
      {"restricted", !left && encrypted && (doc.authenticated & 4) == 0 &&
                         (permissions & (PDF_PERM_MODIFY | PDF_PERM_COPY | PDF_PERM_PRINT)) !=
                             (PDF_PERM_MODIFY | PDF_PERM_COPY | PDF_PERM_PRINT)},
      // What may be done now: everything, unless the file is protected and
      // was not opened with its owner password.
      {"mayPrint", free || (permissions & PDF_PERM_PRINT) != 0},
      {"mayCopy", free || (permissions & PDF_PERM_COPY) != 0},
      {"mayChange", free || (permissions & PDF_PERM_MODIFY) != 0},
      {"mayFill", free || (permissions & (PDF_PERM_FORM | PDF_PERM_ANNOTATE | PDF_PERM_MODIFY)) != 0},
      {"mayComment", free || (permissions & PDF_PERM_ANNOTATE) != 0},
      {"mayArrange", free || (permissions & (PDF_PERM_MODIFY | PDF_PERM_ASSEMBLE)) != 0},
      {"mayUnprotect", free},
      {"id", id},
      {"repaired", repaired != 0},
      {"fields", fields},
      {"xfa", xfa != 0},
      {"revision", doc.revision},
      {"changed", position != doc.savedStep},
      {"canUndo", canUndo != 0},
      {"canRedo", canRedo != 0},
  };
}

void requirePermission(Doc& doc, int permission, const char* refusal) {
  fz_context* c = ctx();
  int permissions = -1;
  bool encrypted = false;
  guard([&] {
    permissions = pdf_document_permissions(c, doc.pdf);
    encrypted = doc.pdf->crypt != nullptr;
  });
  // Whoever has the owner password may do everything; a file that is not
  // protected has no restrictions to keep to.
  if (!encrypted || (doc.authenticated & 4) != 0 || (permissions & permission) != 0) return;
  throw Error("restricted", refusal);
}

static void forgetDonors(Doc& doc) {
  // Undo can take a font this session added out of the file again.
  fz_context* c = ctx();
  for (auto& entry : doc.donors) {
    fz_drop_font(c, entry.second.font);
    pdf_drop_obj(c, entry.second.ref);
  }
  doc.donors.clear();
  // MuPDF remembers what it added too, by the font's or picture's bytes.
  // It only frees the tables, so empty them here for it to start again.
  fz_try(c) pdf_drop_resource_tables(c, doc.pdf);
  fz_catch(c) fz_ignore_error(c);
  doc.pdf->resources.fonts = nullptr;
  doc.pdf->resources.images = nullptr;
  doc.pdf->resources.colorspaces = nullptr;
}

void beginOperation(Doc& doc, const char* title) {
  if (doc.depth > 0) {
    doc.depth++;
    return;
  }
  fz_context* c = ctx();
  int steps = 0, position = 0;
  guard([&] {
    position = pdf_undoredo_state(c, doc.pdf, &steps);
    pdf_begin_operation(c, doc.pdf, title);
  });
  doc.depth = 1;
  doc.position = position;
  doc.running = {};
  doc.running.known = true;
  // A new step after undoing past the saved one: that state is gone.
  if (position < doc.savedStep) doc.savedStep = -1;
}

// A font's list of widths changed in the file: MuPDF keeps each font as it
// first read it, so let it read them again.
static void forgetWidths(Doc& doc) {
  if (!doc.widthsAdded) return;
  doc.widthsAdded = false;
  fz_context* c = ctx();
  fz_try(c) pdf_empty_store(c, doc.pdf);
  fz_catch(c) fz_ignore_error(c);
  doc.models.clear();
  doc.fonts.clear();
}

void endOperation(Doc& doc, bool keep) {
  if (--doc.depth > 0) return;
  fz_context* c = ctx();
  Doc::Step step = std::move(doc.running);
  doc.running = {};
  if (keep) {
    int steps = 0, position = 0;
    guard([&] {
      pdf_end_operation(c, doc.pdf);
      position = pdf_undoredo_state(c, doc.pdf, &steps);
    });
    step.added = step.added || doc.widthsAdded;
    if (step.added) step.read.clear();
    forgetWidths(doc);
    if (position > doc.position) {
      doc.steps.resize(static_cast<size_t>(position) - 1);
      doc.steps.push_back(std::move(step));
      // Pages take room: what was read of them is kept for a few steps back.
      if (doc.steps.size() > 4) doc.steps[doc.steps.size() - 5].read.clear();
    }
  } else {
    bool clean = true;
    fz_var(clean);
    doc.widthsAdded = true;
    forgetWidths(doc);
    fz_try(c) pdf_abandon_operation(c, doc.pdf);
    fz_catch(c) {
      fz_ignore_error(c);
      clean = false;
    }
    forgetDonors(doc);
    // The pages are as they were, and what was read of them holds.
    for (const auto& page : step.pages) {
      doc.pageRevision[page.first] = page.second;
      doc.reached.erase(page.first);
      forgetLeads(doc, page.first);
    }
    if (step.leads) doc.led = false;
    if (!clean) doc.touchedAll();
  }
}

json undoRedo(Doc& doc, bool redo) {
  fz_context* c = ctx();
  bool done = false;
  int count = 0, position = 0;
  guard([&] {
    position = pdf_undoredo_state(c, doc.pdf, &count);
    if (redo ? pdf_can_redo(c, doc.pdf) : pdf_can_undo(c, doc.pdf)) {
      if (redo)
        pdf_redo(c, doc.pdf);
      else
        pdf_undo(c, doc.pdf);
      done = true;
    }
  });
  if (done) {
    const size_t at = static_cast<size_t>(redo ? position : position - 1);
    Doc::Step* step = at < doc.steps.size() && doc.steps[at].known ? &doc.steps[at] : nullptr;
    if (!step || step->added) {
      forgetDonors(doc);
      doc.widthsAdded = true;  // the lists of widths may have gone back or forth with it
      forgetWidths(doc);
    }
    if (!step) {
      doc.touchedAll();
    } else {
      doc.led = doc.led || step->leads;
      // An entry of the contents may have come or gone.
      if (step->leads) forgetLeads(doc, -1);
      // Each of its pages is as it was read on the other side of the step.
      std::map<int, std::shared_ptr<PageModel>> read;
      for (const auto& entry : step->pages) {
        const int page = entry.first;
        const auto now = doc.models.find(page);
        if (!step->added && now != doc.models.end() && now->second->revision == doc.pageRev(page)) read[page] = now->second;
        doc.touched(page);
        const auto then = step->read.find(page);
        if (then == step->read.end()) continue;
        then->second->revision = doc.pageRev(page);
        doc.models[page] = then->second;
      }
      step->read = std::move(read);
    }
  }
  json info = historyOf(doc);
  info["done"] = done;
  return info;
}

json historyOf(Doc& doc) {
  fz_context* c = ctx();
  json steps = json::array();
  int count = 0, position = 0, canUndo = 0, canRedo = 0;
  guard([&] {
    position = pdf_undoredo_state(c, doc.pdf, &count);
    for (int i = 0; i < count; i++) {
      const char* title = pdf_undoredo_step(c, doc.pdf, i);
      steps.push_back(title ? title : "");
    }
    canUndo = pdf_can_undo(c, doc.pdf);
    canRedo = pdf_can_redo(c, doc.pdf);
  });
  return {{"steps", std::move(steps)},
          {"position", position},
          {"canUndo", canUndo != 0},
          {"canRedo", canRedo != 0},
          {"changed", position != doc.savedStep},
          {"revision", doc.revision}};
}

namespace {

// How far two renderings of a page differ: the largest channel difference.
int pageDifference(pdf_document* a, pdf_document* b, int page) {
  fz_context* c = ctx();
  int worst = 0;
  fz_pixmap* pa = nullptr;
  fz_pixmap* pb = nullptr;
  fz_var(pa);
  fz_var(pb);
  fz_var(worst);
  fz_try(c) {
    pa = fz_new_pixmap_from_page_number(c, &a->super, page, fz_scale(1.5f, 1.5f), fz_device_rgb(c), 0);
    pb = fz_new_pixmap_from_page_number(c, &b->super, page, fz_scale(1.5f, 1.5f), fz_device_rgb(c), 0);
    if (pa->w != pb->w || pa->h != pb->h || pa->stride != pb->stride) {
      worst = 255;
    } else {
      const size_t n = static_cast<size_t>(pa->stride) * pa->h;
      for (size_t i = 0; i < n; i++) {
        const int d = std::abs(int(pa->samples[i]) - int(pb->samples[i]));
        if (d > worst) worst = d;
      }
    }
  }
  fz_always(c) {
    fz_drop_pixmap(c, pa);
    fz_drop_pixmap(c, pb);
  }
  fz_catch(c) fz_rethrow(c);
  return worst;
}

pdf_document* snapshot(Doc& doc) {
  fz_context* c = ctx();
  pdf_document* copy = nullptr;
  fz_buffer* data = nullptr;
  fz_output* out = nullptr;
  fz_stream* stream = nullptr;
  fz_var(copy);
  fz_var(data);
  fz_var(out);
  fz_var(stream);
  fz_try(c) {
    pdf_write_options options = pdf_default_write_options;
    options.do_encrypt = PDF_ENCRYPT_KEEP;
    data = fz_new_buffer(c, 1 << 16);
    out = fz_new_output_with_buffer(c, data);
    // MuPDF counts the open document's changes as settled once it has
    // written them, and an undo after that leaves them on the page. The
    // open document was not saved, only copied, so it keeps its count.
    const int unsettled = doc.pdf->num_incremental_sections;
    fz_try(c) pdf_write_document(c, doc.pdf, out, &options);
    fz_always(c) doc.pdf->num_incremental_sections = unsettled;
    fz_catch(c) fz_rethrow(c);
    fz_close_output(c, out);
    stream = fz_open_buffer(c, data);
    copy = pdf_open_document_with_stream(c, stream);
    if (pdf_needs_password(c, copy) && !pdf_authenticate_password(c, copy, doc.password.c_str()))
      fz_throw(c, FZ_ERROR_GENERIC, "the copy to save could not be unlocked");
  }
  fz_always(c) {
    fz_drop_stream(c, stream);
    fz_drop_output(c, out);
    fz_drop_buffer(c, data);
  }
  fz_catch(c) {
    pdf_drop_document(c, copy);
    fz_rethrow(c);
  }
  return copy;
}

}  // namespace

json saveDocument(Doc& doc, const json& request) {
  fz_context* c = ctx();
  const std::string path = request.value("path", doc.path);
  const std::string asked = request.value("protect", "keep");
  if (asked != "keep" && asked != "none" && asked != "password")
    throw Error("bad-request", "protect is keep, none or password.");
  // As it is: as the last save that changed the protection left it.
  const bool asLeft = asked == "keep" && !doc.protectAs.empty();
  const std::string protect = asLeft ? doc.protectAs : asked;
  const std::string userPassword = asLeft ? doc.protectUser : request.value("userPassword", "");
  const std::string ownerPassword = asLeft ? doc.protectOwner : request.value("ownerPassword", "");
  if (protect == "password" && userPassword.empty() && ownerPassword.empty())
    throw Error("bad-request", "A password is needed to protect the file.");
  if (userPassword.size() > 120 || ownerPassword.size() > 120)
    throw Error("bad-request", "That password is too long.");

  // The open document keeps its undo history: a copy of it is what is
  // cleaned and written.
  std::string fontsNote;
  pdf_document* copy = nullptr;
  guard([&] { copy = snapshot(doc); });
  std::string temp;
  try {
    if (doc.fontsAdded && request.value("subset", true)) {
      // Cut the fonts this session added down to the glyphs used. MuPDF's
      // subsetter looks at every font on the page, so check that the pages
      // still draw the same, and keep the whole fonts if they do not.
      pdf_document* slim = nullptr;
      guard([&] { slim = snapshot(doc); });
      bool same = true;
      try {
        guard([&] {
          pdf_subset_fonts(c, slim, 0, nullptr);
          const int pages = pdf_count_pages(c, slim);
          for (int i = 0; i < pages && same; i++) same = pageDifference(copy, slim, i) <= 8;
        });
      } catch (const Error&) {
        same = false;
      }
      if (same) {
        pdf_drop_document(c, copy);
        copy = slim;
        fontsNote = "subset";
      } else {
        pdf_drop_document(c, slim);
        fontsNote = "whole";
      }
    }
    temp = path + ".palimpsest-saving";
    guard([&] {
      pdf_write_options options = pdf_default_write_options;
      options.do_garbage = 3;
      options.do_compress = 1;
      options.do_compress_images = 1;
      options.do_compress_fonts = 1;
      if (protect == "keep") {
        options.do_encrypt = PDF_ENCRYPT_KEEP;
      } else if (protect == "none") {
        options.do_encrypt = PDF_ENCRYPT_NONE;
      } else {
        options.do_encrypt = PDF_ENCRYPT_AES_256;
        options.permissions = ~0;
        std::snprintf(options.upwd_utf8, sizeof options.upwd_utf8, "%s", userPassword.c_str());
        std::snprintf(options.opwd_utf8, sizeof options.opwd_utf8, "%s",
                      ownerPassword.empty() ? userPassword.c_str() : ownerPassword.c_str());
      }
      pdf_save_document(c, copy, temp.c_str(), &options);
    });
  } catch (...) {
    pdf_drop_document(c, copy);
    std::error_code ec;
    if (!temp.empty()) fs::remove(pathOf(temp), ec);
    throw;
  }
  pdf_drop_document(c, copy);
  std::error_code ec;
  fs::rename(pathOf(temp), pathOf(path), ec);
  if (ec) {
    const std::string why = ec.message();
    fs::remove(pathOf(temp), ec);
    throw Error("write", "The file could not be written there: " + why);
  }
  // A copy leaves the open document on its own file, with whatever is not
  // saved there yet.
  const bool asCopy = request.value("copy", false);
  int steps = 0, position = 0;
  guard([&] { position = pdf_undoredo_state(c, doc.pdf, &steps); });
  if (!asCopy) {
    doc.savedStep = position;
    doc.savedRevision = doc.revision;
    doc.path = path;
    if (asked != "keep") {
      doc.protectAs = protect;
      doc.protectUser = userPassword;
      doc.protectOwner = ownerPassword;
    }
  }
  json result = {{"path", path}, {"changed", position != doc.savedStep}};
  if (!fontsNote.empty()) result["fonts"] = fontsNote;
  std::error_code sizeError;
  const auto size = fs::file_size(pathOf(path), sizeError);
  if (!sizeError) result["bytes"] = size;
  return result;
}

}  // namespace palimpsest
