// Runs the app's Metal kernels on the CPU in the same order as ApertureEngine.render.
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <thread>
#include <atomic>
#include "shaders.metal"
using metal::Image;
template <class F> void grid(int w, int h, F f) {
  std::atomic<int> row{0}; std::vector<std::thread> t; const char* j = getenv("JOBS"); int n = j ? atoi(j) : 3;
  for (int k = 0; k < n; k++) t.emplace_back([&] { for (int y; (y = row++) < h;) for (int x = 0; x < w; x++) f(uint2(x, y)); });
  for (auto& x : t) x.join();
}
static std::vector<float> load(const std::string& p, size_t n) {
  std::vector<float> v(n); FILE* f = fopen(p.c_str(), "rb"); if (!f || fread(v.data(), 4, n, f) != n) { fprintf(stderr, "bad input %s\n", p.c_str()); exit(2); } fclose(f); return v; }
// usage: harness dir w h dw dh   (reads dir/{src,depth,mask,params,lights}.f32, writes dir/out.f32); extra arg = write probe.f32 only
int main(int c, char** a) {
  if (c < 6) return 2;
  std::string d = a[1]; int w = atoi(a[2]), h = atoi(a[3]), dw = atoi(a[4]), dh = atoi(a[5]);
  auto s = load(d + "/src.f32", size_t(w) * h * 3); Image src(w, h); for (int i = 0; i < w * h; i++) src.px[i] = float4(s[i*3], s[i*3+1], s[i*3+2], 1);
  auto dv = load(d + "/depth.f32", dw * dh); Image dep(dw, dh); for (int i = 0; i < dw * dh; i++) dep.px[i] = float4(dv[i], 0, 0, 1);
  auto mv = load(d + "/mask.f32", 128 * 128); Image mask(128, 128); for (int i = 0; i < 128 * 128; i++) mask.px[i] = float4(mv[i], 0, 0, 1);
  // focus blurFraction maskMean catEye rayStrength taps grain nrays (dx dy)*
  auto p = load(d + "/params.f32", 8); int nr = int(p[7]); p = load(d + "/params.f32", 8 + nr * 2);
  int lw, lh; { float k = 640.f / std::max(w, h); lw = std::max(1, int(w * k)); lh = std::max(1, int(h * k)); }
  if (c > 6) { Image pr(lw, lh); grid(lw, lh, [&](uint2 q) { ap_probe(src, pr, q); }); // probe only
    std::vector<float> o; for (auto& v : pr.px) { o.push_back(v.x); o.push_back(v.y); o.push_back(v.z); o.push_back(v.w); }
    FILE* f = fopen((d + "/probe.f32").c_str(), "wb"); fwrite(o.data(), 4, o.size(), f); fclose(f); printf("%d %d\n", lw, lh); return 0; }
  auto lv = load(d + "/lights.f32", lw * lh); Image lights(lw, lh); for (int i = 0; i < lw * lh; i++) lights.px[i] = float4(lv[i], 0, 0, 1);
  Image black(1, 1), blurred(1, 1), stars(1, 1), out(w, h);
  double bs = std::min(0.5, 2048.0 / std::max(w, h)); int hw = std::max(32, int(std::lround(w * bs))), hh = std::max(32, int(std::lround(h * bs))); // ApertureOptics.bokehBuffer
  ApertureUniforms u{}; u.halfW = hw; u.halfH = hh; u.maxRadius = p[1] * std::max(hw, hh); u.focus = p[0]; u.deadZone = .08f; u.fullAt = .5f;
  u.maskMean = p[2]; u.catEye = p[3]; u.highlight = 9; u.taps = p[5]; u.grain = p[6]; u.aspect = float(w) / h; u.seed = 7;
  if (p[1] * std::max(w, h) > 1.5f) {
    int w1 = (hw+1)/2, h1 = (hh+1)/2, w2 = (w1+1)/2, h2 = (h1+1)/2, tw = (hw+15)/16, th = (hh+15)/16;
    Image g(dw, dh), l0(hw, hh), l1(w1, h1), l2(w2, h2), t0(tw, th), t1(tw, th); blurred = Image(hw, hh);
    grid(dw, dh, [&](uint2 q) { ap_guide(src, dep, g, q); });
    grid(hw, hh, [&](uint2 q) { ap_prepare(src, g, black, lights, l0, u, q); });
    grid(w1, h1, [&](uint2 q) { ap_reduce(l0, l1, q); });
    grid(w2, h2, [&](uint2 q) { ap_reduce(l1, l2, q); });
    grid(tw, th, [&](uint2 q) { ap_tiles(l2, t0, q); });
    grid(tw, th, [&](uint2 q) { ap_dilate(t0, t1, q); });
    int strips = 8, rows = (hh + strips - 1) / strips;
    for (int k = 0; k < strips; k++) { uint off = k * rows; int n = std::min(rows, hh - int(off)); if (n > 0) grid(hw, n, [&](uint2 q) { ap_gather(l0, l1, l2, t1, mask, blurred, u, off, q); }); }
    u.hasBokeh = 1;
  }
  if (p[4] > .01f && nr) {
    float sc = std::min(1.f, 1440.f / std::max(w, h)); int sw = w * sc, sh = h * sc; Image br(sw, sh), A(sw, sh), B(sw, sh), acc(sw, sh), nx(sw, sh);
    grid(sw, sh, [&](uint2 q) { ap_bright(src, lights, br, q); });
    float fall = std::exp(-1 / (.030f * std::max(sw, sh)));
    for (int r = 0; r < nr; r++) { Image* in = &br;
      for (int k = 0; k < 4; k++) { bool last = k == 3; Image* o = last ? &nx : (k % 2 == 0 ? &A : &B);
        StreakUniforms su{p[8+r*2], p[9+r*2], float(1 << (2*k)), fall, last && r > 0 ? 1.f : 0.f, last ? (1 - fall) * 14 : 1.f, 0, 0};
        grid(sw, sh, [&](uint2 q) { ap_streak(*in, acc, *o, su, q); }); in = o; }
      std::swap(acc, nx); }
    stars = acc; u.rayStrength = p[4];
  }
  grid(w, h, [&](uint2 q) { ap_composite(src, blurred, stars, out, u, q); });
  std::vector<float> o(size_t(w) * h * 3); for (int i = 0; i < w * h; i++) { o[i*3] = out.px[i].x; o[i*3+1] = out.px[i].y; o[i*3+2] = out.px[i].z; }
  FILE* f = fopen((d + "/out.f32").c_str(), "wb"); fwrite(o.data(), 4, o.size(), f); fclose(f);
}
