// The document's own table of contents as the person changes it: an entry more,
// another name for one, another place in the list or in the file, one less.
#include "engine.h"

#include <algorithm>
#include <cmath>
#include <cstring>

namespace palimpsest {

namespace {

constexpr int kMost = 200000;  // entries that are looked through; a damaged list may go in a ring

pdf_obj* rootOf(fz_context* c, Doc& doc) { return pdf_dict_getp(c, pdf_trailer(c, doc.pdf), "Root/Outlines"); }

// How many entries stand under this one, with all of theirs that show.
int showing(fz_context* c, pdf_obj* parent) {
  int count = 0, left = kMost;
  for (pdf_obj* one = pdf_dict_get(c, parent, PDF_NAME(First)); one && --left > 0; one = pdf_dict_get(c, one, PDF_NAME(Next)))
    count += 1 + std::max(0, pdf_dict_get_int(c, one, PDF_NAME(Count)));
  return count;
}

// An entry came or went under `parent`: the numbers a reader goes by, up to
// the head of the list. One that is shown closed stays so.
void countAgain(fz_context* c, pdf_obj* parent) {
  for (int depth = 0; parent && depth < 64; depth++, parent = pdf_dict_get(c, parent, PDF_NAME(Parent))) {
    const int count = showing(c, parent);
    if (count == 0) {
      for (pdf_obj* key : {PDF_NAME(First), PDF_NAME(Last), PDF_NAME(Count)}) pdf_dict_del(c, parent, key);
      continue;
    }
    pdf_dict_put_int(c, parent, PDF_NAME(Count), pdf_dict_get_int(c, parent, PDF_NAME(Count)) < 0 ? -count : count);
  }
}

// Takes an entry out of the list, with what stands under it.
void takeOut(fz_context* c, pdf_obj* item) {
  pdf_obj* const parent = pdf_dict_get(c, item, PDF_NAME(Parent));
  pdf_obj* const before = pdf_dict_get(c, item, PDF_NAME(Prev));
  pdf_obj* const after = pdf_dict_get(c, item, PDF_NAME(Next));
  auto lead = [&](pdf_obj* from, pdf_obj* key, pdf_obj* to) {
    if (to)
      pdf_dict_put(c, from, key, to);
    else
      pdf_dict_del(c, from, key);
  };
  if (before)
    lead(before, PDF_NAME(Next), after);
  else if (parent)
    lead(parent, PDF_NAME(First), after);
  if (after)
    lead(after, PDF_NAME(Prev), before);
  else if (parent)
    lead(parent, PDF_NAME(Last), before);
  for (pdf_obj* key : {PDF_NAME(Prev), PDF_NAME(Next)}) pdf_dict_del(c, item, key);
}

// Puts an entry under `parent`, after `before`, or first of all.
void putIn(fz_context* c, pdf_obj* item, pdf_obj* parent, pdf_obj* before) {
  pdf_obj* const after = before ? pdf_dict_get(c, before, PDF_NAME(Next)) : pdf_dict_get(c, parent, PDF_NAME(First));
  // From here on the entry keeps what comes after it.
  if (after) pdf_dict_put(c, item, PDF_NAME(Next), after);
  if (before) pdf_dict_put(c, item, PDF_NAME(Prev), before);
  pdf_dict_put(c, item, PDF_NAME(Parent), parent);
  pdf_obj* const next = pdf_dict_get(c, item, PDF_NAME(Next));
  if (next)
    pdf_dict_put(c, next, PDF_NAME(Prev), item);
  else
    pdf_dict_put(c, parent, PDF_NAME(Last), item);
  if (before)
    pdf_dict_put(c, before, PDF_NAME(Next), item);
  else
    pdf_dict_put(c, parent, PDF_NAME(First), item);
}

std::string titleOf(const json& request) {
  std::string out;
  for (const char ch : request.value("title", "")) {
    const bool white = static_cast<unsigned char>(ch) <= 32;
    if (white && (out.empty() || out.back() == ' ')) continue;
    out += white ? ' ' : ch;
  }
  while (!out.empty() && out.back() == ' ') out.pop_back();
  if (out.empty()) throw Error("bad-request", "An entry of the contents needs a name.");
  return out;
}

// One change of the contents: a step by itself, or `within` one that makes
// several.
json change(Doc& doc, const json& request, bool within) {
  fz_context* c = ctx();
  // The entry of a number, held on to; the list itself for 0.
  auto entryOf = [&](int num) {
    pdf_obj* found = nullptr;
    guard([&] {
      pdf_obj* const root = rootOf(c, doc);
      if (num == 0) {
        found = pdf_keep_obj(c, root);
        return;
      }
      if (num < 0 || num >= pdf_xref_len(c, doc.pdf)) return;
      pdf_obj* const ref = pdf_new_indirect(c, doc.pdf, num, 0);
      pdf_obj* up = ref;
      // It stands in this list only if the way up leads to the head of it.
      for (int i = 0; i < 64 && pdf_is_dict(c, up); i++) {
        up = pdf_dict_get(c, up, PDF_NAME(Parent));
        if (up && pdf_objcmp_resolve(c, up, root) == 0) {
          found = ref;
          return;
        }
      }
      pdf_drop_obj(c, ref);
    });
    if (!found && num != 0) throw Error("no-item", "There is no such entry in the contents any more.");
    return Held(found);
  };
  const bool adds = request.contains("add");
  const json what = adds ? request["add"] : request;
  if (!what.is_object()) throw Error("bad-request", "What is to be added is not said.");
  const int entry = adds ? 0 : request.value("entry", 0);
  if (!adds && entry == 0) throw Error("no-item", "Which entry of the contents is not said.");
  Held item = adds ? Held(nullptr) : entryOf(entry);

  // Where it is to stand.
  const bool goes = adds || request.contains("move");
  const json spot = adds ? what : request.value("move", json::object());
  Held before(nullptr), parent(nullptr);
  if (goes) {
    const int after = spot.value("after", 0);
    before = after != 0 ? entryOf(after) : Held(nullptr);
    if (after != 0) {
      pdf_obj* up = nullptr;
      guard([&] { up = pdf_keep_obj(c, pdf_dict_get(c, before.get(), PDF_NAME(Parent))); });
      parent = Held(up);
    } else {
      parent = entryOf(spot.value("under", 0));
    }
    if (!adds) {
      bool itself = false;
      guard([&] {
        for (pdf_obj* at : {parent.get(), before.get()})
          for (int i = 0; at && i < 64; i++, at = pdf_dict_get(c, at, PDF_NAME(Parent))) itself = itself || pdf_objcmp(c, at, item.get()) == 0;
      });
      if (itself) throw Error("bad-request", "An entry cannot stand under itself.");
    }
  }

  // Where it leads, and what it is called.
  const bool leads = what.contains("to") && what["to"].is_object();
  if (adds && !leads) throw Error("bad-request", "An entry of the contents leads to a page.");
  std::map<int, Held> refs;
  int to = -1;
  float height = 0;
  if (leads) {
    to = pageOf(doc, what["to"]);
    const auto model = modelOf(doc, to);
    const float y = std::clamp(what["to"].value("y", model->bounds.y0), model->bounds.y0, model->bounds.y1);
    height = fz_transform_point_xy(model->bounds.x0, y, fz_invert_matrix(model->pageCtm)).y;
    refs = refsOf(doc, {to});
  }
  const std::string title = adds || request.contains("title") ? titleOf(what) : "";

  int number = entry;
  const char* const step = adds                           ? "Add to the contents"
                           : request.value("remove", false) ? "Remove from the contents"
                           : goes                           ? "Move in the contents"
                                                            : "Change the contents";
  const auto run = [&] {
    guard([&] {
      pdf_obj *made = nullptr, *ref = nullptr, *head = nullptr;
      fz_var(made);
      fz_var(ref);
      fz_var(head);
      fz_try(c) {
        pdf_obj* one = item.get();
        pdf_obj* under = parent.get();
        if (request.value("remove", false)) {
          pdf_obj* const was = pdf_dict_get(c, one, PDF_NAME(Parent));
          takeOut(c, one);
          countAgain(c, was);
          pdf_dict_del(c, one, PDF_NAME(Parent));
        } else {
          if (adds) {
            made = pdf_new_dict(c, doc.pdf, 6);
            one = ref = pdf_add_object(c, doc.pdf, made);
            number = pdf_to_num(c, one);
          }
          if (!title.empty()) pdf_dict_put_text_string(c, one, PDF_NAME(Title), title.c_str());
          if (leads) {
            for (const char* key : {"A", "Dest", "SE"}) pdf_dict_dels(c, one, key);
            pdf_obj* const place = pdf_dict_put_array(c, one, PDF_NAME(Dest), 5);
            pdf_array_push(c, place, refs.at(to).get());
            pdf_array_push(c, place, PDF_NAME(XYZ));
            pdf_array_push(c, place, PDF_NULL);
            pdf_array_push_real(c, place, height);
            pdf_array_push(c, place, PDF_NULL);
          }
          if (goes && !under) {
            // The first entry of a file that has no contents yet.
            head = pdf_add_new_dict(c, doc.pdf, 4);
            pdf_dict_put(c, head, PDF_NAME(Type), PDF_NAME(Outlines));
            pdf_dict_put(c, pdf_dict_get(c, pdf_trailer(c, doc.pdf), PDF_NAME(Root)), PDF_NAME(Outlines), head);
            under = head;
          }
          if (goes) {
            pdf_obj* const was = adds ? nullptr : pdf_dict_get(c, one, PDF_NAME(Parent));
            pdf_obj* const held = pdf_keep_obj(c, was);
            fz_try(c) {
              if (!adds) {
                takeOut(c, one);
                countAgain(c, held);
              }
              putIn(c, one, under, before.get());
              countAgain(c, under);
            }
            fz_always(c) pdf_drop_obj(c, held);
            fz_catch(c) fz_rethrow(c);
          }
        }
      }
      fz_always(c) {
        pdf_drop_obj(c, head);
        pdf_drop_obj(c, ref);
        pdf_drop_obj(c, made);
      }
      fz_catch(c) fz_rethrow(c);
    });
    forgetLeads(doc, -1);
    doc.revision++;
    doc.running.leads = doc.led = true;
  };
  if (within)
    run();
  else
    operation(doc, step, run);
  return {{"changed", true}, {"entry", number}, {"revision", doc.revision}};
}
}  // namespace

// Changes the contents as one step. An entry is named by the number outlineOf
// tells, and 0 is the list itself:
//   {add: {title, to: {page, y}, under?, after?}}
//   {entry, title?, to?: {page, y}}
//   {entry, move: {under?, after?}}   {entry, remove: true}
//   {list: [{title, to, level?}], anew?}   several after what is there, or in
//        its place; one of level 2 stands under the last of level 1
// `after` 0 is the first place under `under`.
json editContents(Doc& doc, const json& request) {
  if (!request.contains("list")) return change(doc, request, false);
  const json& list = request["list"];
  if (!list.is_array() || list.empty() || list.size() > 2000)
    throw Error("bad-request", "The entries of the contents are missing, or too many.");
  const bool anew = request.value("anew", false);
  json made = json::array();
  operation(doc, anew ? "Make the contents" : "Add to the contents", [&] {
    int last = 0;
    const json now = outlineOf(doc)["outline"];
    for (const json& one : now) {
      const int entry = one.value("entry", 0);
      if (anew)
        change(doc, {{"entry", entry}, {"remove", true}}, true);
      else
        last = entry;
    }
    // The entry that came last on each level: the next one of that level goes
    // after it, and one deeper under it.
    std::vector<int> on = {last};
    for (const json& one : list) {
      const size_t depth = std::min<size_t>(std::max(1, one.value("level", 1)) - 1, on[0] ? on.size() : 0);
      json add = {{"title", one.value("title", "")}, {"to", one.value("to", json::object())}};
      if (depth < on.size() && on[depth])
        add["after"] = on[depth];
      else if (depth > 0)
        add["under"] = on[depth - 1];
      const int entry = change(doc, {{"add", add}}, true)["entry"];
      on.resize(depth);
      on.push_back(entry);
      made.push_back(entry);
    }
  });
  return {{"changed", true}, {"made", std::move(made)}, {"revision", doc.revision}};
}

}  // namespace palimpsest
