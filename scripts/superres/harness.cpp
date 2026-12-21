// Runs the super-resolution kernels on the CPU in the order of SubPixelSuperResEngine and measures the result against
// the picture the synthetic burst was made from.
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <random>
#include <thread>
#include "superres.metal"
#pragma clang diagnostic ignored "-Wdouble-promotion"  // only the shader has to stay free of doubles
using metal::Image;
template <class F> static void grid(int w, int h, F f) {
  std::atomic<int> row{0}; std::vector<std::thread> t; const char* j = getenv("JOBS"); int n = j ? atoi(j) : 3;
  for (int k = 0; k < n; k++) t.emplace_back([&] { for (int y; (y = row++) < h;) for (int x = 0; x < w; x++) f(uint2(x, y)); });
  for (auto& x : t) x.join();
}
static const int W = 320, H = 240;
struct V { double x, y; };
static double lin(double v) { return v <= .04045 ? v / 12.92 : std::pow((v + .055) / 1.055, 2.4); }
static double gam(double v) { return v <= .0031308 ? v * 12.92 : 1.055 * std::pow(v, 1 / 2.4) - .055; }

// The scene in anchor pixel units, linear light: zone plate, slanted bars, fine lines, a flat patch and a moving disc
static float3 scene(double x, double y, double shift) {
  double v = .22;
  if (x < 150 && y < 150) { double r2 = (x - 20) * (x - 20) + (y - 20) * (y - 20); v = .30 + .22 * std::cos(r2 * .0085); }
  else if (x >= 160 && y < 110) { double u = x * .966 + y * .259; v = std::fmod(u, 7) < 3.5 ? .08 : .55; }
  else if (x >= 160 && y < 150) { v = std::fmod(x + .13 * y, 2.6) < 1.3 ? .12 : .42; }
  double dx = x - (80 + shift), dy = y - 195;
  if (dx * dx + dy * dy < 24 * 24) return float3(.62f, std::fmod(x - shift, 6) < 3 ? .10f : .3f, .08f);
  return float3(float(v), float(v * .92), float(v * .8));
}
struct Pose { double a, tx, ty, gain, move; };
static V toScene(const Pose& p, double x, double y) { // moving pixel -> anchor pixel
  double cx = x - W / 2., cy = y - H / 2., c = std::cos(p.a), s = std::sin(p.a);
  return {c * cx - s * cy + W / 2. + p.tx, s * cx + c * cy + H / 2. + p.ty};
}
static float3 area(const Pose& p, double x, double y, double size) { // box pixel
  double r = 0, g = 0, b = 0; const int n = 6;
  for (int j = 0; j < n; j++) for (int i = 0; i < n; i++) { V q = toScene(p, x + ((i + .5) / n - .5) * size, y + ((j + .5) / n - .5) * size); float3 c = scene(q.x, q.y, p.move); r += c.x; g += c.y; b += c.z; }
  return float3(float(r / n / n), float(g / n / n), float(b / n / n));
}
struct Frame { Image gamma, linear; SRUniforms u; };
static Frame shoot(const Pose& p, double noise, unsigned seed) {
  Frame f{Image(W, H), Image(W, H), SRUniforms{}}; std::mt19937 rng(seed); std::normal_distribution<double> nd(0, noise);
  for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) { float3 c = area(p, x, y, 1); double v[3] = {c.x, c.y, c.z}, q[3];
    for (int k = 0; k < 3; k++) q[k] = std::round(std::min(1., std::max(0., gam(v[k] * p.gain) + nd(rng))) * 255) / 255;
    f.gamma.px[y * W + x] = float4(float(q[0]), float(q[1]), float(q[2]), 1); f.linear.px[y * W + x] = float4(float(lin(q[0])), float(lin(q[1])), float(lin(q[2])), 1); }
  double c = std::cos(p.a), s = std::sin(p.a), X = W / 2. + p.tx, Y = H / 2. + p.ty; // inverse of toScene
  f.u.h0 = float(c); f.u.h1 = float(s); f.u.h2 = float(-c * X - s * Y + W / 2.); f.u.h3 = float(-s); f.u.h4 = float(c); f.u.h5 = float(s * X - c * Y + H / 2.); f.u.h6 = f.u.h7 = 0; f.u.h8 = 1;
  f.u.gain = float(1 / p.gain); f.u.sharp = 1; f.u.movHeight = H; return f;
}
static Image crop(const Image& i, int y0, int y1) { Image o(i.w, y1 - y0); std::copy(i.px.begin() + size_t(y0) * i.w, i.px.begin() + size_t(y1) * i.w, o.px.begin()); return o; }
static std::vector<uint> merge(std::vector<Frame>& fr, int stripH) {
  int ow = W * 2, oh = H * 2; std::vector<uint> res(size_t(ow) * oh);
  for (int y0 = 0; y0 < oh; y0 += stripH) {
    int rows = std::min(stripH, oh - y0), a0 = std::max(0, int(std::floor(y0 * .5 - .25))), a1 = std::min(H, int(std::floor((y0 + rows - 1) * .5 - .25)) + 2);
    std::vector<float4> acc(size_t(ow) * rows); std::vector<float> own(size_t(ow) * rows); std::vector<uint> out(size_t(ow) * rows);
    Image ten(W, a1 - a0), conf(W, a1 - a0);
    for (size_t k = 0; k < fr.size(); k++) {
      double lo = 1e9, hi = -1e9; auto& u = fr[k].u;
      for (int x : {0, W - 1}) for (int y : {a0 - 1, a1}) { double v = u.h3 * x + u.h4 * y + u.h5; lo = std::min(lo, v); hi = std::max(hi, v); }
      int m0 = std::max(0, int(std::floor(lo)) - 4), m1 = std::min(H, int(std::ceil(hi)) + 5); if (k == 0) { m0 = 0; m1 = H; } if (m0 >= m1) continue;
      u.outY0 = float(y0); u.anchorY0 = float(a0); u.movY0 = float(m0); u.movRows = float(m1 - m0); u.patchThr = 11; u.isAnchor = k == 0; u.noise = .0004f; u.outWidth = uint(ow);
      Image mg = crop(fr[k].gamma, m0, m1), ml = crop(fr[k].linear, m0, m1);
      if (k == 0) grid(W, a1 - a0, [&](uint2 q) { sr_tensor_strip(fr[0].gamma, ten, u, q); });
      else grid(W, a1 - a0, [&](uint2 q) { sr_robustness_strip(fr[0].gamma, mg, conf, u, q); });
      grid(ow, rows, [&](uint2 q) { sr_splat_gather_2x(ml, conf, ten, u, acc.data(), own.data(), q); });
    }
    grid(ow, rows, [&](uint2 q) { sr_finalize_strip(fr[0].linear, fr[0].u, acc.data(), own.data(), out.data(), q); });
    std::copy(out.begin(), out.end(), res.begin() + size_t(y0) * ow);
  }
  return res;
}
static double psnr(const std::vector<uint>& a, const std::vector<uint>& b, int x0, int y0, int x1, int y1) { // anchor pixel rect
  double e = 0; long n = 0;
  for (int y = y0 * 2; y < y1 * 2; y++) for (int x = x0 * 2; x < x1 * 2; x++) for (int k = 0; k < 24; k += 8) { double d = double((a[y * W * 2 + x] >> k) & 255) - double((b[y * W * 2 + x] >> k) & 255); e += d * d; n++; }
  return 10 * std::log10(255. * 255. / std::max(e / n, 1e-9)); }
static int failures = 0;
static void check(bool ok, const char* what, double a, double b) { failures += !ok; printf("%s %s (%.2f vs %.2f)\n", ok ? "  ok   " : "  FAIL ", what, a, b); }
int main() {
  Pose base{0, 0, 0, 1, 0};
  std::vector<uint> truth(size_t(W) * H * 4);
  grid(W * 2, H * 2, [&](uint2 q) { float3 c = area(base, (q.x + .5) / 2 - .5, (q.y + .5) / 2 - .5, .5); auto b = [](float v) { return uint(gam(v) * 255 + .5); }; truth[q.y * W * 2 + q.x] = b(c.x) | b(c.y) << 8 | b(c.z) << 16 | 0xFF000000u; });
  auto burst = [&](double move, double noise, double gain) { std::mt19937 r(5); std::uniform_real_distribution<double> d(-3, 3), a(-.006, .006); std::vector<Frame> f;
    for (int k = 0; k < 6; k++) f.push_back(shoot(k ? Pose{a(r), d(r), d(r), gain, move * k} : base, noise, 100 + k)); return f; };
  auto still = burst(0, .008, 1); std::vector<Frame> one{still[0]};
  auto sr = merge(still, 256), cubic = merge(one, 256);
  struct { const char* n; int x0, y0, x1, y1; } z[] = {{"zone plate", 6, 6, 144, 144}, {"slanted bars", 166, 6, 312, 104}, {"fine lines", 166, 114, 312, 146}, {"flat", 200, 170, 312, 232}};
  for (auto& r : z) { double s = psnr(sr, truth, r.x0, r.y0, r.x1, r.y1), c = psnr(cubic, truth, r.x0, r.y0, r.x1, r.y1); check(s > c + (r.n[0] == 'f' && r.n[1] == 'l' ? 2 : .5), r.n, s, c); }
  auto strips = merge(still, 62); int seam = 0; for (size_t i = 0; i < sr.size(); i++) for (int k = 0; k < 24; k += 8) seam = std::max(seam, std::abs(int((sr[i] >> k) & 255) - int((strips[i] >> k) & 255)));
  check(seam <= 1, "strips leave no seams (largest difference in code values)", seam, 1);
  auto dim = burst(0, .008, .9); auto dimSR = merge(dim, 256); check(psnr(dimSR, sr, 6, 6, 312, 232) > 34, "darker frames are matched, not mixed in", psnr(dimSR, sr, 6, 6, 312, 232), 34);
  auto moving = burst(5, .008, 1); auto mv = merge(moving, 256); double m = psnr(mv, truth, 50, 165, 150, 225), c = psnr(cubic, truth, 50, 165, 150, 225);
  check(m > c - .7, "a moving disc is as clean as the anchor alone", m, c);
  if (const char* d = getenv("DUMP")) { for (auto& [n, im] : {std::pair<std::string, std::vector<uint>&>{"truth", truth}, {"sr", sr}, {"cubic", cubic}, {"moving", mv}}) { FILE* f = fopen((std::string(d) + "/" + n + ".ppm").c_str(), "wb"); fprintf(f, "P6 %d %d 255\n", W * 2, H * 2); for (uint v : im) { unsigned char b[3] = {(unsigned char)(v), (unsigned char)(v >> 8), (unsigned char)(v >> 16)}; fwrite(b, 1, 3, f); } fclose(f); } }
  puts(failures ? "FAILED" : "PASS"); return failures != 0;
}
