// Fonts: which characters a document's own (usually subset) font can still
// set, and which font file on this computer stands in when it cannot.
#include "engine.h"
#include "para.h"

#include <algorithm>
#include <cctype>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <mutex>

namespace palimpsest {

namespace fs = std::filesystem;

std::string utf8(const std::u32string& text) {
  std::string out;
  for (char32_t ch : text) {
    if (ch < 0x80) {
      out += static_cast<char>(ch);
    } else if (ch < 0x800) {
      out += static_cast<char>(0xC0 | (ch >> 6));
      out += static_cast<char>(0x80 | (ch & 0x3F));
    } else if (ch < 0x10000) {
      out += static_cast<char>(0xE0 | (ch >> 12));
      out += static_cast<char>(0x80 | ((ch >> 6) & 0x3F));
      out += static_cast<char>(0x80 | (ch & 0x3F));
    } else {
      out += static_cast<char>(0xF0 | (ch >> 18));
      out += static_cast<char>(0x80 | ((ch >> 12) & 0x3F));
      out += static_cast<char>(0x80 | ((ch >> 6) & 0x3F));
      out += static_cast<char>(0x80 | (ch & 0x3F));
    }
  }
  return out;
}

std::u32string utf32(const std::string& text) {
  std::u32string out;
  size_t i = 0;
  const size_t n = text.size();
  while (i < n) {
    const unsigned char b = static_cast<unsigned char>(text[i]);
    char32_t ch = 0xFFFD;
    int extra = 0;
    if (b < 0x80) {
      ch = b;
    } else if ((b & 0xE0) == 0xC0) {
      ch = b & 0x1F;
      extra = 1;
    } else if ((b & 0xF0) == 0xE0) {
      ch = b & 0x0F;
      extra = 2;
    } else if ((b & 0xF8) == 0xF0) {
      ch = b & 0x07;
      extra = 3;
    }
    i++;
    for (int k = 0; k < extra; k++) {
      if (i >= n || (static_cast<unsigned char>(text[i]) & 0xC0) != 0x80) {
        ch = 0xFFFD;
        break;
      }
      ch = (ch << 6) | (static_cast<unsigned char>(text[i]) & 0x3F);
      i++;
    }
    out += ch;
  }
  return out;
}

// ---- the document's own fonts --------------------------------------------

FontInfo::~FontInfo() {
  fz_context* c = ctx();
  if (desc) pdf_drop_font(c, desc);
  if (obj) pdf_drop_obj(c, obj);
}

bool FontInfo::listed(uint32_t code, float* fromFile, float* fromFont) const {
  fz_context* c = ctx();
  const int cid = pdf_lookup_cmap(desc->encoding, code);
  bool found = false;
  float w = static_cast<float>(desc->dhmtx.w);
  for (int l = 0, r = desc->hmtx_len - 1; desc->hmtx && cid >= 0 && l <= r;) {
    const int mid = (l + r) / 2;
    if (cid < desc->hmtx[mid].lo) {
      r = mid - 1;
    } else if (cid > desc->hmtx[mid].hi) {
      l = mid + 1;
    } else {
      found = true;
      w = static_cast<float>(desc->hmtx[mid].w);
      break;
    }
  }
  if (fromFile) *fromFile = w;
  // A nought for a letter the text never used only fills a gap in the list.
  const bool has = found && (w != 0 || usedCodes.count(code) != 0);
  if (fromFont) {
    *fromFont = 0;
    if (!has && cid >= 0 && desc->font && !type3) {
      fz_try(c) {
        const int gid = pdf_font_cid_to_gid(c, desc, cid);
        if (gid > 0) *fromFont = fz_advance_glyph(c, desc->font, gid, 0) * 1000.0f;
      }
      fz_catch(c) {
        fz_ignore_error(c);
        *fromFont = 0;
      }
    }
  }
  return has;
}

float FontInfo::width(uint32_t code, int* cidOut) const {
  const int cid = pdf_lookup_cmap(desc->encoding, code);
  if (cidOut) *cidOut = cid;
  if (cid < 0) return 0;
  if (vertical) return static_cast<float>(pdf_lookup_vmtx(ctx(), desc, cid).w);
  // A file lists the widths of the letters its text uses. For any other
  // letter the list has nothing, and what a reader then takes is the file's
  // default: often a whole em, or no width at all. The font itself knows
  // better (and claim() writes that into the file before the letter is used).
  float fromFile = 0, fromFont = 0;
  if (listed(code, &fromFile, &fromFont)) return fromFile;
  return fromFont > 0 ? fromFont : fromFile;
}

void FontInfo::claim(Doc& doc, uint32_t code) {
  if (!obj || !desc || vertical || type3) return;
  float fromFile = 0, fromFont = 0;
  if (listed(code, &fromFile, &fromFont) || fromFont <= 0 || std::fabs(fromFont - fromFile) < 0.5f) {
    usedCodes.insert(code);
    return;
  }
  fz_context* c = ctx();
  const int cid = pdf_lookup_cmap(desc->encoding, code);
  const double w = std::round(static_cast<double>(fromFont) * 10.0) / 10.0;
  bool wrote = false;
  guard([&] {
    if (composite) {
      pdf_obj* descendant = pdf_array_get(c, pdf_dict_get(c, obj, PDF_NAME(DescendantFonts)), 0);
      if (!pdf_is_dict(c, descendant)) return;
      pdf_obj* widths = pdf_dict_get(c, descendant, PDF_NAME(W));
      if (!pdf_is_array(c, widths)) widths = pdf_dict_put_array(c, descendant, PDF_NAME(W), 8);
      pdf_array_push_int(c, widths, cid);
      pdf_obj* one = pdf_new_array(c, doc.pdf, 1);
      fz_try(c) pdf_array_push_real(c, one, w);
      fz_catch(c) {
        pdf_drop_obj(c, one);
        fz_rethrow(c);
      }
      pdf_array_push_drop(c, widths, one);
      wrote = true;
    } else {
      pdf_obj* widths = pdf_dict_get(c, obj, PDF_NAME(Widths));
      if (!pdf_is_array(c, widths) || code > 255) return;
      int first = pdf_dict_get_int(c, obj, PDF_NAME(FirstChar));
      int last = first + pdf_array_len(c, widths) - 1;
      const int at = static_cast<int>(code);
      for (; first > at; first--) pdf_array_insert_drop(c, widths, pdf_new_int(c, 0), 0);
      for (; last < at; last++) pdf_array_push_int(c, widths, 0);
      pdf_array_put_drop(c, widths, at - first, pdf_new_real(c, static_cast<float>(w)));
      pdf_dict_put_int(c, obj, PDF_NAME(FirstChar), first);
      pdf_dict_put_int(c, obj, PDF_NAME(LastChar), last);
      wrote = true;
    }
  });
  usedCodes.insert(code);
  if (wrote) doc.widthsAdded = true;
}

std::u32string FontInfo::unicode(int cid) const {
  int ucs[64];
  int n = 0;
  if (desc->to_unicode) n = pdf_lookup_cmap_full(desc->to_unicode, cid, ucs);
  if (n == 0 && static_cast<size_t>(cid) < desc->cid_to_ucs_len) {
    ucs[0] = desc->cid_to_ucs[cid];
    n = 1;
  }
  std::u32string out;
  for (int i = 0; i < n && i < 64; i++) {
    if (ucs[i] > 0 && ucs[i] != 0xFFFD) out += static_cast<char32_t>(ucs[i]);
  }
  return out;
}

// What the font file has for a glyph: 0 nothing, 1 a blank, 2 a drawn shape.
// A subset keeps only the glyphs its document used; asking for another gives
// no outline (or, in some subsets, an empty one).
static int glyphKind(fz_font* font, int gid) {
  fz_context* c = ctx();
  fz_path* path = nullptr;
  int kind = 0;
  fz_var(path);
  fz_var(kind);
  fz_try(c) {
    path = fz_outline_glyph(c, font, gid, fz_identity);
    if (path) {
      const fz_rect box = fz_bound_path(c, path, nullptr, fz_identity);
      kind = (fz_is_empty_rect(box) || fz_is_infinite_rect(box)) ? 1 : 2;
    }
  }
  fz_always(c) fz_drop_path(c, path);
  fz_catch(c) {
    fz_ignore_error(c);
    kind = 0;
  }
  return kind;
}

void FontInfo::buildMap() {
  if (mapped) return;
  mapped = true;
  if (!desc || type3 || vertical) return;
  fz_context* c = ctx();
  auto consider = [&](uint32_t code, int nbytes) {
    const int cid = pdf_lookup_cmap(desc->encoding, code);
    if (cid < 0) return;
    const std::u32string text = unicode(cid);
    if (text.size() != 1) return;
    const char32_t ch = text[0];
    const bool used = usedCodes.count(code) != 0;
    if (!used && embedded) {
      const int gid = pdf_font_cid_to_gid(c, desc, cid);
      if (gid <= 0) return;
      const bool blank = ch == U' ' || ch == 0xA0;
      const int kind = glyphKind(desc->font, gid);
      if (kind == 0 || (kind == 1 && !blank)) return;
    }
    auto found = charToCode.find(ch);
    if (found != charToCode.end()) {
      // Prefer a code the document already uses.
      if (!used || usedCodes.count(found->second)) return;
    }
    charToCode[ch] = code;
    codeBytes[code] = static_cast<uint8_t>(nbytes);
  };
  for (int b = 0; b < 256; b++) {
    unsigned char probe[2] = {static_cast<unsigned char>(b), 0};
    unsigned int cpt = 0;
    const int used = pdf_decode_cmap(desc->encoding, probe, probe + 2, &cpt);
    if (used == 1) {
      consider(cpt, 1);
    } else if (used == 2) {
      for (int b2 = 0; b2 < 256; b2++) {
        probe[1] = static_cast<unsigned char>(b2);
        if (pdf_decode_cmap(desc->encoding, probe, probe + 2, &cpt) == 2) consider(cpt, 2);
      }
    }
  }
}

bool FontInfo::encode(char32_t ch, uint32_t* code, int* nbytes) {
  buildMap();
  auto found = charToCode.find(ch);
  if (found == charToCode.end()) return false;
  *code = found->second;
  *nbytes = codeBytes[found->second];
  return true;
}

static std::string stripTag(const std::string& name) {
  if (name.size() > 7 && name[6] == '+') {
    bool tag = true;
    for (int i = 0; i < 6; i++) tag = tag && name[i] >= 'A' && name[i] <= 'Z';
    if (tag) return name.substr(7);
  }
  return name;
}

std::shared_ptr<FontInfo> fontInfo(Doc& doc, pdf_font_desc* desc, pdf_obj* obj) {
  auto found = doc.fonts.find(desc);
  if (found != doc.fonts.end()) {
    if (auto live = found->second.lock()) return live;
  }
  fz_context* c = ctx();
  auto info = std::make_shared<FontInfo>();
  info->desc = pdf_keep_font(c, desc);
  info->obj = obj ? pdf_keep_obj(c, obj) : nullptr;
  const char* base = obj ? pdf_dict_get_name(c, obj, PDF_NAME(BaseFont)) : nullptr;
  info->rawName = (base && *base) ? base : (desc->font ? fz_font_name(c, desc->font) : "");
  info->baseName = stripTag(info->rawName);
  for (const char* suffix : {"-Identity-H", "-Identity-V"}) {
    const size_t n = std::strlen(suffix);
    if (info->baseName.size() > n &&
        info->baseName.compare(info->baseName.size() - n, n, suffix) == 0)
      info->baseName.erase(info->baseName.size() - n);
  }
  info->type3 = desc->font && fz_font_t3_procs(c, desc->font) != nullptr;
  info->vertical = desc->wmode == 1;
  info->embedded = desc->is_embedded != 0;
  info->composite = obj && pdf_name_eq(c, pdf_dict_get(c, obj, PDF_NAME(Subtype)), PDF_NAME(Type0));
  doc.fonts[desc] = info;
  return info;
}

// ---- font files on this computer -----------------------------------------

namespace {

std::string normal(const std::string& name) {
  std::string out;
  for (unsigned char ch : name)
    if (std::isalnum(ch)) out += static_cast<char>(std::tolower(ch));
  return out;
}

// Whether an upright face of the usual weight calls itself so (as `normal`
// writes it).
bool plainStyle(const std::string& style) {
  return style.empty() || style == "regular" || style == "roman" || style == "book" || style == "normal";
}

uint32_t be32(const unsigned char* p) { return (uint32_t(p[0]) << 24) | (p[1] << 16) | (p[2] << 8) | p[3]; }
uint16_t be16(const unsigned char* p) { return static_cast<uint16_t>((p[0] << 8) | p[1]); }

// Reads the family, style, full and PostScript names of each face in a file.
void readNames(const std::string& path, std::vector<FontFile>& out) {
  std::ifstream in(pathOf(path), std::ios::binary);
  if (!in) return;
  unsigned char head[12];
  if (!in.read(reinterpret_cast<char*>(head), 12)) return;
  std::vector<uint32_t> faces;
  if (std::memcmp(head, "ttcf", 4) == 0) {
    const uint32_t n = std::min<uint32_t>(be32(head + 8), 64);
    std::vector<unsigned char> offsets(n * 4);
    if (!in.read(reinterpret_cast<char*>(offsets.data()), offsets.size())) return;
    for (uint32_t i = 0; i < n; i++) faces.push_back(be32(&offsets[i * 4]));
  } else {
    const uint32_t tag = be32(head);
    if (tag != 0x00010000 && tag != 0x4F54544F && tag != 0x74727565) return;
    faces.push_back(0);
  }
  for (size_t f = 0; f < faces.size(); f++) {
    unsigned char dir[12];
    in.clear();
    in.seekg(faces[f]);
    if (!in.read(reinterpret_cast<char*>(dir), 12)) continue;
    const int tables = std::min<int>(be16(dir + 4), 64);
    std::vector<unsigned char> records(tables * 16);
    if (!in.read(reinterpret_cast<char*>(records.data()), records.size())) continue;
    uint32_t offset = 0, length = 0;
    for (int t = 0; t < tables; t++) {
      if (std::memcmp(&records[t * 16], "name", 4) == 0) {
        offset = be32(&records[t * 16 + 8]);
        length = be32(&records[t * 16 + 12]);
      }
    }
    if (!offset || length < 6 || length > (1u << 20)) continue;
    std::vector<unsigned char> name(length);
    in.clear();
    in.seekg(offset);
    if (!in.read(reinterpret_cast<char*>(name.data()), length)) continue;
    const int count = be16(&name[2]);
    const uint32_t strings = be16(&name[4]);
    std::string got[18];
    int rank[18] = {0};
    for (int i = 0; i < count; i++) {
      const size_t at = 6 + size_t(i) * 12;
      if (at + 12 > name.size()) break;
      const int platform = be16(&name[at]), language = be16(&name[at + 4]), id = be16(&name[at + 6]);
      const uint32_t n = be16(&name[at + 8]), o = strings + be16(&name[at + 10]);
      if (id > 17 || o + n > name.size()) continue;
      // English from the Windows table first, then any Windows, then Mac.
      const int score = platform == 3 ? (language == 0x409 ? 3 : 2) : (platform == 1 ? 1 : 0);
      if (score <= rank[id]) continue;
      std::string text;
      if (platform == 3 || platform == 0) {
        for (uint32_t k = 0; k + 1 < n; k += 2) {
          const unsigned v = be16(&name[o + k]);
          text += v < 0x80 ? static_cast<char>(v) : '?';
        }
      } else {
        text.assign(reinterpret_cast<const char*>(&name[o]), n);
      }
      got[id] = text;
      rank[id] = score;
    }
    FontFile file;
    file.path = path;
    file.index = static_cast<int>(f);
    file.family = got[16].empty() ? got[1] : got[16];
    file.style = got[17].empty() ? got[2] : got[17];
    file.full = got[4];
    file.psName = got[6];
    if (!file.psName.empty() || !file.family.empty()) out.push_back(std::move(file));
  }
}

struct FontIndex {
  std::mutex lock;
  bool scanned = false;
  std::vector<std::string> extra;
  std::vector<FontFile> files;
  std::unordered_multimap<std::string, size_t> byName;

  static std::vector<std::string> folders(const std::vector<std::string>& extra) {
    std::vector<std::string> out = extra;
    auto env = [](const char* name) -> std::string {
      const char* v = std::getenv(name);
      return v ? v : "";
    };
#ifdef _WIN32
    const std::string windir = env("WINDIR"), local = env("LOCALAPPDATA");
    if (!windir.empty()) out.push_back(windir + "\\Fonts");
    if (!local.empty()) {
      out.push_back(local + "\\Microsoft\\Windows\\Fonts");
      out.push_back(local + "\\Programs\\MiKTeX\\fonts\\opentype");
      out.push_back(local + "\\Programs\\MiKTeX\\fonts\\truetype");
    }
    out.push_back("C:\\Program Files\\MiKTeX\\fonts\\opentype");
    out.push_back("C:\\Program Files\\MiKTeX\\fonts\\truetype");
    std::error_code ec;
    for (const char* root : {"C:\\texlive", "D:\\texlive"}) {
      for (fs::directory_iterator it(root, ec), end; !ec && it != end; it.increment(ec)) {
        const fs::path fonts = it->path() / "texmf-dist" / "fonts";
        out.push_back(textOf(fonts / "opentype"));
        out.push_back(textOf(fonts / "truetype"));
      }
    }
#elif defined(__APPLE__)
    out.push_back("/System/Library/Fonts");
    out.push_back("/Library/Fonts");
    const std::string home = env("HOME");
    if (!home.empty()) out.push_back(home + "/Library/Fonts");
    std::error_code ec;
    for (fs::directory_iterator it("/usr/local/texlive", ec), end; !ec && it != end;
         it.increment(ec)) {
      const fs::path fonts = it->path() / "texmf-dist" / "fonts";
      out.push_back(textOf(fonts / "opentype"));
      out.push_back(textOf(fonts / "truetype"));
    }
#else
    out.push_back("/usr/share/fonts");
    out.push_back("/usr/local/share/fonts");
    const std::string home = env("HOME");
    if (!home.empty()) {
      out.push_back(home + "/.fonts");
      out.push_back(home + "/.local/share/fonts");
    }
    out.push_back("/usr/share/texmf/fonts/opentype");
    out.push_back("/usr/share/texlive/texmf-dist/fonts/opentype");
    out.push_back("/usr/share/texlive/texmf-dist/fonts/truetype");
#endif
    return out;
  }

  void scan() {
    if (scanned) return;
    scanned = true;
    std::set<std::string> seen;
    for (const std::string& folder : folders(extra)) {
      std::error_code ec;
      fs::recursive_directory_iterator it(pathOf(folder),
                                          fs::directory_options::skip_permission_denied, ec), end;
      for (; !ec && it != end; it.increment(ec)) {
        std::error_code ec2;
        if (!it->is_regular_file(ec2)) continue;
        std::string ext = textOf(it->path().extension());
        for (char& ch : ext) ch = static_cast<char>(std::tolower(static_cast<unsigned char>(ch)));
        if (ext != ".ttf" && ext != ".otf" && ext != ".ttc" && ext != ".otc") continue;
        const std::string path = textOf(it->path());
        if (!seen.insert(path).second) continue;
        readNames(path, files);
      }
    }
    for (size_t i = 0; i < files.size(); i++) {
      const FontFile& f = files[i];
      std::set<std::string> keys;
      keys.insert(normal(f.psName));
      keys.insert(normal(f.full));
      keys.insert(normal(f.family + f.style));
      const std::string style = normal(f.style);
      if (plainStyle(style)) keys.insert(normal(f.family));
      for (const std::string& k : keys)
        if (!k.empty()) byName.emplace(k, i);
    }
  }

  std::vector<const FontFile*> named(const std::string& name) {
    scan();
    std::vector<const FontFile*> out;
    const auto range = byName.equal_range(normal(name));
    for (auto it = range.first; it != range.second; ++it) out.push_back(&files[it->second]);
    return out;
  }
};

FontIndex& fontIndex() {
  static FontIndex index;
  return index;
}

// Computer Modern has no OpenType files of its own; Latin Modern is the same
// design, drawn again.
std::string latinModernFor(const std::string& name) {
  static const std::pair<const char*, const char*> table[] = {
      {"CMR", "LMRoman%d-Regular"},      {"CMBX", "LMRoman%d-Bold"},
      {"CMTI", "LMRoman%d-Italic"},      {"CMSL", "LMRomanSlant%d-Regular"},
      {"CMSS", "LMSans%d-Regular"},      {"CMSSBX", "LMSans%d-Bold"},
      {"CMTT", "LMMono%d-Regular"},      {"CMCSC", "LMRomanCaps%d-Regular"},
      {"SFRM", "LMRoman%d-Regular"},     {"SFBX", "LMRoman%d-Bold"},
      {"SFTI", "LMRoman%d-Italic"},      {"SFSS", "LMSans%d-Regular"},
      {"SFTT", "LMMono%d-Regular"},
  };
  size_t digits = name.size();
  while (digits > 0 && std::isdigit(static_cast<unsigned char>(name[digits - 1]))) digits--;
  if (digits == name.size() || digits == 0) return "";
  std::string stem = name.substr(0, digits);
  for (char& ch : stem) ch = static_cast<char>(std::toupper(static_cast<unsigned char>(ch)));
  int size = std::atoi(name.c_str() + digits);
  if (size >= 1000) size /= 100;  // SFRM1000 is ten point
  for (const auto& entry : table) {
    if (stem == entry.first) {
      char out[64];
      std::snprintf(out, sizeof out, entry.second, size);
      return out;
    }
  }
  return "";
}

bool contains(const std::string& haystack, const char* needle) {
  return haystack.find(needle) != std::string::npos;
}

// One face of a collection (.ttc, .otc) as a font file of its own. Empty when
// the file is no collection, or not one that can be read.
std::string faceOutOf(const std::string& path, int index) {
  std::ifstream in(pathOf(path), std::ios::binary | std::ios::ate);
  if (!in) return "";
  const uint64_t size = static_cast<uint64_t>(in.tellg());
  auto read = [&](uint64_t at, uint64_t n) {
    std::string out;
    if (at > size || n > size - at) return out;
    out.resize(static_cast<size_t>(n));
    in.clear();
    in.seekg(static_cast<std::streamoff>(at));
    if (n && !in.read(out.data(), static_cast<std::streamsize>(n))) out.clear();
    return out;
  };
  auto bytes = [](const std::string& s, size_t at) { return reinterpret_cast<const unsigned char*>(s.data()) + at; };
  const std::string head = read(0, 12);
  if (head.size() != 12 || std::memcmp(head.data(), "ttcf", 4) != 0) return "";
  if (index < 0 || static_cast<uint32_t>(index) >= be32(bytes(head, 8))) return "";
  const std::string where = read(12 + uint64_t(index) * 4, 4);
  if (where.size() != 4) return "";
  const uint64_t start = be32(bytes(where, 0));
  std::string out = read(start, 12);
  if (out.size() != 12) return "";
  const size_t tables = be16(bytes(out, 4));
  const std::string records = read(start + 12, tables * 16);
  if (!tables || records.size() != tables * 16) return "";
  out += records;
  for (size_t t = 0; t < tables; t++) {
    const uint64_t length = be32(bytes(records, t * 16 + 12));
    const std::string table = read(be32(bytes(records, t * 16 + 8)), length);
    if (table.size() != length) return "";
    const uint32_t at = static_cast<uint32_t>(out.size());
    for (int k = 0; k < 4; k++) out[12 + t * 16 + 8 + static_cast<size_t>(k)] = static_cast<char>(at >> (24 - 8 * k));
    out += table;
    out.resize((out.size() + 3) & ~size_t(3));
  }
  return out;
}

fz_font* loadFont(const std::string& path, int index) {
  fz_context* c = ctx();
  fz_font* font = nullptr;
  // MuPDF knows a font it has put in a PDF by the bytes of its file. The faces
  // of a collection share one file, and the bold one would be drawn with the
  // letters of whichever came first.
  const std::string face = faceOutOf(path, index);
  if (face.empty()) {
    guard([&] { font = fz_new_font_from_file(c, nullptr, path.c_str(), index, 0); });
    return font;
  }
  fz_buffer* buffer = nullptr;
  guard([&] {
    buffer = fz_new_buffer_from_copied_data(c, reinterpret_cast<const unsigned char*>(face.data()), face.size());
  });
  try {
    guard([&] { font = fz_new_font_from_buffer(c, nullptr, buffer, 0, 0); });
  } catch (...) {
    fz_drop_buffer(c, buffer);
    throw;
  }
  fz_drop_buffer(c, buffer);
  return font;
}

bool covers(fz_font* font, const std::u32string& chars, std::string* missing) {
  fz_context* c = ctx();
  bool all = true;
  for (char32_t ch : chars) {
    int gid = 0;
    fz_try(c) gid = fz_encode_character(c, font, static_cast<int>(ch));
    fz_catch(c) {
      fz_ignore_error(c);
      gid = 0;
    }
    if (gid <= 0) {
      all = false;
      if (missing) *missing += utf8(std::u32string(1, ch));
    }
  }
  return all;
}

// The highest number a font added by an earlier session goes by in this
// file (GaF1, GaF2, ...). Such a font was cut down to its used letters when
// that session saved, so its name must not be given to a font of this one:
// the page would keep the old one under it, and the new letters would be
// drawn with glyphs it no longer has.
int donorNamesIn(Doc& doc) {
  fz_context* c = ctx();
  int highest = 0;
  guard([&] {
    const int pages = pdf_count_pages(c, doc.pdf);
    for (int i = 0; i < pages; i++) {
      pdf_obj* page = pdf_lookup_page_obj(c, doc.pdf, i);
      pdf_obj* fonts = pdf_dict_get(c, pdf_dict_get_inheritable(c, page, PDF_NAME(Resources)), PDF_NAME(Font));
      const int count = pdf_dict_len(c, fonts);
      for (int k = 0; k < count; k++) {
        const char* name = pdf_to_name(c, pdf_dict_get_key(c, fonts, k));
        if (!name || std::strncmp(name, "GaF", 3) != 0 || !name[3]) continue;
        char* end = nullptr;
        const long number = std::strtol(name + 3, &end, 10);
        if (end && !*end && number > highest && number < 1000000000L) highest = static_cast<int>(number);
      }
    }
  });
  return highest;
}

Donor* adopt(Doc& doc, pdf_page* page, const std::string& key, fz_font* font, const std::string& label,
             bool exact) {
  fz_context* c = ctx();
  auto found = doc.donors.find(key);
  if (found == doc.donors.end()) {
    if (!doc.donorNamesRead) {
      doc.donorSeq = std::max(doc.donorSeq, donorNamesIn(doc));
      doc.donorNamesRead = true;
    }
    Donor donor;
    donor.label = label;
    donor.exact = exact;
    guard([&] {
      if (!pdf_font_writing_supported(c, font)) fz_throw(c, FZ_ERROR_GENERIC, "this font file cannot be put in a PDF");
      donor.ref = pdf_add_cid_font(c, doc.pdf, font);
      donor.font = fz_keep_font(c, font);
    });
    donor.resName = "GaF" + std::to_string(++doc.donorSeq);
    doc.fontsAdded = true;
    doc.running.added = true;
    found = doc.donors.emplace(key, std::move(donor)).first;
  }
  Donor& donor = found->second;
  guard([&] {
    ensureOwnResources(doc, page);
    pdf_obj* resources = pdf_dict_get(c, page->obj, PDF_NAME(Resources));
    pdf_obj* fonts = pdf_dict_get(c, resources, PDF_NAME(Font));
    if (!fonts) fonts = pdf_dict_put_dict(c, resources, PDF_NAME(Font), 4);
    if (!pdf_dict_gets(c, fonts, donor.resName.c_str()))
      pdf_dict_puts(c, fonts, donor.resName.c_str(), donor.ref);
  });
  return &donor;
}

}  // namespace

void setFontFolders(const std::vector<std::string>& folders) {
  FontIndex& index = fontIndex();
  std::lock_guard<std::mutex> hold(index.lock);
  index.extra = folders;
  index.scanned = false;
  index.files.clear();
  index.byName.clear();
}

Donor* donorFor(Doc& doc, pdf_page* page, const FontInfo& font, const std::u32string& needed,
                std::string* missing) {
  FontIndex& index = fontIndex();
  std::lock_guard<std::mutex> hold(index.lock);
  fz_context* c = ctx();

  struct Candidate {
    const FontFile* file;
    bool exact;
  };
  std::vector<Candidate> candidates;
  for (const FontFile* f : index.named(font.baseName)) candidates.push_back({f, true});
  const std::string modern = latinModernFor(font.baseName);
  if (!modern.empty())
    for (const FontFile* f : index.named(modern)) candidates.push_back({f, true});

  // Then fonts of the same kind, and last anything that has the characters.
  const std::string lower = normal(font.baseName);
  const int flags = font.desc ? font.desc->flags : 0;
  const bool mono = (flags & 1) || contains(lower, "mono") || contains(lower, "courier") ||
                    contains(lower, "consol") || contains(lower, "cmtt");
  const bool sans = contains(lower, "sans") || contains(lower, "arial") || contains(lower, "helvet") ||
                    contains(lower, "calibri") || contains(lower, "carlito") || contains(lower, "verdana") ||
                    contains(lower, "tahoma") || contains(lower, "segoe") || contains(lower, "gothic") ||
                    contains(lower, "hei") || contains(lower, "cmss");
  const bool bold = contains(lower, "bold") || contains(lower, "black") || contains(lower, "heavy") ||
                    contains(lower, "cmbx") || (flags & (1 << 18));
  const bool italic = contains(lower, "italic") || contains(lower, "oblique") || contains(lower, "cmti") ||
                      (flags & 64);
  std::vector<std::string> styles;
  if (italic)
    for (const char* slant : {"Italic", "Oblique"}) styles.push_back(std::string(bold ? "Bold " : "") + slant);
  else if (bold)
    styles = {"Bold"};
  std::vector<std::string> families;
  if (mono)
    families = {"Courier New", "Liberation Mono", "DejaVu Sans Mono", "Consolas"};
  else if (sans)
    families = {"Arial", "Liberation Sans", "Carlito", "DejaVu Sans", "Segoe UI", "Noto Sans"};
  else
    families = {"Times New Roman", "Liberation Serif", "TeX Gyre Termes", "DejaVu Serif", "Noto Serif"};
  for (const char* cjk :
       {"SimSun", "NSimSun", "Microsoft YaHei", "MingLiU", "PMingLiU", "Microsoft JhengHei", "Yu Mincho",
        "MS Mincho", "Yu Gothic", "Malgun Gothic", "FandolSong", "Noto Serif CJK SC", "Noto Sans CJK SC",
        "WenQuanYi Zen Hei", "Arial Unicode MS", "Segoe UI Symbol", "DejaVu Sans"})
    families.push_back(cjk);
  for (const std::string& family : families) {
    for (const std::string& style : styles)
      for (const FontFile* f : index.named(family + style)) candidates.push_back({f, false});
    for (const FontFile* f : index.named(family)) candidates.push_back({f, false});
  }

  std::string firstMissing;
  for (const Candidate& candidate : candidates) {
    const std::string key = candidate.file->path + "#" + std::to_string(candidate.file->index);
    auto have = doc.donors.find(key);
    fz_font* loaded = nullptr;
    fz_font* use = have != doc.donors.end() ? have->second.font : nullptr;
    try {
      if (!use) use = loaded = loadFont(candidate.file->path, candidate.file->index);
      std::string lacks;
      if (covers(use, needed, &lacks)) {
        const std::string label = !candidate.file->full.empty() ? candidate.file->full : candidate.file->psName;
        Donor* donor = adopt(doc, page, key, use, label, candidate.exact);
        if (loaded) fz_drop_font(c, loaded);
        return donor;
      }
      if (firstMissing.empty()) firstMissing = lacks;
    } catch (const Error&) {
      // An unreadable font file: try the next.
    }
    if (loaded) fz_drop_font(c, loaded);
  }

  // MuPDF's own base fonts, when the computer has nothing closer.
  const char* base = mono ? (bold ? (italic ? "Courier-BoldOblique" : "Courier-Bold")
                                  : (italic ? "Courier-Oblique" : "Courier"))
                          : sans ? (bold ? (italic ? "Helvetica-BoldOblique" : "Helvetica-Bold")
                                         : (italic ? "Helvetica-Oblique" : "Helvetica"))
                                 : (bold ? (italic ? "Times-BoldItalic" : "Times-Bold")
                                         : (italic ? "Times-Italic" : "Times-Roman"));
  fz_font* builtin = nullptr;
  try {
    guard([&] { builtin = fz_new_base14_font(c, base); });
    std::string lacks;
    if (covers(builtin, needed, &lacks) && pdf_font_writing_supported(c, builtin)) {
      Donor* donor = adopt(doc, page, std::string("builtin:") + base, builtin, fz_font_name(c, builtin), false);
      fz_drop_font(c, builtin);
      return donor;
    }
    if (firstMissing.empty()) firstMissing = lacks;
  } catch (const Error&) {
  }
  if (builtin) fz_drop_font(c, builtin);
  if (missing) *missing = firstMissing;
  return nullptr;
}

namespace {

bool boldName(const std::string& lower) {
  return contains(lower, "bold") || contains(lower, "black") || contains(lower, "heavy") || contains(lower, "cmbx") ||
         contains(lower, "demi");
}
bool italicName(const std::string& lower) {
  return contains(lower, "italic") || contains(lower, "oblique") || contains(lower, "cmti") || contains(lower, "cmsl") ||
         contains(lower, "cmmi") || contains(lower, "slant");
}

// The files of a font; those of Latin Modern for a Computer Modern font that
// has none.
std::vector<const FontFile*> filesOf(FontIndex& index, const std::string& name) {
  std::vector<const FontFile*> out = index.named(name);
  if (!out.empty()) return out;
  const std::string modern = latinModernFor(name);
  return modern.empty() ? out : index.named(modern);
}

// The faces of a family: every file whose family is `family`.
std::vector<const FontFile*> facesOf(FontIndex& index, const std::string& family) {
  index.scan();
  std::vector<const FontFile*> out;
  const std::string want = normal(family);
  for (const FontFile& f : index.files)
    if (normal(f.family) == want) out.push_back(&f);
  if (out.empty())
    for (const FontFile* f : index.named(family)) out.push_back(f);
  return out;
}

}  // namespace

bool looksBold(const FontInfo& font) {
  return boldName(normal(font.baseName)) || (font.desc && (font.desc->flags & (1 << 18)) != 0);
}

bool faceOf(const FontInfo& font, std::string* family, bool* bold, bool* italic) {
  FontIndex& index = fontIndex();
  std::lock_guard<std::mutex> hold(index.lock);
  const std::string lower = normal(font.baseName);
  const int flags = font.desc ? font.desc->flags : 0;
  if (bold) *bold = boldName(lower) || (flags & (1 << 18)) != 0;
  if (italic) *italic = italicName(lower) || (flags & 64) != 0;
  const std::vector<const FontFile*> named = filesOf(index, font.baseName);
  if (named.empty()) return false;
  if (family) *family = named.front()->family;
  return true;
}

Donor* donorNamed(Doc& doc, pdf_page* page, const std::string& family, bool bold, bool italic,
                  const std::u32string& needed) {
  FontIndex& index = fontIndex();
  std::lock_guard<std::mutex> hold(index.lock);
  fz_context* c = ctx();
  const std::vector<const FontFile*> faces = facesOf(index, family);
  if (faces.empty()) throw Error("no-font", "There is no font called " + family + " on this computer.");
  // The face that is bold and italic as asked; a family may call its
  // upright face Regular, Roman, Book or by a size.
  const FontFile* best = nullptr;
  int bestScore = -1;
  for (const FontFile* f : faces) {
    const std::string style = normal(f->style + " " + f->full);
    const bool b = boldName(style), i = italicName(style);
    if (b != bold || i != italic) continue;
    int score = 1;
    const std::string only = normal(f->style);
    if (plainStyle(only) || only == "bold" || only == "italic" || only == "bolditalic" || only == "oblique" || only == "boldoblique")
      score = 3;
    else if (!contains(only, "condensed") && !contains(only, "narrow") && !contains(only, "light") &&
             !contains(only, "caps") && !contains(only, "unslanted"))
      score = 2;
    if (score > bestScore) best = f, bestScore = score;
  }
  if (!best) {
    const char* what = bold ? (italic ? "bold italic" : "bold") : (italic ? "italic" : "upright");
    throw Error("no-font", "This computer's " + faces.front()->family + " has no " + what + " face.");
  }
  const std::string key = best->path + "#" + std::to_string(best->index);
  auto have = doc.donors.find(key);
  fz_font* loaded = nullptr;
  fz_font* use = have != doc.donors.end() ? have->second.font : nullptr;
  Donor* donor = nullptr;
  try {
    if (!use) use = loaded = loadFont(best->path, best->index);
    std::string lacks;
    if (!covers(use, needed, &lacks))
      throw Error("no-glyph", (best->full.empty() ? best->family : best->full) + " has no " + lacks + ".");
    donor = adopt(doc, page, key, use, !best->full.empty() ? best->full : best->psName, true);
  } catch (...) {
    if (loaded) fz_drop_font(c, loaded);
    throw;
  }
  if (loaded) fz_drop_font(c, loaded);
  return donor;
}

Donor* donorLike(Doc& doc, pdf_page* page, const std::string& like, const std::u32string& needed,
                 std::string* missing) {
  FontInfo stand;  // only its name is asked for
  stand.baseName = stand.rawName = like;
  return donorFor(doc, page, stand, needed, missing);
}

json fontFamilies() {
  FontIndex& index = fontIndex();
  std::lock_guard<std::mutex> hold(index.lock);
  index.scan();
  std::map<std::string, std::set<std::string>> families;
  for (const FontFile& f : index.files) {
    if (f.family.empty() || f.family[0] == '.' || f.family.find('?') != std::string::npos) continue;
    const std::string style = normal(f.style + " " + f.full);
    const bool b = boldName(style), i = italicName(style);
    families[f.family].insert(b ? (i ? "bold italic" : "bold") : (i ? "italic" : "upright"));
  }
  json list = json::array();
  for (const auto& entry : families) list.push_back({{"family", entry.first}, {"faces", entry.second}});
  return {{"families", std::move(list)}};
}

json fontReport(Doc& doc, const json& request) {
  const int page = pageOf(doc, request);
  auto model = modelOf(doc, page);
  FontIndex& index = fontIndex();
  std::lock_guard<std::mutex> hold(index.lock);
  std::map<std::string, json> fonts;
  for (const Run& run : model->runs) {
    if (!run.font || fonts.count(run.font->rawName)) continue;
    const FontInfo& f = *run.font;
    json j = {{"name", f.baseName}, {"embedded", f.embedded}, {"subset", f.rawName != f.baseName}};
    const std::vector<const FontFile*> named = filesOf(index, f.baseName);
    if (!named.empty()) j["file"] = named.front()->path;
    fonts[f.rawName] = std::move(j);
  }
  json list = json::array();
  for (auto& entry : fonts) list.push_back(std::move(entry.second));
  return {{"fonts", std::move(list)}};
}

}  // namespace palimpsest
