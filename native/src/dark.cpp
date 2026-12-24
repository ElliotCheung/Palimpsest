// A page for a dark window: its paper dark and its ink light, every other
// colour with its hue, and its photographs as they are.
//
// The page is drawn as always and only then darkened, pixel by pixel. So what
// is laid over something else (a highlight, a shadow, a group) comes out as
// the file means it, and nothing in the file is touched. What must not be
// turned round is found by going over the page once more, with a device that
// draws only the pictures that are to stay.
#include "engine.h"

#include <algorithm>
#include <array>
#include <cstring>
#include <numeric>

namespace palimpsest {
namespace {

// -- Colours ----------------------------------------------------------------

struct Lab {
  float l, a, b;
};

float linear(float v) { return v <= 0.04045f ? v / 12.92f : std::pow((v + 0.055f) / 1.055f, 2.4f); }
float coded(float v) {
  return v <= 0.0031308f ? v * 12.92f : 1.055f * std::pow(v, 1 / 2.4f) - 0.055f;
}

// OKLab, in which equal steps look equal: a colour keeps its hue in it while
// its lightness changes.
Lab labOf(float r, float g, float b) {
  r = linear(r), g = linear(g), b = linear(b);
  const float l = std::cbrt(0.4122214708f * r + 0.5363325363f * g + 0.0514459929f * b);
  const float m = std::cbrt(0.2119034982f * r + 0.6806995451f * g + 0.1073969566f * b);
  const float s = std::cbrt(0.0883024619f * r + 0.2817188376f * g + 0.6299787005f * b);
  return {0.2104542553f * l + 0.7936177850f * m - 0.0040720468f * s,
          1.9779984951f * l - 2.4285922050f * m + 0.4505937099f * s,
          0.0259040371f * l + 0.7827717662f * m - 0.8086757660f * s};
}

std::array<float, 3> linearOf(const Lab& c) {
  float l = c.l + 0.3963377774f * c.a + 0.2158037573f * c.b;
  float m = c.l - 0.1055613458f * c.a - 0.0638541728f * c.b;
  float s = c.l - 0.0894841775f * c.a - 1.2914855480f * c.b;
  l = l * l * l, m = m * m * m, s = s * s * s;
  return {4.0767416621f * l - 3.3077115913f * m + 0.2309699292f * s,
          -1.2684380046f * l + 2.6097574011f * m - 0.3413193965f * s,
          -0.0041960863f * l - 0.7034186147f * m + 1.7076147010f * s};
}

bool shown(const std::array<float, 3>& c) {
  return std::all_of(c.begin(), c.end(), [](float v) { return v > -0.0005f && v < 1.0005f; });
}

using Rgb = std::array<uint8_t, 3>;

// The colours of a page turned round between two of the window's: white
// becomes `paper` and black becomes `ink`.
class Turned {
 public:
  Turned(Rgb paper, Rgb ink) : paper_(paper), ink_(ink) {
    const Lab white = labOf(paper[0] / 255.f, paper[1] / 255.f, paper[2] / 255.f);
    const Lab black = labOf(ink[0] / 255.f, ink[1] / 255.f, ink[2] / 255.f);
    for (int r = 0; r < N; r++)
      for (int g = 0; g < N; g++)
        for (int b = 0; b < N; b++) {
          const float top = N - 1;
          const Rgb c = turn(labOf(r / top, g / top, b / top), white, black);
          std::memcpy(&cube_[3 * ((r * N + g) * N + b)], c.data(), 3);
        }
    // Most of a page is grey, between its ink and its paper: exactly, and at
    // once.
    for (int v = 0; v < 256; v++) {
      const float x = v / 255.f;
      grey_[v] = turn(labOf(x, x, x), white, black);
    }
  }

  bool same(Rgb paper, Rgb ink) const { return paper == paper_ && ink == ink_; }

  void apply(uint8_t* p) const {
    const int r = p[0], g = p[1], b = p[2];
    if (r == g && g == b) {
      std::memcpy(p, grey_[r].data(), 3);
      return;
    }
    // Between the eight colours round it in the cube.
    const int at[3] = {r * (N - 1), g * (N - 1), b * (N - 1)};
    int low[3], part[3];
    for (int i = 0; i < 3; i++) {
      low[i] = std::min(at[i] / 255, N - 2);
      part[i] = at[i] - low[i] * 255;
    }
    int64_t sum[3] = {0, 0, 0};
    for (int corner = 0; corner < 8; corner++) {
      int64_t weight = 1;
      int index = 0;
      for (int i = 0; i < 3; i++) {
        const bool up = corner >> (2 - i) & 1;
        weight *= up ? part[i] : 255 - part[i];
        index = index * N + low[i] + up;
      }
      if (!weight) continue;
      for (int i = 0; i < 3; i++) sum[i] += weight * cube_[3 * index + i];
    }
    for (int i = 0; i < 3; i++) p[i] = static_cast<uint8_t>((sum[i] + ALL / 2) / ALL);
  }

 private:
  static constexpr int N = 33;
  static constexpr int64_t ALL = 255ll * 255 * 255;

  static Rgb turn(const Lab& c, const Lab& white, const Lab& black) {
    // A little more than halfway for what is in the middle: a red or a blue
    // that reads well on white has to be lighter to do so on dark.
    float t = std::pow(std::clamp(c.l, 0.f, 1.f), 1.25f);
    t -= 2 * std::hypot(c.a, c.b) * t * (1 - t);
    const auto between = [t](float dark, float light) { return dark + (light - dark) * t; };
    const Lab base{between(black.l, white.l), between(black.a, white.a),
                   between(black.b, white.b)};
    // As much of its colour as a screen can show at this lightness.
    float most = 1, least = 0;
    const auto with = [&](float part) {
      return linearOf({base.l, base.a + c.a * part, base.b + c.b * part});
    };
    if (!shown(with(1))) {
      for (int i = 0; i < 12; i++) {
        const float part = (most + least) / 2;
        (shown(with(part)) ? least : most) = part;
      }
      most = least;
    }
    const auto out = with(most);
    Rgb rgb;
    for (int i = 0; i < 3; i++)
      rgb[i] = static_cast<uint8_t>(std::lround(coded(std::clamp(out[i], 0.f, 1.f)) * 255));
    return rgb;
  }

  Rgb paper_, ink_;
  std::array<uint8_t, 3 * N * N * N> cube_;
  std::array<Rgb, 256> grey_;
};

const Turned& turnedFor(Rgb paper, Rgb ink) {
  static std::unique_ptr<Turned> last;
  if (!last || !last->same(paper, ink)) last = std::make_unique<Turned>(paper, ink);
  return *last;
}

// -- Pictures ---------------------------------------------------------------

// What a picture on the page is made of.
struct Shown {
  fz_image* image;  // kept
  fz_rect box;
  int paper = 0, all = 0;         // samples like paper, and all there are
  // What of it stays if it does, in its own square: less than all where a
  // figure stands on white of its own.
  fz_rect part = fz_unit_rect;
  std::array<int, 4096> tones{};  // the others, by colour
};

// Goes over a page for its pictures. First only to gather them (`to` is
// null); then to draw those that stay, white on black, where they are seen:
// within what clips them, and not under a white box that was laid over them.
struct PictureDevice {
  fz_device super;
  fz_device* to;
  std::vector<Shown>* found;
  const std::vector<fz_rect>* stay;
  size_t at;
  int masking;  // within a soft mask, which is drawn as it is
};

PictureDevice* of(fz_device* dev) { return reinterpret_cast<PictureDevice*>(dev); }

void square(fz_context* c, PictureDevice* d, fz_rect r, fz_matrix m, float alpha) {
  const float white = 1;
  if (fz_is_rectilinear(m)) {
    // A picture is drawn on whole pixels, so its strips meet.
    r = fz_transform_rect(r, m);
    r = fz_make_rect(std::floor(r.x0 + .001f), std::floor(r.y0 + .001f),
                     std::ceil(r.x1 - .001f), std::ceil(r.y1 - .001f));
    m = fz_identity;
  }
  fz_path* path = fz_new_path(c);
  fz_try(c) {
    fz_rectto(c, path, r.x0, r.y0, r.x1, r.y1);
    fz_fill_path(c, d->to, path, 0, m, fz_device_gray(c), &white, alpha, fz_default_color_params);
  }
  fz_always(c) fz_drop_path(c, path);
  fz_catch(c) fz_rethrow(c);
}

void picture(fz_context* c, fz_device* dev, fz_image* image, fz_matrix m, float alpha,
             fz_color_params params) {
  PictureDevice* d = of(dev);
  if (d->masking) {
    if (d->to) fz_fill_image(c, d->to, image, m, alpha, params);
    return;
  }
  if (!d->to) {
    d->found->push_back({fz_keep_image(c, image), fz_transform_rect(fz_unit_rect, m)});
    return;
  }
  const size_t i = d->at++;
  if (i >= d->stay->size() || fz_is_empty_rect((*d->stay)[i])) return;
  if (image->mask) fz_clip_image_mask(c, d->to, image->mask, m, fz_infinite_rect);
  square(c, d, (*d->stay)[i], m, alpha);
  if (image->mask) fz_pop_clip(c, d->to);
}

void path(fz_context* c, fz_device* dev, const fz_path* p, int evenOdd, fz_matrix m,
          fz_colorspace* cs, const float* color, float alpha, fz_color_params params) {
  PictureDevice* d = of(dev);
  if (!d->to) return;
  if (d->masking) return fz_fill_path(c, d->to, p, evenOdd, m, cs, color, alpha, params);
  // A white panel over a picture is paper again, with its words.
  fz_rect box;
  float grey = 0;
  if (alpha < 0.99f || !cs || !fz_path_is_rect_with_bounds(c, p, m, &box)) return;
  fz_convert_color(c, cs, color, fz_device_gray(c), &grey, nullptr, params);
  if (grey < 0.85f) return;
  const float black = 0;
  fz_fill_path(c, d->to, p, evenOdd, m, fz_device_gray(c), &black, 1, fz_default_color_params);
}

// What is within a soft mask is what the mask is made of.
#define WITHIN_MASK(call) \
  PictureDevice* d = of(dev); \
  if (d->to && d->masking) call

void stroke(fz_context* c, fz_device* dev, const fz_path* p, const fz_stroke_state* s, fz_matrix m,
            fz_colorspace* cs, const float* color, float alpha, fz_color_params params) {
  WITHIN_MASK(fz_stroke_path(c, d->to, p, s, m, cs, color, alpha, params));
}
void text(fz_context* c, fz_device* dev, const fz_text* t, fz_matrix m, fz_colorspace* cs,
          const float* color, float alpha, fz_color_params params) {
  WITHIN_MASK(fz_fill_text(c, d->to, t, m, cs, color, alpha, params));
}
void strokeText(fz_context* c, fz_device* dev, const fz_text* t, const fz_stroke_state* s,
                fz_matrix m, fz_colorspace* cs, const float* color, float alpha,
                fz_color_params params) {
  WITHIN_MASK(fz_stroke_text(c, d->to, t, s, m, cs, color, alpha, params));
}
void shade(fz_context* c, fz_device* dev, fz_shade* s, fz_matrix m, float alpha,
           fz_color_params params) {
  WITHIN_MASK(fz_fill_shade(c, d->to, s, m, alpha, params));
}
void stencil(fz_context* c, fz_device* dev, fz_image* i, fz_matrix m, fz_colorspace* cs,
             const float* color, float alpha, fz_color_params params) {
  WITHIN_MASK(fz_fill_image_mask(c, d->to, i, m, cs, color, alpha, params));
}
void beginGroup(fz_context* c, fz_device* dev, fz_rect area, fz_colorspace* cs, int isolated,
                int knockout, int blend, float alpha) {
  WITHIN_MASK(fz_begin_group(c, d->to, area, cs, isolated, knockout, blend, alpha));
}
void endGroup(fz_context* c, fz_device* dev) { WITHIN_MASK(fz_end_group(c, d->to)); }
#undef WITHIN_MASK

// What clips holds for the pictures as for the page.
void clipPath(fz_context* c, fz_device* dev, const fz_path* p, int evenOdd, fz_matrix m,
              fz_rect scissor) {
  if (of(dev)->to) fz_clip_path(c, of(dev)->to, p, evenOdd, m, scissor);
}
void clipStroke(fz_context* c, fz_device* dev, const fz_path* p, const fz_stroke_state* s,
                fz_matrix m, fz_rect scissor) {
  if (of(dev)->to) fz_clip_stroke_path(c, of(dev)->to, p, s, m, scissor);
}
void clipText(fz_context* c, fz_device* dev, const fz_text* t, fz_matrix m, fz_rect scissor) {
  if (of(dev)->to) fz_clip_text(c, of(dev)->to, t, m, scissor);
}
void clipStrokeText(fz_context* c, fz_device* dev, const fz_text* t, const fz_stroke_state* s,
                    fz_matrix m, fz_rect scissor) {
  if (of(dev)->to) fz_clip_stroke_text(c, of(dev)->to, t, s, m, scissor);
}
void clipStencil(fz_context* c, fz_device* dev, fz_image* i, fz_matrix m, fz_rect scissor) {
  if (of(dev)->to) fz_clip_image_mask(c, of(dev)->to, i, m, scissor);
}
void popClip(fz_context* c, fz_device* dev) {
  if (of(dev)->to) fz_pop_clip(c, of(dev)->to);
}
void beginMask(fz_context* c, fz_device* dev, fz_rect area, int luminosity, fz_colorspace* cs,
               const float* back, fz_color_params params) {
  PictureDevice* d = of(dev);
  d->masking++;
  if (d->to) fz_begin_mask(c, d->to, area, luminosity, cs, back, params);
}
void endMask(fz_context* c, fz_device* dev, fz_function* tr) {
  PictureDevice* d = of(dev);
  d->masking--;
  if (d->to) fz_end_mask_tr(c, d->to, tr);
}
int beginTile(fz_context* c, fz_device* dev, fz_rect area, fz_rect view, float x, float y,
              fz_matrix m, int, int) {
  // Without the number tiles are kept by: what is drawn here is not what the
  // page itself shows of them.
  if (of(dev)->to) fz_begin_tile(c, of(dev)->to, area, view, x, y, m);
  return 0;
}
void endTile(fz_context* c, fz_device* dev) {
  if (of(dev)->to) fz_end_tile(c, of(dev)->to);
}

// (`ctx` by name: MuPDF's macro asks for it.)
PictureDevice* pictureDevice(fz_context* ctx) {
  PictureDevice* d = fz_new_derived_device(ctx, PictureDevice);
  d->super.fill_path = path;
  d->super.stroke_path = stroke;
  d->super.fill_text = text;
  d->super.stroke_text = strokeText;
  d->super.fill_shade = shade;
  d->super.fill_image = picture;
  d->super.fill_image_mask = stencil;
  d->super.clip_path = clipPath;
  d->super.clip_stroke_path = clipStroke;
  d->super.clip_text = clipText;
  d->super.clip_stroke_text = clipStrokeText;
  d->super.clip_image_mask = clipStencil;
  d->super.pop_clip = popClip;
  d->super.begin_mask = beginMask;
  d->super.end_mask = endMask;
  d->super.begin_group = beginGroup;
  d->super.end_group = endGroup;
  d->super.begin_tile = beginTile;
  d->super.end_tile = endTile;
  return d;
}

bool likePaper(const uint8_t* p) {
  const int light = (77 * p[0] + 151 * p[1] + 28 * p[2]) >> 8;
  return light >= 184 && std::max({p[0], p[1], p[2]}) - std::min({p[0], p[1], p[2]}) <= 50;
}

// The part of a picture that stands on white of its own, as a map or a
// section does with its axes and their words round it: where there is colour
// or grey close together. The whole of it when it has no such margin.
fz_rect figureIn(const fz_pixmap* rgb) {
  const int w = rgb->w, h = rgb->h;
  if (w < 48 || h < 48) return fz_unit_rect;
  const auto at = [&](int x, int y) { return rgb->samples + y * rgb->stride + x * rgb->n; };
  int white = 0, edge = 0;
  const auto look = [&](int x, int y) {
    const uint8_t* p = at(x, y);
    edge++;
    if (p[0] > 244 && p[1] > 244 && p[2] > 244) white++;
  };
  for (int x = 0; x < w; x++) look(x, 0), look(x, h - 1);
  for (int y = 0; y < h; y++) look(0, y), look(w - 1, y);
  if (white < 0.85 * edge) return fz_unit_rect;

  // In a coarse grid: cells with something in them, all round as well. A line
  // of words or an axis is too thin for that.
  constexpr int N = 48;
  std::array<int, N * N> full{}, cells{};
  for (int y = 0; y < h; y++)
    for (int x = 0; x < w; x++) {
      const int cell = y * N / h * N + x * N / w;
      cells[cell]++;
      if (!likePaper(at(x, y))) full[cell]++;
    }
  const auto holds = [&](int i, int j) { return full[j * N + i] >= 0.15 * cells[j * N + i]; };
  int x0 = N, y0 = N, x1 = -1, y1 = -1;
  for (int j = 1; j < N - 1; j++)
    for (int i = 1; i < N - 1; i++) {
      bool all = true;
      for (int k = 0; all && k < 9; k++) all = holds(i + k % 3 - 1, j + k / 3 - 1);
      if (!all) continue;
      x0 = std::min(x0, i - 1), x1 = std::max(x1, i + 1);
      y0 = std::min(y0, j - 1), y1 = std::max(y1, j + 1);
    }
  if (x1 < 0) return fz_unit_rect;
  // To the pixel: from a cell further out inwards, to the first row or column
  // that is filled.
  int left = std::max(0, (x0 - 1) * w / N), right = std::min(w - 1, (x1 + 2) * w / N);
  int top = std::max(0, (y0 - 1) * h / N), foot = std::min(h - 1, (y1 + 2) * h / N);
  const auto filled = [&](bool column, int k) {
    const int from = column ? top : left, to = column ? foot : right;
    int n = 0;
    for (int i = from; i <= to; i++) n += !likePaper(column ? at(k, i) : at(i, k));
    return n > 0.3 * (to - from + 1);
  };
  while (left < right && !filled(true, left)) left++;
  while (right > left && !filled(true, right)) right--;
  while (top < foot && !filled(false, top)) top++;
  while (foot > top && !filled(false, foot)) foot--;
  if (right - left < 8 || foot - top < 8) return fz_unit_rect;
  return fz_make_rect(static_cast<float>(left) / w, static_cast<float>(top) / h,
                      static_cast<float>(right + 1) / w, static_cast<float>(foot + 1) / h);
}

// Looks at a picture in small: how much of it is like paper, and what the
// rest is made of.
void look(fz_context* c, Shown* s) {
  constexpr int side = 256;
  fz_pixmap *pix = nullptr, *rgb = nullptr, *mask = nullptr;
  fz_var(pix);
  fz_var(rgb);
  fz_var(mask);
  fz_try(c) {
    fz_matrix m = fz_scale(side, side);
    pix = fz_get_pixmap_from_image(c, s->image, nullptr, &m, nullptr, nullptr);
    if (pix->colorspace) {
      rgb = fz_convert_pixmap(c, pix, fz_device_rgb(c), nullptr, nullptr, fz_default_color_params, 0);
      if (s->image->mask) {
        fz_matrix n = fz_scale(side, side);
        mask = fz_get_pixmap_from_image(c, s->image->mask, nullptr, &n, nullptr, nullptr);
      } else {
        s->part = figureIn(rgb);
      }
      const int across = std::min(rgb->w, 64), down = std::min(rgb->h, 64);
      for (int j = 0; j < down; j++)
        for (int i = 0; i < across; i++) {
          if (mask) {
            const uint8_t* q = mask->samples + (j * mask->h / down) * mask->stride +
                               (i * mask->w / across) * mask->n;
            if (q[mask->n - 1] < 128) continue;
          }
          const uint8_t* p = rgb->samples + (j * rgb->h / down) * rgb->stride +
                             (i * rgb->w / across) * rgb->n;
          s->all++;
          if (likePaper(p))
            s->paper++;
          else
            s->tones[(p[0] >> 4) << 8 | (p[1] >> 4) << 4 | p[2] >> 4]++;
        }
    }
  }
  fz_always(c) {
    fz_drop_pixmap(c, mask);
    fz_drop_pixmap(c, rgb);
    fz_drop_pixmap(c, pix);
  }
  fz_catch(c) {
    // One that cannot be read is not drawn either.
    fz_report_error(c);
    s->all = 0;
  }
}

// Whether a picture is a photograph, which stays as it is, or a scan or a
// drawing on paper, which goes dark with the page.
bool staysAsIs(const Shown& s) {
  if (!s.all) return false;
  const double paper = static_cast<double>(s.paper) / s.all;
  if (paper >= 0.7) return false;
  if (paper < 0.4) return true;
  // Much paper and much else: a drawing has a few colours, a photograph many.
  auto tones = s.tones;
  std::partial_sort(tones.begin(), tones.begin() + 8, tones.end(), std::greater<>());
  const int main = std::accumulate(tones.begin(), tones.begin() + 8, 0);
  return main < 0.6 * (s.all - s.paper);
}

// Whether two pictures are strips or tiles of one: they share a whole edge.
bool oneWith(const fz_rect& a, const fz_rect& b) {
  const auto near = [](float x, float y) { return std::abs(x - y) < 1; };
  const bool across = near(a.x0, b.x0) && near(a.x1, b.x1),
             down = near(a.y0, b.y0) && near(a.y1, b.y1);
  return (across && (near(a.y1, b.y0) || near(b.y1, a.y0))) ||
         (down && (near(a.x1, b.x0) || near(b.x1, a.x0)));
}

std::vector<fz_rect> judge(std::vector<Shown>& found) {
  const size_t n = found.size();
  std::vector<size_t> with(n);
  std::iota(with.begin(), with.end(), size_t{0});
  const auto root = [&](size_t i) {
    while (with[i] != i) i = with[i] = with[with[i]];
    return i;
  };
  if (n <= 600)
    for (size_t i = 0; i < n; i++)
      for (size_t j = i + 1; j < n; j++)
        if (oneWith(found[i].box, found[j].box)) with[root(j)] = root(i);
  for (size_t i = 0; i < n; i++) {
    const size_t r = root(i);
    if (r == i) continue;
    found[r].paper += found[i].paper;
    found[r].all += found[i].all;
    for (size_t t = 0; t < found[r].tones.size(); t++) found[r].tones[t] += found[i].tones[t];
  }
  std::vector<int> pieces(n);
  for (size_t i = 0; i < n; i++) pieces[root(i)]++;
  std::vector<fz_rect> stay(n, fz_empty_rect);
  for (size_t i = 0; i < n; i++) {
    const size_t r = root(i);
    if (staysAsIs(found[r])) stay[i] = pieces[r] > 1 ? fz_unit_rect : found[i].part;
  }
  return stay;
}

Rgb colour(const json& given, Rgb otherwise) {
  if (!given.is_array() || given.size() != 3) return otherwise;
  for (int i = 0; i < 3; i++)
    otherwise[i] = static_cast<uint8_t>(std::clamp(given[i].get<int>(), 0, 255));
  return otherwise;
}

}  // namespace

fz_pixmap* picturesThatStay(Doc& doc, int page, fz_display_list* list, fz_matrix m,
                            fz_irect area) {
  fz_context* c = ctx();
  const auto run = [&](PictureDevice* d, fz_matrix by) {
    fz_try(c) {
      fz_run_display_list(c, list, &d->super, by, fz_infinite_rect, nullptr);
      fz_close_device(c, &d->super);
    }
    fz_always(c) fz_drop_device(c, &d->super);
    fz_catch(c) fz_rethrow(c);
  };
  // What each picture of the page is, once for as long as the page stays.
  auto& known = doc.photos[page];
  if (known.first != doc.pageRev(page) + 1) {
    std::vector<Shown> found;
    struct Drop {
      std::vector<Shown>& all;
      ~Drop() {
        for (auto& s : all) fz_drop_image(ctx(), s.image);
      }
    } drop{found};
    guard([&] {
      PictureDevice* d = pictureDevice(c);
      d->found = &found;
      run(d, fz_identity);
    });
    for (auto& s : found) guard([&] { look(c, &s); });
    known = {doc.pageRev(page) + 1, judge(found)};
  }
  const std::vector<fz_rect>& stay = known.second;
  if (std::all_of(stay.begin(), stay.end(), [](fz_rect r) { return fz_is_empty_rect(r); })) return nullptr;
  fz_pixmap* mask = nullptr;
  guard([&] {
    fz_device* draw = nullptr;
    fz_var(draw);
    fz_var(mask);
    fz_try(c) {
      mask = fz_new_pixmap_with_bbox(c, fz_device_gray(c), area, nullptr, 0);
      fz_clear_pixmap_with_value(c, mask, 0);
      draw = fz_new_draw_device(c, fz_identity, mask);
      PictureDevice* d = pictureDevice(c);
      d->to = draw;
      d->stay = &stay;
      run(d, m);
      fz_close_device(c, draw);
    }
    fz_always(c) fz_drop_device(c, draw);
    fz_catch(c) {
      fz_drop_pixmap(c, mask);
      mask = nullptr;
      fz_rethrow(c);
    }
  });
  return mask;
}

void darken(uint8_t* pixels, int width, int height, const fz_pixmap* stay, const json& how) {
  const size_t n = static_cast<size_t>(width) * height;
  const uint8_t* keep = stay ? stay->samples : nullptr;
  const size_t keepStride = stay ? stay->stride : 0;
  // A page that is dark by itself, as slides often are, is left alone: its
  // paper would come out light.
  size_t dark = 0, seen = 0;
  const size_t step = std::max<size_t>(1, n / 40000) | 1;
  for (size_t i = 0; i < n; i += step) {
    if (keep && keep[i / width * keepStride + i % width] > 127) continue;
    const uint8_t* p = pixels + 4 * i;
    seen++;
    if (((77 * p[0] + 151 * p[1] + 28 * p[2]) >> 8) < 96) dark++;
  }
  if (seen && dark * 5 > seen * 3) return;

  const Turned& turned = turnedFor(colour(how.value("paper", json()), {0x26, 0x25, 0x22}),
                                   colour(how.value("ink", json()), {0xe0, 0xdc, 0xd2}));
  for (int y = 0; y < height; y++) {
    uint8_t* p = pixels + 4ull * y * width;
    const uint8_t* k = keep ? keep + y * keepStride : nullptr;
    uint8_t was[3] = {0, 0, 0}, is[3] = {0, 0, 0};
    turned.apply(is);
    for (int x = 0; x < width; x++, p += 4) {
      const int part = k ? k[x] : 0;
      uint8_t now[3];
      if (part < 255) {
        if (std::memcmp(p, was, 3) != 0) {
          std::memcpy(was, p, 3);
          std::memcpy(is, p, 3);
          turned.apply(is);
        }
        std::memcpy(now, is, 3);
      } else {
        now[0] = now[1] = now[2] = 0;
      }
      if (part)
        // As it is, only a little dimmer: its white is as bright as the ink.
        for (int i = 0; i < 3; i++)
          now[i] = static_cast<uint8_t>((now[i] * (255 - part) + p[i] * 224 / 255 * part) / 255);
      std::memcpy(p, now, 3);
    }
  }
}

}  // namespace palimpsest
