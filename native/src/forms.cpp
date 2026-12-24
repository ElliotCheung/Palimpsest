// Form fields: what a page has, and filling them in.
#include "engine.h"

namespace palimpsest {

namespace {

const char* typeName(enum pdf_widget_type type) {
  switch (type) {
    case PDF_WIDGET_TYPE_TEXT: return "text";
    case PDF_WIDGET_TYPE_CHECKBOX: return "checkbox";
    case PDF_WIDGET_TYPE_RADIOBUTTON: return "radio";
    case PDF_WIDGET_TYPE_COMBOBOX: return "combo";
    case PDF_WIDGET_TYPE_LISTBOX: return "list";
    case PDF_WIDGET_TYPE_BUTTON: return "button";
    case PDF_WIDGET_TYPE_SIGNATURE: return "signature";
    default: return "other";
  }
}

bool isOn(fz_context* c, pdf_annot* widget) {
  pdf_obj* state = pdf_dict_get(c, pdf_annot_obj(c, widget), PDF_NAME(AS));
  return state && !pdf_name_eq(c, state, PDF_NAME(Off));
}

}  // namespace

json widgetsOf(Doc& doc, const json& request) {
  const int page = pageOf(doc, request);
  fz_context* c = ctx();
  json list = json::array();
  guard([&] {
    pdf_page* pg = nullptr;
    char* name = nullptr;
    fz_var(pg);
    fz_var(name);
    fz_try(c) {
      pg = pdf_load_page(c, doc.pdf, page);
      int index = 0;
      for (pdf_annot* w = pdf_first_widget(c, pg); w; w = pdf_next_widget(c, w), index++) {
        pdf_obj* obj = pdf_annot_obj(c, w);
        const enum pdf_widget_type type = pdf_widget_type(c, w);
        const int flags = pdf_field_flags(c, obj);
        name = pdf_load_field_name(c, obj);
        json item = {{"widget", index},
                     {"type", typeName(type)},
                     {"name", name ? name : ""},
                     {"box", rectJson(pdf_bound_widget(c, w))},
                     {"readOnly", (flags & PDF_FIELD_IS_READ_ONLY) != 0}};
        fz_free(c, name);
        name = nullptr;
        const char* label = pdf_field_label(c, obj);
        if (label && *label) item["label"] = label;
        if (type == PDF_WIDGET_TYPE_CHECKBOX || type == PDF_WIDGET_TYPE_RADIOBUTTON) {
          item["on"] = isOn(c, w);
        } else if (type != PDF_WIDGET_TYPE_BUTTON && type != PDF_WIDGET_TYPE_SIGNATURE) {
          const char* value = pdf_annot_field_value(c, w);
          item["value"] = value ? value : "";
        }
        if (type == PDF_WIDGET_TYPE_TEXT) {
          item["multiline"] = (flags & PDF_TX_FIELD_IS_MULTILINE) != 0;
          item["secret"] = (flags & PDF_TX_FIELD_IS_PASSWORD) != 0;
          const int max = pdf_text_widget_max_len(c, w);
          if (max > 0) item["max"] = max;
        }
        if (type == PDF_WIDGET_TYPE_COMBOBOX || type == PDF_WIDGET_TYPE_LISTBOX) {
          const int n = pdf_choice_widget_options(c, w, 0, nullptr);
          json options = json::array();
          if (n > 0 && n < 4096) {
            std::vector<const char*> names(n);
            pdf_choice_widget_options(c, w, 0, names.data());
            for (const char* s : names) options.push_back(s ? s : "");
          }
          item["options"] = std::move(options);
          item["typed"] = (flags & PDF_CH_FIELD_IS_EDIT) != 0;
        }
        list.push_back(std::move(item));
      }
    }
    fz_always(c) {
      fz_free(c, name);
      if (pg) fz_drop_page(c, &pg->super);
    }
    fz_catch(c) fz_rethrow(c);
  });
  return {{"page", page}, {"revision", doc.pageRev(page)}, {"widgets", std::move(list)}};
}

json setField(Doc& doc, const json& request) {
  const int page = pageOf(doc, request);
  const int index = request.value("widget", -1);
  fz_context* c = ctx();
  bool accepted = true, found = false, locked = false;
  operation(doc, "Fill in a field", [&] {
    guard([&] {
      pdf_page* pg = nullptr;
      fz_var(pg);
      fz_try(c) {
        pg = pdf_load_page(c, doc.pdf, page);
        int i = 0;
        for (pdf_annot* w = pdf_first_widget(c, pg); w; w = pdf_next_widget(c, w), i++) {
          if (i != index) continue;
          found = true;
          const enum pdf_widget_type type = pdf_widget_type(c, w);
          if (pdf_field_flags(c, pdf_annot_obj(c, w)) & PDF_FIELD_IS_READ_ONLY) {
            locked = true;
            break;
          }
          if (type == PDF_WIDGET_TYPE_CHECKBOX || type == PDF_WIDGET_TYPE_RADIOBUTTON) {
            const bool want = request.contains("on") ? request["on"].get<bool>() : !isOn(c, w);
            if (want != isOn(c, w)) pdf_toggle_widget(c, w);
          } else if (type == PDF_WIDGET_TYPE_TEXT) {
            const std::string value = request.value("value", "");
            accepted = pdf_set_text_field_value(c, w, value.c_str()) != 0;
          } else if (type == PDF_WIDGET_TYPE_COMBOBOX || type == PDF_WIDGET_TYPE_LISTBOX) {
            const std::string value = request.value("value", "");
            accepted = pdf_set_choice_field_value(c, w, value.c_str()) != 0;
          } else {
            locked = true;
          }
          break;
        }
        if (found && !locked) pdf_update_page(c, pg);
      }
      fz_always(c) {
        if (pg) fz_drop_page(c, &pg->super);
      }
      fz_catch(c) fz_rethrow(c);
    });
    if (!found) throw Error("no-item", "There is no such field on the page.");
    if (locked) throw Error("locked", "This field cannot be filled in.");
    // A field's script can change other fields, on other pages too.
    doc.touchedAll();
  });
  return {{"changed", true}, {"accepted", accepted}, {"revision", doc.revision}};
}

}  // namespace palimpsest
